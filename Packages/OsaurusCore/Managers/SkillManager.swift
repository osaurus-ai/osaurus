//
//  SkillManager.swift
//  osaurus
//
//  Manages skill lifecycle - loading, saving, and catalog generation.
//

import Foundation
import Observation
import SwiftUI

public enum SkillFileError: Error, LocalizedError, Sendable {
    case cannotModifyBuiltIn
    case cannotModifyPluginSkill
    case skillNotFound
    case exportFailed
    case invalidSkillArchive
    case archiveTooLarge(limitBytes: Int64)
    case archiveEntryTooLarge(path: String, limitBytes: Int64)
    case archiveEntryLimitExceeded(limit: Int)
    case archiveEntryTooDeep(path: String, limit: Int)
    case archiveEntryEscapes(path: String)
    case archiveEntryUnsupported(path: String)
    case archiveListingFailed(String)
    case skillAlreadyExists(name: String)
    case skillImportCopyFailed(path: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .cannotModifyBuiltIn: return L("Cannot modify built-in skills")
        case .cannotModifyPluginSkill: return L("Cannot modify plugin-provided skills")
        case .skillNotFound: return L("Skill not found")
        case .exportFailed: return L("Failed to export skill")
        case .invalidSkillArchive: return L("Invalid skill archive - SKILL.md not found")
        case .archiveTooLarge(let limitBytes):
            return L("Skill archive is larger than the \(Self.formatBytes(limitBytes)) limit")
        case .archiveEntryTooLarge(let path, let limitBytes):
            return L("Skill archive entry \"\(path)\" is larger than the \(Self.formatBytes(limitBytes)) limit")
        case .archiveEntryLimitExceeded(let limit):
            return L("Skill archive contains more than \(limit) entries")
        case .archiveEntryTooDeep(let path, let limit):
            return L("Skill archive entry \"\(path)\" is deeper than the \(limit)-level limit")
        case .archiveEntryEscapes(let path):
            return L("Skill archive entry \"\(path)\" escapes the archive root")
        case .archiveEntryUnsupported(let path):
            return L("Skill archive entry \"\(path)\" is not a regular file or directory")
        case .archiveListingFailed(let details):
            let suffix = details.isEmpty ? "" : ": \(details)"
            return L("Could not inspect skill archive\(suffix)")
        case .skillAlreadyExists(let name):
            return L("A skill named \"\(name)\" already exists")
        case .skillImportCopyFailed(let path, let reason):
            return L("Could not import skill file \"\(path)\": \(reason)")
        }
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return "\(bytes / 1024) KB" }
        return "\(bytes / (1024 * 1024)) MB"
    }
}

@Observable
@MainActor
public final class SkillManager {
    public static let shared = SkillManager()

    public private(set) var skills: [Skill] = []
    public private(set) var isRefreshing = false
    /// False until the first load finishes. Until then `skills` is empty
    /// because nothing was read, not because nothing is installed.
    public private(set) var hasLoaded = false

    private init() {
        Task { await refresh() }
    }

    /// Returns once `skills` holds what is installed.
    public func waitUntilLoaded() async {
        if !hasLoaded { await refresh() }
    }

    /// Puts the manager back to how it is before its first load.
    func _unloadForTests() {
        skills = []
        hasLoaded = false
    }

    // MARK: - CRUD

    public func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        skills = await SkillStore.loadAll()
        hasLoaded = true
        if DefaultAgentConfigurationStore.currentOrchestratorMode == .agent {
            CapabilityIndexIdleRebuilder.shared.installedSetChanged()
        }
    }

    // MARK: - Batch Updates

    /// Depth counter so nested batches collapse to a single trailing refresh.
    private var batchDepth = 0
    /// Skills saved during a batch, so `skill(for:)` (and the file-attachment
    /// helpers) can resolve a just-saved skill without a full `refresh()`.
    private var batchStagedSkills: [UUID: Skill] = [:]

    private var isBatching: Bool { batchDepth > 0 }

    /// Run `body` as a bulk mutation: per-operation refreshes are suppressed
    /// and `skills` is reloaded once when the outermost batch finishes. The
    /// Claude plugin installer otherwise saves 170+ skills one-by-one, making
    /// the Skills view flash as it re-renders the list on every save.
    @discardableResult
    public func batchUpdates<T>(_ body: () async -> T) async -> T {
        batchDepth += 1
        let result = await body()
        batchDepth -= 1
        if batchDepth == 0 {
            batchStagedSkills.removeAll()
            await refresh()
        }
        return result
    }

    /// `refresh()` unless a bulk batch is in flight (see `batchUpdates`).
    private func refreshUnlessBatching() async {
        guard !isBatching else { return }
        await refresh()
    }

    @discardableResult
    public func create(
        name: String,
        description: String = "",
        version: String = "1.0.0",
        author: String? = nil,
        category: String? = nil,
        keywords: [String] = [],
        instructions: String = ""
    ) async -> Skill {
        var skill = Skill(
            name: name,
            description: description,
            version: version,
            author: author,
            category: category,
            keywords: keywords,
            instructions: instructions
        )
        skill.directoryName = await SkillStore.save(skill)
        await refresh()

        Task { await SkillSearchService.shared.indexSkill(skill) }
        return skill
    }

    public func update(_ skill: Skill) async {
        guard !skill.isBuiltIn && !skill.isFromPlugin else { return }
        var updated = skill
        updated.updatedAt = Date()
        if updated.directoryName == nil {
            updated.directoryName = skills.first(where: { $0.id == skill.id })?.directoryName
        }
        await SkillStore.save(updated)
        await refresh()

        Task { await SkillSearchService.shared.indexSkill(updated) }
    }

    @discardableResult
    public func delete(id: UUID) async -> Bool {
        // Prevent deleting plugin-provided skills
        if let skill = skill(for: id), skill.isFromPlugin { return false }
        let result = await SkillStore.delete(id: id)
        if result {
            await refresh()

            Task { await SkillSearchService.shared.removeSkill(id: id) }
        }
        return result
    }

    // MARK: - Plugin Skills

    /// Register a skill from a plugin. If a skill with the same pluginId and name already exists, update it.
    ///
    /// Most plugins ship a `SKILL.md` with no id, so each launch parses it
    /// under a new one. The installed copy keeps its id and folder, and
    /// copies earlier launches left behind are removed.
    public func registerPluginSkill(_ skill: Skill) async {
        await waitUntilLoaded()
        let slug = Skill.agentSkillsSlug(for: skill.name)
        let installed = skills.filter {
            $0.pluginId == skill.pluginId && Skill.agentSkillsSlug(for: $0.name) == slug
        }
        // The first copy has the shortest folder name: `fetch`, then `fetch-2`.
        let kept = installed.first { $0.id == skill.id } ?? installed.min {
            let (a, b) = ($0.directoryName ?? "", $1.directoryName ?? "")
            return (a.count, a) < (b.count, b)
        }

        var registered = skill
        if let kept {
            registered = skill.importedCopy(
                id: kept.id, createdAt: kept.createdAt, directoryName: kept.directoryName, pluginId: skill.pluginId)
            for copy in installed where copy.id != kept.id {
                _ = await SkillStore.delete(id: copy.id)
                Task { await SkillSearchService.shared.removeSkill(id: copy.id) }
            }
        }
        registered.directoryName = await SkillStore.save(registered) ?? registered.directoryName
        await refresh()
        Self.moveAllowListEntries(from: installed, to: registered)

        let indexed = registered
        Task { await SkillSearchService.shared.indexSkill(indexed) }
    }

    /// Agents that listed a copy by its own folder (`fetch/fetch-3`) keep the
    /// skill under the folder it has now.
    private static func moveAllowListEntries(from copies: [Skill], to skill: Skill) {
        for var agent in AgentManager.shared.agents where !agent.isBuiltIn {
            guard let names = agent.skillNames else { continue }
            var updated: [String] = []
            for name in names {
                let moved = !skill.matchesAllowListEntry(name) && copies.contains { $0.matchesAllowListEntry(name) }
                let entry = moved ? skill.qualifiedName : name
                if !moved || !updated.contains(entry) { updated.append(entry) }
            }
            guard updated != names else { continue }
            agent.skillNames = updated
            AgentManager.shared.update(agent)
        }
    }

    /// Remove all skills associated with a plugin
    public func unregisterPluginSkills(pluginId: String) async {
        let pluginSkillIds = skills.filter { $0.pluginId == pluginId }.map { $0.id }
        for id in pluginSkillIds {
            _ = await SkillStore.delete(id: id)
            Task { await SkillSearchService.shared.removeSkill(id: id) }
        }
        if !pluginSkillIds.isEmpty {
            await refresh()

        }
    }

    /// Returns all skills belonging to a specific plugin
    public func pluginSkills(for pluginId: String) -> [Skill] {
        skills.filter { $0.pluginId == pluginId }
    }

    // MARK: - Lookup

    public func skill(for id: UUID) -> Skill? {
        if isBatching, let staged = batchStagedSkills[id] { return staged }
        return skills.first { $0.id == id }
    }

    /// Case-insensitive name lookup with deterministic collision resolution.
    ///
    /// Skill names are not unique — a user skill can shadow a built-in or a
    /// plugin skill. `skills` array order (built-ins first, then name) made
    /// `first(where:)` pick the *built-in* on a tie, which inverts the
    /// intuitive precedence: someone who deliberately authored a same-named
    /// skill wants theirs. Resolution order:
    ///   1. exact-case name match
    ///   2. user-authored (not built-in, not plugin)
    ///   3. built-in
    ///   4. plugin-provided
    ///   5. stable id tiebreak
    public func skill(named name: String) -> Skill? {
        Self.preferred(skills(named: name), for: name)
    }

    /// `skill(named:)` among the skills `agent` may use. A same-named skill
    /// outside the agent's list never shadows the one inside it.
    public func skill(named name: String, allowedBy agent: Agent?) -> Skill? {
        Self.preferred(skills(named: name).filter { agent?.allowsSkill($0) ?? true }, for: name)
    }

    private static func preferred(_ matches: [Skill], for name: String) -> Skill? {
        guard matches.count > 1 else { return matches.first }
        func tier(_ s: Skill) -> Int {
            if s.isFromPlugin { return 2 }
            return s.isBuiltIn ? 1 : 0
        }
        return matches.min { a, b in
            let aExact = a.name == name
            let bExact = b.name == name
            if aExact != bExact { return aExact }
            if tier(a) != tier(b) { return tier(a) < tier(b) }
            return a.id.uuidString < b.id.uuidString
        }
    }

    /// All skills sharing a (case-insensitive) name. More than one element
    /// means `skill(named:)` had to break a tie; callers that surface skills
    /// to the model can use this to disclose the ambiguity.
    ///
    /// Falls back to slug matching when no display name matches: the
    /// manifest advertises `skill/<Display Name>` but slash commands and
    /// on-disk directories surface the Agent Skills slug (`code-reviewer`),
    /// and models routinely copy that slug into `capabilities_load`. Both
    /// forms name the same skill, so resolve them to it instead of failing
    /// with `not found`. Exact display-name matches always win so a skill
    /// literally named "code-reviewer" is never shadowed by a slug.
    public func skills(named name: String) -> [Skill] {
        let lowered = name.lowercased()
        // Qualified names (`user/pdf`, `document-skills/pdf-2`) address one
        // skill exactly; they are what the model sees when names collide.
        if lowered.contains("/") {
            let qualified = skills.filter { $0.qualifiedName.lowercased() == lowered }
            if !qualified.isEmpty { return qualified }
        }
        let exact = skills.filter { $0.name.lowercased() == lowered }
        if !exact.isEmpty { return exact }

        let slug = Skill.agentSkillsSlug(for: name)
        guard !slug.isEmpty else { return [] }
        return skills.filter { candidate in
            if Skill.agentSkillsSlug(for: candidate.name) == slug { return true }
            return candidate.directoryName?.lowercased() == slug
        }
    }

    // MARK: - Import/Export

    @discardableResult
    public func importSkill(from data: Data) async throws -> Skill {
        // Fresh id / non-built-in flags on import, but KEEP everything the
        // author declared — `keywords` especially: they are the discovery
        // signal `SkillSearchService` indexes, and dropping them here
        // silently degraded `capabilities_discover` recall.
        var skill = try Skill.importFromJSON(data).importedCopy()
        skill.directoryName = await SkillStore.save(skill)
        await refresh()

        Task { await SkillSearchService.shared.indexSkill(skill) }
        return skill
    }

    @discardableResult
    public func importSkillFromMarkdown(_ content: String) async throws -> Skill {
        try await importSkillFromMarkdown(content, overwriteExisting: false)
    }

    @discardableResult
    public func importSkillFromMarkdown(_ content: String, overwriteExisting: Bool) async throws -> Skill {
        // Keep every declared field — see `importSkill(from:)`.
        let skill = try Skill.parseAnyFormat(from: content).importedCopy()
        try Self.installImportedSkill(skill, from: nil, overwriteExisting: overwriteExisting)
        await refresh()

        Task { await SkillSearchService.shared.indexSkill(skill) }
        return skill
    }

    /// Import multiple skills at once (batch import from GitHub)
    @discardableResult
    public func importSkillsFromMarkdown(_ skills: [Skill]) async -> [Skill] {
        var imported: [Skill] = []
        for parsedSkill in skills {
            // Keep every declared field — see `importSkill(from:)`.
            var skill = parsedSkill.importedCopy()
            skill.directoryName = await SkillStore.save(skill)
            imported.append(skill)
        }
        if !imported.isEmpty {
            await refresh()

            Task {
                for skill in imported {
                    await SkillSearchService.shared.indexSkill(skill)
                }
            }
        }
        return imported
    }

    /// Import skills that came from a plugin and preserve their `pluginId` so
    /// they can be grouped, re-registered on update, and uninstalled in bulk
    /// via `unregisterPluginSkills(pluginId:)`.
    ///
    /// Unlike `importSkillsFromMarkdown(_:)` this path:
    /// - Keeps `pluginId` (required for grouping/uninstall).
    /// - Keeps `category` and `keywords`.
    /// - Reuses the existing skill id when re-importing the same plugin skill.
    @discardableResult
    public func importSkillsPreservingPluginId(_ skills: [Skill]) async -> [Skill] {
        var imported: [Skill] = []
        for parsedSkill in skills {
            // Case-insensitive: SKILL.md stores the slug, which reloads
            // title-cased, so an exact match missed and every update of a
            // pack duplicated its skills.
            let existing = self.skills.first(where: {
                $0.pluginId == parsedSkill.pluginId
                    && $0.name.caseInsensitiveCompare(parsedSkill.name) == .orderedSame
            })

            // Re-import keeps the id and folder, so search entries and the
            // on-disk package stay attached to the same skill.
            var skill = parsedSkill.importedCopy(
                id: existing?.id ?? UUID(),
                createdAt: existing?.createdAt ?? Date(),
                directoryName: existing?.directoryName,
                pluginId: parsedSkill.pluginId
            )
            // The folder actually used: references and assets attached next
            // must land beside this SKILL.md, not in a same-named skill's.
            skill.directoryName = await SkillStore.save(skill) ?? skill.directoryName
            if isBatching { batchStagedSkills[skill.id] = skill }
            imported.append(skill)
        }
        if !imported.isEmpty {
            await refreshUnlessBatching()

            Task {
                for skill in imported {
                    await SkillSearchService.shared.indexSkill(skill)
                }
            }
        }
        return imported
    }

    public func exportSkill(_ skill: Skill) throws -> Data {
        try skill.exportToJSON()
    }

    public func exportSkillAsAgentSkills(_ skill: Skill) -> String {
        skill.toAgentSkillsFormat()
    }

    // MARK: - File Management

    public func addReference(to skillId: UUID, name: String, content: Data) async throws {
        guard let skill = skill(for: skillId), !skill.isBuiltIn else {
            throw SkillFileError.cannotModifyBuiltIn
        }
        try await SkillStore.addReference(to: skill, name: name, content: content)
        await refreshUnlessBatching()

    }

    public func addAsset(to skillId: UUID, name: String, content: Data) async throws {
        guard let skill = skill(for: skillId), !skill.isBuiltIn else {
            throw SkillFileError.cannotModifyBuiltIn
        }
        try await SkillStore.addAsset(to: skill, name: name, content: content)
        await refreshUnlessBatching()

    }

    public func removeFile(from skillId: UUID, relativePath: String) async throws {
        guard let skill = skill(for: skillId), !skill.isBuiltIn else {
            throw SkillFileError.cannotModifyBuiltIn
        }
        try await SkillStore.removeFile(from: skill, relativePath: relativePath)
        await refresh()

    }

    public func readFile(from skillId: UUID, relativePath: String) async throws -> Data {
        guard let skill = skill(for: skillId) else {
            throw SkillFileError.skillNotFound
        }
        return try await SkillStore.readFile(from: skill, relativePath: relativePath)
    }

    public func skillDirectory(for skillId: UUID) -> URL? {
        guard let skill = skill(for: skillId) else { return nil }
        return SkillStore.skillDirectory(for: skill)
    }

    // MARK: - ZIP Export/Import

    public func exportSkillAsZip(_ skill: Skill) async throws -> URL {
        try Task.checkCancellation()
        let skillDir = SkillStore.skillDirectory(for: skill)
        let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "\(skill.xplaceholder_agentSkillsNamex).zip"
        )
        try? FileManager.default.removeItem(at: zipURL)
        do {
            try await FileManager.default.zipItem(at: skillDir, to: zipURL)
            try Task.checkCancellation()
        } catch {
            if (error as? SkillArchiveProcessRunnerError) != .processTerminationIncomplete {
                try? FileManager.default.removeItem(at: zipURL)
            }
            throw error
        }
        guard FileManager.default.fileExists(atPath: zipURL.path) else {
            throw SkillFileError.exportFailed
        }
        return zipURL
    }

    @discardableResult
    public func importSkillFromZip(_ zipURL: URL) async throws -> Skill {
        let result = try await importSkillFromZip(zipURL, overwriteExisting: false)
        return result.skill
    }

    @discardableResult
    public func importSkillFromZip(
        _ zipURL: URL,
        overwriteExisting: Bool,
        policy: SkillImportPolicy = .default
    ) async throws -> SkillImportResult {
        let result = try await Self.performZipImport(
            zipURL,
            overwriteExisting: overwriteExisting,
            policy: policy
        )

        await refresh()

        Task { await SkillSearchService.shared.indexSkill(result.skill) }
        return result
    }

    /// Installs an unpacked skill folder (`SKILL.md` plus everything it
    /// ships) the same way a zip import lays it out.
    /// Passing `replacing` overwrites that skill in place and keeps its id,
    /// so search entries and anything holding the id stay attached.
    /// `source` records where the folder came from (repository, path,
    /// commit) so the library can name the publisher and check for updates.
    /// `besideExisting` places a new skill in a free folder (`pdf-2`) when
    /// its folder name is taken, so a catalog skill can sit next to a
    /// same-named one instead of failing.
    @discardableResult
    public func installSkill(
        fromDirectory directory: URL,
        replacing existing: Skill? = nil,
        source: SkillSource? = nil,
        besideExisting: Bool = false
    ) async throws -> Skill {
        if let existing, existing.isBuiltIn { throw SkillFileError.cannotModifyBuiltIn }
        if let existing, existing.isFromPlugin { throw SkillFileError.cannotModifyPluginSkill }
        let skill = try await Self.performDirectoryInstall(
            directory, replacing: existing, source: source, besideExisting: besideExisting)
        await refresh()
        Task { await SkillSearchService.shared.indexSkill(skill) }
        return skill
    }

    nonisolated private static func performDirectoryInstall(
        _ directory: URL, replacing existing: Skill?, source: SkillSource?, besideExisting: Bool
    ) async throws -> Skill {
        let markdown = directory.appendingPathComponent("SKILL.md")
        guard FileManager.default.fileExists(atPath: markdown.path) else { throw SkillFileError.invalidSkillArchive }
        let content = try String(contentsOf: markdown, encoding: .utf8)
        let parsed = try Skill.parseAnyFormat(from: content)
        let id = existing?.id ?? UUID()
        var directoryName = existing?.directoryName ?? parsed.xplaceholder_agentSkillsNamex
        if existing == nil, besideExisting {
            let probe = parsed.importedCopy(id: id, directoryName: directoryName)
            directoryName = SkillStore.availableDirectory(for: probe, preferred: directoryName).lastPathComponent
        }
        let skill = parsed.importedCopy(
            id: id,
            createdAt: existing?.createdAt ?? Date(),
            directoryName: directoryName,
            source: source ?? existing?.source
        )
        try installImportedSkill(skill, from: directory, overwriteExisting: existing != nil)
        return skill
    }

    /// Nonisolated async work runs off the main actor while preserving the
    /// caller task's cancellation state through validation and extraction.
    nonisolated private static func performZipImport(
        _ zipURL: URL,
        overwriteExisting: Bool,
        policy: SkillImportPolicy
    ) async throws -> SkillImportResult {
        try Task.checkCancellation()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString
        )
        var cleanupTransferredToReaper = false
        defer {
            if !cleanupTransferredToReaper {
                try? FileManager.default.removeItem(at: tempDir)
            }
        }

        try policy.validateArchiveBeforeExtraction(zipURL)
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        do {
            try await FileManager.default.unzipItem(at: zipURL, to: tempDir)
        } catch {
            if (error as? SkillArchiveProcessRunnerError) == .processTerminationIncomplete {
                cleanupTransferredToReaper = true
            }
            throw error
        }

        try Task.checkCancellation()
        let importPlan = try policy.scanExtractedTree(at: tempDir)
        let content = try String(contentsOf: importPlan.skillMarkdownURL, encoding: .utf8)
        let parsed = try Skill.parseAnyFormat(from: content)
        try Task.checkCancellation()

        let skill = parsed.importedCopy(directoryName: parsed.xplaceholder_agentSkillsNamex)

        try Self.installImportedSkill(
            skill,
            from: importPlan.skillRootURL,
            overwriteExisting: overwriteExisting,
            stagingBase: tempDir
        )

        let notes: [String]
        if importPlan.ignoredSkillMarkdownPaths.isEmpty {
            notes = []
        } else {
            let ignored = importPlan.ignoredSkillMarkdownPaths.joined(separator: ", ")
            notes = [
                L("Imported \(importPlan.selectedSkillMarkdownPath); ignored additional SKILL.md files: \(ignored)")
            ]
        }
        return SkillImportResult(skill: skill, notes: notes)
    }

    /// Agent Skills package folders the editor models. `scripts/` runs only
    /// inside the sandbox, from the agent's workspace copy.
    nonisolated static let packageSubdirectories = ["references", "assets", "scripts"]

    /// Everything a skill package ships besides `SKILL.md`. Published skills
    /// keep companion files at the top level (`forms.md`, `LICENSE.txt`) as
    /// well as in the spec folders, and their instructions name them by
    /// path, so an install keeps all of it.
    nonisolated static func packageEntries(in directory: URL) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [])) ?? []
        return entries.filter { entry in
            let name = entry.lastPathComponent
            return name != "SKILL.md" && !name.hasPrefix(".") && name != "__MACOSX"
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    nonisolated private static func installImportedSkill(
        _ skill: Skill,
        from sourceSkillRoot: URL?,
        overwriteExisting: Bool,
        stagingBase: URL = FileManager.default.temporaryDirectory
    ) throws {
        let fileManager = FileManager.default
        let destination = SkillStore.skillDirectory(for: skill)
        let stage = stagingBase.appendingPathComponent("skill-import-stage-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: stage) }

        try fileManager.createDirectory(at: stage, withIntermediateDirectories: true)
        try skill.toAgentSkillsFormatWithId().write(
            to: stage.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )

        if let sourceSkillRoot {
            for source in Self.packageEntries(in: sourceSkillRoot) {
                let name = source.lastPathComponent
                let values = try? source.resourceValues(
                    forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard values?.isSymbolicLink != true else {
                    throw SkillFileError.archiveEntryUnsupported(path: name)
                }
                let target = stage.appendingPathComponent(name)
                if values?.isDirectory == true {
                    try copyImportedSubdirectory(named: name, from: source, to: target)
                } else if values?.isRegularFile == true {
                    if Self.packageSubdirectories.contains(name) {
                        throw SkillFileError.skillImportCopyFailed(path: name, reason: L("Expected directory"))
                    }
                    do {
                        try fileManager.copyItem(at: source, to: target)
                    } catch {
                        throw SkillFileError.skillImportCopyFailed(path: name, reason: error.localizedDescription)
                    }
                } else {
                    throw SkillFileError.archiveEntryUnsupported(path: name)
                }
            }
        }

        try installStagedSkillDirectory(
            stage,
            to: destination,
            skillName: skill.name,
            overwriteExisting: overwriteExisting
        )
    }

    nonisolated private static func copyImportedSubdirectory(
        named name: String,
        from source: URL,
        to destination: URL
    ) throws {
        let fileManager = FileManager.default
        let sourceRoot = source.standardizedFileURL
        let destinationRoot = destination.standardizedFileURL
        try fileManager.createDirectory(at: destinationRoot, withIntermediateDirectories: true)

        guard
            let enumerator = fileManager.enumerator(
                at: sourceRoot,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: []
            )
        else {
            throw SkillFileError.skillImportCopyFailed(path: name, reason: L("Could not inspect directory"))
        }

        for case let entry as URL in enumerator {
            let relativePath = try relativePath(for: entry, in: sourceRoot)
            let importPath = "\(name)/\(relativePath)"
            do {
                let values = try entry.resourceValues(
                    forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
                )
                guard values.isSymbolicLink != true else {
                    throw SkillFileError.archiveEntryUnsupported(path: importPath)
                }

                let target = destinationRoot.appendingPathComponent(relativePath)
                try ensureContained(target, in: destinationRoot)

                if values.isDirectory == true {
                    try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
                } else if values.isRegularFile == true {
                    try fileManager.createDirectory(
                        at: target.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try fileManager.copyItem(at: entry, to: target)
                } else {
                    throw SkillFileError.archiveEntryUnsupported(path: importPath)
                }
            } catch let error as SkillFileError {
                throw error
            } catch {
                throw SkillFileError.skillImportCopyFailed(path: importPath, reason: error.localizedDescription)
            }
        }
    }

    nonisolated private static func installStagedSkillDirectory(
        _ stage: URL,
        to destination: URL,
        skillName: String,
        overwriteExisting: Bool
    ) throws {
        let fileManager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)

        var isDirectory: ObjCBool = false
        let exists = fileManager.fileExists(atPath: destination.path, isDirectory: &isDirectory)
        if exists {
            guard isDirectory.boolValue else {
                throw SkillFileError.skillImportCopyFailed(
                    path: destination.lastPathComponent,
                    reason: L("Destination exists and is not a directory")
                )
            }
            guard overwriteExisting else {
                throw SkillFileError.skillAlreadyExists(name: skillName)
            }
        }

        if !exists {
            try fileManager.moveItem(at: stage, to: destination)
            return
        }

        let backup = parent.appendingPathComponent(
            ".\(destination.lastPathComponent).import-backup-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.moveItem(at: destination, to: backup)
        do {
            try fileManager.moveItem(at: stage, to: destination)
            try? fileManager.removeItem(at: backup)
        } catch {
            try? fileManager.removeItem(at: destination)
            try? fileManager.moveItem(at: backup, to: destination)
            throw SkillFileError.skillImportCopyFailed(
                path: destination.lastPathComponent,
                reason: error.localizedDescription
            )
        }
    }

    nonisolated private static func relativePath(for fileURL: URL, in baseDirectory: URL) throws -> String {
        let fileComponents = fileURL.standardizedFileURL.pathComponents
        let baseComponents = baseDirectory.standardizedFileURL.pathComponents
        guard fileComponents.count > baseComponents.count,
            Array(fileComponents.prefix(baseComponents.count)) == baseComponents
        else {
            throw SkillFileError.archiveEntryEscapes(path: fileURL.path)
        }
        return fileComponents.dropFirst(baseComponents.count).joined(separator: "/")
    }

    nonisolated private static func ensureContained(_ fileURL: URL, in baseDirectory: URL) throws {
        let fileComponents = fileURL.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let baseComponents = baseDirectory.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard fileComponents.count >= baseComponents.count,
            Array(fileComponents.prefix(baseComponents.count)) == baseComponents
        else {
            throw SkillFileError.archiveEntryEscapes(path: fileURL.path)
        }
    }

    // MARK: - Catalog & Instructions

    public func loadInstructions(for skillNames: [String]) async -> [String: String] {
        var result: [String: String] = [:]
        for name in skillNames {
            if let skill = skill(named: name) {
                result[name] = await buildFullInstructions(for: skill)
            }
        }
        return result
    }

    public func loadInstructions(forIds ids: [UUID]) async -> [UUID: String] {
        var result: [UUID: String] = [:]
        for id in ids {
            if let skill = skill(for: id) {
                result[id] = await buildFullInstructions(for: skill)
            }
        }
        return result
    }

    /// Characters of reference text a skill load inlines. Past this, a
    /// reference is listed with the skill's other files for the model to
    /// load when it needs it.
    public nonisolated static let inlineReferenceBudget = 4_000

    /// File lines a skill load lists before collapsing the rest to a count.
    nonisolated static let listedFileCap = 60

    /// How a loaded skill names its files: `file/<skillName>/<path>` ids
    /// that `loader` accepts.
    public struct SkillFileIds: Sendable, Equatable {
        public let skillName: String
        public let loader: String

        public init(skillName: String, loader: String) {
            self.skillName = skillName
            self.loader = loader
        }
    }

    /// Instructions, small references inline, and a list of the skill's
    /// other files: the complete "skill is active" payload. Both delivery
    /// paths use this — the `/skill-name` slash injection and
    /// `capabilities_load skill/<name>` — so a skill behaves the same however
    /// it was invoked.
    ///
    /// `referenceBudget` caps the characters of reference text inlined (NOT
    /// instructions); references past it are listed instead. `fileIds`
    /// lists files as loadable ids; without it they are paths relative to
    /// the skill directory.
    public func buildFullInstructions(
        for skill: Skill,
        referenceBudget: Int = SkillManager.inlineReferenceBudget,
        sandboxAgentName: String? = ChatExecutionContext.sandboxAgentName,
        fileIds: SkillFileIds? = nil
    ) async -> String {
        var sections: [String] = []

        // A skill body may refer to bundled files with paths such as
        // `scripts/main.py` or `references/schema.json`. The execution cwd is
        // the selected workspace, not the skill directory, so the model needs
        // this source-of-truth anchor to construct the correct absolute path.
        let directoryURL = SkillStore.skillDirectory(for: skill).standardizedFileURL
        var isDirectory: ObjCBool = false
        let hasDirectory =
            FileManager.default.fileExists(atPath: directoryURL.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
        if hasDirectory {
            if let sandboxAgentName,
                let guestPath = Self.mirrorSkillPackage(
                    from: directoryURL, slug: skill.xplaceholder_agentSkillsNamex, agentName: sandboxAgentName)
            {
                sections.append(
                    "Skill directory: `\(guestPath)` inside the sandbox (a copy of `\(directoryURL.path)` "
                        + "on this Mac). Resolve relative paths in this skill against the sandbox directory "
                        + "when you run its scripts."
                )
            } else {
                sections.append(
                    "Skill directory: `\(directoryURL.path)`. "
                        + "Resolve relative paths in this skill against that directory."
                )
            }
        }

        sections.append(skill.instructions)

        let files = hasDirectory ? SkillStore.packageFiles(for: skill) : []
        let (refs, inlined) = await loadReferenceContents(for: skill, files: files, budget: referenceBudget)
        if !refs.isEmpty {
            sections.append("\n## Reference Materials\n\n\(refs)")
        }
        let listed = files.filter { !inlined.contains($0.relativePath) }
        if !listed.isEmpty {
            sections.append(Self.fileListSection(listed, ids: fileIds))
        }

        return sections.joined(separator: "\n")
    }

    /// The `## Files` block of a loaded skill.
    nonisolated static func fileListSection(_ files: [SkillFile], ids: SkillFileIds?) -> String {
        guard let first = files.first else { return "" }
        var lines = ["", "## Files", ""]
        if let ids {
            lines.append(
                "Not shown above. Load one when you need it with `\(ids.loader)`, for example "
                    + "`\(ids.loader)({\"ids\": [\"file/\(ids.skillName)/\(first.relativePath)\"]})`."
            )
        } else {
            lines.append("Not shown above. Paths are relative to the skill directory.")
        }
        for file in files.prefix(listedFileCap) {
            let label = ids.map { "file/\($0.skillName)/\(file.relativePath)" } ?? file.relativePath
            let kind = SkillCatalogIndexer.isScript(file.relativePath) ? ", script" : ""
            lines.append("- \(label) (\(formatSize(file.size))\(kind))")
        }
        if files.count > listedFileCap {
            lines.append("- +\(files.count - listedFileCap) more file(s) in the skill directory")
        }
        return lines.joined(separator: "\n")
    }

    /// Copies a skill's package files (everything beside `SKILL.md`) into the
    /// sandboxed agent's home so its scripts can run in the VM, and returns
    /// the guest path. Nil when the skill has no package files or the
    /// agent's sandbox home doesn't exist yet (not provisioned).
    nonisolated static func mirrorSkillPackage(from directory: URL, slug: String, agentName: String) -> String? {
        let fm = FileManager.default
        let entries = packageEntries(in: directory).filter {
            (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
        }
        let home = OsaurusPaths.containerAgentDir(agentName)
        guard !entries.isEmpty, !slug.isEmpty, fm.fileExists(atPath: home.path) else { return nil }
        let destination = home.appendingPathComponent("skills", isDirectory: true)
            .appendingPathComponent(slug, isDirectory: true)
        do {
            try? fm.removeItem(at: destination)
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            for entry in entries {
                try fm.copyItem(at: entry, to: destination.appendingPathComponent(entry.lastPathComponent))
            }
        } catch {
            return nil
        }
        return OsaurusPaths.inContainerAgentHome(agentName) + "/skills/" + slug
    }

    /// Wrap a slash-selected skill as instructions that are already active,
    /// not as the name of another tool the model still needs to discover.
    /// Local models otherwise commonly turn `## Active Skill: foo` into a
    /// hallucinated `foo(...)` call (or search for the skill) instead of
    /// following the bundled instructions with their exposed file/shell tools.
    ///
    /// `editable` adds the one line that makes skill self-improvement work
    /// from the slash path. Without it the wrapper's own "use only the tools
    /// exposed in this request" rule steers a compliant model AWAY from
    /// `update_skill`: asked to change the skill it answered "Updated" with
    /// nothing saved (a user report on 0.24.7, GPT-5.6). The tool is
    /// pre-loaded for editable skills by `preloadedToolNames`, so the sentence
    /// is true, and it sits in this per-turn section rather than the static
    /// prefix, so it costs nothing in prompt-cache terms.
    static func activeSkillPromptSection(
        name: String,
        body: String,
        editable: Bool = false
    ) -> String {
        let editNote =
            editable
            ? """


            If the user asks to change this skill's instructions, call `update_skill` \
            (it is exposed in this request) and report only what its result says. Never \
            state that the skill was updated unless that call succeeded.
            """
            : """


            This skill is built in or provided by a plugin, so its instructions cannot be \
            edited. If the user asks to change it, say so plainly and suggest duplicating it \
            as a custom skill; do not describe a preference as "updated" or "saved".
            """
        return """
            ## Active Skill Instructions: \(name)

            This skill is already loaded for this turn. Do not search for it, load it \
            again, or invoke a tool named after the skill. Follow the instructions \
            below using only the actual tools exposed in this request; load a file it \
            lists only when you need it.\(editNote)

            \(body)
            """
    }

    /// Tools to ride into the turn's schema when `skill` is invoked by slash
    /// command: the dynamic tools its instructions name (see
    /// `toolNames(referencedIn:from:)`) plus, for a user-editable skill,
    /// `update_skill`.
    ///
    /// `update_skill` is an on-demand built-in kept out of every baseline for
    /// prompt-cache stability, and the slash wrapper forbids discovery, so
    /// this is the ONLY way it can reach a slash-invoked turn. Loading it here
    /// is free in cache terms: a session with an active skill already carries
    /// that skill's text, so its prefix is unique to the session regardless.
    /// Built-in and plugin skills are not editable, so nothing is added for
    /// them and the wrapper does not advertise editing either.
    public nonisolated static func preloadedToolNames(
        for skill: Skill,
        body: String,
        dynamicCandidates: Set<String>
    ) -> [String] {
        var names = toolNames(referencedIn: body, from: dynamicCandidates)
        if isEditable(skill) { names.append("update_skill") }
        return names
    }

    /// Whether `update_skill` may modify this skill: user-authored only.
    public nonisolated static func isEditable(_ skill: Skill) -> Bool {
        !skill.isBuiltIn && !skill.isFromPlugin
    }

    /// Tool names out of `candidates` that `text` mentions as a whole
    /// identifier token.
    ///
    /// A skill's instructions routinely name the exact tools they expect the
    /// model to call (`runalyze_mcp_get_activities`, …), but the `/skill-name`
    /// slash path injects those instructions AFTER the turn's tool schema and
    /// execution scope are frozen — so the model calls a tool it was told
    /// about and the registry refuses it as not exposed (issue #2145). The
    /// send path uses this scan to pre-load the mentioned tools into the same
    /// turn's schema, mirroring what `capabilities_load skill/<name>` already
    /// does for plugin tool groups.
    ///
    /// Matching is token-exact: the text is split on every character that
    /// cannot appear in a tool name, so `use runalyze_mcp_get_activities.`
    /// matches but a substring like `activities` inside a longer name never
    /// does. Sorted output keeps downstream schema composition deterministic.
    public nonisolated static func toolNames(
        referencedIn text: String,
        from candidates: Set<String>
    ) -> [String] {
        guard !candidates.isEmpty, !text.isEmpty else { return [] }
        // Function-name charset (`[A-Za-z0-9_-]`): everything outside it is a
        // separator, so surrounding prose, backticks and punctuation fall away.
        let toolNameCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let tokens = Set(
            text.components(separatedBy: toolNameCharacters.inverted)
                .filter { !$0.isEmpty }
        )
        return candidates.intersection(tokens).sorted()
    }

    /// Inline text files under `references/` while they fit `budget`, in
    /// path order. Returns the rendered blocks and the paths inlined; every
    /// other file is listed by the caller.
    private func loadReferenceContents(
        for skill: Skill,
        files: [SkillFile],
        budget: Int
    ) async -> (text: String, inlined: Set<String>) {
        let textExtensions: Set<String> = [
            "md", "txt", "json", "yaml", "yml", "xml", "html", "css", "js", "ts",
            "swift", "py", "rb", "go", "rs", "java", "kt", "c", "cpp", "h", "hpp",
            "sql", "sh", "bash", "zsh", "toml", "ini", "cfg", "conf",
        ]

        var contents: [String] = []
        var inlined: Set<String> = []
        var usedBudget = 0
        for file in files where file.relativePath.hasPrefix("references/") {
            let ext = (file.name as NSString).pathExtension.lowercased()
            guard textExtensions.contains(ext) || ext.isEmpty,
                file.size < 100_000,
                usedBudget + Int(file.size) <= budget,
                let data = try? await SkillStore.readFile(from: skill, relativePath: file.relativePath),
                let text = String(data: data, encoding: .utf8),
                usedBudget + text.count <= budget
            else { continue }
            usedBudget += text.count
            inlined.insert(file.relativePath)
            contents.append("### \(file.name)\n\n```\n\(text)\n```\n")
        }
        return (contents.joined(separator: "\n"), inlined)
    }

    nonisolated private static func formatSize(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
    }

    // MARK: - Statistics

    public var customCount: Int { skills.filter { !$0.isBuiltIn }.count }
    public var categories: [String] { Array(Set(skills.compactMap { $0.category })).sorted() }
}

// MARK: - FileManager ZIP Extension

extension FileManager {
    func unzipItem(
        at sourceURL: URL,
        to destinationURL: URL,
        configuration: SkillArchiveProcessConfiguration = .default
    ) async throws {
        try Task.checkCancellation()
        let result = try SkillArchiveProcessRunner.run(
            executablePath: "/usr/bin/unzip",
            arguments: ["-o", "-q", "-d", destinationURL.path, "--", sourceURL.path],
            timeoutSeconds: 60,
            configuration: configuration.withDeferredCleanupURL(destinationURL)
        )
        try Task.checkCancellation()

        if result.timedOut {
            throw NSError(
                domain: "FileManager",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Unzip timed out after 60 seconds"]
            )
        }

        if result.terminationStatus != 0 {
            throw NSError(
                domain: "FileManager",
                code: Int(result.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "Unzip failed: \(result.output)"]
            )
        }
    }

    func zipItem(
        at sourceURL: URL,
        to destinationURL: URL,
        configuration: SkillArchiveProcessConfiguration = .default
    ) async throws {
        try Task.checkCancellation()
        let result = try SkillArchiveProcessRunner.run(
            executablePath: "/usr/bin/zip",
            arguments: ["-r", "-q", "-nw", destinationURL.path, "--", sourceURL.lastPathComponent],
            currentDirectoryURL: sourceURL.deletingLastPathComponent(),
            timeoutSeconds: 120,
            configuration: configuration.withDeferredCleanupURL(destinationURL)
        )
        try Task.checkCancellation()

        if result.timedOut {
            throw NSError(
                domain: "FileManager",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Zip timed out after 120 seconds"]
            )
        }

        if result.terminationStatus != 0 {
            throw NSError(
                domain: "FileManager",
                code: Int(result.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "Zip failed: \(result.output)"]
            )
        }
    }
}
