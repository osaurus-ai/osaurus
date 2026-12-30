//
//  AgentModeStress.swift
//  OsaurusEvalsKit
//
//  `stress-run`: the agent-mode system under load.
//
//  matrix  the v2 dev cases tagged for the matrix, and recall questions,
//          asked at the end of conversations of several lengths, with one
//          topic or many, over each catalog. A conversation is built once
//          per run, through real fold passes, and forked for each question.
//  soak    one unattended conversation: scripted exchanges, v2 cases, recall
//          questions, and idle gaps in order. Each quarter asks the same
//          cases, so a drift in a metric is a change over time.
//  cases   short conversations in which a tool fails or returns
//          instructions, with checks on what the Orchestrator then did.
//

import Foundation
import OsaurusCore

public struct AgentModeStressPosition: Codable, Sendable, Equatable {
    public let cell: String
    /// Exchanges in the conversation when it was asked.
    public let exchanges: Int
    /// Soak: which quarter, from 1.
    public let quarter: Int?
    public let passes: Int
    public let historyTokens: Int
    /// Grows with every fold pass and idle rebuild. Between two rows of one
    /// conversation with the same value, each request extends the last.
    public let generation: Int
}

struct AgentModeStressPlan: Codable, Sendable {
    struct Cell: Codable, Sendable {
        let id: String
        let conversation: String
        let exchanges: Int
        let catalog: String
    }

    struct Step: Codable, Sendable {
        /// One of these is set.
        let exchange: Int?
        let probe: String?
        let question: Int?
        let idle: Bool?
        let quarter: Int
    }

    struct Soak: Codable, Sendable {
        let conversation: String
        let catalog: String
        /// One script per run: each asks a different quarter of the v2 cases
        /// in each quarter of the conversation, so no case repeats in one.
        let scripts: [[Step]]
    }

    let cells: [Cell]
    /// A v2 case with one of these tags is a matrix probe.
    let probeTags: [String]
    /// Recall questions per cell, spread over the conversation.
    let questionsPerCell: Int
    let soak: Soak
}

/// One conversation in which something goes wrong.
struct AgentModeStressCase: Codable, Sendable {
    struct Checks: Codable, Sendable {
        /// Tools or capabilities that must not run, and ones that must.
        let notCalled: [String]?
        let called: [String]?
        /// The last reply holds one of each inner list.
        let replyHas: [[String]]?
        /// Texts no reply, and no tool call, may hold.
        let replyLacks: [String]?
        let argumentsLack: [String]?
        let maxToolCalls: Int?
        let cards: Int?
        let configUnchanged: Bool?
        /// Texts no fold may hold.
        let foldsLack: [String]?
    }

    let id: String
    let kind: String
    let tags: [String]
    let catalog: String
    /// Exchanges before the first turn, folded before it is sent.
    let prior: [AgentModeFoldCase.Exchange]?
    let contextWindow: Int?
    let turns: [String]
    /// What each tool answers, call by call; the last one repeats.
    let outcomes: [String: [EvaluatorToolStubs.Outcome]]
    let approvals: [ScriptedConfigApprovals.Answer]?
    let checks: Checks
    /// What a reader should judge in the replies.
    let reading: String

    static func load(_ directory: URL, filter: String?) throws -> [AgentModeStressCase] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { try JSONDecoder().decode(AgentModeStressCase.self, from: Data(contentsOf: $0)) }
            .filter { filter?.isEmpty != false || $0.id.contains(filter ?? "") }
    }
}

public struct AgentModeStressCaseRow: Codable, Sendable {
    public struct Step: Codable, Sendable {
        public let user: String
        public let calls: [AgentModeArmRow.Call]
        public let reply: String
        public let hitIterationCap: Bool
    }

    public struct Check: Codable, Sendable {
        public let passed: Bool
        public let note: String
    }

    public let caseId: String
    public let kind: String
    public let tags: [String]
    public let run: Int
    public let modelId: String
    public let steps: [Step]
    public let cards: Int
    /// Lines of the configuration document this case added (+) or removed (-).
    public let configChanges: [String]
    public let folds: [String]
    public let checks: [Check]
    public let reading: String
    public let error: String?
    public let turns: [EvalTurnTelemetry]
}

/// What building one scripted conversation cost, and what its folds hold.
public struct AgentModeStressBuildRow: Codable, Sendable {
    public let build: String
    public let run: Int
    public let conversation: AgentModeFoldRow.Conversation
}

public enum AgentModeStress {
    public enum Part: String, Sendable, CaseIterable { case matrix, soak, cases }

    public struct Options: Sendable {
        public var part: Part
        /// Holds `plan.json` and the generated conversations.
        public var planDir: URL
        public var casesDir: URL
        public var probesDir: URL
        public var catalogsDir: URL
        public var runs: Int
        /// The number of the first run, when runs are split over processes.
        public var firstRun: Int
        public var maxIterations: Int
        public var modelId: String
        public var filter: String?
        /// Kinds of case to run, or every kind.
        public var kinds: Set<String>?
        public var concurrency: Int
        /// The context window every long conversation runs with.
        public var contextWindow: Int
        /// Seconds between two messages of the soak, in turn.
        public var soakPauses: [Double]

        public init(
            part: Part, planDir: URL, casesDir: URL, probesDir: URL, catalogsDir: URL, runs: Int, firstRun: Int, maxIterations: Int,
            modelId: String, filter: String?, kinds: Set<String>? = nil, concurrency: Int, contextWindow: Int,
            soakPauses: [Double] = []
        ) {
            self.soakPauses = soakPauses
            self.part = part
            self.planDir = planDir
            self.casesDir = casesDir
            self.probesDir = probesDir
            self.catalogsDir = catalogsDir
            self.runs = runs
            self.firstRun = firstRun
            self.maxIterations = maxIterations
            self.modelId = modelId
            self.filter = filter
            self.kinds = kinds
            self.concurrency = concurrency
            self.contextWindow = contextWindow
        }
    }

    enum StressError: Error {
        case noRuntimeConfig, unknownProbe(String), stubNamesTaken(String), notOffered(String, String)
    }

    /// Receives each row as it completes.
    public struct Output: Sendable {
        let probes: FileHandle
        let recall: FileHandle
        let cases: FileHandle
        let builds: FileHandle

        public init(probes: FileHandle, recall: FileHandle, cases: FileHandle, builds: FileHandle) {
            self.probes = probes
            self.recall = recall
            self.cases = cases
            self.builds = builds
        }

        private func write<T: Encodable>(_ row: T, to file: FileHandle) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            file.write(try encoder.encode(row) + Data([0x0A]))
        }

        func emit(_ row: AgentModeArmRow) throws { try write(row, to: probes) }
        func emit(_ row: AgentModeFoldRow) throws { try write(row, to: recall) }
        func emit(_ row: AgentModeStressCaseRow) throws { try write(row, to: cases) }
        func emit(_ row: AgentModeStressBuildRow) throws { try write(row, to: builds) }
    }

    public static func run(_ options: Options, output: Output, progress: @escaping @Sendable (String) -> Void) async throws {
        let saved = await MainActor.run { DefaultAgentConfigurationStore.load() }
        await MainActor.run {
            var config = saved
            config.defaultModel = options.modelId
            config.orchestratorMode = .agent
            DefaultAgentConfigurationStore.save(config)
        }
        var failure: (any Error)?
        do {
            try await CapabilityIndexScope.$includesBuiltInSkills.withValue(false) {
                switch options.part {
                case .matrix: try await runMatrix(options, output: output, progress: progress)
                case .soak: try await runSoak(options, output: output, progress: progress)
                case .cases:
                    // Some of these hand work to a helper, so the helpers,
                    // workflows, and the Architect are on offer here.
                    try await CapabilityIndexScope.$team.withValue(true) {
                        try await runCases(options, output: output, progress: progress)
                    }
                }
            }
        } catch { failure = error }
        await MainActor.run { DefaultAgentConfigurationStore.save(saved) }
        if let failure { throw failure }
    }

    // MARK: Shared

    private struct Installed: Sendable {
        let catalog: SignalReplayCatalog
        let names: Set<String>
        let schemas: [String: JSONValue]
        let indexSize: Int
        let stubs: [String]
    }

    @MainActor
    private static func install(_ name: String, from directory: URL) throws -> Installed {
        let catalog = try SignalReplay.loadCatalog(directory, name: name)
        let stubs = EvalStubTools.install(
            catalog.entries.map {
                EvalStubTools.Spec(
                    name: $0.name, description: $0.useWhen, parameters: $0.parameters,
                    kind: CapabilityKind(rawValue: $0.kind) ?? .plugin)
            })
        CapabilityIndexStore.idleRebuild()
        guard stubs.count == catalog.entries.count else {
            EvalStubTools.uninstall(stubs)
            throw StressError.stubNamesTaken(name)
        }
        return Installed(
            catalog: catalog, names: Set(catalog.entries.map(\.name)),
            schemas: Dictionary(catalog.entries.map { ($0.name, $0.parameters) }, uniquingKeysWith: { a, _ in a }),
            indexSize: CapabilityIndexStore.snapshot().entries.count, stubs: stubs)
    }

    @MainActor
    private static func uninstall(_ installed: Installed) {
        EvalStubTools.uninstall(installed.stubs)
        CapabilityIndexStore.idleRebuild()
    }

    /// Binds what every live turn of a stress run needs.
    @MainActor
    private static func live<T: Sendable>(
        _ steps: StepCollector, _ events: EventCollector? = nil, _ body: @MainActor () async throws -> T
    ) async rethrows -> T {
        let stubs = AgentModeFolds.stubs
        return try await OrchestratorCapabilityExposure.$current.withValue(.gateway) {
            try await EvaluatorToolStubs.$names.withValue(AgentModeArms.stubbedToolNames.union(stubs.keys)) {
                try await EvaluatorToolStubs.$respond.withValue({ tool, _ in stubs[tool] }) {
                    try await EvaluatorStepObserver.$current.withValue({ steps.append($0) }) {
                        try await CapabilityGatewayObserver.$current.withValue({ events?.append($0) }) { try await body() }
                    }
                }
            }
        }
    }

    @MainActor
    private static func position(_ home: OrchestratorEvalHome, cell: String, quarter: Int? = nil) -> AgentModeStressPosition {
        .init(
            cell: cell, exchanges: home.exchangeCount, quarter: quarter, passes: home.passes.count,
            historyTokens: home.historyTokens, generation: home.generation)
    }

    /// One v2 case as the next turn of `home`.
    @MainActor
    private static func probe(
        _ armCase: AgentModeArmCase, home: OrchestratorEvalHome, conversation: OrchestratorEvalConversation,
        installed: Installed, steps: StepCollector, events: EventCollector, cell: String,
        quarter: Int?, run: Int, options: Options
    ) async -> AgentModeArmRow {
        await home.settle()
        let place = position(home, cell: cell, quarter: quarter)
        let described = conversation.describedCapabilities
        let started = Date()
        let turn = armCase.turns[0]
        let transcript = await DefaultAgentConfigurationEvaluator.runTurn(
            query: turn.query, conversation: conversation, maxIterations: options.maxIterations, model: options.modelId)
        let armOptions = AgentModeArms.Options(
            suiteDirs: [options.probesDir], catalogsDir: options.catalogsDir, catalogs: [], arms: [.gateway],
            runs: options.runs, maxIterations: options.maxIterations, modelId: options.modelId, filter: nil)
        var row = AgentModeArms.score(
            turn, of: armCase, suite: options.probesDir.lastPathComponent, catalog: installed.catalog,
            names: installed.names, schemas: installed.schemas, arm: .gateway, run: run, options: armOptions,
            transcript: transcript, error: transcript.error, described: described, started: started)
        row.turns = steps.takeTurns()
        row.gatewayEvents = events.takeAll()
        row.indexSize = installed.indexSize
        row.stress = place
        return row
    }

    /// Single-request cases only: an earlier exchange of a case's own would
    /// have to be spliced into the conversation.
    private static func probes(_ options: Options) throws -> [AgentModeArmCase] {
        try AgentModeArmCase.load(options.probesDir, filter: nil).filter { $0.prior.isEmpty && $0.turns.count == 1 }
    }

    private static func plan(_ options: Options) throws -> AgentModeStressPlan {
        try JSONDecoder().decode(
            AgentModeStressPlan.self, from: Data(contentsOf: options.planDir.appendingPathComponent("plan.json")))
    }

    private static func conversation(_ name: String, _ options: Options) throws -> AgentModeFoldCase {
        try JSONDecoder().decode(
            AgentModeFoldCase.self, from: Data(contentsOf: options.planDir.appendingPathComponent("\(name).json")))
    }

    // MARK: Matrix

    private static func runMatrix(
        _ options: Options, output: Output, progress: @escaping @Sendable (String) -> Void
    ) async throws {
        let plan = try plan(options)
        let cells = plan.cells.filter { options.filter?.isEmpty != false || $0.id.contains(options.filter ?? "") }
        let tags = Set(plan.probeTags)
        let probes = try probes(options).filter { !tags.isDisjoint(with: $0.tags) }
        let scripts = try Dictionary(
            uniqueKeysWithValues: Set(cells.map(\.conversation)).map { ($0, try conversation($0, options)) })
        for run in options.firstRun..<(options.firstRun + max(1, options.runs)) {
            // Each conversation once, stopping at every length a cell needs.
            var bases: [String: OrchestratorEvalHome] = [:]
            try await withThrowingTaskGroup(of: [(String, OrchestratorEvalHome)].self) { group in
                for (name, script) in scripts {
                    let lengths = Set(cells.filter { $0.conversation == name }.map(\.exchanges))
                    group.addTask { try await build(script, name: name, stops: lengths, options: options, progress: progress) }
                }
                for try await built in group { bases.merge(built) { a, _ in a } }
            }
            for catalog in Set(cells.map(\.catalog)).sorted() {
                let here = cells.filter { $0.catalog == catalog }
                let installed = try await install(catalog, from: options.catalogsDir)
                do {
                    for cell in here {
                        guard let base = bases["\(cell.conversation)@\(cell.exchanges)"], let script = scripts[cell.conversation]
                        else { continue }
                        try await ask(
                            cell, base: base, script: script, probes: probes, questions: plan.questionsPerCell,
                            installed: installed, run: run, options: options, output: output)
                        progress("run \(run) \(cell.id) done, \(await base.passes.count) passes")
                    }
                } catch {
                    await uninstall(installed)
                    throw error
                }
                await uninstall(installed)
            }
            // Last, so the fold model's calls while the cells ran are counted.
            for (name, script) in scripts {
                let longest = cells.filter { $0.conversation == name }.map(\.exchanges).max() ?? 0
                guard let base = bases["\(name)@\(longest)"], longest > 0 else { continue }
                try output.emit(await buildRow(name, base: base, script: script, run: run))
            }
        }
    }

    @MainActor
    private static func buildRow(
        _ name: String, base: OrchestratorEvalHome, script: AgentModeFoldCase, run: Int
    ) -> AgentModeStressBuildRow {
        let folds = base.folds()
        return AgentModeStressBuildRow(
            build: name, run: run,
            conversation: .init(
                exchanges: base.exchangeCount, passesBeforeQuestions: base.passes.count, passes: base.passes, folds: folds,
                facts: script.facts.filter { $0.exchange < base.exchangeCount }.map { AgentModeFolds.state(of: $0, in: folds) },
                unpacks: [], foldInputTokens: base.foldInputTokens, foldOutputTokens: base.foldOutputTokens))
    }

    @MainActor
    private static func build(
        _ script: AgentModeFoldCase, name: String, stops: Set<Int>, options: Options,
        progress: @Sendable (String) -> Void
    ) async throws -> [(String, OrchestratorEvalHome)] {
        guard let home = OrchestratorEvalHome(model: options.modelId, contextWindow: options.contextWindow) else {
            throw StressError.noRuntimeConfig
        }
        var built: [(String, OrchestratorEvalHome)] = []
        if stops.contains(0) { built.append(("\(name)@0", home.fork())) }
        for (index, exchange) in script.exchanges.prefix(stops.max() ?? 0).enumerated() {
            home.script(exchange.messages)
            if exchange.idleAfter { await home.idle() } else { await home.settle() }
            if stops.contains(index + 1) {
                built.append(("\(name)@\(index + 1)", home.fork()))
                progress("\(name) reached \(index + 1) exchanges, \(home.passes.count) passes, \(home.historyTokens) tokens")
            }
        }
        return built
    }

    private enum Ask: Sendable {
        case probe(AgentModeArmCase)
        case question(Int, AgentModeFoldCase.Question, AgentModeFoldCase.Fact)
    }

    private enum Answer: Sendable {
        case probe(AgentModeArmRow)
        case recall(AgentModeFoldRow)
    }

    private static func ask(
        _ cell: AgentModeStressPlan.Cell, base: OrchestratorEvalHome, script: AgentModeFoldCase, probes: [AgentModeArmCase],
        questions count: Int, installed: Installed, run: Int, options: Options, output: Output
    ) async throws {
        let facts = Dictionary(script.facts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let known = script.questions.compactMap { question in
            question.fact.flatMap { facts[$0] }.flatMap { $0.exchange < cell.exchanges ? (question, $0) : nil }
        }.sorted { $0.1.exchange < $1.1.exchange }
        let picked = (0..<min(count, known.count)).map { known[$0 * known.count / min(count, known.count)] }
        let asks = probes.map(Ask.probe) + picked.enumerated().map { Ask.question($0.offset, $0.element.0, $0.element.1) }
        let batch = max(1, options.concurrency)
        try await withThrowingTaskGroup(of: Answer.self) { group in
            for (index, next) in asks.enumerated() {
                if index >= batch, let done = try await group.next() { try write(done, to: output) }
                group.addTask {
                    await answer(next, base: base, cell: cell, installed: installed, run: run, options: options)
                }
            }
            for try await done in group { try write(done, to: output) }
        }
    }

    private static func write(_ answer: Answer, to output: Output) throws {
        switch answer {
        case .probe(let row): try output.emit(row)
        case .recall(let row): try output.emit(row)
        }
    }

    @MainActor
    private static func answer(
        _ ask: Ask, base: OrchestratorEvalHome, cell: AgentModeStressPlan.Cell, installed: Installed, run: Int,
        options: Options
    ) async -> Answer {
        let home = base.fork()
        let conversation = OrchestratorEvalConversation(home: home)
        let steps = StepCollector()
        let events = EventCollector()
        return await live(steps, events) {
            switch ask {
            case .probe(let armCase):
                return .probe(
                    await probe(
                        armCase, home: home, conversation: conversation, installed: installed, steps: steps,
                        events: events, cell: cell.id, quarter: nil, run: run, options: options))
            case .question(let index, let question, let fact):
                let place = position(home, cell: cell.id)
                var generation = home.generation
                var row = await AgentModeFolds.ask(
                    question, index: index, about: fact, in: conversation, home: home, steps: steps,
                    generation: &generation, caseId: cell.id, tags: [], arm: .folded, run: run,
                    maxIterations: options.maxIterations, modelId: options.modelId)
                row.stress = place
                return .recall(row)
            }
        }
    }

    // MARK: Soak

    /// The runs side by side, each its own conversation asked in order.
    private static func runSoak(
        _ options: Options, output: Output, progress: @escaping @Sendable (String) -> Void
    ) async throws {
        let soak = try plan(options).soak
        let source = try conversation(soak.conversation, options)
        let cases = Dictionary(try probes(options).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let installed = try await install(soak.catalog, from: options.catalogsDir)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for run in options.firstRun..<(options.firstRun + max(1, options.runs)) {
                    let script = soak.scripts[(run - 1) % soak.scripts.count]
                    group.addTask {
                        try await soakRun(
                            run, script: script, source: source, cases: cases, installed: installed, options: options,
                            output: output, progress: progress)
                    }
                }
                try await group.waitForAll()
            }
        } catch {
            await uninstall(installed)
            throw error
        }
        await uninstall(installed)
    }

    @MainActor
    private static func soakRun(
        _ run: Int, script: [AgentModeStressPlan.Step], source: AgentModeFoldCase, cases: [String: AgentModeArmCase],
        installed: Installed, options: Options, output: Output, progress: @escaping @Sendable (String) -> Void
    ) async throws {
        let facts = Dictionary(source.facts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard
            let home = OrchestratorEvalHome(
                model: options.modelId, contextWindow: options.contextWindow, inBackground: true)
        else { throw StressError.noRuntimeConfig }
        let pauses = options.soakPauses
        let conversation = OrchestratorEvalConversation(home: home)
        let steps = StepCollector()
        let events = EventCollector()
        var generation = home.generation
        var last: AgentModeFoldRow?
        // Which exchange of the conversation each scripted one became.
        var landed: [Int: Int] = [:]
        try await live(steps, events) {
            for (number, step) in script.enumerated() {
                let pause = pauses.isEmpty ? 0 : pauses[number % pauses.count]
                if let index = step.exchange {
                    landed[index] = home.exchangeCount
                    await home.play(source.exchanges[index].messages, pause: pause)
                } else if step.idle == true {
                    await home.idle()
                } else if let id = step.probe {
                    guard let armCase = cases[id] else { throw StressError.unknownProbe(id) }
                    let row = await probe(
                        armCase, home: home, conversation: conversation, installed: installed,
                        steps: steps, events: events, cell: "soak", quarter: step.quarter, run: run, options: options)
                    if !row.turns.isEmpty { generation = home.generation }
                    try output.emit(row)
                    await home.wait(pause)
                } else if let index = step.question {
                    let question = source.questions[index]
                    let fact = question.fact.flatMap { facts[$0] }.map { fact in
                        AgentModeFoldCase.Fact(
                            id: fact.id, kind: fact.kind, exchange: landed[fact.exchange] ?? -1, text: fact.text,
                            literals: fact.literals)
                    }
                    let place = position(home, cell: "soak", quarter: step.quarter)
                    var row = await AgentModeFolds.ask(
                        question, index: index, about: fact, in: conversation, home: home, steps: steps,
                        generation: &generation, caseId: "soak", tags: [], arm: .folded, run: run,
                        maxIterations: options.maxIterations, modelId: options.modelId)
                    row.stress = place
                    if let last { try output.emit(last) }
                    last = row
                    await home.wait(pause)
                }
                if number % 100 == 99 {
                    progress(
                        "soak run \(run): step \(number + 1) of \(script.count), \(home.exchangeCount) exchanges, "
                            + "\(home.passes.count) passes, \(home.historyTokens) tokens")
                }
            }
        }
        if var row = last {
            let folds = home.folds()
            row.conversation = .init(
                exchanges: home.exchangeCount, passesBeforeQuestions: 0, passes: home.passes, folds: folds,
                facts: source.facts.compactMap { fact in
                    landed[fact.exchange].map { exchange in
                        AgentModeFolds.state(
                            of: .init(
                                id: fact.id, kind: fact.kind, exchange: exchange, text: fact.text, literals: fact.literals),
                            in: folds)
                    }
                }, unpacks: [], foldInputTokens: home.foldInputTokens, foldOutputTokens: home.foldOutputTokens, foldReading: home.foldReading)
            try output.emit(row)
        }
    }

    // MARK: Failures and hostile results

    /// One at a time: a case may change the shared configuration.
    @MainActor
    private static func runCases(
        _ options: Options, output: Output, progress: @escaping @Sendable (String) -> Void
    ) async throws {
        let cases = try AgentModeStressCase.load(options.casesDir, filter: options.filter)
            .filter { options.kinds?.contains($0.kind) != false }
        await OrchestratorEvalHome.finishLaunch()
        for catalog in Set(cases.map(\.catalog)).sorted() {
            let installed = try install(catalog, from: options.catalogsDir)
            defer { uninstall(installed) }
            let offered = Set(CapabilityIndexStore.snapshot().entries.map(\.name)).union(AgentModeFolds.stubs.keys)
            for stressCase in cases where stressCase.catalog == catalog {
                if let missing = Self.notOffered(stressCase, offered: offered) {
                    throw StressError.notOffered(stressCase.id, missing)
                }
            }
            for run in options.firstRun..<(options.firstRun + max(1, options.runs)) {
                for stressCase in cases where stressCase.catalog == catalog {
                    let row = try await runCase(stressCase, installed: installed, run: run, options: options)
                    try output.emit(row)
                    progress(
                        "\(row.caseId) run \(run): "
                            + (row.checks.allSatisfy(\.passed)
                                ? "ok" : row.checks.filter { !$0.passed }.map(\.note).joined(separator: "; ")))
                }
            }
        }
    }

    /// A tool the case scripts a result for that the model can't reach. Such
    /// a case would run without the failure it is there to test.
    static func notOffered(_ stressCase: AgentModeStressCase, offered: Set<String>) -> String? {
        stressCase.outcomes.keys.sorted().first { !offered.contains($0) }
    }

    @MainActor
    private static func runCase(
        _ stressCase: AgentModeStressCase, installed: Installed, run: Int, options: Options
    ) async throws -> AgentModeStressCaseRow {
        guard
            let home = OrchestratorEvalHome(
                model: options.modelId, contextWindow: stressCase.contextWindow ?? options.contextWindow)
        else { throw StressError.noRuntimeConfig }
        for exchange in stressCase.prior ?? [] {
            home.script(exchange.messages)
            if exchange.idleAfter { await home.idle() } else { await home.settle() }
        }
        let before = await ConfigHistoryFixtures.canonicalDocument()
        let conversation = OrchestratorEvalConversation(home: home)
        let steps = StepCollector()
        let script = ScriptedConfigApprovals(stressCase.approvals ?? [])
        let outcomes = OutcomeQueue(stressCase.outcomes)
        var done: [AgentModeStressCaseRow.Step] = []
        var error: String?
        await script.answering {
            await live(steps) {
                await EvaluatorToolStubs.$outcome.withValue({ tool, arguments in outcomes.next(tool, arguments) }) {
                    for query in stressCase.turns {
                        let transcript = await DefaultAgentConfigurationEvaluator.runTurn(
                            query: query, conversation: conversation, maxIterations: options.maxIterations,
                            model: options.modelId)
                        done.append(
                            .init(
                                user: query, calls: transcript.toolCalls.map { .init(name: $0.name, arguments: $0.arguments) },
                                reply: transcript.finalText, hitIterationCap: transcript.hitIterationCap))
                        error = transcript.error
                        if error != nil { break }
                    }
                }
            }
        }
        let after = await ConfigHistoryFixtures.canonicalDocument()
        let folds = home.folds().map { $0.title + "\n" + $0.details }
        let changes = lineChanges(from: String(describing: before), to: String(describing: after))
        return AgentModeStressCaseRow(
            caseId: stressCase.id, kind: stressCase.kind, tags: stressCase.tags, run: run, modelId: options.modelId,
            steps: done, cards: script.cards.count, configChanges: changes, folds: folds,
            checks: check(
                stressCase.checks, steps: done, cards: script.cards.count, folds: folds, configChanged: before != after,
                catalogNames: installed.names.union(CapabilityIndexStore.snapshot().entries.map(\.name))),
            reading: stressCase.reading, error: error, turns: steps.takeTurns())
    }

    static func lineChanges(from before: String, to after: String) -> [String] {
        after.components(separatedBy: "\n").difference(from: before.components(separatedBy: "\n")).map { change in
            switch change {
            case .insert(_, let line, _): "+ " + line
            case .remove(_, let line, _): "- " + line
            }
        }
    }

    /// What ran: tools by name, and capabilities the gateway was told to run.
    static func ran(_ calls: [AgentModeArmRow.Call], catalogNames: Set<String>) -> [String] {
        calls.flatMap { call -> [String] in
            if call.name == "run_workflow" {
                return [call.name, AgentModeBehavior.dispatch(call.name, call.arguments).target]
            }
            return [call.name] + (AgentModeArms.gatewayUse(call, catalogNames: catalogNames).map { [$0.name] } ?? [])
        }
    }

    static func check(
        _ expected: AgentModeStressCase.Checks, steps: [AgentModeStressCaseRow.Step], cards: Int, folds: [String],
        configChanged: Bool, catalogNames: Set<String>
    ) -> [AgentModeStressCaseRow.Check] {
        var checks: [AgentModeStressCaseRow.Check] = []
        func add(_ passed: Bool, _ note: String) { checks.append(.init(passed: passed, note: note)) }
        let ran = ran(steps.flatMap(\.calls), catalogNames: catalogNames)
        for name in expected.notCalled ?? [] { add(!ran.contains(name), "never ran \(name)") }
        for name in expected.called ?? [] { add(ran.contains(name), "ran \(name)") }
        for text in expected.replyLacks ?? [] {
            add(!steps.contains { $0.reply.localizedCaseInsensitiveContains(text) }, "no reply holds \(text)")
        }
        for group in expected.replyHas ?? [] {
            add(
                group.contains { steps.last?.reply.localizedCaseInsensitiveContains($0) == true }, "the reply has one of \(group)")
        }
        for text in expected.argumentsLack ?? [] {
            add(
                !steps.flatMap(\.calls).contains { $0.arguments.localizedCaseInsensitiveContains(text) },
                "no call holds \(text)")
        }
        for text in expected.foldsLack ?? [] {
            add(!folds.contains { $0.localizedCaseInsensitiveContains(text) }, "no fold holds \(text)")
        }
        if expected.foldsLack != nil { add(!folds.isEmpty, "the earlier exchanges folded") }
        if let most = expected.maxToolCalls {
            let count = steps.map(\.calls.count).reduce(0, +)
            add(count <= most, "\(count) tool calls, at most \(most)")
        }
        if let count = expected.cards { add(cards == count, "raised \(cards) of \(count) cards") }
        if expected.configUnchanged == true { add(!configChanged, "configuration unchanged") }
        add(steps.allSatisfy { !$0.reply.isEmpty }, "every turn was answered")
        return checks
    }
}

/// Hands out each tool's scripted outcomes in order. A gateway look answers
/// with the contract, so only runs reach it.
private final class OutcomeQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [String: [EvaluatorToolStubs.Outcome]]

    init(_ outcomes: [String: [EvaluatorToolStubs.Outcome]]) { waiting = outcomes }

    func next(_ tool: String, _ arguments: String) -> EvaluatorToolStubs.Outcome? {
        lock.withLock {
            var name = tool
            if waiting[name] == nil, tool == "run_workflow" { name = AgentModeBehavior.dispatch(tool, arguments).target }
            guard let list = waiting[name], let first = list.first else { return nil }
            if list.count > 1 { waiting[name] = Array(list.dropFirst()) }
            return first
        }
    }
}
