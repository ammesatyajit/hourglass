//
//  SearchPaginationTests.swift
//  HourglassTests
//
//  Strict keyset-pagination guards (Codex P2, 2026-12-07).
//
//  THE BUG: the "load more" cursor was the last loaded result's DATE,
//  applied as an INCLUSIVE bound. With more than a page's worth of matches
//  sharing one exact timestamp (bulk imports, restored backups, iMessage
//  bursts truncated to the same tick), page two re-selected the same rows
//  page one already returned — zero new results per fetch — while the UI
//  kept advertising another page. Infinite no-progress loop; rows past the
//  shared timestamp were unreachable.
//
//  THE FIX under test: a STRICT composite cursor `(raw date, message ROWID)`
//  carried into the SQL of BOTH engines (MessageSearch/INSTR and
//  FTSSearcher/FTS5) in BOTH sort directions, with a matching
//  `ORDER BY date, rowid` tie-break so the cursor resumes a total order.
//
//  Coverage:
//   - Engine level (small page size via `limit:`): page 1 + page 2 together
//     return ALL distinct matches with no duplicates; page 2 is nonempty and
//     reaches the match beyond the shared timestamp; a page after the last
//     real row is empty (termination); both directions; INSTR and FTS5
//     agree on the exact order (tie-break determinism).
//   - View-model level (real 500-row liveResultCap, 501 shared-timestamp
//     rows): `search()` + repeated `loadOlderResults()` terminates, loads
//     every row exactly once, and reaches the rows beyond the shared tick.
//
//  Fixture: throwaway chat.db written via GRDB (same pattern as
//  DashboardLoaderTests.makeGroupDatabase), reopened read-only through
//  `ChatDatabase(url:)`.
//

import Foundation
import GRDB
import XCTest
@testable import Hourglass

/// Build a throwaway chat.db at a temp path:
///  - one 1:1 chat (ROWID 1) with handle "+15550001111"
///  - every row in `rows` as a received message in that chat
///  - every ROWID in `alsoJoinToSecondChat` ADDITIONALLY joined to a second
///    chat (ROWID 2) — the real-world "re-homed group" shape where
///    chat_message_join carries two rows for one message, fanning the
///    engines' `JOIN chat_message_join` out to duplicate result rows.
/// Returns the DB file URL (open it read-only via `ChatDatabase(url:)`).
///
/// Top-level + synchronous ON PURPOSE: inside a `@MainActor` async test,
/// `DatabaseQueue.write` resolves to GRDB's async overload whose Sendable
/// closure can't capture the row array; a plain nonisolated function keeps
/// the synchronous overload for both test classes.
private func makePaginationFixtureDB(
    rows: [(rowid: Int64, rawDate: Int64, text: String)],
    alsoJoinToSecondChat: [Int64] = []
) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("hourglass-pagination-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("chat.db")

    let dq = try DatabaseQueue(path: url.path)
    try dq.write { db in
        try db.execute(sql: """
            CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT NOT NULL);
            CREATE TABLE chat (
                ROWID INTEGER PRIMARY KEY, guid TEXT, style INTEGER,
                display_name TEXT, properties BLOB
            );
            CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
            CREATE TABLE message (
                ROWID INTEGER PRIMARY KEY,
                guid TEXT,
                text TEXT,
                attributedBody BLOB,
                handle_id INTEGER,
                is_from_me INTEGER NOT NULL DEFAULT 0,
                date INTEGER,
                date_edited INTEGER NOT NULL DEFAULT 0,
                date_retracted INTEGER NOT NULL DEFAULT 0,
                associated_message_type INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);

            INSERT INTO handle (ROWID, id) VALUES (1, '+15550001111');
            INSERT INTO chat (ROWID, guid, style, display_name)
                VALUES (1, 'iMessage;-;+15550001111', 45, NULL);
            INSERT INTO chat_handle_join (chat_id, handle_id) VALUES (1, 1);
            """)
        let msgStmt = try db.makeStatement(sql: """
            INSERT INTO message (ROWID, guid, text, handle_id, is_from_me, date)
            VALUES (?, ?, ?, 1, 0, ?)
            """)
        let joinStmt = try db.makeStatement(
            sql: "INSERT INTO chat_message_join (chat_id, message_id) VALUES (1, ?)"
        )
        for row in rows {
            try msgStmt.execute(arguments: [row.rowid, "MSG-\(row.rowid)", row.text, row.rawDate])
            try joinStmt.execute(arguments: [row.rowid])
        }
        if !alsoJoinToSecondChat.isEmpty {
            try db.execute(sql: """
                INSERT INTO chat (ROWID, guid, style, display_name)
                    VALUES (2, 'iMessage;+;chat-rehomed', 43, 'Re-homed');
                INSERT INTO chat_handle_join (chat_id, handle_id) VALUES (2, 1);
                """)
            let dupStmt = try db.makeStatement(
                sql: "INSERT INTO chat_message_join (chat_id, message_id) VALUES (2, ?)"
            )
            for rowid in alsoJoinToSecondChat {
                try dupStmt.execute(arguments: [rowid])
            }
        }
    }
    try dq.close()
    return url
}

/// Synchronous writer for mid-test fixture mutation — top-level and
/// nonisolated for the same reason as `makePaginationFixtureDB`: inside a
/// `@MainActor` async test, `DatabaseQueue.write` resolves to GRDB's async
/// overload whose Sendable closure can't capture test state.
private func mutatePaginationFixtureDB(
    at url: URL,
    _ body: (Database) throws -> Void
) throws {
    let dq = try DatabaseQueue(path: url.path)
    try dq.write(body)
    try dq.close()
}

final class SearchPaginationTests: XCTestCase {

    // MARK: - Fixture

    /// Raw `message.date` values — modern NANOSECONDS since the Mac epoch
    /// (~2026). Spread one hour apart so date ordering is unambiguous.
    private static let sharedRaw: Int64 = 790_000_000_000_000_000
    private static let hourNS: Int64 = 3_600_000_000_000
    private static let olderRaw: Int64 = sharedRaw - hourNS
    private static let newerRaw: Int64 = sharedRaw + hourNS

    private func makeFixture(
        rows: [(rowid: Int64, rawDate: Int64, text: String)]
    ) throws -> (db: ChatDatabase, url: URL) {
        let url = try makePaginationFixtureDB(rows: rows)
        return (try ChatDatabase(url: url), url)
    }

    /// Engine fixture: 7 matches at ONE shared timestamp (rowids 101-103,
    /// 105-108), one NON-match in the middle of the shared run (104), one
    /// older match (50) and one newer match (900). 9 matches total; paged
    /// with `limit: 5` so the shared run straddles the page boundary.
    private func makeEngineFixture() throws -> (db: ChatDatabase, url: URL) {
        var rows: [(rowid: Int64, rawDate: Int64, text: String)] = [
            (50, Self.olderRaw, "cactus oldest"),
            (900, Self.newerRaw, "cactus newest"),
            (104, Self.sharedRaw, "nothing to see here"),
        ]
        for id in [101, 102, 103, 105, 106, 107, 108] as [Int64] {
            rows.append((id, Self.sharedRaw, "cactus shared \(id)"))
        }
        return try makeFixture(rows: rows)
    }

    private let engineLimit = 5
    /// All matching ROWIDs in the engine fixture.
    private let allEngineMatches: Set<Int64> = [50, 101, 102, 103, 105, 106, 107, 108, 900]
    /// Exact expected order, newest-first, ROWID-descending within the tie.
    private let expectedDescending: [Int64] = [900, 108, 107, 106, 105, 103, 102, 101, 50]

    private func ids(_ results: [MessageSearch.Result]) -> [Int64] {
        results.map { $0.message.id }
    }

    /// Shared assertion body for any engine-shaped search function.
    private func assertStrictPaging(
        order: MessageSearch.SortOrder,
        file: StaticString = #filePath,
        line: UInt = #line,
        search: ([MessageSearch.Result]?) throws -> [MessageSearch.Result]
    ) throws {
        let expected = (order == .descending)
            ? expectedDescending
            : Array(expectedDescending.reversed())
        let beyondSharedID: Int64 = (order == .descending) ? 50 : 900

        let page1 = try search(nil)
        XCTAssertEqual(ids(page1), Array(expected.prefix(engineLimit)),
                       "page 1 must follow the (date, ROWID) total order", file: file, line: line)

        let page2 = try search(page1)
        XCTAssertFalse(page2.isEmpty, "page 2 must make progress past the shared timestamp",
                       file: file, line: line)
        XCTAssertEqual(ids(page2), Array(expected.dropFirst(engineLimit)),
                       "page 2 must resume strictly after page 1's last row", file: file, line: line)
        XCTAssertTrue(ids(page2).contains(beyondSharedID),
                      "the match beyond the shared timestamp must be reachable", file: file, line: line)

        // (a) union covers everything, no duplicates anywhere.
        let all = ids(page1) + ids(page2)
        XCTAssertEqual(Set(all), allEngineMatches, file: file, line: line)
        XCTAssertEqual(all.count, Set(all).count, "pages must not overlap", file: file, line: line)

        // (c) termination: the page after the last real row is empty, and
        // the final nonempty page already signalled "short" (< limit).
        XCTAssertLessThan(page2.count, engineLimit, file: file, line: line)
        let page3 = try search(page2)
        XCTAssertTrue(page3.isEmpty, "no page may exist past the last real row", file: file, line: line)
    }

    // MARK: - INSTR engine (MessageSearch)

    private func instrSearch(
        _ engine: MessageSearch, order: MessageSearch.SortOrder
    ) -> ([MessageSearch.Result]?) throws -> [MessageSearch.Result] {
        { previousPage in
            var cursor: MessageSearch.PageCursor?
            if let previousPage {
                cursor = try XCTUnwrap(previousPage.last?.pageCursor,
                                       "engine rows must carry a page cursor")
            }
            return try engine.search(
                phrase: "cactus", limit: self.engineLimit, order: order, after: cursor
            )
        }
    }

    func testINSTRPagingStrictAcrossSharedTimestamp_descending() throws {
        let fixture = try makeEngineFixture()
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        let engine = MessageSearch(database: fixture.db, contacts: contacts)
        try assertStrictPaging(order: .descending, search: instrSearch(engine, order: .descending))
    }

    func testINSTRPagingStrictAcrossSharedTimestamp_ascending() throws {
        let fixture = try makeEngineFixture()
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        let engine = MessageSearch(database: fixture.db, contacts: contacts)
        try assertStrictPaging(order: .ascending, search: instrSearch(engine, order: .ascending))
    }

    // MARK: - FTS5 engine (FTSSearcher)

    private func makeFTSEngine(fixture: (db: ChatDatabase, url: URL)) throws -> FTSSearcher {
        let indexURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hourglass-pagination-idx-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("index.sqlite")
        try FileManager.default.createDirectory(
            at: indexURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let store = try IndexStore(url: indexURL)
        _ = try IndexBuilder.buildFullIndex(chatDBURL: fixture.url, store: store)
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        return FTSSearcher(store: store, chatDB: fixture.db, contacts: contacts)
    }

    private func ftsSearch(
        _ engine: FTSSearcher, order: MessageSearch.SortOrder
    ) -> ([MessageSearch.Result]?) throws -> [MessageSearch.Result] {
        { previousPage in
            var cursor: MessageSearch.PageCursor?
            if let previousPage {
                cursor = try XCTUnwrap(previousPage.last?.pageCursor,
                                       "engine rows must carry a page cursor")
            }
            return try engine.search(
                phrase: "cactus", limit: self.engineLimit, order: order, after: cursor
            )
        }
    }

    func testFTSPagingStrictAcrossSharedTimestamp_descending() throws {
        let fixture = try makeEngineFixture()
        let engine = try makeFTSEngine(fixture: fixture)
        try assertStrictPaging(order: .descending, search: ftsSearch(engine, order: .descending))
    }

    func testFTSPagingStrictAcrossSharedTimestamp_ascending() throws {
        let fixture = try makeEngineFixture()
        let engine = try makeFTSEngine(fixture: fixture)
        try assertStrictPaging(order: .ascending, search: ftsSearch(engine, order: .ascending))
    }

    /// Cross-engine determinism: a cursor minted by one engine must resume
    /// the identical total order in the other (the two engines share the
    /// clause builder AND the `(date, rowid)` key — this pins the contract).
    func testCursorIsPortableAcrossEngines() throws {
        let fixture = try makeEngineFixture()
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        let instr = MessageSearch(database: fixture.db, contacts: contacts)
        let fts = try makeFTSEngine(fixture: fixture)

        let instrPage1 = try instr.search(phrase: "cactus", limit: engineLimit, order: .descending)
        let cursor = try XCTUnwrap(instrPage1.last?.pageCursor)
        let ftsPage2 = try fts.search(
            phrase: "cactus", limit: engineLimit, order: .descending, after: cursor
        )
        XCTAssertEqual(ids(ftsPage2), Array(expectedDescending.dropFirst(engineLimit)))
    }
}

// MARK: - View-model level (real 500-row page size)

@MainActor
final class SearchViewModelPaginationTests: XCTestCase {

    private static let hourNS: Int64 = 3_600_000_000_000

    /// THE Codex P2 repro at the real page size: `liveResultCap + 1`
    /// matches share ONE exact timestamp, plus one older and one newer
    /// match. The pre-fix inclusive date cursor re-selected the same 500
    /// rows forever; the strict `(date, ROWID)` cursor must load all
    /// `cap + 3` rows and terminate.
    private func makeViewModel(
        sortDescending: Bool,
        alsoJoinToSecondChat: [Int64] = []
    ) async throws -> SearchViewModel {
        let shared: Int64 = 790_000_000_000_000_000
        let sharedCount = SearchViewModel.liveResultCap + 1 // 501
        var rows: [(rowid: Int64, rawDate: Int64, text: String)] = [
            (50, shared - Self.hourNS, "cactus oldest"),
            (900_000, shared + Self.hourNS, "cactus newest"),
        ]
        for id in 1000..<(1000 + Int64(sharedCount)) {
            rows.append((id, shared, "cactus shared \(id)"))
        }
        let url = try makePaginationFixtureDB(
            rows: rows, alsoJoinToSecondChat: alsoJoinToSecondChat
        )

        let vm = SearchViewModel()
        vm.attachDatabaseForTesting(try ChatDatabase(url: url))
        vm.sortDescending = sortDescending
        vm.query = "cactus"
        return vm
    }

    private func runToExhaustion(_ vm: SearchViewModel) async {
        await vm.search()
        // 503 rows / 500-row pages = 2 fetches; 8 is the runaway bound.
        // Pre-fix, `canLoadOlder` never went false — this bound is what
        // turns the infinite no-progress loop into a test failure instead
        // of a hung test runner.
        var safety = 0
        while vm.canLoadOlder, safety < 8 {
            await vm.loadOlderResults()
            safety += 1
        }
    }

    private func assertFullCoverage(_ vm: SearchViewModel, expectedIDs: [Int64]) {
        XCTAssertFalse(vm.canLoadOlder,
                       "pagination must terminate — no page advertised past the last real row")
        let got = vm.results.map(\.message.id)
        XCTAssertEqual(got.count, expectedIDs.count, "every match exactly once")
        XCTAssertEqual(Set(got).count, got.count, "no duplicates across pages")
        XCTAssertEqual(got, expectedIDs, "strict (date, ROWID) total order end to end")
    }

    func testLoadOlderResultsCrossesSharedTimestamp_descending() async throws {
        let vm = try await makeViewModel(sortDescending: true)
        await runToExhaustion(vm)
        let sharedDesc = (1000..<1501).map(Int64.init).reversed()
        assertFullCoverage(vm, expectedIDs: [900_000] + sharedDesc + [50])
    }

    func testLoadOlderResultsCrossesSharedTimestamp_ascending() async throws {
        let vm = try await makeViewModel(sortDescending: false)
        await runToExhaustion(vm)
        let sharedAsc = (1000..<1501).map(Int64.init)
        assertFullCoverage(vm, expectedIDs: [50] + sharedAsc + [900_000])
    }

    // MARK: - First-page deduplication (Codex review flag, 2026-12-08)
    //
    // Both engines `JOIN chat_message_join`, so a message linked to TWO
    // chats (a re-homed group) fans out to two raw result rows.
    // `loadOlderResults()` always deduplicated; `search()` published the
    // raw first page as-is, so the duplicate reached the panel's `ForEach`,
    // which keys on message ID.

    /// A double-joined message must appear exactly once on the first page.
    func testFirstPagePublishesDistinctMessages_acrossRehomedChats() async throws {
        let base: Int64 = 790_000_000_000_000_000
        var rows: [(rowid: Int64, rawDate: Int64, text: String)] = []
        for id in 1...5 as ClosedRange<Int64> {
            rows.append((id, base + id * Self.hourNS, "cactus \(id)"))
        }
        let url = try makePaginationFixtureDB(rows: rows, alsoJoinToSecondChat: [3])

        let vm = SearchViewModel()
        vm.attachDatabaseForTesting(try ChatDatabase(url: url))
        vm.sortDescending = true
        vm.query = "cactus"
        await vm.search()

        XCTAssertEqual(vm.results.map(\.message.id), [5, 4, 3, 2, 1],
                       "first page must publish each message exactly once, in order")
        XCTAssertFalse(vm.canLoadOlder)
    }

    /// The repro at the REAL page size: shared-timestamp rowids descend
    /// 1500...1000, so double-joining 1003 puts both copies at raw rows
    /// 499-500 — INSIDE the first raw page. Pre-fix the published first
    /// page carried the duplicate (504 rows total); post-fix every message
    /// appears exactly once and the cursor still resumes from the raw tail.
    func testFirstPageDedupe_duplicateWithinFirstPage() async throws {
        let vm = try await makeViewModel(sortDescending: true, alsoJoinToSecondChat: [1003])
        await runToExhaustion(vm)
        let sharedDesc = (1000..<1501).map(Int64.init).reversed()
        assertFullCoverage(vm, expectedIDs: [900_000] + sharedDesc + [50])
    }

    /// The nasty interplay: the duplicate PAIR straddles the raw 500-row
    /// page boundary. Raw row 500 is rowid 1002 — double-joining 1002 puts
    /// copy #1 at raw row 500 (end of page 1) and copy #2 at raw row 501.
    /// The STRICT cursor `(date, ROWID)` excludes copy #2 from page 2
    /// (identical key), so the message appears exactly once overall and
    /// nothing else is skipped.
    func testFirstPageDedupe_duplicateStraddlingPageBoundary() async throws {
        let vm = try await makeViewModel(sortDescending: true, alsoJoinToSecondChat: [1002])
        await runToExhaustion(vm)
        let sharedDesc = (1000..<1501).map(Int64.init).reversed()
        assertFullCoverage(vm, expectedIDs: [900_000] + sharedDesc + [50])
    }
}

// MARK: - Traversed-interval continuity (Codex round 6, 2026-12-10)
//
// THE GAP: the per-row `(ROWID, guid)` displayed-set check proves every
// displayed row still EXISTS — it cannot see changes to QUERY MEMBERSHIP
// inside the already-traversed interval. Codex's repros: a backup restore
// adds matches BEHIND an ascending cursor (both engines stopped at
// 505/510); an Apple edit-window edit removes one match and adds another
// while every (ROWID, guid) survives (510/509 with hits from two
// histories); a re-homed row keeps its stale chat label on screen.
//
// THE FIX under test: an interval checksum over the displayed date span —
// COUNT + SUM(ROWID) (adds/removes), MAX(date_edited)/MAX(date_retracted)
// (Messages-shaped edits), SUM(ROWID * chat_id) (re-homes) — recorded with
// page one and re-verified before every append; any change restarts the
// query from page one instead of extending a list from a dead history.
@MainActor
final class TraversedIntervalContinuityTests: XCTestCase {

    func testSearchClearsDisplacedResultsWhileReplacementIsUnavailable() async throws {
        let url = try makeFixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let vm = SearchViewModel()
        vm.attachDatabaseForTesting(try ChatDatabase(url: url))
        vm.query = "cactus"
        await vm.search()
        XCTAssertTrue(vm.canLoadOlder)
        try FileManager.default.removeItem(at: url)
        await vm.search()
        XCTAssertTrue(vm.results.isEmpty)
        XCTAssertFalse(vm.canLoadOlder)
        XCTAssertFalse(vm.isSearching)
    }

    private static let hourNS: Int64 = 3_600_000_000_000
    private static let baseRaw: Int64 = 790_000_000_000_000_000

    /// cap + 10 matches at DISTINCT ascending hourly timestamps.
    private func makeFixtureURL(extraMatches: Int = 10) throws -> URL {
        var rows: [(rowid: Int64, rawDate: Int64, text: String)] = []
        let total = SearchViewModel.liveResultCap + extraMatches
        for i in 0..<total {
            rows.append((Int64(100 + i),
                         Self.baseRaw + Int64(i) * Self.hourNS,
                         "cactus row \(i)"))
        }
        return try makePaginationFixtureDB(rows: rows)
    }

    private func makeViewModel(url: URL, sortDescending: Bool) throws -> SearchViewModel {
        let vm = SearchViewModel()
        vm.attachDatabaseForTesting(try ChatDatabase(url: url))
        vm.sortDescending = sortDescending
        vm.query = "cactus"
        return vm
    }

    private func drain(_ vm: SearchViewModel) async {
        var safety = 0
        while vm.canLoadOlder, safety < 8 {
            await vm.loadOlderResults()
            safety += 1
        }
    }

    /// Restore-behind-the-cursor: rows matching the query appear at dates
    /// INSIDE the traversed interval after page one. The strict keyset
    /// cursor can never revisit them; without the interval check both
    /// engines terminate short (Codex's 505/510). The checksum must force
    /// a restart that picks them up.
    func testRestoreBehindAnAscendingCursorRestartsInsteadOfUndercounting() async throws {
        let url = try makeFixtureURL()
        let vm = try makeViewModel(url: url, sortDescending: false)
        await vm.search()
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)
        XCTAssertTrue(vm.canLoadOlder)

        // "Restore": five matches reappear at early dates, behind the
        // ascending cursor, with fresh ROWIDs (AUTOINCREMENT semantics).
        let base = Self.baseRaw
        let hour = Self.hourNS
        try mutatePaginationFixtureDB(at: url) { db in
            for i in 0..<5 as Range<Int64> {
                try db.execute(sql: """
                    INSERT INTO message (ROWID, guid, text, handle_id, is_from_me, date)
                    VALUES (?, ?, ?, 1, 0, ?)
                    """, arguments: [
                        2000 + i, "RESTORED-\(i)", "cactus restored \(i)",
                        base + (i * 2 + 1) * (hour / 16),
                    ])
                try db.execute(
                    sql: "INSERT INTO chat_message_join (chat_id, message_id) VALUES (1, ?)",
                    arguments: [2000 + i]
                )
            }
        }

        await drain(vm)
        let got = vm.results.map(\.message.id)
        XCTAssertEqual(got.count, SearchViewModel.liveResultCap + 15,
                       "all 510 originals plus the 5 restored matches — not 505/510")
        XCTAssertTrue((2000..<2005).allSatisfy { got.contains(Int64($0)) },
                      "the restored rows behind the cursor are reachable after the restart")
        XCTAssertEqual(Set(got).count, got.count, "no duplicates across the restart")
    }

    /// Messages-shaped edit: the body changes so the row LEAVES the query,
    /// `date_edited` is stamped (as Messages.app does), every (ROWID, guid)
    /// survives. The next append must restart, not extend a list that
    /// mixes pre- and post-edit history.
    func testEditWindowEditTriggersARestartNotASplice() async throws {
        let url = try makeFixtureURL()
        let vm = try makeViewModel(url: url, sortDescending: true)
        await vm.search()
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)
        let editedID = vm.results[10].message.id

        let editStamp = Self.baseRaw
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                UPDATE message SET text = 'succulent (edited away)', date_edited = ?
                WHERE ROWID = ?
                """, arguments: [editStamp, editedID])
        }

        await drain(vm)
        let got = vm.results.map(\.message.id)
        XCTAssertFalse(got.contains(editedID),
                       "a row edited out of the query must leave the list on restart")
        XCTAssertEqual(got.count, SearchViewModel.liveResultCap + 9,
                       "509 true matches — never 510 hits from two histories")
    }

    /// Re-home: a displayed row moves to another chat. Row existence and
    /// GUID are untouched — only the chat-weighted checksum term sees it.
    /// The restart must also refresh the displayed chat label.
    func testRehomedDisplayedRowRestartsAndRefreshesItsChat() async throws {
        let url = try makeFixtureURL()
        let vm = try makeViewModel(url: url, sortDescending: true)
        await vm.search()
        let movedID = vm.results[3].message.id
        XCTAssertEqual(
            vm.results.first { $0.message.id == movedID }?.message.chatRowID, 1
        )

        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                INSERT INTO chat (ROWID, guid, style, display_name)
                VALUES (2, 'iMessage;+;rehome-target', 43, 'Moved Here');
                """)
            try db.execute(
                sql: "INSERT INTO chat_handle_join (chat_id, handle_id) VALUES (2, 1)"
            )
            try db.execute(
                sql: "UPDATE chat_message_join SET chat_id = 2 WHERE message_id = ?",
                arguments: [movedID]
            )
        }

        await drain(vm)
        XCTAssertEqual(
            vm.results.first { $0.message.id == movedID }?.message.chatRowID, 2,
            "after the restart the row is served under its REAL chat, not a stale label"
        )
        XCTAssertEqual(vm.results.map(\.message.id).count,
                       Set(vm.results.map(\.message.id)).count)
    }

    /// Ordinary appends over an untouched source must pay the checksum and
    /// still page to exhaustion — the detector must not false-positive.
    func testQuietSourcePagesToExhaustionThroughTheChecksum() async throws {
        let url = try makeFixtureURL()
        let vm = try makeViewModel(url: url, sortDescending: false)
        await vm.search()
        await drain(vm)
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap + 10)
        XCTAssertFalse(vm.canLoadOlder)
    }

    /// Codex round-7: a delayed iCloud edit can carry a `date_edited` that
    /// sorts BELOW another row's existing stamp — a MAX-based term misses
    /// exactly that. The COUNT + second-sum terms must still see it.
    func testDelayedEditStampBelowTheIntervalMaxStillRestarts() async throws {
        let url = try makeFixtureURL()
        // One row already carries a HIGH edit stamp before the search.
        let high = Self.baseRaw + 600 * Self.hourNS
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(
                sql: "UPDATE message SET date_edited = ? WHERE ROWID = 605",
                arguments: [high]
            )
        }
        let vm = try makeViewModel(url: url, sortDescending: true)
        await vm.search()
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)
        let editedID = vm.results[10].message.id
        XCTAssertNotEqual(editedID, 605)

        // The delayed edit: stamped LOWER than the interval's current max.
        let delayedStamp = high - 24 * Self.hourNS
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                UPDATE message SET text = 'succulent (edited away)', date_edited = ?
                WHERE ROWID = ?
                """, arguments: [delayedStamp, editedID])
        }

        await drain(vm)
        let got = vm.results.map(\.message.id)
        XCTAssertFalse(got.contains(editedID),
                       "a below-max edit stamp must still trigger the restart")
        XCTAssertEqual(got.count, SearchViewModel.liveResultCap + 9)
    }

    /// Codex round 11 finding 1: the old ROWID × stamp term was bilinear,
    /// and ROWID arithmetic has Prouhet–Tarry–Escott collision families at
    /// every polynomial degree. The degree-2 family {600,603,605,606} vs
    /// {601,602,604,607} has equal count, equal linear sum (2414 = 2414)
    /// and equal square sum (1456870 = 1456870) — so a restore that moves
    /// four identical stamps from the first set to the second cancels
    /// count, linear and quadratic terms simultaneously while the list
    /// keeps serving the pre-edit bodies. The hash term
    /// (hg_digest(guid#rowid:stamp)) is not a polynomial in anything; it
    /// must catch the redistribution and refresh the bodies.
    func testStampRedistributionAcrossAPTECollisionFamilyRestarts() async throws {
        let url = try makeFixtureURL()
        // Pre-search: four rows carry the SAME stamp (bodies unchanged —
        // Messages stamps rows whose text can still match).
        let stamp = Self.baseRaw
        try mutatePaginationFixtureDB(at: url) { db in
            for id in [600, 603, 605, 606] {
                try db.execute(
                    sql: "UPDATE message SET date_edited = ? WHERE ROWID = ?",
                    arguments: [stamp, id]
                )
            }
        }
        let vm = try makeViewModel(url: url, sortDescending: true)
        await vm.search()
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)

        // Between pages: the collision family. Stamps vanish from the
        // first set (a pre-search backup restored over the file) and four
        // delayed edits land on the second set with the SAME stamp value,
        // rewriting bodies that STILL match the query — every aggregate
        // the old checksum computed is unchanged.
        try mutatePaginationFixtureDB(at: url) { db in
            for id in [600, 603, 605, 606] {
                try db.execute(
                    sql: "UPDATE message SET date_edited = 0 WHERE ROWID = ?",
                    arguments: [id]
                )
            }
            for id in [601, 602, 604, 607] {
                try db.execute(sql: """
                    UPDATE message SET text = 'cactus row (edited live)', date_edited = ?
                    WHERE ROWID = ?
                    """, arguments: [stamp, id])
            }
        }

        await drain(vm)
        let got = vm.results
        XCTAssertEqual(
            got.first { $0.message.id == 601 }?.message.body,
            "cactus row (edited live)",
            "the redistribution must restart the list and serve the live bodies"
        )
        XCTAssertEqual(
            got.first { $0.message.id == 600 }?.message.body, "cactus row 500",
            "the restored row serves its restored body"
        )
        XCTAssertEqual(got.map(\.message.id).count, Set(got.map(\.message.id)).count)
    }

    /// Codex round 11 finding 16: an edit can make a row ABOVE page one's
    /// top (never traversed, never to be revisited by a descending
    /// cursor) newly MATCH the query. The traversed-interval checksum
    /// cannot see it (wrong region) and no append probe can either (no
    /// new ROWID). The above-interval stamp probe must catch it and
    /// restart so the row becomes reachable.
    func testAnEditAbovePageOnesTopThatNewlyMatchesRestarts() async throws {
        let url = try makeFixtureURL()
        // Pre-search: a NON-matching row far above every match.
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                INSERT INTO message (ROWID, guid, text, handle_id, is_from_me, date)
                VALUES (3000, 'MSG-3000', 'succulent quiet', 1, 0, ?)
                """, arguments: [Self.baseRaw + 2000 * Self.hourNS])
            try db.execute(
                sql: "INSERT INTO chat_message_join (chat_id, message_id) VALUES (1, 3000)"
            )
        }
        let vm = try makeViewModel(url: url, sortDescending: true)
        await vm.search()
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)
        XCTAssertFalse(vm.results.contains { $0.message.id == 3000 })

        // Between pages: the edit rewrites it INTO the query. Same ROWID,
        // same guid, same date — only the body and the stamp move.
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                UPDATE message SET text = 'cactus surprise', date_edited = ?
                WHERE ROWID = 3000
                """, arguments: [Self.baseRaw])
        }

        await drain(vm)
        let got = vm.results.map(\.message.id)
        XCTAssertTrue(
            got.contains(3000),
            "the newly matching row above the traversed region must become reachable"
        )
        XCTAssertEqual(got.count, SearchViewModel.liveResultCap + 11,
                       "all 510 originals plus the newly matching row")
        XCTAssertEqual(Set(got).count, got.count)
    }

    /// Codex round-7: a group renamed between pages left 500 rows under
    /// the old label and 9 under the new one. The label term of the
    /// checksum must catch the rename and restart, so every displayed row
    /// carries the chat's REAL current name.
    func testGroupRenameBetweenPagesRefreshesEveryLabel() async throws {
        let url = try makeFixtureURL()
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(
                sql: "UPDATE chat SET style = 43, display_name = 'Old Crew' WHERE ROWID = 1"
            )
        }
        let vm = try makeViewModel(url: url, sortDescending: true)
        await vm.search()
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)
        XCTAssertTrue(vm.results.allSatisfy { $0.partnerName == "Old Crew" })

        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(
                sql: "UPDATE chat SET display_name = 'New Crew 2024' WHERE ROWID = 1"
            )
        }

        await drain(vm)
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap + 10)
        XCTAssertTrue(
            vm.results.allSatisfy { $0.partnerName == "New Crew 2024" },
            "no displayed row may keep the stale label after the restart"
        )
    }

    /// Codex round-7: sustained writes INSIDE the displayed span caused an
    /// unbounded restart-per-append loop. The streak budget must stop
    /// extending after repeated restarts — honestly, with the list intact —
    /// and a USER search must re-arm everything.
    func testSustainedInSpanChurnDisarmsInsteadOfLoopingForever() async throws {
        let url = try makeFixtureURL()
        let vm = try makeViewModel(url: url, sortDescending: true)
        await vm.search()
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)
        let inSpanDate = Self.baseRaw + 300 * Self.hourNS + 1

        for i in 0..<6 as Range<Int64> {
            // A non-matching row lands INSIDE the displayed span before
            // every attempt — each append sees a changed interval.
            try mutatePaginationFixtureDB(at: url) { db in
                try db.execute(sql: """
                    INSERT INTO message (ROWID, guid, text, handle_id, is_from_me, date)
                    VALUES (?, ?, 'unrelated churn', 1, 0, ?)
                    """, arguments: [3000 + i, "CHURN-\(i)", inSpanDate + i])
                try db.execute(
                    sql: "INSERT INTO chat_message_join (chat_id, message_id) VALUES (1, ?)",
                    arguments: [3000 + i]
                )
            }
            await vm.loadOlderResults()
        }

        XCTAssertFalse(vm.canLoadOlder,
                       "after the restart budget, stop advertising more")
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap,
                       "the displayed page-one list survives intact")

        // A user-initiated search resets the budget and, with the churn
        // stopped, pagination reaches everything.
        await vm.search()
        await drain(vm)
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap + 10)
        XCTAssertFalse(vm.canLoadOlder)
    }

    /// Codex round-7: ordinary growth — new messages timestamped just past
    /// the displayed endpoint — stalled pagination inside the old 2-second
    /// pad. Fresh arrivals must neither restart nor stop the drain.
    func testOrdinaryGrowthBeyondTheSpanDoesNotRestart() async throws {
        let url = try makeFixtureURL()
        let vm = try makeViewModel(url: url, sortDescending: true)
        await vm.search()
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)
        // Just past the newest displayed row — inside the OLD 2 s pad,
        // outside the new one.
        let newestRaw = Self.baseRaw
            + Int64(SearchViewModel.liveResultCap + 9) * Self.hourNS
        var next: Int64 = 0
        while vm.canLoadOlder, next < 8 {
            try mutatePaginationFixtureDB(at: url) { db in
                try db.execute(sql: """
                    INSERT INTO message (ROWID, guid, text, handle_id, is_from_me, date)
                    VALUES (?, ?, ?, 1, 0, ?)
                    """, arguments: [
                        4000 + next, "ARRIVAL-\(next)", "cactus arrival \(next)",
                        newestRaw + 100_000_000 + next,
                    ])
                try db.execute(
                    sql: "INSERT INTO chat_message_join (chat_id, message_id) VALUES (1, ?)",
                    arguments: [4000 + next]
                )
            }
            await vm.loadOlderResults()
            next += 1
        }

        let got = vm.results.map(\.message.id)
        XCTAssertEqual(got.count, SearchViewModel.liveResultCap + 10,
                       "the drain reaches every original match despite arrivals")
        XCTAssertFalse(got.contains { $0 >= 4000 },
                       "no restart happened — a restarted page one would lead with the arrivals")
        XCTAssertFalse(vm.canLoadOlder)
    }

    /// Codex round-8: a RE-edit inside the same second moved no checksum
    /// term (the stamp sum was second-scaled; the edit count was already
    /// 1). The modular stamp sum moves on ANY stamp change.
    func testSameSecondReEditStillRestarts() async throws {
        let url = try makeFixtureURL()
        let vm = try makeViewModel(url: url, sortDescending: true)
        let firstStamp = Self.baseRaw + 123
        let editedID: Int64 = 100 + 10   // a row page one will display
        // The FIRST edit exists before the search: body still matches.
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                UPDATE message SET text = 'cactus row 10 (v2)', date_edited = ?
                WHERE ROWID = ?
                """, arguments: [firstStamp, editedID])
        }
        await vm.search()
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)

        // The RE-edit, one nanosecond later — same second, same edit
        // count. The body now LEAVES the query.
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                UPDATE message SET text = 'succulent now', date_edited = ?
                WHERE ROWID = ?
                """, arguments: [firstStamp + 1, editedID])
        }

        await drain(vm)
        let got = vm.results.map(\.message.id)
        XCTAssertFalse(got.contains(editedID),
                       "the re-edited row left the query; keeping it on screen is stale history")
        XCTAssertEqual(got.count, SearchViewModel.liveResultCap + 9)
    }

    /// Codex round-8: a displayed LEGACY row (raw `date` in SECONDS) sat
    /// outside the nanosecond-only checksum predicate — its edit was
    /// invisible and the stale body stayed on screen. The seconds branch
    /// of the interval WHERE must cover it.
    func testLegacySecondsRowEditInsideTheSpanRestarts() async throws {
        var rows: [(rowid: Int64, rawDate: Int64, text: String)] = []
        // One legacy row, seconds epoch (~2016), oldest of all.
        rows.append((90, 500_000_000, "cactus legacy"))
        let total = SearchViewModel.liveResultCap + 10
        for i in 0..<total {
            rows.append((Int64(100 + i),
                         Self.baseRaw + Int64(i) * Self.hourNS,
                         "cactus row \(i)"))
        }
        let url = try makePaginationFixtureDB(rows: rows)
        let vm = try makeViewModel(url: url, sortDescending: false)
        await vm.search()
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)
        XCTAssertEqual(vm.results.first?.message.id, 90,
                       "ascending page one leads with the legacy row")

        // The edit: body leaves the query, stamp set — on a row whose RAW
        // date no nanosecond range contains.
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                UPDATE message SET text = 'legacy (edited away)', date_edited = ?
                WHERE ROWID = 90
                """, arguments: [Self.baseRaw])
        }

        await drain(vm)
        let got = vm.results.map(\.message.id)
        XCTAssertFalse(got.contains(90),
                       "the legacy row's edit must restart the list, not leave its stale body on screen")
        XCTAssertEqual(got.count, total)
    }

    /// Codex round-8: 'Old Name' → 'Old Game' — same length, same first
    /// character — slid through the additive label hash. Labels are now
    /// point-checked exactly, so ANY rename of a displayed chat restarts.
    func testSameLengthSameFirstCharRenameStillRefreshes() async throws {
        let url = try makeFixtureURL()
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(
                sql: "UPDATE chat SET style = 43, display_name = 'Old Name' WHERE ROWID = 1"
            )
        }
        let vm = try makeViewModel(url: url, sortDescending: true)
        await vm.search()
        XCTAssertTrue(vm.results.allSatisfy { $0.partnerName == "Old Name" })

        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(
                sql: "UPDATE chat SET display_name = 'Old Game' WHERE ROWID = 1"
            )
        }

        await drain(vm)
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap + 10)
        XCTAssertTrue(
            vm.results.allSatisfy { $0.partnerName == "Old Game" },
            "an adversarially hash-shaped rename must still refresh every label"
        )
    }

    /// Codex round-8: the budget-exhaustion path froze the known-stale
    /// list on screen (an edited-away hit stayed visible indefinitely).
    /// The FINAL restart must still land — current truth on screen — and
    /// only then does pagination stop advertising.
    func testBudgetExhaustionShowsCurrentTruthBeforeDisarming() async throws {
        let url = try makeFixtureURL()
        let vm = try makeViewModel(url: url, sortDescending: true)
        await vm.search()
        let victimID = vm.results[5].message.id

        // Churn AND a real edit: every loadOlder sees a changed interval;
        // by the budget's end the victim row has left the query entirely.
        let inSpanDate = Self.baseRaw + 300 * Self.hourNS + 1
        for i in 0..<6 as Range<Int64> {
            try mutatePaginationFixtureDB(at: url) { db in
                try db.execute(sql: """
                    INSERT INTO message (ROWID, guid, text, handle_id, is_from_me, date)
                    VALUES (?, ?, 'unrelated churn', 1, 0, ?)
                    """, arguments: [3000 + i, "CHURN-\(i)", inSpanDate + i])
                try db.execute(
                    sql: "INSERT INTO chat_message_join (chat_id, message_id) VALUES (1, ?)",
                    arguments: [3000 + i]
                )
                if i == 2 {
                    try db.execute(sql: """
                        UPDATE message SET text = 'succulent (edited away)', date_edited = ?
                        WHERE ROWID = ?
                        """, arguments: [Self.baseRaw + i, victimID])
                }
            }
            await vm.loadOlderResults()
        }

        XCTAssertFalse(vm.canLoadOlder,
                       "after the restart budget, stop advertising more")
        XCTAssertFalse(
            vm.results.map(\.message.id).contains(victimID),
            "the final restart shows current truth — the edited-away hit must not freeze on screen"
        )
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)
    }

    /// Codex round-8: the source-truth flag was ONE-SHOT — page two of a
    /// restarted list re-picked the stale `.ready` mirror and appended the
    /// edited-away row right back. The flag is now sticky for the whole
    /// list, and the mirror's per-row stamp parity drops lagging rows
    /// independently. After the mirror heals (catch-up re-ingest), a USER
    /// search serves from it again.
    func testEditRestartStaysOnSourceForEveryPageUntilTheUserSearches() async throws {
        let url = try makeFixtureURL()
        let db = try ChatDatabase(url: url)
        let storeURL = url.deletingLastPathComponent()
            .appendingPathComponent("index.sqlite")
        let store = try IndexStore(url: storeURL)
        _ = try IndexBuilder.buildFullIndex(chatDBURL: url, store: store)

        let vm = SearchViewModel()
        vm.attachDatabaseForTesting(db, store: store)
        vm.sortDescending = true
        vm.query = "cactus"
        await vm.search()
        XCTAssertTrue(vm.usingIndex, "page one serves from the healthy mirror")
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)
        let editedID = vm.results[10].message.id

        // The edit keeps the row IN the query but changes its words. The
        // mirror still holds the old body and still reads `.ready` (no
        // ROWID moved).
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                UPDATE message SET text = 'cactus but reworded', date_edited = ?
                WHERE ROWID = ?
                """, arguments: [Self.baseRaw, editedID])
        }

        await drain(vm)
        XCTAssertFalse(vm.usingIndex,
                       "every page after the detected change stays on source truth")
        let bodies = Dictionary(
            uniqueKeysWithValues: vm.results.map { ($0.message.id, $0.message.body) }
        )
        XCTAssertEqual(bodies[editedID], "cactus but reworded",
                       "the restarted list serves the live body, not the mirror's")
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap + 10)

        // The mirror heals (stamp-keyed re-ingest), and a USER search is
        // allowed back onto it — serving the edited body.
        XCTAssertEqual(try IndexBuilder.catchUp(chatDBURL: url, store: store), 0)
        await vm.search()
        XCTAssertTrue(vm.usingIndex, "a user search re-evaluates the healed mirror")
        XCTAssertEqual(
            vm.results.first { $0.message.id == editedID }?.message.body,
            "cactus but reworded"
        )
    }

    /// Codex round 9: two opposing re-homes whose ROWID sums cancel
    /// (400+403 one way, 401+402 the other) leave the linear chat-weighted
    /// checksum term unchanged, and all four displayed rows kept their
    /// FORMER chats to exhaustion. The in-snapshot membership check (plus
    /// the quadratic homeProd term) must force a restart that serves every
    /// row under its real chat.
    func testSumCancellingMembershipSwapStillRestarts() async throws {
        let url = try makeFixtureURL()
        // Before the search: a second chat exists and rows 401/402 live in
        // it, so the swap below moves rows in BOTH directions.
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                INSERT INTO chat (ROWID, guid, style, display_name)
                VALUES (2, 'iMessage;+;swap-target', 43, 'Other Side');
                """)
            try db.execute(
                sql: "INSERT INTO chat_handle_join (chat_id, handle_id) VALUES (2, 1)"
            )
            try db.execute(
                sql: "UPDATE chat_message_join SET chat_id = 2 WHERE message_id IN (401, 402)"
            )
        }
        let vm = try makeViewModel(url: url, sortDescending: true)
        await vm.search()
        let chatOf = { (id: Int64) in
            vm.results.first { $0.message.id == id }?.message.chatRowID
        }
        XCTAssertEqual(chatOf(400), 1)
        XCTAssertEqual(chatOf(401), 2)
        XCTAssertEqual(chatOf(402), 2)
        XCTAssertEqual(chatOf(403), 1)

        // The sum-cancelling swap: 400+403 == 401+402, so the linear
        // homeSum term does not move.
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(
                sql: "UPDATE chat_message_join SET chat_id = 2 WHERE message_id IN (400, 403)"
            )
            try db.execute(
                sql: "UPDATE chat_message_join SET chat_id = 1 WHERE message_id IN (401, 402)"
            )
        }

        await drain(vm)
        XCTAssertEqual(chatOf(400), 2, "served under its REAL chat after the restart")
        XCTAssertEqual(chatOf(401), 1)
        XCTAssertEqual(chatOf(402), 1)
        XCTAssertEqual(chatOf(403), 2)
        let got = vm.results.map(\.message.id)
        XCTAssertEqual(Set(got).count, got.count)
    }

    /// Codex round 9 (limits): the restart taken when a DISPLAYED row
    /// vanishes went through the plain search path, which reset the sticky
    /// source-engine flag — so the very next page could re-pick a `.ready`
    /// mirror that still carries the deleted row. Restarts the view model
    /// takes on its own must preserve the stickiness; only a USER search
    /// re-evaluates the mirror.
    func testDisplacedListRestartKeepsTheSourceEngineSticky() async throws {
        let url = try makeFixtureURL()
        let db = try ChatDatabase(url: url)
        let storeURL = url.deletingLastPathComponent()
            .appendingPathComponent("index.sqlite")
        let store = try IndexStore(url: storeURL)
        _ = try IndexBuilder.buildFullIndex(chatDBURL: url, store: store)

        let vm = SearchViewModel()
        vm.attachDatabaseForTesting(db, store: store)
        vm.sortDescending = true
        vm.query = "cactus"
        await vm.search()
        XCTAssertTrue(vm.usingIndex)
        let editedID = vm.results[10].message.id

        // First change: an in-place edit (still matches) — the detected
        // restart pins the list to the source engine.
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                UPDATE message SET text = 'cactus but reworded', date_edited = ?
                WHERE ROWID = ?
                """, arguments: [Self.baseRaw, editedID])
        }
        await vm.loadOlderResults()
        XCTAssertFalse(vm.usingIndex, "pinned to source after the first restart")

        // Second change: a DISPLAYED row disappears outright. The mirror
        // still holds it (deletion looks like retention pruning, which
        // must not invalidate), so flipping back to the mirror would serve
        // a message that no longer exists.
        let deletedID = vm.results[20].message.id
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(
                sql: "DELETE FROM message WHERE ROWID = ?", arguments: [deletedID]
            )
            try db.execute(
                sql: "DELETE FROM chat_message_join WHERE message_id = ?",
                arguments: [deletedID]
            )
        }
        await drain(vm)
        XCTAssertFalse(
            vm.usingIndex,
            "the displaced-list restart is the view model's own — stickiness survives it"
        )
        XCTAssertFalse(
            vm.results.map(\.message.id).contains(deletedID),
            "a deleted row may not be resurrected by a mirror re-pick mid-list"
        )
    }

    /// Codex round 10 F1 (continuation variant): a restore that swaps two
    /// rows' edit stamps keeps the stamp MULTISET — count and both plain
    /// mod-sums — identical, while one row's restored body left the query.
    /// The ROWID-bound stamp terms must still see it.
    func testSwappedEditStampsBetweenRowsStillRestart() async throws {
        let url = try makeFixtureURL()
        let stampA = Self.baseRaw + 600 * Self.hourNS
        let stampB = Self.baseRaw + 700 * Self.hourNS
        // Both stamps exist BEFORE the search, on rows 300 and 301 — the
        // baseline records them.
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(
                sql: "UPDATE message SET date_edited = ? WHERE ROWID = 300",
                arguments: [stampA]
            )
            try db.execute(
                sql: "UPDATE message SET date_edited = ? WHERE ROWID = 301",
                arguments: [stampB]
            )
        }
        let vm = try makeViewModel(url: url, sortDescending: true)
        await vm.search()
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)

        // The "reverse-order restore": the SAME two stamps, swapped across
        // the two rows, and row 300's body no longer matches the query.
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(
                sql: "UPDATE message SET date_edited = ?, text = 'gone' WHERE ROWID = 300",
                arguments: [stampB]
            )
            try db.execute(
                sql: "UPDATE message SET date_edited = ? WHERE ROWID = 301",
                arguments: [stampA]
            )
        }
        await drain(vm)
        let got = vm.results.map(\.message.id)
        XCTAssertFalse(
            got.contains(300),
            "a stamp multiset preserved across different rows is still a change"
        )
        XCTAssertEqual(got.count, SearchViewModel.liveResultCap + 9)
    }

    /// Codex round 10 F8: the triples {5470, 5474, 5475} and {5471, 5472,
    /// 5476} share BOTH the linear and the quadratic ROWID sums. Swapping
    /// them between two chats — with only the incoming triple matching a
    /// chat-scoped query, so none of the six is on screen — cancelled both
    /// membership checksum terms and the three incoming matches stayed
    /// unreachable. The multiplicative-hash term must break the tie.
    func testPowerSumCancellingReHomesStillRestartAScopedSearch() async throws {
        let url = try makeFixtureURL()
        let fillerBase = Self.baseRaw + 200 * Self.hourNS
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                UPDATE chat SET display_name = 'MainGroup', style = 43 WHERE ROWID = 1
                """)
            try db.execute(sql: """
                INSERT INTO chat (ROWID, guid, style, display_name)
                VALUES (2, 'iMessage;+;side-group', 43, 'SideGroup');
                """)
            try db.execute(
                sql: "INSERT INTO chat_handle_join (chat_id, handle_id) VALUES (2, 1)"
            )
            // Outgoing triple: in scope, NON-matching text.
            for (i, rowid) in [5470, 5474, 5475].enumerated() {
                try db.execute(sql: """
                    INSERT INTO message (ROWID, guid, text, handle_id, is_from_me, date)
                    VALUES (?, ?, 'pebble filler', 1, 0, ?)
                    """, arguments: [rowid, "\(rowid)-OUTGOING-FILLER", fillerBase + Int64(i) * 60])
                try db.execute(
                    sql: "INSERT INTO chat_message_join (chat_id, message_id) VALUES (1, ?)",
                    arguments: [rowid]
                )
            }
            // Incoming triple: matching text, OUT of scope.
            for (i, rowid) in [5471, 5472, 5476].enumerated() {
                try db.execute(sql: """
                    INSERT INTO message (ROWID, guid, text, handle_id, is_from_me, date)
                    VALUES (?, ?, ?, 1, 0, ?)
                    """, arguments: [
                        rowid, "\(rowid)-INCOMING-MATCH", "cactus hidden \(i)",
                        fillerBase + Int64(i) * 60 + 30,
                    ])
                try db.execute(
                    sql: "INSERT INTO chat_message_join (chat_id, message_id) VALUES (2, ?)",
                    arguments: [rowid]
                )
            }
        }
        let vm = SearchViewModel()
        vm.attachDatabaseForTesting(try ChatDatabase(url: url))
        vm.sortDescending = true
        vm.query = "cactus chat:MainGroup"
        await vm.search()
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)
        XCTAssertFalse(vm.results.contains { $0.message.id >= 5470 })

        // The swap: each row has exactly one home afterward; linear AND
        // quadratic chat-weighted sums are unchanged.
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(
                sql: "UPDATE chat_message_join SET chat_id = 2 WHERE message_id IN (5470, 5474, 5475)"
            )
            try db.execute(
                sql: "UPDATE chat_message_join SET chat_id = 1 WHERE message_id IN (5471, 5472, 5476)"
            )
        }
        await drain(vm)
        let got = Set(vm.results.map(\.message.id))
        XCTAssertTrue(
            got.isSuperset(of: [5471, 5472, 5476]),
            "the swapped-in matches must be served after the restart"
        )
        XCTAssertEqual(got.count, SearchViewModel.liveResultCap + 13)
    }

    /// Codex round 10 F9: renaming a PREVIOUSLY UNSEEN chat into a
    /// name-scoped query changes no displayed label, no row, and no
    /// checksum term — but two of its matches already sit behind the
    /// cursor. The scope-membership signature must force the restart.
    func testRenamingAChatIntoScopeRecoversItsBehindCursorMatches() async throws {
        let url = try makeFixtureURL()
        let hiddenBase = Self.baseRaw + 150 * Self.hourNS
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                UPDATE chat SET display_name = 'BlueGroup', style = 43 WHERE ROWID = 1
                """)
            try db.execute(sql: """
                INSERT INTO chat (ROWID, guid, style, display_name)
                VALUES (3, 'iMessage;+;other-crew', 43, 'OtherCrew');
                """)
            try db.execute(
                sql: "INSERT INTO chat_handle_join (chat_id, handle_id) VALUES (3, 1)"
            )
            for (i, rowid) in [5000, 5001].enumerated() {
                try db.execute(sql: """
                    INSERT INTO message (ROWID, guid, text, handle_id, is_from_me, date)
                    VALUES (?, ?, ?, 1, 0, ?)
                    """, arguments: [
                        rowid, "HIDDEN-\(rowid)", "cactus elsewhere \(i)",
                        hiddenBase + Int64(i) * 60,
                    ])
                try db.execute(
                    sql: "INSERT INTO chat_message_join (chat_id, message_id) VALUES (3, ?)",
                    arguments: [rowid]
                )
            }
        }
        let vm = SearchViewModel()
        vm.attachDatabaseForTesting(try ChatDatabase(url: url))
        vm.sortDescending = true
        vm.query = "cactus chat:BlueGroup"
        await vm.search()
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap)

        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(
                sql: "UPDATE chat SET display_name = 'BlueGroup Too' WHERE ROWID = 3"
            )
        }
        await drain(vm)
        let got = Set(vm.results.map(\.message.id))
        XCTAssertTrue(
            got.isSuperset(of: [5000, 5001]),
            "a chat renamed INTO scope contributes its behind-cursor matches"
        )
        XCTAssertEqual(got.count, SearchViewModel.liveResultCap + 12)
    }

    /// Codex round 10 F10: when the displaced-displayed-row restart is the
    /// FIRST evidence of divergence, it must ESTABLISH the source pin (and
    /// pay the restart budget), not merely preserve a pin that doesn't
    /// exist yet — the old path restarted straight back onto the mirror.
    func testFirstEvidenceDisplacedRestartEstablishesTheSourcePin() async throws {
        let url = try makeFixtureURL()
        let db = try ChatDatabase(url: url)
        let storeURL = url.deletingLastPathComponent()
            .appendingPathComponent("index.sqlite")
        let store = try IndexStore(url: storeURL)
        _ = try IndexBuilder.buildFullIndex(chatDBURL: url, store: store)

        let vm = SearchViewModel()
        vm.attachDatabaseForTesting(db, store: store)
        vm.sortDescending = true
        vm.query = "cactus"
        await vm.search()
        XCTAssertTrue(vm.usingIndex, "page one serves from the healthy mirror")
        let movedID = vm.results[7].message.id

        // A pure re-home — no edit stamp, mirror still `.ready`, mirror
        // meta still says chat 1.
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                INSERT INTO chat (ROWID, guid, style, display_name)
                VALUES (2, 'iMessage;+;pin-target', 43, 'Pinned Here');
                """)
            try db.execute(
                sql: "INSERT INTO chat_handle_join (chat_id, handle_id) VALUES (2, 1)"
            )
            try db.execute(
                sql: "UPDATE chat_message_join SET chat_id = 2 WHERE message_id = ?",
                arguments: [movedID]
            )
        }
        await drain(vm)
        XCTAssertFalse(
            vm.usingIndex,
            "the first displaced restart pins the list to the source engine"
        )
        XCTAssertEqual(
            vm.results.first { $0.message.id == movedID }?.message.chatRowID, 2,
            "the restarted list serves the live membership, not the mirror's"
        )
    }

    /// Codex round 10 F11: a whole-file replacement used to CLEAR the pin
    /// on reopen — the rebuild request protected page one, but once the
    /// rebuild finished every later continuation re-picked the mirror, and
    /// a post-rebuild still-matching edit went missing at exhaustion. The
    /// pin must survive the reopen; only a USER search re-evaluates.
    func testReopenAfterFileReplacementKeepsTheSourcePin() async throws {
        let url = try makeFixtureURL()
        let db = try ChatDatabase(url: url)
        let storeURL = url.deletingLastPathComponent()
            .appendingPathComponent("index.sqlite")
        let store = try IndexStore(url: storeURL)
        _ = try IndexBuilder.buildFullIndex(chatDBURL: url, store: store)

        let vm = SearchViewModel()
        vm.attachDatabaseForTesting(db, store: store)
        vm.sortDescending = true
        vm.query = "cactus"
        await vm.search()
        XCTAssertTrue(vm.usingIndex)
        let firstEditID = vm.results[10].message.id

        // Establish the pin with a detected edit.
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                UPDATE message SET text = 'cactus but reworded', date_edited = ?
                WHERE ROWID = ?
                """, arguments: [Self.baseRaw, firstEditID])
        }
        await vm.loadOlderResults()
        XCTAssertFalse(vm.usingIndex, "pinned")

        // Whole-file replacement: identical bytes at a NEW inode.
        let swap = url.deletingLastPathComponent().appendingPathComponent("swap.db")
        try FileManager.default.copyItem(at: url, to: swap)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: swap, to: url)

        // The reopen restart (internal) — then heal the mirror completely.
        await vm.loadOlderResults()
        _ = try IndexBuilder.buildFullIndex(chatDBURL: url, store: store)

        // A post-rebuild, still-matching edit the healed mirror has not
        // re-ingested: visible to the source, parity-dropped by the FTS.
        let secondEditID = vm.results[20].message.id
        try mutatePaginationFixtureDB(at: url) { db in
            try db.execute(sql: """
                UPDATE message SET text = 'cactus but tweaked', date_edited = ?
                WHERE ROWID = ?
                """, arguments: [Self.baseRaw + 1, secondEditID])
        }
        await drain(vm)
        XCTAssertFalse(
            vm.usingIndex,
            "the pin survives the reopen until a USER search re-evaluates"
        )
        let bodies = Dictionary(
            uniqueKeysWithValues: vm.results.map { ($0.message.id, $0.message.body) }
        )
        XCTAssertEqual(bodies[secondEditID], "cactus but tweaked")
        XCTAssertEqual(vm.results.count, SearchViewModel.liveResultCap + 10)
    }
}
