//
//  Skill.swift
//  osaurus
//
//  Defines a Skill - markdown instructions that guide AI behavior.
//  Skills are stored as directories with SKILL.md files following the Agent Skills spec.
//  See: https://agentskills.io/specification
//

import Foundation

/// Represents a file within a skill's references or assets directory
public struct SkillFile: Codable, Identifiable, Sendable, Equatable {
    public var id: String { name }
    public let name: String
    public let relativePath: String
    public let size: Int64

    public init(name: String, relativePath: String, size: Int64 = 0) {
        self.name = name
        self.relativePath = relativePath
        self.size = size
    }
}

/// Where an added skill came from: the GitHub repository, the skill's folder
/// inside it, and the commit it was taken at. Recorded on add so updates can
/// compare commits and the library can say who published a skill.
public struct SkillSource: Codable, Sendable, Equatable, Hashable {
    /// `owner/repo`.
    public var repo: String
    /// Folder of the skill inside the repository (`skills/pdf`); nil at root.
    public var path: String?
    /// Commit SHA the files were taken from.
    public var commit: String?
    /// Hash of the skill folder's files at `commit`. A repository commit
    /// moves for any change; this moves only when this skill changed, so
    /// update checks do not flag every skill in a busy repository.
    public var contentHash: String?

    public init(repo: String, path: String? = nil, commit: String? = nil, contentHash: String? = nil) {
        self.repo = repo
        self.path = path
        self.commit = commit
        self.contentHash = contentHash
    }

    /// `owner` of `owner/repo`, the publisher shown in the library.
    public var owner: String {
        String(repo.split(separator: "/").first ?? Substring(repo))
    }
}

/// A skill containing instructions/guidance for the AI
/// Follows the Agent Skills specification: https://agentskills.io/specification
public struct Skill: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public var name: String
    public var description: String
    public var version: String
    public var author: String?
    public var category: String?
    public var keywords: [String]
    public var instructions: String
    public let isBuiltIn: Bool
    public let createdAt: Date
    public var updatedAt: Date

    // MARK: - Plugin Association

    /// The plugin ID if this skill was installed as part of a plugin
    public var pluginId: String?

    /// Whether this skill was installed from a plugin
    public var isFromPlugin: Bool { pluginId != nil }

    // MARK: - Directory Structure

    /// Files in the references/ directory (loaded into context)
    public var references: [SkillFile]
    /// Files in the assets/ directory (supporting files)
    public var assets: [SkillFile]
    /// The directory name (Agent Skills format: lowercase-with-hyphens)
    public var directoryName: String?

    // MARK: - Agent Skills Fields Kept Verbatim

    /// Spec `license` field.
    public var license: String?
    /// Spec `compatibility` field: what environment the skill expects.
    public var compatibility: String?
    /// Spec `allowed-tools` field (experimental): tools the skill expects to
    /// call. Nil when the file does not declare it.
    public var allowedTools: [String]?
    /// Where the skill was added from, when it came from GitHub.
    public var source: SkillSource?
    /// Top-level frontmatter keys Osaurus does not model, as authored, so a
    /// save never strips what another tool wrote.
    public var extraFrontmatter: String?
    /// `metadata` keys Osaurus does not model, as authored.
    public var extraMetadata: [String: String]?

    public init(
        id: UUID = UUID(),
        name: String,
        description: String = "",
        version: String = "1.0.0",
        author: String? = nil,
        category: String? = nil,
        keywords: [String] = [],
        instructions: String = "",
        isBuiltIn: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        references: [SkillFile] = [],
        assets: [SkillFile] = [],
        directoryName: String? = nil,
        pluginId: String? = nil,
        license: String? = nil,
        compatibility: String? = nil,
        allowedTools: [String]? = nil,
        source: SkillSource? = nil,
        extraFrontmatter: String? = nil,
        extraMetadata: [String: String]? = nil
    ) {
        self.id = id
        self.license = license
        self.compatibility = compatibility
        self.allowedTools = allowedTools
        self.source = source
        self.extraFrontmatter = extraFrontmatter
        self.extraMetadata = extraMetadata
        self.name = name
        self.description = description
        self.version = version
        self.author = author
        self.category = category
        self.keywords = keywords
        self.instructions = instructions
        self.isBuiltIn = isBuiltIn
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.references = references
        self.assets = assets
        self.directoryName = directoryName
        self.pluginId = pluginId
    }

    /// Total count of associated files
    public var totalFileCount: Int {
        references.count + assets.count
    }

    /// Whether this skill has any associated files
    public var hasAssociatedFiles: Bool {
        totalFileCount > 0
    }

    /// The same skill content under a new library identity. Every import
    /// path rebuilds a parsed skill with a fresh id; doing it field by field
    /// is how `keywords` were lost before, so the copy carries everything
    /// the file declared and only the identity fields change.
    public func importedCopy(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        directoryName: String? = nil,
        pluginId: String? = nil,
        source: SkillSource? = nil
    ) -> Skill {
        Skill(
            id: id,
            name: name,
            description: description,
            version: version,
            author: author,
            category: category,
            keywords: keywords,
            instructions: instructions,
            isBuiltIn: false,
            createdAt: createdAt,
            updatedAt: Date(),
            references: references,
            assets: assets,
            directoryName: directoryName,
            pluginId: pluginId,
            license: license,
            compatibility: compatibility,
            allowedTools: allowedTools,
            source: source ?? self.source,
            extraFrontmatter: extraFrontmatter,
            extraMetadata: extraMetadata
        )
    }

    // MARK: - Built-in Skills

    /// All built-in skills, bundled as Agent Skills packages in
    /// `BuiltInSkills/<slug>/SKILL.md`.
    ///
    /// Every preset is grounded in real Osaurus tools (like `render_chart`,
    /// `web_search`, `computer_use`) rather than generic persona advice, and
    /// declares them in `allowed-tools`, so a load can say which of them the
    /// agent lacks.
    ///
    /// Names, descriptions and categories are localized; `directoryName` is
    /// the stable English slug so an agent's skill allow-list
    /// (`agents[].skills`) names a built-in the same way in every language.
    public static var builtInSkills: [Skill] {
        bundledBuiltInSkills.map { skill in
            Skill(
                id: skill.id,
                name: LCached(skill.name),
                description: LCached(skill.description),
                version: skill.version,
                author: skill.author,
                category: skill.category.map(LCached),
                keywords: skill.keywords,
                instructions: skill.instructions,
                isBuiltIn: true,
                createdAt: Date.distantPast,
                updatedAt: Date.distantPast,
                directoryName: skill.directoryName,
                allowedTools: skill.allowedTools,
                extraMetadata: skill.extraMetadata
            )
        }
    }

    /// The bundled packages as written, in English. A package that does not
    /// parse or lacks a fixed `osaurus-id` is a packaging error.
    static let bundledBuiltInSkills: [Skill] = loadBuiltInSkills(
        from: Bundle.module.url(forResource: "BuiltInSkills", withExtension: nil))

    static func loadBuiltInSkills(from root: URL?) -> [Skill] {
        guard let root,
            let folders = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else {
            assertionFailure("Built-in skills are missing from the bundle")
            return []
        }
        return folders.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { folder in
            guard let markdown = try? String(contentsOf: folder.appendingPathComponent("SKILL.md"), encoding: .utf8),
                markdown.contains("osaurus-id:"),
                var skill = try? parseAgentSkillsFormat(from: markdown)
            else {
                assertionFailure("Built-in skill failed to load: \(folder.lastPathComponent)")
                return nil
            }
            skill.directoryName = folder.lastPathComponent
            return skill
        }
    }

    /// Tools a built-in skill brings into the schema when it loads
    /// (`metadata.osaurus-loads-tools`): ones the agent would otherwise lack
    /// though the skill cannot work without them.
    public var toolsLoadedWithSkill: [String] {
        guard isBuiltIn, let value = extraMetadata?["osaurus-loads-tools"] else { return [] }
        return value.split(whereSeparator: \.isWhitespace).map(String.init)
    }
}

// MARK: - YAML Frontmatter Parsing

extension Skill {
    /// Parse a skill from markdown content with YAML frontmatter
    public static func parse(from markdown: String) throws -> Skill {
        let (frontmatter, body) = try extractFrontmatter(from: markdown)

        guard let name = frontmatter["name"] as? String, !name.isEmpty else {
            throw SkillParseError.missingRequiredField("name")
        }

        let id: UUID
        if let idString = frontmatter["id"] as? String, let parsedId = UUID(uuidString: idString) {
            id = parsedId
        } else {
            id = UUID()
        }

        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let createdAt: Date
        if let dateString = frontmatter["createdAt"] as? String,
            let parsed = dateFormatter.date(from: dateString)
        {
            createdAt = parsed
        } else {
            createdAt = Date()
        }

        let updatedAt: Date
        if let dateString = frontmatter["updatedAt"] as? String,
            let parsed = dateFormatter.date(from: dateString)
        {
            updatedAt = parsed
        } else {
            updatedAt = Date()
        }

        let keywords = frontmatterList(frontmatter["keywords"])

        return Skill(
            id: id,
            name: name,
            description: frontmatter["description"] as? String ?? "",
            version: frontmatter["version"] as? String ?? "1.0.0",
            author: frontmatter["author"] as? String,
            category: frontmatter["category"] as? String,
            keywords: keywords,
            instructions: body.trimmingCharacters(in: .whitespacesAndNewlines),
            isBuiltIn: false,
            createdAt: createdAt,
            updatedAt: updatedAt,
            pluginId: frontmatter["pluginId"] as? String
        )
    }

    /// Convert skill to markdown with YAML frontmatter
    public func toMarkdown() -> String {
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var yaml = "---\n"
        yaml += "id: \"\(id.uuidString)\"\n"
        yaml += "name: \"\(escapeYamlString(name))\"\n"
        yaml += "description: \"\(escapeYamlString(description))\"\n"
        yaml += "version: \"\(version)\"\n"
        if let author = author {
            yaml += "author: \"\(escapeYamlString(author))\"\n"
        }
        if let category = category {
            yaml += "category: \"\(escapeYamlString(category))\"\n"
        }
        if !keywords.isEmpty {
            yaml += "keywords: \"\(keywords.joined(separator: ", "))\"\n"
        }
        if let pluginId = pluginId {
            yaml += "pluginId: \"\(escapeYamlString(pluginId))\"\n"
        }
        yaml += "createdAt: \"\(dateFormatter.string(from: createdAt))\"\n"
        yaml += "updatedAt: \"\(dateFormatter.string(from: updatedAt))\"\n"
        yaml += "---\n\n"
        yaml += instructions

        return yaml
    }

    /// Extract YAML frontmatter and body from markdown
    private static func extractFrontmatter(from markdown: String) throws -> ([String: Any], String) {
        let (frontmatter, _, body) = try extractFrontmatterWithLines(from: markdown)
        return (frontmatter, body)
    }

    private static func extractFrontmatterWithLines(
        from markdown: String
    ) throws -> ([String: Any], [String], String) {
        guard let split = Self.splitFrontmatter(markdown) else {
            // Distinguish "no frontmatter at all" from "opened but never closed"
            let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.hasPrefix("---") {
                throw SkillParseError.noFrontmatter
            }
            throw SkillParseError.malformedFrontmatter
        }
        let frontmatter = parseYaml(split.frontmatterLines)
        return (frontmatter, split.frontmatterLines, split.body)
    }

    /// Splits a markdown document into its YAML frontmatter lines and body.
    /// Returns nil when no closing `---` is found. Returns an empty
    /// frontmatter when the document does not start with `---`.
    ///
    /// Exposed to other parsers in the module (e.g. the Claude plugin
    /// installer) so frontmatter parsing stays consistent across SKILL.md,
    /// agent and command markdown.
    static func splitFrontmatter(_ markdown: String) -> (frontmatterLines: [String], body: String)? {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("---") else {
            return ([], normalized)
        }
        let lines = trimmed.components(separatedBy: "\n")
        var endIndex: Int?
        for (index, line) in lines.enumerated() where index > 0 {
            if line.trimmingCharacters(in: .whitespaces) == "---" {
                endIndex = index
                break
            }
        }
        guard let end = endIndex else { return nil }
        let frontmatterLines = Array(lines[1 ..< end])
        let body = lines[(end + 1)...].joined(separator: "\n")
        return (frontmatterLines, body)
    }

    /// Run `parseYaml` against an arbitrary YAML block. Public-in-module so
    /// other parsers can reuse the same folded/literal scalar handling.
    static func parseYamlBlock(_ lines: [String]) -> [String: Any] {
        parseYaml(lines)
    }

    /// Simple YAML parser for frontmatter. Handles:
    /// - flat `key: value` pairs
    /// - nested objects (indented children)
    /// - folded (`>`) and literal (`|`) block scalars
    /// - block lists (`- item` lines) under a top-level or nested key, as
    ///   `[String]`. Flow lists (`[a, b]`) stay plain strings, as before.
    private static func parseYaml(_ lines: [String]) -> [String: Any] {
        var result: [String: Any] = [:]
        var currentNestedKey: String?
        var nestedObject: [String: Any] = [:]
        // Items for `currentNestedKey` when its children are a list.
        var topList: [String] = []
        // Key inside `nestedObject` whose value is empty and may be a list.
        var nestedListKey: String?
        var nestedListIndent = 0

        var i = 0
        while i < lines.count {
            let rawLine = lines[i]
            let stripped = rawLine.trimmingCharacters(in: .whitespaces)
            if stripped.isEmpty || stripped.hasPrefix("#") {
                i += 1
                continue
            }

            let leadingSpaces = rawLine.prefix(while: { $0 == " " }).count

            // Block list item. Checked before the colon split because items
            // like `Bash(git status:*)` contain colons.
            if stripped == "-" || stripped.hasPrefix("- ") {
                let rawItem = String(stripped.dropFirst()).trimmingCharacters(in: .whitespaces)
                let parsed = parseYamlValue(rawItem)
                let item = (parsed as? String) ?? String(describing: parsed)
                if !item.isEmpty {
                    if let listKey = nestedListKey, leadingSpaces >= nestedListIndent {
                        var items = nestedObject[listKey] as? [String] ?? []
                        items.append(item)
                        nestedObject[listKey] = items
                    } else if currentNestedKey != nil, nestedObject.isEmpty {
                        topList.append(item)
                    }
                }
                i += 1
                continue
            }

            guard let colonIndex = stripped.firstIndex(of: ":") else {
                i += 1
                continue
            }

            let key = String(stripped[..<colonIndex]).trimmingCharacters(in: .whitespaces)
            let value = String(stripped[stripped.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)

            // Block scalar introducer (`>` or `|`) — consume continuation lines
            // that are indented strictly more than the parent key.
            if value == ">" || value == "|" {
                let folded = (value == ">")
                let baseIndent = leadingSpaces
                var collected: [String] = []
                i += 1
                while i < lines.count {
                    let next = lines[i]
                    let nextTrim = next.trimmingCharacters(in: .whitespaces)
                    if nextTrim.isEmpty {
                        // Preserve paragraph breaks for `|`; for `>` empty
                        // lines also separate paragraphs (insert empty marker).
                        collected.append("")
                        i += 1
                        continue
                    }
                    let nextIndent = next.prefix(while: { $0 == " " }).count
                    if nextIndent <= baseIndent {
                        break
                    }
                    collected.append(nextTrim)
                    i += 1
                }
                let joined: String
                if folded {
                    // Folded: paragraphs separated by single newlines; lines
                    // inside a paragraph joined by spaces.
                    var paragraphs: [String] = []
                    var current: [String] = []
                    for piece in collected {
                        if piece.isEmpty {
                            if !current.isEmpty {
                                paragraphs.append(current.joined(separator: " "))
                                current = []
                            }
                        } else {
                            current.append(piece)
                        }
                    }
                    if !current.isEmpty {
                        paragraphs.append(current.joined(separator: " "))
                    }
                    joined = paragraphs.joined(separator: "\n")
                } else {
                    // Literal: preserve newlines verbatim, trim trailing blanks.
                    var trimmedTail = collected
                    while let last = trimmedTail.last, last.isEmpty {
                        trimmedTail.removeLast()
                    }
                    joined = trimmedTail.joined(separator: "\n")
                }

                nestedListKey = nil
                if leadingSpaces >= 2 && currentNestedKey != nil {
                    nestedObject[key] = joined
                } else {
                    flushNested(&result, key: currentNestedKey, object: &nestedObject, list: &topList)
                    currentNestedKey = nil
                    result[key] = joined
                }
                continue
            }

            // Check if this is a nested key (indented)
            if leadingSpaces >= 2 && currentNestedKey != nil {
                let parsedValue = parseYamlValue(value)
                nestedObject[key] = parsedValue
                if value.isEmpty {
                    nestedListKey = key
                    nestedListIndent = leadingSpaces
                } else {
                    nestedListKey = nil
                }
            } else {
                flushNested(&result, key: currentNestedKey, object: &nestedObject, list: &topList)
                nestedListKey = nil

                if value.isEmpty {
                    currentNestedKey = key
                } else {
                    currentNestedKey = nil
                    result[key] = parseYamlValue(value)
                }
            }
            i += 1
        }

        flushNested(&result, key: currentNestedKey, object: &nestedObject, list: &topList)
        return result
    }

    /// Store the children collected for a key with an empty value: a nested
    /// object, else a block list. A key with neither is dropped, as before.
    private static func flushNested(
        _ result: inout [String: Any],
        key: String?,
        object: inout [String: Any],
        list: inout [String]
    ) {
        if let key {
            if !object.isEmpty {
                result[key] = object
            } else if !list.isEmpty {
                result[key] = list
            }
        }
        object = [:]
        list = []
    }

    /// Reads a frontmatter value that may be a block list, a flow list
    /// (`[a, b]`) or a comma-separated string.
    static func frontmatterList(_ value: Any?) -> [String] {
        let parts: [String]
        if let array = value as? [String] {
            parts = array
        } else if var raw = value as? String {
            raw = raw.trimmingCharacters(in: .whitespaces)
            if raw.hasPrefix("["), raw.hasSuffix("]") { raw = String(raw.dropFirst().dropLast()) }
            parts = raw.components(separatedBy: ",")
        } else {
            return []
        }
        return
            parts
            .map {
                $0.trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
            .filter { !$0.isEmpty }
    }

    /// Parses spec `allowed-tools`. The spec says space-separated, but files
    /// in the wild use commas or lists, and entries such as
    /// `Bash(git status:*)` contain spaces inside parentheses.
    static func parseAllowedTools(_ value: Any?) -> [String]? {
        if let array = value as? [String] {
            let tools = array.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return tools.isEmpty ? nil : tools
        }
        guard var raw = (value as? String)?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return nil
        }
        var commaSeparated = false
        if raw.hasPrefix("["), raw.hasSuffix("]") {
            raw = String(raw.dropFirst().dropLast())
            commaSeparated = true
        }
        var depth = 0
        if !commaSeparated {
            for char in raw {
                if char == "(" { depth += 1 } else if char == ")" { depth = max(0, depth - 1) }
                if char == ",", depth == 0 { commaSeparated = true; break }
            }
        }
        var tools: [String] = []
        var current = ""
        depth = 0
        for char in raw {
            if char == "(" { depth += 1 } else if char == ")" { depth = max(0, depth - 1) }
            let separates = depth == 0 && (commaSeparated ? char == "," : char.isWhitespace)
            if separates {
                tools.append(current)
                current = ""
            } else {
                current.append(char)
            }
        }
        tools.append(current)
        let cleaned =
            tools
            .map {
                $0.trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
            .filter { !$0.isEmpty }
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Top-level frontmatter blocks in source order: a key line plus every
    /// following line that belongs to it (indented children, list items,
    /// comments, blank lines). Used to carry unmodelled keys verbatim.
    static func topLevelFrontmatterBlocks(_ lines: [String]) -> [(key: String, lines: [String])] {
        var blocks: [(key: String, lines: [String])] = []
        for line in lines {
            let first = line.first
            let startsBlock =
                first != nil && first != " " && first != "\t" && first != "-" && first != "#"
                && line.contains(":")
            if startsBlock, let colon = line.firstIndex(of: ":") {
                let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                blocks.append((key, [line]))
            } else if !blocks.isEmpty {
                blocks[blocks.count - 1].lines.append(line)
            }
        }
        return blocks.map { block in
            var trimmed = block.lines
            while let last = trimmed.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
                trimmed.removeLast()
            }
            return (block.key, trimmed)
        }
    }

    /// Parse a single YAML value
    private static func parseYamlValue(_ value: String) -> Any {
        var v = value

        // Remove quotes if present
        if (v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'")) {
            v = String(v.dropFirst().dropLast())
            // Unescape quotes
            v = v.replacingOccurrences(of: "\\\"", with: "\"")
            v = v.replacingOccurrences(of: "\\'", with: "'")
        }

        // Parse booleans
        if v.lowercased() == "true" {
            return true
        } else if v.lowercased() == "false" {
            return false
        }

        return v
    }

    /// Escape special characters for YAML string
    private func escapeYamlString(_ string: String) -> String {
        return
            string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

// MARK: - Errors

public enum SkillParseError: Error, LocalizedError {
    case noFrontmatter
    case malformedFrontmatter
    case missingRequiredField(String)

    public var errorDescription: String? {
        switch self {
        case .noFrontmatter:
            return "Skill file must start with YAML frontmatter (---)"
        case .malformedFrontmatter:
            return "Could not parse YAML frontmatter"
        case .missingRequiredField(let field):
            return "Missing required field: \(field)"
        }
    }
}

// MARK: - Export/Import Support

extension Skill {
    /// Export format for sharing skills
    public struct ExportData: Codable {
        public let version: Int
        public let skill: Skill

        public init(skill: Skill) {
            self.version = 1
            // A fresh, non-built-in, plugin-free copy (new id on export).
            var copy = skill.importedCopy()
            copy.references = []
            copy.assets = []
            self.skill = copy
        }
    }

    /// Export this skill to JSON data
    public func exportToJSON() throws -> Data {
        let exportData = ExportData(skill: self)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(exportData)
    }

    /// Import a skill from JSON data
    public static func importFromJSON(_ data: Data) throws -> Skill {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let exportData = try decoder.decode(ExportData.self, from: data)
        return exportData.skill
    }
}

// MARK: - Agent Skills Format Compatibility
// Compatible with https://agentskills.io/specification

extension Skill {
    /// Convert name to Agent Skills format (lowercase, hyphens)
    public var xplaceholder_agentSkillsNamex: String {
        let sanitized = Self.agentSkillsSlug(for: name)
        return sanitized.isEmpty ? "skill-\(id.uuidString.prefix(8).lowercased())" : sanitized
    }

    /// The Agent Skills slug for an arbitrary name (lowercase, hyphens; may
    /// be empty). Shared by the display-name property above and by slug-based
    /// lookups: slash commands and on-disk directories surface this form
    /// (`code-reviewer`), and models copy it into `capabilities_load` ids, so
    /// both sides of a name comparison must slugify identically.
    public static func agentSkillsSlug(for name: String) -> String {
        name.lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "_", with: "-")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-")).inverted)
            .joined()
            .replacingOccurrences(of: "--", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// Export to Agent Skills SKILL.md format
    /// Compatible with: https://agentskills.io/specification
    public func toAgentSkillsFormat() -> String {
        toAgentSkillsFormatInternal(includeId: false)
    }

    /// Export to Agent Skills format with internal ID for local storage
    public func toAgentSkillsFormatWithId() -> String {
        toAgentSkillsFormatInternal(includeId: true)
    }

    private func toAgentSkillsFormatInternal(includeId: Bool) -> String {
        var yaml = "---\n"
        yaml += "name: \(xplaceholder_agentSkillsNamex)\n"

        // Description is required, truncate to 1024 chars per spec
        let truncatedDesc = String(description.prefix(1024))
        yaml += "description: \(escapeAgentSkillsYaml(truncatedDesc))\n"

        if let license, !license.isEmpty {
            yaml += "license: \(escapeAgentSkillsYaml(license))\n"
        }
        if let compatibility, !compatibility.isEmpty {
            yaml += "compatibility: \(escapeAgentSkillsYaml(compatibility))\n"
        }
        if let allowedTools, !allowedTools.isEmpty {
            // Space-separated per spec when every entry allows it; a block
            // list otherwise, so `Bash(git status:*)` survives intact.
            if allowedTools.allSatisfy({ !$0.contains(where: { $0.isWhitespace || $0 == "," }) }) {
                yaml += "allowed-tools: \(escapeAgentSkillsYaml(allowedTools.joined(separator: " ")))\n"
            } else {
                yaml += "allowed-tools:\n"
                for tool in allowedTools {
                    yaml += "  - \(escapeAgentSkillsYaml(tool))\n"
                }
            }
        }
        if let extraFrontmatter, !extraFrontmatter.isEmpty {
            yaml += extraFrontmatter + "\n"
        }

        // Metadata section
        yaml += "metadata:\n"
        if includeId {
            yaml += "  osaurus-id: \"\(id.uuidString)\"\n"
        }
        if let pluginId = pluginId {
            yaml += "  osaurus-plugin-id: \"\(pluginId)\"\n"
        }
        if let author = author {
            yaml += "  author: \(escapeAgentSkillsYaml(author))\n"
        }
        yaml += "  version: \"\(version)\"\n"
        if let category = category {
            yaml += "  category: \(escapeAgentSkillsYaml(category))\n"
        }
        if !keywords.isEmpty {
            yaml += "  keywords: \(escapeAgentSkillsYaml(keywords.joined(separator: ", ")))\n"
        }
        if let source {
            yaml += "  osaurus-source: \(escapeAgentSkillsYaml(source.repo))\n"
            if let path = source.path, !path.isEmpty {
                yaml += "  osaurus-source-path: \(escapeAgentSkillsYaml(path))\n"
            }
            if let commit = source.commit, !commit.isEmpty {
                yaml += "  osaurus-source-commit: \(escapeAgentSkillsYaml(commit))\n"
            }
            if let hash = source.contentHash, !hash.isEmpty {
                yaml += "  osaurus-source-hash: \(escapeAgentSkillsYaml(hash))\n"
            }
        }
        for key in (extraMetadata ?? [:]).keys.sorted() {
            guard let value = extraMetadata?[key] else { continue }
            yaml += "  \(key): \(escapeAgentSkillsYaml(value))\n"
        }

        yaml += "---\n\n"
        yaml += instructions

        return yaml
    }

    /// Parse from Agent Skills SKILL.md format
    /// Compatible with: https://agentskills.io/specification
    public static func parseAgentSkillsFormat(from markdown: String) throws -> Skill {
        let (frontmatter, frontmatterLines, body) = try extractFrontmatterWithLines(from: markdown)

        // Agent Skills format requires 'name' field
        guard let name = frontmatter["name"] as? String, !name.isEmpty else {
            throw SkillParseError.missingRequiredField("name")
        }

        // Description is required in Agent Skills format
        let description = frontmatter["description"] as? String ?? ""

        // Extract metadata if present
        var author: String?
        var version = "1.0.0"
        var category: String?
        var keywords: [String] = []
        var osaurusId: UUID?
        var pluginId: String?
        var source: SkillSource?
        var extraMetadata: [String: String] = [:]

        if let metadata = frontmatter["metadata"] as? [String: Any] {
            author = metadata["author"] as? String
            version = metadata["version"] as? String ?? "1.0.0"
            category = metadata["category"] as? String
            keywords = frontmatterList(metadata["keywords"])

            // Osaurus-specific metadata
            if let idString = metadata["osaurus-id"] as? String {
                osaurusId = UUID(uuidString: idString)
            }
            // Legacy `osaurus-enabled` metadata is intentionally ignored:
            // installed skills are always available.
            pluginId = metadata["osaurus-plugin-id"] as? String
            if let repo = metadata["osaurus-source"] as? String, !repo.isEmpty {
                source = SkillSource(
                    repo: repo,
                    path: metadata["osaurus-source-path"] as? String,
                    commit: metadata["osaurus-source-commit"] as? String,
                    contentHash: metadata["osaurus-source-hash"] as? String
                )
            }

            for (key, value) in metadata where !modelledMetadataKeys.contains(key) {
                if let string = value as? String {
                    extraMetadata[key] = string
                } else if let bool = value as? Bool {
                    extraMetadata[key] = bool ? "true" : "false"
                }
            }
        }

        // Top-level fallbacks. Osaurus exports these under `metadata:`, but
        // skill files in the wild commonly put them at the top level (the
        // Osaurus legacy format does too). Keywords are the discovery signal
        // `SkillSearchService` indexes, so dropping them on import silently
        // degrades capabilities_discover.
        if keywords.isEmpty {
            keywords = frontmatterList(frontmatter["keywords"])
        }
        if author == nil { author = frontmatter["author"] as? String }
        if category == nil { category = frontmatter["category"] as? String }
        if (frontmatter["metadata"] as? [String: Any])?["version"] == nil,
            let topVersion = frontmatter["version"] as? String, !topVersion.isEmpty
        {
            version = topVersion
        }

        let extraLines = topLevelFrontmatterBlocks(frontmatterLines)
            .filter { !modelledFrontmatterKeys.contains($0.key) }
            .flatMap(\.lines)
        let extraFrontmatter = extraLines.isEmpty ? nil : extraLines.joined(separator: "\n")

        // Convert Agent Skills name (lowercase-hyphen) to display name (Title Case)
        let displayName =
            name
            .split(separator: "-")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")

        return Skill(
            id: osaurusId ?? UUID(),
            name: displayName,
            description: description,
            version: version,
            author: author,
            category: category,
            keywords: keywords,
            instructions: body.trimmingCharacters(in: .whitespacesAndNewlines),
            isBuiltIn: false,
            createdAt: Date(),
            updatedAt: Date(),
            pluginId: pluginId,
            license: frontmatter["license"] as? String,
            compatibility: frontmatter["compatibility"] as? String,
            allowedTools: parseAllowedTools(frontmatter["allowed-tools"]),
            source: source,
            extraFrontmatter: extraFrontmatter,
            extraMetadata: extraMetadata.isEmpty ? nil : extraMetadata
        )
    }

    /// Top-level keys `parseAgentSkillsFormat` models (or deliberately
    /// drops, like the retired `osaurus-enabled` gate). Everything else is
    /// kept verbatim.
    static let modelledFrontmatterKeys: Set<String> = [
        "name", "description", "license", "compatibility", "allowed-tools", "metadata",
        "keywords", "author", "category", "version", "osaurus-enabled",
    ]

    /// `metadata` keys `parseAgentSkillsFormat` models or deliberately drops.
    static let modelledMetadataKeys: Set<String> = [
        "author", "version", "category", "keywords", "osaurus-id", "osaurus-plugin-id",
        "osaurus-enabled", "osaurus-source", "osaurus-source-path", "osaurus-source-commit",
        "osaurus-source-hash",
    ]

    /// Check if markdown content is in Agent Skills format
    public static func isAgentSkillsFormat(_ markdown: String) -> Bool {
        guard let (frontmatter, _) = try? extractFrontmatter(from: markdown) else {
            return false
        }
        // Agent Skills format has 'name' but no 'id' field
        let hasName = frontmatter["name"] != nil
        let hasId = frontmatter["id"] != nil
        return hasName && !hasId
    }

    /// Parse from either Osaurus or Agent Skills format (auto-detect)
    public static func parseAnyFormat(from markdown: String) throws -> Skill {
        if isAgentSkillsFormat(markdown) {
            return try parseAgentSkillsFormat(from: markdown)
        } else {
            return try parse(from: markdown)
        }
    }

    /// Escape string for Agent Skills YAML format
    private func escapeAgentSkillsYaml(_ string: String) -> String {
        // If string contains special chars, wrap in quotes
        let needsQuotes =
            string.contains(":") || string.contains("#") || string.contains("\"") || string.contains("'")
            || string.contains("\n") || string.hasPrefix(" ") || string.hasSuffix(" ")

        if needsQuotes {
            let escaped =
                string
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            return "\"\(escaped)\""
        }
        return string
    }
}
