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
        XCTAssertEqual(args.count, 4)
        // BIT-FOR-BIT the engines' binds: raw ns pair + raw Double
        // seconds pair, half-open. (An earlier version reused the
        // dashboard's integer-seconds grid, whose negative lower-bound
        // floor turned an empty pre-2001 range into a one-second window.)
        let ns = args.compactMap { $0 as? Int64 }
        XCTAssertEqual(ns, [
            MessageDate.nanosecondsSinceMacEpoch(from: lo),
            MessageDate.nanosecondsSinceMacEpoch(from: hi),
        ], "the exclusive bound IS the cutoff — no +1 ns, no back-off")
        let secs = args.compactMap { $0 as? TimeInterval }
        XCTAssertEqual(secs, [
            MessageDate.secondsSinceMacEpoch(from: lo),
            MessageDate.secondsSinceMacEpoch(from: hi),
        ], "legacy branch binds the same seconds search binds")
        // A row half a millisecond before midnight is inside; the next
        // midnight itself is out — exactly like the search engines.
        XCTAssertLessThan(MessageDate.nanosecondsSinceMacEpoch(from: hi) - 500_000, ns[1])
        // Degenerate timestamped range: `>= x AND < x` matches nothing —
        // including the pre-2001 legacy case codex round 3 flagged
        // (2000-12-31T23:59:59Z at both ends must NOT become [−2, −1)).
        let pre2001 = Date(timeIntervalSinceReferenceDate: -1)
        let (_, dArgs) = DashboardLoader.dateClause(pre2001...pre2001, upperExclusive: true)
        let dSecs = dArgs.compactMap { $0 as? TimeInterval }
        XCTAssertEqual(dSecs, [-1.0, -1.0], "empty on the aggregate side like in search")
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

// MARK: - Review round 4 (codex 2026-12-08 on the round-3 commit)

/// Round-4 findings: period ADDITION preserves the clock time across a
/// DST-skipped midnight (America/Asuncion's months/days can start at
/// 01:00), Swift-side membership on the materialized `Date` loses the
/// stored timestamp's final ~119 ns at a cutoff, and the dashboard's
/// integer-seconds grid broke the engine-equivalence of `upperExclusive`
/// for pre-2001 bounds (covered in the round-2 class's cutoff test).
final class SearchDateReviewRound4Tests: XCTestCase {

    /// Asuncion skipped midnight on 2023-10-01 (DST start): the civil day
    /// and the month both begin at 01:00.
    private var asuncion: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Asuncion")!
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }

    private func date(_ y: Int, _ mo: Int, _ d: Int, _ h: Int = 12, _ mi: Int = 0) -> Date {
        asuncion.date(from: DateComponents(
            year: y, month: mo, day: d, hour: h, minute: mi))!
    }

    func testAsuncionSkipsMidnight_precondition() {
        let oct = asuncion.dateInterval(of: .month, for: date(2023, 10, 15))!
        XCTAssertEqual(asuncion.component(.hour, from: oct.start), 1,
                       "fixture: October 2023 must start at 01:00 in Asuncion")
        let nov = asuncion.dateInterval(of: .month, for: date(2023, 11, 15))!
        XCTAssertEqual(asuncion.component(.hour, from: nov.start), 0)
    }

    /// "in October 2023": month ADDITION carried October's 01:00 start
    /// into November, so a November 1 00:30 message leaked into October's
    /// window. Interval-derived bounds end at November's genuine first
    /// instant.
    func testNamedMonthEndsAtNextMonthsGenuineFirstInstant_acrossSkippedMidnight() throws {
        let named = try XCTUnwrap(ScopedPersonQuery.parseNamedMonth(
            from: "plans in october 2023", now: date(2023, 11, 20),
            calendar: asuncion))
        let oct = asuncion.dateInterval(of: .month, for: date(2023, 10, 15))!
        XCTAssertEqual(named.0.lowerBound, oct.start, "October's true 01:00 start")
        XCTAssertEqual(named.0.upperBound, oct.end, "November's true 00:00 start")
        XCTAssertFalse(named.0.containsHalfOpen(date(2023, 11, 1, 0, 30)),
                       "Nov 1 00:30 belongs to November")
    }

    /// "last month" during October 2023: subtracting a month from
    /// October's 01:00 start landed on Sep 1 01:00, dropping September's
    /// first hour (half past midnight existed in September — no skip
    /// there). And during November, last month must cover October from
    /// its genuine 01:00 start through November's 00:00 start.
    func testLastMonthWindows_acrossSkippedMidnight() throws {
        let (sept, _) = ScopedPersonQuery.parseWindow(
            from: "what did we plan last month", now: date(2023, 10, 15),
            calendar: asuncion)
        let s = try XCTUnwrap(sept)
        XCTAssertTrue(s.containsHalfOpen(date(2023, 9, 1, 0, 30)),
                      "September's first half hour is September")
        let oct = asuncion.dateInterval(of: .month, for: date(2023, 10, 15))!
        XCTAssertEqual(s.upperBound, oct.start)

        let (octR, _) = ScopedPersonQuery.parseWindow(
            from: "what did we plan last month", now: date(2023, 11, 20),
            calendar: asuncion)
        let o = try XCTUnwrap(octR)
        XCTAssertEqual(o.lowerBound, oct.start)
        XCTAssertEqual(o.upperBound, oct.end)
    }

    /// PlanJSON `.yesterday` around the skip: on October 2 the window is
    /// [Oct 1 01:00, Oct 2 00:00); on the skip day itself it is
    /// [Sep 30 00:00, Oct 1 01:00). Both tile exactly with `.today`.
    func testPlanJSONYesterdayTilesAcrossSkippedMidnight() throws {
        let dayAfter = date(2023, 10, 2)
        let y1 = try XCTUnwrap(PlanJSON.TimeWindow.yesterday.toDateRange(
            now: dayAfter, calendar: asuncion))
        XCTAssertEqual(asuncion.component(.hour, from: y1.lowerBound), 1,
                       "the skip day's genuine first instant")
        XCTAssertEqual(y1.upperBound, asuncion.startOfDay(for: dayAfter))

        let skipDay = date(2023, 10, 1)
        let y0 = try XCTUnwrap(PlanJSON.TimeWindow.yesterday.toDateRange(
            now: skipDay, calendar: asuncion))
        XCTAssertEqual(y0.upperBound, asuncion.startOfDay(for: skipDay),
                       "yesterday ends where the 01:00 day begins")
        XCTAssertEqual(asuncion.component(.day, from: y0.lowerBound), 30)

        let lastMo = try XCTUnwrap(PlanJSON.TimeWindow.lastMonth.toDateRange(
            now: date(2023, 11, 20), calendar: asuncion))
        let oct = asuncion.dateInterval(of: .month, for: date(2023, 10, 15))!
        XCTAssertEqual(lastMo.lowerBound, oct.start)
        XCTAssertEqual(lastMo.upperBound, oct.end)
    }

    /// Membership on the STORED timestamp: a row 1 ns before the cutoff
    /// materializes to a `Date` that rounds to the cutoff itself (~119 ns
    /// ulp), so the Date-space check rejected a row every SQL path
    /// included. `isWithinHalfOpen` judges the raw value instead.
    func testMembershipUsesStoredTimestampAtTheCutoff() {
        var la = Calendar(identifier: .gregorian)
        la.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let day = la.dateInterval(
            of: .day, for: la.date(from: DateComponents(year: 2026, month: 4, day: 15))!)!
        let range = day.start...day.end
        let cutoffNS = MessageDate.nanosecondsSinceMacEpoch(from: day.end)

        func result(raw: Int64?, date: Date) -> MessageSearch.Result {
            MessageSearch.Result(
                message: Message(
                    id: 1, guid: "g", date: date, isFromMe: false,
                    chatRowID: 1, senderHandle: nil, chatStyle: 45,
                    chatDisplayName: nil, body: "x", associatedMessageType: 0),
                partnerName: "p", senderName: "s",
                pageCursor: raw.map { MessageSearch.PageCursor(rawDate: $0, rowID: 1) })
        }

        // 1 ns before midnight: Date materialization rounds TO midnight —
        // the raw check must still include it.
        let justBefore = result(raw: cutoffNS - 1,
                                date: MessageDate.date(fromRaw: cutoffNS - 1))
        XCTAssertFalse(range.containsHalfOpen(justBefore.message.date),
                       "sanity: the Date-space check is exactly what loses this row")
        XCTAssertTrue(justBefore.isWithinHalfOpen(range))

        // Exactly midnight stays out.
        XCTAssertFalse(result(raw: cutoffNS,
                              date: MessageDate.date(fromRaw: cutoffNS))
            .isWithinHalfOpen(range))

        // Legacy seconds-format row at the boundary second.
        let cutoffS = Int64(MessageDate.secondsSinceMacEpoch(from: day.end))
        XCTAssertTrue(result(raw: cutoffS - 1,
                             date: MessageDate.date(fromRaw: cutoffS - 1))
            .isWithinHalfOpen(range))
        XCTAssertFalse(result(raw: cutoffS,
                              date: MessageDate.date(fromRaw: cutoffS))
            .isWithinHalfOpen(range))

        // Hand-built rows (nil cursor) fall back to the Date-space check.
        XCTAssertTrue(result(raw: nil, date: day.start).isWithinHalfOpen(range))
        XCTAssertFalse(result(raw: nil, date: day.end).isWithinHalfOpen(range))
    }
}

// MARK: - Review round 5 (codex 2026-12-08 on the round-4 commit)

/// Round-5 findings, all America/Nuuk: the zone skips the LAST hour of the
/// civil day before DST (2024-03-30 is a 23 h day whose 23:00–24:00 never
/// exists), putting the gap on a week boundary when weeks start on Sunday.
/// Period SUBTRACTION from `now` advanced through the gap (keyword "last
/// week" selected the current week), a boundary-adjacent interval probe
/// returned NIL (Ask `last_week` searched all history), and day-ADDITION on
/// a 23:59:59 reference skipped the short day entirely (needle "after").
/// Plus: production retrieval must carry `pageCursor` so half-open
/// membership judges the stored timestamp.
final class SearchDateReviewRound5Tests: XCTestCase {

    private var nuuk: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Nuuk")!
        c.locale = Locale(identifier: "en_US_POSIX")
        c.firstWeekday = 1 // Sunday — the repro configuration
        return c
    }
    private func nuukDate(
        _ y: Int, _ mo: Int, _ d: Int, _ h: Int = 12, _ mi: Int = 0
    ) -> Date {
        nuuk.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
    }

    func testNuukSkipsAnHourOnMarch30_precondition() {
        let day = nuuk.dateInterval(of: .day, for: nuukDate(2024, 3, 30))!
        XCTAssertEqual(day.duration, 82_800,
                       "fixture: 2024-03-30 must be a 23 h day in Nuuk")
    }

    /// Keyword "last week" at Sat 23:30 just before the gap: subtracting a
    /// week from `now` targeted the skipped 23:30 and Foundation advanced
    /// it into the NEXT week, so "last week" returned the current week.
    func testKeywordLastWeekAtGapAdjacentInstant() throws {
        let now = nuukDate(2024, 4, 6, 23, 30)
        guard case .range(let r) = try XCTUnwrap(DateParser.parse(
            "last week", now: now, calendar: nuuk)) else {
            return XCTFail("range expected")
        }
        let thisWeek = nuuk.dateInterval(of: .weekOfYear, for: nuukDate(2024, 4, 3))!
        let prevWeek = nuuk.dateInterval(of: .weekOfYear, for: nuukDate(2024, 3, 27))!
        XCTAssertEqual(r.lowerBound, prevWeek.start,
                       "the PREVIOUS week, not the current one")
        XCTAssertEqual(r.upperBound, thisWeek.start,
                       "previous week ends where this week begins")
        // The sibling producers share the probe pattern — they must at
        // least resolve at the same gap-adjacent instant.
        XCTAssertNotNil(DateParser.parse("last month", now: now, calendar: nuuk))
        XCTAssertNotNil(DateParser.parse("last year", now: now, calendar: nuuk))
        XCTAssertNotNil(DateParser.parse("yesterday", now: now, calendar: nuuk))
    }

    /// Ask `last_week`: the boundary-adjacent probe (`start − 1 s`) made
    /// `dateInterval(of: .weekOfYear)` return NIL for the gap-starting
    /// week, and `resolveDateArg` passed the nil through as an
    /// UNRESTRICTED all-history search.
    func testAskLastWeekNeverSearchesAllHistoryAcrossTheGap() throws {
        for day in [7, 10, 13] {
            let now = nuukDate(2024, 4, day)
            let r = try XCTUnwrap(
                PlanJSON.TimeWindow.lastWeek.toDateRange(now: now, calendar: nuuk),
                "nil here means Ask silently searches all history (April \(day))")
            let thisWeek = nuuk.dateInterval(of: .weekOfYear, for: now)!
            XCTAssertEqual(r.upperBound, thisWeek.start, "tiling (April \(day))")
        }
        let r = try XCTUnwrap(PlanJSON.TimeWindow.lastWeek.toDateRange(
            now: nuukDate(2024, 4, 10), calendar: nuuk))
        XCTAssertEqual(
            r.lowerBound,
            nuuk.dateInterval(of: .weekOfYear, for: nuukDate(2024, 4, 3))!.start,
            "the gap-starting week [Mar 31, Apr 7) is last week, intact"
        )
    }

    /// Needle "after <day>": day-ADDITION on the 23:59:59 endpoint landed
    /// inside the skipped hour and Foundation advanced it past March 30 —
    /// "after 2024-03-29" produced a window starting March 31, silently
    /// excluding a whole valid day.
    func testNeedleAfterDoesNotSkipTheShortDay() {
        // The needle anchors on Calendar.current — pin the process default
        // zone to Nuuk for this test only.
        let saved = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/Nuuk")!
        addTeardownBlock { NSTimeZone.default = saved }

        let query = "how many messages after 2024-03-29"
        let args = NeedleCallValidator.arguments(
            for: NeedleCallValidator.highSignalTool(for: query) ?? "countMessages",
            query: query,
            modelArgs: [:],
            contactNames: [],
            now: nuukDate(2024, 4, 5)
        )
        let window = args["in"]?.asString ?? "(missing)"
        XCTAssertTrue(window.hasPrefix("2024-03-30.."),
                      "the first included day is March 30, the 23 h day — got \(window)")
    }

    /// Production retrieval carries the stored timestamp end-to-end: a row
    /// read back through the direct-chat reader keeps `pageCursor`, so the
    /// half-open membership judges the raw value — a row stored 1 ns
    /// before the cutoff stays in even though its materialized `Date`
    /// rounds TO the cutoff.
    func testDirectChatReaderPreservesRawTimestampMembership() async throws {
        var la = Calendar(identifier: .gregorian)
        la.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let day = la.dateInterval(
            of: .day, for: la.date(from: DateComponents(year: 2026, month: 4, day: 15))!)!
        let range = day.start...day.end
        let cutoffNS = MessageDate.nanosecondsSinceMacEpoch(from: day.end)

        let url = try makeDiagnosticsFixtureDB(rows: [
            (1, cutoffNS - 1, "pizza one ns before midnight"),
            (2, cutoffNS, "pizza exactly midnight"),
        ])
        let db = try ChatDatabase(url: url)
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [])
        let tools = MessageSearchTools(
            instr: MessageSearch(database: db, contacts: contacts),
            fts: nil, indexStore: nil, chatDB: db)

        let rows = try await tools.readMessagesInChats(rowIDs: [1], in: range, limit: 10)
        XCTAssertEqual(rows.map(\.message.id), [1],
                       "SQL keeps the 1 ns-before row and drops exact midnight")
        let row = try XCTUnwrap(rows.first)
        XCTAssertNotNil(row.pageCursor,
                        "the reader must carry the stored timestamp")
        XCTAssertTrue(row.isWithinHalfOpen(range))
        XCTAssertFalse(range.containsHalfOpen(row.message.date),
                       "sanity: Date-space membership is exactly what would lose this row")
    }
}

// MARK: - Review round 6 (codex 2026-12-10 on the round-5 commit)

/// Round-6 findings: the previous-period derivation needed to be
/// calendar-agnostic (a fixed −15 d month probe skipped the Coptic 5-day
/// epagomenal month) and construction-tiled (Foundation's previous-week
/// `end` overlaps the current week's start across Samoa's skipped civil
/// day); the needle's `next week` still used a raw-`now` lookup (nil at a
/// Nuuk gap-adjacent instant → ALL history) and its matcher order +
/// empty-range handling let recognized constraints broaden the search;
/// scoped-person calendar phrases still used coarse rolling lookbacks.
final class SearchDateReviewRound6Tests: XCTestCase {

    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }

    /// The Coptic year ends in a 5-day (6 in leap years) epagomenal month.
    /// "Last month" shortly after it must be THAT month — the fixed-offset
    /// probe (this month's start − 15 d) overshot it into the month before.
    func testPreviousMonthInCopticCalendarIsTheEpagomenalMonth() throws {
        var coptic = Calendar(identifier: .coptic)
        coptic.timeZone = TimeZone(identifier: "UTC")!
        coptic.locale = Locale(identifier: "en_US_POSIX")
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 13, hour: 12))!

        let current = coptic.dateInterval(of: .month, for: coptic.gapProofAnchor(for: now))!
        guard case .range(let r) = try XCTUnwrap(DateParser.parse(
            "last month", now: now, calendar: coptic)) else {
            return XCTFail("range expected")
        }
        XCTAssertEqual(r.upperBound, current.start, "tiling with the current month")
        let days = coptic.dateComponents([.day], from: r.lowerBound, to: r.upperBound).day
        XCTAssertEqual(days, 5,
                       "the IMMEDIATELY preceding Coptic month is 5 days long — got \(String(describing: days))")

        let ask = try XCTUnwrap(PlanJSON.TimeWindow.lastMonth.toDateRange(
            now: now, calendar: coptic))
        XCTAssertEqual(ask.lowerBound, r.lowerBound)
        XCTAssertEqual(ask.upperBound, r.upperBound)
    }

    /// Samoa jumped across the dateline: Dec 30 2011 never happened in
    /// Pacific/Apia. Foundation's previous-week interval `end` OVERLAPS
    /// the current week's start there — the exclusive upper must be the
    /// already-resolved current week's start, by construction.
    func testLastWeekTilesAcrossApiaSkippedCivilDay() throws {
        var apia = Calendar(identifier: .gregorian)
        apia.timeZone = TimeZone(identifier: "Pacific/Apia")!
        apia.locale = Locale(identifier: "en_US_POSIX")
        apia.firstWeekday = 1 // Sunday — the repro configuration
        let now = apia.date(from: DateComponents(year: 2012, month: 1, day: 4, hour: 12))!
        let thisWeek = apia.dateInterval(of: .weekOfYear, for: apia.gapProofAnchor(for: now))!

        guard case .range(let r) = try XCTUnwrap(DateParser.parse(
            "last week", now: now, calendar: apia)) else {
            return XCTFail("range expected")
        }
        XCTAssertEqual(r.upperBound, thisWeek.start,
                       "last week must NOT reach into the current week")
        XCTAssertLessThan(r.lowerBound, r.upperBound)

        let ask = try XCTUnwrap(PlanJSON.TimeWindow.lastWeek.toDateRange(
            now: now, calendar: apia))
        XCTAssertEqual(ask.upperBound, thisWeek.start)
        XCTAssertEqual(ask.lowerBound, r.lowerBound)
    }

    /// "Next week" at the Nuuk gap-adjacent instant: the raw-`now` current
    /// week lookup returned nil and the tool call went out with NO date
    /// argument — an unrestricted search.
    func testNeedleNextWeekResolvesAtGapAdjacentInstant() throws {
        let saved = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/Nuuk")!
        addTeardownBlock { NSTimeZone.default = saved }

        var nuuk = Calendar(identifier: .gregorian)
        nuuk.timeZone = TimeZone(identifier: "America/Nuuk")!
        nuuk.firstWeekday = 1
        let now = nuuk.date(from: DateComponents(
            year: 2024, month: 4, day: 6, hour: 23, minute: 30))!

        let query = "how many messages next week"
        let args = NeedleCallValidator.arguments(
            for: NeedleCallValidator.highSignalTool(for: query) ?? "countMessages",
            query: query, modelArgs: [:], contactNames: [], now: now)
        let window = try XCTUnwrap(args["in"]?.asString,
                                   "next week must produce a date argument")
        XCTAssertTrue(window.hasPrefix("2024-04-07.."),
                      "next week starts Sunday April 7 — got \(window)")
        XCTAssertNotNil(NLAgent.resolveDateArg(args, now: now))
    }

    /// Recognized-but-contradictory needle constraints become EMPTY ranges
    /// at execution, never dropped filters; and "after X until Y" keeps
    /// `after`'s exclusive semantics instead of being consumed by the
    /// generic `X until Y` matcher.
    func testContradictoryAndFutureNeedleRangesResolveEmptyNotUnfiltered() throws {
        let cal = Calendar.current
        let now = cal.date(from: DateComponents(year: 2024, month: 4, day: 6, hour: 12))!

        func window(_ query: String) -> (String, ClosedRange<Date>?) {
            let args = NeedleCallValidator.arguments(
                for: NeedleCallValidator.highSignalTool(for: query) ?? "countMessages",
                query: query, modelArgs: [:], contactNames: [], now: now)
            let s = args["in"]?.asString ?? "(missing)"
            return (s, NLAgent.resolveDateArg(args, now: now))
        }

        // No day is both after Mar 29 AND before Mar 30 — empty, not
        // "reparse half the constraint and search everything after Mar 29".
        let (s1, r1) = window("how many messages after 2024-03-29 and before 2024-03-30")
        let empty1 = try XCTUnwrap(r1, "recognized constraint must reach execution: \(s1)")
        XCTAssertEqual(empty1.lowerBound, empty1.upperBound,
                       "[x, x) matches zero rows — got \(s1)")

        // `after` semantics survive the generic `until` matcher: March 29
        // itself is excluded.
        let (s2, r2) = window("how many messages after 2024-03-29 until 2024-03-31")
        XCTAssertTrue(s2.hasPrefix("2024-03-30.."),
                      "the first included day is March 30 — got \(s2)")
        let included = try XCTUnwrap(r2)
        XCTAssertEqual(
            included.lowerBound,
            cal.date(from: DateComponents(year: 2024, month: 3, day: 30))!,
            "March 29 is excluded"
        )

        // A future-dated "after" is contradictory with `..now` — empty,
        // not an erased filter.
        let (s3, r3) = window("how many messages after 2024-04-12")
        let empty3 = try XCTUnwrap(r3, "recognized constraint must reach execution: \(s3)")
        XCTAssertEqual(empty3.lowerBound, empty3.upperBound, "got \(s3)")
    }

    /// Scoped-person calendar phrases mean CALENDAR periods — "last week"
    /// was a 14-day rolling lookback that included the current week (and
    /// "yesterday" two days, "last year" 730 days).
    func testScopedPersonCalendarPhrasesAreCalendarWindows() throws {
        let cal = Calendar.current // parseWindow's default (round 7: was a constructed Gregorian)
        let now = cal.date(from: DateComponents(year: 2026, month: 4, day: 20, hour: 12))!

        let (lastWeek, label) = ScopedPersonQuery.parseWindow(
            from: "what did I plan with sam last week", now: now)
        XCTAssertEqual(label, "last week")
        let w = try XCTUnwrap(lastWeek)
        let thisWeek = cal.dateInterval(of: .weekOfYear, for: cal.gapProofAnchor(for: now))!
        XCTAssertEqual(w.upperBound, thisWeek.start,
                       "the previous CALENDAR week — not a rolling lookback ending now")

        let (yesterday, yLabel) = ScopedPersonQuery.parseWindow(
            from: "plans with sam yesterday", now: now)
        XCTAssertEqual(yLabel, "yesterday")
        XCTAssertEqual(try XCTUnwrap(yesterday).upperBound, cal.startOfDay(for: now))

        let (lastYear, _) = ScopedPersonQuery.parseWindow(
            from: "trips with sam last year", now: now)
        let thisYear = cal.dateInterval(of: .year, for: cal.gapProofAnchor(for: now))!
        XCTAssertEqual(try XCTUnwrap(lastYear).upperBound, thisYear.start)
    }
}

// MARK: - Codex review round 7 (2026-12-10)

final class SearchDateReviewRound7Tests: XCTestCase {

    private func needleWindow(
        _ query: String, now: Date
    ) -> (serialized: String?, resolved: ClosedRange<Date>?) {
        let args = NeedleCallValidator.arguments(
            for: NeedleCallValidator.highSignalTool(for: query) ?? "countMessages",
            query: query, modelArgs: [:], contactNames: [], now: now)
        return (args["in"]?.asString, NLAgent.resolveDateArg(args, now: now))
    }

    /// EXPLICITLY reversed date pairs are contradictions, not year-inference
    /// problems: `canonicalBounds` nil'd them out, which let the standalone
    /// `after` matcher reparse half of "after 2024-04-05 and before
    /// 2024-03-29" (broadening to `after..now`) and dropped "between
    /// 2024-04-05 and 2024-03-29" entirely (8/8 fixture rows admitted).
    func testReversedExplicitDatePairsResolveEmptyNotBroadened() throws {
        let cal = Calendar.current
        let now = cal.date(from: DateComponents(year: 2024, month: 4, day: 10, hour: 12))!

        let (s1, r1) = needleWindow(
            "how many messages after 2024-04-05 and before 2024-03-29", now: now)
        let empty1 = try XCTUnwrap(r1,
            "recognized constraint must reach execution: \(s1 ?? "(missing)")")
        XCTAssertEqual(empty1.lowerBound, empty1.upperBound,
                       "[x, x) matches zero rows — got \(s1 ?? "(missing)")")

        let (s2, r2) = needleWindow(
            "how many messages between 2024-04-05 and 2024-03-29", now: now)
        let empty2 = try XCTUnwrap(r2,
            "recognized constraint must reach execution: \(s2 ?? "(missing)")")
        XCTAssertEqual(empty2.lowerBound, empty2.upperBound,
                       "[x, x) matches zero rows — got \(s2 ?? "(missing)")")

        // A legitimate year-omitted reversal still gets YEAR INFERENCE,
        // not an empty window ("Dec 20 to Jan 5" means across new year).
        let (s3, r3) = needleWindow(
            "messages between december 20 and january 5", now: now)
        let crossYear = try XCTUnwrap(r3, "got \(s3 ?? "(missing)")")
        XCTAssertLessThan(crossYear.lowerBound, crossYear.upperBound,
                          "year inference must survive — got \(s3 ?? "(missing)")")
    }

    /// "on March 1st" — the ordinal-suffix-stripping regex was double-
    /// escaped inside a raw string (`\\d`, `\\b` matched a literal
    /// backslash), so a valid ordinal date resolved to NIL and the tool
    /// call went out unfiltered.
    func testOrdinalDayResolvesLikeItsPlainForm() throws {
        let cal = Calendar.current
        let now = cal.date(from: DateComponents(year: 2024, month: 4, day: 6, hour: 12))!

        let (sOrdinal, rOrdinal) = needleWindow(
            "who were my top contacts on March 1st", now: now)
        let (sPlain, rPlain) = needleWindow(
            "who were my top contacts on March 1", now: now)
        let ordinal = try XCTUnwrap(rOrdinal,
            "ordinal date must produce a window: \(sOrdinal ?? "(missing)")")
        let plain = try XCTUnwrap(rPlain)
        XCTAssertEqual(sOrdinal, sPlain, "\"March 1st\" IS \"March 1\"")
        XCTAssertEqual(ordinal, plain)
        XCTAssertEqual(ordinal.lowerBound,
                       cal.date(from: DateComponents(year: 2024, month: 3, day: 1))!)
    }

    /// Needle year phrases derive the period in the user's CALENDAR, not
    /// via `component(.year)` arithmetic — that's an ERA year under a
    /// Japanese/Coptic user calendar ("last year" serialized
    /// "5-01-01..5-12-31" and the executor resolved Gregorian AD 5). On a
    /// Gregorian machine the derived windows must match the literal ones.
    func testNeedleYearPhrasesAreCalendarDerived() throws {
        let cal = Calendar.current
        guard cal.identifier == .gregorian else {
            throw XCTSkip("expectations assume a Gregorian current calendar")
        }
        let now = cal.date(from: DateComponents(year: 2024, month: 3, day: 15, hour: 12))!

        let (lastYear, rLast) = needleWindow("how many messages last year", now: now)
        XCTAssertEqual(lastYear, "2023-01-01..2023-12-31")
        let last = try XCTUnwrap(rLast)
        XCTAssertEqual(last.lowerBound,
                       cal.date(from: DateComponents(year: 2023, month: 1, day: 1))!)
        XCTAssertEqual(last.upperBound,
                       cal.date(from: DateComponents(year: 2024, month: 1, day: 1))!,
                       "exclusive upper = this year's first instant (half-open)")

        let (thisYear, rThis) = needleWindow("how many messages this year", now: now)
        XCTAssertEqual(thisYear, "2024-01-01..2024-03-15")
        let this = try XCTUnwrap(rThis)
        XCTAssertEqual(this.lowerBound,
                       cal.date(from: DateComponents(year: 2024, month: 1, day: 1))!)
    }

    /// The rule-based fallback emits CALENDAR operators for calendar
    /// phrases — `last:14d` admitted current-week photos into "photos last
    /// week". The emitted operator must round-trip through the keyword
    /// grammar to DateParser's own window.
    func testRuleFallbackEmitsCalendarOperators() throws {
        let (op, stripped) = RuleBasedQueryBuilder.extractDate(
            from: "photos last week", isFuzzy: false)
        XCTAssertEqual(op, "on:\"last week\"")
        XCTAssertFalse(stripped.lowercased().contains("last week"))

        let (yOp, _) = RuleBasedQueryBuilder.extractDate(
            from: "messages from yesterday", isFuzzy: false)
        XCTAssertEqual(yOp, "on:yesterday")

        // "recently" names no calendar period — stays a rolling lookback.
        let (rOp, _) = RuleBasedQueryBuilder.extractDate(
            from: "photos recently", isFuzzy: false)
        XCTAssertEqual(rOp, "last:30d")

        // bestEffortKeywordQuery is a sibling producer of the same phrases.
        let q = NLAgent.bestEffortKeywordQuery(from: "show me photos from last week")
        XCTAssertTrue(q.contains("on:\"last week\""), "got: \(q)")

        // Round-trip: the emitted operator means DateParser's previous
        // calendar week, excluding every current-week instant.
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.locale = Locale(identifier: "en_US_POSIX")
        let now = cal.date(from: DateComponents(year: 2026, month: 4, day: 20, hour: 12))!
        let parsed = MessageSearch.parseQuery(
            "photos on:\"last week\"", contacts: nil, now: now, calendar: cal)
        let window = try XCTUnwrap(parsed.dateRange)
        guard case .range(let expected)? = DateParser.parse(
            "last week", now: now, calendar: cal) else {
            return XCTFail("range expected")
        }
        XCTAssertEqual(window, expected)
    }

    /// Scoped "today" was missing from the calendar-phrase list: the
    /// window came back NIL labeled "recently" and the direct-chat reader
    /// answered from earlier days.
    func testScopedTodayIsTheCalendarDay() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.locale = Locale(identifier: "en_US_POSIX")
        let now = cal.date(from: DateComponents(year: 2026, month: 4, day: 20, hour: 12))!

        let (window, label) = ScopedPersonQuery.parseWindow(
            from: "what did I plan with Sam today", now: now, calendar: cal)
        XCTAssertEqual(label, "today")
        let day = try XCTUnwrap(window)
        XCTAssertEqual(day.lowerBound, cal.startOfDay(for: now))
        XCTAssertEqual(day.upperBound,
                       cal.dateInterval(of: .day, for: now)!.end,
                       "the WHOLE civil day, half-open at the next midnight")

        // End-to-end: detect() must carry the window, not drop it.
        let question = try XCTUnwrap(ScopedPersonQuery.detect(
            "what did I plan with Sam today", now: now))
        XCTAssertNotNil(question.window, "nil window = unfiltered chat read")
    }

    /// Ask (PlanJSON) and scoped search must resolve phrases with the SAME
    /// calendar the keyword engine uses — the production defaults
    /// constructed a bare Gregorian and lost the user's first-weekday and
    /// calendar-system settings (en_GB keyword "last week" started Sep 2,
    /// Ask said Sep 1).
    func testProductionDefaultsFollowTheUserCalendar() throws {
        let now = Date()
        XCTAssertEqual(PlanJSON.TimeWindow.lastWeek.toDateRange(now: now),
                       PlanJSON.TimeWindow.lastWeek.toDateRange(now: now, calendar: .current))
        XCTAssertEqual(ScopedPersonQuery.parseWindow(from: "with sam last week", now: now).0,
                       ScopedPersonQuery.parseWindow(from: "with sam last week", now: now,
                                                     calendar: .current).0)
        XCTAssertEqual(ScopedPersonQuery.parseNamedMonth(from: "in march", now: now)?.0,
                       ScopedPersonQuery.parseNamedMonth(from: "in march", now: now,
                                                         calendar: .current)?.0)
    }

    /// Pacific/Apia skipped Dec 30 2011 — Foundation's week `end` OVERLAPS
    /// the following week's start, so "this week" and "next week" leaked
    /// the following Sunday (Jan 1). The exclusive cutoff must be the
    /// FOLLOWING period's resolved start.
    func testApiaThisAndNextWeekExcludeTheFollowingSunday() throws {
        var apia = Calendar(identifier: .gregorian)
        apia.timeZone = TimeZone(identifier: "Pacific/Apia")!
        apia.locale = Locale(identifier: "en_US_POSIX")
        apia.firstWeekday = 1 // Sunday — the repro configuration

        // Keyword "this week" from Dec 28: the week is Dec 25–31 (Dec 30
        // never existed); Jan 1 belongs to the FOLLOWING Sunday-start week.
        let dec28 = apia.date(from: DateComponents(year: 2011, month: 12, day: 28, hour: 12))!
        guard case .range(let thisWeek)? = DateParser.parse(
            "this week", now: dec28, calendar: apia) else {
            return XCTFail("range expected")
        }
        let jan1 = apia.date(from: DateComponents(year: 2012, month: 1, day: 1))!
        XCTAssertEqual(thisWeek.upperBound, jan1,
                       "exclusive cutoff = the next week's resolved start")
        XCTAssertFalse(thisWeek.containsHalfOpen(jan1))

        // Needle "next week" from Dec 21: Jan 1 must NOT be the inclusive
        // upper day name. The needle reads Calendar.current — pin the zone.
        guard apia.firstWeekday == Calendar.current.firstWeekday else {
            throw XCTSkip("needle repro needs a Sunday-start current calendar")
        }
        let saved = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "Pacific/Apia")!
        addTeardownBlock { NSTimeZone.default = saved }

        let dec21 = apia.date(from: DateComponents(year: 2011, month: 12, day: 21, hour: 12))!
        let (serialized, resolved) = needleWindow("how many messages next week", now: dec21)
        XCTAssertEqual(serialized, "2011-12-25..2011-12-31",
                       "Dec 31 is the next week's final civil day — Jan 1 is NOT")
        let window = try XCTUnwrap(resolved)
        XCTAssertFalse(window.containsHalfOpen(jan1.addingTimeInterval(3600)),
                       "a Jan 1 message belongs to the week AFTER next")
    }
}

// MARK: - Codex review round 8 (2026-12-10)

final class SearchDateReviewRound8Tests: XCTestCase {

    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }

    private func needleWindow(
        _ query: String, now: Date
    ) -> (serialized: String?, resolved: ClosedRange<Date>?) {
        let args = NeedleCallValidator.arguments(
            for: NeedleCallValidator.highSignalTool(for: query) ?? "countMessages",
            query: query, modelArgs: [:], contactNames: [], now: now)
        return (args["in"]?.asString, NLAgent.resolveDateArg(args, now: now))
    }

    /// P1: literal date digits are GREGORIAN no matter which calendar
    /// system the user selected. Composing them in the user's calendar
    /// read 2024 as an ERA year — Japanese `after:2024-04-05` resolved to
    /// Gregorian 4042, which is past `Date.distantFuture` and CRASHED the
    /// keyword engine's open-range construction.
    func testGregorianLiteralsUnderNonGregorianCalendars() throws {
        var japanese = Calendar(identifier: .japanese)
        japanese.timeZone = TimeZone(identifier: "UTC")!
        japanese.locale = Locale(identifier: "en_US_POSIX")
        var coptic = Calendar(identifier: .coptic)
        coptic.timeZone = TimeZone(identifier: "UTC")!
        coptic.locale = Locale(identifier: "en_US_POSIX")
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!

        guard case .range(let gregDay)? = DateParser.parse(
            "2024-04-05", now: now, calendar: utc) else {
            return XCTFail("range expected")
        }
        for cal in [japanese, coptic] {
            guard case .range(let day)? = DateParser.parse(
                "2024-04-05", now: now, calendar: cal) else {
                return XCTFail("range expected under \(cal.identifier)")
            }
            XCTAssertEqual(day, gregDay,
                           "\(cal.identifier): 2024-04-05 is a GREGORIAN literal")
        }

        // The crash shape: `after:` builds [day.end, distantFuture]. Under
        // the old era-year parse the lower exceeded distantFuture and the
        // ClosedRange precondition trapped.
        let parsed = MessageSearch.parseQuery(
            "pizza after:2024-04-05", contacts: nil, now: now, calendar: japanese)
        let range = try XCTUnwrap(parsed.dateRange)
        XCTAssertEqual(range.lowerBound, gregDay.upperBound,
                       "after: begins at the Gregorian day's exclusive end")

        // Scoped named month under Japanese: Gregorian March 2024.
        let scoped = try XCTUnwrap(ScopedPersonQuery.parseNamedMonth(
            from: "plans with Sam in March 2024", now: now, calendar: japanese))
        XCTAssertEqual(scoped.0.lowerBound,
                       utc.date(from: DateComponents(year: 2024, month: 3, day: 1))!)
        XCTAssertEqual(scoped.0.upperBound,
                       utc.date(from: DateComponents(year: 2024, month: 4, day: 1))!)

        // Year literal under Coptic: Gregorian 2024.
        let year = try XCTUnwrap(DateParser.year(2024, calendar: coptic))
        XCTAssertEqual(year.lowerBound,
                       utc.date(from: DateComponents(year: 2024, month: 1, day: 1))!)
        XCTAssertEqual(year.upperBound,
                       utc.date(from: DateComponents(year: 2025, month: 1, day: 1))!)
    }

    /// Clause order must not break a bounded pair: "before Y and after X"
    /// fell through to the standalone `after` matcher (half the
    /// constraint), and "after A through B" lost after-exclusivity to the
    /// generic connected matcher.
    func testReversedClauseOrderAndThroughKeepBoundedSemantics() throws {
        let cal = Calendar.current
        let now = cal.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!

        let (s1, r1) = needleWindow(
            "how many messages before 2024-03-29 and after 2024-04-05", now: now)
        let empty = try XCTUnwrap(r1, "recognized constraint must execute: \(s1 ?? "nil")")
        XCTAssertEqual(empty.lowerBound, empty.upperBound,
                       "no day is before Mar 29 AND after Apr 5 — got \(s1 ?? "nil")")

        let (s2, r2) = needleWindow(
            "how many messages after 2024-03-29 through 2024-03-31", now: now)
        XCTAssertEqual(s2, "2024-03-30..2024-03-31",
                       "after is exclusive, through keeps the final day")
        let included = try XCTUnwrap(r2)
        XCTAssertEqual(included.lowerBound,
                       cal.date(from: DateComponents(year: 2024, month: 3, day: 30))!)
    }

    /// "Sept" parses (the needle grammar accepted it, `monthIndex`
    /// rejected it — the recognized endpoint vanished and the query ran
    /// unfiltered), and an endpoint that genuinely cannot resolve becomes
    /// an EMPTY window rather than a half-reparsed or dropped constraint.
    func testSeptAbbreviationAndUnresolvableEndpoints() throws {
        let cal = Calendar.current
        let now = cal.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!

        let (sept, rSept) = needleWindow("top contacts on Sept 1st", now: now)
        let (september, rSeptember) = needleWindow("top contacts on September 1", now: now)
        XCTAssertEqual(sept, september, "\"Sept 1st\" IS \"September 1\"")
        XCTAssertEqual(try XCTUnwrap(rSept), try XCTUnwrap(rSeptember))

        // A recognized bounded pair with one unresolvable endpoint must
        // NOT discard just that endpoint.
        let (s2, r2) = needleWindow(
            "messages after 2024-03-01 and before Sept 1st", now: now)
        XCTAssertEqual(s2, "2024-03-02..2024-08-31")
        XCTAssertNotNil(r2)

        // "February 31" matches the date-shaped grammar but is no date —
        // EMPTY, not an unfiltered query.
        let (s3, r3) = needleWindow("messages on February 31", now: now)
        let empty = try XCTUnwrap(r3, "recognized shape must execute: \(s3 ?? "nil")")
        XCTAssertEqual(empty.lowerBound, empty.upperBound)
    }

    /// A two-digit US year is an explicit year: "between 12/20/21 and 1/5"
    /// used to infer 2023 for the lower and resolve the upper in 2024.
    func testTwoDigitExplicitYearGuidesTheOtherEndpoint() throws {
        let cal = Calendar.current
        let now = cal.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!
        let (s, r) = needleWindow("messages between 12/20/21 and 1/5", now: now)
        XCTAssertEqual(s, "2021-12-20..2022-01-05")
        let window = try XCTUnwrap(r)
        XCTAssertEqual(window.lowerBound,
                       cal.date(from: DateComponents(year: 2021, month: 12, day: 20))!)
    }

    /// Invalid wire dates must not execute as something else: Feb 31 was
    /// silently normalized to March 2 by the lenient composer, and a
    /// malformed endpoint resolved to NIL — which every caller treats as
    /// "no date filter".
    func testInvalidWireDatesResolveEmptyNotNormalizedOrDropped() throws {
        let now = Date()
        func assertEmpty(_ value: String) throws {
            let r = try XCTUnwrap(
                NLAgent.resolveDateArg(["in": .string(value)], now: now),
                "nonempty invalid `in` must reach execution: \(value)")
            XCTAssertEqual(r.lowerBound, r.upperBound, "zero rows for \(value)")
        }
        try assertEmpty("2024-03-01..2024-02-31")
        try assertEmpty("2024-03-01..bad")
        try assertEmpty("2024-02-31")
        try assertEmpty("garbage_window")
        XCTAssertNil(NLAgent.resolveDateArg(["in": .string("all_time")], now: now))
        XCTAssertNil(NLAgent.resolveDateArg(["in": .string("")], now: now))
        XCTAssertNil(NLAgent.resolveDateArg([:], now: now))
    }

    /// friends_made_since must keep recognized constraints: "last week"
    /// fell to the START OF THE YEAR, and a contradictory pair kept its
    /// first half as the cutoff.
    func testFriendsSinceKeepsRecognizedWindows() throws {
        let cal = Calendar.current
        let now = cal.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!

        let lastWeek = NeedleCallValidator.arguments(
            for: "friends_made_since",
            query: "who did I meet last week", modelArgs: [:], contactNames: [], now: now)
        let expected = try XCTUnwrap(DateParser.previousWeek(now: now, calendar: cal))
        let since = try XCTUnwrap(lastWeek["since"]?.asString)
        let sinceDay = try XCTUnwrap(NLAgent.localDayStart(since))
        XCTAssertEqual(sinceDay, expected.lowerBound,
                       "the cutoff is LAST WEEK's start, not January 1")

        let reversed = NeedleCallValidator.arguments(
            for: "friends_made_since",
            query: "new friends between 2024-04-05 and 2024-03-29",
            modelArgs: [:], contactNames: [], now: now)
        XCTAssertNil(reversed["since"],
                     "a contradictory window must not donate half a cutoff")
        let window = try XCTUnwrap(NLAgent.resolveDateArg(reversed, now: now))
        XCTAssertEqual(window.lowerBound, window.upperBound,
                       "the contradiction reaches execution as EMPTY")
    }

    /// The "See all in keyword search" escalation reproduces the date
    /// window — the saved query used to drop it and search all history.
    func testSeeAllQueryCarriesTheDateWindow() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.locale = Locale(identifier: "en_US_POSIX")
        let now = cal.date(from: DateComponents(year: 2026, month: 4, day: 20, hour: 12))!

        // Day-aligned windows reproduce EXACTLY through the keyword grammar.
        let lastWeek = try XCTUnwrap(DateParser.previousWeek(now: now, calendar: cal))
        let ops = try XCTUnwrap(DateParser.keywordDateOperators(
            reproducing: lastWeek, calendar: cal))
        let parsed = MessageSearch.parseQuery(
            "type:image \(ops)", contacts: nil, now: now, calendar: cal)
        XCTAssertEqual(try XCTUnwrap(parsed.dateRange), lastWeek,
                       "ops \(ops) must reproduce the window")

        // Mid-day (rolling) windows widen OUTWARD only.
        let rolling = cal.date(byAdding: .day, value: -7, to: now)!...now
        let rollingOps = try XCTUnwrap(DateParser.keywordDateOperators(
            reproducing: rolling, calendar: cal))
        let rollingParsed = MessageSearch.parseQuery(
            "x \(rollingOps)", contacts: nil, now: now, calendar: cal)
        let widened = try XCTUnwrap(rollingParsed.dateRange)
        XCTAssertLessThanOrEqual(widened.lowerBound, rolling.lowerBound)
        XCTAssertGreaterThanOrEqual(widened.upperBound, rolling.upperBound)

        // The needle escalation composes base + ops.
        let seeAll = NeedleCallValidator.seeAllKeywordQuery(
            base: "type:image", args: ["in": .string("last_week")], now: now)
        XCTAssertTrue(seeAll.hasPrefix("type:image after:"),
                      "got \(seeAll)")
        XCTAssertTrue(seeAll.contains("before:"), "got \(seeAll)")
        XCTAssertEqual(
            NeedleCallValidator.seeAllKeywordQuery(
                base: "rent", args: [:], now: now),
            "rent", "no window — base query unchanged")
    }

    /// Scoped questions keep explicit single days and "next week" — these
    /// returned nil windows labeled "recently", and "on March 1st"
    /// returned the whole month.
    func testScopedExplicitDayAndNextPeriodWindows() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.locale = Locale(identifier: "en_US_POSIX")
        let now = cal.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!

        let (isoWindow, isoLabel) = ScopedPersonQuery.parseWindow(
            from: "what did I plan with Sam on 2024-04-05", now: now, calendar: cal)
        XCTAssertEqual(isoLabel, "on 2024-04-05")
        let isoDay = try XCTUnwrap(isoWindow)
        XCTAssertEqual(isoDay.lowerBound,
                       cal.date(from: DateComponents(year: 2024, month: 4, day: 5))!)
        XCTAssertEqual(isoDay.upperBound,
                       cal.date(from: DateComponents(year: 2024, month: 4, day: 6))!)

        let (dayWindow, dayLabel) = ScopedPersonQuery.parseWindow(
            from: "what did I plan with Sam on March 1st", now: now, calendar: cal)
        XCTAssertTrue(dayLabel.lowercased().contains("march 1"), "got \(dayLabel)")
        let day = try XCTUnwrap(dayWindow)
        XCTAssertEqual(day.lowerBound,
                       cal.date(from: DateComponents(year: 2024, month: 3, day: 1))!)
        XCTAssertEqual(day.upperBound,
                       cal.date(from: DateComponents(year: 2024, month: 3, day: 2))!,
                       "March 1st is a DAY, not the month of March")

        let (nextWindow, nextLabel) = ScopedPersonQuery.parseWindow(
            from: "what do I have planned with Sam next week", now: now, calendar: cal)
        XCTAssertEqual(nextLabel, "next week")
        XCTAssertEqual(try XCTUnwrap(nextWindow),
                       try XCTUnwrap(DateParser.nextPeriod(
                           of: .weekOfYear, now: now, calendar: cal)))
    }

    /// Apia, FRIDAY-start weeks: the week that should begin on the skipped
    /// Friday (Dec 30 2011 never existed) begins Saturday Dec 31 —
    /// Foundation returns the PRECEDING week for a Dec-31 reference, an
    /// interval that doesn't even contain it. currentPeriod walks forward;
    /// previousPeriod tiles against the walked current.
    func testApiaFridayStartWeekContainsNow() throws {
        var apia = Calendar(identifier: .gregorian)
        apia.timeZone = TimeZone(identifier: "Pacific/Apia")!
        apia.locale = Locale(identifier: "en_US_POSIX")
        apia.firstWeekday = 6 // Friday — the repro configuration
        let now = apia.date(from: DateComponents(year: 2011, month: 12, day: 31, hour: 12))!

        let current = try XCTUnwrap(DateParser.currentPeriod(
            of: .weekOfYear, now: now, calendar: apia))
        XCTAssertTrue(current.containsHalfOpen(now),
                      "the current week must contain now — got \(current)")
        XCTAssertEqual(current.lowerBound,
                       apia.date(from: DateComponents(year: 2011, month: 12, day: 31))!,
                       "the week missing its Friday begins Saturday Dec 31")

        let previous = try XCTUnwrap(DateParser.previousWeek(now: now, calendar: apia))
        XCTAssertEqual(previous.upperBound, current.lowerBound,
                       "last week tiles against the WALKED current week")
        XCTAssertTrue(previous.containsHalfOpen(
            apia.date(from: DateComponents(year: 2011, month: 12, day: 28))!))
    }

    /// The best-effort fallback strips the date phrase from the body and
    /// knows "recently" — "photos last week" produced free text
    /// "photos last", requiring the word "last" to co-occur.
    func testBestEffortFallbackStripsDatePhrases() {
        let q = NLAgent.bestEffortKeywordQuery(from: "show me photos from last week")
        XCTAssertTrue(q.contains("on:\"last week\""), "got \(q)")
        XCTAssertFalse(
            q.replacingOccurrences(of: "on:\"last week\"", with: "")
                .lowercased().contains("last"),
            "the phrase must not survive as free text — got \(q)")
        XCTAssertTrue(q.contains("photos"), "got \(q)")

        let recent = NLAgent.bestEffortKeywordQuery(from: "photos recently")
        XCTAssertTrue(recent.contains("last:30d"), "got \(recent)")
        XCTAssertFalse(recent.lowercased().contains("recently"), "got \(recent)")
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
