//
//  SkillCatalog.swift
//  osaurus
//
//  The public skills catalog: a list of GitHub collections, each read into
//  a cached index of skills (plain `SKILL.md` repositories) or packs
//  (Claude plugin marketplaces). Indexes are cached per collection and
//  keyed by commit, so browsing and searching work offline and a refresh
//  costs one API call per collection when nothing changed.
//

import CryptoKit
import Foundation

// MARK: - Collections

public struct SkillCatalogCollection: Codable, Identifiable, Hashable, Sendable {
    /// What a collection holds. Packs come from a Claude plugin
    /// marketplace file and install as a group; skills are `SKILL.md`
    /// folders anywhere in the repository.
    public enum Shape: String, Codable, Sendable {
        case skills
        case packs
    }

    /// `owner/repo`.
    public var repo: String
    public var title: String
    public var publisher: String
    public var shape: Shape
    public var license: String?
    /// Folder prefixes inside the repository left out of the index.
    public var excludePaths: [String]?
    /// Category for skills that declare none and sit in no category folder.
    public var defaultCategory: String?
    public var enabled: Bool
    public var isBundled: Bool

    public var id: String { repo.lowercased() }
    public var owner: String { String(repo.split(separator: "/").first ?? "") }
    public var name: String { String(repo.split(separator: "/").dropFirst().first ?? "") }

    public init(
        repo: String,
        title: String,
        publisher: String,
        shape: Shape,
        license: String? = nil,
        excludePaths: [String]? = nil,
        defaultCategory: String? = nil,
        enabled: Bool = true,
        isBundled: Bool = false
    ) {
        self.repo = repo
        self.title = title
        self.publisher = publisher
        self.shape = shape
        self.license = license
        self.excludePaths = excludePaths
        self.defaultCategory = defaultCategory
        self.enabled = enabled
        self.isBundled = isBundled
    }

    private enum CodingKeys: String, CodingKey {
        case repo, title, publisher, shape, license, excludePaths, defaultCategory, enabled, isBundled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        repo = try c.decode(String.self, forKey: .repo)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? repo
        publisher = try c.decodeIfPresent(String.self, forKey: .publisher) ?? String(repo.split(separator: "/").first ?? "")
        shape = try c.decodeIfPresent(Shape.self, forKey: .shape) ?? .skills
        license = try c.decodeIfPresent(String.self, forKey: .license)
        excludePaths = try c.decodeIfPresent([String].self, forKey: .excludePaths)
        defaultCategory = try c.decodeIfPresent(String.self, forKey: .defaultCategory)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        isBundled = try c.decodeIfPresent(Bool.self, forKey: .isBundled) ?? false
    }

    func excludes(_ path: String) -> Bool {
        (excludePaths ?? []).contains { prefix in
            path == prefix || path.hasPrefix(prefix + "/")
        }
    }
}

/// The collection list that ships with the app.
struct SkillCatalogBundledList: Codable, Sendable {
    var version: Int
    var collections: [SkillCatalogCollection]
    var featured: [String]

    static let resourceName = "skill-catalog-collections"

    static func load(bundle: Bundle = .module) -> SkillCatalogBundledList {
        let url =
            bundle.url(forResource: resourceName, withExtension: "json", subdirectory: "SkillCatalog")
            ?? bundle.url(forResource: resourceName, withExtension: "json")
        guard let url, let data = try? Data(contentsOf: url),
            var list = try? JSONDecoder().decode(SkillCatalogBundledList.self, from: data)
        else { return SkillCatalogBundledList(version: 0, collections: [], featured: []) }
        for index in list.collections.indices { list.collections[index].isBundled = true }
        return list
    }
}

// MARK: - Entries

public struct SkillCatalogEntry: Codable, Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case skill
        case pack
    }

    public var kind: Kind
    /// Collection repository, `owner/repo`.
    public var repo: String
    /// Skill folder inside the repository, or the pack name.
    public var path: String
    public var name: String
    public var summary: String
    public var category: String?
    public var publisher: String
    public var license: String?
    public var compatibility: String?
    public var allowedTools: [String]?
    public var keywords: [String]
    /// Ships scripts, which run only inside an agent's sandbox.
    public var runsCode: Bool
    /// Package files besides `SKILL.md`, relative to the skill folder.
    public var files: [String]
    /// Skills a pack adds.
    public var skillCount: Int?
    /// Plain words for the rest of a pack ("2 commands · 1 connection").
    public var packExtras: String?
    public var commit: String?
    public var contentHash: String?
    public var homepage: String?

    public var id: String {
        kind == .pack ? "\(repo.lowercased())#\(path)" : "\(repo.lowercased())/\(path)"
    }

    public static func == (lhs: SkillCatalogEntry, rhs: SkillCatalogEntry) -> Bool {
        lhs.id == rhs.id && lhs.commit == rhs.commit && lhs.contentHash == rhs.contentHash
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// Category for the Browse chips; entries without one share the
    /// marketplace's "Other" bucket.
    public var categoryKey: String { category ?? ClaudeMarketplaceCategory.otherKey }

    public var categoryTitle: String { ClaudeMarketplaceCategory(id: categoryKey, count: 0).displayName }

    /// Folder name, the id-like handle shown under Details.
    public var slug: String { String(path.split(separator: "/").last ?? Substring(path)) }

    public var githubURL: URL? {
        switch kind {
        case .skill:
            return URL(string: "https://github.com/\(repo)/tree/\(commit ?? "HEAD")/\(path)")
        case .pack:
            return homepage.flatMap(URL.init(string:)) ?? URL(string: "https://github.com/\(repo)")
        }
    }
}

// MARK: - Index cache

struct SkillCatalogIndex: Codable, Sendable {
    static let formatVersion = 1

    var version: Int = SkillCatalogIndex.formatVersion
    var repo: String
    var commit: String
    /// Default branch, needed to resolve pack manifests.
    var branch: String
    var checkedAt: Date
    var entries: [SkillCatalogEntry]
    /// Marketplace records for pack entries, keyed by pack name.
    var packs: [String: MarketplacePlugin]
}

/// Where the catalog keeps the user's collection choices and the index cache.
enum SkillCatalogStore {
    static func directory() -> URL {
        OsaurusPaths.skills().appendingPathComponent("catalog", isDirectory: true)
    }

    static func indexDirectory() -> URL {
        directory().appendingPathComponent("index", isDirectory: true)
    }

    static func indexURL(for repo: String) -> URL {
        let key = repo.lowercased().replacingOccurrences(of: "/", with: "__")
        return indexDirectory().appendingPathComponent("\(key).json")
    }

    static func loadIndex(for repo: String) -> SkillCatalogIndex? {
        guard let data = try? Data(contentsOf: indexURL(for: repo)),
            let index = try? decoder.decode(SkillCatalogIndex.self, from: data),
            index.version == SkillCatalogIndex.formatVersion
        else { return nil }
        return index
    }

    static func saveIndex(_ index: SkillCatalogIndex) {
        try? FileManager.default.createDirectory(at: indexDirectory(), withIntermediateDirectories: true)
        guard let data = try? encoder.encode(index) else { return }
        try? data.write(to: indexURL(for: index.repo), options: .atomic)
    }

    static func removeIndex(for repo: String) {
        try? FileManager.default.removeItem(at: indexURL(for: repo))
    }

    /// The user's changes to the collection list: bundled collections they
    /// switched off, and collections they added.
    struct Settings: Codable, Equatable, Sendable {
        var disabled: [String] = []
        var added: [SkillCatalogCollection] = []
        var agentSuggestions: Bool = true

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            disabled = try c.decodeIfPresent([String].self, forKey: .disabled) ?? []
            added = try c.decodeIfPresent([SkillCatalogCollection].self, forKey: .added) ?? []
            agentSuggestions = try c.decodeIfPresent(Bool.self, forKey: .agentSuggestions) ?? true
        }
    }

    static func settingsURL() -> URL { directory().appendingPathComponent("settings.json") }

    static func loadSettings() -> Settings {
        guard let data = try? Data(contentsOf: settingsURL()),
            let settings = try? decoder.decode(Settings.self, from: data)
        else { return Settings() }
        return settings
    }

    static func saveSettings(_ settings: Settings) {
        try? FileManager.default.createDirectory(at: directory(), withIntermediateDirectories: true)
        guard let data = try? encoder.encode(settings) else { return }
        try? data.write(to: settingsURL(), options: .atomic)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

// MARK: - Repository snapshot

/// One downloaded, extracted copy of a repository at a commit.
struct SkillCatalogSnapshot: Sendable {
    /// The repository's top folder inside the extracted archive.
    let root: URL
    /// Remove this when done. Nil for a folder the snapshot does not own.
    let workDirectory: URL?

    func cleanup() {
        guard let workDirectory else { return }
        try? FileManager.default.removeItem(at: workDirectory)
    }

    static func download(repo: String, ref: String) async throws -> SkillCatalogSnapshot {
        guard let url = URL(string: "https://github.com/\(repo)/archive/\(ref).zip") else {
            throw GitHubSkillError.invalidURL(repo)
        }
        let downloaded = try await SafeImportFetcher.download(url)
        defer { try? FileManager.default.removeItem(at: downloaded.file) }
        guard downloaded.status == 200 else {
            throw downloaded.status == 404 ? GitHubSkillError.notFound : GitHubSkillError.invalidURL(url.absoluteString)
        }
        try ChatImportSourceResolver.archivePolicy.validateArchiveBeforeExtraction(downloaded.file)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(
            "osaurus-catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        do {
            try await FileManager.default.unzipItem(at: downloaded.file, to: work)
        } catch {
            try? FileManager.default.removeItem(at: work)
            throw error
        }
        let top = (try? FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil))?
            .filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != "__MACOSX" } ?? []
        return SkillCatalogSnapshot(root: top.count == 1 ? top[0] : work, workDirectory: work)
    }

    /// Folder for `path`, refusing anything that escapes the snapshot.
    func folder(_ path: String) -> URL? {
        let target = root.appendingPathComponent(path).standardizedFileURL
        guard target.path.hasPrefix(root.standardizedFileURL.path) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return nil }
        return target
    }
}

// MARK: - Indexing

enum SkillCatalogIndexer {
    /// Folders that never hold skills worth listing.
    static let skippedFolders: Set<String> = [
        "node_modules", ".git", ".github", "vendor", "dist", "build", "__pycache__", ".venv", "venv",
    ]
    /// The marketplace the bundled importability list describes.
    static let officialPacksRepo = "anthropics/claude-plugins-official"
    static let maxSkillsPerCollection = 400
    static let maxListedFiles = 200

    /// Every `SKILL.md` folder in the snapshot, as catalog entries.
    static func skillEntries(
        in snapshot: SkillCatalogSnapshot,
        collection: SkillCatalogCollection,
        commit: String,
        under scope: String = ""
    ) -> [SkillCatalogEntry] {
        let fm = FileManager.default
        let base = snapshot.root.standardizedFileURL
        let start = scope.isEmpty ? base : (snapshot.folder(scope) ?? base)
        guard
            let walker = fm.enumerator(
                at: start, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [])
        else { return [] }

        var entries: [SkillCatalogEntry] = []
        for case let url as URL in walker {
            let name = url.lastPathComponent
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true {
                if values?.isDirectory == true { walker.skipDescendants() }
                continue
            }
            if values?.isDirectory == true {
                if skippedFolders.contains(name) { walker.skipDescendants() }
                continue
            }
            guard name == "SKILL.md" else { continue }
            let folder = url.deletingLastPathComponent().standardizedFileURL
            let path = relativePath(of: folder, in: base)
            guard !path.isEmpty, !collection.excludes(path) else { continue }
            if let entry = entry(forSkillAt: folder, path: path, collection: collection, commit: commit) {
                entries.append(entry)
            }
            if entries.count >= maxSkillsPerCollection { break }
        }
        return entries.sorted { $0.path < $1.path }
    }

    static func entry(
        forSkillAt folder: URL,
        path: String,
        collection: SkillCatalogCollection,
        commit: String
    ) -> SkillCatalogEntry? {
        guard let markdown = try? String(contentsOf: folder.appendingPathComponent("SKILL.md"), encoding: .utf8),
            let skill = try? Skill.parseAnyFormat(from: markdown),
            !skill.name.trimmingCharacters(in: .whitespaces).isEmpty
        else { return nil }
        let files = packageFiles(in: folder)
        return SkillCatalogEntry(
            kind: .skill,
            repo: collection.repo,
            path: path,
            name: skill.name,
            summary: skill.description,
            category: category(for: skill, path: path, collection: collection),
            publisher: skill.author?.nilIfBlank ?? collection.publisher,
            license: skill.license ?? licenseFileName(in: files) ?? collection.license,
            compatibility: skill.compatibility,
            allowedTools: skill.allowedTools,
            keywords: skill.keywords,
            runsCode: files.contains { $0.hasPrefix("scripts/") || isScript($0) },
            files: Array(files.prefix(maxListedFiles)),
            skillCount: nil,
            packExtras: nil,
            commit: commit,
            contentHash: contentHash(of: folder),
            homepage: nil
        )
    }

    /// Declared category, else the category folder a skill sits in
    /// (`skills/engineering/tdd`), else the collection's default.
    static func category(for skill: Skill, path: String, collection: SkillCatalogCollection) -> String? {
        if let declared = skill.category?.nilIfBlank { return declared.lowercased() }
        let parts = path.split(separator: "/").map(String.init)
        if parts.count >= 3, let parent = parts.dropLast().last, parent.lowercased() != "skills" {
            return parent.lowercased()
        }
        return collection.defaultCategory
    }

    static func packageFiles(in folder: URL) -> [String] {
        let fm = FileManager.default
        let base = folder.standardizedFileURL
        guard
            let walker = fm.enumerator(
                at: base, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [])
        else { return [] }
        var files: [String] = []
        for case let url as URL in walker {
            let name = url.lastPathComponent
            if name.hasPrefix(".") || skippedFolders.contains(name) {
                walker.skipDescendants()
                continue
            }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
            let path = relativePath(of: url.standardizedFileURL, in: base)
            if path != "SKILL.md" { files.append(path) }
        }
        return files.sorted()
    }

    /// SHA-256 over every file's path and bytes, in path order. Same files,
    /// same hash, whatever the repository commit.
    static func contentHash(of folder: URL) -> String {
        var hasher = SHA256()
        let base = folder.standardizedFileURL
        for path in ["SKILL.md"] + packageFiles(in: folder) {
            hasher.update(data: Data(path.utf8))
            hasher.update(data: Data([0]))
            if let data = try? Data(contentsOf: base.appendingPathComponent(path)) {
                hasher.update(data: data)
            }
            hasher.update(data: Data([0]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func isScript(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["py", "sh", "bash", "zsh", "js", "mjs", "cjs", "ts", "rb", "pl"].contains(ext)
    }

    private static func licenseFileName(in files: [String]) -> String? {
        files.first { $0.uppercased().hasPrefix("LICENSE") } != nil ? "See LICENSE file" : nil
    }

    static func relativePath(of url: URL, in base: URL) -> String {
        let full = url.path
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard full.hasPrefix(prefix) else { return "" }
        return String(full.dropFirst(prefix.count))
    }

    /// Pack entries for a marketplace collection.
    static func packEntries(
        catalog: MarketplaceCatalog,
        collection: SkillCatalogCollection,
        commit: String
    ) -> (entries: [SkillCatalogEntry], packs: [String: MarketplacePlugin]) {
        let importability = ClaudeMarketplaceImportabilityCatalog.bundled
        let isOfficial = collection.id == officialPacksRepo
        var entries: [SkillCatalogEntry] = []
        var packs: [String: MarketplacePlugin] = [:]
        for plugin in catalog.entries {
            if isOfficial, importability.isNonImportable(name: plugin.name) { continue }
            let preview = importability.trustPreview(for: plugin, marketplaceRepo: catalog.repo)
            if preview.importabilityStatus == .blocked { continue }
            let summary = isOfficial ? preview.componentSummary : nil
            let extras = summary.map(packExtras(for:))
            entries.append(
                SkillCatalogEntry(
                    kind: .pack,
                    repo: collection.repo,
                    path: plugin.name,
                    name: plugin.name.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }
                        .joined(separator: " "),
                    summary: plugin.description ?? "",
                    category: plugin.category?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfBlank
                        ?? collection.defaultCategory,
                    publisher: plugin.author?.name?.nilIfBlank ?? collection.publisher,
                    license: plugin.license ?? collection.license,
                    compatibility: nil,
                    allowedTools: nil,
                    keywords: plugin.keywords ?? [],
                    runsCode: summary?.mcp == true,
                    files: [],
                    skillCount: summary.map { $0.skills.count },
                    packExtras: extras?.nilIfBlank,
                    commit: commit,
                    contentHash: plugin.version,
                    homepage: plugin.homepage
                ))
            packs[plugin.name] = plugin
        }
        return (entries.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }, packs)
    }

    private static func packExtras(for summary: ClaudeMarketplaceImportabilityCatalog.ComponentSummary) -> String {
        var parts: [String] = []
        if !summary.commands.isEmpty {
            parts.append(summary.commands.count == 1 ? "1 command" : "\(summary.commands.count) commands")
        }
        if !summary.agents.isEmpty {
            parts.append(summary.agents.count == 1 ? "1 agent" : "\(summary.agents.count) agents")
        }
        if summary.mcp { parts.append("a connection") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Search

enum SkillCatalogSearch {
    struct Match: Sendable {
        let entry: SkillCatalogEntry
        let score: Double
    }

    /// Words that carry no meaning in an agent's search sentence.
    static let fillerWords: Set<String> = [
        "a", "an", "and", "are", "be", "can", "do", "for", "from", "help", "how", "in", "into", "is",
        "it", "me", "my", "need", "of", "on", "or", "out", "please", "skill", "skills", "that", "the",
        "this", "to", "use", "using", "want", "with", "you", "your",
    ]

    /// On-device lexical ranking: name terms weigh most, then keywords and
    /// category, then the description. Every query term must appear
    /// somewhere, so "pdf forms" does not return every forms skill. `loose`
    /// drops filler words, needs at least half the terms, and asks for a
    /// name or keyword hit, for an agent's search sentence.
    static func search(
        _ query: String,
        in entries: [SkillCatalogEntry],
        limit: Int = 50,
        loose: Bool = false
    ) -> [Match] {
        var terms = tokens(query)
        if loose { terms = terms.filter { !fillerWords.contains($0) } }
        guard !terms.isEmpty else { return [] }
        var matches: [Match] = []
        for entry in entries {
            let name = Set(tokens(entry.name + " " + entry.slug))
            let tags = Set(tokens((entry.keywords + [entry.category ?? ""]).joined(separator: " ")))
            let body = Set(tokens(entry.summary + " " + entry.publisher))
            var score = 0.0
            var found = 0
            var strongest = 0.0
            for term in terms {
                var best = 0.0
                if name.contains(term) {
                    best = 3
                } else if name.contains(where: { $0.hasPrefix(term) }) {
                    best = 2.5
                } else if tags.contains(term) || tags.contains(where: { $0.hasPrefix(term) }) {
                    best = 2
                } else if body.contains(term) || body.contains(where: { $0.hasPrefix(term) }) {
                    best = 1
                }
                if best == 0, !loose { break }
                if best > 0 { found += 1 }
                strongest = max(strongest, best)
                score += best
            }
            if loose {
                guard found * 2 >= terms.count, strongest >= 2 else { continue }
            } else {
                guard found == terms.count else { continue }
            }
            if entry.name.lowercased() == query.lowercased().trimmingCharacters(in: .whitespaces) { score += 3 }
            matches.append(Match(entry: entry, score: score / Double(terms.count)))
        }
        return Array(
            matches.sorted {
                $0.score != $1.score
                    ? $0.score > $1.score
                    : $0.entry.name.localizedCaseInsensitiveCompare($1.entry.name) == .orderedAscending
            }
            .prefix(limit))
    }

    static func tokens(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
    }
}

extension String {
    fileprivate var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
