//
//  NativeImageJobCoordinator.swift
//  osaurus
//
//  Agent-side orchestration for local native image jobs. The chat model sees a
//  compact tool surface; this coordinator owns default model resolution,
//  progress lifecycle, and safe image-model unload after agent-launched jobs.
//

import Foundation

struct NativeImageJobContext: Sendable, Equatable {
    var sessionID: String?
    var assistantTurnID: UUID?
    var toolCallID: String?
    var invocation = ModelJobInvocation(parentModelName: nil, source: nil)
    /// Insights attribution captured on the caller's task (the job itself
    /// runs on a detached producer where task-locals are invisible).
    var agentID: UUID?
    /// `.httpAPI` when the local HTTP server owns the request — the handler
    /// writes the inbound row, so the coordinator must not add a second.
    var requestSource: RequestSource?
    /// The activity row's "Triggered by", when the caller is neither a chat
    /// tool call nor the image panel (a workflow step).
    var trigger: MediaActivityLogger.Trigger?
    /// The caller saves a failed batch's finished images itself: the job
    /// fails with `NativeImageJobPartialFailure` carrying them instead of
    /// handing them to the chat session.
    var returnsPartialImages = false
    /// Controls whether a displaced local draft LLM reloads after the media
    /// job completes. Chat tool calls default to `.restoreAlways`; workflow
    /// media steps set `.restoreOnlyIfChatNeedsIt`.
    var restorePolicy: ResidencyRestorePolicy = .restoreAlways

    var isInteractiveChatCaller: Bool {
        trigger != .workflow && sessionID != nil
    }

    static let empty = NativeImageJobContext()

    static func current() -> NativeImageJobContext {
        NativeImageJobContext(
            sessionID: ChatExecutionContext.currentSessionId,
            assistantTurnID: ChatExecutionContext.currentAssistantTurnId,
            toolCallID: ChatExecutionContext.currentToolCallId,
            invocation: .current(),
            agentID: ChatExecutionContext.currentAgentId,
            requestSource: ChatExecutionContext.currentRequestSource
        )
    }
}

struct NativeImageGenerateJobRequest: Sendable {
    var prompt: String
    var model: String?
    var negativePrompt: String?
    var width: Int?
    var height: Int?
    var steps: Int?
    var guidance: Float?
    var seed: UInt64?
    var numImages: Int
    var seeds: [UInt64]?
    var batchSize: Int
    var outputFormat: ImageOutputFormat
    var sampler: String?
    var scheduler: String?
    var shift: Float?
    var previewInterval: Int?
    var previewMaxPixel: Int
    var adapters: [ImageAdapterParameters]
    var context: NativeImageJobContext

    init(
        prompt: String,
        model: String? = nil,
        negativePrompt: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        steps: Int? = nil,
        guidance: Float? = nil,
        seed: UInt64? = nil,
        numImages: Int = 1,
        seeds: [UInt64]? = nil,
        batchSize: Int = 1,
        outputFormat: ImageOutputFormat = .png,
        sampler: String? = nil, scheduler: String? = nil, shift: Float? = nil,
        previewInterval: Int? = nil, previewMaxPixel: Int = 256, adapters: [ImageAdapterParameters] = [],
        context: NativeImageJobContext = .empty
    ) {
        self.prompt = prompt
        self.model = model
        self.negativePrompt = negativePrompt
        self.width = width
        self.height = height
        self.steps = steps
        self.guidance = guidance
        self.seed = seed
        self.numImages = numImages
        self.seeds = seeds
        self.batchSize = batchSize
        self.outputFormat = outputFormat
        self.sampler = sampler
        self.scheduler = scheduler
        self.shift = shift
        self.previewInterval = previewInterval
        self.previewMaxPixel = previewMaxPixel
        self.adapters = adapters
        self.context = context
    }
}

struct NativeImageEditJobRequest: Sendable {
    var prompt: String
    var model: String?
    var sourceImages: [Data]
    var negativePrompt: String?
    var width: Int?
    var height: Int?
    var steps: Int?
    var guidance: Float?
    var strength: Float?
    var seed: UInt64?
    var outputFormat: ImageOutputFormat
    var sampler: String?
    var scheduler: String?
    var shift: Float?
    var previewInterval: Int?
    var previewMaxPixel: Int
    var adapters: [ImageAdapterParameters]
    var context: NativeImageJobContext

    init(
        prompt: String,
        model: String? = nil,
        sourceImages: [Data],
        negativePrompt: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        steps: Int? = nil,
        guidance: Float? = nil,
        strength: Float? = nil,
        seed: UInt64? = nil,
        outputFormat: ImageOutputFormat = .png,
        sampler: String? = nil, scheduler: String? = nil, shift: Float? = nil,
        previewInterval: Int? = nil, previewMaxPixel: Int = 256, adapters: [ImageAdapterParameters] = [],
        context: NativeImageJobContext = .empty
    ) {
        self.prompt = prompt
        self.model = model
        self.sourceImages = sourceImages
        self.negativePrompt = negativePrompt
        self.width = width
        self.height = height
        self.steps = steps
        self.guidance = guidance
        self.strength = strength
        self.seed = seed
        self.outputFormat = outputFormat
        self.sampler = sampler
        self.scheduler = scheduler
        self.shift = shift
        self.previewInterval = previewInterval
        self.previewMaxPixel = previewMaxPixel
        self.adapters = adapters
        self.context = context
    }
}

struct NativeImageUpscaleJobRequest: Sendable {
    var model: String?
    var sourceImage: Data
    var scale: Int
    var steps: Int?
    var seed: UInt64?
    var outputFormat: ImageOutputFormat
    var context: NativeImageJobContext

    init(
        model: String? = nil,
        sourceImage: Data,
        scale: Int = 4,
        steps: Int? = nil,
        seed: UInt64? = nil,
        outputFormat: ImageOutputFormat = .png,
        context: NativeImageJobContext = .empty
    ) {
        self.model = model
        self.sourceImage = sourceImage
        self.scale = scale
        self.steps = steps
        self.seed = seed
        self.outputFormat = outputFormat
        self.context = context
    }
}

enum NativeImageJobPhase: String, Sendable {
    case queued
    case waitingForChatIdle = "waiting_for_chat_idle"
    case unloadingChatModels = "unloading_chat_models"
    case loadingModel = "loading_model"
    case generating
    case unloading
    case restoringChatModels = "restoring_chat_models"
    case completed
    case failed
    case cancelled
}

struct NativeImageJobProgress: Sendable, Equatable {
    var jobID: String
    var phase: NativeImageJobPhase
    var model: String?
    var step: Int?
    var total: Int?
    var etaSeconds: Double?
    var message: String?
    var sessionID: String?
    var assistantTurnID: UUID?
    var toolCallID: String?
    /// A preview the engine drew at `step`, when the request asked for them.
    var previewPNG: Data?

    init(
        jobID: String,
        phase: NativeImageJobPhase,
        model: String? = nil,
        step: Int? = nil,
        total: Int? = nil,
        etaSeconds: Double? = nil,
        message: String? = nil,
        previewPNG: Data? = nil,
        context: NativeImageJobContext = .empty
    ) {
        self.previewPNG = previewPNG
        self.jobID = jobID
        self.phase = phase
        self.model = model
        self.step = step
        self.total = total
        self.etaSeconds = etaSeconds
        self.message = message
        self.sessionID = context.sessionID
        self.assistantTurnID = context.assistantTurnID
        self.toolCallID = context.toolCallID
    }

    var dictionary: [String: Any] {
        var payload: [String: Any] = [
            "job_id": jobID,
            "phase": phase.rawValue,
        ]
        if let model { payload["model"] = model }
        if let step { payload["step"] = step }
        if let total { payload["total"] = total }
        if let etaSeconds { payload["eta_seconds"] = etaSeconds }
        if let message { payload["message"] = message }
        if let sessionID { payload["session_id"] = sessionID }
        if let assistantTurnID { payload["assistant_turn_id"] = assistantTurnID.uuidString }
        if let toolCallID { payload["tool_call_id"] = toolCallID }
        return payload
    }
}

struct NativeImageJobResult: Sendable, Equatable {
    var jobID: String
    var model: String
    var images: [GeneratedImage]
    var unloadedAfterJob: Bool
    var unloadedChatModels: [String]
    var restoredChatModels: [String]
    /// Whether this job edited existing source images (`true`) or generated a
    /// fresh image (`false`). Surfaced as `mode` so the gen→edit nudge, the
    /// AgentToolLoop continuation promotion, and the artifact bridge can
    /// distinguish the two now that one `image` tool serves both.
    var isEdit: Bool = false

    /// Whether a ready edit model is installed. When false, the result steers
    /// the model to confirm only (the edit-continuation clause is dropped) and
    /// `edit_available` is surfaced so `AgentTaskState` suppresses its
    /// post-generation "now edit it" nudge — both would otherwise point at an
    /// edit the runtime can't perform. Defaults true (edit available).
    var editModelAvailable: Bool = true

    var toolPayload: [String: Any] {
        // Always: the result auto-renders as an image card, so the model must
        // not re-share it (`share_artifact` on the path fails the sandbox path
        // restriction and produces a misleading error note). The edit-
        // continuation clause is CONDITIONAL — kept only when an edit model is
        // installed so a requested follow-up edit still fires, dropped otherwise
        // so the model doesn't attempt an unavailable edit.
        let displayNote: String = {
            let base =
                "The image is already shown to the user in the chat; "
                + "do NOT call share_artifact for it."
            guard editModelAvailable else {
                return base + " Confirm briefly."
            }
            return base
                + " If the user asked for a follow-up edit of this image, call the `image` tool "
                + "again with source_paths set to this result's images[].path; otherwise confirm "
                + "briefly."
        }()
        return [
            "kind": "native_image_generation_job",
            "mode": isEdit ? "edit" : "generate",
            "job_id": jobID,
            "model": model,
            "status": NativeImageJobPhase.completed.rawValue,
            "already_displayed": true,
            "display_note": displayNote,
            // Read by `AgentTaskState.classify` to gate the post-generation edit
            // nudge on installed edit capability.
            "edit_available": editModelAvailable,
            "unloaded_after_job": unloadedAfterJob,
            "unloaded_chat_models": unloadedChatModels,
            "restored_chat_models": restoredChatModels,
            "images": images.map { image in
                var result: [String: Any] = [
                    "path": image.url.path,
                    "url": image.url.absoluteString,
                    "seed": image.seed,
                ]
                if let parameters = image.effectiveParameters {
                    result["effective_parameters"] = parameters.jsonObject
                }
                return result
            },
            // NOTE: per-step progress telemetry is deliberately NOT surfaced to the
            // model — neither stored on the result nor in this payload. It is ~8KB
            // of repetitive UUID-laden JSON (queued/running/… × every step) the
            // model never needs (it only has to know the image was created and is
            // already shown); feeding it back bloats context and, on small
            // quantized chat models (e.g. gemma-4 4-bit), measurably pushes them
            // toward post-handoff degeneration/looping. The live UI consumes
            // progress via `NativeImageJobProgress` NotificationCenter events, and
            // the inline render bridge only reads `job_id`/`images`.
        ]
    }
}

/// A batch that failed after finishing some of its images.
struct NativeImageJobPartialFailure: Error, LocalizedError, CustomStringConvertible {
    var images: [GeneratedImage]
    var underlying: any Error

    var description: String { String(describing: underlying) }
    var errorDescription: String? { (underlying as? LocalizedError)?.errorDescription ?? description }
}

enum NativeImageJobCoordinatorError: Error, CustomStringConvertible, LocalizedError {
    case noReadyModel(kind: SubagentModelKind)
    case selectedModelUnavailable(model: String, kind: SubagentModelKind)
    case selectedModelIncomplete(model: String, reasons: [String])
    case selectedModelWrongKind(model: String, expected: SubagentModelKind)
    case requestFailed(String)
    case cancelled

    var description: String {
        switch self {
        case .noReadyModel(let kind):
            return "no ready local model configured or installed for \(kind.rawValue)"
        case .selectedModelUnavailable(let model, let kind):
            return "selected local image model '\(model)' is not installed for \(kind.rawValue)"
        case .selectedModelIncomplete(let model, let reasons):
            let suffix = reasons.isEmpty ? "" : ": \(reasons.joined(separator: ", "))"
            return "selected local image model '\(model)' is incomplete\(suffix)"
        case .selectedModelWrongKind(let model, let expected):
            return "selected local image model '\(model)' is not compatible with \(expected.rawValue)"
        case .requestFailed(let message):
            return message
        case .cancelled:
            return "image job cancelled"
        }
    }

    var errorDescription: String? { description }
}

enum NativeImageJobModelResolver {
    static func resolve(
        requested: String?,
        configured: String?,
        available: [ImageModelInfo],
        kind: SubagentModelKind
    ) throws -> String {
        if let requested = normalizedID(requested) {
            return try requireReadyModel(requested, available: available, kind: kind)
        }
        if let configured = normalizedID(configured) {
            return try requireReadyModel(configured, available: available, kind: kind)
        }
        if let candidate = available.first(where: { isReady($0, for: kind) }) {
            return candidate.id
        }
        throw NativeImageJobCoordinatorError.noReadyModel(kind: kind)
    }

    private static func normalizedID(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isReady(_ model: ImageModelInfo, for kind: SubagentModelKind) -> Bool {
        guard model.ready else { return false }
        switch kind {
        case .imageGeneration:
            return model.capabilities.textToImage
        case .imageEdit:
            return model.capabilities.imageEdit
        }
    }

    private static func requireReadyModel(
        _ id: String,
        available: [ImageModelInfo],
        kind: SubagentModelKind
    ) throws -> String {
        guard let model = available.first(where: { matches($0, id: id) }) else {
            throw NativeImageJobCoordinatorError.selectedModelUnavailable(model: id, kind: kind)
        }
        guard model.ready else {
            throw NativeImageJobCoordinatorError.selectedModelIncomplete(model: id, reasons: model.blockedReasons)
        }
        guard isReady(model, for: kind) else {
            throw NativeImageJobCoordinatorError.selectedModelWrongKind(model: id, expected: kind)
        }
        return model.id
    }

    private static func matches(_ model: ImageModelInfo, id: String) -> Bool {
        model.id == id || model.canonicalName == id || model.displayName == id
    }

    /// The upscaler: the requested one when it is ready and can upscale,
    /// else the first ready upscaler. There is no configured default.
    static func resolveUpscale(requested: String?, available: [ImageModelInfo]) throws -> String {
        if let requested = normalizedID(requested) {
            guard let model = available.first(where: { matches($0, id: requested) }) else {
                throw NativeImageJobCoordinatorError.requestFailed(
                    "selected local upscale model '\(requested)' is not installed")
            }
            guard model.ready else {
                throw NativeImageJobCoordinatorError.selectedModelIncomplete(
                    model: requested, reasons: model.blockedReasons)
            }
            guard model.capabilities.upscale else {
                throw NativeImageJobCoordinatorError.requestFailed(
                    "selected local image model '\(requested)' cannot upscale")
            }
            return model.id
        }
        if let model = available.first(where: { $0.ready && $0.capabilities.upscale }) { return model.id }
        throw NativeImageJobCoordinatorError.requestFailed("no ready local upscale model is installed")
    }
}

/// Coordinates residency across a workflow `map` loop whose body is a `.media`
/// step. Bound as `@TaskLocal MediaBatchResidencySession.current` by
/// `WorkflowRunner.runMap`:
///   - Acquires `.localExclusive` admission + `LocalMediaActivityTracker` +
///     chat-residency handoff ONCE on the first local media item.
///   - Skips per-item `imageService.unload()` and `ChatResidencyHandoff.restore(...)`
///     across items `0..<N-1` so both vMLX and TREX keep the image/video model
///     hot across the entire loop.
///   - Performs ONE cleanup + ONE conditional draft restore on loop exit (`finish()`).
actor MediaBatchResidencySession {
    @TaskLocal static var current: MediaBatchResidencySession?

    typealias UnloadHandler = @Sendable () async -> Void
    typealias RestoreHandler =
        @Sendable (ChatResidencyLease, ResidencyRestorePolicy, NativeImageJobContext) async -> [String]

    private let restorePolicy: ResidencyRestorePolicy
    private let onUnloadImage: UnloadHandler?
    private let onRestoreChat: RestoreHandler?
    private let hasLiveChatHoldOverride: (@Sendable () -> Bool)?

    private var activityToken: LocalMediaActivityTracker.Token?
    private var admissionLease: SubagentAdmissionLease?
    private var prepared = false
    private var lease: ChatResidencyLease = .empty
    private var retention: ParentResidencyRetention?
    private var startedAnyLocalMedia = false
    private var lastJobID: String?
    private var lastContext: NativeImageJobContext = .empty
    private var imageService: ImageGenerationService = .shared
    private var finished = false

    private(set) var prepareCallCount = 0
    private(set) var perItemSkipCount = 0
    private(set) var cleanupUnloadCount = 0
    private(set) var cleanupRestoreCount = 0

    init(
        restorePolicy: ResidencyRestorePolicy = .restoreOnlyIfChatNeedsIt,
        onUnloadImage: UnloadHandler? = nil,
        onRestoreChat: RestoreHandler? = nil,
        hasLiveChatHoldOverride: (@Sendable () -> Bool)? = nil
    ) {
        self.restorePolicy = restorePolicy
        self.onUnloadImage = onUnloadImage
        self.onRestoreChat = onRestoreChat
        self.hasLiveChatHoldOverride = hasLiveChatHoldOverride
    }

    var isPrepared: Bool { prepared }
    var holdsExclusiveAdmission: Bool { admissionLease != nil }
    var activeLease: ChatResidencyLease { lease }

    /// Marks this loop as using local media, acquiring a process-wide
    /// `LocalMediaActivityTracker` batch token held until `finish()`.
    func beginLocalMediaUse(imageService: ImageGenerationService = .shared) {
        self.imageService = imageService
        if activityToken == nil {
            activityToken = LocalMediaActivityTracker.shared.beginBatchSession()
        }
    }

    /// Acquires `.localExclusive` admission ONCE for the whole local media loop
    /// so no concurrent subagent/HTTP/workflow job can race between items `i` and `i+1`.
    func ensureExclusiveAdmissionIfNeeded(
        modelKey: String?,
        cancellationRequested: (@Sendable () -> Bool)? = nil
    ) async throws {
        guard admissionLease == nil else { return }
        if let existing = SubagentAdmissionContext.current,
            await existing.belongs(to: SubagentAdmission.shared),
            await existing.isHoldingExclusive
        {
            return
        }
        let outcome = await SubagentAdmission.shared.admit(
            .localExclusive,
            modelKey: modelKey,
            cancellationRequested: cancellationRequested
        )
        switch outcome {
        case .admitted:
            admissionLease = SubagentAdmissionLease(
                gate: SubagentAdmission.shared,
                admissionClass: .localExclusive,
                modelKey: modelKey,
                slots: 0,
                requiresCleanupAdmission: false
            )
        case .cancelled:
            throw CancellationError()
        case .timedOut(let active):
            throw SubagentError.unavailable(
                "Local media batch timed out waiting for \(active) to finish.",
                reason: .modelBusy
            )
        }
    }

    /// Records the one-time chat-residency handoff performed on the first local
    /// media item of the loop.
    func recordPrepared(
        lease: ChatResidencyLease,
        retention: ParentResidencyRetention?,
        context: NativeImageJobContext,
        imageService: ImageGenerationService = .shared
    ) {
        if !prepared {
            prepared = true
            prepareCallCount += 1
            self.lease = lease
            self.retention = retention
            self.lastContext = context
            self.imageService = imageService
        }
    }

    /// Records that one local media item finished and deliberately skipped
    /// per-item `imageService.unload()` + `ChatResidencyHandoff.restore(...)`.
    func recordItemCompleted(
        jobID: String?,
        started: Bool,
        context: NativeImageJobContext
    ) {
        perItemSkipCount += 1
        if started { startedAnyLocalMedia = true }
        if let jobID { lastJobID = jobID }
        lastContext = context
    }

    /// Performs ONE image/video unload + ONE conditional draft LLM restore +
    /// releases parent retention, `.localExclusive` admission, and
    /// `LocalMediaActivityTracker` on loop exit.
    @discardableResult
    func finish() async -> [String] {
        guard !finished else { return [] }
        finished = true

        let savedLease = lease
        let savedRetention = retention
        let savedJobID = lastJobID
        let savedContext = lastContext
        let savedStarted = startedAnyLocalMedia
        let service = imageService
        let policy = restorePolicy
        let customUnload = onUnloadImage
        let customRestore = onRestoreChat
        let holdOverride = hasLiveChatHoldOverride

        let restored: [String] = await Task.detached(priority: .userInitiated) {
            if let savedJobID {
                await service.waitForJobDrain(jobID: savedJobID)
            }
            let willRestore: Bool
            if savedLease.isEmpty {
                willRestore = false
            } else if let holdOverride {
                willRestore = ChatResidencyHandoff.shouldRestore(
                    policy: policy,
                    hasLiveChatHold: holdOverride(),
                    isInteractiveChatCaller: savedContext.isInteractiveChatCaller
                )
            } else {
                willRestore = await ChatResidencyHandoff.shouldRestore(
                    savedLease,
                    policy: policy,
                    isInteractiveChatCaller: savedContext.isInteractiveChatCaller
                )
            }
            let config = SubagentConfigurationStore.snapshot()
            let shouldUnload =
                savedStarted
                && config.imageJobLoadPolicy.unloadAfterJob(restoresParent: willRestore)
            if shouldUnload {
                await self.incrementCleanupUnload()
                if let customUnload {
                    await customUnload()
                } else {
                    await service.unload()
                }
            }
            var restoredModels: [String] = []
            if willRestore {
                await self.incrementCleanupRestore()
                if let customRestore {
                    restoredModels = await customRestore(savedLease, policy, savedContext)
                } else {
                    restoredModels = await ChatResidencyHandoff.restoreBestEffort(savedLease)
                }
            } else if !savedLease.isEmpty {
                _ = try? await ChatResidencyHandoff.releaseOwnedChildModels(savedLease)
            }
            if let savedRetention {
                await ModelRuntime.shared.releaseInvokingParent(savedRetention)
            }
            return restoredModels
        }.value

        if let admissionLease {
            self.admissionLease = nil
            await admissionLease.finish()
        }
        if let token = activityToken {
            activityToken = nil
            LocalMediaActivityTracker.shared.end(token)
        }
        return restored
    }

    private func incrementCleanupUnload() {
        cleanupUnloadCount += 1
    }

    private func incrementCleanupRestore() {
        cleanupRestoreCount += 1
    }
}

actor NativeImageJobCoordinator {
    static let shared = NativeImageJobCoordinator()

    private let imageService: ImageGenerationService

    init(imageService: ImageGenerationService = .shared) {
        self.imageService = imageService
    }

    /// Video uses the same swap/keep-parent policy and restoration helpers as
    /// images, rather than introducing another model-residency setting.
    func generateVideo(_ request: MediaVideoGenerationRequest, context: NativeImageJobContext,
                       interrupt: InterruptToken?,
                       progress: @escaping @Sendable (MediaGenerationEvent) -> Void) async throws -> GeneratedMedia {
        let preparingToken = LocalMediaActivityTracker.shared.beginPreparing()
        defer { LocalMediaActivityTracker.shared.end(preparingToken) }

        let info = try await imageService.validateVideo(request)
        let config = SubagentConfigurationStore.snapshot()
        let jobID = UUID().uuidString
        let required = Int64(clamping: info.totalBytes)
        let batchSession = MediaBatchResidencySession.current
        if let batchSession {
            await batchSession.beginLocalMediaUse(imageService: imageService)
        }
        let batchAlreadyPrepared = if let batchSession { await batchSession.isPrepared } else { false }

        var lease = ChatResidencyLease.empty
        var retention: ParentResidencyRetention?
        var started = false
        do {
            try Task.checkCancellation()
            if interrupt?.isInterrupted == true { throw CancellationError() }

            if !batchAlreadyPrepared {
                let plan = try await SubagentResidency.planForLocalTarget(modelName: info.id, requiredBytes: required,
                    config: config, idleWaitSeconds: config.budgets.maxElapsedSeconds,
                    deniedMessage: "Cannot hand off the invoking model for a video job.",
                    invokingParentModelName: context.invocation.parentModelName)
                try await ChatResidencyHandoff.memoryPreflight(requiredBytes: required,
                    enabled: config.ramSafetyPreflightEnabled, physicalCapacityOnly: true)
                try Task.checkCancellation()
                if interrupt?.isInterrupted == true { throw CancellationError() }
                lease = try await prepareChatResidencyIfNeeded(plan: plan, targetModelName: info.id, config: config,
                    invocation: context.invocation, jobID: jobID, record: { _ in progress(.queued(jobID: jobID)) })
                if plan.coexists {
                    let idle = try await ChatExecutionContext.withQueueWaitPaused {
                        try await InferenceLoadCoordinator.shared.waitForChatIdleThrowing(
                            timeoutMs: max(15, min(config.budgets.maxElapsedSeconds, 300)) * 1000)
                    }
                    guard idle else { throw ChatResidencyHandoff.HandoffError.chatBusy }
                    retention = try await ModelRuntime.shared.retainInvokingParent(named: context.invocation.parentModelName,
                        for: info.id, source: context.invocation.source?.inferenceSource)
                }
                if config.ramSafetyPreflightEnabled {
                    try await ChatExecutionContext.withQueueWaitPaused {
                        _ = await ModelRuntime.shared.reclaimMemoryForSubagentAdmission()
                        if !lease.isEmpty || plan.needsIdleReclaim {
                            try await Task.sleep(for: .milliseconds(1_100))
                        }
                        try await ChatResidencyHandoff.memoryPreflight(requiredBytes: required, enabled: true)
                    }
                }
                if let batchSession {
                    await batchSession.recordPrepared(
                        lease: lease,
                        retention: retention,
                        context: context,
                        imageService: imageService
                    )
                }
            } else {
                lease = await batchSession?.activeLease ?? .empty
            }

            started = true
            let media = try await imageService.generateVideo(request, interrupt: interrupt, progress: progress)
            if let batchSession {
                await imageService.waitForJobDrain(jobID: jobID)
                await batchSession.recordItemCompleted(jobID: jobID, started: true, context: context)
            } else {
                _ = await finishResidency(lease: lease, retention: retention,
                    startedMedia: true, config: config, jobID: jobID, context: context)
            }
            return media
        } catch {
            if let batchSession {
                await imageService.waitForJobDrain(jobID: jobID)
                await batchSession.recordItemCompleted(jobID: jobID, started: started, context: context)
            } else {
                _ = await finishResidency(lease: lease, retention: retention,
                    startedMedia: started, config: config, jobID: jobID, context: context)
            }
            throw error
        }
    }

    func generate(_ request: NativeImageGenerateJobRequest, interrupt: InterruptToken? = nil) async -> AsyncThrowingStream<NativeImageJobResult, Error> {
        @Sendable func parameters(_ model: String) -> ImageGenerationParameters {
            return ImageGenerationParameters(
                                model: model,
                                prompt: request.prompt,
                                negativePrompt: request.negativePrompt,
                                width: request.width,
                                height: request.height,
                                steps: request.steps,
                                guidance: request.guidance,
                                seed: request.seed,
                                numImages: request.numImages, seeds: request.seeds, batchSize: request.batchSize,
                                outputFormat: request.outputFormat,
                                sampler: request.sampler, scheduler: request.scheduler, shift: request.shift,
                                previewInterval: request.previewInterval, previewMaxPixel: request.previewMaxPixel, adapters: request.adapters
                            )
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                await request.context.invocation.withContext {
                    await self.runJob(
                        context: request.context,
                        interrupt: interrupt,
                        operation: .generate,
                        activity: .init(
                            prompt: request.prompt,
                            count: request.numImages,
                            size: Self.sizeLabel(width: request.width, height: request.height),
                            steps: request.steps
                        ),
                        requestedModel: request.model,
                        resolveModel: { requested, available, config in
                            try NativeImageJobModelResolver.resolve(
                                requested: requested, configured: config.defaultImageGenerationModelId,
                                available: available, kind: .imageGeneration)
                        },
                        estimateMemory: { model in
                            try await self.imageService.estimatedPeakBytes(for: parameters(model))
                        },
                        makeStream: { model, jobID in

                            return await self.imageService.generate(parameters(model), jobID: jobID, interrupt: interrupt)
                        },
                        continuation: continuation
                    )
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func edit(_ request: NativeImageEditJobRequest, interrupt: InterruptToken? = nil) async -> AsyncThrowingStream<NativeImageJobResult, Error> {
        @Sendable func parameters(_ model: String) -> ImageEditParameters {
            return ImageEditParameters(
                                model: model,
                                prompt: request.prompt,
                                sourceImages: request.sourceImages,
                                negativePrompt: request.negativePrompt,
                                strength: request.strength,
                                width: request.width,
                                height: request.height,
                                steps: request.steps,
                                guidance: request.guidance,
                                seed: request.seed,
                                outputFormat: request.outputFormat,
                                sampler: request.sampler, scheduler: request.scheduler, shift: request.shift,
                                previewInterval: request.previewInterval, previewMaxPixel: request.previewMaxPixel, adapters: request.adapters
                            )
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                await request.context.invocation.withContext {
                    await self.runJob(
                        context: request.context,
                        interrupt: interrupt,
                        operation: .edit,
                        activity: .init(
                            prompt: request.prompt,
                            count: 1,
                            size: Self.sizeLabel(width: request.width, height: request.height),
                            steps: request.steps
                        ),
                        requestedModel: request.model,
                        resolveModel: { requested, available, config in
                            try NativeImageJobModelResolver.resolve(
                                requested: requested, configured: config.defaultImageEditModelId,
                                available: available, kind: .imageEdit)
                        },
                        estimateMemory: { model in
                            try await self.imageService.estimatedPeakBytes(for: parameters(model))
                        },
                        makeStream: { model, jobID in

                            return await self.imageService.edit(parameters(model), jobID: jobID, interrupt: interrupt)
                        },
                        continuation: continuation
                    )
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Upscales one image through the same residency lifecycle as generate
    /// and edit. A stop reaches the engine's upscale cooperatively; the job
    /// still holds the image lane until the producer drains.
    func upscale(_ request: NativeImageUpscaleJobRequest, interrupt: InterruptToken? = nil) async
        -> AsyncThrowingStream<NativeImageJobResult, Error>
    {
        @Sendable func parameters(_ model: String) -> ImageUpscaleParameters {
            ImageUpscaleParameters(
                model: model, sourceImage: request.sourceImage, scale: request.scale, steps: request.steps,
                seed: request.seed, outputFormat: request.outputFormat)
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                await request.context.invocation.withContext {
                    await self.runJob(
                        context: request.context,
                        interrupt: interrupt,
                        operation: .upscale,
                        activity: .init(prompt: "", count: 1, size: "\(request.scale)×", steps: request.steps),
                        requestedModel: request.model,
                        resolveModel: { requested, available, _ in
                            try NativeImageJobModelResolver.resolveUpscale(requested: requested, available: available)
                        },
                        estimateMemory: { model in
                            try await self.imageService.estimatedPeakBytes(for: parameters(model))
                        },
                        makeStream: { model, jobID in
                            await self.imageService.upscale(parameters(model), jobID: jobID, interrupt: interrupt)
                        },
                        continuation: continuation
                    )
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Shared driver for every image kind. `generate`/`edit` were ~95% identical
    /// — resolve-before-evict, RAM-safety preflight, single-residency handoff,
    /// stream consumption, unload, restore, and the compact result are all the
    /// same. Only the model kind, the configured-default key, the engine stream
    /// factory, and the `isEdit` flag differ; everything else lives here once.
    ///
    /// The residency unload stays INSIDE this producer task (not the host's
    /// `ResidencyHandoff` middleware) on purpose: a chat-turn cancel that the
    /// unload itself can trigger must not cascade into the engine drain and lose
    /// the image (see `ImageSubagentKind`, whose `makeHandoff()` stays the
    /// passthrough default so the coordinator remains the residency authority).
    /// Facts the activity-log row needs that only the request knows.
    struct ActivityFacts: Sendable {
        var prompt: String
        var count: Int
        var size: String?
        var steps: Int?
    }

    private static func sizeLabel(width: Int?, height: Int?) -> String? {
        guard let width, let height else { return nil }
        return "\(width)×\(height)"
    }

    private func runJob(
        context: NativeImageJobContext,
        interrupt: InterruptToken? = nil,
        operation: MediaActivityLogger.MediaOperation,
        activity: ActivityFacts,
        requestedModel: String?,
        resolveModel:
            @Sendable (_ requested: String?, _ available: [ImageModelInfo], _ config: SubagentConfiguration) throws
            -> String,
        estimateMemory: @Sendable (_ model: String) async throws -> Int64,
        makeStream:
            @Sendable (_ model: String, _ jobID: String) async -> AsyncThrowingStream<
                ImageGenerationEvent, Error
            >,
        continuation: AsyncThrowingStream<NativeImageJobResult, Error>.Continuation
    ) async {
        let jobID = UUID().uuidString
        let preparingToken = LocalMediaActivityTracker.shared.beginPreparing()
        defer { LocalMediaActivityTracker.shared.end(preparingToken) }

        func record(_ event: NativeImageJobProgress) {
            var contextualEvent = event
            contextualEvent.sessionID = context.sessionID
            contextualEvent.assistantTurnID = context.assistantTurnID
            contextualEvent.toolCallID = context.toolCallID
            NativeImageJobProgressCenter.post(contextualEvent)
        }

        let config = SubagentConfigurationStore.snapshot()
        let batchSession = MediaBatchResidencySession.current
        if let batchSession {
            await batchSession.beginLocalMediaUse(imageService: imageService)
        }
        let batchAlreadyPrepared = if let batchSession { await batchSession.isPrepared } else { false }
        var chatLease = ChatResidencyLease.empty
        var retention: ParentResidencyRetention?
        var startedImageModel: String?
        var residencySettled = false
        var produced: [GeneratedImage] = []
        var lastTotal: Int?
        func checkInterrupt() throws {
            if interrupt?.isInterrupted == true { throw NativeImageJobCoordinatorError.cancelled }
        }
        // Activity log: one `mediaGeneration` row per job, written when the
        // job settles. Skipped when the local HTTP API owns the request (its
        // handler logs the inbound row).
        var activityRow: MediaActivityLogger.MediaJob?
        if context.requestSource != .httpAPI {
            activityRow = MediaActivityLogger.MediaJob(
                kind: .image,
                operation: operation,
                model: requestedModel ?? "",
                prompt: activity.prompt,
                provider: "Local (MLX)",
                endpoint: nil,
                requestedCount: activity.count,
                size: activity.size,
                steps: activity.steps,
                durationSeconds: nil,
                trigger: context.trigger ?? (context.toolCallID != nil ? .chatTool : .imagePanel),
                attribution: InsightsService.ActivityAttribution(
                    agentId: context.agentID,
                    sessionId: context.sessionID.flatMap(UUID.init(uuidString:))
                )
            )
        }
        do {
            try checkInterrupt()
            record(NativeImageJobProgress(jobID: jobID, phase: .queued))
            // Resolve the image model BEFORE any unload so the RAM-safety
            // preflight can refuse-before-evict (never strand the user with the
            // orchestrator unloaded and the image model too big).
            let models = (try? await imageService.availableModels()) ?? []
            let model = try resolveModel(requestedModel, models, config)
            let advisory = ImageModelRequestPolicy(canonical: models.first { $0.id == model }?.canonicalName).estimatesAreAdvisory
            // An estimate that cannot be computed never refuses the job (advisory only).
            let requiredPeakBytes: Int64
            do { requiredPeakBytes = try await estimateMemory(model) } catch {
                print("[Image] handoff memory estimate unavailable (\(error)); continuing")
                requiredPeakBytes = 0
            }
            if advisory { print("[Flux3] advisory_handoff_estimate_bytes=\(requiredPeakBytes)") }
            // Refuse before evicting anything; the service checks again at load.
            try ImageGenerationService.admitMemory(peakBytes: requiredPeakBytes, advisory: advisory)

            if !batchAlreadyPrepared {
                let plan = try await SubagentResidency.planForLocalTarget(
                    modelName: model,
                    requiredBytes: requiredPeakBytes,
                    config: config,
                    idleWaitSeconds: config.budgets.maxElapsedSeconds,
                    deniedMessage: "Cannot hand off the invoking model for an image job.",
                    invokingParentModelName: context.invocation.parentModelName,
                    memoryEstimateIsAdvisory: advisory
                )
                try await ChatResidencyHandoff.memoryPreflight(
                    requiredBytes: requiredPeakBytes,
                    enabled: config.ramSafetyPreflightEnabled && !advisory,
                    physicalCapacityOnly: true, estimateIncludesWorkspace: true
                )
                try checkInterrupt()
                chatLease = try await self.prepareChatResidencyIfNeeded(
                    plan: plan,
                    targetModelName: model,
                    config: config,
                    invocation: context.invocation,
                    jobID: jobID,
                    record: record
                )
                if plan.coexists {
                    let idle = try await ChatExecutionContext.withQueueWaitPaused {
                        try await InferenceLoadCoordinator.shared.waitForChatIdleThrowing(
                            timeoutMs: max(15, min(config.budgets.maxElapsedSeconds, 300)) * 1000
                        )
                    }
                    guard idle else { throw ChatResidencyHandoff.HandoffError.chatBusy }
                    retention = try await ModelRuntime.shared.retainInvokingParent(
                        named: context.invocation.parentModelName,
                        for: model,
                        source: context.invocation.source?.inferenceSource
                    )
                }
                if config.ramSafetyPreflightEnabled && !advisory {
                    try await ChatExecutionContext.withQueueWaitPaused {
                        _ = await ModelRuntime.shared.reclaimMemoryForSubagentAdmission()
                        try await Task.sleep(for: .milliseconds(1_100))
                        try await ChatResidencyHandoff.memoryPreflight(
                            requiredBytes: requiredPeakBytes,
                            enabled: true, estimateIncludesWorkspace: true
                        )
                    }
                }
                if let batchSession {
                    await batchSession.recordPrepared(
                        lease: chatLease,
                        retention: retention,
                        context: context,
                        imageService: imageService
                    )
                }
            } else {
                chatLease = await batchSession?.activeLease ?? .empty
            }
            try Task.checkCancellation()
            try checkInterrupt()
            startedImageModel = model
            activityRow = activityRow?.withModel(model)
            let stream = await makeStream(model, jobID)
            for try await event in stream {
                switch event {
                case .loadingModel(let loadedModel):
                    record(NativeImageJobProgress(jobID: jobID, phase: .loadingModel, model: loadedModel))
                case .step(let step, let total, let eta):
                    lastTotal = total
                    record(
                        NativeImageJobProgress(
                            jobID: jobID,
                            phase: .generating,
                            model: model,
                            step: step,
                            total: total,
                            etaSeconds: eta
                        )
                    )
                case .preview(let png, let step):
                    record(
                        NativeImageJobProgress(
                            jobID: jobID, phase: .generating, model: model, step: step, total: lastTotal,
                            previewPNG: png))
                case .imageCompleted(let image, _):
                    produced.append(image)
                case .completed(let images):
                    produced = images
                case .failed(let message, _):
                    record(NativeImageJobProgress(jobID: jobID, phase: .failed, model: model, message: message))
                    throw NativeImageJobCoordinatorError.requestFailed(message)
                case .cancelled:
                    record(NativeImageJobProgress(jobID: jobID, phase: .cancelled, model: model))
                    throw NativeImageJobCoordinatorError.cancelled
                }
            }
            try Task.checkCancellation()

            let unloadedAfterJob: Bool
            let restoredChatModels: [String]
            if let batchSession {
                await imageService.waitForJobDrain(jobID: jobID)
                await batchSession.recordItemCompleted(jobID: jobID, started: true, context: context)
                unloadedAfterJob = false
                restoredChatModels = []
                residencySettled = true
            } else {
                let willRestore = await ChatResidencyHandoff.shouldRestore(
                    chatLease,
                    policy: context.restorePolicy,
                    isInteractiveChatCaller: context.isInteractiveChatCaller
                )
                // The parent-swap contract wins over keeping an image graph warm
                // when a restore will actually run: release/drain the image before
                // restoring the invoking model.
                let shouldUnload = config.imageJobLoadPolicy.unloadAfterJob(restoresParent: willRestore)
                if shouldUnload {
                    record(NativeImageJobProgress(jobID: jobID, phase: .unloading, model: model))
                }
                unloadedAfterJob = shouldUnload
                restoredChatModels = await self.finishResidency(
                    lease: chatLease,
                    retention: retention,
                    startedMedia: true,
                    config: config,
                    jobID: jobID,
                    context: context
                )
                residencySettled = true
            }
            try checkInterrupt()
            record(NativeImageJobProgress(jobID: jobID, phase: .completed, model: model))
            activityRow?.finish(producedCount: produced.count, jobId: jobID, images: produced, error: nil)
            continuation.yield(
                NativeImageJobResult(
                    jobID: jobID,
                    model: model,
                    images: produced,
                    unloadedAfterJob: unloadedAfterJob,
                    unloadedChatModels: chatLease.unloadedModelNames,
                    restoredChatModels: restoredChatModels,
                    isEdit: operation == .edit
                )
            )
            continuation.finish()
        } catch {
            activityRow?.finish(producedCount: produced.count, jobId: jobID, images: produced,
                error: error.localizedDescription)
            // A failed/cancelled batch still owns the images it already finished.
            // Preserve them through the existing typed chat artifact channel;
            // the job itself must continue to report failure.
            if context.requestSource != .httpAPI, !context.returnsPartialImages, let sessionID = context.sessionID,
                !produced.isEmpty
            {
                let completedImages = produced
                await Task.detached(priority: .utility) {
                    GeneratedMediaToolArtifactBridge.preservePartialImages(completedImages, sessionID: sessionID)
                }.value
            }
            if !residencySettled {
                if let batchSession {
                    await imageService.waitForJobDrain(jobID: jobID)
                    await batchSession.recordItemCompleted(
                        jobID: jobID,
                        started: startedImageModel != nil,
                        context: context
                    )
                } else {
                    _ = await self.finishResidency(
                        lease: chatLease,
                        retention: retention,
                        startedMedia: startedImageModel != nil,
                        config: config,
                        jobID: jobID,
                        context: context
                    )
                }
                residencySettled = true
            }
            let interrupted = interrupt?.isInterrupted == true
            if interrupted {
                record(NativeImageJobProgress(jobID: jobID, phase: .cancelled, model: startedImageModel))
            }
            if context.returnsPartialImages, !produced.isEmpty, !interrupted {
                continuation.finish(throwing: NativeImageJobPartialFailure(images: produced, underlying: error))
            } else {
                continuation.finish(throwing: error)
            }
        }
    }

    /// Single-residency handoff for an image job, delegating to the shared
    /// `ChatResidencyHandoff` (no private residency copy). Reclaims idle
    /// unrelated models (when planned) and swaps out the invoking parent when
    /// the shared parent-swap setting calls for it.
    private func prepareChatResidencyIfNeeded(
        plan: ResidencyPlan,
        targetModelName: String,
        config: SubagentConfiguration,
        invocation: ModelJobInvocation,
        jobID: String,
        record: (NativeImageJobProgress) -> Void
    ) async throws -> ChatResidencyLease {
        if plan.needsIdleReclaim {
            record(
                NativeImageJobProgress(
                    jobID: jobID,
                    phase: .waitingForChatIdle,
                    message: "waiting for active local work to finish before reclaiming idle models"
                )
            )
            do {
                let reclaimed = try await ChatResidencyHandoff.waitAndReclaimIdleResidents(
                    targetModelName: targetModelName,
                    waitForActiveModels: plan.waitForActiveModels,
                    reclaimableIdleModels: plan.reclaimableIdleModels,
                    maxElapsedSeconds: config.budgets.maxElapsedSeconds
                )
                if !reclaimed.isEmpty {
                    record(
                        NativeImageJobProgress(
                            jobID: jobID,
                            phase: .unloadingChatModels,
                            message: reclaimed.joined(separator: ", ")
                        )
                    )
                }
            } catch ChatResidencyHandoff.HandoffError.chatBusy {
                throw NativeImageJobCoordinatorError.requestFailed(
                    "local chat generation did not become idle before the native image job memory gate"
                )
            }
        }
        guard plan.shouldUnload else { return .empty }
        record(
            NativeImageJobProgress(
                jobID: jobID,
                phase: .waitingForChatIdle,
                message: "waiting for local chat generation to become idle"
            )
        )
        let lease: ChatResidencyLease
        do {
            lease = try await ChatResidencyHandoff.unloadResidentChatModels(
                parentModelName: invocation.parentModelName,
                maxElapsedSeconds: config.budgets.maxElapsedSeconds,
                restoreParentWhenNotResident: true
            )
        } catch ChatResidencyHandoff.HandoffError.chatBusy {
            throw NativeImageJobCoordinatorError.requestFailed(
                "local chat generation did not become idle before the native image job memory gate"
            )
        }
        if !lease.unloadedModelNames.isEmpty {
            record(
                NativeImageJobProgress(
                    jobID: jobID,
                    phase: .unloadingChatModels,
                    message: lease.unloadedModelNames.joined(separator: ", ")
                )
            )
        }
        return lease
    }

    /// Best-effort conditional restore: the image has already been produced and
    /// written to disk by the time this runs, so a reload hiccup must NOT fail
    /// the job and lose the user's image. Under `.restoreOnlyIfChatNeedsIt`
    /// (workflow media steps), skips reloading the displaced draft LLM unless a
    /// live `.chat` hold (or interactive chat caller) needs it.
    private func finishResidency(
        lease: ChatResidencyLease,
        retention: ParentResidencyRetention?,
        startedMedia: Bool,
        config: SubagentConfiguration,
        jobID: String,
        context: NativeImageJobContext
    ) async -> [String] {
        let imageService = self.imageService
        return await ChatExecutionContext.withQueueWaitPaused {
            await Task.detached(priority: .userInitiated) {
                await imageService.waitForJobDrain(jobID: jobID)
                let willRestore = await ChatResidencyHandoff.shouldRestore(
                    lease,
                    policy: context.restorePolicy,
                    isInteractiveChatCaller: context.isInteractiveChatCaller
                )
                let unloadImage =
                    startedMedia
                    && config.imageJobLoadPolicy.unloadAfterJob(restoresParent: willRestore)
                // ImageGenerationService.unload awaits the non-cancellable Metal
                // teardown owner, so cancellation cannot restore mid-producer.
                if unloadImage { await imageService.unload() }
                var restored: [String] = []
                if willRestore {
                    NativeImageJobProgressCenter.post(
                        NativeImageJobProgress(
                            jobID: jobID,
                            phase: .restoringChatModels,
                            message: lease.restoreModelNames.joined(separator: ", "),
                            context: context
                        )
                    )
                    restored = await ChatResidencyHandoff.restoreBestEffort(lease)
                } else if !lease.isEmpty {
                    _ = try? await ChatResidencyHandoff.releaseOwnedChildModels(lease)
                }
                if let retention { await ModelRuntime.shared.releaseInvokingParent(retention) }
                return restored
            }.value
        }
    }
}

enum NativeImageJobProgressCenter {
    static let notificationName = Foundation.Notification.Name("nativeImageJobProgressChanged")

    static func post(_ progress: NativeImageJobProgress) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: notificationName, object: progress)
        }
    }
}
