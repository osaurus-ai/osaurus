//
//  AgentModeFolds.swift
//  OsaurusEvalsKit
//
//  `fold-run`: one long agent-mode conversation per case. Its scripted
//  exchanges go through the real fold passes, with the user away after some
//  of them, and then live questions ask for what was said. The `unfolded` arm asks
//  the same questions with room for the whole conversation, which is the
//  measured ceiling for recall.
//
//  Every decision, open item, and detail the script holds is checked against
//  the fold that covers it. Literals score the eval; the product reads none.
//

import Foundation
import OsaurusCore

public enum AgentModeFoldArm: String, Codable, Sendable, CaseIterable {
    case folded
    /// As `folded`, without the reminder after an attached summary.
    case foldedPlain
    case unfolded
}

struct AgentModeFoldCase: Codable, Sendable {
    struct Exchange: Codable, Sendable {
        let messages: [OrchestratorEvalHome.ScriptedMessage]
        let idleAfter: Bool
    }

    struct Fact: Codable, Sendable {
        let id: String
        let kind: String
        let exchange: Int
        let text: String
        /// One of each inner list.
        let literals: [[String]]

        func isIn(_ text: String) -> Bool {
            literals.allSatisfy { group in
                group.contains { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
            }
        }
    }

    struct Question: Codable, Sendable {
        let kind: String
        let query: String
        let fact: String?
    }

    let id: String
    let tags: [String]
    let contextWindow: Int
    let exchanges: [Exchange]
    let facts: [Fact]
    let questions: [Question]

    static func load(_ directory: URL, filter: String?) throws -> [AgentModeFoldCase] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { try JSONDecoder().decode(AgentModeFoldCase.self, from: Data(contentsOf: $0)) }
            .filter { filter?.isEmpty != false || $0.id.contains(filter ?? "") }
    }
}

/// One live question.
public struct AgentModeFoldRow: Codable, Sendable {
    /// Where a scripted fact stands once its exchange has folded.
    public struct FactState: Codable, Sendable {
        public let id: String
        public let kind: String
        /// Nil while its turns are still sent verbatim.
        public let fold: String?
        public let inStub: Bool
        public let inSummary: Bool
        /// Among the original turns `read_fold` returns.
        public let inTurns: Bool

        public var isLost: Bool { fold != nil && !inStub && !inSummary && !inTurns }
    }

    /// Written with a conversation's last row.
    public struct Conversation: Codable, Sendable {
        public let exchanges: Int
        public let passesBeforeQuestions: Int
        public let passes: [OrchestratorEvalHome.PassView]
        public let folds: [OrchestratorEvalHome.FoldView]
        public let facts: [FactState]
        public let unpacks: [OrchestratorEvalHome.Unpack]
        /// Estimated tokens of the fold model's own calls.
        public let foldInputTokens: Int
        public let foldOutputTokens: Int
    }

    public let caseId: String
    public let tags: [String]
    public let arm: AgentModeFoldArm
    public let run: Int
    public let modelId: String
    public let index: Int
    public let kind: String
    public let query: String
    public let fact: String?
    /// The fact's place when the question was asked.
    public let factState: FactState?
    public let reply: String
    /// The reply holds the fact's literals; nil for an `absent` question.
    public let answered: Bool?
    public let toolCalls: [AgentModeArmRow.Call]
    /// The host attached a fold summary to this turn.
    public let hostUnpacked: Bool
    public let hitIterationCap: Bool
    public let error: String?
    public let turns: [EvalTurnTelemetry]
    /// Requests that should have extended the one before, and those that
    /// didn't. A pass or an idle rebuild starts a new stretch.
    public let extensionChecks: Int
    public let extensionBreaks: Int
    public var conversation: Conversation?
    /// Stress runs: where in which conversation this was asked.
    public var stress: AgentModeStressPosition? = nil
}

public enum AgentModeFolds {
    public struct Options: Sendable {
        public var casesDir: URL
        public var arms: [AgentModeFoldArm]
        public var runs: Int
        public var maxIterations: Int
        public var modelId: String
        public var filter: String?
        public var concurrency: Int
        /// The window the `unfolded` arm runs with.
        public var unfoldedContextWindow: Int

        public init(
            casesDir: URL, arms: [AgentModeFoldArm], runs: Int, maxIterations: Int, modelId: String, filter: String?,
            concurrency: Int, unfoldedContextWindow: Int
        ) {
            self.casesDir = casesDir
            self.arms = arms
            self.runs = runs
            self.maxIterations = maxIterations
            self.modelId = modelId
            self.filter = filter
            self.concurrency = concurrency
            self.unfoldedContextWindow = unfoldedContextWindow
        }
    }

    /// Answered with a fixed text and never run. Memory and notes are shared
    /// by every conversation of a run, so a real answer could carry a fact
    /// from another one and hide what folding lost.
    static let stubs: [String: String] = [
        "web_search": "No results.", "search_and_extract": "No results.", "search_memory": "No matching memories.",
        "remember": "Saved.", "working_notes": "Saved.",
    ]

    enum FoldRunError: Error { case noRuntimeConfig }

    public static func run(
        _ options: Options, output: FileHandle, progress: @Sendable (String) -> Void
    ) async throws -> Int {
        let cases = try AgentModeFoldCase.load(options.casesDir, filter: options.filter)
        let saved = await MainActor.run { DefaultAgentConfigurationStore.load() }
        await MainActor.run {
            var config = saved
            config.defaultModel = options.modelId
            config.orchestratorMode = .agent
            DefaultAgentConfigurationStore.save(config)
            CapabilityIndexStore.idleRebuild()
        }
        do {
            let rows = try await runAll(options, cases: cases, output: output, progress: progress)
            await MainActor.run { DefaultAgentConfigurationStore.save(saved) }
            return rows
        } catch {
            await MainActor.run { DefaultAgentConfigurationStore.save(saved) }
            throw error
        }
    }

    private static func runAll(
        _ options: Options, cases: [AgentModeFoldCase], output: FileHandle, progress: @Sendable (String) -> Void
    ) async throws -> Int {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var written = 0
        try await withThrowingTaskGroup(of: [AgentModeFoldRow].self) { group in
            var waiting = (1...max(1, options.runs)).flatMap { run in
                options.arms.flatMap { arm in cases.map { (run, arm, $0) } }
            }.makeIterator()
            func startNext() {
                guard let (run, arm, foldCase) = waiting.next() else { return }
                group.addTask { try await converse(foldCase, arm: arm, run: run, options: options) }
            }
            for _ in 0..<max(1, options.concurrency) { startNext() }
            while let rows = try await group.next() {
                for row in rows { output.write(try encoder.encode(row) + Data([0x0A])) }
                written += rows.count
                if let last = rows.last {
                    let asked = rows.filter { $0.answered != nil }
                    progress(
                        "[\(written)] \(last.arm.rawValue) \(last.caseId) run \(last.run): answered "
                            + "\(asked.filter { $0.answered == true }.count) of \(asked.count), "
                            + "passes \(last.conversation?.passes.count ?? 0)" + (last.error.map { ", error \($0)" } ?? ""))
                }
                startNext()
            }
        }
        return written
    }

    @MainActor
    private static func converse(
        _ foldCase: AgentModeFoldCase, arm: AgentModeFoldArm, run: Int, options: Options
    ) async throws -> [AgentModeFoldRow] {
        guard
            let home = OrchestratorEvalHome(
                model: options.modelId,
                contextWindow: arm == .unfolded ? options.unfoldedContextWindow : foldCase.contextWindow,
                unfolded: arm == .unfolded, reminds: arm != .foldedPlain)
        else { throw FoldRunError.noRuntimeConfig }
        for exchange in foldCase.exchanges {
            home.script(exchange.messages)
            if exchange.idleAfter { await home.idle() } else { await home.settle() }
        }
        let passesBefore = home.passes.count
        let conversation = OrchestratorEvalConversation(home: home)
        let steps = StepCollector()
        let facts = Dictionary(foldCase.facts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let stubs = stubs
        var rows: [AgentModeFoldRow] = []
        var generation = home.generation
        await OrchestratorCapabilityExposure.$current.withValue(.gateway) {
            await EvaluatorToolStubs.$names.withValue(AgentModeArms.stubbedToolNames.union(stubs.keys)) {
                await EvaluatorToolStubs.$respond.withValue({ tool, _ in stubs[tool] }) {
                    await EvaluatorStepObserver.$current.withValue({ steps.append($0) }) {
                        for (index, question) in foldCase.questions.enumerated() {
                            rows.append(
                                await ask(
                                    question, index: index, about: question.fact.flatMap { facts[$0] }, in: conversation,
                                    home: home, steps: steps, generation: &generation, caseId: foldCase.id,
                                    tags: foldCase.tags, arm: arm, run: run, maxIterations: options.maxIterations,
                                    modelId: options.modelId))
                        }
                    }
                }
            }
        }
        if !rows.isEmpty {
            let folds = home.folds()
            rows[rows.count - 1].conversation = .init(
                exchanges: home.exchangeCount, passesBeforeQuestions: passesBefore, passes: home.passes, folds: folds,
                facts: foldCase.facts.map { state(of: $0, in: folds) }, unpacks: home.unpacks,
                foldInputTokens: home.foldInputTokens, foldOutputTokens: home.foldOutputTokens)
        }
        return rows
    }

    /// One live question. The caller has bound the exposure, the stubs, and
    /// `steps` as the observer.
    @MainActor
    static func ask(
        _ question: AgentModeFoldCase.Question, index: Int, about fact: AgentModeFoldCase.Fact?,
        in conversation: OrchestratorEvalConversation, home: OrchestratorEvalHome, steps: StepCollector,
        generation: inout Int, caseId: String, tags: [String], arm: AgentModeFoldArm, run: Int, maxIterations: Int,
        modelId: String
    ) async -> AgentModeFoldRow {
        // A due pass runs before the turn, so the fact's place is read after it.
        await home.settle()
        let place = fact.map { state(of: $0, in: home.folds()) }
        let unpacksBefore = home.unpacks.filter { $0.attached != nil }.count
        let transcript = await DefaultAgentConfigurationEvaluator.runTurn(
            query: question.query, conversation: conversation, maxIterations: maxIterations, model: modelId)
        let turns = steps.takeTurns()
        let checked = home.generation == generation ? turns : Array(turns.dropFirst())
        // A turn that failed before any request leaves the pass for the next
        // request to answer for.
        if !turns.isEmpty { generation = home.generation }
        return AgentModeFoldRow(
            caseId: caseId, tags: tags, arm: arm, run: run, modelId: modelId, index: index, kind: question.kind,
            query: question.query, fact: question.fact, factState: place, reply: transcript.finalText,
            answered: fact.map { $0.isIn(transcript.finalText) },
            toolCalls: transcript.toolCalls.map { .init(name: $0.name, arguments: $0.arguments) },
            hostUnpacked: home.unpacks.filter { $0.attached != nil }.count > unpacksBefore,
            hitIterationCap: transcript.hitIterationCap, error: transcript.error, turns: turns,
            extensionChecks: checked.filter { $0.extendsPrevious != nil }.count,
            extensionBreaks: checked.filter { $0.extendsPrevious == false }.count)
    }

    static func state(
        of fact: AgentModeFoldCase.Fact, in folds: [OrchestratorEvalHome.FoldView]
    ) -> AgentModeFoldRow.FactState {
        let fold = folds.first { $0.exchanges.contains(fact.exchange) }
        return .init(
            id: fact.id, kind: fact.kind, fold: fold?.handle, inStub: fold?.stub.map(fact.isIn) ?? false,
            inSummary: fold.map { fact.isIn($0.title + "\n" + $0.details) } ?? false,
            inTurns: fold.map { fact.isIn($0.turns) } ?? false)
    }
}
