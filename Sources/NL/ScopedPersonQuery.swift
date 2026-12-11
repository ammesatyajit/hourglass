//
//  ScopedPersonQuery.swift
//  Hourglass — Natural-language search
//
//  A DETERMINISTIC "ask about a person (+ optional timeframe)" path that runs
//  BEFORE the brittle plan-JSON planner / ReAct tool loop. No indexing, no
//  agent loop, no plan-JSON — just:
//
//    1. INTENT DETECT (conservative): is this a question scoped to a PERSON
//       (+ optional relative time window)? — e.g. "what did I argue about with
//       Annika around 4 weeks ago". Triggers ONLY when a real person resolves
//       AND the text reads as a question about that person. Otherwise the
//       caller falls through to the existing agent untouched.
//    2. RESOLVE the person → their 1:1 chat (chat.style = 45). NEVER match a
//       group purely because its display name contains the person's name — the
//       exact bug that made `in:"Annika"` surface the "Annika effect" GROUP
//       instead of the Annika 1:1. The person→1:1 resolution lives on
//       `MessageSearchTools` (see `resolveScopedPersonChat`) so every path
//       benefits, not just this one.
//    3. RETRIEVE deterministically: that 1:1's messages within the parsed
//       window, decoded via the real `AttributedBodyDecoder`, chronological,
//       capped to fit the small model's context.
//    4. ONE focused LLM call (NOT a loop): feed the decoded window + the
//       question; ask for a concise natural-language answer + a few evidence
//       message indices.
//    5. RETURN a real `NLQueryResult` whose `explanation` is the answer prose
//       and whose `hero`/`candidates` are the cited evidence messages (real,
//       from the 1:1). `degradedToFallback` is honest — true ONLY when the
//       model genuinely couldn't answer.
//
//  Why a separate file
//  -------------------
//  Keeps the change atomic + independently revertible, and keeps the intent
//  detector / window formatter as PURE testable functions (no DB, no LLM) that
//  `tester-agent` can pin without a chat.db.
//

import Foundation
import os

private let scopedLogger = Logger(
    subsystem: "com.satyajit.bettermessages",
    category: "nl-scoped-person"
)

// MARK: - Intent detection (pure)

/// The recognised shape of a scoped person-question, produced by the pure
/// `ScopedPersonQuery.detect(...)` detector. Carries the *raw* person phrase
/// the user typed (resolution to a real contact happens later, against the
/// AddressBook) and the optional relative-time window.
public struct ScopedPersonQuestion: Sendable, Equatable {
    /// The person phrase exactly as it appeared after the with/to/about
    /// preposition — e.g. "Annika", "annika renganathan". Resolution to a
    /// canonical contact + 1:1 chat happens downstream.
    public let personPhrase: String
    /// The discussion verb that anchored the question (argue / talk / …).
    /// Surfaced for the trace + answer-prompt framing.
    public let verb: String
    /// A concrete date window parsed from a relative phrase ("around 4 weeks
    /// ago", "last month", "in May"), or nil when the question carries no
    /// time hint (then we scan the most recent slice of the 1:1).
    public let window: ClosedRange<Date>?
    /// The user-facing label for the window ("around 4 weeks ago",
    /// "recently"), used in the trace + answer prose.
    public let windowLabel: String

    public init(personPhrase: String, verb: String, window: ClosedRange<Date>?, windowLabel: String) {
        self.personPhrase = personPhrase
        self.verb = verb
        self.window = window
        self.windowLabel = windowLabel
    }
}

public enum ScopedPersonQuery {

    /// Discussion verbs that make a sentence read as "a question about a
    /// conversation with someone." Kept tight on purpose — these are the
    /// verbs whose answer is "read the 1:1 and summarize," NOT a keyword hit.
    /// (`text` / `message` included: "what did I text Annika about" is the
    /// same investigative shape.)
    static let discussionVerbs: Set<String> = [
        "argue", "argued", "arguing", "argument",
        "fight", "fought", "fighting",
        "talk", "talked", "talking",
        "discuss", "discussed", "discussing", "discussion",
        "plan", "planned", "planning", "plans",
        "decide", "decided", "deciding", "decision",
        "say", "said", "saying",
        "tell", "told", "telling",
        "text", "texted", "texting",
        "message", "messaged", "messaging",
        "chat", "chatted", "chatting",
        "mention", "mentioned", "mentioning",
        "agree", "agreed", "disagree", "disagreed",
        "promise", "promised",
        "apologize", "apologized", "apologise", "apologised",
        "vent", "vented", "venting",
    ]

    /// Prepositions that introduce the person in these questions. We only
    /// trigger when the person follows one of these — so "photos from June"
    /// (no with/to) and a bare name with no verb won't over-trigger.
    static let personPrepositions: [String] = ["with", "to", "about", "from"]

    /// Question-shaped openers. The query must read like a QUESTION about the
    /// conversation, not a keyword search. We accept the explicit
    /// interrogatives plus the common imperative "find/show me my … with X"
    /// investigative phrasing.
    static let questionMarkers: [String] = [
        "what", "when", "why", "how", "did", "do", "does", "was", "were",
        "had", "have", "has", "find", "show", "tell me", "remind me", "summar",
    ]

    /// Detect whether `query` is a scoped person-question. PURE — no DB, no
    /// network. Returns nil when the query doesn't clearly read as a question
    /// about a conversation with a specific person (the caller then falls
    /// through to the existing agent untouched).
    ///
    /// Conservative by design: requires BOTH (a) a discussion verb, and (b) a
    /// person introduced by with/to/about/from, and (c) a question marker. The
    /// person phrase is returned RAW; the caller must still resolve it to a
    /// real contact + 1:1 chat (and bail to the normal agent if it can't).
    ///
    /// `now` is injected for deterministic tests.
    public static func detect(_ query: String, now: Date = Date()) -> ScopedPersonQuestion? {
        let lower = query.lowercased()

        // (c) Must read as a question / investigative request.
        let looksLikeQuestion = questionMarkers.contains { lower.contains($0) }
            || query.contains("?")
        guard looksLikeQuestion else { return nil }

        // (a) Must contain a discussion verb (token-level, so "talkative"
        // doesn't count). Tokenise on non-letters.
        let tokens = lower.split { !$0.isLetter }.map(String.init)
        guard let verb = tokens.first(where: { discussionVerbs.contains($0) }) else {
            return nil
        }

        // (b) Must introduce a person via with/to/about/from. We capture the
        // contiguous capitalized / lowercase run AFTER the preposition as the
        // candidate person phrase. We deliberately read the ORIGINAL-cased
        // query here so the phrase keeps its casing for the contact resolver.
        guard let personPhrase = extractPersonPhrase(after: personPrepositions, in: query) else {
            return nil
        }
        // Guard against the preposition swallowing a time/word that's clearly
        // not a name ("about dinner", "about that"). A real name resolves
        // downstream; here we just drop obvious non-names so we don't even try.
        guard !isObviousNonName(personPhrase) else { return nil }

        // Optional relative-time window.
        let (window, label) = parseWindow(from: query, now: now)

        return ScopedPersonQuestion(
            personPhrase: personPhrase,
            verb: verb,
            window: window,
            windowLabel: label
        )
    }

    /// Pull the person phrase that follows the FIRST matching preposition.
    /// Returns up to two contiguous "name-shaped" tokens (letters,
    /// apostrophes, hyphens) — enough for "Annika" or "Annika Renganathan",
    /// while stopping at time words, prepositions, and punctuation so we don't
    /// glue "Annika around" together.
    static func extractPersonPhrase(after prepositions: [String], in query: String) -> String? {
        // Work on whitespace tokens but keep original case.
        let rawTokens = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let lowerTokens = rawTokens.map { $0.lowercased() }

        // Words that must terminate a name run if they appear right after the
        // preposition or mid-run (time markers, fillers, other prepositions).
        let stops: Set<String> = [
            "with", "to", "about", "from", "around", "approximately", "roughly",
            "maybe", "last", "this", "next", "in", "on", "at", "the", "a", "an",
            "ago", "back", "yesterday", "today", "tomorrow", "week", "weeks",
            "month", "months", "year", "years", "day", "days", "recently",
            "and", "or", "that", "regarding", "re",
        ]

        for (i, lt) in lowerTokens.enumerated() {
            let cleaned = lt.trimmingCharacters(in: CharacterSet.punctuationCharacters)
            guard prepositions.contains(cleaned) else { continue }
            // Collect up to two name-shaped tokens after this preposition.
            var nameParts: [String] = []
            var j = i + 1
            while j < rawTokens.count, nameParts.count < 2 {
                let candidateLower = lowerTokens[j]
                    .trimmingCharacters(in: CharacterSet.punctuationCharacters)
                if candidateLower.isEmpty { break }
                if stops.contains(candidateLower) { break }
                // Name-shaped: at least one letter, no digits.
                let token = rawTokens[j].trimmingCharacters(in: CharacterSet.punctuationCharacters)
                guard token.contains(where: { $0.isLetter }),
                      !token.contains(where: { $0.isNumber }) else { break }
                nameParts.append(token)
                j += 1
            }
            if !nameParts.isEmpty {
                return nameParts.joined(separator: " ")
            }
        }
        return nil
    }

    /// Reject phrases that are clearly NOT names so we don't bother resolving
    /// (and so we don't accidentally trigger on "say something about dinner").
    /// The real gate is "does this resolve to a contact"; this just trims the
    /// obvious filler the preposition extractor might pick up.
    static func isObviousNonName(_ phrase: String) -> Bool {
        let nonNames: Set<String> = [
            "it", "them", "this", "that", "these", "those", "something",
            "anything", "everything", "stuff", "things", "dinner", "lunch",
            "work", "school", "me", "him", "her", "us", "you", "myself",
        ]
        return nonNames.contains(phrase.lowercased())
    }

    // MARK: - Window parsing (pure)

    /// Parse a relative / absolute time window from the query. Returns the
    /// concrete range + a user-facing label. Nil range means "no time hint."
    ///
    /// Handles:
    ///   - "around/about N weeks/days/months/years ago" → centered window
    ///     around (now − N units), ±padding scaled to the unit.
    ///   - "last week/month/year", "this week/month/year", "yesterday",
    ///     "recently".
    ///   - "in <Month>" / "in <Month> <Year>" → that calendar month.
    static func parseWindow(
        from query: String,
        now: Date,
        // `.current`, NOT a constructed Gregorian — the keyword engine uses
        // the user's calendar for the same phrases (codex round-6 P2,
        // 2026-12-10). Tests inject a fixed calendar.
        calendar: Calendar = .current
    ) -> (ClosedRange<Date>?, String) {
        let cal = calendar

        // 1. "N units ago" — reuse RuleBasedQueryBuilder's number parsing and
        //    center the window on the target. Pad proportionally to the unit
        //    so "4 weeks ago" doesn't demand the exact day.
        let agoPattern = #"(?i)(?:about|around|approximately|roughly|maybe)?\s*(\d+|one|two|three|four|five|six|seven|eight|nine|ten)\s+(day|week|month|year)s?\s+(?:ago|back)"#
        if let regex = try? NSRegularExpression(pattern: agoPattern) {
            let ns = NSRange(query.startIndex..., in: query)
            if let m = regex.firstMatch(in: query, range: ns),
               m.numberOfRanges >= 3,
               let nR = Range(m.range(at: 1), in: query),
               let uR = Range(m.range(at: 2), in: query) {
                let nStr = String(query[nR]).lowercased()
                let unit = String(query[uR]).lowercased()
                // Saturate, don't default to 1 — a count too large for Int
                // must not read YESTERDAY (codex round-11 P1 family). The
                // guards below then fail and the matched shape returns the
                // EMPTY window.
                let n = RuleBasedQueryBuilder.wordToInt(nStr) ?? Int(nStr) ?? Int.max
                let totalDays = RuleBasedQueryBuilder.daysFor(n: n, unit: unit)
                // Padding: ±3d for "weeks", ±2d for "days", ±10d for "months",
                // ±21d for "years". Wide enough to absorb the fuzziness of NL
                // time, tight enough to keep the window readable.
                let pad: Int
                switch unit {
                case "day": pad = 2
                case "week": pad = 4
                case "month": pad = 10
                default: pad = 21
                }
                let remainder = (query as NSString)
                    .replacingCharacters(in: m.range, with: " ")
                if let target = cal.date(byAdding: .day, value: -totalDays, to: now),
                   // Honest arithmetic keeps the target in the PAST.
                   // Calendar CLAMPS absurd subtractions instead of
                   // failing: "Int.max days ago" came back as a window
                   // around 4713 BCE under Gregorian and around TOMORROW
                   // under Japanese (codex rounds 11–12 P1). Either way
                   // the recognized count is unresolvable — EMPTY below.
                   target <= now,
                   let lo = cal.date(byAdding: .day, value: -pad, to: target),
                   let hi = cal.date(byAdding: .day, value: pad, to: target),
                   DateParser.gregorian(matching: cal).component(.era, from: hi) == 1 {
                    let label = "around \(n) \(unit)\(n == 1 ? "" : "s") ago"
                    // The ago span itself is EXCLUDED from the remainder:
                    // the needle reads the same shape with tighter padding,
                    // and self-intersection would silently shrink the
                    // scoped window. Everything else still constrains —
                    // "about 1 day ago on 2/31/2024" returned the fuzzy
                    // window and ignored the invalid date (codex round-11
                    // P2).
                    return constrained(lo...hi, label: label,
                                       remainder: remainder, now: now)
                }
                // The shape matched but the count is unrepresentable —
                // recognized, therefore EMPTY.
                return (now...now, "in an empty date window")
            }
        }

        let lower = query.lowercased()

        // 1b. Operator-bounded expressions delegate to the needle's ONE
        // parser — and they run BEFORE the coarse phrases: "after February
        // 31 and before today" let the substring "today" win and read
        // TODAY instead of rejecting the invalid date (codex round-9 P2,
        // 2026-12-11; the bridge itself is codex round-8 P2). Resolution
        // goes through `resolveDateArg` so a contradictory or unresolvable
        // expression arrives as the EMPTY window, never a dropped filter.
        // "to" and ".." are range connectors too — without them the
        // single-day branch consumed the FIRST endpoint of "May 1 to
        // May 10" and of "2024-05-01..2024-05-04" (codex round-12 P2).
        // Both are gated on the needle actually finding a window, so a
        // conversational "talk to Sam" never reaches resolveDateArg.
        let operatorKeywords = #"(?i)(\b(between|after|before|since|until|through|thru|to)\b|\.\.)"#
        if query.range(of: operatorKeywords, options: .regularExpression) != nil {
            if let serialized = NeedleCallValidator.explicitWindow(in: query, now: now),
               let r = NLAgent.resolveDateArg(["in": .string(serialized)], now: now) {
                return constrained(r, label: boundedWindowLabel(for: r, serialized: serialized),
                                   remainder: query, now: now)
            }
            // The canonical wire form itself ("2024-05-01..2024-05-04")
            // is not part of the needle's prose grammar; resolve it
            // directly rather than letting the single-day branch keep
            // its first endpoint (codex round-12 P2).
            let wirePair = #"\b((?:19|20)\d{2}-\d{1,2}-\d{1,2})\.\.((?:19|20)\d{2}-\d{1,2}-\d{1,2})\b"#
            if let pairRange = query.range(of: wirePair, options: .regularExpression) {
                let serialized = String(query[pairRange])
                if let r = NLAgent.resolveDateArg(["in": .string(serialized)], now: now) {
                    return constrained(r, label: "in \(serialized)",
                                       remainder: strippingAll(serialized, from: query),
                                       now: now)
                }
            }
        }

        // 1c. Explicit single dates — "on 2024-04-05", "on March 1st[, 2024]".
        // BEFORE the coarse phrases, for the same reason the operator bridge
        // is: "today on 2/31/2024" let the substring "today" win and read
        // TODAY instead of the recognized-invalid date's EMPTY window (codex
        // round-10 P2, 2026-12-11; previously it also had to precede the
        // named-month branch — "on March 1st" is that DAY, codex round-7 P2).
        if let day = explicitDayWindow(in: query, now: now, calendar: cal) {
            // Every OTHER recognized constraint still applies: "on May 1
            // and on May 2" returned May 1 while the keyword engine
            // returned EMPTY (codex round-11 P2). The branch's OWN span is
            // stripped first — the needle re-reads it with the process
            // calendar, and self-intersection shifted injected-calendar
            // windows.
            return constrained(day.window, label: day.label,
                               remainder: strippingAll(day.matched, from: query), now: now)
        }

        // 2. Coarse relative phrases.
        func range(daysBack: Int) -> ClosedRange<Date>? {
            guard let lo = cal.date(byAdding: .day, value: -daysBack, to: now) else { return nil }
            return lo...now
        }
        // Calendar phrases delegate to the ONE producer the keyword engine
        // uses (DateParser), so "last week" with a person scope is the same
        // PREVIOUS CALENDAR WEEK the Spotlight operator means — the old
        // coarse rolling lookbacks (14 d for "last week", 2 d for
        // "yesterday", 730 d for "last year") included the CURRENT period
        // and mislabeled the results (codex round-5 P2, 2026-12-10), and
        // DateParser's derivation is the gap-proof, calendar-agnostic one
        // (Nuuk/Asunción/Apia/Coptic — see DateParser.previousPeriod).
        func calendarPhrase(_ phrase: String) -> ClosedRange<Date>? {
            guard case .range(let r)? = DateParser.parse(phrase, now: now, calendar: cal) else {
                return nil
            }
            return r
        }
        // "yesterday" before "today": neither contains the other, but keep
        // the more specific day phrases adjacent and ordered. "today" was
        // MISSING here — it already terminates the person name, so "with
        // Sam today" returned a nil window labeled "recently" and the
        // direct-chat reader answered from earlier days (codex round-6 P2,
        // 2026-12-10).
        for phrase in ["last month", "this month", "last week", "this week",
                       "last year", "this year", "yesterday", "today"] {
            if containsWholePhrase(lower, phrase), let r = calendarPhrase(phrase) {
                return constrained(r, label: phrase,
                                   remainder: strippingAll(phrase, from: query), now: now)
            }
        }
        if containsWholePhrase(lower, "recently"), let r = range(daysBack: 30) {
            return constrained(r, label: "recently",
                               remainder: strippingAll("recently", from: query), now: now)
        }

        // 2b. "next week/month/year" — real calendar windows. These used to
        // fall through to a NIL window labeled "recently", so the direct-
        // chat reader answered from the past (codex round-7 P2, 2026-12-10).
        let nextPhrases: [(String, Calendar.Component)] = [
            ("next week", .weekOfYear), ("next month", .month), ("next year", .year),
        ]
        for (phrase, unit) in nextPhrases where containsWholePhrase(lower, phrase) {
            if let r = DateParser.nextPeriod(of: unit, now: now, calendar: cal) {
                return constrained(r, label: phrase,
                                   remainder: strippingAll(phrase, from: query), now: now)
            }
        }

        // 3. "in <Month> [<Year>]".
        if let monthRange = parseNamedMonth(from: query, now: now, calendar: cal) {
            // Strip the FIRST month span's text (and its duplicates) only —
            // the global replace also erased "in June" from "in May and in
            // June" before the intersection could see it (codex round-12
            // P2). parseNamedMonth resolves the first month token, so the
            // first regex match is the branch's own span.
            let monthSpan = #"(?i)\b(?:in\s+|during\s+)?(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\b(?:\s+\d{4})?"#
            var remainder = query
            if let first = query.range(of: monthSpan, options: .regularExpression) {
                remainder = strippingAll(
                    String(query[first]).trimmingCharacters(in: .whitespaces),
                    from: query)
            }
            return constrained(monthRange.0, label: monthRange.1,
                               remainder: remainder, now: now)
        }

        // 4. Anything the needle's FULL recognizer still finds — "in 1999",
        // "in the past 7 days" returned a nil window labeled "recently" and
        // the scoped reader answered from ALL history (codex round-10 P2,
        // 2026-12-11). `all_time` stays a nil window: that's an explicit
        // no-constraint, not a missing one.
        if let serialized = NeedleCallValidator.recognizedDateWindow(in: query, now: now),
           serialized != "all_time",
           let r = NLAgent.resolveDateArg(["in": .string(serialized)], now: now) {
            return (r, boundedWindowLabel(for: r, serialized: serialized))
        }

        // No time hint.
        return (nil, "recently")
    }

    /// WORD-bounded phrase membership — plain substring matching turned
    /// "with Sam last weekend" into the whole previous WEEK (codex round-9
    /// P2, 2026-12-11).
    private static func containsWholePhrase(_ haystack: String, _ phrase: String) -> Bool {
        let pattern = "\\b\(NSRegularExpression.escapedPattern(for: phrase))\\b"
        return haystack.range(
            of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Intersects a branch-matched window with every OTHER date constraint
    /// the needle's FULL recognizer finds in `remainder` — a scoped branch
    /// returning early used to bypass intersection entirely (codex round-11
    /// P2). When the needle re-reads the branch's own span (same calendar,
    /// same zone) the intersection is the identity, so existing windows and
    /// labels are untouched; a disjoint extra constraint yields the honest
    /// EMPTY window.
    /// `query` with EVERY word-bounded occurrence of `phrase` removed —
    /// each branch excludes its OWN span before asking the needle for
    /// REMAINING constraints (self-intersection shifted injected-calendar
    /// windows by the zone difference, and a repeated identical span is
    /// the SAME constraint, not a second one — "on May 1 and on May 1"
    /// intersected the supplied calendar's day with the process
    /// calendar's and returned an eight-hour slice; codex round-12 P3).
    private static func strippingAll(_ phrase: String, from query: String) -> String {
        let pattern = "(?i)\\b\(NSRegularExpression.escapedPattern(for: phrase))\\b"
        return query.replacingOccurrences(
            of: pattern, with: " ", options: .regularExpression)
    }

    private static func constrained(
        _ window: ClosedRange<Date>, label: String,
        remainder: String, now: Date
    ) -> (ClosedRange<Date>?, String) {
        guard let serialized = NeedleCallValidator.recognizedDateWindow(in: remainder, now: now),
              serialized != "all_time",
              let r = NLAgent.resolveDateArg(["in": .string(serialized)], now: now) else {
            return (window, label)
        }
        let lo = Swift.max(window.lowerBound, r.lowerBound)
        let hi = Swift.min(window.upperBound, r.upperBound)
        guard lo < hi else { return (now...now, "in an empty date window") }
        if lo == window.lowerBound, hi == window.upperBound { return (window, label) }
        return (lo...hi, label)
    }

    /// Label for a needle-bridged window: honest and compact. An EMPTY
    /// window says so (the reader will honestly find nothing).
    private static func boundedWindowLabel(
        for range: ClosedRange<Date>, serialized: String
    ) -> String {
        if range.lowerBound >= range.upperBound { return "in an empty date window" }
        let parts = serialized.components(separatedBy: "..")
        if parts.count == 2 {
            return parts[0] == parts[1] ? "on \(parts[0])" : "\(parts[0]) to \(parts[1])"
        }
        return "in that window"
    }

    /// A single explicit calendar day in the query: ISO (`2024-04-05`) or
    /// month-name + day with optional ordinal suffix and year ("March 1st",
    /// "March 1, 2024"). Resolved through DateParser (Gregorian literals,
    /// user zone — codex round-7 P1/P2).
    static func explicitDayWindow(
        in query: String, now: Date, calendar cal: Calendar
    ) -> (window: ClosedRange<Date>, label: String, matched: String)? {
        func captures(_ pattern: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            let ns = NSRange(query.startIndex..., in: query)
            guard let m = regex.firstMatch(in: query, range: ns) else { return nil }
            return (0..<m.numberOfRanges).compactMap { i in
                Range(m.range(at: i), in: query).map { String(query[$0]) }
            }
        }
        // A matched-but-INVALID date is a recognized constraint: it becomes
        // the EMPTY window, never nil — "on 2024-02-31" produced a nil
        // window labeled "recently" and "on February 31" fell through to
        // the WHOLE month of February (codex round-8 P2, 2026-12-10).
        if let iso = captures(#"\b((?:19|20)\d{2}-\d{1,2}-\d{1,2})\b"#)?.first {
            guard case .range(let r)? = DateParser.parse(iso, now: now, calendar: cal) else {
                return (now...now, "in an empty date window", iso)
            }
            return (r, "on \(iso)", iso)
        }
        // US slash dates — "on 2/31/2024" passed a NIL window to the reader
        // and the valid "on 6/12/1999" did too (codex round-9 P2,
        // 2026-12-11). Two-digit years expand the way the keyword grammar
        // does (>= 70 → 19xx).
        if let us = captures(#"\b(\d{1,2}/\d{1,2}/(?:\d{2}|(?:19|20)\d{2}))\b"#)?.first {
            var normalized = us
            let parts = us.split(separator: "/")
            if parts.count == 3, parts[2].count == 2, let short = Int(parts[2]) {
                let year = short >= 70 ? 1900 + short : 2000 + short
                normalized = "\(parts[0])/\(parts[1])/\(year)"
            }
            guard case .range(let r)? = DateParser.parse(normalized, now: now, calendar: cal) else {
                return (now...now, "in an empty date window", us)
            }
            return (r, "on \(us)", us)
        }
        let month = "(?:january|february|march|april|august|september|october|"
            + "november|december|june|july|jan|feb|mar|apr|may|jun|jul|aug|"
            + "sept|sep|oct|nov|dec)"
        let pattern = "(?i)\\b(\(month))\\s+(\\d{1,2})(?:st|nd|rd|th)?(?:,?\\s+((?:19|20)\\d{2}))?\\b"
        guard let values = captures(pattern), values.count >= 3 else { return nil }
        let monthName = values[1]
        let dayNumber = values[2]
        let year = values.count >= 4 ? values[3] : nil
        let phrase = year.map { "\(monthName) \(dayNumber) \($0)" } ?? "\(monthName) \(dayNumber)"
        // The RAW matched span (strip-from-remainder needs the user's own
        // text, including ordinal suffixes and comma years).
        let rawSpan = values[0]
        guard case .range(let r)? = DateParser.parse(phrase, now: now, calendar: cal) else {
            // Recognized month-day shape, no such date ("February 31") —
            // EMPTY, never a fall-through to the whole month (codex
            // round-8 P2, 2026-12-10).
            return (now...now, "in an empty date window", rawSpan)
        }
        return (r, "on \(phrase)", rawSpan)
    }

    static let monthNames: [String: Int] = [
        "january": 1, "jan": 1, "february": 2, "feb": 2, "march": 3, "mar": 3,
        "april": 4, "apr": 4, "may": 5, "june": 6, "jun": 6, "july": 7, "jul": 7,
        "august": 8, "aug": 8, "september": 9, "sep": 9, "sept": 9,
        "october": 10, "oct": 10, "november": 11, "nov": 11, "december": 12, "dec": 12,
    ]

    /// Parse "in May", "in May 2026" → that calendar month's range. When no
    /// year is given, pick the most RECENT past occurrence of that month
    /// (matches how people refer to "in May" meaning the last May).
    static func parseNamedMonth(
        from query: String,
        now: Date,
        calendar: Calendar = .current  // see parseWindow — match the keyword engine
    ) -> (ClosedRange<Date>, String)? {
        let cal = calendar
        let tokens = query.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        for (i, tok) in tokens.enumerated() {
            guard let month = monthNames[tok] else { continue }
            // Optional trailing year. Month names and year digits are
            // GREGORIAN — compose the month in Gregorian (user's zone):
            // "in March 2024" searched Gregorian 4042 under a Japanese
            // user calendar (codex round-7 P1). `DateParser.dateFrom`
            // pins Gregorian internally; only the zone tracks `cal`.
            var year = DateParser.gregorianYear(of: now, calendar: cal)
            var hasExplicitYear = false
            if i + 1 < tokens.count, let y = Int(tokens[i + 1]), y >= 1900, y <= 2100 {
                year = y
                hasExplicitYear = true
            }
            guard var start = DateParser.dateFrom(
                year: year, month: month, day: 1, calendar: cal) else { continue }
            // No explicit year + this month is in the FUTURE → use last year.
            if !hasExplicitYear, start > now {
                guard let prev = DateParser.dateFrom(
                    year: year - 1, month: month, day: 1, calendar: cal) else { continue }
                start = prev
            }
            // Bounds from the month's `dateInterval` in GREGORIAN: `end` is
            // the NEXT month's genuine first instant, EXCLUSIVE under the
            // consumers' `date < upper` (the old `− 1 s` lost the month's
            // final second — codex round-2 P2). Month-ADDITION would
            // preserve the clock time across a skipped midnight (a month
            // starting at 01:00 would leak the next month's first hour in
            // — codex round-3 P2, 2026-12-08, America/Asuncion Oct 2023).
            let greg = DateParser.gregorian(matching: cal)
            guard let interval = greg.dateInterval(
                of: .month, for: greg.gapProofAnchor(for: start)) else { continue }
            let label = "in \(tok.capitalized)\(hasExplicitYear ? " \(year)" : "")"
            return (interval.start...interval.end, label)
        }
        return nil
    }
}

// MARK: - Resolved 1:1 chat (the source-of-truth scoping fix)

/// The outcome of resolving a person phrase → their direct conversation.
/// Lives here (not on `MessageSearch`) so the deterministic path and the
/// ReAct `readMessages` tool can share ONE person→1:1 resolver.
public struct ScopedPersonChat: Sendable, Equatable {
    /// The canonical contact display name we resolved to (for the trace +
    /// prose). Falls back to the raw phrase when the handle wasn't in the
    /// AddressBook but still matched a 1:1 by handle substring.
    public let resolvedName: String
    /// The chat ROWID(s) to read. Normally exactly one 1:1 (style 45). When
    /// the person genuinely has NO 1:1, this holds the group chats they're a
    /// member of (the documented fallback) — but a group is NEVER chosen just
    /// because its display name contains the person's name.
    public let chatRowIDs: [Int64]
    /// True when we found a real 1:1 (style 45). False when we fell back to
    /// group membership. The caller surfaces this honestly in the trace.
    public let isOneToOne: Bool

    public init(resolvedName: String, chatRowIDs: [Int64], isOneToOne: Bool) {
        self.resolvedName = resolvedName
        self.chatRowIDs = chatRowIDs
        self.isOneToOne = isOneToOne
    }
}

// MARK: - The deterministic path (detect → resolve → retrieve → one LLM call)

public extension NLAgent {

    /// How many messages of the 1:1 window we feed the model. Tuned to fit a
    /// small model's context comfortably (~90 msgs × ~40 tokens ≈ 3.6K tokens
    /// plus the question + instructions) while giving enough conversational
    /// context to actually identify what was discussed.
    static let scopedWindowCap = 90
    /// When the question has no time hint we read the most recent slice of the
    /// 1:1 — smaller, since "recently" implies the tail of the conversation.
    static let scopedNoWindowCap = 60

    /// Attempt the DETERMINISTIC scoped person-question path. Returns a fully
    /// composed `NLQueryResult` when the query both (a) reads as a scoped
    /// person-question AND (b) resolves to a real conversation; returns `nil`
    /// otherwise — the caller then falls through to the normal agent loop
    /// UNTOUCHED (so keyword queries like "photos from June" never regress).
    ///
    /// `now` is injected for testability.
    func answerScopedPersonQuestion(
        userQuery: String,
        now: Date = Date()
    ) async -> NLQueryResult? {
        // ----- 1. INTENT DETECT (pure) -----
        guard let question = ScopedPersonQuery.detect(userQuery, now: now) else {
            return nil
        }
        scopedLogger.info("scoped: candidate question person=\"\(question.personPhrase, privacy: .public)\" verb=\(question.verb, privacy: .public) window=\(question.windowLabel, privacy: .public)")

        // ----- 2. RESOLVE person → 1:1 chat (the source-level scoping fix) ---
        let resolved: ScopedPersonChat?
        do {
            resolved = try await tools.resolveScopedPersonChat(named: question.personPhrase)
        } catch {
            scopedLogger.notice("scoped: resolveScopedPersonChat threw — \(String(describing: error), privacy: .public); falling through to normal agent")
            return nil
        }
        guard let chat = resolved else {
            // Person didn't resolve to any conversation — this isn't really a
            // scoped person-question we can answer deterministically. Fall
            // through to the normal agent (which may still keyword-search).
            scopedLogger.info("scoped: \"\(question.personPhrase, privacy: .public)\" resolved to NO chat — deferring to normal agent")
            return nil
        }
        scopedLogger.info("scoped: resolved \"\(question.personPhrase, privacy: .public)\" → \(chat.resolvedName, privacy: .public) chats=\(chat.chatRowIDs.map(String.init).joined(separator: ","), privacy: .public) isOneToOne=\(chat.isOneToOne, privacy: .public)")

        // ----- 3. RETRIEVE deterministically -----
        let cap = question.window == nil ? Self.scopedNoWindowCap : Self.scopedWindowCap
        let window = await scopedRetrieve(chat: chat, question: question, cap: cap)
        guard !window.isEmpty else {
            // No messages in the requested window. Honest degraded answer
            // pointing at the right conversation + window — NOT a fabricated
            // "Found N messages."
            scopedLogger.info("scoped: 0 messages in window for \(chat.resolvedName, privacy: .public)")
            let trace = [
                NLTraceStep(phase: .searching,
                            label: "Read \(chat.resolvedName)\(chat.isOneToOne ? " (1:1)" : " (group)") \(question.windowLabel)",
                            status: .complete, duration: 0),
            ]
            let explanation = "I couldn't find any messages with \(chat.resolvedName) \(question.windowLabel) to answer that. Try a different time window."
            return NLQueryResult(
                hero: nil,
                candidates: [],
                trace: trace,
                plan: nil,
                fallbackQuery: scopedFallbackQuery(chat: chat, question: question),
                explanation: explanation,
                degradedToFallback: true
            )
        }

        // ----- 4. ONE focused LLM call (NOT a loop) -----
        let startAll = Date()
        let llmStart = Date()
        let raw: String
        do {
            raw = try await runtime.respond(
                systemPrompt: Self.scopedAnswerSystemPrompt,
                userPrompt: Self.scopedAnswerUserPrompt(
                    question: question,
                    chat: chat,
                    window: window
                ),
                maxTokens: 512
            )
        } catch {
            scopedLogger.notice("scoped: runtime.respond threw — \(String(describing: error), privacy: .public); honest degrade")
            return scopedDegradedResult(chat: chat, question: question, window: window, llmFailed: true)
        }
        scopedLogger.info("scoped: raw answer (\(raw.count, privacy: .public) chars): \(raw, privacy: .public)")

        // ----- 5. RETURN a real NLQueryResult -----
        let parsed = ScopedAnswerParser.parse(raw)
        guard let answer = parsed, !answer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            // The model genuinely produced nothing usable. Honest degrade —
            // but still hand back the real window so the user sees the right
            // conversation (NOT a generic "Found N").
            scopedLogger.notice("scoped: model produced no usable answer; honest degrade")
            return scopedDegradedResult(chat: chat, question: question, window: window, llmFailed: false)
        }

        // Reorder candidates so the cited evidence surfaces first (hero +
        // next few). De-duped by message id; uncited messages follow in
        // chronological order. Indices are into `window`.
        var head: [MessageSearch.Result] = []
        var seen = Set<Int64>()
        for idx in answer.evidenceIndices where idx >= 0 && idx < window.count {
            let r = window[idx]
            if seen.insert(r.message.id).inserted { head.append(r) }
        }
        let tail = window.filter { !seen.contains($0.message.id) }
        let ordered = head + tail
        let hero = ordered.first

        let llmSeconds = Date().timeIntervalSince(llmStart)
        let totalSeconds = Date().timeIntervalSince(startAll)
        let trace: [NLTraceStep] = [
            NLTraceStep(phase: .planning,
                        label: "Scoped to your conversation with \(chat.resolvedName)",
                        status: .complete, duration: nil),
            NLTraceStep(phase: .searching,
                        label: "Read \(window.count) messages with \(chat.resolvedName)\(chat.isOneToOne ? "" : " (group — no 1:1 found)") \(question.windowLabel)",
                        status: .complete, duration: nil),
            NLTraceStep(phase: .answering,
                        label: "Summarized \(window.count) messages",
                        status: .complete, duration: llmSeconds),
            NLTraceStep(phase: .answering,
                        label: "Done in \(Self.formatDuration(totalSeconds))",
                        status: .complete, duration: totalSeconds),
        ]

        return NLQueryResult(
            hero: hero,
            candidates: Array(ordered.prefix(50)),
            trace: trace,
            plan: nil,
            fallbackQuery: scopedFallbackQuery(chat: chat, question: question),
            explanation: answer.text,
            degradedToFallback: false
        )
    }

    /// Pull the 1:1 window from the resolved chat. Kept separate so the
    /// orchestration reads cleanly + so this is the one place that decides
    /// the retrieval shape.
    private func scopedRetrieve(
        chat: ScopedPersonChat,
        question: ScopedPersonQuestion,
        cap: Int
    ) async -> [MessageSearch.Result] {
        let results = (try? await tools.readMessagesInChats(
            rowIDs: chat.chatRowIDs,
            in: question.window,
            limit: cap
        )) ?? []
        return results
    }

    /// A structured-query string the user can drop into the Spotlight panel
    /// to reproduce the window. Uses `chat:` (1:1-scoped) when we have a 1:1,
    /// PLUS operators reproducing the time window — the bare chat token
    /// searched the whole conversation history for a windowed question
    /// (codex round-7 P2, 2026-12-10).
    func scopedFallbackQuery(chat: ScopedPersonChat, question: ScopedPersonQuestion) -> String {
        // EXACT scope: this path holds the very chat ROWIDs the answer
        // read — `chat:"Sam Rivera"` also matched a group named "Sam
        // Rivera reunion" through the display-name LIKE (codex round-11
        // P2). The name form remains only for the no-rowid fallback.
        let nameToken: String
        if !chat.chatRowIDs.isEmpty {
            nameToken = "chatid:\(chat.chatRowIDs.map(String.init).joined(separator: ","))"
        } else {
            nameToken = chat.resolvedName.contains(" ")
                ? "chat:\"\(chat.resolvedName)\""
                : "chat:\(chat.resolvedName)"
        }
        if let window = question.window,
           let ops = DateParser.keywordDateOperators(reproducing: window) {
            return "\(nameToken) \(ops)"
        }
        return nameToken
    }

    /// Build an honest degraded result that still surfaces the real window —
    /// used when the model fails or returns nothing usable. Never fabricates a
    /// "Found N messages" claim; says plainly that it couldn't summarize.
    private func scopedDegradedResult(
        chat: ScopedPersonChat,
        question: ScopedPersonQuestion,
        window: [MessageSearch.Result],
        llmFailed: Bool
    ) -> NLQueryResult {
        let trace = [
            NLTraceStep(phase: .searching,
                        label: "Read \(window.count) messages with \(chat.resolvedName) \(question.windowLabel)",
                        status: .complete, duration: nil),
            NLTraceStep(phase: .answering,
                        label: llmFailed ? "Model unavailable" : "Couldn't summarize the conversation",
                        status: .failed, duration: nil),
        ]
        let explanation = "Here are your messages with \(chat.resolvedName) \(question.windowLabel); I couldn't summarize what was discussed."
        return NLQueryResult(
            hero: window.first,
            candidates: Array(window.prefix(50)),
            trace: trace,
            plan: nil,
            fallbackQuery: scopedFallbackQuery(chat: chat, question: question),
            explanation: explanation,
            // Honest: we have the messages, but the ANSWER genuinely failed.
            degradedToFallback: true
        )
    }

    // MARK: - One-shot answer prompt

    static let scopedAnswerSystemPrompt: String = """
    /no_think
    You are reading a slice of a private 1:1 text conversation and answering ONE question about it. The messages are numbered and shown oldest → newest, each as `[index] timestamp Sender: text`.

    Read the conversation, then answer the user's question in 1-3 plain sentences describing what was actually discussed / argued / decided. Ground every claim in the messages — quote a short phrase when it helps. If the conversation does not contain an answer, say so briefly and honestly.

    Output ONE JSON object, NOTHING else (no prose, no markdown fences, no <think>):
    {"answer":"<1-3 sentence answer grounded in the messages>","evidence_indices":[<2-3 indices of the messages that best support the answer>]}

    - answer: written for the user ("You and Annika argued about …"). Concise.
    - evidence_indices: the indices (from the list below) of the 2-3 most relevant messages. Pick real, on-topic lines.
    """

    /// Compose the one-shot user prompt: question + the rendered window.
    static func scopedAnswerUserPrompt(
        question: ScopedPersonQuestion,
        chat: ScopedPersonChat,
        window: [MessageSearch.Result]
    ) -> String {
        let df = DateFormatter()
        df.dateFormat = "EEE MMM d HH:mm"
        df.locale = Locale(identifier: "en_US_POSIX")
        let lines = window.enumerated().map { (i, r) -> String in
            let ts = df.string(from: r.message.date)
            let who = r.message.isFromMe ? "You" : r.senderName
            let body = r.message.body
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
            let clipped = body.count > 300 ? String(body.prefix(300)) + "…" : body
            return "[\(i)] \(ts) \(who): \(clipped)"
        }.joined(separator: "\n")

        return """
        Question: \(question.text(resolvedName: chat.resolvedName))

        Conversation with \(chat.resolvedName) (\(question.windowLabel), \(window.count) messages, oldest first):
        \(lines)

        Answer the question now as the JSON object.
        """
    }
}

// MARK: - Answer prompt helpers

extension ScopedPersonQuestion {
    /// A clean restatement of the user's question for the answer prompt,
    /// substituting the canonical resolved name.
    func text(resolvedName: String) -> String {
        "What did I \(verb) about with \(resolvedName) \(windowLabel)?"
    }
}

// MARK: - Parse the model's one-shot answer

/// The decoded one-shot answer: prose + the message indices the model cited.
struct ScopedAnswer: Equatable {
    let text: String
    let evidenceIndices: [Int]
}

/// Tolerant parser for the one-shot answer JSON. Reuses the same brace-scan +
/// `<think>`-strip the ReAct parser uses, and accepts the loose
/// `evidence_indices` shapes small models emit (array of ints, numeric
/// strings, or a single int). Falls back to treating the whole cleaned output
/// as the answer prose when no JSON object is present (so a model that emits a
/// bare sentence still produces a usable answer rather than degrading).
enum ScopedAnswerParser {
    static func parse(_ raw: String) -> ScopedAnswer? {
        let cleaned = NLToolCallParser.stripThinkBlocks(raw)
        guard !cleaned.isEmpty else { return nil }

        if let slice = PlanJSONParser.extractFirstJSONObject(from: cleaned),
           let data = slice.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let answer = (json["answer"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            var evidence: [Int] = []
            if let arr = json["evidence_indices"] as? [Any] {
                for e in arr {
                    if let i = e as? Int { evidence.append(i) }
                    else if let d = e as? Double { evidence.append(Int(d)) }
                    else if let s = e as? String, let i = Int(s) { evidence.append(i) }
                }
            } else if let one = json["evidence_indices"] as? Int {
                evidence = [one]
            } else if let d = json["evidence_indices"] as? Double {
                evidence = [Int(d)]
            }
            if let answer, !answer.isEmpty {
                return ScopedAnswer(text: answer, evidenceIndices: evidence)
            }
        }

        // No JSON / no answer field — but if the model emitted readable prose
        // (and not just a fragment of JSON), use it verbatim. Reject outputs
        // that are obviously a broken JSON skeleton.
        let looksLikeJSONSkeleton = cleaned.hasPrefix("{") && !cleaned.contains(" ")
        if !looksLikeJSONSkeleton, cleaned.count >= 8 {
            return ScopedAnswer(text: cleaned, evidenceIndices: [])
        }
        return nil
    }
}
