//
//  IndexStore.swift
//  Hourglass
//
//  Opens (or creates) the local FTS5 mirror at
//  `~/Library/Application Support/Hourglass/index.sqlite`. Owns the
//  schema and exposes a `DatabaseQueue` for the rest of the index pipeline.
//
//  The mirror file is OUR file — we own the schema, can migrate it, and can
//  blow it away on schema-version mismatch. It exists purely as an
//  optimization over chat.db; the rest of the app must continue to work if
//  this file is missing, corrupted, or behind.
//
//  Schema
//  ------
//  - `messages_fts` (FTS5 virtual table, trigram tokenizer) — the body index.
//    Trigram is chosen over unicode61 because the existing INSTR keyword path
//    that users rely on does byte-substring matching ("cactus" matches inside
//    "cactuscompute"). unicode61 tokenizes on word boundaries and silently
//    drops these. See `docs/search-design.md` § Q1 for the head-to-head
//    coverage numbers.
//  - `message_meta` — the denormalized side table for filter pushdown. We
//    mirror the date, sender, chat_id, and flags so we can run a date / chat
//    / sender filtered query without joining back to chat.db. Cross-DB joins
//    still work (chat.db is ATTACHed read-only) — but most queries are
//    answerable from the mirror alone.
//  - `index_state` — versioning + last-indexed ROWID bookkeeping.
//
//  The FTS5 rowid equals `message.ROWID` in chat.db. This lets us join the
//  index to chat.db rows by `messages_fts.rowid = chat_db.message.ROWID`.
//

import Foundation
import GRDB
import SQLite3

public final class IndexStore: @unchecked Sendable {

    /// Bump this when the schema changes. On mismatch we blow the file away
    /// and reindex from scratch — cheap (~10s) and avoids ad-hoc migration
    /// bugs. v3: `message_meta.edit_stamp` (per-row edit/retract stamp at
    /// ingest time; the FTS serve path requires live parity with it).
    /// v4: hash-digest provenance signatures (`hg_digest`), max-chat home
    /// collapse, prune deletion. A v3 mirror's identity watermarks were
    /// computed with the old polynomial digests and its meta.chat_id used
    /// last-join collapse — the FIRST catch-up after upgrading must not
    /// bless it by skipping checks whose state keys are missing (Codex
    /// round 11 finding 4), so the version bump wipes and rebuilds.
    public static let schemaVersion: Int = 4

    /// State bookkeeping keys stored in the `index_state` table.
    public enum StateKey: String {
        case schemaVersion = "schema_version"
        /// Highest source `message.ROWID` we've successfully indexed. The
        /// incremental sync polls `SELECT MAX(ROWID)` against chat.db and
        /// ingests anything strictly greater than this value.
        case lastIndexedROWID = "last_indexed_rowid"
        /// Wall-clock timestamp (ISO-8601) of the most recent full reindex.
        /// Diagnostic only.
        case lastFullReindexAt = "last_full_reindex_at"
        /// Highest source ROWID represented by the conversation-window
        /// index. This is intentionally separate from `lastIndexedROWID`:
        /// message FTS may be ready a few seconds before window construction
        /// finishes, and hybrid search must not read a half-built corpus.
        case lastWindowedROWID = "last_windowed_rowid"
        /// "1" when something observed evidence that the mirror's
        /// provenance is suspect even though the content fingerprint
        /// PASSES — a whole-file replacement of chat.db (displaced handle
        /// reopened) can restore a pre-edit backup whose endpoints and max
        /// all match while an interior same-GUID body differs, which no
        /// sampling verifier can see. The next sync tick honors the flag
        /// with a full rebuild; the wipe clears it atomically.
        case rebuildRequested = "rebuild_requested"
        /// `"<device>:<inode>"` of the chat.db FILE the mirror was built
        /// from, stamped when a full build completes. Catch-up compares it
        /// against a fresh stat: a mismatch means the file was replaced —
        /// possibly while the app was NOT RUNNING, which no live
        /// displacement hook can see — and a restored backup can pass
        /// every content probe while interior same-GUID bodies differ.
        /// File identity is still never used for serving verdicts; it is
        /// evidence for scheduling a rebuild.
        case sourceFileIdentity = "source_file_identity"
        /// SQLite file-change counter of the source at the last stamp
        /// (build or catch-up completion). The counter only grows on a
        /// given database; a live value BELOW this proves a restore even
        /// when the inode survived (cp over the file) and every content
        /// probe passes. Like the identity, evidence for scheduling —
        /// but also consulted by freshness/gates as a cheap refusal.
        case sourceChangeCounter = "source_change_counter"
        /// `sqlite_sequence.seq` for the source's AUTOINCREMENT `message`
        /// table, captured in the SAME snapshot the mirror last ingested
        /// from. AUTOINCREMENT sequence values never decrease on a given
        /// database — a live value BELOW this proves a restore even in WAL
        /// mode, where the header change counter provably does NOT advance
        /// per checkpoint (Codex round 8 measured it frozen through ten).
        case sourceRowSequence = "source_row_sequence"
        /// `COUNT(*)` of source message rows in that same snapshot. Used
        /// for the impossible-transition check: the row count growing
        /// while the AUTOINCREMENT sequence stands still cannot happen on
        /// a live database (inserts bump the sequence) — it means old rows
        /// came BACK, i.e. a restore after deletions.
        case sourceRowCount = "source_row_count"
        /// Linear and double-modded quadratic sums over every ROWID in the
        /// stamped snapshot. The count/sequence DELTA invariants bound
        /// growth, but a prune + resurrection + append can net to ordinary
        /// deltas; these sums pin the below-checkpoint row-identity set,
        /// and a mismatch triggers an exact subset merge against the
        /// mirror (prune = legitimate; live row absent from the mirror =
        /// provenance violation).
        case sourceRowIDSum = "source_rowid_sum"
        case sourceRowIDSqSum = "source_rowid_sq_sum"
        case sourceRowIDSq2Sum = "source_rowid_sq2_sum"
        /// The highest `date_edited`/`date_retracted` stamp whose row
        /// content the mirror has (re-)ingested, captured in the ingest
        /// snapshot. Two jobs: the FTS serve path EXCLUDES rows whose live
        /// stamp exceeds this (an edited body the mirror hasn't re-read
        /// yet must drop out of mirror results, never serve stale), and a
        /// live maximum BELOW it is another impossible transition (stamps
        /// only grow) proving a restore.
        case lastEditIngestStamp = "last_edit_ingest_stamp"
        /// Version of the window-construction algorithm that produced the
        /// persisted conversation windows. Missing or older than
        /// `ConversationWindowIndexer.algorithmVersion` means the windows may
        /// be misaligned or incomplete and get one rebuild from the message
        /// mirror — without invalidating the (expensive) message FTS.
        case windowAlgorithmVersion = "window_algorithm_version"
        /// Monotonic counter bumped INSIDE every transaction that inserts
        /// or deletes conversation-window rows. Window ranking captures it
        /// when a search starts and member capture re-reads it in the
        /// nominating read: any mismatch means the window corpus changed
        /// under the ranking — including a full rebuild that reproduced
        /// the SAME id/chat/anchor/span/count with different members
        /// (Codex round 9: all six identity fields survived an ordinary
        /// rebuild while the membership did not) — and the nomination
        /// yields nothing instead of another corpus's rows.
        case windowGeneration = "window_generation"
    }

    public enum OpenError: Error, CustomStringConvertible {
        case storageDirectoryUnavailable(URL, underlying: Error)
        case openFailed(URL, underlying: Error)

        public var description: String {
            switch self {
            case .storageDirectoryUnavailable(let url, let err):
                return "Could not create index directory at \(url.path): \(err)"
            case .openFailed(let url, let err):
                return "Could not open index DB at \(url.path): \(err)"
            }
        }
    }

    public let dbQueue: DatabaseQueue
    public let url: URL

    /// Cached source-identity verdict (see `verifySourceIdentity`).
    /// Guarded by `verificationLock`; `IndexStore` is shared across the
    /// sync loop, the search path, and hybrid retrieval.
    private let verificationLock = NSLock()
    private var verificationCache: VerificationSnapshot?
    private var fullBuildCount = 0

    func beginFullBuild() {
        verificationLock.lock()
        fullBuildCount += 1
        verificationLock.unlock()
    }

    func endFullBuild() {
        verificationLock.lock()
        fullBuildCount -= 1
        verificationLock.unlock()
    }

    private var building: Bool {
        verificationLock.lock()
        defer { verificationLock.unlock() }
        return fullBuildCount > 0
    }

    /// Cached verdict of `attachedEditStampCurrent` — the live MAX stamp is
    /// a full `message` scan, far too slow per keystroke. `data_version` on
    /// the serving connection changes whenever ANOTHER connection commits
    /// to chat.db, so within one (data_version, stamped-watermark) pair the
    /// scan's answer cannot change. Guarded by `verificationLock`.
    private weak var editStampConnection: Database?
    private var editStampGateCache: (dataVersion: Int64, stamped: Int64, verdict: Bool)?

    // Never retain a private reader between ticks. A restore can replace
    // SQLite's WAL sidecars, and a retained reader keeps the old shm alive.
    // Include both the database and its WAL: a commit may change only one.
    struct SyncFiles: Equatable {
        struct Stamp: Equatable {
            let device: dev_t
            let inode: ino_t
            let size: off_t
            let seconds: Int
            let nanos: Int

            init?(_ path: String) {
                var info = stat()
                guard stat(path, &info) == 0 else { return nil }
                device = info.st_dev
                inode = info.st_ino
                size = info.st_size
                seconds = info.st_mtimespec.tv_sec
                nanos = info.st_mtimespec.tv_nsec
            }
        }
        let main: Stamp
        let wal: Stamp?

        init?(_ source: URL) {
            let url = source.resolvingSymlinksInPath()
            guard let main = Stamp(url.path) else { return nil }
            self.main = main
            wal = Stamp(url.path + "-wal")
            if wal == nil && errno != ENOENT { return nil }
        }
    }

    private struct SyncSnapshot {
        let files: SyncFiles
        let state: [Row]
        let mirrorVersion: Int64
        let localChanges: Int
        let sampledAt: ContinuousClock.Instant
        let lastIndexed: Int64
    }
    private var syncSnapshot: SyncSnapshot?

    // Embedding backfill updates conversation_window continually. Only
    // checkpoint/provenance changes and repair work invalidate a quiet tick.
    private static func syncState(_ db: Database) throws -> [Row]? {
        guard try Int.fetchOne(db, sql: "SELECT 1 FROM pending_window_repair LIMIT 1") == nil,
              try Int.fetchOne(db, sql: "SELECT 1 FROM edit_stamp_orphans LIMIT 1") == nil
        else { return nil }
        return try Row.fetchAll(db, sql: "SELECT key, value FROM index_state ORDER BY key")
    }

    func rememberSync(files: SyncFiles?, url: URL, sampledAt: ContinuousClock.Instant = .now) {
        guard let files, SyncFiles(url) == files,
              let snapshot = try? dbQueue.read({ db -> SyncSnapshot? in
                  guard let version = try Int64.fetchOne(db, sql: "PRAGMA data_version"),
                        let state = try Self.syncState(db),
                        !state.contains(where: {
                            ($0["key"] as String) == StateKey.rebuildRequested.rawValue && ($0["value"] as String?) == "1"
                        }),
                        let checkpoint = state.first(where: {
                            ($0["key"] as String) == StateKey.lastIndexedROWID.rawValue
                        }),
                        let raw: String = checkpoint["value"], let last = Int64(raw)
                  else { return nil }
                  return SyncSnapshot(files: files, state: state, mirrorVersion: version,
                                      localChanges: db.totalChangesCount, sampledAt: sampledAt, lastIndexed: last)
              }) else { return }
        verificationLock.lock()
        syncSnapshot = snapshot
        verificationLock.unlock()
    }

    // WAL bytes can reach disk before SQLite publishes the commit. Open a
    // fresh read-only handle for the tail probe and close it before returning
    // so a restore between ticks never inherits a reader on the old sidecars.
    private static func liveTail(_ url: URL) -> Int64? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT IFNULL(MAX(ROWID), 0) FROM message", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(statement, 0)
    }

    func unchangedSinceSync(files: SyncFiles?, url: URL) -> Bool {
        verificationLock.lock()
        let cached = rebuildRequestedInMemory ? nil : syncSnapshot
        verificationLock.unlock()
        // A late edit or deletion can leave the tail unchanged. Never renew
        // this deadline on a cache hit.
        guard let cached, cached.files == files,
              cached.sampledAt.duration(to: .now) < .seconds(300),
              Self.liveTail(url) == cached.lastIndexed else { return false }
        return (try? dbQueue.read { db in
            // data_version covers other writers. The queue's change count
            // covers our own writes, including backfill, which may leave
            // all checkpoint and repair state unchanged.
            try Int64.fetchOne(db, sql: "PRAGMA data_version") == cached.mirrorVersion
                && (db.totalChangesCount == cached.localChanges || Self.syncState(db) == cached.state)
        }) == true
    }

    /// In-memory shadow of `StateKey.rebuildRequested`. The disk flag can
    /// fail to write (mirror lock held by a builder batch at exactly the
    /// displacement moment); the request must survive that — a dropped
    /// request leaves a provenance-suspect mirror serving indefinitely.
    /// Guarded by `verificationLock`.
    private var rebuildRequestedInMemory = false

    /// Record that the mirror's provenance is suspect (chat.db file was
    /// replaced under a live handle). Never lost: the in-memory shadow is
    /// set even when the disk write fails, and `freshness` refuses the
    /// mirror while either is set.
    public func requestRebuild() {
        verificationLock.lock()
        rebuildRequestedInMemory = true
        verificationLock.unlock()
        try? setState(.rebuildRequested, value: "1")
    }

    /// Whether a rebuild request is pending (memory OR disk).
    public func isRebuildRequested() -> Bool {
        verificationLock.lock()
        let inMemory = rebuildRequestedInMemory
        verificationLock.unlock()
        if inMemory { return true }
        return (try? state(.rebuildRequested)) == "1"
    }

    /// Called by the builder after the wipe (which clears the disk flag
    /// atomically with the rebuild it satisfies) to release the shadow.
    public func clearInMemoryRebuildRequest() {
        verificationLock.lock()
        rebuildRequestedInMemory = false
        verificationLock.unlock()
    }

    /// Whether the mirror's stamped source-file identity is compatible
    /// with the given live handle's identity. Vacuously true when either
    /// side is unknown (legacy store without a stamp, or an unstattable
    /// handle) — the content verifier still stands on its own then.
    public func sourceFileIdentityMatches(_ handleIdentity: String?) -> Bool {
        guard let handleIdentity, !handleIdentity.isEmpty else { return true }
        guard let stamped = try? state(.sourceFileIdentity),
              !stamped.isEmpty else { return true }
        return stamped == handleIdentity
    }

    /// Whether the source's SQLite change counter has REWOUND below the
    /// mirror's stamped watermark — hard evidence of a restore that kept
    /// the inode (cp over the file), which the identity check cannot see.
    /// Vacuously false when either side is unknown. NOTE: in WAL mode the
    /// header counter does not advance per checkpoint, so this only covers
    /// rollback-journal sources; WAL restores are covered by the
    /// AUTOINCREMENT sequence watermark below.
    public func sourceChangeCounterRewound(for url: URL) -> Bool {
        guard let stampedString = (try? state(.sourceChangeCounter)) ?? nil,
              let stamped = UInt32(stampedString),
              let current = IndexBuilder.sourceChangeCounter(of: url)
        else { return false }
        return current < stamped
    }

    /// A stamped Int64 state value, or nil when absent/unparseable.
    func stampedInt64(_ key: StateKey) -> Int64? {
        ((try? state(key)) ?? nil).flatMap(Int64.init)
    }

    /// Whether the source's AUTOINCREMENT `message` sequence has REWOUND
    /// below the mirror's stamped watermark. The sequence is read through
    /// the LIVE connection (it sees WAL state), and never decreases on a
    /// given database — a rewind proves a restore regardless of journal
    /// mode, inode, or header counter. Vacuously false when either side is
    /// unknown (fixtures without AUTOINCREMENT, legacy stores).
    public func sourceRowSequenceRewound(for chatDB: ChatDatabase) -> Bool {
        guard let stamped = stampedInt64(.sourceRowSequence) else { return false }
        guard let current = (try? chatDB.dbQueue.read { db in
            try Int64.fetchOne(
                db, sql: "SELECT seq FROM sqlite_sequence WHERE name = 'message'"
            )
        }) ?? nil else { return false }
        return current < stamped
    }

    private struct VerificationSnapshot {
        /// Mirror message checkpoint the verdict was computed for. The
        /// fingerprint is DERIVED from mirror rows, so any ingest that
        /// could change it also advances this checkpoint — comparing the
        /// checkpoint is enough to know the cached fingerprint is current
        /// without re-deriving it per query. (`refreshRecentWindow`
        /// re-snapshots rows in place without moving the checkpoint, but
        /// it can never change a GUID: source GUIDs are immutable, and the
        /// refresh is identity-gated before it writes.)
        let lastIndexed: Int64
        /// Source MAX(ROWID) observed when the verdict was computed.
        let liveMax: Int64
        let verdict: Bool
        /// The SOURCE rows a positive verdict actually matched (the
        /// surviving low/high probes, not the mirror fingerprint — they
        /// are guaranteed to exist in the verified source, so a cache-hit
        /// re-probe that misses means the source changed, never routine
        /// retention). A POSITIVE cache hit is re-validated against BOTH
        /// with two source PK lookups, so a replacement that preserves
        /// MAX(ROWID) — or diverges only at the anchor end — is refused
        /// at the very next gate consultation instead of after the next
        /// sync tick. `nil` when the fingerprint was vacuous.
        let verifiedLow: SourceIdentityFingerprint.Point?
        let verifiedHigh: SourceIdentityFingerprint.Point?
        /// Lowest mirrored ROWID at verification time. A warm positive is
        /// additionally re-validated against the source's lowest
        /// INGEST-ELIGIBLE ROWID: endpoint GUIDs survive a restore that
        /// adds rows BELOW the anchor, but those rows are unreachable by
        /// the ROWID-keyed catch-up, so the warm gate must notice them
        /// (Codex round 2 #5).
        let mirrorMinROWID: Int64?
    }

    /// Default location of the index file. Lives in Application Support so it
    /// survives app updates and isn't backed up to iCloud Documents.
    public static var defaultURL: URL {
        let fm = FileManager.default
        let appSupport: URL
        if let dir = try? fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) {
            appSupport = dir
        } else {
            appSupport = fm.homeDirectoryForCurrentUser
                .appending(path: "Library/Application Support", directoryHint: .isDirectory)
        }
        return appSupport
            .appending(path: "Hourglass", directoryHint: .isDirectory)
            .appending(path: "index.sqlite", directoryHint: .notDirectory)
    }

    /// Open the index DB at `url`, creating the parent directory and bootstrapping
    /// the schema if needed. If the on-disk schema version doesn't match
    /// `schemaVersion` we rebuild the tables in a transaction. Both schema
    /// resets and full reindexes leave the database and its WAL/SHM files
    /// together under SQLite's control.
    public init(url: URL = IndexStore.defaultURL) throws {
        self.url = url

        // Ensure the parent dir exists. `Application Support/` itself is
        // created lazily by macOS for first-time apps.
        let parent = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parent,
                withIntermediateDirectories: true
            )
        } catch {
            throw OpenError.storageDirectoryUnavailable(parent, underlying: error)
        }

        // Open (or create) the DB.
        var config = Configuration()
        config.busyMode = .timeout(2.0)
        // GRDB enables WAL on new and existing rollback-mode stores before
        // bootstrap. An attached prefix reader can then keep its snapshot
        // while embedding commits release this queue for interactive search.
        config.journalMode = .wal
        // Mirror-side provenance signatures (identity / stamp / home sums)
        // hash through the same SQL function the live side uses.
        config.prepareDatabase { db in RowDigest.register(db) }
        let queue: DatabaseQueue
        do {
            queue = try DatabaseQueue(path: url.path, configuration: config)
        } catch {
            throw OpenError.openFailed(url, underlying: error)
        }
        self.dbQueue = queue

        // Bootstrap: create tables if missing, check schema version, rebuild on
        // mismatch. We do this in a single write transaction so partial-create
        // crashes don't leave the file in an unusable state.
        do {
            try bootstrap()
        } catch {
            // If bootstrap fails (corrupt file, etc.), we leave the failure
            // visible — the caller will see a thrown error and fall back to
            // INSTR. Leave the database and its sidecars intact.
            throw OpenError.openFailed(url, underlying: error)
        }
    }

    // MARK: - Bootstrap

    /// Create the schema if missing. Throws if a schema mismatch is detected
    /// and we couldn't auto-recover.
    private func bootstrap() throws {
        try dbQueue.write { db in
            // index_state (always — used to check version).
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS index_state (
                    key TEXT PRIMARY KEY,
                    value TEXT
                )
            """)

            let storedVersion: Int? = try Int.fetchOne(
                db,
                sql: "SELECT value FROM index_state WHERE key = ?",
                arguments: [StateKey.schemaVersion.rawValue]
            )

            if let v = storedVersion, v != IndexStore.schemaVersion {
                // Wipe everything and recreate.
                try db.execute(sql: "DROP TABLE IF EXISTS window_member")
                try db.execute(sql: "DROP TABLE IF EXISTS window_fts")
                try db.execute(sql: "DROP TABLE IF EXISTS conversation_window")
                try db.execute(sql: "DROP TABLE IF EXISTS messages_fts")
                try db.execute(sql: "DROP TABLE IF EXISTS message_meta")
                try db.execute(sql: "DROP TABLE IF EXISTS pending_window_repair")
                try db.execute(sql: "DROP TABLE IF EXISTS edit_stamp_orphans")
                try db.execute(sql: "DELETE FROM index_state")
            }

            try db.execute(sql: """
                CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
                    body,
                    tokenize = 'trigram remove_diacritics 1'
                )
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS message_meta (
                    rowid INTEGER PRIMARY KEY,
                    guid TEXT,
                    date INTEGER NOT NULL,
                    is_from_me INTEGER NOT NULL,
                    chat_id INTEGER,
                    handle_id INTEGER,
                    associated_message_type INTEGER NOT NULL DEFAULT 0,
                    has_attachment INTEGER NOT NULL DEFAULT 0,
                    balloon_bundle_id TEXT,
                    -- max(date_edited, date_retracted) of the SOURCE ROW
                    -- VERSION this mirror row was ingested from. Serving
                    -- requires live parity: a live stamp AHEAD means the
                    -- body on file predates an edit; a live stamp BEHIND
                    -- means the source was restored to before it. Either
                    -- way the row must drop out of mirror results until
                    -- re-ingest/rebuild.
                    edit_stamp INTEGER NOT NULL DEFAULT 0
                )
            """)
            // Indexes for the common filter pushdowns. date is the hot one
            // (every query is bounded by date one way or another).
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_meta_date ON message_meta(date)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_meta_chat ON message_meta(chat_id)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_meta_handle ON message_meta(handle_id)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_meta_type ON message_meta(associated_message_type)")
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_meta_window_order
                ON message_meta(associated_message_type, chat_id, date, rowid)
            """)

            // Generic semantic retrieval unit. A window is a short,
            // session-bounded exchange (up to eight turns, overlapping by
            // four). Text lives in a trigram FTS table; exact scope metadata
            // and the normalized Float16 Apple word-embedding live beside it.
            // Float16 vectors stay as BLOBs beside compact sign-bit hashes.
            // Search streams only hashes, then decodes a bounded exact-cosine
            // shortlist, so the complete corpus is never resident in RAM.
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS conversation_window (
                    id INTEGER PRIMARY KEY,
                    chat_id INTEGER NOT NULL,
                    start_date INTEGER NOT NULL,
                    end_date INTEGER NOT NULL,
                    anchor_rowid INTEGER NOT NULL,
                    message_count INTEGER NOT NULL,
                    has_from_me INTEGER NOT NULL DEFAULT 0,
                    has_from_other INTEGER NOT NULL DEFAULT 0,
                    embedding BLOB,
                    embedding_hash BLOB,
                    embedding_dimensions INTEGER NOT NULL DEFAULT 0
                )
            """)
            // Additive schema-v2 migration for early development builds that
            // created the dense-vector column before the compact binary ANN
            // signature was introduced. This does not invalidate message or
            // window FTS and therefore must not force a 544k-row rebuild.
            let windowColumns = try Row.fetchAll(db, sql: "PRAGMA table_info(conversation_window)")
            let windowColumnNames = Set(windowColumns.compactMap { $0["name"] as String? })
            if !windowColumnNames.contains("embedding_hash") {
                try db.execute(sql: "ALTER TABLE conversation_window ADD COLUMN embedding_hash BLOB")
            }
            try db.execute(sql: """
                CREATE VIRTUAL TABLE IF NOT EXISTS window_fts USING fts5(
                    body,
                    tokenize = 'trigram remove_diacritics 1'
                )
            """)
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS window_member (
                    window_id INTEGER NOT NULL,
                    message_rowid INTEGER NOT NULL,
                    ordinal INTEGER NOT NULL,
                    is_from_me INTEGER NOT NULL,
                    handle_id INTEGER,
                    PRIMARY KEY(window_id, message_rowid)
                )
            """)
            // DURABLE window-repair obligations: chats whose message bodies
            // were re-ingested (edit/unsend reconciliation) but whose
            // windows have not been rebuilt yet. Written in the SAME
            // transaction as the body write and retired in the SAME
            // transaction as the per-chat window rebuild — a process exit
            // (or a window-write failure) between the two must leave the
            // obligation on disk, or window_fts keeps nominating by text
            // that no longer exists while every checkpoint reads caught-up
            // (Codex round 10).
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS pending_window_repair (
                    chat_id INTEGER PRIMARY KEY
                )
            """)
            // Mirror rows whose edit stamp has no live counterpart (the
            // source pruned the row after it was stamped). Excluded from
            // the reconciliation signature so a prune does not force the
            // full stamped-row comparison on every quiet tick; cleared the
            // moment the row re-ingests (e.g. a restore brings it back).
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS edit_stamp_orphans (
                    rowid INTEGER PRIMARY KEY
                )
            """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_window_chat ON conversation_window(chat_id)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_window_dates ON conversation_window(start_date, end_date)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_window_anchor ON conversation_window(anchor_rowid)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_window_member_message ON window_member(message_rowid)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_window_member_sender ON window_member(is_from_me, handle_id)")

            try setState(db: db, key: .schemaVersion, value: String(IndexStore.schemaVersion))
        }
    }

    // MARK: - State helpers

    /// Read a state value (returns nil if missing).
    public func state(_ key: StateKey) throws -> String? {
        try dbQueue.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT value FROM index_state WHERE key = ?",
                arguments: [key.rawValue]
            )
        }
    }

    /// Read the last-indexed ROWID. Returns 0 if no index has run yet.
    public func lastIndexedROWID() throws -> Int64 {
        guard let raw = try state(.lastIndexedROWID),
              let n = Int64(raw) else { return 0 }
        return n
    }

    /// Highest source ROWID fully represented by conversation windows.
    public func lastWindowedROWID() throws -> Int64 {
        guard let raw = try state(.lastWindowedROWID),
              let n = Int64(raw) else { return 0 }
        return n
    }

    /// Set a state value (helper used by builder / sync).
    public func setState(_ key: StateKey, value: String) throws {
        try dbQueue.write { db in
            try setState(db: db, key: key, value: value)
        }
    }

    /// Internal version that takes an explicit `Database` for use within an
    /// existing write transaction.
    static func setState(db: Database, key: StateKey, value: String) throws {
        try db.execute(
            sql: """
            INSERT INTO index_state(key, value) VALUES(?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """,
            arguments: [key.rawValue, value]
        )
    }

    /// Instance shorthand used in non-tx contexts.
    private func setState(db: Database, key: StateKey, value: String) throws {
        try Self.setState(db: db, key: key, value: value)
    }

    /// Window-corpus generation, read inside an existing transaction so it
    /// shares the caller's snapshot. "" for a store that has never written
    /// windows (ranking against an empty corpus is trivially consistent).
    ///
    /// A fresh RANDOM token per bump, not a counter: two mirrors built
    /// independently from different source histories both counted to the
    /// same small integer, and a paired source+mirror restore between
    /// ranking and member capture then matched id, chat, anchor, dates,
    /// count AND generation while serving the other history's members
    /// (Codex round 10). Random tokens from independent histories can
    /// never coincide.
    static func windowGeneration(db: Database) throws -> String {
        try String.fetchOne(
            db, sql: "SELECT value FROM index_state WHERE key = ?",
            arguments: [StateKey.windowGeneration.rawValue]
        ) ?? ""
    }

    /// Advance the window-corpus generation. MUST be called inside every
    /// transaction that inserts or deletes conversation-window rows (see
    /// `StateKey.windowGeneration`).
    static func bumpWindowGeneration(db: Database) throws {
        try setState(db: db, key: .windowGeneration, value: UUID().uuidString)
    }

    // MARK: - Diagnostics

    /// Number of rows in the mirror (== distinct messages indexed). Cheap.
    public func indexedRowCount() throws -> Int64 {
        try dbQueue.read { db in
            try Int64.fetchOne(db, sql: "SELECT COUNT(*) FROM message_meta") ?? 0
        }
    }

    /// Whether the mirror holds any message rows at all. O(1) — unlike
    /// `indexedRowCount`, which scans. Used to detect a checkpoint-zero
    /// store that nonetheless contains rows (a crash between a legacy
    /// build's batch commit and its checkpoint write): such a store's
    /// provenance is unknowable and must be rebuilt, not replayed over.
    public func hasMirrorRows() throws -> Bool {
        try dbQueue.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM message_meta)") ?? false
        }
    }


    /// Number of short conversation windows available to hybrid retrieval.
    public func conversationWindowCount() throws -> Int64 {
        try dbQueue.read { db in
            try Int64.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation_window") ?? 0
        }
    }

    /// True only when window construction has caught up to message FTS.
    public func conversationWindowsAreReady() throws -> Bool {
        let indexed = try lastIndexedROWID()
        let windowed = try lastWindowedROWID()
        let count = try conversationWindowCount()
        return indexed > 0 && windowed >= indexed && count > 0
    }

    /// Disk footprint of the index file in bytes.
    public func sizeBytes() -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? Int64) ?? 0
    }
}

extension IndexStore {

    /// Four-state freshness check against the live chat.db.
    public enum Freshness: Sendable, Equatable {
        /// Mirror is at parity with chat.db (every row we want is indexed).
        case ready
        /// Mirror is behind by `rowsToCatchUp` rows (incremental sync needed).
        case behind(rowsToCatchUp: Int64)
        /// Mirror has never been built (or has zero rows). Full-index needed.
        case missing
        /// Mirror describes a DIFFERENT source than the live chat.db: the
        /// file was replaced (restore from backup, different DB at the same
        /// path) or rolled back to an older copy. Serving mirror rows would
        /// join old bodies/GUIDs against the new source's chat membership —
        /// old text under the wrong chat. Callers must fall back to the
        /// non-index path; the sync loop rebuilds the mirror from scratch.
        case stale
    }

    /// Compare the mirror's last-indexed ROWID against `chat.db`'s current
    /// MAX(ROWID). Cheap (microseconds) — both sides are PK lookups.
    ///
    /// `last >= live` is only a PROGRESS check; it says nothing about
    /// whether `live` and the mirror describe the same database (Codex
    /// audit P1 #3: a restored backup with overlapping ROWIDs sails
    /// through a pure max-ROWID comparison). Identity is verified by
    /// `verifySourceIdentity` — cached, so the per-query cost here stays
    /// two PK lookups plus a lock in the steady state.
    public func freshness(against chatDB: ChatDatabase) throws -> Freshness {
        // Bypass the mirror queue completely while the full build owns it.
        if building { return .missing }
        let last = try lastIndexedROWID()
        if last == 0 { return .missing }
        // A pending rebuild request means the mirror's provenance is
        // suspect in a way content probes cannot see (same-GUID bodies of
        // a restored backup). Refuse to serve until the rebuild lands —
        // this makes the request effective at SERVING time, not only at
        // the next sync tick.
        if isRebuildRequested() { return .stale }
        // Same at the FILE level: a mirror stamped with one file's identity
        // must not serve against a handle opened on a different file. This
        // is the cold-launch half of displacement — the swap happened while
        // the app was closed, so no live hook ever fired, and a restored
        // backup can agree on every content probe. Legacy stores (no
        // stamp yet) adopt at the next catch-up instead.
        if !sourceFileIdentityMatches(chatDB.openedFileIdentity) { return .stale }
        // A mirror with rows but NO provenance stamp has never been bound
        // to any file — serving it against whatever is at the path now is
        // exactly the legacy cold-swap hole (Codex round 8: a stampless
        // store served a body absent from the source). Refuse until the
        // first catch-up adopts (content-compared) or rebuilds.
        if ((try? state(.sourceFileIdentity)) ?? nil)?.isEmpty != false {
            return .stale
        }
        // And the change-counter watermark: a restore can PRESERVE the
        // inode (cp over the file) — but it rewinds SQLite's monotonic
        // change counter below the stamp. Refuse until catch-up re-judges
        // (adopt-if-identical or rebuild).
        if sourceChangeCounterRewound(for: chatDB.url) { return .stale }
        // WAL half of the same guarantee: the header counter does not
        // advance per WAL checkpoint, but the AUTOINCREMENT sequence read
        // through the live connection does grow with every insert — and a
        // restored backup rewinds it.
        if sourceRowSequenceRewound(for: chatDB) { return .stale }
        // MAX(ROWID) and the identity probes share ONE read transaction:
        // read separately, a rollback landing between them yields a verdict
        // about a max that no longer exists (Codex round 2 #4 — transient
        // `.ready` at checkpoint 206 / live max 205).
        var live: Int64 = 0
        let verified = try chatDB.dbQueue.read { db -> Bool in
            live = try Int64.fetchOne(
                db, sql: "SELECT MAX(ROWID) FROM message"
            ) ?? 0
            return try verifySourceIdentity(
                sourceConnection: db, liveMax: live, lastIndexed: last
            )
        }
        if !verified { return .stale }
        if last >= live { return .ready }
        return .behind(rowsToCatchUp: live - last)
    }
}

// MARK: - Source identity (Codex audit P1 #3)

extension IndexStore {

    /// Content fingerprint binding the mirror to the source database it was
    /// built from. DERIVED from the mirror's own rows rather than recorded
    /// as separate state: the mirror stores each source row's GUID beside
    /// its ROWID, so its (rowid → guid) mapping *is* the provenance record.
    /// Deriving it keeps the fingerprint atomically consistent with the
    /// rows at every crash point — there is no separate stamp that a kill
    /// between a batch commit and a state write could leave behind or ahead.
    ///
    /// Two sample points bound the mirror's ROWID range:
    ///   - `low`  — the earliest GUID-bearing mirror row. Survives normal
    ///     growth (appends never change the earliest row); retention
    ///     pruning may delete it from the SOURCE, which is why a missing
    ///     low row is tolerated as long as the source's own lowest
    ///     surviving row still matches the mirror (see the verifier).
    ///   - `high` — the latest GUID-bearing mirror row; advances with every
    ///     ingest batch. A replaced or rolled-back source cannot vouch for
    ///     it: either the ROWID maps to a different GUID (replacement /
    ///     divergence) or it no longer exists (rollback).
    ///
    /// GUIDs are globally unique per message and immutable, so a match at
    /// a given ROWID identifies the row's content provenance. Real chat.db
    /// rows always carry a GUID; a mirror with no GUID-bearing rows at all
    /// (degenerate synthetic data) yields a vacuous fingerprint that
    /// verifies trivially.
    public struct SourceIdentityFingerprint: Equatable, Sendable {
        public struct Point: Equatable, Sendable {
            public let rowid: Int64
            public let guid: String
            public init(rowid: Int64, guid: String) {
                self.rowid = rowid
                self.guid = guid
            }
        }
        public let low: Point?
        public let high: Point?
        public init(low: Point?, high: Point?) {
            self.low = low
            self.high = high
        }
    }

    /// Derive the fingerprint from the mirror. Two reverse/forward PK walks
    /// that stop at the first GUID-bearing row — microseconds.
    public func sourceIdentityFingerprint() throws -> SourceIdentityFingerprint {
        try dbQueue.read { db in
            func point(order: String) throws -> SourceIdentityFingerprint.Point? {
                guard let row = try Row.fetchOne(db, sql: """
                    SELECT rowid, guid FROM message_meta
                    WHERE guid IS NOT NULL
                    ORDER BY rowid \(order) LIMIT 1
                    """),
                    let rowid: Int64 = row["rowid"],
                    let guid: String = row["guid"]
                else { return nil }
                return .init(rowid: rowid, guid: guid)
            }
            return SourceIdentityFingerprint(
                low: try point(order: "ASC"),
                high: try point(order: "DESC")
            )
        }
    }

    /// Verify that `source` is the database this mirror was built from.
    /// Returns `false` for all three failure classes:
    ///
    ///   - REPLACEMENT — a different database (or a restored backup of
    ///     different content) now lives at the source path. Its rows reuse
    ///     ROWIDs the mirror already holds, under different GUIDs: the
    ///     probes below see the GUID mismatch.
    ///   - ROLLBACK — an older copy of the same database was restored. The
    ///     source's MAX(ROWID) fell below the mirror's checkpoint; served
    ///     hits would include rows the source no longer has, and AUTOINCREMENT
    ///     restarts from the restored sequence so future rows would silently
    ///     collide with mirror ROWIDs.
    ///   - DIVERGENCE — the source grew past the mirror but its overlap
    ///     region holds different rows (replacement with a larger DB).
    ///     Caught before `catchUp` can splice new-source rows onto an
    ///     old-source mirror.
    ///
    /// Probe design (all point lookups): verification runs SOURCE-driven to
    /// tolerate legitimate deletions. For the high end we ask the source for
    /// its highest GUID-bearing row at or below the mirror's high point and
    /// require the mirror to hold the same GUID at that ROWID — so deleting
    /// an interior recent message (same DB, max unchanged) moves the probe
    /// to the surviving neighbor instead of false-positiving on the missing
    /// row. For the low end we ask the source for its GLOBALLY lowest
    /// GUID-bearing row: retention pruning (Messages' "keep 1 year"
    /// bulk-deletes the oldest rows) moves it upward past the mirror's
    /// anchor, which is tolerated via the surviving-neighbor check — while
    /// a row BELOW the mirror's anchor means the source holds rows the
    /// ROWID-keyed catch-up can never reach (a restored prefix) and must
    /// rebuild. Probes consider only rows the builder would ingest
    /// (non-NULL guid AND date), so verifier and ingest agree on what a
    /// mirror can be expected to contain.
    ///
    /// Deliberately NOT used: file identity (inode / creation date). WAL
    /// checkpoints and VACUUM can re-home identical content to a new file
    /// identity, and a backup restore can place identical content at a new
    /// inode — both must NOT invalidate. Conversely an in-place overwrite
    /// can preserve the inode across a true replacement. Content checks are
    /// already microsecond-cheap, so the "fast-path hint" file identity
    /// could provide buys nothing and can lie in both directions.
    ///
    /// Known accepted limits (documented, not bugs):
    ///   - Divergence strictly interior to (low, high) with identical
    ///     endpoints is undetectable without hashing the whole table; real
    ///     replacements differ at the newest rows, which `high` samples.
    ///   - Deleting the single newest message makes source max < mirror
    ///     checkpoint, which the rollback guard conservatively treats as
    ///     stale (one rebuild). Distinguishing that from a true rollback
    ///     would require trusting file identity, which can't be trusted.
    ///
    /// Caching: the verdict is cached keyed on (mirror checkpoint, source
    /// max), BUT a positive hit is never served blind — it is re-validated
    /// with two source PK lookups against the VERIFIED low and high points
    /// (the source rows the last full verdict actually matched), so a
    /// replacement that preserves MAX(ROWID), or one that diverges only at
    /// the anchor end, is refused at the next gate consultation. What the
    /// cache saves per query is the mirror-side fingerprint derivation and
    /// probe walks (the mirror queue may be busy with multi-second ingest
    /// batches; the source lookups are microsecond PK hits on an
    /// otherwise-read connection). The full probe set re-runs on first use
    /// after open (cache starts empty), whenever the mirror ingests
    /// (checkpoint moves), whenever the source's max moves backward or —
    /// for a cached negative — changes at all, and on every `catchUp` tick
    /// (`force: true`). Pure growth on a re-validated positive verdict is
    /// otherwise served from cache: appending rows cannot change the
    /// identity of the overlap that was verified.
    public func verifySourceIdentity(
        source: DatabaseQueue,
        liveMax: Int64? = nil,
        lastIndexed: Int64? = nil,
        force: Bool = false
    ) throws -> Bool {
        // One read transaction for every source lookup the verdict needs:
        // on a WAL source this is one consistent snapshot, so the rows we
        // probe are the rows any caller using this same transaction would
        // act on.
        try source.read { db in
            try verifySourceIdentity(
                sourceConnection: db,
                liveMax: liveMax,
                lastIndexed: lastIndexed,
                force: force
            )
        }
    }

    /// Core verifier over an ALREADY-OPEN source read connection. Ingest
    /// paths (`IndexBuilder.catchUp` / `refreshRecentWindow`) must call
    /// this from inside the same read transaction that streams the rows
    /// they write: verifying one source snapshot and ingesting another
    /// lets an in-place replacement slip between the two, splicing a
    /// different database's rows onto the verified mirror — and once the
    /// splice is interior to the probe points, no later verification can
    /// see it. A single snapshot makes verify-then-ingest atomic.
    ///
    /// Lock order: this nests mirror reads inside a source read. That is
    /// the codebase-wide direction (the builder commits mirror batches
    /// inside its source read transaction); nothing requests a source
    /// queue while holding the mirror queue.
    public func verifySourceIdentity(
        sourceConnection db: Database,
        liveMax: Int64? = nil,
        lastIndexed: Int64? = nil,
        force: Bool = false
    ) throws -> Bool {
        let lastIndexed = try lastIndexed ?? lastIndexedROWID()
        let liveMax = try liveMax ?? Int64.fetchOne(
            db, sql: "SELECT MAX(ROWID) FROM message"
        ) ?? 0

        func sourceGUID(at rowid: Int64) throws -> String? {
            try String.fetchOne(
                db,
                sql: "SELECT guid FROM message WHERE ROWID = ?",
                arguments: [rowid]
            )
        }

        if !force {
            verificationLock.lock()
            let cached = verificationCache
            verificationLock.unlock()
            if let cached, cached.lastIndexed == lastIndexed {
                if cached.verdict, liveMax >= cached.liveMax {
                    // Re-validate the cached positive at BOTH verified
                    // points — the source must still hold the anchor and
                    // checkpoint GUIDs it was verified with — AND at the
                    // low BOUNDARY: a restore that adds rows below the
                    // mirror's lowest ROWID leaves both endpoint samples
                    // intact while making those rows unreachable forever.
                    // Three point lookups. A vacuous fingerprint has no
                    // GUIDs to re-validate, but the boundary check still
                    // applies. On any miss or mismatch, fall through to
                    // the full probe set — a legitimately deleted row
                    // walks to its surviving neighbor there instead of
                    // invalidating.
                    var revalidated = true
                    if let mirrorMin = cached.mirrorMinROWID,
                       let sourceMin = try Int64.fetchOne(db, sql: """
                           SELECT ROWID FROM message WHERE date IS NOT NULL
                           ORDER BY ROWID ASC LIMIT 1
                           """),
                       sourceMin < mirrorMin {
                        revalidated = false
                    }
                    if revalidated, let low = cached.verifiedLow,
                       try sourceGUID(at: low.rowid) != low.guid {
                        revalidated = false
                    }
                    if revalidated, let high = cached.verifiedHigh,
                       try sourceGUID(at: high.rowid) != high.guid {
                        revalidated = false
                    }
                    if revalidated { return true }
                } else if !cached.verdict, liveMax == cached.liveMax {
                    return false
                }
            }
        }

        let fingerprint = try sourceIdentityFingerprint()
        let mirrorMin = try dbQueue.read { mirror in
            try Int64.fetchOne(mirror, sql: "SELECT MIN(rowid) FROM message_meta")
        }
        let outcome = try Self.sourceIdentityVerdict(
            fingerprint: fingerprint,
            mirrorMinROWID: mirrorMin,
            lastIndexed: lastIndexed,
            liveMax: liveMax,
            sourceHighestEligible: { boundary in
                try Self.point(db, sql: """
                    SELECT ROWID, guid FROM message
                    WHERE ROWID <= ? AND guid IS NOT NULL AND date IS NOT NULL
                    ORDER BY ROWID DESC LIMIT 1
                    """, arguments: [boundary])
            },
            sourceLowestEligible: {
                try Self.point(db, sql: """
                    SELECT ROWID, guid FROM message
                    WHERE guid IS NOT NULL AND date IS NOT NULL
                    ORDER BY ROWID ASC LIMIT 1
                    """, arguments: [])
            },
            sourceMinIngestibleROWID: {
                try Int64.fetchOne(db, sql: """
                    SELECT ROWID FROM message WHERE date IS NOT NULL
                    ORDER BY ROWID ASC LIMIT 1
                    """)
            },
            mirrorGUID: { rowid in
                try self.dbQueue.read { mirror in
                    try String.fetchOne(
                        mirror,
                        sql: "SELECT guid FROM message_meta WHERE rowid = ?",
                        arguments: [rowid]
                    )
                }
            }
        )
        verificationLock.lock()
        verificationCache = VerificationSnapshot(
            lastIndexed: lastIndexed, liveMax: liveMax,
            verdict: outcome.verdict,
            verifiedLow: outcome.verifiedLow,
            verifiedHigh: outcome.verifiedHigh,
            mirrorMinROWID: mirrorMin
        )
        verificationLock.unlock()
        return outcome.verdict
    }

    /// One (ROWID, guid) row from `sql`, or nil.
    private static func point(
        _ db: Database, sql: String, arguments: StatementArguments
    ) throws -> SourceIdentityFingerprint.Point? {
        guard let row = try Row.fetchOne(db, sql: sql, arguments: arguments),
              let rowid: Int64 = row["ROWID"],
              let guid: String = row["guid"]
        else { return nil }
        return .init(rowid: rowid, guid: guid)
    }

    /// Drop the cached verdict. Called around mirror wipes so a rebuild
    /// that lands on coincidentally identical (checkpoint, source max)
    /// numbers cannot inherit a pre-wipe verdict.
    public func invalidateSourceVerification() {
        verificationLock.lock()
        verificationCache = nil
        syncSnapshot = nil
        editStampGateCache = nil
        verificationLock.unlock()
    }

    /// Serve-time edit-stamp parity for the whole mirror, evaluated INSIDE
    /// the attached serving transaction. The per-row parity clause keeps a
    /// stale body from being SERVED, but an edit that makes a row NEWLY
    /// match a query has no mirror FTS row carrying the new text at all —
    /// a ready mirror then returns zero while the source holds the match,
    /// from the first search through exhaustion (Codex round 11 finding
    /// 16). A live maximum stamp ABOVE the ingested watermark means some
    /// body on file predates an edit; refuse the mirror for this query and
    /// let the caller's source fallback serve it. Rewinds are provenance
    /// violations handled elsewhere; this gate is only about lag.
    public func attachedEditStampCurrent(
        _ db: Database,
        schema: String = "idx",
        liveStampExpr: String
    ) throws -> Bool {
        let stamped = try String.fetchOne(db, sql: """
            SELECT value FROM \(schema).index_state WHERE key = ?
            """, arguments: [StateKey.lastEditIngestStamp.rawValue])
            .flatMap(Int64.init) ?? 0
        let dataVersion = try Int64.fetchOne(db, sql: "PRAGMA data_version") ?? -1
        verificationLock.lock()
        if editStampConnection === db, let cached = editStampGateCache,
           cached.dataVersion == dataVersion, cached.stamped == stamped {
            verificationLock.unlock()
            return cached.verdict
        }
        verificationLock.unlock()
        let liveMax = try Int64.fetchOne(db, sql: """
            SELECT COALESCE(MAX(\(liveStampExpr)), 0) FROM main.message m
            """) ?? 0
        let verdict = liveMax <= stamped
        verificationLock.lock()
        editStampConnection = db
        editStampGateCache = (dataVersion, stamped, verdict)
        verificationLock.unlock()
        return verdict
    }

    struct VerdictOutcome {
        let verdict: Bool
        /// The source rows a positive verdict matched (nil on negative
        /// verdicts or a vacuous fingerprint). Cached for the cheap
        /// per-consultation re-validation.
        let verifiedLow: SourceIdentityFingerprint.Point?
        let verifiedHigh: SourceIdentityFingerprint.Point?

        static let stale = VerdictOutcome(verdict: false, verifiedLow: nil, verifiedHigh: nil)
    }

    /// Connection-agnostic verdict core, shared by the store-level verifier
    /// (separate mirror and source connections) and the query-time attached
    /// verifier (ONE connection with the mirror ATTACHed). The logic must
    /// be identical in both or the two gates would disagree about the same
    /// state; parameterizing the lookups is what keeps it single-sourced.
    ///
    /// Probe eligibility rules:
    ///   - GUID probes require `guid IS NOT NULL AND date IS NOT NULL` —
    ///     the ingest's `PendingRow` requires a date, so a dateless GUID
    ///     row has no mirror row and probing it would demand the
    ///     impossible (rebuild loop).
    ///   - The BOUNDARY check (`sourceMinIngestibleROWID` vs the mirror's
    ///     lowest ROWID) requires only a date — ingest accepts GUID-less
    ///     dated rows, so a restored GUID-less prefix row is real indexable
    ///     content the mirror is missing.
    static func sourceIdentityVerdict(
        fingerprint: SourceIdentityFingerprint,
        mirrorMinROWID: Int64?,
        lastIndexed: Int64,
        liveMax: Int64,
        sourceHighestEligible: (Int64) throws -> SourceIdentityFingerprint.Point?,
        sourceLowestEligible: () throws -> SourceIdentityFingerprint.Point?,
        sourceMinIngestibleROWID: () throws -> Int64?,
        mirrorGUID: (Int64) throws -> String?
    ) rethrows -> VerdictOutcome {
        // ROLLBACK: the source's max ROWID fell below what the mirror
        // ingested. Even when the surviving overlap matches (an older copy
        // of the SAME database), the mirror holds rows the source no longer
        // has, and the restored AUTOINCREMENT sequence will re-issue those
        // ROWIDs to future messages — exactly the wrong-chat hazard. This
        // check precedes the vacuous-fingerprint shortcut: a mirror whose
        // rows all lack GUIDs cannot prove identity, but a shrunken source
        // max is damning on its own.
        if liveMax < lastIndexed { return .stale }
        if let high = fingerprint.high, liveMax < high.rowid { return .stale }

        // RESTORED PREFIX: indexable source rows BELOW the mirror's lowest
        // row can only appear via restore/replacement (ROWIDs allocate
        // upward), and the ROWID-keyed catch-up can never reach them —
        // without a rebuild they would stay silently unsearchable forever.
        // Checked before the vacuous shortcut for the same reason as
        // rollback, and with ingest (date-only) eligibility.
        if let mirrorMin = mirrorMinROWID,
           let sourceMin = try sourceMinIngestibleROWID(),
           sourceMin < mirrorMin {
            return .stale
        }

        // Nothing mirrored (or nothing attributable) → nothing to contradict.
        guard fingerprint.low != nil || fingerprint.high != nil else {
            return VerdictOutcome(verdict: true, verifiedLow: nil, verifiedHigh: nil)
        }

        var verifiedHigh: SourceIdentityFingerprint.Point?
        if let high = fingerprint.high {
            // The source's highest surviving eligible row within the
            // mirror's range. Common case: exactly the mirror's high point
            // — one lookup, direct compare. If the source kept NOTHING at
            // or below the mirror's checkpoint, every mirrored row is
            // unaccounted for → stale.
            guard let probe = try sourceHighestEligible(high.rowid)
            else { return .stale }
            if probe.rowid == high.rowid {
                guard probe.guid == high.guid else { return .stale }
            } else {
                guard let mirrored = try mirrorGUID(probe.rowid),
                      mirrored == probe.guid else { return .stale }
            }
            verifiedHigh = probe
        }

        var verifiedLow: SourceIdentityFingerprint.Point?
        if let low = fingerprint.low {
            // The source's GLOBALLY lowest GUID-eligible row. Three cases:
            //   - below the mirror's GUID anchor: a GUID row where the
            //     mirror has none (its own minimality says so) →
            //     divergence → stale;
            //   - at the anchor: GUIDs must match;
            //   - above the anchor: retention pruning moved it upward —
            //     fine, as long as the mirror agrees on whatever survived.
            guard let probe = try sourceLowestEligible()
            else { return .stale }
            if probe.rowid < low.rowid {
                return .stale
            } else if probe.rowid == low.rowid {
                guard probe.guid == low.guid else { return .stale }
            } else if probe.rowid <= lastIndexed {
                guard let mirrored = try mirrorGUID(probe.rowid),
                      mirrored == probe.guid else { return .stale }
            }
            // probe.rowid > lastIndexed: the source's oldest surviving row
            // is newer than everything the mirror ingested — only reachable
            // when the whole mirrored range was pruned, which the high
            // probe already rejected.
            verifiedLow = probe
        }

        return VerdictOutcome(
            verdict: true, verifiedLow: verifiedLow, verifiedHigh: verifiedHigh
        )
    }

    /// Query-time identity gate over ONE connection where the mirror is
    /// ATTACHed (schema `idx`) alongside the live chat.db (`main`). Run it
    /// inside the SAME transaction as the result SELECT that follows: the
    /// verdict and the served rows are then bound to a single snapshot of
    /// both databases, which makes every cross-snapshot race (ready verdict
    /// → replace → SELECT; rollback between MAX read and probes)
    /// structurally impossible rather than merely narrow. No caching here —
    /// about six point lookups per query, microseconds against an index the
    /// query is about to scan anyway. The cached store-level gate remains
    /// the cheap pre-filter deciding whether to ATTEMPT the mirror path.
    ///
    /// Returns false for "do not serve from this mirror" — including a
    /// zero/absent checkpoint (missing or mid-wipe index).
    public static func verifyAttachedSourceIdentity(
        _ db: Database,
        schema: String = "idx",
        handleIdentity: String? = nil,
        handleChangeCounter: UInt32? = nil
    ) throws -> Bool {
        let lastIndexed = try Int64.fetchOne(db, sql: """
            SELECT CAST(value AS INTEGER) FROM \(schema).index_state WHERE key = ?
            """, arguments: [StateKey.lastIndexedROWID.rawValue]) ?? 0
        if lastIndexed == 0 { return false }
        // A pending (disk-recorded) rebuild request refuses serving here
        // too — the in-memory shadow is covered by the freshness pre-filter.
        if try String.fetchOne(db, sql: """
            SELECT value FROM \(schema).index_state WHERE key = ?
            """, arguments: [StateKey.rebuildRequested.rawValue]) == "1" {
            return false
        }
        // File-identity binding: the mirror was built FROM a specific file;
        // a caller serving through a handle opened on a DIFFERENT file (a
        // swap while the app was closed) must not join this mirror's bodies
        // to that source, even when every content probe agrees. A mirror
        // with NO stamp was never bound to any file at all — refuse until
        // catch-up adopts or rebuilds (the legacy cold-swap hole).
        let stampedIdentity = try String.fetchOne(db, sql: """
            SELECT value FROM \(schema).index_state WHERE key = ?
            """, arguments: [StateKey.sourceFileIdentity.rawValue])
        guard let stampedIdentity, !stampedIdentity.isEmpty else { return false }
        if let handleIdentity, !handleIdentity.isEmpty,
           stampedIdentity != handleIdentity {
            return false
        }
        // AUTOINCREMENT sequence watermark, read in THIS transaction's
        // snapshot: it grows with every insert on a live database and
        // rewinds on a restore — including WAL restores the header counter
        // can't see. (sqlite_sequence only exists when some table is
        // AUTOINCREMENT — real chat.db's message table is; fixtures that
        // aren't simply skip the check.)
        if let stampedSeq = try String.fetchOne(db, sql: """
               SELECT value FROM \(schema).index_state WHERE key = ?
               """, arguments: [StateKey.sourceRowSequence.rawValue])
               .flatMap(Int64.init),
           try Int.fetchOne(db, sql: """
               SELECT COUNT(*) FROM main.sqlite_master
               WHERE type = 'table' AND name = 'sqlite_sequence'
               """) ?? 0 > 0,
           let liveSeq = try Int64.fetchOne(db, sql: """
               SELECT seq FROM main.sqlite_sequence WHERE name = 'message'
               """),
           liveSeq < stampedSeq {
            return false
        }
        // Change-counter watermark: a rewound counter proves a restore
        // that kept the inode. The caller reads the live counter from the
        // file header just before serving.
        if let handleChangeCounter,
           let stampedCounter = try String.fetchOne(db, sql: """
               SELECT value FROM \(schema).index_state WHERE key = ?
               """, arguments: [StateKey.sourceChangeCounter.rawValue])
               .flatMap(UInt32.init),
           handleChangeCounter < stampedCounter {
            return false
        }
        let liveMax = try Int64.fetchOne(
            db, sql: "SELECT MAX(ROWID) FROM main.message"
        ) ?? 0
        // SERVING requires checkpoint PARITY, not just identity: a message
        // appended after the caller's `.ready` pre-filter but before this
        // snapshot opened is real, searchable source content the mirror
        // does not hold yet — identity alone would bless an FTS result
        // that silently misses it (same `last >= live` rule `freshness`
        // applies; the catch-up verifier tolerates growth because its job
        // is to INGEST the growth, not serve around it).
        if liveMax > lastIndexed { return false }

        let fingerprint = SourceIdentityFingerprint(
            low: try point(db, sql: """
                SELECT rowid AS ROWID, guid FROM \(schema).message_meta
                WHERE guid IS NOT NULL ORDER BY rowid ASC LIMIT 1
                """, arguments: []),
            high: try point(db, sql: """
                SELECT rowid AS ROWID, guid FROM \(schema).message_meta
                WHERE guid IS NOT NULL ORDER BY rowid DESC LIMIT 1
                """, arguments: [])
        )
        let mirrorMin = try Int64.fetchOne(
            db, sql: "SELECT MIN(rowid) FROM \(schema).message_meta"
        )

        let outcome = try sourceIdentityVerdict(
            fingerprint: fingerprint,
            mirrorMinROWID: mirrorMin,
            lastIndexed: lastIndexed,
            liveMax: liveMax,
            sourceHighestEligible: { boundary in
                try point(db, sql: """
                    SELECT ROWID, guid FROM main.message
                    WHERE ROWID <= ? AND guid IS NOT NULL AND date IS NOT NULL
                    ORDER BY ROWID DESC LIMIT 1
                    """, arguments: [boundary])
            },
            sourceLowestEligible: {
                try point(db, sql: """
                    SELECT ROWID, guid FROM main.message
                    WHERE guid IS NOT NULL AND date IS NOT NULL
                    ORDER BY ROWID ASC LIMIT 1
                    """, arguments: [])
            },
            sourceMinIngestibleROWID: {
                try Int64.fetchOne(db, sql: """
                    SELECT ROWID FROM main.message WHERE date IS NOT NULL
                    ORDER BY ROWID ASC LIMIT 1
                    """)
            },
            mirrorGUID: { rowid in
                try String.fetchOne(
                    db,
                    sql: "SELECT guid FROM \(schema).message_meta WHERE rowid = ?",
                    arguments: [rowid]
                )
            }
        )
        return outcome.verdict
    }
}
