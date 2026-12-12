//
//  NLAgentNeedle.swift
//  Hourglass
//
//  Direct Needle2 path: route once, validate/repair the structured call,
//  execute one database function, and return its rows/counts without asking a
//  large language model to rewrite the result as prose.
//

import Foundation
import os

private let needleAgentLogger = Logger(
    subsystem: "com.satyajit.bettermessages",
    category: "nl-agent-needle"
)

struct NeedleValidatedCall: Sendable, Equatable {
    let call: NLToolCall
    let modelTool: String?
    let repaired: Bool
}

enum NeedleCallValidator {
    static let knownTools: Set<String> = [
        "search_messages", "read_conversation", "count_messages", "first_message",
        "top_contacts", "top_groups", "overview_stats", "friends_made_since",
        "plans_in_window", "search_contacts",
    ]

    static func validate(
        model: NeedleRoutingResult?,
        query: String,
        contactNames: [String],
        now: Date
    ) -> NeedleValidatedCall {
        let forced = highSignalTool(for: query)
        let modelTool = model?.call.flatMap { knownTools.contains($0.tool) ? $0.tool : nil }
        // The base Needle model is useful for constrained argument emission,
        // but its measured tool selection is not reliable enough to let a
        // ranking/analytics call erase an ordinary person-or-topic search.
        // Every specialized tool below has a deterministic high-signal rule;
        // without one, only the general message-search route is safe.
        let tool = forced ?? (modelTool == "search_messages" ? modelTool : nil) ?? "search_messages"
        let args = arguments(
            for: tool,
            query: query,
            modelArgs: model?.call?.args ?? [:],
            contactNames: contactNames,
            now: now
        )
        let call = NLToolCall(tool: tool, args: args)
        return NeedleValidatedCall(
            call: call,
            modelTool: modelTool,
            repaired: model?.callCount != 1 || modelTool != tool || model?.call?.args != args
        )
    }

    /// These phrases are explicit enough that allowing a 45M model to select a
    /// contradictory tool would only reduce accuracy. Queries without one of
    /// these specialized intents are treated as ordinary message searches.
    static func highSignalTool(for query: String) -> String? {
        let q = normalized(query)
        if containsAnyPhrase(q, ["contact named", "contact called", "in my contacts", "in contacts",
                                  "anyone named", "address book"]) {
            return "search_contacts"
        }
        if isExplicitFriendsIntent(q) {
            return "friends_made_since"
        }
        if isExplicitPlansIntent(q) {
            return "plans_in_window"
        }
        if isExplicitTopContactsIntent(q) {
            return "top_contacts"
        }
        if isExplicitTopGroupsIntent(q) {
            return "top_groups"
        }
        if containsAnyPhrase(q, ["total sent and received", "total messages sent and received",
                                  "total texts sent and received", "sent and received total", "overall message",
                                  "overall messages", "message totals", "text totals", "messaging stats",
                                  "message stats", "how active was i", "how active have i"]) {
            return "overview_stats"
        }
        if isExplicitCountIntent(q) {
            return "count_messages"
        }
        if containsAnyPhrase(q, ["first time", "first message", "first text", "when did i first"])
            || containsAnyWord(q, ["earliest"])
            || (containsPhrase(q, "first ever") && containsAnyWord(q, countableMessageWords)) {
            return "first_message"
        }
        if isExplicitConversationReadIntent(q) {
            return "read_conversation"
        }
        return nil
    }

    static func arguments(
        for tool: String,
        query: String,
        modelArgs: [String: NLToolArg],
        contactNames: [String],
        now: Date
    ) -> [String: NLToolArg] {
        let q = normalized(query)
        let built = RuleBasedQueryBuilder.build(from: query, contactNames: contactNames, now: now)
        let person = built.person
        let date = dateArgument(query, now: now)
        let media = mediaType(in: q)
        let reaction = reactionType(in: q)
        let chat = chatName(in: query)

        switch tool {
        case "read_conversation":
            var args: [String: NLToolArg] = [:]
            if let person { args["with"] = .string(person) }
            else if let grounded = groundedString(modelArgs["with"], in: query) { args["with"] = .string(grounded) }
            if let date { args["in"] = .string(date) }
            args["limit"] = .int(80)
            return args

        case "top_contacts":
            var args: [String: NLToolArg] = ["limit": .int(explicitLimit(in: q) ?? 5)]
            if let date { args["in"] = .string(date) }
            if let chat { args["chat"] = .string(chat) }
            return args

        case "top_groups":
            var args: [String: NLToolArg] = ["limit": .int(explicitLimit(in: q) ?? 5)]
            if let date { args["in"] = .string(date) }
            return args

        case "overview_stats":
            return date.map { ["in": .string($0)] } ?? [:]

        case "friends_made_since":
            // Prefer the FULL recognized window ("last week", "between A
            // and B"): the cutoff is its resolved lower bound, and the
            // window travels in `in` so the executor can honor an EMPTY
            // one — the old path fell to the START OF THE YEAR for any
            // phrase `sinceDate` didn't know, and took the first half of
            // a contradictory pair (codex round-7 P2, 2026-12-10).
            var args: [String: NLToolArg] = ["limit": .int(20)]
            if let date, date != "all_time" {
                args["in"] = .string(date)
                if let range = NLAgent.resolveDateArg(["in": .string(date)], now: now),
                   range.lowerBound < range.upperBound {
                    args["since"] = .string(isoDate(range.lowerBound))
                }
                return args
            }
            let since = sinceDate(query, now: now)
                ?? groundedString(modelArgs["since"], in: query)
                ?? startOfCurrentYear(now)
            args["since"] = .string(since)
            return args

        case "plans_in_window":
            return ["in": .string(date ?? "this_week"), "limit": .int(80)]

        case "search_contacts":
            let name = contactSearchName(in: query)
                ?? person
                ?? groundedString(modelArgs["name"], in: query)
                ?? query
            return ["name": .string(name), "limit": .int(20)]

        default:
            var structured: [String: NLToolArg] = [:]
            if let date { structured["in"] = .string(date) }
            if let chat { structured["chat"] = .string(chat) }
            if let media { structured["type"] = .string(media) }
            if let reaction { structured["reaction"] = .string(reaction) }
            if let person {
                if indicatesSentByPerson(q, person: person) {
                    structured["from"] = .string(person)
                } else {
                    structured["with"] = .string(person)
                    if indicatesSentByUser(q) { structured["from"] = .string("me") }
                }
            } else if indicatesSentByUser(q) {
                structured["from"] = .string("me")
            }
            // Body terms come from the query WITHOUT its recognized date
            // spans: blanket-filtering date-SHAPED tokens both leaked spans
            // the filter didn't know ("6/12/1999") and deleted genuine body
            // text ("how many messages mentioned 1st last week" counted
            // EVERY message that week) — codex round-9 P2, 2026-12-11.
            let strippedForBody = date == nil ? query : strippedOfDateSpans(query, now: now)
            let builtForBody = date == nil ? built
                : RuleBasedQueryBuilder.build(
                    from: strippedForBody,
                    contactNames: contactNames, now: now)
            if let bodyQuery = bodyQuery(
                original: query,
                stripped: strippedForBody,
                built: builtForBody,
                modelArgs: modelArgs,
                person: person,
                hasMedia: media != nil,
                hasReaction: reaction != nil,
                hasDate: date != nil
            ) {
                structured["query"] = .string(bodyQuery)
                // GBNF constrains this to a closed strategy enum. The
                // validator, not the 45M model, decides that conceptual body
                // queries use the generic lexical+dense window retriever.
                structured["retrieval"] = .string("hybrid")
            }
            if tool == "search_messages" { structured["limit"] = .int(50) }
            return structured
        }
    }

    static func legacyCall(from call: NLToolCall) -> NLToolCall? {
        switch call.tool {
        case "search_messages", "count_messages", "first_message":
            var parts: [String] = []
            if let person = call.args["with"]?.asString, !person.isEmpty {
                parts.append("with:\"\(escape(person))\"")
            }
            if let sender = call.args["from"]?.asString, !sender.isEmpty {
                if sender.lowercased() == "me" { parts.append("from:me") }
                else { parts.append("from:\"\(escape(sender))\"") }
            }
            if let chat = call.args["chat"]?.asString, !chat.isEmpty {
                parts.append("in:\"\(escape(chat))\"")
            }
            if let type = call.args["type"]?.asString { parts.append("type:\(type)") }
            if let reaction = call.args["reaction"]?.asString { parts.append("reactions:\(reaction)") }
            if let query = call.args["query"]?.asString, !query.isEmpty { parts.append(query) }
            var args: [String: NLToolArg] = ["query": .string(parts.joined(separator: " "))]
            if let date = call.args["in"] { args["in"] = date }
            if let limit = call.args["limit"] { args["limit"] = limit }
            let name: String
            if call.tool == "count_messages" { name = "countMatching" }
            else if call.tool == "first_message" { name = "firstMatching" }
            else { name = "search" }
            return NLToolCall(tool: name, args: args)

        case "read_conversation":
            return NLToolCall(tool: "readMessages", args: call.args)
        case "top_contacts":
            return NLToolCall(tool: "topContacts", args: call.args)
        case "top_groups":
            return NLToolCall(tool: "topGroups", args: call.args)
        case "overview_stats":
            return NLToolCall(tool: "overviewStats", args: call.args)
        case "friends_made_since":
            return NLToolCall(tool: "friendsMadeSince", args: call.args)
        case "plans_in_window":
            return NLToolCall(tool: "plansInWindow", args: call.args)
        default:
            return nil
        }
    }

    private static func bodyQuery(
        original: String,
        stripped: String,
        built: RuleBasedFallbackResult,
        modelArgs: [String: NLToolArg],
        person: String?,
        hasMedia: Bool,
        hasReaction: Bool,
        hasDate: Bool
    ) -> String? {
        var filtered = built.concepts.filter { concept in
            let c = normalized(concept)
            if genericBodyWords.contains(c) { return false }
            if hasMedia && mediaWords.contains(c) { return false }
            if hasReaction && reactionWords.contains(c) { return false }
            // CONNECTORS only, not month/day names: the caller strips the
            // RECOGNIZED date spans first, so a surviving "March" is genuine
            // body text — the blanket month-name filter emptied the body of
            // "mentioned March last week" and counted every message that
            // week (codex round-10 P2; "mentioned 1st" was round 9). But
            // phrase residue like the "over" of "over the past three
            // months" is never body signal.
            if hasDate && temporalConnectorWords.contains(c) { return false }
            return person.map { normalized($0).contains(c) } != true
        }
        // RESCUE month names the rule builder's stopword list ate: "may" is
        // a modal verb there, so "how many messages mentioned May last
        // week" lost its only body term and counted the whole week (codex
        // round-11 P2).
        if hasDate {
            let have = Set(filtered.map(normalized))
            // Sentence capitalization doesn't make "May I ..." a body term.
            // Remove only the request prefix so "mentioned May" still works.
            let body = stripped.replacingOccurrences(
                of: #"(?i)^\s*may\s+(?:i|we|you)\b"#, with: "", options: .regularExpression)
            for raw in body.split(whereSeparator: { !$0.isLetter }) {
                let token = String(raw)
                let lower = token.lowercased()
                guard DateParser.monthIndex(lower) != nil,
                      !have.contains(normalized(token)),
                      person.map({ !normalized($0).contains(normalized(token)) }) ?? true
                else { continue }
                // A month that doubles as an English FUNCTION word is body
                // signal only when the user capitalized it: rescuing every
                // "may" turned "may I see my messages from last week" into
                // a content search for the word "may" (codex round-12 P2).
                if ambiguousMonthWords.contains(lower), token.first?.isUppercase != true {
                    continue
                }
                filtered.append(lower)
            }
        }
        if !filtered.isEmpty {
            // The old literal fallback intentionally kept one keyword to
            // avoid FTS AND-recall death. Hybrid retrieval is different: its
            // grouped semantic expansion and dense vector need the complete
            // concept (`vacation planning`, not merely `vacation`) to rank the
            // right exchange. Keep a small deduplicated concept phrase.
            var seen = Set<String>()
            let concepts = filtered.filter { seen.insert(normalized($0)).inserted }
            return concepts.prefix(4).joined(separator: " ")
        }

        // Needle's body-text argument is a last resort, not the source of
        // truth. Accept it only when the complete token sequence occurs in
        // the user's words and it is not schema/date vocabulary.
        if let modelQuery = groundedString(modelArgs["query"], in: original),
           modelQuery.caseInsensitiveCompare(person ?? "") != .orderedSame {
            let modelWords = words(modelQuery)
            let personWords = Set(person.map(words) ?? [])
            guard !modelWords.isEmpty,
                  modelWords.allSatisfy({ !genericBodyWords.contains($0) }),
                  modelWords.allSatisfy({ !personWords.contains($0) }),
                  !hasDate || modelWords.allSatisfy({ !temporalBodyWords.contains($0) && !looksDateLike($0) })
            else { return nil }
            return modelQuery
        }
        return nil
    }

    /// Month tokens that are also common English function words — the
    /// rescue above requires the user's own capitalization for these.
    private static let ambiguousMonthWords: Set<String> = ["may"]

    private static let genericBodyWords: Set<String> = [
        "message", "messages", "text", "texts", "find", "show", "sent", "send",
        "said", "say", "mention", "mentioned", "times", "time", "conversation",
        "talking", "talk", "contact", "contacts", "group", "chat", "active", "total",
        "top", "most", "count", "counts", "number", "overview", "stat", "stats",
        "statistic", "statistics", "rank", "ranking", "where", "many", "often", "much",
    ]
    private static let mediaWords: Set<String> = [
        "photo", "photos", "picture", "pictures", "image", "images", "video", "videos",
        "voice", "audio", "note", "notes", "sticker", "stickers", "link", "links", "url", "urls",
        "file", "files", "document", "documents", "pdf", "pdfs", "movie", "movies", "clip", "clips",
    ]
    private static let reactionWords: Set<String> = [
        "love", "loved", "laugh", "laughed", "like", "liked", "dislike", "disliked",
        "emphasize", "question", "react", "reacted", "reaction", "reactions", "tapback", "tapbacks",
        "heart", "haha", "thumbs", "up", "down",
    ]
    private static let temporalBodyWords: Set<String> = [
        "today", "yesterday", "tomorrow", "week", "weeks", "month", "months", "year", "years",
        "day", "days", "between", "through", "thru", "until", "since", "before", "after", "over",
        "during", "past", "previous", "recent", "recently", "january", "jan", "february", "feb",
        "march", "mar", "april", "apr", "may", "june", "jun", "july", "jul", "august", "aug",
        "september", "sep", "sept", "october", "oct", "november", "nov", "december", "dec",
        "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
    ]

    /// The CONNECTOR/UNIT subset of the temporal vocabulary — date-phrase
    /// residue ("over", "past", "week") that survives span-stripping but is
    /// never body signal. Month and day NAMES are deliberately absent: once
    /// the recognized date spans are stripped, a surviving "March" is
    /// genuine body text ("mentioned March last week" searches "march" —
    /// codex round-10 P2, 2026-12-11; the blanket set stays for the
    /// model-provided-args path, which has no span stripping).
    private static let temporalConnectorWords: Set<String> = [
        "today", "yesterday", "tomorrow", "week", "weeks", "month", "months", "year", "years",
        "day", "days", "between", "through", "thru", "until", "since", "before", "after", "over",
        "during", "past", "previous", "recent", "recently",
        // NO spelled numbers: the digits of a recognized span are stripped
        // WITH the span, so a surviving "ten" is body text ("mentioned ten
        // last week" counted the whole week — codex round-11 P2).
    ]

    private static func mediaType(in q: String) -> String? {
        if containsAnyWord(q, ["photo", "photos", "picture", "pictures"])
            || (containsAnyWord(q, ["image", "images"])
                && !containsAnyPhrase(q, ["image recognition", "image generation", "image model"])) {
            return "image"
        }
        if containsAnyWord(q, ["video", "videos", "movie", "movies", "clip", "clips"])
            && !containsAnyPhrase(q, ["video game", "video games", "video call", "video calls"]) {
            return "video"
        }
        if containsAnyPhrase(q, ["voice message", "voice messages", "voice note", "voice notes",
                                  "audio message", "audio messages", "audio clip", "audio clips"]) {
            return "audio"
        }
        if containsAnyWord(q, ["sticker", "stickers"]) { return "sticker" }
        if containsAnyWord(q, ["link", "links", "url", "urls"]) { return "link" }
        if containsAnyWord(q, ["file", "files", "document", "documents", "pdf", "pdfs"]) { return "file" }
        return nil
    }

    private static func reactionType(in q: String) -> String? {
        let explicitReaction = containsAnyWord(q, ["react", "reacted", "reaction", "reactions", "tapback", "tapbacks"])
        let messageObject = containsAnyWord(q, ["message", "messages", "text", "texts"])
            && !containsAnyWord(q, ["said", "say", "says", "mentioned", "mention"])
        if containsAnyPhrase(q, ["heart reacted", "heart reaction"])
            || (explicitReaction && containsAnyWord(q, ["love", "loved", "heart"]))
            || (messageObject && containsWord(q, "loved")) { return "love" }
        if containsAnyPhrase(q, ["haha react", "haha reaction"])
            || (explicitReaction && containsAnyWord(q, ["laugh", "laughed", "haha"]))
            || (messageObject && containsWord(q, "laughed")) { return "laugh" }
        if containsPhrase(q, "thumbs up")
            || (explicitReaction && containsAnyWord(q, ["like", "liked"]))
            || (messageObject && containsWord(q, "liked")) { return "like" }
        if containsPhrase(q, "thumbs down")
            || (explicitReaction && containsAnyWord(q, ["dislike", "disliked"]))
            || (messageObject && containsWord(q, "disliked")) { return "dislike" }
        return nil
    }

    /// Remove every RECOGNIZED date span from the query — the body-text
    /// extractor works on what remains, so date vocabulary ("on March 1st",
    /// "6/12/1999") stays out of the body query while a genuine body token
    /// that merely LOOKS date-ish survives ("how many messages mentioned
    /// 1st last week" must require the text "1st"; codex round-9 P2,
    /// 2026-12-11). The pattern list mirrors `dateArgument`'s recognizers:
    /// pairs strip before singles so "after A and before B" vanishes whole.
    static func strippedOfDateSpans(_ query: String, now: Date) -> String {
        let e = dateEndpointPattern
        let number = "(?:\\d+|one|two|three|four|five|six|seven|eight|nine|ten)"
        let patterns: [String] = [
            "(?i)\\ball\\s+time\\b",
            "(?i)\\bbetween\\s+(?:\(e))\\s+and\\s+(?:\(e))\\b",
            "(?i)\\b(?:since|after)\\s+(?:\(e))[\\s,;]+(?:(?:and|but)\\s+)?(?:before|until|through|thru|to)\\s+(?:\(e))\\b",
            "(?i)\\b(?:before|until|through|thru)\\s+(?:\(e))[\\s,;]+(?:(?:and|but)\\s+)?(?:since|after)\\s+(?:\(e))\\b",
            "(?i)\\b(?:\(e))\\s*(?:\\.\\.|to|through|thru|until|[-–—])\\s*(?:\(e))\\b",
            "(?i)\\b(?:since|after|before|until|on|in|during)\\s+(?:\(e))\\b",
            "(?i)\\b(?:about|around|maybe|approximately|roughly)?\\s*\(number)\\s+(?:day|week|month|year)s?\\s+(?:ago|back)\\b",
            "(?i)\\b(?:last|past|previous|recent)\\s+\(number)\\s+(?:day|week|month|year)s?\\b",
            "(?i)\\b(?:in|during)\\s+(?:19|20)\\d{2}\\b",
            "(?i)\\bnext\\s+(?:week|month|year)\\b",
            "(?i)\\b(?:today|yesterday|this\\s+week|last\\s+week|this\\s+month|last\\s+month|this\\s+year|last\\s+year|recently)\\b",
        ]
        var out = query
        for pattern in patterns {
            out = out.replacingOccurrences(
                of: pattern, with: " ", options: .regularExpression)
        }
        return out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func dateArgument(_ query: String, now: Date) -> String? {
        // "all time" is the IDENTITY under intersection, not an early
        // return: "on 2/31/2024 all time" dropped the recognized-invalid
        // date and ran unbounded (codex round-11 P2). It only names the
        // window when nothing else constrains.
        let wantsAllTime = containsPhrase(normalized(query), "all time")

        // EVERY recognized constraint applies, by INTERSECTION — "recently
        // in 1999" counted all of 1999, "in 1999 in the past 7 days" too,
        // and "on 6/12/1999 and on 6/13/1999" kept June 12 alone (codex
        // rounds 9–10, 2026-12-11). A single constraint keeps its original
        // serialization (vocabulary values, day-named ranges); multiple
        // constraints resolve and intersect into exact instants, and a
        // disjoint set is the EMPTY sentinel, never a dropped filter.
        let explicit = explicitDateWindowsWithSpans(in: query, now: now)
        var constraints = explicit.windows
        // Phrase constraints come from the REST of the query only — a
        // phrase inside a consumed span is part of THAT constraint
        // ("since last week" must stay open-ended, not intersect down to
        // the closed week its own endpoint names).
        let residual = residualQuery(query, removing: explicit.consumed)
        let q = normalized(residual)

        let named: [(String, String)] = [
            ("today", "today"), ("yesterday", "yesterday"),
            ("this week", "this_week"), ("last week", "last_week"),
            ("this month", "this_month"), ("last month", "last_month"),
        ]
        // EVERY named phrase constrains — the first-match rule silently
        // dropped the second of two coarse phrases (codex round-11 P2).
        // "today and yesterday" therefore intersects to EMPTY, same as any
        // other pair of disjoint recognized constraints.
        for (phrase, value) in named where containsPhrase(q, phrase) {
            constraints.append(value)
        }
        // Calendar-derived, NOT year arithmetic: `component(.year)` returns
        // the ERA year under a non-Gregorian user calendar — with Japanese
        // selected, "last year" serialized "5-01-01..5-12-31" and the
        // executor resolved Gregorian AD 5; Coptic dropped the final four
        // days of the year (codex round-6 P2, 2026-12-10). These derive the
        // period in the USER's calendar and serialize its Gregorian day
        // names (`isoDate` pins a Gregorian formatter — the canonical
        // `YYYY-MM-DD..` wire form is Gregorian by definition).
        if containsPhrase(q, "this year"),
           let r = DateParser.currentYear(now: now, calendar: Calendar.current) {
            constraints.append("\(isoDate(r.lowerBound))..\(isoDate(now))")
        }
        if containsPhrase(q, "last year"),
           let r = DateParser.previousYear(now: now, calendar: Calendar.current) {
            // The range's upper bound is the current year's EXCLUSIVE first
            // instant; 1 s before it is inside the previous year's final
            // civil day — the inclusive day name the canonical form wants.
            constraints.append("\(isoDate(r.lowerBound))..\(isoDate(r.upperBound.addingTimeInterval(-1)))")
        }
        // "recently" = rolling 30 days, same as the rule-based and
        // best-effort paths — the needle DROPPED it and counted/searched
        // all history (codex round-8 P2, 2026-12-10).
        if containsPhrase(q, "recently"),
           let lower = Calendar.current.date(byAdding: .day, value: -30, to: now) {
            constraints.append("\(isoInstant(lower))..\(isoInstant(now))")
        }

        // Center EVERY "N units ago" around its target — each one is a
        // recognized constraint, so "today and 90 days ago" intersects to
        // EMPTY instead of keeping today alone, and "3 weeks ago and
        // 3 years ago" no longer keeps just the first (codex round-12 P2;
        // the lone-ago fuzzy padding is unchanged).
        for match in allCaptures(agoShapePattern, in: residual) {
            guard let spanRange = Range(match.range, in: residual) else { continue }
            let span = String(residual[spanRange])
            // Honest arithmetic keeps the target in the PAST: a legitimate
            // centered upper is at most target + 3 civil days ≈ now + 2 days;
            // Calendar CLAMPED an Int.max-day subtraction to TOMORROW under
            // a Japanese calendar, landing the "window" in the future.
            if let window = NLAgent.extractCenteredWindow(fromQuery: span, now: now, padDays: 3),
               DateParser.gregorian(matching: Calendar.current)
                   .component(.era, from: window.upper) == 1,
               window.upper <= now.addingTimeInterval(270_000) {
                constraints.append("\(isoDate(window.lower))..\(isoDate(window.upper))")
            } else {
                // The "N units ago" SHAPE matched but the count is
                // unrepresentable (Calendar CLAMPS absurd subtractions into
                // BCE — or past NOW under some calendars — instead of
                // failing, and `isoDate` is era-less) — recognized,
                // therefore EMPTY, never a vanished constraint (codex
                // rounds 11–12 P1).
                constraints.append(unresolvableWindow(now: now))
            }
        }

        // Arbitrary rolling windows MUST be concrete ranges. `last_10d`, for
        // example, is not a PlanJSON.TimeWindow and used to silently resolve
        // to nil (all history). ALL of them: "last 30 days but last 0 days"
        // executed as the 30-day window alone (codex round-11 P2).
        constraints.append(contentsOf: rollingDateWindows(in: residual, now: now))

        // Bare "in <year>" fallback. The lookahead skips year RANGES
        // ("in 1999-2000", "in 1999 - 2000") the connected matcher owns —
        // firing here kept only the first year (codex round-10 P2).
        if let year = firstCapture(#"(?i)\b(?:in|during)\s+((?:19|20)\d{2})(?!\s*[-–—/]\s*\d)\b"#, in: residual),
           let value = Int(year) {
            constraints.append(yearRange(value))
        }
        constraints.append(contentsOf: nextCalendarWindows(in: q, now: now))

        var seen = Set<String>()
        constraints = constraints.filter { seen.insert($0).inserted }
        if constraints.isEmpty { return wantsAllTime ? "all_time" : nil }
        if constraints.count == 1 { return constraints[0] }
        return intersectionWindow(of: constraints, now: now)
    }

    private static func sinceDate(_ query: String, now: Date) -> String? {
        if let window = dateArgument(query, now: now), window.contains("..") {
            return window.components(separatedBy: "..").first
        }
        if let iso = firstCapture(#"(?i)\bsince\s+((?:19|20)\d{2}-\d{2}-\d{2})\b"#, in: query) { return iso }
        // GREGORIAN month names and year digits (era years under a
        // Japanese/Coptic user calendar — codex rounds 6–7); only the zone
        // tracks the user, via DateParser.dateFrom.
        let greg = DateParser.gregorian(matching: Calendar.current)
        let months = greg.monthSymbols
        let lower = normalized(query)
        for (index, month) in months.enumerated() {
            let monthLower = month.lowercased()
            guard lower.contains("since \(monthLower)") else { continue }
            let dayText = firstCapture("(?i)since\\s+\(monthLower)\\s+(\\d{1,2})", in: query)
            let day = Int(dayText ?? "1") ?? 1
            let year = DateParser.gregorianYear(of: now, calendar: Calendar.current)
            guard var date = DateParser.dateFrom(
                year: year, month: index + 1, day: day, calendar: Calendar.current) else { continue }
            if date > now,
               let previous = DateParser.dateFrom(
                   year: year - 1, month: index + 1, day: day, calendar: Calendar.current) {
                date = previous
            }
            return isoDate(date)
        }
        return nil
    }

    private struct DateBounds {
        let lower: Date
        let upper: Date
    }

    /// Parse explicit ranges (`May 1 to June 15`, ISO ranges, whole months),
    /// open boundaries (`since`, `after`, `before`, `until`), and single
    /// calendar dates. The output is always the executor's canonical
    /// `YYYY-MM-DD..YYYY-MM-DD` form.
    /// Internal bridge for other query surfaces (ScopedPersonQuery): the
    /// ONE parser for operator-bounded date expressions ("after X",
    /// "between A and B", "on March 1st") in free-form questions — the
    /// scoped parser used to grab the bare date out of "after 2024-03-29"
    /// and search March 29 ITSELF (codex round-8 P2, 2026-12-10).
    /// The FULL date recognizer (explicit + named + rolling + year +
    /// next), for surfaces that need a last-resort window — the scoped
    /// reader returned a nil window for "in 1999" and "in the past 7 days"
    /// (codex round-10 P2, 2026-12-11).
    static func recognizedDateWindow(in query: String, now: Date) -> String? {
        dateArgument(query, now: now)
    }

    /// Leave lone days to the scoped reader's supplied calendar.
    static func boundedDateWindow(in query: String, now: Date) -> String? {
        let all = explicitDateWindowsWithSpans(in: query, now: now, includeSingle: false).windows
        if all.isEmpty { return nil }
        if all.count == 1 { return all[0] }
        return intersectionWindow(of: all, now: now)
    }

    /// ALL non-overlapping explicit date expressions in the query, highest-
    /// priority matcher first. EVERY recognized constraint applies — "on
    /// 6/12/1999 and on 6/13/1999" used to keep June 12 alone and drop the
    /// (empty) intersection (codex round-10 P2, 2026-12-11). A matcher only
    /// claims text no earlier matcher consumed, preserving the round-5
    /// pair-before-connected ordering within a single query.
    private static func explicitDateWindowsWithSpans(
        in query: String, now: Date, includeSingle: Bool = true
    ) -> (windows: [String], consumed: [NSRange]) {
        let endpoint = dateEndpointPattern
        var consumed: [NSRange] = []
        var results: [String] = []
        func scan(_ pattern: String, groups: Int, _ handler: ([String]) -> String?) {
            for match in allCaptures(pattern, in: query) {
                guard match.groups.count >= groups else { continue }
                guard !consumed.contains(where: {
                    NSIntersectionRange($0, match.range).length > 0
                }) else { continue }
                guard let serialized = handler(match.groups) else { continue }
                consumed.append(match.range)
                results.append(serialized)
            }
        }

        let between = "(?i)\\bbetween\\s+(\(endpoint))\\s+and\\s+(\(endpoint))\\b"
        scan(between, groups: 2) { values in
            canonicalRange(from: values[0], through: values[1], now: now)
                ?? unresolvableWindow(now: now)
        }

        // `bounded` MUST run before `connected`: "after 2024-03-29 until
        // 2024-03-31" matches the generic `X until Y` shape too, and
        // letting `connected` consume it first dropped the `after`
        // semantics and INCLUDED March 29 (codex round-5 P2, 2026-12-10).
        // "through|thru|to" close the bounded pair too — without them the
        // generic matcher consumed "after A through B" and included A
        // (codex round-7 P2). BOTH clause orders are bounded pairs:
        // "before Y and after X" fell through to the standalone `after`
        // matcher, which reparsed HALF the constraint (codex round-7 P2).
        // `[\s,;]+` between the clauses: a comma reopened the half-reparse
        // ("before 2024-03-29, and after 2024-04-05" broadened — codex
        // round-8 P2). The reversed opener set matches the forward CLOSER
        // set ("through X and after Y" discarded its upper bound when the
        // reversed pattern knew only before|until).
        let bounded = "(?i)\\b(since|after)\\s+(\(endpoint))[\\s,;]+(?:(?:and|but)\\s+)?(before|until|through|thru|to)\\s+(\(endpoint))\\b"
        scan(bounded, groups: 4) { values in
            boundedWindow(lowerOp: values[0], lowerRaw: values[1],
                          upperOp: values[2], upperRaw: values[3], now: now)
        }
        let boundedReversed = "(?i)\\b(before|until|through|thru)\\s+(\(endpoint))[\\s,;]+(?:(?:and|but)\\s+)?(since|after)\\s+(\(endpoint))\\b"
        scan(boundedReversed, groups: 4) { values in
            boundedWindow(lowerOp: values[2], lowerRaw: values[3],
                          upperOp: values[0], upperRaw: values[1], now: now)
        }

        let connected = "(?i)\\b(\(endpoint))\\s*(?:\\.\\.|to|through|thru|until|[-–—])\\s*(\(endpoint))\\b"
        scan(connected, groups: 2) { values in
            canonicalRange(from: values[0], through: values[1], now: now)
                ?? unresolvableWindow(now: now)
        }

        let since = "(?i)\\b(since|after)\\s+(\(endpoint))\\b"
        scan(since, groups: 2) { values in
            let operation = values[0].lowercased()
            let raw = values[1]
            var preferredYear: Int? = explicitYear(in: raw)
            var bounds = endpointBounds(raw, now: now, preferredYear: preferredYear)
            if preferredYear == nil, let candidate = bounds, candidate.lower > now {
                preferredYear = DateParser.gregorianYear(of: now, calendar: Calendar.current) - 1
                bounds = endpointBounds(raw, now: now, preferredYear: preferredYear)
            }
            guard let bounds else { return unresolvableWindow(now: now) }
            // Day-interval end, not day-addition — see `boundedWindow`
            // (codex round-4 P2, Nuuk skipped-hour).
            let lower = operation == "after"
                ? (Calendar.current.dateInterval(of: .day, for: bounds.upper)?.end ?? bounds.upper)
                : bounds.lower
            return "\(isoDate(lower))..\(isoDate(now))"
        }

        let upperBoundary = "(?i)\\b(before|until)\\s+(\(endpoint))\\b"
        scan(upperBoundary, groups: 2) { values in
            guard let bounds = endpointBounds(values[1], now: now, preferredYear: nil) else {
                return unresolvableWindow(now: now)
            }
            // 1 s before the excluded day's first instant is always inside
            // the last included civil day — day-subtraction could land in a
            // DST gap and be advanced out of it (codex round-4 P2).
            let inclusive = values[0].lowercased() == "before"
                ? bounds.lower.addingTimeInterval(-1)
                : bounds.upper
            // Floor at year 1, NOT the 2001 reference epoch — "before
            // 1999" serialized "2001-01-01..1998-12-31", a reversed (empty)
            // range for a perfectly valid request (codex round-9 P2,
            // 2026-12-11).
            return "0001-01-01..\(isoDate(inclusive))"
        }

        guard includeSingle else { return (results, consumed) }
        let single = "(?i)\\b(?:on|in|during)\\s+(\(endpoint))\\b"
        scan(single, groups: 1) { values in
            guard let bounds = endpointBounds(values[0], now: now, preferredYear: nil) else {
                return unresolvableWindow(now: now)
            }
            return "\(isoDate(bounds.lower))..\(isoDate(bounds.upper))"
        }
        return (results, consumed)
    }

    /// `query` with the spans the explicit matchers consumed removed —
    /// phrase/rolling constraints must come from the REST of the query.
    /// "since last week" is ONE constraint; re-reading "last week" out of
    /// its own span intersected the open window down to the closed week.
    private static func residualQuery(_ query: String, removing spans: [NSRange]) -> String {
        guard !spans.isEmpty else { return query }
        let ns = query as NSString
        var keep = ""
        for index in 0..<ns.length {
            if spans.contains(where: { NSLocationInRange(index, $0) }) {
                if !keep.hasSuffix(" ") { keep.append(" ") }
            } else {
                keep.append(Character(UnicodeScalar(ns.character(at: index)) ?? " "))
            }
        }
        return keep
    }

    /// Intersection of resolved constraints, serialized as exact instants —
    /// or the EMPTY sentinel when they don't overlap.
    private static func intersectionWindow(of constraints: [String], now: Date) -> String {
        var lo = Date.distantPast
        var hi = Date.distantFuture
        for constraint in constraints {
            guard let r = NLAgent.resolveDateArg(
                ["in": .string(constraint)], now: now) else { continue }
            lo = max(lo, r.lowerBound)
            hi = min(hi, r.upperBound)
        }
        guard lo < hi, lo > Date.distantPast || hi < Date.distantFuture else {
            return unresolvableWindow(now: now)
        }
        return "\(isoInstant(lo))..\(isoInstant(hi))"
    }

    /// Shared body for BOTH clause orders of a bounded pair. Returns
    /// UNCONDITIONALLY once the shape matched — a contradictory pair
    /// serializes REVERSED (→ EMPTY at execution, codex round-5 P2) and an
    /// unresolvable endpoint becomes `unresolvableWindow` (codex round-7
    /// P2: "after 2024-03-01 and before Sept 1st" used to discard JUST the
    /// upper bound).
    private static func boundedWindow(
        lowerOp: String, lowerRaw: String,
        upperOp: String, upperRaw: String, now: Date
    ) -> String {
        guard let bounds = canonicalBounds(from: lowerRaw, through: upperRaw, now: now) else {
            return unresolvableWindow(now: now)
        }
        let cal = Calendar.current
        let lowerEndpoint = endpointBounds(
            lowerRaw, now: now,
            preferredYear: DateParser.gregorianYear(of: bounds.lower, calendar: cal))
        let upperEndpoint = endpointBounds(
            upperRaw, now: now,
            preferredYear: DateParser.gregorianYear(of: bounds.upper, calendar: cal))
        // "after X" starts the day AFTER X's final included day: take
        // that day's `dateInterval.end` (the next day's genuine first
        // instant). Day-ADDITION on the 23:59:59 reference lands inside
        // a DST-skipped hour and Foundation advances PAST the next day —
        // "after 2024-03-29" skipped March 30 entirely in America/Nuuk
        // (codex round-4 P2, 2026-12-08). "before Y" mirrors with the
        // instant 1 s before Y's first instant — always inside the last
        // included civil day, no calendar arithmetic to go wrong.
        // "until/through/thru/to Y" keep Y's whole final day.
        let lowerRef = lowerEndpoint?.upper ?? bounds.lower
        let lower = lowerOp.lowercased() == "after"
            ? (cal.dateInterval(of: .day, for: lowerRef)?.end ?? lowerRef)
            : bounds.lower
        let upper = upperOp.lowercased() == "before"
            ? (upperEndpoint?.lower ?? bounds.upper).addingTimeInterval(-1)
            : bounds.upper
        return "\(isoDate(lower))..\(isoDate(upper))"
    }

    /// The keyword query saved for the "See all in keyword search"
    /// escalation, built from the RESOLVED tool arguments: the call's
    /// `query` (when present) plus scope operators (`with:`/`chat:`/
    /// `from:` — a `read_conversation` escalation used the whole user
    /// question as free text and lost the Sam scope; codex round-8 P2)
    /// plus operators reproducing the date window (the bare query searched
    /// ALL history for "how many photos last week"; codex round-7 P2).
    /// Falls back to the user's own words only when the args carry nothing.
    /// The exact chat ROWIDs a `with:`-scoped read resolves to — the
    /// escalation reproduces THAT scope, not a name substring (codex
    /// round-10 P2, 2026-12-11).
    static func resolvedChatRowIDs(
        for args: [String: NLToolArg], tools: NLAgentTools
    ) async -> [Int64]? {
        guard let with = args["with"]?.asString, !with.isEmpty,
              args["chat"]?.asString == nil else { return nil }
        guard let chat = try? await tools.resolveScopedPersonChat(named: with),
              !chat.chatRowIDs.isEmpty else { return nil }
        return chat.chatRowIDs
    }

    static func seeAllKeywordQuery(
        args: [String: NLToolArg], userQuery: String, now: Date,
        chatRowIDs: [Int64]? = nil
    ) -> String {
        var parts: [String] = []
        let base = args["query"]?.asString?
            .trimmingCharacters(in: .whitespaces) ?? ""
        if !base.isEmpty { parts.append(base) }
        func quoted(_ value: String) -> String {
            value.contains(where: { $0.isWhitespace }) ? "\"\(value)\"" : value
        }
        if let chatRowIDs, !chatRowIDs.isEmpty {
            // EXACT scope: the chat ROWIDs `readMessages` actually resolved.
            // The name forms are substring matches — `in:"Sam"` also
            // selected a group named "Sam reunion" through display_name
            // LIKE (codex round-10 P2, 2026-12-11).
            parts.append("chatid:\(chatRowIDs.map(String.init).joined(separator: ","))")
        } else if let with = args["with"]?.asString, !with.isEmpty,
                  !base.contains("with:"), !base.contains("in:") {
            // `in:` (the 1:1 conversation), NOT `with:` (the person across
            // ALL chats): a read_conversation escalation resolved the
            // direct chat's row IDs, but `with:Sam` also selected Sam's
            // group chats — broader than what the Ask answer read (codex
            // round-9 P2, 2026-12-11).
            parts.append("in:\(quoted(with))")
        }
        if let chat = args["chat"]?.asString, !chat.isEmpty,
           !base.contains("chat:"), !base.contains("in:") {
            parts.append("chat:\(quoted(chat))")
        }
        if let from = args["from"]?.asString, !from.isEmpty, !base.contains("from:") {
            parts.append("from:\(quoted(from))")
        }
        if let inArg = args["in"]?.asString,
           inArg.lowercased() != "all_time",
           let range = NLAgent.resolveDateArg(["in": .string(inArg)], now: now),
           let ops = DateParser.keywordDateOperators(reproducing: range) {
            parts.append(ops)
        }
        return parts.isEmpty ? userQuery : parts.joined(separator: " ")
    }

    /// A recognized date expression whose endpoints could not be resolved
    /// must reach execution as an EMPTY window — never fall through for a
    /// later matcher to reparse half of it, and never silently vanish into
    /// an unfiltered query (codex round-7 P2). Today's day name paired
    /// with yesterday's resolves to [today 00:00, today 00:00): zero rows
    /// on every engine (half-open convention).
    /// The "N units ago" shape `NLAgent.extractCenteredWindow` recognizes —
    /// used to tell "didn't match" from "matched but unrepresentable".
    static let agoShapePattern =
        #"(?i)(?:about|around|maybe|approximately|roughly)?\s*(\d+|one|two|three|four|five|six|seven|eight|nine|ten)\s+(day|week|month|year)s?\s+(?:ago|back)"#

    private static func unresolvableWindow(now: Date) -> String {
        let dayStart = Calendar.current.dateInterval(of: .day, for: now)?.start ?? now
        return "\(isoDate(now))..\(isoDate(dayStart.addingTimeInterval(-1)))"
    }

    private static var dateEndpointPattern: String {
        let month = "(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)"
        // Date-SHAPED garbage must be CONSUMED (recognized → EMPTY), not
        // decay to a narrower reading: "2024-123-01" fell through to the
        // bare-year alternative and "before 2024-123-01" meant everything
        // before 2024; "6/12/202" decayed to the yearless form (codex
        // rounds 10–11). Month/day take 1–4 digits; validation rejects.
        let iso = "(?:19|20)\\d{2}-{1,2}\\d{1,6}-{1,2}\\d{1,6}"
        let us = "\\d{1,2}/\\d{1,2}(?:/\\d{1,6})?(?![\\d/])"
        let namedDay = "\(month)\\s+\\d{1,2}(?:st|nd|rd|th)?(?:,?\\s+(?:19|20)\\d{2})?"
        let namedMonth = "\(month)(?:\\s+(?:19|20)\\d{2})?"
        let relative = "(?:today|yesterday|this\\s+week|last\\s+week|this\\s+month|last\\s+month|this\\s+year|last\\s+year)"
        // Bare year: refuse ANY "-digits" continuation except an exact
        // 4-digit year (the connected range "1999-2000") — "\\d{1,2}" let
        // "2024-123-01" decay to the bare year (codex round-11 P2).
        let bareYear = "(?:19|20)\\d{2}(?!\\d)(?!/)(?!-(?!(?:19|20)\\d{2}(?!\\d)(?!-\\d))\\d)"
        return "(?:\(iso)|\(us)|\(namedDay)|\(namedMonth)|\(bareYear)|\(relative))"
    }

    private static func canonicalRange(from lowerRaw: String, through upperRaw: String, now: Date) -> String? {
        guard let bounds = canonicalBounds(from: lowerRaw, through: upperRaw, now: now) else { return nil }
        return "\(isoDate(bounds.lower))..\(isoDate(bounds.upper))"
    }

    private static func canonicalBounds(from lowerRaw: String, through upperRaw: String, now: Date) -> DateBounds? {
        let cal = Calendar.current
        let currentYear = DateParser.gregorianYear(of: now, calendar: cal)
        let lowerExplicitYear = explicitYear(in: lowerRaw)
        let upperExplicitYear = explicitYear(in: upperRaw)
        var lowerYear = lowerExplicitYear ?? upperExplicitYear
        var upperYear = upperExplicitYear ?? lowerExplicitYear
        var lower = endpointBounds(lowerRaw, now: now, preferredYear: lowerYear)
        var upper = endpointBounds(upperRaw, now: now, preferredYear: upperYear)

        if let lo = lower, let hi = upper, lo.lower > hi.upper {
            if lowerExplicitYear != nil, upperExplicitYear != nil {
                // BOTH years are the user's own words — a reversed pair is
                // a CONTRADICTION, not a year-inference problem. Don't
                // rewrite either endpoint; carry the reversal through.
            } else if lowerExplicitYear != nil {
                upperYear = (lowerExplicitYear ?? currentYear) + 1
                upper = endpointBounds(upperRaw, now: now, preferredYear: upperYear)
            } else {
                lowerYear = (upperExplicitYear ?? currentYear) - 1
                lower = endpointBounds(lowerRaw, now: now, preferredYear: lowerYear)
            }
        }
        guard let lower, let upper else { return nil }
        // Reversed bounds are returned AS-IS: every caller serializes them
        // into the canonical `lo..hi` form, and `resolveDateArg` maps a
        // reversed range to the EMPTY [x, x) at execution. Returning nil
        // here let the standalone `after` matcher reparse HALF of
        // "after 2024-04-05 and before 2024-03-29" and BROADEN the search,
        // and dropped "between 2024-04-05 and 2024-03-29" entirely (codex
        // round-6 P2, 2026-12-10).
        return DateBounds(lower: lower.lower, upper: upper.upper)
    }

    private static func endpointBounds(_ raw: String, now: Date, preferredYear: Int?) -> DateBounds? {
        let cal = Calendar.current
        var cleaned = raw
            .replacingOccurrences(of: ",", with: " ")
            // NOTE: single-escaped metacharacters — this is ALREADY a raw
            // string, so `\\d` would be a literal backslash in the pattern
            // and "March 1st" silently resolved to nil (codex round-6 P2,
            // 2026-12-10).
            .replacingOccurrences(of: #"(?i)(\d)(st|nd|rd|th)\b"#, with: "$1", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let endpointWords = words(cleaned)

        // Users commonly omit the year in compact ranges (`5/1 to 6/15`).
        // DateParser intentionally requires a year for US dates, so supply
        // the range-resolved year here before delegating to it.
        if let values = captures(#"^(\d{1,2})/(\d{1,2})(?:/(\d{4}|\d{2}))?$"#, in: cleaned),
           values.count >= 2 {
            let explicit: Int? = values.count == 3 ? Int(values[2]).map { value in
                values[2].count == 2 ? (value >= 70 ? 1900 + value : 2000 + value) : value
            } : nil
            let year = explicit ?? preferredYear ?? DateParser.gregorianYear(of: now, calendar: cal)
            if case .range(let parsed)? = DateParser.parse("\(values[0])/\(values[1])/\(year)", now: now) {
                let end = cal.date(byAdding: .second, value: -1, to: parsed.upperBound) ?? parsed.upperBound
                return DateBounds(lower: parsed.lowerBound, upper: end)
            }
        } else if cleaned.range(of: #"^\d{1,2}/\d{1,2}/\d+$"#, options: .regularExpression) != nil {
            // Slash form with a MALFORMED year ("6/12/202") — recognized,
            // unresolvable. Falling through let lenient parsing reinterpret
            // it (codex round-11 P2).
            return nil
        }

        // A bare month means the whole calendar month, choosing the most
        // recent occurrence when no year is supplied.
        if let first = endpointWords.first, let month = DateParser.monthIndex(first),
           endpointWords.count == 1
            || (endpointWords.count == 2 && Int(endpointWords[1]).map({ $0 >= 1900 && $0 <= 2200 }) == true) {
            var year = preferredYear
                ?? endpointWords.dropFirst().first.flatMap(Int.init)
                ?? DateParser.gregorianYear(of: now, calendar: cal)
            // Month NAMES are Gregorian months — compose and step in
            // Gregorian (user's zone), NOT the user's calendar system:
            // "June 2025" became an era-year month under Japanese/Coptic
            // (codex round-7 P1). `dateFrom` pins Gregorian internally.
            let greg = DateParser.gregorian(matching: cal)
            guard var start = DateParser.dateFrom(year: year, month: month, day: 1, calendar: cal) else { return nil }
            if preferredYear == nil, endpointWords.count == 1, start > now {
                year -= 1
                guard let adjusted = DateParser.dateFrom(year: year, month: month, day: 1, calendar: cal) else { return nil }
                start = adjusted
            }
            guard let next = greg.date(byAdding: .month, value: 1, to: start),
                  let end = greg.date(byAdding: .day, value: -1, to: next) else { return nil }
            return DateBounds(lower: start, upper: end)
        }

        if explicitYear(in: cleaned) == nil, let preferredYear,
           endpointWords.first.flatMap(DateParser.monthIndex) != nil {
            cleaned += " \(preferredYear)"
        }
        guard case .range(let parsed)? = DateParser.parse(cleaned, now: now) else { return nil }
        // DateParser ranges use an exclusive-looking next-boundary instant;
        // convert it to the final included calendar day before serializing.
        let end = cal.date(byAdding: .second, value: -1, to: parsed.upperBound) ?? parsed.upperBound
        return DateBounds(lower: parsed.lowerBound, upper: end)
    }

    /// EVERY rolling window in the query — each one is an independent
    /// recognized constraint (codex round-11 P2).
    private static func rollingDateWindows(in query: String, now: Date) -> [String] {
        let pattern = #"(?i)\b(?:last|past|previous|recent)\s+(\d+|one|two|three|four|five|six|seven|eight|nine|ten)\s+(day|week|month|year)s?\b"#
        return allCaptures(pattern, in: query).compactMap { match in
            guard match.groups.count == 2 else { return nil }
            return rollingWindow(amountRaw: match.groups[0], unitRaw: match.groups[1], now: now)
        }
    }

    private static func rollingWindow(amountRaw: String, unitRaw: String, now: Date) -> String? {
        let values = [amountRaw, unitRaw]
        let amount = Int(values[0].lowercased()) ?? RuleBasedQueryBuilder.wordToInt(values[0].lowercased())
        guard let amount, amount > 0 else {
            // The rolling SHAPE matched but the count is unusable ("last 0
            // days") — a recognized constraint resolves EMPTY, it doesn't
            // vanish into an unfiltered search (codex round-10 P2).
            return unresolvableWindow(now: now)
        }
        let component: Calendar.Component
        switch values[1].lowercased() {
        case "day": component = .day
        case "week": component = .weekOfYear
        case "month": component = .month
        case "year": component = .year
        default: return nil
        }
        guard let lower = Calendar.current.date(byAdding: component, value: -amount, to: now) else {
            // Unrepresentable lookback ("last 99999999999 days") — same
            // doctrine: recognized, EMPTY.
            return unresolvableWindow(now: now)
        }
        // A lookback reaching before 1 AD cannot be era-encoded on the
        // wire: "past 4050 years" serialized its BCE bound era-less as
        // 2025 AD and executed as a ONE-YEAR window (codex round-11 P2).
        // Clamp the serialized lower to the year-1 floor — no message
        // predates it, so the window the user meant is preserved exactly.
        if DateParser.gregorian(matching: Calendar.current).component(.era, from: lower) == 0 {
            return "0001-01-01..\(isoInstant(now))"
        }
        // ROLLING windows are exact instants, not civil days: day-naming
        // widened "past 7 days" at 12:30 to include the whole morning of
        // day −7, while the equivalent `last_7d` vocabulary starts at
        // 12:30 sharp (codex round-7 P2, 2026-12-10). The wire format
        // passes full ISO-8601 timestamps straight through to exact
        // instants (`resolveBound` → `parseISODate`), upper EXCLUSIVE.
        return "\(isoInstant(lower))..\(isoInstant(now))"
    }

    /// Full ISO-8601 UTC instant for ROLLING windows — see
    /// `rollingDateWindow`. Calendar-free: an instant is an instant.
    /// `DateParser.instantName` carries fractional seconds at full wire
    /// precision — millisecond truncation moved a µs bound (codex round-9
    /// P2, 2026-12-11).
    private static func isoInstant(_ date: Date) -> String {
        DateParser.instantName(date)
    }

    private static func nextCalendarWindows(in q: String, now: Date) -> [String] {
        let cal = Calendar.current
        // EVERY matched next-period constrains — the first-match rule kept
        // next week alone out of "next week and next year" even when their
        // intersection is empty (codex round-12 P2).
        let phrases: [(String, Calendar.Component)] = [
            ("next week", .weekOfYear), ("next month", .month), ("next year", .year),
        ]
        var windows: [String] = []
        for (phrase, component) in phrases where containsPhrase(q, phrase) {
            // ONE derivation: `DateParser.nextPeriod` tiles with
            // `currentPeriod` by construction — gap-proof anchors (Nuuk,
            // codex round-5), a tiling exclusive upper from the following
            // period's resolved start (Apia skipped civil day, codex
            // round-6 P3), and the forward walk past Foundation's stale
            // preceding interval (Apia Friday-start weeks, codex round-7
            // P3). 1 s before the exclusive upper is inside the period's
            // final civil day — the inclusive day name the canonical form
            // wants.
            guard let next = DateParser.nextPeriod(
                of: component, now: now, calendar: cal) else { continue }
            windows.append("\(isoDate(next.lowerBound))..\(isoDate(next.upperBound.addingTimeInterval(-1)))")
        }
        return windows
    }

    private static func explicitYear(in raw: String) -> Int? {
        if let four = firstCapture(#"\b((?:19|20)\d{2})\b"#, in: raw).flatMap(Int.init) { return four }
        // US dates carry 2-digit years the endpoint parser understands
        // ("12/20/21"); failing to see them here fed the wrong preferred
        // year to the OTHER endpoint ("between 12/20/21 and 1/5" resolved
        // the upper to 2024, not 2022 — codex round-7 P2, 2026-12-10).
        if let two = firstCapture(#"\b\d{1,2}/\d{1,2}/(\d{2})\b"#, in: raw).flatMap(Int.init) {
            return two >= 70 ? 1900 + two : 2000 + two
        }
        return nil
    }

    private static func chatName(in query: String) -> String? {
        let patterns = [
            #"(?i)\bin\s+(?:the\s+)?(.+?)\s+(?:group\s+chat|group|chat)\b"#,
            #"(?i)\bfrom\s+(?:the\s+)?(.+?)\s+(?:group\s+chat|group|chat)\b"#,
        ]
        for pattern in patterns {
            if let capture = firstCapture(pattern, in: query) {
                let trimmed = capture.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && !["my most active", "my biggest", "a"].contains(normalized(trimmed)) {
                    return trimmed
                }
            }
        }
        return nil
    }

    private static func contactSearchName(in query: String) -> String? {
        let patterns = [
            #"(?i)\b(?:named|called)\s+([\p{L}\p{N} .'-]+?)(?:\s+in\s+(?:my\s+)?contacts|\s*$)"#,
            #"(?i)\bdoes\s+([\p{L}\p{N} .'-]+?)\s+exist\s+in\s+(?:my\s+)?address\s+book\b"#,
            #"(?i)\bfind\s+([\p{L}\p{N} .'-]+?)\s+in\s+(?:my\s+)?(?:contacts|address\s+book)\b"#,
        ]
        for pattern in patterns {
            if let value = firstCapture(pattern, in: query)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty { return value }
        }
        return nil
    }

    private static func indicatesSentByUser(_ q: String) -> Bool {
        containsAnyPhrase(q, ["i sent", "have i sent", "did i send", "did i say", "i said",
                               "my sent", "my messages to", "my message to", "my texts to", "my text to",
                               "from me", "i wrote to", "i shared", "i forwarded", "i apologize", "i apologised"])
    }

    private static let countableMessageWords = [
        "message", "messages", "text", "texts", "time", "times", "photo", "photos",
        "picture", "pictures", "image", "images", "video", "videos", "link", "links",
        "file", "files", "document", "documents", "pdf", "pdfs", "sticker", "stickers",
        "tapback", "tapbacks", "reaction", "reactions", "voice", "audio", "note", "notes",
    ]

    private static func isExplicitTopContactsIntent(_ q: String) -> Bool {
        if containsAnyPhrase(q, [
            "top contact", "top contacts", "top people", "text the most", "text most",
            "texted the most", "message the most", "message most", "messaged the most",
            "most active person", "most texted person", "most texted people",
            "most messaged person", "most messaged people",
        ]) { return true }
        let contactNoun = containsAnyWord(q, ["contact", "contacts", "person", "people", "who"])
        let ranking = containsAnyWord(q, ["top", "rank", "ranking"])
        let messageVerb = containsAnyWord(q, ["text", "texted", "message", "messaged"])
        return contactNoun && (ranking || (containsWord(q, "most") && messageVerb))
    }

    private static func isExplicitTopGroupsIntent(_ q: String) -> Bool {
        let groupScope = containsAnyPhrase(q, ["group chat", "group chats"])
            || containsWord(q, "groups")
        guard groupScope else { return false }
        return containsAnyPhrase(q, ["most active", "biggest", "use the most", "text the most",
                                      "message the most"])
            || containsAnyWord(q, ["top", "rank", "ranking"])
    }

    private static func isExplicitConversationReadIntent(_ q: String) -> Bool {
        if containsAnyPhrase(q, [
            "catch me up", "our conversation", "my conversation", "were we talking",
            "what's going on with", "what is going on with", "recap of my chat",
            "recap my chat", "recap our chat", "summarize my", "summarize our",
            "summarise my", "summarise our",
        ]) { return true }
        return containsAnyPhrase(q, ["what were", "what did"])
            && containsAnyWord(q, ["talk", "talking"])
    }

    private static func isExplicitCountIntent(_ q: String) -> Bool {
        if containsPhrase(q, "how much did i text") { return true }
        let countLead = containsAnyPhrase(q, ["how many", "how often", "number of"])
        guard countLead else { return false }
        if containsAnyWord(q, countableMessageWords) { return true }
        // Natural shorthand such as “how many did they send me?” still
        // clearly asks for a message count even though the noun is omitted.
        return q.range(
            of: #"\bhow many\b.+\b(?:send|sent|text|texted|message|messaged)\b"#,
            options: .regularExpression
        ) != nil
    }

    private static func isExplicitFriendsIntent(_ q: String) -> Bool {
        containsAnyPhrase(q, [
            "friends i made", "friend i made", "new friends i made", "new friend i made",
            "who did i meet", "people i met", "who are my new friends", "who is my new friend",
        ])
    }

    private static func isExplicitPlansIntent(_ q: String) -> Bool {
        containsAnyPhrase(q, [
            "what plans did i make", "which plans did i make", "what plans have i made",
            "which plans have i made", "what are my plans", "which are my plans",
            "what do i have planned", "what did i agree", "what have i agreed",
            "which commitments did i agree", "what commitments did i agree",
            "which commitments did i make", "what commitments did i make",
            "my commitments", "plans i made", "commitments i made",
        ])
    }

    private static func indicatesSentByPerson(_ q: String, person: String) -> Bool {
        let p = normalized(person).split(separator: " ").first.map(String.init) ?? normalized(person)
        return containsAnyPhrase(q, ["\(p) sent", "\(p) said", "\(p) say", "\(p) mentioned",
                                      "\(p) shared", "\(p) forwarded", "from \(p)", "by \(p)", "sent by \(p)"])
    }

    private static func explicitLimit(in q: String) -> Int? {
        let words = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "ten": 10]
        for (word, value) in words where q.contains("top \(word)") { return value }
        for (word, value) in words where containsPhrase(q, "\(word) most") { return value }
        if let capture = firstCapture(#"(?i)\btop\s+(\d{1,2})\b"#, in: q) { return Int(capture) }
        if let capture = firstCapture(#"(?i)\b(\d{1,2})\s+most\b"#, in: q) { return Int(capture) }
        return nil
    }

    private static func groundedString(_ arg: NLToolArg?, in query: String) -> String? {
        guard let value = arg?.asString?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return containsPhrase(query, value) ? value : nil
    }

    /// ONLY for an explicit user-typed year ("in 2023") — that literal is a
    /// Gregorian year by definition. Relative phrases ("this year", "last
    /// year") must derive the period in the user's calendar instead (see
    /// `dateArgument`); `Calendar.current.component(.year)` is an ERA year
    /// under non-Gregorian calendars (codex round-6 P2, 2026-12-10).
    private static func yearRange(_ year: Int) -> String { "\(year)-01-01..\(year)-12-31" }
    private static func startOfCurrentYear(_ date: Date) -> String {
        guard let r = DateParser.currentYear(now: date, calendar: Calendar.current) else {
            return isoDate(date)
        }
        return isoDate(r.lowerBound)
    }
    private static func isoDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        // The canonical `YYYY-MM-DD` wire form is GREGORIAN: the executor
        // parses it as Gregorian digits. Formatting with `.current` wrote
        // era years under a Japanese/Coptic user calendar (codex round-6
        // P2, 2026-12-10). Only the TIME ZONE tracks the user — taken from
        // `Calendar.current` (NOT `TimeZone.current`, which a process can
        // cache past an `NSTimeZone.default` change and desynchronize from
        // the calendar lookups that produced `date`).
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = Calendar.current.timeZone
        formatter.calendar = cal
        formatter.timeZone = cal.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
    private static func normalized(_ string: String) -> String {
        string.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
    private static func words(_ string: String) -> [String] {
        normalized(string)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }
    private static func containsWord(_ haystack: String, _ needle: String) -> Bool {
        let target = words(needle)
        return target.count == 1 && words(haystack).contains(target[0])
    }
    private static func containsAnyWord(_ haystack: String, _ needles: [String]) -> Bool {
        let haystackWords = Set(words(haystack))
        return needles.contains { needle in
            let candidate = words(needle)
            return candidate.count == 1 && haystackWords.contains(candidate[0])
        }
    }
    private static func containsPhrase(_ haystack: String, _ needle: String) -> Bool {
        let haystackWords = words(haystack)
        let needleWords = words(needle)
        guard !needleWords.isEmpty, needleWords.count <= haystackWords.count else { return false }
        if needleWords.count == 1 { return haystackWords.contains(needleWords[0]) }
        for start in 0...(haystackWords.count - needleWords.count) {
            if Array(haystackWords[start..<(start + needleWords.count)]) == needleWords { return true }
        }
        return false
    }
    private static func containsAnyPhrase(_ haystack: String, _ needles: [String]) -> Bool {
        needles.contains { containsPhrase(haystack, $0) }
    }
    private static func looksDateLike(_ value: String) -> Bool {
        // Numeric date shapes AND bare ordinals: "on March 1st" put "1st"
        // into the body query (the month word is temporal vocabulary but
        // the ordinal day survived), so counts and the keyword escalation
        // required "1st" as message text (codex round-8 P2, 2026-12-10).
        value.range(of: #"^(?:\d{1,4}(?:[-/]\d{1,2}){1,2}|\d{1,2}(?:st|nd|rd|th)|(?:19|20)\d{2})$"#,
                    options: [.regularExpression, .caseInsensitive]) != nil
    }
    private static func firstCapture(_ pattern: String, in input: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: input) else { return nil }
        return String(input[range])
    }
    private static func captures(_ pattern: String, in input: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)),
              match.numberOfRanges > 1 else { return nil }
        var values: [String] = []
        for index in 1..<match.numberOfRanges {
            guard match.range(at: index).location != NSNotFound,
                  let range = Range(match.range(at: index), in: input) else { continue }
            values.append(String(input[range]))
        }
        return values
    }

    /// EVERY match of `pattern`, with its full span (for overlap
    /// bookkeeping) and its present capture groups — `explicitDateWindows`
    /// collects all independent date expressions (codex round-10 P2).
    private static func allCaptures(
        _ pattern: String, in input: String
    ) -> [(range: NSRange, groups: [String])] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let full = NSRange(input.startIndex..., in: input)
        return regex.matches(in: input, range: full).map { match in
            var values: [String] = []
            for index in 1..<match.numberOfRanges {
                guard match.range(at: index).location != NSNotFound,
                      let range = Range(match.range(at: index), in: input) else { continue }
                values.append(String(input[range]))
            }
            return (match.range, values)
        }
    }
    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}

public extension NLAgent {
    func answerWithNeedle(
        userQuery: String,
        now: Date = Date(),
        maxCandidates: Int = 50
    ) async -> NLQueryResult {
        let started = Date()
        var trace: [NLTraceStep] = []
        let contacts = await tools.availableContactNames()

        var modelRoute: NeedleRoutingResult?
        var runtimeFailed = false
        if let router = runtime as? any NeedleRoutingRuntime {
            do {
                modelRoute = try await router.route(userQuery: userQuery, now: now)
            } catch {
                runtimeFailed = true
                needleAgentLogger.error("Needle2 route failed: \(String(describing: error), privacy: .public)")
            }
        } else {
            runtimeFailed = true
        }

        let validated = NeedleCallValidator.validate(
            model: modelRoute,
            query: userQuery,
            contactNames: contacts,
            now: now
        )
        let routeLabel: String
        if runtimeFailed {
            routeLabel = "Needle2 unavailable — used validated local routing"
        } else if let modelTool = validated.modelTool, modelTool != validated.call.tool {
            routeLabel = "Needle2 → \(validated.call.tool) · route corrected"
        } else if validated.repaired {
            routeLabel = "Needle2 → \(validated.call.tool) · filters validated"
        } else {
            routeLabel = "Needle2 → \(validated.call.tool)"
        }
        trace.append(NLTraceStep(
            phase: .planning,
            label: routeLabel,
            status: runtimeFailed ? .failed : .complete,
            duration: Date().timeIntervalSince(started)
        ))

        if validated.call.tool == "search_contacts" {
            let needle = validated.call.args["name"]?.asString?.lowercased() ?? ""
            let limit = validated.call.args["limit"]?.asInt ?? 20
            let matches = contacts.filter { needle.isEmpty || $0.lowercased().contains(needle) }.prefix(limit)
            let explanation = matches.isEmpty
                ? "No contacts matched \"\(validated.call.args["name"]?.asString ?? userQuery)\"."
                : "Matching contacts:\n" + matches.map { "• \($0)" }.joined(separator: "\n")
            trace.append(NLTraceStep(
                phase: .searching,
                label: "Contact database → \(matches.count) match\(matches.count == 1 ? "" : "es")",
                status: .complete,
                duration: Date().timeIntervalSince(started)
            ))
            return NLQueryResult(
                hero: nil,
                candidates: [],
                trace: trace,
                plan: nil,
                fallbackQuery: userQuery,
                explanation: explanation,
                degradedToFallback: runtimeFailed
            )
        }

        // Concepts such as "argument" are inferred from an exchange's tone;
        // literal keyword search is the wrong retrieval primitive. Needle
        // still owns the typed route/person/date call, then this lightweight
        // local layer broadens recall, ranks conflict evidence, and loads the
        // surrounding messages. It is deliberately profile-gated so ordinary
        // topics continue through the exact database function below.
        if let request = ConversationalConceptRetrieval.request(
            for: userQuery,
            call: validated.call
        ) {
            let retrievalStarted = Date()
            if let outcome = await retrieveConversationalConcept(
                request,
                now: now,
                maxCandidates: maxCandidates
            ) {
                if !outcome.candidates.isEmpty {
                    trace.append(NLTraceStep(
                        phase: .searching,
                        label: "Conflict retrieval → \(outcome.windowCount) qualifying conversation windows in \(outcome.scopeLabel)",
                        status: outcome.failed ? .failed : .complete,
                        duration: Date().timeIntervalSince(retrievalStarted)
                    ))
                    trace.append(NLTraceStep(
                        phase: .ranking,
                        label: "Ranked \(outcome.anchorCount) likely moment\(outcome.anchorCount == 1 ? "" : "s") and loaded surrounding messages",
                        status: .complete,
                        duration: Date().timeIntervalSince(retrievalStarted)
                    ))
                    trace.append(NLTraceStep(
                        phase: .answering,
                        label: "Returned database evidence directly",
                        status: .complete,
                        duration: Date().timeIntervalSince(started)
                    ))
                    return NLQueryResult(
                        hero: outcome.candidates.first,
                        candidates: outcome.candidates,
                        trace: trace,
                        plan: nil,
                        fallbackQuery: outcome.fallbackQuery,
                        explanation: nil,
                        degradedToFallback: runtimeFailed || outcome.failed,
                        exchanges: outcome.exchanges
                    )
                }
            }
        }

        // Every other conceptual message query uses the generic hybrid
        // retriever. Exact typed filters are resolved above and remain
        // authoritative; only corpus recall/ranking is semantic. Explicit
        // attachment and Tapback requests stay on their exact SQL functions.
        if validated.call.tool == "search_messages",
           validated.call.args["retrieval"]?.asString == "hybrid",
           validated.call.args["type"] == nil,
           validated.call.args["reaction"] == nil,
           let semanticQuery = validated.call.args["query"]?.asString,
           !semanticQuery.isEmpty {
            let retrievalStarted = Date()
            let request = HybridMessageRetrievalRequest(
                semanticQuery: semanticQuery,
                withPerson: validated.call.args["with"]?.asString,
                fromSender: validated.call.args["from"]?.asString,
                chat: validated.call.args["chat"]?.asString,
                dateRange: Self.resolveDateArg(validated.call.args, now: now),
                limit: maxCandidates
            )
            if let outcome = try? await tools.hybridSearch(request),
               !outcome.candidates.isEmpty {
                trace.append(NLTraceStep(
                    phase: .searching,
                    label: "Hybrid retrieval → \(outcome.windowCount) conversation window\(outcome.windowCount == 1 ? "" : "s")",
                    status: .complete,
                    duration: Date().timeIntervalSince(retrievalStarted)
                ))
                trace.append(NLTraceStep(
                    phase: .ranking,
                    label: "Fused exact, semantic-neighbor, and \(outcome.denseCandidateCount) dense candidates",
                    status: .complete,
                    duration: Date().timeIntervalSince(retrievalStarted)
                ))
                trace.append(NLTraceStep(
                    phase: .answering,
                    label: "Returned the highest-ranked exchange with context",
                    status: .complete,
                    duration: Date().timeIntervalSince(started)
                ))
                let legacyForFallback = NeedleCallValidator.legacyCall(from: validated.call)
                let fallbackScopeIDs = await NeedleCallValidator.resolvedChatRowIDs(
                    for: legacyForFallback?.args ?? [:], tools: tools)
                let fallback = NeedleCallValidator.seeAllKeywordQuery(
                    args: legacyForFallback?.args ?? [:],
                    userQuery: userQuery,
                    now: now,
                    chatRowIDs: fallbackScopeIDs)
                return NLQueryResult(
                    hero: outcome.candidates.first,
                    candidates: outcome.candidates,
                    trace: trace,
                    plan: nil,
                    fallbackQuery: fallback,
                    explanation: nil,
                    degradedToFallback: runtimeFailed,
                    exchanges: outcome.exchanges
                )
            }
        }

        guard let legacy = NeedleCallValidator.legacyCall(from: validated.call) else {
            return NLQueryResult(
                hero: nil,
                candidates: [],
                trace: trace,
                plan: nil,
                fallbackQuery: userQuery,
                explanation: "This question does not map to an available local search function.",
                degradedToFallback: true
            )
        }

        var candidates: [MessageSearch.Result] = []
        var contactStats: [DashboardStats.ContactStat] = []
        let toolStarted = Date()
        let observation = await executeReActTool(
            call: legacy,
            now: now,
            maxCandidates: maxCandidates,
            lastCandidates: &candidates,
            lastContacts: &contactStats
        )
        trace.append(NLTraceStep(
            phase: .searching,
            label: "\(validated.call.tool) → \(observation.summary)",
            status: observation.failed ? .failed : .complete,
            duration: Date().timeIntervalSince(toolStarted)
        ))
        trace.append(NLTraceStep(
            phase: .answering,
            label: "Returned database results directly",
            status: .complete,
            duration: Date().timeIntervalSince(started)
        ))

        let messageTools: Set<String> = [
            "search_messages", "read_conversation", "first_message", "plans_in_window",
        ]
        let explanation = messageTools.contains(validated.call.tool)
            ? nil
            : cleanObservation(observation.observation)
        // The escalation CTA ("See all in keyword search") must carry the
        // scope AND date constraints — saving only `query` searched photos
        // across all history for "how many photos last week" (codex
        // round-7/8 P2).
        let scopeIDs = await NeedleCallValidator.resolvedChatRowIDs(
            for: legacy.args, tools: tools)
        let query = NeedleCallValidator.seeAllKeywordQuery(
            args: legacy.args, userQuery: userQuery, now: now,
            chatRowIDs: scopeIDs)
        return NLQueryResult(
            hero: candidates.first,
            candidates: Array(candidates.prefix(maxCandidates)),
            trace: trace,
            plan: nil,
            fallbackQuery: query,
            explanation: explanation,
            degradedToFallback: runtimeFailed || observation.failed
        )
    }

    private func cleanObservation(_ observation: String) -> String {
        observation
            .replacingOccurrences(of: "\n\(Self.answerNowHint)", with: "")
            .replacingOccurrences(of: Self.answerNowHint, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
