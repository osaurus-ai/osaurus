//
//  SkillStore.swift
//  osaurus
//
//  Persistence for Skills using directory-based storage following Agent Skills spec.
//  Directory structure: skills/{skill-name}/SKILL.md with optional references/ and assets/
//

import Foundation

/// Errors from skill file path validation before a caller-controlled path can
/// reach the filesystem.
public enum SkillStoreFileError: Error, LocalizedError, Sendable, Equatable {
    case invalidRelativePath
    case pathEscapesDirectory

    public var errorDescription: String? {
        switch self {
        case .invalidRelativePath: return "Skill file path must be a non-empty relative path"
        case .pathEscapesDirectory: return "Skill file path escapes its containing directory"
        }
    }
}

public enum SkillStore {

    // MARK: - Public API

    /// Load all skills sorted by name, including built-ins
    public static func loadAll() async -> [Skill] {
        let directory = skillsDirectory()
        OsaurusPaths.ensureExistsSilent(directory)
        migrateOldFormat()

        var savedSkills: [UUID: Skill] = [:]

        // Load custom skills (non-hidden directories)
        if let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for item in contents {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isDirectory),
                    isDirectory.boolValue,
                    let skill = loadFromDirectory(item)
                else {
                    continue
                }
                savedSkills[skill.id] = skill
            }
        }

        // Built-in skills are immutable and always available. Legacy hidden
        // state directories (used to persist the removed enabled flag) are
        // intentionally no longer read.
        var skills: [Skill] = Skill.builtInSkills

        // Add custom skills
        let builtInIds = Set(Skill.builtInSkills.map { $0.id })
        for (id, skill) in savedSkills where !builtInIds.contains(id) {
            skills.append(skill)
        }

        return skills.sorted { a, b in
            if a.isBuiltIn != b.isBuiltIn { return a.isBuiltIn }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    /// Load a specific skill by ID
    public static func load(id: UUID) async -> Skill? {
        if let builtIn = Skill.builtInSkills.first(where: { $0.id == id }) {
            return builtIn
        }

        let directory = skillsDirectory()
        guard
            let contents = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return nil
        }

        for item in contents {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isDirectory),
                isDirectory.boolValue,
                let skill = loadFromDirectory(item),
                skill.id == id
            else {
                continue
            }
            return skill
        }
        return nil
    }

    /// Save a skill to disk. Built-in skills are immutable and never persisted.
    /// Returns the folder the skill was written to, which differs from its
    /// slug when another skill already owns that folder.
    @discardableResult
    public static func save(_ skill: Skill) async -> String? {
        if skill.isBuiltIn {
            return nil
        }

        let slug = skill.xplaceholder_agentSkillsNamex
        var skillDir = skillsDirectory().appendingPathComponent(slug)
        var placed = false

        if let oldName = skill.directoryName, oldName != slug {
            let oldDir = skillsDirectory().appendingPathComponent(oldName)
            let oldExists = FileManager.default.fileExists(atPath: oldDir.path)
            let targetExists = FileManager.default.fileExists(atPath: skillDir.path)
            if oldExists && !targetExists {
                try? FileManager.default.moveItem(at: oldDir, to: skillDir)
                placed = true
            } else if oldExists {
                skillDir = oldDir
                placed = true
            }
        }
        // Same-named skills (a pack's `pdf` next to your own `pdf`) used to
        // share `skills/<slug>/`, so saving one overwrote the other. A new
        // skill takes the first folder that is free or already its own.
        if !placed {
            skillDir = availableDirectory(for: skill, preferred: skill.directoryName ?? slug)
        }

        do {
            try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)

            let skillMdPath = skillDir.appendingPathComponent("SKILL.md")
            try skill.toAgentSkillsFormatWithId().write(to: skillMdPath, atomically: true, encoding: .utf8)

            if !skill.references.isEmpty {
                try FileManager.default.createDirectory(
                    at: skillDir.appendingPathComponent("references"),
                    withIntermediateDirectories: true
                )
            }
            if !skill.assets.isEmpty {
                try FileManager.default.createDirectory(
                    at: skillDir.appendingPathComponent("assets"),
                    withIntermediateDirectories: true
                )
            }
        } catch {
            print("[Osaurus] Failed to save skill \(skill.id): \(error)")
            return nil
        }
        return skillDir.lastPathComponent
    }

    /// Delete a skill by ID
    @discardableResult
    public static func delete(id: UUID) async -> Bool {
        guard !Skill.builtInSkills.contains(where: { $0.id == id }) else {
            return false
        }

        let directory = skillsDirectory()
        guard
            let contents = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return false
        }

        for item in contents {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isDirectory),
                isDirectory.boolValue,
                let skill = loadFromDirectory(item),
                skill.id == id
            else {
                continue
            }
            do {
                try FileManager.default.removeItem(at: item)
                return true
            } catch {
                return false
            }
        }
        return false
    }

    /// Check if a skill exists
    public static func exists(id: UUID) async -> Bool {
        if Skill.builtInSkills.contains(where: { $0.id == id }) {
            return true
        }
        return await load(id: id) != nil
    }

    /// Get the directory URL for a skill
    public static func skillDirectory(for skill: Skill) -> URL {
        var dirName = skill.directoryName ?? skill.xplaceholder_agentSkillsNamex
        if dirName.isEmpty {
            dirName = "skill-\(skill.id.uuidString.prefix(8).lowercased())"
        }
        return skillsDirectory().appendingPathComponent(dirName)
    }

    // MARK: - File Operations

    /// Add a reference file to a skill
    public static func addReference(to skill: Skill, name: String, content: Data) async throws {
        let refsDir = skillDirectory(for: skill).appendingPathComponent("references")
        try writeSkillFile(content, named: name, in: refsDir)
    }

    /// Add an asset file to a skill
    public static func addAsset(to skill: Skill, name: String, content: Data) async throws {
        let assetsDir = skillDirectory(for: skill).appendingPathComponent("assets")
        try writeSkillFile(content, named: name, in: assetsDir)
    }

    /// Remove a file from a skill
    public static func removeFile(from skill: Skill, relativePath: String) async throws {
        let skillDir = skillDirectory(for: skill)
        let fileURL = try containedFileURL(for: relativePath, in: skillDir)
        try ensureResolvedContainment(of: fileURL, in: skillDir)
        try FileManager.default.removeItem(at: fileURL)
    }

    /// Every regular file in the skill's folder except its `SKILL.md`, as
    /// paths relative to the folder, sorted. Hidden files and symlinks are
    /// skipped; at most `limit` files are returned.
    public static func packageFiles(for skill: Skill, limit: Int = 500) -> [SkillFile] {
        let directory = skillDirectory(for: skill).standardizedFileURL.resolvingSymlinksInPath()
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard
            let enumerator = FileManager.default.enumerator(
                at: directory,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
        else { return [] }
        let base = directory.pathComponents
        var files: [SkillFile] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                values.isSymbolicLink != true, values.isRegularFile == true
            else { continue }
            let components = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            guard components.count > base.count, Array(components.prefix(base.count)) == base else { continue }
            let relative = components.dropFirst(base.count).joined(separator: "/")
            guard relative != "SKILL.md", !relative.hasPrefix("__MACOSX") else { continue }
            files.append(SkillFile(name: url.lastPathComponent, relativePath: relative, size: Int64(values.fileSize ?? 0)))
            if files.count >= limit { break }
        }
        return files.sorted { $0.relativePath < $1.relativePath }
    }

    /// Read content of a skill file
    public static func readFile(from skill: Skill, relativePath: String) async throws -> Data {
        let skillDir = skillDirectory(for: skill)
        let fileURL = try containedFileURL(for: relativePath, in: skillDir)
        try ensureResolvedContainment(of: fileURL, in: skillDir)
        return try Data(contentsOf: fileURL)
    }

    // MARK: - Private

    private static func skillsDirectory() -> URL {
        OsaurusPaths.skills()
    }

    /// `preferred`, or `preferred-2`, `-3`, … : the first folder that does
    /// not exist or already holds this skill (matched by id). Scans every
    /// existing candidate first so a re-save finds its own `-2` folder even
    /// when `preferred` has since been freed.
    static func availableDirectory(for skill: Skill, preferred: String) -> URL {
        let base = skillsDirectory()
        let name = preferred.isEmpty ? "skill-\(skill.id.uuidString.prefix(8).lowercased())" : preferred
        var firstFree: URL?
        for index in 1 ... 100 {
            let candidate = base.appendingPathComponent(index == 1 ? name : "\(name)-\(index)")
            guard FileManager.default.fileExists(atPath: candidate.path) else {
                if firstFree == nil { firstFree = candidate }
                // A gap ends the run of numbered folders this skill could own.
                if index > 2 { break }
                continue
            }
            if loadFromDirectory(candidate)?.id == skill.id { return candidate }
        }
        return firstFree ?? base.appendingPathComponent("\(name)-\(skill.id.uuidString.prefix(8).lowercased())")
    }

    private static func writeSkillFile(_ content: Data, named name: String, in baseDirectory: URL) throws {
        let fileURL = try containedFileURL(for: name, in: baseDirectory)
        try createContainedParentDirectories(for: fileURL, in: baseDirectory)
        try ensureResolvedContainment(of: fileURL, in: baseDirectory)
        try content.write(to: fileURL)
    }

    private static func containedFileURL(for relativePath: String, in baseDirectory: URL) throws -> URL {
        let normalizedPath = try normalizedRelativeSkillFilePath(relativePath)
        let baseURL = baseDirectory.standardizedFileURL
        let fileURL = baseURL.appendingPathComponent(normalizedPath).standardizedFileURL

        guard isContained(fileURL, in: baseURL) else {
            throw SkillStoreFileError.pathEscapesDirectory
        }
        return fileURL
    }

    private static func normalizedRelativeSkillFilePath(_ relativePath: String) throws -> String {
        guard !relativePath.isEmpty,
            !(relativePath as NSString).isAbsolutePath
        else {
            throw SkillStoreFileError.invalidRelativePath
        }

        let rawComponents = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !rawComponents.contains("..") else {
            throw SkillStoreFileError.invalidRelativePath
        }

        let normalizedComponents =
            rawComponents
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." }
        guard !normalizedComponents.isEmpty else {
            throw SkillStoreFileError.invalidRelativePath
        }
        return normalizedComponents.joined(separator: "/")
    }

    private static func createContainedParentDirectories(for fileURL: URL, in baseDirectory: URL) throws {
        let fileManager = FileManager.default
        let baseURL = baseDirectory.standardizedFileURL
        let fileComponents = fileURL.standardizedFileURL.pathComponents
        let baseComponents = baseURL.pathComponents
        let parentComponents = Array(fileComponents.dropFirst(baseComponents.count).dropLast())

        try fileManager.createDirectory(at: baseURL, withIntermediateDirectories: true)
        guard !isSymbolicLink(baseURL) else {
            throw SkillStoreFileError.pathEscapesDirectory
        }

        var current = baseURL
        for component in parentComponents {
            current = current.appendingPathComponent(component, isDirectory: true)
            guard isContained(current, in: baseURL),
                !isSymbolicLink(current)
            else {
                throw SkillStoreFileError.pathEscapesDirectory
            }

            if !fileManager.fileExists(atPath: current.path) {
                try fileManager.createDirectory(at: current, withIntermediateDirectories: false)
            }

            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: current.path, isDirectory: &isDirectory),
                isDirectory.boolValue
            else {
                throw SkillStoreFileError.invalidRelativePath
            }
        }
    }

    private static func ensureResolvedContainment(of fileURL: URL, in baseDirectory: URL) throws {
        let resolvedBase = baseDirectory.resolvingSymlinksInPath().standardizedFileURL
        let resolvedFile = fileURL.resolvingSymlinksInPath().standardizedFileURL
        guard isContained(resolvedFile, in: resolvedBase) else {
            throw SkillStoreFileError.pathEscapesDirectory
        }
    }

    private static func isContained(_ fileURL: URL, in baseDirectory: URL) -> Bool {
        let fileComponents = fileURL.standardizedFileURL.pathComponents
        let baseComponents = baseDirectory.standardizedFileURL.pathComponents
        return fileComponents.count >= baseComponents.count
            && Array(fileComponents.prefix(baseComponents.count)) == baseComponents
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private static func loadFromDirectory(_ directoryURL: URL) -> Skill? {
        let skillMdPath = directoryURL.appendingPathComponent("SKILL.md")
        guard FileManager.default.fileExists(atPath: skillMdPath.path) else { return nil }

        do {
            let content = try String(contentsOf: skillMdPath, encoding: .utf8)
            var skill = try Skill.parseAnyFormat(from: content)
            skill.references = loadFilesFromSubdirectory(directoryURL, subdirectory: "references")
            skill.assets = loadFilesFromSubdirectory(directoryURL, subdirectory: "assets")
            skill.directoryName = directoryURL.lastPathComponent
            return skill
        } catch {
            print("[Osaurus] Failed to load skill from \(directoryURL.lastPathComponent): \(error)")
            return nil
        }
    }

    private static func loadFilesFromSubdirectory(_ skillDir: URL, subdirectory: String) -> [SkillFile] {
        let subDir = skillDir.appendingPathComponent(subdirectory)
        return loadFiles(in: subDir, relativeTo: skillDir)
    }

    private static func loadFiles(in directory: URL, relativeTo skillDir: URL) -> [SkillFile] {
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return []
        }

        var files: [SkillFile] = []
        for entry in entries.sorted(by: { $0.path < $1.path }) {
            guard
                let values = try? entry.resourceValues(
                    forKeys: [.fileSizeKey, .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
                ),
                values.isSymbolicLink != true
            else {
                continue
            }

            if values.isDirectory == true {
                files.append(contentsOf: loadFiles(in: entry, relativeTo: skillDir))
                continue
            }

            guard values.isRegularFile == true,
                let relativePath = relativePath(for: entry, in: skillDir)
            else {
                continue
            }

            files.append(
                SkillFile(
                    name: entry.lastPathComponent,
                    relativePath: relativePath,
                    size: Int64(values.fileSize ?? 0)
                )
            )
        }
        return files
    }

    private static func relativePath(for fileURL: URL, in baseDirectory: URL) -> String? {
        let fileComponents = fileURL.standardizedFileURL.pathComponents
        let baseComponents = baseDirectory.standardizedFileURL.pathComponents
        guard fileComponents.count > baseComponents.count,
            Array(fileComponents.prefix(baseComponents.count)) == baseComponents
        else {
            return nil
        }
        return fileComponents.dropFirst(baseComponents.count).joined(separator: "/")
    }

    private static func migrateOldFormat() {
        let directory = skillsDirectory()
        guard
            let files = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        else {
            return
        }

        for file in files where file.pathExtension == "md" {
            do {
                let content = try String(contentsOf: file, encoding: .utf8)
                let skill = try Skill.parseAnyFormat(from: content)
                var dirName = skill.directoryName ?? skill.xplaceholder_agentSkillsNamex
                if dirName.isEmpty {
                    dirName = "skill-\(skill.id.uuidString.prefix(8).lowercased())"
                }
                let skillDir = directory.appendingPathComponent(dirName)

                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: skillDir.path, isDirectory: &isDirectory),
                    isDirectory.boolValue
                {
                    try? FileManager.default.removeItem(at: file)
                    continue
                }

                try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
                try skill.toAgentSkillsFormatWithId().write(
                    to: skillDir.appendingPathComponent("SKILL.md"),
                    atomically: true,
                    encoding: .utf8
                )
                try FileManager.default.removeItem(at: file)
                print("[Osaurus] Migrated skill: \(skill.name)")
            } catch {
                print("[Osaurus] Failed to migrate \(file.lastPathComponent): \(error)")
            }
        }
    }
}
