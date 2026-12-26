//
//  CapabilityGatewayTool.swift
//  osaurus
//
//  The agent-mode Orchestrator's one tool for everything installed. Its
//  schema never changes: `discover` lists capabilities, ordered by a stated
//  need, `describe` returns one capability's argument contract, and `invoke`
//  runs one by name. Results are appended to the context; nothing joins the
//  tool schema. Invoking a capability the conversation hasn't been shown the
//  contract of returns that contract and runs nothing, and arguments are
//  checked against the contract before anything runs.
//

import Foundation

final class CapabilityGatewayTool: OsaurusTool, @unchecked Sendable {
    static let toolName = "capability"

    enum Action: String, CaseIterable {
        case discover, describe, invoke
    }

    let name = CapabilityGatewayTool.toolName
    let description =
        "Use an installed capability from the Installed capabilities list. `describe` returns a "
        + "capability's arguments, and `invoke` runs it by name with `arguments`; invoking one that "
        + "hasn't been described returns its arguments without running it. `discover` lists the "
        + "installed capabilities, closest first to the need in `query`, optionally of one `kind`."

    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "action": .object([
                "type": .string("string"),
                "enum": .array(Action.allCases.map { .string($0.rawValue) }),
            ]),
            "name": .object([
                "type": .string("string"),
                "description": .string("Capability name, for describe and invoke."),
            ]),
            "arguments": .object([
                "type": .string("object"),
                "additionalProperties": .bool(true),
                "description": .string("The capability's arguments, for invoke."),
            ]),
            "query": .object([
                "type": .string("string"),
                "description": .string("What you need, in your own short description, for discover."),
            ]),
            "kind": .object([
                "type": .string("string"),
                "enum": .array(CapabilityKind.allCases.map { .string($0.rawValue) }),
                "description": .string("Optional filter for discover."),
            ]),
        ]),
        "required": .array([.string("action")]),
    ])

    var parameterOrder: [String]? { ["action", "name", "arguments", "query", "kind"] }

    /// An invoked workflow or agent runs inside the call. Tools it invokes
    /// keep their own timeouts.
    var bypassRegistryTimeout: Bool { true }

    func execute(argumentsJSON: String) async throws -> String {
        guard let args = JSONValue.parse(argumentsJSON)?.objectValue else {
            return ToolEnvelope.failure(
                kind: .invalidArgs, message: "Arguments must be a JSON object.", tool: name, retryable: true)
        }
        guard let raw = args["action"]?.stringValue, let action = Action(rawValue: raw) else {
            return ToolEnvelope.failure(
                kind: .invalidArgs, message: "`action` must be discover, describe, or invoke.", field: "action",
                expected: Action.allCases.map(\.rawValue).joined(separator: "|"), tool: name, retryable: true)
        }
        await CapabilityIndexStore.prepare()
        let index = await MainActor.run { CapabilityIndexStore.snapshot() }
        switch action {
        case .discover:
            return await discover(index, query: args["query"]?.stringValue, kind: args["kind"]?.stringValue)
        case .describe, .invoke:
            guard let target = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                !target.isEmpty
            else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs, message: "`name` must name an installed capability.", field: "name",
                    tool: name, retryable: true)
            }
            guard let entry = index.entry(named: target) else {
                return ToolEnvelope.failure(
                    kind: .notFound, message: "No installed capability is named '\(target)'.", field: "name",
                    tool: name, retryable: false)
            }
            let sessionId = ChatExecutionContext.currentSessionId
            let callId = ChatExecutionContext.currentToolCallId
            let (described, contract) = await MainActor.run {
                let before = CapabilityDescribedLog.contains(entry, sessionId: sessionId)
                // An invoke that runs answers with a result, not the contract.
                if action == .describe || !before {
                    CapabilityDescribedLog.record(entry, sessionId: sessionId, callId: callId)
                }
                return (before, entry.contract)
            }
            if action == .describe {
                CapabilityGatewayObserver.current?(.init(.described, entry: entry))
                return ToolEnvelope.success(tool: name, text: Self.encode(contract))
            }
            guard described else {
                CapabilityGatewayObserver.current?(.init(.contractReturned, entry: entry))
                return ToolEnvelope.success(
                    tool: name, text: Self.encode(contract),
                    warnings: ["\(entry.name) did not run. These are its arguments; invoke it again with them."])
            }
            return await invoke(entry, arguments: args["arguments"])
        }
    }

    private func discover(_ index: CapabilityIndex, query rawQuery: String?, kind rawKind: String?) async -> String {
        var entries = index.entries
        if let rawKind {
            guard let kind = CapabilityKind(rawValue: rawKind) else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs, message: "`kind` is not a capability kind.", field: "kind",
                    expected: CapabilityKind.allCases.map(\.rawValue).joined(separator: "|"), tool: name,
                    retryable: true)
            }
            entries = entries.filter { $0.kind == kind }
        }
        let query = rawQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let reading = query.isEmpty ? nil : await CapabilityGatewayHooks.ranker.rank(query: query, entries: entries)
        let prior: SignalReading<[String: Double]>
        if let reading {
            prior = reading.prior
        } else {
            prior = await CapabilityGatewayHooks.priorProvider.prior(over: entries.map(\.name))
        }
        let ordered = CapabilityGatewayHooks.resultOrder(entries, prior: prior)
        CapabilityGatewayObserver.current?(.init(.discovered, query: query.isEmpty ? nil : query, reading: reading))
        let text = ordered.isEmpty ? "No installed capabilities." : ordered.map(CapabilityIndex.line).joined(separator: "\n")
        return ToolEnvelope.success(tool: name, text: text)
    }

    private func invoke(_ entry: CapabilityEntry, arguments: JSONValue?) async -> String {
        let argumentsJSON: String
        switch arguments {
        case nil, .null?: argumentsJSON = "{}"
        case .string(let s)?: argumentsJSON = s
        case let value?: argumentsJSON = Self.encode(value)
        }
        let errors = CapabilityArgumentValidator.errors(argumentsJSON, schema: entry.parameters)
        guard errors.isEmpty else {
            CapabilityGatewayObserver.current?(.init(.invalidArguments, entry: entry))
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Arguments don't match \(entry.name)'s contract: \(errors.joined(separator: "; ")).",
                field: "arguments",
                expected: entry.parameters.map(Self.encode),
                tool: name,
                retryable: true)
        }
        CapabilityGatewayObserver.current?(.init(.ran, entry: entry))
        let input = JSONValue.parse(argumentsJSON) ?? .object([:])
        switch entry.backing {
        case .tool:
            return await runTool(entry.name, argumentsJSON: argumentsJSON)
        case .agent:
            let call: JSONValue = .object(["workflow": .string(entry.name), "input": input])
            return await runTool(RunWorkflowTool.toolName, argumentsJSON: Self.encode(call))
        case .architect:
            return await runTool(ArchitectHandoffTool.toolName, argumentsJSON: argumentsJSON)
        case .workflow(let id):
            let caller = await WorkflowToolCall.caller(kind: .orchestrator)
            return await WorkflowToolCall.run(workflowID: id, input: input, caller: caller, tool: name, routed: true)
        case .hostedWorkflow(let id):
            guard let link = await MainActor.run(body: { HostedWorkflowLinkStore.shared.link(id: id) }) else {
                return ToolEnvelope.failure(
                    kind: .notFound, message: "\(entry.name) is no longer added on this Mac.", tool: name,
                    retryable: false)
            }
            return await WorkflowToolCall.runHosted(link: link, input: input, tool: name)
        case .skill:
            guard let skill = await MainActor.run(body: { Self.skill(named: entry.name) }) else {
                return ToolEnvelope.failure(
                    kind: .notFound, message: "Skill '\(entry.name)' is no longer installed.", tool: name,
                    retryable: false)
            }
            let instructions = await SkillManager.shared.buildFullInstructions(for: skill)
            return ToolEnvelope.success(tool: name, text: "## Skill: \(entry.name)\n\n" + instructions)
        }
    }

    /// Runs a registered tool by name, though the request's schema doesn't
    /// list it.
    private func runTool(_ tool: String, argumentsJSON: String) async -> String {
        if let stub = EvaluatorToolStubs.envelope(for: tool, argumentsJSON: argumentsJSON) { return stub }
        let spec = await MainActor.run { ToolRegistry.shared.specs(forTools: [tool]) }
        do {
            return try await ChatExecutionContext.$toolExecutionScope.withValue(ToolExecutionScope(exposed: spec)) {
                try await ToolRegistry.shared.execute(name: tool, argumentsJSON: argumentsJSON)
            }
        } catch {
            return ToolEnvelope.failure(
                kind: .executionError, message: "\(tool) failed: \(error.localizedDescription)", tool: name)
        }
    }

    @MainActor
    private static func skill(named capabilityName: String) -> Skill? {
        let owner = AgentManager.shared.agent(for: Agent.defaultId)
        let skills = SkillManager.shared.skills.filter { owner?.allowsSkill($0) ?? true }
        let names = SkillScope.capabilityNames(for: skills)
        return skills.first { (names[$0.id] ?? $0.name) == capabilityName }
    }

    private static func encode(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
