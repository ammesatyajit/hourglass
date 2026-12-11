//
//  ContactResolver.swift
//  Hourglass
//
//  Reads the macOS AddressBook databases (potentially multiple — one per
//  Source, e.g. iCloud + On-My-Mac) and builds a `[Handle: Contact]` lookup
//  table. Mirrors the Python `build_name_map()` in the reference scripts.
//
//  Path pattern:
//    ~/Library/Application Support/AddressBook/Sources/<UUID>/AddressBook-v22.abcddb
//
//  Schema bits we care about:
//    ZABCDRECORD       (Z_PK, ZFIRSTNAME, ZLASTNAME, ZLINKID)
//    ZABCDPHONENUMBER  (ZOWNER → ZABCDRECORD.Z_PK, ZFULLNUMBER)
//    ZABCDEMAILADDRESS (ZOWNER → ZABCDRECORD.Z_PK, ZADDRESS)
//
//  Merging — two records are the same person iff:
//    1. They share a normalized handle (the legitimate "iCloud +
//       on-my-mac duplicate" case), or
//    2. They share a non-empty ZLINKID — Contacts.app "linked cards",
//       the user's EXPLICIT declaration that two cards are one human.
//       When the user links cards, Contacts stamps the same link UUID
//       into each linked record's ZLINKID (the store even carries a
//       dedicated index, Z_ABCDContact_byLinkIdIndex, for exactly this
//       grouping). Works within one Source DB and across Source DBs —
//       each source's row carries its own copy of the shared UUID.
//    Records are NEVER merged by display name alone — two different
//    people can share a name (codex audit M7 / P1 #6 conflation bug).
//

import Foundation
import GRDB

public struct ResolvedContacts: Sendable {

    /// Lookup map: normalized handle -> contact. A single contact can appear
    /// multiple times in the values (one per handle it owns).
    public let byHandle: [Handle: Contact]

    /// All unique contacts, sorted by display name.
    public let allContacts: [Contact]

    /// The AddressBook "Me" record, when found. Detected via
    /// `ZABCDRECORD.ZCONTAINERWHERECONTACTISME IS NOT NULL` — the column
    /// AddressBook populates on whichever record the user marked as their
    /// own "Me" card. Used by `MessageSearch` to expand `from:me` to also
    /// match `from:"<my name>"` and `from:"<my phone/email>"`. Nil when no
    /// "Me" record exists (uncommon — macOS prompts new users to set one).
    public let meContact: Contact?

    public init(byHandle: [Handle: Contact], allContacts: [Contact], meContact: Contact? = nil) {
        self.byHandle = byHandle
        self.allContacts = allContacts
        self.meContact = meContact
    }

    /// Lookup convenience. Returns nil for unknown handles — callers should
    /// fall back to the raw handle string for display.
    public func contact(for handle: Handle) -> Contact? {
        byHandle[handle]
    }

    /// Resolve a raw handle string. Returns the contact name if known, the
    /// raw string if not.
    public func name(forRawHandle raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "(unknown)" }
        if let c = byHandle[Handle(raw: raw)] {
            return c.displayName
        }
        return raw
    }

    /// Avatar bytes for the contact owning the given raw handle. Returns the
    /// resolved contact's `avatarData` (raw PNG / JPEG) when known and a
    /// photo exists, otherwise nil — callers fall back to a generated
    /// initials/monogram. Empty / nil input → nil.
    public func avatarData(forRawHandle raw: String?) -> Data? {
        guard let raw, !raw.isEmpty else { return nil }
        return byHandle[Handle(raw: raw)]?.avatarData
    }
}

public enum ContactResolver {

    /// Glob the default AddressBook Sources directory for v22 databases.
    public static func defaultDatabaseURLs() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let sourcesRoot = home.appending(path: "Library/Application Support/AddressBook/Sources",
                                         directoryHint: .isDirectory)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: sourcesRoot,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) else {
            return []
        }
        return entries.compactMap { dir -> URL? in
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir),
                  isDir.boolValue else { return nil }
            let candidate = dir.appending(path: "AddressBook-v22.abcddb",
                                          directoryHint: .notDirectory)
            return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
        }
    }

    /// Build the lookup. Silently skips Source DBs that fail to open
    /// (matches Python reference's tolerant behavior — one broken Source
    /// shouldn't kill contact resolution for the rest).
    ///
    /// **Avatar loading** is enabled by default. Each contact's `avatarData`
    /// is populated with the raw PNG/JPEG bytes from
    /// `ZABCDRECORD.ZTHUMBNAILIMAGEDATA` (preferred) or `ZIMAGEDATA`. The
    /// `0x01` (inline) / `0x02` (external `_EXTERNAL_DATA/<UUID>` reference)
    /// framing is handled by `AvatarStorage.decodeBest`. Pass
    /// `loadAvatars: false` to skip — useful in low-memory or test contexts.
    public static func resolve(
        databaseURLs: [URL]? = nil,
        loadAvatars: Bool = true
    ) -> ResolvedContacts {
        let urls = databaseURLs ?? defaultDatabaseURLs()

        // Codex audit M7 (2026-05-25): the previous version keyed
        // everything by `displayName`, which silently merged two
        // unrelated AddressBook records that happened to share a name
        // ("John" the colleague and "John" the cousin became one
        // contact, combining their handles and avatar bytes).
        //
        // We now key by `(sourceDBURL, pk)` — the AB record's stable
        // identity within its database. After all sources load, we
        // merge records ACROSS sources only when they share a handle
        // (which is the legitimate "iCloud + on-my-mac duplicate of
        // the same person" case). Same-name distinct records inside
        // a single AB database stay as separate `Contact`s. Same-name
        // records across sources with no handle overlap ALSO stay
        // separate — they're two different people who happen to share
        // a name.
        struct RecordKey: Hashable { let source: URL; let pk: Int64 }
        struct RecordAcc {
            var displayName: String
            var handles: Set<Handle>
            var avatar: Data?
            /// True if this AB record is the "Me" card for its source DB
            /// (`ZCONTAINERWHERECONTACTISME IS NOT NULL`). Propagates through
            /// the cross-source union-find merge below so that even if one
            /// source's "Me" entry has no handles of its own, a merged group
            /// containing it is still marked as `meContact`.
            var isMe: Bool
            /// `ZABCDRECORD.ZLINKID`, trimmed, when non-empty. Contacts.app
            /// stamps the same UUID string into every record the user linked
            /// via "Link Selected Cards" — records sharing a link ID are ONE
            /// person by the user's explicit say-so. Nil for the (vastly
            /// common) unlinked records, which behave exactly as before.
            var linkID: String? = nil
        }
        var perRecord: [RecordKey: RecordAcc] = [:]

        for dbURL in urls {
            var config = Configuration()
            config.readonly = true
            guard let queue = try? DatabaseQueue(path: dbURL.path, configuration: config) else {
                continue
            }
            // Resolve external-data directory once per Source DB. The blob's
            // `0x02` reference is a bare UUID — the directory tells us where
            // to find it.
            let externalDir = AvatarStorage.externalDataDirectory(forDatabase: dbURL)

            // Avatar columns are on the record itself, but phones/emails are
            // in side tables that we left-join. The cross product would
            // duplicate the BLOBs (huge). Separate statements instead — one
            // for the (record, handle) cross product, one for the link ids,
            // one for (record, image-blobs) keyed by Z_PK.
            //
            // ALL statements run inside ONE `queue.read` — one SQLite
            // snapshot per source. Reading handles and link ids from two
            // different snapshots can union-find a FALSE merge: a writer
            // committing between the reads can move a handle edge (old
            // snapshot) next to a link edge (new snapshot) that never
            // coexisted, fusing people neither committed state groups
            // together (codex linked-cards review, finding 1).
            //
            // The image query lives behind the `loadAvatars` flag so tests
            // and low-memory contexts can opt out.
            let snapshot: (handles: [Row], links: [Row], images: [Row])? = try? queue.read { db in
                let handleRows = try Row.fetchAll(db, sql: """
                    SELECT r.Z_PK AS pk, r.ZFIRSTNAME, r.ZLASTNAME,
                           r.ZCONTAINERWHERECONTACTISME AS me_container,
                           p.ZFULLNUMBER, e.ZADDRESS
                    FROM ZABCDRECORD r
                    LEFT JOIN ZABCDPHONENUMBER p ON p.ZOWNER = r.Z_PK
                    LEFT JOIN ZABCDEMAILADDRESS e ON e.ZOWNER = r.Z_PK
                """)

                // Linked cards: own tolerant statement rather than extra
                // columns on the main SELECT — if some ancient v22 store
                // predates ZLINKID (in the Core Data model since at least
                // ABAddressBook-14-1), only link resolution degrades; names
                // and handles are untouched. Contacts' own unified fetch
                // (`fetchOtherLinkedContacts`) admits link members only
                // where `displayFlags & 256 == 0` — a HIDDEN linked card
                // must not join the union (it could otherwise donate the
                // visible person's name or become the share recipient).
                // NB: that predicate also excludes NULL flags (SQL
                // `NULL & 256 = 0` is NULL, not true) — codex ran Contacts'
                // actual predicate against a store with NULL/0/64/256 and
                // it selected only 0 and 64. Core Data stamps the default 0
                // on real stores, so NULL only appears in foreign ones; we
                // match Apple's predicate exactly rather than COALESCE-ing
                // NULL into visible.
                //
                // Column variance is resolved by PROBING the schema, never
                // by catch-and-retry: an incidental error on the filtered
                // query must NOT fall back to the unfiltered one (that
                // would admit hidden cards). ONE throwing `table_xinfo`
                // inventory (includes generated columns, unlike
                // `table_info`), compared case-insensitively (SQLite
                // queries the column either way; a foreign store may
                // declare `zDisplayFlags`). The flag-less query runs only
                // for a CONFIRMED missing flags column; a failed inventory
                // or a failed link query yields NO link edges for this
                // source (handles stay intact) — never a laxer branch
                // (codex round-3, both P3s).
                let linkRows: [Row]
                if let columnNames = try? String.fetchAll(db, sql: """
                    SELECT name FROM pragma_table_xinfo('ZABCDRECORD')
                """) {
                    let columns = Set(columnNames.map { $0.uppercased() })
                    if !columns.contains("ZLINKID") {
                        linkRows = []
                    } else if columns.contains("ZDISPLAYFLAGS") {
                        linkRows = (try? Row.fetchAll(db, sql: """
                            SELECT Z_PK AS pk, ZLINKID AS linkid
                            FROM ZABCDRECORD
                            WHERE ZLINKID IS NOT NULL
                              AND (ZDISPLAYFLAGS & 256) = 0
                        """)) ?? []
                    } else {
                        linkRows = (try? Row.fetchAll(db, sql: """
                            SELECT Z_PK AS pk, ZLINKID AS linkid
                            FROM ZABCDRECORD
                            WHERE ZLINKID IS NOT NULL
                        """)) ?? []
                    }
                } else {
                    linkRows = []
                }

                // Avatar failure must not take names/handles/links down
                // with it — a store with exotic image columns still
                // resolves people, just without photos.
                let imageRows: [Row] = loadAvatars
                    ? (try? Row.fetchAll(db, sql: """
                        SELECT Z_PK AS pk, ZTHUMBNAILIMAGEDATA AS thumb, ZIMAGEDATA AS full
                        FROM ZABCDRECORD
                        WHERE ZTHUMBNAILIMAGEDATA IS NOT NULL
                           OR ZIMAGEDATA IS NOT NULL
                    """)) ?? []
                    : []
                return (handleRows, linkRows, imageRows)
            }
            guard let snapshot else { continue }
            let handleRows = snapshot.handles

            // imageBlobsByPK: Z_PK -> decoded PNG/JPEG bytes (or nil for
            // records without a usable photo). We don't store nil entries —
            // the dictionary's missing-key semantics handle that for us.
            var imageBlobsByPK: [Int64: Data] = [:]
            if loadAvatars {
                for row in snapshot.images {
                    let pk: Int64 = row["pk"]
                    let thumb: Data? = row["thumb"]
                    let full: Data? = row["full"]
                    if let decoded = AvatarStorage.decodeBest(
                        thumbnailBlob: thumb,
                        fullBlob: full,
                        externalDataDirectory: externalDir
                    ) {
                        imageBlobsByPK[pk] = decoded
                    }
                }
            }

            for row in handleRows {
                guard let pk: Int64 = row["pk"] else { continue }
                let first: String? = row["ZFIRSTNAME"]
                let last: String? = row["ZLASTNAME"]
                let phone: String? = row["ZFULLNUMBER"]
                let email: String? = row["ZADDRESS"]

                let nameParts = [first, last].compactMap { $0?.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                let displayName = nameParts.joined(separator: " ")
                guard !displayName.isEmpty else { continue }

                let key = RecordKey(source: dbURL, pk: pk)
                let isMe: Bool = (row["me_container"] as Int64?) != nil
                var acc = perRecord[key] ?? RecordAcc(
                    displayName: displayName,
                    handles: [],
                    avatar: imageBlobsByPK[pk],
                    isMe: isMe
                )
                // Same key seen across multiple LEFT JOIN rows: keep isMe
                // sticky (any sighting wins).
                if isMe { acc.isMe = true }

                if let phone, !phone.isEmpty {
                    let h = Handle(raw: phone)
                    if !h.normalized.isEmpty && h.normalized != " " {
                        acc.handles.insert(h)
                    }
                }
                if let email, !email.isEmpty {
                    let h = Handle(raw: email)
                    if !h.normalized.isEmpty {
                        acc.handles.insert(h)
                    }
                }
                if acc.avatar == nil, let bytes = imageBlobsByPK[pk] {
                    acc.avatar = bytes
                }
                perRecord[key] = acc
            }

            // Attach link ids. Only records that survived the name guard
            // above (i.e. exist in `perRecord`) can carry a link.
            for row in snapshot.links {
                guard let pk: Int64 = row["pk"],
                      let rawLink: String = row["linkid"] else { continue }
                let linkID = rawLink.trimmingCharacters(in: .whitespacesAndNewlines)
                // Empty/whitespace link ids never merge anything — an empty
                // string is not a user-made link, and unioning on it would
                // fuse every record that carries one.
                guard !linkID.isEmpty else { continue }
                let key = RecordKey(source: dbURL, pk: pk)
                guard perRecord[key] != nil else { continue }
                perRecord[key]!.linkID = linkID
            }
        }

        // Union-find over records to merge when they share a handle
        // (legitimate iCloud-vs-local duplicates of the same person) OR a
        // link id (the user linked the cards in Contacts.app). Records
        // sharing NEITHER stay separate even if they share a display name
        // — same-name-only merging is the conflation bug (codex M7).
        let recordKeys = Array(perRecord.keys)
        var parent: [RecordKey: RecordKey] = Dictionary(uniqueKeysWithValues: recordKeys.map { ($0, $0) })
        func find(_ k: RecordKey) -> RecordKey {
            var root = k
            while parent[root] != root { root = parent[root]! }
            // Path compression.
            var cur = k
            while parent[cur] != root {
                let next = parent[cur]!
                parent[cur] = root
                cur = next
            }
            return root
        }
        func union(_ a: RecordKey, _ b: RecordKey) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[ra] = rb }
        }
        // Build handle → first-record-seen, union with subsequent records.
        var firstRecordForHandle: [Handle: RecordKey] = [:]
        for key in recordKeys {
            let acc = perRecord[key]!
            for h in acc.handles {
                if let existing = firstRecordForHandle[h] {
                    union(key, existing)
                } else {
                    firstRecordForHandle[h] = key
                }
            }
        }
        // Linked cards: union records sharing a non-empty link id, within
        // AND across Source DBs. This is additive to the handle unions —
        // mixed chains (A linked to B, B sharing a handle with C) merge
        // transitively through union-find. Records with no link id are
        // untouched by this pass.
        var firstRecordForLinkID: [String: RecordKey] = [:]
        for key in recordKeys {
            guard let linkID = perRecord[key]!.linkID else { continue }
            if let existing = firstRecordForLinkID[linkID] {
                union(key, existing)
            } else {
                firstRecordForLinkID[linkID] = key
            }
        }

        // Group records by their union-find root.
        var groups: [RecordKey: [RecordKey]] = [:]
        for key in recordKeys {
            let root = find(key)
            groups[root, default: []].append(key)
        }

        // Materialize one Contact per group.
        var contacts: [Contact] = []
        var byHandle: [Handle: Contact] = [:]
        var meContact: Contact? = nil
        contacts.reserveCapacity(groups.count)
        for (_, unsortedMemberKeys) in groups {
            // Deterministic fold order: (source path, pk) ascending. Before
            // linked cards this only mattered in theory (handle-merged
            // records across sources virtually always share a name); linked
            // cards can legitimately carry DIFFERENT names, and the name /
            // avatar donor must not flip between launches with dictionary
            // order. Lowest pk in the lexicographically first source wins —
            // in practice the oldest card.
            let memberKeys = unsortedMemberKeys.sorted {
                ($0.source.path, $0.pk) < ($1.source.path, $1.pk)
            }
            var displayName = ""
            var handles: Set<Handle> = []
            var avatar: Data? = nil
            var groupIsMe = false
            var aliases: Set<String> = []
            for k in memberKeys {
                let acc = perRecord[k]!
                if displayName.isEmpty { displayName = acc.displayName }
                handles.formUnion(acc.handles)
                if avatar == nil { avatar = acc.avatar }
                if acc.isMe { groupIsMe = true }
                // Every member name stays reachable: linked cards can be
                // named differently, and the losing name must keep working
                // in search filters / persisted hide lists (Contact.allNames).
                aliases.insert(acc.displayName)
            }
            guard !displayName.isEmpty else { continue }
            let c = Contact(
                displayName: displayName,
                handles: handles,
                avatarData: avatar,
                nameAliases: aliases
            )
            contacts.append(c)
            for h in handles {
                // Handle-to-contact is now well-defined: union-find
                // guarantees a handle never appears in two distinct
                // groups, so this is no longer a last-writer-wins race.
                byHandle[h] = c
            }
            // Multiple "Me" records across sources can survive union-find
            // when they share no handle overlap (rare — the user typically
            // has at least one phone/email in common). Pick the one with
            // the most handles as the canonical Me; ties broken by name to
            // stay deterministic.
            if groupIsMe {
                if let existing = meContact {
                    if c.handles.count > existing.handles.count
                        || (c.handles.count == existing.handles.count
                            && c.displayName.localizedCaseInsensitiveCompare(existing.displayName) == .orderedAscending) {
                        meContact = c
                    }
                } else {
                    meContact = c
                }
            }
        }
        contacts.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }

        return ResolvedContacts(byHandle: byHandle, allContacts: contacts, meContact: meContact)
    }
}
