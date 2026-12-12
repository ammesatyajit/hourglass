import Foundation
import GRDB
import XCTest
@testable import Hourglass

final class ConversationWindowRetrievalTests: XCTestCase {
    private struct TestEncoder: SemanticTextEncoding {
        let dimension = 3

        func vector(for text: String) -> [Float]? {
            let words = Set(AppleWordSemanticEncoder.contentTokens(in: text))
            if !words.isDisjoint(with: ["joke", "jokes", "funny", "hilarious", "laugh", "punchline"]) {
                return [1, 0, 0]
            }
            if !words.isDisjoint(with: ["vacation", "trip", "travel", "flights", "hotel", "beach"]) {
                return [0, 1, 0]
            }
            if !words.isDisjoint(with: ["argument", "conflict", "angry", "upset", "disagree"]) {
                return [0, 0, 1]
            }
            return [0.57735, 0.57735, 0.57735]
        }

        func expandedTerms(for text: String, neighborsPerTerm: Int) -> [String] {
            let words = AppleWordSemanticEncoder.contentTokens(in: text)
            if words.contains("jokes") || words.contains("joke") {
                return ["jokes", "funny", "hilarious", "laugh", "punchline"]
            }
            if words.contains("vacation") {
                return ["vacation", "trip", "travel"]
            }
            if words.contains("planning") {
                return ["planning", "preparing"]
            }
            return words
        }
    }

    private func tempStore() throws -> (IndexStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "Hourglass-window-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "index.sqlite")
        return (try IndexStore(url: url), directory)
    }

    private func insertSourceMessage(
        store: IndexStore,
        rowID: Int64,
        chatID: Int64?,
        body: String,
        minuteOffset: Int,
        isFromMe: Bool,
        handleID: Int64?
    ) throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(minuteOffset * 60))
        try insertSourceMessageRawDate(
            store: store,
            rowID: rowID,
            chatID: chatID,
            body: body,
            rawDate: MessageDate.nanosecondsSinceMacEpoch(from: date),
            isFromMe: isFromMe,
            handleID: handleID
        )
    }

    /// Insert a mirror row with an explicit raw `message.date` value, for
    /// fixtures mixing legacy seconds-format and nanosecond-format rows.
    private func insertSourceMessageRawDate(
        store: IndexStore,
        rowID: Int64,
        chatID: Int64?,
        body: String,
        rawDate: Int64,
        isFromMe: Bool,
        handleID: Int64?
    ) throws {
        try store.dbQueue.write { db in
            try db.execute(
                sql: "INSERT INTO messages_fts(rowid, body) VALUES (?, ?)",
                arguments: [rowID, body]
            )
            try db.execute(sql: """
                INSERT INTO message_meta(
                    rowid, guid, date, is_from_me, chat_id, handle_id,
                    associated_message_type, has_attachment, balloon_bundle_id
                ) VALUES (?, ?, ?, ?, ?, ?, 0, 0, NULL)
            """, arguments: [
                rowID, "message-\(rowID)", rawDate,
                isFromMe ? 1 : 0, chatID, handleID,
            ])
        }
    }

    @discardableResult
    private func insertWindow(
        store: IndexStore,
        chatID: Int64,
        body: String,
        memberIDs: [Int64],
        fromMe: [Bool],
        handleIDs: [Int64?],
        dayOffset: Int = 0
    ) throws -> Int64 {
        let encoder = TestEncoder()
        let vector = try XCTUnwrap(encoder.vector(for: body))
        let start = Date(timeIntervalSince1970: 1_700_000_000 + Double(dayOffset) * 86_400)
        let raw = MessageDate.nanosecondsSinceMacEpoch(from: start)
        return try store.dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO conversation_window(
                    chat_id, start_date, end_date, anchor_rowid, message_count,
                    has_from_me, has_from_other, embedding, embedding_hash,
                    embedding_dimensions
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [
                chatID, raw, raw, memberIDs[memberIDs.count / 2], memberIDs.count,
                fromMe.contains(true) ? 1 : 0,
                fromMe.contains(false) ? 1 : 0,
                SemanticVectorCodec.encode(vector),
                SemanticVectorCodec.binarySignature(vector), vector.count,
            ])
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO window_fts(rowid, body) VALUES(?, ?)", arguments: [id, body])
            for index in memberIDs.indices {
                try db.execute(sql: """
                    INSERT INTO window_member(window_id, message_rowid, ordinal, is_from_me, handle_id)
                    VALUES (?, ?, ?, ?, ?)
                """, arguments: [id, memberIDs[index], index, fromMe[index] ? 1 : 0, handleIDs[index]])
            }
            return id
        }
    }

    func testWindowingOverlapsAndNeverCrossesSessionGap() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let messages = (0..<11).map { index in
            let offset: TimeInterval = index < 9 ? Double(index * 60) : Double(4_000 + index * 60)
            return ConversationWindowIndexer.SourceMessage(
                rowid: Int64(index + 1),
                body: "turn \(index)",
                date: MessageDate.nanosecondsSinceMacEpoch(from: start.addingTimeInterval(offset)),
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 10
            )
        }
        let windows = ConversationWindowIndexer.makeWindows(from: messages)
        XCTAssertEqual(windows.map { $0.members.map(\.rowid) }, [
            [1, 2, 3, 4, 5, 6, 7, 8],
            [5, 6, 7, 8, 9],
            [10, 11],
        ])
        XCTAssertTrue(windows.allSatisfy { $0.members.count <= 8 })
    }

    func testFloat16CodecKeepsNormalizedVectorAccurate() throws {
        let original: [Float] = [0.12, -0.44, 0.88]
        let decoded = try XCTUnwrap(SemanticVectorCodec.decode(
            SemanticVectorCodec.encode(original),
            dimensions: original.count
        ))
        XCTAssertEqual(decoded.count, original.count)
        for index in original.indices {
            XCTAssertEqual(decoded[index], original[index], accuracy: 0.001)
        }
    }

    func testBinarySignatureRanksNearbyVectorsByHammingDistance() throws {
        let query: [Float] = [0.8, 0.2, -0.7, -0.1, 0.5, -0.4, 0.3, -0.9]
        let nearby: [Float] = [0.7, 0.1, -0.6, -0.2, 0.4, -0.3, 0.2, -0.8]
        let distant: [Float] = [-0.7, -0.1, 0.6, 0.2, -0.4, 0.3, -0.2, 0.8]
        let signature = SemanticVectorCodec.binarySignature(query)
        let nearDistance = try XCTUnwrap(SemanticVectorCodec.hammingDistance(
            signature, SemanticVectorCodec.binarySignature(nearby)
        ))
        let farDistance = try XCTUnwrap(SemanticVectorCodec.hammingDistance(
            signature, SemanticVectorCodec.binarySignature(distant)
        ))
        XCTAssertLessThan(nearDistance, farDistance)
    }

    func testSemanticNeighborsRetrieveMeaningWithoutLiteralQueryWord() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let funnyID = try insertWindow(
            store: store,
            chatID: 1,
            body: "Them: the punchline was hilarious\nMe: I cannot stop laughing",
            memberIDs: [11, 12],
            fromMe: [false, true],
            handleIDs: [10, nil]
        )
        _ = try insertWindow(
            store: store,
            chatID: 2,
            body: "Them: quarterly budget spreadsheet\nMe: looks correct",
            memberIDs: [21, 22],
            fromMe: [false, true],
            handleIDs: [20, nil]
        )

        let report = try ConversationWindowIndex.search(
            semanticQuery: "jokes",
            scope: ConversationWindowSearchScope(),
            store: store,
            encoder: TestEncoder()
        )
        XCTAssertEqual(report.hits.first?.windowID, funnyID)
        XCTAssertGreaterThan(report.expandedCandidateCount, 0)
        XCTAssertTrue(report.expandedTerms.contains("hilarious"))
    }

    func testDenseRetrievalWorksWithNoSharedOrExpandedWords() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let travelID = try insertWindow(
            store: store,
            chatID: 1,
            body: "Them: flights are booked\nMe: I reserved the hotel too",
            memberIDs: [31, 32],
            fromMe: [false, true],
            handleIDs: [10, nil]
        )
        _ = try insertWindow(
            store: store,
            chatID: 2,
            body: "Them: quarterly budget spreadsheet",
            memberIDs: [41],
            fromMe: [false],
            handleIDs: [20]
        )

        let report = try ConversationWindowIndex.search(
            semanticQuery: "vacation",
            scope: ConversationWindowSearchScope(),
            store: store,
            encoder: TestEncoder()
        )
        XCTAssertEqual(report.hits.first?.windowID, travelID)
        XCTAssertEqual(report.exactCandidateCount, 0)
        XCTAssertEqual(report.expandedCandidateCount, 0)
        XCTAssertGreaterThan(report.denseCandidateCount, 0)
    }

    func testMultiConceptLexicalEvidenceOutranksDenseOnlyDistractor() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let relevantID = try insertWindow(
            store: store,
            chatID: 1,
            body: "Them: we are preparing for the trip\nMe: I will book everything tonight",
            memberIDs: [33, 34],
            fromMe: [false, true],
            handleIDs: [10, nil]
        )
        _ = try insertWindow(
            store: store,
            chatID: 2,
            body: "Them: flights and hotel",
            memberIDs: [35],
            fromMe: [false],
            handleIDs: [20]
        )

        let report = try ConversationWindowIndex.search(
            semanticQuery: "vacation planning",
            scope: ConversationWindowSearchScope(),
            store: store,
            encoder: TestEncoder()
        )
        XCTAssertEqual(report.hits.first?.windowID, relevantID)
        XCTAssertGreaterThan(report.expandedCandidateCount, 0)
        XCTAssertGreaterThan(report.denseCandidateCount, 0)
    }

    func testHugePastedDocumentCannotKeywordStuffConversationResults() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try insertWindow(
            store: store,
            chatID: 1,
            body: "vacation planning " + String(repeating: "boilerplate ", count: 2_000),
            memberIDs: [36],
            fromMe: [false],
            handleIDs: [10]
        )
        let exchangeID = try insertWindow(
            store: store,
            chatID: 2,
            body: "Them: we are preparing for the trip\nMe: let's choose flights tonight",
            memberIDs: [37, 38],
            fromMe: [false, true],
            handleIDs: [20, nil]
        )

        let report = try ConversationWindowIndex.search(
            semanticQuery: "vacation planning",
            scope: ConversationWindowSearchScope(),
            store: store,
            encoder: TestEncoder()
        )
        XCTAssertEqual(report.hits.first?.windowID, exchangeID)
    }

    func testSenderAndChatFiltersCannotLeakDistractorWindows() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try insertWindow(
            store: store,
            chatID: 1,
            body: "Them: hilarious punchline",
            memberIDs: [51],
            fromMe: [false],
            handleIDs: [10]
        )
        let allowedID = try insertWindow(
            store: store,
            chatID: 2,
            body: "Them: funny story",
            memberIDs: [61],
            fromMe: [false],
            handleIDs: [20]
        )

        let report = try ConversationWindowIndex.search(
            semanticQuery: "jokes",
            scope: ConversationWindowSearchScope(
                chatIDs: [2],
                fromMe: false,
                senderHandleIDs: [20]
            ),
            store: store,
            encoder: TestEncoder()
        )
        XCTAssertEqual(report.hits.map(\.windowID), [allowedID])
    }

    func testSenderSemanticEvidenceComesFromRequestedSender() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        try insertSourceMessage(
            store: store, rowID: 71, chatID: 1, body: "ordinary status update",
            minuteOffset: 0, isFromMe: false, handleID: 10
        )
        try insertSourceMessage(
            store: store, rowID: 72, chatID: 1, body: "that punchline was hilarious",
            minuteOffset: 1, isFromMe: false, handleID: 20
        )
        let otherPersonJoke = try insertWindow(
            store: store,
            chatID: 1,
            body: "Them: ordinary status update\nThem: that punchline was hilarious",
            memberIDs: [71, 72],
            fromMe: [false, false],
            handleIDs: [10, 20]
        )

        try insertSourceMessage(
            store: store, rowID: 73, chatID: 1, body: "my funny joke has a punchline",
            minuteOffset: 2, isFromMe: false, handleID: 10
        )
        let requestedSenderJoke = try insertWindow(
            store: store,
            chatID: 1,
            body: "Them: my funny joke has a punchline",
            memberIDs: [73],
            fromMe: [false],
            handleIDs: [10]
        )

        let report = try ConversationWindowIndex.search(
            semanticQuery: "jokes",
            scope: ConversationWindowSearchScope(
                chatIDs: [1],
                fromMe: false,
                senderHandleIDs: [10]
            ),
            store: store,
            encoder: TestEncoder()
        )
        XCTAssertEqual(report.hits.first?.windowID, requestedSenderJoke)
        XCTAssertTrue(report.hits.contains(where: { $0.windowID == otherPersonJoke }))
    }

    func testAppleEncoderProvidesUsefulGeneralJokeNeighbors() throws {
        let encoder = AppleWordSemanticEncoder()
        guard encoder.dimension > 0 else { throw XCTSkip("Apple English word embedding unavailable") }
        let expanded = Set(encoder.expandedTerms(for: "joke", neighborsPerTerm: 8))
        XCTAssertFalse(expanded.isDisjoint(with: ["laugh", "funny", "hilarious", "joking", "chuckle"]))
        XCTAssertNotNil(encoder.vector(for: "funny story that made everyone laugh"))
    }

    private func exchangeResult(
        id: Int64,
        chatID: Int64,
        minuteOffset: Int
    ) -> MessageSearch.Result {
        MessageSearch.Result(
            message: Message(
                id: id,
                guid: "message-\(id)",
                date: Date(timeIntervalSince1970: 1_700_000_000 + Double(minuteOffset * 60)),
                isFromMe: false,
                chatRowID: chatID,
                senderHandle: "+15555550100",
                chatStyle: 45,
                chatDisplayName: nil,
                body: "turn \(id)",
                associatedMessageType: 0
            ),
            partnerName: "Test Partner",
            senderName: "Test Sender"
        )
    }

    func testExchangeGroupingCollapsesSameMomentAndKeepsDistinctMoments() throws {
        let bestHero = exchangeResult(id: 10, chatID: 1, minuteOffset: 0)
        // Same chat, 30 minutes later — the SAME moment, must not take a slot.
        let sameMomentHero = exchangeResult(id: 12, chatID: 1, minuteOffset: 30)
        // Same chat but 26 hours later — a distinct moment.
        let laterHero = exchangeResult(id: 30, chatID: 1, minuteOffset: 26 * 60)
        // Different chat minutes after the best hero — a distinct moment.
        let otherChatHero = exchangeResult(id: 40, chatID: 2, minuteOffset: 5)

        let exchanges = MessageExchangeGrouping.distinctExchanges(
            from: [
                MessageExchangeGrouping.Candidate(
                    hero: bestHero,
                    messages: [
                        exchangeResult(id: 9, chatID: 1, minuteOffset: -1),
                        bestHero,
                        exchangeResult(id: 11, chatID: 1, minuteOffset: 1),
                    ]
                ),
                MessageExchangeGrouping.Candidate(
                    hero: sameMomentHero,
                    messages: [
                        sameMomentHero,
                        exchangeResult(id: 13, chatID: 1, minuteOffset: 31),
                    ]
                ),
                MessageExchangeGrouping.Candidate(hero: laterHero, messages: [laterHero]),
                MessageExchangeGrouping.Candidate(hero: otherChatHero, messages: [otherChatHero]),
            ],
            maxExchanges: 6
        )

        // Two candidates from the same session/bucket become ONE result;
        // candidates from different exchanges stay separate results.
        XCTAssertEqual(exchanges.map(\.hero.message.id), [10, 30, 40])

        // The merged runner-up's messages stay attached, chronologically.
        let winner = try XCTUnwrap(exchanges.first)
        XCTAssertEqual(winner.messages.map(\.message.id), [9, 10, 11, 12, 13])
    }

    func testExchangeGroupingHonorsSlotCapAndPerExchangeMessageCap() throws {
        let hero = exchangeResult(id: 110, chatID: 1, minuteOffset: 10)
        let longWindow = (100..<120).map { id in
            id == 110 ? hero : exchangeResult(id: Int64(id), chatID: 1, minuteOffset: id - 100)
        }
        let secondHero = exchangeResult(id: 200, chatID: 2, minuteOffset: 0)
        let thirdHero = exchangeResult(id: 300, chatID: 3, minuteOffset: 0)

        let exchanges = MessageExchangeGrouping.distinctExchanges(
            from: [
                MessageExchangeGrouping.Candidate(hero: hero, messages: longWindow),
                MessageExchangeGrouping.Candidate(hero: secondHero, messages: [secondHero]),
                MessageExchangeGrouping.Candidate(hero: thirdHero, messages: [thirdHero]),
            ],
            maxExchanges: 2
        )

        // Only the two best distinct moments survive the slot cap.
        XCTAssertEqual(exchanges.map(\.hero.message.id), [110, 200])

        // Expansion is bounded and always contains the hero.
        let capped = try XCTUnwrap(exchanges.first)
        XCTAssertEqual(capped.messages.count, MessageExchangeGrouping.maxMessagesPerExchange)
        XCTAssertTrue(capped.messages.contains { $0.message.id == hero.message.id })
    }

    func testFullFixtureBuildCreatesReadyConversationWindows() throws {
        let bundle = Bundle(for: type(of: self))
        guard let chatURL = bundle.url(forResource: "chat", withExtension: "db") else {
            throw XCTSkip("fixture chat.db not bundled")
        }
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try IndexBuilder.buildFullIndex(chatDBURL: chatURL, store: store)
        XCTAssertTrue(try store.conversationWindowsAreReady())
        XCTAssertGreaterThan(try store.conversationWindowCount(), 0)
        XCTAssertEqual(try store.lastWindowedROWID(), try store.lastIndexedROWID())
    }

    func testIncrementalTailRebuildPreservesEveryAffectedChat() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        for index in 0..<4 {
            try insertSourceMessage(
                store: store,
                rowID: Int64(index + 1),
                chatID: 1,
                body: "alpha turn \(index)",
                minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
            try insertSourceMessage(
                store: store,
                rowID: Int64(index + 10),
                chatID: 2,
                body: "beta turn \(index)",
                minuteOffset: index + 10,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 202
            )
        }
        try store.setState(.lastIndexedROWID, value: "13")
        _ = try ConversationWindowIndexer.rebuildAll(store: store)

        try insertSourceMessage(
            store: store,
            rowID: 20,
            chatID: 1,
            body: "new alpha turn",
            minuteOffset: 4,
            isFromMe: true,
            handleID: nil
        )
        try insertSourceMessage(
            store: store,
            rowID: 21,
            chatID: 2,
            body: "new beta turn",
            minuteOffset: 14,
            isFromMe: false,
            handleID: 202
        )
        try store.setState(.lastIndexedROWID, value: "21")
        _ = try ConversationWindowIndexer.rebuildChats(
            [1, 2],
            store: store,
            afterRowID: 13,
            includeEmbeddings: false
        )

        let chatIDsContainingNewRows: [Int64] = try store.dbQueue.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT DISTINCT cw.chat_id
                FROM conversation_window cw
                JOIN window_member wm ON wm.window_id = cw.id
                WHERE wm.message_rowid IN (20, 21)
                ORDER BY cw.chat_id
            """)
        }
        XCTAssertEqual(chatIDsContainingNewRows, [1, 2])
        XCTAssertEqual(try store.lastWindowedROWID(), 21)

        let orphanCount: Int = try store.dbQueue.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*)
                FROM window_member wm
                LEFT JOIN conversation_window cw ON cw.id = wm.window_id
                WHERE cw.id IS NULL
            """) ?? -1
        }
        XCTAssertEqual(orphanCount, 0)
    }

    // MARK: - Incremental == clean rebuild invariant (Codex P1 #1)

    /// Canonical, id-independent description of one persisted window. Two
    /// index states are equivalent exactly when their snapshot sets match.
    private struct WindowSnapshot: Hashable {
        let chatID: Int64
        let startDate: Int64
        let endDate: Int64
        let anchorRowID: Int64
        let messageCount: Int
        let memberRowIDs: [Int64]
        let body: String
    }

    private func windowSnapshots(store: IndexStore) throws -> Set<WindowSnapshot> {
        try store.dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT w.id AS id, w.chat_id AS chat_id, w.start_date AS start_date,
                       w.end_date AS end_date, w.anchor_rowid AS anchor_rowid,
                       w.message_count AS message_count, f.body AS body
                FROM conversation_window w
                JOIN window_fts f ON f.rowid = w.id
            """)
            var output = Set<WindowSnapshot>()
            for row in rows {
                guard let id: Int64 = row["id"],
                      let chatID: Int64 = row["chat_id"],
                      let startDate: Int64 = row["start_date"],
                      let endDate: Int64 = row["end_date"],
                      let anchorRowID: Int64 = row["anchor_rowid"],
                      let messageCount: Int = row["message_count"] else { continue }
                let members = try Int64.fetchAll(db, sql: """
                    SELECT message_rowid FROM window_member
                    WHERE window_id = ? ORDER BY ordinal
                """, arguments: [id])
                output.insert(WindowSnapshot(
                    chatID: chatID,
                    startDate: startDate,
                    endDate: endDate,
                    anchorRowID: anchorRowID,
                    messageCount: messageCount,
                    memberRowIDs: members,
                    body: (row["body"] as String?) ?? ""
                ))
            }
            return output
        }
    }

    private func memberships(_ snapshots: Set<WindowSnapshot>) -> Set<[Int64]> {
        Set(snapshots.map(\.memberRowIDs))
    }

    private func windowIDs(store: IndexStore) throws -> Set<Int64> {
        try store.dbQueue.read { db in
            Set(try Int64.fetchAll(db, sql: "SELECT id FROM conversation_window"))
        }
    }

    /// Exact Codex P1 #1 repro: 12 consecutive messages in one session give
    /// overlapping windows 1–8 and 5–12. Appending message 13 made the old
    /// tail rebuild delete BOTH (each touched the seven-message prefix) but
    /// recreate only 6–13, so messages 1–5 silently left semantic search.
    func testAppendingOneMessageKeepsOlderWindowsSearchable() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        for index in 0..<12 {
            try insertSourceMessage(
                store: store,
                rowID: Int64(index + 1),
                chatID: 1,
                body: "turn \(index)",
                minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        try store.setState(.lastIndexedROWID, value: "12")
        _ = try ConversationWindowIndexer.rebuildAll(store: store)
        XCTAssertEqual(
            memberships(try windowSnapshots(store: store)),
            [[1, 2, 3, 4, 5, 6, 7, 8], [5, 6, 7, 8, 9, 10, 11, 12]]
        )
        let idsBefore = try windowIDs(store: store)

        try insertSourceMessage(
            store: store, rowID: 13, chatID: 1, body: "turn 12",
            minuteOffset: 12, isFromMe: false, handleID: 101
        )
        try store.setState(.lastIndexedROWID, value: "13")
        _ = try ConversationWindowIndexer.rebuildChats(
            [1], store: store, afterRowID: 12, includeEmbeddings: false
        )

        let incremental = try windowSnapshots(store: store)
        XCTAssertTrue(
            try windowIDs(store: store).isSuperset(of: idsBefore),
            "windows whose membership is unchanged must keep their rows"
        )
        XCTAssertEqual(
            Set(incremental.flatMap(\.memberRowIDs)),
            Set(1...13),
            "every message must remain a member of at least one semantic window"
        )

        _ = try ConversationWindowIndexer.rebuildAll(store: store)
        let clean = try windowSnapshots(store: store)
        XCTAssertEqual(incremental, clean)
        XCTAssertEqual(
            memberships(clean),
            [[1, 2, 3, 4, 5, 6, 7, 8], [5, 6, 7, 8, 9, 10, 11, 12], [9, 10, 11, 12, 13]]
        )
    }

    /// Appending in several batches — mid-session growth, growth past one
    /// stride, and fresh sessions — must land on exactly the same windows as
    /// one from-scratch build over the final message set.
    func testIncrementalBatchesMatchCleanRebuildAcrossSessions() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        // Stamp the algorithm version so every batch exercises the
        // incremental path rather than the one-time legacy migration.
        _ = try ConversationWindowIndexer.rebuildAll(store: store)

        var nextRowID: Int64 = 1
        var lastIndexed: Int64 = 0
        func append(minuteOffsets: [Int]) throws {
            let afterRowID = lastIndexed
            for offset in minuteOffsets {
                try insertSourceMessage(
                    store: store,
                    rowID: nextRowID,
                    chatID: 1,
                    body: "exchange turn \(nextRowID)",
                    minuteOffset: offset,
                    isFromMe: nextRowID.isMultiple(of: 2),
                    handleID: nextRowID.isMultiple(of: 2) ? nil : 404
                )
                lastIndexed = nextRowID
                nextRowID += 1
            }
            try store.setState(.lastIndexedROWID, value: String(lastIndexed))
            _ = try ConversationWindowIndexer.rebuildChats(
                [1], store: store, afterRowID: afterRowID, includeEmbeddings: false
            )
        }

        try append(minuteOffsets: [0, 1, 2])
        try append(minuteOffsets: [3, 4, 5, 6, 7, 8])
        try append(minuteOffsets: [120, 121])
        try append(minuteOffsets: [122, 123, 124, 125, 126, 127, 128, 129, 130])
        try append(minuteOffsets: [600])

        let incremental = try windowSnapshots(store: store)
        XCTAssertEqual(Set(incremental.flatMap(\.memberRowIDs)), Set(1..<nextRowID))
        _ = try ConversationWindowIndexer.rebuildAll(store: store)
        XCTAssertEqual(incremental, try windowSnapshots(store: store))
    }

    /// A gap beyond the 45-minute session threshold must still split: the
    /// appended message starts its own window, and the pre-gap session's
    /// window rows survive untouched (same ids — no churn, no re-embedding).
    func testSessionGapStillSplitsWindowsAfterIncrementalAppend() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        for index in 0..<6 {
            try insertSourceMessage(
                store: store,
                rowID: Int64(index + 1),
                chatID: 1,
                body: "turn \(index)",
                minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        try store.setState(.lastIndexedROWID, value: "6")
        _ = try ConversationWindowIndexer.rebuildAll(store: store)
        let idsBefore = try windowIDs(store: store)
        XCTAssertEqual(memberships(try windowSnapshots(store: store)), [[1, 2, 3, 4, 5, 6]])

        try insertSourceMessage(
            store: store, rowID: 7, chatID: 1, body: "much later",
            minuteOffset: 120, isFromMe: false, handleID: 101
        )
        try store.setState(.lastIndexedROWID, value: "7")
        _ = try ConversationWindowIndexer.rebuildChats(
            [1], store: store, afterRowID: 6, includeEmbeddings: false
        )

        let incremental = try windowSnapshots(store: store)
        XCTAssertEqual(memberships(incremental), [[1, 2, 3, 4, 5, 6], [7]])
        XCTAssertTrue(
            try windowIDs(store: store).isSuperset(of: idsBefore),
            "windows before the session gap must not be rewritten"
        )
        _ = try ConversationWindowIndexer.rebuildAll(store: store)
        XCTAssertEqual(incremental, try windowSnapshots(store: store))
    }

    /// The sync pipeline keys on ROWID, so a late-synced row can carry an
    /// earlier date. Here it lands inside a 48-minute gap and bridges two
    /// sessions into one; the incremental result must equal a clean rebuild.
    func testOutOfOrderRowIDArrivalMergesSessionsLikeCleanRebuild() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let offsets = [0, 1, 2, 50, 51, 52]
        for (index, offset) in offsets.enumerated() {
            try insertSourceMessage(
                store: store,
                rowID: Int64(index + 1),
                chatID: 1,
                body: "turn \(index)",
                minuteOffset: offset,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        try store.setState(.lastIndexedROWID, value: "6")
        _ = try ConversationWindowIndexer.rebuildAll(store: store)
        XCTAssertEqual(
            memberships(try windowSnapshots(store: store)),
            [[1, 2, 3], [4, 5, 6]]
        )

        try insertSourceMessage(
            store: store, rowID: 7, chatID: 1, body: "late sync",
            minuteOffset: 25, isFromMe: true, handleID: nil
        )
        try store.setState(.lastIndexedROWID, value: "7")
        _ = try ConversationWindowIndexer.rebuildChats(
            [1], store: store, afterRowID: 6, includeEmbeddings: false
        )

        let incremental = try windowSnapshots(store: store)
        XCTAssertEqual(memberships(incremental), [[1, 2, 3, 7, 4, 5, 6]])
        _ = try ConversationWindowIndexer.rebuildAll(store: store)
        XCTAssertEqual(incremental, try windowSnapshots(store: store))
    }

    /// A store written by the old tail-prefix algorithm can already be
    /// misaligned and missing messages; grid-aligned incremental repair
    /// assumes a clean baseline and would preserve that damage forever
    /// (Codex re-review P1). Stores without the current algorithm-version
    /// stamp get one full window rebuild from the message mirror.
    func testLegacyMisalignedStoreGetsOneFullWindowRebuild() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        for index in 0..<13 {
            try insertSourceMessage(
                store: store,
                rowID: Int64(index + 1),
                chatID: 1,
                body: "turn \(index)",
                minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        try store.setState(.lastIndexedROWID, value: "13")
        try store.setState(.lastWindowedROWID, value: "13")

        // The old algorithm left this 13-message session with a single
        // misaligned 6–13 window: messages 1–5 belong to no window.
        try store.dbQueue.write { db in
            try db.execute(sql: "DELETE FROM window_member")
            try db.execute(sql: "DELETE FROM window_fts")
            try db.execute(sql: "DELETE FROM conversation_window")
        }
        try insertWindow(
            store: store,
            chatID: 1,
            body: (5..<13).map { "turn \($0)" }.joined(separator: "\n"),
            memberIDs: Array(6...13),
            fromMe: (5..<13).map { $0.isMultiple(of: 2) },
            handleIDs: (5..<13).map { $0.isMultiple(of: 2) ? nil : 101 }
        )
        try store.setState(.windowAlgorithmVersion, value: "1")

        try insertSourceMessage(
            store: store, rowID: 14, chatID: 1, body: "turn 13",
            minuteOffset: 13, isFromMe: false, handleID: 101
        )
        try store.setState(.lastIndexedROWID, value: "14")
        _ = try ConversationWindowIndexer.rebuildChats(
            [1], store: store, afterRowID: 13, includeEmbeddings: false
        )

        let migrated = try windowSnapshots(store: store)
        XCTAssertEqual(
            memberships(migrated),
            [[1, 2, 3, 4, 5, 6, 7, 8], [5, 6, 7, 8, 9, 10, 11, 12], [9, 10, 11, 12, 13, 14]]
        )
        XCTAssertEqual(
            try store.state(.windowAlgorithmVersion),
            String(ConversationWindowIndexer.algorithmVersion)
        )
        _ = try ConversationWindowIndexer.rebuildAll(store: store)
        XCTAssertEqual(migrated, try windowSnapshots(store: store))
    }

    /// chat.db stores legacy rows in seconds and modern rows in nanoseconds,
    /// so raw keyset order can diverge from chronology: a late arrival can
    /// land raw-between two messages that were adjacent when their window
    /// was built, splitting that session (Codex re-review P2). The stale
    /// crossing window must not survive next to the rebuilt ones.
    func testMixedTimestampArrivalCannotStrandAWindowAcrossASessionBreak() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let nano: Int64 = 1_000_000_000
        try insertSourceMessageRawDate(
            store: store, rowID: 1, chatID: 1, body: "legacy turn",
            rawDate: 500_000_000, isFromMe: false, handleID: 101
        )
        // One minute after row 1 chronologically, but nanosecond-format, so
        // it sorts after every seconds-format row.
        try insertSourceMessageRawDate(
            store: store, rowID: 2, chatID: 1, body: "modern turn",
            rawDate: 500_000_060 * nano, isFromMe: true, handleID: nil
        )
        try store.setState(.lastIndexedROWID, value: "2")
        _ = try ConversationWindowIndexer.rebuildAll(store: store)
        XCTAssertEqual(memberships(try windowSnapshots(store: store)), [[1, 2]])

        // A late-synced seconds-format row lands raw-between them, one hour
        // after row 1: the old [1, 2] window now crosses a session break.
        try insertSourceMessageRawDate(
            store: store, rowID: 3, chatID: 1, body: "late legacy turn",
            rawDate: 500_003_600, isFromMe: false, handleID: 101
        )
        try store.setState(.lastIndexedROWID, value: "3")
        _ = try ConversationWindowIndexer.rebuildChats(
            [1], store: store, afterRowID: 2, includeEmbeddings: false
        )

        let incremental = try windowSnapshots(store: store)
        XCTAssertEqual(memberships(incremental), [[1], [3, 2]])
        _ = try ConversationWindowIndexer.rebuildAll(store: store)
        XCTAssertEqual(incremental, try windowSnapshots(store: store))
    }

    /// A legacy store whose checkpoints are already at parity never reaches
    /// the incremental rebuild, so the one-time migration must also fire
    /// from the sync path's no-work branch (Codex re-review P1).
    func testCaughtUpLegacyStoreStillMigratesOnSync() throws {
        let bundle = Bundle(for: type(of: self))
        guard let chatURL = bundle.url(forResource: "chat", withExtension: "db") else {
            throw XCTSkip("fixture chat.db not bundled")
        }
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try IndexBuilder.buildFullIndex(chatDBURL: chatURL, store: store)
        let healthy = try windowSnapshots(store: store)
        XCTAssertFalse(healthy.isEmpty)

        // Simulate the state the old algorithm leaves behind: windows are
        // damaged, no version stamp, and both checkpoints already match
        // chat.db — the rowid-keyed path sees nothing to do.
        try store.dbQueue.write { db in
            try db.execute(sql: "DELETE FROM window_member")
            try db.execute(sql: "DELETE FROM window_fts")
            try db.execute(sql: "DELETE FROM conversation_window")
        }
        try store.setState(.windowAlgorithmVersion, value: "1")

        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: chatURL, store: store), 0)
        XCTAssertEqual(try windowSnapshots(store: store), healthy)
        XCTAssertEqual(
            try store.state(.windowAlgorithmVersion),
            String(ConversationWindowIndexer.algorithmVersion)
        )
    }

    /// An interrupted window rebuild leaves the checkpoint at 0; if new
    /// rows then arrive, the tail path alone would re-window only their
    /// chats and advance the checkpoint past every chat the interrupted
    /// pass never reached (Codex re-review round 4). The sync pass must
    /// notice the trailing checkpoint and rebuild the window corpus.
    func testInterruptedWindowRebuildHealsEvenWhenNewRowsArrive() throws {
        let bundle = Bundle(for: type(of: self))
        guard let chatURL = bundle.url(forResource: "chat", withExtension: "db") else {
            throw XCTSkip("fixture chat.db not bundled")
        }
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try IndexBuilder.buildFullIndex(chatDBURL: chatURL, store: store)
        let healthy = try windowSnapshots(store: store)
        let fullyIndexed = try store.lastIndexedROWID()

        // Simulate a pass that committed message FTS but died mid window
        // rebuild (corpus wiped, checkpoint reset), after which new rows
        // arrive — the artificial setback makes the fixture look newer.
        try store.dbQueue.write { db in
            try db.execute(sql: "DELETE FROM window_member")
            try db.execute(sql: "DELETE FROM window_fts")
            try db.execute(sql: "DELETE FROM conversation_window")
        }
        try store.setState(.lastWindowedROWID, value: "0")
        try store.setState(.lastIndexedROWID, value: String(fullyIndexed - 2))

        XCTAssertGreaterThan(try IndexBuilder.catchUp(chatDBURL: chatURL, store: store), 0)
        XCTAssertEqual(try windowSnapshots(store: store), healthy)
        XCTAssertTrue(try store.conversationWindowsAreReady())
    }

    /// Encoder whose vector computation swaps the window out from under the
    /// backfill, the way a concurrent incremental rebuild or migration can:
    /// the freed window id is reused for a different exchange.
    private final class WindowSwappingEncoder: @unchecked Sendable, SemanticTextEncoding {
        let dimension = 3
        private let store: IndexStore
        private let windowID: Int64
        private let replacementBody: String

        init(store: IndexStore, windowID: Int64, replacementBody: String) {
            self.store = store
            self.windowID = windowID
            self.replacementBody = replacementBody
        }

        func vector(for text: String) -> [Float]? {
            try? store.dbQueue.write { [windowID, replacementBody] db in
                try db.execute(
                    sql: "DELETE FROM window_fts WHERE rowid = ?",
                    arguments: [windowID]
                )
                try db.execute(
                    sql: "INSERT INTO window_fts(rowid, body) VALUES (?, ?)",
                    arguments: [windowID, replacementBody]
                )
            }
            return [1, 0, 0]
        }

        func expandedTerms(for text: String, neighborsPerTerm: Int) -> [String] { [] }
    }

    /// The embedding backfill encodes outside the store's write lock; a
    /// rebuild can delete and recreate windows meanwhile, and SQLite reuses
    /// freed ids. The computed vector must never attach to a window whose
    /// body is no longer the text that was encoded (Codex re-review P2).
    func testBackfillCannotAttachVectorToARebuiltWindow() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let windowID: Int64 = try store.dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO conversation_window(
                    chat_id, start_date, end_date, anchor_rowid, message_count,
                    has_from_me, has_from_other, embedding, embedding_hash,
                    embedding_dimensions
                ) VALUES (1, 1, 1, 11, 1, 0, 1, NULL, NULL, 0)
            """)
            let id = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO window_fts(rowid, body) VALUES (?, ?)",
                arguments: [id, "Them: the punchline was hilarious"]
            )
            try db.execute(sql: """
                INSERT INTO window_member(window_id, message_rowid, ordinal, is_from_me, handle_id)
                VALUES (?, 11, 0, 0, 101)
            """, arguments: [id])
            return id
        }

        let encoder = WindowSwappingEncoder(
            store: store,
            windowID: windowID,
            replacementBody: "Them: quarterly budget spreadsheet"
        )
        _ = try ConversationWindowIndexer.backfillEmbeddings(
            store: store, limit: 8, encoder: encoder
        )

        let embedding: Data? = try store.dbQueue.read { db in
            try Data.fetchOne(db, sql: """
                SELECT embedding FROM conversation_window WHERE id = ?
            """, arguments: [windowID])
        }
        XCTAssertNil(
            embedding,
            "a vector encoded for the old body must not attach to the replacement window"
        )
    }

    // MARK: - Interrupted window phase recovery (Codex P1 #4)

    /// Minimal real chat.db for end-to-end `IndexBuilder` tests: exactly the
    /// tables and columns the builder's SELECT touches. `balloon_bundle_id`
    /// and `message_attachment_join` are intentionally absent — the builder
    /// probes for both and substitutes defaults.
    private func makeSourceChatDB(at url: URL) throws -> DatabaseQueue {
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE message (
                    -- AUTOINCREMENT like the real chat.db: catch-up's
                    -- provenance invariants read sqlite_sequence, and the
                    -- fixture must exercise them rather than skip them.
                    ROWID INTEGER PRIMARY KEY AUTOINCREMENT,
                    guid TEXT,
                    text TEXT,
                    attributedBody BLOB,
                    date INTEGER,
                    is_from_me INTEGER NOT NULL DEFAULT 0,
                    handle_id INTEGER,
                    associated_message_type INTEGER NOT NULL DEFAULT 0,
                    date_edited INTEGER NOT NULL DEFAULT 0,
                    date_retracted INTEGER NOT NULL DEFAULT 0
                )
            """)
            try db.execute(sql: """
                CREATE TABLE chat_message_join (
                    chat_id INTEGER,
                    message_id INTEGER
                )
            """)
            // chat / handle / chat_handle_join exist so FTSSearcher's join
            // targets resolve against the synthetic source. Tests that never
            // run the search path simply leave them empty.
            try db.execute(sql: """
                CREATE TABLE chat (
                    ROWID INTEGER PRIMARY KEY,
                    guid TEXT,
                    style INTEGER,
                    chat_identifier TEXT,
                    service_name TEXT,
                    display_name TEXT
                )
            """)
            try db.execute(sql: """
                CREATE TABLE handle (
                    ROWID INTEGER PRIMARY KEY,
                    id TEXT,
                    country TEXT,
                    service TEXT
                )
            """)
            try db.execute(sql: """
                CREATE TABLE chat_handle_join (
                    chat_id INTEGER,
                    handle_id INTEGER
                )
            """)
        }
        return queue
    }

    /// Register a chat row in the synthetic source so FTSSearcher's
    /// `JOIN chat` resolves and results carry this display name.
    private func insertSourceChat(
        _ queue: DatabaseQueue,
        chatID: Int64,
        displayName: String
    ) throws {
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO chat (ROWID, guid, style, chat_identifier, service_name, display_name)
                VALUES (?, ?, 43, ?, 'iMessage', ?)
            """, arguments: [
                chatID, "iMessage;+;synthetic-chat-\(chatID)",
                "synthetic-chat-\(chatID)", displayName,
            ])
        }
    }

    private func appendSourceRow(
        _ queue: DatabaseQueue,
        rowID: Int64,
        chatID: Int64?,
        body: String,
        minuteOffset: Int,
        isFromMe: Bool,
        handleID: Int64?,
        guid: String? = nil
    ) throws {
        try appendSourceRow(
            queue, rowID: rowID, chatID: chatID, body: body,
            date: Date(timeIntervalSince1970: 1_700_000_000 + Double(minuteOffset * 60)),
            isFromMe: isFromMe, handleID: handleID, guid: guid
        )
    }

    private func appendSourceRow(
        _ queue: DatabaseQueue,
        rowID: Int64,
        chatID: Int64?,
        body: String,
        date: Date,
        isFromMe: Bool,
        handleID: Int64?,
        guid: String? = nil
    ) throws {
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO message(
                    ROWID, guid, text, date, is_from_me, handle_id,
                    associated_message_type
                ) VALUES (?, ?, ?, ?, ?, ?, 0)
            """, arguments: [
                rowID, guid ?? "message-\(rowID)", body,
                MessageDate.nanosecondsSinceMacEpoch(from: date),
                isFromMe ? 1 : 0, handleID,
            ])
            if let chatID {
                try db.execute(
                    sql: "INSERT INTO chat_message_join(chat_id, message_id) VALUES (?, ?)",
                    arguments: [chatID, rowID]
                )
            }
        }
    }

    private func persistedWindowCount(store: IndexStore) throws -> Int {
        try store.dbQueue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation_window") ?? -1
        }
    }

    /// Build the exact Codex P1 #4 precondition: message FTS committed
    /// through row 14 while conversation windows (and their checkpoint)
    /// cover only rows 1–12 — the state a crash leaves between catchUp's
    /// per-batch ingestion checkpoints and its window phase. Chat 1
    /// (rows 1–8) is fully windowed and untouched by the gap; chat 2's
    /// rows 13–14 sit in message FTS but belong to no window.
    private func makeInterruptedWindowPhaseFixture(
        in directory: URL,
        gapChatID: Int64? = 2
    ) throws -> (source: DatabaseQueue, sourceURL: URL, store: IndexStore) {
        let sourceURL = directory.appending(path: "chat.db")
        let source = try makeSourceChatDB(at: sourceURL)
        for index in 0..<8 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        for index in 0..<4 {
            try appendSourceRow(
                source, rowID: Int64(index + 9), chatID: 2,
                body: "beta turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 202
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.lastWindowedROWID(), 12)

        // The gap: rows 13–14 reach the source and the message mirror
        // (batch checkpoints commit before the window phase runs), but
        // the process dies before any window work happens.
        for (rowID, offset) in [(Int64(13), 4), (14, 5)] {
            try appendSourceRow(
                source, rowID: rowID, chatID: gapChatID,
                body: "beta turn \(offset)", minuteOffset: offset,
                isFromMe: rowID.isMultiple(of: 2),
                handleID: rowID.isMultiple(of: 2) ? nil : 202
            )
            try insertSourceMessage(
                store: store, rowID: rowID, chatID: gapChatID,
                body: "beta turn \(offset)", minuteOffset: offset,
                isFromMe: rowID.isMultiple(of: 2),
                handleID: rowID.isMultiple(of: 2) ? nil : 202
            )
        }
        try store.setState(.lastIndexedROWID, value: "14")
        return (source, sourceURL, store)
    }

    /// Plant a recognizable embedding on one of a chat's windows so tests
    /// can tell whether that window ROW survived a sync: a full-store
    /// rebuild wipes it, a targeted resume must leave untouched chats'
    /// windows (ids, backfilled vectors) in place.
    private func plantMarkerEmbedding(
        store: IndexStore,
        chatID: Int64
    ) throws -> (id: Int64, marker: Data) {
        let marker = Data([0xBE, 0xEF, 0xBE, 0xEF])
        let id = try XCTUnwrap(try store.dbQueue.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT id FROM conversation_window WHERE chat_id = ? ORDER BY id LIMIT 1
            """, arguments: [chatID])
        })
        try store.dbQueue.write { db in
            try db.execute(
                sql: "UPDATE conversation_window SET embedding = ? WHERE id = ?",
                arguments: [marker, id]
            )
        }
        return (id, marker)
    }

    private func embedding(store: IndexStore, windowID: Int64) throws -> Data? {
        try store.dbQueue.read { db in
            try Data.fetchOne(
                db,
                sql: "SELECT embedding FROM conversation_window WHERE id = ?",
                arguments: [windowID]
            )
        }
    }

    /// Exact Codex audit P1 #4 repro: windows complete through row 12,
    /// message FTS through row 14 (chat 2's rows 13–14 never windowed),
    /// and row 15 arrives in chat 3 before the restart. The next sync
    /// must still window the gap rows — selecting affected chats from
    /// the message checkpoint would skip chat 2 (touched only by rows
    /// between the two checkpoints) and then advance the window
    /// checkpoint past it forever. The healed corpus must equal a clean
    /// build of the same source.
    func testRestartAfterInterruptedWindowPhaseWindowsTheGapChats() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "Hourglass-window-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, sourceURL, store) = try makeInterruptedWindowPhaseFixture(in: directory)

        // Row 15 arrives in a different chat before the restart, so the
        // sync pass has fresh mail and cannot rely on a no-work repair.
        try appendSourceRow(
            source, rowID: 15, chatID: 3, body: "gamma turn 0",
            minuteOffset: 0, isFromMe: false, handleID: 303
        )

        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 1)

        let healed = try windowSnapshots(store: store)
        XCTAssertTrue(
            Set(healed.flatMap(\.memberRowIDs)).isSuperset(of: [13, 14, 15]),
            "rows between the window and message checkpoints must be windowed"
        )
        XCTAssertEqual(try store.lastWindowedROWID(), 15)
        XCTAssertTrue(try store.conversationWindowsAreReady())
        XCTAssertEqual(
            try persistedWindowCount(store: store), healed.count,
            "no two persisted windows may describe the same exchange"
        )

        let freshStore = try IndexStore(url: directory.appending(path: "clean.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: freshStore)
        XCTAssertEqual(healed, try windowSnapshots(store: freshStore))
    }

    /// The recovery must resume from the windows' own checkpoint, not
    /// rebuild the whole corpus: only a sliver was missed, so chats with
    /// no row past that checkpoint keep their window rows — and their
    /// backfilled embeddings — in place.
    func testWindowResumeLeavesUntouchedChatsInPlace() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "Hourglass-window-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, sourceURL, store) = try makeInterruptedWindowPhaseFixture(in: directory)
        let (markerID, marker) = try plantMarkerEmbedding(store: store, chatID: 1)

        try appendSourceRow(
            source, rowID: 15, chatID: 3, body: "gamma turn 0",
            minuteOffset: 0, isFromMe: false, handleID: 303
        )
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 1)

        XCTAssertEqual(
            try embedding(store: store, windowID: markerID), marker,
            "an untouched chat's windows must not be rebuilt (and its backfilled vectors must not be wiped) when only a sliver of the corpus was missed"
        )
        XCTAssertEqual(try store.lastWindowedROWID(), 15)
        let healed = try windowSnapshots(store: store)
        let freshStore = try IndexStore(url: directory.appending(path: "clean.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: freshStore)
        XCTAssertEqual(healed, try windowSnapshots(store: freshStore))
    }

    /// A resume killed between chats — one gap chat's tail already
    /// committed, the checkpoint not yet advanced — must finish
    /// idempotently on the next sync pass: the twice-processed chat gains
    /// no duplicate windows, the remaining chat is windowed, untouched
    /// chats stay in place, and the checkpoint advances only now. This
    /// exercises the no-work repair branch (no new source rows).
    func testResumeKilledBetweenChatsFinishesIdempotently() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "Hourglass-window-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, sourceURL, store) = try makeInterruptedWindowPhaseFixture(in: directory)

        // Row 15 reached both the source and the message mirror before the
        // killed resume ran, so the retry sees no new mail at all.
        try appendSourceRow(
            source, rowID: 15, chatID: 3, body: "gamma turn 0",
            minuteOffset: 0, isFromMe: false, handleID: 303
        )
        try insertSourceMessage(
            store: store, rowID: 15, chatID: 3, body: "gamma turn 0",
            minuteOffset: 0, isFromMe: false, handleID: 303
        )
        try store.setState(.lastIndexedROWID, value: "15")
        let (markerID, marker) = try plantMarkerEmbedding(store: store, chatID: 1)

        // The killed resume already committed chat 2's tail rebuild…
        _ = try ConversationWindowIndexer.rebuildChats(
            [2], store: store, afterRowID: 12, includeEmbeddings: false
        )
        // …but died before every affected chat was done, so the window
        // checkpoint it would have published never landed.
        try store.setState(.lastWindowedROWID, value: "12")

        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)

        let healed = try windowSnapshots(store: store)
        XCTAssertTrue(Set(healed.flatMap(\.memberRowIDs)).isSuperset(of: [13, 14, 15]))
        XCTAssertEqual(
            try persistedWindowCount(store: store), healed.count,
            "re-running an already-committed chat's tail rebuild must not double-window it"
        )
        XCTAssertEqual(try store.lastWindowedROWID(), 15)
        XCTAssertTrue(try store.conversationWindowsAreReady())
        XCTAssertEqual(try embedding(store: store, windowID: markerID), marker)

        let freshStore = try IndexStore(url: directory.appending(path: "clean.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: freshStore)
        XCTAssertEqual(healed, try windowSnapshots(store: freshStore))
    }

    /// Gap rows that belong to no chat are never windowed by any build
    /// path, so the resume must advance the window checkpoint past them
    /// without touching the corpus — not fall back to a full rebuild.
    func testResumeAdvancesPastChatlessGapRowsWithoutRebuilding() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "Hourglass-window-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, sourceURL, store) = try makeInterruptedWindowPhaseFixture(
            in: directory, gapChatID: nil
        )
        let (markerID, marker) = try plantMarkerEmbedding(store: store, chatID: 1)
        let before = try windowSnapshots(store: store)

        // The new arrival is chatless too: the resume has nothing to
        // window, yet must still record parity.
        try appendSourceRow(
            source, rowID: 15, chatID: nil, body: "gamma turn 0",
            minuteOffset: 0, isFromMe: false, handleID: 303
        )
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 1)

        XCTAssertEqual(try store.lastWindowedROWID(), 15)
        XCTAssertTrue(try store.conversationWindowsAreReady())
        XCTAssertEqual(try windowSnapshots(store: store), before)
        XCTAssertEqual(try embedding(store: store, windowID: markerID), marker)
    }

    /// One interim development build stamped algorithm version 2 while its
    /// full rebuild could still die between wiping the corpus and
    /// resetting the checkpoint, leaving a positive checkpoint over
    /// missing chats. A stamp older than the current provenance version
    /// therefore cannot vouch for its checkpoint and must take one full
    /// rebuild instead of a trusted targeted resume (Codex review).
    func testPreProvenanceStampCannotVouchForItsCheckpoint() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "Hourglass-window-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, sourceURL, store) = try makeInterruptedWindowPhaseFixture(in: directory)

        // The pre-atomic interrupted rebuild wiped chat 1's windows while
        // the stale checkpoint still claims coverage through row 12.
        try store.dbQueue.write { db in
            try db.execute(sql: """
                DELETE FROM window_fts
                WHERE rowid IN (SELECT id FROM conversation_window WHERE chat_id = 1)
            """)
            try db.execute(sql: """
                DELETE FROM window_member
                WHERE window_id IN (SELECT id FROM conversation_window WHERE chat_id = 1)
            """)
            try db.execute(sql: "DELETE FROM conversation_window WHERE chat_id = 1")
        }
        try store.setState(.windowAlgorithmVersion, value: "2")

        try appendSourceRow(
            source, rowID: 15, chatID: 3, body: "gamma turn 0",
            minuteOffset: 0, isFromMe: false, handleID: 303
        )
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 1)

        let healed = try windowSnapshots(store: store)
        XCTAssertTrue(
            Set(healed.flatMap(\.memberRowIDs)).isSuperset(of: Set(1...8)),
            "a chat wiped by the pre-atomic rebuild must be re-windowed"
        )
        XCTAssertEqual(
            try store.state(.windowAlgorithmVersion),
            String(ConversationWindowIndexer.algorithmVersion)
        )
        let freshStore = try IndexStore(url: directory.appending(path: "clean.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: freshStore)
        XCTAssertEqual(healed, try windowSnapshots(store: freshStore))
    }

    /// A chat-less gap (rows that never got a chat_message_join entry)
    /// must not shortcut past the one-time legacy migration: advancing
    /// the window checkpoint at a stale stamp would publish readiness
    /// over a damaged corpus until the next idle pass (Codex review).
    func testChatlessGapDoesNotBypassLegacyMigration() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "Hourglass-window-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, sourceURL, store) = try makeInterruptedWindowPhaseFixture(
            in: directory, gapChatID: nil
        )

        // Legacy damage: chat 2 has no windows at all.
        try store.dbQueue.write { db in
            try db.execute(sql: """
                DELETE FROM window_fts
                WHERE rowid IN (SELECT id FROM conversation_window WHERE chat_id = 2)
            """)
            try db.execute(sql: """
                DELETE FROM window_member
                WHERE window_id IN (SELECT id FROM conversation_window WHERE chat_id = 2)
            """)
            try db.execute(sql: "DELETE FROM conversation_window WHERE chat_id = 2")
        }
        try store.setState(.windowAlgorithmVersion, value: "1")

        try appendSourceRow(
            source, rowID: 15, chatID: nil, body: "gamma turn 0",
            minuteOffset: 0, isFromMe: false, handleID: 303
        )
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 1)

        let healed = try windowSnapshots(store: store)
        XCTAssertTrue(
            Set(healed.flatMap(\.memberRowIDs)).isSuperset(of: Set(9...12)),
            "the legacy migration must not be bypassed by a chat-less gap"
        )
        XCTAssertEqual(
            try store.state(.windowAlgorithmVersion),
            String(ConversationWindowIndexer.algorithmVersion)
        )
        XCTAssertEqual(try store.lastWindowedROWID(), 15)
        XCTAssertTrue(try store.conversationWindowsAreReady())
        let freshStore = try IndexStore(url: directory.appending(path: "clean.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: freshStore)
        XCTAssertEqual(healed, try windowSnapshots(store: freshStore))
    }

    /// A gap row's chat assignment can change between the interrupted
    /// pass and the retry (the recent-window refresh re-snapshots mirror
    /// rows in place). When the former chat keeps a committed window
    /// referencing the row but owns no mirror row past the checkpoint,
    /// no tail rebuild would ever visit it — the resume must detect the
    /// orphaned stale window and fall back to a full rebuild (Codex
    /// review).
    func testGapRowsReHomedToAnotherChatForceFullRecovery() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "Hourglass-window-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (source, sourceURL, store) = try makeInterruptedWindowPhaseFixture(in: directory)

        // The killed resume already committed chat 2's tail, so its
        // windows reference the gap rows 13–14…
        _ = try ConversationWindowIndexer.rebuildChats(
            [2], store: store, afterRowID: 12, includeEmbeddings: false
        )
        try store.setState(.lastWindowedROWID, value: "12")
        // …then both gap rows were re-homed to chat 3 in the source, and
        // the recent-window refresh mirrored the change before the retry.
        try source.write { db in
            try db.execute(sql: "UPDATE chat_message_join SET chat_id = 3 WHERE message_id IN (13, 14)")
        }
        try store.dbQueue.write { db in
            try db.execute(sql: "UPDATE message_meta SET chat_id = 3 WHERE rowid IN (13, 14)")
        }

        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)

        let healed = try windowSnapshots(store: store)
        for snapshot in healed where !Set(snapshot.memberRowIDs).isDisjoint(with: [13, 14]) {
            XCTAssertEqual(
                snapshot.chatID, 3,
                "re-homed rows must not stay searchable under their former chat"
            )
        }
        XCTAssertEqual(try store.lastWindowedROWID(), 14)
        XCTAssertTrue(try store.conversationWindowsAreReady())
        let freshStore = try IndexStore(url: directory.appending(path: "clean.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: freshStore)
        XCTAssertEqual(healed, try windowSnapshots(store: freshStore))
    }

    /// The recent-window refresh re-snapshots mirror rows in place, which
    /// can re-home a gap row mid-recovery — the exact mutation the
    /// targeted resume cannot reason about (Codex review). While the
    /// window checkpoint trails message FTS the refresh must defer, and
    /// it must run normally again once recovery has caught up.
    func testRecentRefreshDefersWhileWindowRecoveryPending() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "Hourglass-window-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appending(path: "chat.db")
        let source = try makeSourceChatDB(at: sourceURL)

        // Recent dates so the 30-day refresh window covers every row.
        let now = Date()
        for index in 0..<4 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)",
                date: now.addingTimeInterval(Double(-3600 + index * 60)),
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.lastWindowedROWID(), 4)

        // Gap: row 5 reaches the source and the message mirror, but the
        // process dies before the window phase.
        let gapDate = now.addingTimeInterval(-50 * 60)
        try appendSourceRow(
            source, rowID: 5, chatID: 2, body: "beta turn 0",
            date: gapDate, isFromMe: false, handleID: 202
        )
        try insertSourceMessageRawDate(
            store: store, rowID: 5, chatID: 2, body: "beta turn 0",
            rawDate: MessageDate.nanosecondsSinceMacEpoch(from: gapDate),
            isFromMe: false, handleID: 202
        )
        try store.setState(.lastIndexedROWID, value: "5")

        // A recent edit re-homes row 1 in the source before the retry.
        try source.write { db in
            try db.execute(sql: "UPDATE chat_message_join SET chat_id = 9 WHERE message_id = 1")
        }

        // Mid-recovery the refresh must not touch the mirror.
        XCTAssertEqual(
            try IndexBuilder.refreshRecentWindow(chatDBURL: sourceURL, store: store, days: 30),
            0,
            "the recent refresh must defer while window recovery is pending"
        )
        let midRecoveryChatID: Int64? = try store.dbQueue.read { db in
            try Int64.fetchOne(db, sql: "SELECT chat_id FROM message_meta WHERE rowid = 1")
        }
        XCTAssertEqual(midRecoveryChatID, 1)

        // The next sync completes recovery…
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)
        XCTAssertEqual(try store.lastWindowedROWID(), 5)
        XCTAssertTrue(try store.conversationWindowsAreReady())

        // …after which the refresh applies the edit as usual.
        XCTAssertGreaterThan(
            try IndexBuilder.refreshRecentWindow(chatDBURL: sourceURL, store: store, days: 30),
            0
        )
        let refreshedChatID: Int64? = try store.dbQueue.read { db in
            try Int64.fetchOne(db, sql: "SELECT chat_id FROM message_meta WHERE rowid = 1")
        }
        XCTAssertEqual(refreshedChatID, 9)
    }

    // MARK: - Source identity (Codex audit P1 #3)

    private var emptyContacts: ResolvedContacts {
        ResolvedContacts(byHandle: [:], allContacts: [])
    }

    private func makeSourceDirectory() throws -> (directory: URL, sourceURL: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "Hourglass-window-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, directory.appending(path: "chat.db"))
    }

    /// Delete the source file (and any journal siblings) so a new database
    /// can be created at the same path — the restore-from-backup shape.
    private func removeSourceFile(at url: URL) {
        try? FileManager.default.removeItem(at: url)
        for suffix in ["-wal", "-shm", "-journal"] {
            try? FileManager.default.removeItem(
                at: URL(fileURLWithPath: url.path + suffix)
            )
        }
    }

    private func mirrorGUIDs(store: IndexStore) throws -> [String?] {
        try store.dbQueue.read { db in
            try Row.fetchAll(db, sql: "SELECT guid FROM message_meta ORDER BY rowid")
                .map { $0["guid"] as String? }
        }
    }

    /// The audit's P1 #3 repro: the user restores a DIFFERENT chat.db at the
    /// same path, with overlapping ROWIDs under different GUIDs/bodies/chats.
    /// Pre-fix, `last >= live` reads as `.ready` and the FTS path serves the
    /// OLD mirror body joined to the NEW source's chat membership — old text
    /// under the wrong chat, silently. The store must instead report stale,
    /// refuse the FTS path, rebuild through the existing full-build path, and
    /// afterwards serve only what the new database actually contains.
    func testReplacedSourceRefusesToServeRebuildsAndMatchesTheNewDatabase() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // Source A: four messages in "Alpha Chat".
        let sourceA = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(sourceA, chatID: 1, displayName: "Alpha Chat")
        for index in 0..<4 {
            try appendSourceRow(
                sourceA, rowID: Int64(index + 1), chatID: 1,
                body: "alpha secret plan \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.freshness(against: ChatDatabase(url: sourceURL)), .ready)

        // Replacement: source B at the same path. Same MAX(ROWID), different
        // GUIDs, different bodies, different chat.
        removeSourceFile(at: sourceURL)
        let sourceB = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(sourceB, chatID: 9, displayName: "Bravo Chat")
        for index in 0..<4 {
            try appendSourceRow(
                sourceB, rowID: Int64(index + 1), chatID: 9,
                body: "bravo payload \(index)", minuteOffset: index,
                isFromMe: false, handleID: 901,
                guid: "replacement-\(index + 1)"
            )
        }

        let replacedDB = try ChatDatabase(url: sourceURL)
        let fts = FTSSearcher(store: store, chatDB: replacedDB, contacts: emptyContacts)

        // Production serving decision (SearchViewModel.search / NL
        // shouldUseFTS): mirror hits are served iff freshness == .ready.
        // Pre-fix this branch runs and shows the exact audit symptom.
        let freshness = try store.freshness(against: replacedDB)
        if freshness == .ready {
            let served = try fts.search(phrase: "alpha secret")
            for result in served {
                XCTAssertFalse(
                    result.message.body.contains("alpha"),
                    """
                    AUDIT P1 #3 REPRO: stale mirror body "\(result.message.body)" \
                    served under the replaced source's chat "\(result.partnerName)"
                    """
                )
            }
        }
        XCTAssertEqual(
            freshness, .stale,
            "a mirror built from a different database must refuse to serve"
        )
        XCTAssertFalse(
            try store.verifySourceIdentity(source: replacedDB.dbQueue)
        )

        // The sync loop's next tick rebuilds through the existing full path.
        let rebuilt = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(rebuilt, 4, "replacement must trigger a full rebuild over source B")
        XCTAssertEqual(try store.indexedRowCount(), 4)
        XCTAssertEqual(
            try mirrorGUIDs(store: store),
            ["replacement-1", "replacement-2", "replacement-3", "replacement-4"]
        )
        XCTAssertEqual(try store.freshness(against: replacedDB), .ready)

        // Every served body now matches source B, under source B's chat.
        XCTAssertTrue(
            try fts.search(phrase: "alpha").isEmpty,
            "no trace of the replaced database may be served"
        )
        let served = try fts.search(phrase: "bravo")
        XCTAssertEqual(Set(served.map(\.message.id)), [1, 2, 3, 4])
        for result in served {
            XCTAssertEqual(result.message.body, "bravo payload \(result.message.id - 1)")
            XCTAssertEqual(result.partnerName, "Bravo Chat")
            XCTAssertEqual(result.message.guid, "replacement-\(result.message.id)")
        }

        // Window-state coherence: the mirror wipe went through the one
        // existing path, so checkpoint + stamp republished atomically and
        // the corpus equals a clean build of source B.
        XCTAssertEqual(try store.lastWindowedROWID(), try store.lastIndexedROWID())
        XCTAssertEqual(
            try store.state(.windowAlgorithmVersion),
            String(ConversationWindowIndexer.algorithmVersion)
        )
        XCTAssertTrue(try store.conversationWindowsAreReady())
        let freshStore = try IndexStore(url: directory.appending(path: "clean.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: freshStore)
        XCTAssertEqual(
            try windowSnapshots(store: store),
            try windowSnapshots(store: freshStore)
        )
    }

    /// Rollback: an older copy of the SAME database is restored. First the
    /// bare truncation must read as stale (the mirror holds rows the source
    /// no longer has, and `last >= live` would otherwise bless it as ready).
    /// Then the restored AUTOINCREMENT sequence re-issues the truncated
    /// ROWIDs to brand-new messages — ROWID parity returns, but serving the
    /// mirror would put the OLD bodies under the NEW rows' chat.
    func testRolledBackSourceGoesStaleEvenWhenReusedRowIDsRestoreParity() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceA = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(sourceA, chatID: 1, displayName: "Alpha Chat")
        for index in 0..<8 {
            try appendSourceRow(
                sourceA, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.lastIndexedROWID(), 8)

        // Restore an older copy: identical rows 1–6 (same GUIDs/bodies/dates
        // — the helper is deterministic), rows 7–8 gone.
        removeSourceFile(at: sourceURL)
        let rolledBack = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(rolledBack, chatID: 1, displayName: "Alpha Chat")
        for index in 0..<6 {
            try appendSourceRow(
                rolledBack, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        XCTAssertEqual(
            try store.freshness(against: ChatDatabase(url: sourceURL)), .stale,
            "source max below the mirror checkpoint is a rollback, not parity"
        )

        // New messages reuse ROWIDs 7–8 in a different chat.
        try insertSourceChat(rolledBack, chatID: 2, displayName: "Beta Chat")
        for (rowID, index) in [(Int64(7), 0), (8, 1)] {
            try appendSourceRow(
                rolledBack, rowID: rowID, chatID: 2,
                body: "beta fresh \(index)", minuteOffset: index,
                isFromMe: false, handleID: 202,
                guid: "post-rollback-\(rowID)"
            )
        }
        let rolledDB = try ChatDatabase(url: sourceURL)
        let fts = FTSSearcher(store: store, chatDB: rolledDB, contacts: emptyContacts)
        let freshness = try store.freshness(against: rolledDB)
        if freshness == .ready {
            let served = try fts.search(phrase: "alpha turn")
            for result in served where result.message.id > 6 {
                XCTFail("""
                    AUDIT P1 #3 REPRO (rollback + ROWID reuse): stale body \
                    "\(result.message.body)" served for reused row \
                    \(result.message.id) under chat "\(result.partnerName)"
                    """)
            }
        }
        XCTAssertEqual(freshness, .stale)

        // Rebuild converges on the restored database; rows the source no
        // longer has are gone, the reused ROWIDs carry their new content.
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.indexedRowCount(), 8)
        XCTAssertEqual(try store.freshness(against: rolledDB), .ready)
        let alpha = try fts.search(phrase: "alpha turn")
        XCTAssertEqual(
            Set(alpha.map(\.message.id)), [1, 2, 3, 4, 5, 6],
            "rows the rolled-back source no longer has must not be served"
        )
        let beta = try fts.search(phrase: "beta fresh")
        XCTAssertEqual(Set(beta.map(\.message.id)), [7, 8])
        for result in beta {
            XCTAssertEqual(result.partnerName, "Beta Chat")
        }

        // Window-state coherence after the rollback-triggered rebuild.
        XCTAssertEqual(try store.lastWindowedROWID(), try store.lastIndexedROWID())
        XCTAssertEqual(
            try store.state(.windowAlgorithmVersion),
            String(ConversationWindowIndexer.algorithmVersion)
        )
        let freshStore = try IndexStore(url: directory.appending(path: "clean.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: freshStore)
        XCTAssertEqual(
            try windowSnapshots(store: store),
            try windowSnapshots(store: freshStore)
        )
    }

    /// The common path must stay untouched: appending rows advances the
    /// fingerprint through the ordinary incremental ingest — no
    /// invalidation, zero rebuilds (the planted embedding proves the old
    /// windows were never wiped).
    func testNormalGrowthAdvancesFingerprintWithoutRebuild() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        for index in 0..<8 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        let (markerID, marker) = try plantMarkerEmbedding(store: store, chatID: 1)

        for index in 0..<4 {
            try appendSourceRow(
                source, rowID: Int64(index + 9), chatID: 2,
                body: "beta turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 202
            )
        }
        XCTAssertEqual(
            try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 4,
            "growth must take the incremental path, not a rebuild"
        )
        XCTAssertEqual(
            try embedding(store: store, windowID: markerID), marker,
            "growth must not invalidate the store (a rebuild wipes backfilled vectors)"
        )
        let fingerprint = try store.sourceIdentityFingerprint()
        XCTAssertEqual(
            fingerprint.low,
            IndexStore.SourceIdentityFingerprint.Point(rowid: 1, guid: "message-1")
        )
        XCTAssertEqual(
            fingerprint.high,
            IndexStore.SourceIdentityFingerprint.Point(rowid: 12, guid: "message-12")
        )
        XCTAssertTrue(try store.verifySourceIdentity(source: source, force: true))
        XCTAssertEqual(try store.freshness(against: ChatDatabase(url: sourceURL)), .ready)
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)
    }

    /// WAL checkpoint / VACUUM / a backup restore of IDENTICAL content all
    /// re-home the same bytes to a new file identity. Round 6 made the
    /// identity stamp a SERVING gate (a cold swap must not serve before
    /// verification), so freshness refuses until the next catch-up — but
    /// that catch-up must prove the content identical through the full
    /// ingestion-transform comparison and ADOPT the new identity in place:
    /// no wipe, no re-ingest, and above all the dense-vector corpus (the
    /// expensive part of any rebuild) survives untouched.
    func testIdenticalContentAtNewFileIdentityStaysVerified() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        for index in 0..<8 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        let (markerID, marker) = try plantMarkerEmbedding(store: store, chatID: 1)
        let inodeBefore = try FileManager.default
            .attributesOfItem(atPath: sourceURL.path)[.systemFileNumber] as? Int

        // Rewrite the database file with byte-equivalent CONTENT (the helper
        // is deterministic) at a fresh inode — what a restore of an
        // identical backup or a VACUUM-rewrite produces.
        removeSourceFile(at: sourceURL)
        let restored = try makeSourceChatDB(at: sourceURL)
        for index in 0..<8 {
            try appendSourceRow(
                restored, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        let inodeAfter = try FileManager.default
            .attributesOfItem(atPath: sourceURL.path)[.systemFileNumber] as? Int
        XCTAssertNotEqual(inodeBefore, inodeAfter, "the file identity really did change")

        XCTAssertEqual(
            try store.freshness(against: ChatDatabase(url: sourceURL)), .stale,
            "an unverified file identity must refuse the mirror until catch-up adopts it"
        )
        XCTAssertEqual(
            try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0,
            "identical content adopts the new identity — no wipe, no re-ingest"
        )
        XCTAssertEqual(
            try embedding(store: store, windowID: markerID), marker,
            "no rebuild may be triggered by a pure file-identity change"
        )
        XCTAssertEqual(
            try store.freshness(against: ChatDatabase(url: sourceURL)), .ready,
            "adoption re-arms the mirror for serving"
        )
    }

    /// Messages' retention setting ("keep messages 1 year") bulk-deletes the
    /// OLDEST rows. The mirror's low anchor disappears from the source, but
    /// the surviving overlap still matches — this is the same database and
    /// must not be invalidated.
    func testRetentionPruningOfOldestRowsDoesNotInvalidate() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        for index in 0..<8 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        for index in 0..<4 {
            try appendSourceRow(
                source, rowID: Int64(index + 9), chatID: 2,
                body: "beta turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 202
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        // Marker in the UNPRUNED chat: pruning chat 1's rows now repairs
        // chat 1's windows (round 11 finding 11 — retained prunes kept
        // nominating), so chat 1's embeddings legitimately reset. A full
        // rebuild would wipe chat 2's marker too; a targeted repair must
        // not.
        let (markerID, marker) = try plantMarkerEmbedding(store: store, chatID: 2)

        try source.write { db in
            try db.execute(sql: "DELETE FROM message WHERE ROWID <= 4")
            try db.execute(sql: "DELETE FROM chat_message_join WHERE message_id <= 4")
        }
        XCTAssertEqual(
            try store.freshness(against: ChatDatabase(url: sourceURL)), .ready,
            "pruning the oldest rows must not read as replacement"
        )
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)
        XCTAssertEqual(
            try embedding(store: store, windowID: markerID), marker,
            "a prune repairs only the pruned rows' chat — never a full rebuild"
        )
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_meta WHERE rowid <= 4")
            }, 0,
            "pruned rows leave the mirror so windows cannot resurrect their text"
        )

        // Growth after pruning still takes the incremental path.
        try appendSourceRow(
            source, rowID: 13, chatID: 2, body: "beta turn 4",
            minuteOffset: 4, isFromMe: false, handleID: 202
        )
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 1)
    }

    /// Codex round-2 P1: a crash between a legacy build's batch commit and
    /// its (formerly separate) checkpoint write leaves real rows under a
    /// ZERO checkpoint. Replaying `ROWID > 0` over such a store with
    /// INSERT OR REPLACE keeps any row the current source lacks — if the
    /// source was also replaced across the crash, an old row survives
    /// interior to the fingerprint and no endpoint probe can ever see it.
    /// catchUp must detect rows-under-zero-checkpoint and rebuild instead.
    func testZeroCheckpointOverExistingRowsRebuildsInsteadOfReplaying() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceA = try makeSourceChatDB(at: sourceURL)
        for index in 0..<8 {
            try appendSourceRow(
                sourceA, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // Legacy crash artifact: rows present, checkpoint zero.
        try store.setState(.lastIndexedROWID, value: "0")
        store.invalidateSourceVerification()

        // The source was ALSO replaced while the app was down — same span
        // of ROWIDs except one interior row is missing.
        removeSourceFile(at: sourceURL)
        let sourceB = try makeSourceChatDB(at: sourceURL)
        for index in 0..<8 where index != 2 {
            try appendSourceRow(
                sourceB, rowID: Int64(index + 1), chatID: 1,
                body: "bravo turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101,
                guid: "replacement-\(index + 1)"
            )
        }

        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(
            try store.indexedRowCount(), 7,
            "a replay over unknowable rows would have kept old row 3 (8 rows)"
        )
        XCTAssertEqual(
            try mirrorGUIDs(store: store).compactMap { $0 },
            (0..<8).compactMap { $0 == 2 ? nil : "replacement-\($0 + 1)" },
            "the rebuilt mirror must contain exactly the replacement source"
        )
        XCTAssertEqual(try store.freshness(against: ChatDatabase(url: sourceURL)), .ready)
    }

    /// Codex round-2 P1: the warm (cached-positive) verdict must
    /// re-validate the ANCHOR too, not just the checkpoint — an in-place
    /// divergence at the low end with identical max ROWID and identical
    /// newest GUID previously sailed through the cache.
    func testWarmVerdictRevalidatesTheAnchorEndpoint() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        for index in 0..<8 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        let chatDB = try ChatDatabase(url: sourceURL)
        XCTAssertEqual(try store.freshness(against: chatDB), .ready, "warm the cache")

        // In-place divergence at the anchor: same file, same max, same
        // newest GUID — only the oldest row's identity changes.
        try source.write { db in
            try db.execute(sql: "UPDATE message SET guid = 'evil-1' WHERE ROWID = 1")
        }
        XCTAssertEqual(
            try store.freshness(against: chatDB), .stale,
            "the cached verdict must not bypass the anchor check"
        )
    }

    /// Codex round-2 P2: a restore that brings back a PREVIOUSLY PRUNED
    /// prefix (rows below the mirror's anchor) must invalidate — the
    /// ROWID-keyed catch-up can never reach those rows, so without a
    /// rebuild they would be permanently unsearchable while the store
    /// reports ready.
    func testRestoredPrefixBelowTheAnchorForcesARebuild() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // The mirror was built AFTER retention pruned rows 1–4.
        let pruned = try makeSourceChatDB(at: sourceURL)
        for index in 4..<12 {
            try appendSourceRow(
                pruned, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.indexedRowCount(), 8)

        // A restored backup still has the full history — identical rows
        // 5–12 plus the prefix the mirror never saw.
        removeSourceFile(at: sourceURL)
        let restored = try makeSourceChatDB(at: sourceURL)
        for index in 0..<12 {
            try appendSourceRow(
                restored, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        XCTAssertEqual(
            try store.freshness(against: ChatDatabase(url: sourceURL)), .stale,
            "rows below the mirror anchor are unreachable by catch-up and must rebuild"
        )
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.indexedRowCount(), 12)
        XCTAssertEqual(try store.freshness(against: ChatDatabase(url: sourceURL)), .ready)
    }

    /// Codex round-2 P2: a mirror whose rows all lack GUIDs cannot prove
    /// identity — but a source max BELOW the mirror checkpoint is damning
    /// on its own and must be checked BEFORE the vacuous-fingerprint
    /// shortcut.
    func testRollbackIsDetectedEvenWhenTheMirrorHasNoGUIDs() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try source.write { db in
            for index in 0..<6 {
                try db.execute(sql: """
                    INSERT INTO message(ROWID, guid, text, date, is_from_me, handle_id, associated_message_type)
                    VALUES (?, NULL, ?, ?, 0, 101, 0)
                """, arguments: [
                    Int64(index + 1), "alpha turn \(index)",
                    MessageDate.nanosecondsSinceMacEpoch(
                        from: Date(timeIntervalSince1970: 1_700_000_000 + Double(index * 60))
                    ),
                ])
                try db.execute(
                    sql: "INSERT INTO chat_message_join(chat_id, message_id) VALUES (1, ?)",
                    arguments: [Int64(index + 1)]
                )
            }
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.lastIndexedROWID(), 6)

        // Rollback: the newest row vanishes.
        try source.write { db in
            try db.execute(sql: "DELETE FROM message WHERE ROWID = 6")
            try db.execute(sql: "DELETE FROM chat_message_join WHERE message_id = 6")
        }
        XCTAssertEqual(
            try store.freshness(against: ChatDatabase(url: sourceURL)), .stale,
            "source max < mirror checkpoint is a rollback even without GUIDs"
        )
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.indexedRowCount(), 5)
        XCTAssertEqual(try store.freshness(against: ChatDatabase(url: sourceURL)), .ready)
    }

    /// Codex round-2 P2: verification probes must use the INGEST's row
    /// eligibility. A GUID-bearing row the builder skips (NULL date —
    /// `PendingRow` requires one) has no mirror row, so probing it would
    /// demand the impossible and force a rebuild on every sync — forever,
    /// since the rebuild won't ingest it either.
    func testProbesSkipRowsIngestionSkips() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        for index in 0..<12 where index != 4 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        // A second chat the prune never touches — its planted embedding
        // distinguishes a targeted repair (chat 1 only) from a spurious
        // full rebuild (everything wiped).
        for index in 0..<4 {
            try appendSourceRow(
                source, rowID: Int64(index + 13), chatID: 2,
                body: "beta turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 202
            )
        }
        // Row 5: carries a GUID but no date — the builder skips it.
        try source.write { db in
            try db.execute(sql: """
                INSERT INTO message(ROWID, guid, text, date, is_from_me, handle_id, associated_message_type)
                VALUES (5, 'message-5', 'dateless', NULL, 0, 101, 0)
            """)
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.indexedRowCount(), 15, "the dateless row is never mirrored")
        let (markerID, marker) = try plantMarkerEmbedding(store: store, chatID: 2)

        // Retention prunes rows 1–4; the source's lowest GUID-bearing row
        // is now the dateless one. The probe must walk past it.
        try source.write { db in
            try db.execute(sql: "DELETE FROM message WHERE ROWID <= 4")
            try db.execute(sql: "DELETE FROM chat_message_join WHERE message_id <= 4")
        }
        XCTAssertEqual(
            try store.freshness(against: ChatDatabase(url: sourceURL)), .ready,
            "a row ingestion skips must not be demanded of the mirror"
        )
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)
        XCTAssertEqual(
            try embedding(store: store, windowID: markerID), marker,
            "no spurious FULL rebuild may be triggered by probe/ingest eligibility skew"
        )
    }

    /// Codex round-3 P1 (round 2 #4): the per-QUERY gate. Even when a
    /// caller has already decided to serve from the mirror (a freshness
    /// verdict raced an in-place content swap), `FTSSearcher.search` must
    /// verify identity INSIDE the same transaction as its result SELECT —
    /// one snapshot across main + attached schemas — and fall back to the
    /// source when the mirror can't be vouched for. Without it, old mirror
    /// bodies join the NEW source's chat membership: the exact audit
    /// symptom (old text under the wrong chat).
    func testFTSQueryGateRefusesAnInPlaceContentSwap() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        try insertSourceChat(source, chatID: 2, displayName: "Bravo")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha secret plan \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        let chatDB = try ChatDatabase(url: sourceURL)
        let fts = FTSSearcher(store: store, chatDB: chatDB, contacts: emptyContacts)
        XCTAssertEqual(
            try fts.search(phrase: "alpha secret").count, 6,
            "baseline: the fresh mirror serves"
        )

        // In-place swap: same file, same inode — no displacement hint, no
        // file-level signal. All old rows vanish; new rows reuse the same
        // ROWIDs under DIFFERENT GUIDs and DIFFERENT chat membership.
        try source.write { db in
            try db.execute(sql: "DELETE FROM message")
            try db.execute(sql: "DELETE FROM chat_message_join")
            for index in 0..<6 {
                try db.execute(sql: """
                    INSERT INTO message(ROWID, guid, text, date, is_from_me, handle_id, associated_message_type)
                    VALUES (?, ?, ?, ?, 0, 101, 0)
                """, arguments: [
                    Int64(index + 1), "swapped-\(index + 1)",
                    "entirely different words \(index)",
                    MessageDate.nanosecondsSinceMacEpoch(
                        from: Date(timeIntervalSince1970: 1_700_500_000 + Double(index * 60))
                    ),
                ])
                try db.execute(
                    sql: "INSERT INTO chat_message_join(chat_id, message_id) VALUES (2, ?)",
                    arguments: [Int64(index + 1)]
                )
            }
        }

        // Worst case: skip every store-level gate and hit the FTS path
        // directly, as a raced caller would.
        let served = try fts.search(phrase: "alpha secret")
        XCTAssertTrue(
            served.isEmpty,
            """
            in-txn gate must refuse the mirror and fall back to the source \
            (which no longer contains the phrase); served instead: \
            \(served.map { "\($0.message.body) @chat \($0.message.chatRowID)" })
            """
        )
        // And a phrase the NEW source does contain must come back via the
        // fallback — correct bodies, correct chats.
        let fallback = try fts.search(phrase: "entirely different")
        XCTAssertEqual(fallback.count, 6)
        XCTAssertTrue(fallback.allSatisfy { $0.message.chatRowID == 2 })
    }

    /// Codex round-4 (round 3 #4): an interior replacement that preserves
    /// BOTH endpoint GUIDs is invisible to the fingerprint — the per-row
    /// `m.guid IS meta.guid` join condition is what refuses it. The old
    /// body must not serve under the row's new chat; the diverged row
    /// drops like a deleted one.
    func testInteriorReplacementCannotServeOldBodyUnderNewChat() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        try insertSourceChat(source, chatID: 2, displayName: "Bravo")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "interiortoken alpha \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // In-place interior rewrite: endpoints (rows 1 and 6) untouched,
        // row 2 becomes a different message in a different chat.
        try source.write { db in
            try db.execute(sql: """
                UPDATE message SET guid = 'changed-2', text = 'replacement body'
                WHERE ROWID = 2
            """)
            try db.execute(sql: "UPDATE chat_message_join SET chat_id = 2 WHERE message_id = 2")
        }

        let chatDB = try ChatDatabase(url: sourceURL)
        // Documented fingerprint limitation: endpoint sampling cannot see
        // this — the per-row join is the layer that must hold.
        XCTAssertEqual(try store.freshness(against: chatDB), .ready)

        let fts = FTSSearcher(store: store, chatDB: chatDB, contacts: emptyContacts)
        let served = try fts.search(phrase: "interiortoken")
        XCTAssertEqual(served.count, 5, "the diverged row drops like a deleted one")
        XCTAssertFalse(
            served.contains { $0.message.id == 2 || $0.message.chatRowID == 2 },
            "old body must never surface under the new chat: \(served.map { "\($0.message.id)@\($0.message.chatRowID)" })"
        )
        XCTAssertEqual(
            try fts.aggregateCount(phrase: "", dateRange: nil), 5,
            "the filter-only count must not include the diverged row"
        )
    }

    /// Codex round-5 #5: a whole-file restore can pass every content probe
    /// (same endpoints, same max) while an interior SAME-GUID body differs
    /// — invisible to sampling, and rows below the checkpoint never
    /// re-ingest. The displaced-handle reopen therefore sets
    /// `.rebuildRequested`; the next catch-up honors it with a full
    /// re-snapshot and clears it inside the wipe.
    func testRebuildRequestedFlagForcesAFullResnapshot() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        func mirrorBody(rowid: Int64) throws -> String? {
            try store.dbQueue.read { db in
                try String.fetchOne(
                    db, sql: "SELECT body FROM messages_fts WHERE rowid = ?",
                    arguments: [rowid]
                )
            }
        }

        // Same-GUID interior body change (what a restored pre-edit backup
        // looks like): every identity probe passes, catch-up sees nothing.
        try source.write { db in
            try db.execute(sql: "UPDATE message SET text = 'restored older body' WHERE ROWID = 2")
        }
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)
        XCTAssertEqual(try mirrorBody(rowid: 2), "alpha turn 1", "invisible to sampling, by design")

        // The provenance-suspect flag is the recovery path.
        try store.setState(.rebuildRequested, value: "1")
        XCTAssertEqual(
            try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 6,
            "the flag must force a full re-snapshot"
        )
        XCTAssertEqual(try mirrorBody(rowid: 2), "restored older body")
        XCTAssertEqual(
            try store.state(.rebuildRequested), "0",
            "the wipe clears the flag atomically with the rebuild it satisfies"
        )
        XCTAssertEqual(try store.freshness(against: ChatDatabase(url: sourceURL)), .ready)
    }

    /// Codex round-6 #4: a whole-file replacement WHILE THE APP WAS CLOSED
    /// never fires any live displacement hook, and a restored pre-edit
    /// backup can agree with the mirror on EVERY content probe — same max,
    /// same endpoints, interior SAME-GUID body changed (sampling provably
    /// cannot see it). The mirror is stamped with the FILE identity it was
    /// built from; a handle opened on a different file must refuse serving
    /// immediately, and the next catch-up must detect the content
    /// divergence and rebuild.
    func testColdLaunchFileSwapRefusesServingAndRebuilds() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.freshness(against: ChatDatabase(url: sourceURL)), .ready)
        try source.close()

        // The swap, app "closed": a copy at a NEW inode whose only
        // difference is one interior same-GUID body — the restored
        // pre-edit backup shape.
        let copyURL = directory.appending(path: "restored-backup.db")
        try FileManager.default.copyItem(at: sourceURL, to: copyURL)
        let copyQueue = try DatabaseQueue(path: copyURL.path)
        try copyQueue.write { db in
            try db.execute(
                sql: "UPDATE message SET text = 'pre-edit interior body' WHERE ROWID = 3"
            )
        }
        try copyQueue.close()
        removeSourceFile(at: sourceURL)
        try FileManager.default.moveItem(at: copyURL, to: sourceURL)

        // "Next launch": a fresh handle on the swapped file.
        let reopened = try ChatDatabase(url: sourceURL)
        XCTAssertFalse(store.sourceFileIdentityMatches(reopened.openedFileIdentity))
        XCTAssertEqual(
            try store.freshness(against: reopened), .stale,
            "serving must refuse the swapped file BEFORE any sync tick"
        )

        // Catch-up heals: the content comparison sees the interior body
        // diverge, forces the full re-snapshot, and re-stamps the file.
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 6)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try String.fetchOne(
                    db, sql: "SELECT body FROM messages_fts WHERE rowid = 3"
                )
            },
            "pre-edit interior body",
            "the rebuild must re-snapshot the swapped file's actual content"
        )
        XCTAssertTrue(store.sourceFileIdentityMatches(reopened.openedFileIdentity))
        XCTAssertEqual(try store.freshness(against: reopened), .ready)
    }

    /// Codex round-6 #4 (flag-write failure): if recording the rebuild
    /// request on disk fails — another writer holding the mirror lock at
    /// exactly the displacement moment — the request must survive in
    /// memory, and freshness must honor it at SERVING time, not only at
    /// the next sync tick.
    func testARebuildRequestSurvivesAFailedDiskWrite() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        let chatDB = try ChatDatabase(url: sourceURL)
        XCTAssertEqual(try store.freshness(against: chatDB), .ready)

        store.requestRebuild()
        // Simulate the disk half having been lost: clear the persisted flag.
        try store.setState(.rebuildRequested, value: "0")
        XCTAssertTrue(
            store.isRebuildRequested(),
            "the in-memory shadow outlives the lost disk write"
        )
        XCTAssertEqual(
            try store.freshness(against: chatDB), .stale,
            "a pending request refuses the mirror at serving time"
        )

        XCTAssertEqual(
            try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 6,
            "the surviving request must still force the full re-snapshot"
        )
        XCTAssertFalse(store.isRebuildRequested())
        XCTAssertEqual(try store.freshness(against: chatDB), .ready)
    }

    /// The query-time gate half of the file-identity binding: a mirror
    /// stamped from another file must refuse to serve through this handle,
    /// inside the serving transaction itself.
    func testAttachedGateRefusesAMismatchedHandleIdentity() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<3 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        let chatDB = try ChatDatabase(url: sourceURL)
        let indexPath = store.url.path
        try chatDB.dbQueue.writeWithoutTransaction { db in
            try db.execute(sql: "ATTACH DATABASE ? AS idx", arguments: [indexPath])
            defer { try? db.execute(sql: "DETACH DATABASE idx") }
            try db.inTransaction(.deferred) {
                XCTAssertTrue(try IndexStore.verifyAttachedSourceIdentity(
                    db, handleIdentity: chatDB.openedFileIdentity
                ), "the matching handle serves")
                XCTAssertFalse(try IndexStore.verifyAttachedSourceIdentity(
                    db, handleIdentity: "999999:999999"
                ), "a mirror stamped from another file must not serve here")
                return .commit
            }
        }
    }

    /// Codex round-7: a restore can PRESERVE the inode — `cp backup
    /// chat.db` writes into the existing file — so the identity stamp
    /// passes while the content is a different history. SQLite's change
    /// counter only ever grows on a given database; the restored bytes
    /// carry the OLD counter, and that rewind must refuse serving and
    /// trigger the content comparison at catch-up.
    func testInodePreservingRestoreIsCaughtByTheChangeCounter() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // Snapshot the bytes AS OF NOW (the "backup").
        let backup = try Data(contentsOf: sourceURL)
        let identityBefore = IndexBuilder.sourceFileIdentity(of: sourceURL)

        // Life goes on: a new message lands and the mirror catches up,
        // advancing the change-counter watermark past the backup's.
        try appendSourceRow(
            source, rowID: 7, chatID: 1, body: "alpha turn 6",
            minuteOffset: 6, isFromMe: false, handleID: 101
        )
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 1)
        let chatDB = try ChatDatabase(url: sourceURL)
        XCTAssertEqual(try store.freshness(against: chatDB), .ready)

        // The restore: write the backup's bytes INTO the existing file.
        let handle = try FileHandle(forWritingTo: sourceURL)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: backup)
        try handle.close()
        XCTAssertEqual(
            IndexBuilder.sourceFileIdentity(of: sourceURL), identityBefore,
            "the restore must have kept the inode for this repro to mean anything"
        )

        XCTAssertTrue(store.sourceChangeCounterRewound(for: sourceURL))
        XCTAssertEqual(
            try store.freshness(against: chatDB), .stale,
            "a rewound change counter must refuse the mirror at serving time"
        )

        // Catch-up: the comparison sees the mirror's row 7 missing from the
        // restored source and rebuilds to the restored truth.
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 6)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_meta")
            }, 6
        )
        XCTAssertEqual(try store.freshness(against: chatDB), .ready)
    }

    /// Codex round-7: a file renamed over the path WHILE a full build runs
    /// must not get its identity stamped against the old file's rows. The
    /// build stamps only when the end-of-build stat matches the start; on
    /// mismatch it keeps the mirror provenance-suspect, and the next
    /// catch-up rebuilds from whatever is at the path.
    func testRenameDuringBuildLeavesTheMirrorSuspect() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        // The replacement that will be renamed over the path mid-build.
        let replacementURL = directory.appending(path: "replacement.db")
        let replacement = try makeSourceChatDB(at: replacementURL)
        try insertSourceChat(replacement, chatID: 1, displayName: "Bravo")
        for index in 0..<7 {
            try appendSourceRow(
                replacement, rowID: Int64(index + 1), chatID: 1,
                body: "bravo turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        try replacement.close()
        try source.close()

        final class SwapOnce: @unchecked Sendable {
            let sourceURL: URL
            let replacementURL: URL
            var done = false
            let lock = NSLock()
            init(sourceURL: URL, replacementURL: URL) {
                self.sourceURL = sourceURL
                self.replacementURL = replacementURL
            }
            func fire() {
                lock.lock()
                defer { lock.unlock() }
                guard !done else { return }
                done = true
                // Rename-style swap (what a restore tool does): the old
                // file moves aside, the replacement takes the path. The
                // builder's open connection keeps reading the old inode.
                let aside = sourceURL.deletingLastPathComponent()
                    .appending(path: "displaced-original.db")
                try? FileManager.default.moveItem(at: sourceURL, to: aside)
                try? FileManager.default.moveItem(at: replacementURL, to: sourceURL)
            }
        }
        let swap = SwapOnce(sourceURL: sourceURL, replacementURL: replacementURL)

        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        // Fire at the FINAL progress callback — after the source rows were
        // ingested, before the completion stamp (the Codex round-7 repro).
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store) { p in
            if let total = p.total, total > 0, p.indexed >= total {
                swap.fire()
            }
        }
        XCTAssertTrue(swap.done, "the mid-build swap must actually have run")

        XCTAssertTrue(
            store.isRebuildRequested(),
            "a build that watched the file change under it must stay suspect"
        )
        XCTAssertEqual(try store.freshness(against: ChatDatabase(url: sourceURL)), .stale)

        // The next catch-up rebuilds from the file now at the path.
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 7)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try String.fetchOne(
                    db, sql: "SELECT body FROM messages_fts WHERE rowid = 7"
                )
            },
            "bravo turn 6"
        )
        XCTAssertEqual(try store.freshness(against: ChatDatabase(url: sourceURL)), .ready)
    }

    /// Codex round-7: a LEGACY store (no provenance stamp) followed by a
    /// cold swap must not adopt the current file blindly — adoption runs
    /// the same full-content comparison, and divergence rebuilds.
    func testLegacyStoreAdoptionRunsTheContentComparison() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        // Erase the stamps — the legacy-store shape.
        try store.setState(.sourceFileIdentity, value: "")
        try store.setState(.sourceChangeCounter, value: "")
        try source.close()

        // Cold swap with an interior same-GUID body change.
        let copyURL = directory.appending(path: "restored-backup.db")
        try FileManager.default.copyItem(at: sourceURL, to: copyURL)
        let copyQueue = try DatabaseQueue(path: copyURL.path)
        try copyQueue.write { db in
            try db.execute(
                sql: "UPDATE message SET text = 'legacy divergent body' WHERE ROWID = 2"
            )
        }
        try copyQueue.close()
        removeSourceFile(at: sourceURL)
        try FileManager.default.moveItem(at: copyURL, to: sourceURL)

        XCTAssertEqual(
            try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 6,
            "legacy adoption must compare, see the divergence, and rebuild"
        )
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try String.fetchOne(
                    db, sql: "SELECT body FROM messages_fts WHERE rowid = 2"
                )
            },
            "legacy divergent body"
        )
        XCTAssertEqual(
            try store.state(.sourceFileIdentity),
            IndexBuilder.sourceFileIdentity(of: sourceURL)
        )
    }

    /// Codex round-7: Swift String equality is CANONICAL equivalence —
    /// composed and decomposed forms compare equal — but FTS5 indexes the
    /// stored bytes, so adopting a replacement that re-normalized text
    /// makes mirror and live results diverge. The comparison must be
    /// byte-level and rebuild instead.
    func testAdoptionComparesBodiesByBytesNotCanonicalEquivalence() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let composed = "caf\u{E9} plans"          // é as one scalar
        let decomposed = "cafe\u{301} plans"      // e + combining acute
        XCTAssertTrue(composed == decomposed, "canonically equal by design")
        XCTAssertFalse(Array(composed.utf8) == Array(decomposed.utf8))

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: index == 2 ? composed : "alpha turn \(index)",
                minuteOffset: index, isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        try source.close()

        // Cold swap whose only change is the normalization form of row 3.
        let copyURL = directory.appending(path: "renormalized.db")
        try FileManager.default.copyItem(at: sourceURL, to: copyURL)
        let copyQueue = try DatabaseQueue(path: copyURL.path)
        try copyQueue.write { db in
            try db.execute(
                sql: "UPDATE message SET text = ? WHERE ROWID = 3",
                arguments: [decomposed]
            )
        }
        try copyQueue.close()
        removeSourceFile(at: sourceURL)
        try FileManager.default.moveItem(at: copyURL, to: sourceURL)

        XCTAssertFalse(
            try IndexBuilder.sourceMatchesMirror(
                chatDBURL: sourceURL, store: store,
                upTo: try store.lastIndexedROWID()
            ).matches,
            "byte-divergent bodies must not adopt"
        )
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 6)
        let mirrorBody = try store.dbQueue.read { db in
            try String.fetchOne(db, sql: "SELECT body FROM messages_fts WHERE rowid = 3")
        }
        XCTAssertEqual(Array((mirrorBody ?? "").utf8), Array(decomposed.utf8))
    }

    /// Codex round-6 #1 (unscoped half): the hybrid pin must come from the
    /// SAME mirror read that nominated the window — hits therefore carry
    /// each member's (guid, date), and consumers never re-read identity
    /// against a possibly-rebuilt mirror.
    func testWindowHitsCarryMemberIdentityFromTheNominatingRead() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        let report = try ConversationWindowIndex.search(
            semanticQuery: "alpha",
            scope: ConversationWindowSearchScope(),
            store: store,
            encoder: TestEncoder()
        )
        guard let hit = report.hits.first else {
            return XCTFail("expected a window hit over the alpha corpus")
        }
        XCTAssertEqual(hit.members.map(\.rowid), hit.memberRowIDs)
        XCTAssertTrue(
            hit.members.allSatisfy { $0.guid != nil && $0.date != nil },
            "every nominated member must carry its identity: \(hit.members)"
        )
    }

    /// Codex round-5 (round 4 #1): two NULL GUIDs prove nothing — a
    /// GUID-less mirror row may only join a source row whose immutable
    /// composite (date, sender, direction, type) still matches. An in-place
    /// replacement of a GUID-less row must drop from results and counts,
    /// not serve its old body under the row's new chat.
    func testGUIDlessInteriorReplacementCannotServe() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        try insertSourceChat(source, chatID: 2, displayName: "Bravo")
        for index in 0..<6 where index != 2 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "interiortoken alpha \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        // Row 3: GUID-less but dated — ingested, carrying no identity.
        try source.write { db in
            try db.execute(sql: """
                INSERT INTO message(ROWID, guid, text, date, is_from_me, handle_id, associated_message_type)
                VALUES (3, NULL, 'interiortoken alpha 2', ?, 0, 101, 0)
            """, arguments: [
                MessageDate.nanosecondsSinceMacEpoch(
                    from: Date(timeIntervalSince1970: 1_700_000_120)
                ),
            ])
            try db.execute(sql: "INSERT INTO chat_message_join(chat_id, message_id) VALUES (1, 3)")
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        let chatDB = try ChatDatabase(url: sourceURL)
        let fts = FTSSearcher(store: store, chatDB: chatDB, contacts: emptyContacts)
        XCTAssertEqual(try fts.search(phrase: "interiortoken").count, 6, "baseline")

        // In-place replacement of the GUID-less row: still NULL GUID, new
        // body, new timestamp, re-homed to chat 2 — endpoints untouched.
        try source.write { db in
            try db.execute(sql: """
                UPDATE message SET text = 'replacement body', date = ?
                WHERE ROWID = 3
            """, arguments: [
                MessageDate.nanosecondsSinceMacEpoch(
                    from: Date(timeIntervalSince1970: 1_700_900_000)
                ),
            ])
            try db.execute(sql: "UPDATE chat_message_join SET chat_id = 2 WHERE message_id = 3")
        }

        let served = try fts.search(phrase: "interiortoken")
        XCTAssertEqual(served.count, 5, "the replaced GUID-less row must drop")
        XCTAssertFalse(
            served.contains { $0.message.id == 3 || $0.message.chatRowID == 2 },
            "old GUID-less body must never surface under the new chat"
        )
        XCTAssertEqual(
            try fts.aggregateCount(phrase: "", dateRange: nil), 5,
            "counts must drop it too"
        )
    }

    /// Codex round-4 (round 3 #3): the in-transaction serving gate must
    /// demand checkpoint PARITY, not just identity — a row appended after
    /// the caller's `.ready` pre-filter is real content the mirror lacks,
    /// and an FTS result would silently miss it. The searcher must fall
    /// back to the source and return the complete set.
    func testAttachedGateRefusesABehindMirror() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // Appended AFTER the build — the mirror is identity-valid but one
        // row behind, exactly the state between a `.ready` pre-filter and
        // the serving transaction.
        try appendSourceRow(
            source, rowID: 7, chatID: 1, body: "alpha turn 6",
            minuteOffset: 6, isFromMe: false, handleID: 101
        )

        let chatDB = try ChatDatabase(url: sourceURL)
        let fts = FTSSearcher(store: store, chatDB: chatDB, contacts: emptyContacts)
        XCTAssertEqual(
            try fts.search(phrase: "alpha").count, 7,
            "the gate must refuse the behind mirror and the fallback must include row 7"
        )
        // After catch-up restores parity, the mirror serves again — and
        // completely.
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try fts.search(phrase: "alpha").count, 7)
    }

    /// Codex round-3 (round 2 #5a): the WARM verdict must notice rows
    /// restored BELOW the mirror's anchor — both cached endpoint GUIDs
    /// survive that restore, so the warm gate needs the boundary check
    /// too, not just the endpoint re-probes.
    func testWarmVerdictCatchesARestoredPrefix() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        for index in 4..<12 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        let chatDB = try ChatDatabase(url: sourceURL)
        XCTAssertEqual(try store.freshness(against: chatDB), .ready, "warm the cache")

        // In-place restore of the pruned prefix: same file, max unchanged,
        // both verified endpoints untouched.
        for index in 0..<4 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        XCTAssertEqual(
            try store.freshness(against: chatDB), .stale,
            "the warm verdict must re-check the low boundary"
        )
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.indexedRowCount(), 12)
    }

    /// Codex round-3 (round 2 #5b): ingest accepts a DATED row with a NULL
    /// GUID, so the restored-prefix boundary check must use date-only
    /// eligibility — a GUID-less prefix row is real indexable content the
    /// mirror is missing, invisible to every GUID probe.
    func testRestoredGUIDlessDatedPrefixRowInvalidates() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        for index in 4..<12 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.indexedRowCount(), 8)

        // One restored prefix row: no GUID, but dated — the builder WOULD
        // ingest it, so verification must demand it.
        try source.write { db in
            try db.execute(sql: """
                INSERT INTO message(ROWID, guid, text, date, is_from_me, handle_id, associated_message_type)
                VALUES (4, NULL, 'guidless restored row', ?, 0, 101, 0)
            """, arguments: [
                MessageDate.nanosecondsSinceMacEpoch(
                    from: Date(timeIntervalSince1970: 1_699_999_000)
                ),
            ])
            try db.execute(
                sql: "INSERT INTO chat_message_join(chat_id, message_id) VALUES (1, 4)"
            )
        }
        XCTAssertEqual(
            try store.freshness(against: ChatDatabase(url: sourceURL)), .stale,
            "a dated GUID-less prefix row is indexable content the mirror lacks"
        )
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(
            try store.indexedRowCount(), 9,
            "the rebuild must pick the restored row up"
        )
    }

    /// Codex round-3 (round 2 #6): displacement must be judged by the stat
    /// TARGET — replacing the database behind an unchanged symlink is
    /// still a replacement.
    func testChatDatabaseDetectsReplacementBehindASymlink() throws {
        let (directory, realURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: realURL)
        try appendSourceRow(
            source, rowID: 1, chatID: 1, body: "alpha", minuteOffset: 0,
            isFromMe: false, handleID: 101
        )
        let linkURL = directory.appending(path: "link-chat.db")
        try FileManager.default.createSymbolicLink(
            at: linkURL, withDestinationURL: realURL
        )

        let handle = try ChatDatabase(url: linkURL)
        XCTAssertFalse(handle.isDisplaced())

        removeSourceFile(at: realURL)
        _ = try makeSourceChatDB(at: realURL)
        XCTAssertTrue(
            handle.isDisplaced(),
            "the link is unchanged but its target is a different file"
        )
    }

    /// Codex round-2 P1: a rename-over replacement leaves an already-open
    /// chat.db handle reading the unlinked OLD file; the app must be able
    /// to detect the displacement so it can reopen (SearchViewModel does
    /// so before every engine pick, the NL agent getter before reusing
    /// cached tools).
    func testChatDatabaseDetectsFileDisplacement() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try appendSourceRow(
            source, rowID: 1, chatID: 1, body: "alpha", minuteOffset: 0,
            isFromMe: false, handleID: 101
        )
        let handle = try ChatDatabase(url: sourceURL)
        XCTAssertFalse(handle.isDisplaced())

        removeSourceFile(at: sourceURL)
        XCTAssertTrue(handle.isDisplaced(), "the file vanished from the path")

        let replacement = try makeSourceChatDB(at: sourceURL)
        _ = replacement
        XCTAssertTrue(handle.isDisplaced(), "a different file now lives at the path")

        let reopened = try ChatDatabase(url: sourceURL)
        XCTAssertFalse(reopened.isDisplaced())
    }

    // MARK: - Round 9: WAL restores, edit-stamp parity, legacy refusal

    /// Fold the WAL into the main file so byte-level backup/restore of the
    /// main file alone is a complete database snapshot.
    private func checkpointTruncate(_ queue: DatabaseQueue) throws {
        try queue.writeWithoutTransaction { db in
            _ = try Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    private func enableWAL(_ queue: DatabaseQueue) throws {
        try queue.writeWithoutTransaction { db in
            _ = try Row.fetchOne(db, sql: "PRAGMA journal_mode=WAL")
        }
    }

    private func removeWALSidecars(at url: URL) {
        try? FileManager.default.removeItem(
            at: URL(fileURLWithPath: url.path + "-wal"))
        try? FileManager.default.removeItem(
            at: URL(fileURLWithPath: url.path + "-shm"))
    }

    /// Restore `backup`'s bytes over the file (same inode) and return a
    /// LIVE writable connection to the restored database. The connection
    /// recovers the WAL state and keeps the -shm/-wal sidecars present for
    /// the read-only opens under test — exactly production's shape, where
    /// Messages.app always holds chat.db open. (A read-only open of a
    /// WAL-mode file with no sidecars can fail with SQLITE_CANTOPEN.)
    private func restoreBytes(_ backup: Data, at url: URL) throws -> DatabaseQueue {
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: backup)
        try handle.close()
        removeWALSidecars(at: url)
        return try DatabaseQueue(path: url.path)
    }

    /// Codex round-8 killshot: in WAL mode the header change counter does
    /// NOT advance — not even across TRUNCATE checkpoints — so an
    /// inode-preserving restore left every file-level check green and the
    /// mirror served the backup's world as `.ready` forever. The
    /// AUTOINCREMENT sequence is the watermark that survives WAL: it is
    /// read through the connection (sees WAL state), grows with every
    /// insert, and a restored backup rewinds it.
    func testAWALInodePreservingRestoreIsCaughtByTheSequenceWatermark() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try enableWAL(source)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // The "backup": main-file bytes with the WAL folded in.
        try checkpointTruncate(source)
        let backup = try Data(contentsOf: sourceURL)
        let counterAtBackup = IndexBuilder.sourceChangeCounter(of: sourceURL)
        let identityBefore = IndexBuilder.sourceFileIdentity(of: sourceURL)

        // Life goes on: a new message lands, gets checkpointed into the
        // main file, and the mirror catches up (stamping sequence = 7).
        try appendSourceRow(
            source, rowID: 7, chatID: 1, body: "alpha turn 6",
            minuteOffset: 6, isFromMe: false, handleID: 101
        )
        try checkpointTruncate(source)
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 1)
        let counterAfterWrites = IndexBuilder.sourceChangeCounter(of: sourceURL)
        try source.close()

        // The restore, preserving the inode.
        let anchor = try restoreBytes(backup, at: sourceURL)
        defer { try? anchor.close() }
        XCTAssertEqual(
            IndexBuilder.sourceFileIdentity(of: sourceURL), identityBefore,
            "the restore must have kept the inode for this repro to mean anything"
        )
        if counterAfterWrites == counterAtBackup {
            // The WAL premise held on this SQLite build: the header counter
            // never moved, so the counter watermark has NO rewind to see —
            // exactly the blindness Codex measured.
            XCTAssertFalse(store.sourceChangeCounterRewound(for: sourceURL))
        }

        let chatDB = try ChatDatabase(url: sourceURL)
        XCTAssertTrue(
            store.sourceRowSequenceRewound(for: chatDB),
            "sqlite_sequence rewound 7 → 6; that is the restore's fingerprint"
        )
        XCTAssertEqual(
            try store.freshness(against: chatDB), .stale,
            "a rewound row sequence must refuse the mirror at serving time"
        )

        // Catch-up heals: the mirror's row 7 is missing from the restored
        // source, so the comparison rebuilds to the restored truth.
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 6)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_meta")
            }, 6
        )
        XCTAssertEqual(try store.freshness(against: chatDB), .ready)
    }

    /// An Apple edit changes a body IN PLACE below the checkpoint — no
    /// ROWID moves, endpoints agree, freshness stays `.ready`. The mirror
    /// row's ingested `edit_stamp` disagrees with the live row's, so the
    /// FTS serve path must DROP the row (never the stale body) until
    /// catch-up re-ingests it; and a WAL restore that REWINDS the stamp
    /// afterwards must drop it again and rebuild at the next catch-up.
    func testEditStampParityDropsStaleRowsAndCatchesAWALStampRewind() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try enableWAL(source)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // Pre-edit backup (the restore target for the second act).
        try checkpointTruncate(source)
        let backup = try Data(contentsOf: sourceURL)

        // The edit: body rewritten in place, stamp set.
        let editStamp = MessageDate.nanosecondsSinceMacEpoch(
            from: Date(timeIntervalSince1970: 1_700_000_600)
        )
        try source.write { db in
            try db.execute(sql: """
                UPDATE message
                SET text = 'alpha turn 3 but better', date_edited = ?
                WHERE ROWID = 4
                """, arguments: [editStamp])
        }
        try checkpointTruncate(source)

        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        // Scoped so the read-only handle CLOSES before the byte surgery:
        // truncating the main file under a live mapped -shm gives later
        // opens SQLITE_IOERR.
        do {
            let chatDB = try ChatDatabase(url: sourceURL)
            XCTAssertEqual(
                try store.freshness(against: chatDB), .ready,
                "an in-place edit is invisible to every ROWID/endpoint gate — the point"
            )
            let searcher = FTSSearcher(store: store, chatDB: chatDB, contacts: contacts)
            let beforeReingest = try searcher.search(phrase: "alpha")
            XCTAssertFalse(
                beforeReingest.contains { $0.message.body == "alpha turn 3" },
                "the stale pre-edit mirror body may never serve"
            )
            // Round 12: the whole-mirror stamp gate sees the live maximum
            // stamp ahead of the ingest watermark and routes the ENTIRE
            // query to the source — which serves the edited body
            // immediately instead of hiding the row until re-ingest
            // (Codex round 11 finding 16).
            XCTAssertTrue(
                beforeReingest.contains { $0.message.body == "alpha turn 3 but better" },
                "the source fallback serves the edit before the mirror re-ingests"
            )
            XCTAssertEqual(
                beforeReingest.count, 6,
                "all six rows serve — from the source, not the lagging mirror"
            )

            // Catch-up re-ingests by STAMP (no new ROWIDs anywhere) — the
            // row returns with its edited body.
            XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)
            let afterReingest = try searcher.search(phrase: "alpha")
            XCTAssertTrue(
                afterReingest.contains { $0.message.body == "alpha turn 3 but better" }
            )
            XCTAssertEqual(afterReingest.count, 6)
        }

        // Act two: restore the PRE-EDIT backup over the same inode. WAL
        // keeps the header counter still; the sequence is unchanged (no
        // inserts since) — only the stamp rewound. Serving must drop the
        // row (its mirror body says "but better"; the live row does not),
        // and catch-up must notice the impossible stamp rewind and rebuild.
        try source.close()
        let anchor = try restoreBytes(backup, at: sourceURL)
        defer { try? anchor.close() }
        let freshDB = try ChatDatabase(url: sourceURL)
        let postRestore = FTSSearcher(store: store, chatDB: freshDB, contacts: contacts)
        let served = try postRestore.search(phrase: "alpha")
        XCTAssertFalse(
            served.contains { $0.message.body.contains("but better") },
            "the restored source never had the edited body — serving it would invent history"
        )
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 6)
        let healed = try postRestore.search(phrase: "alpha")
        XCTAssertTrue(healed.contains { $0.message.body == "alpha turn 3" })
        XCTAssertEqual(healed.count, 6)
        XCTAssertEqual(try store.freshness(against: freshDB), .ready)
    }

    /// Restores can also RESURRECT deleted rows without adding any — the
    /// row count grows while the AUTOINCREMENT sequence stands still, a
    /// transition no live database can produce. File-level evidence is
    /// blind in WAL; the catch-up invariant must catch it, or the mirror
    /// (rebuilt after the deletion) would stay missing the resurrected
    /// row forever.
    func testARestoreThatResurrectsDeletedRowsIsCaughtAtCatchUp() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try enableWAL(source)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        // Backup BEFORE the deletion.
        try checkpointTruncate(source)
        let backup = try Data(contentsOf: sourceURL)

        try source.write { db in
            try db.execute(sql: "DELETE FROM message WHERE ROWID = 3")
            try db.execute(sql: "DELETE FROM chat_message_join WHERE message_id = 3")
        }
        try checkpointTruncate(source)
        // Mirror built AFTER the deletion: 5 rows, sequence 6, count 5.
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_meta")
            }, 5
        )

        try source.close()
        let anchor = try restoreBytes(backup, at: sourceURL)
        defer { try? anchor.close() }

        // Count 5 → 6 with the sequence still at 6: impossible live, so
        // catch-up re-judges — the mirror lacks row 3 and rebuilds.
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 6)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_meta")
            }, 6
        )
        let chatDB = try ChatDatabase(url: sourceURL)
        XCTAssertEqual(try store.freshness(against: chatDB), .ready)
    }

    /// A mirror with rows but NO provenance stamp has never been bound to
    /// any file. Round 8 proved the hole: rename a divergent database over
    /// the path while the app is closed and the stampless store serves its
    /// old bodies as `.ready` until the first catch-up. Serving must
    /// refuse BEFORE adoption, not after.
    func testALegacyStoreRefusesToServeBeforeItsFirstAdoption() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // Devolve to a legacy store: erase every provenance stamp.
        try store.setState(.sourceFileIdentity, value: "")
        try store.setState(.sourceChangeCounter, value: "")
        try store.setState(.sourceRowSequence, value: "")
        try store.setState(.sourceRowCount, value: "")

        let chatDB = try ChatDatabase(url: sourceURL)
        XCTAssertEqual(
            try store.freshness(against: chatDB), .stale,
            "no stamp = no binding = no service"
        )
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        let searcher = FTSSearcher(store: store, chatDB: chatDB, contacts: contacts)
        // The attached gate refuses too; the searcher's internal fallback
        // still serves correct SOURCE results.
        let served = try searcher.search(phrase: "alpha")
        XCTAssertEqual(served.count, 6)

        // First catch-up adopts (content identical) and service resumes.
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)
        XCTAssertEqual(try store.freshness(against: chatDB), .ready)
    }

    /// Synchronous on purpose: from an async test, `DatabaseQueue.write`
    /// resolves to GRDB's async overload.
    private func editMessageBody(
        _ queue: DatabaseQueue, rowID: Int64, text: String, stamp: Int64
    ) throws {
        try queue.write { db in
            try db.execute(
                sql: "UPDATE message SET text = ?, date_edited = ? WHERE ROWID = ?",
                arguments: [text, stamp, rowID]
            )
        }
    }

    /// Synchronous on purpose: from an async test, `DatabaseQueue.write`
    /// resolves to GRDB's async overload.
    private func rehomeMessage(
        _ queue: DatabaseQueue, messageID: Int64, toChat chatID: Int64
    ) throws {
        try queue.write { db in
            try db.execute(
                sql: "UPDATE chat_message_join SET chat_id = ? WHERE message_id = ?",
                arguments: [chatID, messageID]
            )
        }
    }

    /// Codex round-8: a query scoped to TWO chats stitched a hero that had
    /// been re-homed to the OTHER scoped chat onto the nominating chat's
    /// replies — GUID-in-scope alone admitted it. One exchange is one
    /// conversation: a member must belong to the NOMINATING chat AND be in
    /// scope, or drop out.
    func testScopedTwoChatExchangeDoesNotStitchAReHomedHero() async throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 2, displayName: "Trip Crew A")
        try insertSourceChat(source, chatID: 3, displayName: "Trip Crew B")
        let chat2Bodies = [
            "who has the camping checklist",
            "I can bring the stove",
            "camping tent recommendation anyone",
            "the big orange tent worked great",
        ]
        for (index, body) in chat2Bodies.enumerated() {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 2, body: body,
                minuteOffset: index, isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        for index in 0..<4 {
            try appendSourceRow(
                source, rowID: Int64(index + 5), chatID: 3,
                body: "budget spreadsheet update \(index)",
                minuteOffset: index, isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // The re-home: the hero now joins ONLY the other scoped chat.
        try rehomeMessage(source, messageID: 3, toChat: 3)

        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        let chatDB = try ChatDatabase(url: sourceURL)
        let tools = MessageSearchTools(
            instr: MessageSearch(database: chatDB, contacts: contacts),
            fts: FTSSearcher(store: store, chatDB: chatDB, contacts: contacts),
            indexStore: store,
            chatDB: chatDB
        )
        // "Trip Crew" scopes BOTH chats — the round-8 shape.
        let outcome = try await tools.hybridSearch(HybridMessageRetrievalRequest(
            semanticQuery: "camping tent",
            chat: "Trip Crew",
            dateRange: nil,
            limit: 4
        ))
        let candidates = try XCTUnwrap(outcome).candidates
        XCTAssertFalse(
            candidates.contains { $0.message.id == 3 },
            "the re-homed hero belongs to no exchange of the nominating chat anymore"
        )
        XCTAssertTrue(
            candidates.contains { $0.message.body == "who has the camping checklist" },
            "the rest of the nominating chat's exchange still serves"
        )
        XCTAssertTrue(
            candidates.allSatisfy { $0.message.chatRowID == 2 },
            "one exchange = one chat; nothing from the other scoped chat may stitch in"
        )
        for exchange in try XCTUnwrap(outcome).exchanges {
            XCTAssertTrue(exchange.messages.allSatisfy { $0.message.chatRowID == 2 })
        }
    }

    /// Member capture must refuse a window whose SPAN or SIZE moved
    /// between ranking and capture, even when id + chat + anchor all
    /// coincide — a rebuild from a replacement source can reuse all three
    /// numerics (Codex round 8 served a replacement group's exchange that
    /// way).
    func testWindowMemberCaptureRefusesASpanShiftedWindow() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        for index in 0..<4 {
            try insertSourceMessage(
                store: store, rowID: Int64(index + 1), chatID: 7,
                body: "camping trip plan \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        let windowID = try insertWindow(
            store: store, chatID: 7, body: "camping trip plan",
            memberIDs: [1, 2, 3, 4], fromMe: [true, false, true, false],
            handleIDs: [nil, 101, nil, 101]
        )
        let truth = try store.dbQueue.read { db in
            try Row.fetchOne(db, sql: """
                SELECT chat_id, anchor_rowid, start_date, end_date, message_count
                FROM conversation_window WHERE id = ?
                """, arguments: [windowID])
        }
        let key = ConversationWindowIndex.RankedWindowKey(
            id: windowID,
            chatID: try XCTUnwrap(truth?["chat_id"] as Int64?),
            anchorRowID: try XCTUnwrap(truth?["anchor_rowid"] as Int64?),
            startDate: try XCTUnwrap(truth?["start_date"] as Int64?),
            endDate: try XCTUnwrap(truth?["end_date"] as Int64?),
            messageCount: try XCTUnwrap(truth?["message_count"] as Int64?)
        )
        let captured = try ConversationWindowIndex.members(for: [key], store: store)
        XCTAssertEqual(captured[windowID]?.map(\.rowid), [1, 2, 3, 4])

        // The "rebuild": same id, same chat, same anchor — different span
        // (what a replacement source's coincidental reuse looks like).
        let shifted = ConversationWindowIndex.RankedWindowKey(
            id: key.id, chatID: key.chatID, anchorRowID: key.anchorRowID,
            startDate: key.startDate + 1, endDate: key.endDate,
            messageCount: key.messageCount
        )
        let refused = try ConversationWindowIndex.members(for: [shifted], store: store)
        XCTAssertNil(
            refused[windowID],
            "a moved span is a different conversation wearing the same numbers"
        )
        let shrunk = ConversationWindowIndex.RankedWindowKey(
            id: key.id, chatID: key.chatID, anchorRowID: key.anchorRowID,
            startDate: key.startDate, endDate: key.endDate,
            messageCount: key.messageCount - 1
        )
        XCTAssertNil(try ConversationWindowIndex.members(for: [shrunk], store: store)[windowID])
    }

    /// Codex round 9: an ORDINARY full rebuild between ranking and member
    /// capture reproduces every key field — id, chat, anchor, BOTH
    /// nanosecond dates, count — because the corpus is rebuilt from the
    /// same mirror with the same algorithm, while the members can differ.
    /// Field comparison cannot see that; the corpus GENERATION can. Any
    /// window write since ranking began must void the nomination.
    func testWindowMemberCaptureRefusesAcrossARebuildThatPreservesEveryKeyField() throws {
        let (store, directory) = try tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        for index in 0..<4 {
            try insertSourceMessage(
                store: store, rowID: Int64(index + 1), chatID: 7,
                body: "camping trip plan \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        _ = try ConversationWindowIndexer.rebuildAll(store: store)

        func currentKey() throws -> ConversationWindowIndex.RankedWindowKey {
            let row = try XCTUnwrap(store.dbQueue.read { db in
                try Row.fetchOne(db, sql: """
                    SELECT id, chat_id, anchor_rowid, start_date, end_date, message_count
                    FROM conversation_window ORDER BY id LIMIT 1
                    """)
            })
            return ConversationWindowIndex.RankedWindowKey(
                id: try XCTUnwrap(row["id"] as Int64?),
                chatID: try XCTUnwrap(row["chat_id"] as Int64?),
                anchorRowID: try XCTUnwrap(row["anchor_rowid"] as Int64?),
                startDate: try XCTUnwrap(row["start_date"] as Int64?),
                endDate: try XCTUnwrap(row["end_date"] as Int64?),
                messageCount: try XCTUnwrap(row["message_count"] as Int64?)
            )
        }
        func generation() throws -> String {
            try store.dbQueue.read { db in try IndexStore.windowGeneration(db: db) }
        }

        let key = try currentKey()
        let rankingGeneration = try generation()
        XCTAssertEqual(
            try ConversationWindowIndex.members(
                for: [key], store: store, expectedGeneration: rankingGeneration
            )[key.id]?.map(\.rowid),
            [1, 2, 3, 4]
        )

        // The "rebuild between ranking and capture": same mirror, same
        // algorithm — the key comes out IDENTICAL.
        _ = try ConversationWindowIndexer.rebuildAll(store: store)
        let rebuiltKey = try currentKey()
        XCTAssertEqual(rebuiltKey, key, "the whole point: every field survives")

        XCTAssertNil(
            try ConversationWindowIndex.members(
                for: [rebuiltKey], store: store, expectedGeneration: rankingGeneration
            )[rebuiltKey.id],
            "a rebuilt corpus may not satisfy a nomination ranked before it"
        )
        // A ranking that started AFTER the rebuild captures normally.
        XCTAssertEqual(
            try ConversationWindowIndex.members(
                for: [rebuiltKey], store: store, expectedGeneration: try generation()
            )[rebuiltKey.id]?.map(\.rowid),
            [1, 2, 3, 4]
        )
    }

    /// Codex round 9: the edit re-ingest keyed on the GLOBAL max stamp, so
    /// a delayed edit whose stamp landed BELOW the already-ingested
    /// maximum was never re-read — and the serve-path parity clause then
    /// dropped the row from mirror results on every later search. Per-row
    /// reconciliation must bring the mirror back to the live stamps.
    func testADelayedEditStampBelowTheIngestedMaximumStillReconciles() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<5 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // First edit: a HIGH stamp on row 5 — ingested normally, and the
        // store's edit watermark now sits at that maximum.
        let highStamp: Int64 = 700_000_000_000_000_000
        try source.write { db in
            try db.execute(
                sql: "UPDATE message SET text = ?, date_edited = ? WHERE ROWID = 5",
                arguments: ["alpha turn 4 but louder", highStamp]
            )
        }
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int64.fetchOne(db, sql: "SELECT edit_stamp FROM message_meta WHERE rowid = 5")
            }, highStamp
        )

        // The delayed edit: row 2's stamp lands BELOW the ingested max.
        let lowStamp = highStamp - 1_000
        try source.write { db in
            try db.execute(
                sql: "UPDATE message SET text = ?, date_edited = ? WHERE ROWID = 2",
                arguments: ["subtle correction landed", lowStamp]
            )
        }
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int64.fetchOne(db, sql: "SELECT edit_stamp FROM message_meta WHERE rowid = 2")
            }, lowStamp,
            "per-row reconciliation must re-ingest a below-max stamp"
        )
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try String.fetchOne(db, sql: "SELECT body FROM messages_fts WHERE rowid = 2")
            }, "subtle correction landed"
        )
        // End to end: the mirror is fresh AND the row serves with its new
        // body (under the old code the parity clause excluded it forever).
        let chatDB = try ChatDatabase(url: sourceURL)
        XCTAssertEqual(try store.freshness(against: chatDB), .ready)
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        let searcher = FTSSearcher(store: store, chatDB: chatDB, contacts: contacts)
        let served = try searcher.search(phrase: "subtle")
        XCTAssertEqual(served.map { $0.message.id }, [2])
    }

    /// Codex round 9: a restore that resurrects one pruned row AND appends
    /// one ordinary new row moves the count by +2 against the sequence's
    /// +1 — the old invariant only fired when the sequence stood STILL, so
    /// both watermarks "advanced" and the splice served. Growth must be
    /// bounded by the sequence's growth, not merely accompany it.
    func testAResurrectionMaskedByOneAppendIsStillCaughtAtCatchUp() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try enableWAL(source)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        try checkpointTruncate(source)
        let backup = try Data(contentsOf: sourceURL)

        try source.write { db in
            try db.execute(sql: "DELETE FROM message WHERE ROWID = 3")
            try db.execute(sql: "DELETE FROM chat_message_join WHERE message_id = 3")
        }
        try checkpointTruncate(source)
        // Mirror built AFTER the deletion: 5 rows, sequence 6, count 5.
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        try source.close()
        let anchor = try restoreBytes(backup, at: sourceURL)
        defer { try? anchor.close() }
        // The masking append: sequence 6 → 7 moves, count 5 → 7 moves MORE.
        try appendSourceRow(
            anchor, rowID: 7, chatID: 1,
            body: "alpha turn six", minuteOffset: 6,
            isFromMe: false, handleID: 101
        )

        XCTAssertEqual(
            try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 7,
            "count +2 vs sequence +1 is an impossible live transition — rebuild"
        )
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_meta")
            }, 7
        )
        let chatDB = try ChatDatabase(url: sourceURL)
        XCTAssertEqual(try store.freshness(against: chatDB), .ready)
    }

    /// Related round-9 finding: the edit re-ingest refreshed the MESSAGE
    /// mirror but left `window_fts` carrying the pre-edit text, so hybrid
    /// retrieval kept nominating a window by content that no longer
    /// exists. Reconciliation must refresh the affected chats' windows.
    func testAnEditedBodyStopsNominatingItsWindowByTheOldText() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        let bodies = [
            "planning the ski weekend",
            "we should talk zugzwang strategy tonight",
            "bring the chess clock",
            "see you at seven",
        ]
        for (index, body) in bodies.enumerated() {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: body, minuteOffset: index,
                isFromMe: index.isMultiple(of: 2), handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        let before = try ConversationWindowIndex.search(
            semanticQuery: "zugzwang",
            scope: ConversationWindowSearchScope(),
            store: store,
            encoder: TestEncoder()
        )
        XCTAssertFalse(before.hits.isEmpty, "pre-edit text nominates its window")

        try source.write { db in
            try db.execute(
                sql: "UPDATE message SET text = ?, date_edited = ? WHERE ROWID = 2",
                arguments: ["actually let us discuss plumbing quotes", 42_000_000_000]
            )
        }
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)

        let stale = try ConversationWindowIndex.search(
            semanticQuery: "zugzwang",
            scope: ConversationWindowSearchScope(),
            store: store,
            encoder: TestEncoder()
        )
        XCTAssertTrue(
            stale.hits.isEmpty,
            "a window may not be nominated by text its chat no longer contains"
        )
        let fresh = try ConversationWindowIndex.search(
            semanticQuery: "plumbing quotes",
            scope: ConversationWindowSearchScope(),
            store: store,
            encoder: TestEncoder()
        )
        XCTAssertFalse(fresh.hits.isEmpty, "the edited body nominates instead")
    }

    /// Codex round 9: when refinement could not fill the page from a
    /// truncated candidate fetch, both engines RECURSED into a second
    /// read — so the served rows came from a snapshot the continuity probe
    /// never described. The rescan must happen inside the SAME
    /// read/transaction, and the probe must describe the LAST fetch.
    func testUncappedRescanServesTheRightRowAndProbesItsOwnSnapshot() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        // Oldest row is the ONLY word-boundary match; 20 newer rows match
        // the coarse substring prefilter but fail refinement — so a
        // limit-1 search truncates its 8x candidate fetch on pure noise
        // and must rescan unbounded.
        try appendSourceRow(
            source, rowID: 1, chatID: 1,
            body: "scamp site booked", minuteOffset: 0,
            isFromMe: false, handleID: 101
        )
        for index in 2...21 {
            try appendSourceRow(
                source, rowID: Int64(index), chatID: 1,
                body: "scamping noise \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let chatDB = try ChatDatabase(url: sourceURL)
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])

        var probeCalls = 0
        var probedDates: [Int64] = []
        let instr = MessageSearch(database: chatDB, contacts: contacts)
        let instrServed = try instr.search(
            phrase: "scamp", limit: 1,
            inSnapshot: { _, dates in
                probeCalls += 1
                probedDates = dates
            }
        )
        XCTAssertEqual(instrServed.map { $0.message.id }, [1])
        XCTAssertEqual(probeCalls, 1, "one serving snapshot, one probe")
        XCTAssertEqual(
            probedDates.count, 21,
            "the probe must describe the UNBOUNDED fetch that supplied the page"
        )

        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.freshness(against: chatDB), .ready)

        probeCalls = 0
        probedDates = []
        let fts = FTSSearcher(store: store, chatDB: chatDB, contacts: contacts)
        let ftsServed = try fts.search(
            phrase: "scamp", limit: 1,
            inSnapshot: { _, dates in
                probeCalls += 1
                probedDates = dates
            }
        )
        XCTAssertEqual(ftsServed.map { $0.message.id }, [1])
        XCTAssertEqual(probeCalls, 1)
        XCTAssertEqual(probedDates.count, 21)
    }

    /// Codex round 10 F1: the reconciliation trigger summed stamps as a
    /// MULTISET — pruning stamped row 2 and applying a delayed edit with
    /// that very stamp to row 3 (while row 5 holds the maximum) left count
    /// and both sums unchanged, and the mirror missed row 3's new keyword
    /// through three ticks. The signature must bind each stamp to its row.
    func testAStampMovingBetweenRowsStillReconciles() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<5 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let movedStamp: Int64 = 650_000_000_000_000_000
        let maxStamp: Int64 = 700_000_000_000_000_000
        try source.write { db in
            try db.execute(
                sql: "UPDATE message SET date_edited = ? WHERE ROWID = 2",
                arguments: [movedStamp]
            )
            try db.execute(
                sql: "UPDATE message SET date_edited = ? WHERE ROWID = 5",
                arguments: [maxStamp]
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // Prune the stamped row 2; the SAME stamp lands on row 3 as a
        // delayed edit carrying new text. Stamp multiset unchanged.
        try source.write { db in
            try db.execute(sql: "DELETE FROM message WHERE ROWID = 2")
            try db.execute(sql: "DELETE FROM chat_message_join WHERE message_id = 2")
            try db.execute(
                sql: "UPDATE message SET text = ?, date_edited = ? WHERE ROWID = 3",
                arguments: ["migrated keyword zephyr", movedStamp]
            )
        }
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try String.fetchOne(db, sql: "SELECT body FROM messages_fts WHERE rowid = 3")
            }, "migrated keyword zephyr",
            "a stamp that moved between row identities must still re-ingest its new row"
        )
        let chatDB = try ChatDatabase(url: sourceURL)
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        let searcher = FTSSearcher(store: store, chatDB: chatDB, contacts: contacts)
        XCTAssertEqual(try searcher.search(phrase: "zephyr").map { $0.message.id }, [3])
    }

    /// Codex round 10 F2: a restore that resurrects pruned row 3, prunes a
    /// DIFFERENT row, and appends one message moves count AND sequence by
    /// one each — the growth-bound delta check passes. The below-checkpoint
    /// row-identity sums (plus the exact subset merge against the mirror)
    /// must still prove the resurrection.
    func testNetGrowthCannotHideAResurrectedRow() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try enableWAL(source)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        try checkpointTruncate(source)
        let backup = try Data(contentsOf: sourceURL)

        try source.write { db in
            try db.execute(sql: "DELETE FROM message WHERE ROWID = 3")
            try db.execute(sql: "DELETE FROM chat_message_join WHERE message_id = 3")
        }
        try checkpointTruncate(source)
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        try source.close()
        let anchor = try restoreBytes(backup, at: sourceURL)
        defer { try? anchor.close() }
        // Prune a DIFFERENT row and append one: count 5 → 6 (+1) with
        // sequence 6 → 7 (+1) — deltas an ordinary tick produces.
        try anchor.write { db in
            try db.execute(sql: "DELETE FROM message WHERE ROWID = 2")
            try db.execute(sql: "DELETE FROM chat_message_join WHERE message_id = 2")
        }
        try appendSourceRow(
            anchor, rowID: 7, chatID: 1,
            body: "alpha turn six", minuteOffset: 6,
            isFromMe: false, handleID: 101
        )

        XCTAssertEqual(
            try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 6,
            "the resurrected row 3 is not in the mirror — rebuild, not tail-ingest"
        )
        let chatDB = try ChatDatabase(url: sourceURL)
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        let searcher = FTSSearcher(store: store, chatDB: chatDB, contacts: contacts)
        let served = try searcher.search(phrase: "alpha")
        XCTAssertEqual(
            Set(served.map { $0.message.id }), Set([1, 3, 4, 5, 6, 7]),
            "FTS must match the source exactly, resurrected row included"
        )
    }

    /// Prune/resurrect sets with EQUAL power sums at every tested degree
    /// (Prouhet–Tarry–Escott: {1,4,6,7} vs {2,3,5,8} share count, sum and
    /// sum of squares): any polynomial row-identity sum cancels, so the
    /// watermark digest must key on the GUID — adjacent rows' UUIDs are
    /// uncorrelated. The subset merge must then prove the resurrections.
    func testPowerSumCancellingPruneAndResurrectIsStillCaught() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try enableWAL(source)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<10 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101,
                guid: UUID().uuidString   // real-shaped GUIDs: random hex
            )
        }
        try checkpointTruncate(source)
        let backup = try Data(contentsOf: sourceURL)

        // Mirror built WITHOUT {2, 3, 5, 8}.
        try source.write { db in
            try db.execute(sql: "DELETE FROM message WHERE ROWID IN (2, 3, 5, 8)")
            try db.execute(sql: "DELETE FROM chat_message_join WHERE message_id IN (2, 3, 5, 8)")
        }
        try checkpointTruncate(source)
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        try source.close()
        let anchor = try restoreBytes(backup, at: sourceURL)
        defer { try? anchor.close() }
        // Resurrect {2,3,5,8} (the restore) and prune {1,4,6,7}: count,
        // ROWID sum AND sum of squares are all preserved.
        try anchor.write { db in
            try db.execute(sql: "DELETE FROM message WHERE ROWID IN (1, 4, 6, 7)")
            try db.execute(sql: "DELETE FROM chat_message_join WHERE message_id IN (1, 4, 6, 7)")
        }

        XCTAssertEqual(
            try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 6,
            "resurrected rows the mirror never ingested force the rebuild"
        )
        let served = try store.dbQueue.read { db in
            try Int64.fetchAll(db, sql: "SELECT rowid FROM message_meta ORDER BY rowid")
        }
        XCTAssertEqual(served, [2, 3, 5, 8, 9, 10])
    }

    /// Codex round 10 F3: the window-repair obligation lived only in
    /// process memory — a process exit between the body commit and the
    /// window rebuild left `window_fts` nominating by text that no longer
    /// exists, while every checkpoint read caught-up. The obligation is
    /// durable now; a fresh process's first catch-up must honor it.
    func testAPersistedWindowRepairObligationSurvivesAProcessExit() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        let bodies = [
            "planning the ski weekend",
            "we should talk zugzwang strategy tonight",
            "bring the chess clock",
            "see you at seven",
        ]
        for (index, body) in bodies.enumerated() {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: body, minuteOffset: index,
                isFromMe: index.isMultiple(of: 2), handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // Stage EXACTLY what a crash mid-repair leaves behind: the source
        // edit happened, the mirror body and stamp are already current
        // (so the reconciliation signature AGREES and never re-fires),
        // the durable obligation row exists — but window_fts is stale.
        let stamp: Int64 = 42_000_000_000
        try source.write { db in
            try db.execute(
                sql: "UPDATE message SET text = ?, date_edited = ? WHERE ROWID = 2",
                arguments: ["actually let us discuss plumbing quotes", stamp]
            )
        }
        try store.dbQueue.write { db in
            try db.execute(
                sql: "UPDATE message_meta SET edit_stamp = ? WHERE rowid = 2",
                arguments: [stamp]
            )
            try db.execute(
                sql: "INSERT OR REPLACE INTO messages_fts(rowid, body) VALUES (2, ?)",
                arguments: ["actually let us discuss plumbing quotes"]
            )
            try db.execute(
                sql: "INSERT OR IGNORE INTO pending_window_repair(chat_id) VALUES (1)"
            )
        }
        // The staged (crashed) state must be UNSERVABLE, not merely stale:
        // the window text is from one body version and the member stamp
        // from another, so every per-field check reads current while a
        // "zugzwang" query would serve the replacement body (Codex round
        // 11 finding 9). The pending obligation excludes the chat from
        // nomination until its repair retires.
        let staleBefore = try ConversationWindowIndex.search(
            semanticQuery: "zugzwang",
            scope: ConversationWindowSearchScope(),
            store: store,
            encoder: TestEncoder()
        )
        XCTAssertTrue(
            staleBefore.hits.isEmpty,
            "an obligated chat's windows must not serve before the repair"
        )

        // "Fresh process": a normal catch-up with agreeing signatures.
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)
        let afterStale = try ConversationWindowIndex.search(
            semanticQuery: "zugzwang",
            scope: ConversationWindowSearchScope(),
            store: store,
            encoder: TestEncoder()
        )
        XCTAssertTrue(afterStale.hits.isEmpty, "the durable obligation repaired the window")
        let afterFresh = try ConversationWindowIndex.search(
            semanticQuery: "plumbing quotes",
            scope: ConversationWindowSearchScope(),
            store: store,
            encoder: TestEncoder()
        )
        XCTAssertFalse(afterFresh.hits.isEmpty)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_window_repair")
            }, 0,
            "the obligation retires in the rebuild's own transaction"
        )
    }

    /// Codex round 10 F4: an edit + re-home in one transaction repaired
    /// only the DESTINATION chat's windows; the former chat kept
    /// nominating neighbors by the old text. The old mirror chat must be
    /// repaired too.
    func testAnEditedAndReHomedMessageRepairsItsFormerChatToo() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        try insertSourceChat(source, chatID: 2, displayName: "Bravo")
        try appendSourceRow(
            source, rowID: 1, chatID: 1,
            body: "camping forest trip soon", minuteOffset: 0,
            isFromMe: false, handleID: 101
        )
        try appendSourceRow(
            source, rowID: 2, chatID: 1,
            body: "neutral reply noted", minuteOffset: 1,
            isFromMe: true, handleID: nil
        )
        try appendSourceRow(
            source, rowID: 3, chatID: 2,
            body: "bravo filler message", minuteOffset: 2,
            isFromMe: false, handleID: 101
        )
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        XCTAssertFalse(try ConversationWindowIndex.search(
            semanticQuery: "camping forest",
            scope: ConversationWindowSearchScope(chatIDs: [1]),
            store: store, encoder: TestEncoder()
        ).hits.isEmpty)

        // One transaction: the camping message's body becomes unrelated
        // AND it moves to chat 2.
        try source.write { db in
            try db.execute(
                sql: "UPDATE message SET text = ?, date_edited = ? WHERE ROWID = 1",
                arguments: ["totally unrelated errand", 42_000_000_000]
            )
            try db.execute(
                sql: "UPDATE chat_message_join SET chat_id = 2 WHERE message_id = 1"
            )
        }
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)

        let formerChat = try ConversationWindowIndex.search(
            semanticQuery: "camping forest",
            scope: ConversationWindowSearchScope(chatIDs: [1]),
            store: store, encoder: TestEncoder()
        )
        XCTAssertTrue(
            formerChat.hits.isEmpty,
            "the FORMER chat may not keep nominating by the departed text"
        )
    }

    /// Codex round 10 F6: GUID + date survive an edit, so a nomination
    /// materialized AFTER the live row was rewritten served content the
    /// query never matched. The captured edit stamp must gate
    /// materialization exactly like the FTS parity clause gates serving.
    func testHybridMaterializationDropsAMemberWhoseStampMoved() async throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        try appendSourceRow(
            source, rowID: 1, chatID: 1,
            body: "camping forest trip soon", minuteOffset: 0,
            isFromMe: false, handleID: 101
        )
        try appendSourceRow(
            source, rowID: 2, chatID: 1,
            body: "pack the stove", minuteOffset: 1,
            isFromMe: true, handleID: nil
        )
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // The live row is rewritten AFTER the mirror's nomination state
        // was built (same GUID, same date, new stamp + body) and the
        // mirror has NOT caught up — exactly the capture-to-materialize
        // interleave, held still. (Sync helper: in an async test,
        // `DatabaseQueue.write` resolves to GRDB's async overload.)
        try editMessageBody(
            source, rowID: 1,
            text: "unrelated replacement", stamp: 42_000_000_000
        )
        let chatDB = try ChatDatabase(url: sourceURL)
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        let tools = MessageSearchTools(
            instr: MessageSearch(database: chatDB, contacts: contacts),
            fts: FTSSearcher(store: store, chatDB: chatDB, contacts: contacts),
            indexStore: store,
            chatDB: chatDB
        )
        let outcome = try await tools.hybridSearch(HybridMessageRetrievalRequest(
            semanticQuery: "camping forest",
            chat: nil,
            dateRange: nil,
            limit: 4
        ))
        let candidates = outcome?.candidates ?? []
        XCTAssertFalse(
            candidates.contains { $0.message.body.contains("unrelated replacement") },
            "an edited-under-nomination member must drop, not serve rewritten content"
        )
    }

    /// Codex round 10 F7: a COUNTER generation is local history — two
    /// mirrors built independently both counted to the same small integer,
    /// and a paired source+mirror restore between ranking and capture then
    /// matched every field AND the generation. Random tokens from
    /// independent histories can never coincide.
    func testIndependentlyBuiltMirrorsNeverShareAGeneration() throws {
        let (storeA, dirA) = try tempStore()
        defer { try? FileManager.default.removeItem(at: dirA) }
        let (storeB, dirB) = try tempStore()
        defer { try? FileManager.default.removeItem(at: dirB) }

        for index in 0..<4 {
            try insertSourceMessage(
                store: storeA, rowID: Int64(index + 1), chatID: 7,
                body: "camping trip plan \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
            try insertSourceMessage(
                store: storeB, rowID: Int64(index + 1), chatID: 7,
                body: "camping trip plan \(index)", minuteOffset: index,
                isFromMe: index.isMultiple(of: 2),
                handleID: index.isMultiple(of: 2) ? nil : 101
            )
        }
        _ = try ConversationWindowIndexer.rebuildAll(store: storeA)
        _ = try ConversationWindowIndexer.rebuildAll(store: storeB)
        let genA = try storeA.dbQueue.read { db in try IndexStore.windowGeneration(db: db) }
        let genB = try storeB.dbQueue.read { db in try IndexStore.windowGeneration(db: db) }
        XCTAssertFalse(genA.isEmpty)
        XCTAssertNotEqual(
            genA, genB,
            "identical corpora, identical build paths — the token must still differ"
        )
        // A ranking that started against mirror A cannot capture members
        // from mirror B, even though every window field coincides.
        let row = try XCTUnwrap(storeB.dbQueue.read { db in
            try Row.fetchOne(db, sql: """
                SELECT id, chat_id, anchor_rowid, start_date, end_date, message_count
                FROM conversation_window ORDER BY id LIMIT 1
                """)
        })
        let keyB = ConversationWindowIndex.RankedWindowKey(
            id: try XCTUnwrap(row["id"] as Int64?),
            chatID: try XCTUnwrap(row["chat_id"] as Int64?),
            anchorRowID: try XCTUnwrap(row["anchor_rowid"] as Int64?),
            startDate: try XCTUnwrap(row["start_date"] as Int64?),
            endDate: try XCTUnwrap(row["end_date"] as Int64?),
            messageCount: try XCTUnwrap(row["message_count"] as Int64?)
        )
        XCTAssertNil(
            try ConversationWindowIndex.members(
                for: [keyB], store: storeB, expectedGeneration: genA
            )[keyB.id]
        )
    }

    /// Codex round 10 F12 (P3) / round 11 F11: a pruned stamped row used
    /// to stay in the mirror behind an orphan marker — windows rebuilt
    /// from the mirror then kept nominating its text. Round 12: the
    /// identity merge DELETES pruned rows (fts + meta) in the same pass
    /// and schedules the chat's window repair; later ticks stay quiet
    /// with nothing to re-enumerate and no marker to maintain.
    func testAPrunedStampedRowIsDeletedFromTheMirrorInOnePass() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<5 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        try source.write { db in
            try db.execute(
                sql: "UPDATE message SET date_edited = ? WHERE ROWID = 2",
                arguments: [42_000_000_000]
            )
            try db.execute(
                sql: "UPDATE message SET date_edited = ? WHERE ROWID = 5",
                arguments: [84_000_000_000]
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        try source.write { db in
            try db.execute(sql: "DELETE FROM message WHERE ROWID = 2")
            try db.execute(sql: "DELETE FROM chat_message_join WHERE message_id = 2")
        }
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_meta WHERE rowid = 2")
            }, 0,
            "the pruned row leaves the mirror in the same pass"
        )
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM edit_stamp_orphans")
            }, 0,
            "no marker to maintain — the row is simply gone"
        )
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_window_repair")
            }, 0,
            "the chat's window repair retired inside the same pass"
        )
        // Quiet ticks: nothing left to reconcile or re-enumerate.
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int64.fetchOne(db, sql: "SELECT edit_stamp FROM message_meta WHERE rowid = 5")
            }, 84_000_000_000,
            "the surviving stamped row keeps serving through quiet ticks"
        )
    }

    // MARK: - Codex round 12: hash-digest signatures and serving gates

    /// Codex round 11 finding 1: every fixed arithmetic signature over
    /// rowids is a polynomial, and polynomials have Prouhet–Tarry–Escott
    /// collision families. The canonical fixture: stamps leave rows
    /// {2, 5} and appear on rows {3, 4} carrying the SAME stamp value —
    /// equal stamped-row count, equal plain stamp sum, and equal
    /// rowid-weighted (bilinear) sum, since 2 + 5 = 3 + 4. The FNV
    /// digest signature hashes each stamp WITH its row identity, so the
    /// redistribution must be caught and all four rows re-ingested.
    func testStampRedistributionAcrossARowidCollisionFamilyIsCaught() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<6 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // Act one: rows 2 and 5 are edited (same stamp) and re-ingested.
        let stamp: Int64 = 42_000_000_000
        try editMessageBody(source, rowID: 2, text: "edited two", stamp: stamp)
        try editMessageBody(source, rowID: 5, text: "edited five", stamp: stamp)
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int64.fetchOne(db, sql: "SELECT edit_stamp FROM message_meta WHERE rowid = 2")
            }, stamp
        )

        // Act two: the collision family. Stamps vanish from {2, 5} (bodies
        // restored) and appear on {3, 4} with the same value and new
        // bodies. Count, plain sum, and rowid-weighted sum all cancel.
        try source.write { db in
            try db.execute(
                sql: "UPDATE message SET text = 'alpha turn 1', date_edited = 0 WHERE ROWID = 2"
            )
            try db.execute(
                sql: "UPDATE message SET text = 'alpha turn 4', date_edited = 0 WHERE ROWID = 5"
            )
            try db.execute(
                sql: "UPDATE message SET text = 'sneaky three', date_edited = ? WHERE ROWID = 3",
                arguments: [stamp]
            )
            try db.execute(
                sql: "UPDATE message SET text = 'sneaky four', date_edited = ? WHERE ROWID = 4",
                arguments: [stamp]
            )
        }
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)

        let chatDB = try ChatDatabase(url: sourceURL)
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        let searcher = FTSSearcher(store: store, chatDB: chatDB, contacts: contacts)
        let sneaky = try searcher.search(phrase: "sneaky")
        XCTAssertEqual(
            Set(sneaky.map(\.message.body)), ["sneaky three", "sneaky four"],
            "the redistributed stamps' new bodies must serve"
        )
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int64.fetchOne(db, sql: "SELECT edit_stamp FROM message_meta WHERE rowid = 2")
            }, 0,
            "the vanished stamp resets on re-ingest"
        )
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int64.fetchOne(db, sql: "SELECT edit_stamp FROM message_meta WHERE rowid = 4")
            }, stamp,
            "the arrived stamp records on re-ingest"
        )
        // Quiet tick afterwards: signatures agree again.
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)
    }

    /// Codex round 11 findings 2 and 13: the old GUID digest summed
    /// per-character values, so swapping two ANAGRAM guids between rows
    /// left every character-sum signature unchanged — a fork restored
    /// over the same rowids served the wrong message bodies under the
    /// wrong identities. The FNV digest hashes the ordered bytes of
    /// guid#rowid; the swap must force the identity merge, which sees a
    /// different GUID at a mirrored rowid and rebuilds.
    func testAnagramGUIDSwapAtFixedRowidsForcesARebuild() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        for index in 0..<6 {
            let guid: String?
            switch index {
            case 2: guid = "guid-ab"
            case 3: guid = "guid-ba"
            default: guid = nil
            }
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101, guid: guid
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // The swap: same rowids, same character multiset, same count,
        // same sequence — invisible to every character-sum signature.
        try source.write { db in
            try db.execute(sql: "UPDATE message SET guid = 'guid-ba' WHERE ROWID = 3")
            try db.execute(sql: "UPDATE message SET guid = 'guid-ab' WHERE ROWID = 4")
        }
        XCTAssertEqual(
            try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 6,
            "a different GUID at a mirrored rowid is a provenance violation — full rebuild"
        )
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try String.fetchOne(db, sql: "SELECT guid FROM message_meta WHERE rowid = 3")
            }, "guid-ba",
            "the rebuilt mirror carries the live identities"
        )
    }

    /// Codex round 11 finding 4: when the stamped identity sums were
    /// MISSING (a build that died between its checkpointed batches and
    /// the end-of-pass stamping), catch-up skipped the identity check
    /// entirely and BLESSED whatever the mirror held. Missing sums must
    /// force the exact merge instead.
    func testMissingIdentitySumsNeverBlessTheMirror() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        for index in 0..<5 {
            let guid: String?
            switch index {
            case 1: guid = "guid-ab"
            case 2: guid = "guid-ba"
            default: guid = nil
            }
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101, guid: guid
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // The crash artifact: identity sums never stamped.
        try store.dbQueue.write { db in
            try db.execute(sql: """
                DELETE FROM index_state
                WHERE key IN ('source_rowid_sum', 'source_rowid_sq_sum', 'source_rowid_sq2_sum')
            """)
        }
        store.invalidateSourceVerification()
        // And a divergence the skipped check used to wave through.
        try source.write { db in
            try db.execute(sql: "UPDATE message SET guid = 'guid-ba' WHERE ROWID = 2")
            try db.execute(sql: "UPDATE message SET guid = 'guid-ab' WHERE ROWID = 3")
        }
        XCTAssertEqual(
            try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 5,
            "missing sums force the merge; the merge sees the fork and rebuilds"
        )
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try String.fetchOne(db, sql: "SELECT guid FROM message_meta WHERE rowid = 2")
            }, "guid-ba"
        )
    }

    /// Codex round 11 finding 5: an orphan marker excludes its mirror row
    /// from the stamp signature — so a restore that brought the row back
    /// UNSTAMPED was invisible to both signature sides, and the marker
    /// hid the restored body forever (the serve-path parity clause kept
    /// dropping it). The resurrection sweep must re-ingest any orphan
    /// whose rowid is live-and-dated again and clear the marker.
    func testAStaleOrphanMarkerOnALiveRowIsSweptAndReIngested() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        for index in 0..<3 {
            try appendSourceRow(
                source, rowID: Int64(index + 1), chatID: 1,
                body: "alpha turn \(index)", minuteOffset: index,
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // Two edits land and re-ingest; the mirror stamps rows 2 and 3.
        try editMessageBody(source, rowID: 2, text: "edited two", stamp: 42_000_000_000)
        try editMessageBody(source, rowID: 3, text: "edited three", stamp: 84_000_000_000)
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)

        // The crash artifact + the restore: a stale orphan marker sits on
        // row 2 while the live row is back, dated, UNSTAMPED, with a
        // restored body. Marker excludes row 2 from the mirror signature;
        // the live signature never contained an unstamped row — both
        // sides agree, and only the sweep can see the resurrection.
        try source.write { db in
            try db.execute(
                sql: "UPDATE message SET text = 'restored two', date_edited = 0 WHERE ROWID = 2"
            )
        }
        try store.dbQueue.write { db in
            try db.execute(sql: "INSERT INTO edit_stamp_orphans(rowid) VALUES (2)")
        }
        store.invalidateSourceVerification()

        let chatDB = try ChatDatabase(url: sourceURL)
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        let searcher = FTSSearcher(store: store, chatDB: chatDB, contacts: contacts)
        // The finding's symptom, held still: parity drops the row.
        XCTAssertTrue(
            try searcher.search(phrase: "restored").isEmpty,
            "pre-sweep, the marker + parity clause hide the restored body"
        )
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM edit_stamp_orphans")
            }, 0,
            "the sweep clears the stale marker"
        )
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int64.fetchOne(db, sql: "SELECT edit_stamp FROM message_meta WHERE rowid = 2")
            }, 0
        )
        let healed = try searcher.search(phrase: "restored")
        XCTAssertEqual(
            healed.map(\.message.body), ["restored two"],
            "the restored body serves after the sweep re-ingests it"
        )
    }

    /// A dateless row is never mirrored — but Messages CAN fill a date in
    /// later (delayed delivery metadata). The row then becomes
    /// ingest-eligible BELOW the checkpoint, where the tail cursor never
    /// looks. The identity sums (restricted to dated rows, so they track
    /// eligibility itself) must flip, and the merge must notice the
    /// mirror is missing an eligible row.
    func testADatelessRowTurningDatedIsCaughtByTheIdentityMerge() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        for rowID in [Int64(1), 2] {
            try appendSourceRow(
                source, rowID: rowID, chatID: 1,
                body: "alpha turn \(rowID)", minuteOffset: Int(rowID),
                isFromMe: false, handleID: 101
            )
        }
        try source.write { db in
            try db.execute(sql: """
                INSERT INTO message(ROWID, guid, text, date, is_from_me, handle_id, associated_message_type)
                VALUES (3, 'message-3', 'phantom cactus story', NULL, 0, 101, 0)
            """)
            try db.execute(
                sql: "INSERT INTO chat_message_join(chat_id, message_id) VALUES (1, 3)"
            )
        }
        for rowID in [Int64(4), 5] {
            try appendSourceRow(
                source, rowID: rowID, chatID: 1,
                body: "alpha turn \(rowID)", minuteOffset: Int(rowID),
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(try store.indexedRowCount(), 4, "the dateless row is not mirrored")

        try source.write { db in
            try db.execute(
                sql: "UPDATE message SET date = ? WHERE ROWID = 3",
                arguments: [MessageDate.nanosecondsSinceMacEpoch(
                    from: Date(timeIntervalSince1970: 1_700_000_150)
                )]
            )
        }
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(
            try store.indexedRowCount(), 5,
            "the newly dated row must join the mirror"
        )
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_meta WHERE rowid = 3")
            }, 1
        )
    }

    /// Codex round 11 finding 8: the live stamp signature used to count a
    /// stamped DATELESS row, which can never have a mirror counterpart —
    /// a permanent mismatch that re-ran the detailed reconciliation and
    /// scheduled a window repair on EVERY quiet tick. The live side now
    /// mirrors ingest eligibility; such a row must stay silent.
    func testAStampedDatelessRowStaysQuietAcrossTicks() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        for rowID in [Int64(1), 2] {
            try appendSourceRow(
                source, rowID: rowID, chatID: 1,
                body: "alpha turn \(rowID)", minuteOffset: Int(rowID),
                isFromMe: false, handleID: 101
            )
        }
        try source.write { db in
            try db.execute(sql: """
                INSERT INTO message(ROWID, guid, text, date, is_from_me, handle_id,
                                    associated_message_type, date_edited)
                VALUES (3, 'message-3', 'dateless but stamped', NULL, 0, 101, 0, 42000000000)
            """)
        }
        for rowID in [Int64(4), 5] {
            try appendSourceRow(
                source, rowID: rowID, chatID: 1,
                body: "alpha turn \(rowID)", minuteOffset: Int(rowID),
                isFromMe: false, handleID: 101
            )
        }
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        for _ in 0..<2 {
            XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0)
            XCTAssertEqual(
                try store.dbQueue.read { db in
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_window_repair")
                }, 0,
                "a stamped dateless row must not schedule repairs on quiet ticks"
            )
            XCTAssertEqual(
                try store.dbQueue.read { db in
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM edit_stamp_orphans")
                }, 0,
                "nor may it accrete orphan markers"
            )
        }
    }

    /// Codex round 11 finding 11: windows are REBUILT from the mirror, so
    /// a retention prune that left its mirror row in place kept the
    /// pruned text nominable forever. The merge now deletes pruned rows
    /// and repairs their chats' windows in the same pass — the text must
    /// stop nominating immediately after catch-up.
    func testAPrunedRowStopsNominatingItsWindow() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try appendSourceRow(
            source, rowID: 1, chatID: 1,
            body: "camping forest trip soon", minuteOffset: 0,
            isFromMe: false, handleID: 101
        )
        try appendSourceRow(
            source, rowID: 2, chatID: 1,
            body: "pack the stove", minuteOffset: 1,
            isFromMe: true, handleID: nil
        )
        try appendSourceRow(
            source, rowID: 3, chatID: 2,
            body: "beta filler note", minuteOffset: 0,
            isFromMe: false, handleID: 202
        )
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        let before = try ConversationWindowIndex.search(
            semanticQuery: "camping forest",
            scope: ConversationWindowSearchScope(),
            store: store, encoder: TestEncoder()
        )
        XCTAssertFalse(before.hits.isEmpty, "sanity: the text nominates pre-prune")

        try source.write { db in
            try db.execute(sql: "DELETE FROM message WHERE ROWID = 1")
            try db.execute(sql: "DELETE FROM chat_message_join WHERE message_id = 1")
        }
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)

        let after = try ConversationWindowIndex.search(
            semanticQuery: "camping forest",
            scope: ConversationWindowSearchScope(),
            store: store, encoder: TestEncoder()
        )
        XCTAssertTrue(
            after.hits.isEmpty,
            "pruned text must stop nominating as soon as catch-up completes"
        )
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_window_repair")
            }, 0,
            "the repair retires inside the same pass"
        )
    }

    /// Codex round 11 finding 11, membership half: a chat_message_join
    /// move with NO body edit and NO stamp was invisible to every
    /// signature — the mirror kept the old home, chat-scoped search
    /// filtered against stale membership, and the old chat's windows
    /// kept nominating the departed text. The home signature
    /// (hg_digest(guid#rowid@chat)) must catch the bare move; fanout
    /// collapses to MAX(chat_id) deterministically so dual-homed rows
    /// don't flap between ticks.
    func testABareReHomeMovesTheMirrorHomeAndItsWindows() throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try appendSourceRow(
            source, rowID: 1, chatID: 1,
            body: "camping forest trip soon", minuteOffset: 0,
            isFromMe: false, handleID: 101
        )
        try appendSourceRow(
            source, rowID: 2, chatID: 1,
            body: "pack the stove", minuteOffset: 1,
            isFromMe: true, handleID: nil
        )
        try appendSourceRow(
            source, rowID: 3, chatID: 2,
            body: "beta filler note", minuteOffset: 0,
            isFromMe: false, handleID: 202
        )
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // The bare move: no edit, no stamp, no new rows.
        try source.write { db in
            try db.execute(sql: "UPDATE chat_message_join SET chat_id = 2 WHERE message_id = 1")
        }
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int64.fetchOne(db, sql: "SELECT chat_id FROM message_meta WHERE rowid = 1")
            }, 2,
            "the mirror home follows the bare membership move"
        )
        let formerChat = try ConversationWindowIndex.search(
            semanticQuery: "camping forest",
            scope: ConversationWindowSearchScope(chatIDs: [1]),
            store: store, encoder: TestEncoder()
        )
        XCTAssertTrue(
            formerChat.hits.isEmpty,
            "the former chat may not keep nominating by the departed text"
        )
        let newChat = try ConversationWindowIndex.search(
            semanticQuery: "camping forest",
            scope: ConversationWindowSearchScope(chatIDs: [2]),
            store: store, encoder: TestEncoder()
        )
        XCTAssertFalse(
            newChat.hits.isEmpty,
            "the new chat must nominate the arrived text"
        )

        // Dual-homed fanout: row 2 joins chat 2 WITHOUT leaving chat 1.
        // The deterministic MAX collapse re-homes it once, then stays
        // quiet — the old order-dependent last-join flapped between ticks.
        try source.write { db in
            try db.execute(sql: "INSERT INTO chat_message_join(chat_id, message_id) VALUES (2, 2)")
        }
        _ = try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store)
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int64.fetchOne(db, sql: "SELECT chat_id FROM message_meta WHERE rowid = 2")
            }, 2,
            "fanout collapses to MAX(chat_id)"
        )
        XCTAssertEqual(
            try IndexBuilder.catchUp(chatDBURL: sourceURL, store: store), 0,
            "the collapse is deterministic — no flapping on the next tick"
        )
        XCTAssertEqual(
            try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_window_repair")
            }, 0
        )
    }

    /// Codex round 11 finding 12: hybrid materialization dropped only the
    /// INDIVIDUAL member whose verification failed — the window still
    /// served, misattributing its remaining members to a context the
    /// query matched through departed text. A window with ANY failed
    /// member must drop whole.
    func testHybridDropsTheWholeWindowWhenAnyMemberFailsVerification() async throws {
        let (directory, sourceURL) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSourceChatDB(at: sourceURL)
        try insertSourceChat(source, chatID: 1, displayName: "Alpha")
        try appendSourceRow(
            source, rowID: 1, chatID: 1,
            body: "camping forest trip soon", minuteOffset: 0,
            isFromMe: false, handleID: 101
        )
        try appendSourceRow(
            source, rowID: 2, chatID: 1,
            body: "pack the stove", minuteOffset: 1,
            isFromMe: true, handleID: nil
        )
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        _ = try IndexBuilder.buildFullIndex(chatDBURL: sourceURL, store: store)

        // The nominating member is rewritten live; the mirror has not
        // caught up. Its own materialization fails — and the sibling must
        // fall with it, not serve under a context the query never matched.
        try editMessageBody(
            source, rowID: 1,
            text: "unrelated replacement", stamp: 42_000_000_000
        )
        let chatDB = try ChatDatabase(url: sourceURL)
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        let tools = MessageSearchTools(
            instr: MessageSearch(database: chatDB, contacts: contacts),
            fts: FTSSearcher(store: store, chatDB: chatDB, contacts: contacts),
            indexStore: store,
            chatDB: chatDB
        )
        let outcome = try await tools.hybridSearch(HybridMessageRetrievalRequest(
            semanticQuery: "camping forest",
            chat: nil,
            dateRange: nil,
            limit: 4
        ))
        let candidates = outcome?.candidates ?? []
        XCTAssertFalse(
            candidates.contains { $0.message.body.contains("unrelated replacement") },
            "the edited-under-nomination member must not serve"
        )
        XCTAssertFalse(
            candidates.contains { $0.message.body.contains("pack the stove") },
            "the window drops WHOLE — the sibling may not serve either"
        )
    }

    private func hasMatchingPrefix(_ source: DatabaseQueue, store: IndexStore) throws -> Bool {
        try IndexBuilder.unchangedPrefix(
            source, store: store, last: store.lastIndexedROWID(),
            stamp: IndexBuilder.editStampExpr(IndexBuilder.sourceEditColumns(source))
        ) != nil
    }

    func testPrefixUsesMaximumHomeAndRejectsARealMove() throws {
        let (directory, url) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try makeSourceChatDB(at: url)
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        try appendSourceRow(source, rowID: 1, chatID: 2, body: "alpha",
                            minuteOffset: 1, isFromMe: false, handleID: 1)
        try source.write { try $0.execute(sql: "INSERT INTO chat_message_join VALUES (1, 1)") }
        _ = try IndexBuilder.buildFullIndex(chatDBURL: url, store: store)
        try appendSourceRow(source, rowID: 2, chatID: 1, body: "beta",
                            minuteOffset: 2, isFromMe: false, handleID: 1)
        XCTAssertTrue(try hasMatchingPrefix(source, store: store))
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: url, store: store), 1)
        try source.write { try $0.execute(sql: "DELETE FROM chat_message_join WHERE chat_id = 2") }
        XCTAssertFalse(try hasMatchingPrefix(source, store: store))
        _ = try IndexBuilder.catchUp(chatDBURL: url, store: store)
        XCTAssertEqual(try store.dbQueue.read { db in
            try Int.fetchOne(db, sql: "SELECT chat_id FROM message_meta WHERE rowid = 1")
        }, 1)
    }

    func testPrefixCountsOnlyDatedRowsButDetectsLostEligibility() throws {
        let (directory, url) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try makeSourceChatDB(at: url)
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        try source.write { try $0.execute(sql: "INSERT INTO message(ROWID, date) VALUES (1, NULL)") }
        try appendSourceRow(source, rowID: 2, chatID: 1, body: "beta",
                            minuteOffset: 2, isFromMe: false, handleID: 1)
        _ = try IndexBuilder.buildFullIndex(chatDBURL: url, store: store)
        try appendSourceRow(source, rowID: 3, chatID: 1, body: "gamma",
                            minuteOffset: 3, isFromMe: false, handleID: 1)
        XCTAssertTrue(try hasMatchingPrefix(source, store: store))
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: url, store: store), 1)
        XCTAssertEqual(store.stampedInt64(.sourceRowCount), 3)
        XCTAssertEqual(try store.indexedRowCount(), 2)
        try source.write { try $0.execute(sql: "UPDATE message SET date = NULL WHERE ROWID = 2") }
        XCTAssertFalse(try hasMatchingPrefix(source, store: store))
        _ = try IndexBuilder.catchUp(chatDBURL: url, store: store)
        XCTAssertEqual(try store.indexedRowCount(), 1)
    }

    func testQuietTickSeesPublishedAppendWithMatchingFileStamps() throws {
        let (directory, url) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try makeSourceChatDB(at: url)
        try enableWAL(source)
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        try appendSourceRow(source, rowID: 1, chatID: 1, body: "alpha",
                            minuteOffset: 1, isFromMe: false, handleID: 1)
        _ = try IndexBuilder.buildFullIndex(chatDBURL: url, store: store)
        XCTAssertTrue(store.unchangedSinceSync(files: IndexStore.SyncFiles(url), url: url))

        try appendSourceRow(source, rowID: 2, chatID: 1, body: "beta",
                            minuteOffset: 2, isFromMe: false, handleID: 1)
        // Pair the old ingest checkpoint with the final WAL stamps, exactly
        // as if the write became visible only after ingest took its snapshot.
        store.rememberSync(files: IndexStore.SyncFiles(url), url: url)
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: url, store: store), 1)
        XCTAssertEqual(try store.lastIndexedROWID(), 2)
        XCTAssertEqual(try store.indexedRowCount(), 2)
    }

    func testQuietTickExpiresForLateEditWithUnchangedTail() throws {
        let (directory, url) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try makeSourceChatDB(at: url)
        try enableWAL(source)
        let store = try IndexStore(url: directory.appending(path: "index.sqlite"))
        try appendSourceRow(source, rowID: 1, chatID: 1, body: "alpha",
                            minuteOffset: 1, isFromMe: false, handleID: 1)
        _ = try IndexBuilder.buildFullIndex(chatDBURL: url, store: store)
        try editMessageBody(source, rowID: 1, text: "beta", stamp: 710_000_000_000_000_000)
        let files = IndexStore.SyncFiles(url)
        store.rememberSync(files: files, url: url)
        XCTAssertTrue(store.unchangedSinceSync(files: files, url: url))
        store.rememberSync(files: files, url: url, sampledAt: .now - .seconds(300))
        _ = try IndexBuilder.catchUp(chatDBURL: url, store: store)
        XCTAssertEqual(try store.dbQueue.read { db in
            try String.fetchOne(db, sql: "SELECT body FROM messages_fts WHERE rowid = 1")
        }, "beta")
    }

    func testQuietCacheInvalidatesForWALChangesAndRelaunch() throws {
        let (directory, url) = try makeSourceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try makeSourceChatDB(at: url)
        try enableWAL(source)
        let index = directory.appending(path: "index.sqlite")
        try insertSourceChat(source, chatID: 1, displayName: "Group 1")
        try insertSourceChat(source, chatID: 2, displayName: "Group 2")
        for id in 1...6 {
            try appendSourceRow(
                source, rowID: Int64(id), chatID: id < 5 ? 1 : 2,
                body: "meadow", minuteOffset: id, isFromMe: false, handleID: 1
            )
        }
        do {
            let store = try IndexStore(url: index)
            XCTAssertEqual(try IndexBuilder.buildFullIndex(chatDBURL: url, store: store), 6)
            XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: url, store: store), 0)
            let search = FTSSearcher(store: store, chatDB: try ChatDatabase(url: url), contacts: emptyContacts)
            XCTAssertEqual(try search.search(phrase: "meadow").count, 6)
            try editMessageBody(source, rowID: 2, text: "orchard", stamp: 710_000_000_000_000_000)
            XCTAssertEqual(try search.search(phrase: "orchard").map { $0.message.id }, [2])
            _ = try IndexBuilder.catchUp(chatDBURL: url, store: store)
            try source.write { db in
                try db.execute(sql: """
                    UPDATE message SET text = NULL, attributedBody = NULL,
                        date_retracted = 711000000000000000 WHERE ROWID = 2
                    """)
            }
            XCTAssertTrue(try search.search(phrase: "orchard").isEmpty)
            _ = try IndexBuilder.catchUp(chatDBURL: url, store: store)
            XCTAssertEqual(try store.dbQueue.read { db in
                try String.fetchOne(db, sql: "SELECT body FROM messages_fts WHERE rowid = 2")
            }, "")
            try source.write { db in
                try db.execute(sql: """
                    DELETE FROM message WHERE ROWID IN (1, 2, 3, 4);
                    DELETE FROM chat_message_join WHERE chat_id = 1;
                    DELETE FROM chat WHERE ROWID = 1;
                    """)
            }
            _ = try IndexBuilder.catchUp(chatDBURL: url, store: store)
            XCTAssertEqual(try store.indexedRowCount(), 2)
            XCTAssertEqual(try store.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation_window WHERE chat_id = 1")
            }, 0)
        }
        let reopened = try IndexStore(url: index)
        let db = try ChatDatabase(url: url)
        XCTAssertEqual(try reopened.freshness(against: db), .ready)
        let search = FTSSearcher(store: reopened, chatDB: db, contacts: emptyContacts)
        XCTAssertEqual(try search.search(phrase: "meadow").map { $0.message.id }, [6, 5])
    }
}
