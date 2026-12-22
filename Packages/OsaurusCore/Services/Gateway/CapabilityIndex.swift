//
//  CapabilityIndex.swift
//  osaurus
//
//  What the agent-mode Orchestrator can reach through the `capability`
//  gateway: one entry per installed capability, in a fixed order, rendered
//  as one line each in the system prompt. The index and the hot set change
//  only at an idle rebuild, so the prompt prefix and the tool schema stay
//  byte-identical between rebuilds.
//

import Foundation

public enum CapabilityKind: String, Codable, Sendable, CaseIterable {
    case skill
    case script
    case workflow
    case agent
    case mcp
    case plugin
}

public struct CapabilityEntry: Sendable, Equatable {
    public enum Backing: Sendable, Equatable {
        /// A registered tool, executed by name.
        case tool
        /// A skill, read for its instructions.
        case skill
    }

    public let name: String
    public let kind: CapabilityKind
    public let useWhen: String
    public let parameters: JSONValue?
    public let backing: Backing

    public init(name: String, kind: CapabilityKind, useWhen: String, parameters: JSONValue?, backing: Backing) {
        self.name = name
        self.kind = kind
        self.useWhen = useWhen
        self.parameters = parameters
        self.backing = backing
    }
}

public struct CapabilityIndex: Sendable, Equatable {
    /// Sorted by name, so the same installed set always renders the same bytes.
    public let entries: [CapabilityEntry]
    /// Entries promoted to native tools; they stay listed in the index.
    public let hotSet: [String]

    public init(entries: [CapabilityEntry], hotSet: [String]) {
        var seen = Set<String>()
        self.entries = entries.sorted { $0.name < $1.name }.filter { seen.insert($0.name).inserted }
        let names = Set(self.entries.filter { $0.backing == .tool }.map(\.name))
        self.hotSet = Array(Set(hotSet).intersection(names)).sorted()
    }

    public static let empty = CapabilityIndex(entries: [], hotSet: [])

    public func entry(named name: String) -> CapabilityEntry? {
        entries.first { $0.name == name }
    }

    static func line(_ entry: CapabilityEntry) -> String {
        let useWhen = entry.useWhen.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "- \(entry.name) (\(entry.kind.rawValue))" + (useWhen.isEmpty ? "" : ": \(useWhen)")
    }

    /// One line per entry, for the system prompt. Nil when nothing is installed.
    public var renderedLines: String? {
        entries.isEmpty ? nil : entries.map(Self.line).joined(separator: "\n")
    }
}

public enum CapabilityIndexScope {
    /// Whether skills that ship with the app join the index. Evals turn this
    /// off so that compared arms expose the same capabilities.
    @TaskLocal public static var includesBuiltInSkills = true
}

/// Builds the index from what is installed and granted to the Orchestrator.
@MainActor
enum CapabilityIndexBuilder {
    static func build(agentId: UUID, hotSet: [String]) -> CapabilityIndex {
        var entries: [CapabilityEntry] = []
        let registry = ToolRegistry.shared
        for tool in registry.listDynamicTools() where registry.isDynamicToolGranted(tool.name, agentId: agentId) {
            entries.append(
                CapabilityEntry(
                    name: tool.name, kind: registry.capabilityKind(forTool: tool.name), useWhen: tool.description,
                    parameters: tool.parameters, backing: .tool))
        }
        let owner = AgentManager.shared.agent(for: agentId)
        let skills = SkillManager.shared.skills.filter {
            (owner?.allowsSkill($0) ?? true) && (CapabilityIndexScope.includesBuiltInSkills || !$0.isBuiltIn)
        }
        let skillNames = SkillScope.capabilityNames(for: skills)
        for skill in skills {
            entries.append(
                CapabilityEntry(
                    name: skillNames[skill.id] ?? skill.name, kind: .skill, useWhen: skill.description,
                    parameters: nil, backing: .skill))
        }
        return CapabilityIndex(entries: entries, hotSet: hotSet)
    }
}

/// The Orchestrator's current index. Composition and the gateway read the
/// same snapshot; only `idleRebuild` replaces it, and only then is the hot
/// set re-read from the stored configuration.
@MainActor
public enum CapabilityIndexStore {
    private static var current: CapabilityIndex?

    /// The current index, built on first use.
    public static func snapshot() -> CapabilityIndex {
        if let current { return current }
        return idleRebuild()
    }

    /// Re-reads what is installed and the stored hot set. Call only while the
    /// user is away: the next request's prompt and schema change from here.
    @discardableResult
    public static func idleRebuild() -> CapabilityIndex {
        let index = CapabilityIndexBuilder.build(
            agentId: Agent.defaultId, hotSet: DefaultAgentConfigurationStore.load().capabilityHotSet)
        current = index
        return index
    }

    public static func _resetForTests() {
        current = nil
    }
}

/// Checks tool arguments against a capability's JSON schema after
/// generation: a JSON object, every required key present and non-empty, no
/// undeclared key, and each value of its declared type. This measures
/// argument errors; it does not constrain decoding.
public enum CapabilityArgumentValidator {
    public static func errors(_ arguments: String, schema: JSONValue?) -> [String] {
        guard let object = JSONValue.parse(arguments)?.objectValue else { return ["arguments are not a JSON object"] }
        let properties = schema?.objectValue?["properties"]?.objectValue ?? [:]
        let required = schema?.objectValue?["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
        var errors: [String] = []
        for key in required {
            switch object[key] {
            case nil, .null?: errors.append("missing required `\(key)`")
            case .string(let s)? where s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                errors.append("empty required `\(key)`")
            default: break
            }
        }
        for (key, value) in object.sorted(by: { $0.key < $1.key }) {
            guard let property = properties[key] else {
                errors.append("undeclared `\(key)`")
                continue
            }
            guard let type = property.objectValue?["type"]?.stringValue, !matches(value, type: type) else { continue }
            errors.append("`\(key)` is not \(type)")
        }
        return errors
    }

    private static func matches(_ value: JSONValue, type: String) -> Bool {
        switch (type, value) {
        case ("string", .string), ("boolean", .bool), ("object", .object), ("array", .array), (_, .null): return true
        case ("number", .number): return true
        case ("integer", .number(let n)): return n.rounded() == n
        default: return false
        }
    }
}
