//
//  OrchestratorNotes.swift
//  osaurus
//
//  The agent-mode Orchestrator's notes file: a short Markdown file of
//  lasting preferences and working patterns. The Orchestrator writes it at
//  any time through `working_notes`; the copy in its prompt changes only at
//  an idle rebuild (`CapabilityIndexStore`), so a write never moves bytes an
//  earlier request sent. Memory holds what was discussed; this holds how to
//  work.
//

import Foundation

enum OrchestratorNotes {
    enum EditError: Error, Equatable {
        case tooLong(limit: Int, length: Int)
        case notFound
        case ambiguous
    }

    private static let lock = NSLock()

    static func read() -> String {
        (try? String(contentsOf: OsaurusPaths.orchestratorNotesFile(), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func add(_ text: String, limit: Int) throws -> String {
        try edit(limit: limit) { notes in
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return notes.isEmpty ? line : notes + "\n" + line
        }
    }

    /// Replaces the one place `old` occurs; an empty `new` removes it.
    static func replace(_ old: String, with new: String, limit: Int) throws -> String {
        try edit(limit: limit) { notes in
            let parts = notes.components(separatedBy: old)
            guard !old.isEmpty, parts.count > 1 else { throw EditError.notFound }
            guard parts.count == 2 else { throw EditError.ambiguous }
            return parts.joined(separator: new)
        }
    }

    private static func edit(limit: Int, _ change: (String) throws -> String) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        let lines = try change(read()).components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let notes = lines.joined(separator: "\n")
        guard notes.count <= limit else { throw EditError.tooLong(limit: limit, length: notes.count) }
        let file = OsaurusPaths.orchestratorNotesFile()
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((notes + "\n").utf8).write(to: file, options: .atomic)
        return notes
    }
}

/// The notes file for an eval case, which starts and ends without one.
public enum OrchestratorNotesFixture {
    public static func read() -> String { OrchestratorNotes.read() }
    public static func clear() { try? FileManager.default.removeItem(at: OsaurusPaths.orchestratorNotesFile()) }
}

final class WorkingNotesTool: OsaurusTool, @unchecked Sendable {
    static let toolName = "working_notes"

    enum Action: String, CaseIterable {
        case read, add, replace
    }

    let name = WorkingNotesTool.toolName
    let description =
        "Your own short notes file, for lasting preferences and ways of working the user has settled on. "
        + "`add` appends `text` as a line. `replace` swaps the exact text in `old` for `text`, or removes it "
        + "when `text` is empty. `read` returns the file."

    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "action": .object([
                "type": .string("string"),
                "enum": .array(Action.allCases.map { .string($0.rawValue) }),
            ]),
            "text": .object(["type": .string("string"), "description": .string("One line, for add and replace.")]),
            "old": .object(["type": .string("string"), "description": .string("Exact text to replace.")]),
        ]),
        "required": .array([.string("action")]),
    ])

    var parameterOrder: [String]? { ["action", "text", "old"] }

    func execute(argumentsJSON: String) async throws -> String {
        guard ChatExecutionContext.currentAgentId == Agent.defaultId,
            DefaultAgentConfigurationStore.currentOrchestratorMode == .agent
        else {
            return ToolEnvelope.failure(
                kind: .unavailable, message: "Only the Orchestrator in agent mode keeps these notes.", tool: name,
                retryable: false)
        }
        guard let limit = AgentModeRuntimeConfig.bundled?.notes.maxCharacters else {
            return ToolEnvelope.failure(kind: .unavailable, message: "Notes are unavailable.", tool: name, retryable: false)
        }
        let args = JSONValue.parse(argumentsJSON)?.objectValue ?? [:]
        guard let action = args["action"]?.stringValue.flatMap(Action.init(rawValue:)) else {
            return invalid("`action` must be read, add, or replace.", field: "action")
        }
        let text = args["text"]?.stringValue ?? ""
        do {
            let notes: String
            switch action {
            case .read:
                notes = OrchestratorNotes.read()
                return ToolEnvelope.success(tool: name, text: notes.isEmpty ? "The notes file is empty." : notes)
            case .add:
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return invalid("`text` is required for add.", field: "text")
                }
                notes = try OrchestratorNotes.add(text, limit: limit)
            case .replace:
                notes = try OrchestratorNotes.replace(args["old"]?.stringValue ?? "", with: text, limit: limit)
            }
            await CapabilityIndexIdleRebuilder.shared.installedSetChanged()
            return ToolEnvelope.success(tool: name, text: "Saved. The notes now read:\n" + notes)
        } catch OrchestratorNotes.EditError.tooLong(let limit, let length) {
            return invalid(
                "The notes would be \(length) characters; the limit is \(limit). Shorten or remove a line first. "
                    + "Nothing was saved.", field: "text")
        } catch OrchestratorNotes.EditError.notFound {
            return invalid("`old` is not in the notes. Nothing was saved.", field: "old")
        } catch OrchestratorNotes.EditError.ambiguous {
            return invalid("`old` occurs more than once. Give more of the line. Nothing was saved.", field: "old")
        } catch {
            return ToolEnvelope.failure(kind: .executionError, message: error.localizedDescription, tool: name)
        }
    }

    private func invalid(_ message: String, field: String) -> String {
        ToolEnvelope.failure(kind: .invalidArgs, message: message, field: field, tool: name)
    }
}
