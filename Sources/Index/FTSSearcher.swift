//
//  FTSSearcher.swift
//  Hourglass
//
//  Query path for the FTS5 trigram mirror. Produces the same
//  `[MessageSearch.Result]` shape as the INSTR-based path so the view model
//  doesn't have to know which path ran.
//
//  How this fits in
//  ----------------
//  - The INSTR path (`MessageSearch.search`) remains the source of truth for
//    correctness and is still the fallback when the index is missing or
//    behind. See `docs/search-design.md` § "Two-track strategy".
//  - The FTS5 path is an *optimization*: when the mirror is fresh, we run
//    the lexical recall against it (sub-3ms on 525k rows) and reuse the
//    INSTR path's join+post-processing helpers to materialize Results.
//  - All filters (date / chat / from / to / type / reactions) are
//    re-evaluated against chat.db via cross-DB join, so the FTS5 result
//    is identical to what INSTR would have produced.
//
//  FTS5 query construction
//  -----------------------
//  - Free-text needles become quoted phrase tokens, AND'd together. Quoting
//    is required so trigram MATCH treats the input as a substring rather
//    than tokenized words. Example: `"cactus" "offer"` matches messages
//    containing both substrings.
//  - Filter prefixes (chat:/from:/last:/etc.) don't go into the MATCH
//    expression — they're applied as SQL predicates against `message_meta`
//    and chat.db join targets.
//  - Empty needles list (no free text) means "match everything" — we omit
//    the FTS5 MATCH and rely on the filters only. This lets `from:Mom
//    last:7d` work without typing any text.
//

import Foundation
import GRDB

public struct FTSSearcher: Sendable {

    public let store: IndexStore
    public let chatDB: ChatDatabase
    public let contacts: ResolvedContacts

    public init(store: IndexStore, chatDB: ChatDatabase, contacts: ResolvedContacts) {
        self.store = store
        self.chatDB = chatDB
        self.contacts = contacts
    }

    /// Per-row edit-stamp PARITY between the live source row and the
    /// version the mirror ingested (`message_meta.edit_stamp`). Messages
    /// edits/unsends rewrite bodies in place on rows below the index
    /// checkpoint, which no ROWID-parity gate can see; and a restore can
    /// REWIND a stamp below what the mirror ingested. Either direction of
    /// disagreement means the mirror body on file is not the live row's
    /// body — the row must drop out of mirror-served results entirely
    /// rather than serve stale text (Codex round 8: an FTS page held an
    /// edited-away body to exhaustion). The live-side expression must stay
    /// in lockstep with `IndexBuilder.editStampExpr`; when the source
    /// schema has no stamp columns both sides are the constant 0.
    private func editStampParityClause() -> String {
        "AND \(IndexBuilder.editStampExpr(chatDB.editStampColumns)) = meta.edit_stamp"
    }

    /// Run a search using the FTS5 mirror. Same signature as
    /// `MessageSearch.search` so SearchViewModel can swap between them.
    /// - Parameter cursor: strict keyset-pagination resume point — same
    ///   contract as `MessageSearch.search(after:)`. The composite key is
    ///   identical across engines: `meta.date` mirrors chat.db's raw
    ///   `message.date` byte-for-byte and `meta.rowid` IS the message
    ///   ROWID, so a cursor minted by one engine is valid in the other.
    public func search(
        phrase: String,
        person: Contact? = nil,
        dateRange: ClosedRange<Date>? = nil,
        dateLowerNanos: Int64? = nil,
        dateUpperNanos: Int64? = nil,
        limit: Int? = nil,
        now: Date = Date(),
        caseSensitive: Bool = false,
        order: MessageSearch.SortOrder = .descending,
        after cursor: MessageSearch.PageCursor? = nil,
        inSnapshot: ((Database, [Int64]) throws -> Void)? = nil
    ) throws -> [MessageSearch.Result] {

        let parsed = MessageSearch.parseQuery(phrase, contacts: contacts, now: now)
        // Parse the free-text into the structured AST. Same parser the
        // INSTR path uses; we then introspect to decide whether the FTS5
        // mirror can serve this query at all.
        let phraseAST = try PhraseQuery.parse(parsed.freeText, caseSensitive: caseSensitive)

        // Operator-only queries (NO free text — `with:"Bec` mid-type, or
        // `in:"…" reactions:>=5`) delegate to the INSTR path: the MATCH
        // would degenerate to `1`, so the FTS join is pure overhead AND it
        // defeats chat.db's date-index early-exit — measured 8.3s (FTS,
        // capped) vs 0.14s (INSTR, capped) for a live `with:"Be` keystroke
        // over 657k rows.
        if phraseAST.isEmpty {
            let fallback = MessageSearch(database: chatDB, contacts: contacts)
            return try fallback.search(
                phrase: phrase,
                person: person,
                dateRange: dateRange,
                dateLowerNanos: dateLowerNanos,
                dateUpperNanos: dateUpperNanos,
                limit: limit,
                now: now,
                caseSensitive: caseSensitive,
                order: order,
                after: cursor,
                inSnapshot: inSnapshot
            )
        }

        // FTS5's MATCH can't express:
        //   (a) Regex needles — no equivalent in MATCH syntax.
        //   (b) Terms shorter than 3 characters — the trigram tokenizer
        //       can't index or query those (a 2-char MATCH silently
        //       returns zero, so building a partial MATCH would DROP rows).
        // These used to delegate to the chat.db INSTR path — 30s on a
        // 657k-row corpus because every candidate's attributedBody gets
        // typedstream-DECODED. The mirror already stores every body as
        // decoded plain text, so instead: force a full MIRROR scan
        // (ftsExpression = nil → no MATCH) and let the Swift-side phrase
        // AST refine against `fts.body` directly. Same correctness, no
        // per-row decode.
        let forceMirrorScan = phraseAST.containsRegex
            || phraseAST.containsShortTerm(minLength: 3)

        // Caller `dateRange` AND any parsed date range. Codex audit H1
        // fix — use the three-state constraint so contradictory date
        // filters short-circuit to zero rows instead of broadening. Also
        // honor the parser-detected empty constraint.
        if parsed.dateConstraintIsEmpty { return [] }
        let combinedConstraint = MessageSearch.intersectConstraint(dateRange, parsed.dateRange)
        if case .empty = combinedConstraint { return [] }
        let combinedRange: ClosedRange<Date>?
        switch combinedConstraint {
        case .unbounded: combinedRange = nil
        case .range(let r): combinedRange = r
        case .empty: combinedRange = nil  // unreachable due to early return
        }

        // Build the FTS5 MATCH expression from the AST. Each term needle
        // becomes a quoted substring; groups OR within, AND across.
        // With the trigram tokenizer, a quoted phrase matches as a
        // literal substring (no word-boundary issues at this layer — the
        // word-boundary refinement happens Swift-side).
        //
        // Note: FTS5 special chars (`"`, `*`, parens, etc.) get
        // escaped by quote-doubling the inner contents. We use a simple
        // quote-escape since trigram needles never need wildcard support.
        let ftsExpression: String? = forceMirrorScan
            ? nil
            : Self.buildFTS5Expression(from: phraseAST)

        // Build the SQL — we run it on chat.db's queue and ATTACH the
        // index file as `idx`. See comment near the executor below.

        // Compose the WHERE clause from filter clauses on the source side.
        // Reuse `MessageSearch.{chat,from,to,reactions,type,date}Clause`
        // helpers — they emit SQL against the same chat.db column names
        // (m.text, m.attributedBody, ch.display_name, h.id) which we keep
        // by aliasing the join targets the same way.
        let (chatSQL, chatArgs) = MessageSearch.chatClause(parsed.chatFilters, contacts: contacts)
        let (chatIDSQL, chatIDArgs) = MessageSearch.chatRowIDClause(parsed.chatRowIDFilters)
        let (fromSQL, fromArgs) = MessageSearch.fromClause(parsed.fromFilters, contacts: contacts)
        let (toSQL, toArgs)     = MessageSearch.toClause(parsed.toFilters, contacts: contacts)
        let (withSQL, withArgs) = MessageSearch.withClause(parsed.withFilters, contacts: contacts)
        let (reactionsSQL, reactionsArgs) = MessageSearch.reactionsClause(parsed.reactionFilters)
        let typeSQL = MessageSearch.typeClause(parsed.typeFilters)
        // Date — push down to message_meta.date for speed (the indexed
        // column lives in the mirror, no join needed).
        // Exact integer-ns cutoffs for timestamped operators (parsed OR
        // supplied by the Ask pipeline): they override the rounded Date
        // conversion inside the date clause itself — the rounded upper sat
        // BELOW the true exclusive cutoff and dropped the final eligible
        // nanosecond (codex round-12 P2).
        let (exactLo, exactHi) = MessageSearch.exactBounds(
            for: combinedConstraint,
            parsedLower: parsed.exactNanoLower, parsedUpper: parsed.exactNanoUpper,
            rangeLowerNanos: dateLowerNanos, rangeUpperNanos: dateUpperNanos)
        let (metaDateSQL, metaDateArgs) = Self.metaDateClause(
            combinedRange, exactLowerNanos: exactLo, exactUpperNanos: exactHi)
        let (exactSQL, exactArgs) = MessageSearch.exactInstantClause(
            dateColumn: "meta.date",
            lowerNanos: exactLo, upperNanos: exactHi)
        // Strict keyset cursor — shared builder with the INSTR engine so
        // the predicate and the ORDER BY tie-break below can never drift
        // apart between the two paths.
        let (cursorSQL, cursorArgs) = MessageSearch.pageCursorClause(
            cursor, order: order, dateColumn: "meta.date", rowIDColumn: "meta.rowid"
        )

        let matchSQL: String
        var matchArgs: [DatabaseValueConvertible] = []
        if let ftsExpression {
            matchSQL = "messages_fts MATCH ?"
            matchArgs.append(ftsExpression)
        } else {
            // Mirror scan (regex / short-term needles). MATCH can't express
            // these, but a coarse SQL `instr` prefilter over the DECODED
            // body can cut the join/materialization cost before the Swift
            // AST refines. RECALL-SAFE by construction: substring
            // containment is a superset of every needle mode (word-boundary,
            // *substr*, OR-groups); regex groups get no SQL conjunct (their
            // rows all pass to Swift). Single-letter terms barely filter —
            // that degenerate case stays a full scan.
            let (prefilterSQL, prefilterArgs) = Self.instrPrefilter(from: phraseAST)
            matchSQL = prefilterSQL
            matchArgs.append(contentsOf: prefilterArgs)
        }

        // Run on chat.db's connection — we ATTACH the index file there. This
        // avoids opening a third concurrent handle to chat.db (which is
        // already opened twice: by the main `ChatDatabase` and by the
        // background `IndexBuilder`). SQLite can deadlock at the OS-file-lock
        // level when several read-only handles to the same path race for an
        // exclusive lock during ATTACH. Going through the existing chat.db
        // queue removes that source of contention.
        //
        // The mirror tables are then addressed as `idx.messages_fts`,
        // `idx.message_meta`. Chat.db tables (`message`, `chat`, etc.) live
        // at the unqualified top.

        // Note: FTS5 MATCH expressions are written with the UNQUALIFIED table
        // name even when the table is in an attached schema. SQLite resolves
        // this through the FROM clause's schema, so `FROM idx.messages_fts`
        // + `WHERE messages_fts MATCH ?` works correctly. Writing the WHERE
        // as `WHERE idx.messages_fts MATCH ?` fails with `no such column`.
        // Both branches join the FTS table — it stores the DECODED body,
        // which the select reads directly (`fts.body`). This kills the
        // per-row typedstream decode that used to dominate hydration.
        //
        // `JOIN message m` is STILL required — not for bodies, but because
        // the reused MessageSearch filter clauses (fromClause/toClause/
        // withClause) emit SQL against `m.*` (e.g. `m.is_from_me`).
        // Shipped-bug history: v0.4.1 dropped this join along with the
        // blob columns, which broke every `from:`-filtered FTS query with
        // "no such column: m.is_from_me". The join is cheap (PK lookup,
        // no blob columns selected); the DECODE was the cost, not the join.
        let usingFTS = ftsExpression != nil
        let fromClause: String
        if usingFTS {
            fromClause = """
            FROM idx.messages_fts messages_fts
            JOIN idx.message_meta meta ON meta.rowid = messages_fts.rowid
            """
        } else {
            fromClause = """
            FROM idx.message_meta meta
            JOIN idx.messages_fts messages_fts ON messages_fts.rowid = meta.rowid
            """
        }

        // The PER-ROW identity check: a mirror row may only join a source
        // row that is the SAME MESSAGE, not merely the same ROWID. The
        // endpoint fingerprint gate samples two rows; this closes the
        // interior case it cannot see — a replacement that preserves both
        // endpoints but rewrites an interior row (new GUID, new chat
        // membership) would otherwise serve the OLD body under the NEW
        // chat. A diverged row simply drops out, like a deleted one.
        // `IS` is NULL-safe; for the rare GUID-LESS mirror row two NULLs
        // prove nothing, so identity falls back to the row's immutable
        // composite (date, sender, direction, type) — a replacement row
        // that happens to reuse the ROWID almost never reuses all four.
        let sql = """
            \(fromClause)
            JOIN chat_message_join cmj ON cmj.message_id = meta.rowid
            JOIN chat ch ON ch.ROWID = cmj.chat_id
            LEFT JOIN handle h ON h.ROWID = meta.handle_id
            JOIN message m ON m.ROWID = meta.rowid
                AND m.guid IS meta.guid
                AND (meta.guid IS NOT NULL
                     OR (m.date IS meta.date
                         AND m.is_from_me IS meta.is_from_me
                         AND m.handle_id IS meta.handle_id
                         AND m.associated_message_type IS meta.associated_message_type))
            WHERE \(matchSQL)
              AND meta.associated_message_type = 0
              \(metaDateSQL)
              \(exactSQL)
              \(cursorSQL)
              \(chatSQL)
              \(chatIDSQL)
              \(fromSQL)
              \(toSQL)
              \(withSQL)
              \(reactionsSQL)
              \(typeSQL)
              \(editStampParityClause())
            """
        let orderBy = """
            ORDER BY meta.date \(order == .ascending ? "ASC" : "DESC"),
                     meta.rowid \(order == .ascending ? "ASC" : "DESC")
            """

        let selectSQL = """
            SELECT
                meta.rowid                AS msg_rowid,
                meta.guid                 AS guid,
                meta.date                 AS date,
                meta.is_from_me           AS is_from_me,
                messages_fts.body         AS body,
                meta.associated_message_type AS associated_message_type,
                h.id                      AS sender_handle,
                -- IMPORTANT: read chat_id from cmj (always non-NULL via the
                -- INNER JOIN) NOT from meta (where the column is nullable).
                -- We used to crash with `Row.subscript.getter` assertion
                -- failures because some indexed rows had meta.chat_id = NULL
                -- while the join still resolved.
                cmj.chat_id               AS chat_id,
                ch.style                  AS chat_style,
                ch.display_name           AS chat_display_name,
                ch.guid                   AS chat_guid
            \(sql)
            """

        var args: [DatabaseValueConvertible] = matchArgs
        args.append(contentsOf: metaDateArgs)
        args.append(contentsOf: exactArgs)
        args.append(contentsOf: cursorArgs)
        args.append(contentsOf: chatArgs)
        args.append(contentsOf: chatIDArgs)
        args.append(contentsOf: fromArgs)
        args.append(contentsOf: toArgs)
        args.append(contentsOf: withArgs)
        args.append(contentsOf: reactionsArgs)
        // Candidate overfetch — see MessageSearch.search: a bare LIMIT bounds
        // candidates BEFORE the Swift-side phrase refinement below, which can
        // silently drop older matches. Overfetch 8×; the post-loop guard
        // rescans unbounded when refinement couldn't fill the cap from a
        // truncated candidate set.
        let candidateLimit = limit.map { $0 * 8 }

        let indexPath = store.url.path
        let handleIdentity = chatDB.openedFileIdentity
        let handleCounter = IndexBuilder.sourceChangeCounter(of: chatDB.url)
        var snapshotHandles: [Int64: [Handle]] = [:]
        // Materialize Result rows. Same body refinement + person check the
        // INSTR path does, for safety: if the FTS match returns a row whose
        // decoded body actually doesn't contain the needle (extraordinarily
        // rare given trigram precision), we drop it.
        var partnerNameCache: [Int64: String] = [:]
        // Re-seeded from the serving snapshot at every refine pass —
        // `handles(forChat:)` finds every result chat there and never
        // re-queries the live connection.
        var chatHandlesCache: [Int64: [Handle]] = [:]

        // Swift-side refinement of one candidate fetch — called again on
        // the unbounded re-fetch below, INSIDE the same transaction.
        func refine(_ rows: [Row]) throws -> [MessageSearch.Result] {
        chatHandlesCache = snapshotHandles
        var results: [MessageSearch.Result] = []
        results.reserveCapacity(min(rows.count, 256))

        for (rowIndex, row) in rows.enumerated() {
            // Cooperative cancellation: hydration (attributedBody decode per
            // row) is the expensive half of a search. When the live-typing
            // path supersedes this search, stop wasting CPU mid-loop instead
            // of finishing a result set nobody will look at.
            if rowIndex % 256 == 255 { try Task.checkCancellation() }
            // Defensive optional reads — every column that COULD return
            // NULL is decoded as optional and skipped if missing, instead
            // of force-decoding and crashing the app. Bug history: we
            // shipped force-decodes that crashed on any row where
            // meta.chat_id was NULL (the column is nullable in the
            // schema). Same defensive treatment for date/rowid: schemas
            // and joins SHOULD make them non-NULL, but a corrupted
            // index file or a mid-build read could violate that
            // invariant and we'd rather skip a row than crash.
            guard let rawDate: Int64 = row["date"],
                  let msgRowID: Int64 = row["msg_rowid"],
                  let chatID: Int64 = row["chat_id"] else {
                continue
            }
            let date = MessageDate.date(fromRaw: rawDate)
            let isFromMe: Bool = (row["is_from_me"] as Int? ?? 0) == 1
            // The mirror stores the DECODED body — read it straight off the
            // row instead of typedstream-decoding m.attributedBody (which
            // used to dominate hydration time).
            let body: String = row["body"] ?? ""

            if !phraseAST.isEmpty {
                // Refine the FTS5 trigram recall with the AST's
                // word-boundary / substring / regex semantics. Trigram
                // recall is byte-substring; without this step a search
                // for `the` (bare, word-boundary by default) would
                // include "father", "other", etc.
                if !phraseAST.matches(body: body, caseSensitive: caseSensitive) {
                    continue
                }
            }

            // chatID + msgRowID + rawDate already extracted above in the
            // guard at the top of the loop body. Read the rest as
            // optional and let them flow through nil-tolerant downstream
            // helpers (Message + partnerName).
            let senderHandle: String? = row["sender_handle"]
            let chatStyle: Int? = row["chat_style"]
            let chatDisplayName: String? = row["chat_display_name"]
            let messageGUID: String? = row["guid"]
            let chatGUID: String? = row["chat_guid"]

            if let person {
                let participantHandles: [Handle]
                if isFromMe {
                    participantHandles = self.handles(forChat: chatID, cache: &chatHandlesCache)
                } else {
                    participantHandles = senderHandle.map { [Handle(raw: $0)] } ?? []
                }
                let matches = participantHandles.contains { person.handles.contains($0) }
                if !matches { continue }
            }

            let message = Message(
                id: msgRowID,
                guid: messageGUID,
                date: date,
                isFromMe: isFromMe,
                chatRowID: chatID,
                senderHandle: senderHandle,
                chatStyle: chatStyle,
                chatDisplayName: chatDisplayName,
                body: body,
                associatedMessageType: row["associated_message_type"] as Int? ?? 0
            )

            let partner = partnerName(
                forChat: chatID,
                style: chatStyle,
                displayName: chatDisplayName,
                cache: &partnerNameCache,
                handlesCache: &chatHandlesCache
            )

            let sender: String
            let senderAvatar: Data?
            if isFromMe {
                sender = "You"
                senderAvatar = nil
            } else if let raw = senderHandle {
                sender = contacts.name(forRawHandle: raw)
                senderAvatar = contacts.avatarData(forRawHandle: raw)
            } else {
                sender = "(unknown)"
                senderAvatar = nil
            }

            results.append(MessageSearch.Result(
                message: message,
                partnerName: partner,
                senderName: sender,
                chatGUID: chatGUID,
                senderAvatar: senderAvatar,
                pageCursor: MessageSearch.PageCursor(rawDate: rawDate, rowID: msgRowID)
            ))
            // Enough MATCHES — stop hydrating candidates.
            if let limit, results.count >= limit { break }
        }
        return results
        }

        var mirrorTrusted = true
        var results: [MessageSearch.Result] = []
        do {
            try chatDB.dbQueue.writeWithoutTransaction { db in
                try db.execute(
                    sql: "ATTACH DATABASE ? AS idx",
                    arguments: [indexPath]
                )
                defer { try? db.execute(sql: "DETACH DATABASE idx") }
                // Identity gate INSIDE the same transaction as the SELECT:
                // SQLite gives one snapshot across main + attached schemas,
                // so the verdict is about exactly the rows served — a
                // replacement landing after the view model's freshness
                // check (or between any two statements here) cannot splice
                // old mirror bodies onto new chat membership. ATTACH/DETACH
                // must stay OUTSIDE the transaction (SQLite forbids them
                // inside one).
                try db.inTransaction(.deferred) {
                    guard try IndexStore.verifyAttachedSourceIdentity(
                        db, handleIdentity: handleIdentity,
                        handleChangeCounter: handleCounter
                    ) else {
                        mirrorTrusted = false
                        return .commit
                    }
                    // Whole-mirror edit-stamp parity, same snapshot: the
                    // per-row clause below only keeps stale bodies from
                    // being served — an edit that makes a row NEWLY match
                    // has no mirror FTS text to find, so a ready mirror
                    // returned zero while the source held the match (Codex
                    // round 11 finding 16). Lagging the live max stamp
                    // means this query must come from the source.
                    guard try store.attachedEditStampCurrent(
                        db,
                        liveStampExpr: IndexBuilder.editStampExpr(chatDB.editStampColumns)
                    ) else {
                        mirrorTrusted = false
                        return .commit
                    }
                    func fetchPass(_ cap: Int?, prefix: String = "") throws -> [Row] {
                        var passSQL = "\(selectSQL)\n\(prefix)\n\(orderBy)"
                        var passArgs = args
                        if let cap {
                            passSQL += "\nLIMIT ?"
                            passArgs.append(cap)
                        }
                        let fetched = try Row.fetchAll(
                            db, sql: passSQL, arguments: StatementArguments(passArgs)
                        )
                        // Participant handles for every result chat, read
                        // in the SAME snapshot as the messages: the
                        // `person` filter and partner-name labels depend
                        // on them, and a chat whose membership changes
                        // right after this transaction must not relabel or
                        // re-scope rows served under the old membership.
                        let chatIDs = Set(fetched.compactMap { $0["chat_id"] as Int64? })
                        for chatID in chatIDs where snapshotHandles[chatID] == nil {
                            let raws = try String.fetchAll(db, sql: """
                                SELECT h.id
                                FROM chat_handle_join chj
                                JOIN handle h ON h.ROWID = chj.handle_id
                                WHERE chj.chat_id = ?
                                """, arguments: [chatID])
                            snapshotHandles[chatID] = raws.map { Handle(raw: $0) }
                        }
                        return fetched
                    }
                    // A common term can match hundreds of thousands of rows.
                    // Try a bounded prefix in exact cursor order before sorting
                    // all matches. The rowid envelope lets FTS skip postings;
                    // the IN check handles imports arriving out of date order.
                    // Only a full refined page proves we can stop here.
                    if usingFTS, let limit, (1...500).contains(limit) {
                        let direction = order == .ascending ? "ASC" : "DESC"
                        let comparison = order == .ascending ? ">" : "<"
                        var boundary = ""
                        if let cursor {
                            boundary = "WHERE (date, rowid) \(comparison) (\(cursor.rawDate), \(cursor.rowID))"
                        }
                        let prefix = """
                            SELECT rowid FROM idx.message_meta INDEXED BY idx_meta_date
                            \(boundary) ORDER BY date \(direction), rowid \(direction) LIMIT 8192
                            """
                        if let bounds = try Row.fetchOne(db, sql: """
                            SELECT MIN(rowid) AS lo, MAX(rowid) AS hi FROM (\(prefix))
                            """), let lo: Int64 = bounds["lo"], let hi: Int64 = bounds["hi"] {
                            let first = try fetchPass(limit + limit / 4, prefix: """
                                AND messages_fts.rowid BETWEEN \(lo) AND \(hi)
                                AND meta.rowid IN (\(prefix))
                                """)
                            if first.count >= limit {
                                results = try refine(first)
                                if results.count == limit {
                                    try inSnapshot?(db, first.compactMap { $0["date"] as Int64? })
                                    return .commit
                                }
                            }
                        }
                    }
                    var rows = try fetchPass(candidateLimit)
                    results = try refine(rows)
                    if let limit, let candidateLimit,
                       results.count < limit, rows.count >= candidateLimit {
                        rows = try fetchPass(nil)
                        results = try refine(rows)
                        if results.count > limit {
                            results.removeLast(results.count - limit)
                        }
                    }
                    // Continuity probe, INSIDE the serving transaction —
                    // `db` is the SOURCE connection (main schema) with the
                    // mirror attached, one snapshot across both — and
                    // after the LAST fetch, so it describes the rows
                    // actually served (rescan included).
                    try inSnapshot?(db, rows.compactMap { $0["date"] as Int64? })
                    return .commit
                }
            }
        } catch let dbError as DatabaseError
            where dbError.resultCode == .SQLITE_BUSY || dbError.resultCode == .SQLITE_LOCKED {
            // The mirror file is mid-write (builder batch holding the
            // rollback-journal lock past the busy timeout). The SOURCE is
            // perfectly readable — don't surface an error for a query the
            // INSTR path can serve.
            mirrorTrusted = false
        }
        if !mirrorTrusted {
            // The mirror does not match this connection's source snapshot
            // (mid-rebuild, behind, or the source changed under us) or is
            // too contended to read. Serve from the source directly — same
            // results contract, no mirror rows.
            let fallback = MessageSearch(database: chatDB, contacts: contacts)
            // Forward the page cursor: this fallback serves CONTINUATIONS
            // too, and resuming from page one would re-fetch rows the VM
            // dedupes away — a mid-pagination gate refusal (ordinary append
            // between preflight and ATTACH) would otherwise end the scroll
            // early with rows missing.
            return try fallback.search(
                phrase: phrase, person: person, dateRange: dateRange,
                dateLowerNanos: dateLowerNanos, dateUpperNanos: dateUpperNanos,
                limit: limit, now: now, caseSensitive: caseSensitive,
                order: order, after: cursor, inSnapshot: inSnapshot
            )
        }


        // Splice in reactions + types — same batched approach as MessageSearch.search.
        let guids = results.compactMap { $0.message.guid }
        let reactionMap: [String: [Reaction]]
        let typeMap: [String: MessageType]
        if guids.isEmpty {
            reactionMap = [:]
            typeMap = [:]
        } else {
            reactionMap = (try? ReactionLoader.reactions(
                forTargetGUIDs: guids,
                database: chatDB,
                contacts: contacts
            )) ?? [:]
            typeMap = (try? AttachmentLoader.types(
                forMessageGUIDs: guids,
                database: chatDB
            )) ?? [:]
        }
        if !reactionMap.isEmpty || !typeMap.isEmpty {
            results = results.map { r in
                let guid = r.message.guid
                let rxns = guid.flatMap { reactionMap[$0] } ?? []
                let kind = guid.flatMap { typeMap[$0] } ?? .text
                if rxns.isEmpty && kind == .text { return r }
                return MessageSearch.Result(
                    message: r.message,
                    partnerName: r.partnerName,
                    senderName: r.senderName,
                    chatGUID: r.chatGUID,
                    reactions: rxns,
                    senderAvatar: r.senderAvatar,
                    messageType: kind,
                    pageCursor: r.pageCursor
                )
            }
        }

        return results
    }

    // MARK: - SQL aggregate count (Perf Pass C, Codex #4 step ②)

    /// Count matching messages against the FTS5 mirror with a true SQL
    /// `COUNT(*)` — without materializing or body-decoding any rows.
    ///
    /// Same parity contract as `MessageSearch.aggregateCount`: a `COUNT(*)` is
    /// only byte-for-byte equal to `search(...).count` when NO Swift-side body
    /// refinement runs — i.e. the parsed phrase AST is empty (filter-only query)
    /// and no `person` filter is supplied. In that case the FTS query omits the
    /// MATCH entirely (`matchSQL = "1"`) and every metadata row becomes a Result,
    /// so the count is exact. Returns `nil` (= "fall back to materialized
    /// search") otherwise, including the regex / short-term cases the search
    /// path delegates to INSTR anyway.
    public func aggregateCount(
        phrase: String,
        person: Contact? = nil,
        dateRange: ClosedRange<Date>? = nil,
        dateLowerNanos: Int64? = nil,
        dateUpperNanos: Int64? = nil,
        now: Date = Date(),
        caseSensitive: Bool = false
    ) throws -> Int? {
        guard person == nil else { return nil }

        let parsed = MessageSearch.parseQuery(phrase, contacts: contacts, now: now)
        let phraseAST = try PhraseQuery.parse(parsed.freeText, caseSensitive: caseSensitive)
        // Filter-only is the sole aggregable shape (no body refinement). A
        // non-empty AST — even an all-substring one — would be refined Swift-side
        // in `search`, so a COUNT would diverge: bail to the materialized path.
        guard phraseAST.isEmpty else { return nil }

        if parsed.dateConstraintIsEmpty { return 0 }
        let combinedConstraint = MessageSearch.intersectConstraint(dateRange, parsed.dateRange)
        if case .empty = combinedConstraint { return 0 }
        let combinedRange: ClosedRange<Date>?
        switch combinedConstraint {
        case .unbounded: combinedRange = nil
        case .range(let r): combinedRange = r
        case .empty: combinedRange = nil  // unreachable due to early return
        }

        // Same filter clauses + arg order as `search()` (the filter-only path,
        // where `matchSQL` is "1" and the FROM is meta-only). COUNT(*) over the
        // identical predicate.
        let (chatSQL, chatArgs) = MessageSearch.chatClause(parsed.chatFilters, contacts: contacts)
        let (chatIDSQL, chatIDArgs) = MessageSearch.chatRowIDClause(parsed.chatRowIDFilters)
        let (fromSQL, fromArgs) = MessageSearch.fromClause(parsed.fromFilters, contacts: contacts)
        let (toSQL, toArgs)     = MessageSearch.toClause(parsed.toFilters, contacts: contacts)
        let (withSQL, withArgs) = MessageSearch.withClause(parsed.withFilters, contacts: contacts)
        let (reactionsSQL, reactionsArgs) = MessageSearch.reactionsClause(parsed.reactionFilters)
        let typeSQL = MessageSearch.typeClause(parsed.typeFilters)
        let (exactLo, exactHi) = MessageSearch.exactBounds(
            for: combinedConstraint,
            parsedLower: parsed.exactNanoLower, parsedUpper: parsed.exactNanoUpper,
            rangeLowerNanos: dateLowerNanos, rangeUpperNanos: dateUpperNanos)
        let (metaDateSQL, metaDateArgs) = Self.metaDateClause(
            combinedRange, exactLowerNanos: exactLo, exactUpperNanos: exactHi)
        let (exactSQL, exactArgs) = MessageSearch.exactInstantClause(
            dateColumn: "meta.date",
            lowerNanos: exactLo, upperNanos: exactHi)

        // Same per-row identity condition as `search` (GUID, with the
        // immutable composite as the GUID-less fallback) — a count must not
        // include mirror rows that no longer describe the source row at
        // their ROWID.
        let sql = """
            SELECT COUNT(*) AS c
            FROM idx.message_meta meta
            JOIN chat_message_join cmj ON cmj.message_id = meta.rowid
            JOIN chat ch ON ch.ROWID = cmj.chat_id
            LEFT JOIN handle h ON h.ROWID = meta.handle_id
            JOIN message m ON m.ROWID = meta.rowid
                AND m.guid IS meta.guid
                AND (meta.guid IS NOT NULL
                     OR (m.date IS meta.date
                         AND m.is_from_me IS meta.is_from_me
                         AND m.handle_id IS meta.handle_id
                         AND m.associated_message_type IS meta.associated_message_type))
            WHERE 1
              AND meta.associated_message_type = 0
              \(metaDateSQL)
              \(exactSQL)
              \(chatSQL)
              \(chatIDSQL)
              \(fromSQL)
              \(toSQL)
              \(withSQL)
              \(reactionsSQL)
              \(typeSQL)
              \(editStampParityClause())
            """

        var args: [DatabaseValueConvertible] = metaDateArgs
        args.append(contentsOf: exactArgs)
        args.append(contentsOf: chatArgs)
        args.append(contentsOf: chatIDArgs)
        args.append(contentsOf: fromArgs)
        args.append(contentsOf: toArgs)
        args.append(contentsOf: withArgs)
        args.append(contentsOf: reactionsArgs)

        let indexPath = store.url.path
        let handleIdentity = chatDB.openedFileIdentity
        let handleCounter = IndexBuilder.sourceChangeCounter(of: chatDB.url)
        do {
            return try chatDB.dbQueue.writeWithoutTransaction { db in
                try db.execute(sql: "ATTACH DATABASE ? AS idx", arguments: [indexPath])
                defer { try? db.execute(sql: "DETACH DATABASE idx") }
                // Same in-transaction identity gate as `search` — a count
                // that joins mirror rows to source chats across a
                // replacement would be just as wrong as served rows. `nil`
                // = "fall back to a source-side count or the materialized
                // path".
                var count: Int?
                try db.inTransaction(.deferred) {
                    guard try IndexStore.verifyAttachedSourceIdentity(
                        db, handleIdentity: handleIdentity,
                        handleChangeCounter: handleCounter
                    ) else {
                        count = nil
                        return .commit
                    }
                    // Same whole-mirror edit-stamp parity as `search`: an
                    // edit the mirror has not re-ingested can change the
                    // true count (a newly matching row has no mirror text).
                    guard try store.attachedEditStampCurrent(
                        db,
                        liveStampExpr: IndexBuilder.editStampExpr(chatDB.editStampColumns)
                    ) else {
                        count = nil
                        return .commit
                    }
                    count = try Int.fetchOne(
                        db, sql: sql, arguments: StatementArguments(args)
                    ) ?? 0
                    return .commit
                }
                return count
            }
        } catch let dbError as DatabaseError
            where dbError.resultCode == .SQLITE_BUSY || dbError.resultCode == .SQLITE_LOCKED {
            // Mirror contention (mid-write builder batch): the caller's
            // source-side fallback can still count.
            return nil
        }
    }

    // MARK: - Helpers

    /// Quote a needle so FTS5 trigram MATCH treats it as a literal substring.
    /// Doubles internal `"` to escape per the FTS5 syntax (the same rule
    /// SQLite identifiers follow).
    static func quoteNeedleForFTS5(_ needle: String) -> String {
        let escaped = needle.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(escaped)\""
    }

    /// Translate the AST into an FTS5 MATCH expression.
    ///
    /// Mapping:
    ///   - Each `.term(_, _)` leaf becomes a quoted phrase (substring under
    ///     trigram). Word-boundary semantics aren't representable here;
    ///     we get the broader substring match and the Swift refiner
    ///     narrows it.
    ///   - Groups (OR within) translate to `(a OR b)` parenthesized.
    ///   - Top-level AND-of-groups joins with ` AND ` (FTS5 keyword).
    ///
    /// Returns nil if the AST is empty OR contains no representable
    /// leaves (e.g. all regex — caller falls back upstream).
    /// Coarse SQL prefilter for mirror scans: per AST group, OR the term
    /// needles as case-insensitive `instr` substring checks; AND across
    /// groups. Groups containing any non-term needle (regex) contribute no
    /// conjunct — their rows pass through to the Swift refinement, keeping
    /// the prefilter a strict recall superset of the AST.
    static func instrPrefilter(from ast: PhraseQuery) -> (String, [DatabaseValueConvertible]) {
        var conjuncts: [String] = []
        var args: [DatabaseValueConvertible] = []
        for g in ast.groups {
            var ors: [String] = []
            var groupArgs: [DatabaseValueConvertible] = []
            var expressible = true
            for n in g.needles {
                guard case .term(let t, _) = n, !t.isEmpty else {
                    expressible = false
                    break
                }
                ors.append("instr(lower(messages_fts.body), ?) > 0")
                groupArgs.append(t.lowercased())
            }
            guard expressible, !ors.isEmpty else { continue }
            conjuncts.append("(" + ors.joined(separator: " OR ") + ")")
            args.append(contentsOf: groupArgs)
        }
        guard !conjuncts.isEmpty else { return ("1", []) }
        return (conjuncts.joined(separator: " AND "), args)
    }

    static func buildFTS5Expression(from ast: PhraseQuery) -> String? {
        if ast.isEmpty { return nil }
        var groupExprs: [String] = []
        for g in ast.groups {
            var ors: [String] = []
            for n in g.needles {
                guard case .term(let t, _) = n, !t.isEmpty else { continue }
                ors.append(quoteNeedleForFTS5(t))
            }
            if ors.isEmpty { continue }
            if ors.count == 1 {
                groupExprs.append(ors[0])
            } else {
                groupExprs.append("(" + ors.joined(separator: " OR ") + ")")
            }
        }
        if groupExprs.isEmpty { return nil }
        return groupExprs.joined(separator: " AND ")
    }

    /// Date clause against `message_meta.date`. Same ns/seconds disambiguation
    /// as `MessageSearch.dateClause` but written against the indexed column
    /// on the mirror side — much faster than the join target.
    ///
    /// MUST stay in lockstep with `MessageSearch.dateClause`: half-open
    /// `>= lo AND < hi`, where the range's upper bound is the EXCLUSIVE end
    /// instant by convention (DateExpression.swift). This clause previously
    /// used inclusive `BETWEEN`, so on THIS engine a message at exactly
    /// local midnight matched both `on:yesterday` and `on:today` — and the
    /// two engines disagreed about every range's final instant (codex P2,
    /// 2026-12-08).
    static func metaDateClause(
        _ range: ClosedRange<Date>?,
        exactLowerNanos: Int64? = nil,
        exactUpperNanos: Int64? = nil
    ) -> (String, [DatabaseValueConvertible]) {
        guard let range else { return ("", []) }
        // Exact cutoffs override the rounded conversion — see
        // `MessageSearch.dateClause` (codex round-12 P2).
        let loNS = exactLowerNanos ?? MessageDate.nanosecondsSinceMacEpoch(from: range.lowerBound)
        let hiNS = exactUpperNanos ?? MessageDate.nanosecondsSinceMacEpoch(from: range.upperBound)
        let loS: DatabaseValueConvertible = exactLowerNanos.map { MessageSearch.exactCeilSeconds($0) }
            ?? MessageDate.secondsSinceMacEpoch(from: range.lowerBound)
        let hiS: DatabaseValueConvertible = exactUpperNanos.map { MessageSearch.exactCeilSeconds($0) }
            ?? MessageDate.secondsSinceMacEpoch(from: range.upperBound)
        let sql = """
            AND (
                  (meta.date > 1000000000000 AND meta.date >= ? AND meta.date < ?)
               OR (meta.date <= 1000000000000 AND meta.date >= ? AND meta.date < ?)
            )
            """
        return (sql, [loNS, hiNS, loS, hiS])
    }

    /// Partner-name resolution (copied/adapted from `MessageSearch`).
    private func partnerName(
        forChat chatID: Int64,
        style: Int?,
        displayName: String?,
        cache: inout [Int64: String],
        handlesCache: inout [Int64: [Handle]]
    ) -> String {
        if let cached = cache[chatID] { return cached }
        let label: String
        if let displayName, !displayName.isEmpty {
            // UI renders a person.3 SF Symbol from chatStyle == 43; no
            // need for an ASCII "[group] " text prefix anymore. Keeps the
            // FTSSearcher path identical to MessageSearch for parity.
            label = displayName
        } else if style == 43 {
            let hs = self.handles(forChat: chatID, cache: &handlesCache)
            let names = hs.map { contacts.byHandle[$0]?.displayName ?? $0.raw }
            let preview = names.prefix(4).joined(separator: ", ")
            let suffix = names.count > 4 ? " +\(names.count - 4)" : ""
            label = preview + suffix
        } else {
            let hs = self.handles(forChat: chatID, cache: &handlesCache)
            if let first = hs.first {
                label = contacts.byHandle[first]?.displayName ?? first.raw
            } else {
                label = "(unknown)"
            }
        }
        cache[chatID] = label
        return label
    }

    private func handles(forChat chatID: Int64, cache: inout [Int64: [Handle]]) -> [Handle] {
        if let cached = cache[chatID] { return cached }
        let rows: [String] = (try? chatDB.dbQueue.read { db in
            try String.fetchAll(db, sql: """
                SELECT h.id
                FROM chat_handle_join chj
                JOIN handle h ON h.ROWID = chj.handle_id
                WHERE chj.chat_id = ?
                """, arguments: [chatID])
        }) ?? []
        let hs = rows.map { Handle(raw: $0) }
        cache[chatID] = hs
        return hs
    }
}
