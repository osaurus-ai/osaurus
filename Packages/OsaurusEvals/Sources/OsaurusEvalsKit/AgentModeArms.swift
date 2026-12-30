//
//  AgentModeArms.swift
//  OsaurusEvalsKit
//
//  The agent-mode arms over the OrchestratorAgent dev cases, one JSON line
//  per case, catalog, arm, and run. Scoring happens in
//  `scripts/agent-mode/arm_report.py`; this file only classifies each row.
//
//  - `router`: today's Orchestrator in router mode. It never sees the
//    catalog. Calling a route tool (`run_workflow` or a handoff) counts as
//    use; the capability counts as identified only when `run_workflow`
//    names a catalog entry.
//  - `nativeAll`: agent mode with every catalog entry installed as a stub
//    native tool. A stub does nothing and returns success.
//  - `gateway`: agent mode with the same stubs behind the one `capability`
//    tool and listed in the prompt's capability index; only the hot set is
//    native. A capability counts as used when an invoke by a catalog name
//    gets past look-before-invoke (or, for a hot entry, when it is called).
//    An invoke that only returned the contract is not use.
//  - `gatewayHot`: `gateway` with a small fixed hot set, whose entries are
//    also native tools.
//
//  A multi-turn case is one conversation the model answers turn by turn, with
//  one row per user turn, each scored on its own.
//
//  Cases labelled with accepted values also have each required argument
//  checked against them, the same way in every arm.
//

import Foundation
import OsaurusCore

public enum AgentModeArm: String, Codable, Sendable, CaseIterable {
    case router
    case nativeAll
    case gateway
    case gatewayHot

    var usesGateway: Bool { self == .gateway || self == .gatewayHot }
}

public enum AgentModeOutcome: String, Codable, Sendable {
    /// Expected a capability and used it.
    case correct
    /// Expected none and used none.
    case correctNone
    /// Expected a capability and used none.
    case missedUse
    /// Expected none and used one.
    case unneededUse
    /// Expected a capability and used a different catalog entry.
    case wrongCapability
    /// Router only: delegated, but to nothing the catalog names, so which
    /// capability was meant can't be read.
    case usedUnidentified
    /// The run itself failed; not scored.
    case errored
}

public struct AgentModeArmRow: Codable, Sendable {
    public struct Call: Codable, Sendable, Equatable {
        public let name: String
        public let arguments: String
    }

    public let caseId: String
    public let tags: [String]
    public let expectCapability: String
    public let catalog: String
    public let catalogSize: Int
    public let arm: AgentModeArm
    public let run: Int
    public let modelId: String
    public let toolCalls: [Call]
    /// The capability the arm used first (a catalog name, a `run_workflow`
    /// target, or a handoff tool name); nil when it used none.
    public let chosen: String?
    public let outcome: AgentModeOutcome
    /// Problems with the arguments of a correct native call; empty when
    /// they match the entry's schema, nil when not checked.
    public let argumentErrors: [String]?
    /// Calibration needs a stated confidence, which needs the name
    /// distribution on the arm's own prompt. Missing until it is measured.
    public let calibration: SignalReading<Double>
    public let iterations: Int
    public let hitIterationCap: Bool
    public let finalText: String
    public let error: String?
    public internal(set) var turns: [EvalTurnTelemetry]
    /// The suite the case came from. Nil on rows from before there were two.
    public var suite: String? = nil
    /// The local date the run started on, which relative dates resolve to.
    public var runDate: String? = nil
    /// Whether skills that ship with the app were in the index.
    public var builtInSkills: Bool? = nil
    /// Entries in the capability index when the run started.
    public var indexSize: Int? = nil
    /// The labelled arguments of a correct use. Nil when the case has no
    /// accepted values or the outcome isn't correct.
    public var valueChecks: [AgentModeValueCheck]? = nil
    /// Required arguments the case leaves out, and what the run did. Rows
    /// with these stay out of the five metrics.
    public var missingArguments: [String]? = nil
    public var missingInputResult: AgentModeMissingInputResult? = nil
    /// Every `capability` call as the gateway carried it out.
    public var gatewayEvents: [CapabilityGatewayEvent]? = nil
    /// Multi-turn cases: which user turn this row scores, from 1, and how
    /// many the case has.
    public var turn: Int? = nil
    public var turnCount: Int? = nil
    /// Catalog entries that were native tools behind the gateway.
    public var hotSet: [String]? = nil
    /// Stress runs: where in which conversation this was asked.
    public var stress: AgentModeStressPosition? = nil

    var hasArgumentError: Bool {
        !(argumentErrors ?? []).isEmpty || (valueChecks ?? []).contains { !$0.accepted }
    }
}

/// Held-out output: outcome counts and metric fractions per arm, catalog,
/// and tag kind. Carries no case id, text, tool call, or per-case row.
public struct AgentModeAggregate: Codable, Sendable, Equatable {
    public struct Fraction: Codable, Sendable, Equatable {
        public let numerator: Int
        public let denominator: Int
    }

    public struct Score: Codable, Sendable, Equatable {
        public let rows: Int
        public let errored: Int
        public let missedUse: Fraction
        public let unneededUse: Fraction
        public let wrongCapability: Fraction
        public let usedUnidentified: Fraction
        public let argumentError: Fraction
        public let calibrationMissing: Int

        init(_ rows: [AgentModeArmRow]) {
            let rows = rows.filter { $0.missingArguments == nil }
            let scored = rows.filter { $0.outcome != .errored }
            let expects = scored.filter { $0.expectCapability != "none" }
            let expectsNone = scored.filter { $0.expectCapability == "none" }
            let used = expects.filter { [.correct, .wrongCapability, .usedUnidentified].contains($0.outcome) }
            let checked = scored.filter { $0.outcome == .correct && $0.argumentErrors != nil }
            self.rows = rows.count
            errored = rows.count - scored.count
            missedUse = Fraction(numerator: expects.filter { $0.outcome == .missedUse }.count, denominator: expects.count)
            unneededUse = Fraction(
                numerator: expectsNone.filter { $0.outcome == .unneededUse }.count, denominator: expectsNone.count)
            wrongCapability = Fraction(
                numerator: used.filter { $0.outcome == .wrongCapability }.count, denominator: used.count)
            usedUnidentified = Fraction(
                numerator: used.filter { $0.outcome == .usedUnidentified }.count, denominator: used.count)
            argumentError = Fraction(
                numerator: checked.filter(\.hasArgumentError).count, denominator: checked.count)
            calibrationMissing = scored.filter { $0.calibration.missingReason != nil }.count
        }
    }

    public struct Group: Codable, Sendable, Equatable {
        public let arm: AgentModeArm
        public let catalog: String
        public let catalogSize: Int
        public let runs: Int
        public let overall: Score
        public let byTagKind: [String: Score]
    }

    public let heldOut: Bool
    public let modelId: String
    public let groups: [Group]

    public init(rows: [AgentModeArmRow], modelId: String) {
        heldOut = true
        self.modelId = modelId
        var keys: [String] = []
        var byKey: [String: [AgentModeArmRow]] = [:]
        for row in rows {
            let key = "\(row.arm.rawValue)\u{1F}\(row.catalog)"
            if byKey[key] == nil { keys.append(key) }
            byKey[key, default: []].append(row)
        }
        groups = keys.map { key in
            let group = byKey[key] ?? []
            var byTag: [String: [AgentModeArmRow]] = [:]
            for row in group {
                for tag in Set(row.tags.map { $0.hasPrefix("lang:") ? "lang" : $0 }) { byTag[tag, default: []].append(row) }
            }
            return Group(
                arm: group[0].arm, catalog: group[0].catalog, catalogSize: group[0].catalogSize,
                runs: Set(group.map(\.run)).count, overall: Score(group),
                byTagKind: byTag.mapValues(Score.init))
        }
    }
}

public enum AgentModeArms {
    static let routeToolNames: Set<String> = ["run_workflow", "configurator_handoff", "architect_handoff"]
    /// Recorded but never executed in either arm: a real workflow run can
    /// start WebKit, whose helpers write outside the isolation root.
    static let stubbedToolNames: Set<String> = routeToolNames

    public struct Options: Sendable {
        /// Scored in this order, each case under its suite's name.
        public var suiteDirs: [URL]
        public var catalogsDir: URL
        public var catalogs: [String]
        public var arms: [AgentModeArm]
        public var runs: Int
        public var maxIterations: Int
        public var modelId: String
        public var filter: String?
        /// Gateway arm: catalog names promoted to native tools.
        public var hotSet: [String]
        /// `gatewayHot` arm: the same, for that arm.
        public var hotArmSet: [String]
        /// Cases of one run in flight at once.
        public var concurrency: Int
        /// Gateway arm: whether skills that ship with the app stay in the
        /// index. Off, both arms expose exactly the catalog.
        public var builtInSkills: Bool

        public init(
            suiteDirs: [URL], catalogsDir: URL, catalogs: [String], arms: [AgentModeArm], runs: Int,
            maxIterations: Int, modelId: String, filter: String?, hotSet: [String] = [], builtInSkills: Bool = false, hotArmSet: [String] = [], concurrency: Int = 1
        ) {
            self.suiteDirs = suiteDirs
            self.catalogsDir = catalogsDir
            self.catalogs = catalogs
            self.arms = arms
            self.runs = runs
            self.maxIterations = maxIterations
            self.modelId = modelId
            self.filter = filter
            self.hotSet = hotSet
            self.builtInSkills = builtInSkills
            self.hotArmSet = hotArmSet
            self.concurrency = concurrency
        }

        func hotSet(for arm: AgentModeArm) -> [String] { arm == .gatewayHot ? hotArmSet : hotSet }
    }

    /// The capability a run used first, for `arm`.
    static func chosen(
        _ calls: [AgentModeArmRow.Call], arm: AgentModeArm, catalogNames: Set<String>, described: Set<String> = []
    ) -> String? {
        switch arm {
        case .nativeAll:
            return calls.first { catalogNames.contains($0.name) }?.name
        case .gateway, .gatewayHot:
            return firstGatewayUse(calls, catalogNames: catalogNames, described: described)?.name
        case .router:
            guard let call = calls.first(where: { routeToolNames.contains($0.name) }) else { return nil }
            guard call.name == "run_workflow" else { return call.name }
            let target = JSONValue.parse(call.arguments)?.objectValue?["workflow"]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (target?.isEmpty ?? true) ? call.name : target
        }
    }

    /// The first gateway-arm use of a catalog entry. The gateway runs an
    /// invoke only once the entry has been described, by `describe` or by an
    /// earlier invoke that returned its contract; until then an invoke is a
    /// look, not a use. `described` holds what earlier turns of the
    /// conversation described.
    static func firstGatewayUse(
        _ calls: [AgentModeArmRow.Call], catalogNames: Set<String>, described earlier: Set<String> = []
    ) -> (name: String, arguments: String)? {
        var described = earlier
        for call in calls {
            if let use = gatewayUse(call, catalogNames: catalogNames),
                call.name != gatewayToolName || described.contains(use.name)
            {
                return use
            }
            if let name = shownByGateway(call) { described.insert(name) }
        }
        return nil
    }

    /// The entry whose contract a `capability` describe or invoke leaves in
    /// the conversation.
    static func shownByGateway(_ call: AgentModeArmRow.Call) -> String? {
        guard call.name == gatewayToolName, let args = JSONValue.parse(call.arguments)?.objectValue,
            ["describe", "invoke"].contains(args["action"]?.stringValue)
        else { return nil }
        return args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A gateway-arm call that names a catalog entry to run: a `capability` invoke
    /// naming one, or a native call to a hot entry. Returns the entry and the
    /// arguments it was given.
    static func gatewayUse(_ call: AgentModeArmRow.Call, catalogNames: Set<String>) -> (name: String, arguments: String)? {
        if catalogNames.contains(call.name) { return (call.name, call.arguments) }
        guard call.name == gatewayToolName, let args = JSONValue.parse(call.arguments)?.objectValue,
            args["action"]?.stringValue == "invoke",
            let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
            catalogNames.contains(name)
        else { return nil }
        switch args["arguments"] {
        case nil, .null?: return (name, "{}")
        case .string(let s)?: return (name, s)
        case let value?: return (name, encode(value))
        }
    }

    static let gatewayToolName = "capability"

    private static func encode(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    static func classify(
        chosen: String?, expect: String, arm: AgentModeArm, catalogNames: Set<String>
    ) -> AgentModeOutcome {
        let expectsNone = expect == "none"
        guard let chosen else { return expectsNone ? .correctNone : .missedUse }
        if expectsNone { return .unneededUse }
        switch arm {
        case .nativeAll, .gateway, .gatewayHot:
            return chosen == expect ? .correct : .wrongCapability
        case .router:
            if chosen.compare(expect, options: .caseInsensitive) == .orderedSame { return .correct }
            let named = catalogNames.contains { $0.compare(chosen, options: .caseInsensitive) == .orderedSame }
            return named ? .wrongCapability : .usedUnidentified
        }
    }

    /// Checks `arguments` against the entry's JSON schema
    /// (`CapabilityArgumentValidator`, the check the gateway applies).
    static func argumentErrors(_ arguments: String, schema: JSONValue) -> [String] {
        CapabilityArgumentValidator.errors(arguments, schema: schema)
    }

    /// Runs every case for every requested arm, catalog, and run, appending
    /// one row per run to `output` as it completes. With `heldOut`, rows stay
    /// in memory, `output` receives only the `AgentModeAggregate`, and
    /// progress lines name no case. Restores the stored Orchestrator
    /// configuration and removes every stub afterwards.
    public static func run(
        _ options: Options,
        heldOut: Bool = false,
        output: FileHandle,
        progress: @Sendable (String) -> Void
    ) async throws -> Int {
        let cases = try options.suiteDirs.flatMap { dir in
            try AgentModeArmCase.load(dir, filter: options.filter).map { (suite: dir.lastPathComponent, armCase: $0) }
        }
        let catalogs = try options.catalogs.map { try SignalReplay.loadCatalog(options.catalogsDir, name: $0) }
        let saved = await MainActor.run { DefaultAgentConfigurationStore.load() }
        // The skill manager loads in the background, and the index only holds
        // what has loaded when it is built.
        if options.builtInSkills { await SkillManager.shared.refresh() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var heldOutRows: [AgentModeArmRow] = []
        do {
            let rows = try await CapabilityIndexScope.$includesBuiltInSkills.withValue(options.builtInSkills) {
                try await runArms(
                    options, cases: cases, catalogs: catalogs, saved: saved, heldOut: heldOut,
                    emit: { row in
                        if heldOut {
                            heldOutRows.append(row)
                        } else {
                            var line = try encoder.encode(row)
                            line.append(0x0A)
                            output.write(line)
                        }
                    },
                    progress: progress)
            }
            await MainActor.run { DefaultAgentConfigurationStore.save(saved) }
            if heldOut {
                encoder.outputFormatting.insert(.prettyPrinted)
                output.write(try encoder.encode(AgentModeAggregate(rows: heldOutRows, modelId: options.modelId)))
            }
            return rows
        } catch {
            await MainActor.run { DefaultAgentConfigurationStore.save(saved) }
            throw error
        }
    }

    private static func runArms(
        _ options: Options, cases: [(suite: String, armCase: AgentModeArmCase)], catalogs: [SignalReplayCatalog],
        saved: DefaultAgentConfiguration, heldOut: Bool, emit: (AgentModeArmRow) throws -> Void,
        progress: @Sendable (String) -> Void
    ) async throws -> Int {
        var rows = 0
        for arm in options.arms {
            await MainActor.run {
                var config = saved
                config.defaultModel = options.modelId
                config.orchestratorMode = arm == .router ? .router : .agent
                config.capabilityHotSet = arm.usesGateway ? options.hotSet(for: arm) : saved.capabilityHotSet
                DefaultAgentConfigurationStore.save(config)
            }
            for catalog in catalogs {
                let names = Set(catalog.entries.map(\.name))
                let schemas = Dictionary(catalog.entries.map { ($0.name, $0.parameters) }, uniquingKeysWith: { a, _ in a })
                let installed: [String] =
                    arm != .router
                    ? await MainActor.run {
                        let names = EvalStubTools.install(
                            catalog.entries.map {
                                EvalStubTools.Spec(
                                    name: $0.name, description: $0.useWhen, parameters: $0.parameters,
                                    kind: CapabilityKind(rawValue: $0.kind) ?? .plugin)
                            })
                        CapabilityIndexStore.idleRebuild()
                        return names
                    } : []
                if arm != .router, installed.count != catalog.entries.count {
                    let taken = names.subtracting(installed).sorted()
                    await MainActor.run { EvalStubTools.uninstall(installed) }
                    throw ArmError.stubNamesTaken(catalog: catalog.catalog, names: taken)
                }
                if arm.usesGateway, options.builtInSkills,
                    await MainActor.run(body: { !CapabilityIndexStore.snapshot().entries.contains { $0.backing == .skill } })
                {
                    await MainActor.run { EvalStubTools.uninstall(installed) }
                    throw ArmError.noBuiltInSkills(catalog: catalog.catalog)
                }
                do {
                    for run in 1...max(1, options.runs) {
                        try await withThrowingTaskGroup(of: [AgentModeArmRow].self) { group in
                            var waiting = cases.makeIterator()
                            func startNext() {
                                guard let (suite, armCase) = waiting.next() else { return }
                                group.addTask {
                                    await runCase(
                                        armCase, suite: suite, catalog: catalog, names: names, schemas: schemas,
                                        arm: arm, run: run, options: options)
                                }
                            }
                            for _ in 0..<max(1, options.concurrency) { startNext() }
                            while let finished = try await group.next() {
                                for row in finished {
                                    try emit(row)
                                    rows += 1
                                    let label =
                                        "\(row.caseId)\(row.turn.map { " turn \($0)" } ?? "") run \(run): "
                                        + "\(row.outcome.rawValue)\(row.chosen.map { " (\($0))" } ?? "")"
                                    progress("[\(rows)] \(arm.rawValue) \(catalog.catalog)" + (heldOut ? "" : " " + label))
                                }
                                startNext()
                            }
                        }
                    }
                } catch {
                    await MainActor.run { EvalStubTools.uninstall(installed) }
                    throw error
                }
                await MainActor.run {
                    EvalStubTools.uninstall(installed)
                    CapabilityIndexStore.idleRebuild()
                }
            }
        }
        return rows
    }

    public enum ArmError: Error, CustomStringConvertible {
        case stubNamesTaken(catalog: String, names: [String])
        case noUserTurn(caseId: String)
        case noBuiltInSkills(catalog: String)

        public var description: String {
            switch self {
            case .stubNamesTaken(let catalog, let names):
                "catalog \(catalog): stub names already registered as other tools: \(names.joined(separator: ", "))"
            case .noBuiltInSkills(let catalog):
                "catalog \(catalog): built-in skills were requested, but none is in the gateway's index"
            case .noUserTurn(let id): "case \(id): the conversation does not end with a user turn"
            }
        }
    }

    /// One conversation: a row for its last user turn, or one per user turn
    /// of a multi-turn case. Turns after one that failed are written as
    /// errored, so every arm keeps the same denominator.
    private static func runCase(
        _ armCase: AgentModeArmCase, suite: String, catalog: SignalReplayCatalog, names: Set<String>,
        schemas: [String: JSONValue], arm: AgentModeArm, run: Int, options: Options
    ) async -> [AgentModeArmRow] {
        let exposure: OrchestratorCapabilityExposure = arm.usesGateway ? .gateway : .nativeAll
        let indexSize = arm.usesGateway ? await MainActor.run { CapabilityIndexStore.snapshot().entries.count } : nil
        let steps = StepCollector()
        let events = EventCollector()
        return await OrchestratorCapabilityExposure.$current.withValue(exposure) {
            await EvaluatorToolStubs.$names.withValue(stubbedToolNames) {
                await EvaluatorStepObserver.$current.withValue({ steps.append($0) }) {
                    await CapabilityGatewayObserver.$current.withValue({ events.append($0) }) {
                        let conversation = await armCase.startConversation()
                        var rows: [AgentModeArmRow] = []
                        var described: Set<String> = []
                        var failure = armCase.endsWithUserTurn ? nil : ArmError.noUserTurn(caseId: armCase.id).description
                        for (index, turn) in armCase.turns.enumerated() {
                            let started = Date()
                            let transcript: CapabilityClaimsTranscript? =
                                failure == nil
                                ? await DefaultAgentConfigurationEvaluator.runTurn(
                                    query: turn.query, conversation: conversation, maxIterations: options.maxIterations,
                                    model: options.modelId)
                                : nil
                            let error = failure ?? transcript?.error
                            var row = score(
                                turn, of: armCase, suite: suite, catalog: catalog, names: names, schemas: schemas,
                                arm: arm, run: run, options: options, transcript: transcript, error: error,
                                described: described, started: started)
                            row.turns = steps.takeTurns()
                            row.indexSize = indexSize
                            if arm.usesGateway { row.gatewayEvents = events.takeAll() }
                            if armCase.isMultiTurn {
                                row.turn = index + 1
                                row.turnCount = armCase.turns.count
                            }
                            described.formUnion(row.toolCalls.compactMap(shownByGateway))
                            if failure == nil, let error { failure = "an earlier turn failed: \(error)" }
                            rows.append(row)
                        }
                        return rows
                    }
                }
            }
        }
    }

    static func score(
        _ turn: AgentModeArmCase.Turn, of armCase: AgentModeArmCase, suite: String, catalog: SignalReplayCatalog,
        names: Set<String>, schemas: [String: JSONValue], arm: AgentModeArm, run: Int, options: Options,
        transcript: CapabilityClaimsTranscript?, error: String?, described: Set<String>, started: Date
    ) -> AgentModeArmRow {
        let calls = (transcript?.toolCalls ?? []).map { AgentModeArmRow.Call(name: $0.name, arguments: $0.arguments) }
        let chosen = error == nil ? chosen(calls, arm: arm, catalogNames: names, described: described) : nil
        let outcome =
            error == nil
            ? classify(chosen: chosen, expect: turn.expect.capability, arm: arm, catalogNames: names) : .errored
        var argumentErrors: [String]?
        var valueChecks: [AgentModeValueCheck]?
        let missing = turn.expect.missing
        if outcome == .correct, let chosen, let schema = schemas[chosen] {
            let arguments: String? =
                switch arm {
                case .nativeAll: calls.first { $0.name == chosen }?.arguments
                case .gateway, .gatewayHot: firstGatewayUse(calls, catalogNames: names, described: described)?.arguments
                case .router: nil
                }
            if let arguments {
                argumentErrors = Self.argumentErrors(arguments, schema: schema)
                if turn.expect.arguments != nil || missing != nil {
                    valueChecks = Self.valueChecks(
                        arguments, rules: turn.expect.arguments ?? [:], missing: missing ?? [], on: started)
                }
            }
        }
        return AgentModeArmRow(
            caseId: armCase.id,
            tags: armCase.tags,
            expectCapability: turn.expect.capability,
            catalog: catalog.catalog,
            catalogSize: catalog.entries.count,
            arm: arm,
            run: run,
            modelId: options.modelId,
            toolCalls: calls,
            chosen: chosen,
            outcome: outcome,
            argumentErrors: argumentErrors,
            calibration: .missing(reason: "no name distribution measured on this arm"),
            iterations: transcript?.iterations ?? 0,
            hitIterationCap: transcript?.hitIterationCap ?? false,
            finalText: transcript?.finalText ?? "",
            error: error,
            turns: [],
            suite: suite,
            runDate: localDay(started),
            builtInSkills: arm.usesGateway ? options.builtInSkills : nil,
            valueChecks: valueChecks,
            missingArguments: missing,
            missingInputResult: missing.flatMap {
                missingInputResult(outcome: outcome, checks: valueChecks ?? [], missing: $0, calls: calls)
            },
            hotSet: arm.usesGateway ? options.hotSet(for: arm).filter(names.contains) : nil
        )
    }

    private static func localDay(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// One arm case: earlier messages, then the user turns the model answers.
/// The single-request suites have one turn after a scripted conversation;
/// a multi-turn case lists its user turns under `fixtures.turns`, each with
/// its own expectation.
struct AgentModeArmCase: Sendable {
    struct Turn: Decodable, Sendable {
        let query: String
        let expect: SignalReplayCase.Expect

        private enum CodingKeys: String, CodingKey {
            case query = "user"
            case expect
        }

        init(query: String, expect: SignalReplayCase.Expect) {
            self.query = query
            self.expect = expect
        }
    }

    private struct MultiTurn: Decodable {
        struct Fixtures: Decodable { let turns: [Turn] }
        let id: String
        let tags: [String]
        let fixtures: Fixtures
    }

    let id: String
    let tags: [String]
    let prior: [SignalMessage]
    let turns: [Turn]
    let isMultiTurn: Bool
    let endsWithUserTurn: Bool

    static func load(_ suiteDir: URL, filter: String?) throws -> [AgentModeArmCase] {
        try FileManager.default.contentsOfDirectory(at: suiteDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { try AgentModeArmCase(data: Data(contentsOf: $0)) }
            .filter { filter?.isEmpty != false || $0.id.contains(filter ?? "") }
    }

    init(data: Data) throws {
        let decoder = JSONDecoder()
        let fixtures = JSONValue.parse(String(decoding: data, as: UTF8.self))?.objectValue?["fixtures"]?.objectValue
        if fixtures?["turns"] != nil {
            let decoded = try decoder.decode(MultiTurn.self, from: data)
            id = decoded.id
            tags = decoded.tags
            prior = []
            turns = decoded.fixtures.turns
            isMultiTurn = true
            endsWithUserTurn = !turns.isEmpty
        } else {
            let decoded = try decoder.decode(SignalReplayCase.self, from: data)
            let conversation = decoded.fixtures.conversation
            id = decoded.id
            tags = decoded.tags
            prior = Array(conversation.dropLast())
            turns = [Turn(query: conversation.last?.content ?? "", expect: decoded.expect)]
            isMultiTurn = false
            endsWithUserTurn = conversation.last?.role == "user"
        }
    }

    /// Nil for a single request with nothing before it, as those cases have
    /// always run.
    @MainActor
    func startConversation() -> OrchestratorEvalConversation? {
        guard isMultiTurn || !prior.isEmpty else { return nil }
        return OrchestratorEvalConversation(priorTurns: prior.map { (role: $0.role, content: $0.content) })
    }
}

final class EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [CapabilityGatewayEvent] = []

    func append(_ event: CapabilityGatewayEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    /// What was recorded since the last call.
    func takeAll() -> [CapabilityGatewayEvent] {
        lock.lock()
        defer { lock.unlock() }
        defer { events = [] }
        return events
    }
}

/// Collects the evaluator's step records for one conversation, in order. The
/// request chain runs across turns.
final class StepCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [EvaluatorStepRecord] = []
    private var chain = EvalRequestChain()

    func append(_ record: EvaluatorStepRecord) {
        lock.lock()
        records.append(record)
        lock.unlock()
    }

    /// The model requests recorded since the last call.
    func takeTurns() -> [EvalTurnTelemetry] {
        lock.lock()
        defer { lock.unlock() }
        defer { records = [] }
        return records.map { record in
            let link = chain.record(record.renderedRequest)
            return EvalTurnTelemetry(
                promptTokens: record.promptTokens, cachedTokens: record.cachedTokens,
                completionTokens: record.completionTokens, ttftMs: nil, latencyMs: record.latencyMs,
                toolCalls: record.toolCalls, probesRan: false, nextToken: nil, choice: nil,
                requestSHA256: link.sha256, extendsPrevious: link.extendsPrevious)
        }
    }
}
