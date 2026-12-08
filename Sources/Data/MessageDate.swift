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
    /// them, and faithful to the stored `Date` (≤ 0.5 ns rounding) for
    /// arbitrary instants.
    public static func nanosecondsSinceMacEpoch(from date: Date) -> Int64 {
        // `Date`'s native representation IS seconds since the Mac epoch
        // (2001-01-01 00:00:00 UTC == the Foundation reference date). Read
        // it directly: detouring through `timeIntervalSince1970` and
        // subtracting the epoch offset re-rounds the value at the 1970
        // magnitude (~1.7e9 s, 238 ns ulp) and can discard sub-second bits
        // the Date actually carries — e.g. `800_000_000.0.nextUp` (119 ns
        // past the whole second) came back AT the whole second (codex P3,
        // 2026-12-08).
        let seconds = date.timeIntervalSinceReferenceDate
        if !seconds.isFinite { return seconds > 0 ? Int64.max : Int64.min }
        // Saturation uses CHECKED arithmetic at the true Int64 limits
        // (±~9.223372036e9 s, ~year 2293) instead of the previous blanket
        // ±9.0e9 s pre-guard, which collapsed ~7 years of representable
        // instants (e.g. 9.1e9 s) onto Int64.max/min (codex P3,
        // 2026-12-08). The coarse guard below only excludes magnitudes
        // `Int64(whole)` itself cannot represent; everything inside it
        // either converts exactly or trips the overflow checks.
        if seconds >= 9.2e18 { return Int64.max }
        if seconds <= -9.2e18 { return Int64.min }
        // Split TOWARD ZERO, not down: with `floor`, a negative instant
        // like −9_223_372_036.5 s produced a whole-second product that
        // already overflowed Int64 even though the true result (after the
        // positive fraction pulled it back) fits — saturating ~0.85 s of
        // representable pre-1971 range to Int64.min (codex round-2 P3,
        // 2026-12-08). Truncation keeps the fraction the SAME SIGN as the
        // value, so the intermediate product is never farther from zero
        // than the result.
        let whole = seconds.rounded(.towardZero)    // exact (|whole| < 2^63)
        let frac = seconds - whole                  // in (−1, 1), sign of `seconds`, exact
        let fracNS = Int64((frac * 1_000_000_000.0).rounded())
        let (base, mulOverflow) = Int64(whole).multipliedReportingOverflow(by: 1_000_000_000)
        if mulOverflow { return whole > 0 ? Int64.max : Int64.min }
        let (total, addOverflow) = base.addingReportingOverflow(fracNS)
        if addOverflow { return fracNS > 0 ? Int64.max : Int64.min }
        return total
    }

    /// Convert a `Date` to Mac-absolute-time in **seconds**.
    /// Use this when writing predicates that should also catch pre-10.13 rows.
    ///
    /// Reads `timeIntervalSinceReferenceDate` directly — the reference
    /// date IS the Mac epoch. The old Unix-epoch detour re-rounded at the
    /// 1970 magnitude and could collapse sub-second bits the `Date`
    /// carries, so the legacy-seconds SQL branch disagreed with the ns
    /// branch about the same instant: an exclusive upper of
    /// `800_000_000.0.nextUp` kept its 119 ns in ns-space but came back
    /// as the bare whole second here, excluding an integer-seconds row
    /// the ns twin included (codex round-2 P3, 2026-12-08).
    public static func secondsSinceMacEpoch(from date: Date) -> TimeInterval {
        return date.timeIntervalSinceReferenceDate
    }
}
