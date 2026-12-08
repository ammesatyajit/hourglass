//
//  ContactProfileCard.swift
//  Hourglass — Dashboard components
//
//  The per-person "texting profile": clicking a row in the Overview
//  "People you text the most" leaderboard presents this card as a
//  row-anchored POPOVER — avatar + name, headline stats, and a GitHub-style
//  `ContributionHeatmap` of the full 1:1 history, with a calendar-year chip
//  row for navigation. Popover (not sheet) is deliberate: native transient
//  behavior dismisses it on any click outside the card, on Esc, and on
//  scroll — a sheet on macOS swallows outside clicks.
//
//  DATA: plain inputs (`displayName` / `avatarData` / `[DailyCount]` +
//  `Calendar`) so the card renders from `DashboardAllTimeAggregate.
//  contactSeries` with zero SQL — and from synthetic fixtures in tests /
//  render proofs. The page wires the lookup (see `OverviewPage`).
//
//  YEAR NAVIGATION (justified): a horizontal chip row of calendar years,
//  newest selected by default. Chosen over a single horizontally-scrolling
//  multi-year strip because (a) a fixed-width card can't show 6+ years of
//  53 columns each without tiny cells or hidden overflow, (b) calendar
//  years keep month labels stable and comparable while flipping, and
//  (c) the chip row doubles as an at-a-glance "how far back does this
//  friendship go" affordance. Colors stay comparable across years because
//  intensity quartiles are computed once over the person's whole history.
//
//  Visual language: solid content card, hairline border, design-token
//  spacing — same treatment as `StatPanel` content (glass is
//  navigation-only per the HIG). Dark-mode safe (system dynamic colors +
//  accent opacities only).
//

import SwiftUI

struct ContactProfileCard: View {

    let displayName: String
    let avatarData: Data?
    /// The person's full per-day 1:1 history (sorted by dayIndex ascending —
    /// the aggregate's invariant). Empty + `isLoading` → spinner; empty +
    /// !`isLoading` → honest "no 1:1 history" note.
    let days: [DailyCount]
    let calendar: Calendar
    /// True while the all-time aggregate is still preloading.
    var isLoading: Bool = false
    /// True when the aggregate preload FAILED — a terminal state. Drives
    /// BOTH the header subtitle and the body note, so the card never says
    /// "no messages" about a person whose history simply couldn't load.
    var historyUnavailable: Bool = false
    var onSearch: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil
    /// Proof seam — force-select a year + hovered day for static renders.
    var initialYear: Int? = nil
    var forcedTooltipDayIndex: Int32? = nil

    /// Year navigation selection — identified by the year's START DATE
    /// (era-safe; see `ContributionGrid.yearStarts`).
    @State private var selectedYearStart: Date? = nil

    /// All-time thresholds — computed ONCE so every year chip renders on
    /// the same color scale (see ContributionHeatmap header).
    private var thresholds: IntensityThresholds { .quartiles(of: days) }

    private var yearStarts: [Date] { ContributionGrid.yearStarts(in: days, calendar: calendar) }

    /// The proof seam's numeric year, resolved to a start date in the
    /// calendar's current era.
    private var initialYearStart: Date? {
        guard let initialYear,
              let bounds = ContributionGrid.dayIndexBounds(ofYear: initialYear, calendar: calendar) else {
            return nil
        }
        return ContributionGrid.date(forDayIndex: bounds.lo, calendar: calendar)
    }

    private var activeYearStart: Date? {
        selectedYearStart ?? initialYearStart ?? yearStarts.last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            header
            if days.isEmpty {
                emptyState
            } else {
                statStrip
                heatmapSection
            }
        }
        .padding(Space.xl)
        .frame(width: 920, alignment: .topLeading)
        .background(Color.chromeBackground)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: Space.md) {
            AvatarView(
                imageData: avatarData,
                initials: Self.initials(from: displayName),
                size: 52,
                tint: Self.stableTint(for: displayName),
                initialsForeground: .white
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitleLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: Space.md)
            if let onSearch {
                Button {
                    onSearch()
                } label: {
                    Label("Search messages", systemImage: "magnifyingglass")
                        .font(.callout)
                }
                .controlSize(.regular)
                .help("Search every chat with this person")
            }
            if let onClose {
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        // `.secondary` — the tertiary glyph measured
                        // ~2.3:1 on the dark card (Codex review round 2).
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close")
            }
        }
    }

    /// Pinned to the card's calendar/zone — the dates being formatted
    /// are midnights in THAT zone (same rationale as the heatmap's
    /// cellDateFormatter; Codex review round 4).
    private var spanFormatter: DateFormatter {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = "MMM yyyy"
        return f
    }

    private var subtitleLine: String {
        guard let first = days.first, let last = days.last else {
            if isLoading { return "Loading history…" }
            return historyUnavailable ? "Message history unavailable" : "No 1:1 messages"
        }
        let lo = ContributionGrid.date(forDayIndex: first.dayIndex, calendar: calendar)
        let hi = ContributionGrid.date(forDayIndex: last.dayIndex, calendar: calendar)
        let f = spanFormatter
        return "1:1 messages · \(f.string(from: lo)) – \(f.string(from: hi))"
    }

    // MARK: Stats

    private struct Totals {
        var sent = 0
        var received = 0
        var activeDays = 0
        var busiest: DailyCount? = nil
        var total: Int { sent + received }
    }

    private var totals: Totals {
        var t = Totals()
        for d in days {
            t.sent += Int(d.sent)
            t.received += Int(d.received)
            if d.sent + d.received > 0 { t.activeDays += 1 }
            if let b = t.busiest {
                if d.sent + d.received > b.sent + b.received { t.busiest = d }
            } else {
                t.busiest = d
            }
        }
        return t
    }

    private var busiestFormatter: DateFormatter {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }

    private var statStrip: some View {
        let t = totals
        return HStack(spacing: Space.lg) {
            statTile(value: t.total.formatted(), label: "Total")
            statTile(value: t.sent.formatted(), label: "Sent")
            statTile(value: t.received.formatted(), label: "Received")
            statTile(value: t.activeDays.formatted(), label: "Active days")
            if let b = t.busiest {
                statTile(
                    value: "\(Int(b.sent) + Int(b.received))",
                    label: "Busiest · " + busiestFormatter.string(
                        from: ContributionGrid.date(forDayIndex: b.dayIndex, calendar: calendar)
                    )
                )
            }
            Spacer()
        }
    }

    private func statTile(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 17, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(.primary)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
        .background(
            RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                .fill(Color.contentBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                .strokeBorder(Color.hairline, lineWidth: 0.5)
        )
    }

    // MARK: Heatmap + year chips

    private var heatmapSection: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            if let yearStart = activeYearStart {
                HStack(alignment: .firstTextBaseline) {
                    Text(yearHeadline(startingAt: yearStart))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                    Spacer(minLength: Space.md)
                    yearChips
                }
                ContributionHeatmap(
                    grid: .build(days: days, yearStartingAt: yearStart, calendar: calendar, thresholds: thresholds),
                    forcedTooltipDayIndex: forcedTooltipDayIndex
                )
                .padding(Space.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                        .fill(Color.contentBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                        .strokeBorder(Color.hairline, lineWidth: 0.5)
                )
            }
        }
    }

    /// Chip/headline label — era-aware (a year crossing an era boundary
    /// gets both era-qualified halves; see `ContributionGrid.yearLabel`).
    private func yearLabel(startingAt yearStart: Date) -> String {
        ContributionGrid.yearLabel(startingAt: yearStart, calendar: calendar)
    }

    private func yearHeadline(startingAt yearStart: Date) -> String {
        // Same year bounds as the grid itself — the calendar's own year
        // interval around the chip's start date, never a hand-built
        // month-12/day-31 end (wrong in non-Gregorian calendars) and
        // never a bare era-relative year number (ambiguous in Japanese).
        guard let interval = calendar.dateInterval(of: .year, for: yearStart) else {
            return yearLabel(startingAt: yearStart)
        }
        let lo = ContributionGrid.dayIndex(for: interval.start, calendar: calendar)
        let hi = ContributionGrid.dayIndex(for: interval.end, calendar: calendar) - 1
        var count = 0
        for d in days where d.dayIndex >= lo && d.dayIndex <= hi {
            count += Int(d.sent) + Int(d.received)
        }
        return "\(count.formatted()) messages in \(yearLabel(startingAt: yearStart))"
    }

    /// Chip strip. A plain row while it fits the card (the common case —
    /// and the only shape `ImageRenderer` proofs can draw; ScrollView
    /// content comes out blank offscreen). Histories spanning more years
    /// than the card is wide get a horizontal SCROLL instead of the
    /// previous wrap, which split four-digit labels mid-number (Codex
    /// review round 2); anchored at the trailing end so the newest
    /// (default-selected) year starts in view.
    private var yearChips: some View {
        ViewThatFits(in: .horizontal) {
            chipRow
            ScrollView(.horizontal) {
                chipRow
            }
            .scrollIndicators(.hidden)
            .defaultScrollAnchor(.trailing)
        }
    }

    private var chipRow: some View {
        HStack(spacing: Space.xs) {
            ForEach(yearStarts, id: \.self) { yearStart in
                let selected = yearStart == activeYearStart
                Button {
                    selectedYearStart = yearStart
                } label: {
                    Text(yearLabel(startingAt: yearStart))
                        .font(.caption.weight(selected ? .semibold : .regular).monospacedDigit())
                        // White-on-accent measured 3.2:1; darkening the
                        // selected fill clears 4.5:1 while keeping the
                        // accent identity.
                        .foregroundStyle(selected ? Color.white : Color.secondary)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, Space.sm + 2)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(
                                selected
                                    ? Color.accentColor.mix(with: .black, by: 0.3)
                                    : Color.primary.opacity(0.06)
                            )
                        )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Empty / loading

    private var emptyState: some View {
        HStack(spacing: Space.sm) {
            if isLoading {
                ProgressView().controlSize(.small)
                Text("Loading message history…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "tray")
                    .foregroundStyle(.secondary)
                Text(historyUnavailable
                     ? "Couldn't load message history."
                     : "No 1:1 history for this person.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 120)
    }

    // MARK: Identity helpers (same conventions as TopList)

    static func initials(from name: String) -> String {
        let parts = name
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .prefix(2)
        let letters = parts.compactMap { $0.first.map(String.init) }
        if letters.isEmpty { return "?" }
        return letters.joined().uppercased()
    }

    static func stableTint(for name: String) -> Color {
        let palette: [Color] = [
            Color(red: 0.40, green: 0.55, blue: 0.92),
            Color(red: 0.55, green: 0.40, blue: 0.85),
            Color(red: 0.92, green: 0.50, blue: 0.50),
            Color(red: 0.40, green: 0.70, blue: 0.55),
            Color(red: 0.85, green: 0.65, blue: 0.35),
            Color(red: 0.55, green: 0.65, blue: 0.85),
            Color(red: 0.75, green: 0.45, blue: 0.65),
            Color(red: 0.45, green: 0.65, blue: 0.45),
        ]
        var hash: UInt64 = 5381
        for byte in name.utf8 { hash = hash &* 33 &+ UInt64(byte) }
        return palette[Int(hash % UInt64(palette.count))]
    }
}
