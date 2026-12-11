//
//  ChatDatabase.swift
//  Hourglass
//
//  Opens `~/Library/Messages/chat.db` READ-ONLY and exposes a GRDB
//  `DatabaseQueue` for the rest of the app to query.
//
//  REQUIREMENTS
//  ============
//  - **Full Disk Access** must be granted to the running process. In a
//    distributed build, that means the user enables it for `Hourglass.app`
//    in System Settings → Privacy & Security → Full Disk Access. In dev, the
//    same is required for the launching shell or Xcode.
//  - We open the database in **read-only** mode (`.readOnly`) and never
//    perform writes. The live `chat.db` is owned by Messages.app and mutating
//    it would corrupt the user's history.
//
//  DESIGN
//  ======
//  - One `DatabaseQueue` per process. GRDB serializes access on a private
//    queue, so it's safe to share across threads.
//  - We use a `DatabaseQueue` (not a `DatabasePool`) because pools need WAL
//    write access, which we don't have on a foreign read-only DB.
//  - Errors at open are surfaced as `ChatDatabase.OpenError` so callers can
//    distinguish "no FDA granted" from "file missing" from "schema mismatch".
//

import Foundation
import GRDB

public final class ChatDatabase: @unchecked Sendable {

    public enum OpenError: Error, CustomStringConvertible {
        case fileMissing(URL)
        case accessDenied(URL, underlying: Error)
        case underlying(Error)

        public var description: String {
            switch self {
            case .fileMissing(let url):
                return "chat.db not found at \(url.path)"
            case .accessDenied(let url, let underlying):
                return """
                Could not open chat.db at \(url.path).
                This usually means Full Disk Access is not granted to the running process.
                Underlying error: \(underlying)
                """
            case .underlying(let err):
                return "chat.db open failed: \(err)"
            }
        }
    }

    public let dbQueue: DatabaseQueue
    public let url: URL

    /// Identity of the file this connection opened, captured at init.
    /// SQLite keeps reading the ORIGINAL file even after something renames
    /// a different database over its path; comparing against a fresh stat
    /// detects that displacement (`isDisplaced`).
    private let openedIdentity: (device: UInt64, inode: UInt64)?

    /// `"<device>:<inode>"` of the file THIS handle opened, in the same
    /// format `IndexBuilder.sourceFileIdentity(of:)` stamps into the
    /// mirror. Consumers compare the two to notice that the mirror was
    /// built from a different file than the one being served — including
    /// replacements that happened while the app was not running.
    public var openedFileIdentity: String? {
        openedIdentity.map { "\($0.device):\($0.inode)" }
    }

    /// Which edit-stamp columns `message` carries, detected once at open.
    /// Modern chat.db has both `date_edited` and `date_retracted`; older
    /// macOS and minimal fixtures may have neither. The FTS serve path
    /// uses this to exclude rows whose live stamp outruns what the mirror
    /// has re-ingested — schema-adaptive so the predicate never names a
    /// column the source lacks.
    public let editStampColumns: (edited: Bool, retracted: Bool)

    /// Default location of the user's chat.db.
    public static var defaultURL: URL {
        // TEST/BENCH SEAM (read-only): allow pointing the app at a copy of
        // chat.db in an UNPROTECTED location via `HOURGLASS_CHATDB`. macOS TCC
        // gates `~/Library/Messages` behind Full Disk Access, which is dropped
        // whenever a dev rebuild changes the code signature — so a freshly-built
        // GUI can't read the real DB without a manual re-grant. Pointing at a
        // /tmp copy lets us exercise the real load + render pipeline (e.g. to
        // measure scroll perf) without touching the user's FDA settings. The DB
        // is opened read-only regardless; this only changes WHERE we read from.
        if let override = ProcessInfo.processInfo.environment["HOURGLASS_CHATDB"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: false)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appending(path: "Library/Messages/chat.db", directoryHint: .notDirectory)
    }

    public init(url: URL = ChatDatabase.defaultURL) throws {
        self.url = url

        // Verify the file is reachable before letting GRDB's error message
        // become the only signal — we want to distinguish "file missing" from
        // "permission denied" cleanly.
        if !FileManager.default.fileExists(atPath: url.path) {
            throw OpenError.fileMissing(url)
        }
        self.openedIdentity = Self.fileIdentity(atPath: url.path)

        var config = Configuration()
        config.readonly = true
        // Defensive: even though `readonly=true` blocks writes, ensure no
        // implicit transactions try to create journal/shm/wal files we
        // don't have permission to.
        config.busyMode = .timeout(2.0)
        // The row-digest SQL function backs every continuity signature the
        // search path computes on this connection (interval checksums, FTS
        // gate parity) — registering is read-only and per-connection.
        config.prepareDatabase { db in RowDigest.register(db) }

        let dbQueue: DatabaseQueue
        do {
            dbQueue = try DatabaseQueue(path: url.path, configuration: config)
        } catch let error as DatabaseError where error.resultCode == .SQLITE_AUTH
            || error.resultCode == .SQLITE_PERM
            || error.resultCode == .SQLITE_CANTOPEN {
            throw OpenError.accessDenied(url, underlying: error)
        } catch {
            // POSIX errno 1 (EPERM) / 13 (EACCES) usually means TCC denial.
            let ns = error as NSError
            if ns.domain == NSPOSIXErrorDomain && (ns.code == 1 || ns.code == 13) {
                throw OpenError.accessDenied(url, underlying: error)
            }
            throw OpenError.underlying(error)
        }
        self.dbQueue = dbQueue
        self.editStampColumns = (try? dbQueue.read { db -> (Bool, Bool) in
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

    /// Lightweight smoke test — returns the highest `message.ROWID` in the DB,
    /// or throws. Use to verify the connection is healthy and FDA is granted.
    public func maxMessageRowID() throws -> Int64 {
        try dbQueue.read { db in
            try Int64.fetchOne(db, sql: "SELECT MAX(ROWID) FROM message") ?? 0
        }
    }

    // MARK: - File displacement

    /// (device, inode) of the file at `path` right now, or nil if it can't
    /// be statted. POSIX `stat`, deliberately NOT
    /// `FileManager.attributesOfItem`: `stat` follows symlinks (a chat.db
    /// reached through a link must be identified by its TARGET — replacing
    /// the target behind an unchanged link is still a replacement), and it
    /// reliably reports `st_dev` where Foundation's `.deviceIdentifier`
    /// can come back nil.
    private static func fileIdentity(atPath path: String) -> (device: UInt64, inode: UInt64)? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        // dev_t is a SIGNED 32-bit value on Darwin — bit-pattern convert
        // rather than range-convert so an exotic negative device ID can't
        // trap.
        return (UInt64(bitPattern: Int64(st.st_dev)), st.st_ino)
    }

    /// True when the file now at `url` is not the file this handle has
    /// open — a restore-from-backup or any rename-over replacement. A
    /// displaced handle keeps serving the unlinked OLD database forever;
    /// callers should reopen (`SearchViewModel.reopenIfDisplaced`). This
    /// is strictly a liveness HINT for reopening the reader: content
    /// verification (`IndexStore.verifySourceIdentity`) never consults
    /// file identity, because inode changes neither imply nor preclude
    /// content changes (WAL checkpoint / VACUUM / identical restores).
    ///
    /// Costs one stat per call. An in-place overwrite that reuses the
    /// inode is not detected here — but in-place writes go through SQLite
    /// page updates the open handle DOES see, so there is nothing to
    /// reopen (and the content verifier judges the result either way).
    public func isDisplaced() -> Bool {
        guard let opened = openedIdentity else { return false }
        guard let current = Self.fileIdentity(atPath: url.path) else {
            // File vanished from the path: the handle outlived it.
            return true
        }
        return current != opened
    }
}
