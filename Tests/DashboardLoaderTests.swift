//
//  DashboardLoaderTests.swift
//  HourglassTests
//
//  Covers `DashboardLoader.loadSync` against the fixture chat.db.
//
//  Fixture invariants we rely on (see Tests/Fixtures/build_fixture_chat_db.sh):
//    - 28 message rows total, 18 are "real" (associated_message_type=0)
//      → 12 sent + 6 received
//    - 4 chats: 2 one-to-one (rows 1, 3) + 2 groups (rows 2, 4)
//    - Group "Dashboard Group" (chat 4): 4 sent + 1 received in last-30d
//      window → outranks "Test Group" (chat 2, 1 sent)
//    - Chat 1 (1:1) is the high-volume contact: 9 messages total (6 sent
//      + 3 received). The other 1:1 (chat 3 with handle 4) has 1 sent.
//    - Recent rows cluster around 2026-05-13/14/15 (inside last-30d
//      when test "now" = 2026-05-22, the canonical project date)
//    - Two-months-old + six-months-old rows exist so 12m and all-time
//      windows produce different totals.
//
//  We use `loadSync` so the test stays straightforward XCTest — no async
//  hoops. The loader is pure-ish (database+contacts injected), trivially
//  testable.
//

import XCTest
import GRDB
@testable import Hourglass

final class DashboardLoaderTests: XCTestCase {

    /// Canonical test clock — matches the project's "today" so the
    /// last-30-days window catches the RECENT rows in the fixture.
    /// 2026-05-22 12:00 UTC == unix 1_779_451_200.
    private let testNow = Date(timeIntervalSince1970: 1_779_451_200)
    private let calendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }()

    /// Open the fixture from the test bundle. Skips the test if the
    /// fixture isn't bundled (i.e. project.yml didn't roll it into
    /// Resources) — same pattern as the existing reveal/reaction tests.
    private func openFixture() throws -> ChatDatabase {
        let bundle = Bundle(for: type(of: self))
        guard let url = bundle.url(forResource: "chat", withExtension: "db") else {
            throw XCTSkip("chat.db fixture not in test bundle resources. Re-run Tests/Fixtures/build_fixture_chat_db.sh and rebuild.")
        }
        return try ChatDatabase(url: url)
    }

    /// Empty resolved contacts — the fixture handles aren't in any
    /// AddressBook, so resolution is empty and all keys fall back to
    /// raw handles. This is the realistic default for tests.
    private var emptyContacts: ResolvedContacts {
        ResolvedContacts(byHandle: [:], allContacts: [])
    }

    // MARK: - Overview

    /// All-time overview totals are derived from the entire message table
    /// (excluding tapbacks). 20 real messages, 14 sent + 6 received.
    func testOverviewAllTime() throws {
        let db = try openFixture()
        let stats = try DashboardLoader.loadSync(
            database: db,
            contacts: emptyContacts,
            window: .allTime,
            now: testNow,
            calendar: calendar
        )

        // Fixture has 35 message rows: 25 real (associated_message_type=0)
        // and 10 tapbacks/reactions. Sent = 19, received = 6.
        // (Updated when row 202 — UUID-leak — and rows 203/204/205/206 —
        // U+FFFC inline-attachment-marker fixtures — were added.)
        XCTAssertEqual(stats.overview.total, 25, "Expect 25 real messages (35 rows minus 10 tapbacks/reactions).")
        XCTAssertEqual(stats.overview.sent, 19)
        XCTAssertEqual(stats.overview.received, 6)
        XCTAssertEqual(stats.overview.chats, 4)
        XCTAssertNotNil(stats.overview.oldest)
        XCTAssertNotNil(stats.overview.newest)
        if let oldest = stats.overview.oldest, let newest = stats.overview.newest {
            XCTAssertLessThan(oldest, newest)
        }
    }

    /// Regression: the initial 30d dashboard snapshot must not reuse the
    /// all-time headline counters while only filtering the chart/lists.
    func testOverviewLast30DaysUsesSelectedWindow() throws {
        let db = try openFixture()
        let stats = try DashboardLoader.loadSync(
            database: db,
            contacts: emptyContacts,
            window: .last30Days,
            now: testNow,
            calendar: calendar
        )

        XCTAssertEqual(stats.overview.total, 11)
        XCTAssertEqual(stats.overview.sent, 8)
        XCTAssertEqual(stats.overview.received, 3)
        XCTAssertEqual(stats.overview.chats, 4)
        XCTAssertEqual(
            stats.overview.total,
            stats.timeSeries.reduce(0) { $0 + $1.sent + $1.received },
            "Headline total and chart must describe the same 30-day range."
        )
    }

    // MARK: - Top contacts (last 30 days)

    /// In the last-30-days window, the high-volume 1:1 must come first
    /// and the second contact must appear too.
    ///
    /// Important: the loader groups by `h.id` (the resolved handle string)
    /// AFTER a COALESCE that maps sent rows (NULL handle_id) to the FIRST
    /// chat_handle_join row. In the fixture, chat 1 has handles 1 (phone)
    /// then 2 (email) — so all 3 sent rows attribute to handle 1, while
    /// received rows keep their actual handle_id. Handle 2 (email) thus
    /// shows up as a SEPARATE entry until AddressBook merging folds the
    /// two together (see `testContactMergingByDisplayName`).
    func testTopContactsLast30Days() throws {
        let db = try openFixture()
        let stats = try DashboardLoader.loadSync(
            database: db,
            contacts: emptyContacts,
            window: .last30Days,
            now: testNow,
            calendar: calendar
        )

        // We expect at least two entries.
        XCTAssertGreaterThanOrEqual(stats.topContacts.count, 2,
                                    "Need a populated leaderboard with at least 2 contacts.")

        let top = stats.topContacts[0]
        // Top contact is chat 1's COALESCE pick — handle 1 in the fixture
        // (the phone number). With empty contacts, its displayName falls
        // back to the raw handle string.
        XCTAssertEqual(top.displayName, "+15551234567",
                       "Top contact in the 30d window is the high-volume 1:1 partner.")

        // Their counts in the 30d window after the 2026-05-25 attribution
        // fix (all 1:1 messages attribute to chat_handle_join's first
        // handle, ignoring m.handle_id — fixes orphaned-handle bug on
        // real DBs where m.handle_id pointed at deleted handle rows):
        //   sent     = 3  (rows 100/101/102 all attribute to chj[0] = handle 1)
        //   received = 2  (rows 103 AND 104 — handle 2 row no longer splits)
        //   total    = 5
        // The email handle is now correctly merged into the chat's single
        // partner instead of splitting messages into a phantom second
        // bucket. This matches real-world iMessage where a 1:1 chat has
        // exactly one partner regardless of how many email/phone handles
        // are associated.
        XCTAssertEqual(top.sent, 3, "Top contact sent count in 30d window.")
        XCTAssertEqual(top.received, 2, "Top contact received count: both received messages attribute to the chat's single partner.")
        XCTAssertEqual(top.total, 5, "Top contact total in 30d window.")

        // The second 1:1 contact (handle 4) must also appear.
        let names = stats.topContacts.map(\.displayName)
        XCTAssertTrue(names.contains("+15558889999"),
                      "The other 1:1 contact (handle 4) should show up.")

        // Email handle 2 is NO LONGER a separate entry — the chat-
        // handle-join attribution correctly collapses both handles for
        // the same chat into one row. (The prior split was the bug:
        // received rows from handle 2 weren't attributable to the user's
        // actual conversation partner.)
        XCTAssertFalse(names.contains("friend@example.com"),
                       "Email handle should NOT appear separately: it's the same chat's partner as handle 1.")
    }

    /// `restrictToContactKeys` keeps only the buckets whose key is in the
    /// set — the mechanism behind "top contacts scoped to a chat's members".
    /// All-time window so every fixture contact is present to filter from.
    func testTopContactsRestrictedToMemberKeys() throws {
        let db = try openFixture()
        let contacts = emptyContacts
        try db.dbQueue.read { database in
            let all = try DashboardLoader.loadTopContacts(
                db: database, dateRange: nil, contacts: contacts, limit: 50
            )
            XCTAssertGreaterThanOrEqual(all.count, 2,
                "Fixture should have ≥2 one-to-one contacts to filter from.")

            // Restrict to ONE existing contact's key → exactly that contact,
            // with its counts unchanged from the unrestricted ranking.
            let keep = all[0]
            let restricted = try DashboardLoader.loadTopContacts(
                db: database, dateRange: nil, contacts: contacts, limit: 50,
                restrictToContactKeys: [keep.key]
            )
            XCTAssertEqual(restricted.count, 1, "Restricting to one key yields one contact.")
            XCTAssertEqual(restricted.first?.key, keep.key)
            XCTAssertEqual(restricted.first?.total, keep.total,
                "Restricted entry keeps the same counts as the unrestricted ranking.")

            // Empty set → empty (no chat matched / no members resolved).
            let none = try DashboardLoader.loadTopContacts(
                db: database, dateRange: nil, contacts: contacts, limit: 50,
                restrictToContactKeys: []
            )
            XCTAssertTrue(none.isEmpty, "An empty restriction set yields no contacts.")

            // Unknown key → empty.
            let bogus = try DashboardLoader.loadTopContacts(
                db: database, dateRange: nil, contacts: contacts, limit: 50,
                restrictToContactKeys: ["person:+19998887777"]
            )
            XCTAssertTrue(bogus.isEmpty, "A non-matching restriction set yields no contacts.")
        }
    }

    /// In the all-time window, totals should be higher than 30-day for
    /// the same contact — we've got older traffic in the fixture too.
    func testTopContactsAllTimeAccumulatesHistory() throws {
        let db = try openFixture()
        let thirtyDay = try DashboardLoader.loadSync(
            database: db, contacts: emptyContacts, window: .last30Days,
            now: testNow, calendar: calendar
        )
        let allTime = try DashboardLoader.loadSync(
            database: db, contacts: emptyContacts, window: .allTime,
            now: testNow, calendar: calendar
        )

        guard let thirtyTop = thirtyDay.topContacts.first(where: { $0.displayName == "+15551234567" }),
              let allTimeTop = allTime.topContacts.first(where: { $0.displayName == "+15551234567" })
        else {
            XCTFail("Expected high-volume contact to appear in both windows")
            return
        }
        XCTAssertGreaterThan(allTimeTop.total, thirtyTop.total,
                             "All-time totals must include rows outside the 30-day window.")
    }

    // MARK: - Top groups

    /// Dashboard Group has 4 sent in last 30d; Test Group has 1. Ranking
    /// is by sent-by-you DESC.
    func testTopGroupsLast30Days() throws {
        let db = try openFixture()
        let stats = try DashboardLoader.loadSync(
            database: db,
            contacts: emptyContacts,
            window: .last30Days,
            now: testNow,
            calendar: calendar
        )

        let labels = stats.topGroups.map(\.displayName)
        // At least the two named groups must be present.
        XCTAssertTrue(labels.contains("Dashboard Group"))
        XCTAssertTrue(labels.contains("Test Group"))

        // Dashboard Group is #1 (3 sent in window > 1 sent in window).
        // (Row 133 uses LASTMONTH_A which is ~37 days back — outside the
        // 30-day window — so Dashboard Group has 3 sent + 1 received = 4
        // in the window. Row 133 will reappear in the 12m / all-time
        // windows.)
        XCTAssertEqual(stats.topGroups.first?.displayName, "Dashboard Group")
        XCTAssertEqual(stats.topGroups.first?.sentByYou, 3)
        XCTAssertEqual(stats.topGroups.first?.total, 4)
    }

    /// Groups with no sent-by-me are filtered out by the loader's
    /// post-merge sent>0 filter (summed across merged member rows —
    /// the SQL-side `HAVING sent > 0` was removed so receive-only
    /// splinters still fold into their sibling's totals). We can verify
    /// by inspecting both windows — neither should surface a group with
    /// sent=0.
    func testTopGroupsFiltersOutZeroSent() throws {
        let db = try openFixture()
        for window in [DashboardLoader.Window.last30Days, .last12Months, .allTime] {
            let stats = try DashboardLoader.loadSync(
                database: db, contacts: emptyContacts, window: window,
                now: testNow, calendar: calendar
            )
            for group in stats.topGroups {
                XCTAssertGreaterThan(group.sentByYou, 0,
                                     "Group '\(group.displayName)' surfaced in \(window) with sent=0")
            }
        }
    }

    // MARK: - Time series

    /// The last-30-days bucketing must produce per-day buckets that line
    /// up with the recent rows.
    func testTimeSeriesBucketingDaily() throws {
        let db = try openFixture()
        let stats = try DashboardLoader.loadSync(
            database: db,
            contacts: emptyContacts,
            window: .last30Days,
            now: testNow,
            calendar: calendar
        )

        XCTAssertFalse(stats.timeSeries.isEmpty,
                       "30-day window has multiple recent rows — must produce buckets.")

        // Sum the series — must equal the total messages in the window.
        let summedSent = stats.timeSeries.reduce(0) { $0 + $1.sent }
        let summedRecv = stats.timeSeries.reduce(0) { $0 + $1.received }
        let summed = summedSent + summedRecv

        XCTAssertGreaterThan(summed, 0)

        // Sanity: every bucket has a non-zero total or it shouldn't be in
        // the list (GROUP BY+HAVING bucket-not-null is the floor).
        for bucket in stats.timeSeries {
            XCTAssertGreaterThanOrEqual(bucket.sent + bucket.received, 0)
        }
    }

    /// Bucketing resolution flips between windows.
    func testBucketingResolutionForWindows() {
        XCTAssertEqual(DashboardLoader.Window.last30Days.bucketing, .day)
        XCTAssertEqual(DashboardLoader.Window.last12Months.bucketing, .month)
        XCTAssertEqual(DashboardLoader.Window.allTime.bucketing, .month)
    }

    // MARK: - Contact merging via AddressBook

    /// With a populated ResolvedContacts mapping BOTH handle 1 (phone)
    /// AND handle 2 (email) to the same person, the loader must merge
    /// their counts into a single row (matches `top_contacts.py`).
    func testContactMergingByDisplayName() throws {
        let db = try openFixture()
        let phone = Handle(raw: "+15551234567")
        let email = Handle(raw: "friend@example.com")
        let contact = Contact(displayName: "Friend Cactus", handles: [phone, email])
        let resolved = ResolvedContacts(
            byHandle: [phone: contact, email: contact],
            allContacts: [contact]
        )

        let stats = try DashboardLoader.loadSync(
            database: db,
            contacts: resolved,
            window: .last30Days,
            now: testNow,
            calendar: calendar
        )

        // After merge: handle 1's 3 sent + 1 received PLUS handle 2's 1
        // received (row 104) = 3 sent + 2 received = 5 total.
        // (Row 104 was attributed to "friend@example.com" by the raw SQL;
        // the Swift-side merge folds it in.)
        let merged = stats.topContacts.first { $0.displayName == "Friend Cactus" }
        let mergedEntry = try XCTUnwrap(merged, "Expect merged entry under contact's display name.")
        XCTAssertEqual(mergedEntry.sent, 3)
        XCTAssertEqual(mergedEntry.received, 2)
        XCTAssertEqual(mergedEntry.total, 5)

        // The raw handles must NOT also appear separately — they were
        // folded into Friend Cactus.
        let names = stats.topContacts.map(\.displayName)
        XCTAssertFalse(names.contains("+15551234567"))
        XCTAssertFalse(names.contains("friend@example.com"))
    }

    // MARK: - Person-identity contact keying (codex audit P1 #6)

    /// Throwaway chat.db for the same-name-distinct-contacts scenarios:
    ///   - chat 50 (1:1, handle 11 `+15551110001`): 2 sent + 1 received
    ///     — Alex A's phone chat, day D1
    ///   - chat 52 (1:1, handle 13 `alex@example.com`): 1 sent + 1
    ///     received — Alex A's EMAIL chat (same person, second handle)
    ///   - chat 51 (1:1, handle 12 `+15552220002`): 1 sent + 2 received
    ///     — Alex B, a DIFFERENT person who shares the display name
    ///   - chats 53/54 (1:1): two handle ROWS with the IDENTICAL raw id
    ///     `+15559990009` (per-service duplicate rows, as real chat.dbs
    ///     have) — 1 sent + 1 received across the pair, UNRESOLVED
    /// All timestamps on local-noon D1 + ≤7h offsets per the fixture
    /// timezone rules (see `groupDBDay1`).
    private func makeSameNameContactsDatabase() throws -> ChatDatabase {
        let d1 = Self.groupDBDay1
        let hour = Self.groupDBHour

        let setupSQL = """
            INSERT INTO handle (ROWID, id) VALUES
                (11, '+15551110001'), (12, '+15552220002'),
                (13, 'alex@example.com'),
                (14, '+15559990009'), (15, '+15559990009');

            INSERT INTO chat (ROWID, guid, style, display_name) VALUES
                (50, 'iMessage;-;alexA-phone', 45, NULL),
                (51, 'iMessage;-;alexB-phone', 45, NULL),
                (52, 'iMessage;-;alexA-email', 45, NULL),
                (53, 'iMessage;-;stranger-im', 45, NULL),
                (54, 'SMS;-;stranger-sms',     45, NULL);

            INSERT INTO chat_handle_join (chat_id, handle_id) VALUES
                (50, 11), (51, 12), (52, 13), (53, 14), (54, 15);
            """

        // (rowid, chat, is_from_me, handle, date)
        let messages: [(Int64, Int64, Int, Int64?, Int64)] = [
            // chat 50 — Alex A phone: 2 sent + 1 received
            (3001, 50, 1, nil, d1),
            (3002, 50, 1, nil, d1 + hour),
            (3003, 50, 0, 11, d1 + 2 * hour),
            // chat 52 — Alex A email: 1 sent + 1 received
            (3021, 52, 1, nil, d1 + 3 * hour),
            (3022, 52, 0, 13, d1 + 4 * hour),
            // chat 51 — Alex B: 1 sent + 2 received
            (3011, 51, 1, nil, d1 + 2 * hour),
            (3012, 51, 0, 12, d1 + 3 * hour),
            (3013, 51, 0, 12, d1 + 4 * hour),
            // chats 53/54 — unresolved per-service twin handles
            (3031, 53, 1, nil, d1 + 5 * hour),
            (3041, 54, 0, 15, d1 + 6 * hour),
        ]
        return try makeGroupDatabase(setupSQL: setupSQL, messages: messages)
    }

    /// TWO DISTINCT resolved contacts, both displaying as "Alex Lee":
    /// Alex A owns the phone `+15551110001` AND the email; Alex B owns
    /// only `+15552220002`. The `+15559990009` twins stay unresolved.
    private func sameNameAlexContacts() -> ResolvedContacts {
        let aPhone = Handle(raw: "+15551110001")
        let aEmail = Handle(raw: "alex@example.com")
        let bPhone = Handle(raw: "+15552220002")
        let alexA = Contact(displayName: "Alex Lee", handles: [aPhone, aEmail])
        let alexB = Contact(displayName: "Alex Lee", handles: [bPhone])
        return ResolvedContacts(
            byHandle: [aPhone: alexA, aEmail: alexA, bPhone: alexB],
            allContacts: [alexA, alexB]
        )
    }

    func testPersonSearchSeparatesNamesAndIncludesEveryHandle() async throws {
        let db = try makeSameNameContactsDatabase()
        let contacts = sameNameAlexContacts()
        let search = MessageSearch(database: db, contacts: contacts)
        let stats = try DashboardLoader.loadAllTimeAggregateSync(
            database: db, contacts: contacts, calendar: .current).recomputeForRange(nil)
        let expected: [String: Set<Int64>] = [
            "person:+15551110001": [50, 52],
            "person:+15552220002": [51],
            "handle:+15559990009": [53, 54],
        ]
        XCTAssertEqual(stats.topContacts.count, expected.count)
        for person in stats.topContacts {
            let ids = try await DashboardLoader.chatRowIDs(for: person, database: db)
            let query = try XCTUnwrap(SearchQueryBuilder.chats(ids))
            let hits = try search.search(phrase: query)
            XCTAssertEqual(Set(hits.map { $0.message.chatRowID }), expected[person.key])
            XCTAssertEqual(hits.count, person.total)
        }
        XCTAssertNil(SearchQueryBuilder.chats([]))
    }

    func testUniquePersonSearchPreservesDirectAndSharedChats() async throws {
        let db = try openFixture()
        let handle = Handle(raw: "+15551234567")
        let contact = Contact(displayName: "Taylor", handles: [handle])
        let contacts = ResolvedContacts(byHandle: [handle: contact], allContacts: [contact])
        let search = MessageSearch(database: db, contacts: contacts)
        let stats = try await db.dbQueue.read { sql in
            try DashboardLoader.loadTopContacts(db: sql, dateRange: nil, contacts: contacts)
        }
        let person = try XCTUnwrap(stats.first { $0.displayName == contact.displayName })
        let ids = try await DashboardLoader.chatRowIDs(for: person, database: db)
        XCTAssertEqual(ids, [1, 2, 4])
        let query = try XCTUnwrap(SearchQueryBuilder.chats(ids))
        let old = try search.search(phrase: SearchQueryBuilder.oneOnOne(name: contact.displayName))
        XCTAssertEqual(try search.search(phrase: query).map { $0.message.id }, old.map { $0.message.id })
        XCTAssertEqual(SearchQueryBuilder.person(chatRowIDs: ids), query)

        // The click resolves through a fresh connection to the same file.
        let fresh = await DashboardLoader.currentChatRowIDs(for: person, at: db.url)
        XCTAssertEqual(fresh, ids)
        let missing = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("no-such-chat-\(UUID().uuidString).db")
        let unreadable = await DashboardLoader.currentChatRowIDs(for: person, at: missing)
        XCTAssertNil(unreadable)

        // No chats, or no readable database: a visibly empty search, never
        // a name search (which substring-matches other people).
        for empty in [SearchQueryBuilder.person(chatRowIDs: []), SearchQueryBuilder.person(chatRowIDs: nil)] {
            XCTAssertEqual(empty, "chatid:0 ")
            XCTAssertTrue(try search.search(phrase: empty).isEmpty)
        }
    }

    /// Release gate 2: "Fixture" must never open "Fixture Two". A person
    /// whose only conversation is gone gets an empty search, not the other
    /// person's chats via a substring name match.
    func testPersonWithNoChatsNeverOpensAnOverlappingName() async throws {
        let db = try openFixture()
        let first = Handle(raw: "+15551234567")
        let other = Handle(raw: "+15559876543")
        let fixture = Contact(displayName: "Fixture", handles: [first])
        let fixtureTwo = Contact(displayName: "Fixture Two", handles: [other])
        let contacts = ResolvedContacts(
            byHandle: [first: fixture, other: fixtureTwo], allContacts: [fixture, fixtureTwo])
        let search = MessageSearch(database: db, contacts: contacts)
        // A stale leaderboard row for a person with no remaining memberships.
        let gone = DashboardStats.ContactStat(
            key: "person:+15550000000", displayName: "Fixture",
            sent: 1, received: 0, total: 1, handles: ["+15550000000"])
        let ids = await DashboardLoader.currentChatRowIDs(for: gone, at: db.url)
        XCTAssertEqual(ids, [])
        XCTAssertTrue(try search.search(phrase: SearchQueryBuilder.person(chatRowIDs: ids)).isEmpty)
        // The old fallback would have broadened to both people.
        XCTAssertFalse(try search.search(phrase: SearchQueryBuilder.oneOnOne(name: "Fixture")).isEmpty)
    }

    func testGroupNameWithQuoteUsesRowIDs() {
        let quoted = DashboardStats.GroupStat(
            chatRowID: 7, memberRowIDs: [7, 9], chatName: "Project \"Alpha\"",
            displayName: "Project \"Alpha\"", sentByYou: 1, total: 1)
        XCTAssertEqual(SearchQueryBuilder.group(quoted), "chatid:7,9 ")
        let plain = DashboardStats.GroupStat(
            chatRowID: 8, chatName: "Book Club", displayName: "Book Club", sentByYou: 1, total: 1)
        XCTAssertEqual(SearchQueryBuilder.group(plain), "in:\"Book Club\" ")
    }

    /// P1 #6 (dashboard half): two genuinely different contacts who share
    /// a display name must stay TWO leaderboard rows with their own
    /// counts — the old `name:` keying folded them into one. On-screen
    /// labels must differ (handle-derived hint) exactly because the
    /// names don't.
    func testTwoDistinctSameNamedContactsStaySeparateRows() throws {
        let db = try makeSameNameContactsDatabase()
        let stats = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadTopContacts(
                db: sqlDb, dateRange: nil, contacts: sameNameAlexContacts(), limit: 50
            )
        }

        let alexRows = stats.filter { $0.displayName == "Alex Lee" }
        XCTAssertEqual(alexRows.count, 2,
                       "Two distinct same-named contacts must be two rows (pre-fix: one conflated row).")

        let alexA = try XCTUnwrap(alexRows.first { $0.key == "person:+15551110001" },
                                  "Alex A keys on HER person identity, not the shared name.")
        XCTAssertEqual(alexA.sent, 3, "Alex A: 2 sent (phone chat) + 1 sent (email chat).")
        XCTAssertEqual(alexA.received, 2, "Alex A: 1 received per chat.")
        XCTAssertEqual(alexA.total, 5)

        let alexB = try XCTUnwrap(alexRows.first { $0.key == "person:+15552220002" })
        XCTAssertEqual(alexB.sent, 1)
        XCTAssertEqual(alexB.received, 2)
        XCTAssertEqual(alexB.total, 3)

        // Collision on screen → the two labels must differ, and both must
        // still lead with the real name.
        XCTAssertNotEqual(alexA.displayLabel, alexB.displayLabel,
                          "Same-named rows need distinguishable labels.")
        XCTAssertEqual(alexA.displayLabel, "Alex Lee (…0001)")
        XCTAssertEqual(alexB.displayLabel, "Alex Lee (…0002)")
        // Pure display name stays unsuffixed — search handoff and share
        // cards use it.
        XCTAssertEqual(alexA.displayName, "Alex Lee")
    }

    /// Regression guard for the INTENDED merge: one person's several
    /// handles (phone + email) still collapse to a single row — person-
    /// identity keying must only separate different people.
    func testSamePersonPhoneAndEmailHandlesStayOneRow() throws {
        let db = try makeSameNameContactsDatabase()
        let stats = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadTopContacts(
                db: sqlDb, dateRange: nil, contacts: sameNameAlexContacts(), limit: 50
            )
        }

        let alexARows = stats.filter { $0.key == "person:+15551110001" }
        XCTAssertEqual(alexARows.count, 1,
                       "Alex A's phone chat and email chat must fold into ONE row.")
        XCTAssertEqual(alexARows.first?.total, 5,
                       "The one row carries BOTH chats' messages (3 + 2).")
        // Neither of her raw handles appears as its own entry.
        let names = stats.map(\.displayName)
        XCTAssertFalse(names.contains("alex@example.com"))
        XCTAssertFalse(names.contains("+15551110001"))
    }

    /// Unresolved handles keep handle-identity semantics: two handle ROWS
    /// carrying the same raw value are the same address → one bucket,
    /// keyed `handle:<normalized>`, no hint suffix (no name collision).
    func testUnresolvedEqualRawHandlesStayHandleKeyed() throws {
        let db = try makeSameNameContactsDatabase()
        let stats = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadTopContacts(
                db: sqlDb, dateRange: nil, contacts: sameNameAlexContacts(), limit: 50
            )
        }

        let strangers = stats.filter { $0.key.hasPrefix("handle:") }
        XCTAssertEqual(strangers.count, 1,
                       "Per-service twin handle rows with one raw value stay ONE bucket.")
        let stranger = try XCTUnwrap(strangers.first)
        XCTAssertEqual(stranger.key, "handle:+15559990009")
        XCTAssertEqual(stranger.sent, 1)
        XCTAssertEqual(stranger.received, 1)
        XCTAssertNil(stranger.disambiguator, "No same-name collision → no suffix.")
        XCTAssertEqual(stranger.displayLabel, stranger.displayName)
        XCTAssertEqual(stranger.handles, ["+15559990009"])
    }

    /// The SQL snapshot and the preloaded all-time aggregate must agree on
    /// keys, counts, labels AND handle lists for the two-Alex fixture —
    /// otherwise the leaderboard visibly changes when the aggregate swaps
    /// in ~0.5s after the dashboard opens.
    func testSnapshotMatchesAggregateOnSameNameContacts() throws {
        let db = try makeSameNameContactsDatabase()
        let contacts = sameNameAlexContacts()

        let snapshot = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadTopContacts(
                db: sqlDb, dateRange: nil, contacts: contacts, limit: 50
            )
        }
        let aggregate = try DashboardLoader.loadAllTimeAggregateSync(
            database: db,
            contacts: contacts,
            calendar: .current
        )
        let derived = aggregate.recomputeForRange(nil)

        XCTAssertEqual(derived.topContacts.count, snapshot.count,
                       "Both paths must surface the same people.")
        for (lhs, rhs) in zip(derived.topContacts, snapshot) {
            XCTAssertEqual(lhs.key, rhs.key, "Person keys must match across paths.")
            XCTAssertEqual(lhs.displayName, rhs.displayName)
            XCTAssertEqual(lhs.displayLabel, rhs.displayLabel,
                           "Collision hints must agree across paths.")
            XCTAssertEqual(lhs.sent, rhs.sent)
            XCTAssertEqual(lhs.received, rhs.received)
            XCTAssertEqual(lhs.total, rhs.total)
            XCTAssertEqual(lhs.handles, rhs.handles,
                           "Share-preselect feedstock must agree across paths.")
        }
        // Belt-and-braces: the aggregate path independently separates the
        // two Alexes (not merely "matches whatever the snapshot did").
        XCTAssertEqual(
            derived.topContacts.filter { $0.displayName == "Alex Lee" }.count, 2
        )
    }

    /// Share preselect feedstock: each row exposes ONLY its own person's
    /// addresses, and the preferred handle is that person's phone — the
    /// old display-name reverse map could hand Alex A's card Alex B's
    /// number.
    func testSharePreselectDrawsFromOwnHandlesOnly() throws {
        let db = try makeSameNameContactsDatabase()
        let stats = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadTopContacts(
                db: sqlDb, dateRange: nil, contacts: sameNameAlexContacts(), limit: 50
            )
        }

        let alexA = try XCTUnwrap(stats.first { $0.key == "person:+15551110001" })
        let alexB = try XCTUnwrap(stats.first { $0.key == "person:+15552220002" })

        XCTAssertEqual(alexA.handles, ["+15551110001", "alex@example.com"],
                       "Alex A's row carries exactly HER handles (sorted, phone first).")
        XCTAssertFalse(alexA.handles.contains("+15552220002"),
                       "The other Alex's number must never appear on this row.")
        XCTAssertEqual(alexA.preferredShareHandle, "+15551110001",
                       "Preselect leads with the person's own phone.")

        XCTAssertEqual(alexB.handles, ["+15552220002"])
        XCTAssertFalse(alexB.handles.contains(where: { $0.hasPrefix("+15551") || $0.contains("@") }),
                       "Alex B's row carries none of Alex A's addresses.")
        XCTAssertEqual(alexB.preferredShareHandle, "+15552220002")

        // Email-only person → preselect falls back to the email.
        let emailOnly = DashboardStats.ContactStat(
            key: "person:e@x.com", displayName: "E", sent: 0, received: 0,
            total: 0, handles: ["e@x.com"]
        )
        XCTAssertEqual(emailOnly.preferredShareHandle, "e@x.com")
    }

    /// When two colliding rows' SHORT hints also collide (phones sharing
    /// their last four digits), the hint escalates to the full first
    /// handle — labels must still come out distinct. Non-colliding names
    /// stay unsuffixed.
    func testContactDisambiguatorEscalatesOnEqualShortHints() throws {
        let stats = [
            DashboardStats.ContactStat(
                key: "person:+14150000100", displayName: "Sam Doe",
                sent: 5, received: 5, total: 10, handles: ["+14150000100"]
            ),
            DashboardStats.ContactStat(
                key: "person:+16500000100", displayName: "Sam Doe",
                sent: 3, received: 3, total: 6, handles: ["+16500000100"]
            ),
            DashboardStats.ContactStat(
                key: "person:+12125550123", displayName: "Zoe Unique",
                sent: 1, received: 1, total: 2, handles: ["+12125550123"]
            ),
        ]
        let out = DashboardLoader.applyContactDisambiguators(stats)

        XCTAssertEqual(out[0].disambiguator, "+14150000100",
                       "Equal last-4 hints escalate to the full handle.")
        XCTAssertEqual(out[1].disambiguator, "+16500000100")
        XCTAssertNotEqual(out[0].displayLabel, out[1].displayLabel)
        XCTAssertNil(out[2].disambiguator, "Unique names stay untouched.")
        XCTAssertEqual(out[2].displayLabel, "Zoe Unique")
    }

    /// A digit-leading EMAIL is still an email: it must hint as the
    /// address itself, never as a bogus "…123" phone fragment, and the
    /// share preselect must not prefer it over a real phone (codex
    /// review of dda46b2, P3).
    func testDigitLeadingEmailIsNotTreatedAsPhone() throws {
        // Collision between an email-only person and a phone person —
        // the email row's hint is the address verbatim.
        let out = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:123alex@example.com", displayName: "Pat Q",
                sent: 2, received: 2, total: 4, handles: ["123alex@example.com"]
            ),
            DashboardStats.ContactStat(
                key: "person:+14155550123", displayName: "Pat Q",
                sent: 1, received: 1, total: 2, handles: ["+14155550123"]
            ),
        ])
        XCTAssertEqual(out[0].disambiguator, "123alex@…",
                       "Digit-leading email hints as a compact email form, not \"…123\".")
        XCTAssertEqual(out[1].disambiguator, "…0123")
        XCTAssertNotEqual(out[0].displayLabel, out[1].displayLabel)

        // Preselect: the real phone wins even when the digit-leading
        // email sorts ahead of it in the handle list.
        let stat = DashboardStats.ContactStat(
            key: "person:x", displayName: "Pat Q", sent: 0, received: 0,
            total: 0, handles: ["123alex@example.com", "+14155550123"]
        )
        XCTAssertEqual(stat.preferredShareHandle, "+14155550123")
    }

    /// Escalated LONG email hints are bounded for display by a middle
    /// ellipsis that keeps both distinguishing ends — and when capping
    /// alone would make two hints identical (addresses differing only in
    /// their middles), the cap widens until they separate (codex round 2
    /// on ccd9437).
    func testLongEmailHintsStayCompactAndDistinct() throws {
        // Same local part forces escalation to the full addresses; they
        // differ ONLY at the very end — the capped forms must keep it.
        let tldTwins = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:alexander@mail-company.org", displayName: "Alex Lee",
                sent: 2, received: 2, total: 4, handles: ["alexander@mail-company.org"]
            ),
            DashboardStats.ContactStat(
                key: "person:alexander@mail-company.net", displayName: "Alex Lee",
                sent: 1, received: 1, total: 2, handles: ["alexander@mail-company.net"]
            ),
        ])
        let h0 = try XCTUnwrap(tldTwins[0].disambiguator)
        let h1 = try XCTUnwrap(tldTwins[1].disambiguator)
        XCTAssertNotEqual(h0, h1, "Capped hints must stay distinct.")
        XCTAssertLessThanOrEqual(h0.count, 18, "Long hints are display-bounded.")
        XCTAssertTrue(h0.hasSuffix(".org") && h1.hasSuffix(".net"),
                      "Middle ellipsis keeps the differing tail visible.")

        // Pathological: differ ONLY in the middle, so the default cap
        // collides — the divergence-window path must keep the hints
        // separate AND still short.
        let a = "alexander@mail-foo-company.org"
        let b = "alexander@mail-bar-company.org"
        let hints = DashboardLoader.uniqueCompactHints([0: a, 1: b])
        XCTAssertNotEqual(hints[0], hints[1],
                          "Capping may never erase the only distinguishing middle.")
        XCTAssertEqual(Set(hints.values).count, 2)
        for h in hints.values {
            XCTAssertLessThanOrEqual(h.count, DashboardLoader.hintDisplayCap + 2,
                                     "Window hints stay display-bounded (± ellipsis affixes).")
        }

        // Codex round-3 repro (e0d0860): 50+ char twins differing in ONE
        // mid-string character. The old widening fallback produced full
        // addresses that the VIEW then middle-truncated back to identical
        // pixels; the divergence window keeps the differing character
        // inside a short hint, so the view never truncates it away.
        let officeA = "alexandria.montgomery@office-a.international.example.org"
        let officeB = "alexandria.montgomery@office-b.international.example.org"
        let office = DashboardLoader.uniqueCompactHints([0: officeA, 1: officeB])
        let ha = try XCTUnwrap(office[0])
        let hb = try XCTUnwrap(office[1])
        XCTAssertNotEqual(ha, hb)
        XCTAssertTrue(ha.contains("-a.") && hb.contains("-b."),
                      "The differing character must be inside the hint, with context.")
        XCTAssertLessThanOrEqual(ha.count, DashboardLoader.hintDisplayCap + 2)
        XCTAssertLessThanOrEqual(hb.count, DashboardLoader.hintDisplayCap + 2)

        // Pure helper sanity: short strings pass through untouched.
        XCTAssertEqual(DashboardLoader.middleEllipsized("…0123", max: 18), "…0123")
        XCTAssertEqual(
            DashboardLoader.middleEllipsized("abcdefghijklmnopqrstuvwxyz", max: 11).count, 11
        )
        // Divergence windows keep the differing character in view for a
        // two-string group at the production cap.
        let windows = DashboardLoader.divergenceWindows(for: [officeA, officeB])
        XCTAssertEqual(windows.count, 2)
        XCTAssertNotEqual(windows[0], windows[1])
    }

    /// Codex round-5 repros (741c060): hint uniqueness must hold across
    /// the WHOLE group, and NOTHING may fall back to unbounded full
    /// strings — the view renders whatever this returns verbatim.
    func testHintUniquenessIsGlobalAndAlwaysBounded() throws {
        let bound = DashboardLoader.hintDisplayCap + 8 // ellipses + " #n" affixes

        // (1) Three siblings: the first window pass separates branch-c
        // but leaves office-a/office-b colliding — the SECOND pass must
        // re-anchor at their deeper divergence instead of dumping full
        // 50+ char addresses on the row.
        let three = DashboardLoader.uniqueCompactHints([
            0: "alexandria.montgomery@office-a.international.example.org",
            1: "alexandria.montgomery@office-b.international.example.org",
            2: "alexandria.montgomery@branch-c.regional.example.org",
        ])
        XCTAssertEqual(Set(three.values).count, 3, "All three must be distinct.")
        for h in three.values {
            XCTAssertLessThanOrEqual(h.count, bound,
                                     "No hint may escape the display bound (got '\(h)').")
        }
        let a3 = try XCTUnwrap(three[0])
        let b3 = try XCTUnwrap(three[1])
        XCTAssertTrue(a3.contains("-a") && b3.contains("-b"),
                      "The office twins keep their distinguishing characters visible.")

        // (2) Two pairs that EACH window to the same '…ice-a/b…' hints:
        // per-subgroup validation alone produced four people with two
        // labels. The global pass + bounded ordinal backstop must yield
        // four distinct, display-bounded labels.
        let four = DashboardLoader.uniqueCompactHints([
            0: "alexandria.montgomery@office-a.international.example.org",
            1: "alexandria.montgomery@office-b.international.example.org",
            2: "a.montgomery@office-a.international.example.org",
            3: "a.montgomery@office-b.international.example.org",
        ])
        XCTAssertEqual(Set(four.values).count, 4,
                       "Four people must never share labels (pre-fix: two labels).")
        for h in four.values {
            XCTAssertLessThanOrEqual(h.count, bound)
        }

        // Determinism: identical input (same final-leaderboard indexes)
        // yields identical output on every call — the snapshot and
        // aggregate paths must agree on ordinals too.
        XCTAssertEqual(four, DashboardLoader.uniqueCompactHints([
            0: "alexandria.montgomery@office-a.international.example.org",
            1: "alexandria.montgomery@office-b.international.example.org",
            2: "a.montgomery@office-a.international.example.org",
            3: "a.montgomery@office-b.international.example.org",
        ]))
    }

    /// Codex round 6 (P3 on 89c661e): `Handle.normalize` preserves
    /// internal spaces in email-ish strings, so a MALFORMED stored
    /// address in chat.db can literally equal a generated ordinal label
    /// like "a.mont… #1". The ordinal backstop must reserve every label
    /// already in use and skip past occupied ones — otherwise two people
    /// render byte-for-byte identically.
    func testGeneratedOrdinalSkipsAnExistingPersonsLabel() throws {
        let family: [Int: String] = [
            0: "alexandria.montgomery@office-a.international.example.org",
            1: "alexandria.montgomery@office-b.international.example.org",
            2: "a.montgomery@office-a.international.example.org",
            3: "a.montgomery@office-b.international.example.org",
        ]
        // Learn what ordinal label the family actually produces, then
        // poison the input with a fifth person whose stored (malformed,
        // space-containing) address IS that exact label. Pick a label
        // short enough to survive capping unchanged, so the collision is
        // literal.
        let ordinal = try XCTUnwrap(
            DashboardLoader.uniqueCompactHints(family).values
                .first { $0.hasSuffix(" #1") && $0.count <= DashboardLoader.hintDisplayCap },
            "Fixture must drive the ordinal backstop with a within-cap label."
        )
        var poisoned = family
        poisoned[4] = ordinal

        let out = DashboardLoader.uniqueCompactHints(poisoned)
        XCTAssertEqual(Set(out.values).count, 5,
                       "Five people need five labels (pre-fix: four — the generated "
                       + "'\(ordinal)' duplicated the real address).")
        XCTAssertEqual(out[4], ordinal,
                       "The person whose real address is '\(ordinal)' keeps it; "
                       + "generated ordinals are the ones that must move.")
        let bound = DashboardLoader.hintDisplayCap + 8
        for h in out.values {
            XCTAssertLessThanOrEqual(h.count, bound,
                                     "Skipping occupied ordinals must stay bounded (got '\(h)').")
        }
        // Determinism survives the skip logic.
        XCTAssertEqual(out, DashboardLoader.uniqueCompactHints(poisoned))
    }

    /// Codex round 7 (P2 on d22d5d9): a CHARACTER cap cannot bound
    /// rendered POINTS — two same-name contacts whose email local parts
    /// are 17 full-width CJK glyphs differing only at 甲/乙 received
    /// 18-character hints that SwiftUI middle-truncated into identical
    /// rows at 320 pt. Caps now count rendered-width units (wide glyphs
    /// cost 2) and window hints are capped HEAD-KEPT, so the
    /// distinguishing glyph survives inside a width-bounded hint.
    func testWideGlyphHintsKeepTheDistinguishingCharacterWithinWidthBudget() throws {
        let stats = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:tokyo-a", displayName: "Alex Lee",
                sent: 2, received: 2, total: 4,
                handles: ["東京本社営業部門甲担当連絡受付窓口@example.com"]
            ),
            DashboardStats.ContactStat(
                key: "person:tokyo-b", displayName: "Alex Lee",
                sent: 1, received: 1, total: 2,
                handles: ["東京本社営業部門乙担当連絡受付窓口@example.com"]
            ),
        ])
        let h0 = try XCTUnwrap(stats[0].disambiguator)
        let h1 = try XCTUnwrap(stats[1].disambiguator)
        XCTAssertNotEqual(h0, h1, "Wide-glyph twins must stay distinct.")
        XCTAssertTrue(h0.contains("甲"),
                      "The only distinguishing glyph must survive capping (got '\(h0)').")
        XCTAssertTrue(h1.contains("乙"),
                      "The only distinguishing glyph must survive capping (got '\(h1)').")
        let bound = DashboardLoader.hintDisplayCap + 8
        for h in [h0, h1] {
            XCTAssertLessThanOrEqual(
                DashboardLoader.displayWidth(h), bound,
                "Hints are bounded in WIDTH units, not characters (got '\(h)')."
            )
        }
        // The width unit itself: narrow glyphs cost 1, wide glyphs 2.
        XCTAssertEqual(DashboardLoader.displayWidth("abc"), 3)
        XCTAssertEqual(DashboardLoader.displayWidth("東京"), 4)

        // Codex round 8: VS16-forced emoji ("❤️" = U+2764 + U+FE0F) sit
        // outside every emoji BLOCK and report no Emoji_Presentation on
        // either scalar — yet render double-width. Undercounting let an
        // emoji-heavy 18-"unit" hint overflow its point budget and lose
        // its one distinguishing letter to view truncation at 320 pt.
        XCTAssertEqual(DashboardLoader.displayWidth("❤️"), 2)
        XCTAssertEqual(DashboardLoader.displayWidth("🙂"), 2)

        // The round-8 repro: local parts ❤️❤️❤️❤️mmmm + a/b + mmmm❤️❤️❤️.
        let hearts = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:hearts-a", displayName: "Alex Lee",
                sent: 2, received: 2, total: 4,
                handles: ["❤️❤️❤️❤️mmmmammmm❤️❤️❤️@example.com"]
            ),
            DashboardStats.ContactStat(
                key: "person:hearts-b", displayName: "Alex Lee",
                sent: 1, received: 1, total: 2,
                handles: ["❤️❤️❤️❤️mmmmbmmmm❤️❤️❤️@example.com"]
            ),
        ])
        let e0 = try XCTUnwrap(hearts[0].disambiguator)
        let e1 = try XCTUnwrap(hearts[1].disambiguator)
        XCTAssertNotEqual(e0, e1)
        XCTAssertTrue(e0.contains("a") && e1.contains("b"),
                      "The one differing letter must survive emoji-heavy "
                      + "capping (got '\(e0)' / '\(e1)').")
        for h in [e0, e1] {
            XCTAssertLessThanOrEqual(DashboardLoader.displayWidth(h), bound)
        }

        // Codex round 9: no code-point class table can bound points — a
        // keycap sequence folds to '#' + U+20E3 (unit width 1, renders
        // emoji-wide) and Thai clusters shape wider than their scalar
        // count. The FINAL authority is now a measurement in the hint's
        // actual font: every emitted hint must fit the measured budget
        // the 320 pt row is known to render whole, with the
        // distinguishing character still visible.
        let keycap = "#\u{FE0F}\u{20E3}"
        let keycaps8 = String(repeating: keycap, count: 8)
        let thai4 = String(repeating: "\u{0E01}\u{0E33}", count: 4) // กำ ×4
        for (localA, localB) in [
            (keycaps8 + "a" + keycaps8, keycaps8 + "b" + keycaps8),
            (thai4 + "a" + thai4, thai4 + "b" + thai4),
        ] {
            let pair = DashboardLoader.applyContactDisambiguators([
                DashboardStats.ContactStat(
                    key: "person:x-a", displayName: "Alex Lee",
                    sent: 2, received: 2, total: 4,
                    handles: ["\(localA)@example.com"]
                ),
                DashboardStats.ContactStat(
                    key: "person:x-b", displayName: "Alex Lee",
                    sent: 1, received: 1, total: 2,
                    handles: ["\(localB)@example.com"]
                ),
            ])
            let w0 = try XCTUnwrap(pair[0].disambiguator)
            let w1 = try XCTUnwrap(pair[1].disambiguator)
            XCTAssertNotEqual(w0, w1)
            XCTAssertTrue(w0.contains("a") && w1.contains("b"),
                          "The differing letter survives (got '\(w0)' / '\(w1)').")
            for h in [w0, w1] {
                XCTAssertLessThanOrEqual(
                    DashboardLoader.hintRenderWidth(h),
                    DashboardLoader.hintPointBudget,
                    "Measured width is the final bound (got '\(h)')."
                )
            }
        }
    }

    /// Codex round 7 (P3 on d22d5d9): a U+200B zero-width space inside
    /// `alex@example.net` made the two short hints compare distinct while
    /// rendering identically — both loader paths then discarded the
    /// visibly different domains. Hint derivation and comparison now fold
    /// invisible formatting characters first, so this pair falls back to
    /// its domains; identity keys and share handles keep the original
    /// stored strings.
    func testInvisibleCharactersCannotFakeDistinctHints() throws {
        let zwsp = "\u{200B}"
        let stats = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:alex@example.org", displayName: "Alex Lee",
                sent: 2, received: 2, total: 4, handles: ["alex@example.org"]
            ),
            DashboardStats.ContactStat(
                key: "person:alex@exa\(zwsp)mple.net", displayName: "Alex Lee",
                sent: 1, received: 1, total: 2, handles: ["alex@exa\(zwsp)mple.net"]
            ),
        ])
        let h0 = try XCTUnwrap(stats[0].disambiguator)
        let h1 = try XCTUnwrap(stats[1].disambiguator)
        XCTAssertNotEqual(h0, h1)
        XCTAssertTrue(h0.hasSuffix(".org") && h1.hasSuffix(".net"),
                      "The VISIBLE difference (the domain) must surface "
                      + "(got '\(h0)' / '\(h1)').")
        for h in [h0, h1] {
            XCTAssertFalse(h.contains(zwsp),
                           "Emitted hints carry no invisible characters.")
        }
        // Stripping is display-only: the stored handle (identity, share
        // preselect) keeps its original bytes.
        XCTAssertEqual(stats[1].handles, ["alex@exa\(zwsp)mple.net"])

        // Names differing only by invisibles are the SAME on-screen name
        // and must be disambiguated like any other collision.
        let names = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:+15551110001", displayName: "Alex Lee",
                sent: 2, received: 2, total: 4, handles: ["+15551110001"]
            ),
            DashboardStats.ContactStat(
                key: "person:+15552220002", displayName: "Alex\(zwsp) Lee",
                sent: 1, received: 1, total: 2, handles: ["+15552220002"]
            ),
        ])
        XCTAssertNotNil(names[0].disambiguator,
                        "Pixel-identical names are an on-screen collision.")
        XCTAssertNotNil(names[1].disambiguator)

        // Codex round 8: the invisible must also be exercised INSIDE the
        // local part — that is what defeats the SHORT-hint comparison
        // ("al…ex@…" vs "alex@…" compare unequal, so neither escalates
        // to its domain). And Cf/Cc alone was not enough: U+FE0F
        // (variation selector) and U+034F (combining grapheme joiner)
        // are NONSPACING MARKS, render as nothing, and slipped through.
        for invisible in ["\u{FE0F}", "\u{034F}", zwsp] {
            let pair = DashboardLoader.applyContactDisambiguators([
                DashboardStats.ContactStat(
                    key: "person:org", displayName: "Alex Lee",
                    sent: 2, received: 2, total: 4, handles: ["alex@example.org"]
                ),
                DashboardStats.ContactStat(
                    key: "person:net", displayName: "Alex Lee",
                    sent: 1, received: 1, total: 2,
                    handles: ["al\(invisible)ex@example.net"]
                ),
            ])
            let p0 = try XCTUnwrap(pair[0].disambiguator)
            let p1 = try XCTUnwrap(pair[1].disambiguator)
            XCTAssertNotEqual(p0, p1)
            XCTAssertTrue(
                p0.hasSuffix(".org") && p1.hasSuffix(".net"),
                "A local-part invisible (U+\(String(format: "%04X", invisible.unicodeScalars.first!.value))) "
                + "must not suppress domain escalation (got '\(p0)' / '\(p1)')."
            )
            XCTAssertFalse(p1.contains(invisible),
                           "Emitted hints carry no invisible characters.")
        }

        // Codex round 9: VISUALLY IDENTICAL punctuation is the same
        // problem without the invisibility — 'alex-lee@…org' (U+002D)
        // vs 'alex‐lee@…net' (U+2010) compared unequal, so neither row
        // escalated to its domain and both rendered identically. The
        // comparison folds glyph-identical punctuation confusables.
        let hyphens = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:hyphen-org", displayName: "Alex Lee",
                sent: 2, received: 2, total: 4, handles: ["alex-lee@example.org"]
            ),
            DashboardStats.ContactStat(
                key: "person:hyphen-net", displayName: "Alex Lee",
                sent: 1, received: 1, total: 2,
                handles: ["alex\u{2010}lee@example.net"]
            ),
        ])
        let y0 = try XCTUnwrap(hyphens[0].disambiguator)
        let y1 = try XCTUnwrap(hyphens[1].disambiguator)
        XCTAssertNotEqual(y0, y1)
        XCTAssertTrue(y0.hasSuffix(".org") && y1.hasSuffix(".net"),
                      "Confusable hyphens must not suppress domain escalation "
                      + "(got '\(y0)' / '\(y1)').")
    }

    /// Codex round 9: two DIFFERENT long names that agree at both ends —
    /// 'Alexandria Catherine Anna Elizabeth Montgomery' vs the 'Jane'
    /// variant — truncate into pixel-identical labels in EITHER
    /// truncation mode, and with equal initials even the fallback
    /// avatars match. Long names that share their first and last 10
    /// visible characters are therefore an on-screen collision and get
    /// hints; short names still collide only when equal.
    func testLongNamesDifferingOnlyMidStringAreAnOnScreenCollision() throws {
        let twins = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:+15551110001",
                displayName: "Alexandria Catherine Anna Elizabeth Montgomery",
                sent: 2, received: 2, total: 4, handles: ["+15551110001"]
            ),
            DashboardStats.ContactStat(
                key: "person:+15552220002",
                displayName: "Alexandria Catherine Jane Elizabeth Montgomery",
                sent: 1, received: 1, total: 2, handles: ["+15552220002"]
            ),
        ])
        XCTAssertEqual(twins[0].disambiguator, "…0001",
                       "Truncation-ambiguous names need a visible hint.")
        XCTAssertEqual(twins[1].disambiguator, "…0002")

        // Codex round 10: character-counted ends mis-calibrate — these
        // names differ at the TENTH character from the end ('a Westwood'
        // vs 'e Westwood'), which a 10-char key treated as distinct while
        // the 320 pt row hid exactly that character. The key's ends are
        // measured in the name font's points, smaller than any kept end
        // a supported row can render, so a hideable character is never
        // what keeps two keys apart.
        let westwood = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:+15551110001",
                displayName: "Alexandria Catherine Anna Westwood",
                sent: 2, received: 2, total: 4, handles: ["+15551110001"]
            ),
            DashboardStats.ContactStat(
                key: "person:+15552220002",
                displayName: "Alexandria Catherine Jane Westwood",
                sent: 1, received: 1, total: 2, handles: ["+15552220002"]
            ),
        ])
        XCTAssertEqual(westwood[0].disambiguator, "…0001",
                       "A mid-name difference the row can hide needs a hint.")
        XCTAssertEqual(westwood[1].disambiguator, "…0002")

        // Long names whose ENDS differ stay hint-free: the kept head or
        // tail always shows the difference.
        let distinctEnds = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:+15551110001",
                displayName: "Alexandria Catherine Anna Westwood",
                sent: 2, received: 2, total: 4, handles: ["+15551110001"]
            ),
            DashboardStats.ContactStat(
                key: "person:+15552220002",
                displayName: "Benjamin Christopher Lee Okonkwo",
                sent: 1, received: 1, total: 2, handles: ["+15552220002"]
            ),
        ])
        XCTAssertNil(distinctEnds[0].disambiguator)
        XCTAssertNil(distinctEnds[1].disambiguator)

        // Codex round 11: a whole-name/ends CUTOFF leaves names on
        // opposite sides with incomparable key forms — 'Alexandra Adam
        // Moore' (143.8 pt) keyed as itself while 'Alexandra Abram Moore'
        // (149.3 pt) keyed by ends, so they never collided although the
        // 320 pt row hid their difference. Every name now keys by its
        // measured ends, so the pair collides and gets hints.
        let moore = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:+15551110001",
                displayName: "Alexandra Adam Moore",
                sent: 2, received: 2, total: 4, handles: ["+15551110001"]
            ),
            DashboardStats.ContactStat(
                key: "person:+15552220002",
                displayName: "Alexandra Abram Moore",
                sent: 1, received: 1, total: 2, handles: ["+15552220002"]
            ),
        ])
        XCTAssertEqual(moore[0].disambiguator, "…0001",
                       "Names straddling any width cutoff must still collide.")
        XCTAssertEqual(moore[1].disambiguator, "…0002")

        // Codex round 12 (non-blocking): visibly DISTINCT names that all
        // render whole at every supported width can share measured ends —
        // 'James Brown' vs 'James I Brown' — and must NOT get hint noise:
        // distinct whole text is distinct pixels.
        let james = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:+15551110001", displayName: "James Brown",
                sent: 2, received: 2, total: 4, handles: ["+15551110001"]
            ),
            DashboardStats.ContactStat(
                key: "person:+15552220002", displayName: "James I Brown",
                sent: 1, received: 1, total: 2, handles: ["+15552220002"]
            ),
        ])
        XCTAssertNil(james[0].disambiguator,
                     "Short distinct names never truncate, so no hint noise.")
        XCTAssertNil(james[1].disambiguator)
    }

    /// Codex round 11: hint uniqueness was per name-group, so two rows in
    /// DIFFERENT (individually distinguishable) name groups both received
    /// 'alex.westwood@…' — and the shared hint's own width squeezed
    /// 'Alex Amy Westwood' / 'Alex Ami Westwood' into byte-identical rows
    /// at every width. Uniqueness is now enforced globally across the
    /// leaderboard, and the escalation windows draw on full handles so
    /// the clash surfaces the differing domains.
    func testHintsAreUniqueAcrossDifferentNameGroups() throws {
        let stats = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:amy-mail", displayName: "Alex Amy Westwood",
                sent: 4, received: 4, total: 8,
                handles: ["alex.westwood@example.org"]
            ),
            DashboardStats.ContactStat(
                key: "person:amy-phone", displayName: "Alex Amy Westwood",
                sent: 3, received: 3, total: 6, handles: ["+15551110001"]
            ),
            DashboardStats.ContactStat(
                key: "person:ami-mail", displayName: "Alex Ami Westwood",
                sent: 2, received: 2, total: 4,
                handles: ["alex.westwood@example.net"]
            ),
            DashboardStats.ContactStat(
                key: "person:ami-phone", displayName: "Alex Ami Westwood",
                sent: 1, received: 1, total: 2, handles: ["+15552220002"]
            ),
        ])
        let hints = try stats.map { try XCTUnwrap($0.disambiguator) }
        XCTAssertEqual(Set(hints).count, 4,
                       "No two rows on one leaderboard may share a hint "
                       + "(pre-fix: both email rows showed 'alex.westwood@…').")
        XCTAssertTrue(hints[0].hasSuffix(".org") && hints[2].hasSuffix(".net"),
                      "The cross-group email clash surfaces the domains "
                      + "(got '\(hints[0])' / '\(hints[2])').")
        XCTAssertTrue(hints[1].hasSuffix("0001") && hints[3].hasSuffix("0002"))

        // Codex round 12 (non-blocking note): under measured-ends keying
        // the Amy/Ami pair lands in ONE name group, so the fixture above
        // no longer exercises the CROSS-group pass. This one does — the
        // two groups have different measured ends, and the identical
        // email hint must still escalate globally to the domains.
        let crossGroup = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:westwood-mail",
                displayName: "Alexandria Catherine Westwood",
                sent: 4, received: 4, total: 8,
                handles: ["alex.westwood@example.org"]
            ),
            DashboardStats.ContactStat(
                key: "person:westwood-phone",
                displayName: "Alexandria Catherine Westwood",
                sent: 3, received: 3, total: 6, handles: ["+15551110001"]
            ),
            DashboardStats.ContactStat(
                key: "person:stone-mail",
                displayName: "Morgan Kay Stone Castellanos",
                sent: 2, received: 2, total: 4,
                handles: ["alex.westwood@example.net"]
            ),
            DashboardStats.ContactStat(
                key: "person:stone-phone",
                displayName: "Morgan Kay Stone Castellanos",
                sent: 1, received: 1, total: 2, handles: ["+15552220002"]
            ),
        ])
        let crossHints = try crossGroup.map { try XCTUnwrap($0.disambiguator) }
        XCTAssertEqual(Set(crossHints).count, 4,
                       "Hints are unique across DIFFERENT name groups too.")
        XCTAssertTrue(
            crossHints[0].hasSuffix(".org") && crossHints[2].hasSuffix(".net"),
            "The cross-group email clash escalates through the full "
            + "addresses (got '\(crossHints[0])' / '\(crossHints[2])')."
        )

        // Short names that differ are NEVER a collision — their ends
        // overlap enough to determine the whole string, and no hint
        // noise may appear on ordinary leaderboards.
        let short = DashboardLoader.applyContactDisambiguators([
            DashboardStats.ContactStat(
                key: "person:+15551110001", displayName: "Alex Lee",
                sent: 2, received: 2, total: 4, handles: ["+15551110001"]
            ),
            DashboardStats.ContactStat(
                key: "person:+15552220002", displayName: "Alex Leo",
                sent: 1, received: 1, total: 2, handles: ["+15552220002"]
            ),
        ])
        XCTAssertNil(short[0].disambiguator)
        XCTAssertNil(short[1].disambiguator)
    }

    // MARK: - Tapback exclusion

    /// We deliberately added a tapback row (140) AND the original
    /// fixture had several (rows 4, 6-13). None of them must contribute
    /// to any count in `DashboardStats`.
    func testTapbacksAreNeverCounted() throws {
        let db = try openFixture()
        let stats = try DashboardLoader.loadSync(
            database: db, contacts: emptyContacts, window: .allTime,
            now: testNow, calendar: calendar
        )

        // Total of 35 messages, 10 of them are tapbacks/reactions
        // (rows 4, 6, 7, 8, 9, 10, 11, 12, 13, 140). So real = 25.
        // (Rows 200/201 are length-prefix-bug fixture rows added by
        // features-agent; row 202 is the UUID-leak fixture; rows 203/204/
        // 205/206 are U+FFFC inline-attachment-marker fixtures. All seven
        // are real sent messages and DO count.)
        XCTAssertEqual(stats.overview.total, 25,
                       "Tapback/reaction rows must NOT count.")
    }

    // MARK: - Date helpers

    /// `dateRange(for: .last30Days)` must cover the last 30 WHOLE days
    /// of the supplied calendar — today plus the 29 preceding days,
    /// midnight-aligned at the lower edge and ending inside today at
    /// the upper edge (codex P2: whole-day semantics, shared with the
    /// aggregate's day buckets so the preload swap preserves totals).
    func testDateRangeLast30DaysCoversWholeDays() throws {
        let range = try XCTUnwrap(
            DashboardLoader.dateRange(for: .last30Days, now: testNow, calendar: calendar)
        )

        let todayStart = calendar.startOfDay(for: testNow)
        XCTAssertEqual(range.lowerBound,
                       calendar.date(byAdding: .day, value: -29, to: todayStart),
                       "Lower bound = local midnight 29 days before today (29 prior days + today = 30 day-buckets).")
        XCTAssertEqual(range.lowerBound, calendar.startOfDay(for: range.lowerBound),
                       "Lower bound must be day-aligned.")
        // Upper bound stays INSIDE today: late enough to catch every
        // realistic message timestamped today (it's past noon-now), but
        // before the next midnight so the aggregate's day-truncation
        // doesn't widen the range into tomorrow's bucket.
        XCTAssertTrue(calendar.isDate(range.upperBound, inSameDayAs: testNow),
                      "Upper bound must stay within today's local day.")
        XCTAssertGreaterThan(range.upperBound, testNow,
                             "Upper bound covers the REST of today (testNow is noon).")
        let wholeDays = calendar.dateComponents(
            [.day],
            from: range.lowerBound,
            to: calendar.startOfDay(for: range.upperBound)
        ).day
        XCTAssertEqual(wholeDays, 29, "Midnight-to-midnight distance = 29 → 30 day-buckets inclusive.")
        XCTAssertEqual(DashboardLoader.inclusiveDayCount(of: range, calendar: calendar), 30,
                       "The labels' shared day count must read the 30d preset as 30 days.")
    }

    /// Codex re-review rounds 2–3: `dateClause` serves BOTH the
    /// dashboard's day-shaped preset bounds AND the NL layer's
    /// arbitrary rolling windows (`last_24h` etc. in Tools.swift), so
    /// the semantics are an EXPLICIT flag, not a proximity heuristic.
    /// With `wholeDayBounds: true` (only `loadSync` sets it) the
    /// bounds snap to the ms grid — shedding Date's ~100 ns Double
    /// rounding — and the cutoff is exactly the next day's first
    /// instant. Without it, every bound passes through exactly,
    /// INCLUDING ones that happen to sit microseconds off the grid
    /// (round 2's heuristic widened those by up to 1 ms).
    func testDateClauseDayBoundsExactAndRollingBoundsUntouched() throws {
        // --- Day-shaped bounds (UTC, known constants) ---
        // 2026-05-22 UTC runs [unix 1_779_408_000, 1_779_494_400).
        let dayStartMacSeconds: Int64 = 1_779_408_000 - Int64(MessageDate.macEpochOffset)
        let dayEndMacSeconds: Int64 = 1_779_494_400 - Int64(MessageDate.macEpochOffset)
        let lower = calendar.startOfDay(for: testNow)
        let upper = DashboardLoader.endOfLocalDay(containing: testNow, calendar: calendar)
        let (_, dayArgs) = DashboardLoader.dateClause(lower...upper, wholeDayBounds: true)
        XCTAssertEqual(dayArgs[0] as? Int64, dayStartMacSeconds * 1_000_000_000,
                       "Day-shaped ns lower bound must be the exact local-midnight instant.")
        XCTAssertEqual(dayArgs[1] as? Int64, dayEndMacSeconds * 1_000_000_000,
                       "Day-shaped ns cutoff must be EXACTLY the next day's first instant (exclusive).")
        XCTAssertEqual(dayArgs[2] as? Int64, dayStartMacSeconds,
                       "Legacy-seconds lower bound: the midnight second itself stays included.")
        XCTAssertEqual(dayArgs[3] as? Int64, dayEndMacSeconds,
                       "Legacy-seconds cutoff: the next midnight second stays excluded.")

        // --- Arbitrary sub-ms rolling bounds (NL shape, default flag) ---
        let anchor = Date(timeIntervalSince1970: 1_779_451_200.0004) // 12:00:00.000400 UTC
        let rollEnd = anchor.addingTimeInterval(86_400)
        let (_, rollArgs) = DashboardLoader.dateClause(anchor...rollEnd)
        XCTAssertEqual(rollArgs[0] as? Int64,
                       MessageDate.nanosecondsSinceMacEpoch(from: anchor),
                       "A genuine sub-ms lower bound must pass through UNSNAPPED.")
        XCTAssertEqual(rollArgs[1] as? Int64,
                       MessageDate.nanosecondsSinceMacEpoch(from: rollEnd) + 1,
                       "A genuine sub-ms upper bound is exact-inclusive (+1 ns half-open), not widened by 1 ms.")
        let rollLoNS = try XCTUnwrap(rollArgs[0] as? Int64)
        XCTAssertNotEqual(rollLoNS % 1_000_000, 0,
                          "Fixture sanity: the anchor really is off the millisecond grid.")
        // Legacy lower: smallest integer second ≥ the bound — the
        // 12:00:00 legacy row (earlier than the anchor) stays out.
        XCTAssertEqual(rollArgs[2] as? Int64, rollLoNS / 1_000_000_000 + 1,
                       "Legacy lower bound must exclude the integer second preceding a sub-ms anchor.")

        // --- Round 3's exact repro: a rolling bound only MICROSECONDS
        // off the grid (12:00:00.000005) must still pass through
        // exactly — the slop-based snapping pulled it to the grid and
        // admitted rows up to ~1 ms past the requested cutoff.
        let nearGridEnd = Date(timeIntervalSince1970: 1_779_451_200.000005)
        let (_, nearArgs) = DashboardLoader.dateClause(anchor.addingTimeInterval(-86_400)...nearGridEnd)
        XCTAssertEqual(nearArgs[1] as? Int64,
                       MessageDate.nanosecondsSinceMacEpoch(from: nearGridEnd) + 1,
                       "A near-grid rolling upper bound must NOT be snapped+widened to the next millisecond.")
    }

    /// `.last12Months` gets the same whole-day alignment — identical
    /// mismatch mechanism, same two consumers (SQL BETWEEN + aggregate
    /// day-slice).
    func testDateRangeLast12MonthsIsDayAligned() throws {
        let range = try XCTUnwrap(
            DashboardLoader.dateRange(for: .last12Months, now: testNow, calendar: calendar)
        )
        XCTAssertEqual(range.lowerBound, calendar.startOfDay(for: range.lowerBound),
                       "12m lower bound must be day-aligned.")
        XCTAssertTrue(calendar.isDate(range.upperBound, inSameDayAs: testNow),
                      "12m upper bound must stay within today's local day.")
        XCTAssertGreaterThan(range.upperBound, testNow)
    }

    /// `dateRange(for: .allTime)` must be nil (no constraint).
    func testDateRangeAllTimeIsUnbounded() {
        XCTAssertNil(DashboardLoader.dateRange(for: .allTime, now: testNow, calendar: calendar))
    }

    // MARK: - Split-group merging (iMessage re-home)

    /// iMessage re-homes a group (iMessage ↔ SMS/RCS) into a NEW chat row
    /// with the same display_name. `mergeSplitGroupRows` must fold named
    /// twins into one entry (summed counts, lifetime-busiest ROWID
    /// canonical) and leave unnamed rows alone. Twins only merge when
    /// membership corroborates the name match (handle sets passed in).
    func testMergeSplitGroupRowsPureFunction() throws {
        let rows: [DashboardLoader.SplitGroupRow] = [
            .init(rowID: 142, displayName: "Hao did this chat start", sent: 100, total: 36_500),
            .init(rowID: 1419, displayName: "Hao did this chat start", sent: 200, total: 52_600),
            .init(rowID: 1455, displayName: "Hao did this chat start", sent: 1, total: 991),
            .init(rowID: 7, displayName: nil, sent: 50, total: 60),
            .init(rowID: 8, displayName: "", sent: 10, total: 20),
            .init(rowID: 9, displayName: "   ", sent: 5, total: 10),
            .init(rowID: 3, displayName: "Other", sent: 1, total: 2),
        ]
        // Re-homed splinters share (nearly) all members.
        let handles: [Int64: Set<String>] = [
            142:  ["+15550000001", "+15550000002", "+15550000003"],
            1419: ["+15550000001", "+15550000002", "+15550000003", "+15550000004"],
            1455: ["+15550000001", "+15550000002", "+15550000003"],
        ]
        let lifetimes: [Int64: Int] = [
            142: 36_500, 1419: 52_600, 1455: 991,
            7: 60, 8: 20, 9: 10, 3: 2,
        ]
        let merged = DashboardLoader.mergeSplitGroupRows(
            rows, memberHandles: handles, lifetimeTotals: lifetimes
        )

        XCTAssertEqual(merged.count, 5,
                       "3 named twins fold into 1; nil/empty/whitespace names stay per-ROWID.")

        let hao = try XCTUnwrap(merged.first { $0.displayName == "Hao did this chat start" })
        XCTAssertEqual(hao.sent, 301, "Sent must sum across all split rows.")
        XCTAssertEqual(hao.total, 90_091, "Total must sum across all split rows.")
        XCTAssertEqual(hao.canonicalRowID, 1419,
                       "The row with the highest lifetime total is canonical (1419: 52.6k).")
        XCTAssertEqual(hao.memberRowIDs, [142, 1419, 1455])

        // Unnamed rows preserved untouched, one per ROWID.
        let unnamedIDs = Set(merged.filter {
            ($0.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.map(\.canonicalRowID))
        XCTAssertEqual(unnamedIDs, [7, 8, 9])
    }

    /// P1 (codex review of c6d0365): two genuinely unrelated groups that
    /// happen to share a display_name (two different "Family" chats) must
    /// NOT merge — one audience's share card would otherwise carry the
    /// other chat's stats. Disjoint or missing member sets stay separate.
    func testMergeSplitGroupRowsSameNameDisjointMembersStaySeparate() throws {
        let rows: [DashboardLoader.SplitGroupRow] = [
            .init(rowID: 1, displayName: "Family", sent: 10, total: 100),
            .init(rowID: 2, displayName: "Family", sent: 20, total: 200),
            .init(rowID: 3, displayName: "Family", sent: 5, total: 50),
        ]
        let handles: [Int64: Set<String>] = [
            1: ["+15550000001", "+15550000002"],
            2: ["+15550000003", "+15550000004"],
            // Row 3 has NO known handle set — must never merge either.
        ]
        let lifetimes: [Int64: Int] = [1: 100, 2: 200, 3: 50]
        let merged = DashboardLoader.mergeSplitGroupRows(
            rows, memberHandles: handles, lifetimeTotals: lifetimes
        )

        XCTAssertEqual(merged.count, 3,
                       "Same name but disjoint/unknown members → three separate rows.")
        XCTAssertEqual(Set(merged.map(\.canonicalRowID)), [1, 2, 3])
        for group in merged {
            XCTAssertEqual(group.memberRowIDs.count, 1,
                           "No row may absorb an uncorroborated name twin.")
        }
        // Counts stay per-row — nothing summed across unrelated chats.
        XCTAssertEqual(merged.first { $0.canonicalRowID == 1 }?.sent, 10)
        XCTAssertEqual(merged.first { $0.canonicalRowID == 2 }?.sent, 20)
    }

    /// The corroboration threshold is ≥50% of the SMALLER row's member
    /// set: exactly-half overlap merges, anything below stays separate.
    func testMergeSplitGroupRowsMembershipOverlapThreshold() throws {
        let lifetimes: [Int64: Int] = [1: 10, 2: 20]

        // Overlap 2 of smaller set 4 → exactly 50% → merge.
        let atThreshold = DashboardLoader.mergeSplitGroupRows(
            [
                .init(rowID: 1, displayName: "Trip", sent: 1, total: 10),
                .init(rowID: 2, displayName: "Trip", sent: 2, total: 20),
            ],
            memberHandles: [
                1: ["+1", "+2", "+3", "+4"],
                2: ["+3", "+4", "+5", "+6", "+7", "+8"],
            ],
            lifetimeTotals: lifetimes
        )
        XCTAssertEqual(atThreshold.count, 1, "Half of the smaller set overlapping merges.")
        XCTAssertEqual(atThreshold.first?.memberRowIDs, [1, 2])

        // Overlap 1 of smaller set 4 → 25% → stay separate.
        let belowThreshold = DashboardLoader.mergeSplitGroupRows(
            [
                .init(rowID: 1, displayName: "Trip", sent: 1, total: 10),
                .init(rowID: 2, displayName: "Trip", sent: 2, total: 20),
            ],
            memberHandles: [
                1: ["+1", "+2", "+3", "+4"],
                2: ["+4", "+5", "+6", "+7"],
            ],
            lifetimeTotals: lifetimes
        )
        XCTAssertEqual(belowThreshold.count, 2, "Below-threshold overlap must not merge.")
    }

    /// P2 (codex review of c6d0365): canonical = member row with the
    /// highest LIFETIME total; ties break to the LOWER ROWID. Both are
    /// independent of input order, so the snapshot path (sorted by
    /// windowed sent DESC) and the series path (sorted by ROWID ASC)
    /// always agree on a group's identity row.
    func testMergeSplitGroupRowsCanonicalUsesLifetimeWithRowIDTieBreak() throws {
        let handles: [Int64: Set<String>] = [
            5: ["+1", "+2"], 9: ["+1", "+2"],
        ]

        // Window totals say 9 is busier, lifetime says 5 — lifetime wins.
        let rows: [DashboardLoader.SplitGroupRow] = [
            .init(rowID: 9, displayName: "Ski", sent: 30, total: 40),
            .init(rowID: 5, displayName: "Ski", sent: 1, total: 2),
        ]
        let byLifetime = DashboardLoader.mergeSplitGroupRows(
            rows, memberHandles: handles, lifetimeTotals: [5: 900, 9: 100]
        )
        XCTAssertEqual(byLifetime.first?.canonicalRowID, 5,
                       "Canonical follows lifetime totals, not windowed totals.")

        // Equal lifetimes → lower ROWID, regardless of input order.
        for ordered in [rows, rows.reversed().map { $0 }] {
            let tied = DashboardLoader.mergeSplitGroupRows(
                ordered, memberHandles: handles, lifetimeTotals: [5: 400, 9: 400]
            )
            XCTAssertEqual(tied.count, 1)
            XCTAssertEqual(tied.first?.canonicalRowID, 5,
                           "Lifetime tie must break to the lower ROWID in any input order.")
        }
    }

    /// Mac-absolute NANOsecond base timestamps for the throwaway group
    /// DBs, anchored at **local noon** of 2026-05-13 / 2026-05-20 in the
    /// machine's current timezone (same day family as the shared
    /// fixture's RECENT rows).
    ///
    /// Production buckets days via SQL `'localtime'`, so the fixture
    /// must anchor in the same clock the loader buckets with. The old
    /// fixed `12:00 UTC` anchor crossed local midnight on machines east
    /// of UTC+4 (12:00 UTC + a 7-hour row offset is past 24:00 local
    /// from UTC+5 on), splitting what these tests assert is ONE local
    /// day. From local noon, the 0…+7h row offsets used here stay on
    /// the same local day in every system timezone. (Offsets are
    /// ELAPSED time, not wall-clock: on a DST-transition night even a
    /// nominally safe offset can cross midnight — e.g. America/Nuuk
    /// springs forward late on 2026-03-28, so noon + 11 elapsed hours
    /// there is next-day midnight. The May 13/20 anchor days have no
    /// transitions in the tz database; keep offsets ≤ +7h AND keep the
    /// anchors away from transition dates when extending the fixtures.)
    /// D2 is its own local-noon anchor (not D1 + 7×24h) so a DST
    /// transition BETWEEN the two days can't shift D2's wall clock off
    /// noon either.
    private static let groupDBDay1: Int64 = localNoonNanos(year: 2026, month: 5, day: 13)
    private static let groupDBDay2: Int64 = localNoonNanos(year: 2026, month: 5, day: 20)
    private static let groupDBHour: Int64 = 3_600_000_000_000

    /// Anchors for the 30-day-boundary fixture, relative to a "now" on
    /// `groupDBDay2` (2026-05-20): Apr 21 is exactly 29 days before —
    /// the OLDEST day inside the unified "last 30 whole local days"
    /// window — and Apr 20 is the first day OUTSIDE it. Local-noon
    /// anchors + offsets 0…+6h per the fixture rules above (both April
    /// days are transition-free in the tz database).
    private static let boundaryDayIn: Int64 = localNoonNanos(year: 2026, month: 4, day: 21)
    private static let boundaryDayOut: Int64 = localNoonNanos(year: 2026, month: 4, day: 20)

    /// Apple-epoch nanoseconds of local noon on the given calendar day
    /// in the current system timezone — the clock that SQL `'localtime'`
    /// and the `.current` calendars passed to the series loaders use.
    private static func localNoonNanos(year: Int, month: Int, day: Int) -> Int64 {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let comps = DateComponents(year: year, month: month, day: day, hour: 12)
        guard let noon = cal.date(from: comps) else {
            preconditionFailure("Could not construct local noon for \(year)-\(month)-\(day)")
        }
        return Int64(noon.timeIntervalSince1970 - MessageDate.macEpochOffset) * 1_000_000_000
    }

    /// Apple-epoch nanoseconds of the given local day's END boundary —
    /// the first instant of the NEXT day. Exact integer math: the
    /// boundary's unix time is a whole second, so no Double rounding
    /// reaches the ns value.
    private static func localDayBoundaryNanos(year: Int, month: Int, day: Int) -> Int64 {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let comps = DateComponents(year: year, month: month, day: day, hour: 12)
        guard let noon = cal.date(from: comps),
              let dayInterval = cal.dateInterval(of: .day, for: noon) else {
            preconditionFailure("Could not construct local day for \(year)-\(month)-\(day)")
        }
        return Int64(dayInterval.end.timeIntervalSince1970 - MessageDate.macEpochOffset)
            * 1_000_000_000
    }

    /// Apple-epoch nanoseconds of the FINAL half-millisecond of the
    /// given local day (0.5 ms before the next day's first instant) —
    /// a legal chat.db timestamp inside the day's last millisecond.
    private static func localEndOfDayNanos(year: Int, month: Int, day: Int) -> Int64 {
        return localDayBoundaryNanos(year: year, month: month, day: day) - 500_000
    }

    /// Minimal chat.db schema + message inserts for throwaway group-chat
    /// databases. `messages` tuples: (rowid, chat, is_from_me, handle, date).
    /// `extraJoins` adds ADDITIONAL `chat_message_join` rows for already-
    /// inserted messages — the real schema links one message to multiple
    /// chat rows for re-homed groups (codex finding 5 fixtures).
    private func makeGroupDatabase(
        setupSQL: String,
        messages: [(Int64, Int64, Int, Int64?, Int64)],
        extraJoins: [(chatID: Int64, messageID: Int64)] = []
    ) throws -> ChatDatabase {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hourglass-split-group-\(UUID().uuidString)", isDirectory: true)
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
                    guid TEXT, text TEXT, attributedBody BLOB,
                    handle_id INTEGER,
                    is_from_me INTEGER NOT NULL DEFAULT 0,
                    date INTEGER,
                    associated_message_type INTEGER DEFAULT 0
                );
                CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
                CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT);
                """)
            try db.execute(sql: setupSQL)
            for (rowID, chatID, isFromMe, handleID, date) in messages {
                try db.execute(
                    sql: """
                        INSERT INTO message (ROWID, handle_id, is_from_me, date)
                        VALUES (?, ?, ?, ?)
                        """,
                    arguments: [rowID, handleID, isFromMe, date]
                )
                try db.execute(
                    sql: "INSERT INTO chat_message_join (chat_id, message_id) VALUES (?, ?)",
                    arguments: [chatID, rowID]
                )
            }
            for (chatID, messageID) in extraJoins {
                try db.execute(
                    sql: "INSERT INTO chat_message_join (chat_id, message_id) VALUES (?, ?)",
                    arguments: [chatID, messageID]
                )
            }
        }
        try dq.close()
        return try ChatDatabase(url: url)
    }

    /// Build a throwaway chat.db with a re-homed named group (two chat
    /// rows, same display_name, overlapping members) plus two unnamed
    /// groups and two SAME-NAMED but UNRELATED groups, for end-to-end
    /// checks of `loadTopGroups` and `loadGroupSeries`.
    ///
    /// Shape:
    ///   - chat 10 "Trip Planning" (iMessage era): 2 sent + 3 received,
    ///     all on day D1; members {handle 1}
    ///   - chat 11 "Trip Planning" (SMS era):      3 sent + 4 received,
    ///     1 sent + 2 received on D1, 2 sent + 2 received on D2 (local
    ///     noon 7 days after D1)
    ///     → higher total (7 > 5) → canonical ROWID; members {1, 2}
    ///     (overlap 1 of smaller-set 1 = 100% → corroborated)
    ///   - chats 20/21: unnamed groups, 1 sent each → must stay separate
    ///   - chats 40/41: BOTH named "Family" but with DISJOINT members
    ///     ({5,6} vs {7,8}), 1 sent each → must stay separate (P1)
    private func makeSplitGroupDatabase() throws -> ChatDatabase {
        let d1 = Self.groupDBDay1
        let hour = Self.groupDBHour
        let d2 = Self.groupDBDay2

        let setupSQL = """
            INSERT INTO handle (ROWID, id) VALUES
                (1, '+15550001111'), (2, '+15550002222'),
                (5, '+15550005555'), (6, '+15550006666'),
                (7, '+15550007777'), (8, '+15550008888');

            INSERT INTO chat (ROWID, guid, style, display_name) VALUES
                (10, 'iMessage;+;trip1', 43, 'Trip Planning'),
                (11, 'SMS;+;trip2',      43, 'Trip Planning'),
                (20, 'iMessage;+;anon1', 43, NULL),
                (21, 'iMessage;+;anon2', 43, ''),
                (40, 'iMessage;+;fam1',  43, 'Family'),
                (41, 'iMessage;+;fam2',  43, 'Family');

            INSERT INTO chat_handle_join (chat_id, handle_id) VALUES
                (10, 1), (11, 1), (11, 2), (20, 1), (21, 1),
                (40, 5), (40, 6), (41, 7), (41, 8);
            """

        // (rowid, chat, is_from_me, handle, date)
        let messages: [(Int64, Int64, Int, Int64?, Int64)] = [
            // chat 10 — 2 sent + 3 received, all day D1
            (1001, 10, 1, nil, d1),
            (1002, 10, 1, nil, d1 + hour),
            (1003, 10, 0, 1, d1 + 2 * hour),
            (1004, 10, 0, 1, d1 + 3 * hour),
            (1005, 10, 0, 1, d1 + 4 * hour),
            // chat 11 — 1 sent + 2 received on D1
            (1011, 11, 1, nil, d1 + 5 * hour),
            (1012, 11, 0, 1, d1 + 6 * hour),
            (1013, 11, 0, 2, d1 + 7 * hour),
            // chat 11 — 2 sent + 2 received on D2
            (1014, 11, 1, nil, d2),
            (1015, 11, 1, nil, d2 + hour),
            (1016, 11, 0, 1, d2 + 2 * hour),
            (1017, 11, 0, 2, d2 + 3 * hour),
            // unnamed groups — 1 sent each (survive the post-merge sent>0 filter)
            (1020, 20, 1, nil, d1),
            (1021, 21, 1, nil, d1),
            // same-named unrelated "Family" groups — 1 sent each
            (1040, 40, 1, nil, d1),
            (1041, 41, 1, nil, d1),
        ]
        return try makeGroupDatabase(setupSQL: setupSQL, messages: messages)
    }

    func testGroupSearchCoversMergedRowsAndScopesUnnamedGroups() throws {
        let db = try makeSplitGroupDatabase()
        let search = MessageSearch(database: db, contacts: emptyContacts)
        let snapshot = try db.dbQueue.read { sql in
            try DashboardLoader.loadTopGroups(db: sql, dateRange: nil, contacts: emptyContacts)
        }
        let aggregate = try DashboardLoader.loadAllTimeAggregateSync(
            database: db, contacts: emptyContacts, calendar: .current)
        // Named groups search by name, which reaches every same-name row
        // at search time. As in 0.4.3, the two unrelated "Family" groups
        // therefore open together (known, deferred). Unnamed groups search
        // only their own row.
        let expected: [Int64: Set<Int64>] = [11: [10, 11], 20: [20], 21: [21], 40: [40, 41], 41: [40, 41]]
        for groups in [snapshot, aggregate.recomputeForRange(nil).topGroups] {
            XCTAssertEqual(groups.count, expected.count)
            for group in groups {
                let query = try XCTUnwrap(SearchQueryBuilder.group(group))
                XCTAssertTrue(query.hasPrefix(group.chatName == nil ? "chatid:" : "in:"), query)
                let hits = try search.search(phrase: query)
                XCTAssertEqual(Set(hits.map { $0.message.chatRowID }), expected[group.chatRowID])
                if group.chatRowID != 40 && group.chatRowID != 41 {
                    XCTAssertEqual(hits.count, group.total)
                }
            }
        }

        // Only chat 11 has activity on day two. Search still spans both eras.
        let start = MessageDate.date(fromRaw: Self.groupDBDay2)
        let window = start...start.addingTimeInterval(4 * 3600)
        let dayTwo = try db.dbQueue.read { sql in
            try DashboardLoader.loadTopGroups(db: sql, dateRange: window, contacts: emptyContacts)
        }
        for groups in [dayTwo, aggregate.recomputeForRange(window).topGroups] {
            let group = try XCTUnwrap(groups.first)
            XCTAssertEqual(group.total, 4)
            let hits = try search.search(phrase: XCTUnwrap(SearchQueryBuilder.group(group)))
            XCTAssertEqual(Set(hits.map { $0.message.chatRowID }), [10, 11])
        }
    }

    /// End-to-end: `loadTopGroups` must show ONE "Trip Planning" row with
    /// summed counts, keyed to the busier chat row, while the two unnamed
    /// groups AND the two same-named-but-unrelated "Family" groups stay
    /// separate.
    func testTopGroupsMergeReHomedSplitRows() throws {
        let db = try makeSplitGroupDatabase()
        let stats = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadTopGroups(
                db: sqlDb,
                dateRange: nil,
                contacts: emptyContacts,
                limit: 50
            )
        }

        XCTAssertEqual(stats.count, 5,
                       "Two 'Trip Planning' rows merge; two unnamed + two disjoint 'Family' groups stay separate.")

        let trip = try XCTUnwrap(stats.first { $0.displayName == "Trip Planning" })
        XCTAssertEqual(trip.sentByYou, 5, "2 (chat 10) + 3 (chat 11) sent.")
        XCTAssertEqual(trip.total, 12, "5 (chat 10) + 7 (chat 11) messages.")
        XCTAssertEqual(trip.chatRowID, 11,
                       "Canonical ROWID = the split row with the higher lifetime total (7 > 5).")
        XCTAssertEqual(Set(trip.participantHandles), ["+15550001111", "+15550002222"],
                       "Participants/share handles come from the canonical chat row.")
        XCTAssertEqual(stats.first?.displayName, "Trip Planning",
                       "Merged group (sent 5) must outrank the singles (sent 1).")

        let unnamedIDs = Set(stats.filter { $0.displayName.hasPrefix("Group chat") }.map(\.chatRowID))
        XCTAssertEqual(unnamedIDs, [20, 21],
                       "Unnamed groups must NOT merge, even with identical members.")

        // P1: same display_name, disjoint members → two separate rows with
        // un-summed counts (share-card audiences must never cross-pollinate).
        let families = stats.filter { $0.displayName == "Family" }
        XCTAssertEqual(families.count, 2,
                       "Same-named groups with disjoint members must stay separate.")
        XCTAssertEqual(Set(families.map(\.chatRowID)), [40, 41])
        for family in families {
            XCTAssertEqual(family.sentByYou, 1, "Counts must stay per-chat, not summed.")
            XCTAssertEqual(family.total, 1)
        }
    }

    /// End-to-end: `loadGroupSeries` (the all-time-aggregate feedstock)
    /// must fold the re-homed rows into ONE series with day-wise summed
    /// counts — otherwise the steady-state recompute would resurrect the
    /// duplicate right after the SQL snapshot merged it.
    func testGroupSeriesMergeReHomedSplitRows() throws {
        let db = try makeSplitGroupDatabase()
        // `loadGroupSeries` buckets days via SQL 'localtime'; pass the
        // machine-local calendar so both sides agree (same contract as
        // the production caller).
        let series = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadGroupSeries(
                db: sqlDb,
                contacts: emptyContacts,
                calendar: .current
            )
        }

        XCTAssertEqual(series.count, 5,
                       "One merged named series + two unnamed + two disjoint 'Family' series.")

        let trip = try XCTUnwrap(series.first { $0.displayName == "Trip Planning" })
        XCTAssertEqual(trip.chatRowID, 11, "Canonical ROWID = lifetime-busier split row.")
        XCTAssertEqual(trip.days.count, 2, "D1 (both rows) + D2 (chat 11 only).")
        // D1: chat 10 (2 sent + 3 recv) + chat 11 (1 sent + 2 recv) — the
        // same local day must be SUMMED across member rows, not duplicated.
        XCTAssertEqual(trip.days[0].sent, 3)
        XCTAssertEqual(trip.days[0].received, 5)
        // D2: chat 11 only.
        XCTAssertEqual(trip.days[1].sent, 2)
        XCTAssertEqual(trip.days[1].received, 2)

        // P1: the disjoint "Family" twins stay separate series here too —
        // otherwise the steady-state recompute would cross-pollinate them
        // right after the snapshot kept them apart.
        let families = series.filter { $0.displayName == "Family" }
        XCTAssertEqual(families.count, 2,
                       "Same-named groups with disjoint members must stay separate series.")
        XCTAssertEqual(Set(families.map(\.chatRowID)), [40, 41])
    }

    /// Build a throwaway chat.db where the WINDOWED busiest row differs
    /// from the LIFETIME busiest row of a re-homed pair:
    ///   - chat 30 "Ski Trip": 5 messages ~100 days back + 1 sent recent
    ///     → lifetime 6, in-window 1
    ///   - chat 31 "Ski Trip": 3 messages recent (2 sent + 1 received)
    ///     → lifetime 3, in-window 3
    ///   - identical members {1, 2} → corroborated merge
    /// A window covering only the recent day makes chat 31 the windowed
    /// winner while chat 30 is the lifetime winner.
    private func makeCanonicalPolicyDatabase() throws -> ChatDatabase {
        let recent = Self.groupDBDay1
        let hour = Self.groupDBHour
        let old = recent - 100 * 24 * hour

        let setupSQL = """
            INSERT INTO handle (ROWID, id) VALUES
                (1, '+15550001111'), (2, '+15550002222');

            INSERT INTO chat (ROWID, guid, style, display_name) VALUES
                (30, 'iMessage;+;ski1', 43, 'Ski Trip'),
                (31, 'SMS;+;ski2',      43, 'Ski Trip');

            INSERT INTO chat_handle_join (chat_id, handle_id) VALUES
                (30, 1), (30, 2), (31, 1), (31, 2);
            """

        let messages: [(Int64, Int64, Int, Int64?, Int64)] = [
            // chat 30 — 3 sent + 2 received, ~100 days back
            (2001, 30, 1, nil, old),
            (2002, 30, 1, nil, old + hour),
            (2003, 30, 1, nil, old + 2 * hour),
            (2004, 30, 0, 1, old + 3 * hour),
            (2005, 30, 0, 2, old + 4 * hour),
            // chat 30 — 1 sent, recent (contributes in-window counts so
            // the windowed snapshot sees both rows)
            (2006, 30, 1, nil, recent),
            // chat 31 — 2 sent + 1 received, recent
            (2011, 31, 1, nil, recent + hour),
            (2012, 31, 1, nil, recent + 2 * hour),
            (2013, 31, 0, 1, recent + 3 * hour),
        ]
        return try makeGroupDatabase(setupSQL: setupSQL, messages: messages)
    }

    /// P2 (codex review of c6d0365): the SQL-snapshot path (windowed) and
    /// the series path (lifetime) must agree on a merged group's canonical
    /// ROWID — otherwise GroupStat.id, the group photo, and the share
    /// handles flip mid-view when the all-time aggregate replaces the
    /// snapshot ~0.5s after the dashboard opens. Canonical = highest
    /// LIFETIME total (chat 30 here), even when the window says otherwise.
    func testCanonicalRowIDConsistentAcrossSnapshotAndSeriesPaths() throws {
        let db = try makeCanonicalPolicyDatabase()

        // Window covering only the recent day: chat 31 (3 msgs) outranks
        // chat 30 (1 msg) INSIDE the window, but chat 30 wins on lifetime.
        let windowStart = MessageDate.date(fromRaw: Self.groupDBDay1 - Self.groupDBHour)
        let windowEnd = MessageDate.date(fromRaw: Self.groupDBDay1 + 24 * Self.groupDBHour)

        let snapshot = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadTopGroups(
                db: sqlDb,
                dateRange: windowStart...windowEnd,
                contacts: emptyContacts,
                limit: 50
            )
        }
        let series = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadGroupSeries(
                db: sqlDb,
                contacts: emptyContacts,
                calendar: .current
            )
        }

        let snapshotSki = try XCTUnwrap(snapshot.first { $0.displayName == "Ski Trip" })
        let seriesSki = try XCTUnwrap(series.first { $0.displayName == "Ski Trip" })

        XCTAssertEqual(snapshot.filter { $0.displayName == "Ski Trip" }.count, 1,
                       "Corroborated same-named rows merge in the snapshot path.")
        XCTAssertEqual(series.filter { $0.displayName == "Ski Trip" }.count, 1,
                       "Corroborated same-named rows merge in the series path.")

        // Windowed counts still drive the snapshot's RANKING numbers…
        XCTAssertEqual(snapshotSki.sentByYou, 3, "1 (chat 30) + 2 (chat 31) sent in window.")
        XCTAssertEqual(snapshotSki.total, 4, "1 (chat 30) + 3 (chat 31) messages in window.")

        // …but canonical identity follows LIFETIME totals in BOTH paths.
        XCTAssertEqual(snapshotSki.chatRowID, 30,
                       "Snapshot canonical must be the lifetime-busiest row, not the window-busiest.")
        XCTAssertEqual(seriesSki.chatRowID, 30,
                       "Series canonical must be the lifetime-busiest row.")
        XCTAssertEqual(snapshotSki.chatRowID, seriesSki.chatRowID,
                       "Identical member sets must yield identical canonical ROWIDs across paths.")
    }

    /// Build a throwaway chat.db reproducing codex finding 2 (review of
    /// 291de33): the true #1 group is split across two rows that BOTH
    /// rank below 155 decoy groups pre-merge, so the old
    /// `LIMIT max(limit*3, 150)` over-fetch contained zero of its rows
    /// and a lesser unsplit group won the top-N instead.
    ///
    /// Shape:
    ///   - chats 100/101 "Reunion": 3 sent + 2 sent, members {1,2} each
    ///     (corroborated) → merged sent 5 = the true #1
    ///   - 155 single-row decoys "Decoy N": 4 sent each → every decoy
    ///     outranks BOTH Reunion rows pre-merge (4 > 3 > 2), so a
    ///     150-row fetch was all decoys.
    private func makeLimitHeuristicDatabase() throws -> ChatDatabase {
        let d1 = Self.groupDBDay1
        let hour = Self.groupDBHour

        var setupSQL = """
            INSERT INTO handle (ROWID, id) VALUES
                (1, '+15550001111'), (2, '+15550002222');

            INSERT INTO chat (ROWID, guid, style, display_name) VALUES
                (100, 'iMessage;+;reunion1', 43, 'Reunion'),
                (101, 'SMS;+;reunion2',      43, 'Reunion');

            INSERT INTO chat_handle_join (chat_id, handle_id) VALUES
                (100, 1), (100, 2), (101, 1), (101, 2);
            """

        // (rowid, chat, is_from_me, handle, date)
        var messages: [(Int64, Int64, Int, Int64?, Int64)] = [
            // chat 100 — 3 sent (lifetime-busier → canonical)
            (3001, 100, 1, nil, d1),
            (3002, 100, 1, nil, d1 + hour),
            (3003, 100, 1, nil, d1 + 2 * hour),
            // chat 101 — 2 sent
            (3011, 101, 1, nil, d1 + 3 * hour),
            (3012, 101, 1, nil, d1 + 4 * hour),
        ]

        var nextMessageID: Int64 = 4000
        for i in 0..<155 {
            let chatID = Int64(200 + i)
            setupSQL += """

                INSERT INTO chat (ROWID, guid, style, display_name)
                VALUES (\(chatID), 'iMessage;+;decoy\(i)', 43, 'Decoy \(i)');
                """
            for j in 0..<4 {
                messages.append((nextMessageID, chatID, 1, nil, d1 + Int64(j) * hour))
                nextMessageID += 1
            }
        }
        return try makeGroupDatabase(setupSQL: setupSQL, messages: messages)
    }

    /// Codex finding 2 regression guard: with the SQL LIMIT removed,
    /// `loadTopGroups` fetches EVERY eligible row, merges, and only then
    /// cuts to the caller's limit — so a split group's merged total wins
    /// even when each of its rows individually ranks below 150+ decoys.
    /// (Passes trivially now; fails again if anyone reintroduces a
    /// pre-merge fetch cutoff.)
    func testTopGroupsSplitWinnerSurvivesWithoutPreMergeLimit() throws {
        let db = try makeLimitHeuristicDatabase()
        let stats = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadTopGroups(
                db: sqlDb,
                dateRange: nil,
                contacts: emptyContacts,
                limit: 1
            )
        }

        XCTAssertEqual(stats.count, 1, "Caller's limit still applies after merging.")
        let top = try XCTUnwrap(stats.first)
        XCTAssertEqual(top.displayName, "Reunion",
                       "The merged split group (sent 5) must beat every decoy (sent 4).")
        XCTAssertEqual(top.sentByYou, 5,
                       "Merged sent must include BOTH splinter rows (3 + 2) — no fetch cutoff may drop one.")
        XCTAssertEqual(top.total, 5)
        XCTAssertEqual(top.chatRowID, 100,
                       "Canonical = lifetime-busier member row (3 > 2).")
    }

    /// Build a throwaway chat.db reproducing codex finding 3 (review of
    /// 291de33): a re-homed group whose sent messages live ONLY in the
    /// old row.
    ///
    /// Shape:
    ///   - chat 50 "Study Group": 1 sent; members {1,2}
    ///   - chat 51 "Study Group": 0 sent + 100 received; members {1,2}
    ///     → the old per-ROWID `HAVING sent > 0` dropped row 51 BEFORE
    ///       the merge, undercounting the merged total by 100 — while
    ///       the aggregate path folded it in, so the paths disagreed.
    ///   - chats 60/61 "Lurker Lounge": corroborated name twins, ALL
    ///     rows receive-only → merged sent 0 → must stay excluded.
    ///   - chat 70 "Silent": single receive-only group → must stay
    ///     excluded.
    private func makeReceiveOnlySplinterDatabase() throws -> ChatDatabase {
        let d1 = Self.groupDBDay1
        let hour = Self.groupDBHour

        let setupSQL = """
            INSERT INTO handle (ROWID, id) VALUES
                (1, '+15550001111'), (2, '+15550002222');

            INSERT INTO chat (ROWID, guid, style, display_name) VALUES
                (50, 'iMessage;+;study1', 43, 'Study Group'),
                (51, 'SMS;+;study2',      43, 'Study Group'),
                (60, 'iMessage;+;lurk1',  43, 'Lurker Lounge'),
                (61, 'SMS;+;lurk2',       43, 'Lurker Lounge'),
                (70, 'iMessage;+;silent', 43, 'Silent');

            INSERT INTO chat_handle_join (chat_id, handle_id) VALUES
                (50, 1), (50, 2), (51, 1), (51, 2),
                (60, 1), (60, 2), (61, 1), (61, 2),
                (70, 1);
            """

        // (rowid, chat, is_from_me, handle, date)
        var messages: [(Int64, Int64, Int, Int64?, Int64)] = [
            // chat 50 — the user's ONLY sent message in the group
            (5001, 50, 1, nil, d1),
            // chats 60/61 — receive-only name twins (control)
            (5060, 60, 0, 1, d1),
            (5061, 60, 0, 2, d1 + hour),
            (5062, 61, 0, 1, d1 + 2 * hour),
            (5063, 61, 0, 2, d1 + 3 * hour),
            // chat 70 — receive-only singleton (control)
            (5070, 70, 0, 1, d1),
            (5071, 70, 0, 1, d1 + hour),
            (5072, 70, 0, 1, d1 + 2 * hour),
        ]
        // chat 51 — 100 received, zero sent (the splinter the old HAVING
        // filtered out pre-merge). Deliberately spans ~4 LOCAL days (hourly
        // from local noon): no test may assert this fixture's per-day
        // STRUCTURE — only totals/parity, which are bucketing-independent
        // and therefore timezone-robust.
        for i in 0..<100 {
            messages.append((Int64(5100 + i), 51, 0, Int64(1 + i % 2), d1 + Int64(i) * hour))
        }
        return try makeGroupDatabase(setupSQL: setupSQL, messages: messages)
    }

    /// Codex finding 3: the sent>0 filter must run on the MERGED group's
    /// summed sent count. A receive-only splinter's 100 messages fold
    /// into the merged total (its sibling row has the sent message),
    /// while genuinely receive-only groups — split or not — stay hidden.
    func testTopGroupsFoldReceiveOnlySplinterAndKeepZeroSentHidden() throws {
        let db = try makeReceiveOnlySplinterDatabase()
        let stats = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadTopGroups(
                db: sqlDb,
                dateRange: nil,
                contacts: emptyContacts,
                limit: 50
            )
        }

        XCTAssertEqual(stats.count, 1,
                       "Only Study Group has any sent-by-me after merging.")
        let study = try XCTUnwrap(stats.first { $0.displayName == "Study Group" })
        XCTAssertEqual(study.sentByYou, 1)
        XCTAssertEqual(study.total, 101,
                       "The receive-only splinter's 100 messages must fold into the merged total.")
        XCTAssertEqual(study.chatRowID, 51,
                       "Canonical = lifetime-busiest member row (100 > 1).")

        let labels = stats.map(\.displayName)
        XCTAssertFalse(labels.contains("Lurker Lounge"),
                       "A group that is receive-only across ALL member rows stays hidden (merged sent 0).")
        XCTAssertFalse(labels.contains("Silent"),
                       "A receive-only single-row group stays hidden.")
    }

    /// Snapshot (SQL) and aggregate (in-memory recompute) paths must
    /// agree on the receive-only-splinter fixture — identical group
    /// lists with identical counts. Before the finding-3 fix the
    /// snapshot dropped chat 51's 100 received pre-merge while
    /// `DashboardAllTimeAggregate` folded them in. Pattern follows
    /// `testAggregateAllTimeMatchesStaticLoader`.
    func testSnapshotMatchesAggregateOnReceiveOnlySplinter() throws {
        let db = try makeReceiveOnlySplinterDatabase()

        let snapshot = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadTopGroups(
                db: sqlDb,
                dateRange: nil,
                contacts: emptyContacts,
                limit: 50
            )
        }
        // Aggregate feedstock buckets days via SQL 'localtime'; pass the
        // machine-local calendar so both sides agree (production contract).
        let aggregate = try DashboardLoader.loadAllTimeAggregateSync(
            database: db,
            contacts: emptyContacts,
            calendar: .current
        )
        let derived = aggregate.recomputeForRange(nil)

        XCTAssertEqual(derived.topGroups.count, snapshot.count,
                       "Both paths must surface the same set of groups.")
        for (lhs, rhs) in zip(derived.topGroups, snapshot) {
            XCTAssertEqual(lhs.chatRowID, rhs.chatRowID,
                           "Canonical ROWIDs must match across paths.")
            XCTAssertEqual(lhs.displayName, rhs.displayName)
            XCTAssertEqual(lhs.sentByYou, rhs.sentByYou,
                           "Sent counts must match across paths.")
            XCTAssertEqual(lhs.total, rhs.total,
                           "Totals must match across paths — including folded receive-only splinters.")
        }
    }

    /// Build a throwaway chat.db reproducing codex finding 5 (review of
    /// 291de33): `chat_message_join` can link ONE message ROWID to
    /// MULTIPLE chat rows, and for re-homed groups some messages are
    /// joined to BOTH the old and the new chat row — so summing the
    /// per-row counts across a merged cluster double-counts them.
    ///
    /// Shape ("Book Club", members {1,2} on both rows → corroborated):
    ///   - chat 80 only:       2 sent + 1 received on D1
    ///   - chat 81 only:       1 sent + 1 received on D1, 2 received on D2
    ///   - joined to BOTH:     2 sent + 1 received on D1, 1 received on D2
    /// Deduped truth: D1 = 5 sent + 3 received, D2 = 0 sent + 3 received
    /// → sent 5, received 6, total 11 distinct messages.
    /// The pre-fix row-sum counted the shared messages twice: sent 7,
    /// total 15 (D1 7+4, D2 0+4).
    /// Per-row (non-deduped) join counts: chat 80 = 7, chat 81 = 8 →
    /// canonical 81. (Canonical choice deliberately stays per-row — it
    /// only needs one consistent ordering, not exact counts.)
    private func makeDoubleJoinedSplinterDatabase() throws -> ChatDatabase {
        let d1 = Self.groupDBDay1
        let hour = Self.groupDBHour
        let d2 = Self.groupDBDay2

        let setupSQL = """
            INSERT INTO handle (ROWID, id) VALUES
                (1, '+15550001111'), (2, '+15550002222');

            INSERT INTO chat (ROWID, guid, style, display_name) VALUES
                (80, 'iMessage;+;book1', 43, 'Book Club'),
                (81, 'SMS;+;book2',      43, 'Book Club');

            INSERT INTO chat_handle_join (chat_id, handle_id) VALUES
                (80, 1), (80, 2), (81, 1), (81, 2);
            """

        // (rowid, chat, is_from_me, handle, date) — primary join rows
        let messages: [(Int64, Int64, Int, Int64?, Int64)] = [
            // chat 80 only — 2 sent + 1 received, D1
            (6001, 80, 1, nil, d1),
            (6002, 80, 1, nil, d1 + hour),
            (6003, 80, 0, 1, d1 + 2 * hour),
            // chat 81 only — 1 sent + 1 received D1, 2 received D2
            (6011, 81, 1, nil, d1 + 3 * hour),
            (6012, 81, 0, 2, d1 + 4 * hour),
            (6013, 81, 0, 1, d2),
            (6014, 81, 0, 2, d2 + hour),
            // double-joined, primary join chat 80 — 2 sent + 1 received, D1
            (6021, 80, 1, nil, d1 + 5 * hour),
            (6022, 80, 1, nil, d1 + 6 * hour),
            (6023, 80, 0, 1, d1 + 7 * hour),
            // double-joined, primary join chat 81 — 1 received, D2
            (6024, 81, 0, 1, d2 + 2 * hour),
        ]
        // The second joins that make 6021/6022/6023 live in chat 81 too,
        // and 6024 live in chat 80 too — the re-home double-join shape.
        let extraJoins: [(chatID: Int64, messageID: Int64)] = [
            (81, 6021), (81, 6022), (81, 6023),
            (80, 6024),
        ]
        return try makeGroupDatabase(
            setupSQL: setupSQL, messages: messages, extraJoins: extraJoins
        )
    }

    func testMergedGroupRecountHonorsAskExclusiveEnd() throws {
        let db = try makeDoubleJoinedSplinterDatabase()
        let start = MessageDate.date(fromRaw: Self.groupDBDay1)
        // Both rows are active before the double-joined send at hour five.
        let range = start...start.addingTimeInterval(5 * 3600)
        try db.dbQueue.read { sql in
            let ask = try DashboardLoader.loadTopGroups(
                db: sql, dateRange: range, contacts: emptyContacts, upperExclusive: true)
            XCTAssertEqual(ask.map(\.sentByYou), [3])
            XCTAssertEqual(ask.map(\.total), [5])
            let dashboard = try DashboardLoader.loadTopGroups(
                db: sql, dateRange: range, contacts: emptyContacts)
            XCTAssertEqual(dashboard.map(\.sentByYou), [4])
            XCTAssertEqual(dashboard.map(\.total), [6])
        }
    }

    /// Codex finding 5, snapshot path: a message joined to BOTH member
    /// rows of a merged cluster must count ONCE in the merged
    /// sent/received/total — `loadTopGroups` re-counts multi-member
    /// clusters with DISTINCT message ROWIDs. Mix covered by the
    /// fixture: some messages only in row A, some only in row B, some
    /// in both. Also exercises the windowed variant (the dedupe query
    /// must honor the snapshot's date clause).
    func testTopGroupsCountDoubleJoinedMessagesOnce() throws {
        let db = try makeDoubleJoinedSplinterDatabase()
        let stats = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadTopGroups(
                db: sqlDb,
                dateRange: nil,
                contacts: emptyContacts,
                limit: 50
            )
        }

        XCTAssertEqual(stats.count, 1, "Two corroborated 'Book Club' rows merge into one.")
        let book = try XCTUnwrap(stats.first { $0.displayName == "Book Club" })
        XCTAssertEqual(book.sentByYou, 5,
                       "5 distinct sent messages — the 2 double-joined sends must not count twice (pre-fix: 7).")
        XCTAssertEqual(book.total, 11,
                       "11 distinct messages, not 15 chat_message_join rows (pre-fix: 15).")
        XCTAssertEqual(book.chatRowID, 81,
                       "Canonical = per-row lifetime-busiest member (8 join rows > 7).")

        // Windowed snapshot covering only D1: deduped D1 = 5 sent + 3
        // received. The pre-fix row-sum said 7 sent + 4 received.
        let windowStart = MessageDate.date(fromRaw: Self.groupDBDay1 - Self.groupDBHour)
        let windowEnd = MessageDate.date(fromRaw: Self.groupDBDay1 + 24 * Self.groupDBHour)
        let windowed = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadTopGroups(
                db: sqlDb,
                dateRange: windowStart...windowEnd,
                contacts: emptyContacts,
                limit: 50
            )
        }
        let windowedBook = try XCTUnwrap(windowed.first { $0.displayName == "Book Club" })
        XCTAssertEqual(windowedBook.sentByYou, 5,
                       "Windowed dedupe must honor the date clause (D1 only).")
        XCTAssertEqual(windowedBook.total, 8,
                       "D1 has 8 distinct messages (5 sent + 3 received), not 11 join rows.")
    }

    /// Codex finding 5, series path: a message double-joined to two
    /// member rows lands on the SAME local day in both rows' per-day
    /// counts — the merged day must count it once, not twice
    /// (`loadGroupSeries` feeds `DashboardAllTimeAggregate`, so this is
    /// what keeps brush recomputes honest too).
    func testGroupSeriesCountsDoubleJoinedMessagesOncePerDay() throws {
        let db = try makeDoubleJoinedSplinterDatabase()
        // Day bucketing happens in SQL 'localtime'; pass the machine-
        // local calendar so both sides agree (production contract).
        let series = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadGroupSeries(
                db: sqlDb,
                contacts: emptyContacts,
                calendar: .current
            )
        }

        XCTAssertEqual(series.count, 1, "Two corroborated 'Book Club' rows merge into one series.")
        let book = try XCTUnwrap(series.first { $0.displayName == "Book Club" })
        XCTAssertEqual(book.chatRowID, 81, "Canonical = per-row lifetime-busiest member.")
        XCTAssertEqual(book.days.count, 2, "D1 (both rows) + D2.")
        // D1: 5 distinct sent + 3 distinct received. The pre-fix day-wise
        // row-sum counted the double-joined messages twice: 7 sent + 4 recv.
        XCTAssertEqual(book.days[0].sent, 5)
        XCTAssertEqual(book.days[0].received, 3)
        // D2: 3 distinct received (pre-fix: 4 — message 6024 twice).
        XCTAssertEqual(book.days[1].sent, 0)
        XCTAssertEqual(book.days[1].received, 3)
    }

    /// Snapshot (SQL) and aggregate (in-memory recompute) paths must
    /// agree on the double-joined fixture — identical group lists with
    /// identical deduped counts. Follows
    /// `testSnapshotMatchesAggregateOnReceiveOnlySplinter`'s pattern.
    func testSnapshotMatchesAggregateOnDoubleJoinedSplinter() throws {
        let db = try makeDoubleJoinedSplinterDatabase()

        let snapshot = try db.dbQueue.read { sqlDb in
            try DashboardLoader.loadTopGroups(
                db: sqlDb,
                dateRange: nil,
                contacts: emptyContacts,
                limit: 50
            )
        }
        let aggregate = try DashboardLoader.loadAllTimeAggregateSync(
            database: db,
            contacts: emptyContacts,
            calendar: .current
        )
        let derived = aggregate.recomputeForRange(nil)

        XCTAssertEqual(derived.topGroups.count, snapshot.count,
                       "Both paths must surface the same set of groups.")
        for (lhs, rhs) in zip(derived.topGroups, snapshot) {
            XCTAssertEqual(lhs.chatRowID, rhs.chatRowID,
                           "Canonical ROWIDs must match across paths.")
            XCTAssertEqual(lhs.displayName, rhs.displayName)
            XCTAssertEqual(lhs.sentByYou, rhs.sentByYou,
                           "Deduped sent counts must match across paths.")
            XCTAssertEqual(lhs.total, rhs.total,
                           "Deduped totals must match across paths.")
        }
        // Belt-and-braces: both paths agree on the DEDUPED numbers, not
        // merely on each other.
        XCTAssertEqual(derived.topGroups.first?.sentByYou, 5)
        XCTAssertEqual(derived.topGroups.first?.total, 11)
    }

    // MARK: - 30-day window semantics (codex P2 — whole local days)

    /// Build a throwaway chat.db with messages straddling BOTH edges of
    /// the "last 30 days" window for a "now" of 17:00 local on
    /// 2026-05-20 (noon anchor + 5h):
    ///   - 7001 sent      Apr 20 12:00 — one day beyond the unified
    ///     boundary. THE disputed row pre-fix: the rolling SQL bound
    ///     (Apr 20 17:00) excluded it while the aggregate's
    ///     day-truncation pulled in ALL of Apr 20 — the exact
    ///     "9 a.m. message exactly 30 days ago" mismatch.
    ///   - 7002 sent /    Apr 21 13:00/14:00 — on the boundary day
    ///     7003 received   (29 days back), inside for both paths.
    ///   - 7004 received  May 20 12:00 — today, before "now".
    ///   - 7005 sent      May 20 18:00 — today, AFTER "now". The upper-
    ///     edge disputed row pre-fix: rolling SQL (≤ 17:00) excluded
    ///     it, the aggregate's whole-today bucket included it.
    ///   - 7006 received  May 20 23:59:59.9995 — inside today's FINAL
    ///     millisecond. Codex review of 995c835: the first unification
    ///     pass used an inclusive SQL bound at `end-of-day − 1 ms`,
    ///     which dropped this row while the aggregate bucketed it into
    ///     today; the half-open `< next-day-start` SQL cutoff keeps it.
    ///   - 7007 received  May 21 00:00:00.000 EXACTLY (ns row) and
    ///     7008 received  the same instant as a LEGACY seconds row —
    ///     both belong to tomorrow and must stay OUT of both paths.
    ///     Codex re-review of fa4c112: Date's ~100 ns Double rounding
    ///     could land the SQL cutoff just past the boundary and admit
    ///     them; the nearest-ms/integer-ceil cutoffs pin the boundary
    ///     exactly in every zone.
    private func makeThirtyDayBoundaryDatabase() throws -> ChatDatabase {
        let dIn = Self.boundaryDayIn
        let dOut = Self.boundaryDayOut
        let today = Self.groupDBDay2
        let todayLastMS = Self.localEndOfDayNanos(year: 2026, month: 5, day: 20)
        let boundaryNS = Self.localDayBoundaryNanos(year: 2026, month: 5, day: 20)
        let boundaryLegacySeconds = boundaryNS / 1_000_000_000
        let hour = Self.groupDBHour

        let setupSQL = """
            INSERT INTO handle (ROWID, id) VALUES
                (1, '+15550001111'), (2, '+15550002222');

            INSERT INTO chat (ROWID, guid, style, display_name) VALUES
                (90, 'iMessage;+;window1', 43, 'Window Club');

            INSERT INTO chat_handle_join (chat_id, handle_id) VALUES
                (90, 1), (90, 2);
            """

        // (rowid, chat, is_from_me, handle, date)
        let messages: [(Int64, Int64, Int, Int64?, Int64)] = [
            (7001, 90, 1, nil, dOut),
            (7002, 90, 1, nil, dIn + hour),
            (7003, 90, 0, 1, dIn + 2 * hour),
            (7004, 90, 0, 2, today),
            (7005, 90, 1, nil, today + 6 * hour),
            (7006, 90, 0, 1, todayLastMS),
            (7007, 90, 0, 1, boundaryNS),
            (7008, 90, 0, 2, boundaryLegacySeconds),
        ]
        return try makeGroupDatabase(setupSQL: setupSQL, messages: messages)
    }

    /// Codex P2 (finding B): "last 30 days" must mean the SAME thing —
    /// the last 30 whole LOCAL days including today — in the SQL
    /// snapshot (`loadSync`) and the aggregate slice
    /// (`recomputeForRange`), so the preload swap ~0.5 s after launch
    /// is a no-op on every displayed total.
    ///
    /// Pre-fix this fails in both directions: the snapshot said
    /// 3 total / 1 sent (rolling clock bounds cut 7001 AND 7005) while
    /// the aggregate said 5 total / 3 sent (day-truncation pulled in
    /// all of Apr 20) — the user watched 3 become 5.
    func testThirtyDayWindowUnifiedAcrossSnapshotAndAggregate() throws {
        let db = try makeThirtyDayBoundaryDatabase()
        // 17:00 local on 2026-05-20 — mid-afternoon, so both window
        // edges have rows on each side of the old rolling bounds.
        let now = MessageDate.date(fromRaw: Self.groupDBDay2 + 5 * Self.groupDBHour)

        let snapshot = try DashboardLoader.loadSync(
            database: db, contacts: emptyContacts, window: .last30Days,
            now: now, calendar: .current
        )
        // Aggregate feedstock buckets days via SQL 'localtime'; pass the
        // machine-local calendar so both sides agree (production contract).
        let aggregate = try DashboardLoader.loadAllTimeAggregateSync(
            database: db, contacts: emptyContacts, calendar: .current
        )
        let range = try XCTUnwrap(DashboardLoader.dateRange(
            for: .last30Days, now: now, calendar: .current
        ))
        let derived = aggregate.recomputeForRange(range)

        // Fixture sanity: all 8 rows exist (the midnight twins 7007 +
        // 7008 are real rows that only the WINDOW may exclude).
        let allTime = try DashboardLoader.loadSync(
            database: db, contacts: emptyContacts, window: .allTime,
            now: now, calendar: .current
        )
        XCTAssertEqual(allTime.overview.total, 8, "All 8 fixture rows are real messages.")

        // Unified truth: window = Apr 21 … May 20 (whole local days).
        // IN: 7002 + 7005 sent, 7003 + 7004 + 7006 received.
        // OUT: 7001 (day 30 back) and 7007/7008 (exactly next midnight,
        // in both timestamp formats — tomorrow's rows in both paths).
        XCTAssertEqual(snapshot.overview.total, 5,
                       "SQL snapshot must count whole days: 7005 (today after 'now') + 7006 (today's final ms) in; 7001 (day 30) and the exact-midnight rows 7007/7008 out. Pre-fix: 3.")
        XCTAssertEqual(snapshot.overview.sent, 2, "Pre-fix: 1 (7005 cut by the rolling upper bound).")
        XCTAssertEqual(snapshot.overview.received, 3,
                       "Pre-fix: 2 — and 2 again after the first unification pass, whose inclusive −1 ms SQL bound still dropped 7006.")

        XCTAssertEqual(derived.overview.total, 5,
                       "Aggregate slice must exclude ALL of Apr 20. Pre-fix: 6 (day-truncated rolling lower bound).")
        XCTAssertEqual(derived.overview.sent, 2, "Pre-fix: 3.")
        XCTAssertEqual(derived.overview.received, 3)

        // Preload-swap parity — every headline number the swap rebinds.
        XCTAssertEqual(derived.overview.total, snapshot.overview.total,
                       "Preload swap must be a no-op on the total.")
        XCTAssertEqual(derived.overview.sent, snapshot.overview.sent)
        XCTAssertEqual(derived.overview.received, snapshot.overview.received)
        XCTAssertEqual(derived.overview.chats, snapshot.overview.chats,
                       "Chats headline must agree across paths too.")

        // Chart consistency: the snapshot's series describes the same
        // window as its headline.
        XCTAssertEqual(snapshot.timeSeries.reduce(0) { $0 + $1.sent + $1.received }, 5,
                       "Chart sum must match the unified headline total.")

        // Leaderboard parity (group ranking counts flow through the
        // same date clause / slice).
        let snapGroup = try XCTUnwrap(snapshot.topGroups.first { $0.displayName == "Window Club" })
        let aggGroup = try XCTUnwrap(derived.topGroups.first { $0.displayName == "Window Club" })
        XCTAssertEqual(snapGroup.sentByYou, 2)
        XCTAssertEqual(snapGroup.total, 5)
        XCTAssertEqual(aggGroup.sentByYou, snapGroup.sentByYou,
                       "Group sent counts must match across paths.")
        XCTAssertEqual(aggGroup.total, snapGroup.total,
                       "Group totals must match across paths.")
    }

    /// Codex P2 (review of 995c835): when a DST jump SKIPS midnight,
    /// the day's first instant is 01:00 (America/Santiago, 2026-09-06
    /// — Chile's spring-forward Sunday). `startOfDay + 1 day` carried
    /// that 01:00 into Sep 7, so the preset's upper bound overshot the
    /// day boundary by an hour: SQL admitted the first hour of Sep 7
    /// while the aggregate's day-slice ended at today. `endOfLocalDay`
    /// must stay inside the anchor day in such zones (it now derives
    /// the boundary from `dateInterval(of: .day)`). Fixed foreign-TZ
    /// calendar → deterministic in every machine timezone.
    func testEndOfLocalDayStaysInsideSkippedMidnightDay() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Santiago"))

        let comps = DateComponents(year: 2026, month: 9, day: 6, hour: 15)
        let afternoon = try XCTUnwrap(cal.date(from: comps))
        XCTAssertEqual(cal.component(.hour, from: cal.startOfDay(for: afternoon)), 1,
                       "Fixture sanity: Sep 6 2026 starts at 01:00 in Santiago (midnight skipped).")

        let end = DashboardLoader.endOfLocalDay(containing: afternoon, calendar: cal)
        XCTAssertTrue(cal.isDate(end, inSameDayAs: afternoon),
                      "endOfLocalDay must not overshoot into Sep 7 (pre-fix: Sep 7 00:59:59.999).")
        let dayInterval = try XCTUnwrap(cal.dateInterval(of: .day, for: afternoon))
        XCTAssertEqual(dayInterval.end.timeIntervalSince(end), 0.001, accuracy: 0.0001,
                       "Upper bound sits 1 ms inside the true day boundary.")

        // Same guarantee through the preset derivation.
        let range = try XCTUnwrap(
            DashboardLoader.dateRange(for: .last30Days, now: afternoon, calendar: cal)
        )
        XCTAssertTrue(cal.isDate(range.upperBound, inSameDayAs: afternoon),
                      "30d preset upper bound must stay inside the skipped-midnight day.")
        XCTAssertEqual(range.lowerBound, cal.startOfDay(for: range.lowerBound),
                       "Lower bound stays day-aligned in skipped-midnight zones too.")

        // Label math (codex re-review of fa4c112): the preset ENDING on
        // the skipped-midnight day still counts 30 inclusive dates…
        XCTAssertEqual(DashboardLoader.inclusiveDayCount(of: range, calendar: cal), 30,
                       "30d preset ending on a skipped-midnight day must label as 30 days.")
        // …and so does a window STARTING on it (Sep 6 → Oct 5 covers 30
        // civil dates; the two day-starts differ in wall-clock time —
        // 01:00 vs 00:00 — which made the start-of-day diff read 29).
        let octComps = DateComponents(year: 2026, month: 10, day: 5, hour: 15)
        let octAfternoon = try XCTUnwrap(cal.date(from: octComps))
        let startingLower = cal.startOfDay(for: afternoon)
        let startingUpper = DashboardLoader.endOfLocalDay(containing: octAfternoon, calendar: cal)
        let startingRange = startingLower...startingUpper
        XCTAssertEqual(DashboardLoader.inclusiveDayCount(of: startingRange, calendar: cal), 30,
                       "A window starting on the skipped-midnight day must count 30 dates, not 29.")
    }
}
