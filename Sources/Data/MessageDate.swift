//
//  MessageDate.swift
//  Hourglass
//
//  Pure functions for converting between Mac-absolute-time (as stored in
//  `message.date` in chat.db) and Foundation.Date.
//
//  Background — the gotcha:
//    - `message.date` is Mac absolute time: time since 2001-01-01 00:00:00 UTC.
//    - On macOS 10.13+, new rows store NANOSECONDS. Older rows store SECONDS.
//    - The cutoff used everywhere (Apple's own code, our reference scripts,
//      and here): values greater than 1_000_000_000_000 are nanoseconds,
//      otherwise seconds.
//
//  Mac → Unix: add 978307200 (seconds between 2001-01-01 and 1970-01-01 UTC).
//
//  This file has zero dependencies (only Foundation) so it's trivial to unit
//  test in isolation.
//

import Foundation

public enum MessageDate {

    /// Seconds between the Unix epoch (1970-01-01) and the Mac absolute-time
    /// epoch (2001-01-01), in UTC. Add this to a Mac-epoch time (in seconds)
    /// to get a Unix timestamp.
    public static let macEpochOffset: TimeInterval = 978_307_200

    /// Anything strictly greater than this value is interpreted as nanoseconds.
    /// Matches the disambiguation logic in `reference/scripts/*.py`.
    public static let nanosecondThreshold: Int64 = 1_000_000_000_000

    /// Convert a raw `message.date` value (which may be either nanoseconds or
    /// seconds since the Mac epoch) into a `Date`.
    public static func date(fromRaw raw: Int64) -> Date {
        let secondsSinceMacEpoch: TimeInterval
        if raw > nanosecondThreshold {
            secondsSinceMacEpoch = TimeInterval(raw) / 1_000_000_000.0
        } else {
            secondsSinceMacEpoch = TimeInterval(raw)
        }
        return Date(timeIntervalSince1970: secondsSinceMacEpoch + macEpochOffset)
    }

    /// Convert a `Date` to a Mac-absolute-time value in **nanoseconds**.
    /// Use this when writing range predicates against modern (post-10.13) rows.
    ///
    /// Saturates at Int64.min / Int64.max for dates outside the representable
    /// range. `Date.distantPast` and `Date.distantFuture` are common range
    /// bounds (e.g. the FTS5 path uses them to mean "unbounded"); without
    /// saturation the arithmetic overflows Int64 and crashes.
    ///
    /// EXACT for whole-second instants (calendar day boundaries): the old
    /// single Double product `seconds * 1e9` has a 128 ns ulp at modern
    /// dates (~8e17 ns), so a local-midnight bound could land up to ±64 ns
    /// off the true instant — enough to put an exactly-midnight row on the
    /// wrong side of a half-open day cutoff (same failure class as the
    /// dashboard's 64-ns finding, codex 2026-12-07; fixed here for the
    /// search engines' shared conversion, 2026-12-08). Whole seconds up to
    /// ~9e9 are exactly representable in Double, so splitting into whole +
    /// fractional parts and doing the big multiply in Int64 is exact for
    /// them, and within 1 ns for arbitrary instants.
    public static func nanosecondsSinceMacEpoch(from date: Date) -> Int64 {
        let seconds = date.timeIntervalSince1970 - macEpochOffset
        // Int64 nanoseconds top out at ±~9.22e9 seconds (~year 2293 on the
        // positive side). Saturate at ±9e9 s so every step below stays
        // comfortably inside Int64 — same observable behavior as before
        // for distantPast/distantFuture.
        if !seconds.isFinite || seconds >= 9.0e9 { return Int64.max }
        if seconds <= -9.0e9 { return Int64.min }
        let whole = seconds.rounded(.down)          // exact (|whole| < 2^53)
        let frac = seconds - whole                  // in [0, 1), exact
        return Int64(whole) * 1_000_000_000 + Int64((frac * 1_000_000_000.0).rounded())
    }

    /// Convert a `Date` to Mac-absolute-time in **seconds**.
    /// Use this when writing predicates that should also catch pre-10.13 rows.
    public static func secondsSinceMacEpoch(from date: Date) -> TimeInterval {
        return date.timeIntervalSince1970 - macEpochOffset
    }
}
