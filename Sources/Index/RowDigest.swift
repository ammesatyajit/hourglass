//
//  RowDigest.swift
//  Hourglass
//
//  One real hash for every row-identity / stamp / home signature.
//
//  Why a custom SQL function instead of SQL arithmetic: ANY fixed SQL
//  arithmetic over ROWIDs or GUID characters is a polynomial in the values
//  it reads, and polynomials have Prouhet–Tarry–Escott collision families —
//  ordinary prune/resurrect/re-home sets whose power sums cancel at EVERY
//  degree (Codex rounds 9–11 kept finding them: {470,474,475} vs
//  {471,472,476} in ROWIDs, A/B/B/A stamp swaps, chat IDs congruent mod
//  65521, structured fixture GUIDs whose single varying character is linear
//  in the weighted unicode() digest). FNV-1a is not expressible as a
//  polynomial over its input characters: every byte both XORs into and
//  multiplies the running state, so two different input multisets produce
//  uncorrelated 63-bit values and no family of Messages-shaped writes can
//  cancel a SUM of them (collision probability ≈ 2⁻³⁰ per modular sum,
//  ≈ 2⁻⁶⁰ across the two coprime moduli every signature uses).
//
//  The function must be registered on EVERY connection that evaluates a
//  signature: the live chat.db connections (ChatDatabase, IndexBuilder's
//  private source queues) and the mirror (IndexStore). FTS serving attaches
//  the mirror to the ChatDatabase connection, so registration follows the
//  connection, not the schema.
//

import Foundation
import GRDB

public enum RowDigest {

    /// SQL name. Call as `hg_digest(<text expression>)`; returns a 63-bit
    /// non-negative INTEGER, or NULL for a NULL argument (callers COALESCE
    /// their inputs so NULL never reaches it).
    public static let sqlName = "hg_digest"

    /// FNV-1a (64-bit) over the UTF-8 bytes, masked to 63 bits so the
    /// result is a non-negative SQLite INTEGER. Deterministic and pure.
    public static func digest(of input: String) -> Int64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in input.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }
        return Int64(bitPattern: hash & 0x7fff_ffff_ffff_ffff)
    }

    public static let function = DatabaseFunction(
        sqlName, argumentCount: 1, pure: true
    ) { values in
        guard let text = String.fromDatabaseValue(values[0]) else { return nil }
        return digest(of: text)
    }

    /// Register on a connection. Safe to call more than once.
    public static func register(_ db: Database) {
        db.add(function: function)
    }

    // MARK: - Shared input builders
    //
    // Every signature hashes the ROW IDENTITY (guid + rowid) plus the fact
    // being bound to it. Binding the GUID alone let two forked histories
    // with the same GUIDs at DIFFERENT rowids sum identically (Codex round
    // 11 finding 3); binding the ROWID alone is polynomial. Distinct
    // separators keep the three uses from ever colliding with each other.

    /// Row identity: `COALESCE(guid,'') || '#' || rowid`.
    public static func identityInput(guid: String, rowid: String) -> String {
        "(COALESCE(\(guid), '') || '#' || \(rowid))"
    }

    /// Edit/retract stamp bound to its row: identity + `:` + stamp.
    public static func stampInput(guid: String, rowid: String, stamp: String) -> String {
        "(COALESCE(\(guid), '') || '#' || \(rowid) || ':' || \(stamp))"
    }

    /// Chat home bound to its row: identity + `@` + chat.
    public static func homeInput(guid: String, rowid: String, chat: String) -> String {
        "(COALESCE(\(guid), '') || '#' || \(rowid) || '@' || COALESCE(\(chat), 0))"
    }

    /// `(hg_digest(input) % modulus)` — the summable term.
    public static func term(_ input: String, modulus: Int64) -> String {
        "(\(sqlName)(\(input)) % \(modulus))"
    }

    public static let modulus1: Int64 = 1_000_000_007
    public static let modulus2: Int64 = 998_244_353
}
