//
//  HybridMessageRetrieval.swift
//  Hourglass
//
//  Production bridge from a validated Needle call to the generic local
//  conversation-window index. All scope resolution remains deterministic;
//  the small router never emits SQL, vector IDs, or contact handles.
//

import Foundation
import GRDB

extension MessageSearchTools {
    public func hybridSearch(
        _ request: HybridMessageRetrievalRequest
    ) async throws -> HybridMessageRetrievalOutcome? {
        // `conversationWindowsAreReady` is a mirror-INTERNAL parity check
        // (windows caught up to message FTS); it says nothing about whether
        // the mirror still describes the live chat.db. A replaced or
        // rolled-back source must also silence hybrid retrieval — window
        // bodies and chat scopes are mirror-side and would surface old text
        // under the new database's chats. The identity verdict is cached,
        // so steady-state cost is one MAX(ROWID) lookup.
        guard let store = indexStore,
              (try? store.conversationWindowsAreReady()) == true,
              // Provenance gates first: a pending rebuild request or a
              // mirror stamped from a DIFFERENT file (cold-launch swap)
              // disqualifies the window corpus no matter what the content
              // probes say.
              !store.isRebuildRequested(),
              store.sourceFileIdentityMatches(chatDB.openedFileIdentity),
              !store.sourceChangeCounterRewound(for: chatDB.url),
              // WAL half: the header counter can sit still through
              // checkpoints; the AUTOINCREMENT sequence rewinds on any
              // restored backup (Codex round 8).
              !store.sourceRowSequenceRewound(for: chatDB),
              (try? store.verifySourceIdentity(source: chatDB.dbQueue)) == true,
              !request.semanticQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }

        let scopeResolution = try await resolveHybridScope(for: request)
        guard scopeResolution.isValid else {
            return HybridMessageRetrievalOutcome(
                candidates: [],
                windowCount: 0,
                exactCandidateCount: 0,
                expandedCandidateCount: 0,
                denseCandidateCount: 0
            )
        }
        if let scopedIDs = scopeResolution.chatIDs, !scopedIDs.isEmpty,
           scopeResolution.chatGUIDs?.isEmpty != false {
            // Scoped, but no chat GUID was capturable (GUID-less chat
            // rows): chat identity cannot be enforced at serve time, so
            // fail CLOSED rather than admit candidates by recyclable ROWID.
            return HybridMessageRetrievalOutcome(
                candidates: [],
                windowCount: 0,
                exactCandidateCount: 0,
                expandedCandidateCount: 0,
                denseCandidateCount: 0
            )
        }

        let scope = ConversationWindowSearchScope(
            chatIDs: scopeResolution.chatIDs,
            dateRange: request.dateRange,
            fromMe: scopeResolution.fromMe,
            senderHandleIDs: scopeResolution.senderHandleIDs
        )
        let encoder = AppleWordSemanticEncoder()
        let report = try await Task.detached(priority: .userInitiated) {
            try ConversationWindowIndex.search(
                semanticQuery: request.semanticQuery,
                scope: scope,
                store: store,
                // Retrieve broadly, then rerank the actual eligible message
                // bodies below. This matters in groups: a window can contain
                // Howard and a joke from Atul, but `jokes from Howard` must
                // make Howard's own text earn the result.
                limit: 24,
                encoder: encoder
            )
        }.value
        guard !report.hits.isEmpty else {
            return HybridMessageRetrievalOutcome(
                candidates: [],
                windowCount: 0,
                exactCandidateCount: report.exactCandidateCount,
                expandedCandidateCount: report.expandedCandidateCount,
                denseCandidateCount: report.denseCandidateCount
            )
        }

        // Overlapping four-turn strides can surface adjacent versions of the
        // same exchange. Keep distinct moments before materializing chat.db.
        var distinctHits: [ConversationWindowHit] = []
        for hit in report.hits {
            let memberIDs = Set(hit.memberRowIDs)
            let duplicates = distinctHits.contains { selected in
                selected.chatID == hit.chatID
                    && !memberIDs.isDisjoint(with: selected.memberRowIDs)
            }
            if !duplicates { distinctHits.append(hit) }
            if distinctHits.count == 12 { break }
        }

        var nominatedMembers: [Int64: ConversationWindowMember] = [:]
        for hit in distinctHits {
            for member in hit.members where nominatedMembers[member.rowid] == nil {
                nominatedMembers[member.rowid] = member
            }
        }
        let resultMap = try await materializeHybridResults(
            members: Array(nominatedMembers.values)
        )

        // Chat scope keys on the chats' GUIDs, captured in the SAME reads
        // that resolved the user's words — numeric chat ROWIDs are
        // allocation-order artifacts, and a database restored between
        // resolution and materialization can hand the same ROWID to a
        // DIFFERENT chat. A scoped Ask must never leak that chat's messages.
        let allowedChatGUIDs = scopeResolution.chatGUIDs
        let queryVector = encoder.vector(for: request.semanticQuery)
        let queryTerms = Set(AppleWordSemanticEncoder.contentTokens(in: request.semanticQuery))
        let expandedTerms = Set(report.expandedTerms).subtracting(queryTerms)

        struct RankedWindow {
            let hit: ConversationWindowHit
            let hero: MessageSearch.Result
            let messages: [MessageSearch.Result]
            let rank: Double
        }
        var rankedWindows: [RankedWindow] = []
        rankedWindows.reserveCapacity(distinctHits.count)

        for hit in distinctHits {
            // ALL-OR-NOTHING membership: if ANY nominated member of this
            // window failed identity/stamp verification at materialization
            // (edited, unsent, pruned, or re-identified since capture), the
            // whole window's nomination is stale — the text that RANKED it
            // may be exactly the member that dropped, and serving the
            // surviving siblings answered a "camping" query with "neutral
            // reply" (Codex round 11 finding 12). The repaired corpus
            // re-nominates whatever still qualifies on the next search.
            let membershipIntact = hit.memberRowIDs.allSatisfy { rowID in
                !(resultMap[rowID] ?? []).isEmpty
            }
            guard membershipIntact else { continue }
            // One membership per nominated message. Chat scope is
            // RE-VALIDATED against the materialized SOURCE row's chat GUID
            // — never a numeric ROWID, which a restored database can hand
            // to a different chat. Unscoped asks preserve the NOMINATING
            // chat: a dual-homed message (several chat_message_join rows)
            // must be presented in the chat whose window earned the hit,
            // not whichever membership happened to materialize first —
            // mixing memberships stitched a Third-Chat hero onto a
            // Test-Group reply in Codex's round-6 repro.
            var window = hit.memberRowIDs.compactMap { rowID -> MessageSearch.Result? in
                guard let memberships = resultMap[rowID], !memberships.isEmpty else {
                    return nil
                }
                guard let allowedGUIDs = allowedChatGUIDs else {
                    // Unscoped ask: ONLY the nominating chat's membership
                    // may represent the message. Falling back to another
                    // membership stitched a re-homed hero from one chat
                    // onto another chat's replies (Codex round 7); a row
                    // that no longer joins the nominating chat drops out
                    // of this exchange and is re-nominated under its new
                    // chat at the next window rebuild.
                    return memberships.first {
                        $0.message.chatRowID == hit.chatID
                    }
                }
                // Scoped ask: BOTH conditions. The membership must belong
                // to the NOMINATING chat (exchange coherence — one window
                // is one conversation; a hero re-homed to another scoped
                // chat must not be stitched onto this chat's replies,
                // Codex round 8's two-chat exchange splice) AND that
                // chat's GUID must be one the user actually asked for
                // (scope soundness — never trust a numeric ROWID a
                // restored database can hand to a different chat).
                return memberships.first { candidate in
                    guard candidate.message.chatRowID == hit.chatID,
                          let guid = candidate.chatGUID else { return false }
                    return allowedGUIDs.contains(guid)
                }
            }
            if let range = request.dateRange {
                // Half-open membership on the STORED timestamp — the
                // materialized `Date` rounds (~119 ns), so a row 1 ns
                // before the cutoff would be wrongly rejected here after
                // every SQL path included it. See Result.isWithinHalfOpen.
                window.removeAll { !$0.isWithinHalfOpen(range) }
            }
            // Search long pasted text through normal message FTS, but exclude
            // it from conversational ranking. Keep the surrounding ordinary
            // turns rather than throwing away the whole exchange.
            window.removeAll {
                $0.message.body.count
                    > ConversationWindowIndexer.maximumIndexedMessageCharacters
            }
            guard !window.isEmpty else { continue }

            let senderEligible = window.filter { result in
                if scopeResolution.fromMe == true { return result.message.isFromMe }
                if scopeResolution.fromMe == false {
                    guard !result.message.isFromMe else { return false }
                    if scopeResolution.senderRawHandles.isEmpty { return true }
                    guard let raw = result.message.senderHandle else { return false }
                    return scopeResolution.senderRawHandles.contains(raw)
                }
                return true
            }
            guard !senderEligible.isEmpty else { continue }

            let heroAndRelevance = senderEligible.map { result in
                (
                    result,
                    heroRelevance(
                        result,
                        queryTerms: queryTerms,
                        expandedTerms: expandedTerms,
                        anchorRowID: hit.anchorRowID
                    )
                )
            }.max { $0.1 < $1.1 }
            guard let (hero, relevance) = heroAndRelevance else { continue }

            // Only sender-scoped, lexically implicit windows need one extra
            // semantic check. Score the requested sender's text as a single
            // exchange instead of embedding every message independently.
            // Exact/neighbor hits skip this work entirely.
            let senderSemantic: Double
            if scopeResolution.fromMe != nil,
               relevance < 0.3,
               let queryVector,
               let senderVector = encoder.vector(
                   for: senderEligible.map(\.message.body).joined(separator: "\n")
               ) {
                senderSemantic = max(
                    0,
                    AppleWordSemanticEncoder.similarity(queryVector, senderVector)
                )
            } else {
                senderSemantic = 0
            }
            rankedWindows.append(RankedWindow(
                hit: hit,
                hero: hero,
                messages: window.sorted(by: { $0.message.date < $1.message.date }),
                rank: relevance + senderSemantic * 0.8 + hit.score * 2.5
            ))
        }
        rankedWindows.sort {
            if $0.rank != $1.rank { return $0.rank > $1.rank }
            return $0.hit.windowID > $1.hit.windowID
        }

        // Diversity pass: the top results must be DIFFERENT moments. The
        // member-overlap dedupe above only drops overlapping window strides;
        // non-overlapping windows of one long conversation (or several hits
        // minutes apart in one chat) would still fill every slot. Group by
        // exchange identity — same chat within a two-hour moment, the
        // conflict retriever's precedent — keeping one result per exchange
        // with the runner-up windows' messages attached as context.
        let exchanges = MessageExchangeGrouping.distinctExchanges(
            from: rankedWindows.map {
                MessageExchangeGrouping.Candidate(hero: $0.hero, messages: $0.messages)
            },
            maxExchanges: 6
        )

        var ordered: [MessageSearch.Result] = []
        var seen = Set<Int64>()
        func append(_ result: MessageSearch.Result) {
            if seen.insert(result.message.id).inserted { ordered.append(result) }
        }

        // Flat candidates lead with one hero per distinct exchange so any
        // consumer rendering a top-N list shows N different moments; each
        // exchange's surrounding messages follow for context-aware paths.
        for exchange in exchanges { append(exchange.hero) }
        for exchange in exchanges {
            for result in exchange.messages { append(result) }
            if ordered.count >= request.limit { break }
        }

        return HybridMessageRetrievalOutcome(
            candidates: Array(ordered.prefix(request.limit)),
            windowCount: exchanges.count,
            exactCandidateCount: report.exactCandidateCount,
            expandedCandidateCount: report.expandedCandidateCount,
            denseCandidateCount: report.denseCandidateCount,
            exchanges: exchanges
        )
    }

    private struct HybridScopeResolution: Sendable {
        let chatIDs: [Int64]?
        /// GUIDs of the scoped chats, captured AT RESOLUTION TIME, in the
        /// same reads that resolved the user's words to chats. Chat ROWIDs
        /// are allocation-order artifacts a restored database can hand to
        /// a DIFFERENT chat; candidates are admitted by GUID. `nil` when
        /// the request is unscoped.
        let chatGUIDs: Set<String>?
        let fromMe: Bool?
        let senderHandleIDs: [Int64]
        let senderRawHandles: Set<String>
        let isValid: Bool
    }

    private func resolveHybridScope(
        for request: HybridMessageRetrievalRequest
    ) async throws -> HybridScopeResolution {
        // id → guid: chat IDENTITY rides along from the moment the user's
        // words are resolved.
        var scopedChats: [Int64: String?]?

        func invalid() -> HybridScopeResolution {
            HybridScopeResolution(
                chatIDs: [], chatGUIDs: [], fromMe: nil,
                senderHandleIDs: [], senderRawHandles: [], isValid: false
            )
        }
        func resolution(
            fromMe: Bool?,
            senderHandleIDs: [Int64],
            senderRawHandles: Set<String>,
            isValid: Bool
        ) -> HybridScopeResolution {
            HybridScopeResolution(
                chatIDs: scopedChats.map { Array($0.keys) },
                chatGUIDs: scopedChats.map { Set($0.values.compactMap { $0 }) },
                fromMe: fromMe,
                senderHandleIDs: senderHandleIDs,
                senderRawHandles: senderRawHandles,
                isValid: isValid
            )
        }

        if let person = request.withPerson, !person.isEmpty {
            guard let resolved = try await resolveScopedPersonChat(named: person) else {
                return invalid()
            }
            if resolved.chatGUIDs.count == resolved.chatRowIDs.count {
                // Identity came from the SAME read that picked the chats —
                // no window for a restore to repoint the ROWIDs.
                scopedChats = Dictionary(
                    uniqueKeysWithValues: zip(resolved.chatRowIDs, resolved.chatGUIDs)
                        .map { ($0, Optional($1)) }
                )
            } else {
                // Mock/legacy resolver without GUIDs: best-effort lookup.
                scopedChats = try await chatGUIDs(forChatIDs: resolved.chatRowIDs)
            }
        }

        if let chat = request.chat, !chat.isEmpty {
            let chats = try await resolveHybridChats(named: chat)
            if let existing = scopedChats {
                scopedChats = existing.filter { chats.keys.contains($0.key) }
            } else {
                scopedChats = chats
            }
            if scopedChats?.isEmpty == true { return invalid() }
        }

        guard let sender = request.fromSender, !sender.isEmpty else {
            return resolution(
                fromMe: nil, senderHandleIDs: [], senderRawHandles: [],
                isValid: true
            )
        }
        if sender.caseInsensitiveCompare("me") == .orderedSame {
            return resolution(
                fromMe: true, senderHandleIDs: [], senderRawHandles: [],
                isValid: true
            )
        }

        let rawHandles = MessageSearch.resolveHandles(forFilter: sender, contacts: instr.contacts)
        guard !rawHandles.isEmpty else {
            return resolution(
                fromMe: false, senderHandleIDs: [], senderRawHandles: [],
                isValid: false
            )
        }
        let placeholders = Array(repeating: "?", count: rawHandles.count).joined(separator: ",")
        let handleIDs: [Int64] = try await chatDB.dbQueue.read { db in
            try Int64.fetchAll(
                db,
                sql: "SELECT ROWID FROM handle WHERE id IN (\(placeholders))",
                arguments: StatementArguments(rawHandles)
            )
        }
        guard !handleIDs.isEmpty else {
            return resolution(
                fromMe: false, senderHandleIDs: [],
                senderRawHandles: Set(rawHandles), isValid: false
            )
        }
        return resolution(
            fromMe: false, senderHandleIDs: handleIDs,
            senderRawHandles: Set(rawHandles), isValid: true
        )
    }

    /// Resolve a chat name/handle filter to ROWID → GUID in ONE query —
    /// the GUID is the chat's identity and is captured in the same read
    /// that matched the user's words, so no later database swap can
    /// repoint the scope.
    private func resolveHybridChats(named name: String) async throws -> [Int64: String?] {
        let rawHandles = MessageSearch.resolveHandles(forFilter: name, contacts: instr.contacts)
        let chatDB = self.chatDB
        return try await chatDB.dbQueue.read { db in
            var clauses = ["ch.display_name LIKE ? COLLATE NOCASE"]
            var args: [DatabaseValueConvertible] = ["%\(name)%"]
            if !rawHandles.isEmpty {
                let placeholders = Array(repeating: "?", count: rawHandles.count).joined(separator: ",")
                clauses.append("""
                    (ch.style = 45 AND EXISTS (
                        SELECT 1 FROM chat_handle_join chj
                        JOIN handle h ON h.ROWID = chj.handle_id
                        WHERE chj.chat_id = ch.ROWID AND h.id IN (\(placeholders))
                    ))
                """)
                args.append(contentsOf: rawHandles)
            }
            var map: [Int64: String?] = [:]
            let rows = try Row.fetchAll(db, sql: """
                SELECT DISTINCT ch.ROWID AS rowid, ch.guid AS guid
                FROM chat ch
                WHERE \(clauses.joined(separator: " OR "))
            """, arguments: StatementArguments(args))
            for row in rows {
                guard let id = row["rowid"] as Int64? else { continue }
                map[id] = row["guid"] as String?
            }
            return map
        }
    }

    /// ROWID → GUID for already-resolved chat IDs (the scoped-person path
    /// resolves to ROWIDs through the protocol; identity is attached here,
    /// still at resolution time, before any window search runs).
    private func chatGUIDs(forChatIDs ids: [Int64]) async throws -> [Int64: String?] {
        guard !ids.isEmpty else { return [:] }
        let chatDB = self.chatDB
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        return try await chatDB.dbQueue.read { db in
            var map: [Int64: String?] = [:]
            let rows = try Row.fetchAll(db, sql: """
                SELECT ROWID AS rowid, guid AS guid FROM chat
                WHERE ROWID IN (\(placeholders))
            """, arguments: StatementArguments(ids))
            for row in rows {
                guard let id = row["rowid"] as Int64? else { continue }
                map[id] = row["guid"] as String?
            }
            return map
        }
    }

    /// ROWID → ALL chat memberships of that message. A message re-homed
    /// across chats keeps several `chat_message_join` rows; collapsing
    /// them here (the old `Dictionary(uniqueKeysWithValues:)`) trapped on
    /// the duplicate key before any scope logic ran. The caller selects
    /// the membership that satisfies the request's scope.
    private func materializeHybridResults(
        members: [ConversationWindowMember]
    ) async throws -> [Int64: [MessageSearch.Result]] {
        // GUID pinning (Codex rounds 3 and 6): the expected identity is NOT
        // re-read here — it was captured in the SAME mirror read that
        // nominated the windows, so a mirror rebuilt (or a source restored)
        // between nomination and this materialization cannot re-identify
        // the nomination. A member with no captured identity (anchor
        // fallback, GUID-less and date-less) is unverifiable and dropped.
        // The mirror only NOMINATES; everything served (body, chat,
        // sender) comes from the source row that proved its identity.
        struct ExpectedIdentity {
            let guid: String?
            let rawDate: Int64?
            /// The mirror's edit stamp at nomination time. The live row
            /// must still carry EXACTLY this stamp: GUID + date survive an
            /// edit/unsend, but the content the window was ranked on does
            /// not — a same-GUID edit landing between member capture and
            /// this SELECT swapped the served body for one the query never
            /// matched (Codex round 10). nil (no mirror meta row) stays
            /// unverifiable and is dropped below like a missing GUID.
            let editStamp: Int64?
        }
        var identityByRow: [Int64: ExpectedIdentity] = [:]
        for member in members where member.guid != nil || member.date != nil {
            if identityByRow[member.rowid] == nil {
                identityByRow[member.rowid] = ExpectedIdentity(
                    guid: member.guid, rawDate: member.date,
                    editStamp: member.editStamp
                )
            }
        }
        let rowIDs = Array(identityByRow.keys)
        guard !rowIDs.isEmpty else { return [:] }
        // Immutable binding — the detached materialization closure captures
        // it, and a captured `var` is not Sendable.
        let expectedIdentities = identityByRow
        let chatDB = self.chatDB
        let contacts = instr.contacts
        return try await Task.detached(priority: .userInitiated) {
            let placeholders = Array(repeating: "?", count: rowIDs.count).joined(separator: ",")
            var results: [MessageSearch.Result] = try chatDB.dbQueue.read { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT m.ROWID AS rowid, m.guid AS guid, m.date AS date,
                           m.is_from_me AS is_from_me, m.text AS text,
                           m.attributedBody AS attributedBody,
                           m.associated_message_type AS associated_message_type,
                           \(IndexBuilder.editStampExpr(chatDB.editStampColumns)) AS live_edit_stamp,
                           h.id AS sender_handle, cmj.chat_id AS chat_id,
                           ch.style AS chat_style, ch.display_name AS chat_display_name,
                           ch.guid AS chat_guid
                    FROM message m
                    JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                    JOIN chat ch ON ch.ROWID = cmj.chat_id
                    LEFT JOIN handle h ON h.ROWID = m.handle_id
                    WHERE m.ROWID IN (\(placeholders))
                      AND m.associated_message_type = 0
                """, arguments: StatementArguments(rowIDs))

                let chatIDs = Set(rows.compactMap { $0["chat_id"] as Int64? })
                var participants: [Int64: [String]] = [:]
                if !chatIDs.isEmpty {
                    let chatPlaceholders = Array(repeating: "?", count: chatIDs.count).joined(separator: ",")
                    let participantRows = try Row.fetchAll(db, sql: """
                        SELECT chj.chat_id AS chat_id, h.id AS handle
                        FROM chat_handle_join chj
                        JOIN handle h ON h.ROWID = chj.handle_id
                        WHERE chj.chat_id IN (\(chatPlaceholders))
                    """, arguments: StatementArguments(Array(chatIDs)))
                    for participant in participantRows {
                        if let chatID: Int64 = participant["chat_id"],
                           let handle: String = participant["handle"] {
                            participants[chatID, default: []].append(handle)
                        }
                    }
                }

                return rows.compactMap { row in
                    guard let rowID: Int64 = row["rowid"],
                          let rawDate: Int64 = row["date"],
                          let chatID: Int64 = row["chat_id"] else { return nil }
                    // Identity pin: serve only if the source row at this
                    // ROWID is still the message the mirror nominated. A
                    // nomination with no mirror expectation (shouldn't
                    // happen — the rowIDs CAME from the mirror) is dropped
                    // too, never trusted. Two NULL GUIDs prove nothing, so
                    // GUID-less expectations additionally require the raw
                    // date to match (the row's immutable timestamp).
                    guard let expected = expectedIdentities[rowID],
                          expected.guid == (row["guid"] as String?),
                          expected.guid != nil || expected.rawDate == rawDate,
                          // Content-revision pin: same stamp = same body
                          // version the nomination was ranked on. An edit
                          // or unsend committed after capture drops the
                          // member instead of serving rewritten content.
                          let capturedStamp = expected.editStamp,
                          capturedStamp == ((row["live_edit_stamp"] as Int64?) ?? 0)
                    else { return nil }
                    let text: String? = row["text"]
                    let blob: Data? = row["attributedBody"]
                    let body = (text?.isEmpty == false) ? text! : AttributedBodyDecoder.decode(blob)
                    let isFromMe = ((row["is_from_me"] as Int?) ?? 0) == 1
                    let senderHandle: String? = row["sender_handle"]
                    let chatStyle: Int? = row["chat_style"]
                    let displayName: String? = row["chat_display_name"]
                    let partner: String
                    if let displayName, !displayName.isEmpty {
                        partner = displayName
                    } else {
                        let names = (participants[chatID] ?? []).map { contacts.name(forRawHandle: $0) }
                        partner = names.isEmpty ? (senderHandle ?? "(unknown)") : names.joined(separator: ", ")
                    }
                    let senderName = isFromMe
                        ? "You"
                        : senderHandle.map { contacts.name(forRawHandle: $0) } ?? "(unknown)"
                    let senderAvatar = isFromMe
                        ? nil
                        : senderHandle.flatMap { contacts.avatarData(forRawHandle: $0) }
                    return MessageSearch.Result(
                        message: Message(
                            id: rowID,
                            guid: row["guid"],
                            date: MessageDate.date(fromRaw: rawDate),
                            isFromMe: isFromMe,
                            chatRowID: chatID,
                            senderHandle: senderHandle,
                            chatStyle: chatStyle,
                            chatDisplayName: displayName,
                            body: body,
                            associatedMessageType: (row["associated_message_type"] as Int?) ?? 0
                        ),
                        partnerName: partner,
                        senderName: senderName,
                        chatGUID: row["chat_guid"],
                        senderAvatar: senderAvatar,
                        // Raw timestamp for half-open membership — losing it
                        // here made the window filter fall back to the
                        // ~119 ns-rounded Date and drop a row 1 ns before
                        // the cutoff (codex round-4 P3, 2026-12-08).
                        pageCursor: MessageSearch.PageCursor(rawDate: rawDate, rowID: rowID)
                    )
                }
            }

            let guids = results.compactMap(\.message.guid)
            if !guids.isEmpty {
                let reactions = (try? ReactionLoader.reactions(
                    forTargetGUIDs: guids,
                    database: chatDB,
                    contacts: contacts
                )) ?? [:]
                let types = (try? AttachmentLoader.types(
                    forMessageGUIDs: guids,
                    database: chatDB
                )) ?? [:]
                results = results.map { result in
                    guard let guid = result.message.guid else { return result }
                    return MessageSearch.Result(
                        message: result.message,
                        partnerName: result.partnerName,
                        senderName: result.senderName,
                        chatGUID: result.chatGUID,
                        reactions: reactions[guid] ?? [],
                        senderAvatar: result.senderAvatar,
                        messageType: types[guid] ?? .text,
                        pageCursor: result.pageCursor // preserve through enrichment
                    )
                }
            }
            return Dictionary(grouping: results, by: { $0.message.id })
        }.value
    }

    private func heroRelevance(
        _ result: MessageSearch.Result,
        queryTerms: Set<String>,
        expandedTerms: Set<String>,
        anchorRowID: Int64
    ) -> Double {
        let bodyTerms = Set(AppleWordSemanticEncoder.contentTokens(in: result.message.body))
        let exactOverlap = Double(queryTerms.intersection(bodyTerms).count)
        let expandedOverlap = Double(expandedTerms.intersection(bodyTerms).count)
        let emptyPenalty = bodyTerms.isEmpty ? 0.3 : 0
        let anchorBoost = result.message.id == anchorRowID ? 0.025 : 0
        return exactOverlap * 0.32
            + min(expandedOverlap, 3) * 0.09
            + log1p(Double(result.reactions.count)) * 0.03
            + anchorBoost
            - emptyPenalty
    }
}
