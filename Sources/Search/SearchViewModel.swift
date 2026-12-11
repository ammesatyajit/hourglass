//
//  SearchViewModel.swift
//  Hourglass
//
//  Observable view model that the UI (design-agent's territory) binds to.
//  Pure state holder + async search trigger; no SwiftUI views in this file.
//
//  Design contract
//  ---------------
//  - `query` is the user-typed phrase (supports `a+b` co-occurrence).
//  - `selectedContact` is the optional person filter.
//  - `dateRange` is the optional date filter.
//  - `results` is the current result set (sorted **descending** by date —
//    newest first, matching Spotlight expectations).
//  - Call `searchSoon()` to schedule a debounced search (typical for typing).
//  - Call `search()` to run immediately (Enter, submit, programmatic refresh).
//
//  Result accuracy
//  ---------------
//  Search is **exhaustive** — every matching message is returned. No silent
//  truncation. For typing latency we use a generation counter to discard
//  superseded results; the underlying engine still runs to completion for
//  each search but we ignore its output once a newer search has started.
//
//  Two-track engine
//  ----------------
//  The view model holds BOTH the INSTR-based `MessageSearch` engine (the
//  source-of-truth correctness path, always available) and the FTS5-based
//  `FTSSearcher` (an optimization that runs when the local mirror is fresh).
//  Routing per call:
//
//    1. If the FTS5 mirror is `.ready` (last-indexed ROWID >= chat.db MAX
//       ROWID), route to `FTSSearcher` — ~3ms per query on 525k rows.
//    2. Otherwise route to `MessageSearch` (INSTR path) — ~1s per query.
//       A background `IndexSync` task is catching the mirror up in parallel,
//       so the user transparently shifts to the fast path as soon as the
//       index reaches parity.
//
//  This means: search is always correct AND always available — even on a
//  cold launch with no index yet, even if the index file gets corrupted.
//  The FTS5 path is a pure perf win when present.
//
//  Indexing UX
//  -----------
//  On first launch we kick off `IndexBuilder.buildFullIndex` in the
//  background. `indexingProgress` is published to the UI so a non-blocking
//  banner can show "Indexing your messages…" with a progress bar. Search
//  works (via INSTR) while the banner is up.
//
//  Lifecycle
//  ---------
//  - The DB and contacts list are loaded on `init`. If either fails (e.g. no
//    Full Disk Access), `setupError` carries the message and `results` stays
//    empty.
//  - We DO NOT throw from init — the UI needs to present the error gracefully.
//

import Foundation
import GRDB
import Observation
import os

/// Logger for the "FDA grant → NL bar rendering" path. Filter in Console.app:
///   `subsystem == "com.satyajit.bettermessages" && category == "nl-bar-rendering"`
/// Every transition in the chain (retry attempts, agent build, view model
/// build, body re-eval) emits here so future TCC-timing bugs are diagnosable
/// without a code change.
private let nlBarLogger = Logger(
    subsystem: "com.satyajit.bettermessages",
    category: "nl-bar-rendering"
)

@Observable
@MainActor
public final class SearchViewModel {

    // MARK: - Bindable state

    public var query: String = ""
    public var selectedContact: Contact?
    public var dateRange: ClosedRange<Date>?
    /// When true, the phrase match is case-sensitive (GLOB + byte-exact INSTR
    /// instead of the default ASCII-folding LIKE + 3-variant INSTR). Driven
    /// by the `Aa` toggle in the search field.
    public var caseSensitive: Bool = false
    /// Sort direction for results. true = newest first (the default).
    /// Flipping this reruns the search; pagination follows the direction
    /// (the "load more" window extends toward older dates when descending,
    /// newer dates when ascending).
    public var sortDescending: Bool = true

    public private(set) var results: [MessageSearch.Result] = []
    public private(set) var allContacts: [Contact] = []
    public private(set) var allChats: [ChatInfo] = []
    public private(set) var isSearching: Bool = false
    public private(set) var errorMessage: String?
    public private(set) var setupError: String?

    /// The open ChatDatabase, exposed so panel reveal logic can use it for
    /// participant lookups. nil if the DB failed to open at init time.
    public private(set) var database: ChatDatabase?

    /// Progress of the background first-launch indexer (or a catch-up that's
    /// trailing far enough behind to be worth showing). Nil when no indexing
    /// is in flight (the common steady state).
    public private(set) var indexingProgress: IndexingProgress?

    /// Whether the FTS5 fast path is currently in use. Surfaced for the UI's
    /// optional "Searching via index" footer hint and for tests. Recomputed
    /// at every `search()` call.
    public private(set) var usingIndex: Bool = false

    /// Diagnostic — the open `IndexStore`, if we managed to open one.
    public private(set) var indexStore: IndexStore?

    // MARK: - Engines

    private var instrEngine: MessageSearch?
    private var ftsEngine: FTSSearcher?

    /// Public accessor for the INSTR engine — used by the NL agent's
    /// tool surface so the LLM's structured queries route through the
    /// same engine the keyword Spotlight panel uses. Nil before the
    /// chat.db opens successfully.
    public var messageSearch: MessageSearch? { instrEngine }

    /// Public accessor for the FTS5 engine — used by the NL agent's
    /// tool surface for the fast-path routing decision. Nil when the
    /// index file couldn't be opened.
    public var ftsSearcher: FTSSearcher? { ftsEngine }

    /// Background sync actor. Polls chat.db for new ROWIDs and catches the
    /// mirror up incrementally. nil if the index couldn't be opened.
    private var indexSync: IndexSync?

    /// Monotonic counter — incremented on every search request.
    private var searchGeneration: Int = 0

    /// Max rows a LIVE (as-you-type) search materializes. Without a cap,
    /// a broad partial inside an operator (`with:"Be` on the way to "Beck")
    /// matched tens of thousands of rows and DECODED EVERY attributedBody
    /// per keystroke — seconds of pegged CPU per character, stacking with
    /// each keypress (the detached search isn't cancellable mid-query).
    /// 500 fills the panel many screens deep; the footer shows "500+" so
    /// the cap is never mistaken for an exact count.
    public nonisolated static let liveResultCap = 500

    /// The pending debounced search, if any.
    private var debounceTask: Task<Void, Never>?

    /// The in-flight detached search, if any. Held so a newer query can
    /// cancel the old scan mid-hydration (the engines check
    /// `Task.checkCancellation` every 256 rows) instead of letting
    /// discarded work finish and hog CPU behind the live search.
    /// One live search's engine output: the rows plus the interval
    /// baseline recorded inside the engine's serving snapshot.
    private struct SearchOutcome: Sendable {
        let results: [MessageSearch.Result]
        let baseline: TraversedInterval?
        let detectedColumns: (edited: Bool, retracted: Bool)?
        /// Chat ROWIDs the query's name-based chat scope matched in the
        /// serving snapshot (nil = no such scope). Every later page
        /// re-evaluates the scope in ITS snapshot: a rename can pull a
        /// previously unseen chat into scope without touching any row,
        /// checksum, or displayed label (Codex round 10).
        let chatScope: [Int64]?
    }
    private var activeSearchTask: Task<Result<SearchOutcome, Error>, Never>?
    /// The chat-scope membership the displayed list was built under.
    private var resultsChatScope: [Int64]?

    // MARK: - Pagination (reach EVERYTHING, one capped page at a time)

    /// True when the last loaded page came back full — older matches may
    /// exist beyond what's loaded. Drives the panel's infinite scroll.
    public private(set) var canLoadOlder: Bool = false
    /// True while an older page is being fetched (guards re-entrancy from
    /// repeated scroll-bottom triggers).
    public private(set) var isLoadingOlder: Bool = false
    /// Keyset cursor for the NEXT page: the composite `(raw date, ROWID)`
    /// position of the furthest row (in the sort direction) any page has
    /// returned so far. STRICT — `loadOlderResults` asks the engine for
    /// rows strictly beyond it. The previous design used the last result's
    /// DATE as an inclusive bound, which re-selected the same page forever
    /// once a full page of matches shared one timestamp (Codex P2,
    /// 2026-12-07): zero new rows per fetch while `canLoadOlder` kept
    /// advertising another page. nil when nothing is loaded.
    private var olderPageCursor: MessageSearch.PageCursor?

    /// Content lineage stamp of the database the CURRENT `results` were
    /// drawn from: the source's lowest ingest-eligible (ROWID, guid) row.
    /// Pages may only be APPENDED while the live source still carries this
    /// anchor — an engine decision (`usingIndex`) can't establish that,
    /// because the mirror can be rebuilt (or the source restored in place)
    /// between pages without flipping any engine or displacement signal
    /// (Codex round 3 #1: 500 old rows + 10 replacement rows in one list).
    /// Appends are cheap-stamped, restarts rare: ordinary growth never
    /// moves the anchor; retention pruning moves it once a purge cycle.
    private struct SourceAnchor: Equatable {
        let rowid: Int64
        let guid: String
    }
    private var resultsSourceAnchor: SourceAnchor?

    /// The live source's anchor right now (µs point lookup), or nil when
    /// there is no database/eligible row.
    private func currentSourceAnchor() -> SourceAnchor? {
        guard let db = database else { return nil }
        return try? db.dbQueue.read { d -> SourceAnchor? in
            guard let row = try Row.fetchOne(d, sql: """
                SELECT ROWID, guid FROM message
                WHERE guid IS NOT NULL AND date IS NOT NULL
                ORDER BY ROWID ASC LIMIT 1
                """),
                let rowid: Int64 = row["ROWID"],
                let guid: String = row["guid"]
            else { return nil }
            return SourceAnchor(rowid: rowid, guid: guid)
        } ?? nil
    }

    /// Continuity of the keyset BOUNDARY row (the row the next page resumes
    /// strictly after). The anchor stamp samples the source's low end; a
    /// restore that happens to preserve it could still splice at the
    /// boundary — so before any append, the boundary row itself must prove
    /// it is still the same message in the live source.
    private enum BoundaryState {
        /// Boundary row exists with the same GUID — safe to append.
        case current
        /// Boundary row vanished or is a different message — restart.
        case diverged
        /// No GUID to compare (GUID-less row on either side) — neither
        /// append nor a restart loop; disarm pagination.
        case unverifiable
    }
    private func boundaryRowState() -> BoundaryState {
        guard let last = results.last?.message, let db = database else {
            return .diverged
        }
        guard let expectedGUID = last.guid else { return .unverifiable }
        let state = try? db.dbQueue.read { d -> BoundaryState in
            guard let sourceGUID = try String.fetchOne(
                d, sql: "SELECT guid FROM message WHERE ROWID = ?",
                arguments: [last.id]
            ) else { return .diverged }
            return sourceGUID == expectedGUID ? .current : .diverged
        }
        return state ?? .diverged
    }

    /// EVERY displayed row must still be present in the live source as the
    /// same message before a page may extend the list. The anchor stamp
    /// and the boundary row are point samples; a rollback restored from a
    /// backup can preserve both while deleting displayed appends and
    /// resurrecting pruned rows — more rows on screen than the source
    /// holds, with pages from two histories. Chunked `(ROWID, guid)`
    /// VALUES join against the message PK: ~500 point lookups per loaded
    /// page, well under a millisecond, paid once per append.
    /// One displayed row's identity AND placement, as the UI shows it.
    /// Verified inside the page-serving snapshot before every append.
    private struct DisplayedRowKey: Sendable {
        let rowid: Int64
        let guid: String?
        let chatRowID: Int64
    }

    /// Whether every displayed row still exists with the same GUID AND is
    /// still a MEMBER of the chat it is displayed under. Existence alone
    /// missed re-homes entirely, and the chat-weighted checksum term has
    /// additive collisions an ordinary pair of re-homes can hit (Codex
    /// round 9: moving 477+480 one way and 478+479 the other preserved the
    /// sum). Runs INSIDE the serving snapshot via the engines' probe —
    /// checked in any later read, two successive renames could sandwich
    /// the page fetch and bless rows labeled from a state that no longer
    /// exists.
    private nonisolated static func displayedRowsCurrent(
        in d: Database,
        expected: [DisplayedRowKey]
    ) -> Bool {
        guard !expected.isEmpty else { return true }
        let chunkSize = 300   // 3 binds per row; stay far below variable limits
        var index = 0
        while index < expected.count {
            let chunk = Array(expected[index ..< min(index + chunkSize, expected.count)])
            index += chunkSize
            let values = Array(repeating: "(?, ?, ?)", count: chunk.count)
                .joined(separator: ",")
            var arguments: [DatabaseValueConvertible?] = []
            arguments.reserveCapacity(chunk.count * 3)
            for key in chunk {
                arguments.append(key.rowid)
                arguments.append(key.guid)
                arguments.append(key.chatRowID)
            }
            // DISTINCT: chat_message_join can carry duplicate join rows —
            // a plain COUNT could let one row's fanout mask another row's
            // absence.
            let matched: Int? = try? Int.fetchOne(d, sql: """
                WITH expected(rowid, guid, chat) AS (VALUES \(values))
                SELECT COUNT(DISTINCT e.rowid) FROM expected e
                JOIN message m ON m.ROWID = e.rowid AND m.guid IS e.guid
                JOIN chat_message_join c
                    ON c.message_id = e.rowid AND c.chat_id = e.chat
                """, arguments: StatementArguments(arguments))
            guard matched == chunk.count else { return false }
        }
        return true
    }

    /// Exact point check of every DISPLAYED chat's group label against the
    /// live `chat.display_name`, inside the SAME snapshot that supplies
    /// the page. This replaced a checksum hash term (any cheap additive
    /// hash has collisions an ordinary rename can hit — 'Old Name' →
    /// 'Old Game'), and it must share the page's snapshot: checked in a
    /// later read, rename A→B→A around the page fetch produced a list
    /// labeled under two names at once (Codex round 9). NULL and '' both
    /// mean "no group name" (1:1 labels come from contacts, not
    /// `display_name`, and are out of scope here).
    private nonisolated static func displayedLabelsCurrent(
        in d: Database,
        expected: [Int64: String]
    ) -> Bool {
        guard !expected.isEmpty else { return true }
        let ids = Array(expected.keys)
        let placeholders = Array(repeating: "?", count: ids.count)
            .joined(separator: ",")
        guard let rows = try? Row.fetchAll(d, sql: """
            SELECT ROWID AS rowid, display_name AS name
            FROM chat WHERE ROWID IN (\(placeholders))
            """, arguments: StatementArguments(ids)) else { return false }
        var live: [Int64: String] = [:]
        for row in rows {
            guard let rowid: Int64 = row["rowid"] else { continue }
            live[rowid] = (row["name"] as String?) ?? ""
        }
        for (chatID, name) in expected {
            // A displayed chat that vanished outright is a bigger change
            // than a rename — same verdict.
            guard live[chatID] == name else { return false }
        }
        return true
    }

    /// Fingerprint of the SOURCE's activity inside the date interval the
    /// loaded pages span. The per-row `(ROWID, guid)` check proves every
    /// displayed row still exists; it cannot see changes to QUERY
    /// MEMBERSHIP in the already-traversed interval — a restore that adds
    /// matches behind an ascending cursor, an Apple edit-window edit that
    /// adds/removes a match on an existing row, or a re-home that moves a
    /// displayed row to another chat (stale label on screen). All three
    /// perturb this checksum (count/row-sum for adds and removes,
    /// `date_edited`/`date_retracted` for edits, chat-weighted row-sum for
    /// re-homes) without decoding a single body. In-place surgery that
    /// forges all five is third-party SQL (class B).
    private struct IntervalChecksum: Equatable {
        var count: Int64 = 0
        var rowSum: Int64 = 0
        var editCount: Int64 = 0
        var editModSum: Int64 = 0
        var editMod2Sum: Int64 = 0
        var retractCount: Int64 = 0
        var retractModSum: Int64 = 0
        var retractMod2Sum: Int64 = 0
        var homeSum: Int64 = 0
        var homeProd: Int64 = 0
        var homeHash: Int64 = 0

        /// Every term is a COUNT/SUM, so checksums over DISJOINT date
        /// ranges add — appends extend the recorded interval by verifying
        /// the old span and adding only the new slice, instead of
        /// re-scanning everything twice.
        static func + (a: IntervalChecksum, b: IntervalChecksum) -> IntervalChecksum {
            IntervalChecksum(
                count: a.count &+ b.count,
                rowSum: a.rowSum &+ b.rowSum,
                editCount: a.editCount &+ b.editCount,
                editModSum: a.editModSum &+ b.editModSum,
                editMod2Sum: a.editMod2Sum &+ b.editMod2Sum,
                retractCount: a.retractCount &+ b.retractCount,
                retractModSum: a.retractModSum &+ b.retractModSum,
                retractMod2Sum: a.retractMod2Sum &+ b.retractMod2Sum,
                homeSum: a.homeSum &+ b.homeSum,
                homeProd: a.homeProd &+ b.homeProd,
                homeHash: a.homeHash &+ b.homeHash
            )
        }
    }
    /// Stamp sums over every row strictly ABOVE a fixed date boundary —
    /// the region pagination never traverses (pages only go OLDER). An
    /// edit can make a row above page one's top NEWLY match the query; it
    /// is invisible to the interval checksum (outside the interval), to
    /// the displayed-row checks (never displayed) and to the keyset cursor
    /// (never resumed past), so the list exhausted one short of the source
    /// (Codex round 11 finding 16). Stamp terms only: ordinary ARRIVALS
    /// above the boundary carry no edit/retract stamp and must not restart
    /// every page.
    private struct AboveIntervalStamps: Equatable {
        var editCount: Int64 = 0
        var editModSum: Int64 = 0
        var editMod2Sum: Int64 = 0
        var retractCount: Int64 = 0
        var retractModSum: Int64 = 0
        var retractMod2Sum: Int64 = 0
    }

    private nonisolated static func aboveIntervalStamps(
        in d: Database,
        aboveRaw: Int64,
        editColumns: (edited: Bool, retracted: Bool)
    ) -> AboveIntervalStamps? {
        let editN = editColumns.edited
            ? "COUNT(CASE WHEN m.date_edited <> 0 THEN 1 END)" : "0"
        let editS = editColumns.edited
            ? stampSumSQL(column: "m.date_edited", modulus: RowDigest.modulus1) : "0"
        let editS2 = editColumns.edited
            ? stampSumSQL(column: "m.date_edited", modulus: RowDigest.modulus2) : "0"
        let retractN = editColumns.retracted
            ? "COUNT(CASE WHEN m.date_retracted <> 0 THEN 1 END)" : "0"
        let retractS = editColumns.retracted
            ? stampSumSQL(column: "m.date_retracted", modulus: RowDigest.modulus1) : "0"
        let retractS2 = editColumns.retracted
            ? stampSumSQL(column: "m.date_retracted", modulus: RowDigest.modulus2) : "0"
        // A legacy seconds row s is above the nano boundary iff s*1e9 >
        // aboveRaw, i.e. s > floor(aboveRaw / 1e9).
        let aboveSec = aboveRaw / 1_000_000_000
        guard let row = try? Row.fetchOne(d, sql: """
            SELECT \(editN)     AS editn,
                   \(editS)     AS editsum,
                   \(editS2)    AS editsum2,
                   \(retractN)  AS retractn,
                   \(retractS)  AS retractsum,
                   \(retractS2) AS retractsum2
            FROM message m
            WHERE (m.date > 1000000000000 AND m.date > ?)
               OR (m.date <= 1000000000000 AND m.date > ?)
            """, arguments: [aboveRaw, aboveSec]) else { return nil }
        return AboveIntervalStamps(
            editCount: (row["editn"] as Int64?) ?? 0,
            editModSum: (row["editsum"] as Int64?) ?? 0,
            editMod2Sum: (row["editsum2"] as Int64?) ?? 0,
            retractCount: (row["retractn"] as Int64?) ?? 0,
            retractModSum: (row["retractsum"] as Int64?) ?? 0,
            retractMod2Sum: (row["retractsum2"] as Int64?) ?? 0
        )
    }

    private struct TraversedInterval: Equatable {
        let loRaw: Int64
        let hiRaw: Int64
        let checksum: IntervalChecksum
        /// FIXED boundary of the above-interval stamp probe: page one's
        /// top. Extensions move `hiRaw`, never this — the capture and
        /// every later recomputation must describe the same region.
        let aboveHiRaw: Int64
        let aboveStamps: AboveIntervalStamps
    }
    private var traversedInterval: TraversedInterval?

    /// Consecutive checksum-triggered restarts. Ordinary growth lands
    /// outside the displayed span and never trips this; a chat ACTIVELY
    /// receiving backdated/edited rows inside the span could otherwise
    /// restart forever — after the bound, stop extending honestly instead.
    private var intervalRestartStreak = 0
    /// Marks the next `search()` as an internal continuity restart (keeps
    /// the streak) rather than a user action (resets it).
    private var intervalRestartIsInternal = false
    /// STICKY until the next user-initiated search: every page of the
    /// current list must serve from the SOURCE engine. Set when a
    /// continuity check caught a change — the mirror may not have
    /// re-ingested it yet (its gates key on ROWID parity, and an edit
    /// changes no ROWID). A one-shot version protected only page one;
    /// page two re-picked the stale mirror and appended the edited-away
    /// row right back (Codex round 8).
    private var requireSourceEngineForList = false
    /// One-shot: after the in-flight `search()` publishes, disarm
    /// pagination regardless of page size. Set by the restart-budget
    /// exhaustion path — the FINAL restart shows current truth, then the
    /// churning span stops advertising more pages instead of freezing
    /// known-stale rows on screen (Codex round 8).
    private var suspendPaginationAfterSearch = false

    /// Whether this source schema carries the edit/retract stamps (older
    /// macOS lacks them). nil = discovery failed (BUSY) — NOT cached, and
    /// the checksum is unavailable rather than silently stamp-blind.
    private var sourceEditColumns: (edited: Bool, retracted: Bool)?
    private nonisolated static func detectEditColumns(
        _ db: ChatDatabase
    ) -> (edited: Bool, retracted: Bool)? {
        try? db.dbQueue.read { d in detectEditColumns(in: d) }
    }

    private nonisolated static func detectEditColumns(
        in d: Database
    ) -> (edited: Bool, retracted: Bool)? {
        guard let cols = try? String.fetchAll(
            d, sql: "SELECT name FROM pragma_table_info('message')"
        ) else { return nil }
        return (cols.contains("date_edited"), cols.contains("date_retracted"))
    }

    /// `SUM` term for one stamp column: hash of `guid#rowid:stamp` under
    /// `modulus`, counted only for rows actually stamped (zero and NULL
    /// both mean "never edited" — and excluding them keeps ordinary
    /// ARRIVALS out of the stamp sums, which the above-interval probe
    /// relies on).
    private nonisolated static func stampSumSQL(column: String, modulus: Int64) -> String {
        let term = RowDigest.term(
            RowDigest.stampInput(guid: "m.guid", rowid: "m.ROWID", stamp: column),
            modulus: modulus
        )
        return "COALESCE(SUM(CASE WHEN \(column) IS NOT NULL AND \(column) <> 0 THEN \(term) END), 0)"
    }

    /// Per-row home term: hash of `guid#rowid@chat` under `modulus`.
    private nonisolated static func homeTermSQL(modulus: Int64) -> String {
        RowDigest.term(
            RowDigest.homeInput(guid: "m.guid", rowid: "m.ROWID", chat: "cmj.chat_id"),
            modulus: modulus
        )
    }

    /// One aggregate scan over [loRaw, hiRaw] (inclusive, Mac-epoch
    /// NANOSECOND wall interval — a seconds-form branch covers legacy rows
    /// whose RAW date is in seconds; a displayed legacy row used to sit
    /// outside the nano-only predicate entirely, Codex round 8). All terms
    /// are additive COUNT/SUMs:
    ///   - count + rowSum: any insert/delete (restores add rows with fresh
    ///     AUTOINCREMENT ROWIDs even at old dates);
    ///   - edit/retract COUNT + modular stamp SUM: any newly stamped row,
    ///     INCLUDING a delayed iCloud edit whose stamp sorts below another
    ///     row's, and a RE-edit within the same second (a seconds-scaled
    ///     sum collided on exactly that — Codex round 8; the mod keeps the
    ///     sum far from Int64 overflow while every nanosecond change
    ///     moves it);
    ///   - homeSum (ROWID × chat) + homeProd (ROWID² × chat): re-homes,
    ///     including pairs of re-homes whose linear ROWID sums cancel.
    /// Group-rename detection is NOT a checksum term: displayed chat
    /// labels are point-checked exactly at append time (same-length
    /// same-first-char renames beat any cheap hash — Codex round 8).
    private nonisolated static func intervalChecksum(
        db: ChatDatabase,
        loRaw: Int64,
        hiRaw: Int64,
        editColumns: (edited: Bool, retracted: Bool)
    ) -> IntervalChecksum? {
        (try? db.dbQueue.read { d in
            intervalChecksum(in: d, loRaw: loRaw, hiRaw: hiRaw, editColumns: editColumns)
        }) ?? nil
    }

    private nonisolated static func intervalChecksum(
        in d: Database,
        loRaw: Int64,
        hiRaw: Int64,
        editColumns: (edited: Bool, retracted: Bool)
    ) -> IntervalChecksum? {
        guard loRaw <= hiRaw else { return IntervalChecksum() }
        // TWO coprime moduli per stamp sum, and every term hashes the stamp
        // TOGETHER WITH its row's identity (`hg_digest(guid#rowid:stamp)`).
        // A plain stamp sum is a MULTISET sum (Codex round 10: two stamps
        // swapped across rows), and the round-11 ROWID × stamp products
        // were bilinear — an A/B/B/A → B/A/A/B stamp restore across four
        // rows cancelled both moduli while an edited-out row stayed
        // displayed to exhaustion (Codex round 11 finding 1). The hash is
        // not a polynomial in anything, so no Messages-shaped redistribution
        // cancels it.
        let editN = editColumns.edited
            ? "COUNT(CASE WHEN m.date_edited <> 0 THEN 1 END)" : "0"
        let editS = editColumns.edited
            ? Self.stampSumSQL(column: "m.date_edited", modulus: RowDigest.modulus1) : "0"
        let editS2 = editColumns.edited
            ? Self.stampSumSQL(column: "m.date_edited", modulus: RowDigest.modulus2) : "0"
        let retractN = editColumns.retracted
            ? "COUNT(CASE WHEN m.date_retracted <> 0 THEN 1 END)" : "0"
        let retractS = editColumns.retracted
            ? Self.stampSumSQL(column: "m.date_retracted", modulus: RowDigest.modulus1) : "0"
        let retractS2 = editColumns.retracted
            ? Self.stampSumSQL(column: "m.date_retracted", modulus: RowDigest.modulus2) : "0"
        // Legacy (pre-10.13) rows store `date` in SECONDS since 2001. A
        // seconds row s belongs to the nano interval iff s*1e9 does, i.e.
        // s ∈ [⌈loRaw/1e9⌉, ⌊hiRaw/1e9⌋] — ceil/floor EXACTLY, so adjacent
        // nano slices map to disjoint seconds ranges and extension stays
        // additive (a padded overlap would double-count a boundary legacy
        // row and fake a restart).
        let loSec = (loRaw + 999_999_999) / 1_000_000_000
        let hiSec = hiRaw / 1_000_000_000
        // homeProd and homeHash hash the full row identity TOGETHER WITH
        // the chat (`hg_digest(guid#rowid@chat)`, two coprime moduli). The
        // predecessors — quadratic-ROWID and GUID-character-digest terms
        // times `chat % 65521` — were polynomial twice over: ROWID
        // arithmetic has Prouhet–Tarry–Escott families at every degree, a
        // single varying GUID character is linear in any unicode() digest,
        // and chats 65521 apart reduced to the SAME chat factor, making a
        // re-home between them term-invisible even with random 36-character
        // UUIDs (Codex round 11 finding 13). The hash leaves nothing to
        // cancel: chat IDs are hashed as text, and uncorrelated digests
        // mean no family of ordinary re-homes sums to zero.
        guard let row = try? Row.fetchOne(d, sql: """
            SELECT COUNT(*)                        AS n,
                   COALESCE(SUM(m.ROWID), 0)       AS rowsum,
                   \(editN)                        AS editn,
                   \(editS)                        AS editsum,
                   \(editS2)                       AS editsum2,
                   \(retractN)                     AS retractn,
                   \(retractS)                     AS retractsum,
                   \(retractS2)                    AS retractsum2,
                   COALESCE(SUM(m.ROWID * COALESCE(cmj.chat_id, 0)), 0)
                                                   AS homesum,
                   COALESCE(SUM(\(Self.homeTermSQL(modulus: RowDigest.modulus2))), 0)
                                                   AS homeprod,
                   COALESCE(SUM(\(Self.homeTermSQL(modulus: RowDigest.modulus1))), 0)
                                                   AS homehash
            FROM message m
            LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            WHERE (m.date > 1000000000000 AND m.date >= ? AND m.date <= ?)
               OR (m.date <= 1000000000000 AND m.date >= ? AND m.date <= ?)
            """, arguments: [loRaw, hiRaw, loSec, hiSec]) else { return nil }
        return IntervalChecksum(
            count: (row["n"] as Int64?) ?? 0,
            rowSum: (row["rowsum"] as Int64?) ?? 0,
            editCount: (row["editn"] as Int64?) ?? 0,
            editModSum: (row["editsum"] as Int64?) ?? 0,
            editMod2Sum: (row["editsum2"] as Int64?) ?? 0,
            retractCount: (row["retractn"] as Int64?) ?? 0,
            retractModSum: (row["retractsum"] as Int64?) ?? 0,
            retractMod2Sum: (row["retractsum2"] as Int64?) ?? 0,
            homeSum: (row["homesum"] as Int64?) ?? 0,
            homeProd: (row["homeprod"] as Int64?) ?? 0,
            homeHash: (row["homehash"] as Int64?) ?? 0
        )
    }

    /// 2 ms of slack absorbs Date↔raw Double rounding (≤ ~128 ns at the
    /// current epoch) without swallowing fresh arrivals timestamped just
    /// past the displayed endpoint — a 2 s pad let six ordinary new
    /// messages stall pagination in a restart loop (Codex round 7).
    private nonisolated static let intervalPadNanoseconds: Int64 = 2_000_000

    private nonisolated static func intervalBounds(
        of results: [MessageSearch.Result]
    ) -> (loRaw: Int64, hiRaw: Int64)? {
        guard let first = results.first?.message.date else { return nil }
        var lo = first, hi = first
        for r in results {
            let d = r.message.date
            if d < lo { lo = d }
            if d > hi { hi = d }
        }
        return (
            MessageDate.nanosecondsSinceMacEpoch(from: lo) - intervalPadNanoseconds,
            MessageDate.nanosecondsSinceMacEpoch(from: hi) + intervalPadNanoseconds
        )
    }

    /// Bounds from RAW engine dates (the in-snapshot probe hands us the
    /// candidate rows' `m.date` values directly). Legacy seconds-form
    /// values are normalized to the nanosecond wall scale the interval
    /// lives on; the checksum's own seconds branch maps them back.
    private nonisolated static func intervalBounds(
        ofRawDates dates: [Int64]
    ) -> (loRaw: Int64, hiRaw: Int64)? {
        var lo = Int64.max
        var hi = Int64.min
        for raw in dates {
            let ns = raw <= 1_000_000_000_000 ? raw &* 1_000_000_000 : raw
            if ns < lo { lo = ns }
            if ns > hi { hi = ns }
        }
        guard lo <= hi else { return nil }
        return (lo - intervalPadNanoseconds, hi + intervalPadNanoseconds)
    }

    /// Stamp the interval the current `results` span. Runs its scan OFF
    /// the main actor — a deep multi-page span can cover most of the
    /// database (~400 ms at 500k rows), which must not block the UI.
    private func recordTraversedInterval() async {
        guard let db = database, let bounds = Self.intervalBounds(of: results) else {
            traversedInterval = nil
            resultsChatScope = nil
            return
        }
        let cols = sourceEditColumns ?? Self.detectEditColumns(db)
        sourceEditColumns = cols
        guard let cols else {
            traversedInterval = nil
            resultsChatScope = nil
            return
        }
        let myGen = searchGeneration
        let stamped = await Task.detached(priority: .userInitiated) {
            (try? db.dbQueue.read { d -> TraversedInterval? in
                guard let sum = Self.intervalChecksum(
                    in: d, loRaw: bounds.loRaw, hiRaw: bounds.hiRaw,
                    editColumns: cols
                ), let above = Self.aboveIntervalStamps(
                    in: d, aboveRaw: bounds.hiRaw, editColumns: cols
                ) else { return nil }
                return TraversedInterval(
                    loRaw: bounds.loRaw, hiRaw: bounds.hiRaw, checksum: sum,
                    aboveHiRaw: bounds.hiRaw, aboveStamps: above
                )
            }) ?? nil
        }.value
        guard searchGeneration == myGen else { return }
        traversedInterval = stamped
    }

    /// The append-time interval work, done inside the page-fetch detached
    /// task: verify the recorded span, then compute the page's delta
    /// slices so the extended baseline is ADDITIVE (one big scan + tiny
    /// deltas, not two big scans).
    private enum IntervalVerdict {
        case current(extended: TraversedInterval?)
        case changed
        case unverifiable
    }
    private nonisolated static func verifyAndExtendInterval(
        in d: Database,
        recorded: TraversedInterval?,
        candidateRawDates: [Int64],
        editColumns: (edited: Bool, retracted: Bool)?
    ) -> IntervalVerdict {
        guard let editColumns else { return .unverifiable }
        guard let recorded else {
            // No baseline (its record-time read failed): the gap since is
            // unprovable — restart if a baseline is obtainable now, disarm
            // otherwise.
            return .changed
        }
        guard let now = intervalChecksum(
            in: d, loRaw: recorded.loRaw, hiRaw: recorded.hiRaw,
            editColumns: editColumns
        ) else { return .unverifiable }
        guard now == recorded.checksum else { return .changed }
        // The region ABOVE page one's top, same snapshot: an edit there can
        // pull a never-traversed row into the query where no cursor will
        // ever visit it (Codex round 11 finding 16). Stamp terms only, so
        // ordinary arrivals stay invisible; the boundary is FIXED at its
        // capture-time value even when ascending pagination extends hiRaw.
        guard let aboveNow = aboveIntervalStamps(
            in: d, aboveRaw: recorded.aboveHiRaw, editColumns: editColumns
        ) else { return .unverifiable }
        guard aboveNow == recorded.aboveStamps else { return .changed }
        // Verified. Extend by the page's protrusion beyond the recorded
        // span (disjoint slices; checksums add). Candidate dates bound a
        // SUPERSET of the refined page — a wider verified span is strictly
        // stricter, never admits more.
        guard let pageBounds = intervalBounds(ofRawDates: candidateRawDates) else {
            return .current(extended: recorded)
        }
        var total = now
        let newLo = min(recorded.loRaw, pageBounds.loRaw)
        let newHi = max(recorded.hiRaw, pageBounds.hiRaw)
        if newLo < recorded.loRaw {
            guard let slice = intervalChecksum(
                in: d, loRaw: newLo, hiRaw: recorded.loRaw - 1,
                editColumns: editColumns
            ) else { return .current(extended: nil) }
            total = total + slice
        }
        if newHi > recorded.hiRaw {
            guard let slice = intervalChecksum(
                in: d, loRaw: recorded.hiRaw + 1, hiRaw: newHi,
                editColumns: editColumns
            ) else { return .current(extended: nil) }
            total = total + slice
        }
        return .current(extended: TraversedInterval(
            loRaw: newLo, hiRaw: newHi, checksum: total,
            aboveHiRaw: recorded.aboveHiRaw, aboveStamps: recorded.aboveStamps
        ))
    }

    /// Shared continuity-restart path for a DETECTED CHANGE mid-pagination
    /// (interval checksum, label point check). Restarts from page one on
    /// SOURCE truth — sticky for every page of the restarted list, because
    /// the change the check caught (an edit, say) moves no ROWID and the
    /// mirror's parity gates can still read `.ready` while its bodies
    /// predate it. Bounded: sustained writes inside the displayed span
    /// must not loop forever, so past the budget the restart is FINAL —
    /// it still refreshes to current truth (freezing the known-stale list
    /// on screen kept an edited-away hit visible indefinitely, Codex
    /// round 8) but pagination stays down until the user searches again.
    private func continuityRestart() async {
        intervalRestartStreak += 1
        intervalRestartIsInternal = true
        requireSourceEngineForList = true
        if intervalRestartStreak > 3 {
            suspendPaginationAfterSearch = true
        }
        await search()
    }

    /// Fetch the next (older) page of the CURRENT query and append it.
    ///
    /// Strict keyset pagination: the engine resumes STRICTLY after
    /// `olderPageCursor` in the active sort direction — ties at the
    /// boundary timestamp are broken by ROWID inside the SQL, so every
    /// page makes progress even through a run of equal-timestamp rows.
    /// The user's own date filter passes through unchanged. Each page pays
    /// the same capped cost as a live search — everything is reachable
    /// without any single scan ambushing the UI.
    public func loadOlderResults() async {
        // Re-sync with the on-disk database BEFORE anything else. The
        // loaded pages belong to the handle that produced them; if the
        // file was replaced, they cannot be EXTENDED — the keyset boundary
        // and the ROWID dedupe below would splice two databases into one
        // list. Restart the query from page one on the fresh handle.
        if reopenIfDisplaced() == .reopened {
            // The restart after a mid-list file replacement is the view
            // model's own, not a user decision — and a replacement is FIRST
            // EVIDENCE of divergence, exactly what the source pin exists
            // for. A plain internal search here neither pinned nor counted,
            // so a replacement with no PRIOR continuity restart rebuilt the
            // mirror and then served every later page from it while a
            // post-rebuild edit stayed invisible to exhaustion (Codex
            // round 11 finding 15). Route through the budgeted restart:
            // pin + streak + internal flag.
            await continuityRestart()
            return
        }
        guard canLoadOlder, !isLoadingOlder, !isSearching,
              let cursor = olderPageCursor,
              let instrEngine else { return }
        isLoadingOlder = true
        defer { isLoadingOlder = false }

        let myGen = searchGeneration
        let phrase = query
        let person = selectedContact
        let caseSensitive = self.caseSensitive
        let order: MessageSearch.SortOrder = sortDescending ? .descending : .ascending
        let range = dateRange

        // Never reuse page one's engine decision (Codex review of the
        // source-fingerprint fix): the mirror can go stale BETWEEN pages,
        // and a reused `usingIndex` would join old mirror bodies to current
        // chat membership without consulting the verifier. Re-run the same
        // freshness + identity gate `search()` uses. `behind`/`missing` are
        // benign (new rows arrived; same database) — engine parity makes an
        // INSTR continuation content-identical there. `stale` means the
        // SOURCE CONTENT changed in place (restore without a file swap):
        // the loaded pages describe a database that no longer exists, so
        // restart from page one rather than extend them.
        let useFTS: Bool
        if requireSourceEngineForList {
            // A continuity check already caught the mirror lagging a
            // change for THIS list — every further page stays on source
            // truth (a one-shot flag protected only page one; page two
            // re-picked the mirror and appended the stale row back).
            useFTS = false
        } else if let store = indexStore, let chatDB = database {
            switch (try? store.freshness(against: chatDB)) ?? .missing {
            case .ready:
                useFTS = true
            case .stale:
                if usingIndex {
                    // Mirror-sourced pages over a source that changed in
                    // place: restart — through the BUDGETED path, because
                    // `.stale` is first evidence of divergence and the
                    // restarted list must pin to source; a plain restart
                    // re-picked the mirror the moment a rebuild flipped
                    // freshness back to `.ready`, while a post-rebuild
                    // edit was invisible to it (Codex round 11 finding
                    // 15). (INSTR-sourced pages stay extendable — they are
                    // consistent with this handle regardless of mirror
                    // health, and a stale mirror can take minutes to
                    // rebuild; restarting every page would break the
                    // infinite scroll for that whole window.)
                    await continuityRestart()
                    return
                }
                useFTS = false
            case .behind, .missing:
                useFTS = false
            }
        } else {
            useFTS = false
        }
        usingIndex = useFTS
        let fts = ftsEngine
        // Interval work rides in the detached task: a deep span's scan can
        // take hundreds of milliseconds and must not block the main actor.
        let recordedInterval = traversedInterval
        let knownEditColumns = sourceEditColumns
        // Expectations about what is ON SCREEN, captured before the fetch
        // and verified INSIDE the page's serving snapshot: row identity,
        // the chat each row is displayed under, and each displayed chat's
        // label. Verified in any later read, a pair of writes could
        // sandwich the page fetch (rename A→B→A blessed a page labeled
        // under B — Codex round 9).
        let expectedRows = results.map {
            DisplayedRowKey(
                rowid: $0.message.id,
                guid: $0.message.guid,
                chatRowID: $0.message.chatRowID
            )
        }
        var expectedLabelMap: [Int64: String] = [:]
        for r in results where expectedLabelMap[r.message.chatRowID] == nil {
            expectedLabelMap[r.message.chatRowID] = r.message.chatDisplayName ?? ""
        }
        let expectedLabels = expectedLabelMap
        let expectedChatScope = resultsChatScope
        let contactsForScope = resolvedContacts
        struct PageOutcome: Sendable {
            let page: [MessageSearch.Result]
            let verdict: IntervalVerdict
            let detectedColumns: (edited: Bool, retracted: Bool)?
            let displayedCurrent: Bool
            let labelsCurrent: Bool
            let chatScopeCurrent: Bool
        }
        let pageTask = Task.detached(priority: .userInitiated) {
            do {
                // Verify + extend INSIDE the engine's serving snapshot:
                // the verdict is then about exactly the data the page rows
                // came from. Out-of-snapshot verification left a gap a
                // concurrent edit could hide in — Codex round 8 landed one
                // between the page read and the checksum read, and the
                // stale page survived to exhaustion. (If the engine
                // returns without serving — empty parse, zero candidates —
                // the probe never runs and the verdict stays unverifiable,
                // which disarms instead of extending.)
                var verdict: IntervalVerdict = .unverifiable
                var displayedCurrent = false
                var labelsCurrent = false
                var chatScopeCurrent = false
                var cols = knownEditColumns
                let probe: (Database, [Int64]) throws -> Void = { d, dates in
                    let detected = cols ?? Self.detectEditColumns(in: d)
                    cols = detected
                    verdict = Self.verifyAndExtendInterval(
                        in: d, recorded: recordedInterval,
                        candidateRawDates: dates, editColumns: detected
                    )
                    displayedCurrent = Self.displayedRowsCurrent(
                        in: d, expected: expectedRows
                    )
                    labelsCurrent = Self.displayedLabelsCurrent(
                        in: d, expected: expectedLabels
                    )
                    // Query-SCOPE membership, in the same snapshot: a
                    // rename can pull a previously unseen chat into a
                    // name-scoped query without touching one row,
                    // checksum, or displayed label — and its matches
                    // behind the cursor would be unreachable forever
                    // (Codex round 10).
                    let scopeNow = (try? MessageSearch.chatScopeChatIDs(
                        phrase: phrase, contacts: contactsForScope,
                        now: Date(), in: d
                    )) ?? nil
                    chatScopeCurrent = scopeNow == expectedChatScope
                }
                let res: [MessageSearch.Result]
                if useFTS, let fts {
                    res = try fts.search(
                        phrase: phrase, person: person, dateRange: range,
                        limit: Self.liveResultCap, caseSensitive: caseSensitive,
                        order: order, after: cursor, inSnapshot: probe
                    )
                } else {
                    res = try instrEngine.search(
                        phrase: phrase, person: person, dateRange: range,
                        limit: Self.liveResultCap, caseSensitive: caseSensitive,
                        order: order, after: cursor, inSnapshot: probe
                    )
                }
                return Result<PageOutcome, Error>.success(PageOutcome(
                    page: res, verdict: verdict, detectedColumns: cols,
                    displayedCurrent: displayedCurrent,
                    labelsCurrent: labelsCurrent,
                    chatScopeCurrent: chatScopeCurrent
                ))
            } catch {
                return .failure(error)
            }
        }
        let outcome = await pageTask.value

        // The query changed while we were paging — drop the stale page.
        guard searchGeneration == myGen else { return }
        switch outcome {
        case .success(let pageOutcome):
            let page = pageOutcome.page
            if sourceEditColumns == nil {
                sourceEditColumns = pageOutcome.detectedColumns
            }
            // LINEAGE check, after the fetch and immediately before the
            // append: the page may only extend `results` if the live source
            // still carries the anchor the results were drawn from. The
            // in-page engine can fall back internally (its own gate), and
            // the mirror can be rebuilt between pages — both leave every
            // engine-level signal green while the fetched rows describe a
            // DIFFERENT database than the rows on screen. Splicing is the
            // one failure no lower layer can see; restart instead.
            guard resultsSourceAnchor != nil,
                  currentSourceAnchor() == resultsSourceAnchor else {
                // Budgeted restart: establishes the source-engine pin,
                // counts the streak, keeps the internal flag. A plain
                // internal search here neither pinned nor counted, so a
                // first-evidence divergence could restart onto the SAME
                // stale `.ready` mirror and loop without a budget (Codex
                // rounds 9 + 10).
                await continuityRestart()
                return
            }
            // And the BOUNDARY row itself (the anchor is a low-end sample;
            // a restore can preserve it while replacing the middle): the
            // row the cursor resumes after must still be the same message.
            switch boundaryRowState() {
            case .current:
                break
            case .diverged:
                await continuityRestart()
                return
            case .unverifiable:
                // A GUID-less boundary can neither prove continuity nor
                // justify a restart loop — stop paging here.
                canLoadOlder = false
                return
            }
            // Point samples passed — now the WHOLE displayed list, verified
            // INSIDE the page's serving snapshot: every displayed row must
            // still exist with its GUID AND still belong to the chat it is
            // shown under. A restore can preserve anchor and boundary while
            // deleting displayed rows; a re-home changes no row identity
            // but every affected row's chat on screen is now wrong.
            guard pageOutcome.displayedCurrent else {
                await continuityRestart()
                return
            }
            // Labels too: a group rename changes no row identity, but
            // every displayed row of that chat now carries a stale name.
            // Exact point check in the same snapshot — restart through the
            // budgeted continuity path (it is a detected CHANGE, not a
            // restore).
            guard pageOutcome.labelsCurrent else {
                await continuityRestart()
                return
            }
            // Scope membership: the set of chats a name-scoped query
            // matches must be the same set the list was built under —
            // verified in the page's snapshot (see the probe).
            guard pageOutcome.chatScopeCurrent else {
                await continuityRestart()
                return
            }
            // Existence of every displayed row is necessary, not
            // sufficient: query MEMBERSHIP in the traversed interval can
            // change while every (ROWID, guid) survives — a restore adds
            // matches behind an ascending cursor, an edit flips a row in or
            // out of the query, a re-home leaves a stale chat label on
            // screen, a group rename strands old labels. The interval
            // checksum (verified inside the page task) sees all of those.
            let extendedInterval: TraversedInterval?
            switch pageOutcome.verdict {
            case .current(let extended):
                extendedInterval = extended
            case .changed:
                if traversedInterval == nil {
                    // The baseline itself was missing — obtain one now so
                    // the restarted query is verifiable; if even that
                    // fails, stop extending instead of looping.
                    await recordTraversedInterval()
                    if traversedInterval == nil {
                        canLoadOlder = false
                        return
                    }
                }
                await continuityRestart()
                return
            case .unverifiable:
                // Can't prove the interval either way (checksum read kept
                // failing) — don't extend, don't loop restarts.
                canLoadOlder = false
                return
            }
            // The strict cursor can't re-serve earlier pages' rows, but a
            // message joined to TWO chat rows (re-homed groups) can still
            // appear twice — dedupe by ROWID across and within pages.
            var seen = Set(results.map(\.message.id))
            var fresh: [MessageSearch.Result] = []
            fresh.reserveCapacity(page.count)
            for r in page where seen.insert(r.message.id).inserted {
                fresh.append(r)
            }
            results.append(contentsOf: fresh)
            // Adopt the additively-extended interval (nil = a delta read
            // failed; the next append re-baselines or restarts).
            traversedInterval = extendedInterval
            intervalRestartStreak = 0
            // Advance to the furthest row the ENGINE returned — even one
            // the dedupe dropped — so the next page never rescans this one.
            if let next = page.last?.pageCursor { olderPageCursor = next }
            // More below only when this page was full AND actually
            // advanced: a page that returned nothing new (or rows we can't
            // resume after) must never advertise another page — that's
            // exactly the infinite no-progress loop this cursor fixes.
            canLoadOlder = page.count >= Self.liveResultCap
                && !fresh.isEmpty
                && page.last?.pageCursor != nil
        case .failure(let err):
            if err is CancellationError { return }
            canLoadOlder = false
        }
    }

    // MARK: - Indexing progress type

    public struct IndexingProgress: Sendable, Equatable {
        public let indexed: Int64
        public let total: Int64?
        public let isFullIndex: Bool
        public init(indexed: Int64, total: Int64?, isFullIndex: Bool) {
            self.indexed = indexed
            self.total = total
            self.isFullIndex = isFullIndex
        }
    }

    /// Resolved contacts. Stashed so `retryOpenIfNeeded()` and
    /// `adoptOpenDatabase` can rebuild engines without re-resolving
    /// (cheap but not free — ~50 ms on the user's AddressBook).
    private let resolvedContacts: ResolvedContacts

    /// Take a chat.db handle that ANOTHER viewmodel already opened
    /// successfully (typically `DashboardViewModel`'s, which opens lazily
    /// on `.onAppear` and therefore wins races against init-time opens
    /// that fire before TCC settles). Bypasses the
    /// `retryOpenIfNeeded` ceremony — the caller has already proven the
    /// DB opens in this process, so we just need to attach.
    ///
    /// Idempotent: if we already have a database, this is a no-op (we
    /// don't clobber a working state with someone else's handle, just to
    /// avoid two handles to the same file).
    ///
    /// This is the user-suggested fix for the "NL bar stuck on Grant FDA
    /// even though dashboard stats load" bug — the dashboard's check IS
    /// the signal we should use, so just share its working handle.
    /// Reopen the chat.db handle (and the engines bound to it) when the
    /// on-disk file no longer IS the file this handle opened — a restore
    /// from backup renames a different database over the path, and the old
    /// handle would otherwise keep serving the unlinked file forever:
    /// search results frozen at pre-restore state, and the index's identity
    /// check comparing the mirror against the stale handle instead of the
    /// real database (the sync loop, which opens by PATH, meanwhile
    /// rebuilds the mirror from the NEW file — so the stale handle also
    /// pins every query onto the INSTR fallback). Cheap when nothing
    /// changed: one stat.
    ///
    /// Outcome of a displacement check — the three states need DIFFERENT
    /// caller behavior (Codex round 3): `.current` keeps caches, `.reopened`
    /// invalidates them, `.unavailable` (file gone, reopen impossible) must
    /// not be mistaken for "unchanged" — the NL getters refuse their cached
    /// agent rather than serve a handle whose file no longer exists.
    public enum ReopenOutcome {
        /// The open handle still matches the file on disk (or there is no
        /// handle to check). Nothing changed.
        case current
        /// The file was replaced; the handle and engines were rebuilt.
        case reopened
        /// The file is GONE from the path and could not be reopened. The
        /// old handle remains installed (stale-but-working beats dead for
        /// the keyword path, whose UI has no not-ready state mid-type; the
        /// mirror stays refused by the identity gates either way), but
        /// callers WITH a refusal affordance should refuse.
        case unavailable
    }

    /// Callers caching engine references (the NL agent's tools) must
    /// rebuild them on `.reopened` and refuse on `.unavailable`.
    @discardableResult
    public func reopenIfDisplaced() -> ReopenOutcome {
        guard let current = database, current.isDisplaced() else { return .current }
        guard let fresh = try? ChatDatabase(url: current.url) else {
            return .unavailable
        }
        nlBarLogger.notice("reopenIfDisplaced: chat.db replaced on disk — reopening handle + engines")
        // Invalidate ALL in-flight work AND published state from the old
        // handle: a search mid-hydration on the dead database must neither
        // publish its results (generation bump) nor keep burning CPU
        // (cancel), a stranded `isSearching` spinner must settle, and the
        // loaded pages are old-handle data — clear them and disarm the
        // infinite scroll so pagination can't splice replacement rows onto
        // them. Callers repopulate: `search()` reopens before running,
        // `loadOlderResults` restarts via `search()`, and an NL-triggered
        // reopen leaves an empty keyword list that the next keystroke or
        // submit refills.
        searchGeneration += 1
        activeSearchTask?.cancel()
        isSearching = false
        results = []
        resultsSourceAnchor = nil
        canLoadOlder = false
        olderPageCursor = nil
        traversedInterval = nil
        resultsChatScope = nil
        sourceEditColumns = nil
        // The source-engine pin and restart streak SURVIVE the reopen: a
        // file replacement is the view model's own evidence of divergence,
        // not a user decision to trust the mirror again. Clearing them here
        // let a replaced-and-rebuilt mirror be re-picked for page two while
        // a post-rebuild edit was still invisible to it — only a USER
        // search re-evaluates (Codex round 10). `requestRebuild()` below
        // protects page one; the pin protects every page after.
        intervalRestartIsInternal = false
        suspendPaginationAfterSearch = false
        self.instrEngine = MessageSearch(database: fresh, contacts: resolvedContacts)
        if let store = indexStore {
            self.ftsEngine = FTSSearcher(store: store, chatDB: fresh, contacts: resolvedContacts)
            // Any cached identity verdict was computed against the old
            // handle; drop it so the next gate verifies the real file.
            store.invalidateSourceVerification()
            // A whole-file replacement can restore a backup whose content
            // fingerprint PASSES (same endpoints, same max) while an
            // interior same-GUID body differs — invisible to sampling, and
            // rows below the checkpoint never re-ingest. The file identity
            // change is hard evidence of provenance change: request a full
            // rebuild. The request is never lost (in-memory shadow survives
            // a failed disk write) and takes effect at SERVING time —
            // freshness reports .stale while it is pending, so searches run
            // INSTR immediately instead of waiting for the sync tick.
            store.requestRebuild()
        }
        if let chats = try? ChatListing.allChats(database: fresh, contacts: resolvedContacts) {
            self.allChats = chats
        }
        self.database = fresh
        return .reopened
    }

    public func adoptOpenDatabase(_ db: ChatDatabase) {
        if database != nil {
            nlBarLogger.debug("adoptOpenDatabase: already have a database, ignoring")
            return
        }
        nlBarLogger.info("adoptOpenDatabase: attaching pre-opened ChatDatabase from caller")
        self.instrEngine = MessageSearch(database: db, contacts: resolvedContacts)
        self.setupError = nil
        if let chats = try? ChatListing.allChats(database: db, contacts: resolvedContacts) {
            self.allChats = chats
        }
        // Write `database` LAST — that's the observable other views
        // condition on; everything else should be ready when the
        // observation fires.
        self.database = db
        // Same FTS5 backfill as `retryOpenIfNeeded`'s success path so
        // post-attach searches use the fast index instead of INSTR.
        let isUnderTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["XCInjectBundleInto"] != nil
        if !isUnderTest, indexStore == nil, ftsEngine == nil {
            Task { [weak self] in
                await self?.bootstrapIndexAfterRetry(chatDB: db)
            }
        }
    }

    /// TEST SEAM — force-attach a fixture ChatDatabase, REPLACING whatever
    /// `init()` opened (on a dev machine with FDA, init succeeds against
    /// the real chat.db, so the idempotent `adoptOpenDatabase` would
    /// silently keep the real DB and the test would assert against the
    /// user's actual messages). Internal on purpose: only `@testable`
    /// imports can reach it; the app surface keeps the idempotent path.
    /// Clears any index engine so searches deterministically take the
    /// INSTR path against the fixture.
    func attachDatabaseForTesting(_ db: ChatDatabase) {
        self.instrEngine = MessageSearch(database: db, contacts: resolvedContacts)
        self.ftsEngine = nil
        self.indexStore = nil
        self.setupError = nil
        self.database = db
    }

    /// Same seam with an FTS mirror attached, for continuity tests that
    /// need BOTH engines live (sticky source-engine behavior, mirror-lag
    /// serving).
    func attachDatabaseForTesting(_ db: ChatDatabase, store: IndexStore) {
        self.instrEngine = MessageSearch(database: db, contacts: resolvedContacts)
        self.indexStore = store
        self.ftsEngine = FTSSearcher(store: store, chatDB: db, contacts: resolvedContacts)
        self.setupError = nil
        self.database = db
    }

    public init() {
        let contacts = ContactResolver.resolve()
        self.resolvedContacts = contacts
        self.allContacts = contacts.allContacts

        // chat.db open — required for ANY search to work.
        let chatDB: ChatDatabase?
        do {
            let db = try ChatDatabase()
            chatDB = db
            self.database = db
            self.instrEngine = MessageSearch(database: db, contacts: contacts)
        } catch let err as ChatDatabase.OpenError {
            self.setupError = String(describing: err)
            chatDB = nil
        } catch {
            self.setupError = "Failed to open chat.db: \(error)"
            chatDB = nil
        }

        // Chats enumeration (non-fatal).
        if let db = chatDB,
           let chats = try? ChatListing.allChats(database: db, contacts: contacts) {
            self.allChats = chats
        }

        // Index file — best-effort. Failure here is silent; we just stay on
        // the INSTR path.
        //
        // We skip the auto-indexer in test contexts. xctest sets
        // `XCTestConfigurationFilePath` in the test host's environment; under
        // that signal we never spin up a background polling task. Tests that
        // exercise the index code path build their own IndexStore + Builder
        // directly and don't go through this constructor.
        let isUnderTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["XCInjectBundleInto"] != nil

        if let chatDB, !isUnderTest {
            do {
                let store = try IndexStore()
                self.indexStore = store
                self.ftsEngine = FTSSearcher(store: store, chatDB: chatDB, contacts: contacts)
                let sync = IndexSync(store: store, chatDBURL: chatDB.url)
                self.indexSync = sync

                // Kick off the appropriate first-launch action based on
                // freshness. We do this in a Task so init returns promptly.
                Task { [weak self] in
                    await self?.bootstrapIndexIfNeeded(store: store, chatDB: chatDB)
                    await sync.start()
                }
            } catch {
                // Index file unavailable — log + stay on INSTR path.
                #if DEBUG
                print("IndexStore open failed: \(error)")
                #endif
            }
        }
    }

    // MARK: - Recovery from initially-denied FDA

    /// Retry opening chat.db if the init-time open failed (e.g. FDA was
    /// denied at process start; user granted it WHILE the app was
    /// running). Idempotent — no-op if `database` is already non-nil.
    ///
    /// Why this exists: each ChatDatabase instance lives in its own
    /// SQLite handle; the process-wide TCC grant changes don't
    /// retroactively rescue an already-stored nil. Without a retry path
    /// the user has to ⌘Q + relaunch the app to recover, which they
    /// already do via the Relaunch button — BUT in practice
    /// rebuild-and-launch sequences race the grant evaluation: the
    /// AppDelegate's SearchViewModel is constructed before TCC settles,
    /// the dashboard's DashboardViewModel is constructed later (on
    /// `.onAppear`) and lands on the good side. This made the dashboard
    /// stats populate while the NL bar's placeholder kept claiming "no
    /// FDA". Calling this on `nlAgent` access fixes that disconnect.
    ///
    /// Returns true iff the database is now available (either because it
    /// already was, or because the retry succeeded).
    @discardableResult
    public func retryOpenIfNeeded(url: URL = ChatDatabase.defaultURL) -> Bool {
        if database != nil {
            nlBarLogger.debug("retryOpenIfNeeded: db already open, no-op")
            return true
        }
        nlBarLogger.info("retryOpenIfNeeded: attempting fresh ChatDatabase open at \(url.path, privacy: .public)")
        do {
            let db = try ChatDatabase(url: url)
            // Order of writes matters for SwiftUI observation: we set
            // `database` LAST so any observer waiting on the nil → non-nil
            // transition sees the engines + chats already populated when
            // it re-renders. (Observable batches notifications per
            // microtask, but defensive ordering is still cleaner.)
            self.instrEngine = MessageSearch(database: db, contacts: resolvedContacts)
            // Now that the DB is open, clear the setup error so any UI
            // bound to it stops showing the "Can't open Messages" panel.
            self.setupError = nil
            // Best-effort: also surface the chats list so autocomplete
            // (which depends on `allChats`) works for NL/keyword queries.
            if let chats = try? ChatListing.allChats(database: db, contacts: resolvedContacts) {
                self.allChats = chats
            }
            self.database = db
            nlBarLogger.info("retryOpenIfNeeded: SUCCESS — db opened, instrEngine built")
            // Kick the FTS5 index up as well so post-retry searches can
            // still benefit from the fast path. Fire-and-forget Task: the
            // index bootstrap runs on a background queue and won't block
            // the dashboard's first paint. We DO skip this when under
            // XCTest to match init's behavior.
            let isUnderTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                || ProcessInfo.processInfo.environment["XCInjectBundleInto"] != nil
            if !isUnderTest, indexStore == nil, ftsEngine == nil {
                Task { [weak self] in
                    await self?.bootstrapIndexAfterRetry(chatDB: db)
                }
            }
            return true
        } catch let err as ChatDatabase.OpenError {
            self.setupError = String(describing: err)
            nlBarLogger.error("retryOpenIfNeeded: FAILED — \(String(describing: err), privacy: .public)")
            return false
        } catch {
            self.setupError = "Failed to open chat.db: \(error)"
            nlBarLogger.error("retryOpenIfNeeded: FAILED — \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// Same pipeline as init's index setup, but invoked after a successful
    /// `retryOpenIfNeeded`. Defensive: any throw is swallowed (we already
    /// have INSTR search working; FTS5 is purely a perf upgrade).
    private func bootstrapIndexAfterRetry(chatDB: ChatDatabase) async {
        do {
            let store = try IndexStore()
            self.indexStore = store
            self.ftsEngine = FTSSearcher(store: store, chatDB: chatDB, contacts: resolvedContacts)
            let sync = IndexSync(store: store, chatDBURL: chatDB.url)
            self.indexSync = sync
            await bootstrapIndexIfNeeded(store: store, chatDB: chatDB)
            await sync.start()
            nlBarLogger.info("retryOpenIfNeeded: FTS5 bootstrap complete (post-retry path)")
        } catch {
            nlBarLogger.error("retryOpenIfNeeded: FTS5 bootstrap failed — \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Index bootstrap

    /// Decide whether we need a full index, a catch-up, or nothing — and run
    /// it in the background. Updates `indexingProgress` as work proceeds so
    /// the UI banner can render.
    private func bootstrapIndexIfNeeded(store: IndexStore, chatDB: ChatDatabase) async {
        let freshness: IndexStore.Freshness
        do {
            freshness = try store.freshness(against: chatDB)
        } catch {
            #if DEBUG
            print("Freshness check failed: \(error)")
            #endif
            return
        }

        switch freshness {
        case .ready:
            return    // Nothing to do.

        case .behind(let n):
            // Already-built index, just needs catch-up. The sync loop will
            // pick this up next tick (within 5s); we don't show progress for
            // small catch-ups (<5000 rows) so we don't flash a banner for
            // routine sync.
            if n >= 5000 {
                self.indexingProgress = IndexingProgress(
                    indexed: 0, total: n, isFullIndex: false
                )
                await runCatchUp(store: store, chatDB: chatDB)
            }

        case .missing:
            // First launch (or schema bump deleted the file). Run the full
            // index in the background; INSTR keeps search alive in the
            // meantime.
            self.indexingProgress = IndexingProgress(
                indexed: 0, total: nil, isFullIndex: true
            )
            await runFullIndex(store: store, chatDB: chatDB)

        case .stale:
            // The mirror was built from a different chat.db than the one now
            // live (restored backup / rollback). Its rows must not be served;
            // rebuild from scratch, INSTR covers the meantime.
            self.indexingProgress = IndexingProgress(
                indexed: 0, total: nil, isFullIndex: true
            )
            await runFullIndex(store: store, chatDB: chatDB)
        }
    }

    private func runFullIndex(store: IndexStore, chatDB: ChatDatabase) async {
        let url = chatDB.url
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Task.detached(priority: .utility) {
                do {
                    let progressCb: @Sendable (IndexProgress) -> Void = { p in
                        Task { @MainActor in
                            // Throttle UI updates — only update when count
                            // changes by ≥1% to avoid SwiftUI redraw storms.
                            // (Simple gate: always update, the underlying
                            // emit is already per-batch / per-5000.)
                            // We are intentionally not in this thread on
                            // MainActor, so this is the route to the UI.
                        }
                    }
                    _ = try IndexBuilder.buildFullIndex(
                        chatDBURL: url,
                        store: store,
                        progress: { p in
                            Task { @MainActor [weak self] in
                                self?.indexingProgress = IndexingProgress(
                                    indexed: p.indexed,
                                    total: p.total,
                                    isFullIndex: true
                                )
                            }
                        }
                    )
                    _ = progressCb  // silence unused
                } catch {
                    #if DEBUG
                    print("buildFullIndex failed: \(error)")
                    #endif
                }
                Task { @MainActor [weak self] in
                    self?.indexingProgress = nil
                }
                cont.resume()
            }
        }
    }

    private func runCatchUp(store: IndexStore, chatDB: ChatDatabase) async {
        let url = chatDB.url
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Task.detached(priority: .utility) {
                do {
                    _ = try IndexBuilder.catchUp(
                        chatDBURL: url,
                        store: store,
                        progress: { p in
                            Task { @MainActor [weak self] in
                                self?.indexingProgress = IndexingProgress(
                                    indexed: p.indexed,
                                    total: p.total,
                                    isFullIndex: false
                                )
                            }
                        }
                    )
                } catch {
                    #if DEBUG
                    print("catchUp failed: \(error)")
                    #endif
                }
                Task { @MainActor [weak self] in
                    self?.indexingProgress = nil
                }
                cont.resume()
            }
        }
    }

    // MARK: - Search

    /// Schedule a debounced search.
    public func searchSoon(debounceMilliseconds: Int = 150) {
        debounceTask?.cancel()
        // Kill the in-flight search's WORK, not just its (already
        // generation-guarded) result — a superseded scan should stop
        // hydrating rows the moment the query changes, so keystrokes
        // never queue up behind each other's discarded searches.
        activeSearchTask?.cancel()
        let trimmedPhrase = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPhrase.isEmpty && selectedContact == nil && dateRange == nil {
            searchGeneration += 1
            self.results = []
            self.isSearching = false
            self.errorMessage = nil
            self.canLoadOlder = false
            self.olderPageCursor = nil
            self.traversedInterval = nil
            self.resultsChatScope = nil
            return
        }
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(debounceMilliseconds))
            guard !Task.isCancelled, let self else { return }
            await self.search()
        }
    }

    /// Run the search immediately.
    public func search() async {
        debounceTask?.cancel()
        activeSearchTask?.cancel()
        // A user-initiated search starts the continuity-restart budget
        // over; an INTERNAL restart (checksum change mid-pagination) keeps
        // the streak so sustained in-span churn can't loop forever.
        if intervalRestartIsInternal {
            intervalRestartIsInternal = false
        } else {
            intervalRestartStreak = 0
            // A user search also ends the sticky source-engine sentence
            // and any pending pagination suspension — both belong to the
            // list the user just abandoned.
            requireSourceEngineForList = false
            suspendPaginationAfterSearch = false
        }
        // Reopen BEFORE binding any engine: a restored/renamed chat.db
        // leaves the open handle reading the old unlinked file, and the
        // `guard let instrEngine` below captures whichever engine exists
        // at this line — binding first would run the whole search
        // (including the INSTR fallback) against the dead handle.
        reopenIfDisplaced()
        guard let instrEngine else { return }

        searchGeneration += 1
        let myGen = searchGeneration

        let phrase = query
        let person = selectedContact
        let range = dateRange
        let caseSensitive = self.caseSensitive
        let order: MessageSearch.SortOrder = sortDescending ? .descending : .ascending

        let trimmedPhrase = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPhrase.isEmpty && person == nil && range == nil {
            self.results = []
            self.isSearching = false
            self.errorMessage = nil
            self.canLoadOlder = false
            self.olderPageCursor = nil
            self.traversedInterval = nil
            self.resultsChatScope = nil
            return
        }

        isSearching = true
        errorMessage = nil

        // An unparseable date value (`on:nonesuch`) makes the parsed
        // constraint UNSATISFIABLE — both engines return zero rows instead
        // of silently dropping the filter and searching all history (codex
        // P2, 2026-12-08). Re-parse here (microseconds; the panel already
        // re-parses every render for its chips) so that zero-result page
        // carries the EXISTING error banner naming the bad value, rather
        // than looking like "no matches". Date parsing needs no contacts.
        let invalidDateTokens = MessageSearch.parseQuery(phrase).invalidDateTokens
        // Decide which engine to use. Cheap (microsecond) freshness check.
        // A continuity restart that was TRIGGERED by a detected change must
        // serve from the SOURCE — stickily, for every page of the restarted
        // list: the mirror's gates key on ROWID parity and an edit changes
        // no ROWID, so re-serving the pre-edit mirror (on page one OR page
        // two) would reproduce exactly the wrong rows the restart was meant
        // to fix (Codex rounds 7–8). The mirror heals on its own tick; the
        // next USER search re-evaluates it.
        let mustUseSource = requireSourceEngineForList
        let useFTS: Bool
        if mustUseSource {
            useFTS = false
        } else if let store = indexStore, let chatDB = database {
            switch (try? store.freshness(against: chatDB)) ?? .missing {
            case .ready:                    useFTS = true
            case .behind, .missing, .stale: useFTS = false
            }
        } else {
            useFTS = false
        }
        self.usingIndex = useFTS

        // Capture engines for the detached task. Both are Sendable so this
        // is safe across the actor boundary.
        let fts = ftsEngine

        // One half of the lineage-stamp SANDWICH: read the anchor before
        // the engine runs and again after it returns; the stamp is trusted
        // only when both agree, so a restore landing MID-SEARCH can never
        // label old rows with the replacement database's anchor.
        let anchorBefore = currentSourceAnchor()

        let knownEditColumns = sourceEditColumns
        let contactsForScope = resolvedContacts
        let searchTask = Task.detached(priority: .userInitiated) {
            do {
                // Record the interval baseline INSIDE the engine's serving
                // snapshot: it must describe exactly the data these rows
                // came from. A baseline computed in a later read leaves a
                // gap a concurrent edit can hide in — Codex round 8 landed
                // one 107 ms after the page read and 19 ms before the
                // out-of-snapshot baseline, and the stale page then
                // survived verification to exhaustion.
                var baseline: TraversedInterval?
                var chatScope: [Int64]?
                var cols = knownEditColumns
                let probe: (Database, [Int64]) throws -> Void = { d, dates in
                    chatScope = try? MessageSearch.chatScopeChatIDs(
                        phrase: phrase, contacts: contactsForScope,
                        now: Date(), in: d
                    )
                    let detected = cols ?? Self.detectEditColumns(in: d)
                    cols = detected
                    guard let detected,
                          let bounds = Self.intervalBounds(ofRawDates: dates)
                    else { return }
                    if let sum = Self.intervalChecksum(
                        in: d, loRaw: bounds.loRaw, hiRaw: bounds.hiRaw,
                        editColumns: detected
                    ), let above = Self.aboveIntervalStamps(
                        in: d, aboveRaw: bounds.hiRaw, editColumns: detected
                    ) {
                        baseline = TraversedInterval(
                            loRaw: bounds.loRaw, hiRaw: bounds.hiRaw,
                            checksum: sum,
                            aboveHiRaw: bounds.hiRaw, aboveStamps: above
                        )
                    }
                }
                let res: [MessageSearch.Result]
                if useFTS, let fts {
                    res = try fts.search(
                        phrase: phrase,
                        person: person,
                        dateRange: range,
                        limit: Self.liveResultCap,
                        caseSensitive: caseSensitive,
                        order: order,
                        inSnapshot: probe
                    )
                } else {
                    res = try instrEngine.search(
                        phrase: phrase,
                        person: person,
                        dateRange: range,
                        limit: Self.liveResultCap,
                        caseSensitive: caseSensitive,
                        order: order,
                        inSnapshot: probe
                    )
                }
                return .success(SearchOutcome(
                    results: res, baseline: baseline, detectedColumns: cols,
                    chatScope: chatScope
                ))
            } catch {
                return .failure(error)
            }
        } as Task<Result<SearchOutcome, Error>, Never>
        activeSearchTask = searchTask
        let outcome = await searchTask.value

        guard searchGeneration == myGen else { return }

        switch outcome {
        case .success(let searchOutcome):
            let res = searchOutcome.results
            if sourceEditColumns == nil {
                sourceEditColumns = searchOutcome.detectedColumns
            }
            // Both engines join through chat_message_join, so a message
            // re-homed across chats can surface twice in one raw page.
            // Publish distinct messages only — the panel's ForEach keys on
            // message ID — exactly as `loadOlderResults()` already does.
            var seen = Set<Int64>()
            self.results = res.filter { seen.insert($0.message.id).inserted }
            // Close the lineage-stamp sandwich: trust the stamp only when
            // the anchor is the same row it was before the engine ran (and
            // exists at all — an anchor-less source offers pagination no
            // continuity evidence). Otherwise publish THIS page but leave
            // the infinite scroll disarmed rather than risk splicing two
            // databases across pages.
            let anchorAfter = currentSourceAnchor()
            let stampValid = anchorAfter != nil && anchorAfter == anchorBefore
            self.resultsSourceAnchor = stampValid ? anchorAfter : nil
            // Baseline for the traversed-interval continuity check — the
            // appended pages must extend THIS interval's history. Computed
            // in the serving snapshot; adopting it is a plain assignment,
            // so no await sits between publishing the results and arming
            // pagination (a suspension point there let a superseded search
            // resume AFTER the user's clear and re-arm an empty query —
            // Codex round 8).
            self.traversedInterval = searchOutcome.baseline
            self.resultsChatScope = searchOutcome.chatScope
            // Arm the panel's infinite scroll from the strict cursor: a
            // full first page means older matches may exist, and the last
            // row's `(raw date, ROWID)` is where the next page resumes.
            // Paging decisions judge the RAW page — the cursor must resume
            // from the furthest raw row the engine actually returned, and
            // has-more asks whether the raw page filled the cap.
            self.olderPageCursor = res.last?.pageCursor
            self.canLoadOlder = stampValid
                && res.count >= Self.liveResultCap
                && res.last?.pageCursor != nil
            // Surface the broken date filter through the existing error
            // band (it renders when results are empty — which an
            // unsatisfiable date constraint guarantees).
            if let bad = invalidDateTokens.first {
                self.errorMessage = "Unrecognized date in "
                    + "\(bad.prefix.rawValue)\(bad.value) — showing no results. "
                    + "Dates look like 2024-05-22, \"May 8\", yesterday, or last:7d."
            }
            if suspendPaginationAfterSearch {
                // Restart-budget exhaustion: this FINAL page-one refresh
                // shows current truth; the churning span must not offer
                // further pages until the user searches again.
                suspendPaginationAfterSearch = false
                self.canLoadOlder = false
            }
        case .failure(let err):
            // A cancelled scan is the SUCCESSOR search's doing, never an
            // error the user should see — the newer search owns the UI now.
            if err is CancellationError { return }
            self.results = []
            self.errorMessage = "\(err)"
            self.canLoadOlder = false
            self.olderPageCursor = nil
            self.traversedInterval = nil
            self.resultsChatScope = nil
        }
        self.isSearching = false
    }
}
