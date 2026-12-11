//
//  IndexBuilder.swift
//  Hourglass
//
//  Builds the FTS5 mirror from chat.db. Two entry points:
//    - `buildFullIndex` — first-launch pass over every message row.
//    - `catchUp` — incremental, picks up rows whose ROWID > last_indexed_rowid.
//
//  Both share the same row pipeline: decode body via `AttributedBodyDecoder`,
//  insert into FTS + denormalized meta in a single transaction batch.
//
//  Concurrency
//  -----------
//  Builder is `Sendable` so it can be handed to a detached background task.
//  We open a fresh read-only connection to chat.db here rather than reusing
//  the shared `ChatDatabase` queue, because GRDB's `DatabaseQueue` serializes
//  all access through a single internal queue — and the indexer's long scan
//  would block UI queries running on the same shared queue.
//
//  Progress reporting
//  ------------------
//  `progress` callback is called periodically (every `progressEvery` rows)
//  with cumulative count + the estimated total, so a UI banner can show a
//  determinate bar. Always called on a background thread; the SearchViewModel
//  marshals to MainActor.
//

import Foundation
import GRDB

public struct IndexProgress: Sendable {
    public let indexed: Int64
    public let total: Int64?
    public init(indexed: Int64, total: Int64?) {
        self.indexed = indexed
        self.total = total
    }
}

public enum IndexBuilder {

    /// How many rows go into a single INSERT transaction. Bigger = faster but
    /// more memory. 5000 keeps memory steady at <50MB even on a half-million
    /// row build.
    public static let batchSize: Int = 5000

    /// Emit progress every N rows. 5000 is roughly 1% of a 525k DB — good UX.
    public static let progressEvery: Int64 = 5000

    /// Check whether `message_attachment_join` exists in the source DB.
    /// Old fixtures and pathologically pruned chat.db files may not have it.
    /// In that case we skip the `has_attachment` denormalization (it just
    /// stays 0 for every row); attachment-based filters still work at query
    /// time via the actual join on chat.db.
    private static func sourceHasAttachmentJoin(_ srcQueue: DatabaseQueue) -> Bool {
        (try? srcQueue.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT 1 FROM sqlite_master
                WHERE type = 'table' AND name = 'message_attachment_join'
                """) ?? false
        }) ?? false
    }

    /// Check whether `message.balloon_bundle_id` exists in the source DB.
    /// Modern macOS chat.db files have it; very old or fixture DBs may not.
    /// When missing, we substitute a NULL literal so the same SELECT works.
    private static func sourceHasBalloonBundle(_ srcQueue: DatabaseQueue) -> Bool {
        (try? srcQueue.read { db in
            let row = try Row.fetchOne(db, sql: "PRAGMA table_info(message)")
            _ = row
            let rows = try Row.fetchAll(db, sql: "PRAGMA table_info(message)")
            for r in rows {
                let name: String? = r["name"]
                if name == "balloon_bundle_id" { return true }
            }
            return false
        }) ?? false
    }

    /// Which edit-stamp columns the source schema carries (older macOS
    /// lacks them; fixtures vary).
    static func sourceEditColumns(_ srcQueue: DatabaseQueue) -> (edited: Bool, retracted: Bool) {
        (try? srcQueue.read { db in
            let rows = try Row.fetchAll(db, sql: "PRAGMA table_info(message)")
            var edited = false
            var retracted = false
            for r in rows {
                let name: String? = r["name"]
                if name == "date_edited" { edited = true }
                if name == "date_retracted" { retracted = true }
            }
            return (edited, retracted)
        }) ?? (false, false)
    }

    /// SQL expression for a source row's edit stamp — max of the edit and
    /// retract stamps the schema actually carries, 0 when it carries
    /// neither. MUST stay in lockstep with `FTSSearcher`'s live-side
    /// parity expression: serving compares the live value against the
    /// ingested `message_meta.edit_stamp` byte-for-byte.
    static func editStampExpr(_ editColumns: (edited: Bool, retracted: Bool)) -> String {
        switch (editColumns.edited, editColumns.retracted) {
        case (true, true):
            return "MAX(COALESCE(m.date_edited, 0), COALESCE(m.date_retracted, 0))"
        case (true, false):
            return "COALESCE(m.date_edited, 0)"
        case (false, true):
            return "COALESCE(m.date_retracted, 0)"
        case (false, false):
            return "0"
        }
    }

    /// Content watermarks of ONE source snapshot. All three only ever grow
    /// on a live database:
    ///  - `rowSequence` (AUTOINCREMENT seq) grows with every insert and is
    ///    visible through the connection even in WAL mode — the header
    ///    change counter is NOT (it can sit still through checkpoints);
    ///  - `rowCount` may shrink (deletes), but it cannot GROW while the
    ///    sequence stands still — that impossible transition means old
    ///    rows came back, i.e. a restore after deletions;
    ///  - `maxEditStamp` (max over date_edited/date_retracted) grows with
    ///    every Messages edit/unsend; a rewind means a restore taken
    ///    before those edits.
    struct SourceWatermarks {
        let rowSequence: Int64?
        let rowCount: Int64
        let maxEditStamp: Int64
        /// Identity sums over EVERY ROWID in the snapshot (linear and
        /// double-modded quadratic). Count/sequence deltas bound how much
        /// the table may GROW, but a prune plus a resurrection plus an
        /// append can net to deltas any ordinary tick produces (Codex
        /// round 10). The next tick compares these sums restricted to the
        /// stamped checkpoint: any mismatch is either a legitimate prune
        /// or a resurrection, distinguished by an exact subset merge
        /// against the mirror's rowids.
        let rowIDSum: Int64
        let rowIDSqSum: Int64
    }

    /// Per-row identity digest: a weighted character sum over the GUID's
    /// first twelve characters (uniformly random UUID hex in real chat.db),
    /// with a quadratic-ROWID fallback for GUID-less rows. The watermark
    /// row-identity sums use it because ANY fixed arithmetic in ROWID is
    /// locally polynomial — Prouhet–Tarry–Escott families give natural
    /// prune/resurrect sets whose power sums cancel at every degree, while
    /// adjacent rows' GUIDs are uncorrelated (collision ≈ 1/1e9 per
    /// family).
    static let rowIdentityDigestExpr = """
        (COALESCE(
            unicode(substr(guid, 1, 1)) * 134217689 +
            unicode(substr(guid, 2, 1)) * 67108859 +
            unicode(substr(guid, 3, 1)) * 33554393 +
            unicode(substr(guid, 4, 1)) * 16777213 +
            unicode(substr(guid, 5, 1)) * 8388593 +
            unicode(substr(guid, 6, 1)) * 4194301 +
            unicode(substr(guid, 7, 1)) * 2097143 +
            unicode(substr(guid, 8, 1)) * 1048573 +
            unicode(substr(guid, 9, 1)) * 524287 +
            unicode(substr(guid, 10, 1)) * 262139 +
            unicode(substr(guid, 11, 1)) * 131071 +
            unicode(substr(guid, 12, 1)) * 65521,
            ((ROWID % 1048573) * (ROWID % 1048573)) % 1000000007
        ) % 1000000007)
        """

    static func sourceWatermarks(
        _ db: Database,
        editColumns: (edited: Bool, retracted: Bool)
    ) throws -> SourceWatermarks {
        let hasSeqTable = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM sqlite_master
            WHERE type = 'table' AND name = 'sqlite_sequence'
            """) ?? 0 > 0
        let seq: Int64? = hasSeqTable
            ? try Int64.fetchOne(
                db, sql: "SELECT seq FROM sqlite_sequence WHERE name = 'message'"
              )
            : nil
        let editedExpr = editColumns.edited
            ? "COALESCE(MAX(COALESCE(date_edited, 0)), 0)" : "0"
        let retractExpr = editColumns.retracted
            ? "COALESCE(MAX(COALESCE(date_retracted, 0)), 0)" : "0"
        let row = try Row.fetchOne(db, sql: """
            SELECT COUNT(*) AS n, \(editedExpr) AS e, \(retractExpr) AS r,
                   COALESCE(SUM(ROWID), 0) AS ids,
                   COALESCE(SUM(\(rowIdentityDigestExpr)), 0) AS idsq
            FROM message
            """)
        let count = (row?["n"] as Int64?) ?? 0
        let maxStamp = max((row?["e"] as Int64?) ?? 0, (row?["r"] as Int64?) ?? 0)
        return SourceWatermarks(
            rowSequence: seq, rowCount: count, maxEditStamp: maxStamp,
            rowIDSum: (row?["ids"] as Int64?) ?? 0,
            rowIDSqSum: (row?["idsq"] as Int64?) ?? 0
        )
    }

    /// Persist the snapshot's watermarks. `advanceEditIngest` is true only
    /// when every row stamped beyond the previous watermark was actually
    /// re-ingested from this snapshot — the FTS serve path EXCLUDES rows
    /// stamped past this value, so advancing it without re-reading those
    /// bodies would re-admit stale mirror content.
    static func stampSourceWatermarks(
        _ watermarks: SourceWatermarks,
        store: IndexStore,
        advanceEditIngest: Bool
    ) throws {
        if let seq = watermarks.rowSequence {
            try store.setState(.sourceRowSequence, value: "\(seq)")
        }
        try store.setState(.sourceRowCount, value: "\(watermarks.rowCount)")
        try store.setState(.sourceRowIDSum, value: "\(watermarks.rowIDSum)")
        try store.setState(.sourceRowIDSqSum, value: "\(watermarks.rowIDSqSum)")
        if advanceEditIngest {
            try store.setState(.lastEditIngestStamp, value: "\(watermarks.maxEditStamp)")
        }
    }

    /// Full reindex. Wipes any existing rows and starts from scratch.
    ///
    /// Returns the total number of rows indexed. Throws on any DB error;
    /// caller decides whether to delete the file and retry or fall back to
    /// the INSTR path. The transaction is per-batch so a partial failure
    /// halfway through still produces a usable (but incomplete) index.
    public static func buildFullIndex(
        chatDBURL: URL,
        store: IndexStore,
        progress: (@Sendable (IndexProgress) -> Void)? = nil
    ) throws -> Int64 {
        // Wipe and recreate so we get a clean ROWID match between source and
        // mirror. Use DELETE instead of DROP to keep schema/state.
        try store.dbQueue.write { db in
            try IndexStore.bumpWindowGeneration(db: db)
            try db.execute(sql: "DELETE FROM messages_fts")
            try db.execute(sql: "DELETE FROM message_meta")
            try db.execute(sql: "DELETE FROM window_member")
            try db.execute(sql: "DELETE FROM window_fts")
            try db.execute(sql: "DELETE FROM conversation_window")
            // A fresh mirror has no outstanding repairs and no orphans.
            try db.execute(sql: "DELETE FROM pending_window_repair")
            try db.execute(sql: "DELETE FROM edit_stamp_orphans")
            try IndexStore.setState(db: db, key: .lastIndexedROWID, value: "0")
            try IndexStore.setState(db: db, key: .lastWindowedROWID, value: "0")
            // The rebuild this wipe begins satisfies any pending
            // provenance-suspect request — clear it with the wipe so a
            // crash between can only err toward ANOTHER rebuild.
            try IndexStore.setState(db: db, key: .rebuildRequested, value: "0")
        }
        // The wipe changed what the mirror describes; any cached identity
        // verdict is about rows that no longer exist. Without this, a
        // rebuild that lands on coincidentally identical (checkpoint,
        // source-max) numbers could inherit a pre-wipe NEGATIVE verdict
        // and keep reporting `.stale` against a now-healthy mirror.
        store.invalidateSourceVerification()

        // Provenance sandwich: capture the FILE identity and change counter
        // BEFORE opening the source. The stamp at the end is only written
        // when the end-of-build stat agrees — a file renamed over the path
        // mid-build must not get the replacement's identity recorded
        // against the old file's rows (Codex round 7).
        let identityAtStart = Self.sourceFileIdentity(of: chatDBURL)
        let counterAtStart = Self.sourceChangeCounter(of: chatDBURL)

        // Open a private read-only connection to the source. Sharing the
        // main app's `ChatDatabase.dbQueue` here would serialize every UI
        // search against the indexer, defeating the point of running in the
        // background.
        var srcConfig = Configuration()
        srcConfig.readonly = true
        srcConfig.busyMode = .timeout(2.0)
        let src = try DatabaseQueue(path: chatDBURL.path, configuration: srcConfig)
        let hasAttachJoin = sourceHasAttachmentJoin(src)
        let hasBalloonBundle = sourceHasBalloonBundle(src)
        let editCols = sourceEditColumns(src)
        var snapshotWatermarks: SourceWatermarks?

        // Total — quick scan to size the progress bar. The query takes ~2s
        // on the full DB; we tolerate that for the user-visible "indexing
        // 525,000 of 525,000" rather than the indeterminate spinner.
        let total: Int64 = (try? src.read { db in
            try Int64.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM message"
            )
        }) ?? 0

        progress?(IndexProgress(indexed: 0, total: total))

        var indexed: Int64 = 0
        var maxROWIDSeen: Int64 = 0

        let hasAttachExpr = hasAttachJoin
            ? """
              COALESCE((
                  SELECT 1 FROM message_attachment_join mj
                  WHERE mj.message_id = m.ROWID
                  LIMIT 1
              ), 0)
              """
            : "0"
        let balloonExpr = hasBalloonBundle ? "m.balloon_bundle_id" : "NULL"
        let stampExpr = editStampExpr(editCols)

        // Stream the source rows in ROWID order so we can checkpoint
        // `last_indexed_rowid` incrementally. Use a cursor with batch fetch
        // to keep memory bounded.
        try src.read { srcDB in
            // Watermarks come from the SAME snapshot the rows do — a stamp
            // computed in a later read could describe edits whose bodies
            // this build never saw, and the serve-side exclusion keys on it.
            snapshotWatermarks = try sourceWatermarks(srcDB, editColumns: editCols)
            let cursor = try Row.fetchCursor(
                srcDB,
                sql: """
                SELECT
                    m.ROWID                    AS message_id,
                    m.guid                     AS guid,
                    m.text                     AS text,
                    m.attributedBody           AS attributedBody,
                    m.date                     AS date,
                    m.is_from_me               AS is_from_me,
                    m.handle_id                AS handle_id,
                    m.associated_message_type  AS associated_message_type,
                    \(balloonExpr)             AS balloon_bundle_id,
                    cmj.chat_id                AS chat_id,
                    \(hasAttachExpr)           AS has_attachment,
                    \(stampExpr)              AS edit_stamp
                FROM message m
                LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                ORDER BY m.ROWID ASC
                """
            )

            // GRDB's `Row.fetchCursor` reuses internal buffers between
            // iterations — values from a previous row are invalidated when
            // we advance. We snapshot each row into a pure-Swift struct
            // (`PendingRow`) right at fetch time, then batch-write those.
            var batch: [PendingRow] = []
            batch.reserveCapacity(batchSize)
            while let row = try cursor.next() {
                guard let pr = PendingRow(from: row) else { continue }
                // Flush at ROWID boundaries only: one message emits one row
                // PER CHAT it joins, and the checkpoint commits WITH the
                // batch — splitting a message's join rows across batches
                // would let a crash-recovery resume strictly above a
                // half-ingested message, freezing it on whichever join
                // landed in the committed batch (a clean build keeps the
                // LAST join).
                if batch.count >= batchSize, batch.last?.rowid != pr.rowid {
                    let (n, maxR) = try writeBatch(batch, store: store, advanceCheckpoint: true)
                    indexed += n
                    maxROWIDSeen = max(maxROWIDSeen, maxR)
                    batch.removeAll(keepingCapacity: true)
                    progress?(IndexProgress(indexed: indexed, total: total))
                }
                batch.append(pr)
            }
            if !batch.isEmpty {
                let (n, maxR) = try writeBatch(batch, store: store, advanceCheckpoint: true)
                indexed += n
                maxROWIDSeen = max(maxROWIDSeen, maxR)
                progress?(IndexProgress(indexed: indexed, total: total))
            }
        }

        // Stamp the wall-clock as a diagnostic.
        // Build the generic conversation-window FTS after the per-message
        // mirror is complete. Dense vectors are intentionally backfilled by
        // IndexSync in small utility-priority batches, so first-launch exact
        // search is not held hostage by semantic indexing.
        _ = try ConversationWindowIndexer.rebuildAll(store: store)
        let iso = ISO8601DateFormatter().string(from: Date())
        try store.setState(.lastFullReindexAt, value: iso)
        // Content watermarks describe what the mirror now HOLDS (the
        // ingest snapshot) — stamped regardless of file stability; the
        // snapshot ingested fully, so edit ingest advances.
        if let snapshotWatermarks {
            try stampSourceWatermarks(
                snapshotWatermarks, store: store, advanceEditIngest: true
            )
        }
        // Bind the mirror to the FILE it was just built from — identity
        // (dev:ino) AND the SQLite change counter, which only ever grows
        // on a given database, so a future rewind proves a restore even
        // when the inode survived (cp over the file). Stamp ONLY when the
        // end-of-build stat matches the start-of-build stat: a file
        // renamed over the path mid-build would otherwise get ITS identity
        // recorded against the old file's rows. On mismatch, leave the
        // provenance-suspect request armed so the next catch-up rebuilds.
        let identityAtEnd = Self.sourceFileIdentity(of: chatDBURL)
        let counterAtEnd = Self.sourceChangeCounter(of: chatDBURL)
        if let identity = identityAtEnd {
            if identity == identityAtStart,
               (counterAtEnd ?? 0) >= (counterAtStart ?? 0) {
                try store.setState(.sourceFileIdentity, value: identity)
                if let counter = counterAtEnd {
                    try store.setState(.sourceChangeCounter, value: "\(counter)")
                }
                // This build satisfies any pending provenance-suspect
                // request (the wipe cleared the disk flag; release the
                // in-memory shadow).
                store.clearInMemoryRebuildRequest()
            } else {
                // The file changed UNDER the build. The rows just written
                // may describe the old file; keep the mirror provenance-
                // suspect so the next catch-up rebuilds from whatever is
                // at the path then.
                store.requestRebuild()
            }
        } else {
            // Unstattable file (shouldn't happen for one we just read):
            // nothing to stamp or judge; don't spin rebuild loops over it.
            store.clearInMemoryRebuildRequest()
        }

        // Mirror now describes the source we just read; drop any verdict
        // cached mid-build so the next check verifies the finished state.
        store.invalidateSourceVerification()
        return indexed
    }

    /// Incremental catch-up. Ingests rows whose `ROWID > lastIndexedROWID`,
    /// re-ingests rows whose edit stamps advanced, and polices content
    /// provenance. Cheap when nothing has changed (one `MAX(ROWID)` plus a
    /// metadata watermark scan).
    ///
    /// `allowProvenanceRetry` is internal: after a successful adoption the
    /// pass reruns ONCE over the adopted provenance; a second violation in
    /// that rerun rebuilds instead of recursing.
    public static func catchUp(
        chatDBURL: URL,
        store: IndexStore,
        progress: (@Sendable (IndexProgress) -> Void)? = nil,
        allowProvenanceRetry: Bool = true
    ) throws -> Int64 {
        let last = try store.lastIndexedROWID()

        // A checkpoint-zero store that nonetheless CONTAINS rows is a
        // legacy crash artifact: an older build could commit a batch and
        // die before the separate checkpoint write (today the checkpoint
        // advances inside the batch transaction, so new builds cannot
        // produce this state). Those rows' provenance is unknowable —
        // replaying `ROWID > 0` over them with INSERT OR REPLACE keeps
        // any row the CURRENT source lacks, splicing databases if the
        // source changed across the crash. Rebuild from scratch.
        if last == 0, try store.hasMirrorRows() {
            return try buildFullIndex(
                chatDBURL: chatDBURL, store: store, progress: progress
            )
        }

        // Provenance-suspect flag (set when the chat.db FILE was replaced
        // under a live handle): a restored backup can pass every content
        // probe — same endpoints, same max — while an interior same-GUID
        // body differs, and rows below the checkpoint never re-ingest.
        // Only a rebuild restores the guarantee.
        if store.isRebuildRequested() {
            return try buildFullIndex(
                chatDBURL: chatDBURL, store: store, progress: progress
            )
        }

        // File provenance binding, for replacements NO live hook ever saw
        // (the swap happened while the app was closed, or before this
        // store existed). Three triggers, same response:
        //   - identity (dev:ino) differs from the stamp — rename/move swap;
        //   - change counter REWOUND below the stamp — restore that kept
        //     the inode (cp over the file); the counter only grows on a
        //     given database;
        //   - no stamp at all (legacy store) — provenance never proven.
        // The evidence is not a verdict: a restored IDENTICAL backup must
        // not torch the dense-vector corpus (round-1's identical-content
        // guarantee). Each trigger runs the full CONTENT comparison
        // through the exact ingestion transform: equivalent mirrors adopt
        // the new provenance in place; ANY divergence — including the
        // interior same-GUID body swap sampling provably cannot see —
        // rebuilds from scratch. Until one or the other happens, serving
        // refuses the mirror (freshness/attached gates check the stamps).
        let identityAtStart = sourceFileIdentity(of: chatDBURL)
        let counterAtStart = sourceChangeCounter(of: chatDBURL)
        if let current = identityAtStart {
            let stamped = try store.state(.sourceFileIdentity)
            let stampedCounter = try store.state(.sourceChangeCounter)
                .flatMap { UInt32($0) }
            let identityChanged = (stamped?.isEmpty == false) && stamped != current
            let counterRewound: Bool
            if let stampedCounter, let counterAtStart {
                counterRewound = counterAtStart < stampedCounter
            } else {
                counterRewound = false
            }
            let unstamped = stamped == nil || stamped?.isEmpty == true
            if identityChanged || counterRewound || unstamped {
                let comparison = try sourceMatchesMirror(
                    chatDBURL: chatDBURL, store: store, upTo: last
                )
                if comparison.matches {
                    try store.setState(.sourceFileIdentity, value: current)
                    if let counterAtStart {
                        try store.setState(
                            .sourceChangeCounter, value: "\(counterAtStart)"
                        )
                    }
                    // Identical content means every stamped row's body is
                    // already what the mirror holds — the watermarks from
                    // the comparison's own snapshot may advance.
                    if let watermarks = comparison.watermarks {
                        try stampSourceWatermarks(
                            watermarks, store: store, advanceEditIngest: true
                        )
                    }
                } else {
                    return try buildFullIndex(
                        chatDBURL: chatDBURL, store: store, progress: progress
                    )
                }
            }
        }

        var srcConfig = Configuration()
        srcConfig.readonly = true
        srcConfig.busyMode = .timeout(2.0)
        let src = try DatabaseQueue(path: chatDBURL.path, configuration: srcConfig)
        let hasAttachJoin = sourceHasAttachmentJoin(src)
        let hasBalloonBundle = sourceHasBalloonBundle(src)
        let editCols = sourceEditColumns(src)

        let hasAttachExpr = hasAttachJoin
            ? """
              COALESCE((
                  SELECT 1 FROM message_attachment_join mj
                  WHERE mj.message_id = m.ROWID
                  LIMIT 1
              ), 0)
              """
            : "0"
        let balloonExpr = hasBalloonBundle ? "m.balloon_bundle_id" : "NULL"
        let stampExpr = editStampExpr(editCols)

        var indexed: Int64 = 0
        var maxROWIDSeen: Int64 = last
        var sameSource = true
        var liveMax: Int64 = 0
        var provenanceViolation = false
        var snapshotWatermarks: SourceWatermarks?
        var editIngestAdvanced = false
        var editAffectedChats: Set<Int64> = []

        // ONE source read transaction covers the identity gate AND the
        // ingest cursor. The gate (Codex audit P1 #3) must run BEFORE the
        // parity shortcut and before any ingest: appending a replacement
        // DB's rows onto an old mirror splices two databases together, the
        // parity shortcut would bless a replaced same-max DB as ready, and
        // a rolled-back source would read as "nothing new" while the mirror
        // serves rows the source no longer has. And it must share the
        // ingest's snapshot: verifying one snapshot and ingesting another
        // lets an in-place replacement slip between the two — once the
        // spliced row is interior to the probe points, no later endpoint
        // verification can see it. One forced (uncached) verification per
        // sync tick — a few point lookups — keeps the mid-run replacement
        // window bounded by the sync cadence while query-time checks stay
        // on the cached verdict.
        try src.read { srcDB in
            liveMax = try Int64.fetchOne(
                srcDB, sql: "SELECT MAX(ROWID) FROM message"
            ) ?? 0
            // Snapshot watermarks + impossible-transition checks, in the
            // SAME snapshot everything below reads. These catch restores
            // the file-level evidence can't: WAL keeps the header counter
            // still, and an inode-preserving restore has the right file —
            // but the AUTOINCREMENT sequence can only grow, the row count
            // cannot grow while the sequence stands still, and edit stamps
            // never rewind (Codex round 8).
            let watermarks = try sourceWatermarks(srcDB, editColumns: editCols)
            snapshotWatermarks = watermarks
            let stampedEdit = store.stampedInt64(.lastEditIngestStamp) ?? 0
            if last > 0 {
                if let stampedSeq = store.stampedInt64(.sourceRowSequence),
                   let seqNow = watermarks.rowSequence {
                    if seqNow < stampedSeq {
                        provenanceViolation = true
                        return
                    }
                    // DELTA comparison, not just the stood-still case: the
                    // row count may grow by AT MOST the sequence's growth.
                    // Restoring one pruned row and appending one new one
                    // moved both by compatible absolutes but count by +2
                    // against sequence +1, and the old equality-only check
                    // waved it through (Codex round 9).
                    if let stampedCount = store.stampedInt64(.sourceRowCount),
                       watermarks.rowCount - stampedCount > seqNow - stampedSeq {
                        provenanceViolation = true
                        return
                    }
                } else if let stampedCount = store.stampedInt64(.sourceRowCount),
                          watermarks.rowCount - stampedCount > max(0, liveMax - last) {
                    // No AUTOINCREMENT sequence (foreign schema): bound the
                    // growth by new ROWID headroom instead. Ordinary
                    // appends allocate above MAX(ROWID); more new rows than
                    // that means rows materialized below the checkpoint.
                    provenanceViolation = true
                    return
                }
                if watermarks.maxEditStamp < stampedEdit {
                    provenanceViolation = true
                    return
                }
                // Row-identity sums below the checkpoint. Count/sequence
                // DELTAS bound growth, but a prune + a resurrection + an
                // append nets to deltas any ordinary tick produces (Codex
                // round 10: FTS stayed one row short through three ticks;
                // an ignored duplicate insert even supplied the sequence
                // movement without a row). The sums pin WHICH rowids exist
                // at or below the stamped checkpoint; on mismatch, an
                // exact merge against the mirror separates legitimate
                // prunes (mirror keeps pruned rows) from resurrections
                // (live row the mirror never ingested = restore).
                if let stampedIDSum = store.stampedInt64(.sourceRowIDSum),
                   let stampedIDSq = store.stampedInt64(.sourceRowIDSqSum) {
                    let below = try Row.fetchOne(srcDB, sql: """
                        SELECT COALESCE(SUM(ROWID), 0) AS s,
                               COALESCE(SUM(\(rowIdentityDigestExpr)), 0) AS q
                        FROM message WHERE ROWID <= \(last)
                        """)
                    let liveIDSum = (below?["s"] as Int64?) ?? 0
                    let liveIDSq = (below?["q"] as Int64?) ?? 0
                    if liveIDSum != stampedIDSum || liveIDSq != stampedIDSq {
                        let mirrorIDs: [Int64] = try store.dbQueue.read { db in
                            try Int64.fetchAll(db, sql: """
                                SELECT rowid FROM message_meta
                                WHERE rowid <= \(last) ORDER BY rowid ASC
                                """)
                        }
                        var i = 0
                        // `date IS NOT NULL` mirrors ingestion eligibility:
                        // a dateless row is never mirrored (PendingRow
                        // requires a date), so it can never prove the
                        // mirror is missing anything — demanding it forced
                        // a spurious full rebuild after ordinary retention
                        // pruning walked the probe onto one.
                        let liveIDs = try Int64.fetchCursor(srcDB, sql: """
                            SELECT ROWID FROM message
                            WHERE ROWID <= \(last) AND date IS NOT NULL
                            ORDER BY ROWID ASC
                            """)
                        while let lid = try liveIDs.next() {
                            while i < mirrorIDs.count, mirrorIDs[i] < lid { i += 1 }
                            guard i < mirrorIDs.count, mirrorIDs[i] == lid else {
                                provenanceViolation = true
                                return
                            }
                            i += 1
                        }
                        // Subset holds: a prune, not a restore. The
                        // end-of-pass stamping records the new sums.
                    }
                }
            }
            if last > 0 {
                sameSource = try store.verifySourceIdentity(
                    sourceConnection: srcDB,
                    liveMax: liveMax,
                    lastIndexed: last,
                    force: true
                )
                if !sameSource { return }
            }

            // PER-ROW edit-stamp reconciliation: Messages edits/unsends
            // change bodies IN PLACE on rows below the checkpoint, which
            // the tail cursor never revisits. The old trigger compared only
            // the GLOBAL max stamp, so a delayed iCloud edit whose stamp
            // landed at or below the already-ingested maximum was never
            // re-read — and the serve-path parity clause then dropped that
            // row from mirror results FOREVER (Codex round 9: 24 of 25
            // matches through three ticks). Reconcile per row instead:
            // compare a cheap live signature of all stamped rows against
            // the mirror's per-row stamps, and when they disagree re-ingest
            // every mismatched row — stamps that advanced, stamps the
            // mirror never saw, AND stamps that vanished live.
            if editCols.edited || editCols.retracted {
                let windowsSteady = (try store.lastWindowedROWID()) >= last
                // Signature terms bind each stamp TO ITS ROW (rowid × stamp
                // under two coprime moduli): plain stamp sums are multiset
                // sums, and a prune of one stamped row plus a delayed edit
                // carrying the SAME stamp to a different row leaves count
                // and both sums unchanged while the mirror serves the old
                // body (Codex round 10). Mirror-side rows whose live
                // counterpart was pruned are tracked in edit_stamp_orphans
                // and excluded, so a prune doesn't force the full per-row
                // comparison on every quiet tick.
                let liveSig = try Row.fetchOne(srcDB, sql: """
                    SELECT COUNT(*) AS n,
                           COALESCE(SUM(((rowid % 1000000007) * (stamp % 1000000007)) % 1000000007), 0) AS s1,
                           COALESCE(SUM(((rowid % 998244353) * (stamp % 998244353)) % 998244353), 0)  AS s2
                    FROM (
                        SELECT m.ROWID AS rowid, \(stampExpr) AS stamp
                        FROM message m
                        WHERE m.ROWID <= \(last)
                    ) WHERE stamp <> 0
                    """)
                let mirrorSig = try store.dbQueue.read { db in
                    try Row.fetchOne(db, sql: """
                        SELECT COUNT(*) AS n,
                               COALESCE(SUM(((rowid % 1000000007) * (edit_stamp % 1000000007)) % 1000000007), 0) AS s1,
                               COALESCE(SUM(((rowid % 998244353) * (edit_stamp % 998244353)) % 998244353), 0)  AS s2
                        FROM message_meta
                        WHERE edit_stamp <> 0 AND rowid <= \(last)
                          AND rowid NOT IN (SELECT rowid FROM edit_stamp_orphans)
                        """)
                }
                let signaturesAgree =
                    (liveSig?["n"] as Int64?) == (mirrorSig?["n"] as Int64?) &&
                    (liveSig?["s1"] as Int64?) == (mirrorSig?["s1"] as Int64?) &&
                    (liveSig?["s2"] as Int64?) == (mirrorSig?["s2"] as Int64?)
                if signaturesAgree {
                    editIngestAdvanced = true
                } else if windowsSteady {
                    // Mirror side: every stamped row's (rowid, stamp).
                    // Edited/unsent messages are a sliver of any store, so
                    // this stays small even on large archives.
                    var mirrorStamps: [Int64: Int64] = try store.dbQueue.read { db in
                        var out: [Int64: Int64] = [:]
                        let rows = try Row.fetchCursor(db, sql: """
                            SELECT rowid, edit_stamp FROM message_meta
                            WHERE edit_stamp <> 0 AND rowid <= \(last)
                              AND rowid NOT IN (SELECT rowid FROM edit_stamp_orphans)
                            """)
                        while let r = try rows.next() {
                            out[r["rowid"]] = r["edit_stamp"]
                        }
                        return out
                    }
                    var mismatched: [Int64] = []
                    let liveCursor = try Row.fetchCursor(srcDB, sql: """
                        SELECT m.ROWID AS rowid, \(stampExpr) AS stamp
                        FROM message m
                        WHERE m.ROWID <= \(last) AND \(stampExpr) <> 0
                        ORDER BY m.ROWID ASC
                        """)
                    while let r = try liveCursor.next() {
                        let rowid: Int64 = r["rowid"]
                        let stamp: Int64 = r["stamp"]
                        if mirrorStamps.removeValue(forKey: rowid) != stamp {
                            mismatched.append(rowid)
                        }
                    }
                    // Left over: stamped in the mirror, no longer stamped
                    // live — re-ingest resets their stamp (and body) too.
                    mismatched.append(contentsOf: mirrorStamps.keys)

                    // DURABLE bookkeeping, committed BEFORE the body
                    // re-ingest: which chats need their windows rebuilt
                    // (both the row's NEW live chats and its OLD mirror
                    // chat — an edit + re-home must repair the former chat
                    // too, or it keeps nominating by text it no longer
                    // contains), and which mirror stamps are orphans (no
                    // live row). A process exit after the body write but
                    // before the window rebuild must find the obligation
                    // on disk — in round 10 it lived only in process
                    // memory, and the stale window survived every
                    // caught-up tick.
                    var orphanIDs: [Int64] = []
                    var repairChats: Set<Int64> = []
                    var reIngestIDs: [Int64] = []
                    var scanIndex = 0
                    while scanIndex < mismatched.count {
                        let chunk = mismatched[scanIndex ..< min(scanIndex + 400, mismatched.count)]
                        scanIndex += 400
                        let idList = chunk.map(String.init).joined(separator: ",")
                        let liveExisting = Set(try Int64.fetchAll(srcDB, sql: """
                            SELECT ROWID FROM message WHERE ROWID IN (\(idList))
                            """))
                        for id in chunk {
                            if liveExisting.contains(id) {
                                reIngestIDs.append(id)
                            } else {
                                orphanIDs.append(id)
                            }
                        }
                        let newChats = try Int64.fetchAll(srcDB, sql: """
                            SELECT DISTINCT chat_id FROM chat_message_join
                            WHERE message_id IN (\(idList)) AND chat_id IS NOT NULL
                            """)
                        repairChats.formUnion(newChats)
                        let oldChats = try store.dbQueue.read { db in
                            try Int64.fetchAll(db, sql: """
                                SELECT DISTINCT chat_id FROM message_meta
                                WHERE rowid IN (\(idList)) AND chat_id IS NOT NULL
                                """)
                        }
                        repairChats.formUnion(oldChats)
                    }
                    try store.dbQueue.write { db in
                        for chat in repairChats {
                            try db.execute(
                                sql: "INSERT OR IGNORE INTO pending_window_repair(chat_id) VALUES (?)",
                                arguments: [chat]
                            )
                        }
                        for orphan in orphanIDs {
                            try db.execute(
                                sql: "INSERT OR IGNORE INTO edit_stamp_orphans(rowid) VALUES (?)",
                                arguments: [orphan]
                            )
                        }
                        if !reIngestIDs.isEmpty {
                            // A formerly-pruned row that re-ingests again
                            // rejoins the signature.
                            let list = reIngestIDs.map(String.init).joined(separator: ",")
                            try db.execute(
                                sql: "DELETE FROM edit_stamp_orphans WHERE rowid IN (\(list))"
                            )
                        }
                    }
                    editAffectedChats.formUnion(repairChats)

                    var index = 0
                    while index < reIngestIDs.count {
                        let chunk = reIngestIDs[index ..< min(index + 400, reIngestIDs.count)]
                        index += 400
                        let idList = chunk.map(String.init).joined(separator: ",")
                        let editCursor = try Row.fetchCursor(
                            srcDB,
                            sql: """
                            SELECT
                                m.ROWID                    AS message_id,
                                m.guid                     AS guid,
                                m.text                     AS text,
                                m.attributedBody           AS attributedBody,
                                m.date                     AS date,
                                m.is_from_me               AS is_from_me,
                                m.handle_id                AS handle_id,
                                m.associated_message_type  AS associated_message_type,
                                \(balloonExpr)             AS balloon_bundle_id,
                                cmj.chat_id                AS chat_id,
                                \(hasAttachExpr)           AS has_attachment,
                                \(stampExpr)              AS edit_stamp
                            FROM message m
                            LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                            WHERE m.ROWID IN (\(idList))
                            ORDER BY m.ROWID ASC
                            """
                        )
                        var editBatch: [PendingRow] = []
                        while let row = try editCursor.next() {
                            guard let pr = PendingRow(from: row) else { continue }
                            editBatch.append(pr)
                        }
                        if !editBatch.isEmpty {
                            _ = try writeBatch(editBatch, store: store)
                        }
                    }
                    editIngestAdvanced = true
                }
                // Windows mid-recovery with a pending mismatch: skip (the
                // parity clause keeps serving sound, just less complete)
                // and leave the watermark alone so nothing records this
                // snapshot as reconciled.
            } else {
                editIngestAdvanced = true
            }

            if liveMax <= last { return }

            let toCatchUp = liveMax - last
            progress?(IndexProgress(indexed: 0, total: toCatchUp))

            let cursor = try Row.fetchCursor(
                srcDB,
                sql: """
                SELECT
                    m.ROWID                    AS message_id,
                    m.guid                     AS guid,
                    m.text                     AS text,
                    m.attributedBody           AS attributedBody,
                    m.date                     AS date,
                    m.is_from_me               AS is_from_me,
                    m.handle_id                AS handle_id,
                    m.associated_message_type  AS associated_message_type,
                    \(balloonExpr)             AS balloon_bundle_id,
                    cmj.chat_id                AS chat_id,
                    \(hasAttachExpr)           AS has_attachment,
                    \(stampExpr)              AS edit_stamp
                FROM message m
                LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                WHERE m.ROWID > ?
                ORDER BY m.ROWID ASC
                """,
                arguments: [last]
            )

            var batch: [PendingRow] = []
            batch.reserveCapacity(batchSize)
            while let row = try cursor.next() {
                guard let pr = PendingRow(from: row) else { continue }
                // ROWID-boundary flush — same reasoning as buildFullIndex:
                // never split one message's per-chat join rows across
                // checkpointed batches.
                if batch.count >= batchSize, batch.last?.rowid != pr.rowid {
                    let (n, maxR) = try writeBatch(batch, store: store, advanceCheckpoint: true)
                    indexed += n
                    maxROWIDSeen = max(maxROWIDSeen, maxR)
                    batch.removeAll(keepingCapacity: true)
                    progress?(IndexProgress(indexed: indexed, total: toCatchUp))
                }
                batch.append(pr)
            }
            if !batch.isEmpty {
                let (n, maxR) = try writeBatch(batch, store: store, advanceCheckpoint: true)
                indexed += n
                maxROWIDSeen = max(maxROWIDSeen, maxR)
                progress?(IndexProgress(indexed: indexed, total: toCatchUp))
            }
        }

        if provenanceViolation {
            // An impossible content transition (sequence rewind, count up
            // with sequence still, edit-stamp rewind) — a restore no file
            // evidence caught. Same response as the file triggers: adopt
            // if the content proves identical, rebuild otherwise, then run
            // ONE clean pass over the adopted provenance.
            let comparison = try sourceMatchesMirror(
                chatDBURL: chatDBURL, store: store, upTo: last
            )
            if allowProvenanceRetry, comparison.matches {
                if let identity = sourceFileIdentity(of: chatDBURL) {
                    try store.setState(.sourceFileIdentity, value: identity)
                }
                if let counter = sourceChangeCounter(of: chatDBURL) {
                    try store.setState(.sourceChangeCounter, value: "\(counter)")
                }
                if let watermarks = comparison.watermarks {
                    try stampSourceWatermarks(
                        watermarks, store: store, advanceEditIngest: true
                    )
                }
                store.invalidateSourceVerification()
                return try catchUp(
                    chatDBURL: chatDBURL, store: store, progress: progress,
                    allowProvenanceRetry: false
                )
            }
            return try buildFullIndex(
                chatDBURL: chatDBURL, store: store, progress: progress
            )
        }

        if !sameSource {
            // Full wipe + rebuild through the one existing path, which
            // also resets the window checkpoint inside the wipe and
            // re-stamps algorithm version + checkpoint atomically at the
            // end — the window state cannot disagree with the mirror.
            return try buildFullIndex(
                chatDBURL: chatDBURL, store: store, progress: progress
            )
        }

        // Advance the change-counter watermark, sandwiched like the build
        // stamp: only when the file at the path is still the one this pass
        // started on (same identity, counter not rewound). A swap mid-pass
        // keeps the old watermark, so the next pass's rewind/identity
        // check re-judges it.
        if let identityAtStart,
           sourceFileIdentity(of: chatDBURL) == identityAtStart {
            let counterAtEnd = sourceChangeCounter(of: chatDBURL)
            if let counterAtEnd, counterAtEnd >= (counterAtStart ?? 0) {
                try store.setState(.sourceChangeCounter, value: "\(counterAtEnd)")
            }
        }

        // Content watermarks from this pass's snapshot. Edit ingest only
        // advances when the stamped-newer bodies were actually re-read —
        // the serve path keys its exclusion on that value.
        if let snapshotWatermarks {
            try stampSourceWatermarks(
                snapshotWatermarks, store: store,
                advanceEditIngest: editIngestAdvanced
            )
        }

        // Window bodies for edited rows: the message mirror above is now
        // current, but `window_fts` still carries the pre-edit text —
        // leaving a window nominable by content that no longer exists.
        // Rebuild the affected chats' windows from the reconciled mirror.
        // The union with the DURABLE obligation table picks up repairs a
        // previous process recorded but never finished (crash or write
        // failure between the body commit and the window rebuild) — the
        // in-memory set alone lost them while every checkpoint read as
        // caught-up (Codex round 10).
        var repairChats = editAffectedChats
        if let pending = try? store.dbQueue.read({ db in
            try Int64.fetchAll(db, sql: "SELECT chat_id FROM pending_window_repair")
        }) {
            repairChats.formUnion(pending)
        }
        if !repairChats.isEmpty {
            try ConversationWindowIndexer.refreshChatsAfterEdit(
                repairChats, store: store
            )
        }

        if liveMax <= last {
            // A process can terminate after message FTS commits but before
            // the window checkpoint advances — and a store written by an
            // older window algorithm stays damaged even at full checkpoint
            // parity, because no new rowid ever reaches the incremental
            // rebuild. The window catch-up repairs both states instead of
            // leaving hybrid retrieval degraded forever.
            try catchUpWindows(store: store, indexedThrough: last)
            return 0   // Nothing new.
        }
        // The window phase resumes from the windows' own checkpoint rather
        // than from `last`: a prior pass can commit message-FTS batches and
        // then die before its window phase finishes, leaving rows between
        // `lastWindowedROWID` and `last` unwindowed. Keying the resume on
        // `last` would skip exactly those rows' chats and then advance the
        // window checkpoint past them — silently shrinking semantic search
        // (Codex audit P1 #4). In the healthy steady state the checkpoints
        // agree and this is the ordinary tail update over just the new rows.
        try catchUpWindows(store: store, indexedThrough: maxROWIDSeen)
        return indexed
    }

    /// Bring conversation windows to parity with message FTS, resuming from
    /// the windows' own checkpoint (`lastWindowedROWID`) instead of the
    /// message checkpoint, so an interrupted pass loses no chat: every chat
    /// touched by a row past the window checkpoint — including rows an
    /// earlier pass indexed but never windowed — gets a tail rebuild before
    /// the checkpoint moves.
    ///
    /// Why the targeted resume is safe to re-run from any crash point:
    /// `lastWindowedROWID > 0` is only ever published after a window pass
    /// completed every affected chat (`rebuildAll` resets it to 0 inside
    /// its wipe transaction; `rebuildChats` advances it only after its last
    /// chat commits), and each chat's tail rebuild is a single transaction
    /// that also replaces stale windows referencing rows past the resume
    /// boundary. So at `W = lastWindowedROWID`, the corpus is a clean-
    /// equivalent build through `W` plus, at worst, whole-chat updates a
    /// killed pass already committed — and re-running those chats' tail
    /// rebuilds from `W` is idempotent (no duplicate windows, same final
    /// membership as a from-scratch build). Chats with no row past `W`
    /// are already at their clean state and stay untouched, keeping their
    /// window rows and backfilled embeddings.
    ///
    /// The targeted resume is only provable under two preconditions, each
    /// guarded by a full-rebuild fallback: the persisted algorithm/
    /// provenance stamp must be current (older stamps cannot vouch for
    /// either their windows or their checkpoint), and the checkpoint must
    /// be nonzero (an interrupted full rebuild can leave a partial prefix
    /// of some chat's windows, about which the per-chat tail resume can
    /// prove nothing). One further hazard is a gap row whose chat
    /// assignment changed in the mirror between passes (the recent-window
    /// refresh re-snapshots rows in place): the row's former chat can hold
    /// a committed window referencing it while owning no mirror row past
    /// the checkpoint, so no tail rebuild would ever visit it — detected
    /// below and likewise sent to the full rebuild. Mutations of rows at
    /// or below the checkpoint remain the pre-existing, documented
    /// `refreshRecentWindow` limitation: windows reflect them only when a
    /// future edit hook rebuilds the windows that reference edited rows.
    private static func catchUpWindows(
        store: IndexStore,
        indexedThrough: Int64
    ) throws {
        // Read the stamp with `try`, not `try?`: a transient read error
        // must surface and retry on the next sync pass, not masquerade
        // as a missing stamp and discard a healthy window corpus. The
        // version check precedes every shortcut below — checkpoint parity
        // or a chat-less gap must not postpone the one-time migration or
        // publish readiness over a legacy corpus.
        let stampedVersion = try store.state(.windowAlgorithmVersion)
            .flatMap(Int.init) ?? 1
        if stampedVersion < ConversationWindowIndexer.algorithmVersion {
            _ = try ConversationWindowIndexer.rebuildAll(store: store)
            return
        }
        let windowedThrough = try store.lastWindowedROWID()
        guard windowedThrough < indexedThrough else { return }
        if windowedThrough == 0 {
            _ = try ConversationWindowIndexer.rebuildAll(store: store)
            return
        }
        // NOT INDEXED pins the rowid-range seek: the planner otherwise
        // satisfies DISTINCT via a walk of the whole chat_id index, which
        // costs ~300k VM steps against a 100k-row mirror for a one-row
        // gap versus a few dozen for the range plus a temp b-tree.
        let affectedChats: Set<Int64> = try store.dbQueue.read { db in
            Set(try Int64.fetchAll(db, sql: """
                SELECT DISTINCT chat_id
                FROM message_meta NOT INDEXED
                WHERE rowid > ? AND chat_id IS NOT NULL
            """, arguments: [windowedThrough]))
        }
        // Chats whose committed windows reference rows past the checkpoint
        // are the ones an interrupted pass already rebuilt; each must own
        // a mirror row past the checkpoint (so its tail rebuild replaces
        // that stale state), or its gap row was re-homed to another chat
        // and only a full rebuild can restore clean equivalence. The probe
        // ranges over `idx_window_member_message`: it returns nothing in
        // steady state, and in an append-only recovery it returns only
        // chats an interrupted pass already rebuilt — each of which also
        // owns mirror rows past the checkpoint, so the subtraction stays
        // empty and no spurious full rebuild occurs.
        let staleWindowChats: Set<Int64> = try store.dbQueue.read { db in
            Set(try Int64.fetchAll(db, sql: """
                SELECT DISTINCT cw.chat_id
                FROM window_member wm
                JOIN conversation_window cw ON cw.id = wm.window_id
                WHERE wm.message_rowid > ?
            """, arguments: [windowedThrough]))
        }
        if !staleWindowChats.subtracting(affectedChats).isEmpty {
            _ = try ConversationWindowIndexer.rebuildAll(store: store)
            return
        }
        if affectedChats.isEmpty {
            // Rows without a chat are never windowed by any build path, so
            // the corpus already equals a clean build; record the parity.
            try store.setState(.lastWindowedROWID, value: String(indexedThrough))
        } else {
            _ = try ConversationWindowIndexer.rebuildChats(
                affectedChats,
                store: store,
                afterRowID: windowedThrough
            )
        }
    }

    /// Re-emit the mirror rows for the past `days` of messages, in case
    /// chat.db mutated existing rows. Codex audit M3 (2026-05-25): the
    /// pure-rowid catch-up path only sees NEW rows. Edits to recent
    /// messages (e.g. iMessage's edit-message feature, attachment
    /// metadata updates, reaction state changes) won't be reflected in
    /// the FTS body / type / attachment metadata until something blows
    /// the index away. This method re-snapshots the last `days` of
    /// rows via `INSERT OR REPLACE`, overwriting any stale mirror
    /// entries with the current source values.
    ///
    /// Cheap: ~30 days of messages is small relative to all-time, and
    /// the rest of the mirror is untouched. Callers can run it on a
    /// timer (e.g. once per launch / every N minutes).
    public static func refreshRecentWindow(
        chatDBURL: URL,
        store: IndexStore,
        days: Int = 30
    ) throws -> Int64 {
        // The targeted window recovery (`catchUpWindows`) is provable only
        // while the mirror stays append-only between the window checkpoint
        // and message FTS: re-snapshotting a gap row here can re-home it
        // to another chat, stranding a committed window that the former
        // chat's tail rebuild would never revisit (it can sit in an
        // earlier session than the chat's remaining gap rows), or — for a
        // blank-bodied row — shifting the stride grid without leaving any
        // membership for the stale-window probe to see. Defer the refresh
        // until window recovery has caught up: this is an hourly
        // best-effort pass, so edits simply land on a later cycle.
        if try store.lastWindowedROWID() < store.lastIndexedROWID() {
            return 0
        }
        var srcConfig = Configuration()
        srcConfig.readonly = true
        srcConfig.busyMode = .timeout(2.0)
        let src = try DatabaseQueue(path: chatDBURL.path, configuration: srcConfig)
        let hasAttachJoin = sourceHasAttachmentJoin(src)
        let hasBalloonBundle = sourceHasBalloonBundle(src)
        let editCols = sourceEditColumns(src)

        // Mac-epoch nanoseconds threshold = (now - days) in ns since
        // 2001-01-01 UTC. We use the broad nanosecond form; the dual-
        // format guard inside the SELECT handles legacy seconds rows.
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let cutoffNS = MessageDate.nanosecondsSinceMacEpoch(from: cutoff)
        let cutoffS = MessageDate.secondsSinceMacEpoch(from: cutoff)

        let hasAttachExpr = hasAttachJoin
            ? """
              COALESCE((
                  SELECT 1 FROM message_attachment_join mj
                  WHERE mj.message_id = m.ROWID
                  LIMIT 1
              ), 0)
              """
            : "0"
        let balloonExpr = hasBalloonBundle ? "m.balloon_bundle_id" : "NULL"
        let stampExpr = editStampExpr(editCols)

        var refreshed: Int64 = 0
        var recentRepairChats: Set<Int64> = []
        // Rows whose edit stamp CHANGES in this refresh leave their windows
        // stale: this hourly pass used to ingest the new stamp silently, so
        // the per-row reconciliation never fired again and `window_fts`
        // kept nominating by the pre-edit text through every caught-up tick
        // (Codex round 10). Record the repair obligation DURABLY — both the
        // row's new chat and its OLD mirror chat (an edit + re-home must
        // repair the former home too) — before the body write commits.
        func recordRepairObligations(_ batch: [PendingRow]) throws {
            let ids = Set(batch.map(\.rowid))
            guard !ids.isEmpty else { return }
            let idList = ids.map(String.init).joined(separator: ",")
            let prior: [Int64: (stamp: Int64, chat: Int64?)] = try store.dbQueue.read { db in
                var out: [Int64: (Int64, Int64?)] = [:]
                let rows = try Row.fetchCursor(db, sql: """
                    SELECT rowid, edit_stamp, chat_id FROM message_meta
                    WHERE rowid IN (\(idList))
                    """)
                while let r = try rows.next() {
                    out[r["rowid"]] = ((r["edit_stamp"] as Int64?) ?? 0, r["chat_id"])
                }
                return out
            }
            var chats: Set<Int64> = []
            for pr in batch {
                // Rows the mirror has never seen belong to the tail
                // rebuild, not an edit repair.
                guard let old = prior[pr.rowid], old.stamp != pr.editStamp else { continue }
                if let chat = pr.chatID { chats.insert(chat) }
                if let chat = old.chat { chats.insert(chat) }
            }
            guard !chats.isEmpty else { return }
            recentRepairChats.formUnion(chats)
            try store.dbQueue.write { db in
                for chat in chats {
                    try db.execute(
                        sql: "INSERT OR IGNORE INTO pending_window_repair(chat_id) VALUES (?)",
                        arguments: [chat]
                    )
                }
            }
        }
        try src.read { srcDB in
            // Identity gate, in the SAME snapshot the cursor below reads:
            // re-snapshotting rows from a REPLACED source would overwrite
            // recent mirror rows with new-source values while the rest of
            // the mirror keeps old-source rows — a mixed corpus no
            // fingerprint could vouch for, and one a verification run
            // against a different snapshot could not rule out. Refuse to
            // write; the sync loop's own gate triggers the rebuild.
            if try !store.verifySourceIdentity(
                sourceConnection: srcDB, force: true
            ) {
                return
            }
            let cursor = try Row.fetchCursor(
                srcDB,
                sql: """
                SELECT
                    m.ROWID                    AS message_id,
                    m.guid                     AS guid,
                    m.text                     AS text,
                    m.attributedBody           AS attributedBody,
                    m.date                     AS date,
                    m.is_from_me               AS is_from_me,
                    m.handle_id                AS handle_id,
                    m.associated_message_type  AS associated_message_type,
                    \(balloonExpr)             AS balloon_bundle_id,
                    cmj.chat_id                AS chat_id,
                    \(hasAttachExpr)           AS has_attachment,
                    \(stampExpr)              AS edit_stamp
                FROM message m
                LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                WHERE (m.date > 1000000000000 AND m.date >= ?)
                   OR (m.date <= 1000000000000 AND m.date >= ?)
                """,
                arguments: [cutoffNS, cutoffS]
            )
            var batch: [PendingRow] = []
            batch.reserveCapacity(batchSize)
            while let row = try cursor.next() {
                guard let pr = PendingRow(from: row) else { continue }
                batch.append(pr)
                if batch.count >= batchSize {
                    try recordRepairObligations(batch)
                    let (n, _) = try writeBatch(batch, store: store)
                    refreshed += n
                    batch.removeAll(keepingCapacity: true)
                }
            }
            if !batch.isEmpty {
                try recordRepairObligations(batch)
                let (n, _) = try writeBatch(batch, store: store)
                refreshed += n
            }
        }
        // Existing-row edits are reflected immediately in message FTS.
        // Windows whose members' stamps moved are repaired right here from
        // the durable obligation set (bounded: only chats with an actual
        // stamp change, not every chat active in 30 days). Anything this
        // process doesn't finish is picked up by the next catch-up's union
        // over `pending_window_repair`.
        if !recentRepairChats.isEmpty {
            try ConversationWindowIndexer.refreshChatsAfterEdit(
                recentRepairChats, store: store
            )
        }
        return refreshed
    }

    // MARK: - Per-row snapshot

    /// Materialized copy of a single message row, decoupled from any GRDB
    /// cursor buffer. Snapshotting at fetch time is essential — `Row.fetchCursor`
    /// reuses an internal buffer across iterations, so any Row instance becomes
    /// invalid the moment the cursor advances. Holding onto Rows in an `Array`
    /// and reading their columns later silently yields NULL.
    struct PendingRow {
        let rowid: Int64
        let guid: String?
        let body: String        // already decoded
        let date: Int64
        let isFromMe: Int
        let chatID: Int64?
        let handleID: Int64?
        let amt: Int
        let balloonID: String?
        let hasAttachment: Int
        /// max(date_edited, date_retracted) of the snapshot this row was
        /// read from (0 when the schema lacks the columns). Persisted so
        /// serving can require LIVE parity per row.
        let editStamp: Int64

        init?(from row: Row) {
            // Eagerly copy every field. Use optional subscripts so a NULL
            // column produces nil rather than crashing.
            guard let rowid: Int64 = row["message_id"],
                  let date: Int64 = row["date"] else {
                return nil
            }
            self.rowid = rowid
            self.date = date
            self.guid = row["guid"]
            let text: String? = row["text"]
            let blob: Data? = row["attributedBody"]
            self.body = decodeBody(text: text, blob: blob)
            self.isFromMe = (row["is_from_me"] as Int?) ?? 0
            self.chatID = row["chat_id"]
            self.handleID = row["handle_id"]
            self.amt = (row["associated_message_type"] as Int?) ?? 0
            self.balloonID = row["balloon_bundle_id"]
            self.hasAttachment = (row["has_attachment"] as Int?) ?? 0
            self.editStamp = (row["edit_stamp"] as Int64?) ?? 0
        }
    }

    // MARK: - Per-batch write

    /// `"<device>:<inode>"` of the file at `url`, following symlinks, or
    /// nil when it can't be statted. Used ONLY as provenance evidence for
    /// scheduling rebuilds — never for serving verdicts.
    static func sourceFileIdentity(of url: URL) -> String? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return "\(UInt64(bitPattern: Int64(st.st_dev))):\(st.st_ino)"
    }

    /// SQLite's file-change counter (header bytes 24–27, big-endian). It
    /// only ever INCREASES on a given database — so a value BELOW the one
    /// the mirror stamped is hard provenance evidence of a restore, even
    /// when the restore preserved the inode (cp over the file) and every
    /// content probe agrees. CAUTION (Codex round 8, measured): in WAL
    /// mode the counter routinely does NOT advance — not even across
    /// TRUNCATE checkpoints — so a non-rewound counter proves nothing,
    /// and WAL restores are caught by the AUTOINCREMENT sequence watermark
    /// and the per-row edit-stamp parity instead.
    static func sourceChangeCounter(of url: URL) -> UInt32? {
        guard let handle = FileHandle(forReadingAtPath: url.path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 28), data.count >= 28 else {
            return nil
        }
        return data.withUnsafeBytes { raw -> UInt32 in
            let b = raw.bindMemory(to: UInt8.self)
            return (UInt32(b[24]) << 24) | (UInt32(b[25]) << 16)
                 | (UInt32(b[26]) << 8) | UInt32(b[27])
        }
    }

    /// Dry-run content comparison: does the mirror EXACTLY describe the
    /// source's rows up to the checkpoint, through the same ingestion
    /// transform a rebuild would apply (same SELECT, same join-collapse,
    /// same body decode)? Streams the source in ROWID order, compares in
    /// chunks against `message_meta` + `messages_fts`, and exits early on
    /// the first divergence. Ineligible rows (NULL date) are skipped on
    /// both sides, exactly as ingestion skips them; a final count check
    /// catches mirror rows the source no longer has.
    static func sourceMatchesMirror(
        chatDBURL: URL,
        store: IndexStore,
        upTo lastIndexed: Int64
    ) throws -> (matches: Bool, watermarks: SourceWatermarks?) {
        guard lastIndexed > 0 else {
            return (!(try store.hasMirrorRows()), nil)
        }
        var srcConfig = Configuration()
        srcConfig.readonly = true
        srcConfig.busyMode = .timeout(2.0)
        let src = try DatabaseQueue(path: chatDBURL.path, configuration: srcConfig)
        let hasAttachJoin = sourceHasAttachmentJoin(src)
        let hasBalloonBundle = sourceHasBalloonBundle(src)
        let editCols = sourceEditColumns(src)
        let hasAttachExpr = hasAttachJoin
            ? """
              COALESCE((
                  SELECT 1 FROM message_attachment_join mj
                  WHERE mj.message_id = m.ROWID
                  LIMIT 1
              ), 0)
              """
            : "0"
        let balloonExpr = hasBalloonBundle ? "m.balloon_bundle_id" : "NULL"
        let stampExpr = editStampExpr(editCols)

        let mirrorCount: Int64 = try store.dbQueue.read { db in
            try Int64.fetchOne(db, sql: "SELECT COUNT(*) FROM message_meta") ?? 0
        }

        /// Mirror rows for one chunk of ROWIDs: rowid → everything a
        /// rebuild would have written.
        struct MirrorRow {
            let guid: String?
            let body: String?
            let date: Int64
            let isFromMe: Int
            let chatID: Int64?
            let handleID: Int64?
            let amt: Int
            let balloonID: String?
            let hasAttachment: Int
            let editStamp: Int64
        }
        func mirrorChunk(_ ids: [Int64]) throws -> [Int64: MirrorRow] {
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            return try store.dbQueue.read { db in
                var out: [Int64: MirrorRow] = [:]
                let rows = try Row.fetchAll(db, sql: """
                    SELECT meta.rowid AS rowid, meta.guid AS guid,
                           meta.date AS date, meta.is_from_me AS is_from_me,
                           meta.chat_id AS chat_id, meta.handle_id AS handle_id,
                           meta.associated_message_type AS amt,
                           meta.has_attachment AS has_attachment,
                           meta.balloon_bundle_id AS balloon_bundle_id,
                           meta.edit_stamp AS edit_stamp,
                           (SELECT body FROM messages_fts f WHERE f.rowid = meta.rowid) AS body
                    FROM message_meta meta
                    WHERE meta.rowid IN (\(placeholders))
                    """, arguments: StatementArguments(ids))
                for row in rows {
                    guard let rowid: Int64 = row["rowid"],
                          let date: Int64 = row["date"] else { continue }
                    out[rowid] = MirrorRow(
                        guid: row["guid"] as String?,
                        body: row["body"] as String?,
                        date: date,
                        isFromMe: (row["is_from_me"] as Int?) ?? 0,
                        chatID: row["chat_id"] as Int64?,
                        handleID: row["handle_id"] as Int64?,
                        amt: (row["amt"] as Int?) ?? 0,
                        balloonID: row["balloon_bundle_id"] as String?,
                        hasAttachment: (row["has_attachment"] as Int?) ?? 0,
                        editStamp: (row["edit_stamp"] as Int64?) ?? 0
                    )
                }
                return out
            }
        }
        func chunkMatches(_ chunk: [PendingRow]) throws -> Bool {
            guard !chunk.isEmpty else { return true }
            let mirror = try mirrorChunk(chunk.map(\.rowid))
            guard mirror.count == chunk.count else { return false }
            for r in chunk {
                // Body equality is BYTE-level (UTF-8): Swift's String ==
                // is canonical-equivalence (NFC == NFD), and FTS5 indexes
                // the stored bytes — a replacement that swaps composed for
                // decomposed text produces different search results while
                // comparing "equal" as Strings (Codex round 7).
                guard let m = mirror[r.rowid],
                      m.guid == r.guid,
                      let mirrorBody = m.body,
                      mirrorBody.utf8.elementsEqual(r.body.utf8),
                      m.date == r.date,
                      m.isFromMe == r.isFromMe,
                      m.chatID == r.chatID,
                      m.handleID == r.handleID,
                      m.amt == r.amt,
                      m.balloonID == r.balloonID,
                      m.hasAttachment == r.hasAttachment,
                      m.editStamp == r.editStamp
                else { return false }
            }
            return true
        }

        var eligibleSeen: Int64 = 0
        var diverged = false
        var watermarks: SourceWatermarks?
        try src.read { srcDB in
            // Watermarks from the SAME snapshot being compared: an adopt
            // decision stamps them, and a stamp from any later read could
            // describe edits whose bodies this comparison never saw.
            watermarks = try sourceWatermarks(srcDB, editColumns: editCols)
            let cursor = try Row.fetchCursor(
                srcDB,
                sql: """
                SELECT
                    m.ROWID                    AS message_id,
                    m.guid                     AS guid,
                    m.text                     AS text,
                    m.attributedBody           AS attributedBody,
                    m.date                     AS date,
                    m.is_from_me               AS is_from_me,
                    m.handle_id                AS handle_id,
                    m.associated_message_type  AS associated_message_type,
                    \(balloonExpr)             AS balloon_bundle_id,
                    cmj.chat_id                AS chat_id,
                    \(hasAttachExpr)           AS has_attachment,
                    \(stampExpr)              AS edit_stamp
                FROM message m
                LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                WHERE m.ROWID <= ?
                ORDER BY m.ROWID ASC
                """,
                arguments: [lastIndexed]
            )
            // Collapse multi-join fanout exactly like a build: the LAST
            // join row per message ROWID is what writeBatch's
            // INSERT OR REPLACE leaves behind.
            var current: PendingRow?
            var chunk: [PendingRow] = []
            chunk.reserveCapacity(512)
            func emit(_ row: PendingRow) throws {
                eligibleSeen += 1
                chunk.append(row)
                if chunk.count >= 512 {
                    if try !chunkMatches(chunk) { diverged = true }
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            while let row = try cursor.next() {
                guard let pr = PendingRow(from: row) else { continue }
                if let held = current, held.rowid != pr.rowid {
                    try emit(held)
                }
                current = pr
                if diverged { break }
            }
            if !diverged, let held = current {
                try emit(held)
            }
            if !diverged, try !chunkMatches(chunk) { diverged = true }
        }
        if diverged { return (false, nil) }
        // Any leftover mirror rows describe messages this source does not
        // have (or has made ineligible) — that is divergence too.
        return (eligibleSeen == mirrorCount, watermarks)
    }

    /// Insert one batch worth of snapshotted rows into the mirror. Returns
    /// the number indexed and the highest ROWID seen in the batch.
    ///
    /// `advanceCheckpoint` commits `lastIndexedROWID` INSIDE the batch
    /// transaction (callers stream in ROWID order, so the batch max is the
    /// global max so far). A separate post-commit checkpoint write leaves a
    /// crash window where committed rows sit above a stale — or, after a
    /// wipe, zero — checkpoint; a zero checkpoint over real rows skips the
    /// identity gate and replays INSERT OR REPLACE over rows of unknowable
    /// provenance. Ingest passes advance it; the recent-row refresh (which
    /// re-emits rows at or below the checkpoint) must not.
    private static func writeBatch(
        _ rows: [PendingRow],
        store: IndexStore,
        advanceCheckpoint: Bool = false
    ) throws -> (count: Int64, maxROWID: Int64) {
        var count: Int64 = 0
        var maxROWID: Int64 = 0
        try store.dbQueue.write { db in
            let ftsStmt = try db.makeStatement(
                sql: "INSERT OR REPLACE INTO messages_fts(rowid, body) VALUES(?, ?)"
            )
            let metaStmt = try db.makeStatement(sql: """
                INSERT OR REPLACE INTO message_meta(
                    rowid, guid, date, is_from_me, chat_id, handle_id,
                    associated_message_type, has_attachment, balloon_bundle_id,
                    edit_stamp
                ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)

            for r in rows {
                try ftsStmt.execute(arguments: [r.rowid, r.body])
                try metaStmt.execute(arguments: [
                    r.rowid, r.guid, r.date, r.isFromMe, r.chatID,
                    r.handleID, r.amt, r.hasAttachment, r.balloonID,
                    r.editStamp
                ])
                count += 1
                if r.rowid > maxROWID { maxROWID = r.rowid }
            }
            if advanceCheckpoint, maxROWID > 0 {
                try IndexStore.setState(
                    db: db, key: .lastIndexedROWID, value: String(maxROWID)
                )
            }
        }
        return (count, maxROWID)
    }

    /// Decode the body for indexing. Same pipeline as `MessageSearch.search`
    /// — text column wins if non-empty, otherwise pass the blob through
    /// `AttributedBodyDecoder`.
    ///
    /// Indexing the empty string for body-less rows (image-only / sticker /
    /// removed messages) is correct: the FTS row still exists so the rowid
    /// is queryable for type-only filters, and any `MATCH` query on text
    /// will naturally miss it.
    static func decodeBody(text: String?, blob: Data?) -> String {
        if let text, !text.isEmpty { return text }
        return AttributedBodyDecoder.decode(blob)
    }
}
