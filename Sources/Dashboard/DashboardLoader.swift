//
//  DashboardLoader.swift
//  Hourglass
//
//  Aggregates `chat.db` into a `DashboardStats` snapshot. Pushes everything
//  reasonable into SQL — we count rows in the database, not in Swift. For
//  ~100k-row databases that means sub-100ms instead of multi-second.
//
//  Patterns ported from `reference/scripts/`:
//    - `sent_messages_chart.py` for the per-day bucketing expression
//    - `top_contacts.py` for the contact merge + handle resolution shape
//    - `year_over_year.py` for the matched-window date math
//
//  Honors the canon (plans.md → "Critical Technical Knowledge — chat.db"):
//    - `m.date` is Mac absolute time, dual-format (ns post-10.13, s legacy).
//      We disambiguate with the `> 1e12` rule everywhere.
//    - `m.associated_message_type = 0` ALWAYS — drops tapbacks and reactions
//      from every count.
//    - For 1:1 contact stats we fall back to chat participants when
//      `m.handle_id` is NULL (sent messages), per the `COALESCE` trick in
//      `top_contacts.py`.
//    - `chat.style = 45` = 1:1, `= 43` = group.
//

import AppKit // hint capping measures text in the row's actual font
import Foundation
import GRDB

public enum DashboardLoader {

    /// User-selectable rollup window. Drives the headline counters, time-series
    /// bucketing, and contact/group rankings so the complete Overview page
    /// always describes one consistent period.
    public enum Window: Sendable, Hashable, CaseIterable, Identifiable {
        case last30Days
        case last12Months
        case allTime

        public var id: Self { self }

        public var label: String {
            switch self {
            case .last30Days: return "30d"
            case .last12Months: return "12m"
            case .allTime: return "All"
            }
        }

        /// Default bucketing for this preset, used by the legacy SQL
        /// `loadSync` path (which still pre-aggregates in SQL per
        /// preset). **For chart display, prefer `Bucketing.forRange(_:)`
        /// against the active range** — that's the unified policy
        /// shared by the segmented selector AND the navigator drag.
        public var bucketing: Bucketing {
            switch self {
            case .last30Days: return .day
            case .last12Months: return .month
            case .allTime: return .month
            }
        }
    }

    /// How we group the time series.
    public enum Bucketing: Sendable, Hashable {
        case day
        case week
        case month

        /// Pick a bucketing that yields ~30 readable bars for a given
        /// visible range. This is the **unified policy** the dashboard
        /// applies whether the range came from the segmented selector
        /// (`30d / 12m / All`) or from a navigator drag — bucketing
        /// follows length, not preset, so the chart density is
        /// consistent across both control surfaces.
        ///
        /// Thresholds (chosen for comfortable visual density, in the
        /// ~20–60 bar range across common spans):
        ///   - ≤ 60 days   → `.day`     (a 30-day month → 30 bars; a 60-day
        ///                                span → 60 bars, still tight enough
        ///                                to read)
        ///   - ≤ 395 days  → `.week`    (a 12-month / 365-day span → ~52
        ///                                weekly bars; the 13-month / 395-day
        ///                                ceiling keeps "12m" and a slight
        ///                                over-drag in the same bucket
        ///                                regime so the chart density doesn't
        ///                                flicker at the segment boundary)
        ///   - > 395 days  → `.month`   (multi-year history → ~12 bars per
        ///                                year, scales gracefully into
        ///                                Apple-Stocks-style "All time")
        ///
        /// The chart re-bins on the same in-memory `dailyOverview`, so
        /// switching resolutions has zero SQL cost.
        public static func forRange(_ range: ClosedRange<Date>) -> Bucketing {
            let seconds = range.upperBound.timeIntervalSince(range.lowerBound)
            // ~ days, rounded up so a brush that just kisses 61 days
            // promotes to weekly rather than fluttering at the boundary.
            let days = max(0, Int(ceil(seconds / 86_400)))
            if days <= 60 { return .day }
            if days <= 395 { return .week }
            return .month
        }

        /// The SQLite `strftime` format for this resolution. Always anchored
        /// to local time — Mac absolute time goes through `localtime` first.
        var strftimeFormat: String {
            switch self {
            case .day:   return "%Y-%m-%d"
            case .week:  return "%Y-%W"     // ISO week number
            case .month: return "%Y-%m"
            }
        }

        /// Parse a bucket label back to a `Date` (start of bucket, local TZ).
        func parseBucket(_ label: String, calendar: Calendar) -> Date? {
            let df = DateFormatter()
            df.calendar = calendar
            df.timeZone = calendar.timeZone
            df.locale = Locale(identifier: "en_US_POSIX")
            switch self {
            case .day:
                df.dateFormat = "yyyy-MM-dd"
                return df.date(from: label)
            case .month:
                df.dateFormat = "yyyy-MM"
                return df.date(from: label)
            case .week:
                // SQLite's %W is 00-53, week of year, MONDAY-start. The
                // previous code passed `calendar.firstWeekday` (= Sunday
                // on US locales) which placed weekly bucket dates on
                // Sunday instead of Monday — codex audit M6 fix.
                //
                // We force a Monday-start Gregorian calendar locally so
                // the parsed date lands on the same day SQLite would
                // call "the start of week %W", regardless of which day
                // the user's locale considers the start of the week.
                let parts = label.split(separator: "-")
                guard parts.count == 2,
                      let year = Int(parts[0]),
                      let week = Int(parts[1]) else { return nil }
                var weekCal = Calendar(identifier: .gregorian)
                weekCal.timeZone = calendar.timeZone
                weekCal.firstWeekday = 2 // Monday (Sunday = 1, Monday = 2)
                weekCal.minimumDaysInFirstWeek = 4 // ISO-style
                var comps = DateComponents()
                comps.weekOfYear = max(week, 1)
                comps.yearForWeekOfYear = year
                comps.weekday = 2 // Monday
                return weekCal.date(from: comps)
            }
        }
    }

    /// Load every panel's data in one batch. The work runs on the GRDB read
    /// queue; the caller awaits a single `Sendable` value.
    public static func load(
        database: ChatDatabase,
        contacts: ResolvedContacts,
        window: Window,
        now: Date = Date(),
        calendar: Calendar = .current
    ) async throws -> DashboardStats {

        // GRDB's read queue isn't async-throws-friendly across actors, so we
        // hop to a detached task. The work itself is plain SQL.
        return try await Task.detached(priority: .userInitiated) {
            try loadSync(
                database: database,
                contacts: contacts,
                window: window,
                now: now,
                calendar: calendar
            )
        }.value
    }

    /// Synchronous variant — exposed for tests so they can run without a
    /// surrounding async context.
    public static func loadSync(
        database: ChatDatabase,
        contacts: ResolvedContacts,
        window: Window,
        now: Date = Date(),
        calendar: Calendar = .current
    ) throws -> DashboardStats {

        let dateRange = dateRange(for: window, now: now, calendar: calendar)

        return try database.dbQueue.read { db in
            // `wholeDayBounds: true` — preset ranges from `dateRange(for:)`
            // are day-shaped by construction; the SQL cutoffs must land
            // exactly on the local day boundaries to match the
            // aggregate's day buckets (see `dateClause`).
            let overview = try loadOverview(db: db, dateRange: dateRange, wholeDayBounds: true)
            let timeSeries = try loadTimeSeries(
                db: db,
                bucketing: window.bucketing,
                dateRange: dateRange,
                calendar: calendar,
                wholeDayBounds: true
            )
            let topContacts = try loadTopContacts(
                db: db,
                dateRange: dateRange,
                contacts: contacts,
                wholeDayBounds: true
            )
            let topGroups = try loadTopGroups(
                db: db,
                dateRange: dateRange,
                contacts: contacts,
                wholeDayBounds: true
            )
            return DashboardStats(
                overview: overview,
                timeSeries: timeSeries,
                topContacts: topContacts,
                topGroups: topGroups
            )
        }
    }

    // MARK: - Overview

    /// Header strip: total / sent / received / chats / span. Every value is
    /// scoped to the same range as the chart and leaderboards. This matters on
    /// cold launch: the fast SQL snapshot is the first thing the user sees,
    /// before the all-time brush aggregate has finished loading.
    static func loadOverview(
        db: Database,
        dateRange: ClosedRange<Date>? = nil,
        wholeDayBounds: Bool = false
    ) throws -> DashboardStats.OverviewCounters {
        struct Row1: FetchableRecord {
            let total: Int
            let sent: Int
            let received: Int
            let minDate: Int64?
            let maxDate: Int64?
            init(row: Row) {
                total = row["total"] ?? 0
                sent = row["sent"] ?? 0
                received = row["received"] ?? 0
                minDate = row["min_date"]
                maxDate = row["max_date"]
            }
        }

        let (dateSQL, dateArgs) = dateClause(dateRange, wholeDayBounds: wholeDayBounds)

        // One query for the message counters and visible date span. The
        // COALESCE on is_from_me defends against pathological rows where the
        // column is NULL — treat as received.
        let counters = try Row1.fetchOne(db, sql: """
            SELECT
                COUNT(*)                                                        AS total,
                SUM(CASE WHEN m.is_from_me = 1 THEN 1 ELSE 0 END)               AS sent,
                SUM(CASE WHEN COALESCE(m.is_from_me, 0) = 0 THEN 1 ELSE 0 END)  AS received,
                MIN(m.date)                                                     AS min_date,
                MAX(m.date)                                                     AS max_date
            FROM message m
            WHERE m.associated_message_type = 0
              \(dateSQL)
            """, arguments: StatementArguments(dateArgs))

        // Count only chats that have at least one REAL message — drop
        // tapbacks/reactions from the qualifying set and drop chats with
        // zero qualifying rows. macOS iMessage accumulates "ghost" chats
        // (a contact texted once, no reply; a spam SMS; a chat that was
        // emptied) over the years; counting `SELECT COUNT(*) FROM chat`
        // raw badly overstates "conversations you've had". A chat with
        // only reactions in it isn't a conversation either — those rows
        // mean someone reacted to a message you sent in a 1:1 they
        // already had with someone else but the join row landed under a
        // different chat (rare, but real in older DBs).
        let chats = try Int.fetchOne(db, sql: """
            SELECT COUNT(DISTINCT cmj.chat_id)
            FROM chat_message_join cmj
            JOIN message m ON m.ROWID = cmj.message_id
            WHERE m.associated_message_type = 0
              \(dateSQL)
            """, arguments: StatementArguments(dateArgs)) ?? 0

        let oldest = counters?.minDate.map(MessageDate.date(fromRaw:))
        let newest = counters?.maxDate.map(MessageDate.date(fromRaw:))

        return DashboardStats.OverviewCounters(
            total: counters?.total ?? 0,
            sent: counters?.sent ?? 0,
            received: counters?.received ?? 0,
            chats: chats,
            oldest: oldest,
            newest: newest
        )
    }

    // MARK: - Time series

    /// Per-bucket sent/received counts.
    ///
    /// We do all the bucketing in SQL via `strftime` on the Mac→Unix
    /// conversion. Two important details:
    ///
    /// 1. The disambiguation expression
    ///    `CASE WHEN m.date > 1e12 THEN m.date / 1e9 ELSE m.date END`
    ///    runs INSIDE `strftime`, so ns and seconds rows go through the same
    ///    formatter. (Same pattern as `sent_messages_chart.py`.)
    /// 2. We use `'localtime'` for the conversion — buckets line up with the
    ///    user's local clock, not UTC.
    static func loadTimeSeries(
        db: Database,
        bucketing: Bucketing,
        dateRange: ClosedRange<Date>?,
        calendar: Calendar,
        wholeDayBounds: Bool = false
    ) throws -> [DashboardStats.TimeBucket] {

        let (dateSQL, dateArgs) = dateClause(dateRange, wholeDayBounds: wholeDayBounds)
        let format = bucketing.strftimeFormat

        let sql = """
            SELECT
                strftime(?, datetime(
                    CASE WHEN m.date > 1000000000000
                         THEN m.date / 1000000000
                         ELSE m.date
                    END + 978307200,
                    'unixepoch', 'localtime'
                )) AS bucket,
                SUM(CASE WHEN m.is_from_me = 1 THEN 1 ELSE 0 END) AS sent,
                SUM(CASE WHEN COALESCE(m.is_from_me, 0) = 0 THEN 1 ELSE 0 END) AS received
            FROM message m
            WHERE m.associated_message_type = 0
              \(dateSQL)
            GROUP BY bucket
            HAVING bucket IS NOT NULL
            ORDER BY bucket ASC
            """

        var args: [DatabaseValueConvertible] = [format]
        args.append(contentsOf: dateArgs)

        let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))

        var buckets: [DashboardStats.TimeBucket] = []
        buckets.reserveCapacity(rows.count)
        for row in rows {
            let bucket: String? = row["bucket"]
            let sent: Int = row["sent"] ?? 0
            let received: Int = row["received"] ?? 0
            guard let bucket,
                  let date = bucketing.parseBucket(bucket, calendar: calendar) else {
                continue
            }
            buckets.append(DashboardStats.TimeBucket(
                date: date,
                sent: sent,
                received: received
            ))
        }
        return buckets
    }

    // MARK: - Top contacts

    /// "People you text the most" — 1:1 chats only, sent + received pooled.
    /// Merges multiple handles per PERSON via the resolved contact's
    /// identity (`Contact.personKey`), NOT the display name: two distinct
    /// contacts can share a name, and a name key conflated them into one
    /// row — and let the share preselect pick the wrong person's number
    /// (codex audit P1 #6).
    ///
    /// The bucket key for a resolved contact.
    /// `person:` + the contact's stable per-person key. Centralized so
    /// every keyer (snapshot, aggregate series, NL member filters,
    /// nostalgia lookups) emits the exact same string.
    static func contactKey(for contact: Contact) -> String {
        "person:\(contact.personKey)"
    }

    /// The per-person bucket identity for a raw handle string, matching how
    /// `loadTopContacts` collapses handles into one-person buckets (resolved
    /// contacts merge across their handles; unknown handles stay per-handle).
    /// Extracted so a caller that needs to pre-compute a key set for a filter
    /// — e.g. "top contacts restricted to a chat's members" — stays in
    /// lockstep with the loader's bucketing instead of duplicating (and
    /// drifting from) the key logic.
    ///
    /// `handles` is the person's own reachable-address list (normalized,
    /// sorted — phones sort before emails because "+" < letters): the
    /// resolved contact's full handle set, or the single normalized
    /// handle for unknowns. It rides along into `ContactStat.handles` so
    /// share preselects never reverse-map through a display name.
    static func contactIdentity(
        forHandle raw: String,
        contacts: ResolvedContacts
    ) -> (key: String, displayName: String, avatarData: Data?, handles: [String]) {
        let handle = Handle(raw: raw)
        if let resolved = contacts.byHandle[handle], !resolved.displayName.isEmpty {
            return (
                contactKey(for: resolved),
                resolved.displayName,
                resolved.avatarData,
                resolved.handles.map(\.normalized).sorted()
            )
        }
        return ("handle:\(handle.normalized)", raw, nil, [handle.normalized])
    }

    /// Attach display hints to rows whose display name collides with
    /// another row in the SAME final leaderboard — now that buckets key
    /// on person identity, two different people named "Alex Lee" are two
    /// rows, and the UI must tell them apart. Pure; both ranking paths
    /// (SQL snapshot and aggregate recompute) run it after their final
    /// cut so the labels agree when the aggregate swaps in.
    ///
    /// Policy: the common case (no collision on screen) gets NO suffix.
    /// Colliding rows get a short handle-derived hint — "…0100" from the
    /// person's first phone, else their first (email) handle. If two
    /// colliding rows produce the SAME short hint (two phones ending in
    /// the same four digits), everyone in that name group escalates to
    /// their full first handle, which is unique per person (handle sets
    /// are disjoint across resolved contacts, and handle-keyed rows ARE
    /// their handle).
    static func applyContactDisambiguators(
        _ stats: [DashboardStats.ContactStat]
    ) -> [DashboardStats.ContactStat] {
        // Group by the ON-SCREEN collision key, not raw equality: names
        // differing only by invisible scalars render identically (codex
        // round 7), and LONG names differing only mid-string can be
        // truncated into identical labels (codex round 9 — 'Alexandria
        // Catherine Anna/Jane Elizabeth Montgomery'). The displayed name
        // itself is untouched.
        var indexesByName: [String: [Int]] = [:]
        for (i, stat) in stats.enumerated() {
            indexesByName[nameCollisionKey(stat.displayName), default: []].append(i)
        }
        guard indexesByName.values.contains(where: { $0.count > 1 }) else {
            return stats
        }
        var out = stats
        // Choose each colliding group's hint CANDIDATES per group, but
        // enforce uniqueness in ONE global pass: per-group uniqueness let
        // two rows in DIFFERENT name groups share a hint ('alex.westwood@…'
        // twice), and the shared hint's own width then squeezed the names
        // until their difference vanished (codex round 11). The window
        // escalation draws on each row's FULL handle so a cross-group
        // clash surfaces the domains, not ordinals.
        var chosenAll: [Int: String] = [:]
        var escalation: [Int: String] = [:]
        for (_, indexes) in indexesByName where indexes.count > 1 {
            // No hint noise where no ambiguity is possible: a group whose
            // members are ALL visibly distinct and ALL narrow enough to
            // render whole at every supported width can never conflate —
            // distinct whole text is distinct pixels (codex round 12,
            // non-blocking: 'James Brown' vs 'James I Brown' share
            // measured ends but both render untruncated). The predicate
            // is per-name and single-sided, so there is no straddle
            // class: one wide member re-hints the whole group.
            let visibleNames = indexes.map { visibleFold(stats[$0].displayName) }
            if Set(visibleNames).count == indexes.count,
               visibleNames.allSatisfy({ nameRenderWidth($0) <= nameAlwaysWholeWidth }) {
                continue
            }
            var shortHints: [Int: String] = [:]
            for i in indexes {
                shortHints[i] = shortHandleHint(
                    forHandles: out[i].handles.map(visibleFold)
                )
            }
            let hintsCollide = Dictionary(grouping: indexes) { shortHints[$0] ?? "" }
                .contains { !$0.key.isEmpty && $0.value.count > 1 }
            for i in indexes {
                let hint = hintsCollide
                    ? out[i].handles.first.map(visibleFold)
                    : shortHints[i]
                guard let hint, !hint.isEmpty else { continue }
                chosenAll[i] = hint
                escalation[i] = out[i].handles.first.map(visibleFold) ?? hint
            }
        }
        for (i, hint) in uniqueCompactHints(chosenAll, escalatingFrom: escalation) {
            out[i] = out[i].withDisambiguator(hint)
        }
        return out
    }

    /// Display cap for collision hints, in RENDERED-WIDTH units (a narrow
    /// Latin character is 1, a full-width/CJK glyph is 2). Hints are
    /// bounded at the DATA layer so the row layout never has to choose
    /// between a readable name/total and a distinguishable hint (codex
    /// rounds 2–3). A character count alone cannot bound points — 18
    /// full-width glyphs render roughly twice as wide as 18 Latin ones
    /// and SwiftUI's middle truncation then erases the one distinguishing
    /// character (codex round 7) — so every cap here counts width units.
    static let hintDisplayCap = 18

    /// Approximate terminal-style display width: full-width/CJK/emoji
    /// glyphs count 2, everything else 1. (Invisible formatting scalars
    /// never reach the width math — hint sources are folded through
    /// `strippingInvisibles` first.)
    static func displayWidth(_ s: String) -> Int {
        s.reduce(0) { $0 + charDisplayWidth($1) }
    }

    private static func charDisplayWidth(_ c: Character) -> Int {
        isWide(c) ? 2 : 1
    }

    private static func isWide(_ c: Character) -> Bool {
        // Emoji render double-width regardless of code-block ranges:
        // VS16-forced presentation ("❤️" is U+2764 + U+FE0F — neither
        // scalar reports Emoji_Presentation, codex round 8), default-emoji
        // scalars, and any emoji-class base outside ASCII-ish territory
        // (macOS renders many default-TEXT emoji scalars emoji-style
        // anyway, so overcounting their width is the safe direction —
        // a too-short hint still renders whole; a too-long one truncates
        // away its distinguisher).
        if c.unicodeScalars.contains(where: {
            $0.properties.isEmojiPresentation || $0.value == 0xFE0F
        }) {
            return true
        }
        if let first = c.unicodeScalars.first,
           first.properties.isEmoji, first.value >= 0x2190 {
            return true
        }
        guard let u = c.unicodeScalars.first?.value else { return false }
        switch u {
        case 0x1100...0x115F,     // Hangul Jamo
             0x2E80...0x303E,     // CJK radicals … symbols/punctuation
             0x3041...0x33FF,     // kana … CJK compatibility
             0x3400...0x4DBF,     // CJK extension A
             0x4E00...0x9FFF,     // CJK unified ideographs
             0xA000...0xA4CF,     // Yi
             0xAC00...0xD7A3,     // Hangul syllables
             0xF900...0xFAFF,     // CJK compatibility ideographs
             0xFE30...0xFE4F,     // CJK compatibility forms
             0xFF00...0xFF60,     // full-width forms
             0xFFE0...0xFFE6,
             0x1F300...0x1FAFF,   // emoji blocks
             0x20000...0x3FFFD:   // CJK extensions B+
            return true
        default:
            return false
        }
    }

    /// Fold a string to its VISIBLE characters: zero-width and formatting
    /// scalars (U+200B, bidi controls, BOM, …) render as nothing, so two
    /// hints differing only by them are byte-distinct but pixel-identical
    /// (codex round 7 — a U+200B inside `alex@example.net` defeated the
    /// collision check against `alex@example.org`). Hint derivation and
    /// comparison run on the folded form; identity keys and share handles
    /// keep the original strings.
    ///
    /// The predicate is Unicode's own Default_Ignorable_Code_Point —
    /// "rendered invisible when unsupported" — plus Cf/Cc. Cf alone
    /// missed the NONSPACING-MARK invisibles: U+FE0F (variation selector)
    /// and U+034F (combining grapheme joiner) are category Mn, slipped
    /// through, and defeated the short-hint comparison from inside a
    /// local part (codex round 8). Ordinary combining accents are NOT
    /// default-ignorable and survive — folding must never change what a
    /// legitimately accented hint shows.
    static func strippingInvisibles(_ s: String) -> String {
        guard s.unicodeScalars.contains(where: isInvisible) else { return s }
        return String(String.UnicodeScalarView(
            s.unicodeScalars.filter { !isInvisible($0) }
        ))
    }

    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isDefaultIgnorableCodePoint { return true }
        let category = scalar.properties.generalCategory
        return category == .format || category == .control
    }

    /// The full visible fold for hint derivation and comparison: strip
    /// invisibles, then canonicalize PUNCTUATION CONFUSABLES — characters
    /// whose glyphs are indistinguishable from an ASCII neighbor in UI
    /// fonts. Codex round 9: `alex-lee@…` (U+002D) vs `alex‐lee@…`
    /// (U+2010) compared unequal, so neither escalated to its domain and
    /// the rows rendered pixel-identically. Scope is deliberately the
    /// glyph-identical punctuation class, not UTS #39 confusables at
    /// large — cross-script homoglyph folding (Cyrillic 'а' vs Latin
    /// 'a') is a spoofing-detection feature, not a leaderboard hint's
    /// job, and would corrupt legitimate non-Latin hints.
    static func visibleFold(_ s: String) -> String {
        let stripped = strippingInvisibles(s)
        guard stripped.unicodeScalars.contains(where: { confusableFold[$0] != nil }) else {
            return stripped
        }
        return String(String.UnicodeScalarView(
            stripped.unicodeScalars.map { confusableFold[$0] ?? $0 }
        ))
    }

    private static let confusableFold: [Unicode.Scalar: Unicode.Scalar] = [
        "\u{2010}": "-", // hyphen
        "\u{2011}": "-", // non-breaking hyphen
        "\u{2012}": "-", // figure dash
        "\u{2212}": "-", // minus sign
        "\u{FE63}": "-", // small hyphen-minus
        "\u{00A0}": " ", // no-break space
        "\u{202F}": " ", // narrow no-break space
    ]

    /// On-screen collision key for display names: EVERY name keys by its
    /// first and last ~44 measured points in the name font. Names the row
    /// can render whole are covered twice over — the two ends overlap and
    /// determine the entire string, so short names collide only when
    /// visibly equal. Wider names collide exactly when their kept ends
    /// agree, which is what survives truncation in either mode (codex
    /// rounds 9–10: '… Anna/Jane Elizabeth Montgomery', '… Anna/Jane
    /// Westwood' — a CHARACTER-counted end once included the one letter
    /// the 320 pt row actually hid). One uniform key, measured in points:
    /// no length cutoff, because names straddling a cutoff got
    /// incomparable key forms and missed their collision (codex round 11,
    /// 'Alexandra Adam/Abram Moore' at 143.8 vs 149.3 pt around a 146.6 pt
    /// threshold). The ~44 pt ends are comfortably LESS than either kept
    /// end of any truncated render we support, so a character the row can
    /// hide is never what keeps two keys apart; a spurious hint on two
    /// long near-identical names is accurate information either way.
    private static func nameCollisionKey(_ name: String) -> String {
        let visible = visibleFold(name)
        return "\(measuredHead(visible, budget: nameEndWidth))"
            + "\u{1}\(measuredTail(visible, budget: nameEndWidth))"
    }

    /// The name slot's font (TopList renders names in `.body` medium).
    private static func nameRenderWidth(_ s: String) -> CGFloat {
        let body = NSFont.preferredFont(forTextStyle: .body)
        let font = NSFont.systemFont(ofSize: body.pointSize, weight: .medium)
        return (s as NSString).size(withAttributes: [.font: font]).width
    }

    private static let nameEndWidth: CGFloat =
        nameRenderWidth(String(repeating: "n", count: 6))

    /// A name at most this wide renders WHOLE in every supported row:
    /// 14 narrow characters' measured width (~108 pt) sits well under the
    /// 143.8 pt name codex's 320 pt production renders proved truncates,
    /// while comfortably covering ordinary short names. Used only to skip
    /// hint NOISE for groups of visibly distinct short names — never to
    /// decide that two names are ambiguous.
    private static let nameAlwaysWholeWidth: CGFloat =
        nameRenderWidth(String(repeating: "n", count: 14))

    /// Longest prefix/suffix whose per-character measured widths sum
    /// within `budget`. Summing characters overestimates shaped width
    /// (kerning only shrinks), which keeps the ends CONSERVATIVE — fewer
    /// characters in the key than the row could ever hide.
    private static func measuredHead(_ s: String, budget: CGFloat) -> Substring {
        var end = s.startIndex
        var width: CGFloat = 0
        while end < s.endIndex {
            width += nameRenderWidth(String(s[end]))
            if width > budget { break }
            end = s.index(after: end)
        }
        return s[..<end]
    }

    private static func measuredTail(_ s: String, budget: CGFloat) -> Substring {
        var start = s.endIndex
        var width: CGFloat = 0
        while start > s.startIndex {
            let previous = s.index(before: start)
            width += nameRenderWidth(String(s[previous]))
            if width > budget { break }
            start = previous
        }
        return s[start...]
    }

    /// The hint slot's actual font (TopList renders hints in `.callout`),
    /// and the measured point budget a hint must fit: the rendered width
    /// of 19 narrow characters — the widest label codex's 320 pt row
    /// renders verified fits whole. Character/width-unit caps are kept as
    /// the fast deterministic first pass, but the FINAL authority is a
    /// measurement in this font: no code-point class table can bound
    /// points (CJK, VS16 emoji, keycap sequences, and Thai clusters each
    /// defeated a previous table — codex rounds 7–9).
    static let hintPointBudget: CGFloat =
        hintRenderWidth(String(repeating: "n", count: 19))

    /// Measured single-line width of `s` in the hint font (the lookup is
    /// per-call because NSFont is not Sendable; collisions are rare and
    /// hints short, so this is nowhere near a hot path). NSStringDrawing
    /// is thread-safe, and loaders already run off-main.
    static func hintRenderWidth(_ s: String) -> CGFloat {
        let font = NSFont.preferredFont(forTextStyle: .callout)
        return (s as NSString).size(withAttributes: [.font: font]).width
    }

    /// Shrink `cap` until `make(cap)`'s measured width fits the point
    /// budget. The unit-based caps keep results deterministic and fast;
    /// this loop is the font-true backstop for scripts the unit table
    /// underestimates.
    private static func fitToPointBudget(
        startingCap cap: Int, make: (Int) -> String
    ) -> String {
        var cap = cap
        var out = make(cap)
        while hintRenderWidth(out) > hintPointBudget, cap > 3 {
            cap -= 1
            out = make(cap)
        }
        return out
    }

    /// Bound every hint to a display-friendly length by MIDDLE-ellipsis
    /// (both ends survive — `alex@…o.org` vs `alex@…o.net` stay distinct
    /// where tail truncation rendered them identically), while keeping
    /// the capped forms UNIQUE within the group.
    ///
    /// When plain capping makes two hints equal (long addresses that
    /// differ only in their middles, e.g. `…@office-a.….org` vs the
    /// `office-b` twin — codex round 3 on e0d0860), colliding CLUSTERS
    /// re-derive their hints from each string's DIVERGENCE WINDOW: the
    /// characters outside the cluster's common prefix/suffix, plus a
    /// little context, ellipsis-affixed (`…ice-a.int…`).
    ///
    /// Uniqueness is validated GLOBALLY and the window pass runs up to
    /// twice (codex round 5 on 741c060): a 3-way cluster can leave two
    /// members colliding after the first pass (their shared prefix runs
    /// deeper than the cluster-wide one — the second pass re-anchors at
    /// THEIR divergence), and two independently-windowed pairs can
    /// produce the same hints as each other (both pairs differ at
    /// `office-a`/`office-b`). Anything still colliding after two
    /// passes gets a deterministic ` #n` ordinal (ordered by final
    /// leaderboard position, identical across the snapshot and
    /// aggregate paths) — a BOUNDED last-resort discriminator. The view
    /// never receives an over-long hint: every output is within the
    /// display cap plus the ellipsis/ordinal affixes, measured in WIDTH
    /// units so wide-glyph hints respect the same point budget (codex
    /// round 7). Window hints are capped HEAD-KEPT, so the divergence
    /// character a two-string window anchors near its head always
    /// survives; the ordinal backstop covers any capping pathology
    /// regardless. Inputs are folded through `strippingInvisibles` here,
    /// so zero-width scalars can neither fake distinctness nor leak into
    /// an emitted hint, whichever path a caller takes.
    /// `escalatingFrom` supplies each row's FULL handle: when two rows'
    /// candidate hints collide — including across different NAME groups
    /// (codex round 11) — the divergence windows re-derive from these
    /// instead of the (possibly identical) short candidates, so e.g. two
    /// `alex.westwood@…` rows surface `…ple.org` / `…ple.net` rather
    /// than falling through to ordinals.
    static func uniqueCompactHints(
        _ hints: [Int: String],
        escalatingFrom fullSource: [Int: String]? = nil
    ) -> [Int: String] {
        let source = hints.mapValues(visibleFold)
        let windowSource = fullSource?.mapValues(visibleFold) ?? source
        var out = source.mapValues { middleEllipsized($0, max: hintDisplayCap) }

        // Up to two global window passes. Each pass re-derives every
        // currently-colliding cluster from its members' FULL strings —
        // the second pass anchors at a deeper divergence than the first
        // wherever a sub-cluster survived it.
        for _ in 0..<2 {
            let clusters = duplicateHintClusters(in: out)
            if clusters.isEmpty { return out }
            for cluster in clusters {
                let keys = cluster.sorted()
                let windows = divergenceWindows(
                    for: keys.map { windowSource[$0] ?? source[$0] ?? "" }
                )
                for (i, key) in keys.enumerated() {
                    out[key] = headEllipsized(windows[i], max: hintDisplayCap)
                }
            }
        }

        // Bounded last-resort discriminator for whatever still collides
        // (pathological near-identical address families). Never the full
        // strings — handing the view 50+ char hints is exactly the
        // rendering bug this pipeline exists to prevent.
        //
        // Ordinals are assigned against a RESERVED set of every label
        // already in use (codex round 6 on 89c661e): `Handle.normalize`
        // preserves spaces in email-ish strings, so a malformed stored
        // address can literally BE "a@offi… #1" — a generated ordinal
        // must skip labels some other person already occupies. Distinct
        // clusters have distinct bases by construction, so cross-cluster
        // generated labels can't collide with each other; the reserved
        // set guards against pre-existing singletons.
        let clusters = duplicateHintClusters(in: out)
        if !clusters.isEmpty {
            let clusteredKeys = Set(clusters.flatMap { $0 })
            var occupied = Set(
                out.filter { !clusteredKeys.contains($0.key) }.values
            )
            for cluster in clusters.sorted(by: { ($0.min() ?? 0) < ($1.min() ?? 0) }) {
                var n = 0
                for key in cluster.sorted() {
                    let base = out[key] ?? ""
                    var label: String
                    repeat {
                        n += 1
                        let ordinal = n
                        // The whole label (base + ordinal) must fit the
                        // measured budget — shrink the base, never the
                        // ordinal: the ordinal is the distinguisher and
                        // it is tail-anchored, which SwiftUI's middle
                        // truncation preserves.
                        label = fitToPointBudget(startingCap: hintDisplayCap) {
                            "\(unitHeadEllipsized(base, max: $0)) #\(ordinal)"
                        }
                    } while occupied.contains(label)
                    occupied.insert(label)
                    out[key] = label
                }
            }
        }
        return out
    }

    /// Key groups whose current candidate hints are identical (and
    /// non-empty) — the clusters that still need disambiguation work.
    private static func duplicateHintClusters(in candidates: [Int: String]) -> [[Int]] {
        Dictionary(grouping: candidates.keys) { candidates[$0] ?? "" }
            .filter { !$0.key.isEmpty && $0.value.count > 1 }
            .values.map(Array.init)
    }

    /// For a set of DISTINCT strings, the per-string substring spanning
    /// everything outside the group's longest common prefix and suffix,
    /// padded with up to `context` characters of shared context on each
    /// side and ellipsis-affixed where trimmed. Equal windows imply equal
    /// strings, so UNCAPPED windows are pairwise distinct; for two
    /// strings the window starts `context` characters BEFORE their first
    /// differing character, so under HEAD-KEPT capping (`headEllipsized`)
    /// that character always survives: it sits within ellipsis + context
    /// + itself ≤ 1 + 2·context + 2 width units of the head — inside the
    /// kept head at `hintDisplayCap` for narrow and wide glyphs alike.
    /// Multi-string clusters can diverge pairwise deeper than the group
    /// divergence; the second window pass and the ordinal backstop in
    /// `uniqueCompactHints` cover those.
    static func divergenceWindows(for strings: [String], context: Int = 4) -> [String] {
        guard strings.count > 1,
              let minCount = strings.map(\.count).min(), minCount > 0 else {
            return strings
        }
        let chars = strings.map(Array.init)

        // Longest common prefix across the group.
        var p = 0
        outerP: while p < minCount {
            let c = chars[0][p]
            for s in chars where s[p] != c { break outerP }
            p += 1
        }
        // Longest common suffix, clamped so every string keeps at least
        // one in-window character after the prefix.
        var q = 0
        outerQ: while q < minCount - p {
            let c = chars[0][chars[0].count - 1 - q]
            for s in chars where s[s.count - 1 - q] != c { break outerQ }
            q += 1
        }
        if p + q >= minCount { q = max(0, minCount - p - 1) }

        return chars.map { s in
            let start = max(0, p - context)
            let end = min(s.count, s.count - q + context)
            guard start < end else { return String(s) }
            let body = String(s[start..<end])
            let head = start > 0 ? "…" : ""
            let tail = end < s.count ? "…" : ""
            return head + body + tail
        }
    }

    /// Keep the first and last chunks of an over-long string around a
    /// single "…". Strings within the cap pass through untouched. `max`
    /// is a WIDTH budget (see `displayWidth`), so the output renders
    /// within the same point budget for every script; for all-narrow
    /// strings this is exactly the old character-count behavior. The
    /// result is then FIT-CHECKED against the measured point budget —
    /// the unit table is a heuristic, the font is the authority (codex
    /// round 9: keycap and Thai clusters under-measured and overflowed
    /// 320 pt).
    static func middleEllipsized(_ s: String, max: Int) -> String {
        fitToPointBudget(startingCap: max) { unitMiddleEllipsized(s, max: $0) }
    }

    private static func unitMiddleEllipsized(_ s: String, max: Int) -> String {
        guard displayWidth(s) > max, max >= 3 else { return s }
        let keep = max - 1 // the "…" costs 1
        let headBudget = keep / 2 + keep % 2
        let tailBudget = keep / 2

        var headEnd = s.startIndex
        var width = 0
        while headEnd < s.endIndex {
            let w = charDisplayWidth(s[headEnd])
            if width + w > headBudget { break }
            width += w
            headEnd = s.index(after: headEnd)
        }
        var tailStart = s.endIndex
        width = 0
        while tailStart > s.startIndex {
            let previous = s.index(before: tailStart)
            let w = charDisplayWidth(s[previous])
            if width + w > tailBudget { break }
            width += w
            tailStart = previous
        }
        // head and tail cannot overlap: together they are capped below
        // max - 1, while the whole string is wider than max.
        return "\(s[s.startIndex..<headEnd])…\(s[tailStart...])"
    }

    /// Keep the HEAD of an over-long string, eliding the tail. Divergence
    /// windows anchor the group's first differing character near their
    /// head (`…` + up to `context` shared characters + the divergence),
    /// so a head-kept cap always preserves the distinguishing character —
    /// a middle ellipsis elided exactly that character for wide-glyph
    /// windows, rendering two different people identically (codex round
    /// 7). The window's own tail is shared-suffix context, so dropping it
    /// loses nothing that separates the cluster. Fit-checked against the
    /// measured point budget like `middleEllipsized`.
    static func headEllipsized(_ s: String, max: Int) -> String {
        fitToPointBudget(startingCap: max) { unitHeadEllipsized(s, max: $0) }
    }

    private static func unitHeadEllipsized(_ s: String, max: Int) -> String {
        guard displayWidth(s) > max, max >= 2 else { return s }
        let budget = max - 1 // the trailing "…" costs 1
        var end = s.startIndex
        var width = 0
        while end < s.endIndex {
            let w = charDisplayWidth(s[end])
            if width + w > budget { break }
            width += w
            end = s.index(after: end)
        }
        return "\(s[s.startIndex..<end])…"
    }

    /// "…0100" for a phone-first handle list; a COMPACT email form
    /// (`local-part@…`) otherwise. Nil when the row has no handles to
    /// hint with.
    ///
    /// Emails are excluded from the phone branch by the `@` check — a
    /// digit-leading address like `123alex@example.com` must hint as an
    /// email, not a bogus "…123" (codex review of dda46b2). The email
    /// hint keeps only the local part: a full address is long enough to
    /// tail-truncate identically for two different domains AND to squeeze
    /// the name/total out of the row (codex round 2). When two colliding
    /// rows share the compact hint too, `applyContactDisambiguators`
    /// escalates to the full first handle — guaranteed distinct across
    /// people — which the row renders middle-truncated so the differing
    /// ends stay visible.
    private static func shortHandleHint(forHandles handles: [String]) -> String? {
        if let phone = handles.first(where: {
            !$0.contains("@") && ($0.hasPrefix("+") || $0.first?.isNumber == true)
        }) {
            let digits = phone.filter(\.isNumber)
            guard !digits.isEmpty else { return phone }
            return "…\(String(digits.suffix(4)))"
        }
        guard let first = handles.first else { return nil }
        if let at = first.firstIndex(of: "@"), at != first.startIndex {
            return String(first[..<at]) + "@…"
        }
        return first
    }

    /// The group's own name, or nil when the row label is generated from
    /// participants ("Group chat with …"). Same whitespace rule as the
    /// labels above.
    static func realChatName(_ displayName: String?) -> String? {
        guard let displayName, !displayName.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return displayName
    }

    /// The person's chats in the Messages database as it is NOW, through a
    /// fresh read-only connection, so a dashboard connection still holding
    /// a replaced file can't answer. Nil when the database can't be opened
    /// or read.
    static func currentChatRowIDs(
        for contact: DashboardStats.ContactStat, at url: URL
    ) async -> [Int64]? {
        let fresh = await Task.detached(priority: .userInitiated) {
            try? ChatDatabase(url: url)
        }.value
        guard let fresh else { return nil }
        return try? await chatRowIDs(for: contact, database: fresh)
    }

    /// Preserve the old with: scope (direct and shared chats), using only
    /// the selected person's normalized handles. Read membership on demand,
    /// off the main thread, without scanning any messages.
    static func chatRowIDs(
        for contact: DashboardStats.ContactStat, database: ChatDatabase
    ) async throws -> [Int64] {
        let handles = Set(contact.handles)
        guard !handles.isEmpty else { return [] }
        return try await database.dbQueue.read { db in
            let rows = try Row.fetchCursor(db, sql: """
                SELECT j.chat_id, h.id
                FROM chat_handle_join j JOIN handle h ON h.ROWID = j.handle_id
                """)
            var ids = Set<Int64>()
            while let row = try rows.next() {
                if let raw: String = row["id"], handles.contains(Handle.normalize(raw)),
                   let id: Int64 = row["chat_id"] {
                    ids.insert(id)
                }
            }
            return ids.sorted()
        }
    }

    static func loadTopContacts(
        db: Database,
        dateRange: ClosedRange<Date>?,
        contacts: ResolvedContacts,
        limit: Int = 50,
        // When non-nil, keep only buckets whose key is in this set. Used to
        // scope the ranking to a chat's members ("of the people in <group>,
        // who you text the most"). Keys come from `contactIdentity`.
        restrictToContactKeys: Set<String>? = nil,
        wholeDayBounds: Bool = false,
        // See `dateClause` — set by the NL delegation so Ask aggregates
        // agree with search over the same half-open range.
        upperExclusive: Bool = false
    ) throws -> [DashboardStats.ContactStat] {

        let (dateSQL, dateArgs) = dateClause(
            dateRange, wholeDayBounds: wholeDayBounds, upperExclusive: upperExclusive)

        // For 1:1 chats (style=45), the partner is the chat's single
        // non-self participant — STABLE across the lifetime of the chat.
        // We derive it from `chat_handle_join` and ignore `m.handle_id`.
        //
        // Why we used to use COALESCE(m.handle_id, …chj…) and why it was
        // wrong: on real iMessage DBs, `m.handle_id` is sometimes a STALE
        // ROWID pointing at a handle row that's been deleted/migrated.
        // The INNER JOIN to `handle h` then silently fails and the
        // message vanishes from the per-contact totals. Empirical on
        // user's DB: chat with Shreeya had 6134 raw sent messages but
        // only 701 attributed through the COALESCE path — 89% of sent
        // messages lost because of orphaned handle_ids, mostly on
        // pre-2024 rows. (See 2026-05-25 plans.md entry.)
        //
        // The chj-only approach gets the right answer for both sent and
        // received in 1:1 chats. Group counts still go through
        // `loadTopGroups` which doesn't need per-partner attribution.
        let sql = """
            SELECT
                h.id AS handle,
                SUM(CASE WHEN m.is_from_me = 1 THEN 1 ELSE 0 END) AS sent,
                SUM(CASE WHEN COALESCE(m.is_from_me, 0) = 0 THEN 1 ELSE 0 END) AS received,
                COUNT(*) AS total
            FROM message m
            JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            JOIN chat ch ON ch.ROWID = cmj.chat_id
            JOIN handle h ON h.ROWID = (
                SELECT chj.handle_id FROM chat_handle_join chj
                WHERE chj.chat_id = ch.ROWID LIMIT 1
            )
            WHERE m.associated_message_type = 0
              AND ch.style = 45
              \(dateSQL)
            GROUP BY h.id
            """

        let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(dateArgs))

        // Merge handles that resolve to the same PERSON (one contact,
        // many handles — keyed on `Contact.personKey`, never the display
        // name, so two different people who share a name stay two
        // buckets). For unknown handles we still aggregate per handle.
        //
        // Avatar handling: the FIRST handle in a merged bucket that has an
        // AddressBook photo wins. Multiple handles → same contact → one
        // `Contact` → one `avatarData`. Person-key buckets take their
        // avatar from the resolved Contact; handle-key buckets stay nil
        // (raw handles never have a photo).
        struct Bucket {
            var name: String
            var sent: Int = 0
            var received: Int = 0
            var total: Int = 0
            var avatarData: Data? = nil
            var handles: [String] = []
        }
        var merged: [String: Bucket] = [:]

        for row in rows {
            guard let raw: String = row["handle"] else { continue }
            let sent: Int = row["sent"] ?? 0
            let received: Int = row["received"] ?? 0
            let total: Int = row["total"] ?? 0

            let (key, displayName, avatarData, handles) = contactIdentity(forHandle: raw, contacts: contacts)

            var bucket = merged[key] ?? Bucket(name: displayName, handles: handles)
            bucket.sent += sent
            bucket.received += received
            bucket.total += total
            // First non-nil avatar wins. Multiple Sources / multiple handles
            // for the same person can in principle disagree on photo, but
            // empirically they don't — `ContactResolver` already collapsed
            // them to a single `Contact.avatarData`.
            if bucket.avatarData == nil, let avatarData {
                bucket.avatarData = avatarData
            }
            merged[key] = bucket
        }

        // Scope to a chat's members when requested. Done after bucketing so
        // multi-handle contacts are already merged under one key.
        if let restrictToContactKeys {
            merged = merged.filter { restrictToContactKeys.contains($0.key) }
        }

        let ranked = merged
            .map { (key, b) in
                DashboardStats.ContactStat(
                    key: key,
                    displayName: b.name,
                    sent: b.sent,
                    received: b.received,
                    total: b.total,
                    avatarData: b.avatarData,
                    handles: b.handles
                )
            }
            .sorted { lhs, rhs in
                if lhs.total != rhs.total { return lhs.total > rhs.total }
                // Two PEOPLE can share a display name now — fall through
                // to the key so equal-total same-name rows order the same
                // way here and in the aggregate recompute (Swift sort is
                // not stable; without this the parity between the SQL
                // snapshot and the preloaded aggregate could flip rows).
                let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
                if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
                return lhs.key < rhs.key
            }
            .prefix(limit)

        // Collision hints go on AFTER the final cut: a suffix appears only
        // when both same-named people are actually on screen together.
        return applyContactDisambiguators(Array(ranked))
    }

    // MARK: - Top groups

    /// One pre-merge `chat` row aggregate — the raw shape `loadTopGroups`
    /// and `loadGroupSeries` feed into `mergeSplitGroupRows`.
    struct SplitGroupRow: Equatable {
        let rowID: Int64
        let displayName: String?  // raw chat.display_name (nil/"" = unnamed)
        let sent: Int
        let total: Int
    }

    /// One logical group after re-home merging.
    struct MergedGroupRow: Equatable {
        /// ROWID of the member row with the highest LIFETIME total (NOT the
        /// window total — see `mergeSplitGroupRows` for why). All per-ROWID
        /// lookups — participants, group photo, share handles — key off this.
        var canonicalRowID: Int64
        /// The canonical member's own LIFETIME total — kept so a later
        /// member can win the canonical slot.
        var canonicalLifetimeTotal: Int
        var displayName: String?
        var sent: Int             // summed across member rows
        var total: Int            // summed across member rows
        var memberRowIDs: [Int64] // every chat ROWID folded into this group
    }

    /// iMessage re-homes a group chat (iMessage ↔ SMS/RCS, e.g. when a
    /// member goes green-bubble) by creating a NEW `chat` row with the
    /// same `display_name` — one logical group can span 2-3 ROWIDs, so a
    /// per-ROWID GROUP BY shows the same named chat twice. Merge rows
    /// whose trimmed display_name is non-empty and identical; unnamed
    /// groups are NOT merged (their identity stays per-ROWID — two
    /// distinct unnamed chats can legitimately share members).
    ///
    /// Two policy rules, both load-bearing (codex review of c6d0365):
    ///
    /// 1. **Membership corroboration.** A same-name match alone is NOT
    ///    enough: two genuinely unrelated groups can share a name (two
    ///    different "Family" chats), and merging them would leak one
    ///    audience's stats into the other's share card. Rows merge only
    ///    when their normalized participant-handle sets overlap by ≥50%
    ///    of the SMALLER row's set (re-homed splinters share nearly all
    ///    members — empirically 6/6 and 4/4 on the real DB — while
    ///    coincidental name twins share few or none). Zero overlap, or
    ///    a row with no known handle set, never merges. `memberHandles`
    ///    maps chat ROWID → normalized handle strings (normalized, not
    ///    handle ROWIDs, so an iMessage-service and an SMS-service handle
    ///    row for the same phone number still count as the same member).
    ///
    /// 2. **Canonical = highest LIFETIME total, tie-break lower ROWID.**
    ///    The snapshot path aggregates within the selected date window
    ///    while the series path aggregates over all time; if canonical
    ///    selection used each path's own totals, a group's
    ///    GroupStat.id/chatRowID (and with it the photo and share
    ///    handles) could flip mid-view when the all-time aggregate
    ///    replaces the SQL snapshot ~0.5s after the dashboard opens.
    ///    `lifetimeTotals` maps chat ROWID → all-time real-message count;
    ///    both call sites pass lifetime numbers computed under identical
    ///    filters, so identical member sets always yield identical
    ///    canonical ROWIDs. Missing entries count as 0.
    ///
    /// Pure function; input order is preserved (first-seen position wins
    /// for a merged group), so callers re-sort afterwards. Canonical
    /// choice is order-independent (max lifetime, then lower ROWID).
    static func mergeSplitGroupRows(
        _ rows: [SplitGroupRow],
        memberHandles: [Int64: Set<String>],
        lifetimeTotals: [Int64: Int]
    ) -> [MergedGroupRow] {
        var out: [MergedGroupRow] = []
        out.reserveCapacity(rows.count)
        // name → indexes in `out` of every (so-far unmerged-with-each-
        // other) group carrying that name. Same-named groups that failed
        // corroboration coexist, so this must be a list, not one index.
        var indexesByName: [String: [Int]] = [:]

        func corroborated(_ a: Int64, _ b: Int64) -> Bool {
            guard let ha = memberHandles[a], !ha.isEmpty,
                  let hb = memberHandles[b], !hb.isEmpty else { return false }
            let overlap = ha.intersection(hb).count
            return overlap > 0 && 2 * overlap >= min(ha.count, hb.count)
        }

        for row in rows {
            let trimmed = row.displayName?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lifetime = lifetimeTotals[row.rowID] ?? 0

            if !trimmed.isEmpty, let candidates = indexesByName[trimmed] {
                // Merge into the first same-named group where membership
                // corroborates the name match against at least one member.
                var target: Int?
                search: for idx in candidates {
                    for member in out[idx].memberRowIDs
                    where corroborated(row.rowID, member) {
                        target = idx
                        break search
                    }
                }
                if let idx = target {
                    out[idx].sent += row.sent
                    out[idx].total += row.total
                    out[idx].memberRowIDs.append(row.rowID)
                    if lifetime > out[idx].canonicalLifetimeTotal
                        || (lifetime == out[idx].canonicalLifetimeTotal
                            && row.rowID < out[idx].canonicalRowID) {
                        out[idx].canonicalRowID = row.rowID
                        out[idx].canonicalLifetimeTotal = lifetime
                    }
                    continue
                }
            }
            if !trimmed.isEmpty { indexesByName[trimmed, default: []].append(out.count) }
            out.append(MergedGroupRow(
                canonicalRowID: row.rowID,
                canonicalLifetimeTotal: lifetime,
                displayName: row.displayName,
                sent: row.sent,
                total: row.total,
                memberRowIDs: [row.rowID]
            ))
        }
        return out
    }

    /// ROWIDs of rows that could possibly merge — those sharing a trimmed,
    /// non-empty display_name with at least one other row. Both call sites
    /// restrict the corroboration/lifetime side queries to this set so the
    /// common case (no duplicate names in the result) costs nothing extra.
    static func duplicateNamedGroupRowIDs(_ rows: [SplitGroupRow]) -> [Int64] {
        var byName: [String: [Int64]] = [:]
        for row in rows {
            let trimmed = row.displayName?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else { continue }
            byName[trimmed, default: []].append(row.rowID)
        }
        return byName.values.filter { $0.count > 1 }.flatMap { $0 }.sorted()
    }

    /// Normalized participant-handle sets for a known set of chats, in one
    /// round-trip. Keys on `Handle.normalize` of `handle.id` (NOT handle
    /// ROWIDs: the same phone number gets separate handle rows per service,
    /// and a re-homed iMessage↔SMS pair must still count as the same
    /// members).
    static func loadChatHandleSets(
        db: Database,
        chatRowIDs: [Int64]
    ) throws -> [Int64: Set<String>] {
        guard !chatRowIDs.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: chatRowIDs.count).joined(separator: ", ")
        let sql = """
            SELECT chj.chat_id AS chat_id, h.id AS handle_id
            FROM chat_handle_join chj
            JOIN handle h ON h.ROWID = chj.handle_id
            WHERE chj.chat_id IN (\(placeholders))
            """
        var args: [DatabaseValueConvertible] = []
        for rowID in chatRowIDs { args.append(rowID) }
        let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))

        var out: [Int64: Set<String>] = [:]
        for row in rows {
            guard let chatID: Int64 = row["chat_id"],
                  let raw: String = row["handle_id"] else { continue }
            out[chatID, default: []].insert(Handle.normalize(raw))
        }
        return out
    }

    /// LIFETIME real-message counts for a known set of chats, in one
    /// round-trip. Feeds canonical-row selection in `mergeSplitGroupRows`
    /// from the windowed snapshot path, which otherwise only knows
    /// in-window totals. Filters match `loadGroupSeries` exactly
    /// (`associated_message_type = 0`; NULL-date rows excluded, mirroring
    /// the series' `HAVING bucket_date IS NOT NULL`) so both paths compute
    /// identical lifetime numbers and therefore identical canonical rows.
    static func loadLifetimeGroupTotals(
        db: Database,
        chatRowIDs: [Int64]
    ) throws -> [Int64: Int] {
        guard !chatRowIDs.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: chatRowIDs.count).joined(separator: ", ")
        let sql = """
            SELECT cmj.chat_id AS chat_id, COUNT(*) AS total
            FROM message m
            JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            WHERE m.associated_message_type = 0
              AND m.date IS NOT NULL
              AND cmj.chat_id IN (\(placeholders))
            GROUP BY cmj.chat_id
            """
        var args: [DatabaseValueConvertible] = []
        for rowID in chatRowIDs { args.append(rowID) }
        let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))

        var out: [Int64: Int] = [:]
        for row in rows {
            guard let chatID: Int64 = row["chat_id"] else { continue }
            out[chatID] = row["total"] ?? 0
        }
        return out
    }

    /// Windowed counts for ONE merged group's member chat rows, counting
    /// each message ROWID exactly once (codex finding 5 on 291de33).
    ///
    /// `chat_message_join` can link a single message ROWID to MULTIPLE
    /// chat rows, and for re-homed groups — the exact rows we merge —
    /// some messages are joined to BOTH the old and the new chat row.
    /// The per-row `GROUP BY ch.ROWID` counts such a message once per
    /// row, and `mergeSplitGroupRows` then SUMS the rows, so a
    /// doubly-joined message was counted twice in the merged totals.
    /// `COUNT(DISTINCT m.ROWID)` across the member set counts it once.
    ///
    /// Only called for merged groups with >1 member row (clusters are
    /// few — 18 on the real DB), so the common unsplit case costs
    /// nothing. Filters match the snapshot query exactly
    /// (`associated_message_type = 0`, same date clause).
    static func loadDedupedGroupCounts(
        db: Database,
        chatRowIDs: [Int64],
        dateRange: ClosedRange<Date>?,
        wholeDayBounds: Bool = false,
        upperExclusive: Bool = false
    ) throws -> (sent: Int, total: Int) {
        guard !chatRowIDs.isEmpty else { return (0, 0) }
        let (dateSQL, dateArgs) = dateClause(
            dateRange, wholeDayBounds: wholeDayBounds, upperExclusive: upperExclusive)
        let placeholders = Array(repeating: "?", count: chatRowIDs.count).joined(separator: ", ")
        // CASE yields NULL for non-matching rows; COUNT(DISTINCT …)
        // ignores NULLs, so `sent` is the distinct count of sent-by-me
        // message ROWIDs only.
        let sql = """
            SELECT
                COUNT(DISTINCT CASE WHEN m.is_from_me = 1 THEN m.ROWID END) AS sent,
                COUNT(DISTINCT m.ROWID) AS total
            FROM message m
            JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            WHERE m.associated_message_type = 0
              AND cmj.chat_id IN (\(placeholders))
              \(dateSQL)
            """
        var args: [DatabaseValueConvertible] = []
        for rowID in chatRowIDs { args.append(rowID) }
        args.append(contentsOf: dateArgs)
        guard let row = try Row.fetchOne(db, sql: sql, arguments: StatementArguments(args)) else {
            return (0, 0)
        }
        return (row["sent"] ?? 0, row["total"] ?? 0)
    }

    /// Per-local-day deduplicated sent/received counts across ONE merged
    /// group's member chat rows — the series-path companion to
    /// `loadDedupedGroupCounts`. A message joined to two member rows
    /// lands on the SAME local day in both rows' per-day accumulators
    /// (one `m.date`), so the day-wise sum counted it twice that day.
    /// Keys are the same `YYYY-MM-DD` localtime bucket strings the main
    /// `loadGroupSeries` query emits; the caller parses them with its
    /// existing calendar/anchor so day indexes agree. Filters match the
    /// series query exactly (`associated_message_type = 0`, NULL-date
    /// rows dropped by the bucket HAVING).
    static func loadDedupedGroupDayCounts(
        db: Database,
        chatRowIDs: [Int64]
    ) throws -> [String: (sent: Int, received: Int)] {
        guard !chatRowIDs.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: chatRowIDs.count).joined(separator: ", ")
        let sql = """
            SELECT
                date(
                    CASE WHEN m.date > 1000000000000
                         THEN m.date / 1000000000
                         ELSE m.date
                    END + 978307200,
                    'unixepoch', 'localtime'
                ) AS bucket_date,
                COUNT(DISTINCT CASE WHEN m.is_from_me = 1 THEN m.ROWID END) AS sent,
                COUNT(DISTINCT CASE WHEN COALESCE(m.is_from_me, 0) = 0 THEN m.ROWID END) AS received
            FROM message m
            JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            WHERE m.associated_message_type = 0
              AND cmj.chat_id IN (\(placeholders))
            GROUP BY bucket_date
            HAVING bucket_date IS NOT NULL
            """
        var args: [DatabaseValueConvertible] = []
        for rowID in chatRowIDs { args.append(rowID) }
        let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))

        var out: [String: (sent: Int, received: Int)] = [:]
        for row in rows {
            guard let bucket: String = row["bucket_date"] else { continue }
            out[bucket] = (row["sent"] ?? 0, row["received"] ?? 0)
        }
        return out
    }

    /// "Group chats you text the most" — ranked by your-sent count in the
    /// window. Limited to `chat.style = 43`. Split rows from iMessage
    /// re-homing are merged by display name (see `mergeSplitGroupRows`).
    /// Groups where the user sent nothing (summed across merged member
    /// rows) are excluded — the filter runs AFTER merging, matching
    /// `DashboardAllTimeAggregate`'s semantics.
    static func loadTopGroups(
        db: Database,
        dateRange: ClosedRange<Date>?,
        contacts: ResolvedContacts,
        limit: Int = 50,
        wholeDayBounds: Bool = false,
        // See `dateClause` — set by the NL delegation so Ask aggregates
        // agree with search over the same half-open range.
        upperExclusive: Bool = false
    ) throws -> [DashboardStats.GroupStat] {

        let (dateSQL, dateArgs) = dateClause(
            dateRange, wholeDayBounds: wholeDayBounds, upperExclusive: upperExclusive)

        // We aggregate count metrics per chat. The chat label (members for
        // unnamed groups) needs a second join, so we keep this query lean
        // and resolve labels in Swift.
        //
        // No SQL LIMIT and no `HAVING sent > 0` here — both must wait
        // until AFTER the Swift-side merge (codex findings 2 + 3 on the
        // c6d0365/291de33 merge work):
        //   - A pre-merge LIMIT can cut a splinter row that belongs to a
        //     top group (undercounting its merged total), or drop a
        //     many-way-split group from the top-N entirely while a lesser
        //     unsplit group makes the cut. This query emits one row per
        //     group chat — a few hundred at most — so fetching all of
        //     them is cheap.
        //   - A per-ROWID `sent > 0` filter silently drops a receive-only
        //     splinter's counts from the merged totals (user sent only in
        //     the pre-re-home row), and hides a group whose only sent
        //     rows live in a splinter — while the aggregate path
        //     (`DashboardAllTimeAggregate.recomputeForRange`) folds those
        //     rows in before ITS sent-check, so the two paths disagreed.
        //     The filter now runs post-merge on the merged group's summed
        //     sent count (see below), keeping the product behavior —
        //     groups the user never sent anything to stay hidden — while
        //     matching the aggregate's semantics.
        let sql = """
            SELECT
                ch.ROWID AS chat_rowid,
                ch.display_name AS display_name,
                SUM(CASE WHEN m.is_from_me = 1 THEN 1 ELSE 0 END) AS sent,
                COUNT(*) AS total
            FROM message m
            JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            JOIN chat ch ON ch.ROWID = cmj.chat_id
            WHERE m.associated_message_type = 0
              AND ch.style = 43
              \(dateSQL)
            GROUP BY ch.ROWID, ch.display_name
            ORDER BY sent DESC, total DESC
            """

        let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(dateArgs))

        var flat: [SplitGroupRow] = []
        flat.reserveCapacity(rows.count)
        for row in rows {
            guard let rowID: Int64 = row["chat_rowid"] else { continue }
            flat.append(SplitGroupRow(
                rowID: rowID,
                displayName: row["display_name"],
                sent: row["sent"] ?? 0,
                total: row["total"] ?? 0
            ))
        }

        // Merge split rows, drop merged groups the user never sent in
        // (the post-merge replacement for the SQL `HAVING sent > 0` —
        // summed across member rows, so a receive-only splinter can't
        // hide a group whose sent messages live in its sibling row),
        // re-rank on the merged counts, THEN cut to the caller's limit.
        // Corroboration handle sets and LIFETIME totals (this query's
        // totals are windowed — canonical selection must not depend on
        // the window, or the canonical row would flip when the all-time
        // aggregate takes over) are fetched only for rows that share a
        // display_name with another row.
        let mergeCandidateIDs = duplicateNamedGroupRowIDs(flat)
        let memberHandles = try loadChatHandleSets(db: db, chatRowIDs: mergeCandidateIDs)
        let lifetimeTotals = try loadLifetimeGroupTotals(db: db, chatRowIDs: mergeCandidateIDs)
        var mergedAll = mergeSplitGroupRows(
            flat,
            memberHandles: memberHandles,
            lifetimeTotals: lifetimeTotals
        )
        // Codex finding 5 on 291de33: a message that `chat_message_join`
        // links to TWO member rows of a merged cluster was counted once
        // per row by the GROUP BY above and then double-counted by the
        // row-sum in `mergeSplitGroupRows`. Re-count every multi-member
        // cluster with DISTINCT message ROWIDs under the same window —
        // single-member groups (the overwhelming majority) keep their
        // already-correct per-row counts at zero extra cost. Runs before
        // the sent>0 filter and the re-sort so both see true counts.
        // (Dedupe can only shrink counts and never turns a 0 into >0, so
        // group visibility semantics are unchanged.) `lifetimeTotals`
        // deliberately stays per-row/non-deduped: it feeds canonical-row
        // CHOICE only, which just needs one consistent ordering across
        // the snapshot and series paths.
        for i in mergedAll.indices where mergedAll[i].memberRowIDs.count > 1 {
            let deduped = try loadDedupedGroupCounts(
                db: db,
                chatRowIDs: mergedAll[i].memberRowIDs,
                dateRange: dateRange,
                wholeDayBounds: wholeDayBounds,
                upperExclusive: upperExclusive
            )
            mergedAll[i].sent = deduped.sent
            mergedAll[i].total = deduped.total
        }
        let merged = mergedAll
            .filter { $0.sent > 0 }
            .sorted { lhs, rhs in
                if lhs.sent != rhs.sent { return lhs.sent > rhs.sent }
                return lhs.total > rhs.total
            }
            .prefix(limit)

        // Resolve labels AND participants for groups. The participant list
        // serves two roles now:
        //   1. Display-name fallback when `chat.display_name` is empty.
        //   2. Avatar feedstock for the stacked-composite fallback when the
        //      group has no custom photo.
        // One query, both uses — saves a roundtrip per group. Only the
        // canonical ROWID of each merged group is looked up.
        let candidateRowIDs = merged.map(\.canonicalRowID)
        let participants = try loadGroupParticipants(
            db: db,
            chatRowIDs: candidateRowIDs,
            contacts: contacts
        )

        // Custom group photos (`chat.properties.groupPhotoGuid` →
        // `attachment.filename` → bytes on disk). Empirically ~7% of groups
        // have one set; the rest fall through to participant composites.
        let chatPhotos = try ChatPhotoLoader.loadGroupPhotos(
            db: db,
            chatRowIDs: candidateRowIDs
        )

        var stats: [DashboardStats.GroupStat] = []
        stats.reserveCapacity(merged.count)
        for group in merged {
            let rowID = group.canonicalRowID
            let displayName = group.displayName
            let sent = group.sent
            let total = group.total

            let participantInfo = participants[rowID] ?? []
            let names = participantInfo.map(\.name)

            let label: String
            if let dn = displayName, !dn.trimmingCharacters(in: .whitespaces).isEmpty {
                label = dn
            } else {
                if names.isEmpty {
                    label = "Group chat"
                } else if names.count <= 3 {
                    label = "Group chat with " + names.joined(separator: ", ")
                } else {
                    let preview = names.prefix(2).joined(separator: ", ")
                    label = "Group chat with \(preview) +\(names.count - 2)"
                }
            }

            // Custom photo wins. Otherwise, take the first 3 participants'
            // avatars (nil slots preserved so the composite can place
            // placeholders in the right positions).
            let chatAvatar = chatPhotos[rowID]
            let participantAvatars: [Data?]
            if chatAvatar != nil {
                participantAvatars = []
            } else {
                participantAvatars = participantInfo.prefix(3).map(\.avatarData)
            }

            stats.append(DashboardStats.GroupStat(
                chatRowID: rowID,
                memberRowIDs: group.memberRowIDs,
                chatName: Self.realChatName(displayName),
                displayName: label,
                sentByYou: sent,
                total: total,
                chatAvatarData: chatAvatar,
                participantAvatars: participantAvatars,
                participantHandles: participantInfo.map(\.handle)
            ))
        }
        return stats
    }

    /// Per-participant info we need for a group row — name (for the label
    /// fallback), avatar bytes (for the composite-fallback), and the raw
    /// Messages handle (so shares can pre-address the whole group).
    struct GroupParticipant: Equatable {
        let name: String
        let avatarData: Data?
        let handle: String
    }

    /// One round-trip to fetch participant handles for a known set of chats,
    /// resolved to display names + avatars in Swift.
    static func loadGroupParticipants(
        db: Database,
        chatRowIDs: [Int64],
        contacts: ResolvedContacts
    ) throws -> [Int64: [GroupParticipant]] {
        guard !chatRowIDs.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: chatRowIDs.count).joined(separator: ", ")
        let sql = """
            SELECT chj.chat_id AS chat_id, h.id AS handle_id
            FROM chat_handle_join chj
            JOIN handle h ON h.ROWID = chj.handle_id
            WHERE chj.chat_id IN (\(placeholders))
            """
        var args: [DatabaseValueConvertible] = []
        for rowID in chatRowIDs { args.append(rowID) }
        let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))

        var byChat: [Int64: [GroupParticipant]] = [:]
        for row in rows {
            guard let chatID: Int64 = row["chat_id"],
                  let rawHandle: String = row["handle_id"] else { continue }
            let resolved = contacts.byHandle[Handle(raw: rawHandle)]
            let name = resolved?.displayName ?? rawHandle
            byChat[chatID, default: []].append(
                GroupParticipant(name: name, avatarData: resolved?.avatarData, handle: rawHandle)
            )
        }
        return byChat
    }

    // MARK: - Date helpers

    /// Window → date range. `nil` means no constraint (all-time).
    ///
    /// **Whole-local-day semantics** (codex P2, 2026-12-08): a preset
    /// range covers WHOLE local calendar days ending with the full
    /// current day — `.last30Days` = today plus the 29 preceding days
    /// (30 day-buckets), lower bound at local midnight, upper bound at
    /// the last millisecond of today.
    ///
    /// Why not the old rolling bounds (`now − 30d … now`)? The
    /// in-memory aggregate (`DashboardAllTimeAggregate`) is
    /// day-bucketed: `recomputeForRange` truncates any bound to its
    /// whole local day. With rolling bounds the SQL snapshot excluded
    /// e.g. a 9 a.m. message exactly 30 calendar days back while the
    /// aggregate counted that message's ENTIRE day — so the headline
    /// totals visibly changed when the aggregate preload swapped in
    /// ~0.5 s after launch. Day-aligned bounds make the inclusive SQL
    /// `BETWEEN` and the aggregate's day-slice select exactly the same
    /// rows, so the swap is a no-op on totals. (And "last 30 days"
    /// reads as calendar days to users anyway.)
    ///
    /// `.last12Months` gets the same alignment — same function, same
    /// two consumers, identical mismatch mechanism.
    static func dateRange(
        for window: Window,
        now: Date,
        calendar: Calendar
    ) -> ClosedRange<Date>? {
        switch window {
        case .allTime:
            return nil
        case .last30Days:
            let todayStart = calendar.startOfDay(for: now)
            let start = calendar.date(byAdding: .day, value: -29, to: todayStart) ?? todayStart
            // Re-anchor through startOfDay in case midnight doesn't
            // exist on the target day (DST spring-forward over 00:00 in
            // a handful of zones — calendar arithmetic can land at 01:00).
            return calendar.startOfDay(for: start)...endOfLocalDay(containing: now, calendar: calendar)
        case .last12Months:
            let todayStart = calendar.startOfDay(for: now)
            let start = calendar.date(byAdding: .month, value: -12, to: todayStart) ?? todayStart
            return calendar.startOfDay(for: start)...endOfLocalDay(containing: now, calendar: calendar)
        }
    }

    /// Inclusive count of local calendar DATES covered by `range` —
    /// what the dashboard's "N days" labels must show, since the
    /// day-bucketed stats include both boundary days in full.
    ///
    /// Compares the two bounds at a COMMON CIVIL TIME (local noon)
    /// instead of their start-of-day instants: on a skipped-midnight
    /// day (America/Santiago 2026-09-06 starts at 01:00) the two
    /// day-starts differ in wall-clock time, so the calendar's
    /// day-difference comes up one short and a 30-day preset read
    /// "29 days" (codex re-review of fa4c112). No tz-database zone
    /// skips noon, so noon-to-noon always yields the exact civil-date
    /// distance.
    static func inclusiveDayCount(of range: ClosedRange<Date>, calendar: Calendar) -> Int {
        let loNoon = calendar.date(
            bySettingHour: 12, minute: 0, second: 0, of: range.lowerBound
        )
        let hiNoon = calendar.date(
            bySettingHour: 12, minute: 0, second: 0, of: range.upperBound
        )
        guard let loNoon, let hiNoon else {
            // Defensive fallback — bySettingHour only fails for
            // degenerate calendars.
            let days = calendar.dateComponents(
                [.day], from: range.lowerBound, to: range.upperBound
            ).day ?? 0
            return max(1, days + 1)
        }
        let days = calendar.dateComponents([.day], from: loNoon, to: hiNoon).day ?? 0
        return max(1, days + 1)
    }

    /// Last representable instant (to millisecond precision) of the
    /// local day containing `date` — the inclusive upper bound for
    /// whole-day preset ranges.
    ///
    /// Not the next day's first instant itself:
    /// `DashboardAllTimeAggregate.recomputeForRange` would widen that
    /// bound into the whole NEXT day (`dayIndex(nextDayStart)` =
    /// tomorrow). One millisecond before keeps the aggregate on today;
    /// `dateClause` adds the millisecond back on the SQL side so the
    /// raw predicate's cutoff lands exactly ON the next day's start,
    /// exclusive — no row inside today is lost to the gap.
    ///
    /// Uses `dateInterval(of: .day)` rather than `startOfDay + 1 day`:
    /// when a DST jump SKIPS midnight (e.g. America/Santiago,
    /// 2026-09-06 starts at 01:00), calendar day-addition on the
    /// 01:00 day-start carries 01:00 into the NEXT day, overshooting
    /// the boundary by an hour (codex review of 995c835). The day
    /// interval's `end` is the true first instant of the next day.
    static func endOfLocalDay(containing date: Date, calendar: Calendar) -> Date {
        if let day = calendar.dateInterval(of: .day, for: date) {
            return day.end.addingTimeInterval(-0.001)
        }
        // Fallback — dateInterval only fails for degenerate calendars.
        return calendar.startOfDay(for: date).addingTimeInterval(86_400 - 0.001)
    }

    /// Round a non-negative ns value to the NEAREST whole millisecond.
    /// Only ever applied under `wholeDayBounds` (see `dateClause`),
    /// where the caller guarantees the bound is a whole-ms instant by
    /// construction and the only deviation is Date's Double rounding
    /// (~100 ns) — there is no inference here.
    private static func snapToMillisecond(_ ns: Int64) -> Int64 {
        guard ns >= 0, ns <= Int64.max - 1_500_000 else { return ns }
        return ((ns + 500_000) / 1_000_000) * 1_000_000
    }

    /// Build the `m.date` predicate that handles BOTH ns and seconds rows.
    ///
    /// Lower bound inclusive; upper bound rendered half-open. The
    /// semantics are EXPLICIT, not inferred (codex re-review rounds
    /// 2–3: any proximity heuristic misclassifies some genuinely
    /// sub-ms NL rolling bound):
    ///
    ///   - `wholeDayBounds: true` — the caller guarantees day-shaped
    ///     preset bounds (`startOfDay … endOfLocalDay`, whole-ms by
    ///     construction; only `loadSync` sets this). Bounds are
    ///     snapped to the millisecond grid to shed Date's ~100 ns
    ///     Double rounding, and the cutoff is `upper + 1 ms` — i.e.
    ///     exactly the next day's first instant, exclusive. A
    ///     nanosecond row inside the day's final millisecond
    ///     (23:59:59.9995) counts; a row at exactly the next midnight
    ///     does not — matching the aggregate's day buckets.
    ///
    ///   - `wholeDayBounds: false` (default) — arbitrary bounds (NL
    ///     rolling windows, tests) pass through exactly: raw ns lower
    ///     bound, `upper + 1 ns` cutoff ≡ inclusive at the requested
    ///     instant. No widening, no snapping.
    ///
    ///   - `upperExclusive: true` — the caller's `upperBound` already IS
    ///     the exclusive cutoff (the search engines' convention: the
    ///     next period's first instant, DateExpression.swift). Used by
    ///     the NL tools delegating aggregates here, so an Ask count
    ///     matches a search over the same `in:` range bit-for-bit — the
    ///     earlier Date-space back-off conversion disagreed with search
    ///     inside the window's final millisecond, and admitted the
    ///     boundary instant of a degenerate timestamped range (codex
    ///     round-2 P2, 2026-12-08). Takes precedence over
    ///     `wholeDayBounds`; the dashboard's own callers never set it,
    ///     so the inclusive contract above is untouched.
    ///
    /// Legacy-seconds cutoffs are the integer CEIL of the ns values:
    /// exact for integer-second rows, and a whole-second day boundary
    /// stays exactly exclusive (the old Double `+ 0.001` could land
    /// one ULP past midnight and admit the boundary row).
    ///
    /// (Shape derived from `MessageSearch.dateClause`, but kept local
    /// and deliberately divergent: search keeps the inclusive BETWEEN,
    /// the dashboard needs exact day boundaries.)
    static func dateClause(
        _ range: ClosedRange<Date>?,
        wholeDayBounds: Bool = false,
        upperExclusive: Bool = false
    ) -> (String, [DatabaseValueConvertible]) {
        guard let range else { return ("", []) }
        // `upperExclusive` — the NL delegation's engine-convention path:
        // bind EXACTLY what the search engines bind (raw ns pair + raw
        // Double seconds pair, half-open), so an Ask aggregate matches a
        // search over the same range bit-for-bit. The integer-grid logic
        // below belongs to the dashboard's own INCLUSIVE contract; run
        // through it, the legacy lower-bound floor turned an empty
        // pre-2001 range [−1 s, −1 s) into [−2, −1) seconds and counted
        // a row search excluded (codex round-3 P3, 2026-12-08).
        if upperExclusive {
            let sql = """
                AND (
                      (m.date > 1000000000000 AND m.date >= ? AND m.date < ?)
                   OR (m.date <= 1000000000000 AND m.date >= ? AND m.date < ?)
                )
                """
            return (sql, [
                MessageDate.nanosecondsSinceMacEpoch(from: range.lowerBound),
                MessageDate.nanosecondsSinceMacEpoch(from: range.upperBound),
                MessageDate.secondsSinceMacEpoch(from: range.lowerBound),
                MessageDate.secondsSinceMacEpoch(from: range.upperBound),
            ])
        }
        let loNSRaw = MessageDate.nanosecondsSinceMacEpoch(from: range.lowerBound)
        let loNS = wholeDayBounds ? snapToMillisecond(loNSRaw) : loNSRaw
        // Legacy lower bound: smallest integer second ≥ the ns bound.
        let loS: Int64
        if loNS < 0 {
            loS = loNS / 1_000_000_000 - 1 // distantPast-ish; pre-2001 has no rows
        } else if loNS > Int64.max - 999_999_999 {
            loS = loNS / 1_000_000_000
        } else {
            loS = (loNS + 999_999_999) / 1_000_000_000
        }

        // Upper bound → exclusive cutoff, all in integer ns-space
        // (saturating so Date.distantFuture doesn't wrap).
        let hiNSInclusive = MessageDate.nanosecondsSinceMacEpoch(from: range.upperBound)
        let hiNSExclusive: Int64
        if hiNSInclusive > Int64.max - 1_500_000 {
            hiNSExclusive = Int64.max
        } else if hiNSInclusive < 0 {
            hiNSExclusive = hiNSInclusive + 1 // pre-2001: plain inclusive
        } else if wholeDayBounds {
            hiNSExclusive = snapToMillisecond(hiNSInclusive) + 1_000_000
        } else {
            hiNSExclusive = hiNSInclusive + 1 // exact inclusive
        }
        // Legacy upper cutoff: smallest integer second ≥ the ns cutoff.
        let hiSExclusive: Int64
        if hiNSExclusive > Int64.max - 999_999_999 {
            hiSExclusive = hiNSExclusive / 1_000_000_000
        } else if hiNSExclusive < 0 {
            hiSExclusive = hiNSExclusive / 1_000_000_000
        } else {
            hiSExclusive = (hiNSExclusive + 999_999_999) / 1_000_000_000
        }
        let sql = """
            AND (
                  (m.date > 1000000000000 AND m.date >= ? AND m.date < ?)
               OR (m.date <= 1000000000000 AND m.date >= ? AND m.date < ?)
            )
            """
        return (sql, [loNS, hiNSExclusive, loS, hiSExclusive])
    }

    // MARK: - All-time aggregate (powers the brush-drag interaction)

    /// Build the in-memory aggregate the dashboard uses for zero-latency
    /// brush dragging. Runs five `GROUP BY` queries (no SQL during drag
    /// — this is the only time we pay SQL cost). On the user's real DB:
    ///
    /// | Query                       | Rows in result | Wall-clock |
    /// |---|---|---|
    /// | dailyOverview               | ~1,400 days   | ~80 ms     |
    /// | overview metadata           | 1 row         | ~15 ms     |
    /// | contactSeries pre-aggregate | ~250k rows    | ~210 ms    |
    /// | groupSeries pre-aggregate   | ~80k rows     | ~110 ms    |
    /// | chat active-day series      | sparse rows   | DB-dependent |
    /// | participant + photo resolve | per-group     | ~50 ms     |
    /// | **TOTAL**                   |               | **~470 ms**|
    ///
    /// Called once when the dashboard is first opened; the result is
    /// cached on the view-model for the lifetime of the window.
    public static func loadAllTimeAggregate(
        database: ChatDatabase,
        contacts: ResolvedContacts,
        calendar: Calendar = .current
    ) async throws -> DashboardAllTimeAggregate {
        try await Task.detached(priority: .userInitiated) {
            try loadAllTimeAggregateSync(
                database: database,
                contacts: contacts,
                calendar: calendar
            )
        }.value
    }

    /// Sync variant for tests + the dashboard's own background load.
    public static func loadAllTimeAggregateSync(
        database: ChatDatabase,
        contacts: ResolvedContacts,
        calendar: Calendar = .current
    ) throws -> DashboardAllTimeAggregate {

        return try database.dbQueue.read { db in
            // 1) Overview metadata — same query as `loadOverview` for
            //    the chat count, min/max date. Sent/received/total are
            //    derivable from the daily series so we don't double-
            //    count here.
            let overview = try loadOverview(db: db, dateRange: nil)

            // 2) Global daily timeline. Single query, one row per day.
            //    Used as both the chart's data AND the source of truth
            //    for overview tile sums during a brush.
            let dailyOverview = try loadDailySeries(db: db, calendar: calendar)

            // 3) Per-contact daily timeline. Pre-aggregates by (handle,
            //    day) in SQL — Swift merges per resolved name.
            let contactSeries = try loadContactSeries(
                db: db,
                contacts: contacts,
                calendar: calendar
            )

            // 4) Per-group daily timeline. Pre-aggregates by (chat
            //    rowid, day) in SQL — Swift attaches the cached label /
            //    avatar feedstock so recompute doesn't need any
            //    further DB hits.
            let groupSeries = try loadGroupSeries(
                db: db,
                contacts: contacts,
                calendar: calendar
            )

            // 5) Per-chat active days. This lets the Chats headline follow
            //    30d / 12m / custom brushes exactly instead of remaining an
            //    all-time number while the rest of the strip changes.
            let chatSeries = try loadChatSeries(db: db, calendar: calendar)

            return DashboardAllTimeAggregate(
                calendar: calendar,
                dailyOverview: dailyOverview,
                allTimeChats: overview.chats,
                allTimeOldest: overview.oldest,
                allTimeNewest: overview.newest,
                contactSeries: contactSeries,
                groupSeries: groupSeries,
                chatSeries: chatSeries
            )
        }
    }

    // MARK: All-time aggregate — internal queries

    /// Global per-day sent/received. Emit `YYYY-MM-DD` from SQL and parse
    /// it locally via the caller's `calendar`, so the day boundary the
    /// SQL computed (in `localtime`) and the day boundary the Swift
    /// aggregate uses agree.
    ///
    /// Codex audit H2 (2026-05-25): the previous version round-tripped
    /// through `strftime('%s', ...)`. SQLite reads the resulting date
    /// string as UTC seconds, and Swift's `dayIndex` did
    /// `floor(timeIntervalSinceReferenceDate / 86400)` — UTC-anchored.
    /// In west-of-UTC zones (US Pacific, Eastern) this combination
    /// shifted local buckets back by one day. A message sent May 22 14:00
    /// LA showed up under May 21 on the chart. Parsing the date string
    /// directly with the local calendar eliminates the shift.
    static func loadDailySeries(
        db: Database,
        calendar: Calendar
    ) throws -> [DailyCount] {
        let sql = """
            SELECT
                date(
                    CASE WHEN m.date > 1000000000000
                         THEN m.date / 1000000000
                         ELSE m.date
                    END + 978307200,
                    'unixepoch', 'localtime'
                ) AS bucket_date,
                SUM(CASE WHEN m.is_from_me = 1 THEN 1 ELSE 0 END) AS sent,
                SUM(CASE WHEN COALESCE(m.is_from_me, 0) = 0 THEN 1 ELSE 0 END) AS received
            FROM message m
            WHERE m.associated_message_type = 0
            GROUP BY bucket_date
            HAVING bucket_date IS NOT NULL
            ORDER BY bucket_date ASC
            """

        let rows = try Row.fetchAll(db, sql: sql)
        let parser = DateFormatter()
        parser.calendar = calendar
        parser.timeZone = calendar.timeZone
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        // Mac-epoch anchor in the local calendar; same anchor the
        // aggregate's `dayIndex(for:)` uses.
        let anchor = calendar.date(
            from: DateComponents(year: 2001, month: 1, day: 1)
        ) ?? Date(timeIntervalSinceReferenceDate: 0)

        var out: [DailyCount] = []
        out.reserveCapacity(rows.count)
        for row in rows {
            guard let bucketStr: String = row["bucket_date"],
                  let bucketDate = parser.date(from: bucketStr) else { continue }
            let sent: Int64 = row["sent"] ?? 0
            let received: Int64 = row["received"] ?? 0
            let comps = calendar.dateComponents([.day], from: anchor, to: bucketDate)
            let dayIndex = Int32(comps.day ?? 0)
            out.append(DailyCount(
                dayIndex: dayIndex,
                sent: Int32(clamping: sent),
                received: Int32(clamping: received)
            ))
        }
        return out
    }

    /// Distinct active local-calendar days for every chat. The representation
    /// is intentionally compact (`Int32` day indexes only): counting chats in
    /// an arbitrary brush is then a binary-search per chat, with no SQL during
    /// dragging and no per-message IDs retained in memory.
    static func loadChatSeries(
        db: Database,
        calendar: Calendar
    ) throws -> [ChatDailySeries] {
        let sql = """
            SELECT
                cmj.chat_id AS chat_id,
                date(
                    CASE WHEN m.date > 1000000000000
                         THEN m.date / 1000000000
                         ELSE m.date
                    END + 978307200,
                    'unixepoch', 'localtime'
                ) AS bucket_date
            FROM message m
            JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            WHERE m.associated_message_type = 0
            GROUP BY cmj.chat_id, bucket_date
            HAVING bucket_date IS NOT NULL
            ORDER BY cmj.chat_id, bucket_date
            """

        let rows = try Row.fetchAll(db, sql: sql)
        let parser = DateFormatter()
        parser.calendar = calendar
        parser.timeZone = calendar.timeZone
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        let anchor = calendar.date(
            from: DateComponents(year: 2001, month: 1, day: 1)
        ) ?? Date(timeIntervalSinceReferenceDate: 0)

        var byChat: [Int64: [Int32]] = [:]
        for row in rows {
            guard let chatID: Int64 = row["chat_id"],
                  let bucket: String = row["bucket_date"],
                  let date = parser.date(from: bucket) else { continue }
            let components = calendar.dateComponents([.day], from: anchor, to: date)
            byChat[chatID, default: []].append(Int32(components.day ?? 0))
        }

        return byChat.map { chatID, days in
            ChatDailySeries(chatRowID: chatID, days: days)
        }
    }

    /// Per-(handle, day) sent/received, restricted to 1:1 chats (style
    /// 45). Same attribution strategy as `loadTopContacts` — derive the
    /// partner from `chat_handle_join` and ignore `m.handle_id` entirely.
    /// The COALESCE(m.handle_id, chj) we used to do here dropped any
    /// row whose `m.handle_id` pointed at an orphaned (deleted) handle
    /// row — extremely common on real DBs for pre-2024 sent messages.
    /// See `loadTopContacts` for the full diagnosis.
    static func loadContactSeries(
        db: Database,
        contacts: ResolvedContacts,
        calendar: Calendar
    ) throws -> [ContactDailySeries] {

        // Codex audit H2 fix: emit the local date STRING from SQL and
        // parse it with the caller's calendar — same anchor logic as
        // `loadDailySeries`. The old strftime('%s', …) round-trip gave
        // UTC-anchored seconds that the Swift dayIndex math then shifted
        // back by one day in west-of-UTC zones.
        let sql = """
            SELECT
                h.id AS handle,
                date(
                    CASE WHEN m.date > 1000000000000
                         THEN m.date / 1000000000
                         ELSE m.date
                    END + 978307200,
                    'unixepoch', 'localtime'
                ) AS bucket_date,
                SUM(CASE WHEN m.is_from_me = 1 THEN 1 ELSE 0 END) AS sent,
                SUM(CASE WHEN COALESCE(m.is_from_me, 0) = 0 THEN 1 ELSE 0 END) AS received
            FROM message m
            JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            JOIN chat ch ON ch.ROWID = cmj.chat_id
            JOIN handle h ON h.ROWID = (
                SELECT chj.handle_id FROM chat_handle_join chj
                WHERE chj.chat_id = ch.ROWID LIMIT 1
            )
            WHERE m.associated_message_type = 0
              AND ch.style = 45
            GROUP BY h.id, bucket_date
            HAVING bucket_date IS NOT NULL
            """

        let rows = try Row.fetchAll(db, sql: sql)
        let parser = DateFormatter()
        parser.calendar = calendar
        parser.timeZone = calendar.timeZone
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        let anchor = calendar.date(
            from: DateComponents(year: 2001, month: 1, day: 1)
        ) ?? Date(timeIntervalSinceReferenceDate: 0)

        // Bucket by resolved key. Per-key, we then sort the day list.
        struct Acc {
            var displayName: String
            var avatarData: Data?
            var handles: [String]
            // dayIndex -> (sent, received). We use a small dict here
            // because the same handle CAN have two rows for the same
            // day if it resolves through the COALESCE in two chats
            // (impossible for a 1:1 in practice — there's one chat per
            // partner — but defensive against pathological DBs).
            var byDay: [Int32: (sent: Int32, received: Int32)]
        }

        // THE key scheme is `contactIdentity`'s — person identity for
        // resolved contacts, normalized handle for unknowns. Keying this
        // series any other way (the old `name:` display-name key) makes
        // the preloaded aggregate disagree with the SQL snapshot — and
        // conflates two different people who share a name (codex P1 #6).
        // Memoized per raw handle: this query emits one row per
        // (handle, day) — ~250k on the real DB — and the identity is
        // constant per handle.
        var identityByRawHandle:
            [String: (key: String, displayName: String, avatarData: Data?, handles: [String])] = [:]

        var merged: [String: Acc] = [:]
        for row in rows {
            guard let raw: String = row["handle"],
                  let bucketStr: String = row["bucket_date"],
                  let bucketDate = parser.date(from: bucketStr) else { continue }
            let sent: Int64 = row["sent"] ?? 0
            let received: Int64 = row["received"] ?? 0

            let identity: (key: String, displayName: String, avatarData: Data?, handles: [String])
            if let cached = identityByRawHandle[raw] {
                identity = cached
            } else {
                identity = contactIdentity(forHandle: raw, contacts: contacts)
                identityByRawHandle[raw] = identity
            }
            let key = identity.key
            let displayName = identity.displayName
            let avatarData = identity.avatarData

            let comps = calendar.dateComponents([.day], from: anchor, to: bucketDate)
            let dayIndex = Int32(comps.day ?? 0)
            let s = Int32(clamping: sent)
            let r = Int32(clamping: received)

            if var acc = merged[key] {
                if acc.avatarData == nil, let avatarData {
                    acc.avatarData = avatarData
                }
                if let existing = acc.byDay[dayIndex] {
                    acc.byDay[dayIndex] = (existing.sent &+ s, existing.received &+ r)
                } else {
                    acc.byDay[dayIndex] = (s, r)
                }
                merged[key] = acc
            } else {
                merged[key] = Acc(
                    displayName: displayName,
                    avatarData: avatarData,
                    handles: identity.handles,
                    byDay: [dayIndex: (s, r)]
                )
            }
        }

        var out: [ContactDailySeries] = []
        out.reserveCapacity(merged.count)
        for (key, acc) in merged {
            // Flatten dict to sorted [DailyCount].
            let days = acc.byDay
                .map { DailyCount(dayIndex: $0.key, sent: $0.value.sent, received: $0.value.received) }
                .sorted { $0.dayIndex < $1.dayIndex }
            out.append(ContactDailySeries(
                key: key,
                displayName: acc.displayName,
                avatarData: acc.avatarData,
                handles: acc.handles,
                days: days
            ))
        }
        return out
    }

    /// Per-(chat ROWID, day) sent/received for group chats (style 43).
    /// Swift attaches the resolved label + participant avatars + custom
    /// photo bytes (looked up in two side queries) so the recompute can
    /// emit a fully-shaped `GroupStat` with no further SQL.
    static func loadGroupSeries(
        db: Database,
        contacts: ResolvedContacts,
        calendar: Calendar
    ) throws -> [GroupDailySeries] {

        // Codex audit H2 fix: emit local YYYY-MM-DD and parse it via the
        // caller's calendar, same as `loadDailySeries` /
        // `loadContactSeries` above.
        let sql = """
            SELECT
                ch.ROWID AS chat_rowid,
                ch.display_name AS display_name,
                date(
                    CASE WHEN m.date > 1000000000000
                         THEN m.date / 1000000000
                         ELSE m.date
                    END + 978307200,
                    'unixepoch', 'localtime'
                ) AS bucket_date,
                SUM(CASE WHEN m.is_from_me = 1 THEN 1 ELSE 0 END) AS sent,
                SUM(CASE WHEN COALESCE(m.is_from_me, 0) = 0 THEN 1 ELSE 0 END) AS received
            FROM message m
            JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            JOIN chat ch ON ch.ROWID = cmj.chat_id
            WHERE m.associated_message_type = 0
              AND ch.style = 43
            GROUP BY ch.ROWID, ch.display_name, bucket_date
            HAVING bucket_date IS NOT NULL
            """

        let rows = try Row.fetchAll(db, sql: sql)
        let parser = DateFormatter()
        parser.calendar = calendar
        parser.timeZone = calendar.timeZone
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        let anchor = calendar.date(
            from: DateComponents(year: 2001, month: 1, day: 1)
        ) ?? Date(timeIntervalSinceReferenceDate: 0)

        struct Acc {
            var displayName: String?  // raw display_name; resolved later
            var byDay: [Int32: (sent: Int32, received: Int32)]
        }
        var byRowID: [Int64: Acc] = [:]
        for row in rows {
            guard let rowID: Int64 = row["chat_rowid"],
                  let bucketStr: String = row["bucket_date"],
                  let bucketDate = parser.date(from: bucketStr) else { continue }
            let displayName: String? = row["display_name"]
            let sent: Int64 = row["sent"] ?? 0
            let received: Int64 = row["received"] ?? 0
            let comps = calendar.dateComponents([.day], from: anchor, to: bucketDate)
            let dayIndex = Int32(comps.day ?? 0)
            let s = Int32(clamping: sent)
            let r = Int32(clamping: received)

            if var acc = byRowID[rowID] {
                if acc.displayName == nil { acc.displayName = displayName }
                if let existing = acc.byDay[dayIndex] {
                    acc.byDay[dayIndex] = (existing.sent &+ s, existing.received &+ r)
                } else {
                    acc.byDay[dayIndex] = (s, r)
                }
                byRowID[rowID] = acc
            } else {
                byRowID[rowID] = Acc(
                    displayName: displayName,
                    byDay: [dayIndex: (s, r)]
                )
            }
        }

        // Merge split rows from iMessage re-homing (same display_name,
        // new ROWID) BEFORE shaping output, so the aggregate's
        // steady-state recompute never resurrects the duplicate the
        // SQL-snapshot path (`loadTopGroups`) just merged. Sorted by
        // ROWID first so the merge (and canonical tie-breaks) are
        // deterministic across dictionary iteration orders.
        let flat: [SplitGroupRow] = byRowID
            .sorted { $0.key < $1.key }
            .map { (rowID, acc) in
                var sent = 0
                var total = 0
                for (_, v) in acc.byDay {
                    sent += Int(v.sent)
                    total += Int(v.sent) + Int(v.received)
                }
                return SplitGroupRow(
                    rowID: rowID,
                    displayName: acc.displayName,
                    sent: sent,
                    total: total
                )
            }
        // Same policy inputs as the snapshot path (`loadTopGroups`):
        // corroboration handle sets for duplicate-named rows, and
        // lifetime totals for canonical selection. This query already IS
        // all-time under the same filters (associated_message_type = 0,
        // NULL dates dropped by the bucket HAVING), so each row's own
        // `total` is its lifetime total — no extra query needed.
        let mergeCandidateIDs = duplicateNamedGroupRowIDs(flat)
        let memberHandles = try loadChatHandleSets(db: db, chatRowIDs: mergeCandidateIDs)
        let lifetimeTotals = Dictionary(
            uniqueKeysWithValues: flat.map { ($0.rowID, $0.total) }
        )
        let mergedGroups = mergeSplitGroupRows(
            flat,
            memberHandles: memberHandles,
            lifetimeTotals: lifetimeTotals
        )

        // Resolve participants + photos once per logical group — only the
        // canonical ROWID is looked up (it's what shares/photos key off).
        let chatRowIDs = mergedGroups.map(\.canonicalRowID)
        let participants = try loadGroupParticipants(
            db: db,
            chatRowIDs: chatRowIDs,
            contacts: contacts
        )
        let chatPhotos = try ChatPhotoLoader.loadGroupPhotos(
            db: db,
            chatRowIDs: chatRowIDs
        )

        var out: [GroupDailySeries] = []
        out.reserveCapacity(mergedGroups.count)
        for group in mergedGroups {
            let rowID = group.canonicalRowID
            let info = participants[rowID] ?? []
            let names = info.map(\.name)
            let label: String
            if let dn = group.displayName, !dn.trimmingCharacters(in: .whitespaces).isEmpty {
                label = dn
            } else if names.isEmpty {
                label = "Group chat"
            } else if names.count <= 3 {
                label = "Group chat with " + names.joined(separator: ", ")
            } else {
                let preview = names.prefix(2).joined(separator: ", ")
                label = "Group chat with \(preview) +\(names.count - 2)"
            }
            let chatAvatar = chatPhotos[rowID]
            let participantAvatars: [Data?]
            if chatAvatar != nil {
                participantAvatars = []
            } else {
                participantAvatars = info.prefix(3).map(\.avatarData)
            }
            // Day-wise counts across every member row of the merged group.
            //
            // Codex finding 5 on 291de33: for a multi-member cluster we
            // must NOT sum the per-row day accumulators — a message that
            // `chat_message_join` links to two member rows appears in
            // BOTH rows' per-day counts (same `m.date` → same local day)
            // and would count twice that day, inflating the aggregate's
            // brush recomputes exactly like the snapshot's totals. Re-run
            // the cluster's days with DISTINCT message ROWIDs instead;
            // the deduped bucket strings are parsed with the SAME
            // parser/anchor as the main query so day indexes agree.
            // Single-member groups keep their already-correct per-row
            // days at zero extra cost.
            var mergedByDay: [Int32: (sent: Int32, received: Int32)] = [:]
            if group.memberRowIDs.count > 1 {
                let deduped = try loadDedupedGroupDayCounts(
                    db: db,
                    chatRowIDs: group.memberRowIDs
                )
                for (bucketStr, v) in deduped {
                    guard let bucketDate = parser.date(from: bucketStr) else { continue }
                    let comps = calendar.dateComponents([.day], from: anchor, to: bucketDate)
                    mergedByDay[Int32(comps.day ?? 0)] = (
                        Int32(clamping: v.sent),
                        Int32(clamping: v.received)
                    )
                }
            } else if let only = group.memberRowIDs.first, let acc = byRowID[only] {
                mergedByDay = acc.byDay
            }
            let days = mergedByDay
                .map { DailyCount(dayIndex: $0.key, sent: $0.value.sent, received: $0.value.received) }
                .sorted { $0.dayIndex < $1.dayIndex }
            out.append(GroupDailySeries(
                chatRowID: rowID,
                memberRowIDs: group.memberRowIDs,
                chatName: Self.realChatName(group.displayName),
                displayName: label,
                chatAvatarData: chatAvatar,
                participantAvatars: participantAvatars,
                participantHandles: info.map(\.handle),
                days: days
            ))
        }
        return out
    }
}
