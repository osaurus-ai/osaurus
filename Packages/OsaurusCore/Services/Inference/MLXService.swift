//
//  MLXService.swift
//  osaurus
//
//  Migrated to Swift 6 actors; delegates runtime state to ModelManager/ModelRuntime.
//

import Combine
import Foundation
@preconcurrency import MLXLMCommon
#if canImport(TrexLM)
import TrexLM
#endif

/// Lightweight reference to a local MLX model (name + repo id)
private struct LocalModelRef {
    let name: String
    let modelId: String
}

actor MLXService: ToolCapableService, ResponsesGenerationService {

    enum OneShotError: Error, Equatable, LocalizedError {
        case outputTruncated

        var errorDescription: String? {
            "The local model reached its output limit before completing the response"
        }
    }

    /// Shared instance for convenience (actor is stateless, delegates to ModelRuntime.shared)
    static let shared = MLXService()

    struct RuntimePolicyError: Error, LocalizedError, Sendable {
        let modelName: String
        let issues: [String]

        var errorDescription: String? {
            let detail = issues.joined(separator: "; ")
            return "Request is blocked by local MLX runtime policy for \(modelName): \(detail)"
        }
    }

    nonisolated var id: String { "mlx" }

    // MARK: - Availability / Routing

    nonisolated func isAvailable() -> Bool {
        return !Self.getAvailableModels().isEmpty
    }

    nonisolated func handles(requestedModel: String?) -> Bool {
        let trimmed = (requestedModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return Self.findModel(named: trimmed) != nil
    }

    // MARK: - Static discovery wrappers (delegate to ModelManager)

    nonisolated static func getAvailableModels() -> [String] {
        return ModelManager.installedModelNames()
    }

    fileprivate nonisolated static func findModel(named name: String) -> LocalModelRef? {
        if let installed = ModelManager.findInstalledMLXModel(named: name), !installed.isDecision,
            !installed.isEmbedding,
            let found = ModelManager.findInstalledModel(named: name) {
            return LocalModelRef(name: found.name, modelId: found.id)
        }
        return nil
    }

    // MARK: - ModelService

    func streamDeltas(
        messages: [ChatMessage],
        parameters: GenerationParameters,
        requestedModel: String?,
        stopSequences: [String]
    ) async throws -> AsyncThrowingStream<String, Error> {
        let model = try selectModel(requestedName: requestedModel)
        let parameters = try Self.structuredParameters(
            parameters,
            model: model.name,
            modelId: model.modelId
        )
        try Self.validateRuntimePolicy(
            modelName: model.name,
            modelId: model.modelId,
            messages: messages,
            parameters: parameters,
            tools: [],
            runtime: ServerRuntimeSettingsStore.snapshot()
        )
        let hasSchema = parameters.responseSchema != nil
        do {
            let stream = try await ModelRuntime.shared.streamWithTools(
                messages: messages,
                parameters: parameters,
                stopSequences: hasSchema ? [] : stopSequences,
                tools: [],
                toolChoice: nil,
                modelId: model.modelId,
                modelName: model.name
            )
            guard hasSchema else { return stream }
            return Self.mappingStructuredFailures(stream, model: model.name)
        } catch {
            guard hasSchema else { throw error }
            throw Self.mapStructuredFailure(error, model: model.name)
        }
    }

    // MARK: - Structured output (workflow nodes)

    /// Turn a workflow node's `responseSchema` into the engine's
    /// grammar-constrained request. The schema goes to vmlx in the same
    /// strict wire form every cloud provider receives, so
    /// `StructuredOutputSchema.decode` reads one shape regardless of
    /// backend. The engine rejects a request whose prompt opens a reasoning
    /// envelope rather than letting a caller coerce it, so when the caller
    /// expressed no reasoning preference the model's own non-reasoning
    /// template switch is selected; an explicit `disableThinking` or
    /// `reasoningEffort` is left alone. Nothing is added to the prompt.
    nonisolated static func structuredParameters(
        _ parameters: GenerationParameters,
        model: String,
        modelId: String? = nil,
        modelDirectory: URL? = nil
    ) throws -> GenerationParameters {
        guard let schema = parameters.responseSchema else { return parameters }
        var out = parameters
        do {
            out.jsonSchema = try StructuredOutputSchema.localWire(schema)
        } catch {
            throw StructuredOutputError.unsupportedModel(
                model: model, reason: "the node output schema could not be encoded: \(error.localizedDescription)")
        }
        if out.modelOptions["disableThinking"] == nil, out.modelOptions["reasoningEffort"] == nil {
            let resolvedId = modelId ?? model
            let shouldDisableThinking: Bool
            if let inspection = trexBundleInspectionIfSelected(
                modelId: resolvedId,
                modelName: model,
                modelDirectory: modelDirectory
            ) {
                // TREX rejects `disableThinking` when the active template
                // exposes no thinking on/off control; inject it only when the
                // bundle actually supports toggleable thinking.
                shouldDisableThinking =
                    inspection.reasoning.supportsThinking
                    && inspection.reasoning.hasEnableThinkingKwarg
            } else if let dir = modelDirectory
                ?? LocalReasoningCapability.localDirectory(forModelId: resolvedId)
                ?? localModelDirectory(modelId: resolvedId)
            {
                shouldDisableThinking = LocalReasoningCapability.detect(at: dir).supportsThinking
            } else {
                // Unknown / unscanned target (e.g. unit tests without an
                // on-disk bundle): preserve existing default behavior.
                shouldDisableThinking = true
            }
            if shouldDisableThinking {
                out.modelOptions["disableThinking"] = .bool(true)
            }
        }
        return out
    }

    /// Whether a runtime error means the request could not be prepared for
    /// constrained decoding (unsupported tokenizer, active reasoning
    /// envelope, schema outside the engine's subset). Asking again with the
    /// same model changes nothing, so these become the non-retryable
    /// `StructuredOutputError.unsupportedModel`. Decoding-stage failures
    /// (length exhaustion before the matcher accepted a stop token) pass
    /// through and stay retryable under the node's retry policy.
    nonisolated static func mapStructuredFailure(_ error: Error, model: String) -> Error {
        if let engine = error as? ChatEngine.EngineError, case .invalidStructuredOutput(let reason) = engine.kind {
            return StructuredOutputError.unsupportedModel(model: model, reason: reason)
        }
        if let failure = error as? MLXLMCommon.GenerationFailure, failure.stage == .preparation {
            return StructuredOutputError.unsupportedModel(model: model, reason: failure.cause)
        }
        #if canImport(TrexLM)
            if let trexError = error as? TrexError {
                switch trexError {
                case .InvalidArgument(let message, _, _), .Unsupported(let message, _, _):
                    return StructuredOutputError.unsupportedModel(model: model, reason: message)
                default:
                    break
                }
            }
        #endif
        return error
    }

    private nonisolated static func mappingStructuredFailures(
        _ upstream: AsyncThrowingStream<String, Error>, model: String
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await delta in upstream { continuation.yield(delta) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: mapStructuredFailure(error, model: model))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func generateOneShot(
        messages: [ChatMessage],
        parameters: GenerationParameters,
        requestedModel: String?
    ) async throws -> String {
        let stream = try await streamDeltas(
            messages: messages,
            parameters: parameters,
            requestedModel: requestedModel,
            stopSequences: []
        )
        return try await Self.collectOneShot(stream, parameters: parameters)
    }

    nonisolated static func collectOneShot(
        _ stream: AsyncThrowingStream<String, Error>, parameters: GenerationParameters
    ) async throws -> String {
        var out = ""
        var stopReason: String?
        for try await s in stream {
            // `streamDeltas` wraps `ModelRuntime.streamWithTools`, which
            // encodes non-token events (reasoning, stats, tool calls) as
            // in-band `\u{FFFE}…` sentinel strings so the SSE/NDJSON writer
            // can peel them off and route to their own response channels.
            // For non-streaming `chat/completions` the caller wants a plain
            // text answer; concatenating sentinels verbatim made them leak
            // into `content` — e.g. a reasoning model's thought content
            // arrived as
            // `"\u{FFFE}reasoning:thought…\u{FFFE}stats:80;8.83"` embedded
            // in the response. Skip every delta that starts with the
            // sentinel marker; `StreamingToolHint.isSentinel` covers
            // tool/args/done, reasoning, stats, and any future sentinel
            // that adheres to the `\u{FFFE}` prefix contract.
            if let stats = StreamingStatsHint.decode(s) {
                stopReason = stats.stopReason
                if parameters.auxiliaryCacheIntent,
                    ProcessInfo.processInfo.environment["OSAURUS_UTILITY_GENERATION_TRACE"] == "1"
                {
                    // Diagnostic metrics only: never log utility prompts, answers or reasoning.
                    let row = "[osaurus][utility-generation] tokens=\(stats.tokenCount) "
                        + "tokens_per_second=\(stats.tokensPerSecond) "
                        + "prefill_tokens_per_second=\(stats.prefillTokensPerSecond ?? 0) "
                        + "stop=\(stats.stopReason ?? "unknown")\n"
                    RuntimeDiagnostics.write(Data(row.utf8))
                }
                continue
            }
            if StreamingToolHint.isSentinel(s) { continue }
            out += s
        }
        // Drain first so a real upstream error takes precedence over terminal
        // stats. Reasoning-only truncation is incomplete even without visible text.
        if parameters.requireCompleteOutput {
            if stopReason == "length" { throw OneShotError.outputTruncated }
            if stopReason == "cancelled" { throw CancellationError() }
        }
        return out
    }

    /// Stream a completion from a raw prompt, bypassing the chat template.
    /// Backs the OpenAI-legacy `/v1/completions` endpoint (FIM autocomplete).
    func streamRawCompletion(
        prompt: String,
        parameters: GenerationParameters,
        requestedModel: String?,
        stopSequences: [String]
    ) async throws -> AsyncThrowingStream<String, Error> {
        let model = try selectModel(requestedName: requestedModel)
        try Self.validateRuntimePolicy(
            modelName: model.name,
            modelId: model.modelId,
            messages: [],
            parameters: parameters,
            tools: [],
            runtime: ServerRuntimeSettingsStore.snapshot()
        )
        return try await ModelRuntime.shared.streamRawText(
            prompt: prompt,
            parameters: parameters,
            stopSequences: stopSequences,
            modelId: model.modelId,
            modelName: model.name
        )
    }

    // MARK: - Message-based Tool-capable bridge

    func respondWithTools(
        messages: [ChatMessage],
        parameters: GenerationParameters,
        stopSequences: [String],
        tools: [Tool],
        toolChoice: ToolChoiceOption?,
        requestedModel: String?
    ) async throws -> String {
        let model = try selectModel(requestedName: requestedModel)
        try Self.validateRuntimePolicy(
            modelName: model.name,
            modelId: model.modelId,
            messages: messages,
            parameters: parameters,
            tools: tools,
            runtime: ServerRuntimeSettingsStore.snapshot()
        )
        return try await ModelRuntime.shared.respondWithTools(
            messages: messages,
            parameters: parameters,
            stopSequences: stopSequences,
            tools: tools,
            toolChoice: toolChoice,
            modelId: model.modelId,
            modelName: model.name
        )
    }

    func streamWithTools(
        messages: [ChatMessage],
        parameters: GenerationParameters,
        stopSequences: [String],
        tools: [Tool],
        toolChoice: ToolChoiceOption?,
        requestedModel: String?
    ) async throws -> AsyncThrowingStream<String, Error> {
        let model = try selectModel(requestedName: requestedModel)
        try Self.validateRuntimePolicy(
            modelName: model.name,
            modelId: model.modelId,
            messages: messages,
            parameters: parameters,
            tools: tools,
            runtime: ServerRuntimeSettingsStore.snapshot()
        )
        return try await ModelRuntime.shared.streamWithTools(
            messages: messages,
            parameters: parameters,
            stopSequences: stopSequences,
            tools: tools,
            toolChoice: toolChoice,
            modelId: model.modelId,
            modelName: model.name
        )
    }

    func streamResponses(
        messages: [ChatMessage],
        parameters: GenerationParameters,
        stopSequences: [String],
        tools: [Tool],
        toolChoice: ToolChoiceOption?,
        requestedModel: String?
    ) async throws -> AsyncThrowingStream<ResponsesGenerationEvent, Error> {
        let model = try selectModel(requestedName: requestedModel)
        try Self.validateRuntimePolicy(
            modelName: model.name,
            modelId: model.modelId,
            messages: messages,
            parameters: parameters,
            tools: tools,
            runtime: ServerRuntimeSettingsStore.snapshot()
        )
        let events = try await ModelRuntime.shared.streamResponseEvents(
            messages: messages,
            parameters: parameters,
            stopSequences: stopSequences,
            tools: tools,
            toolChoice: toolChoice,
            modelId: model.modelId,
            modelName: model.name
        )
        return ResponsesGenerationStream.native(
            events.events,
            waitForProducerDrain: events.waitForProducerDrain
        )
    }

    // MARK: - Runtime cache management

    func cachedRuntimeSummaries() async -> [ModelRuntime.ModelCacheSummary] {
        await ModelRuntime.shared.cachedModelSummaries()
    }

    /// User-initiated cache eviction must never leave its control spinning
    /// forever behind a leaked or still-owned lease. Runtime teardown remains
    /// fail-closed: on timeout the model stays resident and the UI receives
    /// `false`, so it can explain that the model is still in use.
    @discardableResult
    func unloadRuntimeModel(
        named name: String,
        leaseDrainTimeoutSeconds: Double = 5
    ) async -> Bool {
        // Route chat-owned work through the same lifecycle cancellation as the
        // visible Stop control before cancelling the runtime producer. Without
        // this bridge, ChatSession sees a normal end-of-stream, schedules its
        // successful-run warm-up, and immediately reloads the model.
        await MainActor.run {
            ChatWindowManager.shared.prepareSessionsForExplicitModelUnload(named: name)
        }
        return await ModelRuntime.shared.unload(
            name: name,
            leaseDrainTimeoutSeconds: leaseDrainTimeoutSeconds
        )
    }

    func clearRuntimeCache() async {
        await ModelRuntime.shared.clearAll(cause: .manual)
    }

    // MARK: - Helpers

    private func selectModel(requestedName: String?) throws -> LocalModelRef {
        let trimmed = (requestedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NSError(
                domain: "MLXService",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Requested model is required"]
            )
        }
        if let m = Self.findModel(named: trimmed) {
            return m
        }
        throw NSError(
            domain: "MLXService",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: "Requested model not found: \(trimmed)"]
        )
    }

    static func validateRuntimePolicy(
        modelName: String,
        modelId: String,
        messages: [ChatMessage],
        parameters: GenerationParameters,
        tools: [Tool],
        runtime: VMLXServerRuntimeSettings,
        modelDirectory: URL? = nil
    ) throws {
        let modalities = requestedModalities(
            messages: messages,
            parameters: parameters,
            tools: tools
        )
        let request = ModelRuntimeCapabilityRequest(modalities: modalities)
        let serverResult = runtime.validateRequest(
            request,
            capabilitySnapshot: nil,
            unknownPolicy: .allowUnknown
        )

        var issues = serverResult.issues.map { $0.message }
        let trexInspection = trexBundleInspectionIfSelected(
            modelId: modelId,
            modelName: modelName,
            modelDirectory: modelDirectory
        )
        let mediaModalities: Set<ModelRuntimeRequestModality> = [.vision, .video, .audio]
        if !modalities.isDisjoint(with: mediaModalities) {
            if let trexInspection {
                if modalities.contains(.vision), !trexInspection.modalities.vision {
                    issues.append("Image input is not supported by this model bundle.")
                }
                if modalities.contains(.video), !trexInspection.modalities.video {
                    issues.append("Video input is not supported by this model bundle.")
                }
                if modalities.contains(.audio), !trexInspection.modalities.audio {
                    issues.append("Audio input is not supported by this model bundle.")
                }
            } else {
                let mediaDescriptor = mediaCapabilityDescriptor(
                    modelId: modelId,
                    modelDirectory: modelDirectory
                )
                let media = mediaDescriptor.capabilities
                if modalities.contains(.vision), !media.supportsImage {
                    issues.append(mediaDescriptor.descriptor(for: .image).reason)
                }
                if modalities.contains(.video), !media.supportsVideo {
                    issues.append(mediaDescriptor.descriptor(for: .video).reason)
                }
                if modalities.contains(.audio), !media.supportsAudio {
                    issues.append(mediaDescriptor.descriptor(for: .audio).reason)
                }
            }
        }
        if !tools.isEmpty,
            !supportsLocalToolCalling(
                modelName: modelName,
                modelId: modelId,
                modelDirectory: modelDirectory
            )
        {
            issues.append("Model capability detection reports tool calling as unsupported.")
        }
        // Production-serving block consults the capability ledger: the seed
        // rule reproduces the old hardcoded ZAYA1-VL JANGTQ_K check exactly,
        // and a measured `productionServing: pass` record (e.g. a future
        // gauntlet run proving a fixed bundle) can clear it without a
        // release. See `ModelCapabilityLedger`.
        if let blockReason = ModelCapabilityLedger.productionServingBlockReason(
            modelName: modelName, modelId: modelId)
        {
            issues.append(blockReason)
        }

        if !issues.isEmpty {
            throw RuntimePolicyError(modelName: modelName, issues: issues)
        }
    }

    nonisolated static func supportsLocalToolCalling(
        modelName: String,
        modelId: String,
        modelDirectory: URL? = nil
    ) -> Bool {
        let combined = "\(modelName) \(modelId)"
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
        if combined.contains("gemma_3n") || combined.contains("gemma3n") {
            return false
        }

        // VibeThinker-3B is a qwen2 reasoning fine-tune. Its chat_template is the
        // standard Qwen2.5 Hermes tool template, so format detection would mark it
        // tool-capable — but in practice it reasons at length and then wraps the
        // (otherwise-correct) call in a hallucinated `<assemble>` tag instead of
        // `<tool_call>`, so nothing parses. Treat it as text/reasoning-only.
        if combined.contains("vibethinker") {
            return false
        }

        // DeepSeek-OCR / Unlimited-OCR / Unlimited-SVG (`model_type: deepseekocr`,
        // `deepseek_vl_v2`) are specialized raster-to-text / raster-to-SVG VLMs
        // with no chat template or tool-calling protocol.
        if combined.contains("unlimited_svg") || combined.contains("unlimited_ocr")
            || combined.contains("deepseek_ocr") || combined.contains("deepseekocr")
        {
            return false
        }

        if ModelFamilyNames.isStepFamily(modelName) || ModelFamilyNames.isStepFamily(modelId) {
            // Step 3.7 tool parsing/template selection is owned by the pinned
            // vMLX runtime. Do not block request preflight on large external
            // bundle metadata reads before vMLX can load the model.
            return true
        }
        if isKnownTextOnlyJANGRuntimeFamily(modelId: modelId) {
            // MiMo/N2 JANG and JANGTQ tool parsing/template selection is owned
            // by the pinned vMLX runtime. Keep Osaurus request preflight from
            // synchronously walking large or symlinked model bundles before
            // vMLX can load and validate the actual runtime contract.
            return true
        }
        if ModelFamilyNames.isGemmaFamily(modelName) || ModelFamilyNames.isGemmaFamily(modelId) {
            // Gemma/Gemma4 tool parser/template selection is owned by vMLX.
            // Avoid synchronous external-bundle metadata reads on text/tool
            // preflight; media requests are gated separately above.
            return true
        }

        if let directory = modelDirectory ?? localModelDirectory(modelId: modelId) {
            if let inspection = trexBundleInspectionIfSelected(
                modelId: modelId,
                modelName: modelName,
                modelDirectory: directory
            ) {
                return inspection.supportedEngines.contains(.trex)
                    && !inspection.modalities.embedding
                    && !inspection.modalities.decision
                    && inspection.supportsTools
            }
            if let format = resolvedToolCallFormat(in: directory) {
                return format != nil
            }
            if LocalRuntimeBackends.isTrexLinked,
                let inspector = LocalRuntimeBackends.trexBundleInspector,
                let inspection = try? inspector.inspect(directory: directory)
            {
                return inspection.supportedEngines.contains(.trex)
                    && !inspection.modalities.embedding
                    && !inspection.modalities.decision
                    && inspection.supportsTools
            }
        }

        // Unknown/local-unscanned bundles remain permissive; vmlx still owns
        // parsing for supported models. Explicitly known unsupported families
        // are blocked above so the API does not leak template/tool markers.
        return true
    }

    private nonisolated static func trexBundleInspectionIfSelected(
        modelId: String,
        modelName: String,
        modelDirectory: URL?
    ) -> LocalBundleInspection? {
        guard LocalRuntimeBackends.isTrexTextAvailable,
            let inspector = LocalRuntimeBackends.trexBundleInspector,
            LocalRuntimeBackendStore.shared.resolvedEngine(
                for: .text,
                modelId: modelId,
                modelName: modelName
            ) == .trex
        else { return nil }
        let dir =
            modelDirectory
            ?? ModelManager.findInstalledMLXModel(named: modelId)?.localDirectory
            ?? localModelDirectory(modelId: modelId)
        guard let dir else { return nil }
        return try? inspector.inspect(directory: dir)
    }

    private nonisolated static func localModelDirectory(modelId: String) -> URL? {
        let parts = modelId.split(separator: "/").map(String.init)
        let base = DirectoryPickerService.effectiveModelsDirectory()
        let url = parts.reduce(base) { $0.appendingPathComponent($1, isDirectory: true) }
        let resolved = url.resolvingSymlinksInPath()
        if FileManager.default.fileExists(
            atPath: resolved.appendingPathComponent("config.json").path
        ) {
            return resolved
        }
        if FileManager.default.fileExists(atPath: resolved.path),
            LocalRuntimeBackends.isTrexLinked,
            LocalRuntimeBackends.trexBundleInspector?.canLoad(directory: resolved) == true
        {
            return resolved
        }
        // Fall back to externally-discovered bundles (HF cache, LM Studio).
        return ExternalModelLocator.path(forId: modelId)
    }

    private nonisolated static func resolvedToolCallFormat(in directory: URL) -> ToolCallFormat?? {
        if let jangData = try? Data(contentsOf: directory.appendingPathComponent("jang_config.json")),
            let explicit = explicitToolFormat(inJangConfig: jangData)
        {
            return explicit
        }

        guard
            let configData = try? Data(contentsOf: directory.appendingPathComponent("config.json")),
            let modelType = modelType(inConfig: configData)
        else {
            return nil
        }
        let normalizedType = modelType.lowercased().replacingOccurrences(of: "-", with: "_")
        if normalizedType == "deepseekocr" || normalizedType == "deepseek_vl_v2" {
            return .some(nil)
        }
        // `ToolCallFormat.infer` returns nil to mean "no model-specific format —
        // use the default JSON `<tool_call>{…}</tool_call>` parser" (its
        // documented contract), NOT "tools unsupported". Base Qwen3
        // (`model_type == "qwen3"`) has no dedicated infer case and lands here;
        // folding nil into the default `.json` format keeps the supports-check
        // from misreading a tool-capable default-format model as unsupported.
        // Genuinely tool-less families (e.g. gemma3n) are gated by name in
        // `supportsLocalToolCalling` before this is ever consulted.
        return ToolCallFormat.infer(from: modelType, configData: configData) ?? .json
    }

    private nonisolated static func explicitToolFormat(inJangConfig data: Data) -> ToolCallFormat?? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let capabilities = root["capabilities"] as? [String: Any]
        if capabilities?["supports_tools"] as? Bool == false {
            return .some(nil)
        }
        let candidates: [Any?] = [
            capabilities?["tool_parser"],
            ((root["chat"] as? [String: Any])?["tool_calling"] as? [String: Any])?["parser"],
            ((root["chat"] as? [String: Any])?["tool_calling"] as? [String: Any])?["dialect"],
            ((root["chat"] as? [String: Any])?["tool_calling"] as? [String: Any])?["format"],
            (root["tool_calling"] as? [String: Any])?["parser"],
            (root["tool_calling"] as? [String: Any])?["dialect"],
            (root["tool_calling"] as? [String: Any])?["format"],
        ]
        for candidate in candidates {
            // `format` can contain an example wire payload rather than a parser
            // identifier. Unknown names must fall through to the next stamp or
            // model-type inference, not become an explicit tool prohibition.
            if let raw = candidate as? String,
                let format = ToolCallFormat.fromCapabilityName(raw)
            {
                return .some(format)
            }
        }
        return nil
    }

    private nonisolated static func modelType(inConfig data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let text = root["text_config"] as? [String: Any],
            let modelType = text["model_type"] as? String,
            !modelType.isEmpty
        {
            return modelType
        }
        if let modelType = root["model_type"] as? String, !modelType.isEmpty {
            return modelType
        }
        return nil
    }

    private nonisolated static func requestedModalities(
        messages: [ChatMessage],
        parameters: GenerationParameters,
        tools: [Tool]
    ) -> Set<ModelRuntimeRequestModality> {
        var modalities: Set<ModelRuntimeRequestModality> = [.text]
        if messages.contains(where: { !$0.imageUrls.isEmpty }) {
            modalities.insert(.vision)
        }
        if messages.contains(where: { !$0.videoUrls.isEmpty }) {
            modalities.insert(.video)
        }
        if messages.contains(where: { !$0.audioInputs.isEmpty }) {
            modalities.insert(.audio)
        }
        if !tools.isEmpty {
            modalities.insert(.tools)
        }
        if requestUsesReasoning(parameters) {
            modalities.insert(.reasoning)
        }
        return modalities
    }

    private nonisolated static func requestUsesReasoning(
        _ parameters: GenerationParameters
    ) -> Bool {
        if let disableThinking = parameters.modelOptions["disableThinking"]?.boolValue {
            return !disableThinking
        }
        guard let rawEffort = parameters.modelOptions["reasoningEffort"]?.stringValue else {
            return false
        }
        let effort =
            rawEffort
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !effort.isEmpty else { return false }
        switch effort {
        case "none", "off", "disabled", "false", "no_think", "nothink", "instruct", "chat":
            return false
        default:
            return true
        }
    }

    private nonisolated static func mediaCapabilities(
        modelId: String
    ) -> ModelMediaCapabilities.Capabilities {
        mediaCapabilityDescriptor(modelId: modelId).capabilities
    }

    private nonisolated static func mediaCapabilityDescriptor(
        modelId: String,
        modelDirectory: URL? = nil
    ) -> ModelMediaCapabilities.Descriptor {
        let localDirectory =
            modelDirectory
            // A model discovered in the HF cache, LM Studio, or a custom model
            // folder does NOT live under the app's models directory, so
            // rebuilding its path from `effectiveModelsDirectory()` yields a
            // path that does not exist. That fell through to the name-only
            // descriptor, which infers capability from the model ID — so a
            // bundle whose config.json declares a vision tower was refused
            // with "Image input is not advertised" while the picker, which
            // reads the scan record, badged it "Vision" and happily accepted
            // the attachment. Ask the locator where the bundle actually is.
            ?? ExternalModelLocator.path(forId: modelId)
            ?? modelId.split(separator: "/").map(String.init).reduce(
                DirectoryPickerService.effectiveModelsDirectory()
            ) {
                $0.appendingPathComponent($1, isDirectory: true)
            }
        if FileManager.default.fileExists(atPath: localDirectory.path) {
            return ModelMediaCapabilities.descriptor(directory: localDirectory, modelId: modelId, refresh: true)
        }
        return ModelMediaCapabilities.descriptor(modelId: modelId)
    }

    private nonisolated static func isKnownTextOnlyJANGRuntimeFamily(modelId: String) -> Bool {
        let normalized = modelId.lowercased().replacingOccurrences(of: "_", with: "-")
        guard normalized.contains("jang") else { return false }
        if normalized.contains("-vl") || normalized.contains("omni") {
            return false
        }
        return normalized.contains("mimo-v2.5")
            || normalized.contains("nex-n2-pro")
    }

    private nonisolated static func isKnownMediaTextOnlyJANGRuntimeFamily(modelId: String) -> Bool {
        let normalized = modelId.lowercased().replacingOccurrences(of: "_", with: "-")
        guard normalized.contains("jang") else { return false }
        if normalized.contains("-vl") || normalized.contains("omni") {
            return false
        }
        return normalized.contains("mimo-v2.5")
    }
}
