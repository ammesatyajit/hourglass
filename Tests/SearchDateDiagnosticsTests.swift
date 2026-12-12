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

    /// `on:` with NO value is a RECOGNIZED date constraint that cannot be
    /// read — unsatisfiable, like any unparseable value. The old "harmless
    /// no-op" doctrine ran `rent on:""` across all history (codex round-9
    /// P2, 2026-12-11). People/chat operators keep the graceful no-op.
    func testEmptyDateValueIsUnsatisfiable() {
        let p = parse("pizza on:")
        XCTAssertEqual(p.invalidDateTokens.count, 1)
        XCTAssertTrue(p.dateConstraintIsEmpty)
        XCTAssertNil(p.dateRange)
        XCTAssertFalse(parse("pizza from:").dateConstraintIsEmpty,
                       "people operators stay graceful no-ops")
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
        // Gregorian digits with the user's zone — composing the fixture via
        // the raw process calendar read 2024 as an ERA year under a
        // Japanese/Coptic process calendar, so the EXPECTATION (not the
        // code) was wrong (codex round-9 P3, 2026-12-11).
        let cal = DateParser.gregorian(matching: .current)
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
        // Gregorian digits with the user's zone — composing the fixture via
        // the raw process calendar read 2024 as an ERA year under a
        // Japanese/Coptic process calendar, so the EXPECTATION (not the
        // code) was wrong (codex round-9 P3, 2026-12-11).
        let cal = DateParser.gregorian(matching: .current)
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
        // Gregorian digits with the user's zone — composing the fixture via
        // the raw process calendar read 2024 as an ERA year under a
        // Japanese/Coptic process calendar, so the EXPECTATION (not the
        // code) was wrong (codex round-9 P3, 2026-12-11).
        let cal = DateParser.gregorian(matching: .current)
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
        // Gregorian digits with the user's zone — composing the fixture via
        // the raw process calendar read 2024 as an ERA year under a
        // Japanese/Coptic process calendar, so the EXPECTATION (not the
        // code) was wrong (codex round-9 P3, 2026-12-11).
        let cal = DateParser.gregorian(matching: .current)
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

        // The needle escalation composes query + scope + ops.
        let seeAll = NeedleCallValidator.seeAllKeywordQuery(
            args: ["query": .string("type:image"), "in": .string("last_week")],
            userQuery: "how many photos last week", now: now)
        XCTAssertTrue(seeAll.hasPrefix("type:image after:"),
                      "got \(seeAll)")
        XCTAssertTrue(seeAll.contains("before:"), "got \(seeAll)")
        XCTAssertEqual(
            NeedleCallValidator.seeAllKeywordQuery(
                args: ["query": .string("rent")], userQuery: "rent money", now: now),
            "rent", "no window — the query arg stands alone")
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

// MARK: - Codex review round 9 (2026-12-11)

/// Pins for the round-8 review findings: window upper bounds that reach the
/// friends aggregate, scoped queries that honor their enclosing operator,
/// comma/through clause pairs, "recently", strict wire timestamps, 19xx
/// literal years, scope-preserving escalations, and orphan-aware PREVIOUS
/// periods.
final class SearchDateReviewRound9Tests: XCTestCase {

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

    /// P3: "last week" asked on the first day AFTER an orphan week must be
    /// the orphan week itself — the raw interval lookup for the PREVIOUS
    /// period returned the week BEFORE the orphan, spanning two weeks.
    /// Pacific/Apia skipped Friday Dec 30 2011; with Friday-start weeks the
    /// week nominally starting Dec 30 resolves for NO probe day, so
    /// [Dec 31, Jan 6) exists only as the tiled orphan.
    func testPreviousWeekAfterApiaOrphanWeekIsTheOrphan() throws {
        var apia = Calendar(identifier: .gregorian)
        apia.timeZone = TimeZone(identifier: "Pacific/Apia")!
        apia.locale = Locale(identifier: "en_US_POSIX")
        apia.firstWeekday = 6 // Friday

        let jan6 = apia.date(from: DateComponents(year: 2012, month: 1, day: 6, hour: 12))!
        let current = try XCTUnwrap(DateParser.currentPeriod(
            of: .weekOfYear, now: jan6, calendar: apia))
        XCTAssertEqual(current.lowerBound,
                       apia.date(from: DateComponents(year: 2012, month: 1, day: 6))!)

        let previous = try XCTUnwrap(DateParser.previousPeriod(
            of: .weekOfYear, now: jan6, calendar: apia))
        XCTAssertEqual(previous.lowerBound,
                       apia.date(from: DateComponents(year: 2011, month: 12, day: 31))!,
                       "previous week is the ORPHAN [Dec 31, Jan 6), not Dec 23's week")
        XCTAssertEqual(previous.upperBound, current.lowerBound, "tiling")

        // PlanJSON's this_week asked INSIDE the orphan week starts at the
        // orphan's tiled lower, not the stale preceding week's start.
        let jan2 = apia.date(from: DateComponents(year: 2012, month: 1, day: 2, hour: 12))!
        let thisWeek = try XCTUnwrap(PlanJSON.TimeWindow.thisWeek.toDateRange(
            now: jan2, calendar: apia))
        XCTAssertEqual(thisWeek.lowerBound,
                       apia.date(from: DateComponents(year: 2011, month: 12, day: 31))!)
        XCTAssertEqual(thisWeek.upperBound, jan2)
    }

    /// P2: a comma between the clauses of a bounded pair reopened the
    /// broadening bug ("before X, and after Y" dropped a bound), and
    /// "through X and after Y" lost its upper because the reversed pattern
    /// knew only before|until.
    func testBoundedPairsSurviveCommasAndReversedThrough() {
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!

        let forward = needleWindow(
            "messages after 2024-03-29, and before 2024-04-05", now: now)
        XCTAssertEqual(forward.serialized, "2024-03-30..2024-04-04")

        let reversed = needleWindow(
            "messages before 2024-04-05, and after 2024-03-29", now: now)
        XCTAssertEqual(reversed.serialized, "2024-03-30..2024-04-04")

        let throughReversed = needleWindow(
            "messages through 2024-03-29 and after 2024-03-20", now: now)
        XCTAssertEqual(throughReversed.serialized, "2024-03-21..2024-03-29",
                       "'through' opens a reversed pair; its bound is inclusive")
    }

    /// P2: "recently" is a recognized constraint — a rolling 30-day window,
    /// as on the rule-based and best-effort paths — not a dropped filter.
    /// Rolling windows are exact instants; fractional seconds survive the
    /// wire (round-8 P3: whole-second truncation moved both bounds).
    func testNeedleRecentlyIsRollingThirtyDays() throws {
        let whole = utc.date(from: DateComponents(
            year: 2024, month: 9, day: 18, hour: 21, minute: 30))!
        let now = whole.addingTimeInterval(0.75)

        let (serialized, resolved) = needleWindow("who did I text recently", now: now)
        let s = try XCTUnwrap(serialized, "recently must produce a window")
        XCTAssertTrue(s.contains("T"), "rolling → instants, got \(s)")
        XCTAssertTrue(s.contains(".750Z"), "fractional seconds survive, got \(s)")

        let window = try XCTUnwrap(resolved)
        XCTAssertEqual(window.upperBound, now)
        XCTAssertEqual(window.lowerBound,
                       Calendar.current.date(byAdding: .day, value: -30, to: now)!)
    }

    /// P2: malformed timestamped bounds must not execute as something the
    /// model never said. The lenient parsers normalized "2024-02-31T…" to
    /// March 2 and accepted the date PREFIX of "2024-03-30Tgarbage"; both
    /// now fail strict validation and the recognized-but-unresolvable `in`
    /// becomes the EMPTY window.
    func testMalformedTimestampedBoundsResolveEmpty() throws {
        XCTAssertFalse(NLAgent.isStrictISO8601Timestamp("2024-02-31T12:00:00Z"))
        XCTAssertFalse(NLAgent.isStrictISO8601Timestamp("2024-03-30Tgarbage"))
        XCTAssertFalse(NLAgent.isStrictISO8601Timestamp("2024-03-30T24:00:00Z"))
        XCTAssertTrue(NLAgent.isStrictISO8601Timestamp("2024-03-30T12:00:00Z"))
        XCTAssertTrue(NLAgent.isStrictISO8601Timestamp("2024-03-30T12:00:00.500+05:30"))

        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!
        for bad in ["2024-03-01..2024-02-31T12:00:00Z",
                    "2024-03-01..2024-03-30Tgarbage",
                    "2024-02-31T12:00:00Z..2024-03-05"] {
            let r = try XCTUnwrap(
                NLAgent.resolveDateArg(["in": .string(bad)], now: now),
                "recognized-but-invalid must not vanish: \(bad)")
            XCTAssertEqual(r.lowerBound, r.upperBound, "EMPTY, not broadened: \(bad)")
        }
    }

    /// P2: explicit 19xx years are honored — "on 6/12/1999" silently became
    /// the CURRENT year when every year grammar demanded 20\d{2}.
    func testNineteenHundredsLiteralYears() throws {
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!

        XCTAssertEqual(needleWindow("messages on 6/12/1999", now: now).serialized,
                       "1999-06-12..1999-06-12")
        XCTAssertEqual(needleWindow("messages on june 12, 1999", now: now).serialized,
                       "1999-06-12..1999-06-12")
        XCTAssertEqual(needleWindow("messages in 1999", now: now).serialized,
                       "1999-01-01..1999-12-31")

        // Scoped named-day with a 19xx year resolves that day, not 2024's.
        let (window, label) = ScopedPersonQuery.parseWindow(
            from: "dinner with sam on june 12, 1999", now: now)
        guard case .range(let day)? = DateParser.parse(
            "june 12 1999", now: now, calendar: Calendar.current) else {
            return XCTFail("reference parse failed")
        }
        XCTAssertEqual(window, day, "label: \(label)")
    }

    /// P2: the scoped parser honors the ENCLOSING operator by delegating to
    /// the needle's one explicit-window parser — it used to grab the bare
    /// date out of "after 2024-03-29" and read March 29 ITSELF, and
    /// "between A and B" kept only its first date.
    func testScopedWindowsHonorEnclosingOperators() throws {
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!
        let cal = Calendar.current // the bridge resolves via resolveDateArg

        guard case .range(let mar29)? = DateParser.parse(
            "2024-03-29", now: now, calendar: cal) else {
            return XCTFail("reference parse failed")
        }
        let (after, afterLabel) = ScopedPersonQuery.parseWindow(
            from: "what did we discuss after 2024-03-29 with sam", now: now)
        let afterWindow = try XCTUnwrap(after, "label: \(afterLabel)")
        XCTAssertEqual(afterWindow.lowerBound, mar29.upperBound,
                       "'after' EXCLUDES the named day — got \(afterLabel)")
        XCTAssertGreaterThan(afterWindow.upperBound, afterWindow.lowerBound)

        guard case .range(let apr5)? = DateParser.parse(
            "2024-04-05", now: now, calendar: cal) else {
            return XCTFail("reference parse failed")
        }
        let (between, betweenLabel) = ScopedPersonQuery.parseWindow(
            from: "plans with sam between 2024-03-29 and 2024-04-05", now: now)
        let betweenWindow = try XCTUnwrap(between, "label: \(betweenLabel)")
        XCTAssertEqual(betweenWindow.lowerBound, mar29.lowerBound)
        XCTAssertEqual(betweenWindow.upperBound, apr5.upperBound,
                       "'between' keeps BOTH dates — got \(betweenLabel)")
    }

    /// P2: a matched-but-INVALID scoped date is the EMPTY window — "on
    /// February 31" fell through to the WHOLE month and "on 2024-02-31"
    /// produced a windowless "recently".
    func testScopedInvalidDatesAreEmptyNotBroadened() throws {
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!

        for query in ["dinner with sam on february 31",
                      "dinner with sam on 2024-02-31"] {
            let (window, label) = ScopedPersonQuery.parseWindow(from: query, now: now)
            let w = try XCTUnwrap(window, "recognized constraint must not vanish: \(query)")
            XCTAssertEqual(w.lowerBound, w.upperBound, "EMPTY: \(query)")
            XCTAssertEqual(label, "in an empty date window")
        }
    }

    /// P2: the "See all in keyword search" escalation preserves the
    /// conversation SCOPE — a read_conversation outcome saved the raw user
    /// question and searched every chat for text that matched nothing.
    func testSeeAllEscalationCarriesConversationScope() {
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!
        let q = NeedleCallValidator.seeAllKeywordQuery(
            args: ["with": .string("Sam Rivera"),
                   "in": .string("last_week"),
                   "limit": .int(80)],
            userQuery: "what did sam and i talk about last week",
            now: now)
        // `in:` (the 1:1 conversation), not `with:` — round 10 narrowed the
        // escalation to the same direct chat `readMessages` resolved (codex
        // round-9 P2, 2026-12-11).
        XCTAssertTrue(q.contains("in:\"Sam Rivera\""), "got \(q)")
        XCTAssertTrue(q.contains("after:") && q.contains("before:"), "got \(q)")
        XCTAssertFalse(q.contains("talk about"),
                       "the raw question is not the query — got \(q)")

        // Nothing resolvable → the user's words remain the fallback.
        XCTAssertEqual(
            NeedleCallValidator.seeAllKeywordQuery(
                args: [:], userQuery: "rent money", now: now),
            "rent money")
    }

    /// P2: date spans must not leak into the body-text argument — "on March
    /// 1st" put "1st" into `query`, so counts and escalations required the
    /// literal token "1st" in message text.
    func testOrdinalDateSpansStayOutOfBodyQuery() {
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!
        let args = NeedleCallValidator.arguments(
            for: "search_messages",
            query: "what did sam say about dinner on march 1st",
            modelArgs: [:], contactNames: ["Sam Rivera"], now: now)
        XCTAssertNotNil(args["in"], "the date span is recognized")
        if let body = args["query"]?.asString {
            XCTAssertFalse(body.lowercased().contains("1st"),
                           "ordinal leaked into body text: \(body)")
            XCTAssertFalse(body.lowercased().contains("march"),
                           "month name leaked into body text: \(body)")
        }
    }

    /// P3: model-facing dates are Gregorian digits (the forced-final prompt
    /// and observation timestamps still used the process calendar), and the
    /// best-effort phrase strip is word-bounded ("photos last weekend"
    /// became body text "photos end").
    func testGregorianPromptsAndWordBoundedPhraseStrip() {
        let d = utc.date(from: DateComponents(year: 2024, month: 4, day: 5, hour: 12))!
        XCTAssertTrue(NLAgent.formatDateTime(d).contains("2024"),
                      "got \(NLAgent.formatDateTime(d))")
        let prompt = NLAgent.buildForcedFinalAnswerPrompt(
            question: "q", now: d, scratchpad: "s", reason: "r")
        XCTAssertTrue(prompt.contains("Today's date: 2024-"), "got \(prompt.prefix(40))")

        let weekend = NLAgent.bestEffortKeywordQuery(from: "photos last weekend")
        XCTAssertNil(weekend.range(of: #"\bend\b"#, options: .regularExpression),
                     "'last week' must not bite into 'weekend' — got \(weekend)")
        let week = NLAgent.bestEffortKeywordQuery(from: "photos last week")
        XCTAssertTrue(week.contains("last week"), "got \(week)")
        XCTAssertNil(week.range(of: #"\bend\b"#, options: .regularExpression))
    }
}

// MARK: - Codex review round 10 (2026-12-11)

private struct Round10InertRuntime: LLMRuntime {
    func respond(systemPrompt: String, userPrompt: String, maxTokens: Int) async throws -> String { "" }
    var isReady: Bool { get async { false } }
    var modelLabel: String { "inert" }
}

/// Captures the bounds the friends aggregate actually receives.
private final class Round10FriendsSpyTools: NLAgentTools, @unchecked Sendable {
    var captured: [(cutoff: Date, nanos: Int64?, until: Date?)] = []
    var capturedUntilNanos: [Int64?] = []
    func friendsMadeSince(
        _ cutoff: Date, cutoffNanos: Int64?, until: Date?, untilNanos: Int64?,
        minAfter: Int, minAfterShare: Double,
        maxBefore: Int, limit: Int
    ) async throws -> [NewFriend] {
        captured.append((cutoff, cutoffNanos, until))
        capturedUntilNanos.append(untilNanos)
        return []
    }
    func search(
        query: String, dateRange: ClosedRange<Date>?, limit: Int?,
        order: MessageSearch.SortOrder
    ) async throws -> [MessageSearch.Result] { [] }
    func oldestMatching(query: String) async throws -> MessageSearch.Result? { nil }
    func context(forGUID: String, before: Int, after: Int) async throws -> [MessageSearch.Result] { [] }
}

/// Pins for the round-9 review findings: zone-honest strict timestamps,
/// full wire precision, EXACT keyword reproduction, year-grammar edges,
/// "but" connectors, constraint intersection, body text vs date spans,
/// empty operator values, scoped operator precedence, and the friends
/// executor's bounded window.
final class SearchDateReviewRound10Tests: XCTestCase {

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

    /// P2: strict timestamps validate in the timestamp's OWN fixed-offset
    /// zone (Pacific/Apia skipped Dec 30 2011 as a LOCAL day — the UTC
    /// instant is real), and the offset is a real offset ("+05:99" was
    /// accepted and silently normalized).
    func testStrictTimestampsValidateInTheirOwnZone() throws {
        let parsed = try XCTUnwrap(
            DateParser.parseStrictTimestamp("2011-12-30T12:00:00Z"),
            "a real UTC instant must parse regardless of the process zone")
        XCTAssertEqual(parsed,
                       utc.date(from: DateComponents(year: 2011, month: 12, day: 30, hour: 12))!)

        XCTAssertNil(DateParser.parseStrictTimestamp("2024-03-30T12:00:00+05:99"),
                     "offset minutes must be real")
        XCTAssertNil(DateParser.parseStrictTimestamp("2024-03-30T12:00:00+15:00"),
                     "offset hours are bounded")
        let offset = try XCTUnwrap(DateParser.parseStrictTimestamp("2024-03-30T12:00:00+05:30"))
        XCTAssertEqual(offset,
                       utc.date(from: DateComponents(year: 2024, month: 3, day: 30, hour: 6, minute: 30))!)

        // A malformed-offset bound is a RECOGNIZED constraint → EMPTY.
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!
        let r = try XCTUnwrap(NLAgent.resolveDateArg(
            ["in": .string("2024-03-01..2024-03-30T12:00:00+05:99")], now: now))
        XCTAssertEqual(r.lowerBound, r.upperBound)
    }

    /// P2: rolling bounds survive the wire at full precision — millisecond
    /// truncation moved a microsecond bound and changed membership at both
    /// edges.
    func testInstantWirePrecisionSurvivesMicroseconds() throws {
        let whole = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!
        let now = whole.addingTimeInterval(0.123456)

        // Round 11 superseded the shortest-round-trip pin: execution reads
        // the decimal DIRECTIONALLY, so the wire form must be the EXACT
        // decimal of the instant — floor, ceiling, and nearest all land on
        // the serialized Date, in both directions.
        let s = DateParser.instantName(now)
        let ts = try XCTUnwrap(DateParser.parseStrictTimestampBounds(s))
        XCTAssertEqual(ts.nearest, now, "wire round trip is exact")
        XCTAssertEqual(ts.floor, now, "no directional drift on reparse")
        XCTAssertEqual(ts.ceil, now, "no directional drift on reparse")
        XCTAssertEqual(DateParser.instantName(whole), "2024-09-18T12:00:00Z",
                       "whole seconds stay compact")

        let (_, resolved) = needleWindow("messages from the past 7 days", now: now)
        let window = try XCTUnwrap(resolved)
        XCTAssertEqual(window.upperBound, now, "the generated window must not move on the wire")
        XCTAssertEqual(window.lowerBound,
                       Calendar.current.date(byAdding: .day, value: -7, to: now))
    }

    /// P2: `keywordDateOperators` reproduces mid-day bounds EXACTLY via
    /// timestamped operators — outward day-widening admitted rows outside
    /// the requested window (round 8 had flagged the inward cut; neither
    /// direction is right).
    func testKeywordOperatorsReproduceMidDayBoundsExactly() throws {
        let cal = utc
        let now = cal.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!
        let rolling = cal.date(byAdding: .day, value: -7, to: now)!...now
        let ops = try XCTUnwrap(DateParser.keywordDateOperators(
            reproducing: rolling, calendar: cal))
        XCTAssertTrue(ops.contains("after:2024-09-11T12:00:00Z"), "got \(ops)")
        XCTAssertTrue(ops.contains("before:2024-09-18T12:00:00Z"), "got \(ops)")
        let parsed = MessageSearch.parseQuery("x \(ops)", contacts: nil, now: now, calendar: cal)
        XCTAssertEqual(parsed.dateRange, rolling, "EXACT reproduction — got \(ops)")

        // Day-aligned windows keep the readable day-name forms.
        let dayAligned = try XCTUnwrap(DateParser.previousWeek(now: now, calendar: cal))
        let dayOps = try XCTUnwrap(DateParser.keywordDateOperators(
            reproducing: dayAligned, calendar: cal))
        XCTAssertFalse(dayOps.contains("T"), "day-aligned stays day-named — got \(dayOps)")
        XCTAssertEqual(MessageSearch.parseQuery(
            "x \(dayOps)", contacts: nil, now: now, calendar: cal).dateRange, dayAligned)
    }

    /// P2: year-grammar edges — "1900" is a YEAR (the strict `> 1900` band
    /// made it a 1900-DAY lookback), "before 1999" is a valid open range
    /// (the 2001 reference-epoch floor made it reversed/empty), and
    /// "2024-2-31" is a recognized-but-invalid DATE (the bare-year
    /// alternative consumed its prefix and searched all of 2024).
    func testYearGrammarEdges() throws {
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!

        guard case .range(let y1900)? = DateParser.parse("1900", now: now, calendar: utc) else {
            return XCTFail("1900 is a YEAR, not a count of days")
        }
        XCTAssertEqual(y1900.lowerBound,
                       utc.date(from: DateComponents(year: 1900, month: 1, day: 1))!)
        XCTAssertEqual(needleWindow("messages in 1900", now: now).serialized,
                       "1900-01-01..1900-12-31")

        let (before1999, r) = needleWindow("messages before 1999", now: now)
        XCTAssertEqual(before1999, "0001-01-01..1998-12-31")
        let window = try XCTUnwrap(r)
        XCTAssertLessThan(window.lowerBound, window.upperBound,
                          "a valid request, not a reversed/empty range")

        let (s2, invalid) = needleWindow("how many photos on 2024-2-31", now: now)
        let empty = try XCTUnwrap(invalid, "got \(s2 ?? "nil")")
        XCTAssertEqual(empty.lowerBound, empty.upperBound,
                       "'2024-2-31' is no date — and not all of 2024: \(s2 ?? "nil")")
        XCTAssertEqual(needleWindow("messages on 2024-2-15", now: now).serialized,
                       "2024-02-15..2024-02-15")
    }

    /// P2: "but" joins a bounded pair ("after X but before Y" reparsed as
    /// the standalone `after`, dropping the contradiction), and EVERY
    /// recognized constraint applies ("recently in 1999" counted all of
    /// 1999; the intersection is empty).
    func testButConnectorAndRecentlyIntersection() throws {
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!

        let (s1, r1) = needleWindow(
            "how many photos after 2024-04-05 but before 2024-03-29", now: now)
        let contradiction = try XCTUnwrap(r1, "got \(s1 ?? "nil")")
        XCTAssertEqual(contradiction.lowerBound, contradiction.upperBound,
                       "recognized contradiction is EMPTY — got \(s1 ?? "nil")")

        let (s2, r2) = needleWindow("how many photos recently in 1999", now: now)
        let disjoint = try XCTUnwrap(r2, "got \(s2 ?? "nil")")
        XCTAssertEqual(disjoint.lowerBound, disjoint.upperBound,
                       "recently ∩ 1999 = ∅ — got \(s2 ?? "nil")")

        let (_, r3) = needleWindow("how many photos recently in 2024", now: now)
        let recent = try XCTUnwrap(r3)
        XCTAssertEqual(recent.upperBound, now)
        XCTAssertEqual(recent.lowerBound,
                       Calendar.current.date(byAdding: .day, value: -30, to: now)!)
    }

    /// P2: recognized date SPANS leave the body text, and genuine body
    /// tokens that merely look date-ish survive — "mentioned 1st last week"
    /// must require the text "1st"; "photos on 6/12/1999" must not require
    /// the date as text.
    func testDateSpansLeaveBodyTextAlone() {
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!
        let mentioned = NeedleCallValidator.arguments(
            for: "search_messages",
            query: "how many messages mentioned 1st last week",
            modelArgs: [:], contactNames: [], now: now)
        XCTAssertNotNil(mentioned["in"])
        XCTAssertTrue(mentioned["query"]?.asString?.contains("1st") == true,
                      "'1st' is BODY text here — got \(mentioned["query"]?.asString ?? "nil")")

        let photos = NeedleCallValidator.arguments(
            for: "search_messages",
            query: "how many photos on 6/12/1999",
            modelArgs: [:], contactNames: [], now: now)
        XCTAssertNotNil(photos["in"])
        XCTAssertFalse(photos["query"]?.asString?.contains("6/12") ?? false,
                       "a date span must not become required text — got \(photos["query"]?.asString ?? "nil")")
    }

    /// P2: a date operator with an EMPTY value is a recognized constraint —
    /// `rent on:""` ran across all history.
    func testEmptyDateOperatorValueIsUnsatisfiable() {
        let parsed = MessageSearch.parseQuery("rent on:\"\"", contacts: nil, now: Date())
        XCTAssertTrue(parsed.dateConstraintIsEmpty,
                      "a recognized date operator with no value cannot vanish")
        XCTAssertEqual(parsed.freeText, "rent")
        XCTAssertFalse(
            MessageSearch.parseQuery("rent from:\"\"", contacts: nil, now: Date()).dateConstraintIsEmpty,
            "people operators stay graceful no-ops")
    }

    /// P2: scoped operator expressions outrank coarse phrases ("after
    /// February 31 and before today" read TODAY), "last weekend" is not
    /// "last week", and US slash dates resolve (valid) or go EMPTY
    /// (invalid) instead of nil.
    func testScopedOperatorPrecedenceAndCalendarPhrases() throws {
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!

        let (invalid, invalidLabel) = ScopedPersonQuery.parseWindow(
            from: "what did we discuss after february 31 and before today with sam", now: now)
        let w = try XCTUnwrap(invalid, "recognized constraint must not vanish")
        XCTAssertEqual(w.lowerBound, w.upperBound,
                       "February 31 is no date — 'today' must NOT win (label: \(invalidLabel))")

        let (weekend, weekendLabel) = ScopedPersonQuery.parseWindow(
            from: "photos with sam last weekend", now: now)
        XCTAssertNil(weekend, "'last weekend' is not 'last week' — got \(weekendLabel)")

        let (usInvalid, usLabel) = ScopedPersonQuery.parseWindow(
            from: "dinner with sam on 2/31/2024", now: now)
        let usW = try XCTUnwrap(usInvalid, "US slash dates are recognized")
        XCTAssertEqual(usW.lowerBound, usW.upperBound, "label: \(usLabel)")

        let (usValid, _) = ScopedPersonQuery.parseWindow(
            from: "dinner with sam on 6/12/1999", now: now)
        guard case .range(let day)? = DateParser.parse(
            "6/12/1999", now: now, calendar: Calendar.current) else {
            return XCTFail("reference parse failed")
        }
        XCTAssertEqual(usValid, day)
    }

    /// P2: the friends executor applies BOTH window bounds and refuses to
    /// substitute anything for a recognized-but-unresolvable `since` —
    /// since=September inside in=March queried the full March window, an
    /// invalid since was normalized or defaulted.
    func testFriendsExecutorBoundsAndHonestEmpties() async throws {
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!
        let spy = Round10FriendsSpyTools()
        let agent = NLAgent(runtime: Round10InertRuntime(), tools: spy)
        var cands: [MessageSearch.Result] = []
        var contacts: [DashboardStats.ContactStat] = []

        // Window + later `since`: no intersection → honest zero, NO query.
        let disjoint = await agent.executeReActTool(
            call: NLToolCall(tool: "friendsMadeSince", args: [
                "in": .string("2024-03-01..2024-03-31"),
                "since": .string("2024-09-01"),
            ]),
            now: now, maxCandidates: 5,
            lastCandidates: &cands, lastContacts: &contacts)
        XCTAssertTrue(spy.captured.isEmpty, disjoint.observation)
        XCTAssertFalse(disjoint.failed)
        XCTAssertTrue(disjoint.observation.contains("0 new friends"), disjoint.observation)

        // Invalid `since` ("2024-02-31" was lenient-normalized to March 2;
        // "invalid" fell back to the one-year default): honest zero, NO query.
        for bad in ["2024-02-31", "invalid"] {
            let obs = await agent.executeReActTool(
                call: NLToolCall(tool: "friendsMadeSince", args: ["since": .string(bad)]),
                now: now, maxCandidates: 5,
                lastCandidates: &cands, lastContacts: &contacts)
            XCTAssertTrue(spy.captured.isEmpty, "\(bad): \(obs.observation)")
            XCTAssertTrue(obs.observation.contains("0 new friends"), obs.observation)
        }

        // A plain window reaches the aggregate with BOTH bounds.
        _ = await agent.executeReActTool(
            call: NLToolCall(tool: "friendsMadeSince",
                             args: ["in": .string("2024-03-01..2024-03-31")]),
            now: now, maxCandidates: 5,
            lastCandidates: &cands, lastContacts: &contacts)
        let expected = try XCTUnwrap(NLAgent.resolveDateArg(
            ["in": .string("2024-03-01..2024-03-31")], now: now))
        XCTAssertEqual(spy.captured.count, 1)
        XCTAssertEqual(spy.captured.first?.cutoff, expected.lowerBound)
        XCTAssertEqual(spy.captured.first?.until, expected.upperBound)
    }
}

// MARK: - Round 11 (codex review of dc9ab08, 2026-12-11)

/// Spy tools for the exact-chat-scope escalation: `resolveScopedPersonChat`
/// returns a fixed direct chat; everything else is the protocol default plus
/// the three members without defaults.
private final class Round11ScopeSpyTools: NLAgentTools, @unchecked Sendable {
    var resolved: ScopedPersonChat?
    var asked: [String] = []
    func resolveScopedPersonChat(named phrase: String) async throws -> ScopedPersonChat? {
        asked.append(phrase)
        return resolved
    }
    func search(
        query: String, dateRange: ClosedRange<Date>?, limit: Int?,
        order: MessageSearch.SortOrder
    ) async throws -> [MessageSearch.Result] { [] }
    func oldestMatching(query: String) async throws -> MessageSearch.Result? { nil }
    func context(forGUID: String, before: Int, after: Int) async throws -> [MessageSearch.Result] { [] }
}

private final class Round11FriendsSpyTools: NLAgentTools, @unchecked Sendable {
    var captured: [(cutoff: Date, nanos: Int64?, until: Date?)] = []
    var capturedUntilNanos: [Int64?] = []
    func friendsMadeSince(
        _ cutoff: Date, cutoffNanos: Int64?, until: Date?, untilNanos: Int64?,
        minAfter: Int, minAfterShare: Double,
        maxBefore: Int, limit: Int
    ) async throws -> [NewFriend] {
        captured.append((cutoff, cutoffNanos, until))
        capturedUntilNanos.append(untilNanos)
        return []
    }
    func search(
        query: String, dateRange: ClosedRange<Date>?, limit: Int?,
        order: MessageSearch.SortOrder
    ) async throws -> [MessageSearch.Result] { [] }
    func oldestMatching(query: String) async throws -> MessageSearch.Result? { nil }
    func context(forGUID: String, before: Int, after: Int) async throws -> [MessageSearch.Result] { [] }
}

/// Pins for the round-10 review findings: instant-operator clamps, `last:`
/// instants, directional sub-ulp bounds, multi-constraint intersection in
/// the needle, scoped explicit-day precedence and the needle fallback,
/// year-grammar restorations, rolling-zero EMPTY, body text survival, the
/// exact `chatid:` escalation scope, and the friends executor's strict
/// `since` shape.
final class SearchDateReviewRound11Tests: XCTestCase {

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

    /// P1: an instant beyond the Date sentinels must CLAMP, not trap
    /// ClosedRange's precondition — `after:5000-01-01T00:00:00Z` built a
    /// lower bound past `distantFuture` and crashed parseQuery's combine.
    func testFarFutureInstantOperatorsClampInsteadOfTrapping() {
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!

        let after = MessageSearch.parseQuery(
            "rent after:5000-01-01T00:00:00Z", contacts: nil, now: now, calendar: utc)
        let afterRange = after.dateRange
        XCTAssertNotNil(afterRange)
        XCTAssertEqual(afterRange?.lowerBound, Date.distantFuture,
                       "clamped to the sentinel, matching nothing real")

        let before = MessageSearch.parseQuery(
            "rent before:5000-01-01T00:00:00Z", contacts: nil, now: now, calendar: utc)
        XCTAssertEqual(before.dateRange?.lowerBound, Date.distantPast)
        XCTAssertNotNil(before.dateRange)
    }

    /// P1 (sibling): an astronomically large relative count must not
    /// overflow Int multiplication — it becomes recognized-but-unresolvable.
    func testHugeRelativeCountsDoNotOverflow() {
        XCTAssertEqual(RuleBasedQueryBuilder.daysFor(n: 2_000_000_000_000_000_000, unit: "week"),
                       Int.max)
        XCTAssertEqual(RuleBasedQueryBuilder.daysFor(n: 2, unit: "week"), 14,
                       "normal counts untouched")
    }

    /// P2: `last:` takes a DURATION; a strict timestamp value is a
    /// recognized date constraint with no sensible reading — unsatisfiable,
    /// never silently dropped (it used to vanish and search all history).
    func testLastWithInstantValueIsUnsatisfiable() {
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!
        let p = MessageSearch.parseQuery(
            "rent last:2024-03-01T00:00:00Z", contacts: nil, now: now, calendar: utc)
        XCTAssertEqual(p.invalidDateTokens.map(\.prefix), [.last])
        XCTAssertTrue(p.dateConstraintIsEmpty)
    }

    /// P2: sub-ulp decimals take the SAFE side per direction — `before:`
    /// rounds up, `after:` rounds down, so a row admitted by the true bound
    /// is never excluded. Applies to both the keyword operators and the
    /// ReAct wire bounds (via resolveDateArg's `..` form).
    func testSubUlpBoundsAreDirectional() throws {
        // 18 fractional digits cannot be a representable Double — floor/ceil
        // must straddle the nearest representable.
        let wire = "2024-09-18T12:00:00.123456789123456789Z"
        let ts = try XCTUnwrap(DateParser.parseStrictTimestampBounds(wire))
        XCTAssertLessThan(ts.floor, ts.ceil)
        XCTAssertTrue(ts.floor <= ts.nearest && ts.nearest <= ts.ceil)

        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!
        let before = MessageSearch.parseQuery(
            "rent before:\(wire)", contacts: nil, now: now, calendar: utc)
        XCTAssertEqual(before.dateRange?.upperBound, ts.ceil, "upper bounds round UP")
        let after = MessageSearch.parseQuery(
            "rent after:\(wire)", contacts: nil, now: now, calendar: utc)
        XCTAssertEqual(after.dateRange?.lowerBound, ts.floor, "lower bounds round DOWN")

        // Round 11: `T..T` is EXACTLY empty — the directional floor/ceil
        // pair used to give it a 119 ns span that admitted a real row.
        let r = try XCTUnwrap(NLAgent.resolveDateArg(
            ["in": .string("\(wire)..\(wire)")], now: now))
        XCTAssertEqual(r.lowerBound, r.upperBound, "an empty wire interval stays empty")
    }

    /// P2: EVERY recognized date expression applies — two disjoint
    /// constraints intersect to EMPTY instead of the first one winning.
    func testMultipleRecognizedConstraintsIntersect() throws {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!

        // Disjoint: a 1999 year pin against a rolling 7-day window.
        let stale = try XCTUnwrap(
            needleWindow("messages in 1999 in the past 7 days", now: now).resolved)
        XCTAssertEqual(stale.lowerBound, stale.upperBound, "disjoint constraints are EMPTY")

        // Disjoint singles: adjacent days.
        let twoDays = try XCTUnwrap(
            needleWindow("messages on 6/12/1999 and on 6/13/1999", now: now).resolved)
        XCTAssertEqual(twoDays.lowerBound, twoDays.upperBound)

        // Overlapping: year ∩ upper boundary keeps the overlap. Expected
        // range computed through the SAME resolver, so the comparison is
        // process-zone-agnostic.
        let overlap = try XCTUnwrap(
            needleWindow("messages during 2024 but before March 2024", now: now).resolved)
        let expectedOverlap = try XCTUnwrap(NLAgent.resolveDateArg(
            ["in": .string("2024-01-01..2024-02-29")], now: now))
        XCTAssertEqual(overlap, expectedOverlap)

        // A phrase INSIDE a consumed span is part of that constraint:
        // "since last week" stays open-ended through now.
        let since = try XCTUnwrap(
            needleWindow("messages since last week", now: now).resolved)
        XCTAssertGreaterThanOrEqual(since.upperBound, now)

        // Single constraints keep their original serialization.
        XCTAssertEqual(needleWindow("messages in 1999", now: now).serialized,
                       "1999-01-01..1999-12-31")
        XCTAssertEqual(needleWindow("messages last week", now: now).serialized,
                       "last_week")
    }

    /// P2: year-grammar restorations — "in 1999-2000" is a connected year
    /// range again; "2024-2-311" is date-SHAPED and recognized-invalid;
    /// a malformed slash year ("6/12/202") must NOT decay to the yearless
    /// month/day form.
    func testYearGrammarRestorations() throws {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!

        let span = try XCTUnwrap(needleWindow("messages in 1999-2000", now: now).resolved)
        let expectedSpan = try XCTUnwrap(NLAgent.resolveDateArg(
            ["in": .string("1999-01-01..2000-12-31")], now: now))
        XCTAssertEqual(span, expectedSpan)

        let shaped = try XCTUnwrap(
            needleWindow("messages on 2024-2-311", now: now).resolved)
        XCTAssertEqual(shaped.lowerBound, shaped.upperBound, "date-shaped garbage is EMPTY")

        // Round 11 flagged the previous pin (nil = NO constraint let a
        // date-scoped aggregate run unfiltered): a malformed year is
        // date-SHAPED input — recognized, therefore EMPTY.
        let malformedYear = try XCTUnwrap(
            needleWindow("messages on 6/12/202", now: now).resolved)
        XCTAssertEqual(malformedYear.lowerBound, malformedYear.upperBound,
                       "a malformed year is recognized-invalid, not June 12 of some year")
    }

    /// P2: a rolling window whose SHAPE matched but whose count is unusable
    /// ("last 0 days") resolves EMPTY — the constraint can't vanish.
    func testRollingZeroAndOverflowAreEmpty() throws {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let zero = try XCTUnwrap(needleWindow("messages from the last 0 days", now: now).resolved)
        XCTAssertEqual(zero.lowerBound, zero.upperBound)
        // Round 12: Calendar CLAMPS this subtraction into BCE rather than
        // failing; the era-safe serialization floors the window at year 1 —
        // the full span the user meant, not a vanished or one-year filter.
        let huge = try XCTUnwrap(
            needleWindow("messages from the past 9999999999 years", now: now).resolved)
        XCTAssertEqual(huge.upperBound, now)
        let year100 = utc.date(from: DateComponents(year: 100, month: 1, day: 1))!
        XCTAssertLessThan(huge.lowerBound, year100)
    }

    /// P2: month names in BODY text survive once the recognized date span
    /// is stripped — "mentioned March last week" must search for "march",
    /// not count every message of the week.
    func testBodyKeepsMonthMentionOutsideDateSpans() {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let args = NeedleCallValidator.arguments(
            for: "countMessages",
            query: "how many messages mentioned March last week",
            modelArgs: [:], contactNames: [], now: now)
        XCTAssertEqual(args["in"]?.asString, "last_week")
        let body = args["query"]?.asString?.lowercased() ?? ""
        XCTAssertTrue(body.contains("march"), "got \(body)")
    }

    /// P2: scoped reader — an explicit (even invalid) date beats the coarse
    /// phrase that happens to share the sentence, and the needle's full
    /// recognizer backstops windows the scoped grammar lacks.
    func testScopedDayPrecedenceAndNeedleFallback() throws {
        var cal = utc
        cal.timeZone = TimeZone(identifier: "UTC")!
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!

        // "today" must not win over the recognized-invalid explicit date.
        let (invalidWindow, invalidLabel) = ScopedPersonQuery.parseWindow(
            from: "what did Sam say today on 2/31/2024", now: now, calendar: cal)
        let invalid = try XCTUnwrap(invalidWindow)
        XCTAssertEqual(invalid.lowerBound, invalid.upperBound)
        XCTAssertEqual(invalidLabel, "in an empty date window")

        // "in 1999" used to return a nil window labeled "recently".
        let (yearWindow, _) = ScopedPersonQuery.parseWindow(
            from: "messages with Sam in 1999", now: now, calendar: cal)
        let year = try XCTUnwrap(yearWindow)
        let expectedYear = try XCTUnwrap(NLAgent.resolveDateArg(
            ["in": .string("1999-01-01..1999-12-31")], now: now))
        XCTAssertEqual(year, expectedYear)

        // Rolling windows reach the scoped reader too.
        let (rollingWindow, _) = ScopedPersonQuery.parseWindow(
            from: "what did Sam send in the past 7 days", now: now, calendar: cal)
        let rolling = try XCTUnwrap(rollingWindow)
        XCTAssertEqual(rolling.upperBound, now)
        XCTAssertEqual(rolling.lowerBound,
                       Calendar.current.date(byAdding: .day, value: -7, to: now))

        // No date hint still means no window.
        let (none, noneLabel) = ScopedPersonQuery.parseWindow(
            from: "what did Sam say about the game", now: now, calendar: cal)
        XCTAssertNil(none)
        XCTAssertEqual(noneLabel, "recently")
    }

    /// P2: the see-all escalation reproduces the EXACT chat scope through
    /// `chatid:` — `in:"Sam"` also matched a group named "Sam reunion" via
    /// the display-name LIKE.
    func testSeeAllEscalationUsesExactChatScope() async {
        let spy = Round11ScopeSpyTools()
        spy.resolved = ScopedPersonChat(
            resolvedName: "Sam Rivera", chatRowIDs: [841], isOneToOne: true)

        let args: [String: NLToolArg] = [
            "with": .string("Sam"), "in": .string("last_week"),
        ]
        let ids = await NeedleCallValidator.resolvedChatRowIDs(for: args, tools: spy)
        XCTAssertEqual(ids, [841])
        XCTAssertEqual(spy.asked, ["Sam"])

        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let query = NeedleCallValidator.seeAllKeywordQuery(
            args: args, userQuery: "what did Sam send last week", now: now,
            chatRowIDs: ids)
        XCTAssertTrue(query.contains("chatid:841"), query)
        XCTAssertFalse(query.contains("in:Sam"), query)

        // Without a resolvable chat the name scope remains.
        spy.resolved = nil
        let fallbackIDs = await NeedleCallValidator.resolvedChatRowIDs(for: args, tools: spy)
        XCTAssertNil(fallbackIDs)
        let fallback = NeedleCallValidator.seeAllKeywordQuery(
            args: args, userQuery: "what did Sam send last week", now: now,
            chatRowIDs: fallbackIDs)
        XCTAssertTrue(fallback.contains("in:Sam"), fallback)
    }

    /// P2 (sibling): the keyword engine executes `chatid:` as an exact
    /// ROWID scope, and garbage values fall through to free text.
    func testChatidOperatorParsesAndScopes() {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let p = MessageSearch.parseQuery(
            "rent chatid:841,900", contacts: nil, now: now, calendar: utc)
        XCTAssertEqual(p.chatRowIDFilters, [841, 900])
        XCTAssertEqual(p.freeText, "rent")

        let (sql, sqlArgs) = MessageSearch.chatRowIDClause(p.chatRowIDFilters)
        XCTAssertTrue(sql.contains("ch.ROWID IN (?, ?)"), sql)
        XCTAssertEqual(sqlArgs.count, 2)

        let garbage = MessageSearch.parseQuery(
            "rent chatid:sam", contacts: nil, now: now, calendar: utc)
        XCTAssertTrue(garbage.chatRowIDFilters.isEmpty)
        XCTAssertTrue(garbage.freeText.contains("chatid:sam"),
                      "unreadable values stay visible as text: \(garbage.freeText)")
        XCTAssertFalse(garbage.dateConstraintIsEmpty)
    }

    /// P2: the friends executor takes `since` only in the strict date shape —
    /// "2024--03-01" split-parsed as March 1, and a PRESENT-but-empty since
    /// fell back to the one-year default instead of being rejected.
    func testFriendsSinceRequiresStrictShape() async {
        let spy = Round11FriendsSpyTools()
        let agent = NLAgent(runtime: Round10InertRuntime(), tools: spy)
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!
        var cands: [MessageSearch.Result] = []
        var contacts: [DashboardStats.ContactStat] = []

        XCTAssertNil(NLAgent.localDayStart("2024--03-01"))

        for bad in ["2024--03-01", ""] {
            let obs = await agent.executeReActTool(
                call: NLToolCall(tool: "friendsMadeSince", args: ["since": .string(bad)]),
                now: now, maxCandidates: 5,
                lastCandidates: &cands, lastContacts: &contacts)
            XCTAssertTrue(spy.captured.isEmpty, "\(bad): \(obs.observation)")
            XCTAssertTrue(obs.observation.contains("0 new friends"), obs.observation)
        }

        // The strict shape still works.
        _ = await agent.executeReActTool(
            call: NLToolCall(tool: "friendsMadeSince", args: ["since": .string("2024-03-01")]),
            now: now, maxCandidates: 5,
            lastCandidates: &cands, lastContacts: &contacts)
        XCTAssertEqual(spy.captured.count, 1)
        XCTAssertEqual(spy.captured.first?.cutoff, NLAgent.localDayStart("2024-03-01"))
    }
}

// MARK: - Round 12 (codex review of 7bef580, 2026-12-11)

/// Pins for the round-11 review findings: saturating relative counts in
/// every builder, exact integer-ns instant cutoffs, the needle dropping no
/// recognized constraint ("but last 0 days", "all time" as identity, both
/// named phrases), scoped branches intersecting with the full recognizer,
/// date-shaped garbage staying EMPTY, body terms surviving the stopword
/// lists, the exact chatid scope on the deterministic person path, friends
/// cutoffs at exact nanoseconds, era-safe rolling serialization, and the
/// year-one floor reproducing in every zone.
final class SearchDateReviewRound12Tests: XCTestCase {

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

    /// P1: astronomic relative counts crash NOTHING and never default to a
    /// tiny number — they become recognized-but-unsatisfiable.
    func testAstronomicCountsNeitherCrashNorShrink() throws {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!

        // The full rule-based builder (codex reproduced the trap here).
        _ = RuleBasedQueryBuilder.build(
            from: "messages 2000000000000000000 weeks ago", contactNames: [], now: now)
        _ = RuleBasedQueryBuilder.build(
            from: "maybe 2000000000000000000 weeks ago", contactNames: [], now: now)

        // Counts beyond Int must not become 1.
        let (op, _) = RuleBasedQueryBuilder.extractDate(
            from: "99999999999999999999999 weeks ago", isFuzzy: false, now: now)
        XCTAssertEqual(op, "last:\(Int.max)d", "overflow saturates, never defaults")

        // The needle: matched shape, unrepresentable count → EMPTY.
        let needle = try XCTUnwrap(
            needleWindow("messages from 2000000000000000000 weeks ago", now: now).resolved)
        XCTAssertEqual(needle.lowerBound, needle.upperBound)

        // The scoped reader: same shape → EMPTY window, never yesterday.
        let (scoped, label) = ScopedPersonQuery.parseWindow(
            from: "what did Sam say 99999999999999999999999 days ago", now: now, calendar: utc)
        let scopedWindow = try XCTUnwrap(scoped)
        XCTAssertEqual(scopedWindow.lowerBound, scopedWindow.upperBound, label)
    }

    /// P2: the needle drops NO recognized constraint — the second rolling
    /// window, the invalid date next to "all time", and the second named
    /// phrase all apply.
    func testNeedleAppliesEveryConstraint() throws {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!

        let rollingPair = try XCTUnwrap(
            needleWindow("messages from the last 30 days but last 0 days", now: now).resolved)
        XCTAssertEqual(rollingPair.lowerBound, rollingPair.upperBound)

        let invalidAllTime = try XCTUnwrap(
            needleWindow("messages on 2/31/2024 all time", now: now).resolved)
        XCTAssertEqual(invalidAllTime.lowerBound, invalidAllTime.upperBound,
                       "all_time is the identity, not an override")

        XCTAssertEqual(needleWindow("messages of all time", now: now).serialized, "all_time")

        let adjacentDays = try XCTUnwrap(
            needleWindow("messages from today and yesterday", now: now).resolved)
        XCTAssertEqual(adjacentDays.lowerBound, adjacentDays.upperBound,
                       "both named phrases are recognized constraints; disjoint → EMPTY")
    }

    /// P2: scoped branches intersect with everything the full recognizer
    /// still finds — early returns no longer bypass the second constraint.
    func testScopedBranchesIntersect() throws {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let cal = DateParser.gregorian(matching: .current)

        let (twoDays, twoLabel) = ScopedPersonQuery.parseWindow(
            from: "what did Sam say on May 1 and on May 2", now: now, calendar: cal)
        let w = try XCTUnwrap(twoDays)
        XCTAssertEqual(w.lowerBound, w.upperBound, twoLabel)

        let (agoInvalid, agoLabel) = ScopedPersonQuery.parseWindow(
            from: "with Sam about 1 day ago on 2/31/2024", now: now, calendar: cal)
        let a = try XCTUnwrap(agoInvalid)
        XCTAssertEqual(a.lowerBound, a.upperBound, agoLabel)

        // A lone fuzzy ago keeps its deliberate padding (the needle's
        // tighter read of the SAME span must not shrink it).
        let (agoAlone, aloneLabel) = ScopedPersonQuery.parseWindow(
            from: "what did Sam say 3 weeks ago", now: now, calendar: cal)
        let alone = try XCTUnwrap(agoAlone)
        XCTAssertEqual(aloneLabel, "around 3 weeks ago")
        let target = cal.date(byAdding: .day, value: -21, to: now)!
        XCTAssertEqual(alone.lowerBound, cal.date(byAdding: .day, value: -4, to: target))
        XCTAssertEqual(alone.upperBound, cal.date(byAdding: .day, value: 4, to: target))
    }

    /// P2: date-shaped numeric garbage is consumed and EMPTY, in every
    /// shape — it must never broaden to a bare year.
    func testDateShapedGarbageStaysEmpty() throws {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        for query in ["messages before 2024-123-01", "messages on 2024-123-01"] {
            let r = try XCTUnwrap(needleWindow(query, now: now).resolved, query)
            XCTAssertEqual(r.lowerBound, r.upperBound, query)
        }
        // The connected year range still works next to the stricter grammar.
        let span = try XCTUnwrap(needleWindow("messages in 1999-2000", now: now).resolved)
        let expected = try XCTUnwrap(NLAgent.resolveDateArg(
            ["in": .string("1999-01-01..2000-12-31")], now: now))
        XCTAssertEqual(span, expected)
    }

    /// P2: genuine body terms survive the stopword lists once the date
    /// spans are stripped — month names and spelled numbers included.
    func testBodyTermsSurviveStopwords() {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let may = NeedleCallValidator.arguments(
            for: "countMessages",
            query: "how many messages mentioned May last week",
            modelArgs: [:], contactNames: [], now: now)
        XCTAssertEqual(may["in"]?.asString, "last_week")
        XCTAssertTrue(may["query"]?.asString?.lowercased().contains("may") == true,
                      "got \(may["query"]?.asString ?? "nil")")

        let ten = NeedleCallValidator.arguments(
            for: "countMessages",
            query: "how many messages mentioned ten last week",
            modelArgs: [:], contactNames: [], now: now)
        XCTAssertTrue(ten["query"]?.asString?.lowercased().contains("ten") == true,
                      "got \(ten["query"]?.asString ?? "nil")")
    }

    /// P2: the deterministic person reader's "See all" uses the EXACT chat
    /// ROWIDs it answered from, not a name substring.
    func testScopedSeeAllUsesExactChatScope() {
        let agent = NLAgent(runtime: Round10InertRuntime(), tools: Round11ScopeSpyTools())
        let chat = ScopedPersonChat(
            resolvedName: "Sam Rivera", chatRowIDs: [841], isOneToOne: true)
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let window = utc.date(byAdding: .day, value: -7, to: now)!...now
        let question = ScopedPersonQuestion(
            personPhrase: "Sam", verb: "talk", window: window, windowLabel: "last 7 days")

        let query = agent.scopedFallbackQuery(chat: chat, question: question)
        XCTAssertTrue(query.contains("chatid:841"), query)
        XCTAssertFalse(query.contains("chat:\"Sam"), query)
        XCTAssertTrue(query.contains("after:") && query.contains("before:"),
                      "window operators still ride along: \(query)")

        let nameless = ScopedPersonChat(
            resolvedName: "Sam Rivera", chatRowIDs: [], isOneToOne: false)
        let fallback = agent.scopedFallbackQuery(chat: nameless, question: question)
        XCTAssertTrue(fallback.contains("chat:\"Sam Rivera\""), fallback)
    }

    /// P2: timestamped operators compare at EXACT integer nanoseconds — the
    /// outward Date bounds are a superset and the ns conjuncts trim them.
    func testExactNanosecondCutoffs() throws {
        let noon = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 12))!
        let now = noon
        let wire = "2024-09-18T12:00:00.000000001Z"
        let ts = try XCTUnwrap(DateParser.parseStrictTimestampBounds(wire))

        let noonNanos = DateParser.nanosCeil(
            wholeSeconds: noon.timeIntervalSinceReferenceDate, fractionDigits: "")
        XCTAssertEqual(ts.ceilNanos, noonNanos + 1, "ceil of a 1 ns fraction")

        // `after:T before:T` is an EMPTY integer interval.
        let p = MessageSearch.parseQuery(
            "rent after:\(wire) before:\(wire)", contacts: nil, now: now, calendar: utc)
        XCTAssertEqual(p.exactNanoLower, p.exactNanoUpper)
        XCTAssertNotNil(p.exactNanoLower)
        XCTAssertFalse(p.dateConstraintIsEmpty, "shape is valid; the SQL interval is empty")

        // The conjunct SQL carries ns for ns rows and ceil-seconds for
        // legacy rows.
        let (sql, args) = MessageSearch.exactInstantClause(
            dateColumn: "m.date", lowerNanos: ts.ceilNanos, upperNanos: nil)
        XCTAssertTrue(sql.contains("m.date >= ?"), sql)
        XCTAssertEqual(args.count, 2)

        // `on:` picks the day CONTAINING the instant — nearest-rounding
        // crossed midnight.
        let lateNight = "2024-09-18T23:59:59.999999999Z"
        let onParsed = MessageSearch.parseQuery(
            "rent on:\(lateNight)", contacts: nil, now: now, calendar: utc)
        let day = try XCTUnwrap(onParsed.dateRange)
        XCTAssertTrue(day.contains(noon), "Sep 18, not Sep 19: \(day)")

        // The wire range `T..T` resolves EXACTLY empty.
        let r = try XCTUnwrap(NLAgent.resolveDateArg(
            ["in": .string("\(wire)..\(wire)")], now: now))
        XCTAssertEqual(r.lowerBound, r.upperBound)
    }

    /// P2: a generated rolling window reproduces its instants exactly on
    /// the wire — the serialized decimal IS the Double, so the directional
    /// reparse cannot move either bound.
    func testGeneratedWindowsDoNotMoveOnTheWire() throws {
        let fractions: [Double] = [0.321, 0.123456, 0.000000001]
        for f in fractions {
            let whole = utc.date(from: DateComponents(year: 2026, month: 5, day: 14, hour: 9))!
            let now = whole.addingTimeInterval(f)
            let s = DateParser.instantName(now)
            let ts = try XCTUnwrap(DateParser.parseStrictTimestampBounds(s), s)
            XCTAssertEqual(ts.floor, now, "floor moved for fraction \(f): \(s)")
            XCTAssertEqual(ts.ceil, now, "ceil moved for fraction \(f): \(s)")

            let window = try XCTUnwrap(
                needleWindow("messages from the past 7 days", now: now).resolved)
            XCTAssertEqual(window.upperBound, now, "window end moved for \(f)")
        }
    }

    /// P2: the friends cutoff travels at exact nanoseconds when `since` is
    /// a timestamp.
    func testFriendsCutoffExactNanos() async throws {
        let spy = Round11FriendsSpyTools()
        let agent = NLAgent(runtime: Round10InertRuntime(), tools: spy)
        let now = utc.date(from: DateComponents(year: 2024, month: 9, day: 18, hour: 14))!
        var cands: [MessageSearch.Result] = []
        var contacts: [DashboardStats.ContactStat] = []

        let wire = "2024-09-18T12:00:00.00000008Z"
        let ts = try XCTUnwrap(DateParser.parseStrictTimestampBounds(wire))
        _ = await agent.executeReActTool(
            call: NLToolCall(tool: "friendsMadeSince", args: ["since": .string(wire)]),
            now: now, maxCandidates: 5,
            lastCandidates: &cands, lastContacts: &contacts)
        XCTAssertEqual(spy.captured.count, 1)
        XCTAssertEqual(spy.captured.first?.cutoff, ts.floor)
        XCTAssertEqual(spy.captured.first?.nanos, ts.ceilNanos)

        // Round 13: a date-only since carries its (exactly-converted)
        // whole-second cutoff too — the governing cutoff is now decided in
        // integer nanoseconds everywhere (codex round-12 P2).
        _ = await agent.executeReActTool(
            call: NLToolCall(tool: "friendsMadeSince", args: ["since": .string("2024-03-01")]),
            now: now, maxCandidates: 5,
            lastCandidates: &cands, lastContacts: &contacts)
        let dayStart = try XCTUnwrap(NLAgent.localDayStart("2024-03-01"))
        XCTAssertEqual(spy.captured.last?.nanos,
                       MessageDate.nanosecondsSinceMacEpoch(from: dayStart))
    }

    /// P2: a rolling lookback reaching before 1 AD serializes an era-safe
    /// floor instead of silently re-parsing as the CURRENT era.
    func testRollingLookbackBeforeADStaysHuge() throws {
        let now = utc.date(from: DateComponents(year: 2026, month: 5, day: 14, hour: 9))!
        let (serialized, resolved) = needleWindow(
            "messages from the past 4050 years", now: now)
        XCTAssertTrue(serialized?.hasPrefix("0001-01-01..") == true,
                      "got \(serialized ?? "nil")")
        let window = try XCTUnwrap(resolved)
        XCTAssertEqual(window.upperBound, now)
        let year100 = utc.date(from: DateComponents(year: 100, month: 1, day: 1))!
        XCTAssertLessThan(window.lowerBound, year100,
                          "a 4050-year lookback must not collapse to one year")
    }

    /// P3: epoch-adjacent fractions serialize to something real and
    /// reparse bracketing the instant; the floor of a pre-epoch decimal is
    /// never LATER than the true cutoff.
    func testEpochAdjacentPrecision() throws {
        let tiny = Date(timeIntervalSinceReferenceDate: 1e-16)
        let s = DateParser.instantName(tiny)
        XCTAssertNotEqual(s, "2001-01-01T00:00:00Z", "must not serialize as the epoch")
        let ts = try XCTUnwrap(DateParser.parseStrictTimestampBounds(s), s)
        XCTAssertLessThanOrEqual(ts.floor, tiny)
        XCTAssertGreaterThanOrEqual(ts.ceil.timeIntervalSinceReferenceDate, 1e-16)

        let preEpoch = try XCTUnwrap(DateParser.parseStrictTimestampBounds(
            "2000-12-31T23:59:59.999999999999999999Z"))
        XCTAssertLessThanOrEqual(preEpoch.floor.timeIntervalSinceReferenceDate, -1e-18,
                                 "the floor must not land after the true cutoff")
        XCTAssertGreaterThan(preEpoch.ceil.timeIntervalSinceReferenceDate, -1.1e-18)
    }

    /// P3: a window floored at LOCAL year 1 reproduces exactly through the
    /// keyword grammar in every zone — dropping the after-part substituted
    /// `distantPast` and shifted the bound by the zone offset.
    func testYearOneFloorReproducesInEveryZone() throws {
        let cal = DateParser.gregorian(matching: .current)
        let floor = try XCTUnwrap(NLAgent.localDayStart("0001-01-01"))
        let upper = cal.date(from: DateComponents(year: 1998, month: 12, day: 31, hour: 0))!
        let range = floor...upper
        let ops = try XCTUnwrap(DateParser.keywordDateOperators(reproducing: range))
        XCTAssertTrue(ops.contains("after:0001-01-01T"), "instant form, era-safe: \(ops)")
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let parsed = MessageSearch.parseQuery("x \(ops)", contacts: nil, now: now)
        // Round 13: east of UTC the LOCAL year-one floor is a BCE instant
        // the era-less wire grammar cannot express; it clamps forward to
        // 0001-01-01T00:00:00Z (codex round-12 P3). West of UTC (and at
        // UTC) the floor reproduces exactly.
        XCTAssertEqual(parsed.dateRange?.lowerBound,
                       max(floor, DateParser.wireFloorInstant),
                       "the reparsed lower bound is the wire-expressible year-1 floor")
    }
}

// MARK: - Codex review round 13 (2026-12-11)

/// Captures the exact integer cutoffs the friends aggregate receives.
private final class Round13FriendsSpyTools: NLAgentTools, @unchecked Sendable {
    var captured: [(cutoff: Date, nanos: Int64?, until: Date?, untilNanos: Int64?)] = []
    func friendsMadeSince(
        _ cutoff: Date, cutoffNanos: Int64?, until: Date?, untilNanos: Int64?,
        minAfter: Int, minAfterShare: Double,
        maxBefore: Int, limit: Int
    ) async throws -> [NewFriend] {
        captured.append((cutoff, cutoffNanos, until, untilNanos))
        return []
    }
    func search(
        query: String, dateRange: ClosedRange<Date>?, limit: Int?,
        order: MessageSearch.SortOrder
    ) async throws -> [MessageSearch.Result] { [] }
    func oldestMatching(query: String) async throws -> MessageSearch.Result? { nil }
    func context(forGUID: String, before: Int, after: Int) async throws -> [MessageSearch.Result] { [] }
}

/// Captures the exact cutoffs the search tool receives from the executor.
private final class Round13SearchSpyTools: NLAgentTools, @unchecked Sendable {
    var captured: [(range: ClosedRange<Date>?, lo: Int64?, hi: Int64?)] = []
    func search(
        query: String, dateRange: ClosedRange<Date>?,
        dateLowerNanos: Int64?, dateUpperNanos: Int64?,
        limit: Int?, order: MessageSearch.SortOrder
    ) async throws -> [MessageSearch.Result] {
        captured.append((dateRange, dateLowerNanos, dateUpperNanos))
        return []
    }
    func search(
        query: String, dateRange: ClosedRange<Date>?, limit: Int?,
        order: MessageSearch.SortOrder
    ) async throws -> [MessageSearch.Result] { [] }
    func oldestMatching(query: String) async throws -> MessageSearch.Result? { nil }
    func context(forGUID: String, before: Int, after: Int) async throws -> [MessageSearch.Result] { [] }
}

/// Pins for the round-12 review findings: calendar-clamped astronomic
/// counts, the final eligible nanosecond in both engines, exact Ask-window
/// endpoints, integer friends cutoffs, complete constraint collection in
/// every path, scoped connected ranges, numeric-endpoint grammar, the
/// modal-verb month rescue, nanosCeil's representable range, epoch-adjacent
/// serialization, the wire floor east of UTC, duplicate-span stripping, and
/// ASCII-only wire digits.
final class SearchDateReviewRound13Tests: XCTestCase {

    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }

    /// Gregorian in the PROCESS zone — scoped intersection tests must not
    /// mix zones (the needle side always resolves in Calendar.current).
    private var localGregorian: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = Calendar.current.timeZone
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

    /// P1: an astronomic `last:` count is recognized-but-unresolvable in
    /// EVERY calendar — Calendar clamps instead of failing (to 4713 BCE
    /// under Gregorian, to TOMORROW under Japanese, where `start...now`
    /// then trapped).
    func testRelativeDeltaCapsUnrepresentableCounts() {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        var japanese = Calendar(identifier: .japanese)
        japanese.timeZone = TimeZone(identifier: "UTC")!
        for cal in [utc, japanese] {
            XCTAssertNil(DateParser.parseRelativeDelta(
                "9223372036854775807d", now: now, calendar: cal))
            XCTAssertNil(DateParser.parseRelativeDelta(
                "9999999999999y", now: now, calendar: cal))
            // Sane lookbacks are untouched.
            let week = DateParser.parseRelativeDelta("7d", now: now, calendar: cal)
            XCTAssertEqual(week?.upperBound, now)
        }
        // Through the grammar: recognized, therefore EMPTY — never a crash,
        // never all history.
        let parsed = MessageSearch.parseQuery(
            "x last:9223372036854775807d", contacts: nil, now: now)
        XCTAssertTrue(parsed.dateConstraintIsEmpty)
    }

    /// P2: the final eligible nanosecond survives BOTH engines' date
    /// clauses — the exact cutoff overrides the rounded Date conversion,
    /// which sat BELOW the true exclusive bound.
    func testExactCutoffOverridesRoundedConversion() throws {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let wire = "2026-05-09T06:13:20.00000011920928955078125Z"
        let exact: Int64 = 800_000_000_000_000_120

        let ts = try XCTUnwrap(DateParser.parseStrictTimestampBounds(wire))
        XCTAssertEqual(ts.ceilNanos, exact)

        let parsed = MessageSearch.parseQuery("x before:\(wire)", contacts: nil, now: now)
        XCTAssertEqual(parsed.exactNanoUpper, exact)
        let range = try XCTUnwrap(parsed.dateRange)

        let (_, instrArgs) = MessageSearch.dateClause(
            constraint: .range(range),
            exactLowerNanos: parsed.exactNanoLower,
            exactUpperNanos: parsed.exactNanoUpper)
        XCTAssertEqual(instrArgs[1] as? Int64, exact,
                       "the ns-row upper carries the exact exclusive cutoff")
        // The row codex probed: 800000000000000119 satisfies `< cutoff`.
        XCTAssertTrue(800_000_000_000_000_119 < (instrArgs[1] as? Int64 ?? 0))

        let (_, ftsArgs) = FTSSearcher.metaDateClause(
            range,
            exactLowerNanos: parsed.exactNanoLower,
            exactUpperNanos: parsed.exactNanoUpper)
        XCTAssertEqual(ftsArgs[1] as? Int64, exact)

        // Snapping keeps OTHER constraints authoritative: an `on:` day that
        // wins the intersection is not widened to the instant's cutoff.
        // (May 7 LOCAL ends before the instant in every zone the suite
        // runs; May 8 did not west of UTC.)
        let both = MessageSearch.parseQuery(
            "x on:2026-05-07 before:\(wire)", contacts: nil, now: now)
        let bothRange = try XCTUnwrap(both.dateRange)
        let dayEnd = bothRange.upperBound
        XCTAssertTrue(dayEnd < ts.floor, "the day bound won")
        let snapped = MessageSearch.exactBounds(
            for: .range(bothRange),
            parsedLower: both.exactNanoLower, parsedUpper: both.exactNanoUpper)
        XCTAssertEqual(snapped.1,
                       MessageDate.nanosecondsSinceMacEpoch(from: dayEnd),
                       "snapped to the winning whole-second bound")
    }

    /// P2: a nonempty timestamped Ask range keeps BOTH exact endpoints on
    /// its way to the tools — [+1 ns, +2 ns) admits exactly the +1 ns row.
    func testResolveDateWindowCarriesExactEndpoints() async throws {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let lo = "2026-05-09T06:13:20.000000001Z"
        let hi = "2026-05-09T06:13:20.000000002Z"
        let window = try XCTUnwrap(NLAgent.resolveDateWindow(
            ["in": .string("\(lo)..\(hi)")], now: now))
        XCTAssertEqual(window.lowerNanos, 800_000_000_000_000_001)
        XCTAssertEqual(window.upperNanos, 800_000_000_000_000_002)
        // The engine-side clause then expresses the window exactly.
        let (_, args) = MessageSearch.dateClause(
            constraint: .range(window.range),
            exactLowerNanos: window.lowerNanos, exactUpperNanos: window.upperNanos)
        XCTAssertEqual(args[0] as? Int64, 800_000_000_000_000_001)
        XCTAssertEqual(args[1] as? Int64, 800_000_000_000_000_002)

        // An exactly-empty timestamped pair carries agreeing nanos: [n, n).
        let empty = try XCTUnwrap(NLAgent.resolveDateWindow(
            ["in": .string("\(hi)..\(lo)")], now: now))
        XCTAssertEqual(empty.lowerNanos, empty.upperNanos)

        // A day-bounded window carries no nanos — its Dates convert exactly.
        let day = try XCTUnwrap(NLAgent.resolveDateWindow(
            ["in": .string("2026-05-09")], now: now))
        XCTAssertNil(day.lowerNanos)
        XCTAssertNil(day.upperNanos)

        // The executor passes the cutoffs through to the search tool.
        let spy = Round13SearchSpyTools()
        let agent = NLAgent(runtime: Round10InertRuntime(), tools: spy)
        var candidates: [MessageSearch.Result] = []
        var contacts: [DashboardStats.ContactStat] = []
        _ = await agent.executeReActTool(
            call: NLToolCall(tool: "search", args: [
                "query": .string("hello"),
                "in": .string("\(lo)..\(hi)"),
            ]),
            now: now, maxCandidates: 5,
            lastCandidates: &candidates, lastContacts: &contacts)
        XCTAssertEqual(spy.captured.first?.lo, 800_000_000_000_000_001)
        XCTAssertEqual(spy.captured.first?.hi, 800_000_000_000_000_002)
    }

    /// P2: the friends cutoff is chosen in INTEGER nanoseconds — two floors
    /// that tie as Doubles still pick the stricter cutoff — and the exact
    /// exclusive upper rides along.
    func testFriendsCutoffDecidedInIntegerNanoseconds() async {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let spy = Round13FriendsSpyTools()
        let agent = NLAgent(runtime: Round10InertRuntime(), tools: spy)
        var candidates: [MessageSearch.Result] = []
        var contacts: [DashboardStats.ContactStat] = []
        _ = await agent.executeReActTool(
            call: NLToolCall(tool: "friendsMadeSince", args: [
                "since": .string("2026-05-09T06:13:20.000000001Z"),
                "in": .string("2026-05-09T06:13:20.00000008Z..2026-05-09T06:14:00Z"),
            ]),
            now: now, maxCandidates: 5,
            lastCandidates: &candidates, lastContacts: &contacts)
        let call = spy.captured.first
        XCTAssertEqual(call?.nanos, 800_000_000_000_000_080,
                       "the window's +80 ns floor outranks the +1 ns since")
        XCTAssertEqual(call?.untilNanos, 800_000_040_000_000_000)
    }

    /// P2: EVERY recognized phrase constrains in every path — ago windows
    /// next to named days, second ago windows, second next-periods, and the
    /// rule-based builder's phrase pairs.
    func testEveryPathCollectsEveryConstraint() throws {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!

        let agoPlusToday = try XCTUnwrap(
            needleWindow("messages today and 90 days ago", now: now).resolved)
        XCTAssertEqual(agoPlusToday.lowerBound, agoPlusToday.upperBound)

        let agoPair = try XCTUnwrap(
            needleWindow("messages from 3 weeks ago and 3 years ago", now: now).resolved)
        XCTAssertEqual(agoPair.lowerBound, agoPair.upperBound)

        // A LONE ago keeps its deliberate fuzzy padding.
        let lone = try XCTUnwrap(
            needleWindow("messages from 3 weeks ago", now: now).resolved)
        XCTAssertTrue(lone.lowerBound < lone.upperBound)

        let mayNow = utc.date(from: DateComponents(year: 2026, month: 5, day: 15, hour: 12))!
        let nextPair = try XCTUnwrap(
            needleWindow("plans next week and next year", now: mayNow).resolved)
        XCTAssertEqual(nextPair.lowerBound, nextPair.upperBound)

        let (op, _) = RuleBasedQueryBuilder.extractDate(
            from: "with Sam today and yesterday", isFuzzy: false, now: now)
        let ops = try XCTUnwrap(op)
        XCTAssertTrue(ops.contains("on:today"), ops)
        XCTAssertTrue(ops.contains("on:yesterday"), ops)
    }

    /// P2: the scoped month branch strips only ITS OWN span — the second
    /// month still constrains, so "in May and in June" is EMPTY.
    func testScopedMonthPairIntersects() throws {
        let now = localGregorian.date(
            from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let (window, label) = ScopedPersonQuery.parseWindow(
            from: "messages with Sam in May and in June",
            now: now, calendar: localGregorian)
        let w = try XCTUnwrap(window)
        XCTAssertEqual(w.lowerBound, w.upperBound, label)

        // A single month is untouched.
        let (single, _) = ScopedPersonQuery.parseWindow(
            from: "messages with Sam in May", now: now, calendar: localGregorian)
        let s = try XCTUnwrap(single)
        XCTAssertTrue(s.lowerBound < s.upperBound)
    }

    /// P2: connected ranges reach the range parser in the scoped reader —
    /// "May 1 to May 10" and the wire form are whole spans, not their
    /// first day.
    func testScopedConnectedRangesStayWhole() throws {
        let now = localGregorian.date(
            from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let (window, label) = ScopedPersonQuery.parseWindow(
            from: "messages with Sam May 1 to May 10",
            now: now, calendar: localGregorian)
        let w = try XCTUnwrap(window)
        let days = w.upperBound.timeIntervalSince(w.lowerBound) / 86_400
        XCTAssertGreaterThan(days, 9, "\(label): \(w)")

        let (wire, wireLabel) = ScopedPersonQuery.parseWindow(
            from: "messages with Sam in 2024-05-01..2024-05-04",
            now: now, calendar: localGregorian)
        let ww = try XCTUnwrap(wire)
        let wireDays = ww.upperBound.timeIntervalSince(ww.lowerBound) / 86_400
        XCTAssertGreaterThan(wireDays, 3, "\(wireLabel): \(ww)")
    }

    /// P2: date-shaped garbage is consumed as EMPTY in every numeric shape,
    /// and a valid four-digit slash year is honored.
    func testNumericEndpointGrammarEdges() throws {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        for bad in ["before 2024-12345-01", "on 6/12/20245",
                    "on 2024--03-01", "before 2024-001-01"] {
            let window = try XCTUnwrap(
                needleWindow("messages \(bad)", now: now).resolved, bad)
            XCTAssertEqual(window.lowerBound, window.upperBound, bad)
        }
        XCTAssertNil(DateParser.parse("2024-001-01", now: now, calendar: utc))
        XCTAssertNil(DateParser.parse("2024--03-01", now: now, calendar: utc))

        let valid = try XCTUnwrap(
            needleWindow("messages before 6/12/2100", now: now).resolved)
        XCTAssertTrue(valid.lowerBound < valid.upperBound)
        XCTAssertEqual(DateParser.gregorianYear(of: valid.upperBound.addingTimeInterval(-1),
                                                calendar: .current), 2100)
    }

    /// P2: the month rescue keeps the modal verb out — a lowercase "may" in
    /// a request shape is not a body term; the capitalized month still is.
    func testModalMayIsNotABodyTerm() {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let modal = NeedleCallValidator.arguments(
            for: "countMessages",
            query: "may i see my messages from last week",
            modelArgs: [:], contactNames: [], now: now)
        XCTAssertEqual(modal["in"]?.asString, "last_week")
        let body = modal["query"]?.asString?.lowercased() ?? ""
        XCTAssertFalse(body.contains("may"), "got \(body)")

        // The capitalized month is still body signal.
        let month = NeedleCallValidator.arguments(
            for: "countMessages",
            query: "how many messages mentioned May last week",
            modelArgs: [:], contactNames: [], now: now)
        XCTAssertTrue(month["query"]?.asString?.lowercased().contains("may") == true,
                      "got \(month["query"]?.asString ?? "nil")")
    }

    /// P3: nanosCeil saturates ONLY beyond Int64 — valid years near the
    /// horizon keep their exact cutoffs.
    func testNanosCeilRepresentableRange() throws {
        let far = try XCTUnwrap(DateParser.parseStrictTimestampBounds("2293-01-01T00:00:00Z"))
        XCTAssertEqual(far.ceilNanos, 9_214_646_400_000_000_000)
        XCTAssertNotEqual(far.ceilNanos, Int64.max)
    }

    /// P3: epoch-adjacent serialization moves no bound by a whole second —
    /// the fraction comes from the exact decimal of t, never from Double
    /// subtraction — and sub-wire residue truncates EARLIER, never later.
    func testEpochAdjacentSerializationIsFloorsafe() throws {
        // −1e-18 s: the Double-subtraction fraction rounded to 1.0 and the
        // instant serialized as the PREVIOUS second.
        let tiny = Date(timeIntervalSinceReferenceDate: -1e-18)
        let name = DateParser.instantName(tiny)
        XCTAssertNotEqual(name, "2000-12-31T23:59:59Z")
        XCTAssertNotEqual(name, "2001-01-01T00:00:00Z")
        let bounds = try XCTUnwrap(DateParser.parseStrictTimestampBounds(name))
        XCTAssertLessThanOrEqual(bounds.floor, tiny)
        XCTAssertLessThan(tiny.timeIntervalSince(bounds.floor), 1e-17)

        // Finer than the wire grammar: truncation names an EARLIER instant.
        let sub = Date(timeIntervalSinceReferenceDate: 1e-61)
        let subName = DateParser.instantName(sub)
        let subParsed = try XCTUnwrap(
            subName.hasSuffix(":00Z")
                ? DateParser.parseStrictTimestampBounds("2001-01-01T00:00:00Z")
                : DateParser.parseStrictTimestampBounds(subName))
        XCTAssertLessThanOrEqual(subParsed.floor, sub)

        XCTAssertEqual(DateParser.instantName(
            Date(timeIntervalSinceReferenceDate: 1e-160)), "2001-01-01T00:00:00Z")
    }

    /// P3: the year-one floor clamps to the earliest wire-expressible
    /// instant instead of serializing a BCE year without its era.
    func testWireFloorClampEastOfUTC() throws {
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let tokyoFloor = try XCTUnwrap(tokyo.date(
            from: DateComponents(era: 1, year: 1, month: 1, day: 1)))
        let upper = tokyo.date(from: DateComponents(year: 1998, month: 12, day: 31))!
        let ops = try XCTUnwrap(DateParser.keywordDateOperators(
            reproducing: tokyoFloor...upper, calendar: tokyo))
        XCTAssertTrue(ops.contains("after:0001-01-01T00:00:00Z"), ops)
        XCTAssertEqual(DateParser.wireClamped(tokyoFloor), DateParser.wireFloorInstant)
    }

    /// P3: a REPEATED identical span is one constraint — the scoped reader
    /// strips every occurrence of its own matched text, so the supplied
    /// calendar's whole day survives even when the process zone differs.
    func testScopedDuplicateSpanIsOneConstraint() throws {
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let now = tokyo.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let (window, label) = ScopedPersonQuery.parseWindow(
            from: "messages with Sam on May 1 and on May 1",
            now: now, calendar: tokyo)
        let w = try XCTUnwrap(window)
        let (single, _) = ScopedPersonQuery.parseWindow(
            from: "messages with Sam on May 1", now: now, calendar: tokyo)
        XCTAssertEqual(w, try XCTUnwrap(single), label)
    }

    /// P3: the strict wire grammar reads ASCII digits only — a Unicode
    /// digit cannot produce divergent timestamp and SQL cutoffs.
    func testWireGrammarIsASCIIOnly() {
        XCTAssertNil(DateParser.parseStrictTimestampBounds("2000-12-31T23:59:59.١Z"))
        XCTAssertNil(DateParser.parseStrictTimestampBounds("٢٠٠٠-12-31T23:59:59Z"))
    }
}

final class SearchDateReviewRound14Tests: XCTestCase {

    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }

    private var localGregorian: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = Calendar.current.timeZone
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }

    func testBuilderCollectsEveryAgoConstraint() throws {
        let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 12))!
        let (op1, _) = RuleBasedQueryBuilder.extractDate(
            from: "today and 90 days ago", isFuzzy: false, now: now)
        let ops1 = try XCTUnwrap(op1)
        XCTAssertTrue(ops1.contains("on:today"), ops1)
        XCTAssertTrue(ops1.contains("after:"), ops1)
        XCTAssertTrue(ops1.contains("before:"), ops1)
        XCTAssertFalse(ops1.contains("last:"), ops1)
        let p1 = MessageSearch.parseQuery("x \(ops1)", contacts: nil, now: now)
        XCTAssertTrue(p1.dateConstraintIsEmpty || p1.dateRange.map {
            $0.lowerBound >= $0.upperBound } == true,
            "90 days ago centered cannot include today: \(ops1)")

        let (op2, stripped2) = RuleBasedQueryBuilder.extractDate(
            from: "3 years ago and 3 weeks ago", isFuzzy: false, now: now)
        let ops2 = try XCTUnwrap(op2)
        XCTAssertEqual(ops2.components(separatedBy: "after:").count - 1, 2, ops2)
        XCTAssertEqual(ops2.components(separatedBy: "before:").count - 1, 2, ops2)
        XCTAssertFalse(stripped2.lowercased().contains("ago"), stripped2)
        let p2 = MessageSearch.parseQuery("x \(ops2)", contacts: nil, now: now)
        XCTAssertTrue(p2.dateConstraintIsEmpty || p2.dateRange.map {
            $0.lowerBound >= $0.upperBound } == true, ops2)

        // A LONE ago keeps its rolling form.
        let (lone, _) = RuleBasedQueryBuilder.extractDate(
            from: "3 weeks ago", isFuzzy: false, now: now)
        XCTAssertTrue(try XCTUnwrap(lone).hasPrefix("last:"), lone ?? "nil")
    }

    func testFractionalRollingBoundsBeatWiderTimestamps() throws {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000.125)
        let rolling = try XCTUnwrap(MessageSearch.parseQuery(
            "last:7d", contacts: nil, now: now).dateRange)
        let mixed = MessageSearch.parseQuery(
            "last:7d after:2020-01-01T00:00:00Z before:2027-01-01T00:00:00Z",
            contacts: nil, now: now)
        XCTAssertEqual(mixed.dateRange, rolling)
        let (lo, hi) = MessageSearch.exactBounds(
            for: .range(rolling), parsedLower: mixed.exactNanoLower, parsedUpper: mixed.exactNanoUpper)
        let (_, direct) = MessageSearch.dateClause(
            constraint: .range(rolling), exactLowerNanos: lo, exactUpperNanos: hi)
        let (_, indexed) = FTSSearcher.metaDateClause(
            rolling, exactLowerNanos: lo, exactUpperNanos: hi)
        for args in [direct, indexed] {
            XCTAssertEqual(args[0] as? Int64, MessageDate.nanosecondsSinceMacEpoch(from: rolling.lowerBound))
            XCTAssertEqual(args[1] as? Int64, MessageDate.nanosecondsSinceMacEpoch(from: now))
        }
    }

    @MainActor
    func testChronologicalRetryKeepsCompoundDates() async throws {
        let spy = NLStubFallbackRoutingTests.SpyTools(contactNames: ["Fixture"])
        let agent = NLAgent(runtime: NLStubFallbackRoutingTests.GarbageRuntime(), tools: spy)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        _ = await agent.answer(userQuery: "find my argument with Fixture today and 90 days ago", now: now)
        XCTAssertEqual(spy.capturedQueries.count, 2)
        let retry = try XCTUnwrap(spy.capturedQueries.last)
        XCTAssertTrue(MessageSearch.parseQuery(retry, contacts: nil, now: now).dateConstraintIsEmpty, retry)
    }

    func testScopedDistinctDatesSharingAPrefix() throws {
        let now = localGregorian.date(from: DateComponents(year: 2026, month: 9, day: 18))!
        for query in ["in May and in May 2024", "on May 1 and on May 1, 2024"] {
            let (range, _) = ScopedPersonQuery.parseWindow(from: query, now: now, calendar: localGregorian)
            let result = try XCTUnwrap(range)
            XCTAssertEqual(result.lowerBound, result.upperBound, query)
        }
    }

    func testScopedDashRangesAndSingleDayCalendar() throws {
        let now = localGregorian.date(from: DateComponents(year: 2026, month: 9, day: 18))!
        for query in ["May 1–May 10", "May 1-May 10"] {
            let (range, _) = ScopedPersonQuery.parseWindow(from: query, now: now, calendar: localGregorian)
            let result = try XCTUnwrap(range)
            XCTAssertEqual(result.lowerBound, localGregorian.date(from: DateComponents(year: 2026, month: 5, day: 1)))
            XCTAssertEqual(result.upperBound, localGregorian.date(from: DateComponents(year: 2026, month: 5, day: 11)))
        }
        var tokyo = localGregorian
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let (day, _) = ScopedPersonQuery.parseWindow(
            from: "what did I say to Fixture on May 1", now: now, calendar: tokyo)
        XCTAssertEqual(day?.lowerBound, tokyo.date(from: DateComponents(year: 2026, month: 5, day: 1)))
    }

    func testSentenceInitialMayIsNotABodyTerm() {
        let args = NeedleCallValidator.arguments(
            for: "countMessages", query: "May I see my messages from last week",
            modelArgs: [:], contactNames: [], now: Date(timeIntervalSinceReferenceDate: 800_000_000))
        XCTAssertEqual(args["in"]?.asString, "last_week")
        XCTAssertFalse(args["query"]?.asString?.lowercased().contains("may") == true)
    }
}
