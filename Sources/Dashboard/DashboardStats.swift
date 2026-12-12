//
//  DashboardStats.swift
//  Hourglass
//
//  Value types for the Dashboard window — overview counters, time series, and
//  top-N rankings for people and group chats.
//
//  Everything here is the *result* of an aggregation; the SQL lives in
//  `DashboardLoader.swift`. We keep the types small and `Sendable` so they
//  cross the Task boundary cleanly when the loader runs off-main.
//
//  Naming follows the spec in plans.md → "Dashboard window" task brief.
//

import Foundation

public struct DashboardStats: Sendable {

    /// Top-of-window counters. All-time scoped — the time selector affects the
    /// charts/lists below, not these.
    public struct OverviewCounters: Sendable, Equatable {
        public let total: Int
        public let sent: Int
        public let received: Int
        public let chats: Int
        public let oldest: Date?
        public let newest: Date?

        public init(total: Int, sent: Int, received: Int, chats: Int,
                    oldest: Date?, newest: Date?) {
            self.total = total
            self.sent = sent
            self.received = received
            self.chats = chats
            self.oldest = oldest
            self.newest = newest
        }
    }

    /// One bar in the frequency chart.
    public struct TimeBucket: Sendable, Equatable, Identifiable {
        /// The start-of-bucket date (start of day / week / month, local time).
        public let date: Date
        public let sent: Int
        public let received: Int

        public var total: Int { sent + received }

        public var id: Date { date }

        public init(date: Date, sent: Int, received: Int) {
            self.date = date
            self.sent = sent
            self.received = received
        }
    }

    /// One row in the "people you text the most" list.
    ///
    /// `avatarData` is the raw PNG/JPEG bytes of the contact's AddressBook
    /// photo (already decoded out of the framing-byte format — see
    /// `AvatarStorage.decode`). Nil when the contact has no photo or the
    /// handle isn't in AddressBook at all; callers render an initials
    /// monogram via `AvatarView`.
    public struct ContactStat: Sendable, Equatable, Identifiable {
        /// Stable key — `person:<Contact.personKey>` for resolved contacts
        /// (PERSON identity, not display name: two distinct people can
        /// share a name — codex audit P1 #6); `handle:<normalized>` for
        /// unknowns. Used by SwiftUI for ForEach identity.
        public let key: String
        public let displayName: String
        public let sent: Int
        public let received: Int
        public let total: Int
        public let avatarData: Data?
        /// The person's OWN reachable addresses (normalized, sorted —
        /// phones sort before emails). For resolved contacts this is the
        /// contact's full handle set; for unknown handles it's the single
        /// normalized handle. Shares MUST pre-address from this list only
        /// — never from a name-based reverse lookup, which can pick a
        /// same-named stranger's number.
        public let handles: [String]
        /// Short handle-derived hint ("…0100", an email address) set ONLY
        /// when another row in the same final leaderboard shares this
        /// row's display name. Nil in the common no-collision case. See
        /// `DashboardLoader.applyContactDisambiguators`.
        public let disambiguator: String?

        public var id: String { key }

        /// What the leaderboard row shows: the display name, suffixed
        /// with the hint only when a same-name collision is on screen.
        /// Shares show the pure name. Search uses the row's handles.
        public var displayLabel: String {
            guard let disambiguator, !disambiguator.isEmpty else { return displayName }
            return "\(displayName) (\(disambiguator))"
        }

        /// Best single address for a "Message <name>" share preselect —
        /// drawn from THIS person's own handles only. Phones win over
        /// emails (more likely the live iMessage address); anything with
        /// an "@" is an email, even when it starts with a digit
        /// (`123alex@example.com` is not a phone — codex review of
        /// dda46b2).
        public var preferredShareHandle: String? {
            handles.first { !$0.contains("@") && ($0.hasPrefix("+") || $0.first?.isNumber == true) }
                ?? handles.first
        }

        public init(key: String, displayName: String,
                    sent: Int, received: Int, total: Int,
                    avatarData: Data? = nil,
                    handles: [String] = [],
                    disambiguator: String? = nil) {
            self.key = key
            self.displayName = displayName
            self.sent = sent
            self.received = received
            self.total = total
            self.avatarData = avatarData
            self.handles = handles
            self.disambiguator = disambiguator
        }

        /// Copy with a collision hint attached (the type is immutable).
        public func withDisambiguator(_ hint: String?) -> ContactStat {
            ContactStat(key: key, displayName: displayName,
                        sent: sent, received: received, total: total,
                        avatarData: avatarData,
                        handles: handles,
                        disambiguator: hint)
        }
    }

    /// One row in the "group chats you text the most" list.
    ///
    /// `sentByYou` is the headline metric; `total` is the activity-floor (sent
    /// + received), shown as a secondary value. We rank by `sentByYou` per the
    /// spec — "groups you text the most" really means "groups where you talk".
    ///
    /// **Avatar contract**:
    /// - `chatAvatarData` is non-nil when the group has a custom photo (set
    ///   from inside Messages.app — stored as an attachment, looked up via
    ///   `chat.properties.groupPhotoGuid`). Raw PNG/JPEG bytes ready for
    ///   `NSImage(data:)`. See `docs/dashboard-avatars.md`.
    /// - `participantAvatars` is the fallback feedstock: 0..3 raw PNG/JPEG
    ///   blobs from the first few participants (a participant with no
    ///   AddressBook photo contributes nil; callers preserve nil slots so
    ///   the composite still shows a placeholder). Only populated when
    ///   `chatAvatarData` is nil — when the group has its own photo, we
    ///   don't compute the composite.
    public struct GroupStat: Sendable, Equatable, Identifiable {
        public let chatRowID: Int64
        /// All chat rows behind this group. The canonical ID remains the
        /// identity for presentation, photos and sharing.
        public let memberRowIDs: [Int64]
        /// The group's own name; nil when `displayName` is a label
        /// generated from participants.
        public let chatName: String?
        public let displayName: String
        public let sentByYou: Int
        public let total: Int
        public let chatAvatarData: Data?
        public let participantAvatars: [Data?]
        /// Raw Messages handles of every participant — lets a share
        /// pre-address the whole group. Defaulted so fixtures/tests that
        /// don't care stay source-compatible.
        public let participantHandles: [String]

        public var id: Int64 { chatRowID }

        public init(chatRowID: Int64, memberRowIDs: [Int64] = [],
                    chatName: String? = nil,
                    displayName: String,
                    sentByYou: Int, total: Int,
                    chatAvatarData: Data? = nil,
                    participantAvatars: [Data?] = [],
                    participantHandles: [String] = []) {
            self.chatRowID = chatRowID
            self.memberRowIDs = memberRowIDs.isEmpty ? [chatRowID] : memberRowIDs
            self.chatName = chatName
            self.displayName = displayName
            self.sentByYou = sentByYou
            self.total = total
            self.chatAvatarData = chatAvatarData
            self.participantAvatars = participantAvatars
            self.participantHandles = participantHandles
        }
    }

    public let overview: OverviewCounters
    public let timeSeries: [TimeBucket]
    public let topContacts: [ContactStat]
    public let topGroups: [GroupStat]

    public init(
        overview: OverviewCounters,
        timeSeries: [TimeBucket],
        topContacts: [ContactStat],
        topGroups: [GroupStat]
    ) {
        self.overview = overview
        self.timeSeries = timeSeries
        self.topContacts = topContacts
        self.topGroups = topGroups
    }
}
