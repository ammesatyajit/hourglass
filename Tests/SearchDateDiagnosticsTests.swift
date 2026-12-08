//
//  SearchDateDiagnosticsTests.swift
//  HourglassTests
//
//  Codex audit P2 (2026-12-08), diagnostics half: an unparseable date value
//  (`on:nonesuch`) must SURFACE — `ParsedQuery.invalidDateTokens` names the
//  broken token, `dateConstraintIsEmpty` makes the query unsatisfiable, and
//  `SearchViewModel` routes the failure into the existing error banner.
//
//  Also covers the parse-level operator boundary semantics through the new
//  `parseQuery(calendar:)` injection point. (Engine-level boundary behavior
//  lives in SearchDateBoundsTests.swift, which deliberately avoids this
//  file's new API so it compiles against pre-fix sources for the
//  regression proof.)
//

import Foundation
import GRDB
import XCTest
@testable import Hourglass

final class SearchDateDiagnosticsTests: XCTestCase {

    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }
    /// 2026-04-20 12:00 local — deterministic `now` for relative dates.
    private var referenceNow: Date {
        cal.date(from: DateComponents(year: 2026, month: 4, day: 20, hour: 12))!
    }

    private func parse(_ q: String) -> MessageSearch.ParsedQuery {
        MessageSearch.parseQuery(q, contacts: nil, now: referenceNow, calendar: cal)
    }

    private func startOfDay(_ y: Int, _ m: Int, _ d: Int) -> Date {
        cal.startOfDay(for: cal.date(
            from: DateComponents(year: y, month: m, day: d, hour: 12))!)
    }

    // MARK: - Invalid dates surface

    func testInvalidDateValueIsUnsatisfiableAndSurfaced() {
        let p = parse("pizza on:nonesuch")
        XCTAssertEqual(p.freeText, "pizza",
                       "the recognized operator is consumed out of free text")
        XCTAssertTrue(p.dateConstraintIsEmpty,
                      "a filter the user asked for must never silently vanish — unsatisfiable, not unfiltered")
        XCTAssertEqual(p.invalidDateTokens.count, 1)
        XCTAssertEqual(p.invalidDateTokens.first?.prefix, .on)
        XCTAssertEqual(p.invalidDateTokens.first?.value, "nonesuch")
        XCTAssertTrue(p.tokens.contains { $0.prefix == .on && $0.value == "nonesuch" },
                      "the token still renders as a chip so the user sees what was typed")
    }

    /// `2024-02-31` is rejected by the component round-trip (codex M1) —
    /// pre-fix that rejection was then silently DROPPED here. Now it
    /// surfaces like any other unparseable value.
    func testRolledForwardCalendarDateSurfaces() {
        let p = parse("pizza before:2024-02-31")
        XCTAssertTrue(p.dateConstraintIsEmpty)
        XCTAssertEqual(p.invalidDateTokens.map(\.value), ["2024-02-31"])
        XCTAssertEqual(p.invalidDateTokens.first?.prefix, .before)
    }

    func testOneBadDateAmongGoodOnesStillUnsatisfiable() {
        let p = parse("pizza on:2026-04-15 after:nonesuch")
        XCTAssertTrue(p.dateConstraintIsEmpty,
                      "ALL date filters AND together — one unreadable one poisons the conjunction")
        XCTAssertEqual(p.invalidDateTokens.map(\.value), ["nonesuch"])
    }

    func testValidQueriesCarryNoInvalidTokens() {
        for q in ["pizza", "pizza on:2026-04-15", "pizza last:7d", "from:mom pizza"] {
            let p = parse(q)
            XCTAssertTrue(p.invalidDateTokens.isEmpty, "unexpected invalid tokens in '\(q)'")
            XCTAssertFalse(p.dateConstraintIsEmpty, "'\(q)' must stay satisfiable")
        }
    }

    /// `on:` with NO value stays the documented no-op (not an error).
    func testEmptyDateValueRemainsHarmlessNoOp() {
        let p = parse("pizza on:")
        XCTAssertTrue(p.invalidDateTokens.isEmpty)
        XCTAssertFalse(p.dateConstraintIsEmpty)
        XCTAssertNil(p.dateRange)
    }

    // MARK: - Operator boundary semantics (parse level)

    func testOnDayIsHalfOpenLocalDay() {
        let p = parse("pizza on:2026-04-15")
        XCTAssertEqual(p.dateRange?.lowerBound, startOfDay(2026, 4, 15))
        XCTAssertEqual(p.dateRange?.upperBound, startOfDay(2026, 4, 16),
                       "upper bound is D+1's first instant, EXCLUSIVE by convention")
    }

    func testBeforeExcludesTheNamedDayEntirely() {
        let p = parse("pizza before:2026-04-15")
        XCTAssertEqual(p.dateRange?.upperBound, startOfDay(2026, 4, 15),
                       "before:D ends (exclusively) at D's first instant — all of D is out")
    }

    func testAfterStartsAtTheNextDaysFirstInstant() {
        let p = parse("pizza after:2026-04-15")
        XCTAssertEqual(p.dateRange?.lowerBound, startOfDay(2026, 4, 16),
                       "after:D starts at D+1 00:00 — all of D is out")
    }

    func testAfterBeforeSandwichEqualsTheMiddleDay() {
        let sandwich = parse("pizza after:2026-04-14 before:2026-04-16")
        let middle = parse("pizza on:2026-04-15")
        XCTAssertEqual(sandwich.dateRange, middle.dateRange)
        XCTAssertFalse(sandwich.dateConstraintIsEmpty)
    }

    /// Adjacent `on:` days intersect at exactly the shared midnight
    /// instant, which under half-open semantics is the EMPTY set — the
    /// contradiction must be flagged, not left as a degenerate range.
    func testAdjacentOnDaysAreContradictory() {
        let p = parse("pizza on:2026-04-14 on:2026-04-15")
        XCTAssertTrue(p.dateConstraintIsEmpty)
        XCTAssertNil(p.dateRange)
        XCTAssertTrue(p.invalidDateTokens.isEmpty,
                      "both dates PARSED fine — this is a contradiction, not a parse failure")
    }

    func testRepeatedSameDayIsNotContradictory() {
        let p = parse("pizza on:2026-04-15 on:2026-04-15")
        XCTAssertFalse(p.dateConstraintIsEmpty)
        XCTAssertEqual(p.dateRange, parse("pizza on:2026-04-15").dateRange)
    }
}

// MARK: - ViewModel surfacing (the existing error banner)

@MainActor
final class SearchInvalidDateViewModelTests: XCTestCase {

    /// `pizza on:nonesuch` → zero results AND the existing per-search error
    /// band names the unreadable value; a date-free follow-up query clears
    /// it. (SpotlightPanel already renders `errorMessage` when results are
    /// empty — no new UI.)
    func testInvalidDateShowsBannerAndZeroResults() async throws {
        let raw = MessageDate.nanosecondsSinceMacEpoch(
            from: Date(timeIntervalSince1970: 1_750_000_000)
        )
        let url = try makeDiagnosticsFixtureDB(rows: [(1, raw, "pizza plain")])

        let vm = SearchViewModel()
        vm.attachDatabaseForTesting(try ChatDatabase(url: url))

        vm.query = "pizza on:nonesuch"
        await vm.search()
        XCTAssertTrue(vm.results.isEmpty,
                      "an unparseable date must not broaden to all history")
        let message = try XCTUnwrap(vm.errorMessage,
                                    "the parse failure must reach the existing error band")
        XCTAssertTrue(message.contains("on:nonesuch"),
                      "the banner names the exact token: \(message)")
        XCTAssertFalse(vm.canLoadOlder)

        // Control: a clean query still works and clears the banner.
        vm.query = "pizza"
        await vm.search()
        XCTAssertEqual(vm.results.map(\.message.id), [1])
        XCTAssertNil(vm.errorMessage)
    }
}

/// Minimal chat.db fixture (same shape as the pagination one; private copy
/// so this file stays self-contained). Top-level + synchronous on purpose —
/// see SearchPaginationTests.swift for the @MainActor/GRDB rationale.
private func makeDiagnosticsFixtureDB(
    rows: [(rowid: Int64, rawDate: Int64, text: String)]
) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("hourglass-datediag-\(UUID().uuidString)", isDirectory: true)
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
    }
    try dq.close()
    return url
}
