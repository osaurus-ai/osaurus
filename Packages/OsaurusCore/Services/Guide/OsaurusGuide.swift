//
//  OsaurusGuide.swift
//  osaurus
//
//  Loader for the bundled Osaurus user guide — the curated, user-facing
//  topic corpus under `Resources/Guide/guide-*.md` that backs the
//  `osaurus_help` read tool. Each topic file carries a small front-matter
//  block (`title`, `summary`, `order`) followed by the markdown body.
//
//  Topics are parsed once and cached: the corpus ships inside the app
//  bundle and cannot change at runtime, so the index and bodies are
//  byte-stable for the whole session (KV-cache friendly for repeated
//  `topics` calls).
//

import Foundation

/// One parsed guide topic.
public struct OsaurusGuideTopic: Sendable, Equatable {
    /// Stable kebab-case id derived from the filename
    /// (`guide-local-models.md` → `local-models`).
    public let id: String
    /// Human-readable title from front matter.
    public let title: String
    /// One-line summary shown in the topic index.
    public let summary: String
    /// Index ordering (lower first); ties break alphabetically by id.
    public let order: Int
    /// Full markdown body (front matter stripped).
    public let body: String
}

public enum OsaurusGuide {
    /// Filename prefix for every topic resource. The prefix keeps the
    /// flat-bundle fallback enumeration unambiguous: SwiftPM `.process`
    /// resources may or may not preserve the `Guide/` subdirectory
    /// depending on toolchain, so lookups try `subdirectory: "Guide"`
    /// first and fall back to prefix-filtered root enumeration.
    static let resourcePrefix = "guide-"

    /// All available topics sorted by (`order`, `id`). Parsed once per
    /// process.
    public static var topics: [OsaurusGuideTopic] { cached }

    /// Look up one topic by id (case-insensitive, tolerant of a stray
    /// `guide-` prefix so `guide-local-models` also resolves).
    public static func topic(id: String) -> OsaurusGuideTopic? {
        let normalized = normalizeTopicId(id)
        let resolved = topicAliases[normalized] ?? normalized
        return topics.first { $0.id == resolved }
    }

    /// One `##`-level section of a topic body.
    public struct Section: Sendable, Equatable {
        public let topicId: String
        public let heading: String
        public let body: String
    }

    /// The guide sections that best match the content words of `message`,
    /// best first, by BM25: a rare shared word counts for more than a common
    /// one, and a long section does not win just by containing more words.
    /// A section needs at least two distinct shared words, so a lone common
    /// word never pulls one in. Bodies are clipped to `maxCharacters`.
    public static func relevantSections(
        toMessage message: String,
        limit: Int = 2,
        maxCharacters: Int = 1500
    ) -> [Section] {
        let words = Set(
            SearchService.tokenize(message).filter {
                $0.count > 2 && !SettingsSearchIndex.messageStopWords.contains($0)
            })
        guard !words.isEmpty else { return [] }
        let index = sectionIndex
        let k1 = 1.2
        let b = 0.75
        var scored: [(section: Section, score: Double, order: Int)] = []
        for (order, entry) in index.entries.enumerated() {
            let shared = words.filter { entry.termCounts[$0] != nil }
            guard shared.count >= 2 else { continue }
            let lengthNorm = 1 - b + b * Double(entry.length) / index.averageLength
            let score = shared.reduce(0.0) { total, word in
                let tf = Double(entry.termCounts[word] ?? 0)
                let df = Double(index.documentFrequency[word] ?? 0)
                let idf = log(1 + (Double(index.entries.count) - df + 0.5) / (df + 0.5))
                return total + idf * tf * (k1 + 1) / (tf + k1 * lengthNorm)
            }
            scored.append((entry.section, score, order))
        }
        return scored
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
            .prefix(limit)
            .map { item in
                let body = item.section.body
                guard body.count > maxCharacters else { return item.section }
                return Section(
                    topicId: item.section.topicId,
                    heading: item.section.heading,
                    body: String(body.prefix(maxCharacters)) + "…")
            }
    }

    struct SectionIndex: Sendable {
        struct Entry: Sendable {
            let section: Section
            let termCounts: [String: Int]
            let length: Int
        }
        let entries: [Entry]
        let documentFrequency: [String: Int]
        let averageLength: Double
    }

    /// A heading word counts as this many body words: the heading says what
    /// the section is about.
    static let headingWeight = 3

    /// Every section's word counts, built once: the corpus cannot change at
    /// runtime.
    static let sectionIndex: SectionIndex = {
        var entries: [SectionIndex.Entry] = []
        var documentFrequency: [String: Int] = [:]
        for topic in topics {
            for section in sections(of: topic) {
                let heading = SearchService.tokenize(topic.title + " " + section.heading)
                let tokens = SearchService.tokenize(section.body)
                var counts: [String: Int] = [:]
                for token in tokens { counts[token, default: 0] += 1 }
                for token in heading { counts[token, default: 0] += headingWeight }
                for token in counts.keys { documentFrequency[token, default: 0] += 1 }
                entries.append(.init(section: section, termCounts: counts, length: tokens.count))
            }
        }
        let total = entries.reduce(0) { $0 + $1.length }
        return SectionIndex(
            entries: entries, documentFrequency: documentFrequency,
            averageLength: entries.isEmpty ? 1 : max(Double(total) / Double(entries.count), 1))
    }()

    /// Split a topic body on `## ` headings. Text before the first heading
    /// is a section under the topic title.
    static func sections(of topic: OsaurusGuideTopic) -> [Section] {
        var result: [Section] = []
        var heading = topic.title
        var lines: [String] = []
        func flush() {
            let body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { result.append(Section(topicId: topic.id, heading: heading, body: body)) }
            lines = []
        }
        for line in topic.body.components(separatedBy: "\n") {
            if line.hasPrefix("## ") {
                flush()
                heading = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            } else {
                lines.append(line)
            }
        }
        flush()
        return result
    }

    /// Retired topic ids (and their singular forms) and the topic that now
    /// covers them.
    static let topicAliases: [String: String] = [
        "event": "automations",
        "events": "automations",
        "schedule": "automations",
        "schedules": "automations",
        "watcher": "automations",
        "watchers": "automations",
        "history": "automations",
        "automation-history": "automations",
        "automation": "automations",
        "trigger": "automations",
        "triggers": "automations",
        "computer": "computer-use",
        "browser-use": "computer-use",
        "sandbox": "computer-use",
        "theme": "settings",
        "themes": "settings",
        "appearance": "settings",
    ]

    /// Lowercase, trim, and strip an optional `guide-` prefix.
    static func normalizeTopicId(_ raw: String) -> String {
        var id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if id.hasPrefix(resourcePrefix) {
            id = String(id.dropFirst(resourcePrefix.count))
        }
        if id.hasSuffix(".md") {
            id = String(id.dropLast(3))
        }
        return id
    }

    // MARK: - Parsing

    /// Parse one topic file's contents. Internal for unit tests.
    /// Returns nil when the front-matter block is missing or lacks a
    /// title — a malformed topic is dropped rather than surfaced broken.
    static func parseTopic(id: String, contents: String) -> OsaurusGuideTopic? {
        let normalizedNewlines = contents.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalizedNewlines.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        lines.removeFirst()
        guard let closeIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" })
        else { return nil }

        var title = ""
        var summary = ""
        var order = Int.max
        for line in lines[..<closeIndex] {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "title": title = value
            case "summary": summary = value
            case "order": order = Int(value) ?? Int.max
            default: break
            }
        }
        guard !title.isEmpty else { return nil }

        let body = lines[lines.index(after: closeIndex)...]
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        return OsaurusGuideTopic(id: id, title: title, summary: summary, order: order, body: body)
    }

    // MARK: - Bundle loading

    private static let cached: [OsaurusGuideTopic] = loadAll()

    private static func loadAll() -> [OsaurusGuideTopic] {
        var byId: [String: OsaurusGuideTopic] = [:]
        for url in topicResourceURLs() {
            let filename = url.deletingPathExtension().lastPathComponent
            guard filename.hasPrefix(resourcePrefix) else { continue }
            let id = normalizeTopicId(filename)
            guard byId[id] == nil else { continue }
            guard let contents = try? String(contentsOf: url, encoding: .utf8),
                let topic = parseTopic(id: id, contents: contents)
            else {
                assertionFailure("Malformed guide topic resource: \(url.lastPathComponent)")
                continue
            }
            byId[id] = topic
        }
        return byId.values.sorted {
            ($0.order, $0.id) < ($1.order, $1.id)
        }
    }

    private static func topicResourceURLs() -> [URL] {
        var urls: [URL] = []
        if let inSubdirectory = Bundle.module.urls(
            forResourcesWithExtension: "md",
            subdirectory: "Guide"
        ) {
            urls.append(contentsOf: inSubdirectory)
        }
        // Flat fallback for toolchains that flatten processed resources.
        if let flat = Bundle.module.urls(forResourcesWithExtension: "md", subdirectory: nil) {
            urls.append(contentsOf: flat.filter { $0.lastPathComponent.hasPrefix(resourcePrefix) })
        }
        return urls
    }
}
