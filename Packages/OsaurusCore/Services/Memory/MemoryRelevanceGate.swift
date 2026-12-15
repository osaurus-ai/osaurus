//
//  MemoryRelevanceGate.swift
//  osaurus
//
//  Cheap pre-flight check on the user's query: should we inject memory at
//  all, and if so what kind? Returns a `MemorySection` verdict the planner
//  uses to decide which slice to fetch.
//
//  Heuristic mode is fully synchronous: pronouns referencing prior context,
//  entity-name hits, temporal markers, and identity-curious phrases.
//

import Foundation

public enum MemoryRecallSection: String, Sendable {
    /// No memory needed (default for greetings, math, code questions, etc.).
    case none
    /// Pull only the identity block ("who am I" style queries).
    case identity
    /// Pull only the top pinned facts ("did I tell you...", explicit recall).
    case pinned
    /// Pull a small set of relevant episodes ("what did we discuss...", "last time").
    case episode
    /// Pull a couple of literal transcript excerpts ("you said exactly...").
    case transcript
}

public enum MemoryRelevanceGate {
    /// Every heuristic that fired for a query. The fused planner turns these
    /// into lane boosts; `decide` reduces them to one section.
    public struct Signals: Sendable, Equatable {
        public var identityCurious = false
        public var literalRecall = false
        public var temporal = false
        public var priorContext = false
        public var entityHit = false
        public var recallVerb = false
        public var possessive = false

        public init() {}

        public var pointsAtPinned: Bool { entityHit || recallVerb || possessive }
        public var pointsAtEpisodes: Bool { temporal || priorContext }
        /// Raw turns are only worth their noise when the user asks about
        /// earlier words or an earlier time.
        public var pointsAtTranscript: Bool { literalRecall || temporal || priorContext }
    }

    public static func signals(query: String, knownEntities: [String]) -> Signals {
        var s = Signals()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3 else { return s }
        let lower = trimmed.lowercased()
        s.identityCurious = isIdentityCurious(lower)
        s.literalRecall = isLiteralRecall(lower)
        s.temporal = hasTemporalMarker(lower)
        s.priorContext = hasPriorContextPronoun(lower)
        s.entityHit = hasEntityHit(lower, entities: knownEntities)
        s.recallVerb = hasExplicitRecallVerb(lower)
        s.possessive = isPossessiveReference(lower)
        return s
    }

    /// Decide which (if any) memory section to surface for this query.
    public static func decide(
        query: String,
        identity: Identity?,
        knownEntities: [String],
        mode: MemoryRelevanceGateMode
    ) -> MemoryRecallSection {
        guard mode != .off else { return .episode }
        let s = signals(query: query, knownEntities: knownEntities)
        if s.identityCurious { return .identity }
        if s.literalRecall { return .transcript }
        if s.pointsAtEpisodes { return .episode }
        if s.pointsAtPinned { return .pinned }
        return .none
    }

    // MARK: - Heuristics

    private static let identityPhrases: Set<String> = [
        "what's my name", "what is my name", "who am i", "tell me about myself",
        "what do you know about me", "what do you remember about me",
        "what do i do", "where do i work", "where am i from", "what's my job",
        "how old am i", "what's my role",
    ]

    private static func isIdentityCurious(_ s: String) -> Bool {
        for phrase in identityPhrases where s.contains(phrase) { return true }
        return false
    }

    /// Output constraints such as `exactly`, `verbatim`, `word for word`, and
    /// `use the exact words` are not memory-recall signals by themselves.
    /// Treating them as recall caused ordinary exact-output and tool prompts to
    /// pull unrelated transcript turns into `[Memory]`, which could then
    /// override the current task. Require an explicit reference to the user's
    /// earlier words while preserving natural questions such as "what exactly
    /// did I say?", "repeat back what I typed", and the established
    /// search-style shorthand "exact words <terms>".
    private static let literalRecallPattern = try? NSRegularExpression(
        pattern:
            #"^exact\s+words\b|\b(?:what\s+(?:were\s+)?my\s+exact\s+words|what\s+exact\s+words\s+did\s+i\s+(?:say|write|type)|what\s+(?:exactly\s+)?did\s+i\s+(?:say|write|type)(?:\s+(?:exactly|verbatim|word\s+for\s+word))?|what\s+i\s+(?:said|wrote|typed)|(?:quote|repeat)\s+(?:back\s+)?(?:what\s+i\s+(?:said|wrote|typed)|my\s+(?:exact\s+)?words))\b"#,
        options: [.caseInsensitive]
    )

    private static func isLiteralRecall(_ s: String) -> Bool {
        guard let re = literalRecallPattern else { return false }
        let range = NSRange(s.startIndex..., in: s)
        return re.firstMatch(in: s, range: range) != nil
    }

    private static let temporalPattern = try? NSRegularExpression(
        pattern:
            #"\b(yesterday|last (?:week|month|year|time|session)|earlier|previously|before|ago|when did|on (?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)|in (?:january|february|march|april|may|june|july|august|september|october|november|december)|\d{4}-\d{2}-\d{2})\b"#,
        options: [.caseInsensitive]
    )

    private static func hasTemporalMarker(_ s: String) -> Bool {
        guard let re = temporalPattern else { return false }
        let range = NSRange(s.startIndex..., in: s)
        return re.firstMatch(in: s, range: range) != nil
    }

    private static let priorContextPattern = try? NSRegularExpression(
        pattern:
            #"\b(we discussed|we talked|you said|you told me|you mentioned|remember (?:when|that|the)|recall (?:when|that|the)|as i (?:said|mentioned)|like i said|that thing (?:we|i))\b"#,
        options: [.caseInsensitive]
    )

    private static func hasPriorContextPronoun(_ s: String) -> Bool {
        guard let re = priorContextPattern else { return false }
        let range = NSRange(s.startIndex..., in: s)
        return re.firstMatch(in: s, range: range) != nil
    }

    private static func hasEntityHit(_ s: String, entities: [String]) -> Bool {
        guard !entities.isEmpty else { return false }
        for entity in entities {
            let lowered = entity.lowercased()
            // Skip very short entity names — they false-match common words
            // ("a", "i", "me", etc.).
            guard lowered.count >= 4 else { continue }
            if s.contains(lowered) { return true }
        }
        return false
    }

    private static let recallVerbPattern = try? NSRegularExpression(
        pattern: #"\b(remember|recall|forget|did i say|did i tell|do you know about my)\b"#,
        options: [.caseInsensitive]
    )

    private static func hasExplicitRecallVerb(_ s: String) -> Bool {
        guard let re = recallVerbPattern else { return false }
        let range = NSRange(s.startIndex..., in: s)
        return re.firstMatch(in: s, range: range) != nil
    }

    /// "What is the name of my boat?", "which wifi network should I connect
    /// it to — my smart plug needs one", "invite my book club to my favorite
    /// restaurant". A possessive reference to the user's OWN things is a
    /// direct memory signal: the store is the only place the assistant can
    /// learn what "my X" refers to, so consult pinned facts. The planner
    /// still returns nothing when no fact matches, so the false-positive
    /// cost is one bounded store lookup.
    private static let possessivePattern = try? NSRegularExpression(
        pattern: #"\b(my|our) [a-z]"#,
        options: [.caseInsensitive]
    )

    private static func isPossessiveReference(_ s: String) -> Bool {
        guard let re = possessivePattern else { return false }
        let range = NSRange(s.startIndex..., in: s)
        return re.firstMatch(in: s, range: range) != nil
    }
}
