//
//  KnowledgeIgnoreRules.swift
//  osaurus
//
//  Gitignore-style ignore matching for knowledge indexing. Two sources feed
//  the same engine: a bundled default set of "never knowledge" patterns
//  (lockfiles, minified/generated assets, sourcemaps, media, archives) and
//  the collection folder's own `.gitignore`. This is what lets a
//  non-technical user drop a repo in and get sensible results without
//  writing include/exclude globs — those remain the power-user override on
//  top (see `KnowledgeCollection.includeGlobs`/`excludeGlobs`).
//
//  File history's shadow scans parse `.gitignore` files with the same
//  engine (without the knowledge defaults) and walk with `entryDecision`.
//
//  Supported gitignore subset: comments (`#`), blank lines, negation (`!`,
//  last-match-wins), leading-slash anchoring, trailing-slash directory rules,
//  and `*` / `**` / `?` wildcards (via `KnowledgeGlob`). NOT supported:
//  nested per-directory `.gitignore` files in `forFolder` (only the folder
//  root is read), and character classes (`[a-z]`). Documented so callers
//  don't assume full git parity.
//

import Foundation

public struct KnowledgeIgnoreRules: Sendable {
    private struct Rule: Sendable {
        /// The pattern with anchoring slash and directory-only slash removed.
        let core: String
        /// Pattern contains a slash: matched against the whole relative path.
        /// Otherwise matched against the last path component at any depth.
        let anchored: Bool
        /// Trailing-slash rule: matches directories only.
        let directoryOnly: Bool
        let negated: Bool
        let matcher: Matcher

        func matches(_ relPath: String) -> Bool {
            let subject: Substring
            if anchored {
                subject = relPath[...]
            } else {
                subject = relPath.lastIndex(of: "/").map { relPath[relPath.index(after: $0)...] } ?? relPath[...]
            }
            return matcher.matches(subject)
        }
    }

    /// Common rule shapes compare strings directly; the rest go through a
    /// compiled `KnowledgeGlob` regex. Shadow scans test every entry of a
    /// tree twice per shell call, so the fast forms matter.
    private enum Matcher: Sendable {
        case literal(String)
        case suffix(String)
        case prefix(String)
        case glob(String)

        init(core: String, anchored: Bool) {
            let wildcards: Set<Character> = ["*", "?", "\\"]
            let wildcardCount = core.filter { wildcards.contains($0) }.count
            if wildcardCount == 0 {
                self = .literal(core)
            } else if !anchored, wildcardCount == 1, core.count > 1, core.hasPrefix("*") {
                self = .suffix(String(core.dropFirst()))
            } else if !anchored, wildcardCount == 1, core.count > 1, core.hasSuffix("*") {
                self = .prefix(String(core.dropLast()))
            } else {
                self = .glob(core)
            }
        }

        func matches(_ subject: Substring) -> Bool {
            switch self {
            case .literal(let s): return subject == s
            case .suffix(let s): return subject.hasSuffix(s)
            case .prefix(let s): return subject.hasPrefix(s)
            case .glob(let pattern): return KnowledgeGlob.matchesPattern(String(subject), pattern: pattern)
            }
        }
    }

    private let rules: [Rule]

    private init(rules: [Rule]) {
        self.rules = rules
    }

    /// True when `relPath` (collection-relative, `/`-separated) is ignored,
    /// directly or because a directory above it is. Later rules override
    /// earlier ones, so a `!pattern` can re-include a path an earlier rule
    /// excluded — matching git's semantics. Directory-only rules (`build/`)
    /// match the path itself only when `isDirectory` says it is one.
    public func isIgnored(_ relPath: String, isDirectory: Bool = false) -> Bool {
        let path = Self.normalize(relPath)
        guard !path.isEmpty else { return false }
        var ancestors: [String] = []
        var index = path.startIndex
        while let slash = path[index...].firstIndex(of: "/") {
            ancestors.append(String(path[..<slash]))
            index = path.index(after: slash)
        }
        var ignored = false
        for rule in rules {
            let selfMatch = (!rule.directoryOnly || isDirectory) && rule.matches(path)
            if selfMatch || ancestors.contains(where: rule.matches) {
                ignored = !rule.negated
            }
        }
        return ignored
    }

    /// The decision for one entry on its own, for a walker that prunes
    /// ignored directories (so ancestors were already checked): true when
    /// the last matching rule ignores it, false when it re-includes it, nil
    /// when no rule matches.
    public func entryDecision(_ relPath: String, isDirectory: Bool) -> Bool? {
        for rule in rules.reversed() where !rule.directoryOnly || isDirectory {
            if rule.matches(relPath) { return !rule.negated }
        }
        return nil
    }

    public var isEmpty: Bool { rules.isEmpty }

    private static func normalize(_ path: String) -> String {
        var p = path.trimmingCharacters(in: .whitespaces)
        while p.hasPrefix("./") { p.removeFirst(2) }
        while p.hasPrefix("/") { p.removeFirst() }
        while p.hasSuffix("/") { p.removeLast() }
        return p
    }

    // MARK: - Parsing

    /// Parse gitignore text into rules.
    public static func parse(_ text: String) -> KnowledgeIgnoreRules {
        var rules: [Rule] = []
        for rawLine in text.split(whereSeparator: { $0.isNewline }) {
            if let rule = parseLine(String(rawLine)) { rules.append(rule) }
        }
        return KnowledgeIgnoreRules(rules: rules)
    }

    /// Combine the built-in defaults with the folder's own `.gitignore`
    /// (defaults first, so the folder file can re-include via `!`). Returns
    /// the defaults alone when no `.gitignore` is present.
    public static func forFolder(_ folderURL: URL) -> KnowledgeIgnoreRules {
        var combined = defaults.rules
        let gitignoreURL = folderURL.appendingPathComponent(".gitignore")
        if let text = try? String(contentsOf: gitignoreURL, encoding: .utf8) {
            combined.append(contentsOf: parse(text).rules)
        }
        return KnowledgeIgnoreRules(rules: combined)
    }

    private static func parseLine(_ raw: String) -> Rule? {
        var line = raw.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !line.hasPrefix("#") else { return nil }

        var negated = false
        if line.hasPrefix("!") {
            negated = true
            line.removeFirst()
        }
        // An escaped leading `#`/`!` is a literal character in git.
        if line.hasPrefix("\\#") || line.hasPrefix("\\!") { line.removeFirst() }

        var directoryOnly = false
        if line.hasSuffix("/") {
            directoryOnly = true
            line.removeLast()
        }
        guard !line.isEmpty else { return nil }

        // A slash anywhere but the trailing position anchors the pattern to
        // the folder root; otherwise it matches by name at any depth.
        let anchored = line.contains("/")
        var core = line
        while core.hasPrefix("/") { core.removeFirst() }
        guard !core.isEmpty else { return nil }

        return Rule(
            core: core, anchored: anchored, directoryOnly: directoryOnly, negated: negated,
            matcher: Matcher(core: core, anchored: anchored))
    }

    // MARK: - Built-in defaults

    /// The bundled "never curated knowledge" set. Deliberately junk-only:
    /// dependency locks, minified/generated output, sourcemaps, media, and
    /// archives — NOT source code, which stays searchable. Directory names
    /// like `node_modules` are additionally pruned up front in
    /// `KnowledgeIndexService` so their subtrees aren't even enumerated.
    public static let defaults: KnowledgeIgnoreRules = parse(
        """
        # Dependency lockfiles
        *.lock
        package-lock.json
        yarn.lock
        pnpm-lock.yaml
        bun.lockb
        Cargo.lock
        Gemfile.lock
        poetry.lock
        composer.lock
        Podfile.lock
        # Minified / generated / sourcemaps
        *.min.js
        *.min.css
        *.map
        *.generated.*
        # Images and media
        *.png
        *.jpg
        *.jpeg
        *.gif
        *.svg
        *.ico
        *.webp
        *.mp4
        *.mov
        *.mp3
        *.wav
        # Archives and binaries
        *.zip
        *.tar
        *.gz
        *.tgz
        *.wasm
        # OS / editor noise
        .DS_Store
        Thumbs.db
        """
    )
}
