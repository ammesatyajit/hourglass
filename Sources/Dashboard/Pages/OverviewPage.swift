//
//  OverviewPage.swift
//  Hourglass — Dashboard / Overview page
//
//  The "Overview" sidebar page: the quick-glance home. Hosts the content that
//  used to live at the top of the single-scroll dashboard —
//
//    1. OverviewStatStrip      — counters for the selected date range.
//    2. Frequency panel        — the texting-frequency chart + timeline
//                                navigator/brush.
//    3. Leaderboards           — people you text the most | group chats, side
//                                by side, each internally scrollable.
//
//  ("How you talk" / linguistic style now lives on the Vernacular page, not here.)
//
//  This page reads the SHARED `DashboardViewModel` (db/contacts/stats are
//  opened + resolved once by the dashboard shell) and renders synchronously
//  from the already-loaded stats. It runs no heavy analysis of its own beyond
//  what the shared VM already preloads — so sitting on Overview does NOT kick
//  the Vernacular / Social / Nostalgia builds (those live on their own pages
//  and load on appear).
//
//  Selecting a person/group row escalates into the Spotlight panel via the
//  injected `runSearch` closure (same behavior as the old dashboard).
//

import SwiftUI

struct OverviewPage: View {

    @Bindable var viewModel: DashboardViewModel
    /// Pre-populate a query + summon the Spotlight panel (people/group rows).
    let runSearch: (String) -> Void
    /// Summon the Spotlight panel with no pre-populated query (header pill).
    let onSearchTap: () -> Void

    /// Profile popover: the `ContactStat.key` of the person row the user
    /// clicked (also the aggregate series key). The matching leaderboard
    /// row presents a `ContactProfileCard` as a row-anchored POPOVER —
    /// native transient behavior gives us dismissal on any click outside
    /// the card, Esc, and scroll. Nil = nothing presented.
    @State private var profilePersonKey: String? = nil

    var body: some View {
        DashboardScrollPage(
            title: "Overview",
            subtitle: spanLabel,
            // The big centered search bar comes from the page chrome.
            onSearchTap: onSearchTap,
            accessory: {
                // The time-range selector lives on Overview because this is
                // the only page whose numbers + chart respond to it.
                WindowSelector(
                    selection: $viewModel.window,
                    customRangeActive: viewModel.brushedRange != nil
                        && !viewModel.brushMatchesPreset
                )
            },
            content: {
                content
            }
        )
        // Stale-selection guard: a stats refresh (window change, brush,
        // live re-rank) can drop the selected person from `topContacts`.
        // The vanished row takes its popover down with it, but the key
        // would linger — and the popover would spontaneously re-present
        // if that person later re-entered the list. Clear it eagerly.
        .onChange(of: topContactKeys) { _, keys in
            if let key = profilePersonKey, !keys.contains(key) {
                profilePersonKey = nil
            }
        }
    }

    private var topContactKeys: [String] {
        viewModel.stats?.topContacts.map(\.key) ?? []
    }

    /// The profile card a person row presents as its popover. Name/avatar
    /// come from the LIVE leaderboard entry (not a snapshot), so a stats
    /// refresh mid-presentation re-renders current data.
    private func profileCard(for entry: TopListEntry) -> ContactProfileCard {
        var avatar: Data? = nil
        if case .person(let bytes) = entry.avatar { avatar = bytes }
        // Search by the stat's PURE display name, resolved by key — not
        // the row label. Today they're identical, but the person-identity
        // re-keying gives on-screen labels a disambiguation hint
        // ("Alex Lee (…0100)") that matches nothing in the search
        // operators. (Codex review, 2026-12-08.)
        let searchName = viewModel.stats?.topContacts
            .first(where: { $0.key == entry.id })?.displayName ?? entry.displayName
        // A FAILED aggregate preload is terminal — show "unavailable",
        // never an eternal spinner.
        let aggregateFailed = viewModel.allTimeAggregateUnavailable
        return ContactProfileCard(
            displayName: entry.displayName,
            avatarData: avatar,
            days: contactDays(forKey: entry.id),
            calendar: viewModel.allTimeAggregate?.calendar ?? .current,
            isLoading: viewModel.allTimeAggregate == nil && !aggregateFailed,
            historyUnavailable: aggregateFailed,
            onSearch: {
                profilePersonKey = nil
                runSearch(SearchQueryBuilder.oneOnOne(name: searchName))
            },
            onClose: { profilePersonKey = nil }
        )
    }

    /// The person's full per-day 1:1 series, keyed the same way the
    /// leaderboard is (`person:<Contact.personKey>` for resolved
    /// contacts, `handle:<normalized>` for unknowns — both sides come
    /// from `DashboardLoader.contactIdentity`, so this lookup stays in
    /// lockstep with `ContactStat.key` by construction). Empty while
    /// the all-time aggregate is still preloading.
    private func contactDays(forKey key: String) -> [DailyCount] {
        viewModel.allTimeAggregate?
            .contactSeries.first(where: { $0.key == key })?
            .days ?? []
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if let error = viewModel.setupError {
            DashboardAccessPrompt(message: error)
        } else if viewModel.stats == nil && viewModel.isLoading {
            ProgressView("Loading dashboard…")
                .frame(maxWidth: .infinity, minHeight: 300)
        } else if let stats = viewModel.stats {
            loaded(stats: stats)
        } else {
            Color.clear.frame(height: 1)
        }
    }

    private func loaded(stats: DashboardStats) -> some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            OverviewStatStrip(stats: stats.overview, subtitle: overviewSubtitle)

            frequencyPanel(stats: stats)
                .frame(maxWidth: .infinity)

            HStack(alignment: .top, spacing: Space.lg) {
                peoplePanel(stats: stats).frame(maxWidth: .infinity)
                groupsPanel(stats: stats).frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)

        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: - Frequency panel

    private func frequencyPanel(stats: DashboardStats) -> some View {
        let bucketing = viewModel.activeBucketing
        let visible: ClosedRange<Date>? = viewModel.activeRange
        return StatPanel(
            title: "Texting frequency",
            subtitle: frequencySubtitle,
            accessory: {
                if viewModel.isLoading {
                    ProgressView().controlSize(.small)
                }
            },
            content: {
                VStack(alignment: .leading, spacing: Space.md) {
                    FrequencyChart(
                        buckets: stats.timeSeries,
                        bucketing: bucketing,
                        visibleRange: visible
                    )
                    .frame(height: 240)

                    if let aggregate = viewModel.allTimeAggregate {
                        TimelineNavigator(
                            daily: aggregate.dailyOverview,
                            calendar: aggregate.calendar,
                            brushedRange: $viewModel.brushedRange,
                            enabled: true
                        )
                    } else {
                        navigatorPlaceholder
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        )
    }

    private var navigatorPlaceholder: some View {
        RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
            .fill(Color.contentBackground.opacity(0.3))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                    .strokeBorder(Color.hairline, lineWidth: 0.5)
            )
            .frame(height: TimelineNavigator.stripHeight + 18)
            .overlay(
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
                    .opacity(0.6)
            )
    }

    // MARK: - Leaderboards

    private func peoplePanel(stats: DashboardStats) -> some View {
        ScrollableTopListPanel(
            title: "People you text the most",
            subtitle: peopleSubtitle(stats: stats),
            entries: stats.topContacts.map { stat in
                TopListEntry(
                    id: stat.key,
                    // PURE name + separate hint slot: the hint appears
                    // ONLY when two same-named people are both on this
                    // leaderboard (person-identity keying, codex P1 #6),
                    // and the row renders it truncation-proof while
                    // avatar initials/tints stay derived from the real
                    // name.
                    displayName: stat.displayName,
                    nameHint: stat.disambiguator,
                    primary: stat.total,
                    secondaryPair: .init(left: stat.sent, right: stat.received),
                    secondaryLabel: nil,
                    avatar: .person(photo: stat.avatarData)
                )
            },
            primaryLabel: "Total",
            secondaryLeftLabel: "Sent",
            secondaryRightLabel: "Received",
            emptyMessage: "No 1:1 chats in this window.",
            onSelect: { entry in
                // Open the texting profile anchored to the clicked row.
                // The old jump-to-search action lives on as the card's
                // "Search messages" button, so no capability is lost.
                // (The card resolves its search by stat KEY → pure
                // display name, so the hinted row label never leaks
                // into the search query. KNOWN LIMIT, search half of
                // P1 #6, other slice: a name query still unifies
                // same-named people — search has no person-scoped
                // primitive yet.)
                profilePersonKey = entry.id
            },
            actionTooltip: "View texting profile",
            shareMessage: { rank, _ in
                LeaderboardShareCopy.message(
                    rank: rank,
                    kind: .person,
                    timeframe: shareTimeframe
                )
            },
            shareCardSpec: { rank, entry in
                // Recipient-facing breakdown — "sent/received" only makes
                // sense from the sharer's chair; the person reading the card
                // needs whose messages were whose.
                let detail = entry.secondaryPair.map {
                    "\($0.left.formatted()) from me · \($0.right.formatted()) from you"
                } ?? "\(entry.primary.formatted()) messages"
                var photo: Data?
                if case .person(let bytes) = entry.avatar { photo = bytes }
                // entry.displayName is already the pure name — the hint is
                // an on-screen-only aid; the recipient is the unambiguous
                // person. The stat lookup feeds the preselect handles.
                let stat = stats.topContacts.first { $0.key == entry.id }
                return LeaderboardShareCard.Spec(
                    kind: .person,
                    rank: rank,
                    displayName: entry.displayName,
                    detail: detail,
                    timeframe: shareTimeframe,
                    avatarData: photo,
                    recipient: shareRecipient(for: stat)
                )
            },
            visibleRowCount: 8,
            popoverSelection: $profilePersonKey,
            popoverContent: { entry in AnyView(profileCard(for: entry)) }
        )
    }

    private func groupsPanel(stats: DashboardStats) -> some View {
        ScrollableTopListPanel(
            title: "Group chats you text the most",
            subtitle: groupsSubtitle(stats: stats),
            entries: stats.topGroups.map { stat in
                TopListEntry(
                    id: "group:\(stat.chatRowID)",
                    displayName: stat.displayName,
                    primary: stat.sentByYou,
                    secondaryPair: nil,
                    secondaryLabel: "\(stat.sentByYou.formatted(.number)) sent · \(stat.total.formatted(.number)) total",
                    avatar: groupAvatar(for: stat)
                )
            },
            primaryLabel: "Sent by you",
            secondaryLeftLabel: nil,
            secondaryRightLabel: nil,
            emptyMessage: "No group chats in this window.",
            onSelect: { entry in
                runSearch(SearchQueryBuilder.anyChat(name: entry.displayName))
            },
            actionTooltip: "Search this group",
            shareMessage: { rank, _ in
                LeaderboardShareCopy.message(
                    rank: rank,
                    kind: .groupChat,
                    timeframe: shareTimeframe
                )
            },
            shareCardSpec: { rank, entry in
                // Group ranks by MY sent count — say so, plus the group's
                // total, instead of one ambiguous number.
                let group = stats.topGroups.first { "group:\($0.chatRowID)" == entry.id }
                let detail = group.map {
                    "\($0.sentByYou.formatted()) from me · \($0.total.formatted()) total"
                } ?? "\(entry.primary.formatted()) from me"
                var photo: Data?
                var composite: [Data?] = []
                switch entry.avatar {
                case .groupPhoto(let bytes): photo = bytes
                case .groupComposite(let participants): composite = participants
                default: break
                }
                // Pre-address the whole group: composing to the full
                // participant set routes to the existing thread in Messages.
                let recipient: LeaderboardShareCard.Recipient? = group.flatMap {
                    $0.participantHandles.isEmpty ? nil : .init(
                        name: entry.displayName,
                        handles: $0.participantHandles,
                        avatarData: photo
                    )
                }
                return LeaderboardShareCard.Spec(
                    kind: .groupChat,
                    rank: rank,
                    displayName: entry.displayName,
                    detail: detail,
                    timeframe: shareTimeframe,
                    avatarData: photo,
                    compositeAvatars: composite,
                    recipient: recipient
                )
            },
            visibleRowCount: 8
        )
    }

    private func groupAvatar(for stat: DashboardStats.GroupStat) -> TopListEntry.Avatar {
        if let bytes = stat.chatAvatarData {
            return .groupPhoto(bytes)
        }
        return .groupComposite(participants: stat.participantAvatars)
    }

    // MARK: - Subtitle copy (verbatim from the prior DashboardView)

    private var spanLabel: String? {
        // `activeRange` falls back to the selected preset before the
        // all-time aggregate has loaded. Using only `brushedRange` here made
        // the cold-launch header say "All time" while the selector said 30d.
        if let visibleRange = viewModel.activeRange {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            let lo = formatter.string(from: visibleRange.lowerBound)
            let hi = formatter.string(from: visibleRange.upperBound)
            // Inclusive local-date count (not elapsed 24h periods) —
            // the day-bucketed stats include the upper bound's whole
            // day, so the 30-day preset must read "30 days", not 29.
            let days = DashboardLoader.inclusiveDayCount(
                of: visibleRange, calendar: .current
            )
            let suffix = "\(lo) → \(hi) · \(days) day\(days == 1 ? "" : "s")"
            let isCustom = viewModel.brushedRange != nil && !viewModel.brushMatchesPreset
            return isCustom ? "Custom: \(suffix)" : suffix
        }
        guard let stats = viewModel.stats,
              let oldest = stats.overview.oldest,
              let newest = stats.overview.newest else {
            return viewModel.isLoading ? "Loading…" : nil
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return "All time: \(formatter.string(from: oldest)) → \(formatter.string(from: newest))"
    }

    private var frequencySubtitle: String {
        if viewModel.allTimeAggregate == nil {
            return subtitle(for: viewModel.window)
        }
        if viewModel.brushMatchesPreset {
            return resolvedPresetSubtitle + " · drag the strip below to refine"
        }
        return "Custom range · drag handles to refine · ESC to clear"
    }

    private var resolvedPresetSubtitle: String {
        let bucketLabel = bucketingLabel(viewModel.activeBucketing)
        switch viewModel.window {
        case .last30Days:   return "Last 30 days · \(bucketLabel)"
        case .last12Months: return "Last 12 months · \(bucketLabel)"
        case .allTime:      return "All time · \(bucketLabel)"
        }
    }

    private func bucketingLabel(_ b: DashboardLoader.Bucketing) -> String {
        switch b {
        case .day:   return "daily"
        case .week:  return "weekly"
        case .month: return "monthly"
        }
    }

    private var overviewSubtitle: String? {
        if viewModel.isLoading && viewModel.stats == nil {
            return "Loading…"
        }
        guard viewModel.stats != nil else { return nil }
        if let brushed = viewModel.brushedRange, !viewModel.brushMatchesPreset {
            // Inclusive local-date count — see `spanLabel`.
            let days = DashboardLoader.inclusiveDayCount(
                of: brushed, calendar: .current
            )
            return "Custom · \(days) day\(days == 1 ? "" : "s")"
        }
        switch viewModel.window {
        case .last30Days: return "Last 30 days"
        case .last12Months: return "Last 12 months"
        case .allTime: return "All time"
        }
    }

    private func subtitle(for window: DashboardLoader.Window) -> String {
        switch window {
        case .last30Days:   return "Last 30 days · daily"
        case .last12Months: return "Last 12 months · monthly"
        case .allTime:      return "All time · monthly"
        }
    }

    private func peopleSubtitle(stats: DashboardStats) -> String {
        let scope = activeWindowLabel
        if stats.topContacts.isEmpty { return "Top 50 · 1:1 conversations" }
        return "Top \(stats.topContacts.count) · 1:1 · \(scope)"
    }

    private func groupsSubtitle(stats: DashboardStats) -> String {
        let scope = activeWindowLabel
        if stats.topGroups.isEmpty { return "Top 50 · ranked by your sent count" }
        return "Top \(stats.topGroups.count) · by sent · \(scope)"
    }

    private var activeWindowLabel: String {
        if viewModel.brushedRange == nil { return viewModel.window.label }
        if viewModel.brushMatchesPreset { return viewModel.window.label }
        return "Custom"
    }

    /// Best Messages handle for a person row, so the share picker can lead
    /// with "Message <name>". Drawn from the SELECTED person's own
    /// `ContactStat.handles` only — never from a display-name reverse map
    /// through ResolvedContacts, which conflated two different people who
    /// share a name and could preselect the wrong one's number (codex
    /// audit P1 #6). Phone numbers win over emails (more likely to be the
    /// live iMessage address); nil (no stat / no reachable handle) drops
    /// the entry.
    private func shareRecipient(
        for stat: DashboardStats.ContactStat?
    ) -> LeaderboardShareCard.Recipient? {
        guard let stat,
              let best = stat.preferredShareHandle,
              !best.isEmpty else { return nil }
        return .init(name: stat.displayName, handles: [best], avatarData: stat.avatarData)
    }

    private var shareTimeframe: String {
        if let range = viewModel.activeRange,
           viewModel.brushedRange != nil,
           !viewModel.brushMatchesPreset {
            let formatter = DateIntervalFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            return formatter.string(from: range.lowerBound, to: range.upperBound)
        }
        switch viewModel.window {
        case .last30Days: return "the last 30 days"
        case .last12Months: return "the last 12 months"
        case .allTime: return "all time"
        }
    }
}
