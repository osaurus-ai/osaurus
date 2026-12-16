//
//  CapabilityTools.swift
//  osaurus
//
//  Unified capability search and load tools. capabilities_discover queries
//  methods, skills, and tools in one call. capabilities_load injects the
//  selected items into the active session with cascading dependencies.
//

import Foundation

// MARK: - CapabilityLoadBuffer

/// Structured diagnostic for a dynamically-loaded tool schema that cannot be
/// exposed safely. Dynamic schemas must fail closed: a missing/malformed
/// provider schema is not silently replaced with `{}` because that teaches the
/// model to call an underspecified tool and then rely on parser repair.
struct CapabilitySchemaDiagnostic: Sendable {
    let toolName: String
    let kind: ToolEnvelope.Kind
    let message: String
    let field: String?
    let expected: String?

    func dictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "tool_name": toolName,
            "kind": kind.rawValue,
            "message": message,
        ]
        if let field { dict["field"] = field }
        if let expected { dict["expected"] = expected }
        return dict
    }
}

/// Shared buffer for communicating newly loaded tool specs from capability
/// loading, first-use sandbox provisioning, and plugin registration back to
/// the execution loop. The loop drains after each growth-triggering call and
/// appends the schemas to the active tool set.
actor CapabilityLoadBuffer {
    static let shared = CapabilityLoadBuffer()

    /// Task-scoped override so tests that assert on drained specs stop
    /// racing each other through the process-global buffer: parallel suites
    /// each drain `shared`, so one suite's drain can steal the entry another
    /// suite just pushed (intermittent `loaded == []`). Production code
    /// always resolves `current` (== `shared` outside an override).
    @TaskLocal static var overrideForTests: CapabilityLoadBuffer?
    static var current: CapabilityLoadBuffer { overrideForTests ?? shared }

    /// Tool calls that may publish schemas for the next model iteration.
    /// Shared by chat and eval loops so first-use provisioning, plugin
    /// registration, and capability loading have identical activation rules.
    static let activationTriggerToolNames: Set<String> = [
        "capabilities",
        "capabilities_load",
        BuiltinSandboxTools.initPendingToolName,
        "sandbox_plugin_register",
        // A config apply can create an agent and grow the launching
        // conversation's spawn pool; ConfigApplier stages the constrained
        // spawn specs so the orchestrator can run the new agent in the
        // SAME turn instead of waiting for the next compose.
        "osaurus_config",
        "osaurus_import",
    ]

    static func shouldActivate(after toolName: String) -> Bool {
        activationTriggerToolNames.contains(toolName)
    }

    private var pendingToolOrder: [String] = []
    private var pendingToolsByName: [String: Tool] = [:]

    @discardableResult
    func add(_ tool: Tool) -> CapabilitySchemaDiagnostic? {
        if let diagnostic = Self.validateDynamicToolSchema(tool) {
            return diagnostic
        }
        let name = tool.function.name
        if pendingToolsByName[name] == nil {
            pendingToolOrder.append(name)
        }
        // Idempotent duplicate loads in one turn: keep one activation slot,
        // but let the latest spec replace an earlier copy if the registry
        // refreshed it before the buffer drained.
        pendingToolsByName[name] = tool
        return nil
    }

    func drain() -> [Tool] {
        let tools = pendingToolOrder.compactMap { pendingToolsByName[$0] }
        pendingToolOrder = []
        pendingToolsByName = [:]
        return tools
    }

    static func validateDynamicToolSchema(_ tool: Tool) -> CapabilitySchemaDiagnostic? {
        let name = tool.function.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            return CapabilitySchemaDiagnostic(
                toolName: tool.function.name,
                kind: .invalidArgs,
                message: "Loaded tool schema is missing a function name.",
                field: "name",
                expected: "non-empty function name"
            )
        }
        guard tool.type == "function" else {
            return CapabilitySchemaDiagnostic(
                toolName: name,
                kind: .invalidArgs,
                message: "Loaded tool '\(name)' has unsupported tool type '\(tool.type)'.",
                field: "type",
                expected: "function"
            )
        }
        guard let parameters = tool.function.parameters else {
            // Existing no-argument tools legitimately use nil parameters; the
            // OpenAI encoder normalizes nil to an empty object schema.
            return nil
        }
        guard case .object(let schema) = parameters else {
            return CapabilitySchemaDiagnostic(
                toolName: name,
                kind: .invalidArgs,
                message: "Loaded tool '\(name)' has a non-object parameter schema.",
                field: "parameters",
                expected: "JSON Schema object with type: object"
            )
        }
        guard case .string("object")? = schema["type"] else {
            return CapabilitySchemaDiagnostic(
                toolName: name,
                kind: .invalidArgs,
                message: "Loaded tool '\(name)' parameter schema must declare type: object.",
                field: "parameters.type",
                expected: "object"
            )
        }
        if let properties = schema["properties"], case .object = properties {
            // Valid.
        } else if schema["properties"] != nil {
            return CapabilitySchemaDiagnostic(
                toolName: name,
                kind: .invalidArgs,
                message: "Loaded tool '\(name)' parameter schema has non-object properties.",
                field: "parameters.properties",
                expected: "object mapping property names to schemas"
            )
        }
        if let required = schema["required"] {
            guard case .array(let values) = required,
                values.allSatisfy({
                    if case .string = $0 { return true }
                    return false
                })
            else {
                return CapabilitySchemaDiagnostic(
                    toolName: name,
                    kind: .invalidArgs,
                    message: "Loaded tool '\(name)' parameter schema has malformed required fields.",
                    field: "parameters.required",
                    expected: "array of strings"
                )
            }
        }
        return nil
    }
}

// MARK: - capabilities

/// Compact fallback gateway for capability needs that deterministic query
/// preflight could not resolve. It replaces the model-visible discover/load
/// pair with one stable schema while preserving the legacy tools as non-chat
/// compatibility entry points.
final class CapabilitiesTool: OsaurusTool, @unchecked Sendable {
    let name = "capabilities"
    let description =
        "Search for or load optional capabilities. Values beginning `plugin/`, `tool/`, "
        + "`skill/`, or `method/` are capability IDs for the `ids` argument, never callable "
        + "function names. When an exact ID is listed or returned, pass it in `ids`; use "
        + "`query` only when no exact available ID fits."

    let agentId: UUID?

    init(agentId: UUID? = nil) {
        self.agentId = agentId
    }

    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "query": .object([
                "type": .string("string"),
                "description": .string(
                    "What optional capability is needed; use only when no exact capability ID is available"
                ),
            ]),
            "ids": .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "description": .string(
                    "Exact capability IDs from the enabled list or an earlier search; IDs are values, not function names"
                ),
            ]),
            // The enabled-list pagination the bare-call result advertises
            // (`Next page: {"list": "enabled", "page": 2}`). Without these two
            // properties that hint taught an INVALID call: the strict
            // `additionalProperties: false` preflight rejected the harness's
            // own suggested continuation, so an agent with >40 enabled
            // capability lines could never see page 2.
            "list": .object([
                "type": .string("string"),
                "enum": .array([.string("enabled")]),
                "description": .string(
                    "Pass \"enabled\" to list this agent's enabled capability IDs (paginated)."
                ),
            ]),
            "page": .object([
                "type": .string("integer"),
                "description": .string("Page of the enabled list (default 1)."),
            ]),
        ]),
    ])

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        if let ids = Self.recoveredIds(from: args), !ids.isEmpty {
            let data = try JSONSerialization.data(withJSONObject: ["ids": ids])
            let result = try await CapabilitiesLoadTool().execute(
                argumentsJSON: String(decoding: data, as: UTF8.self)
            )
            return relabel(Self.normalizeLegacyNames(result))
        }
        if let query = args["query"] as? String,
            !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            let data = try JSONSerialization.data(withJSONObject: ["query": query])
            let result = try await CapabilitiesDiscoverTool(agentId: agentId).execute(
                argumentsJSON: String(decoding: data, as: UTF8.self)
            )
            return relabel(Self.normalizeLegacyNames(result))
        }
        // A bare `capabilities` call ({} — no ids, no query) is the natural
        // "what do I have?" probe, and answering it with invalid_args made a
        // dead loop: Raptor was observed re-issuing the identical rejected
        // call until the turn collapsed into verbatim repetition. Answer the
        // question instead — the enabled list is read-only, and it hands the
        // model the exact ids its NEXT call needs, which is what actually
        // breaks the loop. `list`/`page` is that result's own advertised
        // continuation, so it lands here too (a bare call IS page 1).
        //
        // Agent resolution: the registered instance has `agentId == nil`, and
        // falling straight through to `activeAgent` listed the WRONG agent's
        // capabilities for delegated/background/multi-window runs. Prefer the
        // TaskLocal that names the agent actually executing this call — the
        // same resolution the query path already gets via
        // `CapabilitiesDiscoverTool`.
        let page = (args["page"] as? Int) ?? Int(args["page"] as? String ?? "") ?? 1
        return relabel(
            Self.normalizeLegacyNames(
                await CapabilitiesDiscoverTool.listEnabledCapabilities(
                    page: max(page, 1),
                    agentId: agentId ?? ChatExecutionContext.currentAgentId,
                    tool: name)
            )
        )
    }

    /// Accept the schema's `ids` array plus the argument shapes models
    /// actually emit for it — the same local-recovery class the discovery
    /// tool applies to `query`/`queries`:
    /// - `ids` as a bare string (a single id, or a stringified JSON array)
    /// - the singular `id` spelling, string or array
    /// Returns nil when no id-shaped argument is present at all.
    static func recoveredIds(from args: [String: Any]) -> [String]? {
        func parse(_ value: Any?) -> [String]? {
            if let array = value as? [String] {
                let trimmed = array
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                return trimmed.isEmpty ? nil : trimmed
            }
            if let string = value as? String {
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                if trimmed.hasPrefix("["),
                    let data = trimmed.data(using: .utf8),
                    let decoded = try? JSONSerialization.jsonObject(with: data) as? [String]
                {
                    return parse(decoded)
                }
                return [trimmed]
            }
            return nil
        }
        return parse(args["ids"]) ?? parse(args["id"])
    }

    /// Wrapped compatibility tools compose result and failure text using their
    /// own legacy names. Never teach those unpublished names back to a custom
    /// chat session using the unified gateway.
    private static func normalizeLegacyNames(_ result: String) -> String {
        result
            .replacingOccurrences(of: "capabilities_discover or capabilities_load", with: "capabilities")
            .replacingOccurrences(of: "capabilities_load", with: "capabilities")
            .replacingOccurrences(of: "capabilities_discover", with: "capabilities")
    }

    private func relabel(_ result: String) -> String {
        guard let data = result.data(using: .utf8),
            var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return result }
        object["tool"] = name
        guard let encoded = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        else { return result }
        return String(decoding: encoded, as: UTF8.self)
    }
}

// MARK: - capabilities_discover

final class CapabilitiesDiscoverTool: OsaurusTool, @unchecked Sendable {
    let name = "capabilities_discover"
    let description =
        "Find additional tools or skills the current schema does not include. "
        + "Use this to discover or confirm any capability, including whether a named tool exists in the enabled set. "
        + "Your current tool list is a fixed subset, not the full set. "
        + "Returns ranked IDs copied from the live capability index; pass only those exact returned IDs to `capabilities_load`. "
        + "Example: `{\"query\": \"convert csv to json\"}`. "
        + "To enumerate everything enabled instead of searching, pass "
        + "`{\"list\": \"enabled\"}` (paginated; add `\"page\": 2` for more)."

    let agentId: UUID?

    init(agentId: UUID? = nil) {
        self.agentId = agentId
    }

    // `additionalProperties` stays permissive (not `false`) so the central
    // preflight does not reject a legacy `queries` payload before
    // `requireQueries` can absorb it. `queries` is intentionally absent from
    // `properties` so small models only ever see the single `query` field.
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(true),
        "properties": .object([
            "query": .object([
                "type": .string("string"),
                "description": .string("Single search query describing what you need"),
            ]),
            "list": .object([
                "type": .string("string"),
                "enum": .array([.string("enabled")]),
                "description": .string(
                    "Exact listing mode: 'enabled' returns every enabled capability id, paginated. Omit to search."
                ),
            ]),
            "page": .object([
                "type": .string("integer"),
                "description": .string("1-based page for list mode (default 1)"),
            ]),
        ]),
    ])

    /// Cap on the number of distinct queries we'll fan out per call.
    /// Each query triggers one embedding pass + one BM25/FTS5 read,
    /// so a runaway model emitting `["a","b","c",…]` could otherwise
    /// fan out to N embed calls per turn. 8 covers every realistic
    /// "search for these aspects of my problem" use case while
    /// keeping the worst-case fan-out bounded.
    private static let maxQueries = 8

    /// Per-query topK passed down to `CapabilitySearch.search`. Kept
    /// at the historical (5,5,3) so a single-query call returns the
    /// same shaped result as before; the multi-query path lets the
    /// merged set grow naturally up to `maxQueries × topK` minus dedup.
    private static let perQueryTopK: (methods: Int, tools: Int, skills: Int) =
        (methods: 5, tools: 5, skills: 3)

    /// "Found N capability(ies)" is a top-k per query (methods 5, tools 5,
    /// skills 3), not the number that exist — a model reading it as a census
    /// ("there are 5 email tools") is wrong whenever a provider exposes more.
    /// Say so on the line the model reads.
    static func searchResultHeader(count: Int, queryCount: Int) -> String {
        let perQuery =
            "top \(perQueryTopK.tools) tools / \(perQueryTopK.methods) methods / \(perQueryTopK.skills) skills per query"
        let scope = queryCount > 1 ? "\(perQuery), \(queryCount) queries merged" : perQuery
        return "Found \(count) capability(ies) (\(scope) — not a full inventory; a narrower query, "
            + "or `list: \"enabled\"`, shows others):\n\n"
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        // Exact listing mode: `{"list": "enabled", "page": N}`. This is the
        // validated replacement path for the prompt manifest (plan: never
        // shrink/remove the manifest without an exact listing operation the
        // model can call instead). It reuses the manifest derivation, so the
        // listing can never disagree with what composition would render.
        if let rawList = args["list"] {
            guard let mode = rawList as? String, mode == "enabled" else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "Argument `list` only supports the value 'enabled'.",
                    field: "list",
                    expected: "'enabled'",
                    tool: name
                )
            }
            let page = max((args["page"] as? Int) ?? 1, 1)
            return await Self.listEnabledCapabilities(
                page: page,
                agentId: Self.resolveAgentContextId(explicit: agentId),
                tool: name
            )
        }

        let queriesReq = Self.requireQueries(args, tool: self)
        guard case .value(let rawQueries) = queriesReq else { return queriesReq.failureEnvelope ?? "" }

        // Normalise: trim, drop empties, dedupe case-insensitively (small
        // models routinely emit the same query in different casing or
        // with stray whitespace), and cap the fan-out. Keep first-seen
        // order so the no-match diagnostic mirrors what the model asked.
        var seen = Set<String>()
        let queries: [String] =
            rawQueries
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
            .prefix(Self.maxQueries)
            .map { $0 }

        guard !queries.isEmpty else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Argument `queries` must contain at least one non-empty search string.",
                field: "queries",
                expected: "non-empty array of search query strings",
                tool: name
            )
        }

        let agentContextId = Self.resolveAgentContextId(explicit: agentId)
        let isDefaultAgent = agentContextId == Agent.defaultId
        let baseAllowedToolNames = await Self.allowedToolNames(for: agentContextId)
        // Skills are ranked only among the ones this agent may use, so a
        // limited agent never sees (or wastes a slot on) a skill it cannot load.
        let allowedSkillIds = await MainActor.run { SkillScope.allowedSkillIds(for: agentContextId) }

        // Phase C scoping:
        //   * Default agent: results restricted to the configure writes
        //     so search returns ONLY `osaurus_*_<verb>` candidates. The
        //     default agent has no business loading sandbox/MCP/plugin
        //     tools — its job is configuration.
        //   * Other agents: the configure write set is masked out so a
        //     stray ranking can't surface them.
        // `ToolRegistry.configure*ToolNames` read the `@MainActor`
        // `ConfigurationDomainRegistry`; snapshot once so the search
        // loop below stays off the main actor.
        // The call tools are found only where they could be loaded.
        // `add_skill` is found only by an agent with the Skills ability.
        let (configureWrites, configureAll, globallyEnabled, builtIns) = await MainActor.run {
            (
                ToolRegistry.configureWriteToolNames,
                ToolRegistry.configureToolNames.union(
                    AgentCallPolicy.shared.offersTools(to: ChatExecutionContext.currentAgentId)
                        ? [] : SyncAgentCalls.toolNames
                ).union(SkillScope.skillsEnabled(for: agentContextId) ? [] : [SkillAddTool.toolName]),
                Set(ToolRegistry.shared.listTools().filter(\.enabled).map(\.name)),
                ToolRegistry.shared.builtInToolNames
            )
        }
        let effectiveAllowedToolNames: Set<String>?
        if isDefaultAgent {
            effectiveAllowedToolNames = configureWrites
        } else if let base = baseAllowedToolNames {
            // The per-agent grant is documented as scoping DYNAMIC tools
            // ("must not return a dynamic tool the agent has not been
            // granted") but was applied to every indexed hit. Built-ins can
            // never be IN the grant — the seed/picker only handle dynamic
            // tools — so seeded agents could not discover any indexed
            // built-in at all. Exempt built-ins from the mask; configure
            // tools stay masked (subtracted after the union), and
            // authoritatively-gated built-ins never enter the index in the
            // first place, so nothing withheld is revealed.
            effectiveAllowedToolNames = base.union(builtIns).subtracting(configureAll)
        } else {
            // A nil grant means legacy global-enabled discovery, not permission
            // to cross the Default-agent-only configuration boundary. Materialize
            // that global set so configure tools remain masked for unseeded
            // custom agents and direct calls without an agent context.
            effectiveAllowedToolNames = globallyEnabled.subtracting(configureAll)
        }

        // Run each query independently and merge by best score per item.
        // The previous implementation joined every query into one string
        // and ran a single search — `["weather API", "get current weather
        // data"]` became `"weather API get current weather data"`, which
        // tokenises as a longer, less precise sentence the embedder
        // doesn't recognise. The whole point of accepting an array is
        // "OR these searches", not "concatenate them".
        //
        // Default agent takes the tools-only fast path: methods and
        // skills are off-limits on that surface, so ranking them is
        // pure wasted embedder work.
        let perQueryResults: [CapabilitySearchResults] = await withTaskGroup(
            of: CapabilitySearchResults.self
        ) { group in
            for q in queries {
                group.addTask {
                    if isDefaultAgent {
                        return await CapabilitySearch.searchToolsOnly(
                            query: q,
                            topK: Self.perQueryTopK.tools,
                            allowedToolNames: effectiveAllowedToolNames
                        )
                    }
                    return await CapabilitySearch.search(
                        query: q,
                        topK: Self.perQueryTopK,
                        allowedToolNames: effectiveAllowedToolNames,
                        allowedSkillIds: allowedSkillIds
                    )
                }
            }
            var collected: [CapabilitySearchResults] = []
            collected.reserveCapacity(queries.count)
            for await r in group { collected.append(r) }
            return collected
        }

        var hits = Self.mergeHits(perQueryResults)
        let requestExposedToolNames = ChatExecutionContext.toolExecutionScope?.authorizedNames ?? []
        let requestSchemaNames = ChatExecutionContext.toolExecutionScope?.authorizedNames
        // Deferred code-workspace tools: matched by name or a fixed alias so
        // the runtime-managed ones (never indexed) and exact-name queries
        // are found, and listed first in a fixed order.
        let deferredMatches: [(name: String, description: String, availability: ToolAvailability)] =
            await MainActor.run {
                guard let requestSchemaNames else { return [] }
                return ToolRegistry.shared.workspaceDeferredLoadableNames(
                    agentId: agentContextId, exposed: requestSchemaNames
                )
                .filter { name in queries.contains { Self.queryMatchesDeferredTool($0, name: name) } }
                .map { name in
                    (
                        name,
                        ToolRegistry.shared.specs(forTools: [name]).first?.function.description ?? "",
                        ToolRegistry.shared.availability(
                            forTool: name,
                            agentAllowedNames: effectiveAllowedToolNames,
                            selectedPreflightNames: requestSchemaNames
                        )
                    )
                }
            }
        let deferredMatchNames = Set(deferredMatches.map(\.name))
        let suggestionsAllowed = await MainActor.run {
            SkillAddTool.suggestionsAllowed(agentId: agentContextId)
        }
        hits = CapabilitySearchResults(
            methods: hits.methods,
            tools: hits.tools.filter {
                !deferredMatchNames.contains($0.entry.id)
                    && (suggestionsAllowed || $0.entry.id != SkillAddTool.toolName)
            },
            skills: hits.skills
        )
        // Catalog skills the person could add, only when nothing installed
        // fits well.
        let bestSkillScore = hits.skills.map(\.searchScore).max() ?? 0
        let catalogSuggestions: [SkillCatalogEntry] =
            suggestionsAllowed && bestSkillScore < Self.weakSkillMatchScore
            ? await MainActor.run {
                SkillCatalogService.shared.suggestions(for: queries, limit: Self.catalogSuggestionLimit)
            }
            : []
        let toolAvailabilityByName: [String: ToolAvailability] = await MainActor.run {
            var result: [String: ToolAvailability] = [:]
            result.reserveCapacity(hits.tools.count)
            for hit in hits.tools {
                result[hit.entry.id] = ToolRegistry.shared.availability(
                    forTool: hit.entry.id,
                    agentAllowedNames: effectiveAllowedToolNames,
                    selectedPreflightNames: requestSchemaNames
                )
            }
            return result
        }

        if hits.isEmpty, deferredMatches.isEmpty, catalogSuggestions.isEmpty {
            let queryList = queries.map { "'\($0)'" }.joined(separator: ", ")
            var text = "No additional enabled capabilities found matching \(queryList)."
            var recovery: [String] = []
            if requestExposedToolNames.contains("file_read") {
                recovery.append(
                    "Use the callable `file_read`/`file_search` workspace tools for existing files and documents."
                )
            }
            if requestExposedToolNames.contains("shell_run") {
                recovery.append(
                    "Use callable `shell_run` for installed programs, network requests, and one-off code."
                )
            }
            if requestExposedToolNames.contains("sandbox_install") {
                recovery.append(
                    "Install an exact missing VM package with callable `sandbox_install`; package names are not capability IDs."
                )
            }
            if requestExposedToolNames.contains("sandbox_plugin_register") {
                recovery.append(
                    "If the solution is reusable, create its files and register it with callable `sandbox_plugin_register`."
                )
            }
            if !recovery.isEmpty {
                text +=
                    "\n\nThis search checks optional Osaurus capabilities only; it does not remove "
                    + "functions already in your schema or programs/libraries in the working environment. "
                    + recovery.joined(separator: " ")
            }
            if let diagnostic = await Self.exposureDiagnosticForNamedTools(
                queries: queries,
                allowedToolNames: effectiveAllowedToolNames,
                hiddenToolNames: isDefaultAgent ? [] : configureAll,
                selectedToolNames: requestSchemaNames
            ) {
                text += "\n\n\(diagnostic.textBlock)"
            }
            return ToolEnvelope.success(tool: name, text: text)
        }

        struct ScoredResult {
            let id: String
            let type: String
            let description: String
            let score: Double
            let extraLines: [String]
        }

        // Same naming as the prompt manifest: a display name, or the exact
        // qualified name when two skills in scope share one.
        let skillIdNames: [UUID: String] = await MainActor.run {
            SkillScope.capabilityNames(
                for: SkillManager.shared.skills.filter { allowedSkillIds?.contains($0.id) ?? true }
            )
        }

        let results: [ScoredResult] =
            (hits.methods.map {
                ScoredResult(
                    id: "method/\($0.method.id)",
                    type: "method",
                    description: "\($0.method.name): \($0.method.description)",
                    score: $0.score,
                    extraLines: ["tools_used: \($0.method.toolsUsed.joined(separator: ", "))"]
                )
            }
            + hits.tools.map {
                var extraLines = ["runtime: \($0.entry.runtime.rawValue)"]
                if requestExposedToolNames.contains($0.entry.id) {
                    extraLines.append(
                        "availability: already_loaded - exposed and callable in the current request"
                    )
                } else if let availability = toolAvailabilityByName[$0.entry.id] {
                    extraLines.append("availability: \(availability.compactSummary)")
                    if let groupName = availability.groupName {
                        extraLines.append("provider: \(groupName)")
                    }
                }
                return ScoredResult(
                    id: "tool/\($0.entry.id)",
                    type: "tool",
                    description: "\($0.entry.name): \($0.entry.description)",
                    score: Double($0.searchScore),
                    extraLines: extraLines
                )
            }
            + hits.skills.map {
                ScoredResult(
                    id: "skill/\(skillIdNames[$0.skill.id] ?? $0.skill.name)",
                    type: "skill",
                    description: "\($0.skill.name): \($0.skill.description)",
                    score: Double($0.searchScore),
                    extraLines: Self.skillResultLines(for: $0.skill)
                )
            }).sorted { $0.score > $1.score }
        let deferredResults = deferredMatches.map {
            ScoredResult(
                id: "tool/\($0.name)",
                type: "tool",
                description: "\($0.name): \($0.description)",
                score: 0,
                extraLines: [
                    "runtime: \($0.availability.runtime ?? "built-in")",
                    "availability: \($0.availability.compactSummary)",
                    "deferred in this code workspace; load it with this id",
                ]
            )
        }

        var output = Self.searchResultHeader(
            count: deferredResults.count + results.count, queryCount: queries.count)
        for r in deferredResults + results {
            output += "- **\(r.id)** [\(r.type)]\n"
            output += "  \(r.description)\n"
            for extra in r.extraLines {
                output += "  \(extra)\n"
            }
            output += "\n"
        }
        if !results.isEmpty || !deferredResults.isEmpty {
            output += "Use `capabilities_load` with the IDs to load them into this session."
        }
        if !catalogSuggestions.isEmpty {
            output += await Self.catalogSuggestionBlock(catalogSuggestions)
        }
        return ToolEnvelope.success(tool: name, text: output)
    }

    /// Installed skill score below which search also offers catalog skills.
    static let weakSkillMatchScore: Float = 0.5
    static let catalogSuggestionLimit = 2

    /// Not-installed catalog matches, with `add_skill` made callable so the
    /// agent can ask the person in its next step.
    static func catalogSuggestionBlock(_ entries: [SkillCatalogEntry]) async -> String {
        var lines = [
            "",
            "",
            "Not installed (from the skill catalog). To use one, call `\(SkillAddTool.toolName)` with its id; "
                + "the user approves before anything is added. Suggest one only if it clearly fits the request.",
        ]
        for entry in entries {
            var facts = ["by \(entry.publisher)"]
            if entry.runsCode { facts.append("runs code") }
            lines.append("- **\(entry.id)** [skill, not installed]")
            lines.append("  \(entry.name): \(entry.summary)")
            lines.append("  \(facts.joined(separator: ", "))")
        }
        let spec = await MainActor.run { ToolRegistry.shared.specs(forTools: [SkillAddTool.toolName]) }
        var loaded: [Tool] = []
        for tool in spec {
            if await CapabilityLoadBuffer.current.add(tool) == nil { loaded.append(tool) }
        }
        var output = lines.joined(separator: "\n") + "\n"
        if !loaded.isEmpty {
            output += "Auto-loaded tools (callable NOW by name): \(SkillAddTool.toolName)\n"
            output += CapabilitiesLoadTool.loadedSchemaBlocks(for: loaded)
        }
        return output
    }

    /// Extra lines for a skill search hit: where it came from and how many
    /// bundled files it has. Nothing for a plain skill, so the common case
    /// costs no tokens.
    static func skillResultLines(for skill: Skill) -> [String] {
        var parts: [String] = []
        if let repo = skill.originRepo { parts.append("from \(repo)") }
        if skill.totalFileCount > 0 {
            parts.append(skill.totalFileCount == 1 ? "1 bundled file" : "\(skill.totalFileCount) bundled files")
        }
        return parts.isEmpty ? [] : ["source: " + parts.joined(separator: ", ")]
    }

    /// Lines per `list: "enabled"` page. Sized so one page costs roughly
    /// what one search result set costs; the model pages rather than
    /// receiving one unbounded dump (that is exactly the manifest-bloat
    /// problem the listing mode exists to replace).
    static let enabledListPageSize = 40

    /// Exact, paginated listing of every enabled capability id for the
    /// current agent — grouped and ordered exactly like the prompt
    /// manifest (same derivation), so "the list" and "the prompt" can
    /// never disagree. Deterministic: same state → same pages.
    static func listEnabledCapabilities(
        page: Int,
        agentId: UUID?,
        tool: String
    ) async -> String {
        let (lines, catalogReachable): ([String], Bool) = await MainActor.run {
            let resolvedAgentId = agentId ?? AgentManager.shared.activeAgent.id
            let catalogReachable = SkillAddTool.suggestionsAllowed(agentId: resolvedAgentId)
            let groups = SystemPromptComposer.deriveEnabledManifest(agentId: resolvedAgentId)
            var out: [String] = []
            for group in groups {
                if !group.groupId.isEmpty {
                    out.append("plugin/\(group.groupId) — \(group.pluginDisplay)")
                } else if !group.pluginDisplay.isEmpty {
                    out.append("<\(group.pluginDisplay)>")
                }
                for skill in group.skills {
                    out.append("  skill/\(skill.name)" + Self.clippedDescription(skill.description))
                }
                for entry in group.tools {
                    out.append("  tool/\(entry.name)" + Self.clippedDescription(entry.description))
                }
            }
            // Request-local, so the prompt manifest (same derivation as the
            // groups above) is untouched.
            if let exposed = ChatExecutionContext.toolExecutionScope?.authorizedNames {
                let deferred = ToolRegistry.shared.workspaceDeferredLoadableNames(
                    agentId: resolvedAgentId, exposed: exposed)
                if !deferred.isEmpty {
                    out.append("<Deferred in this workspace>")
                    for name in deferred {
                        let description = ToolRegistry.shared.specs(forTools: [name]).first?.function.description
                        out.append("  tool/\(name)" + Self.clippedDescription(description ?? ""))
                    }
                }
            }
            return (out, catalogReachable)
        }
        let catalogHint = "This list is installed only; a `query` search also shows catalog skills you can add."
        guard !lines.isEmpty else {
            return ToolEnvelope.success(
                tool: tool,
                text: "No capabilities are enabled for this agent." + (catalogReachable ? " " + catalogHint : "")
            )
        }
        let pageCount = (lines.count + enabledListPageSize - 1) / enabledListPageSize
        guard page <= pageCount else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Page \(page) is out of range — the enabled list has \(pageCount) page(s).",
                field: "page",
                expected: "integer between 1 and \(pageCount)",
                tool: tool
            )
        }
        let start = (page - 1) * enabledListPageSize
        let slice = lines[start ..< min(start + enabledListPageSize, lines.count)]
        var text = "Enabled capabilities (page \(page) of \(pageCount), \(lines.count) entries total):\n\n"
        text += slice.joined(separator: "\n")
        text += "\n\nLoad any id with `capabilities_load`."
        if page < pageCount {
            text += " Next page: `{\"list\": \"enabled\", \"page\": \(page + 1)}`."
        }
        if catalogReachable {
            text += " " + catalogHint
        }
        return ToolEnvelope.success(tool: tool, text: text)
    }

    /// Fixed query words that find each deferred code-workspace tool.
    static let deferredToolAliases: [String: Set<String>] = [
        "web_search": ["web", "search", "internet"],
        "share_artifact": ["share", "artifact", "artifacts"],
        "file_undo": ["undo", "revert"],
        "file_operation_history": ["history", "changes"],
        "file_copy": ["copy", "duplicate"],
    ]

    /// True when `query` names `name` or contains one of its fixed aliases
    /// (whole words; `send file` also finds `share_artifact`).
    static func queryMatchesDeferredTool(_ query: String, name: String) -> Bool {
        let lowered = query.lowercased()
        if lowered.contains(name) { return true }
        let words = Set(lowered.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        if name == "share_artifact", words.contains("send"), words.contains("file") { return true }
        return !(deferredToolAliases[name] ?? []).isDisjoint(with: words)
    }

    /// One-line description suffix for a listing entry, clipped so a
    /// verbose plugin description can't blow up a page.
    private static func clippedDescription(_ raw: String) -> String {
        let trimmed =
            raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return " — " + (trimmed.count > 100 ? String(trimmed.prefix(97)) + "…" : trimmed)
    }

    /// Resolve the agent context whose capability picker scopes runtime
    /// search. Only explicit tool instances and task-local chat execution
    /// contexts carry the user's current grant boundary; direct utility
    /// calls with neither value keep the historical global-enabled search.
    private static func resolveAgentContextId(explicit: UUID?) -> UUID? {
        explicit ?? ChatExecutionContext.currentAgentId
    }

    /// The no-match plugin-creator hint predates runtime allowlist
    /// scoping and was based on the active agent when no task-local
    /// context existed. Keep that behavior separate from search
    /// filtering so direct/no-context search results stay unscoped.
    private static func resolvePluginCreationAgentId(explicit: UUID?) async -> UUID {
        if let id = resolveAgentContextId(explicit: explicit) { return id }
        return await MainActor.run { AgentManager.shared.activeAgent.id }
    }

    /// The enabled-tool allowlist is nil for legacy/unseeded agents,
    /// which deliberately means "use the global enabled registry." A
    /// non-nil set is authoritative: `capabilities_discover` must not
    /// return a dynamic tool the current agent has not been granted.
    private static func allowedToolNames(for agentId: UUID?) async -> Set<String>? {
        guard let agentId else { return nil }
        return await MainActor.run {
            AgentManager.shared.effectiveEnabledToolNames(for: agentId).map(Set.init)
        }
    }

    /// When a search misses entirely, surface diagnostics only for tool-like
    /// names the request explicitly mentioned. This keeps normal semantic
    /// searches concise while making exact probes such as `tool/sandbox_exec`
    /// or `capabilities_discover` explain why they did not appear as hits.
    private static func exposureDiagnosticForNamedTools(
        queries: [String],
        allowedToolNames: Set<String>?,
        hiddenToolNames: Set<String> = [],
        selectedToolNames: Set<String>? = nil
    ) async -> ToolExposureDiagnostic? {
        let registeredNames = await MainActor.run {
            Set(ToolRegistry.shared.listTools().map(\.name))
        }
        let candidates = namedToolCandidates(
            in: queries,
            registeredToolNames: registeredNames
        ).filter { !hiddenToolNames.contains($0) }
        guard !candidates.isEmpty else { return nil }
        let diagnostic = await ToolIndexService.shared.exposureDiagnostic(
            forToolNames: candidates,
            agentAllowedNames: allowedToolNames,
            selectedPreflightNames: selectedToolNames
        )
        return diagnostic.rows.isEmpty ? nil : diagnostic
    }

    static func namedToolCandidates(
        in queries: [String],
        registeredToolNames: Set<String>
    ) -> [String] {
        var seen = Set<String>()
        var candidates: [String] = []
        let regex = try? NSRegularExpression(
            pattern: #"(?:tool/)?[A-Za-z0-9_-]{1,64}"#,
            options: []
        )

        for query in queries {
            let range = NSRange(query.startIndex ..< query.endIndex, in: query)
            let matches = regex?.matches(in: query, options: [], range: range) ?? []
            for match in matches {
                guard let swiftRange = Range(match.range, in: query) else { continue }
                let raw = String(query[swiftRange])
                let explicitTool = raw.hasPrefix("tool/")
                let candidate = explicitTool ? String(raw.dropFirst("tool/".count)) : raw
                let normalized =
                    registeredToolNames.contains(candidate)
                    ? candidate
                    : candidate.lowercased()
                guard
                    explicitTool
                        || registeredToolNames.contains(normalized)
                        || candidate.contains("_")
                        || candidate.contains("-")
                else { continue }
                if seen.insert(normalized).inserted {
                    candidates.append(normalized)
                }
            }
        }
        return candidates
    }

    /// Accept the template-safe singular `query` spelling plus older
    /// `queries` arrays. This recovery is local to the discovery tool so
    /// other array arguments keep the stricter validator behavior.
    private static func requireQueries(
        _ args: [String: Any],
        tool: CapabilitiesDiscoverTool
    ) -> ArgumentRequirement<[String]> {
        if args["queries"] != nil {
            if let stringified = args["queries"] as? String {
                let parsed = parseStringifiedQueries(stringified)
                if !parsed.isEmpty {
                    return .value(parsed)
                }
            }

            let req = tool.requireStringArray(
                args,
                "queries",
                expected: "non-empty array of search query strings",
                tool: tool.name
            )
            if case .value(let queries) = req, !queries.isEmpty {
                return .value(queries)
            }
            if args["query"] == nil { return req }
        }

        guard args["query"] != nil else {
            return .failure(
                ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message:
                        "Missing required argument `query` (search string). Legacy `queries` arrays are still accepted.",
                    field: "query",
                    expected: "single search query string",
                    tool: tool.name
                )
            )
        }

        let req = tool.requireString(
            args,
            "query",
            expected: "single search query string",
            tool: tool.name
        )
        guard case .value(let query) = req else {
            return .failure(req.failureEnvelope ?? "")
        }
        return .value([query])
    }

    private static func parseStringifiedQueries(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let normalized = trimmed.replacingOccurrences(of: #"<|"|>"#, with: #"""#)
        if let data = normalized.data(using: .utf8),
            let array = try? JSONSerialization.jsonObject(with: data) as? [String]
        {
            return array
        }

        let body: String
        if normalized.hasPrefix("[") && normalized.hasSuffix("]") {
            body = String(normalized.dropFirst().dropLast())
        } else {
            body = normalized
        }

        return
            body
            .split(separator: ",")
            .map {
                String($0)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
            .filter { !$0.isEmpty }
    }

    // MARK: - Merge

    /// Merge per-query `CapabilitySearchResults` into a single set,
    /// keeping the entry with the highest `searchScore` per (type, id).
    /// `searchScore` is the embedding similarity in every lane and is
    /// directly comparable across queries (same embedder, same vector
    /// space). Methods carry an extra `score: Double` used downstream
    /// for cross-type ranking; that field follows the kept entry, so
    /// the existing display sort remains stable.
    ///
    /// Each lane is independently sorted by `searchScore` desc so the
    /// caller's cross-type ranker sees inputs in best-first order even
    /// before its own sort runs.
    private static func mergeHits(
        _ results: [CapabilitySearchResults]
    ) -> CapabilitySearchResults {
        var methodsById: [String: MethodSearchResult] = [:]
        var toolsById: [String: ToolSearchResult] = [:]
        var skillsByName: [String: SkillSearchResult] = [:]

        for r in results {
            for m in r.methods {
                if let existing = methodsById[m.method.id], existing.searchScore >= m.searchScore {
                    continue
                }
                methodsById[m.method.id] = m
            }
            for t in r.tools {
                if let existing = toolsById[t.entry.id], existing.searchScore >= t.searchScore {
                    continue
                }
                toolsById[t.entry.id] = t
            }
            for s in r.skills {
                if let existing = skillsByName[s.skill.name], existing.searchScore >= s.searchScore {
                    continue
                }
                skillsByName[s.skill.name] = s
            }
        }

        return CapabilitySearchResults(
            methods: methodsById.values.sorted { $0.searchScore > $1.searchScore },
            tools: toolsById.values.sorted { $0.searchScore > $1.searchScore },
            skills: skillsByName.values.sorted { $0.searchScore > $1.searchScore }
        )
    }
}

// MARK: - capabilities_load

final class CapabilitiesLoadTool: OsaurusTool, @unchecked Sendable {
    /// Characters of reference text a skill load inlines. Skill loads ride
    /// in tool results that persist in conversation history, so references
    /// past this are listed as `file/` ids the model loads when it needs
    /// them.
    static let skillReferenceBudget = SkillManager.inlineReferenceBudget

    /// The compacted budget under the `compactLoadedResults` experiment
    /// axis. Eval-only: production always uses `skillReferenceBudget`.
    static let compactSkillReferenceBudget = 2_000

    /// Characters of one skill file returned by a `file/` load.
    static let skillFileCharacterCap = 24_000

    /// Effective budget for this load: the experiment axis (nil in
    /// production) can compact loaded skill references so the harness can
    /// price "loaded result compaction" in cumulative-token terms.
    static var effectiveSkillReferenceBudget: Int {
        PromptComposerExperimentScope.current?.compactLoadedResults == true
            ? compactSkillReferenceBudget : skillReferenceBudget
    }

    /// Character budget for the schemas a group load appends to its tool
    /// result (~1.5k tokens). `enabledManifestToolCap` bounds how MANY tools a
    /// group may load, but a group well under that count can still carry
    /// enormous schemas — a 9-tool plugin whose skill document already spends
    /// ~2.2k tokens leaves the continuation almost nothing to generate into,
    /// and the model answers with empty turn after empty turn until the agent
    /// loop gives up ("returned empty output after tool execution").
    ///
    /// Past the budget the schemas degrade a tier at a time rather than
    /// truncating mid-JSON: full → compact skeleton → names and one-line
    /// descriptions. Every tier keeps the tools callable, because registry
    /// dispatch is by name and the model can pull any single tool's full
    /// schema back with `capabilities_load`.
    static let loadedSchemaBudget = 6_000

    /// File tools whose code-only workspace schema omits document arguments.
    static let documentSchemaToolNames: Set<String> = ["file_read", "file_write", "file_edit", "file_search"]

    let name = "capabilities_load"
    let description =
        "Load capabilities into the current session by ID. IDs come from the Enabled capabilities list "
        + "or from `capabilities_discover` results — do not invent IDs. After loading, the named tools are "
        + "callable for the rest of the session; a named skill's instructions are returned in this tool's "
        + "result for you to follow. A `plugin/<id>` id loads that plugin's whole tool group (and any "
        + "governing skill) in one call. Do not call this tool unless the user request needs a capability "
        + "whose exact ID was present in the live list or returned by discovery."

    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "ids": .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "description": .string(
                    "Exact IDs copied from the Enabled capabilities list or capabilities_discover results"
                ),
            ])
        ]),
        "required": .array([.string("ids")]),
    ])

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        // Same id-shape recovery as the unified `capabilities` tool, and the
        // same loop-breaker: a call with no id-shaped argument at all gets
        // the enabled list (the ids its next call needs) instead of a bare
        // rejection it will re-issue verbatim.
        guard let ids = CapabilitiesTool.recoveredIds(from: args) else {
            return await CapabilitiesDiscoverTool.listEnabledCapabilities(
                page: 1, agentId: nil, tool: name)
        }

        var sections: [String] = []
        var failures: [LoadFailure] = []

        // Bare-name rescue: `{"ids": ["Exa_search"]}` is the single most
        // natural way to ask for a tool the model just saw named, and it
        // used to be a hard invalid_args. The registry already rescues the
        // REVERSE shape (a `tool/`-prefixed FUNCTION call); mirror it here —
        // a bare id that matches a registered dynamic tool resolves to
        // `tool/<name>`. Unmatched bare ids keep the format error (guessing
        // a prefix for an unknown name would just move the failure
        // downstream with a worse message). Snapshot the membership once,
        // off the loop, to keep the loop off the main actor.
        let bareIds = ids.filter { $0.firstIndex(of: "/") == nil }
        let rescuableBareIds: Set<String> =
            bareIds.isEmpty
            ? []
            : await MainActor.run {
                Set(bareIds.filter { ToolRegistry.shared.isDynamicRegisteredTool(named: $0) })
            }

        for rawId in ids {
            let id = rescuableBareIds.contains(rawId) ? "tool/\(rawId)" : rawId
            guard let slashIdx = id.firstIndex(of: "/") else {
                failures.append(
                    LoadFailure(
                        kind: .invalidArgs,
                        message:
                            "Invalid ID format '\(id)' — expected `<type>/<id>` "
                            + "copied exactly from the Enabled capabilities list or `capabilities_discover`.",
                        field: "ids"
                    )
                )
                continue
            }

            let typePrefix = String(id[id.startIndex ..< slashIdx])
            let rawId = String(id[id.index(after: slashIdx)...])

            let outcome: LoadOutcome
            switch typePrefix {
            case "method":
                outcome = await loadMethod(rawId)
            case "tool":
                outcome = await loadTool(rawId)
            case "skill":
                outcome = await loadSkill(rawId)
            case "plugin":
                outcome = await loadPlugin(rawId)
            case "file":
                outcome = await loadSkillFile(rawId)
            default:
                outcome = .failure(
                    LoadFailure(
                        kind: .invalidArgs,
                        message:
                            "Unknown type '\(typePrefix)' in ID '\(id)' "
                            + "(expected `tool`, `skill`, `file`, `plugin`, or `method`)."
                    )
                )
            }
            switch outcome {
            case .success(let text): sections.append(text)
            case .failure(let failure): failures.append(failure)
            }
        }

        // Hard failure contract: when NOTHING loaded, return a real
        // failure envelope — "Error: …" prose inside a success envelope
        // taught small models to treat misses as wins.
        if sections.isEmpty, let first = failures.first {
            let combined = failures.map(\.message).joined(separator: "\n")
            // A bad/unknown capability id is deterministic: capability ids are
            // a closed vocabulary, so re-issuing the identical call cannot
            // succeed. Mark those (and policy refusals) non-retryable — only a
            // genuine runtime error is worth retrying as-is. This also keeps
            // the flag consistent with the deterministic-error replay guard.
            let deterministicKinds: Set<ToolEnvelope.Kind> = [.rejected, .invalidArgs, .notFound]
            return ToolEnvelope.failure(
                kind: first.kind,
                message: combined,
                field: first.field ?? (first.kind == .invalidArgs ? "ids" : nil),
                expected: first.expected,
                tool: name,
                retryable: !deterministicKinds.contains(first.kind)
            )
        }

        let text = sections.isEmpty ? "No capabilities loaded." : sections.joined()
        let warnings = failures.map(\.message)
        return ToolEnvelope.success(
            tool: name,
            text: text,
            warnings: warnings.isEmpty ? nil : warnings
        )
    }

    /// Structured per-id failure: the `kind` drives the all-failed
    /// envelope's taxonomy, the message rides as a warning on partial
    /// success.
    private struct LoadFailure {
        let kind: ToolEnvelope.Kind
        let message: String
        var field: String? = nil
        var expected: String? = nil
    }

    private enum LoadOutcome {
        case success(String)
        case failure(LoadFailure)
    }

    // MARK: - Loaders

    private func loadMethod(_ methodId: String) async -> LoadOutcome {
        if ChatExecutionContext.currentAgentId == Agent.defaultId {
            return .failure(
                LoadFailure(
                    kind: .rejected,
                    message:
                        "Method loading is disabled for the configuration agent. "
                        + "Use `capabilities_discover` to find a configuration tool (osaurus_*_<verb>) "
                        + "and load it directly."
                )
            )
        }
        do {
            guard let method = try await MethodService.shared.load(id: methodId) else {
                return .failure(
                    LoadFailure(kind: .notFound, message: "Method '\(methodId)' not found.")
                )
            }

            let sessionId = ChatExecutionContext.currentSessionId
            try await MethodService.shared.reportOutcome(
                methodId: methodId,
                outcome: .loaded,
                agentId: sessionId
            )

            var output = "# Method: \(method.name)\n\n"
            output += "Description: \(method.description)\n"
            output += "Version: \(method.version) | Source: \(method.source.rawValue)\n"
            if !method.toolsUsed.isEmpty {
                output += "Tools: \(method.toolsUsed.joined(separator: ", "))\n"
            }
            output += "\n---\n\n"
            output += method.body
            output += "\n\n"

            if !method.toolsUsed.isEmpty {
                let allowedNames = await grantedToolNamesForCurrentAgent()
                let alreadyExposedNames =
                    ChatExecutionContext.toolExecutionScope?.authorizedNames ?? []
                let (loadableToolNames, blockedToolNames) = await MainActor.run {
                    () -> ([String], [String]) in
                    var allowed: [String] = []
                    var blocked: [String] = []
                    for name in method.toolsUsed {
                        let isBuiltIn = ToolRegistry.shared.builtInToolNames.contains(name)
                        if isBuiltIn {
                            // Built-ins carry their own agent/mode/readiness
                            // gates. A method may use one already exposed to the
                            // request, but loading a method must never activate a
                            // withheld built-in by name.
                            if !alreadyExposedNames.contains(name) {
                                blocked.append(name)
                            }
                        } else if allowedNames?.contains(name) ?? true {
                            allowed.append(name)
                        } else {
                            blocked.append(name)
                        }
                    }
                    return (allowed, blocked)
                }
                output += await bufferToolSpecs(named: loadableToolNames)
                if !blockedToolNames.isEmpty {
                    output += "Skipped tools not enabled for this agent: \(blockedToolNames.joined(separator: ", "))\n"
                }
            }

            if !method.skillsUsed.isEmpty {
                let skills: [(String, String)] = await MainActor.run {
                    let owner = ChatExecutionContext.currentAgentId.flatMap { AgentManager.shared.agent(for: $0) }
                    return method.skillsUsed.compactMap { name in
                        guard let skill = SkillManager.shared.skill(named: name, allowedBy: owner) else {
                            return nil
                        }
                        return (name, skill.instructions)
                    }
                }
                for (name, instructions) in skills {
                    output += "\n## Skill: \(name)\n"
                    output += instructions
                    output += "\n\n"
                }
            }

            return .success(output)
        } catch {
            return .failure(
                LoadFailure(
                    kind: .executionError,
                    message: "Error loading method '\(methodId)': \(error.localizedDescription)"
                )
            )
        }
    }

    private func loadTool(_ toolId: String) async -> LoadOutcome {
        let isDefaultAgent = ChatExecutionContext.currentAgentId == Agent.defaultId
        let configureWrites = await MainActor.run {
            ToolRegistry.configureWriteToolNames
        }
        // Phase C default-agent gate: limit `capabilities_load` to the
        // configure write tools. Everything else (sandbox, MCP, plugin
        // tools) is hard-stopped with a routing hint so the model
        // self-corrects without burning a turn.
        if isDefaultAgent {
            if !configureWrites.contains(toolId) {
                return .failure(
                    LoadFailure(
                        kind: .rejected,
                        message:
                            "Default agent can only load configuration write tools "
                            + "(`osaurus_*_<verb>`). Use `osaurus_inspect` or `osaurus_help` "
                            + "for reads; nothing else needs `capabilities_load`."
                    )
                )
            }
        }
        if ToolRegistry.readOnlyFolderBlockedToolNames.contains(toolId),
            ChatExecutionContext.currentFolderRoot != nil
        {
            let agentId = ChatExecutionContext.currentAgentId
            if await MainActor.run(body: { ToolRegistry.agentHasReadOnlyWorkingFolder(agentId) }) {
                return .failure(
                    LoadFailure(
                        kind: .rejected,
                        message: "Tool '\(toolId)' cannot be loaded: " + ToolRegistry.readOnlyFolderMessageSuffix
                    )
                )
            }
        }
        let allowedNames = await grantedToolNamesForCurrentAgent()
        let (availability, isEnabled, isBuiltIn, toolSpec, isWorkspaceTool) = await MainActor.run {
            (
                ToolRegistry.shared.availability(
                    forTool: toolId,
                    agentAllowedNames: allowedNames
                ),
                ToolRegistry.shared.isGlobalEnabled(toolId),
                ToolRegistry.shared.builtInToolNames.contains(toolId),
                ToolRegistry.shared.specs(forTools: [toolId]),
                ToolRegistry.coreWorkspaceToolNames.contains(toolId)
            )
        }
        // Workspace tools BEFORE any registration/built-in branching: they are
        // runtime-managed (never in `builtInToolNames`), so a nested check
        // under `isBuiltIn` was dead code, and depending on whether a folder
        // was ever mounted this process they'd otherwise hit "not registered",
        // "not enabled for this agent", or a false "loaded — callable NOW".
        // Keyed on the NAME and this request's exposure, never on registration
        // state. The refusal stands (the execution boundary does not move on a
        // model's say-so); it just names the one real next step, which is
        // user-facing.
        if isWorkspaceTool {
            if let issue = ChatExecutionContext.folderAccessIssue, ChatExecutionContext.currentFolderRoot == nil {
                return .failure(LoadFailure(kind: .unavailable, message: issue.message))
            }
            // The session store can still list workspace tools from a turn
            // whose folder was since cleared, so it is not consulted here.
            let exposedToThisRequest =
                ChatExecutionContext.toolExecutionScope?.permits(toolId)
                ?? (ChatExecutionContext.currentFolderRoot != nil)
            if exposedToThisRequest {
                // A code-only request carries compact file schemas without the
                // document arguments; an explicit load restores the full one.
                if ChatExecutionContext.toolExecutionScope?.codeOnlyWorkspace == true,
                    Self.documentSchemaToolNames.contains(toolId),
                    !(await wasLoadedEarlierInSession(toolId)),
                    let spec = toolSpec.first
                {
                    if let diagnostic = await CapabilityLoadBuffer.current.add(spec) {
                        return .failure(
                            LoadFailure(
                                kind: diagnostic.kind,
                                message: diagnostic.message,
                                field: diagnostic.field,
                                expected: diagnostic.expected
                            )
                        )
                    }
                    return .success(
                        "Tool '\(toolId)' loaded with its full document schema (PDF, Word, PowerPoint, "
                            + "Excel) — callable NOW by name.\n"
                            + Self.loadedSchemaBlock(for: spec)
                    )
                }
                return .success("Tool '\(toolId)' is already loaded and callable — no action needed.\n")
            }
            let agentId = ChatExecutionContext.currentAgentId
            if let refusal = await MainActor.run(body: {
                ToolRegistry.sandboxNotReadyRefusal(tool: toolId, agentId: agentId)
            }) {
                return .failure(LoadFailure(kind: .rejected, message: refusal.message))
            }
            return .failure(
                LoadFailure(
                    kind: .rejected,
                    message:
                        "Tool '\(toolId)' is a workspace tool and cannot be loaded here — "
                        + "it activates only when a working folder is attached to this "
                        + "chat, and this chat has none (no folder was picked, or it was "
                        + "cleared). " + PromptWorkingFolderTool.attachFolderSteer
                        + " An attached folder also becomes the agent's Working Folder for "
                        + "future chats and background runs; enabling Autonomous execution is "
                        + "the other option. Deliver file content with share_artifact meanwhile."
                )
            )
        }
        guard !availability.reasonCodes.contains(.notRegistered) else {
            return .failure(
                LoadFailure(
                    kind: .notFound,
                    message:
                        "Tool '\(toolId)' not found or not registered. availability: \(availability.compactSummary)"
                )
            )
        }
        // Checked before "already loaded": a device may have stopped ringing,
        // or the user turned calls off, since.
        if SyncAgentCalls.toolNames.contains(toolId), availability.reasonCodes.contains(.disabled) {
            return .failure(
                LoadFailure(
                    kind: .rejected,
                    message: "Tool '\(toolId)' is not available: phone calls are off for this agent, "
                        + "or no iPhone is set to ring."
                )
            )
        }
        // A loaded schema is not a permanent grant. Match dispatch before
        // claiming that a previously loaded dynamic tool is still callable.
        // Preserve first-load diagnostics and dedicated built-in policy below.
        if await isAlreadyLoadedInSession(toolId) {
            let dynamicallyGranted = await MainActor.run {
                ToolRegistry.shared.isDynamicToolGranted(
                    toolId, agentId: ChatExecutionContext.currentAgentId
                )
            }
            guard dynamicallyGranted else {
                return .failure(
                    LoadFailure(
                        kind: .rejected,
                        message: "Tool '\(toolId)' is not available in this conversation."
                    )
                )
            }
            // Never rebuffer an already-loaded schema.
            return .success("Tool '\(toolId)' is already loaded and callable — no action needed.\n")
        }
        // Built-ins are not dynamic capabilities. If the composer withheld one
        // because Browser/Computer/Spawn/Image, an ability flag,
        // execution mode, model readiness, or Tools is off, an exact guessed ID
        // must not activate it through the load buffer. Two intentional
        // exceptions: the Default agent's configure-write family, and the
        // `onDemandBuiltInToolNames` kept out of the baseline purely for
        // prompt-prefix stability (see that set for why).
        let isDeferredDefaultConfigureWrite =
            isDefaultAgent && configureWrites.contains(toolId)
        let (isWorkspaceDeferredBuiltIn, isWorkspaceDeferredHostFolder) = await MainActor.run {
            (
                ToolRegistry.shared.isWorkspaceDeferredLoadableBuiltIn(
                    toolId, agentId: ChatExecutionContext.currentAgentId
                ),
                ToolRegistry.shared.isWorkspaceDeferredLoadableHostFolderTool(
                    toolId, agentId: ChatExecutionContext.currentAgentId
                )
            )
        }
        if ToolRegistry.codeWorkspaceDeferredHostFolderToolNames.contains(toolId),
            !isWorkspaceDeferredHostFolder
        {
            return .failure(
                LoadFailure(
                    kind: .rejected,
                    message:
                        "Tool '\(toolId)' requires a writable working folder attached to this chat."
                )
            )
        }
        let isOnDemandBuiltIn =
            ToolRegistry.onDemandBuiltInToolNames.contains(toolId)
            || isWorkspaceDeferredBuiltIn
            || isWorkspaceDeferredHostFolder
        if let app = AppleApp.app(forTool: toolId) {
            // Never reachable when the app is on (the tool is already in the
            // baseline and returned "already loaded" above); this is the
            // off-agent path, worded for the calling agent.
            let refusal = ToolRegistry.appleAppOffRefusal(
                tool: toolId, app: app, agentId: ChatExecutionContext.currentAgentId)
            return .failure(LoadFailure(kind: refusal.kind, message: refusal.message))
        }
        if isBuiltIn, !isDeferredDefaultConfigureWrite, !isOnDemandBuiltIn {
            return .failure(
                LoadFailure(
                    kind: .rejected,
                    message:
                        "Tool '\(toolId)' is a gated built-in and cannot be enabled with "
                        + "capabilities_load. Enable its owning agent or execution setting first."
                )
            )
        }
        guard isBuiltIn || isWorkspaceDeferredHostFolder || (allowedNames?.contains(toolId) ?? true) else {
            return .failure(
                LoadFailure(
                    kind: .rejected,
                    message:
                        "Tool '\(toolId)' is not enabled for this agent. availability: \(availability.compactSummary)"
                )
            )
        }
        guard !availability.reasonCodes.contains(.disabled) else {
            return .failure(
                LoadFailure(
                    kind: .rejected,
                    message:
                        "Tool '\(toolId)' is disabled. availability: \(availability.compactSummary)"
                )
            )
        }
        // Built-in and runtime-managed host-folder tools are always enabled
        // when registered, so skip the dynamic enabled check.
        guard isEnabled || isBuiltIn || isWorkspaceDeferredHostFolder else {
            return .failure(
                LoadFailure(
                    kind: .rejected,
                    message:
                        "Tool '\(toolId)' is disabled. availability: \(availability.compactSummary)"
                )
            )
        }
        guard let spec = toolSpec.first else {
            return .failure(
                LoadFailure(
                    kind: .notFound,
                    message:
                        "Tool '\(toolId)' not found or not registered. availability: \(availability.compactSummary)"
                )
            )
        }
        if let diagnostic = await CapabilityLoadBuffer.current.add(spec) {
            return .failure(
                LoadFailure(
                    kind: diagnostic.kind,
                    message: diagnostic.message,
                    field: diagnostic.field,
                    expected: diagnostic.expected
                )
            )
        }
        // Paired-web invariant: `web_search` and `search_and_extract` are two
        // halves of one pipeline; loading either in a workspace where they were
        // deferred also exposes its companion so discovery → retrieval works in
        // a single load step.
        var companionBlock = ""
        let companionId: String? =
            toolId == "web_search" ? "search_and_extract"
            : (toolId == "search_and_extract"
                ? "web_search"
                // An arranged call is made with `call_user`.
                : (toolId == ArrangeCallbackTool.toolName ? CallUserTool.toolName : nil))
        if let companionId,
            await MainActor.run(body: {
                SyncAgentCalls.toolNames.contains(companionId)
                    || ToolRegistry.shared.isWorkspaceDeferredLoadableBuiltIn(
                        companionId,
                        agentId: ChatExecutionContext.currentAgentId
                    )
            }),
            !(await isAlreadyLoadedInSession(companionId)),
            let companionSpec = await MainActor.run(body: {
                ToolRegistry.shared.specs(forTools: [companionId]).first
            }),
            await CapabilityLoadBuffer.current.add(companionSpec) == nil
        {
            companionBlock =
                "\nAlso loaded paired tool '\(companionId)' — callable NOW by name.\n"
                + Self.loadedSchemaBlock(for: companionSpec)
        }
        return .success(
            "Tool '\(toolId)' loaded — callable NOW by name; do not call "
                + "capabilities_discover or capabilities_load for it again.\n"
                + Self.loadedSchemaBlock(for: spec)
                + companionBlock
        )
    }

    /// Render a freshly loaded tool's callable schema for inclusion in the
    /// `capabilities_load` result — i.e. the conversation *suffix*. Delivering
    /// the schema here (append-only) instead of rewriting the frozen `<tools>`
    /// prefix mid-run is what keeps the paged-KV prefix byte-stable while still
    /// giving the model same-turn visibility: it reads the schema from this
    /// result and calls the tool by name (registry dispatch is name-based, so
    /// the tool is callable even though it is not yet in the rendered `<tools>`
    /// block). The loaded tool folds into `<tools>` on the next user turn via
    /// `frozenAlwaysLoadedNames`.
    ///
    /// The default (configuration) agent only ever loads configure-write tools;
    /// it gets the compact bootstrap skeleton (enums + field names + required
    /// kept, prose dropped) so the suffix stays as lean as its turn-1 baseline.
    /// Every other agent gets the full schema so dynamically loaded
    /// plugin/MCP/sandbox tools call correctly on the first attempt.
    static func loadedSchemaBlock(for spec: Tool, forceCompact: Bool = false) -> String {
        // `compactLoadedResults` (eval-only, nil in production) extends the
        // default agent's skeleton-schema behavior to every agent so the
        // harness can price compacted load results.
        let compact =
            forceCompact
            || ChatExecutionContext.currentAgentId == Agent.defaultId
            || PromptComposerExperimentScope.current?.compactLoadedResults == true
        let rendered = compact ? SystemPromptComposer.compactBootstrapSpec(spec) : spec
        var dict = rendered.toTokenizerToolSpec()
        dict.removeValue(forKey: ToolWirePropertyOrder.localTemplateSidecarKey)
        guard JSONSerialization.isValidJSONObject(dict),
            let rawData = try? JSONSerialization.data(withJSONObject: dict, options: .osaurusCanonical)
        else { return "" }
        let orderedData = ToolWirePropertyOrder.apply(to: rawData)
        guard let json = String(data: orderedData, encoding: .utf8) else { return "" }
        return "Schema for `\(spec.function.name)`:\n\(json)\n"
    }

    /// Render the schemas for a whole group load under `loadedSchemaBudget`.
    ///
    /// Degrades by tier, never by truncation — a schema cut mid-JSON is worse
    /// than no schema, because the model tries to call the fragment. Tiers are
    /// all-or-nothing so the result does not depend on registry iteration
    /// order: whichever tier fits, every tool in the group is rendered the
    /// same way.
    static func loadedSchemaBlocks(for specs: [Tool]) -> String {
        guard !specs.isEmpty else { return "" }

        let full = specs.map { loadedSchemaBlock(for: $0) }.joined()
        if full.count <= loadedSchemaBudget { return full }

        let compact = specs.map { loadedSchemaBlock(for: $0, forceCompact: true) }.joined()
        if compact.count <= loadedSchemaBudget {
            return compact
                + "Schemas above are abbreviated (parameter names and types, prose dropped). "
                + "Call `capabilities_load` with a single tool id for its full schema.\n"
        }

        // Even the skeletons overflow: name + one line each is enough for the
        // model to pick a tool, and it can pull the full schema on demand.
        var lines = ""
        for spec in specs {
            let summary = spec.function.description.map { desc -> String in
                let firstLine = desc.split(
                    whereSeparator: \.isNewline
                ).first.map(String.init) ?? desc
                return firstLine.count > 160
                    ? String(firstLine.prefix(160)) + "…" : firstLine
            }
            lines += "- `\(spec.function.name)`\(summary.map { ": \($0)" } ?? "")\n"
        }
        return "Loaded tools (schemas omitted — this group's schemas exceed the result budget):\n"
            + lines
            + "Call `capabilities_load` with a single tool id to get that tool's full schema "
            + "before calling it.\n"
    }

    /// True when the current session's tool state already carries this
    /// tool (first-turn always-loaded snapshot or a prior mid-session
    /// load). Without a session in context we can't know — return false
    /// and let the buffer path run (harmless, just redundant).
    /// True when an earlier `capabilities` load in this session already
    /// recorded `toolId`, as opposed to the baseline merely exposing it.
    private func wasLoadedEarlierInSession(_ toolId: String) async -> Bool {
        guard let sessionId = ChatExecutionContext.currentSessionId, !sessionId.isEmpty,
            let state = await SessionToolStateStore.shared.get(sessionId)
        else { return false }
        return state.loadedToolNames.contains(toolId)
    }

    private func isAlreadyLoadedInSession(_ toolId: String) async -> Bool {
        if ChatExecutionContext.toolExecutionScope?.permits(toolId) == true { return true }
        guard let sessionId = ChatExecutionContext.currentSessionId, !sessionId.isEmpty,
            let state = await SessionToolStateStore.shared.get(sessionId)
        else { return false }
        if state.loadedToolNames.contains(toolId) { return true }
        return state.initialAlwaysLoadedNames?.contains(toolId) ?? false
    }

    /// Nil means this agent has not been seeded by the capability picker
    /// yet, so the historical global-enabled behavior remains in force.
    /// A concrete set is the user's grant boundary and is enforced even
    /// if the model invents a `tool/<name>` ID instead of receiving it
    /// from `capabilities_discover`.
    private func grantedToolNamesForCurrentAgent() async -> Set<String>? {
        let id: UUID
        if let contextId = ChatExecutionContext.currentAgentId {
            id = contextId
        } else {
            id = await MainActor.run { AgentManager.shared.activeAgent.id }
        }
        return await MainActor.run {
            AgentManager.shared.effectiveEnabledToolNames(for: id).map(Set.init)
        }
    }

    /// Buffer the named tools' specs into the session load buffer so they
    /// become callable after the next drain. Returns the `Auto-loaded tools`
    /// summary line, or an empty string when there is nothing to load. Shared
    /// by the method `toolsUsed` cascade and the skill tool-group auto-load.
    private func bufferToolSpecs(named names: [String]) async -> String {
        guard !names.isEmpty else { return "" }
        let specs = await MainActor.run { ToolRegistry.shared.specs(forTools: names) }
        var loadedNames: [String] = []
        var loadedSpecs: [Tool] = []
        var skippedLines: [String] = []
        for spec in specs {
            if let diagnostic = await CapabilityLoadBuffer.current.add(spec) {
                skippedLines.append("Skipped tool '\(diagnostic.toolName)': \(diagnostic.message)")
            } else {
                loadedNames.append(spec.function.name)
                loadedSpecs.append(spec)
            }
        }
        var output = ""
        if !loadedNames.isEmpty {
            output += "Auto-loaded tools (callable NOW by name): \(loadedNames.joined(separator: ", "))\n"
            // Append the group's schemas so the model can call them this same
            // turn without a mid-run `<tools>` rewrite (KV-prefix stability),
            // bounded so a large plugin group cannot crowd out the
            // continuation's own output budget.
            output += Self.loadedSchemaBlocks(for: loadedSpecs)
        }
        if !skippedLines.isEmpty {
            output += skippedLines.joined(separator: "\n") + "\n"
        }
        return output
    }

    private func loadSkill(_ skillName: String) async -> LoadOutcome {
        if ChatExecutionContext.currentAgentId == Agent.defaultId {
            return .failure(
                LoadFailure(
                    kind: .rejected,
                    message:
                        "Skill loading is disabled for the configuration agent. "
                        + "Use `osaurus_help` for questions about Osaurus, or `capabilities_discover` "
                        + "to find a configuration tool (osaurus_*_<verb>) and load it directly."
                )
            )
        }
        // Resolve within the agent's scope first, so a same-named skill the
        // agent may not use never shadows the one it may.
        let (scoped, anyMatch, sameNamed) = await MainActor.run {
            () -> (Skill?, Skill?, [Skill]) in
            let owner = ChatExecutionContext.currentAgentId.flatMap { AgentManager.shared.agent(for: $0) }
            let scoped = SkillManager.shared.skill(named: skillName, allowedBy: owner)
            let peers = SkillManager.shared.skills(named: scoped?.name ?? skillName)
                .filter { owner?.allowsSkill($0) ?? true }
            return (scoped, SkillManager.shared.skill(named: skillName), peers)
        }
        guard let skill = scoped else {
            if let anyMatch {
                return .failure(
                    LoadFailure(
                        kind: .rejected,
                        message: "Skill '\(anyMatch.name)' is not enabled for this agent. "
                            + "Use only the skills listed in your capabilities."
                    )
                )
            }
            return .failure(
                LoadFailure(kind: .notFound, message: "Skill '\(skillName)' not found.")
            )
        }
        var output = "## Skill: \(skill.name)\n"
        if !skill.description.isEmpty {
            output += "*\(skill.description)*\n\n"
        }
        // Parity with `/skill-name`: instructions, small references inline,
        // and the rest listed as `file/` ids this tool loads.
        let idName = sameNamed.count > 1 ? skill.qualifiedName : skill.name
        output += await SkillManager.shared.buildFullInstructions(
            for: skill,
            referenceBudget: Self.effectiveSkillReferenceBudget,
            fileIds: .init(skillName: idName, loader: name)
        )
        output += "\n\n"
        if let needs = await needsNote(for: skill) {
            output += needs + "\n\n"
        }
        if sameNamed.count > 1 {
            let alternates =
                sameNamed
                .filter { $0.id != skill.id }
                .map { "`skill/\($0.qualifiedName)`" }
            output +=
                "Note: loaded `skill/\(skill.qualifiedName)`. \(alternates.count) other skill(s) share this name: "
                + alternates.joined(separator: ", ") + ". Load one of those ids if it fits better."
            output += "\n\n"
        }

        // Built-ins have no plugin tool group to cascade, so each package
        // names the gated tools it cannot work without (Data Visualizer's
        // `render_chart`).
        output += await bufferToolSpecs(named: skill.toolsLoadedWithSkill)

        // A plugin skill governs its sibling tools, so auto-load the plugin's
        // whole dynamic tool group (agent-scoped) instead of forcing a
        // separate `capabilities_load` per tool.
        if let pluginId = skill.pluginId, !pluginId.isEmpty {
            output += await bufferPluginGroup(pluginId: pluginId)
        }
        let agentId = ChatExecutionContext.currentAgentId
        await MainActor.run { SkillUsageStore.shared.record(skillId: skill.id, agentId: agentId) }
        return .success(output)
    }

    /// Tools that run a skill's scripts.
    static let scriptRunnerToolNames: Set<String> = ["sandbox_exec", "shell_run"]

    /// What `skill` expects that this agent lacks: declared tools that are
    /// off for it, and scripts with nothing to run them. Nil when nothing is
    /// missing or there is no request scope to judge by.
    private func needsNote(for skill: Skill) async -> String? {
        guard let exposed = ChatExecutionContext.toolExecutionScope?.authorizedNames else { return nil }
        let granted = await grantedToolNamesForCurrentAgent()
        let missingTools: [String] = await MainActor.run {
            (skill.allowedTools ?? []).compactMap { entry -> String? in
                let name = String(entry.prefix { $0 != "(" }).trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !exposed.contains(name) else { return nil }
                if ToolRegistry.shared.isDynamicRegisteredTool(named: name) {
                    return granted?.contains(name) ?? true ? nil : name
                }
                return ToolRegistry.shared.builtInToolNames.contains(name) ? name : nil
            }
        }
        let hasScripts = SkillStore.packageFiles(for: skill).contains {
            SkillCatalogIndexer.isScript($0.relativePath)
        }
        let canRunScripts = !exposed.isDisjoint(with: Self.scriptRunnerToolNames)

        var lines: [String] = []
        if !missingTools.isEmpty {
            lines.append(
                "- It expects \(missingTools.map { "`\($0)`" }.joined(separator: ", ")), "
                    + "which this agent does not have."
            )
        }
        if hasScripts, !canRunScripts {
            lines.append("- It ships scripts, but this agent has no sandbox or shell to run them.")
        }
        guard !lines.isEmpty else { return nil }
        return "## What this skill needs\n\n" + lines.joined(separator: "\n")
            + "\nDo what you can without these, and tell the user what is missing instead of pretending."
    }

    /// `file/<skill>/<path>`: one file from a skill's package, for skills
    /// this agent may use. `<skill>` is the name the skill was listed under
    /// (a qualified `origin/folder` name when two skills share a name).
    private func loadSkillFile(_ rawId: String) async -> LoadOutcome {
        if ChatExecutionContext.currentAgentId == Agent.defaultId {
            return .failure(
                LoadFailure(kind: .rejected, message: "Skill files are not available to the configuration agent.")
            )
        }
        let parts = rawId.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let resolved: (skill: Skill?, path: String, outOfScope: Skill?) = await MainActor.run {
            let owner = ChatExecutionContext.currentAgentId.flatMap { AgentManager.shared.agent(for: $0) }
            var outOfScope: Skill?
            for split in [2, 1] where parts.count > split {
                let name = parts[0 ..< split].joined(separator: "/")
                let path = parts[split...].joined(separator: "/")
                let candidates = SkillManager.shared.skills(named: name).filter {
                    split == 1 || $0.qualifiedName.lowercased() == name.lowercased()
                }
                if let match = candidates.first(where: { owner?.allowsSkill($0) ?? true }) {
                    let preferred = SkillManager.shared.skill(named: name, allowedBy: owner) ?? match
                    return (preferred, path, nil)
                }
                outOfScope = outOfScope ?? candidates.first
            }
            return (nil, "", outOfScope)
        }
        guard let skill = resolved.skill, !resolved.path.isEmpty else {
            if let other = resolved.outOfScope {
                return .failure(
                    LoadFailure(kind: .rejected, message: "Skill '\(other.name)' is not enabled for this agent.")
                )
            }
            return .failure(
                LoadFailure(
                    kind: .notFound,
                    message: "No skill file '\(rawId)'. Use a `file/<skill>/<path>` id listed when the skill loaded."
                )
            )
        }
        let data: Data
        do {
            data = try await SkillStore.readFile(from: skill, relativePath: resolved.path)
        } catch {
            return .failure(
                LoadFailure(
                    kind: .notFound,
                    message: "Skill '\(skill.name)' has no file '\(resolved.path)'. "
                        + "Load `skill/\(skill.name)` to see its files."
                )
            )
        }
        guard let text = String(data: data, encoding: .utf8) else {
            let path = SkillStore.skillDirectory(for: skill).appendingPathComponent(resolved.path).path
            return .success("## File: \(resolved.path) (skill \(skill.name))\n\nNot a text file. It is at `\(path)`.\n\n")
        }
        var body = text
        var note = ""
        if body.count > Self.skillFileCharacterCap {
            body = String(body.prefix(Self.skillFileCharacterCap))
            note = "\n*Showing the first \(Self.skillFileCharacterCap) of \(text.count) characters.*"
        }
        return .success("## File: \(resolved.path) (skill \(skill.name))\n\n```\n\(body)\n```\(note)\n\n")
    }

    /// Buffer every agent-allowed dynamic tool in `pluginId`'s group, capped
    /// at `enabledManifestToolCap`, and return the human-facing summary line.
    /// Sorted for a deterministic, KV-stable load order and a predictable cap
    /// boundary. Shared by the skill-governed auto-load (`skill/<name>`) and
    /// the `plugin/<id>` group loader.
    ///
    /// Size guard: a very large plugin would otherwise dump every sibling
    /// tool's schema into the live tool channel on a single load — context the
    /// model rarely needs all of, and needless `<tools>` bloat. Past the cap,
    /// the model can pull any remaining tool by id with `capabilities_load`.
    private func bufferPluginGroup(pluginId: String) async -> String {
        let allowedNames = await grantedToolNamesForCurrentAgent()
        let groupToolNames = await MainActor.run {
            ToolRegistry.shared.listDynamicTools()
                .filter { ToolRegistry.shared.groupName(for: $0.name) == pluginId }
                .map(\.name)
                .filter { allowedNames?.contains($0) ?? true }
        }
        .sorted()
        guard !groupToolNames.isEmpty else { return "" }

        let cap = SystemPromptTemplates.enabledManifestToolCap
        if groupToolNames.count > cap {
            let loaded = Array(groupToolNames.prefix(cap))
            let deferred = Array(groupToolNames.dropFirst(cap))
            var summary = await bufferToolSpecs(named: loaded)
            summary +=
                "\(groupToolNames.count) tools belong to this plugin; "
                + "auto-loaded the first \(cap). Load any of the remaining "
                + "\(deferred.count) by id with `capabilities_load` "
                + "(e.g. `tool/\(deferred.first ?? "")`).\n"
            return summary
        }
        return await bufferToolSpecs(named: groupToolNames)
    }

    /// Load a whole plugin tool group by its `plugin/<id>` manifest id. This
    /// is the compact-manifest entry point: the tiered manifest lists one
    /// `plugin/<id>` per plugin, and loading it pulls in the group's tools
    /// plus any governing skill's instructions in a single call.
    private func loadPlugin(_ rawId: String) async -> LoadOutcome {
        if ChatExecutionContext.currentAgentId == Agent.defaultId {
            return .failure(
                LoadFailure(
                    kind: .rejected,
                    message:
                        "Plugin loading is disabled for the configuration agent. "
                        + "Use `capabilities_discover` to find a configuration tool (osaurus_*_<verb>) "
                        + "and load it directly."
                )
            )
        }

        // Resolve the manifest id to a concrete tool-group id. The tiered
        // manifest emits the exact group id, so an exact match is the common
        // path; the case-insensitive and display-name fallbacks tolerate a
        // model that copies the friendly name instead.
        let resolved = await MainActor.run { () -> String? in
            let groupIds = Set(
                ToolRegistry.shared.listDynamicTools()
                    .compactMap { ToolRegistry.shared.groupName(for: $0.name) }
                    .filter { !$0.isEmpty }
            )
            if groupIds.contains(rawId) { return rawId }
            if let ci = groupIds.first(where: { $0.caseInsensitiveCompare(rawId) == .orderedSame }) {
                return ci
            }
            return groupIds.first { gid in
                guard let display = PluginManager.shared.loadedPlugin(for: gid)?.plugin.manifest.name
                else { return false }
                return display.caseInsensitiveCompare(rawId) == .orderedSame
            }
        }
        guard let pluginId = resolved else {
            return .failure(
                LoadFailure(
                    kind: .notFound,
                    message:
                        "Plugin '\(rawId)' not found. Use the `plugin/<id>` exactly as shown in "
                        + "the Enabled capabilities list, or call `capabilities_discover`."
                )
            )
        }

        // Governing skill(s) first — their instructions teach the tool
        // ordering a name-only manifest can't convey. Mirrors `loadSkill`.
        var output = ""
        let governingSkills = await MainActor.run {
            SkillManager.shared.skills.filter { $0.pluginId == pluginId }
        }
        for skill in governingSkills {
            output += "## Skill: \(skill.name)\n"
            if !skill.description.isEmpty {
                output += "*\(skill.description)*\n\n"
            }
            output += skill.instructions
            output += "\n\n"
        }

        output += await bufferPluginGroup(pluginId: pluginId)
        guard !output.isEmpty else {
            return .failure(
                LoadFailure(
                    kind: .notFound,
                    message: "Plugin '\(pluginId)' has no loadable tools or skills for this agent."
                )
            )
        }
        return .success(output)
    }
}
