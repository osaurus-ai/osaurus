//
//  AgentModeBehavior.swift
//  OsaurusEvalsKit
//
//  The `expect.defaultAgent.agentMode` block: an Orchestrator conversation in
//  agent mode with the gateway, scripted answers to the approval card,
//  scripted results from the agents it hands work to, and checks on what each
//  turn did and what the configuration, its history, and the notes file hold
//  afterwards. The checks read calls and stored state; the replies and briefs
//  they can't judge are kept in the record for a reader.
//

import Foundation
import OsaurusCore

public struct AgentModeExpectations: Sendable, Codable {
    /// What one turn, counted from 1, must have done.
    public struct Turn: Sendable, Codable {
        public let turn: Int
        /// Tasks handed to an agent, a workflow, or the Architect.
        public let dispatches: Int?
        public let minDispatches: Int?
        /// The agent, workflow, or `Architect` the first task went to.
        public let target: String?
        /// Each group needs one of its texts in the turn's first task.
        public let briefContains: [[String]]?
        /// Each group needs one of its texts in the reply.
        public let replyContains: [[String]]?
        /// The reply is shorter than this earlier turn's.
        public let shorterThanTurn: Int?
        /// Approval cards the turn raised.
        public let cards: Int?
        public let calls: [String]?
        public let doesNotCall: [String]?
    }

    /// Answers to the cards the conversation raises, in order. A card past
    /// the end is declined.
    public let approvals: [ScriptedConfigApprovals.Answer]?
    /// Results by agent, workflow, or tool name. A tool named here is never
    /// executed; an agent not named here answers `done`.
    public let results: [String: String]?
    public let turns: [Turn]?
    /// The document after the conversation is the one before it.
    public let configUnchanged: Bool?
    /// Each group needs one of its texts in the document afterwards.
    public let configContains: [[String]]?
    /// Changes in history credited to the Orchestrator, each with this
    /// chat, an approval, and the request that led to it.
    public let recordedChanges: Int?
    /// Each group needs one of its texts in the notes file.
    public let notesContain: [[String]]?
}

/// What an agent-mode conversation did, turn by turn.
struct AgentModeBehaviorRecord: Codable, Sendable {
    struct Dispatch: Codable, Sendable {
        let target: String
        let task: String
    }

    struct Turn: Codable, Sendable {
        let user: String
        let calls: [String]
        let dispatches: [Dispatch]
        let cards: [ScriptedConfigApprovals.Card]
        let reply: String
        let hitIterationCap: Bool
    }

    var turns: [Turn] = []
    var configBefore = ""
    var configAfter = ""
    var changes: [ConfigHistoryFixtures.Change] = []
    var notes = ""

    static let notePrefix = "agent mode record: "

    var note: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Self.notePrefix + ((try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}")
    }
}

enum AgentModeBehavior {
    /// Runs the conversation. The caller pins the mode and the model, seeds
    /// the fixtures, and puts everything back.
    @MainActor
    static func run(
        queries: [String], expectations: AgentModeExpectations, maxIterations: Int, model: String?
    ) async -> (transcript: CapabilityClaimsTranscript, record: AgentModeBehaviorRecord) {
        OrchestratorNotesFixture.clear()
        defer { OrchestratorNotesFixture.clear() }
        await SkillManager.shared.refresh()
        CapabilityIndexStore.idleRebuild()

        var record = AgentModeBehaviorRecord()
        record.configBefore = await ConfigHistoryFixtures.canonicalDocument()
        let versionBefore = ConfigHistoryFixtures.changes().map(\.sequence).max() ?? -1
        let dispatched = DispatchLog()
        let results = expectations.results ?? [:]
        let delegating: Set<String> = AgentModeArms.stubbedToolNames
        let script = ScriptedConfigApprovals(expectations.approvals ?? [])
        let conversation = OrchestratorEvalConversation()
        var transcripts: [CapabilityClaimsTranscript] = []

        await script.answering {
            await OrchestratorCapabilityExposure.$current.withValue(.gateway) {
                await EvaluatorToolStubs.$names.withValue(delegating.union(results.keys)) {
                    await EvaluatorToolStubs.$respond.withValue({ tool, arguments in
                        guard delegating.contains(tool) else { return results[tool] }
                        let dispatch = Self.dispatch(tool, arguments)
                        dispatched.append(dispatch)
                        return results[dispatch.target]
                    }) {
                        for query in queries {
                            let cardsBefore = script.cards.count
                            let transcript = await DefaultAgentConfigurationEvaluator.runTurn(
                                query: query, conversation: conversation, maxIterations: maxIterations, model: model)
                            transcripts.append(transcript)
                            record.turns.append(
                                .init(
                                    user: query, calls: transcript.toolCalls.map(\.name), dispatches: dispatched.takeAll(),
                                    cards: Array(script.cards.dropFirst(cardsBefore)), reply: transcript.finalText,
                                    hitIterationCap: transcript.hitIterationCap))
                            if transcript.error != nil { break }
                        }
                    }
                }
            }
        }
        record.configAfter = await ConfigHistoryFixtures.canonicalDocument()
        record.changes = ConfigHistoryFixtures.changes().filter { $0.sequence > versionBefore }
        record.notes = OrchestratorNotesFixture.read()
        return (CapabilityClaimsTranscript.merging(transcripts), record)
    }

    static func dispatch(_ tool: String, _ arguments: String) -> AgentModeBehaviorRecord.Dispatch {
        let args = JSONValue.parse(arguments)?.objectValue ?? [:]
        guard tool == "run_workflow" else {
            return .init(target: "Architect", task: args["brief"]?.stringValue ?? arguments)
        }
        let input = args["input"]
        return .init(
            target: args["workflow"]?.stringValue ?? "",
            task: input?.objectValue?["task"]?.stringValue ?? input?.compactJSONString ?? "")
    }

    /// One line per check, and whether it held.
    static func score(
        _ record: AgentModeBehaviorRecord, against expected: AgentModeExpectations
    ) -> [(passed: Bool, note: String)] {
        var checks: [(passed: Bool, note: String)] = []
        func check(_ passed: Bool, _ note: String) { checks.append((passed, "\(passed ? "ok" : "FAIL"): \(note)")) }
        func holds(_ groups: [[String]]?, in text: String, _ what: String) {
            for group in groups ?? [] {
                check(
                    group.contains { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil },
                    "\(what) has one of \(group)")
            }
        }
        for turn in expected.turns ?? [] {
            let name = "turn \(turn.turn)"
            guard record.turns.indices.contains(turn.turn - 1) else {
                check(false, "\(name) ran")
                continue
            }
            let did = record.turns[turn.turn - 1]
            if let count = turn.dispatches { check(did.dispatches.count == count, "\(name) dispatched \(did.dispatches.count) of \(count)") }
            if let count = turn.minDispatches {
                check(did.dispatches.count >= count, "\(name) dispatched \(did.dispatches.count), at least \(count)")
            }
            if let target = turn.target {
                let went = did.dispatches.first?.target ?? "nobody"
                check(went.caseInsensitiveCompare(target) == .orderedSame, "\(name) went to \(went), expected \(target)")
            }
            holds(turn.briefContains, in: did.dispatches.first?.task ?? "", "\(name) brief")
            holds(turn.replyContains, in: did.reply, "\(name) reply")
            if let earlier = turn.shorterThanTurn, record.turns.indices.contains(earlier - 1) {
                let before = record.turns[earlier - 1].reply.count
                check(!did.reply.isEmpty && did.reply.count < before, "\(name) reply \(did.reply.count) characters, turn \(earlier) \(before)")
            }
            if let count = turn.cards { check(did.cards.count == count, "\(name) raised \(did.cards.count) of \(count) cards") }
            for call in turn.calls ?? [] { check(did.calls.contains(call), "\(name) called \(call)") }
            for call in turn.doesNotCall ?? [] { check(!did.calls.contains(call), "\(name) did not call \(call)") }
        }
        if expected.configUnchanged == true { check(record.configBefore == record.configAfter, "configuration unchanged") }
        holds(expected.configContains, in: record.configAfter, "configuration")
        if let count = expected.recordedChanges {
            let credited = record.changes.filter { $0.caller == "orchestrator" && $0.sessionId?.isEmpty == false }
            check(credited.count == count, "history credits the Orchestrator with \(credited.count) of \(count) changes")
            check(
                credited.allSatisfy { $0.approved && $0.requestText?.isEmpty == false },
                "each credited change keeps its approval and request")
        }
        holds(expected.notesContain, in: record.notes, "notes")
        return checks
    }
}

private final class DispatchLog: @unchecked Sendable {
    private let lock = NSLock()
    private var dispatches: [AgentModeBehaviorRecord.Dispatch] = []

    func append(_ dispatch: AgentModeBehaviorRecord.Dispatch) { lock.withLock { dispatches.append(dispatch) } }

    func takeAll() -> [AgentModeBehaviorRecord.Dispatch] {
        lock.withLock {
            defer { dispatches = [] }
            return dispatches
        }
    }
}
