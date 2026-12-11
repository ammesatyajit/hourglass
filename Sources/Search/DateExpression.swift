//
//  DateExpression.swift
//  Hourglass
//
//  Parse date-ish strings into either a specific calendar day or a Date.
//  Used by `MessageSearch.parseQuery` to interpret `before:`/`after:`/`on:`/
//  `last:` tokens and natural-language relative dates like "yesterday".
//
//  Why a separate file?
//    - The parsing rules are big enough to deserve their own tests.
//    - Doesn't depend on the search engine or any database — pure Foundation.
//    - Easy to evolve (add new natural phrases) without churning MessageSearch.
//
//  Grammar accepted (case-insensitive):
//    Specific day:
//      YYYY-MM-DD              ISO 8601 canonical
//      MM/DD/YYYY              US-style
//      MMM D YYYY              "May 8 2026", "Jan 1 2024"
//      MMM D                   "May 8" (current year)
//      today
//      yesterday
//
//    Open-ended:
//      last:Nd / last:Nh / last:Nm / last:Nw / last:Nmo / last:Ny
//                              N is a positive integer.
//                              d=days, h=hours, m=minutes, w=weeks,
//                              mo=months, y=years. Default unit = days.
//      last N days / past N weeks …
//                              spelled-out rolling windows; the "last "/
//                              "past " filler is stripped and the rest
//                              goes through the same delta grammar. The
//                              Spotlight date suggestions emit these
//                              verbatim ("last 7 days", "last 30 days").
//
//    Multi-day natural ranges (resolve to a period range):
//      last week               the previous calendar week
//      this week
//      this month / this year
//      last month / last year
//      <YYYY>                  whole calendar year
//
//  Anything else: returns nil.
//
//  Range convention — HALF-OPEN `[start, end)`:
//    Every `.range` this parser returns carries the period's FIRST instant
//    as its lower bound and the NEXT period's first instant as its upper
//    bound, and the upper bound is understood as EXCLUSIVE. (The carrier
//    type is `ClosedRange` for source-compat; consumers MUST render the
//    upper bound with a strict `<` — see `MessageSearch.dateClause` and
//    `FTSSearcher.metaDateClause`.) This is what makes calendar days
//    partition cleanly: a message at exactly local midnight of day D
//    belongs to D and ONLY D — day D-1's range ends at that same instant
//    but does not own it (codex audit P2, 2026-12-08: the previous
//    inclusive bounds made a midnight message match both `on:yesterday`
//    and `on:today`).
//
//    Day bounds come from `Calendar.dateInterval(of: .day, for:)`, which
//    is DST-safe including SKIPPED midnights (America/Santiago,
//    2026-09-06 starts at 01:00 — the day interval is [01:00, next day's
//    00:00), where `startOfDay + 1 day` arithmetic can overshoot).
//

import Foundation

extension Calendar {
    /// A DST-gap-proof anchor for period lookups: noon-ish of `date`'s
    /// civil day (the day's first instant + 12 h — inside the same day for
    /// any ≥ 13 h day, and every real civil day is ≥ 23 h). Foundation's
    /// `dateInterval(of: .weekOfYear, for:)` can return NIL outright for a
    /// late-evening instant when the enclosing week's nominal start sits
    /// in a skipped hour (America/Nuuk 2024 — codex rounds 4–5,
    /// 2026-12-08/10), so EVERY period lookup anchors here first. Day-level
    /// interval lookups do not exhibit the bug.
    func gapProofAnchor(for date: Date) -> Date {
        guard let day = dateInterval(of: .day, for: date) else { return date }
        return day.start.addingTimeInterval(43_200)
    }
}

extension ClosedRange where Bound == Date {
    /// Membership under the search convention this file defines: every
    /// range is `[lower, upper)` with the EXCLUSIVE end instant stored in
    /// `upperBound` (`ClosedRange` is only the carrier). Swift's own
    /// `contains` is inclusive at the top — using it on these ranges
    /// admits the NEXT period's first instant (a midnight row leaked into
    /// the preceding day's results through the semantic ranking paths;
    /// codex round-2 P2, 2026-12-08).
    public func containsHalfOpen(_ date: Date) -> Bool {
        date >= lowerBound && date < upperBound
    }
}

/// Resolved date filter for one operator.
public enum DateExpression: Equatable, Sendable {
    /// A single instant — anchor for "before" / "after".
    case instant(Date)
    /// A HALF-OPEN period `[start, end)`: the upper bound is the period's
    /// EXCLUSIVE end instant (e.g. "yesterday" = [yesterday 00:00, today
    /// 00:00) — today's midnight itself is NOT part of yesterday).
    /// `ClosedRange` is only the carrier; consumers must compare
    /// `>= start AND < end`. See the header comment.
    case range(ClosedRange<Date>)
}

public enum DateParser {

    /// Parse `s` into a `DateExpression`. Defaults to `Calendar.current`
    /// (user's calendar/timezone) so "today" matches what the user expects.
    /// Pass `now` for deterministic testing and `calendar` for TZ/DST
    /// coverage without process-level TZ injection.
    public static func parse(
        _ raw: String,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> DateExpression? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        let cal = calendar

        // MARK: "2024", "2025", etc. — whole year.
        //
        // This MUST run before parseRelativeDelta — otherwise "2024" looks
        // like a bare integer and gets parsed as "2024 days ago", a 5.5-year
        // delta. Year shortcuts get first dibs on 4-digit numbers in the
        // realistic-year band.
        if lower.count == 4, lower.allSatisfy({ $0.isNumber }),
           let yearValue = Int(lower), yearValue >= 1900 && yearValue < 2200 {
            // `>= 1900`, not `>` — the strict bound let "1900" fall through
            // to the relative-delta parser as a count of DAYS (a 5.2-year
            // lookback window; codex round-9 P2, 2026-12-11).
            if let range = year(yearValue, calendar: cal) {
                return .range(range)
            }
        }

        // MARK: strict ISO-8601 timestamps → exact instants
        //
        // `after:`/`before:` with a full timestamp bound the range at the
        // instant itself — the day-name forms can only speak in civil days,
        // which forced the "See all" escalation to widen rolling windows
        // outward (codex round-9 P2, 2026-12-11). Strict: whole-string,
        // real components, bounded offset.
        if let instant = parseStrictTimestamp(trimmed) {
            return .instant(instant)
        }

        // MARK: relative deltas (e.g. "7d", "24h", "2w", "3mo", "1y")
        if let range = parseRelativeDelta(lower, now: now, calendar: cal) {
            return .range(range)
        }

        // "last 7 days" / "past 2 weeks" — the Spotlight date suggestions
        // insert the former VERBATIM (`last:"last 7 days"`), and people
        // type both. The delta grammar wants a leading number, so the
        // suggestion's own output was rejected and — post the
        // invalid-date-token fix — surfaced the zero-result diagnostic
        // (codex P2 #1, 2026-12-08). Strip the filler word and retry.
        // "last week/month/year" never reach the delta parser (no digit)
        // and keep their CALENDAR-period meaning in the switch below;
        // these forms are ROLLING windows ending now, matching `last:7d`.
        for filler in ["last ", "past "] where lower.hasPrefix(filler) {
            let rest = String(lower.dropFirst(filler.count))
                .trimmingCharacters(in: .whitespaces)
            if let range = parseRelativeDelta(rest, now: now, calendar: cal) {
                return .range(range)
            }
        }

        // MARK: Natural phrases
        switch lower {
        case "today":
            if let range = dayRange(containing: now, calendar: cal) {
                return .range(range)
            }
        case "yesterday":
            // The previous calendar DAY through the shared previous-period
            // derivation (gap-proof probe + the resolved current period's
            // start as the exclusive upper — see `previousPeriod`).
            if let range = previousPeriod(of: .day, now: now, calendar: cal) {
                return .range(range)
            }
        case "this week":
            if let range = currentWeek(now: now, calendar: cal) { return .range(range) }
        case "last week":
            if let range = previousWeek(now: now, calendar: cal) { return .range(range) }
        case "this month":
            if let range = currentMonth(now: now, calendar: cal) { return .range(range) }
        case "last month":
            if let range = previousMonth(now: now, calendar: cal) { return .range(range) }
        case "this year":
            if let range = currentYear(now: now, calendar: cal) { return .range(range) }
        case "last year":
            if let range = previousYear(now: now, calendar: cal) { return .range(range) }
        default:
            break
        }

        // MARK: ISO date YYYY-MM-DD
        if let d = parseISO(lower, calendar: cal),
           let range = dayRange(containing: d, calendar: cal) {
            return .range(range)
        }

        // MARK: US date MM/DD/YYYY
        if let d = parseUS(lower, calendar: cal),
           let range = dayRange(containing: d, calendar: cal) {
            return .range(range)
        }

        // MARK: "May 8 2026", "Jan 1 2024", "May 8"
        if let d = parseMonthNameDate(trimmed, now: now, calendar: cal),
           let range = dayRange(containing: d, calendar: cal) {
            return .range(range)
        }

        return nil
    }

    /// The whole local day containing `d`, as `[firstInstant,
    /// nextDayFirstInstant)` (upper bound EXCLUSIVE — see the header).
    ///
    /// `dateInterval(of: .day)` rather than `startOfDay + 1 day`: when a
    /// DST jump SKIPS midnight (America/Santiago 2026-09-06 starts at
    /// 01:00), day-addition on the 01:00 day-start carries 01:00 into the
    /// next day, overshooting the true boundary by an hour. The interval's
    /// `end` is always the next day's genuine first instant.
    static func dayRange(containing d: Date, calendar cal: Calendar) -> ClosedRange<Date>? {
        guard let interval = cal.dateInterval(of: .day, for: d) else { return nil }
        return interval.start...interval.end
    }

    /// Parse a relative-delta string. Allowed forms (case-insensitive):
    ///   7        → 7 days (bare number defaults to days)
    ///   7d, 24h, 30m, 2w, 3mo, 1y
    /// Returns the range `[now - delta, now)` — like every range from this
    /// parser, the upper bound is exclusive under the consumer convention
    /// (a hypothetical row stamped at the exact query instant is out; for a
    /// rolling window that instant is unobservable anyway).
    static func parseRelativeDelta(_ s: String, now: Date, calendar cal: Calendar) -> ClosedRange<Date>? {
        // Match optional sign-less integer + optional unit. We allow whitespace
        // between number and unit ("7 days" parses too).
        var numEnd = s.startIndex
        while numEnd < s.endIndex, s[numEnd].isNumber {
            numEnd = s.index(after: numEnd)
        }
        guard numEnd > s.startIndex,
              let value = Int(s[s.startIndex..<numEnd]),
              value > 0 else { return nil }

        // Unit suffix
        let unitRaw = String(s[numEnd...]).trimmingCharacters(in: .whitespaces)
        let component: Calendar.Component
        switch unitRaw {
        case "", "d", "day", "days":
            component = .day
        case "h", "hr", "hrs", "hour", "hours":
            component = .hour
        case "m", "min", "mins", "minute", "minutes":
            component = .minute
        case "w", "wk", "wks", "week", "weeks":
            component = .weekOfYear
        case "mo", "mon", "month", "months":
            component = .month
        case "y", "yr", "yrs", "year", "years":
            component = .year
        default:
            return nil
        }

        // Calendar CLAMPS unrepresentable subtractions instead of failing:
        // `last:<Int.max>d` wrapped to TOMORROW under a Japanese calendar
        // (then `start...now` trapped) and clamped to 4713 BCE under
        // Gregorian (then matched all history). Cap the lookback at a
        // horizon Foundation handles honestly (~300k years); a count past
        // it is recognized but unresolvable, so the caller makes it EMPTY
        // (codex round-12 P1).
        let unitSeconds: Double
        switch component {
        case .minute: unitSeconds = 60
        case .hour: unitSeconds = 3_600
        case .day: unitSeconds = 86_400
        case .weekOfYear: unitSeconds = 604_800
        case .month: unitSeconds = 2_629_800
        default: unitSeconds = 31_557_600
        }
        guard Double(value) * unitSeconds <= 1e13,
              let start = cal.date(byAdding: component, value: -value, to: now),
              start <= now else { return nil }
        return start...now
    }

    // MARK: - Calendar helpers

    static func currentWeek(now: Date, calendar cal: Calendar) -> ClosedRange<Date>? {
        currentPeriod(of: .weekOfYear, now: now, calendar: cal)
    }

    /// The current calendar period with a TILING exclusive upper bound.
    ///
    /// Foundation's `dateInterval.end` is NOT trustworthy as the exclusive
    /// cutoff: across Samoa's skipped civil day (Pacific/Apia, Dec 30 2011
    /// never existed) the current week's `end` OVERLAPS the next week's
    /// start, so keyword "this week" from Dec 28 included Jan 1 — a day
    /// that belongs to the FOLLOWING Sunday-start week (codex round-6 P3,
    /// 2026-12-10). The upper bound here is the NEXT period's resolved
    /// start (probed at the noon of its first civil day), mirroring how
    /// `previousPeriod` uses the current period's resolved start. Falls
    /// back to Foundation's `end` only if the next-period probe fails or
    /// doesn't advance.
    static func currentPeriod(
        of unit: Calendar.Component, now: Date, calendar cal: Calendar
    ) -> ClosedRange<Date>? {
        guard var current = cal.dateInterval(of: unit, for: cal.gapProofAnchor(for: now)) else { return nil }
        if current.end <= now {
            // Foundation returned a STALE preceding period — one that does
            // not even contain its reference instant. When a period's
            // nominal FIRST civil day was skipped entirely (Pacific/Apia,
            // Friday-start weeks: Friday Dec 30 2011 never existed),
            // Foundation reports the PRECEDING week for EVERY day of the
            // orphaned week — probing Dec 31 through Jan 5 all return
            // [Dec 23, Dec 31) (codex round-7 P3). The real current period
            // tiles between the stale period's end and the start of the
            // NEXT period Foundation can resolve: walk forward by civil-day
            // steps (bounded) until the reported interval advances.
            var probe = current.end
            var advanced: DateInterval?
            for _ in 0..<40 {
                if let candidate = cal.dateInterval(of: unit, for: cal.gapProofAnchor(for: probe)),
                   candidate.start > current.start {
                    advanced = candidate
                    break
                }
                probe = probe.addingTimeInterval(86_400)
            }
            if let advanced {
                if advanced.start > now {
                    // `now` lies in the ORPHAN period Foundation cannot
                    // name: [stale end, next resolvable start).
                    return current.end...advanced.start
                }
                current = advanced
            }
        }
        guard let next = cal.dateInterval(of: unit, for: cal.gapProofAnchor(for: current.end)),
              next.start > current.start, next.start <= current.end
        else { return current.start...current.end }
        return current.start...next.start
    }

    /// The NEXT calendar period, tiling with `currentPeriod`: its lower
    /// bound IS the current period's exclusive upper, and its own upper is
    /// the period after's resolved start (same construction — Apia-proof,
    /// codex rounds 6–7).
    static func nextPeriod(
        of unit: Calendar.Component, now: Date, calendar cal: Calendar
    ) -> ClosedRange<Date>? {
        guard let current = currentPeriod(of: unit, now: now, calendar: cal),
              let next = currentPeriod(
                  of: unit, now: cal.gapProofAnchor(for: current.upperBound), calendar: cal),
              next.lowerBound >= current.upperBound
        else { return nil }
        return next
    }

    /// The previous calendar period, for ANY unit and ANY calendar:
    ///
    ///   1. Resolve the CURRENT period from a gap-proof anchor (never raw
    ///      `now` — a late-evening instant made `dateInterval(of:
    ///      .weekOfYear)` return NIL near a DST gap, America/Nuuk 2024;
    ///      codex rounds 4–5).
    ///   2. Probe the previous period at the NOON of its last civil day:
    ///      `gapProofAnchor(for: current.start − 1 s)`. No period
    ///      arithmetic (subtracting a week from Sat 23:30 advanced through
    ///      the gap into the wrong week) and no fixed-length offsets (a
    ///      "−15 d" month probe skipped the Coptic/Ethiopic 5-day
    ///      epagomenal month entirely; codex round-5 P2, 2026-12-10).
    ///   3. The EXCLUSIVE upper bound is the already-resolved CURRENT
    ///      period's start, not the probed interval's `end` — across
    ///      Samoa's skipped civil day (Apia, Dec 2011) Foundation's
    ///      previous-week `end` overlapped the current week's start
    ///      (codex round-5 P3). Construction guarantees tiling.
    static func previousPeriod(
        of unit: Calendar.Component, now: Date, calendar cal: Calendar
    ) -> ClosedRange<Date>? {
        // The current period comes from `currentPeriod` — NOT a bare
        // interval lookup — so the Apia Friday-start pathology (Foundation
        // returning a STALE preceding interval that doesn't contain `now`;
        // codex round-7 P3) can't make "last week" mean the week BEFORE
        // last. The previous period is then probed at the noon of its last
        // civil day, and the exclusive upper is the resolved current start
        // (construction tiling — rounds 5–6).
        guard let current = currentPeriod(of: unit, now: now, calendar: cal),
              let prev = currentPeriod(
                  of: unit,
                  now: current.lowerBound.addingTimeInterval(-1),
                  calendar: cal),
              prev.lowerBound < current.lowerBound
        else { return nil }
        // The PREVIOUS period comes from `currentPeriod` at the instant just
        // before this one starts — a raw interval lookup returned the week
        // BEFORE the orphan week when the previous period itself was the
        // orphan ("last week" on Jan 6 2012 in Friday-start Apia spanned two
        // weeks; codex round-8 P3). Upper stays the resolved current start:
        // construction tiling.
        return prev.lowerBound...current.lowerBound
    }

    static func previousWeek(now: Date, calendar cal: Calendar) -> ClosedRange<Date>? {
        previousPeriod(of: .weekOfYear, now: now, calendar: cal)
    }

    static func currentMonth(now: Date, calendar cal: Calendar) -> ClosedRange<Date>? {
        currentPeriod(of: .month, now: now, calendar: cal)
    }

    static func previousMonth(now: Date, calendar cal: Calendar) -> ClosedRange<Date>? {
        previousPeriod(of: .month, now: now, calendar: cal)
    }

    static func currentYear(now: Date, calendar cal: Calendar) -> ClosedRange<Date>? {
        currentPeriod(of: .year, now: now, calendar: cal)
    }

    static func previousYear(now: Date, calendar cal: Calendar) -> ClosedRange<Date>? {
        previousPeriod(of: .year, now: now, calendar: cal)
    }

    static func year(_ year: Int, calendar cal: Calendar) -> ClosedRange<Date>? {
        // A numeric year literal is a GREGORIAN year (codex round-7 P1 —
        // "in 2024" searched Gregorian 4042 under a Japanese user
        // calendar). `dateFrom` composes in Gregorian with cal's zone.
        guard let start = dateFrom(year: year, month: 1, day: 1, calendar: cal),
              let end = dateFrom(year: year + 1, month: 1, day: 1, calendar: cal)
        else { return nil }
        return start...end
    }

    // MARK: - Numeric parsers

    /// Strict ISO-8601 timestamp: WHOLE string, REAL components, bounded
    /// offset — `YYYY-MM-DDTHH:MM:SS[.f{1,9}](Z|±HH:MM)`. Returns the exact
    /// instant (fractional seconds preserved). Two codex round-9 P2 lessons
    /// live here (2026-12-11):
    /// - Lenient parsers normalized "2024-02-31T…" to March 2 and accepted
    ///   the date prefix of "…Tgarbage"; components are validated here
    ///   before any formatter sees the string, including the OFFSET
    ///   ("+05:99" parsed as a real zone).
    /// - Validation composes the civil date in the timestamp's OWN
    ///   fixed-offset zone, never the process zone: Pacific/Apia skipped
    ///   Dec 30 2011 as a LOCAL day, but "2011-12-30T12:00:00Z" is a real
    ///   UTC instant and must parse.
    public static func parseStrictTimestamp(_ s: String) -> Date? {
        parseStrictTimestampBounds(s)?.nearest
    }

    /// Directional parse: `floor <= true instant <= ceil`, each within one
    /// ulp of the decimal the string names. `Date` is a Double — a decimal
    /// fraction finer than the local ulp cannot be represented, so boundary
    /// CONSUMERS pick the safe side: `before:`/range-uppers use `ceil` and
    /// `after:`/range-lowers use `floor`, so a row the TRUE bound admits is
    /// never excluded (a row at exactly noon vanished from
    /// `before:…T12:00:00.000000001Z` when nearest-rounding collapsed the
    /// bound onto noon — codex round-10 P2, 2026-12-11). The offset is
    /// bounded as a TOTAL (±14:00) — hour/minute checked independently let
    /// "+14:59" through (codex round-10 P2).
    public static func parseStrictTimestampBounds(
        _ s: String
    ) -> (floor: Date, ceil: Date, nearest: Date, ceilNanos: Int64)? {
        // ASCII digits ONLY: NSRegularExpression's \d matches every
        // Unicode decimal digit, and `Character.wholeNumberValue` in the
        // decimal complement read them too — "….١Z" parsed to −0.9 s while
        // `Int64(nsDigits)` silently produced a DIFFERENT integer cutoff
        // (codex round-12 P3).
        let pattern = #"^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]{1,60}))?(?:Z|([+-])([0-9]{2}):([0-9]{2}))$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s))
        else { return nil }
        func group(_ i: Int) -> String? {
            Range(m.range(at: i), in: s).map { String(s[$0]) }
        }
        func int(_ i: Int) -> Int? { group(i).flatMap(Int.init) }
        guard let y = int(1), let mo = int(2), let d = int(3),
              let h = int(4), let mi = int(5), let se = int(6),
              h < 24, mi < 60, se < 60 else { return nil }
        var offsetSeconds = 0
        if let sign = group(8) {
            guard let oh = int(9), let om = int(10),
                  om < 60, oh * 60 + om <= 14 * 60 else { return nil }
            offsetSeconds = (oh * 3600 + om * 60) * (sign == "-" ? -1 : 1)
        }
        guard let zone = TimeZone(secondsFromGMT: offsetSeconds) else { return nil }
        var greg = Calendar(identifier: .gregorian)
        greg.locale = Locale(identifier: "en_US_POSIX")
        greg.timeZone = zone
        guard dateFrom(year: y, month: mo, day: d, calendar: greg) != nil else { return nil }
        var comps = DateComponents()
        comps.year = y; comps.month = mo; comps.day = d
        comps.hour = h; comps.minute = mi; comps.second = se
        guard let base = greg.date(from: comps) else { return nil }
        let baseSeconds = base.timeIntervalSinceReferenceDate
        let digits = group(7) ?? ""
        let nanos = nanosCeil(wholeSeconds: baseSeconds, fractionDigits: digits)
        guard digits.contains(where: { $0 != "0" }) else {
            return (base, base, base, nanos)
        }
        // ONE correctly-rounded parse of the full decimal. Composing
        // `base.addingTimeInterval(fraction)` rounds the fraction FIRST:
        // "…T23:59:59.999999999999999999Z" (one attosecond before the
        // epoch) rounded its fraction to 1.0, landed exactly ON the epoch,
        // and the one-ulp bracket around that wrong sum produced a floor
        // LATER than the true cutoff (codex round-11 P3).
        let decimalString: String
        if baseSeconds >= 0 {
            decimalString = String(format: "%.0f", baseSeconds) + "." + digits
        } else {
            // whole + 0.f  ==  -((|whole| - 1) + (1 - 0.f)) for 0 < f < 1.
            decimalString = "-" + String(format: "%.0f", -baseSeconds - 1)
                + "." + decimalComplement(digits)
        }
        guard let t = Double(decimalString) else { return nil }
        let nearest = Date(timeIntervalSinceReferenceDate: t)
        // Which side of the TRUE decimal did rounding land on? Compared via
        // EXACT decimal expansions — the earlier fixed-width fractional
        // subtraction was inexact for negative composites (codex round-11
        // P3), and `nearest` above is correctly rounded, so the true value
        // lies within one ulp.
        let cmp = compareExactDecimal(t, againstWholeSeconds: baseSeconds, fractionDigits: digits)
        if cmp == 0 { return (nearest, nearest, nearest, nanos) }
        return cmp < 0
            ? (nearest, Date(timeIntervalSinceReferenceDate: t.nextUp), nearest, nanos)
            : (Date(timeIntervalSinceReferenceDate: t.nextDown), nearest, nearest, nanos)
    }

    /// chat.db stores integer NANOSECONDS since the 2001 reference epoch.
    /// For a decimal cutoff `d`, integer rows satisfy `row >= d` iff
    /// `row >= ceilNs(d)` and `row < d` iff `row < ceilNs(d)` — ONE integer
    /// expresses both directions exactly, which Date (a binary Double with
    /// a ~119 ns ulp in the present era) cannot (codex round-11 P2).
    static func nanosCeil(wholeSeconds: Double, fractionDigits: String) -> Int64 {
        guard let whole = Int64(exactly: wholeSeconds) else {
            return wholeSeconds < 0 ? Int64.min : Int64.max
        }
        let padded = fractionDigits.padding(toLength: max(9, fractionDigits.count), withPad: "0", startingAt: 0)
        let nsDigits = String(padded.prefix(9))
        var ns = Int64(nsDigits) ?? 0
        if padded.dropFirst(9).contains(where: { $0 != "0" }) { ns += 1 }
        // Saturate ONLY beyond the representable range — the old magnitude
        // guard clipped valid years near the Int64 horizon ("2293-01-01"
        // returned Int64.max; its exact cutoff fits — codex round-12 P3).
        // A negative whole second with a positive fraction can overflow the
        // multiply even when the SUM fits; retry shifted by one second.
        let (scaled, overflow1) = whole.multipliedReportingOverflow(by: 1_000_000_000)
        if !overflow1 {
            let (total, overflow2) = scaled.addingReportingOverflow(ns)
            if !overflow2 { return total }
            return whole < 0 ? Int64.min : Int64.max
        }
        let (shiftedWhole, carryOverflow) = whole.addingReportingOverflow(whole < 0 ? 1 : -1)
        let (shiftedScaled, overflow3) = carryOverflow
            ? (Int64(0), true)
            : shiftedWhole.multipliedReportingOverflow(by: 1_000_000_000)
        if !overflow3 {
            let adjustment: Int64 = whole < 0 ? ns - 1_000_000_000 : ns + 1_000_000_000
            let (total, overflow4) = shiftedScaled.addingReportingOverflow(adjustment)
            if !overflow4 { return total }
        }
        return whole < 0 ? Int64.min : Int64.max
    }

    /// Sign-aware exact comparison of a Double against the decimal
    /// `wholeSeconds + 0.fractionDigits` (whole is an exact integer Double).
    /// Returns -1 / 0 / +1 for candidate < / == / > true value. Both sides
    /// expand to their exact decimal forms — a Double is a dyadic rational,
    /// and `%f` with enough requested digits prints it exactly.
    static func compareExactDecimal(
        _ candidate: Double, againstWholeSeconds whole: Double, fractionDigits: String
    ) -> Int {
        let cand = exactDecimalParts(candidate)
        // True value = whole + 0.f with 0 <= 0.f < 1.
        let trueParts: (sign: Bool, int: String, frac: String)
        if whole >= 0 {
            trueParts = (false, String(format: "%.0f", whole), fractionDigits)
        } else if fractionDigits.contains(where: { $0 != "0" }) {
            // -(|whole| - 0.f) = -( (|whole|-1) + (1 - 0.f) )
            let mag = String(format: "%.0f", -whole - 1)
            trueParts = (true, mag, decimalComplement(fractionDigits))
        } else {
            trueParts = (true, String(format: "%.0f", -whole), "")
        }
        return compareDecimalParts(cand, trueParts)
    }

    private static func exactDecimalParts(_ value: Double) -> (sign: Bool, int: String, frac: String) {
        // 140 fractional digits covers every Double whose magnitude is at
        // least 2^-80 s from zero — beyond that the comparison degrades to
        // 140-digit granularity (sub-zeptosecond Dates at the epoch).
        let printed = String(format: "%.140f", abs(value))
        let pieces = printed.components(separatedBy: ".")
        var frac = pieces.count == 2 ? pieces[1] : ""
        while frac.hasSuffix("0") { frac.removeLast() }
        return (value < 0, pieces[0], frac)
    }

    /// `1 - 0.digits` as decimal digits. Requires at least one nonzero
    /// digit (the caller handles the all-zero case).
    private static func decimalComplement(_ digits: String) -> String {
        var out: [Character] = []
        var seenNonzero = false
        for ch in digits.reversed() {
            let d = ch.wholeNumberValue ?? 0
            if !seenNonzero {
                if d == 0 {
                    out.append("0")
                } else {
                    out.append(Character(String(10 - d)))
                    seenNonzero = true
                }
            } else {
                out.append(Character(String(9 - d)))
            }
        }
        var result = String(out.reversed())
        while result.hasSuffix("0") { result.removeLast() }
        return result
    }

    private static func compareDecimalParts(
        _ a: (sign: Bool, int: String, frac: String),
        _ b: (sign: Bool, int: String, frac: String)
    ) -> Int {
        let aZero = a.int.allSatisfy { $0 == "0" } && a.frac.isEmpty
        let bZero = b.int.allSatisfy { $0 == "0" } && b.frac.isEmpty
        if aZero && bZero { return 0 }
        if a.sign != b.sign { return a.sign ? -1 : 1 }
        let flip = a.sign ? -1 : 1
        let ai = a.int.drop(while: { $0 == "0" })
        let bi = b.int.drop(while: { $0 == "0" })
        if ai.count != bi.count { return (ai.count < bi.count ? -1 : 1) * flip }
        if ai != bi { return (ai < bi ? -1 : 1) * flip }
        let width = max(a.frac.count, b.frac.count)
        let af = a.frac.padding(toLength: width, withPad: "0", startingAt: 0)
        let bf = b.frac.padding(toLength: width, withPad: "0", startingAt: 0)
        if af == bf { return 0 }
        return (af < bf ? -1 : 1) * flip
    }

    /// Exact ISO-8601 UTC serialization of an instant — the wire form for
    /// ROLLING windows and timestamped operators. Fractional seconds carry
    /// enough digits (up to ns) to survive the round trip: millisecond
    /// truncation moved a microsecond-precision bound and changed window
    /// membership (codex round-9 P2, 2026-12-11). Whole seconds keep the
    /// compact form; fractions print at least millisecond width.
    public static func instantName(_ date: Date) -> String {
        let df = ISO8601DateFormatter()
        df.formatOptions = [.withInternetDateTime]
        df.timeZone = TimeZone(identifier: "UTC")
        let t = date.timeIntervalSinceReferenceDate
        // EXACT decimal of t — a Double is a dyadic rational and `%f` with
        // enough digits prints its exact value. NEVER Double subtraction
        // for the fraction: near the epoch `t - floor(t)` rounds to 1.0
        // and −1e-18 s serialized as the PREVIOUS whole second (codex
        // round-12 P3). Execution reads the decimal DIRECTIONALLY (floor
        // for lowers, ceiling for uppers), so a nearest-round-trip digit
        // string also put a generated rolling bound 119 ns off (codex
        // round-11 P2).
        let parts = exactDecimalParts(t)
        let intMagnitude = Double(parts.int) ?? t.rounded(.towardZero)
        if parts.frac.isEmpty {
            return df.string(from: date)
        }
        // Civil floor second + fractional digits. Negative values express
        // the fraction as the decimal complement against the PRECEDING
        // whole second (−0.25 s → 1999-12-31T23:59:59.75Z).
        let whole: Double = parts.sign ? -(intMagnitude + 1) : intMagnitude
        var digits = parts.sign ? decimalComplement(parts.frac) : parts.frac
        let base = df.string(from: Date(timeIntervalSinceReferenceDate: whole))
        if digits.count > 60 {
            // Finer than the 60-digit wire grammar (a sub-attosecond
            // residue near the epoch): TRUNCATE at the grammar boundary.
            // Rounding up produced a wire instant whose parsed floor was
            // LATER than the Date being named (1e-61 s named 1e-60 s —
            // codex round-12 P3); truncation names an instant at most
            // 1e-60 s EARLIER, which never excludes a row a lower bound
            // owed or admits one an upper bound excluded by more than the
            // sub-attosecond residue itself.
            digits = String(digits.prefix(60))
        }
        while digits.count > 3, digits.hasSuffix("0") { digits.removeLast() }
        // The wire convention keeps at least millisecond width (".750Z",
        // never ".75Z") — exactDecimalParts hands back fully-trimmed digits.
        while digits.count < 3 { digits.append("0") }
        guard digits.contains(where: { $0 != "0" }) else {
            // Everything inside the wire cap truncated away (|residue|
            // below 1e-60 s, or beyond the 140-digit print for the
            // sub-zeptosecond Dates): the floor second is the closest
            // EARLIER instant the grammar can express.
            return base
        }
        return base.replacingOccurrences(of: "Z", with: ".\(digits)Z")
    }

    static func parseISO(_ s: String, calendar cal: Calendar) -> Date? {
        // SHAPE first: `split` omits empty subsequences, so "2024--03-01"
        // read as March 2024 and "2024-001-01" accepted a three-digit
        // month (codex round-12 P2). One dash between fields, 1-2 digit
        // month and day — anything else is not this literal.
        guard s.range(of: #"^[0-9]{4}-[0-9]{1,2}-[0-9]{1,2}$"#,
                      options: .regularExpression) != nil else { return nil }
        let parts = s.split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]), parts[0].count == 4,
              let m = Int(parts[1]), m >= 1 && m <= 12,
              let d = Int(parts[2]), d >= 1 && d <= 31 else { return nil }
        return dateFrom(year: y, month: m, day: d, calendar: cal)
    }

    static func parseUS(_ s: String, calendar cal: Calendar) -> Date? {
        let parts = s.split(separator: "/")
        guard parts.count == 3,
              let m = Int(parts[0]), m >= 1 && m <= 12,
              let d = Int(parts[1]), d >= 1 && d <= 31,
              let y = Int(parts[2]) else { return nil }
        // Allow 2- or 4-digit year (20 → 2020).
        let year = parts[2].count == 2 ? (y >= 70 ? 1900 + y : 2000 + y) : y
        return dateFrom(year: year, month: m, day: d, calendar: cal)
    }

    /// Parse "May 8 2026" / "May 8" / "Jan 1 2024" / "January 1, 2024".
    /// Strips punctuation; case-insensitive.
    static func parseMonthNameDate(_ raw: String, now: Date, calendar cal: Calendar) -> Date? {
        // Normalize: replace punctuation with space, collapse whitespace.
        let cleaned = raw
            .replacingOccurrences(of: ",", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .map(String.init)
        guard cleaned.count == 2 || cleaned.count == 3 else { return nil }

        let monthRaw = cleaned[0].lowercased()
        guard let m = monthIndex(monthRaw) else { return nil }
        guard let d = Int(cleaned[1]), d >= 1 && d <= 31 else { return nil }
        let y: Int
        if cleaned.count == 3 {
            guard let yy = Int(cleaned[2]) else { return nil }
            y = yy
        } else {
            // Year-less "March 1" means the GREGORIAN year containing now
            // (`component(.year)` is an era year under non-Gregorian user
            // calendars — codex round-7 P1).
            y = gregorianYear(of: now, calendar: cal)
        }
        return dateFrom(year: y, month: m, day: d, calendar: cal)
    }

    static func monthIndex(_ s: String) -> Int? {
        // "sept" is the one common extra abbreviation ("Sept 1st") — the
        // needle's grammar accepted it while this rejected it, so the
        // recognized endpoint silently vanished and the query ran
        // UNFILTERED (codex round-7 P2, 2026-12-10).
        if s == "sept" || s == "sept." { return 9 }
        let names: [(short: String, long: String, index: Int)] = [
            ("jan", "january", 1), ("feb", "february", 2), ("mar", "march", 3),
            ("apr", "april", 4), ("may", "may", 5), ("jun", "june", 6),
            ("jul", "july", 7), ("aug", "august", 8), ("sep", "september", 9),
            ("oct", "october", 10), ("nov", "november", 11), ("dec", "december", 12),
        ]
        for n in names where s == n.short || s == n.long || s == n.short + "." {
            return n.index
        }
        return nil
    }

    static func dateFrom(year: Int, month: Int, day: Int, calendar cal: Calendar) -> Date? {
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = 0
        comps.minute = 0
        comps.second = 0
        // LITERAL date digits are GREGORIAN by definition — "2024-04-05",
        // "March 1", "in 2024" name Gregorian dates no matter which
        // calendar system the user has selected. Composing them in the
        // user's calendar read the year as an ERA year: with Japanese
        // selected, year 2024 became Gregorian AD 4042, which is beyond
        // `Date.distantFuture` and CRASHED the keyword engine's open-range
        // construction (`upper...distantFuture`); with Coptic, 2024-04-05
        // landed in Gregorian 2307 (codex round-7 P1, 2026-12-10). Only
        // the TIME ZONE tracks the user.
        let greg = gregorian(matching: cal)
        // `Calendar.date(from:)` is LENIENT — it normalizes invalid
        // components silently: 2024-02-31 becomes 2024-03-02, 2025-13-01
        // becomes 2026-01-01, etc. Codex audit M1 (2026-05-25) caught
        // this — a bad date in a user query was returning the wrong
        // search window instead of being rejected.
        //
        // Round-trip the year/month/day components and require an exact
        // match. If the calendar's normalization changed any of them,
        // the input wasn't a valid calendar date and we return nil.
        guard let candidate = greg.date(from: comps) else { return nil }
        let roundTrip = greg.dateComponents([.year, .month, .day], from: candidate)
        guard roundTrip.year == year,
              roundTrip.month == month,
              roundTrip.day == day else { return nil }
        return candidate
    }

    /// A Gregorian calendar in `cal`'s time zone — the composer/decomposer
    /// for every LITERAL date (digits in queries, the `YYYY-MM-DD` wire
    /// form). See `dateFrom` (codex round-7 P1).
    static func gregorian(matching cal: Calendar) -> Calendar {
        if cal.identifier == .gregorian { return cal }
        var greg = Calendar(identifier: .gregorian)
        greg.timeZone = cal.timeZone
        return greg
    }

    /// The GREGORIAN year containing `date` — for year-less literals
    /// ("March 1") and year inference. `cal.component(.year)` is an ERA
    /// year under non-Gregorian user calendars (codex round-7 P1).
    static func gregorianYear(of date: Date, calendar cal: Calendar) -> Int {
        gregorian(matching: cal).component(.year, from: date)
    }

    /// Keyword-grammar operators reproducing `[lower, upper)` EXACTLY — for
    /// the "See all in keyword search" escalation, whose saved query DROPPED
    /// the date filter and searched all history (codex round-7 P2,
    /// 2026-12-10). Day-aligned bounds use the readable day-name forms
    /// (`after:X` = [X's next day start, ∞), `before:Y` = (−∞, Y's first
    /// instant)); mid-day bounds use strict ISO-8601 timestamps, which the
    /// grammar resolves to exact instants (`after:T` = [T, ∞), `before:T` =
    /// (−∞, T)) — the previous outward day-widening admitted rows OUTSIDE
    /// the requested window (codex round-9 P2, 2026-12-11; round 8 flagged
    /// the inward cut). An EMPTY window reproduces as a contradictory pair.
    static func keywordDateOperators(
        reproducing range: ClosedRange<Date>, calendar cal: Calendar = .current
    ) -> String? {
        guard let loDay = cal.dateInterval(of: .day, for: range.lowerBound),
              let hiDay = cal.dateInterval(of: .day, for: range.upperBound)
        else { return nil }
        if range.lowerBound >= range.upperBound {
            // after:X ∩ before:X = [X.end, ∞) ∩ (−∞, X.start) = ∅.
            let name = gregorianDayName(loDay.start, calendar: cal)
            return "after:\(name) before:\(name)"
        }
        let afterPart: String
        if range.lowerBound == loDay.start {
            let previousDay = loDay.start.addingTimeInterval(-1)
            // A floor at year 1 has no namable previous day: formatting the
            // BCE day without an era produced "0001-12-31", which re-parses
            // as Dec 31 of year 1 AD — a year LATE (codex round-10 P3).
            // Dropping the after-part instead substituted `distantPast` for
            // the LOCAL year-1 floor and shifted the reparsed lower bound
            // by the zone offset (codex round-11 P3) — the timestamped
            // `after:` (inclusive of its exact instant) reproduces the
            // floor in every zone.
            afterPart = gregorian(matching: cal).component(.era, from: previousDay) == 1
                ? "after:\(gregorianDayName(previousDay, calendar: cal))"
                : "after:\(instantName(wireClamped(range.lowerBound)))"
        } else {
            afterPart = "after:\(instantName(wireClamped(range.lowerBound)))"
        }
        let beforePart = range.upperBound == hiDay.start
            ? "before:\(gregorianDayName(hiDay.start, calendar: cal))"
            : "before:\(instantName(wireClamped(range.upperBound)))"
        return "\(afterPart) \(beforePart)"
    }

    /// The earliest instant the era-less wire grammar can express:
    /// 0001-01-01T00:00:00Z. East of UTC, the LOCAL year-one floor is a
    /// BCE instant in UTC; `instantName` formatted its year-of-era without
    /// the era and the reparse landed a year LATE (codex round-12 P3).
    /// Clamping forward loses only the sub-day BCE sliver, which precedes
    /// every expressible wire time (and every real message by millennia).
    static let wireFloorInstant: Date = {
        var g = Calendar(identifier: .gregorian)
        g.timeZone = TimeZone(identifier: "UTC") ?? g.timeZone
        return g.date(from: DateComponents(era: 1, year: 1, month: 1, day: 1))
            ?? Date(timeIntervalSinceReferenceDate: -63_113_904_000)
    }()

    static func wireClamped(_ date: Date) -> Date {
        date < wireFloorInstant ? wireFloorInstant : date
    }

    /// Gregorian `YYYY-MM-DD` name of the civil day containing `date`
    /// (user's zone — the wire/operator convention).
    static func gregorianDayName(_ date: Date, calendar cal: Calendar) -> String {
        let df = DateFormatter()
        let greg = gregorian(matching: cal)
        df.calendar = greg
        df.timeZone = greg.timeZone
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        return df.string(from: date)
    }
}
