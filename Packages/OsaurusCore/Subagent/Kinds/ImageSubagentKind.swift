//
//  ImageSubagentKind.swift
//  OsaurusCore — Subagent framework
//
//  The native-image subagent kind that serves the single `image` tool:
//  generate when `source_paths` is empty, edit when it is set. Resolves the
//  configured local image model (separate gen vs edit defaults), runs the job
//  through `NativeImageJobCoordinator`, bridges the job's live progress onto the
//  shared `SubagentFeed`, and hands back the same compact image payload the
//  inline-render bridge already reads.
//
//  `modelSource = .dedicatedConfigured` but the image residency handoff is NOT
//  run by the host middleware (`makeHandoff()` stays the passthrough default).
//  The coordinator must unload the chat model INSIDE its own detached producer
//  task — a chat-turn cancel (which the unload itself can trigger) must not
//  cascade into the engine drain and lose the image. Moving the unload into the
//  host's chat-turn-task `around` would reintroduce that cancel cascade, so the
//  coordinator stays the residency authority for images and the host only owns
//  the guard, feed, result, and telemetry.
//
//  Model divergence (deliberate): `image` is the ONE kind that does NOT use the
//  standard per-agent model picker. Its capability sets
//  `supportsModelOverride = false`, so it is NOT a `SubagentModelResolution`
//  client and AgentsView does not render the shared override row for it. Instead
//  it owns a dedicated model system — separate gen vs edit ids
//  (`imageGenerationModelId` / `imageEditModelId`), resolved via
//  `SubagentToolVisibility.effectiveImageModel`, with their own readiness +
//  "first ready" fallback and the coordinator-owned residency above. The
//  chat-driven kinds (computer_use, spawn) instead share
//  `subagentModelOverrides` → `effectiveSubagentModel` → `SubagentModelResolution`.
//

import Combine
import Foundation

/// Parsed, validated `image` tool arguments. `sourcePaths` non-empty selects
/// edit mode (`source_paths` → edit); empty selects generation.
struct ImageJobParams: Sendable {
    var prompt: String
    var sourcePaths: [String]
    var model: String?
    var negativePrompt: String?
    var width: Int?
    var height: Int?
    var aspectRatio: String? = nil
    var resolution: String? = nil
    var background: String? = nil
    var task: String? = nil
    var thinkingLevel: String? = nil
    var turbo: Bool? = nil
    var promptOptimizer: Bool? = nil
    var creativity: String? = nil
    var intensity: Int? = nil
    var complexity: Int? = nil
    var movement: Int? = nil
    var steps: Int?
    var guidance: Float?
    var strength: Float?
    var seed: UInt64?
    var numImages: Int?
    var seeds: [UInt64]? = nil
    var batchSize: Int? = nil
    var sampler: String? = nil
    var scheduler: String? = nil
    var shift: Float? = nil
    var previewInterval: Int? = nil
    var previewMaxPixel: Int? = nil
    var adapters: [ImageAdapterParameters] = []

    /// `source_paths` present → edit an existing image; otherwise generate.
    var isEdit: Bool { !sourcePaths.isEmpty }
}

final class ImageSubagentKind: SubagentKind, @unchecked Sendable {
    let capability = SubagentCapabilityRegistry.image

    private var params: ImageJobParams
    private let argumentsJSON: String
    private var resolvedTarget: MediaModelTarget?
    private var selectedMediaModel: MediaModelInfo?

    init(params: ImageJobParams, argumentsJSON: String) {
        self.params = params
        self.argumentsJSON = argumentsJSON
    }

    var feedTitle: String {
        let trimmed = params.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = params.isEdit ? "image edit" : "image"
        let body = trimmed.count > 72 ? String(trimmed.prefix(72)) + "…" : trimmed
        return body.isEmpty ? prefix : "\(prefix): \(body)"
    }

    // MARK: - Model resolution (reject-before-evict)

    func resolveModel(_ scope: SubagentScope) async throws -> ResolvedModel {
        let config = SubagentConfigurationStore.snapshot()
        // Per-agent image enable + model (no global master switch): Default /
        // main chat → its own image switch + configured model; a custom agent →
        // its own `imageEnabled` toggle + per-agent model, resolved from the
        // launching agent (`scope`). A nil model falls through to the resolver's
        // first-ready-model fallback below.
        let isDefault = scope.agentId == Agent.defaultId
        let settings = await MainActor.run {
            AgentManager.shared.agent(for: scope.agentId)?.settings
        }
        let imageAllowed = SubagentToolVisibility.imageAvailable(
            isDefault: isDefault,
            config: config,
            perAgentEnabled: settings?.imageEnabled ?? false
        )
        guard imageAllowed || scope.isGrantedByWorkflow(capability) else {
            throw SubagentError.denied(
                params.isEdit
                    ? "Image edit is not enabled for this agent."
                    : "Image generation is not enabled for this agent."
            )
        }
        let modelKind: SubagentModelKind = params.isEdit ? .imageEdit : .imageGeneration
        let configured = SubagentToolVisibility.effectiveImageModel(
            isEdit: params.isEdit,
            isDefault: isDefault,
            config: config,
            settings: settings
        )
        if !params.isEdit {
            let configuredTarget =
                isDefault ? config.defaultImageGenerationTarget : settings?.imageGenerationTarget
            let candidates = await MainActor.run {
                ModelPickerItemCache.shared.items.imageGenerationDelegateCandidates
            }
            let selected: ModelPickerItem?
            if let requested = params.model {
                let matches = candidates.filter {
                    $0.id == requested
                        || $0.mediaModel?.target.modelID == requested
                        || ($0.source.isImageGeneration && $0.id == requested)
                }
                selected = matches.count == 1 ? matches[0] : nil
            } else if let configuredTarget {
                selected = candidates.first {
                    ($0.mediaModel?.target ?? MediaModelTarget(backend: .local, modelID: $0.id))
                        == configuredTarget
                }
            } else {
                selected = candidates.first
            }
            guard let selected else {
                throw SubagentError.unavailable("No configured image generation model is available.")
            }
            let target =
                selected.mediaModel?.target
                ?? MediaModelTarget(backend: .local, modelID: selected.id)
            if target.backend != .local, params.seeds != nil || params.batchSize != nil || (params.numImages ?? 1) != 1
                || params.sampler != nil || params.scheduler != nil || params.shift != nil
                || params.previewInterval != nil || params.previewMaxPixel != nil || !params.adapters.isEmpty {
                throw SubagentError.unavailable("Explicit batches and sampling controls require a local image model.")
            }
            if target.backend == .local {
                // Canonical identity is from installed ImageModelInfo, copied
                // into the picker; it is independent of a renamed directory.
                try prepareLocalParameters(canonical: selected.imageCanonicalName,
                    defaultGuidance: selected.imageDefaultGuidance)
            }
            resolvedTarget = target
            selectedMediaModel = selected.mediaModel
            return ResolvedModel(
                name: selected.displayName,
                id: selected.id,
                isLocal: target.backend == .local
            )
        }
        if params.isEdit {
            let editCandidates = await MainActor.run {
                ModelPickerItemCache.shared.items.imageEditDelegateCandidates
            }
            let selectedRemoteEdit: ModelPickerItem? = {
                if let requested = params.model {
                    let matches = editCandidates.filter {
                        $0.id == requested || $0.mediaModel?.target.modelID == requested
                    }
                    if matches.count == 1, matches[0].mediaModel?.target.backend != .local {
                        return matches[0]
                    }
                    return nil
                }
                if let configured {
                    if let hit = editCandidates.first(where: {
                        ($0.id == configured || $0.mediaModel?.target.modelID == configured)
                            && $0.mediaModel?.target.backend != .local
                    }) {
                        return hit
                    }
                }
                return nil
            }()
            if let selected = selectedRemoteEdit, let media = selected.mediaModel {
                try validateRemoteParameters(constraints: media.constraints)
                resolvedTarget = media.target
                selectedMediaModel = media
                return ResolvedModel(
                    name: selected.displayName,
                    id: selected.id,
                    isLocal: false
                )
            }
            do {
                let models = try await ImageGenerationService.shared.availableModels()
                let model = try NativeImageJobModelResolver.resolve(
                    requested: params.model,
                    configured: configured,
                    available: models,
                    kind: modelKind
                )
                if let info = models.first(where: { $0.id == model }) {
                    try prepareLocalParameters(canonical: info.canonicalName,
                        defaultGuidance: info.defaultGuidance)
                }
                resolvedTarget = MediaModelTarget(backend: .local, modelID: model)
                return ResolvedModel(name: model, id: model, isLocal: true)
            } catch ImageGenerationError.invalidRequest(let message) {
                throw SubagentError.invalidArgs(message: message)
            } catch {
                // Fall back to a connected remote image edit model when no local edit model is installed.
                if params.model == nil,
                    let fallback = editCandidates.first(where: { $0.mediaModel?.target.backend != .local }),
                    let media = fallback.mediaModel
                {
                    try validateRemoteParameters(constraints: media.constraints)
                    resolvedTarget = media.target
                    selectedMediaModel = media
                    return ResolvedModel(
                        name: fallback.displayName,
                        id: fallback.id,
                        isLocal: false
                    )
                }
                throw SubagentError.unavailable(String(describing: error))
            }
        }
        // Unreachable: `!params.isEdit` returned above.
        throw SubagentError.unavailable("No configured image model is available.")
    }

    private func validateRemoteParameters(constraints: MediaModelConstraints) throws {
        if params.seeds != nil || params.batchSize != nil || (params.numImages ?? 1) != 1
            || params.sampler != nil || params.scheduler != nil || params.shift != nil
            || params.previewInterval != nil || params.previewMaxPixel != nil || !params.adapters.isEmpty
        {
            throw SubagentError.unavailable("Explicit batches and sampling controls require a local image model.")
        }
        let normalizedTask = params.task?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if params.isEdit {
            let allowsSources =
                constraints.supportsImageEdit || (normalizedTask == "upscale" && constraints.supportsUpscale)
            if !allowsSources {
                throw SubagentError.unavailable("The selected remote image model does not support editing.")
            }
            if let maxSources = constraints.maxSourceImages, params.sourcePaths.count > maxSources {
                throw SubagentError.invalidArgs(
                    message: "source_paths exceeds the selected model's limit of \(maxSources) images",
                    field: "source_paths"
                )
            }
        }
    }

    static func buildRemoteImageRequest(
        params: ImageJobParams,
        target: MediaModelTarget,
        constraints: MediaModelConstraints,
        sourceImages: [MediaSourceImage] = []
    ) -> MediaImageGenerationRequest {
        let usesPixelDimensions =
            constraints.aspectRatios.isEmpty && constraints.resolutions.isEmpty
        let usesSamplerControls =
            constraints.defaultSteps != nil || constraints.maxSteps != nil
            || (constraints.backgrounds.isEmpty && constraints.tasks.isEmpty)
        return MediaImageGenerationRequest(
            target: target,
            prompt: params.prompt,
            negativePrompt: params.negativePrompt,
            width: usesPixelDimensions ? params.width : nil,
            height: usesPixelDimensions ? params.height : nil,
            aspectRatio: params.aspectRatio ?? constraints.defaultAspectRatio ?? constraints.aspectRatios.first,
            resolution: params.resolution ?? constraints.defaultResolution ?? constraints.resolutions.first,
            quality: constraints.defaultQuality ?? constraints.qualities.first,
            background: params.background ?? constraints.defaultBackground,
            task: params.task,
            thinkingLevel: params.thinkingLevel ?? constraints.defaultThinkingLevel,
            sourceImages: sourceImages,
            steps: constraints.defaultSteps == nil && constraints.maxSteps == nil ? nil : params.steps,
            guidance: usesSamplerControls ? params.guidance.map(Double.init) : nil,
            seed: usesSamplerControls ? params.seed.flatMap { Int(exactly: $0) } : nil,
            // Tool artifact enrichment currently displays one media
            // artifact per call; never bill for hidden variants.
            count: 1,
            format: .png,
            turbo: params.turbo,
            strength: params.strength.map(Double.init),
            promptOptimizer: params.promptOptimizer,
            creativity: params.creativity,
            intensity: params.intensity,
            complexity: params.complexity,
            movement: params.movement
        )
    }

    // Used after exact local model selection and before permission/admission.
    // Invalid raw Q21 fields never reach coordinator coercion or eviction.
    func prepareLocalParameters(canonical: String?, defaultGuidance: Float?) throws {
        params = try ImageTool.paramsForResolvedLocalModel(params, argumentsJSON: argumentsJSON,
            canonical: canonical, defaultGuidance: defaultGuidance)
        guard (1...8).contains(params.numImages ?? 1), (params.batchSize ?? 1) > 0,
            params.seeds.map({ $0.count == (params.numImages ?? 1) }) ?? true else {
            throw ImageGenerationError.invalidRequest("Image batch requires 1...8 images, a positive batch_size and one seed per image when seeds is supplied")
        }
        if params.isEdit, params.seeds != nil || params.batchSize != nil || (params.numImages ?? 1) != 1 {
            throw ImageGenerationError.invalidRequest("Image batch parameters are generation-only")
        }
    }

    func localGenerateRequest(_ resolved: ResolvedModel,
        context: NativeImageJobContext) -> NativeImageGenerateJobRequest
    {
        NativeImageGenerateJobRequest(prompt: params.prompt, model: resolved.id ?? resolved.name,
            negativePrompt: params.negativePrompt, width: params.width, height: params.height,
            steps: params.steps, guidance: params.guidance, seed: params.seed,
            numImages: params.numImages ?? 1, seeds: params.seeds, batchSize: params.batchSize ?? 1,
            outputFormat: .png, sampler: params.sampler, scheduler: params.scheduler, shift: params.shift,
            previewInterval: params.previewInterval, previewMaxPixel: params.previewMaxPixel ?? 256, adapters: params.adapters, context: context)
    }

    /// Every local image run owns one producer and may swap the parent under
    /// the current shared setting. Residency is refreshed in the producer,
    /// after admission waits; an earlier image preference cannot weaken it.
    func admissionClass(_ resolved: ResolvedModel) -> SubagentAdmissionClass {
        if !resolved.isLocal { return .remote }
        return .localExclusive
    }

    // MARK: - Permission

    func permission(_ scope: SubagentScope, _ resolved: ResolvedModel) async -> SubagentDecision {
        let config = SubagentConfigurationStore.snapshot()
        // Per-agent permission: Default / main chat → global permission map; a
        // custom agent → its own `subagentPermissions`, resolved from the
        // launching agent (`scope`). A prompt's Always Allow must update that
        // same policy source, just like an explicit edit in the Subagents tab.
        let isDefault = scope.agentId == Agent.defaultId
        let settings = await MainActor.run {
            AgentManager.shared.agent(for: scope.agentId)?.settings
        }
        let policy = SubagentToolVisibility.effectivePermission(
            capabilityId: capability.id,
            isDefault: isDefault,
            config: config,
            settings: settings
        )
        var approvalValues: [String: Any] = [
            "resolved_model": resolved.name,
            "backend": selectedMediaModel.map(Self.backendDescription) ?? "Local",
            "image_job_load_policy": config.imageJobLoadPolicy.effectiveCleanupPolicy.rawValue,
            "parent_swap_enabled": config.localOrchestratorTextHandoffActive,
        ]
        if let privacy = selectedMediaModel?.privacy {
            approvalValues["privacy"] = privacy
        }
        if let minimum = selectedMediaModel?.pricing?.minimumUSD {
            approvalValues["estimated_minimum_usd"] = minimum
        }
        if selectedMediaModel != nil {
            approvalValues["billing_notice"] =
                "This image is generated by a billable remote provider."
        }
        let approvalJSON = SubagentApprovalArguments.enrichedJSON(
            from: argumentsJSON,
            values: approvalValues
        )
        if selectedMediaModel != nil {
            guard policy != .deny else {
                return .denied("Remote image generation is denied by this agent's permission settings.")
            }
            let approved = await ToolPermissionPromptService.requestApproval(
                toolName: "image",
                description:
                    "Generate a billable remote image. The provider, privacy policy, and estimated "
                    + "minimum price are shown in this approval.",
                argumentsJSON: approvalJSON
            )
            return approved
                ? .allow
                : .userDenied("User denied billable remote image generation.")
        }
        // A workflow step that lists `image` was approved with the workflow;
        // local runs cost nothing, so its `.ask` prompt is already answered.
        let grantedByWorkflow = scope.isGrantedByWorkflow(capability)
        return await localPermission(
            scope, policy: policy, argumentsJSON: approvalJSON, granted: grantedByWorkflow)
    }

    private func localPermission(
        _ scope: SubagentScope,
        policy: SubagentPermissionPolicy,
        argumentsJSON: String,
        granted: Bool
    ) async -> SubagentDecision {
        let operation = params.isEdit ? "Image edit" : "Image generation"
        let denied = SubagentDecision.userDenied("User denied \(operation.lowercased()).")
        switch policy {
        case .deny:
            return .denied("\(operation) is denied by this agent's permission settings.")
        case .alwaysAllow:
            return .allow
        case .ask:
            if ChatExecutionContext.autoApproveToolPrompts || granted { return .allow }
            let runScope = ChatExecutionContext.toolPermissionRunScope
            if runScope?.allows("image") == true { return .allow }
            let outcome = await ToolPermissionPromptService.requestPolicyApprovalOutcome(
                toolName: "image",
                description: ImageTool.toolDescription,
                descriptionIsForModel: true,
                argumentsJSON: argumentsJSON,
                offersRunLease: runScope != nil,
                commitApproval: { outcome in
                    switch outcome {
                    case .alwaysAllow:
                        self.persistAlwaysAllow(launchingAgentId: scope.agentId)
                    case .allowForRun:
                        runScope?.allow("image")
                    case .denied, .allowOnce:
                        break
                    }
                },
                revalidate: {
                    let config = SubagentConfigurationStore.snapshot()
                    let settings = await MainActor.run {
                        AgentManager.shared.agent(for: scope.agentId)?.settings
                    }
                    switch SubagentToolVisibility.effectivePermission(
                        capabilityId: SubagentCapabilityRegistry.image.id,
                        isDefault: scope.agentId == Agent.defaultId,
                        config: config,
                        settings: settings
                    ) {
                    case .deny: return .denied
                    case .alwaysAllow: return .allowOnce
                    case .ask: return runScope?.allows("image") == true ? .allowOnce : nil
                    }
                }
            )
            guard !Task.isCancelled else { return denied }
            switch outcome {
            case .denied:
                return denied
            case .allowOnce, .allowForRun, .alwaysAllow:
                return .allow
            }
        }
    }

    @MainActor
    private func persistAlwaysAllow(launchingAgentId: UUID) {
        if launchingAgentId == Agent.defaultId {
            SubagentConfigurationStore.mutate { config in
                config.permissionDefaults.setPolicy(.alwaysAllow, for: capability.id)
            }
            return
        }
        guard var agent = AgentManager.shared.agent(for: launchingAgentId), !agent.isBuiltIn else {
            // This click still approves the current call; a missing launcher
            // must never redirect persistence into the global/default policy.
            print("[Osaurus] Could not persist image Always Allow for agent \(launchingAgentId)")
            return
        }
        guard agent.settings.subagentPermissions.policy(for: capability.id) != .alwaysAllow else { return }
        agent.settings.subagentPermissions.setPolicy(.alwaysAllow, for: capability.id)
        AgentManager.shared.update(agent)
    }

    private static func backendDescription(_ model: MediaModelInfo) -> String {
        switch model.target.backend {
        case .local:
            return "Local"
        case .remoteProvider:
            return model.providerName
        case .osaurusCloud:
            return "Osaurus Cloud"
        }
    }

    // MARK: - Run

    func run(
        _ scope: SubagentScope,
        _ resolved: ResolvedModel,
        feed: SubagentFeed,
        interrupt: InterruptToken
    ) async throws -> SubagentResult {
        // Bridge the coordinator's live job progress (posted on the main thread
        // via NotificationCenter) onto the shared feed so the chat row shows a
        // live image-progress pane — previously unwired for the agent path. The
        // bridge is read-only: if it misses events the job result is unaffected.
        let toolCallId = scope.toolCallId
        let bridge =
            NotificationCenter.default
            .publisher(for: NativeImageJobProgressCenter.notificationName)
            .compactMap { $0.object as? NativeImageJobProgress }
            .filter { $0.toolCallID == toolCallId }
            .sink { [weak feed] progress in
                Self.emit(progress, to: feed)
            }
        defer { bridge.cancel() }

        feed.emitPhase(params.isEdit ? "editing" : "generating", detail: resolved.name)

        if let target = resolvedTarget, target.backend != .local {
            do {
                let constraints = selectedMediaModel?.constraints ?? MediaModelConstraints()
                let sourceImages: [MediaSourceImage]
                if params.isEdit {
                    let maxSources = constraints.maxSourceImages ?? 4
                    let rawSources = try Self.loadSourceImages(paths: params.sourcePaths, maxCount: maxSources)
                    sourceImages = rawSources.map { data in
                        let format = (try? MediaFileValidation.detectImageFormat(data)) ?? .png
                        return MediaSourceImage(data: data, mimeType: "image/\(format.rawValue)")
                    }
                } else {
                    sourceImages = []
                }
                let request = Self.buildRemoteImageRequest(
                    params: params,
                    target: target,
                    constraints: constraints,
                    sourceImages: sourceImages
                )
                let generated = try await MediaGenerationCoordinator.shared.generateImage(request)
                guard let first = generated.first else {
                    throw MediaGenerationError.invalidResponse
                }
                let isUpscale = params.task?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "upscale"
                let mode = isUpscale ? "upscale" : (params.isEdit ? "edit" : "generate")
                var payload: [String: Any] = [
                    "kind": "generated_media_job",
                    "media_type": "image",
                    "mode": mode,
                    "job_id": first.url.deletingPathExtension().lastPathComponent,
                    "model": first.modelID,
                    "status": "completed",
                    "already_displayed": true,
                    "display_note":
                        "The image is already shown to the user; do NOT call share_artifact for it.",
                    "images": generated.map {
                        [
                            "path": $0.url.path,
                            "url": $0.url.absoluteString,
                            "mime_type": $0.mimeType,
                        ]
                    },
                ]
                if let settledCostUSD = first.settledCostUSD {
                    payload["settled_cost_usd"] = settledCostUSD
                }
                let verb = isUpscale ? "Upscaled" : (params.isEdit ? "Edited" : "Generated")
                return SubagentResult(
                    payload: payload,
                    summary:
                        "\(verb) \(generated.count) image\(generated.count == 1 ? "" : "s") "
                        + "with \(resolved.name)."
                )
            } catch let inputError as NativeImageToolInputError {
                throw SubagentError.invalidArgs(
                    message: String(describing: inputError),
                    field: "source_paths",
                    expected: "existing local image files under 80 MB each"
                )
            } catch {
                throw SubagentError.executionFailed(
                    message: error.localizedDescription,
                    retryable: error is CancellationError
                )
            }
        }

        let finalResult: NativeImageJobResult?
        do {
            if params.isEdit {
                let sources = try Self.loadSourceImages(paths: params.sourcePaths)
                try ImageHTTPParameterBuilder.validateSourceImages(sources)
                let request = NativeImageEditJobRequest(
                    prompt: params.prompt,
                    model: resolved.id ?? resolved.name,
                    sourceImages: sources,
                    negativePrompt: params.negativePrompt,
                    width: params.width,
                    height: params.height,
                    steps: params.steps,
                    guidance: params.guidance,
                    strength: params.strength,
                    seed: params.seed,
                    outputFormat: .png,
                    sampler: params.sampler, scheduler: params.scheduler, shift: params.shift,
                    previewInterval: params.previewInterval, previewMaxPixel: params.previewMaxPixel ?? 256, adapters: params.adapters,
                    context: NativeImageJobContext.current()
                )
                finalResult = try await Self.consumeEdit(request, interrupt: interrupt)
            } else {
                let request = localGenerateRequest(resolved, context: NativeImageJobContext.current())
                finalResult = try await Self.consumeGenerate(request, interrupt: interrupt)
            }
        } catch let inputError as NativeImageToolInputError {
            throw SubagentError.invalidArgs(
                message: String(describing: inputError),
                field: "source_paths",
                expected: "existing local image files under 80 MB each"
            )
        } catch {
            if interrupt.isInterrupted {
                throw SubagentError.userDenied("User cancelled image generation.")
            }
            throw SubagentError.executionFailed(
                message: String(describing: error),
                retryable: false
            )
        }

        guard let finalResult else {
            throw SubagentError.executionFailed(
                message: params.isEdit
                    ? "image edit finished without a result"
                    : "image generation finished without a result",
                retryable: false
            )
        }

        // Stamp installed edit capability onto the result so its payload's
        // edit-continuation steer + the loop's post-generation edit nudge are
        // suppressed when no ready edit model exists (they'd otherwise point the
        // model at an edit the runtime can't perform). Read off the same warmed
        // picker cache the schema/guidance gates use.
        var result = finalResult
        result.editModelAvailable = await MainActor.run {
            ModelPickerItemCache.shared.hasReadyImageEditModel
        }

        let count = result.images.count
        let verb = params.isEdit ? "Edited" : "Generated"
        let summary = "\(verb) \(count) image\(count == 1 ? "" : "s") with \(resolved.name)."
        return SubagentResult(payload: result.toolPayload, summary: summary)
    }

    // MARK: - Stream consumption (detached)

    /// Consume an image job stream on a DETACHED task. A chat-turn cancel (which
    /// the residency unload can incidentally trigger) must not cascade into the
    /// engine drain and abort generation; the detached consumer keeps the
    /// producer alive to completion. Explicit user cancel still works via the
    /// job-scoped InterruptToken bridge; it cancels the gate waiter and marks
    /// soft cancellation while the detached producer continues draining.
    private static func consumeGenerate(
        _ request: NativeImageGenerateJobRequest, interrupt: InterruptToken
    ) async throws -> NativeImageJobResult? {
        try await Task.detached(priority: .userInitiated) {
            let stream = await NativeImageJobCoordinator.shared.generate(request, interrupt: interrupt)
            var last: NativeImageJobResult?
            for try await result in stream { last = result }
            return last
        }.value
    }

    private static func consumeEdit(
        _ request: NativeImageEditJobRequest, interrupt: InterruptToken
    ) async throws -> NativeImageJobResult? {
        try await Task.detached(priority: .userInitiated) {
            let stream = await NativeImageJobCoordinator.shared.edit(request, interrupt: interrupt)
            var last: NativeImageJobResult?
            for try await result in stream { last = result }
            return last
        }.value
    }

    // MARK: - Progress → feed mapping

    private static func emit(_ progress: NativeImageJobProgress, to feed: SubagentFeed?) {
        guard let feed else { return }
        switch progress.phase {
        case .queued:
            feed.emitPhase("queued")
        case .waitingForChatIdle:
            feed.emitPhase("waiting for chat idle")
        case .unloadingChatModels:
            feed.emitPhase("unloading chat models", detail: progress.message)
        case .loadingModel:
            feed.emitPhase("loading model", detail: progress.model)
        case .generating:
            // One coalesced "generating" row whose bar + "step 12/30 · ~8s left"
            // detail advance in place, mirroring the manual image panel.
            let fraction: Double? = {
                guard let step = progress.step, let total = progress.total, total > 0 else {
                    return nil
                }
                return Double(step) / Double(total)
            }()
            feed.emitProgress(
                "generating",
                fraction: fraction,
                step: progress.step ?? 0,
                detail: Self.generatingDetail(progress)
            )
        case .unloading:
            feed.emitPhase("unloading image model")
        case .restoringChatModels:
            feed.emitPhase("restoring chat models", detail: progress.message)
        case .completed:
            // The host finishes the feed with the run's terminal status.
            break
        case .failed:
            feed.emit(
                SubagentActivityEvent(
                    kind: .error,
                    title: "failed",
                    detail: progress.message,
                    success: false
                )
            )
        case .cancelled:
            feed.emitPhase("cancelled")
        }
    }

    /// Compact human detail for a generating tick — "step 12/30 · ~8s left",
    /// with each piece dropped when the job hasn't reported it yet, and `nil`
    /// when there's nothing useful to show.
    private static func generatingDetail(_ progress: NativeImageJobProgress) -> String? {
        var parts: [String] = []
        if let step = progress.step {
            if let total = progress.total, total > 0 {
                parts.append("step \(step)/\(total)")
            } else {
                parts.append("step \(step)")
            }
        }
        if let eta = progress.etaSeconds, eta > 0 {
            parts.append(String(format: "~%.0fs left", eta))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Source image loading (edit)

    static func loadSourceImages(paths: [String], maxCount: Int = 4) throws -> [Data] {
        let trimmed = paths.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !trimmed.isEmpty, trimmed.count <= max(1, maxCount) else {
            throw NativeImageToolInputError.invalidSourceCount
        }
        return try trimmed.map { path in
            let url = URL.osaurusImageFileURL(path)
            let ext = url.pathExtension.lowercased()
            guard ["png", "jpg", "jpeg", "webp", "heic"].contains(ext) else {
                throw NativeImageToolInputError.unsupportedExtension(path)
            }
            // A missing file makes `resourceValues` throw NSCocoaErrorDomain 260
            // BEFORE the isRegularFile guard can run — without this mapping a
            // bad source path surfaced as `execution_error` ("the edit
            // subsystem broke") instead of `invalid_args` ("fix your path"),
            // pointing the calling model away from the actual repair.
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            } catch {
                throw NativeImageToolInputError.notAFile(path)
            }
            guard values.isRegularFile == true else {
                throw NativeImageToolInputError.notAFile(path)
            }
            if let size = values.fileSize, size > 80 * 1024 * 1024 {
                throw NativeImageToolInputError.fileTooLarge(path)
            }
            return try Data(contentsOf: url)
        }
    }
}

enum NativeImageToolInputError: Error, CustomStringConvertible {
    case invalidSourceCount
    case unsupportedExtension(String)
    case notAFile(String)
    case fileTooLarge(String)

    var description: String {
        switch self {
        case .invalidSourceCount:
            return "source_paths must contain one to four image paths"
        case .unsupportedExtension(let path):
            return "unsupported source image extension: \(path)"
        case .notAFile(let path):
            return "source image path is not a regular file: \(path)"
        case .fileTooLarge(let path):
            return "source image exceeds 80 MB limit: \(path)"
        }
    }
}

extension URL {
    static func osaurusImageFileURL(_ path: String) -> URL {
        if let url = URL(string: path), url.isFileURL {
            return url
        }
        return URL(fileURLWithPath: path)
    }
}
