//
//  ContributionHeatmapTests.swift
//  HourglassTests
//
//  Pure-transform coverage for the contribution-heatmap grid
//  (`ContributionGrid` / `IntensityThresholds`):
//    - counts → week-column layout (leading/trailing padding, 53 columns)
//    - year boundaries (Dec 31 in, Jan 1 of next year out)
//    - leap day (2024-02-29 present; absent in non-leap years)
//    - first-weekday handling (Sunday-first vs Monday-first calendars)
//    - quartile intensity levels (incl. degenerate single-day series)
//    - rolling last-365 window shape
//    - dayIndex parity with DashboardAllTimeAggregate's conversions
//
//  TZ policy (matches the repo's fixture convention): deterministic tests
//  inject a FIXED UTC Gregorian calendar; the one `Calendar.current` test
//  anchors at LOCAL NOON and asserts same-local-day round trips only — no
//  assertion in this file depends on the machine's timezone.
//

import XCTest
@testable import Hourglass

final class ContributionHeatmapTests: XCTestCase {

    // MARK: - Fixtures

    /// Deterministic calendar: Gregorian, UTC, Sunday-first, POSIX month
    /// symbols — every shape assertion below is machine-TZ independent.
    private func utcCalendar(firstWeekday: Int = 1) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.locale = Locale(identifier: "en_US_POSIX")
        cal.firstWeekday = firstWeekday
        return cal
    }

    private func day(_ year: Int, _ month: Int, _ dayOfMonth: Int, in cal: Calendar) -> Date {
        var c = DateComponents()
        c.year = year; c.month = month; c.day = dayOfMonth; c.hour = 12
        return cal.date(from: c)!
    }

    private func count(_ year: Int, _ month: Int, _ dayOfMonth: Int,
                       sent: Int32, received: Int32, in cal: Calendar) -> DailyCount {
        DailyCount(
            dayIndex: ContributionGrid.dayIndex(for: day(year, month, dayOfMonth, in: cal), calendar: cal),
            sent: sent,
            received: received
        )
    }

    private func allCells(_ grid: ContributionGrid) -> [ContributionGrid.Cell] {
        grid.weeks.flatMap { $0.cells.compactMap { $0 } }
    }

    private func cell(on date: Date, in grid: ContributionGrid, calendar: Calendar) -> ContributionGrid.Cell? {
        let idx = ContributionGrid.dayIndex(for: date, calendar: calendar)
        return allCells(grid).first { $0.dayIndex == idx }
    }

    // MARK: - Layout: year shape, padding, weekday rows

    /// 2025 (365 days), Sunday-first: Jan 1 is a Wednesday → 3 leading pads,
    /// 53 week columns, Dec 31 (Wednesday) leaves 3 trailing pads.
    func testYear2025ShapeSundayFirst() {
        let cal = utcCalendar(firstWeekday: 1)
        let grid = ContributionGrid.build(days: [], year: 2025, calendar: cal)

        XCTAssertEqual(grid.weeks.count, 53)
        XCTAssertTrue(grid.weeks.allSatisfy { $0.cells.count == 7 }, "Every column has exactly 7 slots")
        XCTAssertEqual(allCells(grid).count, 365)

        // Leading pad: rows 0–2 empty, row 3 (Wednesday) = Jan 1.
        let first = grid.weeks[0].cells
        XCTAssertNil(first[0]); XCTAssertNil(first[1]); XCTAssertNil(first[2])
        XCTAssertEqual(first[3]?.date, cal.startOfDay(for: day(2025, 1, 1, in: cal)))

        // Trailing pad: last real cell is Dec 31 on row 3; rows 4–6 empty.
        let last = grid.weeks[52].cells
        XCTAssertEqual(last[3]?.date, cal.startOfDay(for: day(2025, 12, 31, in: cal)))
        XCTAssertNil(last[4]); XCTAssertNil(last[5]); XCTAssertNil(last[6])

        // Cells are consecutive day indexes (no gaps, no duplicates).
        let indexes = allCells(grid).map(\.dayIndex)
        XCTAssertEqual(indexes, Array(indexes.first!...(indexes.first! + 364)))
    }

    /// Same year, Monday-first calendar: Jan 1 (Wednesday) is now row 2.
    func testFirstWeekdayMondayShiftsRows() {
        let cal = utcCalendar(firstWeekday: 2)
        let grid = ContributionGrid.build(days: [], year: 2025, calendar: cal)

        let first = grid.weeks[0].cells
        XCTAssertNil(first[0]); XCTAssertNil(first[1])
        XCTAssertEqual(first[2]?.date, cal.startOfDay(for: day(2025, 1, 1, in: cal)))

        // Weekday gutter follows the first weekday: row 0 = Monday.
        XCTAssertEqual(grid.weekdaySymbols[0], cal.shortWeekdaySymbols[1]) // "Mon"
        XCTAssertEqual(ContributionGrid.weekdayRowSymbols(utcCalendar(firstWeekday: 1))[0],
                       cal.shortWeekdaySymbols[0]) // Sunday-first → "Sun"
    }

    /// Leap year 2024: 366 cells, Feb 29 present; absent from 2025.
    func testLeapDay() {
        let cal = utcCalendar()
        let feb29 = count(2024, 2, 29, sent: 3, received: 4, in: cal)
        let grid2024 = ContributionGrid.build(days: [feb29], year: 2024, calendar: cal)

        XCTAssertEqual(allCells(grid2024).count, 366)
        let leapCell = cell(on: day(2024, 2, 29, in: cal), in: grid2024, calendar: cal)
        XCTAssertEqual(leapCell?.sent, 3)
        XCTAssertEqual(leapCell?.received, 4)
        XCTAssertEqual(leapCell?.total, 7)

        let grid2025 = ContributionGrid.build(days: [feb29], year: 2025, calendar: cal)
        XCTAssertEqual(allCells(grid2025).count, 365)
        XCTAssertFalse(allCells(grid2025).contains { $0.dayIndex == feb29.dayIndex })
    }

    /// Year boundary: Dec 31 belongs to its year; Jan 1 of the next year
    /// does not leak in, and counts outside the year never shape levels'
    /// placement inside it.
    func testYearBoundary() {
        let cal = utcCalendar()
        let dec31 = count(2024, 12, 31, sent: 5, received: 0, in: cal)
        let jan1 = count(2025, 1, 1, sent: 7, received: 0, in: cal)
        let grid = ContributionGrid.build(days: [dec31, jan1], year: 2024, calendar: cal)

        XCTAssertNotNil(cell(on: day(2024, 12, 31, in: cal), in: grid, calendar: cal))
        XCTAssertFalse(allCells(grid).contains { $0.dayIndex == jan1.dayIndex })
        XCTAssertEqual(cell(on: day(2024, 12, 31, in: cal), in: grid, calendar: cal)?.total, 5)
        XCTAssertEqual(grid.maxTotal, 5, "maxTotal is window-scoped — Jan 1's 7 is outside")
    }

    /// Month labels hang on the week containing each month's 1st: 12 labels
    /// across a full year, in calendar order.
    func testMonthLabels() {
        let cal = utcCalendar()
        let grid = ContributionGrid.build(days: [], year: 2025, calendar: cal)
        let labels = grid.weeks.compactMap(\.monthLabel)
        XCTAssertEqual(labels, ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
                                "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"])
        XCTAssertEqual(grid.weeks[0].monthLabel, "Jan")
    }

    // MARK: - Intensity levels

    /// Nearest-rank quartiles over nonzero totals: [1…8] → q25=2, q50=4, q75=6.
    func testQuartileLevels() {
        let cal = utcCalendar()
        let days = (1...8).map { i in
            count(2025, 3, i, sent: Int32(i), received: 0, in: cal)
        }
        let t = IntensityThresholds.quartiles(of: days)
        XCTAssertEqual(t, IntensityThresholds(q25: 2, q50: 4, q75: 6))

        XCTAssertEqual(t.level(forTotal: 0), 0)
        XCTAssertEqual(t.level(forTotal: 1), 1)
        XCTAssertEqual(t.level(forTotal: 2), 2)
        XCTAssertEqual(t.level(forTotal: 3), 2)
        XCTAssertEqual(t.level(forTotal: 4), 3)
        XCTAssertEqual(t.level(forTotal: 5), 3)
        XCTAssertEqual(t.level(forTotal: 6), 4)
        XCTAssertEqual(t.level(forTotal: 400), 4)

        // And the built grid carries those levels on the right cells.
        let grid = ContributionGrid.build(days: days, year: 2025, calendar: cal)
        XCTAssertEqual(cell(on: day(2025, 3, 1, in: cal), in: grid, calendar: cal)?.level, 1)
        XCTAssertEqual(cell(on: day(2025, 3, 8, in: cal), in: grid, calendar: cal)?.level, 4)
        XCTAssertEqual(cell(on: day(2025, 3, 20, in: cal), in: grid, calendar: cal)?.level, 0)
    }

    /// A person's single active day is their own maximum → full intensity,
    /// never the palest bucket.
    func testDegenerateSingleDayIsMaxIntensity() {
        let cal = utcCalendar()
        let days = [count(2025, 6, 10, sent: 2, received: 1, in: cal)]
        let grid = ContributionGrid.build(days: days, year: 2025, calendar: cal)
        XCTAssertEqual(cell(on: day(2025, 6, 10, in: cal), in: grid, calendar: cal)?.level, 4)
    }

    /// Thresholds are caller-suppliable (the profile card computes them once
    /// over ALL-TIME data so colors stay stable across year flips).
    func testInjectedThresholdsOverrideWindowQuartiles() {
        let cal = utcCalendar()
        // In-window data would make 10 the max (level 4)…
        let days = [count(2025, 2, 2, sent: 10, received: 0, in: cal)]
        // …but all-time thresholds say 10 is below this person's q25.
        let allTime = IntensityThresholds(q25: 50, q50: 100, q75: 200)
        let grid = ContributionGrid.build(days: days, year: 2025, calendar: cal, thresholds: allTime)
        XCTAssertEqual(cell(on: day(2025, 2, 2, in: cal), in: grid, calendar: cal)?.level, 1)
    }

    // MARK: - Rolling last-365 window

    func testRolling365Window() {
        let cal = utcCalendar()
        let end = day(2026, 5, 20, in: cal)
        let endIdx = ContributionGrid.dayIndex(for: end, calendar: cal)
        let days = [
            DailyCount(dayIndex: endIdx, sent: 1, received: 1),
            DailyCount(dayIndex: endIdx - 364, sent: 2, received: 0),  // first day IN
            DailyCount(dayIndex: endIdx - 365, sent: 9, received: 9),  // one day OUT
        ]
        let grid = ContributionGrid.build(days: days, last365EndingAt: end, calendar: cal)

        let cells = allCells(grid)
        XCTAssertEqual(cells.count, 365)
        XCTAssertEqual(cells.first?.dayIndex, endIdx - 364)
        XCTAssertEqual(cells.last?.dayIndex, endIdx)
        XCTAssertEqual(cells.first?.total, 2)
        XCTAssertEqual(cells.last?.total, 2)
        XCTAssertFalse(cells.contains { $0.dayIndex == endIdx - 365 })

        // First column is week-aligned: pads (if any) then the first cell
        // sits on its true weekday row.
        let firstWeek = grid.weeks[0].cells
        let firstCellRow = firstWeek.firstIndex(where: { $0 != nil })!
        XCTAssertEqual(
            firstCellRow,
            ContributionGrid.row(for: cells.first!.date, calendar: cal)
        )
        // Trailing pads only after the end date.
        let lastWeek = grid.weeks.last!.cells
        if let lastCellRow = lastWeek.lastIndex(where: { $0 != nil }) {
            XCTAssertEqual(lastWeek[lastCellRow]?.dayIndex, endIdx)
        } else {
            XCTFail("Last week has no cells")
        }
    }

    // MARK: - dayIndex conversions

    /// The component's conversions must agree with
    /// `DashboardAllTimeAggregate`'s instance conversions — same anchor
    /// (2001-01-01 local midnight), same calendar math.
    func testDayIndexParityWithAggregate() {
        let cal = utcCalendar()
        let aggregate = DashboardAllTimeAggregate(
            calendar: cal,
            dailyOverview: [],
            allTimeChats: 0,
            allTimeOldest: nil,
            allTimeNewest: nil,
            contactSeries: [],
            groupSeries: []
        )
        for date in [
            day(2001, 1, 1, in: cal),
            day(2016, 2, 29, in: cal),
            day(2024, 12, 31, in: cal),
            day(2026, 5, 22, in: cal),
        ] {
            let mine = ContributionGrid.dayIndex(for: date, calendar: cal)
            XCTAssertEqual(mine, aggregate.dayIndex(for: date), "dayIndex diverged for \(date)")
            XCTAssertEqual(
                ContributionGrid.date(forDayIndex: mine, calendar: cal),
                aggregate.date(forDayIndex: mine),
                "date(forDayIndex:) diverged for \(date)"
            )
        }
    }

    /// TZ-robust Calendar.current round trip, anchored at LOCAL NOON per the
    /// repo's fixture convention: the grid cell for a local-noon instant
    /// lands on the same LOCAL calendar day in every machine timezone.
    func testLocalCalendarRoundTripAtLocalNoon() {
        let cal = Calendar.current
        var c = DateComponents()
        c.year = 2026; c.month = 5; c.day = 22; c.hour = 12
        let localNoon = cal.date(from: c)!

        let idx = ContributionGrid.dayIndex(for: localNoon, calendar: cal)
        let back = ContributionGrid.date(forDayIndex: idx, calendar: cal)
        XCTAssertTrue(cal.isDate(back, inSameDayAs: localNoon),
                      "dayIndex must round-trip to the instant's local day")

        let days = [DailyCount(dayIndex: idx, sent: 4, received: 6)]
        let grid = ContributionGrid.build(days: days, year: 2026, calendar: cal)
        let found = allCells(grid).first { $0.dayIndex == idx }
        XCTAssertEqual(found?.total, 10)
        XCTAssertTrue(cal.isDate(found!.date, inSameDayAs: localNoon))
    }

    /// Year bounds come from the calendar's OWN year interval — a
    /// hand-built "month 12, day 31" end date does not exist in 13-month
    /// calendars (Hebrew) and normalizes into the NEXT year in others
    /// (Persian). Pin: first/last day of the bounds are IN the requested
    /// year, the day after is the next year, and the built grid covers
    /// the span exactly once. (Codex review, 2026-12-08.)
    func testYearBoundsInNonGregorianCalendars() {
        func fixed(_ id: Calendar.Identifier) -> Calendar {
            var cal = Calendar(identifier: id)
            cal.timeZone = TimeZone(identifier: "UTC")!
            cal.locale = Locale(identifier: "en_US_POSIX")
            return cal
        }
        for (cal, year) in [(fixed(.hebrew), 5784), (fixed(.persian), 1404), (fixed(.gregorian), 2025)] {
            guard let bounds = ContributionGrid.dayIndexBounds(ofYear: year, calendar: cal) else {
                XCTFail("No year bounds for \(cal.identifier) \(year)")
                continue
            }
            let first = ContributionGrid.date(forDayIndex: bounds.lo, calendar: cal)
            let last = ContributionGrid.date(forDayIndex: bounds.hi, calendar: cal)
            let next = ContributionGrid.date(forDayIndex: bounds.hi + 1, calendar: cal)
            XCTAssertEqual(cal.component(.year, from: first), year, "\(cal.identifier) start leaked out of year")
            XCTAssertEqual(cal.component(.year, from: last), year, "\(cal.identifier) end leaked out of year")
            XCTAssertEqual(cal.component(.year, from: next), year + 1, "\(cal.identifier) hi+1 must be next year")

            let grid = ContributionGrid.build(days: [], year: year, calendar: cal)
            XCTAssertEqual(
                allCells(grid).count,
                Int(bounds.hi - bounds.lo) + 1,
                "\(cal.identifier) grid must cover the year span exactly once"
            )
        }
    }

    // MARK: - Years helper

    /// `yearStarts` spans the series inclusively (gap years included) and
    /// every element is its year's own first day.
    func testYearStartsSpanSeriesInclusive() {
        let cal = utcCalendar()
        let days = [
            count(2022, 11, 5, sent: 1, received: 0, in: cal),
            count(2025, 2, 1, sent: 1, received: 0, in: cal),
        ]
        let starts = ContributionGrid.yearStarts(in: days, calendar: cal)
        XCTAssertEqual(starts.map { cal.component(.year, from: $0) }, [2022, 2023, 2024, 2025])
        for start in starts {
            XCTAssertEqual(cal.dateInterval(of: .year, for: start)?.start, start,
                           "Each chip identity must be its year's first instant")
        }
        XCTAssertEqual(ContributionGrid.yearStarts(in: [], calendar: cal), [])
    }

    /// Era safety (Japanese calendar): Heisei 30 (2018) and Reiwa 7 (2025)
    /// both exist in one series — identity by DATE keeps them distinct
    /// (the bare year numbers would collide/misresolve across eras), and
    /// the date-keyed builder lands each count in its own year's grid.
    /// (Codex review round 2, 2026-12-08.)
    func testYearStartsAreEraSafeInJapaneseCalendar() {
        var cal = Calendar(identifier: .japanese)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.locale = Locale(identifier: "en_US_POSIX")

        // Gregorian instants, independent of the Japanese year numbering.
        var g = Calendar(identifier: .gregorian)
        g.timeZone = TimeZone(identifier: "UTC")!
        g.locale = Locale(identifier: "en_US_POSIX")
        let june2018 = g.date(from: DateComponents(year: 2018, month: 6, day: 10, hour: 12))!
        let june2025 = g.date(from: DateComponents(year: 2025, month: 6, day: 10, hour: 12))!

        let days = [
            DailyCount(dayIndex: ContributionGrid.dayIndex(for: june2018, calendar: cal), sent: 3, received: 0),
            DailyCount(dayIndex: ContributionGrid.dayIndex(for: june2025, calendar: cal), sent: 0, received: 5),
        ]

        let starts = ContributionGrid.yearStarts(in: days, calendar: cal)
        XCTAssertEqual(starts.count, 8, "2018…2025 inclusive — spanning the Heisei→Reiwa era change")
        XCTAssertEqual(starts, starts.sorted(), "Ascending")
        XCTAssertEqual(Set(starts).count, starts.count, "Distinct identities across eras")

        // The first and last chips contain their respective messages.
        let first = ContributionGrid.build(days: days, yearStartingAt: starts.first!, calendar: cal)
        let last = ContributionGrid.build(days: days, yearStartingAt: starts.last!, calendar: cal)
        XCTAssertEqual(first.maxTotal, 3, "Heisei 30 grid must carry the 2018 messages")
        XCTAssertEqual(last.maxTotal, 5, "Reiwa 7 grid must carry the 2025 messages")

        // Era-safe round trip: each chip's grid covers its own interval.
        for start in starts {
            let interval = cal.dateInterval(of: .year, for: start)!
            let grid = ContributionGrid.build(days: days, yearStartingAt: start, calendar: cal)
            let cells = allCells(grid)
            XCTAssertEqual(cells.first?.dayIndex,
                           ContributionGrid.dayIndex(for: interval.start, calendar: cal))
            XCTAssertEqual(cells.last?.dayIndex,
                           ContributionGrid.dayIndex(for: interval.end, calendar: cal) - 1)
        }

        // LABELS: the era-TRANSITION year (Gregorian 2019 = Heisei 31 →
        // Reiwa 1) must not read as a bare Jan-1 "31" — both halves get
        // era-qualified names. Non-transition years keep the plain number.
        let locale = Locale(identifier: "en_US_POSIX")
        let transitionStart = starts[1] // 2019's year start (series begins 2018)
        let transitionLabel = ContributionGrid.yearLabel(
            startingAt: transitionStart, calendar: cal, locale: locale
        )
        let halves = transitionLabel.components(separatedBy: " / ")
        guard halves.count == 2 else {
            XCTFail("Era-transition year must label both halves, got \(transitionLabel)")
            return
        }
        XCTAssertTrue(halves[0].contains("Heisei") && halves[0].contains("31"),
                      "First half must be era-qualified Heisei 31, got \(transitionLabel)")
        XCTAssertTrue(halves[1].contains("Reiwa") && halves[1].contains("1")
                        && !halves[1].contains("31"),
                      "Second half must be era-qualified Reiwa 1, got \(transitionLabel)")

        let plainLabel = ContributionGrid.yearLabel(
            startingAt: starts.first!, calendar: cal, locale: locale
        )
        XCTAssertEqual(plainLabel, "30", "Non-transition Heisei 30 stays a plain number")
        XCTAssertEqual(ContributionGrid.yearLabel(
            startingAt: starts.last!, calendar: cal, locale: locale
        ), "7", "Non-transition Reiwa 7 stays a plain number")
    }
}
