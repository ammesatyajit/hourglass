//
//  SearchDateBoundsTests.swift
//  HourglassTests
//
//  Codex audit P2 (2026-12-08): search date filters must be HALF-OPEN on
//  local calendar days — a message at exactly local midnight belongs to
//  exactly one day — and an unparseable date value must make the query
//  unsatisfiable (zero results), never silently unfiltered.
//
//  Boundary semantics under test (documented at the parse site in
//  MessageSearch.parseQuery):
//    on:D / last:X → [start, end)  — the period's own instants only
//    before:D      → (-∞, D 00:00) — ALL of D excluded
//    after:D       → [D+1 00:00, ∞) — ALL of D excluded
//
//  This file intentionally uses only PRE-FIX API surface (engine search,
//  DateParser, the clause-builder statics) so it still compiles when the
//  production sources are file-swapped back to the pre-fix revision for
//  the regression proof. New-API diagnostics (ParsedQuery.invalidDateTokens,
//  parseQuery(calendar:)) are covered in SearchDateDiagnosticsTests.swift.
//
//  TZ conventions: pure parser tests inject fixed foreign-TZ calendars;
//  the engine E2E fixtures are built with Calendar.current so they hold in
//  the machine zone AND under the xctestrun TZ-injection recipe.
//

import Foundation
import GRDB
import XCTest
@testable import Hourglass

// MARK: - Fixture

/// Build a throwaway chat.db (same shape as the pagination fixture: one 1:1
/// chat, every row a received message). Top-level + synchronous on purpose —
/// see SearchPaginationTests.swift for the @MainActor/GRDB overload rationale.
private func makeDateBoundsFixtureDB(
    rows: [(rowid: Int64, rawDate: Int64, text: String)]
) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("hourglass-datebounds-\(UUID().uuidString)", isDirectory: true)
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

// MARK: - Engine E2E

final class SearchDateBoundsEngineTests: XCTestCase {

    /// Both engines + the fixture URL for one boundary corpus.
    private struct Engines {
        let instr: MessageSearch
        let fts: FTSSearcher
        let indexURL: URL
        func cleanup() { try? FileManager.default.removeItem(at: indexURL.deletingLastPathComponent()) }
    }

    /// The local calendar day under test: 2026-04-15 in the CURRENT zone
    /// (the engines parse `on:` values with Calendar.current, so the
    /// fixture must be built with the same calendar).
    private var cal: Calendar { Calendar.current }

    private func dayInterval(_ y: Int, _ m: Int, _ d: Int) throws -> DateInterval {
        let noon = try XCTUnwrap(
            cal.date(from: DateComponents(year: y, month: m, day: d, hour: 12))
        )
        return try XCTUnwrap(cal.dateInterval(of: .day, for: noon))
    }

    /// Boundary corpus around 2026-04-15 (day "D"), all texts "pizza":
    ///   10: D-1 23:00 (ns)
    ///   11: exactly D 00:00 (ns)           ← the contested midnight row
    ///   12: last nanosecond of D (ns)
    ///   13: exactly D+1 00:00 (ns)
    ///   21: exactly D 00:00 (LEGACY seconds)
    ///   22: last whole second of D (LEGACY seconds)
    ///   23: exactly D+1 00:00 (LEGACY seconds)
    private func makeBoundaryEngines() throws -> Engines {
        let day = try dayInterval(2026, 4, 15)
        let startNS = MessageDate.nanosecondsSinceMacEpoch(from: day.start)
        let endNS = MessageDate.nanosecondsSinceMacEpoch(from: day.end)
        let startS = Int64(MessageDate.secondsSinceMacEpoch(from: day.start))
        let endS = Int64(MessageDate.secondsSinceMacEpoch(from: day.end))
        let prevEveningNS = MessageDate.nanosecondsSinceMacEpoch(
            from: day.start.addingTimeInterval(-3600)
        )
        let rows: [(rowid: Int64, rawDate: Int64, text: String)] = [
            (10, prevEveningNS, "pizza prev evening"),
            (11, startNS, "pizza midnight ns"),
            (12, endNS - 1, "pizza last-ns"),
            (13, endNS, "pizza next midnight ns"),
            (21, startS, "pizza midnight legacy"),
            (22, endS - 1, "pizza last-second legacy"),
            (23, endS, "pizza next midnight legacy"),
        ]
        let url = try makeDateBoundsFixtureDB(rows: rows)
        let chatDB = try ChatDatabase(url: url)
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        let indexURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hourglass-datebounds-idx-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("index.sqlite")
        try FileManager.default.createDirectory(
            at: indexURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let store = try IndexStore(url: indexURL)
        _ = try IndexBuilder.buildFullIndex(chatDBURL: url, store: store)
        return Engines(
            instr: MessageSearch(database: chatDB, contacts: contacts),
            fts: FTSSearcher(store: store, chatDB: chatDB, contacts: contacts),
            indexURL: indexURL
        )
    }

    private func ids(_ results: [MessageSearch.Result]) -> Set<Int64> {
        Set(results.map { $0.message.id })
    }

    /// Run `phrase` on BOTH engines, assert they agree, and return the set.
    private func bothEngines(
        _ engines: Engines, _ phrase: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> Set<Int64> {
        let instr = ids(try engines.instr.search(phrase: phrase))
        let fts = ids(try engines.fts.search(phrase: phrase))
        XCTAssertEqual(instr, fts,
                       "engines must agree on date bounds for '\(phrase)'",
                       file: file, line: line)
        return instr
    }

    /// THE midnight-exclusivity contract: a message at exactly local
    /// midnight of D (in BOTH timestamp formats) matches `on:D` and NOT
    /// `on:D-1`; the last nanosecond of D matches only `on:D`.
    func testMidnightBelongsToExactlyOneDay_bothEngines() throws {
        let engines = try makeBoundaryEngines()
        defer { engines.cleanup() }

        let onD = try bothEngines(engines, "pizza on:2026-04-15")
        XCTAssertEqual(onD, [11, 12, 21, 22],
                       "on:D owns its midnight + final-instant rows in both formats, and nothing else")

        let onPrev = try bothEngines(engines, "pizza on:2026-04-14")
        XCTAssertEqual(onPrev, [10],
                       "on:D-1 must NOT capture D's exact-midnight rows (the pre-fix double match)")

        let onNext = try bothEngines(engines, "pizza on:2026-04-16")
        XCTAssertEqual(onNext, [13, 23],
                       "D+1's own midnight rows belong to on:D+1 only")
    }

    /// `before:D` excludes ALL of D; `after:D` starts at D+1's first instant.
    func testBeforeAndAfterExcludeTheNamedDay_bothEngines() throws {
        let engines = try makeBoundaryEngines()
        defer { engines.cleanup() }

        let before = try bothEngines(engines, "pizza before:2026-04-15")
        XCTAssertEqual(before, [10],
                       "before:D = strictly before D begins — not even D's midnight row")

        let after = try bothEngines(engines, "pizza after:2026-04-15")
        XCTAssertEqual(after, [13, 23],
                       "after:D = from D+1's first instant — D's final nanosecond excluded")
    }

    /// `after:D-1 before:D+1` is exactly day D — same set as `on:D`.
    func testAfterBeforeSandwichIsExactlyTheMiddleDay_bothEngines() throws {
        let engines = try makeBoundaryEngines()
        defer { engines.cleanup() }
        let sandwich = try bothEngines(engines, "pizza after:2026-04-14 before:2026-04-16")
        XCTAssertEqual(sandwich, [11, 12, 21, 22],
                       "after:/before: compose to the same half-open day as on:")
    }

    /// An unparseable date value must yield ZERO results — not all history.
    /// (Pre-fix, `on:nonesuch` consumed the token and applied NO constraint,
    /// silently searching everything.) A date-free control query still works.
    func testInvalidDateYieldsZeroResultsNotAllHistory_bothEngines() throws {
        let engines = try makeBoundaryEngines()
        defer { engines.cleanup() }

        let broken = try bothEngines(engines, "pizza on:nonesuch")
        XCTAssertEqual(broken, [],
                       "an unparseable date filter is unsatisfiable, never a no-op")

        let brokenCalendar = try bothEngines(engines, "pizza before:2024-02-31")
        XCTAssertEqual(brokenCalendar, [],
                       "a rejected (rolled-forward) calendar date is unsatisfiable too")

        let control = try bothEngines(engines, "pizza")
        XCTAssertEqual(control, [10, 11, 12, 13, 21, 22, 23],
                       "the date-free control query must be unaffected")
    }

    /// The two clause builders must bind IDENTICAL half-open bounds — no
    /// BETWEEN anywhere, strict `<` upper bound in both engines' SQL.
    func testEnginesBindIdenticalHalfOpenBounds() throws {
        let day = try dayInterval(2026, 4, 15)
        let range = day.start...day.end

        let (instrSQL, instrArgs) = MessageSearch.dateClause(constraint: .range(range))
        let (ftsSQL, ftsArgs) = FTSSearcher.metaDateClause(range)

        XCTAssertFalse(instrSQL.contains("BETWEEN"))
        XCTAssertFalse(ftsSQL.contains("BETWEEN"),
                       "FTS was the engine still using inclusive BETWEEN pre-fix")
        XCTAssertTrue(instrSQL.contains("< ?"))
        XCTAssertTrue(ftsSQL.contains("< ?"))

        XCTAssertEqual(instrArgs.count, 4)
        XCTAssertEqual(ftsArgs.count, 4)
        for (a, b) in zip(instrArgs, ftsArgs) {
            XCTAssertEqual(a.databaseValue, b.databaseValue,
                           "both engines must bind the exact same bound values")
        }
    }

    /// Calendar-day bounds must convert to nanoseconds EXACTLY. The old
    /// Double-product conversion was up to ±64 ns off a local midnight —
    /// enough to strand an exactly-midnight row on the wrong side of the
    /// half-open cutoff. Covers normal days, both US DST transitions, the
    /// Santiago skipped midnight, and far-east/half-hour zones.
    func testMidnightNanosecondConversionIsExact() throws {
        let zones = [
            "America/Los_Angeles", "America/Santiago", "Asia/Karachi",
            "Pacific/Kiritimati", "Asia/Kathmandu", "UTC",
        ]
        let days: [(Int, Int, Int)] = [
            (2026, 4, 15),   // plain day
            (2026, 3, 8),    // US spring-forward
            (2026, 11, 1),   // US fall-back
            (2026, 9, 6),    // Santiago skipped midnight (day starts 01:00)
            (2026, 9, 7),
        ]
        for zone in zones {
            var zcal = Calendar(identifier: .gregorian)
            zcal.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            for (y, m, d) in days {
                let noon = try XCTUnwrap(
                    zcal.date(from: DateComponents(year: y, month: m, day: d, hour: 12))
                )
                let interval = try XCTUnwrap(zcal.dateInterval(of: .day, for: noon))
                for bound in [interval.start, interval.end] {
                    let secs = MessageDate.secondsSinceMacEpoch(from: bound)
                    XCTAssertEqual(secs, secs.rounded(),
                                   "calendar bounds are whole seconds (\(zone) \(y)-\(m)-\(d))")
                    XCTAssertEqual(
                        MessageDate.nanosecondsSinceMacEpoch(from: bound),
                        Int64(secs) * 1_000_000_000,
                        "ns conversion must hit the midnight instant exactly (\(zone) \(y)-\(m)-\(d))"
                    )
                }
            }
        }
    }
}

// MARK: - Pure parser bounds (injected calendars, DST)

final class DateParserBoundsTests: XCTestCase {

    private func calendar(_ tz: String) throws -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: tz))
        cal.locale = Locale(identifier: "en_US_POSIX")
        return cal
    }

    private func range(
        _ s: String, now: Date = Date(), cal: Calendar,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> ClosedRange<Date> {
        guard case .range(let r)? = DateParser.parse(s, now: now, calendar: cal) else {
            XCTFail("expected a range for '\(s)'", file: file, line: line)
            throw XCTSkip("no range")
        }
        return r
    }

    private func noon(_ y: Int, _ m: Int, _ d: Int, cal: Calendar) throws -> Date {
        try XCTUnwrap(cal.date(from: DateComponents(year: y, month: m, day: d, hour: 12)))
    }

    /// A day's bounds are [startOfDay, next day's first instant) and
    /// adjacent days share EXACTLY one boundary instant — the midnight
    /// belongs to the later day's range (its lower bound is inclusive; the
    /// earlier day's upper bound is exclusive by convention).
    func testDayBoundsAreHalfOpenAndAdjacent() throws {
        let cal = try calendar("America/Los_Angeles")
        let d14 = try range("2026-04-14", cal: cal)
        let d15 = try range("2026-04-15", cal: cal)
        XCTAssertEqual(d14.upperBound, d15.lowerBound,
                       "adjacent days meet at exactly one shared instant")
        XCTAssertEqual(d15.lowerBound,
                       cal.startOfDay(for: try noon(2026, 4, 15, cal: cal)))
        XCTAssertEqual(d15.upperBound.timeIntervalSince(d15.lowerBound), 86_400)
    }

    /// US spring-forward day is 23 h; fall-back day is 25 h; neighbors
    /// still tile perfectly.
    func testUSDSTTransitionDaysContainExactlyTheirOwnSpan() throws {
        let cal = try calendar("America/Los_Angeles")
        let spring = try range("2026-03-08", cal: cal)
        XCTAssertEqual(spring.upperBound.timeIntervalSince(spring.lowerBound), 23 * 3600)
        XCTAssertEqual(spring.upperBound, try range("2026-03-09", cal: cal).lowerBound)

        let fall = try range("2026-11-01", cal: cal)
        XCTAssertEqual(fall.upperBound.timeIntervalSince(fall.lowerBound), 25 * 3600)
        XCTAssertEqual(try range("2026-10-31", cal: cal).upperBound, fall.lowerBound)
        XCTAssertEqual(fall.upperBound, try range("2026-11-02", cal: cal).lowerBound)
    }

    /// Santiago 2026-09-06: the DST jump SKIPS midnight, the day begins at
    /// 01:00 and lasts 23 h. `dateInterval(of: .day)` (not startOfDay+1d)
    /// keeps the tiling exact.
    func testSkippedMidnightDayStartsAtItsTrueFirstInstant() throws {
        let cal = try calendar("America/Santiago")
        let sep5 = try range("2026-09-05", cal: cal)
        let sep6 = try range("2026-09-06", cal: cal)
        let sep7 = try range("2026-09-07", cal: cal)

        XCTAssertEqual(sep6.upperBound.timeIntervalSince(sep6.lowerBound), 23 * 3600)
        XCTAssertEqual(cal.dateComponents([.hour], from: sep6.lowerBound).hour, 1,
                       "Sep 6's first instant is 01:00 local — midnight does not exist")
        XCTAssertEqual(sep5.upperBound, sep6.lowerBound)
        XCTAssertEqual(sep6.upperBound, sep7.lowerBound)
        XCTAssertEqual(cal.dateComponents([.hour, .minute], from: sep7.lowerBound).hour, 0)
    }

    /// today/yesterday tile the same way, including when TODAY is the
    /// skipped-midnight day (yesterday must end at today's 01:00 start).
    func testTodayYesterdayAdjacency_includingSkippedMidnight() throws {
        let la = try calendar("America/Los_Angeles")
        let laNow = try noon(2026, 4, 15, cal: la)
        XCTAssertEqual(try range("yesterday", now: laNow, cal: la).upperBound,
                       try range("today", now: laNow, cal: la).lowerBound)

        let scl = try calendar("America/Santiago")
        let sclNow = try noon(2026, 9, 6, cal: scl)
        let today = try range("today", now: sclNow, cal: scl)
        let yesterday = try range("yesterday", now: sclNow, cal: scl)
        XCTAssertEqual(scl.dateComponents([.hour], from: today.lowerBound).hour, 1,
                       "today (Sep 6) starts at 01:00 — midnight was skipped")
        XCTAssertEqual(yesterday.upperBound, today.lowerBound,
                       "yesterday must end exactly where the skipped-midnight today begins")
        // Sep 5 runs [Sep 5 00:00 -04, Sep 6 01:00 -03) — the label jump IS
        // the offset change, so the absolute span is a normal 24 h.
        XCTAssertEqual(yesterday.upperBound.timeIntervalSince(yesterday.lowerBound), 24 * 3600)
    }

    /// Month-name and US-format days get the same half-open bounds as ISO.
    func testAllDayFormatsAgreeOnBounds() throws {
        let cal = try calendar("America/Los_Angeles")
        let now = try noon(2026, 4, 20, cal: cal)
        let iso = try range("2026-04-15", now: now, cal: cal)
        XCTAssertEqual(try range("04/15/2026", now: now, cal: cal), iso)
        XCTAssertEqual(try range("Apr 15 2026", now: now, cal: cal), iso)
        XCTAssertEqual(try range("April 15, 2026", now: now, cal: cal), iso)
    }
}
