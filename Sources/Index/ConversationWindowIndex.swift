//
//  ConversationWindowIndex.swift
//  Hourglass
//
//  Generic, low-memory semantic retrieval over short iMessage exchanges.
//  Needle2 chooses a typed scope; this file searches the corpus. It combines:
//    - exact and expanded FTS5 recall,
//    - compact sign-bit ANN shortlisting plus exact Float16 cosine reranking,
//    - reciprocal-rank fusion,
//    - exact chat/date/sender constraints through window metadata.
//
//  The embedding backend is Apple's system `NLEmbedding`. No model is bundled,
//  downloaded by Hourglass, or kept in RAM with the message corpus.
//

import Foundation
import GRDB
import NaturalLanguage

// MARK: - Semantic text encoder

protocol SemanticTextEncoding: Sendable {
    var dimension: Int { get }
    func vector(for text: String) -> [Float]?
    func expandedTerms(for text: String, neighborsPerTerm: Int) -> [String]
}

/// Mean-pools Apple's local 300-dimensional English word vectors. The output
/// is L2-normalized, so cosine similarity is a dot product. `NLEmbedding` is a
/// system-owned immutable model; this wrapper is instantiated per indexing or
/// query operation rather than shared as app-global state.
final class AppleWordSemanticEncoder: @unchecked Sendable, SemanticTextEncoding {
    private let embedding: NLEmbedding?
    let dimension: Int
    private let cacheLock = NSLock()
    private var tokenCache: [String: [Float]] = [:]
    private var missingTokens = Set<String>()
    private var cacheOrder: [String] = []
    private let maximumCachedTokens = 4_096

    init(language: NLLanguage = .english) {
        let value = NLEmbedding.wordEmbedding(for: language)
        self.embedding = value
        self.dimension = value?.dimension ?? 0
    }

    func vector(for text: String) -> [Float]? {
        guard embedding != nil, dimension > 0 else { return nil }
        let tokens = Self.contentTokens(in: text)
        guard !tokens.isEmpty else { return nil }

        var sum = [Float](repeating: 0, count: dimension)
        var weightTotal: Float = 0
        var counts: [String: Int] = [:]
        for token in tokens { counts[token, default: 0] += 1 }

        for (token, count) in counts {
            guard let values = vectorForToken(token), values.count == dimension else { continue }
            // Sublinear term frequency prevents a repeated filler word from
            // owning an entire rapid-fire conversation window.
            let weight = Float(1.0 + log(Double(count)))
            for index in values.indices { sum[index] += Float(values[index]) * weight }
            weightTotal += weight
        }
        guard weightTotal > 0 else { return nil }
        let inverseWeight = 1 / weightTotal
        for index in sum.indices { sum[index] *= inverseWeight }
        return Self.normalized(sum)
    }

    func expandedTerms(for text: String, neighborsPerTerm: Int = 5) -> [String] {
        let original = Self.contentTokens(in: text)
        guard let embedding else { return Self.uniqued(original) }
        var terms: [String] = []
        for token in original {
            terms.append(token)
            guard token.count >= 3 else { continue }
            for (neighbor, distance) in embedding.neighbors(
                for: token,
                maximumCount: max(0, neighborsPerTerm)
            ) {
                // Apple's API reports distance (lower is closer). Farther
                // neighbors are often merely distributionally related—e.g.
                // `planning` → `assisting`—and create topic drift in FTS.
                guard distance <= 0.985 else { continue }
                let normalized = Self.normalizedToken(neighbor)
                guard normalized.count >= 3,
                      normalized.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) || $0 == "'" })
                else { continue }
                terms.append(normalized)
            }
        }
        return Self.uniqued(terms)
    }

    private func vectorForToken(_ token: String) -> [Float]? {
        cacheLock.lock()
        if let cached = tokenCache[token] {
            cacheLock.unlock()
            return cached
        }
        if missingTokens.contains(token) {
            cacheLock.unlock()
            return nil
        }
        cacheLock.unlock()

        guard let values = embedding?.vector(for: token), values.count == dimension else {
            cacheLock.lock()
            missingTokens.insert(token)
            cacheLock.unlock()
            return nil
        }
        let vector = values.map(Float.init)
        cacheLock.lock()
        tokenCache[token] = vector
        cacheOrder.append(token)
        if cacheOrder.count > maximumCachedTokens {
            let evicted = cacheOrder.removeFirst()
            tokenCache.removeValue(forKey: evicted)
        }
        cacheLock.unlock()
        return vector
    }

    static func similarity(_ lhs: [Float], _ rhs: [Float]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return -1 }
        var dot: Float = 0
        for index in lhs.indices { dot += lhs[index] * rhs[index] }
        return Double(dot)
    }

    private static func normalized(_ values: [Float]) -> [Float]? {
        var squared: Float = 0
        for value in values { squared += value * value }
        guard squared > 0 else { return nil }
        let inverse = 1 / sqrt(squared)
        return values.map { $0 * inverse }
    }

    static func contentTokens(in text: String) -> [String] {
        PhraseQuery.foldTypography(text)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map(String.init)
            .map(normalizedToken)
            .filter { token in
                token.count >= 2
                    && !stopwords.contains(token)
                    && token.rangeOfCharacter(from: .letters) != nil
            }
    }

    private static func normalizedToken(_ token: String) -> String {
        token.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "'"))
    }

    private static func uniqued(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static let stopwords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "been", "but", "by",
        "did", "do", "does", "for", "from", "had", "has", "have", "he",
        "her", "hers", "him", "his", "how", "i", "if", "in", "into", "is",
        "it", "its", "me", "my", "of", "on", "or", "our", "ours", "she",
        "that", "the", "their", "them", "they", "this", "to", "us", "was",
        "we", "were", "what", "when", "where", "which", "who", "why", "will",
        "with", "would", "you", "your", "yours", "message", "messages", "text",
        "texts", "find", "show", "said", "say", "sent", "send"
    ]
}

enum SemanticVectorCodec {
    static func encode(_ vector: [Float]) -> Data {
        let half = vector.map(Float16.init)
        return half.withUnsafeBytes { Data($0) }
    }

    static func decode(_ data: Data, dimensions: Int) -> [Float]? {
        guard dimensions > 0, data.count == dimensions * MemoryLayout<Float16>.size else { return nil }
        return data.withUnsafeBytes { rawBuffer in
            let values = rawBuffer.bindMemory(to: Float16.self)
            guard values.count == dimensions else { return nil }
            return values.map(Float.init)
        }
    }


    /// Compact cosine shortlist key: one sign bit per embedding dimension.
    /// Search streams ~38 bytes/window and Hamming-ranks a bounded shortlist,
    /// then computes exact cosine only for that shortlist. The full 300-D
    /// corpus is never decoded or held in RAM on each query.
    static func binarySignature(_ vector: [Float]) -> Data {
        var bytes = [UInt8](repeating: 0, count: (vector.count + 7) / 8)
        for (index, value) in vector.enumerated() where value >= 0 {
            bytes[index / 8] |= UInt8(1 << (index % 8))
        }
        return Data(bytes)
    }

    static func hammingDistance(_ lhs: Data, _ rhs: Data) -> Int? {
        guard lhs.count == rhs.count else { return nil }
        return zip(lhs, rhs).reduce(into: 0) { distance, pair in
            distance += (pair.0 ^ pair.1).nonzeroBitCount
        }
    }
}

/// Tiny cross-task gate that keeps opportunistic embedding work out of the
/// latency-critical path. It does not retain corpus data or cancel indexing;
/// it merely asks the utility task to wait briefly after a real search.
enum SemanticIndexWorkload {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var resumeAfter = Date.distantPast
    }

    private static let state = State()

    static func noteInteractiveSearch() {
        state.lock.lock()
        state.resumeAfter = max(state.resumeAfter, Date().addingTimeInterval(5))
        state.lock.unlock()
    }

    static func backgroundDelay() -> TimeInterval {
        state.lock.lock()
        let delay = max(0, state.resumeAfter.timeIntervalSinceNow)
        state.lock.unlock()
        return delay
    }
}

// MARK: - Window construction

enum ConversationWindowIndexer {
    static let maximumMessages = 8
    static let stride = 4
    static let maximumAdjacentGap: TimeInterval = 45 * 60
    static let maximumIndexedMessageCharacters = 2_000
    static let maximumIndexedWindowCharacters = 12_000

    /// Window-construction algorithm and checkpoint-provenance version
    /// stamped into `index_state`.
    /// 2 = grid-aligned incremental rebuild. 3 = additionally guarantees
    /// the window checkpoint's provenance: `rebuildAll` resets it inside
    /// the wipe transaction and republishes it (with this stamp) only
    /// after the final batch, so a positive checkpoint always describes a
    /// complete corpus — the invariant the targeted window catch-up in
    /// `IndexBuilder` relies on. (One interim development build stamped 2
    /// before the reset was made atomic, so a stamp of 2 cannot vouch for
    /// its checkpoint.) Stores stamped lower than the current version may
    /// hold misaligned windows, messages that belong to no window at all,
    /// or a positive checkpoint over a partially wiped corpus; incremental
    /// repair assumes a clean-equivalent baseline, so such stores get one
    /// full window rebuild from the message mirror (message FTS is
    /// untouched; dense vectors refill through the utility backfill,
    /// exactly as on first launch).
    static let algorithmVersion = 3

    struct SourceMessage: Sendable, Equatable {
        let rowid: Int64
        let body: String
        let date: Int64
        let isFromMe: Bool
        let handleID: Int64?

        var instant: Date { MessageDate.date(fromRaw: date) }
    }

    struct Window: Sendable, Equatable {
        let body: String
        let startDate: Int64
        let endDate: Int64
        let anchorRowID: Int64
        let members: [SourceMessage]
    }

    /// Pure sessionization/windowing helper, exposed to tests. Windows overlap
    /// by four turns, never cross a 45-minute break, and preserve isolated
    /// messages so short but meaningful exchanges remain searchable.
    static func makeWindows(from sortedMessages: [SourceMessage]) -> [Window] {
        guard !sortedMessages.isEmpty else { return [] }
        var output: [Window] = []
        var session: [SourceMessage] = []

        func emit(_ members: ArraySlice<SourceMessage>) {
            let materialized = Array(members)
            guard let first = materialized.first, let last = materialized.last else { return }
            let lines = materialized.compactMap { message -> String? in
                let trimmed = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                // Long pasted documents/code are searchable through normal
                // message FTS, but they make poor conversational embeddings
                // and can keyword-stuff an otherwise tiny exchange. Keep the
                // semantic window representative and strictly bounded.
                let bounded = String(trimmed.prefix(maximumIndexedMessageCharacters))
                return (message.isFromMe ? "Me: " : "Them: ") + bounded
            }
            guard !lines.isEmpty else { return }
            let body = String(
                lines.joined(separator: "\n").prefix(maximumIndexedWindowCharacters)
            )
            output.append(Window(
                body: body,
                startDate: first.date,
                endDate: last.date,
                anchorRowID: materialized[materialized.count / 2].rowid,
                members: materialized
            ))
        }

        func flushSession() {
            guard !session.isEmpty else { return }
            var start = 0
            while start < session.count {
                let end = min(session.count, start + maximumMessages)
                emit(session[start..<end])
                if end == session.count { break }
                start += stride
            }
            session.removeAll(keepingCapacity: true)
        }

        for message in sortedMessages {
            if let previous = session.last,
               message.instant.timeIntervalSince(previous.instant) > maximumAdjacentGap {
                flushSession()
            }
            session.append(message)
        }
        flushSession()
        return output
    }

    /// Rebuild every chat's windows. Message FTS remains usable throughout;
    /// `lastWindowedROWID` is advanced only after the final chat commits.
    static func rebuildAll(store: IndexStore, includeEmbeddings: Bool = false) throws -> Int64 {
        try store.dbQueue.write { db in
            try IndexStore.bumpWindowGeneration(db: db)
            try db.execute(sql: "DELETE FROM window_member")
            try db.execute(sql: "DELETE FROM window_fts")
            try db.execute(sql: "DELETE FROM conversation_window")
            // A full rebuild satisfies every outstanding repair.
            try db.execute(sql: "DELETE FROM pending_window_repair")
            // Readiness keys on the window checkpoint: a rebuild interrupted
            // after its first batch must not present a partial corpus as a
            // ready one. Reset the checkpoint in the same transaction that
            // clears the tables; it is republished, together with the
            // algorithm stamp, only after the final batch commits.
            try IndexStore.setState(db: db, key: .lastWindowedROWID, value: "0")
        }

        // A per-chat SELECT + transaction is prohibitively expensive on a
        // mature Messages database with thousands of historical chats. Walk
        // the mirror once in indexed keyset pages, retain only the unfinished
        // session at a page boundary, and persist completed windows in large
        // transactions. Memory stays bounded by one page plus one session.
        let encoder = includeEmbeddings ? AppleWordSemanticEncoder() : nil
        var total: Int64 = 0
        var key: (chatID: Int64, date: Int64, rowID: Int64)?
        var activeChatID: Int64?
        var activeSession: [SourceMessage] = []
        var pending: [ScopedWindow] = []
        pending.reserveCapacity(4_096)

        func flushSession() {
            guard let chatID = activeChatID, !activeSession.isEmpty else { return }
            pending.append(contentsOf: makeWindows(from: activeSession).map {
                ScopedWindow(chatID: chatID, window: $0)
            })
            activeSession.removeAll(keepingCapacity: true)
        }

        func persistPending() throws {
            guard !pending.isEmpty else { return }
            try store.dbQueue.write { db in
                try insert(scopedWindows: pending, db: db, encoder: encoder)
            }
            total += Int64(pending.count)
            pending.removeAll(keepingCapacity: true)
        }

        while true {
            let page = try loadSourcePage(store: store, after: key, limit: 8_000)
            guard !page.isEmpty else { break }
            for (chatID, message) in page {
                if activeChatID != chatID {
                    flushSession()
                    activeChatID = chatID
                } else if let previous = activeSession.last,
                          message.instant.timeIntervalSince(previous.instant) > maximumAdjacentGap {
                    flushSession()
                }
                activeSession.append(message)
                key = (chatID, message.date, message.rowid)
            }
            // Do not flush activeSession: the next page may continue the same
            // exchange. Persist everything that ended naturally in this page.
            try persistPending()
        }
        flushSession()
        try persistPending()

        let through = try store.lastIndexedROWID()
        try store.dbQueue.write { db in
            try IndexStore.setState(db: db, key: .lastWindowedROWID, value: String(through))
            try IndexStore.setState(db: db, key: .windowAlgorithmVersion, value: String(algorithmVersion))
        }
        return total
    }

    /// Rebuild only chats touched by an incremental message-index update.
    static func rebuildChats(
        _ chatIDs: Set<Int64>,
        store: IndexStore,
        afterRowID: Int64,
        includeEmbeddings: Bool = true
    ) throws -> Int64 {
        // One-time upgrade: windows persisted by the pre-grid-aligned
        // algorithm may be misaligned or already missing messages the old
        // tail rebuild dropped; incremental repair cannot recover that, so
        // rebuild the window index from the message mirror once.
        let stamped = (try store.state(.windowAlgorithmVersion)).flatMap(Int.init) ?? 1
        if stamped < algorithmVersion {
            return try rebuildAll(store: store)
        }
        let encoder = includeEmbeddings ? AppleWordSemanticEncoder() : nil
        var total: Int64 = 0
        for chatID in chatIDs.sorted() {
            total += try rebuildChatTail(
                chatID,
                afterRowID: afterRowID,
                store: store,
                encoder: encoder
            )
        }
        let through = try store.lastIndexedROWID()
        try store.setState(.lastWindowedROWID, value: String(through))
        return total
    }

    /// Rebuild the windows of chats whose message BODIES changed in place
    /// (edit/unsend reconciliation): the edited rows sit BELOW the window
    /// checkpoint, so the tail rebuild never revisits them, and a stale
    /// `window_fts` body keeps nominating a window by text that no longer
    /// exists (Codex round 9). Reads the just-reconciled mirror; embeddings
    /// are left to the utility backfill. Each per-chat transaction bumps
    /// the window generation, so an in-flight ranking refuses to nominate
    /// across the refresh.
    static func refreshChatsAfterEdit(
        _ chatIDs: Set<Int64>,
        store: IndexStore
    ) throws {
        guard !chatIDs.isEmpty else { return }
        for chatID in chatIDs.sorted() {
            _ = try rebuildChat(
                chatID, store: store, encoder: nil, deleteExisting: true
            )
        }
    }

    /// Fill a bounded number of nil vectors. Called by the existing utility-
    /// priority index sync loop, so semantic coverage improves incrementally
    /// without delaying first-launch lexical search.
    @discardableResult
    static func backfillEmbeddings(
        store: IndexStore,
        limit: Int = 96,
        encoder: any SemanticTextEncoding = AppleWordSemanticEncoder()
    ) throws -> Int {
        guard encoder.dimension > 0, limit > 0 else { return 0 }
        let rows: [(Int64, String)] = try store.dbQueue.read { db in
            let fetched = try Row.fetchAll(db, sql: """
                SELECT w.id AS id, f.body AS body
                FROM conversation_window w
                JOIN window_fts f ON f.rowid = w.id
                WHERE (w.embedding IS NULL AND w.embedding_dimensions >= 0)
                   OR (w.embedding IS NOT NULL AND w.embedding_hash IS NULL)
                ORDER BY w.id DESC
                LIMIT ?
            """, arguments: [limit])
            return fetched.compactMap { row in
                guard let id: Int64 = row["id"], let body: String = row["body"] else { return nil }
                return (id, body)
            }
        }
        var encoded: [(id: Int64, body: String, data: Data, signature: Data)] = []
        var failed: [(id: Int64, body: String)] = []
        for (id, body) in rows {
            let bounded = String(body.prefix(maximumIndexedWindowCharacters))
            if let vector = encoder.vector(for: bounded) {
                encoded.append((
                    id,
                    body,
                    SemanticVectorCodec.encode(vector),
                    SemanticVectorCodec.binarySignature(vector)
                ))
            } else {
                failed.append((id, body))
            }
        }
        try store.dbQueue.write { db in
            // The encode loop above runs outside the store's write lock; an
            // incremental rebuild or the one-time legacy migration can
            // delete and recreate windows meanwhile, and SQLite reuses
            // freed ids. Attach vectors (and failure markers) only while
            // the row still carries the exact body that was encoded — a
            // swapped-in window keeps embedding NULL and is picked up by a
            // later backfill pass instead.
            if !encoded.isEmpty {
                let statement = try db.makeStatement(sql: """
                    UPDATE conversation_window
                    SET embedding = ?, embedding_hash = ?, embedding_dimensions = ?
                    WHERE id = ?
                      AND EXISTS (
                          SELECT 1 FROM window_fts f
                          WHERE f.rowid = conversation_window.id AND f.body = ?
                      )
                """)
                for entry in encoded {
                    try statement.execute(arguments: [
                        entry.data, entry.signature, encoder.dimension,
                        entry.id, entry.body,
                    ])
                }
            }
            if !failed.isEmpty {
                let statement = try db.makeStatement(sql: """
                    UPDATE conversation_window
                    SET embedding_dimensions = -1
                    WHERE id = ? AND embedding IS NULL
                      AND EXISTS (
                          SELECT 1 FROM window_fts f
                          WHERE f.rowid = conversation_window.id AND f.body = ?
                      )
                """)
                for entry in failed {
                    try statement.execute(arguments: [entry.id, entry.body])
                }
            }
        }
        return rows.count
    }

    private static func rebuildChat(
        _ chatID: Int64,
        store: IndexStore,
        encoder: (any SemanticTextEncoding)?,
        deleteExisting: Bool
    ) throws -> Int64 {
        // ONE write transaction covers the mirror read AND the window
        // write. Reading in a separate transaction let a second mirror
        // writer (hourly refresh through its own store handle) commit a
        // NEWER body and finish ITS repair between this function's read and
        // write — the stale read then published windows carrying the old
        // text over the newer repair, with the pending table empty (Codex
        // round 11 finding 10). Inside one write transaction the read is
        // serialized against every other writer, so the published windows
        // always reflect the mirror state the transaction committed over.
        var windowCount: Int64 = 0
        try store.dbQueue.write { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.rowid AS rowid, f.body AS body, m.date AS date,
                       m.is_from_me AS is_from_me, m.handle_id AS handle_id
                FROM message_meta m
                JOIN messages_fts f ON f.rowid = m.rowid
                WHERE m.chat_id = ? AND m.associated_message_type = 0
                ORDER BY m.date ASC, m.rowid ASC
            """, arguments: [chatID])
            let messages: [SourceMessage] = rows.compactMap { row in
                guard let rowid: Int64 = row["rowid"],
                      let date: Int64 = row["date"] else { return nil }
                return SourceMessage(
                    rowid: rowid,
                    body: (row["body"] as String?) ?? "",
                    date: date,
                    isFromMe: ((row["is_from_me"] as Int?) ?? 0) == 1,
                    handleID: row["handle_id"]
                )
            }
            let windows = makeWindows(from: messages)
            windowCount = Int64(windows.count)
            try IndexStore.bumpWindowGeneration(db: db)
            // Retire this chat's durable repair obligation IN the rebuild's
            // own transaction: committed windows and a still-pending
            // obligation can never disagree.
            try db.execute(
                sql: "DELETE FROM pending_window_repair WHERE chat_id = ?",
                arguments: [chatID]
            )
            if deleteExisting {
                try db.execute(sql: """
                    DELETE FROM window_fts
                    WHERE rowid IN (SELECT id FROM conversation_window WHERE chat_id = ?)
                """, arguments: [chatID])
                try db.execute(sql: """
                    DELETE FROM window_member
                    WHERE window_id IN (SELECT id FROM conversation_window WHERE chat_id = ?)
                """, arguments: [chatID])
                try db.execute(sql: "DELETE FROM conversation_window WHERE chat_id = ?", arguments: [chatID])
            }

            let windowStatement = try db.makeStatement(sql: """
                INSERT INTO conversation_window(
                    chat_id, start_date, end_date, anchor_rowid, message_count,
                    has_from_me, has_from_other, embedding, embedding_hash,
                    embedding_dimensions
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
            let ftsStatement = try db.makeStatement(
                sql: "INSERT INTO window_fts(rowid, body) VALUES(?, ?)"
            )
            let memberStatement = try db.makeStatement(sql: """
                INSERT INTO window_member(window_id, message_rowid, ordinal, is_from_me, handle_id)
                VALUES (?, ?, ?, ?, ?)
            """)
            for window in windows {
                let vector = encoder?.vector(for: window.body)
                let data = vector.map(SemanticVectorCodec.encode)
                try windowStatement.execute(arguments: [
                    chatID, window.startDate, window.endDate, window.anchorRowID,
                    window.members.count,
                    window.members.contains(where: \.isFromMe) ? 1 : 0,
                    window.members.contains(where: { !$0.isFromMe }) ? 1 : 0,
                    data, vector.map(SemanticVectorCodec.binarySignature),
                    vector?.count ?? 0,
                ])
                let windowID = db.lastInsertedRowID
                try ftsStatement.execute(arguments: [windowID, window.body])
                for (ordinal, member) in window.members.enumerated() {
                    try memberStatement.execute(arguments: [
                        windowID, member.rowid, ordinal,
                        member.isFromMe ? 1 : 0, member.handleID,
                    ])
                }
            }
        }
        return windowCount
    }

    /// Rebuild the suffix affected by newly appended rows so that incremental
    /// indexing produces exactly the windows a clean rebuild would.
    ///
    /// Window starts sit on a stride grid anchored at each session's first
    /// message, so an appended message can change every window of the session
    /// it extends — and, after an out-of-order ROWID arrival, splice into or
    /// merge sessions anywhere in the chat. The previous implementation
    /// rebuilt from a fixed seven-message tail prefix: that grid was aligned
    /// to an arbitrary point, and deleting every window touching the prefix
    /// removed older overlapping windows without recreating them, silently
    /// dropping their earlier members from semantic search (Codex P1 #1).
    ///
    /// We instead re-window from the start of the session containing the
    /// earliest new message (all new rows sort at or after it in the raw
    /// `(date, rowid)` keyset order shared by every build path, so that
    /// boundary is a session start of both the old and the merged timeline),
    /// then replace only from the earliest affected grid slot: a window slot
    /// whose full span ends strictly before the first new message's session
    /// position holds the same eight messages in the old and clean builds
    /// and is kept in place, preserving its row id and backfilled embedding.
    /// Everything from that slot onward — including any later session the
    /// new rows spliced into — is deleted and recreated to match the clean
    /// build exactly. Cost for the ordinary tail append stays proportional
    /// to the new messages plus one window span, not to the chat.
    private static func rebuildChatTail(
        _ chatID: Int64,
        afterRowID: Int64,
        store: IndexStore,
        encoder: (any SemanticTextEncoding)?
    ) throws -> Int64 {
        let firstNew = try loadSourceMessages(
            store: store,
            sql: """
                SELECT m.rowid AS rowid, f.body AS body, m.date AS date,
                       m.is_from_me AS is_from_me, m.handle_id AS handle_id
                FROM message_meta m
                JOIN messages_fts f ON f.rowid = m.rowid
                WHERE m.chat_id = ? AND m.associated_message_type = 0 AND m.rowid > ?
                ORDER BY m.date ASC, m.rowid ASC
                LIMIT 1
            """,
            arguments: [chatID, afterRowID]
        ).first
        guard let firstNew else { return 0 }

        // Walk back (metadata only — bodies are loaded later and only for
        // affected slots) to the session start preceding the earliest new
        // message, counting its in-session predecessors. Row-value seeks
        // use `idx_meta_window_order` directly. Only the few predecessors
        // nearest the new message can anchor the earliest affected slot, so
        // only those are retained.
        var sessionStart = MessageKey(rowid: firstNew.rowid, date: firstNew.date)
        var boundaryPredecessor: MessageKey?
        var prefixCount = 0
        var nearestPrefix: [MessageKey] = []   // descending from firstNew
        walk: while true {
            let page = try loadMessageKeys(
                store: store,
                sql: """
                    SELECT m.rowid AS rowid, m.date AS date
                    FROM message_meta m
                    JOIN messages_fts f ON f.rowid = m.rowid
                    WHERE m.associated_message_type = 0 AND m.chat_id = ?
                      AND (m.date, m.rowid) < (?, ?)
                    ORDER BY m.date DESC, m.rowid DESC
                    LIMIT 256
                """,
                arguments: [chatID, sessionStart.date, sessionStart.rowid]
            )
            if page.isEmpty { break }
            for key in page {
                if sessionStart.instant.timeIntervalSince(key.instant) > maximumAdjacentGap {
                    boundaryPredecessor = key
                    break walk
                }
                sessionStart = key
                prefixCount += 1
                if nearestPrefix.count < maximumMessages {
                    nearestPrefix.append(key)
                }
            }
        }

        // Mixed second/nanosecond chats put raw keyset order at odds with
        // chronology: a newly arrived row can land raw-between two messages
        // that were adjacent when their window was built, so a persisted
        // window may cross the session boundary just discovered — it would
        // be neither kept intact nor recreated. Window members are raw-
        // contiguous runs, so any crossing window necessarily contains the
        // boundary's immediate predecessor; probing just that message keeps
        // this check proportional to the few windows containing one row,
        // not to the chat. Same-format timelines can never produce a
        // crossing (an in-between arrival only shrinks gaps), so this is
        // pure damage recovery: rebuild the chat's windows outright.
        if let predecessor = boundaryPredecessor {
            let crossing = try store.dbQueue.read { db in
                try Bool.fetchOne(db, sql: """
                    SELECT EXISTS (
                        SELECT 1
                        FROM window_member wmp
                        JOIN conversation_window cw ON cw.id = wmp.window_id
                        WHERE wmp.message_rowid = ?
                          AND cw.chat_id = ?
                          AND EXISTS (
                              SELECT 1
                              FROM window_member wm
                              JOIN message_meta mm ON mm.rowid = wm.message_rowid
                              WHERE wm.window_id = wmp.window_id
                                AND (mm.date, mm.rowid) >= (?, ?)
                          )
                    )
                """, arguments: [
                    predecessor.rowid, chatID,
                    sessionStart.date, sessionStart.rowid,
                ]) ?? false
            }
            if crossing {
                return try rebuildChat(chatID, store: store, encoder: encoder, deleteExisting: true)
            }
        }

        // Earliest affected grid slot. The session's windows start at
        // positions 0, stride, 2·stride, … relative to the session start;
        // the first new message sits at position `prefixCount`. A slot `s`
        // still holds exactly the same messages after the splice iff its
        // full span ends at or before that position (`s + maximumMessages
        // <= prefixCount`); the smallest changed slot is the first multiple
        // of `stride` greater than `prefixCount - maximumMessages`, which
        // is always within `maximumMessages` positions of the new message.
        let slotStart = max(0, (prefixCount - (maximumMessages - stride)) / stride) * stride
        let affectedFrom = slotStart == prefixCount
            ? MessageKey(rowid: firstNew.rowid, date: firstNew.date)
            : nearestPrefix[prefixCount - 1 - slotStart]

        // Bodies only from the earliest affected slot through the chat tail,
        // old and new rows interleaved in the exact order a clean rebuild
        // sees them. The slot sits on the session's stride grid, so
        // windowing this suffix reproduces precisely the clean build's
        // windows from that slot onward (later sessions included); slots
        // before it keep their rows, ids, and backfilled embeddings.
        //
        // Read INSIDE the write transaction, like `rebuildChat`: a body
        // read in an earlier transaction can predate a concurrent writer's
        // newer commit, and this write would then publish windows carrying
        // the older text over that writer's finished repair (Codex round 11
        // finding 10). The boundary walk above is structural (dates/rowids
        // only, which body re-ingests never change); the TEXT must be
        // current at commit time.
        var windowCount: Int64 = 0
        try store.dbQueue.write { db in
            let sourceRows = try Row.fetchAll(db, sql: """
                SELECT m.rowid AS rowid, f.body AS body, m.date AS date,
                       m.is_from_me AS is_from_me, m.handle_id AS handle_id
                FROM message_meta m
                JOIN messages_fts f ON f.rowid = m.rowid
                WHERE m.associated_message_type = 0 AND m.chat_id = ?
                  AND (m.date, m.rowid) >= (?, ?)
                ORDER BY m.date ASC, m.rowid ASC
            """, arguments: [chatID, affectedFrom.date, affectedFrom.rowid])
            let source: [SourceMessage] = sourceRows.compactMap { row in
                guard let rowid: Int64 = row["rowid"],
                      let date: Int64 = row["date"] else { return nil }
                return SourceMessage(
                    rowid: rowid,
                    body: (row["body"] as String?) ?? "",
                    date: date,
                    isFromMe: ((row["is_from_me"] as Int?) ?? 0) == 1,
                    handleID: row["handle_id"]
                )
            }
            let windows = makeWindows(from: source)
            windowCount = Int64(windows.count)
            // A window needs replacing exactly when its first member sits at
            // or after the earliest affected slot (its slot's membership
            // changed, or it belongs to a later session the new rows touch
            // and is recreated identically), or when it references a row
            // newer than the sync boundary (stale state from an interrupted
            // pass). `end_date` narrows candidates through the chat index
            // before the member probes; the raw date comparisons mirror the
            // raw keyset order used by every build path, so mixed second/
            // nanosecond chats stay self-consistent.
            let affectedSubquery = """
                SELECT cw.id
                FROM conversation_window cw
                JOIN window_member wm0
                  ON wm0.window_id = cw.id AND wm0.ordinal = 0
                LEFT JOIN message_meta mm0 ON mm0.rowid = wm0.message_rowid
                WHERE cw.chat_id = ?
                  AND cw.end_date >= ?
                  AND ((mm0.date, mm0.rowid) >= (?, ?)
                       OR EXISTS (
                           SELECT 1 FROM window_member wm
                           WHERE wm.window_id = cw.id AND wm.message_rowid > ?
                       ))
            """
            let affectedArguments: StatementArguments = [
                chatID, affectedFrom.date,
                affectedFrom.date, affectedFrom.rowid, afterRowID,
            ]
            try db.execute(
                sql: "DELETE FROM window_fts WHERE rowid IN (\(affectedSubquery))",
                arguments: affectedArguments
            )
            try db.execute(
                sql: "DELETE FROM conversation_window WHERE id IN (\(affectedSubquery))",
                arguments: affectedArguments
            )
            try db.execute(
                sql: "DELETE FROM window_member WHERE window_id NOT IN (SELECT id FROM conversation_window)"
            )
            try insert(windows: windows, chatID: chatID, db: db, encoder: encoder)
        }
        return windowCount
    }

    /// Date/rowid pair in the raw keyset order shared by every build path.
    private struct MessageKey {
        let rowid: Int64
        let date: Int64
        var instant: Date { MessageDate.date(fromRaw: date) }
    }

    private static func loadMessageKeys(
        store: IndexStore,
        sql: String,
        arguments: [DatabaseValueConvertible]
    ) throws -> [MessageKey] {
        try store.dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
            return rows.compactMap { row in
                guard let rowid: Int64 = row["rowid"],
                      let date: Int64 = row["date"] else { return nil }
                return MessageKey(rowid: rowid, date: date)
            }
        }
    }

    private static func loadSourceMessages(
        store: IndexStore,
        sql: String,
        arguments: [DatabaseValueConvertible]
    ) throws -> [SourceMessage] {
        try store.dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
            return rows.compactMap { row in
                guard let rowid: Int64 = row["rowid"],
                      let date: Int64 = row["date"] else { return nil }
                return SourceMessage(
                    rowid: rowid,
                    body: (row["body"] as String?) ?? "",
                    date: date,
                    isFromMe: ((row["is_from_me"] as Int?) ?? 0) == 1,
                    handleID: row["handle_id"]
                )
            }
        }
    }

    private struct ScopedWindow {
        let chatID: Int64
        let window: Window
    }

    private static func loadSourcePage(
        store: IndexStore,
        after key: (chatID: Int64, date: Int64, rowID: Int64)?,
        limit: Int
    ) throws -> [(Int64, SourceMessage)] {
        var arguments: [DatabaseValueConvertible] = []
        let boundary: String
        if let key {
            boundary = """
                AND (
                    m.chat_id > ?
                    OR (m.chat_id = ? AND m.date > ?)
                    OR (m.chat_id = ? AND m.date = ? AND m.rowid > ?)
                )
            """
            arguments.append(contentsOf: [
                key.chatID, key.chatID, key.date,
                key.chatID, key.date, key.rowID,
            ])
        } else {
            boundary = ""
        }
        arguments.append(limit)
        return try store.dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.chat_id AS chat_id, m.rowid AS rowid, f.body AS body,
                       m.date AS date, m.is_from_me AS is_from_me,
                       m.handle_id AS handle_id
                FROM message_meta m
                JOIN messages_fts f ON f.rowid = m.rowid
                WHERE m.chat_id IS NOT NULL AND m.associated_message_type = 0
                  \(boundary)
                ORDER BY m.chat_id ASC, m.date ASC, m.rowid ASC
                LIMIT ?
            """, arguments: StatementArguments(arguments))
            return rows.compactMap { row in
                guard let chatID: Int64 = row["chat_id"],
                      let rowID: Int64 = row["rowid"],
                      let date: Int64 = row["date"] else { return nil }
                return (chatID, SourceMessage(
                    rowid: rowID,
                    body: (row["body"] as String?) ?? "",
                    date: date,
                    isFromMe: ((row["is_from_me"] as Int?) ?? 0) == 1,
                    handleID: row["handle_id"]
                ))
            }
        }
    }

    private static func insert(
        windows: [Window],
        chatID: Int64,
        db: Database,
        encoder: (any SemanticTextEncoding)?
    ) throws {
        try insert(
            scopedWindows: windows.map { ScopedWindow(chatID: chatID, window: $0) },
            db: db,
            encoder: encoder
        )
    }

    private static func insert(
        scopedWindows: [ScopedWindow],
        db: Database,
        encoder: (any SemanticTextEncoding)?
    ) throws {
        try IndexStore.bumpWindowGeneration(db: db)
        let windowStatement = try db.makeStatement(sql: """
            INSERT INTO conversation_window(
                chat_id, start_date, end_date, anchor_rowid, message_count,
                has_from_me, has_from_other, embedding, embedding_hash,
                embedding_dimensions
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """)
        let ftsStatement = try db.makeStatement(
            sql: "INSERT INTO window_fts(rowid, body) VALUES(?, ?)"
        )
        let memberStatement = try db.makeStatement(sql: """
            INSERT INTO window_member(window_id, message_rowid, ordinal, is_from_me, handle_id)
            VALUES (?, ?, ?, ?, ?)
        """)
        for scoped in scopedWindows {
            let window = scoped.window
            let vector = encoder?.vector(for: window.body)
            try windowStatement.execute(arguments: [
                scoped.chatID, window.startDate, window.endDate, window.anchorRowID,
                window.members.count,
                window.members.contains(where: \.isFromMe) ? 1 : 0,
                window.members.contains(where: { !$0.isFromMe }) ? 1 : 0,
                vector.map(SemanticVectorCodec.encode),
                vector.map(SemanticVectorCodec.binarySignature),
                vector?.count ?? 0,
            ])
            let windowID = db.lastInsertedRowID
            try ftsStatement.execute(arguments: [windowID, window.body])
            for (ordinal, member) in window.members.enumerated() {
                try memberStatement.execute(arguments: [
                    windowID, member.rowid, ordinal,
                    member.isFromMe ? 1 : 0, member.handleID,
                ])
            }
        }
    }
}

// MARK: - Hybrid search

struct ConversationWindowSearchScope: Sendable, Equatable {
    let chatIDs: [Int64]?
    let dateRange: ClosedRange<Date>?
    /// nil means either direction; true means at least one sent-by-me member;
    /// false means at least one received member, optionally from handle IDs.
    let fromMe: Bool?
    let senderHandleIDs: [Int64]

    init(
        chatIDs: [Int64]? = nil,
        dateRange: ClosedRange<Date>? = nil,
        fromMe: Bool? = nil,
        senderHandleIDs: [Int64] = []
    ) {
        self.chatIDs = chatIDs
        self.dateRange = dateRange
        self.fromMe = fromMe
        self.senderHandleIDs = senderHandleIDs
    }
}

/// Identity of a nominated window member, captured from the mirror in the
/// SAME read that listed the window's members. The consumer pins each
/// materialized source row against this — a mirror rebuilt (or a source
/// replaced) between nomination and materialization then fails the pin
/// instead of serving a different message under a recycled ROWID.
struct ConversationWindowMember: Sendable, Equatable, Hashable {
    let rowid: Int64
    let guid: String?
    let date: Int64?
    /// The mirror's edit stamp for this member AT NOMINATION TIME (nil
    /// when the mirror row was missing). Materialization requires the
    /// LIVE stamp to equal it: a same-GUID edit committed between member
    /// capture and the source materialization SELECT changes the content
    /// the nomination was ranked on, and GUID identity alone accepted the
    /// rewritten body (Codex round 10).
    let editStamp: Int64?
}

struct ConversationWindowHit: Sendable, Equatable {
    let windowID: Int64
    let chatID: Int64
    let anchorRowID: Int64
    let memberRowIDs: [Int64]
    /// Same rows as `memberRowIDs`, with their mirror-side identity.
    /// An anchor-fallback entry (window_member rows missing) carries nil
    /// identity — consumers treat that as unverifiable and drop the row.
    let members: [ConversationWindowMember]
    let score: Double
}

struct ConversationWindowSearchReport: Sendable, Equatable {
    let hits: [ConversationWindowHit]
    let exactCandidateCount: Int
    let expandedCandidateCount: Int
    let denseCandidateCount: Int
    let expandedTerms: [String]
}

enum ConversationWindowIndex {
    private static let maximumSearchableWindowCharacters =
        ConversationWindowIndexer.maximumIndexedWindowCharacters

    private struct RankedID {
        let id: Int64
        let chatID: Int64
        let anchorRowID: Int64
        /// Window span + size as ranking saw them. Together with chat and
        /// anchor these pin the window's CONTENT identity: a rebuild that
        /// reuses the numeric id/chat/anchor triple (window IDs are
        /// reusable after a wipe, and a replacement source can reuse both
        /// ROWIDs) almost never reproduces the same nanosecond span and
        /// member count — and member capture refuses anything that moved.
        let startDate: Int64
        let endDate: Int64
        let messageCount: Int64
        let similarity: Double

        var key: RankedWindowKey {
            RankedWindowKey(
                id: id, chatID: chatID, anchorRowID: anchorRowID,
                startDate: startDate, endDate: endDate,
                messageCount: messageCount
            )
        }
    }

    static func search(
        semanticQuery: String,
        scope: ConversationWindowSearchScope,
        store: IndexStore,
        limit: Int = 8,
        encoder: any SemanticTextEncoding = AppleWordSemanticEncoder()
    ) throws -> ConversationWindowSearchReport {
        SemanticIndexWorkload.noteInteractiveSearch()
        // Corpus generation BEFORE any ranking read. Member capture re-reads
        // it in the nominating read and refuses on mismatch: ranking spans
        // several reads, and a rebuild anywhere between the first candidate
        // fetch and member capture can reuse window ids — even with every
        // identity field intact (an ordinary full rebuild reproduces
        // id/chat/anchor/span/count exactly; Codex round 9).
        let generationAtStart = try store.dbQueue.read { db in
            try IndexStore.windowGeneration(db: db)
        }
        let exactTerms = AppleWordSemanticEncoder.contentTokens(in: semanticQuery)
            .filter { $0.count >= 3 }
        let expandedGroups = exactTerms.map { term in
            encoder.expandedTerms(for: term, neighborsPerTerm: 5).filter { $0.count >= 3 }
        }
        let expandedTerms = Array(Set(expandedGroups.flatMap { $0 })).sorted()

        let exact = try lexicalCandidates(
            terms: exactTerms,
            joinWithAND: true,
            scope: scope,
            store: store,
            limit: 100
        )
        let strongTarget = min(6, max(1, limit))
        var groupedExpansion: [RankedID] = []
        if Set(exact.map(\.id)).count < strongTarget {
            groupedExpansion = try lexicalCandidates(
                expression: groupedExpression(expandedGroups),
                scope: scope,
                store: store,
                limit: 140
            )
        }
        var expanded: [RankedID] = []
        if Set((exact + groupedExpansion).map(\.id)).count < strongTarget {
            expanded = try lexicalCandidates(
                terms: expandedTerms,
                joinWithAND: false,
                scope: scope,
                store: store,
                limit: 180
            )
        }
        let queryVector = encoder.vector(for: semanticQuery)
        let highConfidenceLexicalCount = Set(
            (exact + groupedExpansion).map(\.id)
        ).count
        // Dense recall earns its cost when exact/grouped evidence is sparse.
        // Once six strong windows exist, vectors mostly add weaker results
        // while needlessly increasing interactive latency.
        let shouldSearchDense = queryVector != nil
            && highConfidenceLexicalCount < strongTarget

        // Cache only a small, deliberately ordered set on the query path.
        // Encoding all 180 lexical candidates made a first search take many
        // seconds on a mature index. The utility backfill handles exhaustive
        // coverage; this bounded warm-up gives the current query useful dense
        // evidence without compromising interactive latency.
        if shouldSearchDense, let queryVector {
            var immediateIDs: [Int64] = []
            var seen = Set<Int64>()
            let prioritized = exact + groupedExpansion + expanded
            for candidate in prioritized where seen.insert(candidate.id).inserted {
                immediateIDs.append(candidate.id)
                if immediateIDs.count == 12 { break }
            }
            if !immediateIDs.isEmpty {
                _ = try encodeMissingWindows(ids: immediateIDs, store: store, encoder: encoder)
            }
            _ = queryVector // makes the bounded warm-up intent explicit
        }

        let dense = if shouldSearchDense, let queryVector {
            try denseCandidates(
                queryVector: queryVector,
                scope: scope,
                store: store,
                limit: 120
            )
        } else {
            [RankedID]()
        }

        // Reciprocal-rank fusion is robust across incomparable BM25 and cosine
        // scales. Exact lexical evidence remains strongest; dense meaning can
        // still retrieve a window with none of the literal query words.
        var fused: [Int64: (score: Double, key: RankedWindowKey)] = [:]
        func add(_ candidates: [RankedID], weight: Double, similarityWeight: Double = 0) {
            for (rank, candidate) in candidates.enumerated() {
                var value = fused[candidate.id] ?? (0, candidate.key)
                value.score += weight / Double(40 + rank)
                value.score += max(0, candidate.similarity) * similarityWeight
                fused[candidate.id] = value
            }
        }
        // Dense similarity is a recall source, not permission to displace a
        // window that satisfies the query's concept groups. Apple word-vector
        // averages are intentionally tiny and fast, but unrelated long text
        // can still have a deceptively high cosine score. Preserve dense-only
        // retrieval when lexical recall is empty while making exact/grouped
        // evidence authoritative whenever it exists.
        add(exact, weight: 5.0)
        add(groupedExpansion, weight: 4.0)
        add(expanded, weight: 1.0)
        add(dense, weight: 0.8, similarityWeight: 0.008)

        let selected = fused.sorted {
            if $0.value.score != $1.value.score { return $0.value.score > $1.value.score }
            return $0.key > $1.key
        }.prefix(max(1, limit))
        let memberMap = try members(
            for: selected.map { _, value in value.key },
            store: store,
            expectedGeneration: generationAtStart
        )
        // A window whose members could not be verified against the SAME
        // chat + anchor + span + size ranking saw (rebuilt/reused ID)
        // nominates nothing: the identity-less anchor fallback is dropped
        // by every consumer.
        let hits = selected.map { id, value in
            let members = memberMap[id]
                ?? [ConversationWindowMember(
                    rowid: value.key.anchorRowID, guid: nil, date: nil,
                    editStamp: nil
                )]
            return ConversationWindowHit(
                windowID: id,
                chatID: value.key.chatID,
                anchorRowID: value.key.anchorRowID,
                memberRowIDs: members.map(\.rowid),
                members: members,
                score: value.score
            )
        }
        return ConversationWindowSearchReport(
            hits: hits,
            exactCandidateCount: exact.count,
            expandedCandidateCount: Set(
                (groupedExpansion + expanded).map(\.id)
            ).count,
            denseCandidateCount: dense.count,
            expandedTerms: expandedTerms
        )
    }

    private static func lexicalCandidates(
        terms: [String],
        joinWithAND: Bool,
        scope: ConversationWindowSearchScope,
        store: IndexStore,
        limit: Int
    ) throws -> [RankedID] {
        guard !terms.isEmpty else { return [] }
        let expression = terms.prefix(36)
            .map(FTSSearcher.quoteNeedleForFTS5)
            .joined(separator: joinWithAND ? " AND " : " OR ")
        return try lexicalCandidates(
            expression: expression,
            scope: scope,
            store: store,
            limit: limit
        )
    }

    private static func lexicalCandidates(
        expression: String?,
        scope: ConversationWindowSearchScope,
        store: IndexStore,
        limit: Int
    ) throws -> [RankedID] {
        guard let expression, !expression.isEmpty else { return [] }
        let (scopeSQL, scopeArgs) = scopeClause(scope, alias: "w")
        var args: [DatabaseValueConvertible] = [
            expression, maximumSearchableWindowCharacters,
        ]
        args.append(contentsOf: scopeArgs)
        args.append(limit)
        return try store.dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT w.id AS id, w.chat_id AS chat_id,
                       w.anchor_rowid AS anchor_rowid,
                       w.start_date AS start_date, w.end_date AS end_date,
                       w.message_count AS message_count,
                       bm25(window_fts) AS rank
                FROM window_fts
                JOIN conversation_window w ON w.id = window_fts.rowid
                WHERE window_fts MATCH ?
                  AND length(window_fts.body) <= ?
                  AND w.chat_id NOT IN (SELECT chat_id FROM pending_window_repair)
                  \(scopeSQL)
                ORDER BY rank ASC
                LIMIT ?
            """, arguments: StatementArguments(args))
            return rows.compactMap { row in
                guard let id: Int64 = row["id"],
                      let chatID: Int64 = row["chat_id"],
                      let anchor: Int64 = row["anchor_rowid"],
                      let startDate: Int64 = row["start_date"],
                      let endDate: Int64 = row["end_date"],
                      let messageCount: Int64 = row["message_count"]
                else { return nil }
                return RankedID(
                    id: id, chatID: chatID, anchorRowID: anchor,
                    startDate: startDate, endDate: endDate,
                    messageCount: messageCount, similarity: 0
                )
            }
        }
    }

    private static func groupedExpression(_ groups: [[String]]) -> String? {
        let nonempty = groups.compactMap { group -> String? in
            let expression = group.prefix(12)
                .map(FTSSearcher.quoteNeedleForFTS5)
                .joined(separator: " OR ")
            return expression.isEmpty ? nil : "(\(expression))"
        }
        guard !nonempty.isEmpty else { return nil }
        return nonempty.joined(separator: " AND ")
    }

    private static func denseCandidates(
        queryVector: [Float],
        scope: ConversationWindowSearchScope,
        store: IndexStore,
        limit: Int
    ) throws -> [RankedID] {
        let querySignature = SemanticVectorCodec.binarySignature(queryVector)
        let (scopeSQL, scopeArgs) = scopeClause(
            scope, alias: "w", includeSender: false
        )
        var senderJoin = ""
        var queryArgs: [DatabaseValueConvertible] = []
        if let fromMe = scope.fromMe {
            var conditions = ["is_from_me = ?"]
            queryArgs.append(fromMe ? 1 : 0)
            if !fromMe, !scope.senderHandleIDs.isEmpty {
                let placeholders = Array(
                    repeating: "?", count: scope.senderHandleIDs.count
                ).joined(separator: ",")
                conditions.append("handle_id IN (\(placeholders))")
                queryArgs.append(contentsOf: scope.senderHandleIDs)
            }
            // Use the selective sender index once rather than a correlated
            // window_member lookup for every embedded window.
            senderJoin = """
                JOIN (
                    SELECT DISTINCT window_id
                    FROM window_member
                    WHERE \(conditions.joined(separator: " AND "))
                ) sender_window ON sender_window.window_id = w.id
            """
        }
        queryArgs.append(contentsOf: scopeArgs)
        let shortlistLimit = max(360, limit * 6)
        var approximate: [RankedID] = []
        approximate.reserveCapacity(shortlistLimit + 1)
        try store.dbQueue.read { db in
            let cursor = try Row.fetchCursor(db, sql: """
                SELECT w.id AS id, w.chat_id AS chat_id, w.anchor_rowid AS anchor_rowid,
                       w.start_date AS start_date, w.end_date AS end_date,
                       w.message_count AS message_count,
                       w.embedding_hash AS embedding_hash
                FROM conversation_window w
                \(senderJoin)
                WHERE w.embedding_hash IS NOT NULL
                  AND w.chat_id NOT IN (SELECT chat_id FROM pending_window_repair)
                  \(scopeSQL)
            """, arguments: StatementArguments(queryArgs))
            while let row = try cursor.next() {
                guard let id: Int64 = row["id"],
                      let chatID: Int64 = row["chat_id"],
                      let anchor: Int64 = row["anchor_rowid"],
                      let startDate: Int64 = row["start_date"],
                      let endDate: Int64 = row["end_date"],
                      let messageCount: Int64 = row["message_count"],
                      let signature: Data = row["embedding_hash"],
                      let distance = SemanticVectorCodec.hammingDistance(
                          querySignature, signature
                      ) else { continue }
                approximate.append(RankedID(
                    id: id,
                    chatID: chatID,
                    anchorRowID: anchor,
                    startDate: startDate,
                    endDate: endDate,
                    messageCount: messageCount,
                    similarity: -Double(distance)
                ))
                if approximate.count > shortlistLimit * 2 {
                    approximate.sort { $0.similarity > $1.similarity }
                    approximate.removeLast(approximate.count - shortlistLimit)
                }
            }
        }
        approximate.sort { $0.similarity > $1.similarity }
        approximate = Array(approximate.prefix(shortlistLimit))
        guard !approximate.isEmpty else { return [] }

        let metadata = Dictionary(uniqueKeysWithValues: approximate.map { ($0.id, $0) })
        let ids = approximate.map(\.id)
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        var best: [RankedID] = try store.dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, embedding, embedding_dimensions
                FROM conversation_window
                WHERE id IN (\(placeholders)) AND embedding IS NOT NULL
            """, arguments: StatementArguments(ids))
            return rows.compactMap { row in
                guard let id: Int64 = row["id"],
                      let candidate = metadata[id],
                      let data: Data = row["embedding"],
                      let dimensions: Int = row["embedding_dimensions"],
                      let vector = SemanticVectorCodec.decode(data, dimensions: dimensions),
                      vector.count == queryVector.count else { return nil }
                return RankedID(
                    id: id,
                    chatID: candidate.chatID,
                    anchorRowID: candidate.anchorRowID,
                    startDate: candidate.startDate,
                    endDate: candidate.endDate,
                    messageCount: candidate.messageCount,
                    similarity: AppleWordSemanticEncoder.similarity(queryVector, vector)
                )
            }
        }
        best.sort { $0.similarity > $1.similarity }
        return Array(best.prefix(limit))
    }

    private static func encodeMissingWindows(
        ids: [Int64],
        store: IndexStore,
        encoder: any SemanticTextEncoding
    ) throws -> [Int64: [Float]] {
        guard encoder.dimension > 0, !ids.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let rows: [(Int64, String)] = try store.dbQueue.read { db in
            var args: [DatabaseValueConvertible] = ids
            args.append(maximumSearchableWindowCharacters)
            let fetched = try Row.fetchAll(db, sql: """
                SELECT w.id AS id, f.body AS body
                FROM conversation_window w
                JOIN window_fts f ON f.rowid = w.id
                WHERE w.id IN (\(placeholders))
                  AND (w.embedding IS NULL OR w.embedding_hash IS NULL)
                  AND length(f.body) <= ?
            """, arguments: StatementArguments(args))
            return fetched.compactMap { row in
                guard let id: Int64 = row["id"], let body: String = row["body"] else { return nil }
                return (id, body)
            }
        }
        var vectors: [Int64: [Float]] = [:]
        var bodies: [Int64: String] = [:]
        for (id, body) in rows {
            if let vector = encoder.vector(for: body) {
                vectors[id] = vector
                bodies[id] = body
            }
        }
        if !vectors.isEmpty {
            try store.dbQueue.write { db in
                // The vector was computed OUTSIDE this transaction from a
                // body read earlier. Guard the write on the window still
                // carrying that exact body (same guard the background
                // backfill uses): a rebuild between the read and this
                // write can reuse the window ID for unrelated text, and an
                // unconditional id-keyed write then plants the OLD body's
                // vector on the NEW window — a later dense-only query
                // retrieved the replacement with zero lexical evidence
                // (Codex round 10).
                let statement = try db.makeStatement(sql: """
                    UPDATE conversation_window
                    SET embedding = ?, embedding_hash = ?, embedding_dimensions = ?
                    WHERE id = ?
                      AND (embedding IS NULL OR embedding_hash IS NULL)
                      AND EXISTS (
                          SELECT 1 FROM window_fts f
                          WHERE f.rowid = conversation_window.id AND f.body = ?
                      )
                """)
                for (id, vector) in vectors {
                    try statement.execute(arguments: [
                        SemanticVectorCodec.encode(vector),
                        SemanticVectorCodec.binarySignature(vector),
                        vector.count, id, bodies[id],
                    ])
                }
            }
        }
        return vectors
    }

    /// A ranked window as the FUSION step saw it: its ID plus the chat,
    /// anchor, span and size it claimed at ranking time. Member capture
    /// re-reads all of these in its own statement and refuses any window
    /// where ANY of them moved — a rebuild between ranking and capture can
    /// reuse the numeric id (IDs are reusable after a wipe) and even, from
    /// a replacement source, the chat and anchor ROWIDs, but reproducing
    /// the same nanosecond span and member count too is no longer "the
    /// same id", it IS the same conversation (Codex round 8).
    struct RankedWindowKey: Hashable {
        let id: Int64
        let chatID: Int64
        let anchorRowID: Int64
        let startDate: Int64
        let endDate: Int64
        let messageCount: Int64
    }

    // Internal (not private) so tests can prove the capture-time identity
    // match refuses a window whose span/size moved between ranking and
    // member capture.
    static func members(
        for selected: [RankedWindowKey],
        store: IndexStore,
        expectedGeneration: String? = nil
    ) throws -> [Int64: [ConversationWindowMember]] {
        guard !selected.isEmpty else { return [:] }
        let byID = Dictionary(uniqueKeysWithValues: selected.map { ($0.id, $0) })
        let placeholders = Array(repeating: "?", count: selected.count).joined(separator: ",")
        return try store.dbQueue.read { db in
            // Generation gate, in the SAME read as the membership: field
            // comparisons below catch a window whose identity moved, but a
            // full rebuild can reproduce every field with DIFFERENT
            // members. Any corpus write since ranking began voids the
            // nomination wholesale.
            if let expectedGeneration {
                guard try IndexStore.windowGeneration(db: db) == expectedGeneration else {
                    return [:]
                }
            }
            // Join the mirror's identity columns IN THE NOMINATING READ —
            // the (guid, date) pair rides with the membership so a mirror
            // rebuilt a moment later cannot re-identify the nomination.
            // The window's OWN identity (chat, anchor) is re-read in the
            // same statement and must match what ranking saw: a rebuild
            // between ranking and this read can hand the same window ID to
            // a different conversation, and ID reuse must yield NOTHING,
            // not another chat's members (Codex round 7).
            // `pending_window_repair` exclusion in the CAPTURE read too: a
            // process that died between a body commit and the window
            // rebuild leaves window text from one body version and member
            // stamps from another — both "current" to every per-field
            // check, and a search then served the replacement body for the
            // old text's query (Codex round 11 finding 9). An obligated
            // chat's windows are unservable until its repair retires the
            // obligation in the rebuild transaction.
            let rows = try Row.fetchAll(db, sql: """
                SELECT wm.window_id      AS window_id,
                       wm.message_rowid  AS message_rowid,
                       w.chat_id         AS chat_id,
                       w.anchor_rowid    AS anchor_rowid,
                       w.start_date      AS start_date,
                       w.end_date        AS end_date,
                       w.message_count   AS message_count,
                       meta.guid         AS guid,
                       meta.date         AS date,
                       meta.edit_stamp   AS edit_stamp
                FROM window_member wm
                JOIN conversation_window w ON w.id = wm.window_id
                LEFT JOIN message_meta meta ON meta.rowid = wm.message_rowid
                WHERE wm.window_id IN (\(placeholders))
                  AND w.chat_id NOT IN (SELECT chat_id FROM pending_window_repair)
                ORDER BY wm.window_id, wm.ordinal
            """, arguments: StatementArguments(selected.map(\.id)))
            var output: [Int64: [ConversationWindowMember]] = [:]
            for row in rows {
                guard let windowID: Int64 = row["window_id"],
                      let messageID: Int64 = row["message_rowid"],
                      let expected = byID[windowID],
                      (row["chat_id"] as Int64?) == expected.chatID,
                      (row["anchor_rowid"] as Int64?) == expected.anchorRowID,
                      (row["start_date"] as Int64?) == expected.startDate,
                      (row["end_date"] as Int64?) == expected.endDate,
                      (row["message_count"] as Int64?) == expected.messageCount
                else { continue }
                output[windowID, default: []].append(ConversationWindowMember(
                    rowid: messageID,
                    guid: row["guid"] as String?,
                    date: row["date"] as Int64?,
                    editStamp: row["edit_stamp"] as Int64?
                ))
            }
            return output
        }
    }

    private static func scopeClause(
        _ scope: ConversationWindowSearchScope,
        alias: String,
        includeSender: Bool = true
    ) -> (String, [DatabaseValueConvertible]) {
        var clauses: [String] = []
        var args: [DatabaseValueConvertible] = []

        if let chatIDs = scope.chatIDs {
            guard !chatIDs.isEmpty else { return ("AND 0", []) }
            let placeholders = Array(repeating: "?", count: chatIDs.count).joined(separator: ",")
            clauses.append("\(alias).chat_id IN (\(placeholders))")
            args.append(contentsOf: chatIDs)
        }
        if let range = scope.dateRange {
            let lowerNS = MessageDate.nanosecondsSinceMacEpoch(from: range.lowerBound)
            let upperNS = MessageDate.nanosecondsSinceMacEpoch(from: range.upperBound)
            let lowerS = MessageDate.secondsSinceMacEpoch(from: range.lowerBound)
            let upperS = MessageDate.secondsSinceMacEpoch(from: range.upperBound)
            // Overlap with the HALF-OPEN window [lower, upper):
            // `start_date < upper`, strictly — `<=` admitted a window that
            // STARTS exactly at the exclusive end instant (all of its rows
            // belong to the next period), and hybrid ranking could then
            // surface a midnight message as the answer for the preceding
            // day (codex round-2 P2, 2026-12-08).
            clauses.append("""
                ((\(alias).end_date > 1000000000000
                    AND \(alias).end_date >= ? AND \(alias).start_date < ?)
                 OR (\(alias).end_date <= 1000000000000
                    AND \(alias).end_date >= ? AND \(alias).start_date < ?))
            """)
            args.append(lowerNS)
            args.append(upperNS)
            args.append(lowerS)
            args.append(upperS)
        }
        if includeSender, let fromMe = scope.fromMe {
            if fromMe {
                clauses.append("EXISTS (SELECT 1 FROM window_member wm WHERE wm.window_id = \(alias).id AND wm.is_from_me = 1)")
            } else if scope.senderHandleIDs.isEmpty {
                clauses.append("EXISTS (SELECT 1 FROM window_member wm WHERE wm.window_id = \(alias).id AND wm.is_from_me = 0)")
            } else {
                let placeholders = Array(repeating: "?", count: scope.senderHandleIDs.count).joined(separator: ",")
                clauses.append("""
                    EXISTS (SELECT 1 FROM window_member wm
                            WHERE wm.window_id = \(alias).id AND wm.is_from_me = 0
                              AND wm.handle_id IN (\(placeholders)))
                """)
                args.append(contentsOf: scope.senderHandleIDs)
            }
        }
        let sql = clauses.map { "AND \($0)" }.joined(separator: "\n")
        return (sql, args)
    }
}
