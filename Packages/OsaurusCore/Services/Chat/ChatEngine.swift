//
//  ChatEngine.swift
//  osaurus
//
//  Actor encapsulating model routing and generation streaming.
//

import Foundation
import os

actor ChatEngine: Sendable, ChatEngineProtocol, ResponsesEngineProtocol {
    private let services: [ModelService]
    private let installedModelsProvider: @Sendable () -> [String]
    private let remoteServicesProvider: @Sendable () async -> [ModelService]
    private let reasoningCapabilityProvider: @Sendable (String) -> LocalReasoningCapability.Capability
    private let agentModelOptionsProvider:
        @Sendable (String) async -> [String: ModelOptionValue]?
    private let agentReasoningChoicesProvider:
        @Sendable (String, Bool) async -> AgentGenerationReasoningChoices
    /// Finds the saved agents carrying stale reasoning for a model and, when the
    /// values translate cleanly, saves the translation. Returns those agents' names.
    private let agentReasoningRepairHandler: AgentReasoningRepairHandler

    /// Host execution source controls residency as well as attribution. The
    /// evaluation override is scoped to this run, never sticky on a reused engine.
    private let baseInferenceSource: InferenceSource
    private var inferenceSource: InferenceSource {
        ChatExecutionContext.resolvedInferenceSource(baseInferenceSource)
    }
    /// Display-only producer attribution. Residency continues to use
    /// `inferenceSource`; delegated helpers are chat-owned but shown as Agent.
    private let activitySource: InferenceSource?
    /// Source written to the Insights row: the display attribution when the
    /// owner set one (delegated subagents → Agent), else the real source.
    ///
    /// A workflow agent step runs the helper as a persisted
    /// `ChatSession(source: .delegation)`, whose `inferenceSource` is
    /// deliberately `.chatUI` for residency (the parent chat turn owns the
    /// model). That session binds `currentSessionSource` around its run, so
    /// the row is attributed to Agent here without touching residency.
    private var loggedSource: InferenceSource {
        if let activitySource { return activitySource }
        if ChatExecutionContext.currentSessionSource == .delegation { return .agent }
        return inferenceSource
    }
    /// Turn to correlate the Insights row with. Delegated subagent requests
    /// carry no turn of their own; they run inside the parent's tool call, so
    /// they inherit the dispatching assistant turn (the same task-local the
    /// tool-call row uses), letting a reviewer walk parent turn → helper steps.
    private static func loggedTurnId(_ request: ChatCompletionRequest) -> UUID? {
        request.turnId ?? ChatExecutionContext.currentAssistantTurnId
    }
    /// The orchestrator turn that dispatched a delegated helper session.
    /// Only meaningful under `.delegation`, where the helper's own turn is on
    /// the request and the parent's tool-call turn is the inherited task-local.
    /// Captured here, at request time, because task-locals are not reliable
    /// on the stream's termination path where the row is finally written.
    private static func loggedParentTurnId(_ request: ChatCompletionRequest) -> UUID? {
        guard ChatExecutionContext.currentSessionSource == .delegation,
            let parent = ChatExecutionContext.currentAssistantTurnId,
            parent != request.turnId
        else { return nil }
        return parent
    }
    /// Privacy Filter review policy for every request this engine sends.
    private let privacyReviewMode: PrivacyReviewMode

    init(
        services: [ModelService] = [FoundationModelService(), MLXService()],
        installedModelsProvider: @escaping @Sendable () -> [String] = {
            MLXService.getAvailableModels()
        },
        remoteServicesProvider: @escaping @Sendable () async -> [ModelService] = {
            await MainActor.run {
                RemoteProviderManager.shared.connectedServices().map { $0 as ModelService }
            }
        },
        reasoningCapabilityProvider:
            @escaping @Sendable (String) ->
            LocalReasoningCapability.Capability = {
                LocalReasoningCapability.capability(forModelId: $0)
            },
        agentModelOptionsProvider:
            @escaping @Sendable (String) async ->
            [String: ModelOptionValue]? = { modelId in
                _ = await LocalReasoningCapability.resolveForDispatch(modelId: modelId)
                return await MainActor.run {
                    ModelOptionsStore.shared.loadOptions(for: modelId)
                }
            },
        agentReasoningChoicesProvider:
            @escaping @Sendable (String, Bool) async -> AgentGenerationReasoningChoices = { modelId, isLocal in
                await AgentGenerationReasoningChoices.resolve(modelID: modelId, isLocal: isLocal)
            },
        agentReasoningRepairHandler: @escaping AgentReasoningRepairHandler = { model, choices, settings in
            await AgentManager.shared.repairStaleReasoning(model: model, choices: choices, settings: settings)
        },
        source: InferenceSource = .httpAPI,
        activitySource: InferenceSource? = nil,
        privacyReviewMode: PrivacyReviewMode = .interactive
    ) {
        self.services = services
        self.installedModelsProvider = installedModelsProvider
        self.remoteServicesProvider = remoteServicesProvider
        self.reasoningCapabilityProvider = reasoningCapabilityProvider
        self.agentModelOptionsProvider = agentModelOptionsProvider
        self.agentReasoningChoicesProvider = agentReasoningChoicesProvider
        self.agentReasoningRepairHandler = agentReasoningRepairHandler
        self.baseInferenceSource = source
        self.activitySource = activitySource
        self.privacyReviewMode = privacyReviewMode
    }
    /// Errors thrown by `ChatEngine` that carry a classification so the
    /// HTTP layer can emit a proper 4xx/5xx instead of a generic 500.
    /// Before this type was specialized, `EngineError` was an empty
    /// struct `{}` and every failure (unknown model, routing collapse,
    /// etc.) surfaced as HTTP 500 → consumers labelled it "Server Error
    /// / service temporarily unavailable" when the real cause was user
    /// input (issue #858).
    struct EngineError: Error, LocalizedError {
        enum Kind {
            /// No service or remote provider could handle the requested model ID.
            /// Maps to HTTP 404 (or 400 if you prefer "bad request"; we use 404
            /// because the resource — the model — is what's missing).
            case modelNotFound(requested: String)
            /// Routing returned `.none` for a non-empty model request for some
            /// other reason (e.g. provider marked disconnected). Maps to 503.
            case noServiceAvailable(requested: String)
            /// A Mode 2 remote-agent run was requested but the paired agent's
            /// provider isn't among the connected services (e.g. it
            /// disconnected mid-flight). Fails closed instead of falling back
            /// to model-string routing, which could silently retarget a
            /// different local provider. Maps to 503.
            case remoteAgentUnavailable
            /// An HTTP-origin request routed to the Osaurus Router without
            /// spend authorization. Router requests are signed with the
            /// user's master key and spend real credits, so key-less
            /// loopback-trusted callers are refused unless the user opted in.
            /// Maps to 403.
            case routerSpendNotAuthorized
            case invalidStructuredOutput(String)
            /// The agent is locked to `model` (`Agent.modelLocked`) and that
            /// model is not available. Fails closed instead of running the
            /// agent on another model. Maps to 503.
            case agentModelUnavailable(agentName: String, model: String)
            /// The model names a configured remote provider that has no
            /// live service (still connecting past the wait, failed, off,
            /// or offline). Maps to 503.
            case providerUnavailable(RemoteProviderUnavailable)
        }

        let kind: Kind

        var errorDescription: String? {
            switch kind {
            case .invalidStructuredOutput(let message): return message
            case .modelNotFound(let requested):
                return "Model '\(requested)' is not installed or registered with any provider."
            case .noServiceAvailable(let requested):
                return "No service is currently available to handle model '\(requested)'."
            case .remoteAgentUnavailable:
                return "The selected remote agent isn't connected. Reconnect to the agent and try again."
            case .routerSpendNotAuthorized:
                return
                    "This model routes through the Osaurus Router and spends account credits. Include a valid Osaurus access key (Authorization: Bearer <key>), or enable 'Allow local API access without a key' for the Router in Osaurus Credits settings."
            case .agentModelUnavailable(let agentName, let model):
                return
                    "\(agentName) is locked to model '\(model)', which isn't available. Repair the model or its provider in the app that installed this agent, or change the model in the agent's settings."
            case .providerUnavailable(let unavailable):
                return [unavailable.errorDescription, unavailable.hint].compactMap { $0 }.joined(separator: " ")
            }
        }

        /// The HTTP status code the API layer should return for this error.
        var httpStatus: Int {
            switch kind {
            case .modelNotFound: return 404
            case .noServiceAvailable: return 503
            case .remoteAgentUnavailable: return 503
            case .routerSpendNotAuthorized: return 403
            case .invalidStructuredOutput: return 400
            case .agentModelUnavailable: return 503
            case .providerUnavailable: return 503
            }
        }
    }

    /// Estimate input tokens from messages (rough heuristic: ~4 chars per token).
    ///
    /// Includes assistant `tool_calls` payloads and `tool` role bodies so
    /// tool-heavy sessions don't under-report prompt size in metrics and
    /// downstream budget-adjacent decisions.
    /// Per-request dispatch context returned by `prepareDispatch`. Folds
    /// together the resolved `ModelRoute`, the `GenerationParameters` to
    /// pass to the route's service, and the snapshot of remote services
    /// fetched off the main actor. Both `streamChat` and `completeChat`
    /// share this prep step — the only divergence afterwards is whether
    /// they wrap the output in a stream wrapper or a single response.
    private struct Dispatch {
        let route: ModelRoute
        let params: GenerationParameters
        let remoteServices: [ModelService]
    }

    /// Validate original saved values against the route already selected below.
    /// Legacy parameter normalization may have run, but provenance retains the
    /// exact agent values. Unmarked API and model-option requests are unchanged.
    private func validateAgentReasoningDefaults(
        request: ResponsesInferenceRequest,
        service: ModelService,
        effectiveModel: String
    ) async throws {
        let defaults = request.context.agentReasoningDefaults
        guard
            defaults != nil
                || request.context.speculativeDecoding != nil
                || request.context.keepCacheInRAM != nil
                || request.context.expertOffload != nil
        else { return }
        guard !request.context.runAsRemoteAgent else {
            throw ChatTurnOverrides.ValidationError.invalid(
                "Configure saved reasoning defaults on the remote agent's host; its effective model is owned there.")
        }
        if request.context.speculativeDecoding != nil, !(service is MLXService) {
            throw ChatTurnOverrides.ValidationError.invalid(
                "Saved speculative decoding controls require a local model on this host. Choose Inherit for a remote model.")
        }
        if request.context.keepCacheInRAM != nil, !(service is MLXService) {
            throw ChatTurnOverrides.ValidationError.invalid(
                "Saved RAM cache controls require a local model on this host. Choose Inherit for a remote model.")
        }
        if request.context.expertOffload != nil, !(service is MLXService) {
            throw ChatTurnOverrides.ValidationError.invalid(
                "Saved expert offload controls require a local model on this host. Choose Inherit for a remote model.")
        }
        // Speculation eligibility is re-evaluated by the real load/admission plan. Do not rescan
        // safetensor headers on every tool iteration just to validate saved reasoning values.
        guard let defaults else { return }
        let choices = await agentReasoningChoicesProvider(effectiveModel, service is MLXService)
        guard choices.reasoningIssue(settings: defaults.settings) != nil else {
            try choices.validate(settings: defaults.settings)
            return
        }
        // Saved values from another model: carry Off over and continue, or name the agent.
        let translation = choices.translate(defaults.settings)
        let agentNames = await agentReasoningRepairHandler(request.model, choices, defaults.settings)
        if translation.clearedLabels.isEmpty {
            throw AgentReasoningRepair(settings: translation.settings)
        }
        do {
            try choices.validate(settings: defaults.settings)
        } catch let ChatTurnOverrides.ValidationError.invalid(message) where !agentNames.isEmpty {
            throw ChatTurnOverrides.ValidationError.invalid(
                "\(ListFormatter.localizedString(byJoining: agentNames)): \(message)")
        }
    }

    static let jsonSchemaUnsupportedMessage =
        "JSON schema output is currently supported only by the local MLX runtime. "
        + "For JSON from this model, use response_format {\"type\": \"json_object\"}."

    /// Build the shared dispatch context for `streamChat` / `completeChat`.
    /// Threads the optional `ttftTrace` so non-streaming callers carry the
    /// same trace as streaming ones (parity fix — `completeChat` used to
    /// drop the trace).
    private func prepareDispatch(
        request: ChatCompletionRequest,
        trace: TTFTTrace?
    ) async throws -> Dispatch {
        try await prepareDispatch(request: ResponsesInferenceRequest(chatCompletion: request), trace: trace)
    }

    private func prepareDispatch(
        request: ResponsesInferenceRequest,
        trace: TTFTTrace?
    ) async throws -> Dispatch {
        do {
            return try await prepareDispatchAttempt(request: request, trace: trace)
        } catch let repair as AgentReasoningRepair {
            return try await prepareDispatchAttempt(request: repair.applied(to: request), trace: trace)
        }
    }

    private func prepareDispatchAttempt(
        request: ResponsesInferenceRequest,
        trace: TTFTTrace?
    ) async throws -> Dispatch {
        let resolvedEngine = LocalRuntimeBackendStore.shared.resolvedEngine(
            for: .text,
            modelId: request.model,
            modelName: request.model
        )
        if let reason = RequestValidator.responseFormatReason(
            request.generation.outputFormat,
            engine: resolvedEngine
        )
            ?? RequestValidator.unsupportedSamplerReason(
                n: nil,
                responseFormatType: request.generation.outputFormat?.type,
                logprobs: request.generation.logprobs,
                topLogprobs: request.generation.topLogprobs,
                engine: resolvedEngine
            )
        {
            throw EngineError(kind: .invalidStructuredOutput(reason))
        }
        let jsonSchema = request.generation.outputFormat?.type == "json_schema"
            ? try request.generation.outputFormat?.json_schema?.encodedSchema() : nil
        if jsonSchema != nil && request.generation.stop?.isEmpty == false {
            throw EngineError(kind: .invalidStructuredOutput(
                "JSON schema output cannot be combined with text stop strings; completion uses the schema and EOS."))
        }
        if !request.generation.toolArgumentConstraints.isEmpty {
            if resolvedEngine != .trex {
                throw EngineError(kind: .invalidStructuredOutput(
                    "Per-tool argument schema constraints require the TREX runtime."))
            }
            for constraint in request.generation.toolArgumentConstraints {
                do {
                    try RequestValidator.validateJSONSchema(constraint.schemaJSON, engine: resolvedEngine)
                } catch {
                    throw EngineError(kind: .invalidStructuredOutput(
                        "Unsupported JSON schema for tool '\(constraint.tool)': \(error.localizedDescription)"))
                }
            }
        }
        if jsonSchema != nil && (request.context.runAsRemoteAgent || request.tools?.isEmpty == false) {
            throw EngineError(kind: .invalidStructuredOutput(
                "JSON schema output is not yet supported with tools or remote agent execution."))
        }
        let temperature = request.generation.temperature
        let maxTokens = request.generation.maxOutputTokens ?? 16384
        // Multiplicative repetition and additive frequency/presence are
        // independent explicit controls. Nil preserves each bundle default.
        if let reason = RequestValidator.repetitionPenaltyReason(request.generation.repetitionPenalty)
            ?? RequestValidator.reasoningBudgetReason(request.generation.reasoningBudgetTokens)
        {
            throw EngineError(kind: .invalidStructuredOutput(reason))
        }
        let repPenalty = request.generation.repetitionPenalty
        let seedBits: UInt64? = request.generation.seed.map { UInt64(bitPattern: Int64($0)) }
        let isJSONObject = (request.generation.outputFormat?.type == "json_object")
        // Internal UI-owned agent loops (Computer Use and
        // delegated text agents) construct fresh requests on every step. They
        // do not own a composer-local option snapshot, so resolve the same
        // persisted per-model choice the visible picker writes. Keep this
        // on chat-owned UI/evaluation + explicit agent requests: ordinary chat,
        // OpenAI tool requests, plugins, scheduled work, P2P, and remote-agent
        // execution must not silently inherit GUI preferences.
        let requestModelOptions: [String: ModelOptionValue]? =
            if let explicit = request.context.modelOptions {
                explicit
            } else if (inferenceSource == .chatUI || inferenceSource == .evaluation),
                request.context.isAgentRequest,
                !request.context.runAsRemoteAgent
            {
                // The request's own Thinking/effort replaces the saved model default as a unit.
                await agentModelOptionsProvider(request.model).map {
                    ChatTurnGenerationControls.modelOptions(
                        $0,
                        shadowedBy: AgentGenerationSettings(
                            enableThinking: request.generation.enableThinking,
                            reasoningEffort: request.generation.reasoningEffort,
                            templateKwargs: request.generation.templateKwargs))
                }
            } else {
                nil
            }
        try ChatTemplateParameters.validate(request.generation.templateKwargs)
        var modelOptions = Self.normalizedModelOptions(
            for: request.model,
            requestOptions: requestModelOptions
        )
        let isHy3 = Hy3ReasoningProfile.matches(modelId: request.model)
        let templateThinking = request.generation.templateKwargs?["enable_thinking"]?.boolValue
            ?? request.generation.templateKwargs?["thinking"]?.boolValue
        let explicitEnableThinking = request.generation.enableThinking ?? templateThinking
        let requestReasoningEffort: String? = {
            guard
                let value = (request.generation.reasoningEffort
                    ?? request.generation.templateKwargs?["reasoning_effort"]?.stringValue
                    ?? request.generation.templateKwargs?["reasoning_strength"]?.stringValue)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                !value.isEmpty
            else { return nil }
            return value
        }()

        // Keep UI/API choices explicit. An omitted reasoning control preserves
        // the same bundle/template default on ordinary, agent and tool turns.
        let hasEnabledToolSurface =
            request.tools?.isEmpty == false
            && Self.allowsLocalToolDispatch(request.toolChoice)
        let isAgentOrToolRequest = request.context.isAgentRequest || hasEnabledToolSurface
        let usesReasoningEffortControl = ModelProfileRegistry.options(for: request.model)
            .contains { $0.id == "reasoningEffort" }
        if !request.context.runAsRemoteAgent,
            !isHy3,
            let agentEnableThinking = AgentReasoningPolicy.defaultEnableThinking(
                isAgentOrToolRequest: isAgentOrToolRequest,
                explicitEnableThinking: explicitEnableThinking,
                explicitReasoningEffort: requestReasoningEffort,
                modelOptions: modelOptions,
                usesReasoningEffortControl: usesReasoningEffortControl,
                capability: reasoningCapabilityProvider(request.model)
            ),
            explicitEnableThinking == nil,
            modelOptions["disableThinking"] == nil
        {
            modelOptions["disableThinking"] = .bool(!agentEnableThinking)
        }

        modelOptions = AgentReasoningPolicy.applyingExplicitReasoning(
            request.generation, to: modelOptions, modelID: request.model)
        try DeclaredReasoningEffort.validateModeRequest(modelId: request.model, options: modelOptions)
        ComputerUseTraceLog.recordEffectiveDispatch(
            request: request,
            modelOptions: modelOptions
        )

        var params = GenerationParameters(
            temperature: temperature,
            maxTokens: maxTokens,
            maxTokensExplicit: request.generation.maxOutputTokens != nil,
            admissionOutputTokensAreImplicit: request.context.admissionOutputTokensAreImplicit,
            topPOverride: request.generation.topP,
            topKOverride: request.generation.topK,
            minPOverride: request.generation.minP,
            repetitionPenalty: repPenalty,
            samplingParametersAreImplicit: request.context.samplingParametersAreImplicit,
            frequencyPenalty: request.generation.frequencyPenalty,
            presencePenalty: request.generation.presencePenalty,
            seed: seedBits,
            jsonMode: isJSONObject,
            jsonSchema: jsonSchema,
            modelOptions: modelOptions,
            templateKwargs: request.generation.templateKwargs,
            speculativeDecoding: request.context.speculativeDecoding,
            keepCacheInRAM: request.context.keepCacheInRAM,
            expertOffload: request.context.expertOffload,
            sessionId: request.sessionID,
            activitySource: activitySource,
            ttftTrace: trace,
            idempotencyKey: request.context.idempotencyKey,
            runAsRemoteAgent: request.context.runAsRemoteAgent,
            suppressProgressUI: request.context.suppressProgressUI,
            warmupPrefill: request.context.warmupPrefill,
            cacheStableSystemPrefix: request.context.cacheStableSystemPrefix,
            admissionPositionLimit: request.context.admissionPositionLimit,
            requestSource: inferenceSource,
            privacyReviewMode: privacyReviewMode,
            loadIntent: request.context.backgroundModelLoad ? .background : .interactive,
            alignmentRepairModel: inferenceSource == .chatUI && !request.context.backgroundModelLoad
                && !request.context.warmupPrefill && !request.context.suppressProgressUI
                ? request.context.alignmentRepairModel : nil,
            preserveExistingResidencyOwner: request.context.preserveExistingResidencyOwner,
            auxiliaryCacheIntent: request.context.auxiliaryCacheIntent,
            collectCompleteToolResponse: inferenceSource == .httpAPI && !request.context.isAgentRequest,
            responsesProviderOptions: request.providerOptions,
            logprobs: request.generation.logprobs,
            topLogprobs: request.generation.topLogprobs,
            logitBias: request.generation.logitBias,
            suppressedTokens: request.generation.suppressedTokens,
            doSample: request.generation.doSample,
            ignoreEos: request.generation.ignoreEos,
            cacheSalt: request.generation.cacheSalt,
            promptCacheKey: request.generation.promptCacheKey,
            skipPrefixCache: request.generation.skipPrefixCache,
            toolArgumentConstraints: request.generation.toolArgumentConstraints,
            choicePriors: request.generation.choicePriors,
            parallelToolCalls: request.generation.parallelToolCalls ?? request.providerOptions?.parallelToolCalls
        )
        if request.context.runAsRemoteAgent { params.remoteAgentCallerId = request.context.remoteAgentCallerId }
        params.reasoningBudgetTokens = request.generation.reasoningBudgetTokens
        params.implicitOutputFillsContext = request.generation.maxOutputTokens == nil

        // Mode 2 (remote agent run): route to the *selected agent's provider*,
        // never by the model string. A stale `selectedModel` left over from
        // earlier local testing (e.g. "fugu/...") must not redirect an agent
        // run to a different local provider — that produced opaque upstream
        // 404s ("Model default not found"). The peer resolves its own
        // effective model server-side, so the model field here is irrelevant.
        if request.context.runAsRemoteAgent, let agentProviderId = request.context.remoteAgentProviderId {
            let remoteServices = await remoteServicesProvider()
            if let agentService = Self.remoteAgentService(
                providerId: agentProviderId,
                in: remoteServices
            ) {
                let effective = request.context.remoteAgentLogModel ?? request.model
                RemoteAgentRunLog.client(
                    "dispatch route=provider providerId=\(agentProviderId.uuidString) effectiveModel=\(effective) reqModel=\(request.model)"
                )
                try await validateAgentReasoningDefaults(
                    request: request, service: agentService, effectiveModel: effective)
                return Dispatch(
                    route: .service(service: agentService, effectiveModel: effective),
                    params: params,
                    remoteServices: remoteServices
                )
            }
            RemoteAgentRunLog.clientError(
                "dispatch remote agent providerId=\(agentProviderId.uuidString) not in connected services; failing closed"
            )
            return Dispatch(route: .none, params: params, remoteServices: remoteServices)
        }

        let services = self.services
        trace?.mark("route_resolve_local")
        let localRoute = ModelServiceRouter.resolve(
            requestedModel: request.model,
            services: services,
            remoteServices: []
        )
        if case .service(let service, let effectiveModel) = localRoute {
            try Self.validateSamplingExtensions(params, for: service)
            if jsonSchema != nil && !(service is MLXService) {
                throw EngineError(kind: .invalidStructuredOutput(Self.jsonSchemaUnsupportedMessage))
            }
            try await validateAgentReasoningDefaults(
                request: request, service: service, effectiveModel: effectiveModel)
            return Dispatch(route: localRoute, params: params, remoteServices: [])
        }

        if jsonSchema != nil {
            throw EngineError(kind: .invalidStructuredOutput(Self.jsonSchemaUnsupportedMessage))
        }
        // Only touch remote provider state after local services decline the
        // model. Provider startup can block on Keychain; local MLX requests
        // must not inherit that unrelated startup dependency.
        trace?.mark("fetch_remote_services")
        var remoteServices = await remoteServicesProvider()
        trace?.mark("route_resolve")
        var route = ModelServiceRouter.resolve(
            requestedModel: request.model,
            services: services,
            remoteServices: remoteServices
        )
        if case .none = route, !request.model.isEmpty {
            // A provider still connecting (at launch, or reconnecting) gets
            // the chance to finish; one that is down says why.
            trace?.mark("await_provider")
            if let unavailable = await RemoteProviderManager.shared.awaitService(forModel: request.model) {
                throw EngineError(kind: .providerUnavailable(unavailable))
            }
            remoteServices = await remoteServicesProvider()
            route = ModelServiceRouter.resolve(
                requestedModel: request.model, services: services, remoteServices: remoteServices)
        }
        if case .service(let service, let effectiveModel) = route {
            try await validateAgentReasoningDefaults(
                request: request, service: service, effectiveModel: effectiveModel)
        }
        return Dispatch(route: route, params: params, remoteServices: remoteServices)
    }

    // MARK: - Osaurus Router spend gate

    /// Pure decision core for the Router credit-spend gate, split out so the
    /// policy is unit-testable without a live provider or HTTP channel.
    ///
    /// Osaurus Router requests are signed with the user's master key and
    /// spend real credits, while the loopback HTTP API is deliberately
    /// unauthenticated. Without this gate any local process could silently
    /// drain the user's Router balance. Policy: HTTP-origin requests may
    /// route to the Router only when the caller proved possession of a valid
    /// access key, or the user explicitly opted in to key-less loopback
    /// spend. App-internal sources (chat UI, plugins with their own
    /// permission model, P2P) are not affected.
    static func routerSpendAuthorizationError(
        serviceIsOsaurusRouter: Bool,
        source: InferenceSource,
        callerHasVerifiedAccessKey: Bool,
        allowsUnkeyedLoopbackSpend: Bool
    ) -> EngineError? {
        guard serviceIsOsaurusRouter, source == .httpAPI else { return nil }
        if callerHasVerifiedAccessKey || allowsUnkeyedLoopbackSpend { return nil }
        return EngineError(kind: .routerSpendNotAuthorized)
    }

    /// Enforce the Router spend gate for a resolved route. Must run in the
    /// caller's task (before any detached producer) so the
    /// `HTTPCallerContext` task-local bound by `HTTPHandler.runRequestTask`
    /// is still visible.
    private func checkRouterSpendAuthorization(service: ModelService) throws {
        let isRouter =
            (service as? RemoteProviderService)?.provider.providerType == .osaurusRouter
        if let error = Self.routerSpendAuthorizationError(
            serviceIsOsaurusRouter: isRouter,
            source: inferenceSource,
            callerHasVerifiedAccessKey: HTTPCallerContext.current?.hasVerifiedAccessKey == true,
            allowsUnkeyedLoopbackSpend: OsaurusRouter.allowsUnkeyedLoopbackSpend
        ) {
            throw error
        }
    }

    /// Emit the opt-in `message_sent` KPI event for a top-level chat turn.
    ///
    /// De-dup rule (no protocol/flag plumbing): a "message" is a fresh
    /// user/client turn, identified by the request's last message being a
    /// `user` message. Tool-loop continuations — the agent-run server loop,
    /// the Chat UI tool loop, and plugin loops — re-enter the engine with a
    /// trailing `tool`/`assistant` message appended, so they are naturally
    /// skipped and never inflate the count. Only the role enum is inspected;
    /// no message content is read. Fired fire-and-forget on the main actor
    /// (where `TelemetryService` lives) so it never blocks dispatch, and the
    /// service itself no-ops unless the user opted in.
    private func emitMessageSentIfPrimaryTurn(
        request: ChatCompletionRequest,
        service: ModelService,
        effectiveModel: String,
        stream: Bool
    ) {
        emitMessageSentIfPrimaryTurn(request: ResponsesInferenceRequest(chatCompletion: request),
            service: service, effectiveModel: effectiveModel, stream: stream)
    }

    private func emitMessageSentIfPrimaryTurn(
        request: ResponsesInferenceRequest,
        service: ModelService,
        effectiveModel: String,
        stream: Bool
    ) {
        // Warmup prefills replay conversation history to heat the KV cache;
        // they are not a user message even when that history happens to end
        // with a user turn.
        guard !request.context.warmupPrefill else { return }
        guard FeatureTelemetry.isPrimaryUserTurn(request.input) else { return }
        // Task-locals are read here, at request time; they are not reliable
        // on the stream's termination path.
        let info = FeatureTelemetry.messageInfo(
            service: service,
            effectiveModel: effectiveModel,
            source: inferenceSource,
            isAgent: request.context.isAgentRequest,
            stream: stream,
            inWorkflow: ChatExecutionContext.currentWorkflowRunId != nil,
            isSubagent: activitySource == .agent || ChatExecutionContext.currentSessionSource == .delegation,
            forSyncedDevice: ChatExecutionContext.syncReviewerScope != nil
        )
        Task { @MainActor in FeatureTelemetry.messageSent(info) }
    }

    /// This Foundation service's implemented options carry neither field.
    /// Reject explicit requests instead of accepting and silently ignoring them.
    static func validateSamplingExtensions(_ parameters: GenerationParameters, for service: ModelService) throws {
        guard service is FoundationModelService,
            parameters.seed != nil || parameters.repetitionPenalty != nil
        else { return }
        throw EngineError(kind: .invalidStructuredOutput(
            "This Foundation Models route does not support seed or repetition_penalty overrides."))
    }

    private static func normalizedModelOptions(
        for model: String,
        requestOptions: [String: ModelOptionValue]?
    ) -> [String: ModelOptionValue] {
        guard let requestOptions else {
            return [:]
        }
        guard
            ModelProfileRegistry.profile(for: model) != nil
                || ModelProfileRegistry.reasoningCapabilities(for: model) != nil
        else {
            return requestOptions
        }
        return ModelProfileRegistry.normalizedOptions(for: model, persisted: requestOptions)
    }

    private func estimateInputTokens(_ messages: [ChatMessage]) -> Int {
        let totalChars = messages.reduce(0) { sum, msg in
            var chars = msg.content?.count ?? 0
            if let calls = msg.tool_calls {
                for call in calls {
                    chars += call.function.name.count
                    chars += call.function.arguments.count
                    chars += TokenEstimator.toolCallEnvelopeChars
                }
            }
            return sum + chars
        }
        return max(1, totalChars / TokenEstimator.charsPerToken)
    }

    /// Pretty-print a `ChatCompletionRequest` for the Insights ring buffer.
    /// Encoding routes through `ChatCompletionRequest.CodingKeys`, which
    /// already excludes runtime-only fields (`modelOptions`, `ttftTrace`),
    /// so the captured body matches what an HTTP client would have sent.
    /// Returns nil only if encoding fails — in which case the caller
    /// gracefully degrades to logging without a body.
    static func serializeRequestForLog(_ request: ChatCompletionRequest) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(request),
            let s = String(data: data, encoding: .utf8)
        else { return nil }
        return redactInlineImagePayloads(in: s)
    }

    /// Replace inline base64 image payloads (e.g. Computer Use screenshots) with
    /// a short marker before the request is handed to the Insights ring buffer.
    /// Even a `FrameScrubber`-redacted frame shouldn't be retained verbatim in a
    /// local debug buffer — the marker keeps the request shape inspectable
    /// without persisting pixels. Text content is left intact (it's already on
    /// the user's screen, and the panel exists to inspect the request).
    static func redactInlineImagePayloads(in json: String) -> String {
        guard
            let regex = try? NSRegularExpression(pattern: "(;base64,)([A-Za-z0-9+/=]{64,})")
        else { return json }
        let matches = regex.matches(
            in: json,
            range: NSRange(location: 0, length: (json as NSString).length)
        )
        guard !matches.isEmpty else { return json }
        var result = json as NSString
        // Apply replacements back-to-front so earlier ranges stay valid.
        for match in matches.reversed() {
            let payload = match.range(at: 2)
            guard payload.location != NSNotFound else { continue }
            result =
                result.replacingCharacters(
                    in: payload,
                    with: "[redacted \(payload.length)-char image]"
                ) as NSString
        }
        return result as String
    }

    /// Pretty-print a `ChatCompletionResponse` for the Insights ring buffer.
    /// Used by `completeChat` paths so the Response tab shows the structured
    /// envelope (id, choices, usage, tool_calls) instead of just the raw
    /// assistant text.
    static func serializeResponseForLog(_ response: ChatCompletionResponse) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let recorded = SecretArgumentScrubber.recordedResponse(response)
        guard let data = try? encoder.encode(recorded),
            let s = String(data: data, encoding: .utf8)
        else { return nil }
        return s
    }

    private static func allowsLocalToolDispatch(_ toolChoice: ToolChoiceOption?) -> Bool {
        if case .some(.none) = toolChoice {
            return false
        }
        return true
    }

    private static func requiresLocalToolCall(_ toolChoice: ToolChoiceOption?) -> Bool {
        guard let toolChoice else { return false }
        switch toolChoice {
        case .required, .function:
            return true
        case .auto, .none:
            return false
        }
    }

    static func localToolChoiceForDispatch(
        _ toolChoice: ToolChoiceOption?,
        tools: [Tool]?
    ) -> ToolChoiceOption? {
        guard case .some(.required) = toolChoice,
            let tools,
            tools.count == 1
        else {
            return toolChoice
        }
        return .function(
            ToolChoiceOption.FunctionName(
                type: "function",
                function: ToolChoiceOption.Name(name: tools[0].function.name)
            )
        )
    }

    /// Build the response body to log for a streamed chat completion.
    /// Prefers a JSON envelope when the stream resolved to a tool call so
    /// the Insights Response tab still shows something meaningful (the
    /// stream produces no assistant text in that case). Falls back to the
    /// accumulated assistant deltas, or nil if neither is available.
    /// Uses `JSONSerialization` rather than string interpolation so tool
    /// names / arguments containing quotes can't corrupt the JSON shape.
    static func streamResponseBody(
        accumulated: String,
        toolInvocation: (name: String, args: String)?
    ) -> String? {
        if let (name, args) = toolInvocation {
            let recordedArgs = SecretArgumentScrubber.recordedArguments(
                toolName: name,
                argumentsJSON: args
            )
            // Try to embed `args` as a parsed JSON object so the UI can
            // pretty-print it; fall back to a string if it isn't valid JSON.
            let argsValue: Any =
                (recordedArgs.data(using: .utf8)
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) }) ?? recordedArgs
            let envelope: [String: Any] = [
                "tool_calls": [["name": name, "arguments": argsValue]]
            ]
            if let data = try? JSONSerialization.data(
                withJSONObject: envelope,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            ),
                let s = String(data: data, encoding: .utf8)
            {
                return s
            }
        }
        return accumulated.isEmpty ? nil : accumulated
    }

    /// Raw provider responses can contain model-emitted secret arguments.
    /// Omit that diagnostic snapshot for secret-setting calls; the structured
    /// response and tool-call log remain available in redacted form.
    static func wireResponseBodyForLog(
        _ body: Data?,
        parsedToolNames: [String],
        secretToolWasExposed: Bool
    ) -> Data? {
        guard let body, !body.isEmpty else { return nil }
        // Fail closed when the request exposed the secret-setting capability:
        // malformed provider output may defeat invocation parsing while still
        // leaving raw secret material in the captured response. Also inspect
        // every parsed invocation because a batch may place the secret call
        // after an ordinary tool.
        guard !secretToolWasExposed,
            !parsedToolNames.contains(where: SecretArgumentScrubber.isSecretSetToolName(_:))
        else {
            return nil
        }
        return body
    }

    static func canonicalToolArgumentsJSON(
        _ json: String,
        schema: JSONValue? = nil
    ) -> String {
        let candidates = [
            json,
            json.replacingOccurrences(of: #"\""#, with: #"""#),
        ]
        guard
            let matched = candidates.lazy.compactMap({ candidate -> (raw: String, object: Any)? in
                guard let data = candidate.data(using: .utf8),
                    let obj = try? JSONSerialization.jsonObject(with: data)
                else { return nil }
                return (candidate, obj)
            }).first
        else {
            return json
        }
        let normalized = normalizeNestedJSONStringValues(matched.object)
        // Schema-invalid arguments are preserved (coerced but NOT replaced):
        // this string becomes both the assistant's recorded tool call and the
        // executed invocation. Substituting an `_error` sentinel here destroyed
        // the model's real arguments, so tool-level recovery never saw them,
        // and models pattern-matched the sentinel from their own history and
        // re-emitted it as arguments on later calls. Enforcement lives at
        // execution time: `ToolRegistry.preflight` re-validates and returns a
        // typed `invalid_args` envelope after the tool's own
        // `normalizeArgumentsBeforeValidation` has had a chance to repair the
        // call.
        let coerced: Any
        if let schema {
            coerced = SchemaValidator.coerceArguments(normalized, against: schema)
        } else {
            coerced = normalized
        }
        // Preserve the model's emitted top-level key order so persisted
        // assistant tool_calls replay into vMLX's `_vmlx_tool_argument_orders`
        // without invalidating the KV prefix on XML-tool models.
        if let dict = coerced as? [String: Any],
            let ordered = GenerationEventMapper.serializeJSONObjectPreservingTopLevelKeyOrder(
                dict,
                rawJSON: matched.raw
            )
        {
            return ordered
        }
        guard JSONSerialization.isValidJSONObject(coerced),
            let data = try? JSONSerialization.data(withJSONObject: coerced, options: .osaurusCanonical),
            let string = String(data: data, encoding: .utf8)
        else {
            return json
        }
        return string
    }

    private static func normalizeNestedJSONStringValues(_ value: Any) -> Any {
        if let dictionary = value as? [String: Any] {
            return dictionary.mapValues(normalizeNestedJSONStringValues(_:))
        }
        if let array = value as? [Any] {
            return array.map(normalizeNestedJSONStringValues(_:))
        }
        if let string = value as? String,
            let data = string.data(using: .utf8),
            let nested = try? JSONSerialization.jsonObject(with: data)
        {
            return normalizeNestedJSONStringValues(nested)
        }
        return value
    }

    /// Insights describes user-visible/API work, not the hidden KV prefill
    /// generations used to warm a chat session.
    ///
    /// Every in-process caller is logged here — chat UI, agents and
    /// subagents, scheduled/watcher/self-scheduled runs, channels, plugins —
    /// so the activity log is a complete record of model work on this Mac.
    /// The two exceptions are sources that already produce their own row
    /// with request-level attribution (client IP, access key, audience) in
    /// `HTTPHandler.logRequest`: inbound HTTP API traffic and inbound P2P.
    static func shouldLogInferenceToInsights(
        source: InferenceSource,
        warmupPrefill: Bool
    ) -> Bool {
        guard !warmupPrefill else { return false }
        switch source {
        case .httpAPI, .p2p: return false
        default: return true
        }
    }

    /// Build a non-stream OpenAI-style response from one or more tool
    /// invocations parsed out of a single completion. Local models can emit
    /// multiple `<tool_call>` blocks per response; OpenAI clients expect a
    /// single assistant message with all `tool_calls` attached, which is
    /// what we produce here.
    static func makeToolCallResponse(
        invocations: [ServiceToolInvocation],
        responseId: String,
        created: Int,
        effectiveModel: String,
        inputTokens: Int,
        inputTokenSource: RequestLog.TokenCountSource? = nil,
        startTime: Date,
        inferenceSource: InferenceSource,
        temperature: Float?,
        maxTokens: Int?,
        tokensPerSecond: Double? = nil,
        completionTokens: Int? = nil,
        cachedInputTokens: Int? = nil,
        content: String? = nil,
        reasoningContent: String? = nil,
        turnId: UUID? = nil,
        parentTurnId: UUID? = nil,
        requestId: String? = nil,
        requestBodyJSON: String? = nil,
        tools: [Tool]? = nil,
        connection: RequestConnectionInfo? = nil,
        logPath: String? = nil,
        warmupPrefill: Bool = false,
        attribution: InsightsService.ActivityAttribution = .none
    ) -> ChatCompletionResponse {
        let schemasByName = Dictionary(
            uniqueKeysWithValues: (tools ?? []).map { ($0.function.name, $0.function.parameters) }
        )
        let toolCalls: [ToolCall] = invocations.map { inv in
            ComputerUseTraceLog.recordRawInvocation(
                toolName: inv.toolName,
                arguments: inv.jsonArguments
            )
            let raw = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let callId = inv.toolCallId ?? "call_" + String(raw.prefix(24))
            return ToolCall(
                id: callId,
                type: "function",
                function: ToolCallFunction(
                    name: inv.toolName,
                    arguments: canonicalToolArgumentsJSON(
                        inv.jsonArguments,
                        schema: schemasByName[inv.toolName] ?? nil
                    )
                ),
                geminiThoughtSignature: inv.geminiThoughtSignature
            )
        }
        let assistant = ChatMessage(
            role: "assistant",
            content: content,
            tool_calls: toolCalls,
            tool_call_id: nil,
            reasoning_content: reasoningContent
        )
        let choice = ChatChoice(index: 0, message: assistant, finish_reason: "tool_calls")
        // Tool syntax and reasoning are generated tokens too. Prefer the
        // runtime's complete count; older providers without stats get an
        // estimate of all returned fields, never a hardcoded zero.
        let outputTokens =
            completionTokens
            ?? TokenEstimator.estimate(
                (content ?? "") + (reasoningContent ?? "")
                    + invocations.map { $0.toolName + $0.jsonArguments }.joined()
            )
        let usage = Usage(
            prompt_tokens: inputTokens,
            completion_tokens: outputTokens,
            total_tokens: inputTokens + outputTokens,
            tokens_per_second: tokensPerSecond,
            prompt_tokens_details: Usage.cachedPromptDetails(
                cachedInputTokens, promptTokens: inputTokens)
        )

        let response = ChatCompletionResponse(
            id: responseId,
            created: created,
            model: effectiveModel,
            choices: [choice],
            usage: usage,
            system_fingerprint: nil
        )

        if Self.shouldLogInferenceToInsights(
            source: inferenceSource,
            warmupPrefill: warmupPrefill
        ) {
            let durationMs = Date().timeIntervalSince(startTime) * 1000
            InsightsService.logInference(
                source: inferenceSource,
                turnId: turnId,
                parentTurnId: parentTurnId,
                requestId: requestId,
                model: effectiveModel,
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                inputTokenSource: inputTokenSource,
                outputTokenSource: completionTokens == nil ? .estimated : .reported,
                durationMs: durationMs,
                temperature: temperature,
                maxTokens: maxTokens,
                toolCalls: invocations.map {
                    ToolCallLog(
                        name: $0.toolName,
                        arguments: SecretArgumentScrubber.recordedArguments(
                            toolName: $0.toolName,
                            argumentsJSON: $0.jsonArguments
                        )
                    )
                },
                finishReason: .toolCalls,
                requestBody: requestBodyJSON,
                responseBody: serializeResponseForLog(response),
                connection: connection,
                path: logPath ?? "/chat/completions",
                agentId: attribution.agentId,
                agentName: attribution.agentName,
                sessionId: attribution.sessionId,
                workflowRunId: attribution.workflowRunId,
                workflowNodeId: attribution.workflowNodeId,
                taskId: attribution.taskId
            )
        }

        return response
    }

    /// Canonical internal entry point. A typed native service receives the
    /// original input snapshot; only legacy provider/service boundaries decode
    /// their existing transport stream. No request is replayed on failure.
    func streamResponses(request: ResponsesInferenceRequest) async throws
        -> AsyncThrowingStream<ResponsesGenerationEvent, Error>
    {
        try ResponsesToolChoiceContract.preflight(request)
        let trace = request.context.ttftTrace
        trace?.mark("chatengine_start")
        let dispatch = try await prepareDispatch(request: request, trace: trace)
        guard case .service(let service, let effectiveModel) = dispatch.route else {
            if request.context.runAsRemoteAgent, request.context.remoteAgentProviderId != nil {
                throw EngineError(kind: .remoteAgentUnavailable)
            }
            throw EngineError(kind: .modelNotFound(requested: request.model))
        }
        try checkRouterSpendAuthorization(service: service)
        emitMessageSentIfPrimaryTurn(request: request, service: service,
            effectiveModel: effectiveModel, stream: true)
        let source = loggedSource
        let shouldLog = Self.shouldLogInferenceToInsights(source: source,
            warmupPrefill: request.context.warmupPrefill)
        let attribution = InsightsService.ActivityAttribution.current()
        let connection = shouldLog
            ? Self.remoteConnectionInfo(
                for: service, runAsRemoteAgent: dispatch.params.runAsRemoteAgent, model: effectiveModel) : nil
        let probe: WireTransportProbe? = connection != nil ? WireTransportProbe() : nil
        let inner: AsyncThrowingStream<ResponsesGenerationEvent, Error>
        if let probe {
            inner = try await WireTransportProbe.$current.withValue(probe) {
                try await self.openResponsesInnerStream(request: request, service: service, params: dispatch.params)
            }
        } else {
            inner = try await openResponsesInnerStream(request: request, service: service, params: dispatch.params)
        }
        let turnID = request.context.turnId ?? ChatExecutionContext.currentAssistantTurnId
        let parentTurnID: UUID? = {
            guard ChatExecutionContext.currentSessionSource == .delegation,
                let parent = ChatExecutionContext.currentAssistantTurnId,
                parent != request.context.turnId
            else { return nil }
            return parent
        }()
        let loggedModel = connection?.info.mode == .remoteAgentRun
            ? request.context.remoteAgentLogModel?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let requestBodyJSONProvider: (@Sendable () -> String?)? =
            shouldLog ? { @Sendable in Self.serializeResponseRequestForLog(request) } : nil
        // Record caller overrides, not the dispatch placeholder. An omitted
        // limit is resolved later from runtime/bundle defaults; logging 16K
        // here would misrepresent that inherited request as an explicit cap.
        return wrapStreamWithLogging(inner, logEvent: Self.responsesLogEvent,
            source: source, turnId: turnID, parentTurnId: parentTurnID,
            requestId: request.context.idempotencyKey,
            model: loggedModel?.isEmpty == false ? loggedModel! : effectiveModel,
            inputTokens: estimateInputTokens(request.input),
            temperature: request.generation.temperature,
            maxTokens: request.generation.maxOutputTokens,
            requestBodyJSONProvider: requestBodyJSONProvider,
            connection: connection?.info, logPath: connection?.path ?? "/responses",
            wireProbe: probe,
            secretToolWasExposed: request.tools?.contains {
                SecretArgumentScrubber.isSecretSetToolName($0.function.name)
            } ?? false,
            warmupPrefill: request.context.warmupPrefill,
            attribution: attribution)
    }

    private func openResponsesInnerStream(
        request: ResponsesInferenceRequest,
        service: ModelService,
        params: GenerationParameters
    ) async throws -> AsyncThrowingStream<ResponsesGenerationEvent, Error> {
        if request.providerOptions?.unsupportedPortableTools.isEmpty == false,
            !(service is RemoteProviderService) {
            throw ResponsesToolChoiceContract.failure("Hosted tools require a native hosted-tool provider; this model route cannot execute them.")
        }
        let originalChoice = ResponsesToolChoiceContract.choice(request)
        let tools = Self.allowsLocalToolDispatch(originalChoice) ? (request.tools ?? []) : []
        let choice = tools.isEmpty ? nil : Self.localToolChoiceForDispatch(originalChoice, tools: tools)
        if let typed = service as? ResponsesGenerationService {
            let stream = try await typed.streamResponses(messages: request.input, parameters: params,
                stopSequences: request.generation.stop ?? [], tools: tools, toolChoice: choice,
                requestedModel: request.model)
            return ResponsesToolChoiceContract.enforce(stream, request: request)
        }
        let legacy: AsyncThrowingStream<String, Error>
        if !tools.isEmpty, let capable = service as? ToolCapableService {
            legacy = try await capable.streamWithTools(messages: request.input, parameters: params,
                stopSequences: request.generation.stop ?? [], tools: tools, toolChoice: choice,
                requestedModel: request.model)
        } else {
            legacy = try await service.streamDeltas(messages: request.input, parameters: params,
                requestedModel: request.model, stopSequences: request.generation.stop ?? [])
        }
        return ResponsesToolChoiceContract.enforce(ResponsesGenerationStream.compatibility(legacy), request: request)
    }

    /// The app-owned input snapshot, not an assertion about provider wire JSON.
    /// WireTransportProbe records the actual post-adapter provider body.
    private static func serializeResponseRequestForLog(_ request: ResponsesInferenceRequest) -> String? {
        struct Body: Encodable {
            let model: String
            let input: [ChatMessage]
            let generation: ResponsesGenerationOptions
            let tools: [Tool]?
            let toolChoice: ToolChoiceOption?
            let sessionID: String?
            let providerOutputItems: [[JSONValue]?]
        }
        let body = Body(model: request.model, input: request.input, generation: request.generation,
            tools: request.tools, toolChoice: request.toolChoice, sessionID: request.sessionID,
            providerOutputItems: request.input.map(\.responses_output_items))
        let encoder = JSONEncoder.osaurusCanonical(prettyPrinted: true)
        guard let data = try? encoder.encode(body) else { return nil }
        return redactInlineImagePayloads(in: String(decoding: data, as: UTF8.self))
    }

    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        debugLog("[ChatEngine] streamChat: start model=\(request.model)")
        let trace = request.ttftTrace
        trace?.mark("chatengine_start")
        let messages = request.messages
        debugLog("[ChatEngine] streamChat: messages count=\(messages.count), fetching remote services")

        // Tool diagnostics: log the final tool list (count + names + choice)
        // immediately before dispatch so silent "model didn't see the tools"
        // failures are easy to triage from logs.
        let toolNames = (request.tools ?? []).map { $0.function.name }.sorted()
        let toolChoiceDesc = request.tool_choice.map { String(describing: $0) } ?? "nil"
        debugLog(
            "[Tools] streamChat model=\(request.model) source=\(inferenceSource) count=\(toolNames.count) choice=\(toolChoiceDesc) names=[\(toolNames.joined(separator: ", "))]"
        )
        trace?.set("toolListSent", String(toolNames.count))

        // Pulled out for logging convenience; the actual dispatch values
        // (incl. these two) live on `dispatch.params`.
        let temperature = request.temperature
        let maxTokens = request.resolvedMaxTokens

        let dispatch = try await prepareDispatch(request: request, trace: trace)
        let params = dispatch.params
        let route = dispatch.route
        debugLog("[ChatEngine] streamChat: route=\(route)")

        switch route {
        case .service(let service, let effectiveModel):
            try checkRouterSpendAuthorization(service: service)
            emitMessageSentIfPrimaryTurn(
                request: request,
                service: service,
                effectiveModel: effectiveModel,
                stream: true
            )

            let source = self.loggedSource
            let warmupPrefill = request.warmupPrefill
            let shouldLogToInsights = Self.shouldLogInferenceToInsights(
                source: source,
                warmupPrefill: warmupPrefill
            )
            // Who is driving this request (agent / session), read on the
            // caller's task — task-locals are invisible inside the detached
            // producer that eventually writes the row.
            let attribution = InsightsService.ActivityAttribution.current()
            // Connection metadata for a remote send (relay/host, endpoint,
            // transport, mode). nil for local routes. Only built when this
            // engine owns the Insights row — HTTP API / P2P rows are logged
            // with their own attribution by HTTPHandler.
            let remoteConn =
                shouldLogToInsights
                ? Self.remoteConnectionInfo(
                    for: service, runAsRemoteAgent: params.runAsRemoteAgent, model: effectiveModel)
                : nil
            // Wire-verification probe: capture the real post-scrub request +
            // raw response bytes for the Insights "Server" toggle. Set the
            // task-local around the stream-open so `RemoteProviderService`
            // snapshots it on producer entry. No probe for local routes.
            let wireProbe: WireTransportProbe? = remoteConn != nil ? WireTransportProbe() : nil

            let innerStream: AsyncThrowingStream<String, Error>
            if let wireProbe {
                innerStream = try await WireTransportProbe.$current.withValue(wireProbe) {
                    try await self.openInnerStream(
                        request: request,
                        messages: messages,
                        service: service,
                        params: params,
                        trace: trace
                    )
                }
            } else {
                innerStream = try await self.openInnerStream(
                    request: request,
                    messages: messages,
                    service: service,
                    params: params,
                    trace: trace
                )
            }

            // Wrap stream to count tokens and log when complete
            let inputTokens = estimateInputTokens(messages)
            let model = Self.loggedModel(
                for: request,
                remoteConn: remoteConn,
                fallback: effectiveModel
            )
            let temp = temperature
            let maxTok = maxTokens
            // Capture the request body up-front so the producer task does not
            // need to retain `request` (a non-Sendable in Swift 6 strict mode).
            let requestBodyJSON =
                shouldLogToInsights ? Self.serializeRequestForLog(request) : nil
            let secretToolWasExposed =
                request.tools?.contains {
                    SecretArgumentScrubber.isSecretSetToolName($0.function.name)
                } ?? false
            // `turnId` is a Sendable UUID, so capturing it (unlike `request`)
            // is safe for the detached producer — correlates the log back to
            // the chat assistant turn for the per-message Insights button.
            let turnId = Self.loggedTurnId(request)
            let parentTurnId = Self.loggedParentTurnId(request)
            let requestId = request.idempotencyKey

            return wrapStreamWithLogging(
                innerStream,
                logEvent: Self.legacyLogEvent,
                source: source,
                turnId: turnId,
                parentTurnId: parentTurnId,
                requestId: requestId,
                model: model,
                inputTokens: inputTokens,
                temperature: temp,
                maxTokens: maxTok,
                requestBodyJSON: requestBodyJSON,
                connection: remoteConn?.info,
                logPath: remoteConn?.path,
                wireProbe: wireProbe,
                secretToolWasExposed: secretToolWasExposed,
                warmupPrefill: warmupPrefill,
                attribution: attribution
            )

        case .none:
            if request.runAsRemoteAgent, request.remoteAgentProviderId != nil {
                throw EngineError(kind: .remoteAgentUnavailable)
            }
            throw EngineError(kind: .modelNotFound(requested: request.model))
        }
    }

    /// Open the underlying service stream (tools vs plain), preserving the
    /// debug/trace breadcrumbs. Factored out of `streamChat` so the caller can
    /// run it inside a `WireTransportProbe.$current` task-local scope for
    /// remote sends without duplicating the dispatch branch.
    private func openInnerStream(
        request: ChatCompletionRequest,
        messages: [ChatMessage],
        service: ModelService,
        params: GenerationParameters,
        trace: TTFTTrace?
    ) async throws -> AsyncThrowingStream<String, Error> {
        if Self.allowsLocalToolDispatch(request.tool_choice),
            let tools = request.tools, !tools.isEmpty, let toolSvc = service as? ToolCapableService
        {
            let stopSequences = request.stop ?? []
            let dispatchToolChoice = Self.localToolChoiceForDispatch(
                request.tool_choice,
                tools: tools
            )
            debugLog("[ChatEngine] streamChat: calling streamWithTools tools=\(tools.count)")
            trace?.mark("chatengine_streamWithTools_start")
            let toolStream = try await toolSvc.streamWithTools(
                messages: messages,
                parameters: params,
                stopSequences: stopSequences,
                tools: tools,
                toolChoice: dispatchToolChoice,
                requestedModel: request.model
            )
            trace?.mark("chatengine_streamWithTools_done")
            debugLog("[ChatEngine] streamChat: streamWithTools returned")
            return toolStream
        } else {
            debugLog("[ChatEngine] streamChat: calling streamDeltas")
            trace?.mark("chatengine_streamDeltas_start")
            let plainStream = try await service.streamDeltas(
                messages: messages,
                parameters: params,
                requestedModel: request.model,
                stopSequences: request.stop ?? []
            )
            trace?.mark("chatengine_streamDeltas_done")
            debugLog("[ChatEngine] streamChat: streamDeltas returned")
            return plainStream
        }
    }

    /// Mode 2 routing primitive: pick the paired agent's `RemoteProviderService`
    /// by its `provider.id`, never by the model string — a stale `selectedModel`
    /// (e.g. a leftover local provider prefix) must not redirect a remote-agent
    /// run to a different provider. `static` and pure over the immutable
    /// `provider` `let`, so it's unit-testable without standing up an engine.
    static func remoteAgentService(
        providerId: UUID,
        in remoteServices: [ModelService]
    ) -> ModelService? {
        remoteServices.first { ($0 as? RemoteProviderService)?.provider.id == providerId }
    }

    /// Build Insights connection + attribution metadata for a remote send so a
    /// remote run shows the real relay/host, endpoint, transport, and mode
    /// instead of a bare, local-looking model badge. Returns nil for local
    /// services (nothing remote to describe). Pure function of the immutable
    /// `RemoteProvider`, so it's safe to call synchronously off the actor.
    static func remoteConnectionInfo(
        for service: ModelService,
        runAsRemoteAgent: Bool,
        model: String? = nil
    ) -> (info: RequestConnectionInfo, path: String)? {
        guard let remote = service as? RemoteProviderService else { return nil }
        let provider = remote.provider
        let isOsaurus = provider.providerType == .osaurus
        // Mode 2 is the native server-side agent run; everything else routed to
        // a remote provider is plain inference (Mode 1).
        let mode: RequestMode = (isOsaurus && runAsRemoteAgent) ? .remoteAgentRun : .remoteInference
        // Native Osaurus peers always ride the Secure Channel; third-party
        // providers go direct (TLS) — see `_streamRemote`'s `secureProvider`.
        let transport: RequestTransport = isOsaurus ? .secureChannel : .direct
        let endpointURL: URL?
        if isOsaurus {
            endpointURL = remote.osaurusEndpointURL(runAsRemoteAgent: runAsRemoteAgent)
        } else if let model, TEEChatTransport.wouldEncrypt(provider: provider, model: model) {
            endpointURL = TEEChatTransport.teeURL(provider: provider, path: "/chat/completions")
        } else if provider.providerType == .osaurusRouter {
            endpointURL = provider.url(for: provider.providerType.chatEndpoint)
        } else {
            endpointURL = provider.url(for: "/chat/completions")
        }
        let info = RequestConnectionInfo(
            providerId: provider.id,
            remoteEndpoint: endpointURL?.absoluteString ?? provider.displayEndpoint,
            transport: transport,
            mode: mode
        )
        return (info, endpointURL?.path ?? "/chat/completions")
    }

    /// Mode 2 honesty: prefer the remote agent's live effective model (carried
    /// on the request) over the local prefixed fallback the picker pinned, so
    /// the Insights row doesn't imply the local Apple model ran. Falls back for
    /// every other route.
    private static func loggedModel(
        for request: ChatCompletionRequest,
        remoteConn: (info: RequestConnectionInfo, path: String)?,
        fallback: String
    ) -> String {
        guard remoteConn?.info.mode == .remoteAgentRun,
            let m = request.remoteAgentLogModel?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            !m.isEmpty
        else { return fallback }
        return m
    }

    private struct StreamLogStats: Sendable {
        let tokenCount: Int?
        let inputTokenCount: Int?
        let stopReason: String?
        var calls: [ResponsesFunctionCall] = []
    }

    /// Provider type alone cannot identify the wire path: model/request
    /// routing may choose Responses, a dynamic Gemini path or a peer run.
    /// Prefer the built URLRequest captured at that boundary.
    static func inferenceLogDestination(
        connection: RequestConnectionInfo?, path: String, endpointURL: URL?
    ) -> (connection: RequestConnectionInfo?, path: String) {
        guard let endpointURL else { return (connection, path) }
        var observed = connection
        observed?.remoteEndpoint = endpointURL.absoluteString
        return (observed, endpointURL.path)
    }

    private enum StreamLogEvent: Sendable {
        case inputTokens(Int)
        case stats(StreamLogStats)
        case reasoning(String)
        case text(String)
        case billing, prefill, artifact, control
        case drainFailure(String)
    }

    private nonisolated static func legacyLogEvent(_ delta: String) -> StreamLogEvent {
        if let count = StreamingInputTokenHint.decode(delta) { return .inputTokens(count) }
        if let stats = StreamingStatsHint.decode(delta) {
            return .stats(StreamLogStats(tokenCount: stats.tokenCount,
                inputTokenCount: stats.inputTokenCount, stopReason: stats.stopReason))
        }
        if let text = StreamingReasoningHint.decode(delta) { return .reasoning(text) }
        if StreamingBillingHint.decode(delta) != nil { return .billing }
        if StreamingPrefillProgressHint.decode(delta) != nil { return .prefill }
        if StreamingArtifactHint.decode(delta) != nil { return .artifact }
        if StreamingToolHint.isSentinel(delta) { return .control }
        return .text(delta)
    }

    private nonisolated static func responsesLogEvent(_ event: ResponsesGenerationEvent) -> StreamLogEvent {
        switch event {
        case .inputTokenCount(let count): return .inputTokens(count)
        case .outputTextDelta(let text): return .text(text)
        case .reasoningDelta(let text): return .reasoning(text)
        case .prefillProgress: return .prefill
        case .billing: return .billing
        case .artifacts: return .artifact
        case .responseCompleted(let completion):
            return .stats(StreamLogStats(tokenCount: completion.tokenCount,
                inputTokenCount: completion.inputTokenCount,
                stopReason: completion.status == .cancelled ? "cancelled" : completion.stopReason,
                calls: completion.dispatchableFunctionCalls))
        case .drainFailed(let message): return .drainFailure(message)
        default: return .control
        }
    }

    /// Completion observation and consumer cancellation compete at one
    /// transition boundary. A cancellation that wins cannot be undone by
    /// buffered terminal metadata arriving before producer.cancel() runs.
    final class StreamLoggingLifecycle: Sendable {
        struct Snapshot: Sendable {
            var terminalStatsObserved = false
            var consumerCancelledBeforeTerminal = false
        }

        private let state = OSAllocatedUnfairLock(initialState: Snapshot())

        func observeTerminalStats() {
            state.withLock { $0.terminalStatsObserved = true }
        }

        /// Atomically commit the cancellation decision before side effects
        /// (logging or task cancellation) can give the producer time to finish.
        func consumerDidCancel() -> Bool {
            state.withLock { value in
                guard !value.terminalStatsObserved else { return false }
                value.consumerCancelledBeforeTerminal = true
                return true
            }
        }

        func snapshot() -> Snapshot { state.withLock { $0 } }
    }

    /// Wraps an async stream to count output tokens and log on completion.
    /// Uses Task.detached to avoid actor isolation deadlocks when consumed from MainActor.
    /// Properly handles cancellation via onTermination handler to prevent orphaned tasks.
    private func wrapStreamWithLogging<Element: Sendable>(
        _ inner: AsyncThrowingStream<Element, Error>,
        logEvent: @escaping @Sendable (Element) -> StreamLogEvent,
        source: InferenceSource,
        turnId: UUID? = nil,
        parentTurnId: UUID? = nil,
        requestId: String? = nil,
        model: String,
        inputTokens: Int,
        temperature: Float?,
        maxTokens: Int?,
        requestBodyJSON: String? = nil,
        requestBodyJSONProvider: (@Sendable () -> String?)? = nil,
        connection: RequestConnectionInfo? = nil,
        logPath: String? = nil,
        wireProbe: WireTransportProbe? = nil,
        secretToolWasExposed: Bool = false,
        warmupPrefill: Bool = false,
        attribution: InsightsService.ActivityAttribution = .none
    ) -> AsyncThrowingStream<Element, Error> {
        let (stream, continuation) = AsyncThrowingStream<Element, Error>.makeStream()
        let shouldLogToInsights = Self.shouldLogInferenceToInsights(
            source: source,
            warmupPrefill: warmupPrefill
        )

        // vMLX emits the authoritative stats event before it performs its
        // synchronous GPU drain and cache persistence.  The HTTP writer is
        // allowed to finish the client-visible response as soon as it sees
        // those stats, which can drop this wrapping stream while the producer
        // is still unwinding the final upstream iteration.  Treating that
        // narrow window as a client cancellation aborts the engine-owned
        // drain and leaves the following request contending with unfinished
        // Metal/cache work.  This lock-backed latch distinguishes that normal
        // terminal race from a real pre-terminal disconnect.
        let lifecycle = StreamLoggingLifecycle()

        // Capture the background-task id at construction time (still on
        // the parent task) so the detached producer below can forward
        // token-usage deltas to `BackgroundTaskManager.recordUsage(...)`
        // for mid-stream budget enforcement (spec §11.3). Task-local
        // values are not visible inside `Task.detached` blocks, so the
        // capture has to happen here.
        let bgId = ChatExecutionContext.currentBackgroundId
        // Forward the input-token count once on stream start. It's a
        // single fixed value and we want budget overruns to fire as
        // soon as the request lands, not only after output streams.
        let initialInputTokens = inputTokens
        if let bgId, initialInputTokens > 0 {
            Task { @MainActor in
                BackgroundTaskManager.shared.recordUsage(
                    backgroundId: bgId,
                    tokensInDelta: initialInputTokens
                )
            }
        }

        // Create the producer task and store reference for cancellation
        // IMPORTANT: Use Task.detached to run on cooperative thread pool instead of
        // ChatEngine actor's executor. This prevents deadlocks when the MainActor
        // consumes this stream while waiting for actor-isolated yields.
        let producerTask = Task.detached(priority: .userInitiated) {
            // Mark the chat generation as in-flight so background paths
            // (notably `MemoryService.distillSession` via
            // `DistillationCoordinator`) can defer until the user's
            // chat completes — see InferenceLoadCoordinator's header
            // for the OOM/jetsam rationale on heavy MLX core models.
            // The begin/end calls form a refcount so multiple
            // concurrent chat windows are tracked correctly.
            await InferenceLoadCoordinator.shared.beginChatGeneration()
            defer {
                // `defer` can't be async; fire-and-forget the actor
                // hop. Decrementing slightly after the producer task
                // returns is fine — distillation's idle waiter doesn't
                // care about microsecond accuracy.
                Task { await InferenceLoadCoordinator.shared.endChatGeneration() }
            }

            // Capture the MLX error sequence before generation so we can tell
            // whether a (swallowed) MLX C++ forward-pass error fired during
            // this stream and surface it instead of finishing blank.
            let mlxErrorEpoch = MLXErrorRecovery.errorSequence()

            let startTime = Date()
            // Estimates remain useful for conservative live budget charging;
            // only runtime/provider counts belong in persisted usage fields.
            var outputTokenCount = 0
            var authoritativeInputTokens: Int?
            var authoritativeOutputTokens: Int?
            var reportedInputTokens = initialInputTokens
            func recordInputTokens(_ count: Int) {
                authoritativeInputTokens = count
                // The estimate was charged at admission. Only add newly known
                // input work; never refund a budget reservation mid-request.
                if let bgId, count > reportedInputTokens {
                    let delta = count - reportedInputTokens
                    reportedInputTokens = count
                    Task { @MainActor in
                        BackgroundTaskManager.shared.recordUsage(backgroundId: bgId, tokensInDelta: delta)
                    }
                }
            }
            // Track the last cumulative output-token count we forwarded
            // to `BackgroundTaskManager.recordUsage` so we only ever
            // post the delta. Provider-emitted `StreamingStatsHint`
            // payloads are cumulative; the text-delta fallback
            // increments per chunk — both feed into this counter so
            // mid-stream budget enforcement sees a monotonically
            // growing total without double-counting either source.
            var reportedOutputTokens = 0
            var deltaCount = 0
            var statsHintCount = 0
            var reasoningHintCount = 0
            var toolHintCount = 0
            var billingHintCount = 0
            var prefillHintCount = 0
            var finishReason: InferenceLog.FinishReason = .stop
            var errorMsg: String? = nil
            var toolInvocation: (name: String, args: String)? = nil
            var parsedToolNames: [String] = []
            var lastDeltaTime = startTime
            // Accumulate the streamed assistant text so the Insights Response
            // tab can show what was produced. Only retained when logging is
            // active (chatUI) and capped soft via maxBodySize on storage.
            // Only accumulate streamed text when we'll actually log it
            // (Chat UI source). HTTP API requests are logged by HTTPHandler
            // with the upstream body, so accumulating here would just waste
            // memory as the buffer grows with the stream.
            let shouldAccumulate = shouldLogToInsights
            var responseAccumulator = ""

            print("[Osaurus][Stream] Starting stream wrapper for model: \(model)")

            do {
                for try await element in inner {
                    let event = logEvent(element)
                    if case .inputTokens(let count) = event {
                        recordInputTokens(count)
                        continuation.yield(element)
                        continue
                    }
                    if case .stats(let stats) = event {
                        if let count = stats.inputTokenCount { recordInputTokens(count) }
                        lifecycle.observeTerminalStats()
                        statsHintCount += 1
                        if let count = stats.tokenCount {
                            authoritativeOutputTokens = count
                            outputTokenCount = count
                        }
                        // Stats hint carries the authoritative cumulative
                        // output-token count from the model runtime. Push
                        // only the delta since our last report so we
                        // don't double-count the text-delta estimates
                        // accumulated below.
                        if let bgId, outputTokenCount > reportedOutputTokens {
                            let outDelta = outputTokenCount - reportedOutputTokens
                            reportedOutputTokens = outputTokenCount
                            Task { @MainActor in
                                BackgroundTaskManager.shared.recordUsage(
                                    backgroundId: bgId,
                                    tokensOutDelta: outDelta
                                )
                            }
                        }
                        if let stopReason = stats.stopReason,
                            let loggedReason = InferenceLog.FinishReason(rawValue: stopReason)
                        {
                            finishReason = loggedReason
                        }
                        if !stats.calls.isEmpty {
                            parsedToolNames = stats.calls.map(\.name)
                            if let first = stats.calls.first { toolInvocation = (first.name, first.arguments) }
                            finishReason = .toolCalls
                        }
                        continuation.yield(element)
                        continue
                    }

                    // Check for task cancellation to allow early termination
                    if Task.isCancelled {
                        print("[Osaurus][Stream] Task cancelled after \(deltaCount) deltas")
                        break
                    }

                    if case .reasoning(let reasoning) = event {
                        deltaCount += 1
                        reasoningHintCount += 1
                        let estimated = TokenEstimator.estimate(reasoning)
                        outputTokenCount += estimated
                        if let bgId, estimated > 0 {
                            reportedOutputTokens += estimated
                            Task { @MainActor in
                                BackgroundTaskManager.shared.recordUsage(
                                    backgroundId: bgId,
                                    tokensOutDelta: estimated
                                )
                            }
                        }
                        continuation.yield(element)
                        continue
                    }

                    if case .billing = event {
                        billingHintCount += 1
                        continuation.yield(element)
                        continue
                    }

                    if case .prefill = event {
                        prefillHintCount += 1
                        continuation.yield(element)
                        continue
                    }

                    // Artifacts returned by a teammate's host (Mode 2): pass
                    // through for `ChatSession` to import; not tokens.
                    if case .artifact = event {
                        continuation.yield(element)
                        continue
                    }

                    // Pass through tool-hint sentinels without counting as tokens
                    if case .control = event {
                        toolHintCount += 1
                        continuation.yield(element)
                        continue
                    }

                    if case .drainFailure(let message) = event {
                        finishReason = .error
                        errorMsg = message
                        continuation.yield(element)
                        continue
                    }
                    guard case .text(let delta) = event else { continue }
                    deltaCount += 1
                    let now = Date()
                    let timeSinceStart = now.timeIntervalSince(startTime)
                    let timeSinceLastDelta = now.timeIntervalSince(lastDeltaTime)
                    lastDeltaTime = now

                    // Log every 50th delta or if there's a long gap (potential freeze indicator)
                    if deltaCount % 50 == 1 || timeSinceLastDelta > 2.0 {
                        print(
                            "[Osaurus][Stream] Delta #\(deltaCount): +\(String(format: "%.2f", timeSinceStart))s total, gap=\(String(format: "%.3f", timeSinceLastDelta))s, len=\(delta.count)"
                        )
                    }

                    if shouldAccumulate {
                        responseAccumulator.append(delta)
                    }

                    // Estimate tokens: each delta chunk is roughly proportional to tokens
                    // More accurate: count whitespace-separated words, or use tokenizer
                    let estimated = TokenEstimator.estimate(delta)
                    outputTokenCount += estimated
                    // Forward the per-delta estimate to the budget
                    // tracker as well; if a stats hint later arrives
                    // with a higher cumulative count, the gap will be
                    // pushed in the hint branch above. The local
                    // `reportedOutputTokens` watermark prevents this
                    // text-delta path and the hint path from
                    // double-counting against each other.
                    if let bgId, estimated > 0 {
                        reportedOutputTokens += estimated
                        Task { @MainActor in
                            BackgroundTaskManager.shared.recordUsage(
                                backgroundId: bgId,
                                tokensOutDelta: estimated
                            )
                        }
                    }
                    continuation.yield(element)
                }

                let totalTime = Date().timeIntervalSince(startTime)
                let sentinelCount =
                    statsHintCount + toolHintCount + billingHintCount + prefillHintCount
                let zeroDeltaClassification =
                    deltaCount == 0
                    ? (sentinelCount > 0 ? "sentinel-only" : "empty")
                    : "non-empty"
                print(
                    "[Osaurus][Stream] Stream completed: \(deltaCount) content/reasoning deltas in \(String(format: "%.2f", totalTime))s classification=\(zeroDeltaClassification) reasoning=\(reasoningHintCount) stats=\(statsHintCount) toolHints=\(toolHintCount) billingHints=\(billingHintCount) prefillHints=\(prefillHintCount)"
                )

                // A blank stream that coincides with a fresh MLX C++ error is
                // almost certainly that error (the global handler swallowed the
                // would-be fatalError, so generation just produced nothing).
                // Surface it as a failed stream rather than an empty success.
                if Task.isCancelled, !lifecycle.snapshot().terminalStatsObserved {
                    finishReason = .cancelled
                    continuation.finish(throwing: CancellationError())
                } else if deltaCount == 0, let mlxErr = MLXErrorRecovery.errorSince(mlxErrorEpoch) {
                    print("[Osaurus][Stream] Empty stream after MLX error: \(mlxErr)")
                    finishReason = .error
                    errorMsg = mlxErr
                    continuation.finish(throwing: MLXForwardPassError(message: mlxErr))
                } else {
                    continuation.finish()
                }
            } catch let invs as ServiceToolInvocations {
                print("[Osaurus][Stream] Tool invocations (batch): count=\(invs.invocations.count)")
                parsedToolNames = invs.invocations.map(\.toolName)
                if let first = invs.invocations.first {
                    toolInvocation = (first.toolName, first.jsonArguments)
                }
                finishReason = .toolCalls
                continuation.finish(throwing: invs)
            } catch let inv as ServiceToolInvocation {
                print("[Osaurus][Stream] Tool invocation: \(inv.toolName)")
                parsedToolNames = [inv.toolName]
                toolInvocation = (inv.toolName, inv.jsonArguments)
                finishReason = .toolCalls
                continuation.finish(throwing: inv)
            } catch {
                if let usage = ResponsesToolChoiceContract.rejectedCompletionUsage(in: error) {
                    // Validation withheld the successful completion event, not
                    // the work already measured by the runtime/provider. Keep
                    // the error and account for those counts using the same
                    // monotonic budget rule as an accepted terminal above.
                    lifecycle.observeTerminalStats()
                    if let count = usage.inputTokens { recordInputTokens(count) }
                    if let count = usage.outputTokens {
                        authoritativeOutputTokens = count
                        outputTokenCount = count
                        if let bgId, count > reportedOutputTokens {
                            let delta = count - reportedOutputTokens
                            reportedOutputTokens = count
                            Task { @MainActor in
                                BackgroundTaskManager.shared.recordUsage(backgroundId: bgId, tokensOutDelta: delta)
                            }
                        }
                    }
                }
                // Check if this is a CancellationError (expected when consumer stops)
                if Task.isCancelled || error is CancellationError {
                    print("[Osaurus][Stream] Stream cancelled after \(deltaCount) deltas")
                    if !lifecycle.snapshot().terminalStatsObserved { finishReason = .cancelled }
                    continuation.finish(throwing: CancellationError())
                } else {
                    print("[Osaurus][Stream] Stream error after \(deltaCount) deltas: \(error.localizedDescription)")
                    finishReason = .error
                    errorMsg = error.localizedDescription
                    continuation.finish(throwing: error)
                }
            }

            // A terminal event may already be buffered when the consumer
            // cancels. Keep any real measured usage, but do not turn that
            // pre-terminal cancellation race into a natural-stop log.
            if lifecycle.snapshot().consumerCancelledBeforeTerminal { finishReason = .cancelled }

            // Log once for every terminal outcome, including cancellation.
            // HTTP requests are logged by HTTPHandler instead.
            if shouldLogToInsights {
                let durationMs = Date().timeIntervalSince(startTime) * 1000
                let toolCallsLog = toolInvocation.map {
                    [
                        ToolCallLog(
                            name: $0.name,
                            arguments: SecretArgumentScrubber.recordedArguments(
                                toolName: $0.name,
                                argumentsJSON: $0.args
                            )
                        )
                    ]
                }

                // Snapshot the real wire bytes (post-scrub request + raw
                // pre-unscrub response) so the Insights "Server" toggle shows
                // exactly what crossed the network — e.g. the Mode 2
                // `/agents/{addr}/run` body with `model:"default"`. nil for
                // local routes (no probe).
                let wireSnapshot = wireProbe?.snapshot()
                let destination = Self.inferenceLogDestination(
                    connection: connection, path: logPath ?? "/chat/completions",
                    endpointURL: wireProbe?.acceptedRequestEndpointURL ?? wireProbe?.requestEndpointURL
                )

                InsightsService.logInference(
                    source: source,
                    turnId: turnId,
                    parentTurnId: parentTurnId,
                    requestId: requestId,
                    model: model,
                    inputTokens: authoritativeInputTokens,
                    outputTokens: authoritativeOutputTokens,
                    inputTokenSource: .reported,
                    outputTokenSource: .reported,
                    durationMs: durationMs,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    toolCalls: toolCallsLog,
                    finishReason: finishReason,
                    errorMessage: errorMsg,
                    requestBody: requestBodyJSON ?? requestBodyJSONProvider?(),
                    responseBody: Self.streamResponseBody(
                        accumulated: responseAccumulator,
                        toolInvocation: toolInvocation
                    ),
                    wireRequestBody: wireSnapshot?.request,
                    wireResponseBody: Self.wireResponseBodyForLog(
                        wireSnapshot?.response,
                        parsedToolNames: parsedToolNames,
                        secretToolWasExposed: secretToolWasExposed
                    ),
                    wireResponseTruncated: wireSnapshot?.truncated,
                    connection: destination.connection,
                    path: destination.path,
                    privacy: wireProbe?.privacyOutcome,
                    agentId: attribution.agentId,
                    agentName: attribution.agentName,
                    sessionId: attribution.sessionId,
                    workflowRunId: attribution.workflowRunId,
                    workflowNodeId: attribution.workflowNodeId,
                    taskId: attribution.taskId
                )
            }
        }

        // Set up termination handler to cancel the producer task when consumer stops consuming
        // This ensures proper cleanup when the UI task is cancelled or completes early
        continuation.onTermination = { @Sendable termination in
            switch termination {
            case .cancelled:
                if !lifecycle.consumerDidCancel() {
                    // Logical generation is complete.  Keep the producer
                    // alive long enough to drain the runtime-owned terminal
                    // work; the vMLX solo lease and Metal gate are released
                    // only after that drain finishes.
                    print("[Osaurus][Stream] Consumer closed after terminal stats - draining producer")
                } else {
                    print("[Osaurus][Stream] Consumer cancelled before terminal stats - stopping producer task")
                    producerTask.cancel()
                }
            case .finished:
                // Normal completion, producer should already be done
                break
            @unknown default:
                producerTask.cancel()
            }
        }

        return stream
    }

    /// A dropped consumer is an actual inference cancellation only before the
    /// runtime's authoritative terminal-stats event.  After that event the
    /// producer owns a short GPU/cache drain which must be allowed to finish.
    /// Kept pure and internal so the boundary cannot regress unnoticed.
    nonisolated static func shouldCancelProducerOnConsumerCancellation(
        terminalStatsObserved: Bool
    ) -> Bool {
        !terminalStatsObserved
    }

    func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        let startTime = Date()
        let messages = request.messages
        let inputTokens = estimateInputTokens(messages)
        let temperature = request.temperature
        let maxTokens = request.resolvedMaxTokens
        let shouldLogToInsights = Self.shouldLogInferenceToInsights(
            source: loggedSource,
            warmupPrefill: request.warmupPrefill
        )
        // Capture the request body once so all four downstream log paths
        // (text-only, text-with-tools, tool-calls batch, tool-calls single)
        // surface the same prompt + tools in the Insights detail pane.
        let requestBodyJSON =
            shouldLogToInsights ? Self.serializeRequestForLog(request) : nil
        let requestId = request.idempotencyKey
        let attribution = InsightsService.ActivityAttribution.current()
        // Carry the caller's `ttftTrace` through to non-streaming requests
        // for parity with `streamChat` — useful when an HTTP route runs the
        // same `request.ttftTrace` across both code paths.
        let dispatch = try await prepareDispatch(request: request, trace: request.ttftTrace)
        let params = dispatch.params
        let route = dispatch.route

        let created = Int(Date().timeIntervalSince1970)
        let responseId =
            "chatcmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))"

        switch route {
        case .service(let service, let effectiveModel):
            try checkRouterSpendAuthorization(service: service)
            emitMessageSentIfPrimaryTurn(
                request: request,
                service: service,
                effectiveModel: effectiveModel,
                stream: false
            )

            // Remote connection metadata + Mode 2 model honesty, mirroring the
            // streaming path so non-streamed chatUI rows are equally honest
            // about relay/host/mode. (Wire-body capture stays on the streaming
            // path, which is what the chat surface actually drives.)
            let remoteConn =
                shouldLogToInsights
                ? Self.remoteConnectionInfo(
                    for: service, runAsRemoteAgent: params.runAsRemoteAgent, model: effectiveModel)
                : nil
            let loggedModel = Self.loggedModel(
                for: request,
                remoteConn: remoteConn,
                fallback: effectiveModel
            )
            let loggedPath = remoteConn?.path ?? "/chat/completions"

            // Match the streaming path — register the chat generation
            // for the lifetime of the LLM dispatch so distillation can
            // defer. Detached fire-and-forget for the end-decrement
            // mirrors the streaming wrapper above.
            await InferenceLoadCoordinator.shared.beginChatGeneration()
            defer {
                Task { await InferenceLoadCoordinator.shared.endChatGeneration() }
            }
            // Capture the MLX error sequence so a blank, error-coincident
            // response is surfaced as a thrown error (→ HTTP 500 / failed
            // chunk) instead of an empty 200.
            let mlxErrorEpoch = MLXErrorRecovery.errorSequence()
            var resolvedInputTokens = inputTokens
            var resolvedInputTokenSource: RequestLog.TokenCountSource = .estimated
            // If tools were provided and the service supports them, use the message-based API
            if Self.allowsLocalToolDispatch(request.tool_choice),
                let tools = request.tools, !tools.isEmpty, let toolSvc = service as? ToolCapableService
            {
                let stopSequences = request.stop ?? []
                let dispatchToolChoice = Self.localToolChoiceForDispatch(
                    request.tool_choice,
                    tools: tools
                )
                // Decode tok/s for the step, captured from the streamWithTools
                // stats hint. Held OUTSIDE the `do` so the tool-call `catch`
                // (which builds the response via `makeToolCallResponse`) can
                // thread it into `usage` — the value is otherwise lost when the
                // stream throws to surface the tool call, which is why tool-call
                // turns historically reported no tok/s.
                var toolStepTokensPerSecond: Double?
                var toolStepTokenCount: Int?
                var toolStepCachedInputTokens: Int?
                var toolStepLogprobs: [LocalStreamTokenLogprob] = []
                var text = ""
                var reasoning = ""
                do {
                    let stream = try await toolSvc.streamWithTools(
                        messages: messages,
                        parameters: params,
                        stopSequences: stopSequences,
                        tools: tools,
                        toolChoice: dispatchToolChoice,
                        requestedModel: request.model
                    )
                    var terminalStopReason = "stop"
                    for try await delta in stream {
                        try Task.checkCancellation()
                        if let count = StreamingInputTokenHint.decode(delta) {
                            resolvedInputTokens = count
                            resolvedInputTokenSource = .reported
                            continue
                        }
                        if let stats = StreamingStatsHint.decode(delta) {
                            if let count = stats.inputTokenCount {
                                resolvedInputTokens = count
                                resolvedInputTokenSource = .reported
                            }
                            toolStepTokensPerSecond = stats.tokensPerSecond
                            toolStepTokenCount = stats.tokenCount
                            toolStepCachedInputTokens =
                                stats.cachedInputTokenCount ?? toolStepCachedInputTokens
                            if let stopReason = stats.stopReason, !stopReason.isEmpty {
                                terminalStopReason = stopReason
                            }
                            continue
                        }
                        if let logprobItems = StreamingLogprobsHint.decode(delta) {
                            toolStepLogprobs.append(contentsOf: logprobItems)
                            continue
                        }
                        if let reasoningDelta = StreamingReasoningHint.decode(delta) {
                            reasoning += reasoningDelta
                            continue
                        }
                        if StreamingToolHint.isSentinel(delta) { continue }
                        text += delta
                    }
                    if text.isEmpty, reasoning.isEmpty,
                        let mlxErr = MLXErrorRecovery.errorSince(mlxErrorEpoch)
                    {
                        throw MLXForwardPassError(message: mlxErr)
                    }
                    if Self.requiresLocalToolCall(dispatchToolChoice) {
                        let preview = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        throw NSError(
                            domain: "OsaurusToolChoice",
                            code: 422,
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "The model did not produce a valid required tool call.",
                                "model": effectiveModel,
                                "tool_choice": String(describing: dispatchToolChoice),
                                "suppressed_content_preview": String(preview.prefix(160)),
                            ]
                        )
                    }
                    let outputTokens = toolStepTokenCount ?? TokenEstimator.estimate(text + reasoning)
                    let choice = ChatChoice(
                        index: 0,
                        message: ChatMessage(
                            role: "assistant",
                            content: text,
                            tool_calls: nil,
                            tool_call_id: nil,
                            reasoning_content: reasoning.isEmpty ? nil : reasoning
                        ),
                        finish_reason: terminalStopReason,
                        logprobs: toolStepLogprobs.isEmpty ? nil : ChatLogprobs(from: toolStepLogprobs)
                    )
                    let usage = Usage(
                        prompt_tokens: resolvedInputTokens,
                        completion_tokens: outputTokens,
                        total_tokens: resolvedInputTokens + outputTokens,
                        tokens_per_second: toolStepTokensPerSecond,
                        prompt_tokens_details: Usage.cachedPromptDetails(
                            toolStepCachedInputTokens, promptTokens: resolvedInputTokens)
                    )

                    let response = ChatCompletionResponse(
                        id: responseId,
                        created: created,
                        model: effectiveModel,
                        choices: [choice],
                        usage: usage,
                        system_fingerprint: nil
                    )

                    // Log the inference (only for Chat UI - HTTP requests are logged by HTTPHandler)
                    if shouldLogToInsights {
                        let durationMs = Date().timeIntervalSince(startTime) * 1000
                        InsightsService.logInference(
                            source: loggedSource,
                            turnId: Self.loggedTurnId(request),
                            parentTurnId: Self.loggedParentTurnId(request),
                            requestId: requestId,
                            model: loggedModel,
                            inputTokens: resolvedInputTokens,
                            outputTokens: outputTokens,
                            inputTokenSource: resolvedInputTokenSource,
                            outputTokenSource: toolStepTokenCount == nil ? .estimated : .reported,
                            durationMs: durationMs,
                            temperature: temperature,
                            maxTokens: maxTokens,
                            finishReason: RequestLog.FinishReason(rawValue: terminalStopReason) ?? .stop,
                            requestBody: requestBodyJSON,
                            responseBody: Self.serializeResponseForLog(response),
                            connection: remoteConn?.info,
                            path: loggedPath,
                            agentId: attribution.agentId,
                            agentName: attribution.agentName,
                            sessionId: attribution.sessionId,
                            workflowRunId: attribution.workflowRunId,
                            workflowNodeId: attribution.workflowNodeId,
                            taskId: attribution.taskId
                        )
                    }

                    return response
                } catch let invs as ServiceToolInvocations {
                    return Self.makeToolCallResponse(
                        invocations: invs.invocations,
                        responseId: responseId,
                        created: created,
                        effectiveModel: effectiveModel,
                        inputTokens: resolvedInputTokens,
                        inputTokenSource: resolvedInputTokenSource,
                        startTime: startTime,
                        inferenceSource: loggedSource,
                        temperature: temperature,
                        maxTokens: maxTokens,
                        tokensPerSecond: toolStepTokensPerSecond,
                        completionTokens: toolStepTokenCount,
                        cachedInputTokens: toolStepCachedInputTokens,
                        content: params.collectCompleteToolResponse && !text.isEmpty ? text : nil,
                        reasoningContent: params.collectCompleteToolResponse && !reasoning.isEmpty ? reasoning : nil,
                        turnId: Self.loggedTurnId(request),
                        parentTurnId: Self.loggedParentTurnId(request),
                        requestId: requestId,
                        requestBodyJSON: requestBodyJSON,
                        tools: tools,
                        connection: remoteConn?.info,
                        logPath: loggedPath,
                        warmupPrefill: request.warmupPrefill,
                        attribution: attribution
                    )
                } catch let inv as ServiceToolInvocation {
                    return Self.makeToolCallResponse(
                        invocations: [inv],
                        responseId: responseId,
                        created: created,
                        effectiveModel: effectiveModel,
                        inputTokens: resolvedInputTokens,
                        inputTokenSource: resolvedInputTokenSource,
                        startTime: startTime,
                        inferenceSource: loggedSource,
                        temperature: temperature,
                        maxTokens: maxTokens,
                        tokensPerSecond: toolStepTokensPerSecond,
                        completionTokens: toolStepTokenCount,
                        cachedInputTokens: toolStepCachedInputTokens,
                        content: params.collectCompleteToolResponse && !text.isEmpty ? text : nil,
                        reasoningContent: params.collectCompleteToolResponse && !reasoning.isEmpty ? reasoning : nil,
                        turnId: Self.loggedTurnId(request),
                        parentTurnId: Self.loggedParentTurnId(request),
                        requestId: requestId,
                        requestBodyJSON: requestBodyJSON,
                        tools: tools,
                        connection: remoteConn?.info,
                        logPath: loggedPath,
                        warmupPrefill: request.warmupPrefill,
                        attribution: attribution
                    )
                }
            }

            // Fallback to plain generation (no tools). Use the streaming
            // service path even for non-streaming HTTP so the terminal stats
            // sentinel preserves vmlx's authoritative token count and stop
            // reason (`length` vs natural `stop`).
            let stopSequences = request.stop ?? []
            let stream = try await service.streamDeltas(
                messages: messages,
                parameters: params,
                requestedModel: request.model,
                stopSequences: stopSequences
            )
            var text = ""
            var reasoning = ""
            var collectedLogprobs: [LocalStreamTokenLogprob] = []
            var terminalStopReason = "stop"
            var authoritativeOutputTokens: Int?
            var authoritativeTokensPerSecond: Double?
            var authoritativeCachedInputTokens: Int?
            for try await delta in stream {
                try Task.checkCancellation()
                if let count = StreamingInputTokenHint.decode(delta) {
                    resolvedInputTokens = count
                    resolvedInputTokenSource = .reported
                    continue
                }
                if let stats = StreamingStatsHint.decode(delta) {
                    if let count = stats.inputTokenCount {
                        resolvedInputTokens = count
                        resolvedInputTokenSource = .reported
                    }
                    authoritativeOutputTokens = stats.tokenCount
                    authoritativeTokensPerSecond = stats.tokensPerSecond
                    authoritativeCachedInputTokens =
                        stats.cachedInputTokenCount ?? authoritativeCachedInputTokens
                    if let stopReason = stats.stopReason, !stopReason.isEmpty {
                        terminalStopReason = stopReason
                    }
                    continue
                }
                if let logprobItems = StreamingLogprobsHint.decode(delta) {
                    collectedLogprobs.append(contentsOf: logprobItems)
                    continue
                }
                if let reasoningDelta = StreamingReasoningHint.decode(delta) {
                    reasoning += reasoningDelta
                    continue
                }
                if StreamingToolHint.isSentinel(delta) { continue }
                text += delta
            }
            if text.isEmpty, reasoning.isEmpty,
                let mlxErr = MLXErrorRecovery.errorSince(mlxErrorEpoch)
            {
                throw MLXForwardPassError(message: mlxErr)
            }
            let outputTokens = authoritativeOutputTokens ?? TokenEstimator.estimate(text + reasoning)
            let choice = ChatChoice(
                index: 0,
                message: ChatMessage(
                    role: "assistant",
                    content: text,
                    tool_calls: nil,
                    tool_call_id: nil,
                    reasoning_content: reasoning.isEmpty ? nil : reasoning
                ),
                finish_reason: terminalStopReason,
                logprobs: collectedLogprobs.isEmpty ? nil : ChatLogprobs(from: collectedLogprobs)
            )
            let usage = Usage(
                prompt_tokens: resolvedInputTokens,
                completion_tokens: outputTokens,
                total_tokens: resolvedInputTokens + outputTokens,
                tokens_per_second: authoritativeTokensPerSecond,
                prompt_tokens_details: Usage.cachedPromptDetails(
                    authoritativeCachedInputTokens, promptTokens: resolvedInputTokens)
            )

            let response = ChatCompletionResponse(
                id: responseId,
                created: created,
                model: effectiveModel,
                choices: [choice],
                usage: usage,
                system_fingerprint: nil
            )

            // Log the inference (only for Chat UI - HTTP requests are logged by HTTPHandler)
            if shouldLogToInsights {
                let durationMs = Date().timeIntervalSince(startTime) * 1000
                InsightsService.logInference(
                    source: loggedSource,
                    turnId: Self.loggedTurnId(request),
                    parentTurnId: Self.loggedParentTurnId(request),
                    requestId: requestId,
                    model: loggedModel,
                    inputTokens: resolvedInputTokens,
                    outputTokens: outputTokens,
                    inputTokenSource: resolvedInputTokenSource,
                    outputTokenSource: authoritativeOutputTokens == nil ? .estimated : .reported,
                    durationMs: durationMs,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    finishReason: RequestLog.FinishReason(rawValue: terminalStopReason) ?? .stop,
                    requestBody: requestBodyJSON,
                    responseBody: Self.serializeResponseForLog(response),
                    connection: remoteConn?.info,
                    path: loggedPath,
                    agentId: attribution.agentId,
                    agentName: attribution.agentName,
                    sessionId: attribution.sessionId,
                    workflowRunId: attribution.workflowRunId,
                    workflowNodeId: attribution.workflowNodeId,
                    taskId: attribution.taskId
                )
            }

            return response
        case .none:
            if request.runAsRemoteAgent, request.remoteAgentProviderId != nil {
                throw EngineError(kind: .remoteAgentUnavailable)
            }
            throw EngineError(kind: .modelNotFound(requested: request.model))
        }
    }

    // MARK: - Remote Provider Services

}

typealias AgentReasoningRepairHandler = @Sendable (
    _ model: String, _ choices: AgentGenerationReasoningChoices, _ settings: AgentGenerationSettings
) async -> [String]

/// Saved agent reasoning from another model that translated cleanly onto the routed one.
private struct AgentReasoningRepair: Error {
    let settings: AgentGenerationSettings

    /// Swap only the agent-provenance reasoning fields; explicit turn values stay.
    func applied(to request: ResponsesInferenceRequest) -> ResponsesInferenceRequest {
        guard let original = request.context.agentReasoningDefaults else { return request }
        var repaired = request
        if original.enableThinking != nil || repaired.generation.enableThinking == nil {
            repaired.generation.enableThinking = settings.enableThinking
        }
        if original.reasoningEffort != nil || repaired.generation.reasoningEffort == nil {
            repaired.generation.reasoningEffort = settings.reasoningEffort
        }
        repaired.context.agentReasoningDefaults = AgentReasoningDefaults(settings: settings)
        return repaired
    }
}
