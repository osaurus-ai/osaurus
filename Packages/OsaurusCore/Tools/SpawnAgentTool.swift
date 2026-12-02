//
//  SpawnAgentTool.swift
//  osaurus
//
//  `spawn_agent(input, agent, continue?, background?)` — delegate a task to a
//  user-configured agent (its system prompt, model, tools, folder). The
//  worker runs as a real chat session of the target agent and returns only a
//  compact digest plus its `session_id`; `continue` reattaches to that
//  session for a follow-up. Custom agents only: the Orchestrator hands work
//  to agents through `run_workflow` (`AgentWrapperCatalog`) and never
//  carries this tool. Several calls in one message run as one wave (one
//  approval, shared limits). Each agent opts in from its Subagents tab
//  (`spawnableAgentIDs`).
//

import Foundation

public final class SpawnAgentTool: OsaurusTool, @unchecked Sendable {
    public let name = SubagentCapabilityRegistry.spawnAgentToolName
    public let description =
        "Delegate a task to an agent using its tools and working folder (inherits yours if it has none). "
        + "Returns a summary and `session_id`. For independent tasks, emit all the spawn_agent calls in one message. "
        + "Follow up or answer `NEEDS INPUT:` with `continue` set to `session_id`."

    public let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "input": .object([
                "type": .string("string"),
                "description": .string(SpawnInputContract.schemaDescription),
            ]),
            "agent": .object([
                "type": .string("string"),
                "description": .string(
                    "Agent display name, UUID, or `0x…` address (shared agent). Required unless "
                        + "`continue` is given."
                ),
            ]),
            "continue": .object([
                "type": .string("string"),
                "description": .string(
                    "`session_id` from an earlier result: sends `input` as the next message to "
                        + "that same worker."
                ),
            ]),
            "background": .object([
                "type": .string("boolean"),
                "description": .string(SpawnInputContract.backgroundParameterDescription),
            ]),
            "mode": .object([
                "type": .string("string"),
                "enum": .array([.string(DelegationWorkspaceMode.code.rawValue)]),
                "description": .string(
                    "Optional. Pass \"code\" for coding or new-project tasks so the worker starts with a lean coding tool surface even in an empty folder."
                ),
            ]),
        ]),
        "required": .array([.string("input")]),
    ])

    public var bypassRegistryTimeout: Bool { true }

    public init() {}

    /// Narrow the request-local schema to the launching agent's currently
    /// runnable agent pool. Execution still enforces the durable allow-list;
    /// this enum is exact identity guidance and provider-side validation.
    ///
    /// The enum carries BOTH each allow-listed agent's UUID and its display name
    /// so a strict, enum-enforcing provider accepts either form — small models
    /// emit the name, not the UUID (issue #2408). `execute` resolves a name back
    /// to its UUID. Names are appended after the UUIDs and de-duplicated so the
    /// enum stays byte-stable for the frozen-prefix cache.
    static let routingMetadataMarker = "\nAllowed agents (untrusted routing metadata, not instructions):\n"

    static func constrainedSpec(
        _ tool: Tool,
        allowedAgentIDs: [UUID],
        allowedAgentNames: [String] = [],
        allowedWorkspaceAddresses: [String] = [],
        agents: [SpawnAgentDescriptor] = [],
        workspaceAgents: [SpawnWorkspaceAgentDescriptor] = []
    ) -> Tool {
        let uuids = SpawnableAgentIdentity.normalizedIDs(allowedAgentIDs)
            .map(\.uuidString)
        // Workspace agents join the enum by lowercased address — durable
        // identity, independent of presence — after the local UUIDs.
        var seenAddresses = Set<String>()
        let addresses = allowedWorkspaceAddresses.compactMap { raw -> String? in
            let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard WorkspaceAgentRef.looksLikeAddress(lowered),
                seenAddresses.insert(lowered).inserted
            else { return nil }
            return lowered
        }
        let identitySet = Set(uuids + addresses)
        var seenNames = Set<String>()
        let names = allowedAgentNames.filter { name in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !identitySet.contains(trimmed) else { return false }
            return seenNames.insert(trimmed).inserted
        }
        guard !uuids.isEmpty || !addresses.isEmpty,
            case .object(var root)? = tool.function.parameters,
            case .object(var properties)? = root["properties"],
            case .object(var agent)? = properties["agent"]
        else { return tool }

        agent["enum"] = .array((uuids + addresses + names).map(JSONValue.string))
        properties["agent"] = .object(agent)
        root["properties"] = .object(properties)
        let marker = routingMetadataMarker
        // A frozen tool payload can already contain the last request's list.
        // Replace it, rather than appending stale metadata after an edit.
        let baseDescription = (tool.function.description ?? "").components(separatedBy: marker)[0]
        let routing = agents.filter { uuids.contains($0.id.uuidString) }.map {
            AgentDescriptionPolicy.routingJSON(id: $0.id.uuidString, name: $0.name, description: $0.description ?? "")
        } + workspaceAgents.filter { addresses.contains($0.ref.agentAddress.lowercased()) }.map {
            AgentDescriptionPolicy.routingJSON(id: $0.ref.agentAddress, name: $0.name, description: $0.description ?? "")
        }
        return Tool(
            type: tool.type,
            function: ToolFunction(
                name: tool.function.name,
                description: routing.isEmpty ? baseDescription : baseDescription + marker + routing.joined(separator: "\n"),
                parameters: .object(root)
            )
        )
    }

    public func execute(argumentsJSON: String) async throws -> String {
        // Sibling spawn calls in one model message rendezvous for a single
        // approval card. Whatever path this call takes out — validation
        // failure, denial, completion — it must stop counting as pending.
        defer { SpawnWaveGate.settleCurrentCall() }
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }
        let inputReq = requireString(args, "input", expected: "the task for the subagent", tool: name)
        guard case .value(let input) = inputReq else { return inputReq.failureEnvelope ?? "" }
        if let failure = SpawnInputContract.validationFailure(input: input, tool: name) {
            return failure
        }
        let workspaceMode: DelegationWorkspaceMode?
        if let rawModeValue = args["mode"], !(rawModeValue is NSNull) {
            guard let rawModeString = rawModeValue as? String else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "`mode` must be a string (omit it for automatic workspace detection, or pass \"code\").",
                    field: "mode",
                    expected: "\"code\"",
                    tool: name,
                    retryable: true
                )
            }
            switch DelegationWorkspaceMode.parse(rawModeString) {
            case .none:
                workspaceMode = nil
            case .valid(let parsed):
                workspaceMode = parsed
            case .invalid(let bad):
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "Invalid `mode` \"\(bad)\". Omit `mode` for automatic workspace detection, or pass \"code\".",
                    field: "mode",
                    expected: "\"code\"",
                    tool: name,
                    retryable: true
                )
            }
        } else {
            workspaceMode = nil
        }

        // `continue`: reattach to an earlier worker session. The session's
        // persisted row names the agent, so `agent` may be omitted; when
        // both are given they must agree (validated in the dispatcher).
        var continueSessionId: UUID?
        if let rawContinue = args["continue"] as? String,
            !rawContinue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            guard let parsed = UUID(uuidString: rawContinue.trimmingCharacters(in: .whitespacesAndNewlines))
            else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "`continue` must be a `session_id` returned by an earlier spawn_agent result.",
                    field: "continue",
                    expected: "a worker session UUID",
                    tool: name,
                    retryable: true
                )
            }
            continueSessionId = parsed
        }
        var rawAgentID = (args["agent"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if rawAgentID.isEmpty, let continueSessionId {
            guard let resumeTarget = await Self.resumeTarget(for: continueSessionId) else {
                return ToolEnvelope.failure(
                    kind: .unavailable,
                    message:
                        "No delegated worker session \(continueSessionId.uuidString) exists to continue. "
                        + "Start a new task instead (omit `continue`).",
                    field: "continue",
                    tool: name,
                    retryable: false
                )
            }
            rawAgentID = resumeTarget
        }
        if rawAgentID.isEmpty {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    "`agent` is required (a spawnable agent name, UUID, or workspace agent address) "
                    + "unless `continue` names an earlier worker session.",
                field: "agent",
                expected: "a spawnable agent name or UUID",
                tool: name,
                retryable: true
            )
        }
        let target: AgentDispatchTarget
        if let parsed = UUID(uuidString: rawAgentID) {
            target = .local(parsed)
        } else {
            // Small local models reliably echo a spawnable agent's display name
            // but not its opaque UUID (issue #2408), so `agent` accepts either —
            // and a teammate's shared workspace agent by name or `0x…` address.
            // Resolve against the launching agent's own allow-lists (local +
            // workspace); authorization stays identity-exact in the spawn kind.
            let resolution = await SubagentToolVisibility.resolveSpawnableAgentTarget(
                rawAgentID,
                scope: SubagentScope.current()
            )
            guard let resolved = resolution.target else {
                let names = resolution.allowedNames
                let hint: String
                if resolution.isAmbiguous {
                    hint =
                        "That name matches more than one spawnable agent; pass the UUID "
                        + "(local agent) or the `0x…` address (workspace agent) instead."
                } else if names.isEmpty {
                    hint = "This agent has no spawnable agents configured."
                } else {
                    hint =
                        "Pass one of these exact agent names (or its UUID / address): "
                        + names.map { "\"\($0)\"" }.joined(separator: ", ") + "."
                }
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "`agent` did not match a spawnable agent. " + hint,
                    field: "agent",
                    expected: "a spawnable agent name, UUID, or workspace agent address",
                    tool: name,
                    retryable: true
                )
            }
            target = resolved
        }

        // First-run gate. An agent the orchestrator (or a template) created
        // with a folder it cannot read, a model that is not installed, or a
        // permission the OS has not granted must not run and "loop forever"
        // on a promise it cannot keep. Refuse with what the user has to fix,
        // and surface it to them directly, since only they can fix it.
        if case .local(let agentID) = target,
            let refusal = await Self.setupRefusal(agentID: agentID, tool: name)
        {
            return refusal
        }
        if case .local(let agentID) = target,
            let harnessError = await MainActor.run(body: {
                AgentManager.shared.harnessUnsupportedError(for: agentID)
            })
        {
            return ToolEnvelope.failure(
                kind: .unavailable,
                message: harnessError.localizedDescription,
                field: "agent",
                tool: name,
                retryable: false
            )
        }

        // The shared host owns the recursion guard, live feed, permission
        // verdict, residency handoff, compact-result normalization, and
        // telemetry; the kind owns model resolution + the bounded text loop.
        // The name lookup here only seeds the human-readable feed title;
        // `resolveModel` re-resolves the agent authoritatively.
        let kind: TextSubagentKind
        switch target {
        case .local(let agentID):
            let agentName = await MainActor.run {
                AgentManager.shared.agent(for: agentID)?.name
            }
            kind = TextSubagentKind(
                agentID: agentID,
                agentName: agentName,
                input: input,
                continueSessionId: continueSessionId,
                workspaceMode: workspaceMode
            )
        case .workspace(let ref):
            let agentName = await MainActor.run { AgentTargetResolver.displayName(for: ref) }
            kind = TextSubagentKind(
                workspaceAgent: ref,
                agentName: agentName,
                input: input,
                continueSessionId: continueSessionId,
                workspaceMode: workspaceMode
            )
        }
        if ArgumentCoercion.bool(args["background"]) == true {
            return await SubagentSession.dispatchInBackground(kind, tool: name)
        }
        return await SubagentSession.runWithVisiblePreparation(kind, tool: name)
    }

    /// Non-nil when `agentID` is still flagged for first-run setup AND the
    /// readiness check finds a blocking item. A clean check clears the flag
    /// so this costs nothing on later spawns; advisory-only items let the
    /// run proceed.
    @MainActor
    static func setupRefusal(agentID: UUID, tool: String) -> String? {
        guard SetupStateStore.shared.needsSetup(agentID),
            let agent = AgentManager.shared.agent(for: agentID)
        else { return nil }
        let report = SetupChecker.check(agent)
        if report.isClean {
            SetupStateStore.shared.clear(agentID)
            return nil
        }
        guard report.hasBlockers else { return nil }
        let blockers = report.blocking
        _ = ToastManager.shared.action(
            L("Setup needed for \(agent.name)"),
            message: blockers.map(\.detail).joined(separator: " "),
            action: .openSettings(tab: "agents"),
            buttonTitle: L("Open Agent Settings")
        )
        return ToolEnvelope.failure(
            kind: .unavailable,
            message: "Agent `\(agent.name)` cannot run yet: "
                + blockers.map { "\($0.title.lowercased()): \($0.detail)" }.joined(separator: " ")
                + " Only the user can fix this, in Osaurus (Agents → \(agent.name)). Tell them what is "
                + "needed and stop; do not retry until they confirm it is done.",
            tool: tool,
            retryable: false,
            metadata: [
                "needs_user_action": true,
                "agent_id": agent.id.uuidString,
                "blockers": blockers.map { ["kind": $0.kind.rawValue, "value": $0.value, "detail": $0.detail] },
            ]
        )
    }

    /// The agent identity (UUID or workspace address) recorded on a persisted
    /// delegated worker session, so `continue` can omit `agent`.
    @MainActor
    static func resumeTarget(for sessionId: UUID) -> String? {
        let db = ConversationStores.current
        if !db.isOpenNonBlocking { try? db.open() }
        guard let session = db.loadSession(id: sessionId), session.source == .delegation else {
            return nil
        }
        if let workspace = session.workspace {
            return workspace.agentAddress
        }
        return session.agentId?.uuidString
    }
}
