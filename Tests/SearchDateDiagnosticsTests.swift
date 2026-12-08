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

// MARK: - Review round 2 (codex 2026-12-08 on the bounds fix)

/// Pins the five findings from the first review round of the half-open
/// date-bounds commit: (1) the Spotlight date suggestions must parse under
/// every date operator, (2) the NL `in:` ranges must match the keyword
/// day bounds (no lost final second), (3) handled in SpotlightPanel (mode
/// gate — view-only), (4+5) `nanosecondsSinceMacEpoch` saturates only at
/// the true Int64 limits and keeps sub-second bits `Date` carries.
final class SearchDateReviewRound2Tests: XCTestCase {

    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }
    private var referenceNow: Date {
        cal.date(from: DateComponents(year: 2026, month: 4, day: 20, hour: 12))!
    }

    // MARK: suggestions must survive their own round-trip (finding 1)

    /// Every fixed date suggestion, inserted exactly the way
    /// `QueryAutocomplete.apply` inserts it (quoted when it contains
    /// whitespace), must parse under every date operator — picking a
    /// suggestion the parser then rejects showed the zero-result
    /// diagnostic banner for the app's OWN suggestion.
    func testEveryDateSuggestionParsesUnderEveryDateOperator() {
        for value in QuerySuggestionsProvider.dateSuggestions {
            let body = value.contains(where: { $0.isWhitespace })
                ? "\"\(value)\"" : value
            for prefix in ["on:", "before:", "after:", "last:"] {
                let q = "pizza \(prefix)\(body)"
                let p = MessageSearch.parseQuery(
                    q, contacts: nil, now: referenceNow, calendar: cal
                )
                XCTAssertTrue(p.invalidDateTokens.isEmpty,
                              "suggestion must parse: \(q)")
                XCTAssertFalse(p.dateConstraintIsEmpty,
                               "suggestion must constrain, not zero out: \(q)")
                XCTAssertNotNil(p.dateRange,
                                "suggestion must produce a range: \(q)")
            }
        }
    }

    /// The spelled-out rolling windows are the same windows as their
    /// compact forms, and the "last " filler must NOT change the meaning
    /// of the calendar periods ("last week" stays the previous calendar
    /// week, it never becomes a rolling 7 days).
    func testSpelledRollingWindowsMatchCompactForms() throws {
        let spelled = try XCTUnwrap(DateParser.parse(
            "last 7 days", now: referenceNow, calendar: cal))
        let compact = try XCTUnwrap(DateParser.parse(
            "7d", now: referenceNow, calendar: cal))
        XCTAssertEqual(spelled, compact)

        let past = try XCTUnwrap(DateParser.parse(
            "past 2 weeks", now: referenceNow, calendar: cal))
        let twoW = try XCTUnwrap(DateParser.parse(
            "2w", now: referenceNow, calendar: cal))
        XCTAssertEqual(past, twoW)

        guard case .range(let lastWeek) = try XCTUnwrap(DateParser.parse(
            "last week", now: referenceNow, calendar: cal)) else {
            return XCTFail("last week should be a range")
        }
        XCTAssertEqual(lastWeek.upperBound,
                       cal.dateInterval(of: .weekOfYear, for: referenceNow)!.start,
                       "calendar period, ending at this week's first instant — not a rolling window ending now")
    }

    // MARK: NL ranges in lockstep with the keyword day bounds (finding 2)

    /// `in:"2026-06-14"` (Ask mode) must be the SAME window as
    /// `on:2026-06-14` (keyword mode): [day start, next day's first
    /// instant). The engines render `date < upper`, so the old
    /// 23:59:59 upper dropped a message stamped in the day's final
    /// second. Both sides use Calendar.current, so the equivalence holds
    /// in whatever zone the test machine runs.
    func testNLSingleDateEqualsKeywordOnDayBounds() throws {
        let nl = try XCTUnwrap(NLAgent.resolveDateArg(
            ["in": .string("2026-06-14")], now: referenceNow))
        guard case .range(let keyword) = try XCTUnwrap(DateParser.parse(
            "2026-06-14", now: referenceNow, calendar: .current)) else {
            return XCTFail("date should parse to a range")
        }
        XCTAssertEqual(nl.lowerBound, keyword.lowerBound)
        XCTAssertEqual(nl.upperBound, keyword.upperBound)
        XCTAssertEqual(
            nl.upperBound,
            Calendar.current.dateInterval(of: .day, for: nl.lowerBound)!.end,
            "upper bound is the NEXT day's first instant, not 23:59:59"
        )
    }

    /// The PlanJSON calendar windows tile: yesterday ends exactly where
    /// today begins, last week/month end exactly where the current
    /// period begins. Under `date < upper` nothing is double-counted and
    /// no final second is lost.
    func testPlanJSONCalendarWindowsTileHalfOpen() throws {
        let now = referenceNow
        let cal = Calendar(identifier: .gregorian) // what toDateRange uses
        let yesterday = try XCTUnwrap(PlanJSON.TimeWindow.yesterday.toDateRange(now: now))
        let today = try XCTUnwrap(PlanJSON.TimeWindow.today.toDateRange(now: now))
        XCTAssertEqual(yesterday.upperBound, today.lowerBound,
                       "midnight belongs to exactly one window")
        XCTAssertEqual(yesterday.upperBound, cal.startOfDay(for: now))

        let lastWeek = try XCTUnwrap(PlanJSON.TimeWindow.lastWeek.toDateRange(now: now))
        let thisWeek = try XCTUnwrap(PlanJSON.TimeWindow.thisWeek.toDateRange(now: now))
        XCTAssertEqual(lastWeek.upperBound, thisWeek.lowerBound)

        let lastMonth = try XCTUnwrap(PlanJSON.TimeWindow.lastMonth.toDateRange(now: now))
        let thisMonth = try XCTUnwrap(PlanJSON.TimeWindow.thisMonth.toDateRange(now: now))
        XCTAssertEqual(lastMonth.upperBound, thisMonth.lowerBound)
    }

    /// The dashboard-delegation boundary passes the engines' exclusive
    /// cutoff straight through in integer ns-space
    /// (`dateClause(upperExclusive: true)`), so an Ask aggregate and a
    /// search over the same `in:` range agree bit-for-bit — including a
    /// 23:59:59.9995 row inside the final millisecond, and a degenerate
    /// `T..T` timestamped range, which stays empty on both sides. The
    /// default keeps the dashboard's own inclusive contract (+1 ns).
    func testDashboardDelegationUsesExactExclusiveCutoff() throws {
        let lo = referenceNow
        let hi = cal.dateInterval(of: .day, for: lo)!.end
        let (sql, args) = DashboardLoader.dateClause(lo...hi, upperExclusive: true)
        XCTAssertFalse(sql.contains("BETWEEN"))
        let ns = args.compactMap { $0 as? Int64 }
        XCTAssertEqual(ns.count, 4)
        XCTAssertEqual(ns[1], MessageDate.nanosecondsSinceMacEpoch(from: hi),
                       "the exclusive bound IS the cutoff — no +1 ns, no back-off")
        // A row half a millisecond before midnight is inside; the next
        // midnight itself is out — exactly like the search engines.
        let finalMS = MessageDate.nanosecondsSinceMacEpoch(from: hi) - 500_000
        XCTAssertLessThan(finalMS, ns[1])
        // Degenerate timestamped range: `>= x AND < x` matches nothing.
        let (_, dArgs) = DashboardLoader.dateClause(lo...lo, upperExclusive: true)
        let dNS = dArgs.compactMap { $0 as? Int64 }
        XCTAssertEqual(dNS[0], dNS[1], "empty on the aggregate side like in search")
        // Dashboard default is untouched: inclusive cutoff = upper + 1 ns.
        let (_, incArgs) = DashboardLoader.dateClause(lo...hi)
        let incNS = incArgs.compactMap { $0 as? Int64 }
        XCTAssertEqual(incNS[1], MessageDate.nanosecondsSinceMacEpoch(from: hi) + 1)
    }

    /// Codex's literal repro, keyword side: a message stamped in the final
    /// second of the day (23:59:59 exactly) belongs to `on:` that day; the
    /// next midnight does not. (The NL path inherits this through the
    /// bounds equivalence above.)
    func testFinalSecondOfDayBelongsToOnDay() async throws {
        let dayStart = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_750_000_000))
        let interval = Calendar.current.dateInterval(of: .day, for: dayStart)!
        let lastSecond = interval.end.addingTimeInterval(-1) // 23:59:59 exactly
        let fmt = DateFormatter()
        fmt.calendar = Calendar.current
        fmt.dateFormat = "yyyy-MM-dd"
        let dayToken = fmt.string(from: dayStart)

        let url = try makeDiagnosticsFixtureDB(rows: [
            (1, MessageDate.nanosecondsSinceMacEpoch(from: lastSecond), "pizza final second"),
            (2, MessageDate.nanosecondsSinceMacEpoch(from: interval.end), "pizza next midnight"),
        ])
        let vm = await MainActor.run { SearchViewModel() }
        try await MainActor.run { vm.attachDatabaseForTesting(try ChatDatabase(url: url)) }
        await MainActor.run { vm.query = "pizza on:\(dayToken)" }
        await vm.search()
        let ids = await MainActor.run { vm.results.map(\.message.id) }
        XCTAssertEqual(ids, [1],
                       "23:59:59 is inside the day; the next midnight is the next day")
    }

    // MARK: nanosecond conversion limits and precision (findings 4+5)

    func testNanosecondConversionExactUpToTrueInt64Limits() {
        // 9.1e9 s (~year 2289) is representable in ns — must NOT saturate.
        XCTAssertEqual(
            MessageDate.nanosecondsSinceMacEpoch(
                from: Date(timeIntervalSinceReferenceDate: 9_100_000_000)),
            9_100_000_000 * 1_000_000_000
        )
        XCTAssertEqual(
            MessageDate.nanosecondsSinceMacEpoch(
                from: Date(timeIntervalSinceReferenceDate: -9_100_000_000)),
            -9_100_000_000 * 1_000_000_000
        )
        // One second past the representable edge overflows the checked
        // multiply and saturates — on the correct side.
        XCTAssertEqual(
            MessageDate.nanosecondsSinceMacEpoch(
                from: Date(timeIntervalSinceReferenceDate: 9_223_372_037)),
            Int64.max
        )
        XCTAssertEqual(
            MessageDate.nanosecondsSinceMacEpoch(
                from: Date(timeIntervalSinceReferenceDate: -9_223_372_037)),
            Int64.min
        )
        XCTAssertEqual(MessageDate.nanosecondsSinceMacEpoch(from: .distantFuture), Int64.max)
        XCTAssertEqual(MessageDate.nanosecondsSinceMacEpoch(from: .distantPast), Int64.min)
    }

    /// `Date` natively stores seconds since the reference date (== the Mac
    /// epoch). Converting through the Unix epoch re-rounded at the 1970
    /// magnitude and collapsed `800_000_000.0.nextUp` (119 ns past the
    /// whole second) back onto the whole second.
    func testNanosecondConversionKeepsSubSecondBitsDateCarries() {
        let whole = 800_000_000.0
        let bumped = whole.nextUp
        let expected = Int64(whole) * 1_000_000_000
            + Int64(((bumped - whole) * 1_000_000_000).rounded())
        let got = MessageDate.nanosecondsSinceMacEpoch(
            from: Date(timeIntervalSinceReferenceDate: bumped))
        XCTAssertEqual(got, expected)
        XCTAssertGreaterThan(
            got,
            MessageDate.nanosecondsSinceMacEpoch(
                from: Date(timeIntervalSinceReferenceDate: whole)),
            "distinct Dates one ulp apart must stay distinct in ns"
        )
    }
}

// MARK: - Review round 3 (codex 2026-12-08 on the round-2 commit)

/// Round-3 findings: more callers off the half-open convention
/// (ScopedPersonQuery month windows, the conversation-window overlap +
/// `ClosedRange.contains` membership in the semantic paths, the Date-space
/// dashboard conversion) and two conversion edges (negative fractional
/// saturation, the legacy-seconds helper's 1970 detour).
final class SearchDateReviewRound3Tests: XCTestCase {

    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }
    private var referenceNow: Date {
        cal.date(from: DateComponents(year: 2026, month: 4, day: 20, hour: 12))!
    }

    /// Person-scoped Ask month windows end at the NEXT period's first
    /// instant — `readMessagesInChats` renders `date < upper`, so the old
    /// `− 1 s` uppers dropped a message in the month's final second.
    /// (ScopedPersonQuery anchors on Calendar.current; expectations are
    /// computed the same way, so this holds in any machine zone.)
    func testScopedPersonMonthWindowsEndAtNextPeriodFirstInstant() throws {
        let now = referenceNow
        let current = Calendar.current

        let (lastMonth, label) = ScopedPersonQuery.parseWindow(
            from: "what did I discuss with annika last month", now: now)
        XCTAssertEqual(label, "last month")
        let range = try XCTUnwrap(lastMonth)
        let startOfThis = current.date(
            from: current.dateComponents([.year, .month], from: now))!
        XCTAssertEqual(range.upperBound, startOfThis,
                       "exclusive end = this month's first instant, not − 1 s")
        XCTAssertEqual(range.lowerBound,
                       current.date(byAdding: .month, value: -1, to: startOfThis)!)

        let named = try XCTUnwrap(ScopedPersonQuery.parseNamedMonth(
            from: "plans in may 2026", now: now))
        let mayStart = current.date(
            from: DateComponents(year: 2026, month: 5, day: 1))!
        XCTAssertEqual(named.0.lowerBound, mayStart)
        XCTAssertEqual(named.0.upperBound,
                       current.date(byAdding: .month, value: 1, to: mayStart)!,
                       "exclusive end = June 1's first instant")
    }

    /// Half-open membership for the semantic ranking paths: the carrier
    /// `ClosedRange`'s own `contains` admits the exclusive end instant.
    func testContainsHalfOpenExcludesTheEndInstant() {
        let lo = referenceNow
        let hi = cal.dateInterval(of: .day, for: lo)!.end
        let range = lo...hi
        XCTAssertTrue(range.containsHalfOpen(lo))
        XCTAssertTrue(range.containsHalfOpen(hi.addingTimeInterval(-1)))
        XCTAssertFalse(range.containsHalfOpen(hi),
                       "the end instant belongs to the next period")
        XCTAssertFalse(range.containsHalfOpen(lo.addingTimeInterval(-1)))
        XCTAssertTrue(range.contains(hi),
                      "sanity: plain ClosedRange.contains is the inclusive trap")
    }

    /// Negative fractional instants: with a floor split the whole-second
    /// product of −9_223_372_036.5 s overflowed before the positive
    /// fraction could pull it back, saturating a representable instant to
    /// Int64.min. Truncation keeps the intermediate inside the result.
    func testNegativeFractionalNanosecondsDoNotSaturateEarly() {
        XCTAssertEqual(
            MessageDate.nanosecondsSinceMacEpoch(
                from: Date(timeIntervalSinceReferenceDate: -9_223_372_036.5)),
            -9_223_372_036_500_000_000
        )
        // The true limits still saturate, on the correct side.
        XCTAssertEqual(
            MessageDate.nanosecondsSinceMacEpoch(
                from: Date(timeIntervalSinceReferenceDate: -9_223_372_037.0)),
            Int64.min
        )
        // Positive mirror is unaffected by the split change.
        XCTAssertEqual(
            MessageDate.nanosecondsSinceMacEpoch(
                from: Date(timeIntervalSinceReferenceDate: 9_223_372_036.5)),
            9_223_372_036_500_000_000
        )
    }

    /// The legacy-seconds helper must see the same sub-second bits the ns
    /// helper sees, or the two SQL branches disagree about one instant
    /// (an integer-seconds row at the bound was excluded while its ns
    /// twin was included).
    func testLegacySecondsHelperKeepsSubSecondBits() {
        let whole = 800_000_000.0
        XCTAssertEqual(
            MessageDate.secondsSinceMacEpoch(
                from: Date(timeIntervalSinceReferenceDate: whole)),
            whole
        )
        XCTAssertGreaterThan(
            MessageDate.secondsSinceMacEpoch(
                from: Date(timeIntervalSinceReferenceDate: whole.nextUp)),
            whole,
            "the 119 ns the Date carries must survive the helper"
        )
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
