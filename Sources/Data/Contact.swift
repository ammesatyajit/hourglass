//
//  Contact.swift
//  Hourglass
//
//  A `Contact` is a person resolved from the macOS AddressBook database,
//  potentially carrying multiple handles (one phone, one email — or three of
//  each). The `ContactResolver` owns the lookup map; this type is the value.
//

import Foundation

public struct Contact: Hashable, Sendable, Identifiable {

    /// Stable identity within this app session — the person key, NOT the
    /// display name. Two distinct AddressBook records can share a display
    /// name (two different people named "Alex Lee"); keying anything by
    /// name conflates them (codex audit P1 #6).
    public var id: String { personKey }

    /// Per-PERSON identity key: the lexicographically smallest normalized
    /// handle owned by this contact. `ContactResolver`'s union-find
    /// guarantees a handle belongs to at most ONE resolved contact, so
    /// this key is unique across people, and it's deterministic across
    /// launches as long as the contact's handle set is stable. Contacts
    /// with no handles fall back to the display name — they can never be
    /// resolved from a chat.db handle, so they never reach handle-keyed
    /// aggregation anyway.
    ///
    /// Consumers (e.g. `DashboardLoader.contactIdentity`) key per-person
    /// stats on this instead of `displayName` so same-named distinct
    /// people stay separate while one person's many handles still merge.
    public let personKey: String

    /// "First Last" (or just one of them when the other is missing).
    public let displayName: String

    /// Every display name carried by the AddressBook records merged into
    /// this contact — linked cards can legitimately be named differently
    /// ("Avery Stone" linked to "Ave Stone-Smith"), and only one of them
    /// donates `displayName`. Consumers that MATCH a user-supplied name
    /// against a person (search `from:` filters, persisted hide lists)
    /// must check `allNames`, not just `displayName`, or the losing
    /// card's name silently stops resolving after the user links cards.
    /// Includes `displayName` itself via `allNames`; empty for contacts
    /// built from a single record.
    public let nameAliases: Set<String>

    /// `displayName` plus every merged member's name. The complete set of
    /// names that refer to this person.
    public var allNames: Set<String> {
        nameAliases.union([displayName])
    }

    /// All normalized handles known to belong to this contact.
    public let handles: Set<Handle>

    /// The contact's profile photo, decoded from `ZABCDRECORD.ZIMAGEDATA` or
    /// `ZTHUMBNAILIMAGEDATA`, with AddressBook's `0x01`/`0x02` framing byte
    /// stripped (and external `_EXTERNAL_DATA/<UUID>` references resolved).
    /// Always raw PNG / JPEG bytes when non-nil — directly consumable by
    /// `NSImage(data:)`. Nil when the contact has no photo, has only a
    /// monogram/memoji, or the bytes failed to decode.
    ///
    /// See `docs/contact-avatars.md` for the storage format.
    public let avatarData: Data?

    public init(
        displayName: String,
        handles: Set<Handle>,
        avatarData: Data? = nil,
        personKey: String? = nil,
        nameAliases: Set<String> = []
    ) {
        self.displayName = displayName
        self.handles = handles
        self.avatarData = avatarData
        self.personKey = personKey
            ?? handles.map(\.normalized).min()
            ?? displayName
        self.nameAliases = nameAliases
    }
}
