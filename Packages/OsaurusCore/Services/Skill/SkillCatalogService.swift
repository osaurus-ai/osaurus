//
//  SkillCatalogService.swift
//  osaurus
//
//  One place for the public skills catalog: which collections are on, the
//  cached index of each, on-device search, and the single Add path for
//  skills and packs. Skills are added at the commit the index recorded,
//  and an update is offered only when that skill's own files changed.
//

import Foundation

/// What a pasted link turned out to hold.
public struct SkillCatalogLinkPreview: Sendable {
    public let collection: SkillCatalogCollection
    public let entries: [SkillCatalogEntry]
    /// The link pointed inside the repository, so keeping the whole
    /// collection in Browse would add more than was shown.
    public let isScoped: Bool
}

public enum SkillCatalogError: LocalizedError, Equatable {
    case notInCatalog
    case nothingFound
    case missingFolder(String)
    case nothingToAdd(String)

    public var errorDescription: String? {
        switch self {
        case .notInCatalog:
            return L("This item is no longer in the catalog. Refresh and try again.")
        case .nothingFound:
            return L("No skills were found at that link.")
        case .missingFolder(let path):
            return L("The skill folder \(path) was not found in the download.")
        case .nothingToAdd(let name):
            return L("\(name) has nothing Osaurus can add.")
        }
    }
}

@MainActor
public final class SkillCatalogService: ObservableObject {
    public internal(set) static var shared = SkillCatalogService()

    /// Bundled collections first, then the ones the user added.
    @Published public private(set) var collections: [SkillCatalogCollection] = []
    /// Entries of collections that are on.
    @Published public private(set) var entries: [SkillCatalogEntry] = []
    @Published public private(set) var isRefreshing = false
    /// Last failure per collection id, in plain words.
    @Published public private(set) var failures: [String: String] = [:]
    /// GitHub refused a request for rate limiting; the settings sheet then
    /// shows the sign-in row.
    @Published public private(set) var isRateLimited = false
    /// Entries with an add, update, or remove in flight.
    @Published public private(set) var busyEntryIds: Set<String> = []
    /// Report from the last pack added, when something in it still needs
    /// the person (a connection to sign in to, a schedule to set). The
    /// Skills page shows it once and clears it.
    @Published public var lastPackReport: ClaudePluginInstallReport?
    /// Lets agents find catalog skills in search and ask to add them.
    @Published public var agentSuggestionsEnabled: Bool = true {
        didSet {
            guard agentSuggestionsEnabled != settings.agentSuggestions else { return }
            settings.agentSuggestions = agentSuggestionsEnabled
            SkillCatalogStore.saveSettings(settings)
        }
    }

    public let featuredIds: [String]

    /// Indexes stay current for this long before a refresh asks GitHub
    /// whether the collection moved.
    static let refreshInterval: TimeInterval = 6 * 60 * 60

    private let github: GitHubSkillService
    private let bundled: [SkillCatalogCollection]
    private var settings: SkillCatalogStore.Settings
    private var indexes: [String: SkillCatalogIndex] = [:]
    /// Indexes from links the user previewed but did not keep.
    private var linkIndexes: [String: SkillCatalogIndex] = [:]
    /// Collections served from a folder on this Mac instead of GitHub, by
    /// collection id. Never saved.
    private var localCollections: [String: (collection: SkillCatalogCollection, folder: URL)] = [:]
    private var hasLoadedCache = false

    init(github: GitHubSkillService = .shared, bundledList: SkillCatalogBundledList = .load()) {
        self.github = github
        self.bundled = bundledList.collections
        self.featuredIds = bundledList.featured
        self.settings = SkillCatalogStore.loadSettings()
        self.agentSuggestionsEnabled = settings.agentSuggestions
        rebuildCollections()
    }

    // MARK: - Loading

    /// Show cached indexes right away, then refresh the stale ones.
    public func loadIfNeeded() {
        loadCachedIndexes()
        Task { await refresh() }
    }

    /// Cached indexes only, no network. Agent search uses this so a chat
    /// turn never waits on GitHub.
    public func loadCachedIndexes() {
        guard !hasLoadedCache else { return }
        hasLoadedCache = true
        for collection in collections where indexes[collection.id] == nil {
            if let index = SkillCatalogStore.loadIndex(for: collection.repo) {
                indexes[collection.id] = index
            }
        }
        publishEntries()
    }

    /// Ask GitHub whether each collection moved and re-read the ones that
    /// did. `force` skips the freshness window.
    public func refresh(force: Bool = false) async {
        loadCachedIndexes()
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        let now = Date()
        var rateLimited = false
        for collection in collections where collection.enabled && localCollections[collection.id] == nil {
            if !force, let cached = indexes[collection.id],
                now.timeIntervalSince(cached.checkedAt) < Self.refreshInterval
            {
                continue
            }
            do {
                let index = try await Self.index(
                    collection, github: github, cached: indexes[collection.id])
                indexes[collection.id] = index
                SkillCatalogStore.saveIndex(index)
                failures[collection.id] = nil
            } catch let error as GitHubSkillError {
                if case .rateLimited = error { rateLimited = true }
                failures[collection.id] = error.localizedDescription
            } catch {
                failures[collection.id] = error.localizedDescription
            }
            publishEntries()
        }
        isRateLimited = rateLimited
    }

    /// Index `collection` at its current commit, reusing `cached` when the
    /// commit has not moved.
    nonisolated static func index(
        _ collection: SkillCatalogCollection,
        github: GitHubSkillService,
        cached: SkillCatalogIndex?,
        ref: String = "HEAD",
        scope: String = ""
    ) async throws -> SkillCatalogIndex {
        let commit = try await github.fetchCommit(owner: collection.owner, repo: collection.name, ref: ref)
        if var cached, cached.commit == commit, scope.isEmpty {
            cached.checkedAt = Date()
            return cached
        }
        switch collection.shape {
        case .packs:
            let catalog = try await github.fetchMarketplaceCatalog(
                from: "https://github.com/\(collection.repo)/tree/\(commit)")
            let built = SkillCatalogIndexer.packEntries(catalog: catalog, collection: collection, commit: commit)
            return SkillCatalogIndex(
                repo: collection.repo, commit: commit, branch: commit, checkedAt: Date(),
                entries: built.entries, packs: built.packs)
        case .skills:
            let snapshot = try await SkillCatalogSnapshot.download(repo: collection.repo, ref: commit)
            defer { snapshot.cleanup() }
            let entries = SkillCatalogIndexer.skillEntries(
                in: snapshot, collection: collection, commit: commit, under: scope)
            return SkillCatalogIndex(
                repo: collection.repo, commit: commit, branch: commit, checkedAt: Date(),
                entries: entries, packs: [:])
        }
    }

    private func publishEntries() {
        entries = collections.filter(\.enabled).flatMap { indexes[$0.id]?.entries ?? [] }
    }

    private func rebuildCollections() {
        let disabled = Set(settings.disabled.map { $0.lowercased() })
        var list = bundled.map { collection -> SkillCatalogCollection in
            var copy = collection
            copy.enabled = !disabled.contains(collection.id)
            return copy
        }
        for added in settings.added where !list.contains(where: { $0.id == added.id }) {
            var copy = added
            copy.isBundled = false
            list.append(copy)
        }
        for local in localCollections.values.map(\.collection).sorted(by: { $0.id < $1.id })
        where !list.contains(where: { $0.id == local.id }) {
            list.append(local)
        }
        collections = list
    }

    // MARK: - Local collections

    /// Serve a `skills` collection from `folder` (a checkout of the
    /// repository) for this session, so its skills can be found and added
    /// without GitHub. Returns how many skills it lists.
    @discardableResult
    public func serveLocally(_ collection: SkillCatalogCollection, from folder: URL) -> Int {
        loadCachedIndexes()
        var local = collection
        local.enabled = true
        local.isBundled = false
        let commit = "local"
        let entries = SkillCatalogIndexer.skillEntries(
            in: SkillCatalogSnapshot(root: folder, workDirectory: nil), collection: local, commit: commit)
        localCollections[local.id] = (local, folder)
        indexes[local.id] = SkillCatalogIndex(
            repo: local.repo, commit: commit, branch: commit, checkedAt: Date(), entries: entries, packs: [:])
        rebuildCollections()
        publishEntries()
        return entries.count
    }

    /// Stop serving a collection added with `serveLocally`. Skills already
    /// added from it stay installed.
    public func stopServingLocally(repo: String) {
        let id = repo.lowercased()
        guard localCollections.removeValue(forKey: id) != nil else { return }
        indexes[id] = nil
        rebuildCollections()
        publishEntries()
    }

    // MARK: - Browsing

    public var featured: [SkillCatalogEntry] {
        let byId = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return featuredIds.compactMap { byId[$0] }
    }

    /// Categories present in the enabled collections, most used first.
    public var categories: [(key: String, count: Int)] {
        var counts: [String: Int] = [:]
        for entry in entries { counts[entry.categoryKey, default: 0] += 1 }
        return counts.map { (key: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.key < $1.key }
    }

    public func search(_ query: String, limit: Int = 200) -> [SkillCatalogEntry] {
        SkillCatalogSearch.search(query, in: entries, limit: limit).map(\.entry)
    }

    public func entry(id: String) -> SkillCatalogEntry? {
        entries.first { $0.id == id } ?? linkIndexes.values.lazy.flatMap(\.entries).first { $0.id == id }
    }

    public func entryCount(for collectionId: String) -> Int? {
        indexes[collectionId.lowercased()]?.entries.count
    }

    public func collection(for entry: SkillCatalogEntry) -> SkillCatalogCollection? {
        collections.first { $0.id == entry.repo.lowercased() }
    }

    /// What a pack ships, from the bundled classification. Nil for packs
    /// the classification does not cover.
    public func packContents(for entry: SkillCatalogEntry) -> ClaudeMarketplaceImportabilityCatalog.ComponentSummary? {
        guard entry.kind == .pack, entry.repo.lowercased() == SkillCatalogIndexer.officialPacksRepo else { return nil }
        let key = entry.repo.lowercased()
        guard let plugin = (indexes[key] ?? linkIndexes[key])?.packs[entry.path] else { return nil }
        return ClaudeMarketplaceImportabilityCatalog.bundled.trustPreview(for: plugin).componentSummary
    }

    /// Skills an added pack installed. The bundled summary describes the pack
    /// when Osaurus shipped and can lag a pack that lives in its own repository.
    public func installedPackSkillNames(for entry: SkillCatalogEntry) -> [String]? {
        guard let id = packId(for: entry) else { return nil }
        let names = SkillManager.shared.pluginSkills(for: id).map(\.name)
        return names.isEmpty ? nil : names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// A skill's instructions at the indexed commit, read on demand for the
    /// detail page.
    public func instructions(for entry: SkillCatalogEntry) async -> String? {
        guard entry.kind == .skill else { return nil }
        let parts = entry.repo.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return nil }
        let repo = GitHubRepo(owner: parts[0], name: parts[1], branch: entry.commit ?? "HEAD", hasExplicitRef: true)
        guard let markdown = try? await github.fetchFileContent(from: repo, path: "\(entry.path)/SKILL.md") else {
            return nil
        }
        return (try? Skill.parseAnyFormat(from: markdown))?.instructions ?? markdown
    }

    // MARK: - Collections

    public func setCollection(_ id: String, enabled: Bool) {
        let key = id.lowercased()
        if let index = settings.added.firstIndex(where: { $0.id == key }) {
            settings.added[index].enabled = enabled
        } else if enabled {
            settings.disabled.removeAll { $0.lowercased() == key }
        } else if !settings.disabled.contains(where: { $0.lowercased() == key }) {
            settings.disabled.append(key)
        }
        SkillCatalogStore.saveSettings(settings)
        rebuildCollections()
        publishEntries()
        if enabled, indexes[key] == nil { Task { await refresh() } }
    }

    /// Keep a previewed link's repository in Browse.
    public func keepCollection(from preview: SkillCatalogLinkPreview) {
        let key = preview.collection.id
        guard !collections.contains(where: { $0.id == key }) else {
            setCollection(key, enabled: true)
            return
        }
        var collection = preview.collection
        collection.enabled = true
        collection.isBundled = false
        settings.added.append(collection)
        SkillCatalogStore.saveSettings(settings)
        if !preview.isScoped, let index = linkIndexes.removeValue(forKey: key) {
            indexes[key] = index
            SkillCatalogStore.saveIndex(index)
        }
        rebuildCollections()
        publishEntries()
        if indexes[key] == nil { Task { await refresh(force: true) } }
    }

    public func removeCollection(_ id: String) {
        let key = id.lowercased()
        guard let collection = settings.added.first(where: { $0.id == key }) else { return }
        settings.added.removeAll { $0.id == key }
        SkillCatalogStore.saveSettings(settings)
        SkillCatalogStore.removeIndex(for: collection.repo)
        indexes[key] = nil
        failures[key] = nil
        rebuildCollections()
        publishEntries()
    }

    // MARK: - Links

    /// Read a GitHub link or `owner/repo` and list what it holds. A
    /// marketplace with several plugins reads as packs; anything with
    /// `SKILL.md` folders reads as skills.
    public func preview(link: String) async throws -> SkillCatalogLinkPreview {
        let parsed = try github.parseGitHubURL(link)
        let repo = "\(parsed.owner)/\(parsed.name)"
        let ref = parsed.hasExplicitRef ? parsed.branch : "HEAD"
        let scope = parsed.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let known = collections.first { $0.id == repo.lowercased() }
        var collection =
            known
            ?? SkillCatalogCollection(
                repo: repo, title: parsed.name, publisher: parsed.owner, shape: .skills)

        do {
            if known == nil, scope.isEmpty, try await hasMultiPluginMarketplace(parsed, ref: ref) {
                collection.shape = .packs
            }
            var index = try await Self.index(
                collection, github: github, cached: nil, ref: ref,
                scope: collection.shape == .skills ? scope : "")
            if index.entries.isEmpty, collection.shape == .skills, known == nil, scope.isEmpty {
                collection.shape = .packs
                index = try await Self.index(collection, github: github, cached: nil, ref: ref)
            }
            guard !index.entries.isEmpty else { throw SkillCatalogError.nothingFound }
            isRateLimited = false
            linkIndexes[collection.id] = index
            return SkillCatalogLinkPreview(collection: collection, entries: index.entries, isScoped: !scope.isEmpty)
        } catch let error as GitHubSkillError {
            if case .rateLimited = error { isRateLimited = true }
            if case .noMarketplaceFile = error { throw SkillCatalogError.nothingFound }
            throw error
        }
    }

    private func hasMultiPluginMarketplace(_ repo: GitHubRepo, ref: String) async throws -> Bool {
        do {
            let catalog = try await github.fetchMarketplaceCatalog(
                from: "https://github.com/\(repo.owner)/\(repo.name)/tree/\(ref)")
            return catalog.entries.count > 1
        } catch let error as GitHubSkillError {
            if case .rateLimited = error { throw error }
            return false
        }
    }

    // MARK: - Installed state

    public func installedSkill(for entry: SkillCatalogEntry) -> Skill? {
        guard entry.kind == .skill else { return nil }
        return SkillManager.shared.skills.first { skill in
            guard let source = skill.source else { return false }
            return source.repo.lowercased() == entry.repo.lowercased() && source.path == entry.path
        }
    }

    public func packId(for entry: SkillCatalogEntry) -> String? {
        guard entry.kind == .pack else { return nil }
        let parts = entry.repo.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return nil }
        return ClaudePluginInstaller.pluginId(repo: GitHubRepo(owner: parts[0], name: parts[1]), pluginName: entry.path)
    }

    public func isAdded(_ entry: SkillCatalogEntry) -> Bool {
        switch entry.kind {
        case .skill:
            return installedSkill(for: entry) != nil
        case .pack:
            guard let id = packId(for: entry) else { return false }
            return ClaudePluginManifestStore.load(pluginId: id) != nil
                || SkillManager.shared.skills.contains { $0.pluginId == id }
        }
    }

    /// Catalog entry a skill was added from, when its collection is indexed.
    public func entry(for skill: Skill) -> SkillCatalogEntry? {
        guard let source = skill.source, let path = source.path else { return nil }
        let key = source.repo.lowercased()
        let index = indexes[key] ?? linkIndexes[key]
        return index?.entries.first { $0.kind == .skill && $0.path == path }
    }

    /// Catalog entry for an installed pack.
    public func packEntry(forPluginId pluginId: String) -> SkillCatalogEntry? {
        entries.first { $0.kind == .pack && packId(for: $0) == pluginId }
    }

    public func hasUpdate(_ skill: Skill) -> Bool {
        guard let entry = entry(for: skill), let latest = entry.contentHash else { return false }
        return skill.source?.contentHash != latest
    }

    public func packHasUpdate(pluginId: String) -> Bool {
        guard let entry = packEntry(forPluginId: pluginId),
            let snapshot = ClaudePluginManifestStore.load(pluginId: pluginId)
        else { return false }
        return GitHubSkillService.ClaudePluginVersionResolver.hasUpdate(
            installed: snapshot.version, available: entry.contentHash)
    }

    public var skillsWithUpdates: [Skill] {
        SkillManager.shared.skills.filter { !$0.isBuiltIn && !$0.isFromPlugin && hasUpdate($0) }
    }

    public var packsWithUpdates: [String] {
        Set(SkillManager.shared.skills.compactMap(\.pluginId)).filter(packHasUpdate).sorted()
    }

    // MARK: - Add, update, remove

    /// Add a skill or pack. Adding an entry that is already added updates
    /// it in place. Returns the skills it added.
    @discardableResult
    public func add(_ entry: SkillCatalogEntry) async throws -> [Skill] {
        busyEntryIds.insert(entry.id)
        defer { busyEntryIds.remove(entry.id) }
        switch entry.kind {
        case .skill:
            return [try await addSkill(entry)]
        case .pack:
            return try await addPack(entry)
        }
    }

    private func addSkill(_ entry: SkillCatalogEntry) async throws -> Skill {
        let snapshot: SkillCatalogSnapshot
        if let local = localCollections[entry.repo.lowercased()] {
            snapshot = SkillCatalogSnapshot(root: local.folder, workDirectory: nil)
        } else {
            snapshot = try await SkillCatalogSnapshot.download(repo: entry.repo, ref: entry.commit ?? "HEAD")
        }
        defer { snapshot.cleanup() }
        guard let folder = snapshot.folder(entry.path) else { throw SkillCatalogError.missingFolder(entry.path) }
        let source = SkillSource(
            repo: entry.repo, path: entry.path, commit: entry.commit,
            contentHash: SkillCatalogIndexer.contentHash(of: folder))
        return try await SkillManager.shared.installSkill(
            fromDirectory: folder, replacing: installedSkill(for: entry), source: source, besideExisting: true)
    }

    private func addPack(_ entry: SkillCatalogEntry) async throws -> [Skill] {
        let key = entry.repo.lowercased()
        guard let index = indexes[key] ?? linkIndexes[key], let plugin = index.packs[entry.path] else {
            throw SkillCatalogError.notInCatalog
        }
        let parts = entry.repo.split(separator: "/").map(String.init)
        guard parts.count == 2 else { throw SkillCatalogError.notInCatalog }
        let repo = GitHubRepo(owner: parts[0], name: parts[1], branch: index.branch, hasExplicitRef: true)
        let manifest = try await github.resolveManifest(rootRepo: repo, entry: plugin)
        guard manifest.hasImportableComponents else { throw SkillCatalogError.nothingToAdd(entry.name) }
        let selection = ClaudePluginSelection(manifest: manifest)
        let report = await SkillManager.shared.batchUpdates {
            await ClaudePluginInstaller.shared.install(selections: [selection], from: repo)
        }
        if !report.hasAnyImports {
            throw SkillCatalogError.nothingToAdd(report.perPlugin.first?.errors.first ?? entry.name)
        }
        lastPackReport = report
        let pluginId = ClaudePluginInstaller.pluginId(repo: repo, pluginName: manifest.name)
        return SkillManager.shared.skills.filter { $0.pluginId == pluginId }
    }

    /// Re-add a skill from its collection's current index.
    @discardableResult
    public func update(_ skill: Skill) async throws -> Skill {
        guard let entry = entry(for: skill) else { throw SkillCatalogError.notInCatalog }
        busyEntryIds.insert(entry.id)
        defer { busyEntryIds.remove(entry.id) }
        return try await addSkill(entry)
    }

    public func updatePack(pluginId: String) async throws {
        guard let entry = packEntry(forPluginId: pluginId) else { throw SkillCatalogError.notInCatalog }
        try await add(entry)
    }

    /// Update everything with an update. Returns the names that failed.
    @discardableResult
    public func updateAll() async -> [String] {
        var failed: [String] = []
        for skill in skillsWithUpdates {
            do { try await update(skill) } catch { failed.append(skill.name) }
        }
        for pluginId in packsWithUpdates {
            do { try await updatePack(pluginId: pluginId) } catch {
                failed.append(packEntry(forPluginId: pluginId)?.name ?? pluginId)
            }
        }
        return failed
    }

    public func remove(_ entry: SkillCatalogEntry) async {
        busyEntryIds.insert(entry.id)
        defer { busyEntryIds.remove(entry.id) }
        switch entry.kind {
        case .skill:
            if let skill = installedSkill(for: entry) { _ = await SkillManager.shared.delete(id: skill.id) }
        case .pack:
            if let id = packId(for: entry) {
                _ = await SkillManager.shared.batchUpdates {
                    await ClaudePluginInstaller.shared.uninstall(pluginId: id)
                }
            }
        }
    }

    // MARK: - Agent suggestions

    /// Skills from the catalog that are not added yet, for an agent's
    /// search. Packs are left out: they can bring connections and commands,
    /// which a person should pick from the Skills page.
    public func suggestions(for query: String, limit: Int) -> [SkillCatalogEntry] {
        suggestions(for: [query], limit: limit)
    }

    /// Catalog skills not yet added that match any of `queries`, best first.
    /// Agent queries are sentences, so matching is looser than Browse search:
    /// filler words are ignored and most, not all, terms must match.
    public func suggestions(for queries: [String], limit: Int) -> [SkillCatalogEntry] {
        guard agentSuggestionsEnabled, limit > 0 else { return [] }
        loadCachedIndexes()
        let candidates = entries.filter { $0.kind == .skill && !isAdded($0) }
        var best: [String: SkillCatalogSearch.Match] = [:]
        for query in queries {
            for match in SkillCatalogSearch.search(query, in: candidates, limit: limit * 3, loose: true)
            where (best[match.entry.id]?.score ?? -1) < match.score {
                best[match.entry.id] = match
            }
        }
        return best.values
            .sorted {
                $0.score != $1.score
                    ? $0.score > $1.score
                    : $0.entry.name.localizedCaseInsensitiveCompare($1.entry.name) == .orderedAscending
            }
            .prefix(limit)
            .map(\.entry)
    }
}
