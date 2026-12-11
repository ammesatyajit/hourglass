//
//  TopList.swift
//  Hourglass — Dashboard components
//
//  Vertical list of "ranking" rows — used for both "People you text the most"
//  and "Group chats you text the most". Each row shows an avatar circle
//  (photo when available, initials fallback for people; custom group photo
//  OR stacked composite of participants for groups), a primary label, a
//  secondary breakdown line, and a proportional bar relative to the top
//  entry.
//
//  Per HIG (and the spec): rows are solid + hairline borders, NOT glass.
//

import SwiftUI

/// A view-friendly contract — both `ContactStat` and `GroupStat` map onto this
/// so we can render them with a single component.
struct TopListEntry: Identifiable, Equatable {
    let id: String
    /// The PURE display name — never carries the same-name collision hint
    /// (that's `nameHint`). Avatar initials/tints and search handoffs key
    /// off this, so a hint baked in here would corrupt the monogram
    /// ("A(") and the search query.
    let displayName: String
    /// Same-name collision hint (e.g. "…0100") — rendered in its own
    /// truncation-proof slot beside the name, ONLY when two rows share a
    /// display name (`ContactStat.disambiguator`). Nil in the common case.
    let nameHint: String?
    /// Primary numeric value used for ranking (and bar width).
    let primary: Int
    /// Optional pair of secondary numbers — e.g. "423 sent / 312 received".
    /// Stored as a struct (not a tuple) so the row is Equatable for SwiftUI.
    let secondaryPair: SecondaryPair?
    /// Optional plain secondary line — used when secondaryPair isn't relevant.
    let secondaryLabel: String?
    /// What kind of avatar to draw on the leading edge.
    let avatar: Avatar

    init(
        id: String,
        displayName: String,
        nameHint: String? = nil,
        primary: Int,
        secondaryPair: SecondaryPair?,
        secondaryLabel: String?,
        avatar: Avatar = .none
    ) {
        self.id = id
        self.displayName = displayName
        self.nameHint = nameHint
        self.primary = primary
        self.secondaryPair = secondaryPair
        self.secondaryLabel = secondaryLabel
        self.avatar = avatar
    }

    struct SecondaryPair: Equatable {
        let left: Int
        let right: Int
    }

    /// Three rendering modes, picked by the caller:
    /// - `.person(photo:)`  — a `ContactStat`, photo bytes or nil → initials.
    /// - `.groupPhoto(_:)`  — a `GroupStat` with a custom group photo set.
    /// - `.groupComposite(participants:)` — a `GroupStat` with no custom
    ///   photo: stack the first few participants' avatars.
    /// - `.none`            — used by previews / unknown rows.
    enum Avatar: Equatable {
        case none
        case person(photo: Data?)
        case groupPhoto(Data)
        case groupComposite(participants: [Data?])
    }
}

struct TopList: View {
    let entries: [TopListEntry]
    let primaryLabel: String           // e.g. "Total" or "Sent"
    let secondaryLeftLabel: String?    // e.g. "Sent"
    let secondaryRightLabel: String?   // e.g. "Received"
    let emptyMessage: String
    /// Optional click handler — when supplied, each row becomes a
    /// hoverable, tappable button. The dashboard wires this to a
    /// helper that pre-populates a search query and summons the
    /// floating panel. When nil, rows render in their original static
    /// form (preserves the no-side-effect calling pattern in tests +
    /// previews).
    var onSelect: ((TopListEntry) -> Void)? = nil
    /// Optional hover hint text rendered as a tooltip on each
    /// interactive row. Lets callers tell the user *what* will happen
    /// on click ("Search this person" vs "Search this group").
    var actionTooltip: String? = nil
    /// Optional share-copy builder. When present, each row gets a distinct
    /// trailing share control while the rest of the row keeps its search action.
    var shareMessage: ((_ rank: Int, _ entry: TopListEntry) -> String)? = nil
    /// Optional share-card builder. When present alongside `shareMessage`,
    /// the trailing control shares a rendered Beli-style card image (built
    /// lazily on click) WITH the text — instead of text alone.
    var shareCardSpec: ((_ rank: Int, _ entry: TopListEntry) -> LeaderboardShareCard.Spec)? = nil
    /// Row-anchored popover seam (the Overview profile card). When BOTH
    /// values are supplied, the row whose `entry.id` matches the selection
    /// presents `popoverContent(entry)` as a native transient popover
    /// anchored to that row — so it dismisses on any click outside the
    /// panel, on Esc, and on scroll, for free. When either is nil (every
    /// other caller) rows render exactly as before: the `.popover`
    /// modifier is not even attached, so nothing is added to row
    /// rendering. `AnyView` is fine here — the closure only runs for the
    /// one presented row, never during list rendering.
    var popoverSelection: Binding<String?>? = nil
    var popoverContent: ((TopListEntry) -> AnyView)? = nil

    /// Max value across the list — used to scale every bar relative to the top.
    private var maxPrimary: Int {
        entries.map(\.primary).max() ?? 0
    }

    var body: some View {
        if entries.isEmpty {
            HStack {
                Image(systemName: "tray")
                    .foregroundStyle(.tertiary)
                Text(emptyMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, Space.md)
        } else {
            // Lazy: every interactive row carries AppKit baggage that is
            // priced per MOUNTED row, not per visible row — an NSTrackingArea
            // for hover, tooltip registration via .help, and (for popover
            // lists) a bridged presentation anchor. With a plain VStack all
            // 50 rows pay that tax on every scroll frame; lazy keeps only
            // the viewport's worth alive.
            LazyVStack(spacing: Space.sm) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                    if onSelect != nil || shareMessage != nil {
                        // The presentation bridge exists ONLY behind the
                        // selected row — attaching .popover to all 50 rows
                        // kept 50 AppKit anchors tracking their frames
                        // during scroll. It lives in the row's BACKGROUND
                        // (not an if/else around the row) so selection
                        // never changes the row's structural identity:
                        // hover state survives the click, and the row's
                        // own Button stays put (codex review of 4da05d3).
                        // The background appears when the selection lands,
                        // so the modifier exists by presentation time;
                        // dismissal clears the selection and it unmounts.
                        interactiveRow(idx: idx, entry: entry)
                            .background {
                                if let popoverContent,
                                   popoverSelection?.wrappedValue == entry.id {
                                    // Anchor on the row's trailing edge —
                                    // the people panel is the LEFT column,
                                    // so the card opens over the free space
                                    // to the right; AppKit flips/clamps it
                                    // on small screens automatically.
                                    Color.clear
                                        .popover(
                                            isPresented: popoverPresented(for: entry.id),
                                            arrowEdge: .trailing
                                        ) {
                                            popoverContent(entry)
                                        }
                                    // Deterministic scroll dismissal:
                                    // AppKit's transient behavior usually
                                    // closes the popover on outside scroll,
                                    // but the exact closing interactions
                                    // are undocumented — so the presented
                                    // row also watches its own frame and
                                    // clears the selection the moment it
                                    // moves (inner leaderboard scroll AND
                                    // outer page scroll alike).
                                    DismissPopoverOnRowMovement {
                                        popoverSelection?.wrappedValue = nil
                                    }
                                }
                            }
                    } else {
                        TopListRowContent(
                            rank: idx + 1,
                            entry: entry,
                            maxPrimary: maxPrimary,
                            secondaryLeftLabel: secondaryLeftLabel,
                            secondaryRightLabel: secondaryRightLabel
                        )
                        .padding(.vertical, Space.xs)
                        .contentShape(Rectangle())
                    }
                }
            }
        }
    }

    /// The hoverable/clickable row — shared by the plain and
    /// popover-anchored branches above.
    private func interactiveRow(idx: Int, entry: TopListEntry) -> some View {
        InteractiveTopListRow(
            rank: idx + 1,
            entry: entry,
            maxPrimary: maxPrimary,
            secondaryLeftLabel: secondaryLeftLabel,
            secondaryRightLabel: secondaryRightLabel,
            tooltip: actionTooltip,
            onSelect: onSelect,
            shareMessage: shareMessage?(idx + 1, entry),
            shareCardSpec: shareCardSpec?(idx + 1, entry)
        )
    }

    /// Per-row presentation binding for the popover seam. The set(false)
    /// path only clears the selection if it still points at THIS row:
    /// when the user clicks straight from row A onto row B, B's selection
    /// is already in place by the time A's popover reports its dismissal,
    /// and clearing unconditionally would cancel B's presentation.
    ///
    /// Both the comparison AND the clear are deferred one main-queue turn:
    /// on some AppKit teardown paths A's set(false) runs while the binding
    /// still reads A (B's selection hasn't committed yet), so a synchronous
    /// guard passes and cancels B anyway. After the hop the new selection
    /// has landed and A's teardown becomes a no-op (codex-verified fix).
    private func popoverPresented(for id: String) -> Binding<Bool> {
        guard let popoverSelection else { return .constant(false) }
        return Binding(
            get: { popoverSelection.wrappedValue == id },
            set: { presented in
                if presented {
                    popoverSelection.wrappedValue = id
                } else {
                    DispatchQueue.main.async {
                        if popoverSelection.wrappedValue == id {
                            popoverSelection.wrappedValue = nil
                        }
                    }
                }
            }
        )
    }

    /// Convenience — re-render a single static row through `TopListRowContent`.
    /// Kept around for any in-file caller that wants the original wrapping.
    @ViewBuilder
    fileprivate func row(rank: Int, entry: TopListEntry) -> some View {
        TopListRowContent(
            rank: rank,
            entry: entry,
            maxPrimary: maxPrimary,
            secondaryLeftLabel: secondaryLeftLabel,
            secondaryRightLabel: secondaryRightLabel
        )
        .padding(.vertical, Space.xs)
        .contentShape(Rectangle())
    }
}

/// The actual row body shared by the static and tappable paths. Kept as
/// a free-standing `View` so the tappable wrapper can render it inside
/// a Button without recursing through `TopList`.
///
/// Owns all the rendering: rank glyph, avatar dispatch, name + count,
/// proportional bar, secondary line.
struct TopListRowContent: View {
    let rank: Int
    let entry: TopListEntry
    let maxPrimary: Int
    let secondaryLeftLabel: String?
    let secondaryRightLabel: String?

    var body: some View {
        HStack(spacing: Space.md) {
            // Rank dot
            Text("\(rank)")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .trailing)

            // Avatar — photo when we have one, initials/composite/generic
            // when we don't.
            avatarView(for: entry)

            // Labels + bar
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(entry.displayName)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        // MIDDLE truncation: two long DIFFERENT names can
                        // differ only near the end ("… Montgomery Senior" /
                        // "… Montgomery Junior") — tail truncation rendered
                        // them pixel-identically at narrow widths (codex
                        // round 8). Keeping both ends preserves the suffix
                        // that tells them apart; same-name pairs are the
                        // hint's job, different-name pairs are the name's.
                        .truncationMode(.middle)
                    // Same-name collision hint — its OWN text slot with
                    // raised layout priority, so a long name tail-truncates
                    // BEFORE the hint disappears. The hint is the only
                    // thing telling two same-named people apart; if it got
                    // swallowed by one combined truncating line, both rows
                    // would look identical again (codex review of dda46b2).
                    //
                    // The hint STRING is already compact — the loader
                    // middle-ellipsizes long forms while keeping them
                    // unique within the collision group (codex round 2:
                    // a full email tail-truncated identically for two
                    // domains AND squeezed out the name/total). Middle
                    // truncation here is a belt-and-braces for truly
                    // tiny widths: if the row must still clip the hint,
                    // both of its distinguishing ends survive.
                    if let hint = entry.nameHint, !hint.isEmpty {
                        Text("(\(hint))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(1)
                    }
                    Spacer(minLength: Space.sm)
                    Text(formatCount(entry.primary))
                        .font(.callout.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                }

                // Proportional bar — relative to the top entry's value.
                ProportionalBar(
                    value: entry.primary,
                    max: maxPrimary
                )
                .frame(height: 6)

                // Secondary line
                if let pair = entry.secondaryPair,
                   let left = secondaryLeftLabel,
                   let right = secondaryRightLabel {
                    HStack(spacing: Space.md) {
                        labeledNumber(left, pair.left)
                        labeledNumber(right, pair.right)
                        Spacer()
                    }
                } else if let secondaryLabel = entry.secondaryLabel {
                    Text(secondaryLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    /// Pick the right avatar visual for an entry.
    ///
    /// We size everyone at 36pt to match the row height. The composite
    /// `GroupAvatarView` lays out 2-3 circles within the same 36pt box.
    @ViewBuilder
    private func avatarView(for entry: TopListEntry) -> some View {
        let size: CGFloat = 36
        switch entry.avatar {
        case .none:
            AvatarCircle(name: entry.displayName, size: size)
        case .person(let photo):
            AvatarView(
                imageData: photo,
                initials: initials(from: entry.displayName),
                size: size,
                tint: stableTint(for: entry.displayName),
                initialsForeground: .white
            )
        case .groupPhoto(let bytes):
            AvatarView(
                imageData: bytes,
                initials: groupInitials(from: entry.displayName),
                size: size,
                tint: stableTint(for: entry.displayName),
                initialsForeground: .white
            )
        case .groupComposite(let participants):
            GroupAvatarView(
                participantAvatars: participants,
                groupName: entry.displayName,
                size: size
            )
        }
    }

    private func labeledNumber(_ label: String, _ value: Int) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.tertiary)
            Text(formatCount(value))
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    /// Formats counts with thin-space grouping; small numbers render as-is.
    private func formatCount(_ n: Int) -> String {
        n.formatted(.number.grouping(.automatic))
    }

    /// One- or two-letter monogram for an individual contact, derived from
    /// the first letter of each name part.
    private func initials(from name: String) -> String {
        let parts = name
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .prefix(2)
        let letters = parts.compactMap { $0.first.map(String.init) }
        if letters.isEmpty { return "?" }
        return letters.joined().uppercased()
    }

    /// Monogram for a named group. We use the first letter of the first
    /// emoji-or-letter run. Falls back to a person glyph indirectly via
    /// `AvatarView` — passing "?" here causes the view to show "?".
    private func groupInitials(from name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        for ch in trimmed {
            if ch.isLetter { return String(ch).uppercased() }
            if !ch.isWhitespace && !ch.isPunctuation { return String(ch) }
        }
        return "?"
    }

    /// Deterministic tint per name — same input always lands on the same
    /// hue. Matches the design used in `AvatarCircle` for legacy callers.
    private func stableTint(for name: String) -> Color {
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

/// Hoverable wrapper around a single `TopListRowContent`. The body keeps the
/// existing search action, while a separate trailing control opens the native
/// macOS share sheet. Keeping these as siblings avoids nesting buttons.
///
/// Hover state: subtle accent-tinted fill + faint border + a trailing
/// share glyph. Press state:
/// 1% scale-down via `PressableTopListRowStyle`. Animations use the
/// `bm*` presets so motion sits with the rest of the app.
fileprivate struct InteractiveTopListRow: View {
    let rank: Int
    let entry: TopListEntry
    let maxPrimary: Int
    let secondaryLeftLabel: String?
    let secondaryRightLabel: String?
    let tooltip: String?
    let onSelect: ((TopListEntry) -> Void)?
    let shareMessage: String?
    let shareCardSpec: LeaderboardShareCard.Spec?

    @State private var isHovering: Bool = false
    @State private var isShowingSharePicker: Bool = false
    /// True while the share popover is on screen. Keeps the anchor mounted
    /// (and the glyph visible) after the pointer leaves the row — the
    /// popover dies if its anchor view unmounts.
    @State private var isSharePickerActive: Bool = false

    var body: some View {
        HStack(spacing: Space.xs) {
            if let onSelect {
                Button {
                    onSelect(entry)
                } label: {
                    rowContent
                }
                .buttonStyle(PressableTopListRowStyle())
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(tooltip ?? "Search this entry")
                .accessibilityLabel(
                    "\(entry.displayName)\(entry.nameHint.map { " (\($0))" } ?? ""), rank \(rank)"
                )
                .accessibilityHint(tooltip ?? "Opens search filtered to this entry")
            } else {
                rowContent
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let shareMessage {
                if let shareCardSpec {
                    // Beli-style path: render the branded card image ON CLICK
                    // and hand [card, text+link] to the native share popup.
                    Button {
                        isShowingSharePicker = true
                    } label: {
                        shareGlyph
                    }
                    .buttonStyle(.plain)
                    .background {
                        // Mounted ONLY while the row is hovered (or the picker
                        // is up): an NSViewRepresentable per row would put ~16
                        // AppKit-hosted views inside the scrolling list — real
                        // scroll cost for a control that's needed at most once
                        // at a time. Click always follows hover, so the anchor
                        // is guaranteed to exist by the time it presents.
                        if isHovering || isShowingSharePicker || isSharePickerActive {
                            SharePickerAnchor(
                                isPresented: $isShowingSharePicker,
                                isActive: $isSharePickerActive,
                                recipient: shareCardSpec.recipient
                            ) {
                                var items: [Any] = []
                                if let card = LeaderboardShareCard.render(shareCardSpec) {
                                    items.append(card)
                                }
                                items.append(shareMessage)
                                return items
                            }
                        }
                        if isSharePickerActive {
                            // Lazy rows unmount offscreen, which would kill
                            // an open picker at an arbitrary scroll distance
                            // (codex P2 on 4da05d3). Close it deliberately
                            // on the first row movement instead — the same
                            // transient semantics as the profile popover.
                            //
                            // NSSharingServicePicker has no public dismiss
                            // API; the ONLY teardown is its anchor leaving
                            // the view hierarchy. isHovering must drop too,
                            // or a hovered row keeps the anchor mounted and
                            // the picker stays visible with its state flags
                            // already cleared (codex P2 on f2eec33). A
                            // still-hovering pointer re-arms on the next
                            // enter event — which scrolling produces anyway.
                            DismissPopoverOnRowMovement {
                                isShowingSharePicker = false
                                isSharePickerActive = false
                                isHovering = false
                            }
                        }
                    }
                    .help("Share your #\(rank) ranking")
                    // The hint rides along for VoiceOver — someone focusing
                    // Share directly must hear WHICH same-named person
                    // receives the card (codex round 2). The exported
                    // card itself keeps the pure name.
                    .accessibilityLabel(
                        "Share your number \(rank) ranking with \(entry.displayName)\(entry.nameHint.map { " (\($0))" } ?? "")"
                    )
                } else {
                    // Text-only fallback for callers that never provide a card.
                    ShareLink(
                        item: shareMessage,
                        subject: Text("My Hourglass texting stats")
                    ) {
                        shareGlyph
                    }
                    .buttonStyle(.plain)
                    .help("Share your #\(rank) ranking")
                    // The hint rides along for VoiceOver — someone focusing
                    // Share directly must hear WHICH same-named person
                    // receives the card (codex round 2). The exported
                    // card itself keeps the pure name.
                    .accessibilityLabel(
                        "Share your number \(rank) ranking with \(entry.displayName)\(entry.nameHint.map { " (\($0))" } ?? "")"
                    )
                }
            }
        }
        .padding(.horizontal, Space.sm)
        .padding(.vertical, Space.xs)
        .background(
            RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                .fill(Color.accentColor.opacity(isHovering ? 0.10 : 0.0))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                .strokeBorder(
                    Color.accentColor.opacity(isHovering ? 0.22 : 0.0),
                    lineWidth: 0.75
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
        .onHover { hovering in
            withAnimation(.bmHover) { isHovering = hovering }
        }
    }

    private var rowContent: some View {
        HStack(spacing: Space.xs) {
            TopListRowContent(
                rank: rank,
                entry: entry,
                maxPrimary: maxPrimary,
                secondaryLeftLabel: secondaryLeftLabel,
                secondaryRightLabel: secondaryRightLabel
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }

    /// The small trailing share affordance — identical for both the card
    /// path and the text-only fallback. Hidden at rest (opacity keeps the
    /// layout slot so rows don't shift); appears on row hover and stays
    /// while the share popover is up.
    private var shareGlyph: some View {
        let visible = isHovering || isSharePickerActive
        return ZStack {
            Circle().fill(Color.accentColor)
            Image(systemName: "square.and.arrow.up")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .offset(y: -0.5)
        }
        .frame(width: 20, height: 20)
        .opacity(visible ? 1.0 : 0.0)
        .scaleEffect(visible ? 1.0 : 0.85)
        .animation(.bmHover, value: visible)
        .frame(width: 22, height: 26)
        .contentShape(Rectangle())
        .allowsHitTesting(visible)
    }
}

/// Mounted behind the ONE anchor whose transient popup is presented (the
/// profile popover's row, or an open share picker's glyph): fires
/// `dismiss` as soon as that view's frame moves in window space —
/// i.e. on the first tick of an inner-panel or outer-page scroll (or a
/// layout shift from a window resize). The first geometry callback only
/// records the baseline, so presenting never self-dismisses; a >0.5pt
/// threshold filters float noise.
private struct DismissPopoverOnRowMovement: View {
    let dismiss: () -> Void
    @State private var baseline: CGRect? = nil

    var body: some View {
        Color.clear
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                guard let baseline else {
                    baseline = frame
                    return
                }
                if abs(baseline.origin.x - frame.origin.x) > 0.5
                    || abs(baseline.origin.y - frame.origin.y) > 0.5 {
                    dismiss()
                }
            }
    }
}

/// Press feedback style for top-list rows. Same shape as the hero CTA
/// style: small scale nudge on press.
private struct PressableTopListRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.995 : 1.0)
            .animation(.bmHover, value: configuration.isPressed)
    }
}

/// Solid horizontal bar showing `value / max`. Uses the accent color with a
/// subtle hairline background fill so empty bars are still visible.
struct ProportionalBar: View {
    let value: Int
    let max: Int

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.06))
                Capsule()
                    .fill(LinearGradient(
                        colors: [
                            Color.accentColor.opacity(0.85),
                            Color.accentColor.opacity(0.55)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    ))
                    .frame(width: geo.size.width * fraction)
            }
        }
    }

    private var fraction: CGFloat {
        guard max > 0 else { return 0 }
        return CGFloat(value) / CGFloat(max)
    }
}

/// Avatar circle showing 1-2 initials in a hue derived from the contact name.
/// Stable for any given name (same person → same color across launches).
///
/// **Kept for the no-data preview** in this file and as a legacy fallback for
/// `TopListEntry.Avatar.none`. The Dashboard's real rendering goes through
/// `AvatarView` (photo or initials) via `TopListEntry.Avatar.person`.
struct AvatarCircle: View {
    let name: String
    var size: CGFloat = 32

    var body: some View {
        ZStack {
            Circle()
                .fill(LinearGradient(
                    colors: [hue.opacity(0.85), hue.opacity(0.55)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ))
            Text(initials)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .overlay(
            Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
        )
    }

    private var initials: String {
        let parts = name
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .prefix(2)
        let letters = parts.compactMap { $0.first.map(String.init) }
        if letters.isEmpty { return "?" }
        return letters.joined().uppercased()
    }

    /// Deterministic hue from the name — same name always lands on the same
    /// color across launches. We use a small palette of muted hues that
    /// look good on both light and dark backgrounds.
    private var hue: Color {
        let palette: [Color] = [
            Color(red: 0.40, green: 0.55, blue: 0.92),  // blue
            Color(red: 0.55, green: 0.40, blue: 0.85),  // purple
            Color(red: 0.92, green: 0.50, blue: 0.50),  // coral
            Color(red: 0.40, green: 0.70, blue: 0.55),  // teal
            Color(red: 0.85, green: 0.65, blue: 0.35),  // amber
            Color(red: 0.55, green: 0.65, blue: 0.85),  // sky
            Color(red: 0.75, green: 0.45, blue: 0.65),  // magenta
            Color(red: 0.45, green: 0.65, blue: 0.45),  // green
        ]
        var hash: UInt64 = 5381
        for byte in name.utf8 {
            hash = hash &* 33 &+ UInt64(byte)
        }
        return palette[Int(hash % UInt64(palette.count))]
    }
}

/// Composite avatar for a group chat with no custom photo.
///
/// Mirrors Messages.app's stacked-circle pattern: 2 or 3 participant
/// avatars overlapping inside the row's avatar slot. A participant with
/// no AddressBook photo contributes a tinted-monogram placeholder so the
/// composite still reads as "a group" rather than blank circles.
///
/// Layout:
/// - 1 participant available: one circle at native size (rare in practice
///   — most groups have ≥3 participants; this case mostly happens when
///   AddressBook is sparse).
/// - 2 participants: two ~70%-size circles, top-leading and bottom-trailing.
/// - 3+ participants: three ~58%-size circles in a triangle (top-leading,
///   top-trailing, bottom-center).
///
/// We render placeholders (the SF Symbol `person.crop.circle.fill`) for
/// nil slots rather than collapsing them out — preserves the "this is a
/// group" silhouette even when AddressBook is sparse.
struct GroupAvatarView: View {
    /// Up to 3 raw PNG/JPEG byte blobs. Nil entries become placeholders.
    let participantAvatars: [Data?]
    /// Group name — used to derive a deterministic background tint when
    /// every participant is a placeholder, so the composite still has a
    /// recognizable color.
    let groupName: String
    /// Total diameter of the composite.
    let size: CGFloat

    var body: some View {
        ZStack {
            // Background plate — soft tinted disc so the composite reads
            // as a unified avatar even with placeholder slots.
            Circle()
                .fill(backgroundTint.opacity(0.25))
                .frame(width: size, height: size)
                .overlay(
                    Circle()
                        .strokeBorder(Color.hairline, lineWidth: 0.5)
                )

            // The participants laid out per the count.
            switch min(participantAvatars.count, 3) {
            case 0:
                // No participants at all — show a single generic group glyph
                // so we never render a bare tinted disc.
                Image(systemName: "person.2.fill")
                    .font(.system(size: size * 0.42, weight: .medium))
                    .foregroundStyle(.secondary)
            case 1:
                participantCircle(
                    bytes: participantAvatars[0],
                    diameter: size * 0.78
                )
            case 2:
                ZStack {
                    participantCircle(
                        bytes: participantAvatars[0],
                        diameter: size * 0.62
                    )
                    .offset(x: -size * 0.14, y: -size * 0.14)
                    participantCircle(
                        bytes: participantAvatars[1],
                        diameter: size * 0.62
                    )
                    .offset(x: size * 0.14, y: size * 0.14)
                }
            default:
                ZStack {
                    participantCircle(
                        bytes: participantAvatars[0],
                        diameter: size * 0.52
                    )
                    .offset(x: -size * 0.18, y: -size * 0.16)
                    participantCircle(
                        bytes: participantAvatars[1],
                        diameter: size * 0.52
                    )
                    .offset(x: size * 0.18, y: -size * 0.16)
                    participantCircle(
                        bytes: participantAvatars[2],
                        diameter: size * 0.52
                    )
                    .offset(x: 0, y: size * 0.20)
                }
            }
        }
        .frame(width: size, height: size)
    }

    /// One participant circle. Photo if we have one, generic glyph if we
    /// don't — never empty. Decodes through `AvatarView.cachedDecode` so
    /// scroll re-renders composite the same texture instead of
    /// re-rasterizing the photo every body evaluation.
    @ViewBuilder
    private func participantCircle(bytes: Data?, diameter: CGFloat) -> some View {
        if let image = AvatarView.cachedDecode(bytes) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fill)
                .frame(width: diameter, height: diameter)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.5), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.18), radius: 1.2, y: 0.5)
        } else {
            ZStack {
                Circle()
                    .fill(backgroundTint.opacity(0.85))
                Image(systemName: "person.fill")
                    .font(.system(size: diameter * 0.55, weight: .medium))
                    .foregroundStyle(.white)
            }
            .frame(width: diameter, height: diameter)
            .overlay(Circle().strokeBorder(Color.white.opacity(0.5), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.18), radius: 1.2, y: 0.5)
        }
    }

    /// Deterministic tint from the group name — same group always lands on
    /// the same color. Same palette as `AvatarCircle`.
    private var backgroundTint: Color {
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
        for byte in groupName.utf8 { hash = hash &* 33 &+ UInt64(byte) }
        return palette[Int(hash % UInt64(palette.count))]
    }
}

// MARK: - Previews

#Preview("TopList — people", traits: .fixedLayout(width: 520, height: 480)) {
    TopList(
        entries: [
            .init(id: "1", displayName: "Henry Wu", primary: 1284, secondaryPair: .init(left: 612, right: 672), secondaryLabel: nil, avatar: .person(photo: nil)),
            .init(id: "2", displayName: "Amma Satyajit", primary: 1102, secondaryPair: .init(left: 501, right: 601), secondaryLabel: nil, avatar: .person(photo: nil)),
            .init(id: "3", displayName: "Alex Chen", primary: 612, secondaryPair: .init(left: 315, right: 297), secondaryLabel: nil, avatar: .person(photo: nil)),
            .init(id: "4", displayName: "+14155550100", primary: 308, secondaryPair: .init(left: 142, right: 166), secondaryLabel: nil, avatar: .person(photo: nil)),
        ],
        primaryLabel: "Total",
        secondaryLeftLabel: "Sent",
        secondaryRightLabel: "Received",
        emptyMessage: "No contacts in this window."
    )
    .padding(Space.lg)
    .background(Color.chromeBackground)
}

#Preview("TopList — groups", traits: .fixedLayout(width: 520, height: 320)) {
    TopList(
        entries: [
            .init(id: "g1", displayName: "Dashboard Group", primary: 421, secondaryPair: nil, secondaryLabel: "421 sent · 1,283 total", avatar: .groupComposite(participants: [nil, nil, nil])),
            .init(id: "g2", displayName: "Family", primary: 203, secondaryPair: nil, secondaryLabel: "203 sent · 502 total", avatar: .groupComposite(participants: [nil, nil])),
            .init(id: "g3", displayName: "lost causes", primary: 88, secondaryPair: nil, secondaryLabel: "88 sent · 211 total", avatar: .groupComposite(participants: [nil])),
        ],
        primaryLabel: "Sent",
        secondaryLeftLabel: nil,
        secondaryRightLabel: nil,
        emptyMessage: "No group chats in this window."
    )
    .padding(Space.lg)
    .background(Color.chromeBackground)
}
