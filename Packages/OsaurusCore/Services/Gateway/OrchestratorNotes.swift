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

    static func add(_ text: String, limit: Int, source: MemorySource? = nil) throws -> String {
        try edit(limit: limit, source: source) { notes in
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return notes.isEmpty ? line : notes + "\n" + line
        }
    }

    /// Replaces the one place `old` occurs; an empty `new` removes it.
    static func replace(_ old: String, with new: String, limit: Int, source: MemorySource? = nil) throws -> String {
        try edit(limit: limit, source: source) { notes in
            let parts = notes.components(separatedBy: old)
            guard !old.isEmpty, parts.count > 1 else { throw EditError.notFound }
            guard parts.count == 2 else { throw EditError.ambiguous }
            return parts.joined(separator: new)
        }
    }

    private static func edit(
        limit: Int, source: MemorySource?, _ change: (String) throws -> String
    ) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        let before = lines(read())
        let after = lines(try change(before.joined(separator: "\n")))
        let notes = after.joined(separator: "\n")
        guard notes.count <= limit else { throw EditError.tooLong(limit: limit, length: notes.count) }
        try write(after)
        if let source, let edit = Edit(from: before, to: after, source: source) { try write(edits() + [edit]) }
        return notes
    }

    private static func lines(_ notes: String) -> [String] {
        notes.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private static func write(_ lines: [String]) throws {
        let file = OsaurusPaths.orchestratorNotesFile()
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file, options: .atomic)
    }

    // MARK: Sources

    /// One change to the notes and the exchange it was made in.
    struct Edit: Codable, Equatable {
        let conversation: UUID
        let turn: UUID
        /// The line it starts at.
        var line: Int
        var removed: [String]
        var added: [String]

        /// Nil when nothing changed.
        init?(from before: [String], to after: [String], source: MemorySource) {
            let same = zip(before, after).prefix { $0 == $1 }.count
            let sameAtEnd = zip(before.dropFirst(same).reversed(), after.dropFirst(same).reversed())
                .prefix { $0 == $1 }.count
            conversation = source.conversation
            turn = source.turn
            line = same
            removed = Array(before[same ..< before.count - sameAtEnd])
            added = Array(after[same ..< after.count - sameAtEnd])
            guard !removed.isEmpty || !added.isEmpty else { return nil }
        }
    }

    /// Every change with a known exchange, oldest first.
    static func edits() -> [Edit] {
        guard let data = try? Data(contentsOf: OsaurusPaths.orchestratorNotesSourcesFile()) else { return [] }
        return (try? JSONDecoder().decode([Edit].self, from: data)) ?? []
    }

    /// Undoes what these exchanges wrote, newest first, and returns whether
    /// the notes changed. A line that a later exchange wrote over is that
    /// one's and stays; undoing the later one no longer brings theirs back.
    @discardableResult
    static func remove(_ turns: Set<UUID>) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var edits = edits()
        guard edits.contains(where: { turns.contains($0.turn) }) else { return false }
        let before = lines(read())
        var notes = before
        for index in edits.indices.reversed() where turns.contains(edits[index].turn) {
            let edit = edits.remove(at: index)
            let growth = edit.removed.count - edit.added.count
            /// Where its lines are now, following the edits after it.
            var place = edit.line
            var isInNotes = true
            for later in edits.indices[index...] {
                let end = edits[later].line + edits[later].removed.count
                if edits[later].line >= place + edit.added.count {
                    edits[later].line += growth
                } else if end <= place {
                    place += edits[later].added.count - edits[later].removed.count
                } else {
                    if let range = range(of: edit.added, in: edits[later].removed, near: place - edits[later].line) {
                        edits[later].removed.replaceSubrange(range, with: edit.removed)
                    } else {
                        edits[later].removed.removeAll(where: edit.added.contains)
                        notes.removeAll(where: edit.added.contains)
                    }
                    isInNotes = false
                    break
                }
            }
            guard isInNotes else { continue }
            // The user may have edited the file by hand.
            if let range = range(of: edit.added, in: notes, near: place) {
                notes.replaceSubrange(range, with: edit.removed)
            } else {
                notes.removeAll(where: edit.added.contains)
            }
        }
        if notes != before { try write(notes) }
        try write(edits)
        return notes != before
    }

    /// The place closest to `near` where `block` stands.
    private static func range(of block: [String], in lines: [String], near: Int) -> Range<Int>? {
        guard !block.isEmpty else { return min(max(near, 0), lines.count) ..< min(max(near, 0), lines.count) }
        guard lines.count >= block.count else { return nil }
        return (0 ... lines.count - block.count)
            .filter { Array(lines[$0 ..< $0 + block.count]) == block }
            .min { abs($0 - near) < abs($1 - near) }
            .map { $0 ..< $0 + block.count }
    }

    private static func write(_ edits: [Edit]) throws {
        try JSONEncoder().encode(edits).write(to: OsaurusPaths.orchestratorNotesSourcesFile(), options: .atomic)
    }
}

/// The notes file for an eval case, which starts and ends without one.
public enum OrchestratorNotesFixture {
    public static func read() -> String { OrchestratorNotes.read() }
    public static func clear() {
        try? FileManager.default.removeItem(at: OsaurusPaths.orchestratorNotesFile())
        try? FileManager.default.removeItem(at: OsaurusPaths.orchestratorNotesSourcesFile())
    }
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
                notes = try OrchestratorNotes.add(text, limit: limit, source: ChatExecutionContext.homeTurn)
            case .replace:
                notes = try OrchestratorNotes.replace(
                    args["old"]?.stringValue ?? "", with: text, limit: limit, source: ChatExecutionContext.homeTurn)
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
