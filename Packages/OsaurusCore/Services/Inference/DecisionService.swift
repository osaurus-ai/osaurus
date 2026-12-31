import Foundation
import MLX
import MLXLMCommon
import MLXVLM

/// Explicit non-generative System One requests across all supported decision families:
/// D3 / D3 Flash / D3 Turbo / D3.1-nano, NVIDIA Nemotron 3.5 Decision, and Cloudflare Clef / Clef 2.
///
/// No conversational KV cache, speculative decoder, sampler or tool loop is created.
/// Between consecutive `/v1/systemone` requests the loaded decision weights may remain warm under
/// the configured idle residency policy (while releasing `MetalGate` and clearing transient
/// activation scratch immediately), and are cleanly evicted on model switch, chat model load,
/// deletion, memory pressure, or idle timeout.
actor DecisionService {
    static let shared = DecisionService()

    /// Default idle residency window under `.automatic` policy so mailbox/batch classification
    /// workloads reuse loaded weights across bursts without holding RAM indefinitely.
    static let automaticIdleUnloadSeconds: TimeInterval = 120

    private struct WarmResident {
        let modelID: String
        let modelName: String
        let directoryPath: String
        let model: DecisionModel
        let weightsBytes: Int64
        let workingSetBytes: UInt64?
        let budgetBytes: UInt64?
    }

    private var warmResident: WarmResident?
    private var idleUnloadTask: Task<Void, Never>?
    private var idleGeneration: UInt64 = 0
    private var activeRequestCount = 0

    func respond(data: Data) async throws -> Data {
        let request = try DecisionJSON.parse(data)
        let fields = Set(request.entries?.map(\.0) ?? [])
        let supported: Set<String> = ["model", "state", "questions", "images", "videos", "assets"]
        guard fields.isSubset(of: supported) else {
            throw DecisionRuntimeError.invalid(
                "Unknown decision fields: "
                    + fields.subtracting(supported).sorted().joined(separator: ", ")
            )
        }
        guard let name = request["model"]?.string,
            let installed = ModelManager.findInstalledMLXModel(named: name),
            DecisionBundle.isDecisionModel(at: installed.localDirectory)
        else {
            throw DecisionRuntimeError.invalid("System One requires an installed decision model")
        }
        // Reuse the existing auxiliary admission, ownership and residency policy.
        // An API request has no authority to evict an unrelated chat/API model.
        return try await AuxiliaryModelHandoff.run(
            targetModelName: installed.id,
            invocation: .current(),
            sessionID: nil,
            agentID: UUID(),
            operationName: "decision"
        ) { @Sendable in
            try await self.respondAdmitted(data: data)
        }
    }

    /// Evict any idle warm decision model (e.g., before loading a chat model or under memory pressure).
    func evictWarmModel(reason: String) async {
        cancelIdleTimer()
        guard activeRequestCount == 0, let existing = warmResident else { return }
        do {
            try await MetalGate.shared.enterDecision()
        } catch {
            return
        }
        defer {
            Task { await MetalGate.shared.exitDecision() }
        }
        guard activeRequestCount == 0, let current = warmResident,
            current.modelID == existing.modelID
        else { return }
        warmResident = nil
        await current.model.unload()
        Stream.gpu.synchronize()
        Memory.clearCache()
        print(
            "[Decision] warm_evicted model=\(current.modelID) reason=\(reason) active_bytes=\(Memory.activeMemory) pool_bytes=\(Memory.cacheMemory)"
        )
    }

    /// Evict a warm decision model if it matches the model being deleted/repaired.
    func evictWarmModelIfMatching(modelID: String, modelName: String) async {
        guard let current = warmResident else { return }
        let targets = Set([
            modelID.lowercased(),
            modelName.lowercased(),
            Self.exposureID(for: modelID),
            Self.exposureID(for: modelName),
        ])
        let currentKeys = Set([
            current.modelID.lowercased(),
            current.modelName.lowercased(),
            Self.exposureID(for: current.modelID),
            Self.exposureID(for: current.modelName),
        ])
        guard !targets.isDisjoint(with: currentKeys) else { return }
        await evictWarmModel(reason: "model_deletion")
    }

    /// Testing/diagnostics visibility into whether a decision model is currently warm.
    func warmModelID() -> String? {
        warmResident?.modelID
    }

    private func cancelIdleTimer() {
        idleGeneration &+= 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
    }

    private func scheduleIdleUnloadIfNeeded(policy: ModelIdleResidencyPolicy) {
        cancelIdleTimer()
        guard warmResident != nil else { return }
        let delaySeconds: TimeInterval?
        switch policy {
        case .immediately:
            delaySeconds = 0
        case .afterSeconds(let seconds):
            delaySeconds = TimeInterval(max(0, seconds))
        case .automatic:
            delaySeconds = Self.automaticIdleUnloadSeconds
        case .never:
            delaySeconds = nil
        }
        guard let delaySeconds else { return }
        let generation = idleGeneration
        idleUnloadTask = Task { [weak self] in
            if delaySeconds > 0 {
                let ns = UInt64(delaySeconds * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
            }
            guard !Task.isCancelled else { return }
            await self?.fireIdleUnload(generation: generation)
        }
    }

    private func fireIdleUnload(generation: UInt64) async {
        guard generation == idleGeneration, activeRequestCount == 0, warmResident != nil else {
            return
        }
        await evictWarmModel(reason: "idle_timeout")
    }

    private func respondAdmitted(data: Data) async throws -> Data {
        let request = try DecisionJSON.parse(data)
        guard let name = request["model"]?.string,
            let installed = ModelManager.findInstalledMLXModel(named: name),
            DecisionBundle.isDecisionModel(at: installed.localDirectory),
            let questions = request["questions"]?.entries, !questions.isEmpty
        else {
            throw DecisionRuntimeError.invalid(
                "System One requires an installed decision model and named questions"
            )
        }
        if let assets = request["assets"], !assets.isNull, assets.entries?.isEmpty != true {
            throw DecisionRuntimeError.invalid(
                "Asset references are not supported by this decision endpoint; use state-level images"
            )
        }
        let directory = installed.localDirectory
        let metadata = try DecisionBundle(directory: directory)
        let compatibility = ModelCompatibilityDiagnostics.report(
            modelId: installed.id,
            modelName: installed.name,
            modelTypeHint: installed.modelType,
            bundleURL: directory,
            externalSource: installed.externalSource
        )
        try ModelCompatibilityDiagnostics.validateLoadAllowed(
            compatibility,
            modelName: installed.name
        )
        try ModelRuntime.verifyShardManifest(at: directory, name: installed.name)

        let settings = ServerRuntimeSettingsStore.snapshot()
        let facts = LoadBundleFacts.inspect(bundleURL: directory)
        let estimatedWorkingSet = ModelRuntime.estimatedMemorySafetyWorkingSetBytes(
            loadFootprintBytes: Int64(clamping: facts.gpuResidentWeightBytes),
            physicalMemoryBytes: facts.physicalMemory,
            modelDirectory: directory
        )
        let plan = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(
            for: settings,
            baseLoadConfiguration: .osaurusProduction,
            bundleFacts: facts,
            host: MemoryStatus.snapshot(),
            request: VMLXMemoryRequestEstimate(workingSetBytes: estimatedWorkingSet)
        )
        if let issue = plan.blockingIssues.first {
            throw DecisionRuntimeError.invalid("Memory Safety: \(issue.field): \(issue.message)")
        }

        let idlePolicy =
            await ServerConfigurationStore.load()?.modelIdleResidencyPolicy
            ?? ServerConfiguration.default.modelIdleResidencyPolicy
        let shouldRetainWarm = !AuxiliaryModelHandoff.isTemporarySwap && idlePolicy != .immediately

        let access = try await ModelRuntime.shared.beginModelDeletionProtectedAccess(
            modelID: installed.id,
            modelName: installed.name
        )
        do {
            try await MetalGate.shared.enterDecision()
        } catch {
            await ModelRuntime.shared.finishModelDeletionProtectedAccess(access)
            throw error
        }
        activeRequestCount += 1
        cancelIdleTimer()
        do {
            let result = try await execute(
                request: request,
                questions: questions,
                directory: directory,
                modelID: installed.id,
                modelName: installed.name,
                metadata: metadata,
                loadConfiguration: plan.loadConfiguration,
                weightsBytes: Int64(clamping: facts.gpuResidentWeightBytes),
                workingSetBytes: estimatedWorkingSet,
                budgetBytes: plan.resolvedLoadBudgetBytes,
                physicalMemoryBytes: plan.resolvedPhysicalMemoryBytes,
                explicitAllocatorBytes: settings.memorySafety.customAllocatorCacheBytes,
                retainWarm: shouldRetainWarm
            )
            Stream.gpu.synchronize()
            Memory.clearCache()
            print(
                "[Decision] request_drained model=\(installed.id) warm=\(warmResident != nil) active_bytes=\(Memory.activeMemory) pool_bytes=\(Memory.cacheMemory)"
            )
            activeRequestCount -= 1
            if warmResident != nil {
                scheduleIdleUnloadIfNeeded(policy: idlePolicy)
            }
            await MetalGate.shared.exitDecision()
            await ModelRuntime.shared.finishModelDeletionProtectedAccess(access)
            return result
        } catch {
            // On error or cancellation, drain transient state and drop non-retained weights cleanly.
            if !shouldRetainWarm, let current = warmResident {
                warmResident = nil
                await current.model.unload()
            }
            Stream.gpu.synchronize()
            Memory.clearCache()
            print(
                "[Decision] request_drained model=\(installed.id) error=true warm=\(warmResident != nil) active_bytes=\(Memory.activeMemory) pool_bytes=\(Memory.cacheMemory)"
            )
            activeRequestCount -= 1
            if warmResident != nil {
                scheduleIdleUnloadIfNeeded(policy: idlePolicy)
            }
            await MetalGate.shared.exitDecision()
            await ModelRuntime.shared.finishModelDeletionProtectedAccess(access)
            throw error
        }
    }

    private func execute(
        request: DecisionJSON,
        questions: [(String, DecisionJSON)],
        directory: URL,
        modelID: String,
        modelName: String,
        metadata: DecisionBundle,
        loadConfiguration: LoadConfiguration,
        weightsBytes: Int64,
        workingSetBytes: UInt64?,
        budgetBytes: UInt64?,
        physicalMemoryBytes: UInt64,
        explicitAllocatorBytes: UInt64?,
        retainWarm: Bool
    ) async throws -> Data {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(
            "osaurus-decision-" + UUID().uuidString
        )
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let images = try materialize(request["images"], media: "image", directory: temporary)
        let videos = try materialize(request["videos"], media: "video", directory: temporary)

        let resolvedPath = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let model: DecisionModel
        let warmHit: Bool
        if let existing = warmResident,
            existing.modelID == modelID,
            existing.directoryPath == resolvedPath
        {
            model = existing.model
            warmHit = true
        } else {
            if let existing = warmResident {
                warmResident = nil
                await existing.model.unload()
                Stream.gpu.synchronize()
                Memory.clearCache()
            }
            let loadStart = Date.timeIntervalSinceReferenceDate
            let loaded = try await DecisionModel.load(
                directory: directory,
                tokenizerLoader: SwiftTransformersTokenizerLoader(),
                loadConfiguration: loadConfiguration
            )
            let loadSeconds = Date.timeIntervalSinceReferenceDate - loadStart
            print(
                "[Decision] loaded model=\(modelID) format=\(metadata.format.rawValue) load_s=\(String(format: "%.3f", loadSeconds))"
            )
            if retainWarm {
                warmResident = WarmResident(
                    modelID: modelID,
                    modelName: modelName,
                    directoryPath: resolvedPath,
                    model: loaded,
                    weightsBytes: weightsBytes,
                    workingSetBytes: workingSetBytes,
                    budgetBytes: budgetBytes
                )
            }
            model = loaded
            warmHit = false
        }

        let previousAllocator = Memory.cacheLimit
        Memory.cacheLimit = await ModelRuntime.shared.decisionAllocatorCacheLimit(
            weightsBytes: weightsBytes,
            workingSetBytes: workingSetBytes,
            budgetBytes: budgetBytes,
            physicalMemoryBytes: physicalMemoryBytes,
            explicitAllocatorBytes: explicitAllocatorBytes
        )
        print(
            "[Decision] allocator_window model=\(modelID) format=\(metadata.format.rawValue) warm_hit=\(warmHit) limit_bytes=\(Memory.cacheLimit) prior_bytes=\(previousAllocator)"
        )
        defer { Memory.cacheLimit = previousAllocator }

        do {
            let state = request["state"] ?? .null
            let execution = try await model.execute(
                state: state,
                questions: questions,
                images: images,
                videos: videos
            )
            for item in execution.perQuestionLog {
                print(
                    "[Decision] model=\(modelID) format=\(metadata.format.rawValue) question=\(item.key) type=\(item.type) input_tokens=\(item.inputTokens) output_tokens=0 prompt_tps=\(Double(item.inputTokens)/max(item.seconds, 1e-9)) elapsed_s=\(String(format: "%.4f", item.seconds)) warm_hit=\(warmHit) active_bytes=\(Memory.activeMemory) pool_bytes=\(Memory.cacheMemory)"
                )
            }
            let response = MLXLMCommon.JSONValue.object([
                "model": .string(modelID),
                "answers": .object(execution.answers),
                "usage": .object([
                    "input_tokens": .int(execution.inputTokens),
                    "output_tokens": .int(0),
                ]),
            ])
            let encoded = try JSONEncoder().encode(response)
            if !retainWarm {
                if warmResident?.modelID == modelID { warmResident = nil }
                await model.unload()
            }
            return encoded
        } catch {
            if !retainWarm {
                if warmResident?.modelID == modelID { warmResident = nil }
                await model.unload()
            }
            throw error
        }
    }

    /// Match the server model-list UI; visibility does not forbid explicit requests.
    nonisolated static func exposureID(for modelID: String) -> String {
        modelID.split(separator: "/").last.map(String.init)?.lowercased() ?? modelID.lowercased()
    }

    /// Reject extensions before constructing a semantically different question.
    nonisolated static func validateQuestionFields(_ question: DecisionJSON) throws {
        guard let fields = question.entries,
            fields.allSatisfy({ ["type", "instructions", "criteria"].contains($0.0) })
        else {
            throw DecisionRuntimeError.invalid(
                "Decision questions support type, instructions and criteria; question-level media and extensions are not implemented"
            )
        }
    }

    /// Use the existing bounded active-work policy, not a profile's temporary load cap.
    /// Explicit user maxima and the admitted budget remain hard ceilings.
    nonisolated static func allocatorReuseLimit(
        weightsBytes: Int64,
        physicalMemoryBytes: UInt64,
        admittedMemoryLimit: Int,
        budgetHeadroom: Int?,
        explicitAllocatorBytes: UInt64?,
        residentCaps: [Int?] = []
    ) -> Int {
        ModelRuntime.effectiveGenerationMLXCacheLimit(
            persistentLimit: 0,
            admittedMemoryLimit: admittedMemoryLimit,
            modelWeightsBytes: weightsBytes,
            physicalMemoryBytes: physicalMemoryBytes,
            requiresAdmittedCeiling: true,
            configuredLimits: residentCaps + [
                ModelRuntime.explicitAllocatorCacheLimitBytes(
                    customAllocatorCacheBytes: explicitAllocatorBytes
                ),
                ModelRuntime.allocatorCacheCapFromHeadroom(budgetHeadroom),
            ]
        )
    }

    /// The decision endpoint accepts encoded media, never arbitrary host filesystem paths.
    private func materialize(_ value: DecisionJSON?, media: String, directory: URL) throws -> [URL] {
        guard let value, !value.isNull else { return [] }
        guard let values = value.array else {
            throw DecisionRuntimeError.invalid(media + "s must be an array")
        }
        return try values.enumerated().map { index, item in
            guard let text = item.string, let comma = text.firstIndex(of: ","),
                text[..<comma].lowercased().hasPrefix("data:" + media + "/"),
                text[..<comma].lowercased().hasSuffix(";base64"),
                let bytes = Data(base64Encoded: String(text[text.index(after: comma)...]))
            else {
                throw DecisionRuntimeError.invalid("Decision media must be base64 data URLs")
            }
            let ext: String
            if media == "image" {
                ext = try MediaFileValidation.detectImageFormat(bytes).rawValue
            } else {
                try MediaFileValidation.validateVideo(bytes)
                ext = "mp4"
            }
            let url = directory.appendingPathComponent("\(media)-\(index).\(ext)")
            try bytes.write(to: url)
            return url
        }
    }
}
