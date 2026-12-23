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
    public let turns: [EvalTurnTelemetry]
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
        /// Gateway arm: whether skills that ship with the app stay in the
        /// index. Off, both arms expose exactly the catalog.
        public var builtInSkills: Bool

        public init(
            suiteDirs: [URL], catalogsDir: URL, catalogs: [String], arms: [AgentModeArm], runs: Int,
            maxIterations: Int, modelId: String, filter: String?, hotSet: [String] = [], builtInSkills: Bool = false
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
        }
    }

    /// The capability a run used first, for `arm`.
    static func chosen(_ calls: [AgentModeArmRow.Call], arm: AgentModeArm, catalogNames: Set<String>) -> String? {
        switch arm {
        case .nativeAll:
            return calls.first { catalogNames.contains($0.name) }?.name
        case .gateway:
            return firstGatewayUse(calls, catalogNames: catalogNames)?.name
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
    /// look, not a use.
    static func firstGatewayUse(
        _ calls: [AgentModeArmRow.Call], catalogNames: Set<String>
    ) -> (name: String, arguments: String)? {
        var described: Set<String> = []
        for call in calls {
            if let use = gatewayUse(call, catalogNames: catalogNames) {
                if call.name != gatewayToolName || described.contains(use.name) { return use }
                described.insert(use.name)
            } else if call.name == gatewayToolName, let args = JSONValue.parse(call.arguments)?.objectValue,
                args["action"]?.stringValue == "describe", let name = args["name"]?.stringValue
            {
                described.insert(name.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        return nil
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
        case .nativeAll, .gateway:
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
            try SignalReplay.loadCases(dir, filter: options.filter).map { (suite: dir.lastPathComponent, replayCase: $0) }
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
        _ options: Options, cases: [(suite: String, replayCase: SignalReplayCase)], catalogs: [SignalReplayCatalog],
        saved: DefaultAgentConfiguration, heldOut: Bool, emit: (AgentModeArmRow) throws -> Void,
        progress: @Sendable (String) -> Void
    ) async throws -> Int {
        var rows = 0
        for arm in options.arms {
            await MainActor.run {
                var config = saved
                config.orchestratorMode = arm == .router ? .router : .agent
                config.capabilityHotSet = arm == .gateway ? options.hotSet : saved.capabilityHotSet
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
                if arm == .gateway, options.builtInSkills,
                    await MainActor.run(body: { !CapabilityIndexStore.snapshot().entries.contains { $0.backing == .skill } })
                {
                    await MainActor.run { EvalStubTools.uninstall(installed) }
                    throw ArmError.noBuiltInSkills(catalog: catalog.catalog)
                }
                do {
                    for run in 1...max(1, options.runs) {
                        for (suite, replayCase) in cases {
                            let row = await runOne(
                                replayCase, suite: suite, catalog: catalog, names: names, schemas: schemas, arm: arm, run: run,
                                options: options)
                            try emit(row)
                            rows += 1
                            progress(
                                heldOut
                                    ? "[\(rows)] \(arm.rawValue) \(catalog.catalog)"
                                    : "[\(rows)] \(arm.rawValue) \(catalog.catalog) \(replayCase.id) run \(run): "
                                        + "\(row.outcome.rawValue)\(row.chosen.map { " (\($0))" } ?? "")")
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

    private static func runOne(
        _ replayCase: SignalReplayCase, suite: String, catalog: SignalReplayCatalog, names: Set<String>,
        schemas: [String: JSONValue], arm: AgentModeArm, run: Int, options: Options
    ) async -> AgentModeArmRow {
        let conversation = replayCase.fixtures.conversation
        let steps = StepCollector()
        let events = EventCollector()
        let started = Date()
        let indexSize = arm == .gateway ? await MainActor.run { CapabilityIndexStore.snapshot().entries.count } : nil
        var transcript: CapabilityClaimsTranscript?
        var failure: String?
        if let last = conversation.last, last.role == "user" {
            let prior = conversation.dropLast().map { (role: $0.role, content: $0.content) }
            let query = last.content
            let priorTurns = Array(prior)
            let maxIterations = options.maxIterations
            let model = options.modelId
            let exposure: OrchestratorCapabilityExposure = arm == .gateway ? .gateway : .nativeAll
            transcript = await EvalDefaultAgentModelBinding.run(model: model) {
                await OrchestratorCapabilityExposure.$current.withValue(exposure) {
                    await EvaluatorToolStubs.$names.withValue(stubbedToolNames) {
                        await EvaluatorStepObserver.$current.withValue({ steps.append($0) }) {
                            await CapabilityGatewayObserver.$current.withValue({ events.append($0) }) {
                                await DefaultAgentConfigurationEvaluator.run(
                                    query: query, priorTurns: priorTurns, maxIterations: maxIterations, model: model)
                            }
                        }
                    }
                }
            }
        } else {
            failure = ArmError.noUserTurn(caseId: replayCase.id).description
        }
        let calls = (transcript?.toolCalls ?? []).map { AgentModeArmRow.Call(name: $0.name, arguments: $0.arguments) }
        let error = failure ?? transcript?.error
        let chosen = error == nil ? chosen(calls, arm: arm, catalogNames: names) : nil
        let outcome =
            error == nil
            ? classify(chosen: chosen, expect: replayCase.expect.capability, arm: arm, catalogNames: names) : .errored
        var argumentErrors: [String]?
        var valueChecks: [AgentModeValueCheck]?
        let missing = replayCase.expect.missing
        if outcome == .correct, let chosen, let schema = schemas[chosen] {
            let arguments: String? =
                switch arm {
                case .nativeAll: calls.first { $0.name == chosen }?.arguments
                case .gateway: firstGatewayUse(calls, catalogNames: names)?.arguments
                case .router: nil
                }
            if let arguments {
                argumentErrors = Self.argumentErrors(arguments, schema: schema)
                if replayCase.expect.arguments != nil || missing != nil {
                    valueChecks = Self.valueChecks(
                        arguments, rules: replayCase.expect.arguments ?? [:], missing: missing ?? [], on: started)
                }
            }
        }
        return AgentModeArmRow(
            caseId: replayCase.id,
            tags: replayCase.tags,
            expectCapability: replayCase.expect.capability,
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
            turns: steps.turns(),
            suite: suite,
            runDate: localDay(started),
            builtInSkills: arm == .gateway ? options.builtInSkills : nil,
            indexSize: indexSize,
            valueChecks: valueChecks,
            missingArguments: missing,
            missingInputResult: missing.flatMap {
                missingInputResult(outcome: outcome, checks: valueChecks ?? [], missing: $0, calls: calls)
            },
            gatewayEvents: arm == .gateway ? events.all : nil
        )
    }

    private static func localDay(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

private final class EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [CapabilityGatewayEvent] = []

    func append(_ event: CapabilityGatewayEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    var all: [CapabilityGatewayEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

/// Collects the evaluator's step records for one run, in order.
private final class StepCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [EvaluatorStepRecord] = []

    func append(_ record: EvaluatorStepRecord) {
        lock.lock()
        records.append(record)
        lock.unlock()
    }

    func turns() -> [EvalTurnTelemetry] {
        lock.lock()
        let snapshot = records
        lock.unlock()
        var chain = EvalRequestChain()
        return snapshot.map { record in
            let link = chain.record(record.renderedRequest)
            return EvalTurnTelemetry(
                promptTokens: record.promptTokens, cachedTokens: record.cachedTokens,
                completionTokens: record.completionTokens, ttftMs: nil, latencyMs: record.latencyMs,
                toolCalls: record.toolCalls, probesRan: false, nextToken: nil, choice: nil,
                requestSHA256: link.sha256, extendsPrevious: link.extendsPrevious)
        }
    }
}
