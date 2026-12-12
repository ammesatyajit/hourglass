//
//  ContactResolverLinkedCardsTests.swift
//  Hourglass
//
//  `ContactResolver` union rules, pinned against synthetic AddressBook
//  fixture databases (temp sqlite files shaped like AddressBook-v22.abcddb):
//
//    1. Records sharing a non-empty `ZLINKID` (Contacts.app "linked cards")
//       merge into ONE contact — within a Source DB and across Source DBs,
//       transitively, including mixed link+handle chains.
//    2. Same-NAME-only records never merge (the conflation invariant —
//       codex audit M7 / P1 #6). Linking is the user's explicit opt-in.
//    3. Records without a link id behave exactly as before (shared-handle
//       unions, Me-record detection, avatar pick).
//
//  All names/numbers are synthetic. Each fixture DB lives in its own temp
//  directory and is deleted in the test body.
//

import Foundation
import XCTest
import GRDB
@testable import Hourglass

/// Minimal framed inline avatar (0x01 + PNG magic) — enough for
/// `AvatarStorage.decodeBest` to strip the framing byte and return bytes.
private let framedAvatar = Data([0x01, 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
private let framedAvatarPayload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

final class ContactResolverLinkedCardsTests: XCTestCase {

    // MARK: - Fixture plumbing

    private struct FixtureRecord {
        var pk: Int64
        var first: String?
        var last: String?
        var phones: [String] = []
        var emails: [String] = []
        var linkID: String? = nil
        var isMe: Bool = false
        var thumbnail: Data? = nil
        /// `ZABCDRECORD.ZDISPLAYFLAGS`. Bit 256 marks a HIDDEN record —
        /// Contacts' own unified fetch excludes those from link grouping,
        /// and so does the resolver. Defaults to 0 (Core Data stamps the
        /// attribute default on every real row); tests pass nil explicitly
        /// to model a foreign store with NULL flags.
        var displayFlags: Int64? = 0
    }

    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs = []
        super.tearDown()
    }

    /// Stand up a synthetic Source DB with the exact tables/columns the
    /// resolver touches. Returns the file URL to pass to `resolve`.
    /// `includeLinkColumn` / `includeDisplayFlagsColumn` /
    /// `includeImageColumns` let tests shape stores that predate those
    /// columns (the resolver must degrade, not break).
    private func makeSourceDB(
        _ records: [FixtureRecord],
        includeLinkColumn: Bool = true,
        includeDisplayFlagsColumn: Bool = true,
        includeImageColumns: Bool = true,
        lowercaseVariantColumns: Bool = false
    ) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "LinkedCardsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        let dbURL = dir.appending(path: "AddressBook-v22.abcddb", directoryHint: .notDirectory)

        let queue = try DatabaseQueue(path: dbURL.path)
        try queue.write { db in
            var recordColumns = """
                    Z_PK INTEGER PRIMARY KEY,
                    ZFIRSTNAME VARCHAR,
                    ZLASTNAME VARCHAR,
                    ZCONTAINERWHERECONTACTISME INTEGER
                """
            if includeImageColumns { recordColumns += ", ZTHUMBNAILIMAGEDATA BLOB, ZIMAGEDATA BLOB" }
            // A foreign store may DECLARE mixed-case column names; SQLite
            // queries them case-insensitively, and so must the resolver's
            // schema probe.
            if includeLinkColumn {
                recordColumns += lowercaseVariantColumns ? ", zLinkId VARCHAR" : ", ZLINKID VARCHAR"
            }
            if includeDisplayFlagsColumn {
                recordColumns += lowercaseVariantColumns ? ", zDisplayFlags INTEGER" : ", ZDISPLAYFLAGS INTEGER"
            }
            try db.execute(sql: "CREATE TABLE ZABCDRECORD (\(recordColumns))")
            try db.execute(sql: "CREATE TABLE ZABCDPHONENUMBER (ZOWNER INTEGER, ZFULLNUMBER VARCHAR)")
            try db.execute(sql: "CREATE TABLE ZABCDEMAILADDRESS (ZOWNER INTEGER, ZADDRESS VARCHAR)")
            // Mirror the real store's link index (schema fidelity; the
            // resolver doesn't require it).
            if includeLinkColumn {
                try db.execute(sql: "CREATE INDEX Z_ABCDContact_byLinkIdIndex ON ZABCDRECORD (ZLINKID COLLATE BINARY ASC)")
            }

            for r in records {
                var cols = "Z_PK, ZFIRSTNAME, ZLASTNAME, ZCONTAINERWHERECONTACTISME"
                var placeholders = "?, ?, ?, ?"
                var args: [DatabaseValueConvertible?] = [r.pk, r.first, r.last, r.isMe ? 1 : nil]
                if includeImageColumns {
                    cols += ", ZTHUMBNAILIMAGEDATA"; placeholders += ", ?"; args.append(r.thumbnail)
                }
                if includeLinkColumn {
                    cols += ", ZLINKID"; placeholders += ", ?"; args.append(r.linkID)
                }
                if includeDisplayFlagsColumn {
                    cols += ", ZDISPLAYFLAGS"; placeholders += ", ?"; args.append(r.displayFlags)
                }
                try db.execute(
                    sql: "INSERT INTO ZABCDRECORD (\(cols)) VALUES (\(placeholders))",
                    arguments: StatementArguments(args)
                )
                for p in r.phones {
                    try db.execute(sql: "INSERT INTO ZABCDPHONENUMBER (ZOWNER, ZFULLNUMBER) VALUES (?, ?)",
                                   arguments: [r.pk, p])
                }
                for e in r.emails {
                    try db.execute(sql: "INSERT INTO ZABCDEMAILADDRESS (ZOWNER, ZADDRESS) VALUES (?, ?)",
                                   arguments: [r.pk, e])
                }
            }
        }
        return dbURL
    }

    private func resolve(_ urls: [URL], loadAvatars: Bool = false) -> ResolvedContacts {
        ContactResolver.resolve(databaseURLs: urls, loadAvatars: loadAvatars)
    }

    // MARK: - 1. Linked cards merge

    func testLinkedCardsWithDisjointHandlesMergeIntoOneContact() throws {
        // The motivating case: two cards for the same human — an old number
        // and a new number, zero handle overlap — linked in Contacts.app.
        let db = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Avery", last: "Stone",
                          phones: ["+15550000001"], linkID: "LINK-UUID-1"),
            FixtureRecord(pk: 2, first: "Avery", last: "Stone",
                          phones: ["+15550000002"], linkID: "LINK-UUID-1"),
        ])
        let resolved = resolve([db])

        let averys = resolved.allContacts.filter { $0.displayName == "Avery Stone" }
        XCTAssertEqual(averys.count, 1, "Linked cards must merge into one contact")
        XCTAssertEqual(averys.first?.handles,
                       [Handle(raw: "+15550000001"), Handle(raw: "+15550000002")],
                       "The merged contact unions both cards' handles")

        // Both numbers resolve to the SAME person identity.
        let a = resolved.contact(for: Handle(raw: "+15550000001"))
        let b = resolved.contact(for: Handle(raw: "+15550000002"))
        XCTAssertNotNil(a)
        XCTAssertEqual(a?.personKey, b?.personKey,
                       "One leaderboard row / one search identity for a linked pair")
    }

    func testAskCountsBothLinkedCardsByAlias() async throws {
        let source = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Anne", last: "Wilson",
                          phones: ["+15551234567"], linkID: "linked"),
            FixtureRecord(pk: 2, first: "Mom", emails: ["friend@example.com"], linkID: "linked"),
        ])
        let contacts = resolve([source])
        XCTAssertEqual(contacts.allContacts.map(\.displayName), ["Anne Wilson"])
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "chat", withExtension: "db"))
        let db = try ChatDatabase(url: url)
        let tools = MessageSearchTools(instr: MessageSearch(database: db, contacts: contacts),
                                       fts: nil, indexStore: nil, chatDB: db)
        let scoped = try await tools.resolveScopedPersonChat(named: "Mom")
        XCTAssertEqual(scoped?.resolvedName, "Anne Wilson")

        // Fixture rows 103 and 104 are from the two different cards.
        let answer = await NLAgent(runtime: StubLLMRuntime(), tools: tools).answerWithNeedle(
            userQuery: "How many messages from Mom last month?",
            now: Date(timeIntervalSince1970: 1_781_481_600)) // June 2026
        XCTAssertEqual(answer.explanation, "Count = 2.")
    }

    func testThreeWayLinkMergesAll() throws {
        let db = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Rowan", last: "Vale", phones: ["+15550000011"], linkID: "L3"),
            FixtureRecord(pk: 2, first: "Rowan", last: "Vale", phones: ["+15550000012"], linkID: "L3"),
            FixtureRecord(pk: 3, first: "Rowan", last: "Vale", emails: ["rowan@example.com"], linkID: "L3"),
        ])
        let resolved = resolve([db])
        XCTAssertEqual(resolved.allContacts.count, 1)
        XCTAssertEqual(resolved.allContacts.first?.handles.count, 3)
    }

    func testTransitiveMixedLinkAndHandleChainMerges() throws {
        // A linked to B; C shares a handle with B but has no link id.
        // Union-find must fuse all three.
        let db = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Ellis", last: "Marsh", phones: ["+15550000021"], linkID: "L-M"),
            FixtureRecord(pk: 2, first: "Ellis", last: "Marsh", phones: ["+15550000022"], linkID: "L-M"),
            FixtureRecord(pk: 3, first: "Ellis", last: "Marsh",
                          phones: ["+15550000022", "+15550000023"]),
        ])
        let resolved = resolve([db])
        XCTAssertEqual(resolved.allContacts.count, 1)
        XCTAssertEqual(resolved.allContacts.first?.handles,
                       [Handle(raw: "+15550000021"),
                        Handle(raw: "+15550000022"),
                        Handle(raw: "+15550000023")])
    }

    func testLinkAcrossSourcesMergesDisjointHandles() throws {
        // The same link UUID appearing in two Source DBs (e.g. iCloud +
        // Exchange cards linked by the user) merges across sources, while
        // an unlinked bystander in either source stays separate.
        let sourceA = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Sasha", last: "Quill",
                          phones: ["+15550000031"], linkID: "XSRC-LINK"),
        ])
        let sourceB = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Sasha", last: "Quill",
                          emails: ["sasha@example.com"], linkID: "XSRC-LINK"),
            FixtureRecord(pk: 2, first: "Morgan", last: "Reed",
                          phones: ["+15550000039"]),
        ])
        let resolved = resolve([sourceA, sourceB])

        XCTAssertEqual(resolved.allContacts.count, 2)
        let sasha = resolved.contact(for: Handle(raw: "+15550000031"))
        XCTAssertEqual(sasha?.handles,
                       [Handle(raw: "+15550000031"), Handle(raw: "sasha@example.com")])
        XCTAssertEqual(sasha?.personKey,
                       resolved.contact(for: Handle(raw: "sasha@example.com"))?.personKey)
        XCTAssertEqual(resolved.contact(for: Handle(raw: "+15550000039"))?.displayName, "Morgan Reed")
    }

    func testLinkIDsInOneSourceOnlyDoNotTouchOtherSources() throws {
        // Link ids populated in source A only. The pair in A merges; a
        // same-named record in source B (no link, no shared handle) must
        // stay a separate person — cross-source same-name is NOT a merge key.
        let sourceA = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Jordan", last: "Lake",
                          phones: ["+15550000041"], linkID: "A-ONLY"),
            FixtureRecord(pk: 2, first: "Jordan", last: "Lake",
                          phones: ["+15550000042"], linkID: "A-ONLY"),
        ])
        let sourceB = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Jordan", last: "Lake",
                          phones: ["+15550000043"]),
        ])
        let resolved = resolve([sourceA, sourceB])

        XCTAssertEqual(resolved.allContacts.count, 2,
                       "Linked pair merges; unlinked same-name stays separate")
        let merged = resolved.contact(for: Handle(raw: "+15550000041"))
        XCTAssertEqual(merged?.handles,
                       [Handle(raw: "+15550000041"), Handle(raw: "+15550000042")])
        let lone = resolved.contact(for: Handle(raw: "+15550000043"))
        XCTAssertNotEqual(merged?.personKey, lone?.personKey)
    }

    // MARK: - 2. Conflation invariant (same name is NEVER a merge key)

    func testSameNameUnlinkedCardsStayTwoContacts() throws {
        // The just-fixed conflation bug, pinned: two people named the same,
        // disjoint handles, NO link → two contacts, two identities.
        let db = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Avery", last: "Stone", phones: ["+15550000051"]),
            FixtureRecord(pk: 2, first: "Avery", last: "Stone", phones: ["+15550000052"]),
        ])
        let resolved = resolve([db])

        XCTAssertEqual(resolved.allContacts.count, 2,
                       "Same-name-only records must NOT merge (conflation invariant)")
        let a = resolved.contact(for: Handle(raw: "+15550000051"))
        let b = resolved.contact(for: Handle(raw: "+15550000052"))
        XCTAssertNotEqual(a?.personKey, b?.personKey)
        XCTAssertEqual(a?.handles.count, 1)
        XCTAssertEqual(b?.handles.count, 1)
    }

    func testEmptyOrWhitespaceLinkIDNeverMerges() throws {
        // An empty-string link id is not a user-made link. Unioning on it
        // would fuse every record carrying one — the conflation bug by a
        // different door.
        let db = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Avery", last: "Stone", phones: ["+15550000061"], linkID: ""),
            FixtureRecord(pk: 2, first: "Avery", last: "Stone", phones: ["+15550000062"], linkID: ""),
            FixtureRecord(pk: 3, first: "Kai", last: "Moss", phones: ["+15550000063"], linkID: "   "),
            FixtureRecord(pk: 4, first: "Kai", last: "Moss", phones: ["+15550000064"], linkID: "   "),
        ])
        let resolved = resolve([db])
        XCTAssertEqual(resolved.allContacts.count, 4,
                       "Empty/whitespace link ids must not union anything")
    }

    func testDistinctLinkIDsStaySeparate() throws {
        let db = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Avery", last: "Stone", phones: ["+15550000071"], linkID: "L-A"),
            FixtureRecord(pk: 2, first: "Avery", last: "Stone", phones: ["+15550000072"], linkID: "L-B"),
        ])
        let resolved = resolve([db])
        XCTAssertEqual(resolved.allContacts.count, 2,
                       "Different link ids are different link groups")
    }

    // MARK: - 3. Existing behavior preserved

    func testSharedHandleMergeAcrossSourcesStillWorks() throws {
        // Pre-existing union rule, re-pinned: no link ids anywhere, shared
        // normalized handle across sources → one contact.
        let sourceA = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Harper", last: "Finch", phones: ["+15550000081"]),
        ])
        let sourceB = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Harper", last: "Finch",
                          phones: ["(555) 000-0081"], emails: ["harper@example.com"]),
        ])
        let resolved = resolve([sourceA, sourceB])
        XCTAssertEqual(resolved.allContacts.count, 1)
        XCTAssertEqual(resolved.allContacts.first?.handles,
                       [Handle(raw: "+15550000081"), Handle(raw: "harper@example.com")])
    }

    func testLinkedMeRecordPropagatesMeAcrossTheMerge() throws {
        // The "Me" card linked to a second card that owns the handles: the
        // merged group must surface as meContact WITH those handles.
        let db = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Riley", last: "Soto", linkID: "ME-L", isMe: true),
            FixtureRecord(pk: 2, first: "Riley", last: "Soto",
                          phones: ["+15550000091"], linkID: "ME-L"),
        ])
        let resolved = resolve([db])
        XCTAssertEqual(resolved.allContacts.count, 1)
        XCTAssertNotNil(resolved.meContact)
        XCTAssertEqual(resolved.meContact?.handles, [Handle(raw: "+15550000091")],
                       "Me-ness propagates through the link union to the merged contact")
    }

    func testLinkedCardsNameAndAvatarDonorIsDeterministic() throws {
        // Linked cards can carry DIFFERENT names. The donor must be stable:
        // lowest pk (within one source) wins the name; the avatar is the
        // first non-nil in the same order.
        let db = try makeSourceDB([
            FixtureRecord(pk: 2, first: "Avery", last: "Stone",
                          phones: ["+15550000101"], linkID: "L-D"),
            FixtureRecord(pk: 5, first: "Ave", last: "Stone-Smith",
                          phones: ["+15550000102"], linkID: "L-D", thumbnail: framedAvatar),
        ])
        let resolved = resolve([db], loadAvatars: true)
        XCTAssertEqual(resolved.allContacts.count, 1)
        let merged = try XCTUnwrap(resolved.allContacts.first)
        XCTAssertEqual(merged.displayName, "Avery Stone", "Lowest-pk record donates the name")
        XCTAssertEqual(merged.avatarData, framedAvatarPayload,
                       "First non-nil avatar in deterministic member order is kept")
        XCTAssertEqual(merged.handles.count, 2)
    }

    // MARK: - 4. Hidden linked cards (codex review finding 2)

    func testHiddenLinkedCardDoesNotJoinTheUnion() throws {
        // Contacts' own unified fetch admits link members only where
        // displayFlags & 256 == 0. A HIDDEN card sharing a link id must
        // not merge — it could otherwise donate the visible person's name
        // (lower pk) or become the preferred share handle (lower number).
        let db = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Quinn", last: "Alder",
                          phones: ["+15550000111"], linkID: "L-H", displayFlags: 256),
            FixtureRecord(pk: 2, first: "Quinn", last: "Birch",
                          phones: ["+15550000112"], linkID: "L-H", displayFlags: 0),
        ])
        let resolved = resolve([db])

        XCTAssertEqual(resolved.allContacts.count, 2,
                       "Hidden card's link id must be ignored")
        let visible = resolved.contact(for: Handle(raw: "+15550000112"))
        XCTAssertEqual(visible?.displayName, "Quinn Birch",
                       "The hidden lower-pk card must not donate the name")
        XCTAssertEqual(visible?.handles, [Handle(raw: "+15550000112")],
                       "The hidden card's number must not join the visible person")
        // The hidden record itself still resolves by its own handle (it is
        // excluded from LINK grouping, not from existence).
        XCTAssertEqual(resolved.contact(for: Handle(raw: "+15550000111"))?.displayName, "Quinn Alder")
    }

    func testOtherDisplayFlagBitsStillLinkButNullFlagsDoNot() throws {
        // Contacts' own predicate is `displayFlags & 256 == 0`: bits like
        // 64/128/192 pass (real stores carry them on ordinary visible
        // records), and NULL does NOT (SQL `NULL & 256` is NULL, not 0 —
        // codex ran Apple's predicate against NULL/0/64/256 and it
        // selected only 0 and 64). Core Data stamps the default 0 on real
        // stores, so NULL only appears in foreign ones; we match Apple's
        // predicate exactly.
        let db = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Dana", last: "Wren",
                          phones: ["+15550000121"], linkID: "L-F", displayFlags: 64),
            FixtureRecord(pk: 2, first: "Dana", last: "Wren",
                          phones: ["+15550000122"], linkID: "L-F", displayFlags: 192),
            FixtureRecord(pk: 3, first: "Dana", last: "Wren",
                          phones: ["+15550000123"], linkID: "L-F", displayFlags: nil),
        ])
        let resolved = resolve([db])
        XCTAssertEqual(resolved.allContacts.count, 2,
                       "64/192 link; the NULL-flags row is excluded like Contacts excludes it")
        let linked = resolved.contact(for: Handle(raw: "+15550000121"))
        XCTAssertEqual(linked?.handles,
                       [Handle(raw: "+15550000121"), Handle(raw: "+15550000122")])
        XCTAssertEqual(resolved.contact(for: Handle(raw: "+15550000123"))?.handles.count, 1)
    }

    // MARK: - 5. Schema-variance fallbacks

    func testStoreWithoutDisplayFlagsColumnStillLinks() throws {
        // Flags-filtered query fails on a store lacking ZDISPLAYFLAGS →
        // fall back to the flag-less link query; links still merge.
        let db = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Remy", last: "Ash", phones: ["+15550000131"], linkID: "L-NF"),
            FixtureRecord(pk: 2, first: "Remy", last: "Ash", phones: ["+15550000132"], linkID: "L-NF"),
        ], includeDisplayFlagsColumn: false)
        let resolved = resolve([db])
        XCTAssertEqual(resolved.allContacts.count, 1)
        XCTAssertEqual(resolved.allContacts.first?.handles.count, 2)
    }

    func testStoreWithoutImageColumnsStillResolvesContacts() throws {
        // Codex round-2 finding 1: the avatar statement failing (store
        // without image columns) must not take the source's names, handles
        // and links down with it — people resolve, just photo-less.
        let db = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Noor", last: "Vale", phones: ["+15550000191"], linkID: "L-NI", displayFlags: 0),
            FixtureRecord(pk: 2, first: "Noor", last: "Vale", phones: ["+15550000192"], linkID: "L-NI", displayFlags: 0),
        ], includeImageColumns: false)
        let resolved = resolve([db], loadAvatars: true)
        XCTAssertEqual(resolved.allContacts.count, 1,
                       "Names/handles/links survive an avatar query failure")
        XCTAssertEqual(resolved.allContacts.first?.handles.count, 2)
        XCTAssertNil(resolved.allContacts.first?.avatarData)
    }

    func testLowercaseDeclaredColumnsStillProbeAndFilter() throws {
        // Codex round-3 finding 2: a foreign store declaring `zLinkId` /
        // `zDisplayFlags` is still queryable by the uppercase SQL, so the
        // probe must find the columns case-insensitively — otherwise the
        // resolver would run the UNFILTERED link query and admit the
        // hidden card (which then donates the name via lower pk).
        let db = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Vesper", last: "Hale",
                          phones: ["+15550000211"], linkID: "L-LC", displayFlags: 256),
            FixtureRecord(pk: 2, first: "Vesper", last: "Hollis",
                          phones: ["+15550000212"], linkID: "L-LC", displayFlags: 0),
            FixtureRecord(pk: 3, first: "Vesper", last: "Hollis",
                          phones: ["+15550000213"], linkID: "L-LC", displayFlags: 0),
        ], lowercaseVariantColumns: true)
        let resolved = resolve([db])

        XCTAssertEqual(resolved.allContacts.count, 2,
                       "Visible pair links; the hidden card stays out despite lowercase declarations")
        let visible = resolved.contact(for: Handle(raw: "+15550000212"))
        XCTAssertEqual(visible?.displayName, "Vesper Hollis",
                       "The hidden lower-pk card must not donate the name")
        XCTAssertEqual(visible?.handles,
                       [Handle(raw: "+15550000212"), Handle(raw: "+15550000213")])
    }

    func testStoreWithoutLinkColumnDegradesToHandleUnions() throws {
        // A store predating ZLINKID: both link queries fail, names and
        // handles are untouched, shared-handle merging still works.
        let db = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Blair", last: "Oak", phones: ["+15550000141"]),
            FixtureRecord(pk: 2, first: "Blair", last: "Oak",
                          phones: ["+15550000141", "+15550000142"]),
            FixtureRecord(pk: 3, first: "Blair", last: "Oak", phones: ["+15550000143"]),
        ], includeLinkColumn: false, includeDisplayFlagsColumn: false)
        let resolved = resolve([db])
        XCTAssertEqual(resolved.allContacts.count, 2,
                       "Shared-handle merge works; same-name-only stays separate")
    }

    // MARK: - 6. Name aliases survive the merge (codex review finding 4)

    func testMergedContactExposesAllMemberNamesAsAliases() throws {
        let db = try makeSourceDB([
            FixtureRecord(pk: 1, first: "Avery", last: "Stone", phones: ["+15550000151"], linkID: "L-A1"),
            FixtureRecord(pk: 2, first: "Ave", last: "Stone-Smith", phones: ["+15550000152"], linkID: "L-A1"),
            FixtureRecord(pk: 3, first: "Solo", last: "Card", phones: ["+15550000153"]),
        ])
        let resolved = resolve([db])
        let merged = try XCTUnwrap(resolved.contact(for: Handle(raw: "+15550000151")))
        XCTAssertEqual(merged.displayName, "Avery Stone")
        XCTAssertEqual(merged.allNames, ["Avery Stone", "Ave Stone-Smith"],
                       "The losing card's name stays reachable as an alias")
        let solo = try XCTUnwrap(resolved.contact(for: Handle(raw: "+15550000153")))
        XCTAssertEqual(solo.allNames, ["Solo Card"])
    }

    func testSearchPersonFilterResolvesTheLosingCardName() throws {
        // from:"Stone-Smith" must keep finding the person after the merge
        // renamed them to the donor's name.
        let merged = Contact(
            displayName: "Avery Stone",
            handles: [Handle(raw: "+15550000161"), Handle(raw: "+15550000162")],
            nameAliases: ["Avery Stone", "Ave Stone-Smith"]
        )
        let contacts = ResolvedContacts(
            byHandle: Dictionary(uniqueKeysWithValues: merged.handles.map { ($0, merged) }),
            allContacts: [merged]
        )
        let hits = MessageSearch.resolveHandles(forFilter: "stone-smith", contacts: contacts)
        XCTAssertTrue(hits.contains("+15550000161"))
        XCTAssertTrue(hits.contains("+15550000162"))
    }

    func testMeFilterMatchesMergedMeAlias() throws {
        let me = Contact(
            displayName: "Riley Soto",
            handles: [Handle(raw: "+15550000171")],
            nameAliases: ["Riley Soto", "R. Soto-Vega"]
        )
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [me], meContact: me)
        XCTAssertTrue(MessageSearch.isMeFilter("soto-vega", contacts: contacts),
                      "A Me card's losing linked name still counts as me")
        XCTAssertFalse(MessageSearch.isMeFilter("someone else", contacts: contacts))
    }

    // MARK: - 7. Hidden-set expansion (codex review finding 3)

    func testExpandHiddenCoversEverySpellingOfAMergedPerson() throws {
        let merged = Contact(
            displayName: "Avery Stone",
            handles: [Handle(raw: "+15550000181"), Handle(raw: "+15550000182")],
            nameAliases: ["Avery Stone", "Ave Stone-Smith"]
        )
        let bystander = Contact(displayName: "Solo Card", handles: [Handle(raw: "+15550000189")])
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [merged, bystander])

        // Hidden under the OLD alias name — all spellings must follow.
        let byName = NostalgiaViewModel.expandHidden(["Ave Stone-Smith"], contacts: contacts)
        XCTAssertTrue(byName.contains("Avery Stone"))
        XCTAssertTrue(byName.contains("name:Avery Stone"))
        XCTAssertTrue(byName.contains("person:\(merged.personKey)"))
        XCTAssertTrue(byName.contains("handle:+15550000182"))

        // Hidden under a FORMER person key (the other card's old min
        // handle) — same expansion.
        let byOldKey = NostalgiaViewModel.expandHidden(["person:+15550000182"], contacts: contacts)
        XCTAssertTrue(byOldKey.contains("Ave Stone-Smith"))
        XCTAssertTrue(byOldKey.contains("Avery Stone"))

        // The bystander never gets hidden.
        XCTAssertFalse(byName.contains("Solo Card"))
        XCTAssertFalse(byOldKey.contains("Solo Card"))

        // Empty hidden set stays empty (no allocation of spellings).
        XCTAssertTrue(NostalgiaViewModel.expandHidden([], contacts: contacts).isEmpty)
    }

    func testExpandHiddenDoesNotChainThroughSharedAliases() throws {
        // Codex round-2 finding 3: two UNRELATED people share an alias
        // name. Hiding person A by their unique key must not hide person B
        // through A's generated alias — expansion matches each contact
        // against the ORIGINAL persisted set only, in any iteration order.
        let a = Contact(
            displayName: "Ada North",
            handles: [Handle(raw: "+15550000201")],
            nameAliases: ["Ada North", "Alex Common"]
        )
        let b = Contact(
            displayName: "Brooke South",
            handles: [Handle(raw: "+15550000202")],
            nameAliases: ["Brooke South", "Alex Common"]
        )
        for ordering in [[a, b], [b, a]] {
            let contacts = ResolvedContacts(byHandle: [:], allContacts: ordering)
            let expanded = NostalgiaViewModel.expandHidden(
                ["person:\(a.personKey)"], contacts: contacts
            )
            XCTAssertTrue(expanded.contains("Ada North"))
            XCTAssertTrue(expanded.contains("Alex Common"),
                          "A's own alias spelling is hidden with A")
            XCTAssertFalse(expanded.contains("Brooke South"),
                           "B's distinct name must stay visible in either order")
            XCTAssertFalse(expanded.contains("person:\(b.personKey)"))
            XCTAssertFalse(expanded.contains("handle:+15550000202"))
        }

        // An EXPLICIT hide of the shared alias name still hides both —
        // both match the original persisted set directly.
        let contacts = ResolvedContacts(byHandle: [:], allContacts: [a, b])
        let byShared = NostalgiaViewModel.expandHidden(["Alex Common"], contacts: contacts)
        XCTAssertTrue(byShared.contains("Ada North"))
        XCTAssertTrue(byShared.contains("Brooke South"))
    }
}
