//
//  ContributionHeatmap.swift
//  Hourglass — Dashboard components
//
//  GitHub-contributions-style calendar heatmap for ONE conversation partner:
//  week columns × 7 weekday rows, each cell colored by that day's message
//  volume. Feeds straight off the per-contact day-bucketed series the
//  dashboard already preloads (`DashboardAllTimeAggregate.contactSeries`),
//  so rendering a person's heatmap costs no SQL at all.
//
//  Two layers:
//
//    • `ContributionGrid`   — PURE transform: `[DailyCount]` + a calendar
//      year (or a rolling 365-day window) → padded week columns with a
//      0–4 intensity level per cell. No SwiftUI; fully unit-testable. The
//      transform deliberately stays more general than today's single
//      consumer (the profile card uses calendar years; the rolling window
//      is part of the tested API for future windows).
//    • `ContributionHeatmap` — the Canvas-drawn view: month labels on top,
//      Mon/Wed/Fri gutter labels, Less→More legend, hover tooltip with the
//      date + sent/received breakdown. One Canvas (not 365 views) so the
//      grid is a single draw call and hover costs no re-layout.
//
//  INTENSITY SCALE (justified): 5 steps — level 0 is "no messages", levels
//  1–4 are QUARTILES OF THE PERSON'S OWN NONZERO DAYS, computed over their
//  ENTIRE history (not just the displayed year). Why quartiles and not fixed
//  thresholds: daily volume varies by 2 orders of magnitude between a top
//  texter (peaks of 300+/day) and a casual one (peaks of 8/day) — any fixed
//  cut either saturates the former or flatlines the latter. Why all-time and
//  not per-year: the same count must map to the same color while the user
//  flips between years, or the year picker silently rescales meaning.
//  Mapping: total >= q75 → 4, >= q50 → 3, >= q25 → 2, else 1 (a person's
//  single-max day always renders at full intensity, even degenerate series).
//
//  DAY BUCKETING: identical to the rest of the dashboard — `dayIndex` is
//  the count of LOCAL calendar days since 2001-01-01 local midnight, the
//  exact convention `DashboardAllTimeAggregate.dayIndex(for:)` uses (a
//  parity unit test pins them together). Conversions are duplicated here
//  (small, pure) rather than reaching into the aggregate so the component
//  stays renderable from plain `[DailyCount]` fixtures.
//

import SwiftUI

// MARK: - Intensity thresholds

/// Quartile cut points over a person's NONZERO daily totals. See the header
/// for why quartiles (per-person relative) and why all-time (stable across
/// year navigation).
public struct IntensityThresholds: Sendable, Equatable {
    public let q25: Int
    public let q50: Int
    public let q75: Int

    public init(q25: Int, q50: Int, q75: Int) {
        self.q25 = q25
        self.q50 = q50
        self.q75 = q75
    }

    /// Nearest-rank quartiles of the nonzero per-day totals. An empty /
    /// all-zero series yields (1,1,1) — levels are then never consulted for
    /// a zero day, and any nonzero day maps to 4 (it IS the person's max).
    public static func quartiles(of days: [DailyCount]) -> IntensityThresholds {
        let totals = days
            .map { Int($0.sent) + Int($0.received) }
            .filter { $0 > 0 }
            .sorted()
        guard !totals.isEmpty else { return IntensityThresholds(q25: 1, q50: 1, q75: 1) }
        func nearestRank(_ p: Double) -> Int {
            let rank = Swift.max(1, Int((p * Double(totals.count)).rounded(.up)))
            return totals[Swift.min(rank, totals.count) - 1]
        }
        return IntensityThresholds(
            q25: nearestRank(0.25),
            q50: nearestRank(0.50),
            q75: nearestRank(0.75)
        )
    }

    /// 0 = empty, 1–4 = quartile bucket. `>=` comparisons so the max day
    /// (== q75 in degenerate distributions) renders at full intensity.
    public func level(forTotal total: Int) -> Int {
        if total <= 0 { return 0 }
        if total >= q75 { return 4 }
        if total >= q50 { return 3 }
        if total >= q25 { return 2 }
        return 1
    }
}

// MARK: - Grid model (pure)

/// The laid-out week-column grid for one display window. PURE value type —
/// built by the static `build` functions, consumed by the view.
public struct ContributionGrid: Sendable, Equatable {

    public struct Cell: Sendable, Equatable {
        public let dayIndex: Int32
        public let date: Date
        public let sent: Int
        public let received: Int
        /// 0–4; see `IntensityThresholds.level(forTotal:)`.
        public let level: Int

        public var total: Int { sent + received }
    }

    public struct Week: Sendable, Equatable {
        /// Exactly 7 slots; row 0 is the calendar's `firstWeekday`. `nil` =
        /// padding outside the display window (before Jan 1 / after Dec 31
        /// or after the rolling window's end).
        public let cells: [Cell?]
        /// Short month symbol ("Jan") when the 1st of a month falls inside
        /// this week — the column GitHub hangs the label over.
        public let monthLabel: String?
    }

    public let weeks: [Week]
    public let thresholds: IntensityThresholds
    /// Weekday gutter labels in ROW order (row 0 = `calendar.firstWeekday`).
    public let weekdaySymbols: [String]
    /// Largest per-day total inside the window (tooltip/legend copy).
    public let maxTotal: Int
    /// The calendar the grid was BUILT with. The view's tooltip and
    /// VoiceOver date formatting must use this (not the process default)
    /// — cell dates are midnights in THIS calendar's time zone, and a
    /// system-zone formatter can announce the neighboring day. (Codex
    /// review round 4, 2026-12-08.)
    public let calendar: Calendar

    // MARK: Day-index conversions (parity-pinned to DashboardAllTimeAggregate)

    /// 2001-01-01 at local midnight in `calendar` — the same anchor
    /// `DashboardAllTimeAggregate` uses. A unit test asserts parity.
    public static func anchor(in calendar: Calendar) -> Date {
        var c = DateComponents()
        c.year = 2001; c.month = 1; c.day = 1
        return calendar.date(from: c) ?? Date(timeIntervalSinceReferenceDate: 0)
    }

    public static func dayIndex(for date: Date, calendar: Calendar) -> Int32 {
        let comps = calendar.dateComponents([.day], from: anchor(in: calendar), to: date)
        return Int32(comps.day ?? 0)
    }

    public static func date(forDayIndex dayIndex: Int32, calendar: Calendar) -> Date {
        calendar.date(byAdding: .day, value: Int(dayIndex), to: anchor(in: calendar))
            ?? anchor(in: calendar)
    }

    /// The START DATE of every calendar year spanned by the series
    /// (inclusive, even gap years — an empty chip renders an honest
    /// all-empty grid). Ascending.
    ///
    /// Identity is the DATE, not the bare year NUMBER: in era-based
    /// calendars (Japanese) `component(.year)` is era-relative — Heisei 30
    /// and Reiwa 30 are both "30" — so reconstructing a grid from the
    /// number alone can land in the wrong era and render an empty year.
    /// (Codex review round 2, 2026-12-08.)
    public static func yearStarts(in days: [DailyCount], calendar: Calendar) -> [Date] {
        guard let first = days.first, let last = days.last else { return [] }
        let firstDate = date(forDayIndex: first.dayIndex, calendar: calendar)
        let lastDate = date(forDayIndex: last.dayIndex, calendar: calendar)
        guard var cursor = calendar.dateInterval(of: .year, for: firstDate)?.start else {
            return []
        }
        var out: [Date] = []
        while cursor <= lastDate {
            out.append(cursor)
            // `interval.end` is the NEXT year's first instant; the guard
            // keeps a degenerate calendar from looping forever.
            guard let interval = calendar.dateInterval(of: .year, for: cursor),
                  interval.end > cursor else { break }
            cursor = interval.end
        }
        return out
    }

    // MARK: Builders

    /// First day … last day of `year`, as inclusive day indexes, derived
    /// from the CALENDAR'S OWN year interval. Never hand-build a
    /// "month 12, day 31" end date: that components combination does not
    /// exist in 13-month calendars (Hebrew) and Foundation normalizes it
    /// into the FOLLOWING year for others (Persian) — which would
    /// double-count or drop days across year chips. (Codex review,
    /// 2026-12-08.)
    public static func dayIndexBounds(
        ofYear year: Int,
        calendar: Calendar
    ) -> (lo: Int32, hi: Int32)? {
        var comps = DateComponents()
        comps.year = year; comps.month = 1; comps.day = 1
        guard let anchor = calendar.date(from: comps),
              let interval = calendar.dateInterval(of: .year, for: anchor) else {
            return nil
        }
        // `interval.end` is the NEXT year's first local midnight → its
        // dayIndex minus one is this year's last day.
        return (
            lo: dayIndex(for: interval.start, calendar: calendar),
            hi: dayIndex(for: interval.end, calendar: calendar) - 1
        )
    }

    /// One full calendar year (e.g. Jan 1 … Dec 31 in Gregorian),
    /// identified by its year NUMBER in the calendar's current era.
    /// Prefer `build(days:yearStartingAt:…)` with a date from
    /// `yearStarts(in:calendar:)` when navigating a series — it is
    /// era-unambiguous. This numeric form backs tests/previews.
    public static func build(
        days: [DailyCount],
        year: Int,
        calendar: Calendar,
        thresholds: IntensityThresholds? = nil
    ) -> ContributionGrid {
        guard let bounds = dayIndexBounds(ofYear: year, calendar: calendar) else {
            return ContributionGrid(weeks: [], thresholds: thresholds ?? .quartiles(of: days),
                                    weekdaySymbols: weekdayRowSymbols(calendar), maxTotal: 0,
                                    calendar: calendar)
        }
        return build(
            days: days,
            loIdx: bounds.lo,
            hiIdx: bounds.hi,
            calendar: calendar,
            thresholds: thresholds ?? .quartiles(of: days)
        )
    }

    /// Display label for the year starting at `yearStart`. Plain year
    /// number normally; when the year CROSSES AN ERA BOUNDARY (Japanese
    /// calendar: Gregorian 2019 runs Heisei 31 → Reiwa 1) the bare
    /// Jan-1 number would mislabel most of the year, so both halves are
    /// era-qualified: "Heisei 31 / Reiwa 1". (Codex review round 3,
    /// 2026-12-08.)
    public static func yearLabel(
        startingAt yearStart: Date,
        calendar: Calendar,
        locale: Locale = .current
    ) -> String {
        guard let interval = calendar.dateInterval(of: .year, for: yearStart) else {
            return String(calendar.component(.year, from: yearStart))
        }
        let lastInstant = interval.end.addingTimeInterval(-1)
        let startEra = calendar.component(.era, from: interval.start)
        let endEra = calendar.component(.era, from: lastInstant)
        if startEra == endEra {
            return String(calendar.component(.year, from: interval.start))
        }
        let f = DateFormatter()
        f.calendar = calendar
        // The formatter's OWN time zone wins over the calendar's — left
        // at the system default it shifts a midnight year-start back
        // into the previous local day, and across an era boundary that
        // misnames the era ("30 Heisei" for Heisei 31's first day).
        f.timeZone = calendar.timeZone
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate("Gy")
        return "\(f.string(from: interval.start)) / \(f.string(from: lastInstant))"
    }

    /// One full calendar year — the year CONTAINING `yearStart` (callers
    /// pass an element of `yearStarts(in:calendar:)`). Era-safe: the date
    /// pins the exact year even where year numbers repeat across eras.
    public static func build(
        days: [DailyCount],
        yearStartingAt yearStart: Date,
        calendar: Calendar,
        thresholds: IntensityThresholds? = nil
    ) -> ContributionGrid {
        guard let interval = calendar.dateInterval(of: .year, for: yearStart) else {
            return ContributionGrid(weeks: [], thresholds: thresholds ?? .quartiles(of: days),
                                    weekdaySymbols: weekdayRowSymbols(calendar), maxTotal: 0,
                                    calendar: calendar)
        }
        return build(
            days: days,
            loIdx: dayIndex(for: interval.start, calendar: calendar),
            hiIdx: dayIndex(for: interval.end, calendar: calendar) - 1,
            calendar: calendar,
            thresholds: thresholds ?? .quartiles(of: days)
        )
    }

    /// Rolling window of the 365 days ENDING at `end` (inclusive) — the
    /// GitHub "last year" shape. No in-app consumer today (the profile
    /// card navigates calendar years); kept as part of the pure transform
    /// API, pinned by `ContributionHeatmapTests.testRolling365Window`.
    public static func build(
        days: [DailyCount],
        last365EndingAt end: Date,
        calendar: Calendar,
        thresholds: IntensityThresholds? = nil
    ) -> ContributionGrid {
        let hi = dayIndex(for: end, calendar: calendar)
        return build(
            days: days,
            loIdx: hi - 364,
            hiIdx: hi,
            calendar: calendar,
            thresholds: thresholds ?? .quartiles(of: days)
        )
    }

    /// Core walk: lay `[loIdx, hiIdx]` into week columns. The first column
    /// is padded back to the calendar's `firstWeekday`; the last is padded
    /// forward to 7 rows.
    static func build(
        days: [DailyCount],
        loIdx: Int32,
        hiIdx: Int32,
        calendar: Calendar,
        thresholds: IntensityThresholds
    ) -> ContributionGrid {
        guard loIdx <= hiIdx else {
            return ContributionGrid(weeks: [], thresholds: thresholds,
                                    weekdaySymbols: weekdayRowSymbols(calendar), maxTotal: 0,
                                    calendar: calendar)
        }

        // Counts by dayIndex for O(1) lookup during the walk.
        var byIndex: [Int32: (sent: Int, received: Int)] = [:]
        byIndex.reserveCapacity(days.count)
        for d in days where d.dayIndex >= loIdx && d.dayIndex <= hiIdx {
            // Series are message-unique upstream; defensive sum if not.
            let prev = byIndex[d.dayIndex] ?? (0, 0)
            byIndex[d.dayIndex] = (prev.sent + Int(d.sent), prev.received + Int(d.received))
        }

        var weeks: [Week] = []
        var current: [Cell?] = []
        var currentMonthLabel: String? = nil
        var maxTotal = 0

        var date = Self.date(forDayIndex: loIdx, calendar: calendar)
        let shortMonths = calendar.shortMonthSymbols

        // Leading pad: rows before the first day's weekday row.
        let firstRow = row(for: date, calendar: calendar)
        current.append(contentsOf: Array(repeating: nil, count: firstRow))

        var idx = loIdx
        while idx <= hiIdx {
            let counts = byIndex[idx] ?? (0, 0)
            let total = counts.sent + counts.received
            maxTotal = Swift.max(maxTotal, total)
            current.append(Cell(
                dayIndex: idx,
                date: date,
                sent: counts.sent,
                received: counts.received,
                level: thresholds.level(forTotal: total)
            ))
            if calendar.component(.day, from: date) == 1 {
                let m = calendar.component(.month, from: date)
                currentMonthLabel = shortMonths[(m - 1 + shortMonths.count) % shortMonths.count]
            }
            if current.count == 7 {
                weeks.append(Week(cells: current, monthLabel: currentMonthLabel))
                current = []
                currentMonthLabel = nil
            }
            idx += 1
            date = calendar.date(byAdding: .day, value: 1, to: date) ?? date
        }
        if !current.isEmpty {
            current.append(contentsOf: Array(repeating: nil, count: 7 - current.count))
            weeks.append(Week(cells: current, monthLabel: currentMonthLabel))
        }

        return ContributionGrid(
            weeks: weeks,
            thresholds: thresholds,
            weekdaySymbols: weekdayRowSymbols(calendar),
            maxTotal: maxTotal,
            calendar: calendar
        )
    }

    /// Which of the 7 grid rows a date lands on: 0 = `calendar.firstWeekday`.
    static func row(for date: Date, calendar: Calendar) -> Int {
        let weekday = calendar.component(.weekday, from: date) // 1…7, 1 = Sunday
        return ((weekday - calendar.firstWeekday) % 7 + 7) % 7
    }

    static func weekdayRowSymbols(_ calendar: Calendar) -> [String] {
        let symbols = calendar.shortWeekdaySymbols // indexed 0 = Sunday
        return (0..<7).map { row in
            symbols[((calendar.firstWeekday - 1 + row) % 7 + 7) % 7]
        }
    }
}

// MARK: - Heatmap view

/// The Canvas-drawn contribution grid. Sized intrinsically from `cellSize` /
/// `cellSpacing` — parents place it, we never stretch cells.
struct ContributionHeatmap: View {

    let grid: ContributionGrid

    /// Render-proof / preview seam: pretend this day is hovered so static
    /// renders (ImageRenderer) can show the tooltip. Never set in-app.
    var forcedTooltipDayIndex: Int32? = nil

    /// Cell geometry — fixed at the full "profile card" size.
    private let cellSize: CGFloat = 11
    private let cellSpacing: CGFloat = 3
    private let cellRadius: CGFloat = 2.5

    @State private var hoveredDayIndex: Int32? = nil

    private var gridWidth: CGFloat {
        guard !grid.weeks.isEmpty else { return 0 }
        return CGFloat(grid.weeks.count) * (cellSize + cellSpacing) - cellSpacing
    }
    private var gridHeight: CGFloat {
        7 * (cellSize + cellSpacing) - cellSpacing
    }

    /// Fill opacities per level (index 0–4) over `Color.accentColor`; the
    /// empty level draws in `Color.primary` like `ProportionalBar`'s track.
    private let levelOpacities: [Double] = [0.0, 0.26, 0.48, 0.72, 1.0]
    private let emptyOpacity: Double = 0.055

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            monthLabels
                .padding(.leading, weekdayGutterWidth)
            HStack(alignment: .top, spacing: Space.sm) {
                weekdayLabels
                canvas
            }
            legend
                .padding(.leading, weekdayGutterWidth)
                .padding(.top, 2)
        }
        .overlay(alignment: .topLeading) {
            if let cell = tooltipCell {
                tooltip(for: cell)
                    .offset(tooltipOffset(for: cell))
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
    }

    // MARK: Canvas

    private var canvas: some View {
        Canvas { ctx, _ in
            let active = tooltipCell?.dayIndex
            for (w, week) in grid.weeks.enumerated() {
                let x = CGFloat(w) * (cellSize + cellSpacing)
                for (r, cell) in week.cells.enumerated() {
                    guard let cell else { continue }
                    let y = CGFloat(r) * (cellSize + cellSpacing)
                    let rect = CGRect(x: x, y: y, width: cellSize, height: cellSize)
                    let path = Path(roundedRect: rect, cornerRadius: cellRadius)
                    if cell.level == 0 {
                        ctx.fill(path, with: .color(Color.primary.opacity(emptyOpacity)))
                    } else {
                        ctx.fill(path, with: .color(
                            Color.accentColor.opacity(levelOpacities[cell.level])
                        ))
                    }
                    if active == cell.dayIndex {
                        ctx.stroke(path, with: .color(Color.primary.opacity(0.65)), lineWidth: 1)
                    }
                }
            }
        }
        .frame(width: gridWidth, height: gridHeight)
        .onContinuousHover { phase in
            switch phase {
            case .active(let p):
                hoveredDayIndex = cellAt(p)?.dayIndex
            case .ended:
                hoveredDayIndex = nil
            }
        }
        .accessibilityLabel("Messaging activity calendar")
        // The per-day detail is hover-only visually; give VoiceOver the
        // period's substance instead of a bare title (Codex review
        // round 3). A full per-day accessibility rotor is a candidate
        // follow-up with design.
        .accessibilityValue(accessibilitySummary)
    }

    /// Spoken summary of the displayed window: total, active days, and
    /// the busiest day.
    private var accessibilitySummary: String {
        var total = 0
        var activeDays = 0
        var busiest: ContributionGrid.Cell? = nil
        for week in grid.weeks {
            for cell in week.cells {
                guard let cell, cell.total > 0 else { continue }
                total += cell.total
                activeDays += 1
                if cell.total > (busiest?.total ?? 0) { busiest = cell }
            }
        }
        guard let busiest, total > 0 else { return "No messages in this period" }
        let busiestDay = cellDateFormatter.string(from: busiest.date)
        return "\(total) messages across \(activeDays) active day\(activeDays == 1 ? "" : "s"), "
            + "busiest \(busiestDay) with \(busiest.total)"
    }

    private func cellAt(_ p: CGPoint) -> ContributionGrid.Cell? {
        let stride = cellSize + cellSpacing
        let w = Int(p.x / stride)
        let r = Int(p.y / stride)
        guard w >= 0, w < grid.weeks.count, r >= 0, r < 7 else { return nil }
        // Ignore the spacing gutter so the tooltip doesn't flicker between cells.
        guard p.x - CGFloat(w) * stride <= cellSize,
              p.y - CGFloat(r) * stride <= cellSize else { return nil }
        return grid.weeks[w].cells[r]
    }

    // MARK: Labels

    private var weekdayGutterWidth: CGFloat {
        30 + Space.sm
    }

    /// Month labels hung over the week column containing each month's 1st.
    /// Collision rule: skip a label if it would start < 24pt after the
    /// previous one (only ever bites on tiny cell sizes).
    private var monthLabels: some View {
        var positions: [(label: String, x: CGFloat)] = []
        var lastX: CGFloat = -1_000
        for (w, week) in grid.weeks.enumerated() {
            guard let label = week.monthLabel else { continue }
            let x = CGFloat(w) * (cellSize + cellSpacing)
            if x - lastX >= 24 {
                positions.append((label, x))
                lastX = x
            }
        }
        return ZStack(alignment: .topLeading) {
            Color.clear.frame(width: max(gridWidth, 1), height: 12)
            ForEach(positions, id: \.x) { pos in
                Text(pos.label)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
                    .offset(x: pos.x)
            }
        }
        .frame(height: 12)
    }

    /// Mon/Wed/Fri-style gutter: label rows 1, 3, 5 (GitHub's pattern,
    /// expressed relative to whatever the local first weekday is).
    private var weekdayLabels: some View {
        VStack(alignment: .trailing, spacing: cellSpacing) {
            ForEach(0..<7, id: \.self) { row in
                // `.secondary`, not `.tertiary` — tertiary text at this
                // size measured ~2.3:1 against the dark card background
                // (Codex review, 2026-12-08).
                Text(row % 2 == 1 ? grid.weekdaySymbols[row] : "")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: cellSize, alignment: .trailing)
            }
        }
    }

    private var legend: some View {
        HStack(spacing: 4) {
            Text("Less")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
            ForEach(0..<5, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(level == 0
                          ? Color.primary.opacity(emptyOpacity)
                          : Color.accentColor.opacity(levelOpacities[level]))
                    .frame(width: 9, height: 9)
            }
            Text("More")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Tooltip

    private var tooltipCell: ContributionGrid.Cell? {
        if let hoveredDayIndex {
            return cellLookup(hoveredDayIndex)
        }
        if let forcedTooltipDayIndex {
            return cellLookup(forcedTooltipDayIndex)
        }
        return nil
    }

    private func cellLookup(_ dayIndex: Int32) -> ContributionGrid.Cell? {
        for week in grid.weeks {
            for cell in week.cells {
                if let cell, cell.dayIndex == dayIndex { return cell }
            }
        }
        return nil
    }

    /// Tooltip/VoiceOver date formatter, pinned to the GRID's calendar
    /// and time zone — cell dates are midnights in that zone, and a
    /// process-default formatter could announce the neighboring day
    /// after a system time-zone change. (Codex review round 4.)
    private var cellDateFormatter: DateFormatter {
        let f = DateFormatter()
        f.calendar = grid.calendar
        f.timeZone = grid.calendar.timeZone
        f.dateFormat = "EEE, MMM d, yyyy"
        return f
    }

    private func tooltip(for cell: ContributionGrid.Cell) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(cellDateFormatter.string(from: cell.date))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.primary)
            if cell.total == 0 {
                Text("No messages")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("\(cell.total) message\(cell.total == 1 ? "" : "s")")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text("\(cell.sent) sent · \(cell.received) received")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, Space.sm)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: Radius.small, style: .continuous)
                .fill(Color.contentBackground)
                .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.small, style: .continuous)
                .strokeBorder(Color.hairline, lineWidth: 0.5)
        )
        .fixedSize()
    }

    /// Pin the tooltip near its cell (not the raw cursor) so the forced /
    /// proof path works too; clamp the x so the card never leaves the grid,
    /// and flip ABOVE the cell on the bottom rows so the card doesn't sit
    /// on the legend.
    private func tooltipOffset(for cell: ContributionGrid.Cell) -> CGSize {
        guard let (w, r) = position(of: cell) else { return .zero }
        let stride = cellSize + cellSpacing
        let labelH: CGFloat = 15
        let cellX = weekdayGutterWidth + CGFloat(w) * stride
        let cellY = labelH + CGFloat(r) * stride
        let x = min(max(0, cellX - 60), max(0, gridWidth + weekdayGutterWidth - 130))
        let estimatedTooltipHeight: CGFloat = 62
        let y = r >= 5
            ? cellY - estimatedTooltipHeight - 6
            : cellY + cellSize + 6
        return CGSize(width: x, height: y)
    }

    private func position(of cell: ContributionGrid.Cell) -> (week: Int, row: Int)? {
        for (w, week) in grid.weeks.enumerated() {
            for (r, c) in week.cells.enumerated() where c?.dayIndex == cell.dayIndex {
                return (w, r)
            }
        }
        return nil
    }
}

// MARK: - Previews

#Preview("ContributionHeatmap — year", traits: .fixedLayout(width: 860, height: 220)) {
    let cal = Calendar.current
    let base = ContributionGrid.dayIndex(
        for: cal.date(from: DateComponents(year: 2026, month: 1, day: 15))!,
        calendar: cal
    )
    let days: [DailyCount] = (0..<320).compactMap { i in
        let v = (i * 7919) % 23
        guard v > 8 else { return nil }
        return DailyCount(dayIndex: base + Int32(i), sent: Int32(v / 2), received: Int32(v - v / 2))
    }
    return ContributionHeatmap(
        grid: .build(days: days, year: 2026, calendar: cal)
    )
    .padding(Space.lg)
    .background(Color.chromeBackground)
}
