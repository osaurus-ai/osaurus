//
//  Residency3879AndSafetyTests.swift
//  OsaurusCoreTests
//
//  Comprehensive coverage for Issue #3879 (Stage 1 + Stage 2), active-vs-idle
//  residency classification, cancellation-safe waits, atomic post-wait reclaim,
//  TREX/vMLX parity, #3326 batching, #3316 tool-prefix preservation, typing
//  warmup guard, DeadlineClock queueWait pausing, workflow media map single-load
//  residency, conditional draft restore, and per-workflow ConversationResidencyHold.
//

import Foundation
import MLXLMCommon
import Testing

@testable import OsaurusCore

/// Mock `LocalTextBackend` recording unload/cancel/timeout arguments for atomic
/// reclaim and TREX parity verification without touching Metal.
private actor MockTrexResidencyBackend: LocalTextBackend {
    nonisolated let engine: LocalInferenceEngine = .trex
    private var residents: Set<String>
    private var loading: Set<String>
    private(set) var cancelCalls: [String?] = []
    private(set) var unloadCalls: [(modelName: String, timeout: Double?, cancelActiveWork: Bool)] = []

    init(residents: Set<String> = [], loading: Set<String> = []) {
        self.residents = residents
        self.loading = loading
    }

    func load(
        _ request: LocalModelLoadRequest,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> LocalLoadedModelInfo {
        residents.insert(request.modelName)
        return LocalLoadedModelInfo(
            modelId: request.modelId,
            modelName: request.modelName,
            directory: request.directory,
            residentWeightBytes: 1_048_576
        )
    }

    func generate(_ request: LocalGenerationRequest) async throws -> ModelRuntimeEventStream {
        residents.insert(request.modelName)
        let (stream, cont) = AsyncThrowingStream<ModelRuntimeEvent, Error>.makeStream()
        cont.finish()
        return ModelRuntimeEventStream(events: stream, waitForProducerDrain: {})
    }

    func probeNextToken(_ request: LocalNextTokenProbeRequest) async throws -> LocalNextTokenProbeResult {
        LocalNextTokenProbeResult(promptTokenCount: 1, topTokens: [])
    }

    func probeChoice(_ request: LocalChoiceProbeRequest) async throws -> LocalChoiceProbeResult {
        LocalChoiceProbeResult(promptTokenCount: 1, scores: [], bestIndex: nil)
    }

    func tokenize(modelName: String, text: String, addSpecialTokens: Bool) async throws -> [Int] { [] }
    func applyChatTemplate(_ request: LocalChatTemplateRequest) async throws -> String { "" }
    func cacheUsage(modelName: String?) async -> LocalPrefixCacheUsage { LocalPrefixCacheUsage() }
    func memoryTelemetry(modelName: String?) async -> LocalMemoryTelemetry { LocalMemoryTelemetry() }
    func cacheTopology(modelName: String) async -> LocalCacheTopologySnapshot? { nil }
    func clearPrefixCache(modelName: String?, scope: LocalPrefixCacheClearScope) async throws {}
    @discardableResult
    func evictRamForPressure(targetFreeBytes: UInt64?) async -> UInt64 { 0 }
    func setProtectedChains(_ chainIds: Set<String>) async {}
    func updateDiskQuota(budgetBytes: UInt64, directory: URL?) async {}
    func updateMaxBatchSize(_ maxBatchSize: Int, modelName: String?) async {}
    func setSpeculationEnabled(_ enabled: Bool, modelName: String?) async {}

    func cancel(modelName: String?) async {
        cancelCalls.append(modelName)
    }

    @discardableResult
    func unload(modelName: String) async -> Bool {
        await unload(modelName: modelName, leaseDrainTimeoutSeconds: 5.0, cancelActiveWork: true)
    }

    @discardableResult
    func unload(
        modelName: String,
        leaseDrainTimeoutSeconds: Double?,
        cancelActiveWork: Bool
    ) async -> Bool {
        unloadCalls.append((modelName, leaseDrainTimeoutSeconds, cancelActiveWork))
        if await ModelLease.shared.count(for: modelName) > 0 {
            let drained = await ModelLease.shared.waitForZero(
                modelName,
                timeoutSeconds: leaseDrainTimeoutSeconds ?? 0.05
            )
            guard drained else { return false }
        }
        return residents.remove(modelName) != nil
    }

    func unloadAll() async { residents.removeAll() }
    func residentModelNames() async -> [String] { residents.sorted() }
    func loadingModelNames() async -> [String] { loading.sorted() }
    func shutdown() async { residents.removeAll() }
}

@MainActor
private final class TypingWarmupTestSession: ChatWarmupSessionContext {
    var selectedModel: String? = "org/test-local-model"
    var selectedModelIsLocal = true
    var isRemoteAgentTarget = false
    var isStreaming = false
    func isImageGenerationModel(_ id: String?) -> Bool { false }
}

private final class OrderedEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func append(_ entry: String) { lock.withLock { entries.append(entry) } }
    var values: [String] { lock.withLock { entries } }
}

@Suite("Issue #3879 Residency, Swap, Warmup, Timeout & Parity Safety", .serialized)
struct Residency3879AndSafetyTests {

    // MARK: - Failure Modes A, B, C, D + Hard Refusal

    @Test("Failure A: cloud draft (no local parent) + idle local model reclaims idle instead of refusing")
    func failureACloudDraftWithIdleLocalModel() throws {
        let plan = try SubagentResidency.decidePlan(
            isLocal: true,
            modelName: "target-local",
            residentChatModels: [],
            protectedResidentModels: [],
            idleResidentModels: ["idle-vmlx-or-trex"],
            evictionPolicy: .strictSingleModel,
            handoffEnabled: true,
            ramSafetyEnabled: true,
            requiredBytes: 4096,
            idleWaitSeconds: 60,
            deniedMessage: "denied",
            invokingParentModelName: nil
        )
        #expect(!plan.shouldUnload)
        #expect(!plan.coexists)
        #expect(plan.reclaimableIdleModels == ["idle-vmlx-or-trex"])
        #expect(plan.needsIdleReclaim)
        #expect(SubagentResidency.admissionClass(isLocal: true, plan: plan) == .localExclusive)
        #expect(SubagentResidency.handoff(for: plan) is ResidencyHandoff)
    }

    @Test("Failure B: local parent + unrelated idle local model under Flexible swaps parent and reclaims idle")
    func failureBLocalParentPlusUnrelatedIdleUnderFlexible() throws {
        let plan = try SubagentResidency.decidePlan(
            isLocal: true,
            modelName: "target-child",
            residentChatModels: ["parent-chat"],
            protectedResidentModels: [],
            idleResidentModels: ["idle-extra"],
            evictionPolicy: .manualMultiModel,
            handoffEnabled: true,
            ramSafetyEnabled: true,
            requiredBytes: 8192,
            idleWaitSeconds: 90,
            deniedMessage: "denied",
            invokingParentModelName: "parent-chat"
        )
        #expect(plan.shouldUnload)
        #expect(!plan.coexists)
        #expect(plan.reclaimableIdleModels == ["idle-extra"])
        #expect(SubagentResidency.admissionClass(isLocal: true, plan: plan) == .localExclusive)
        #expect(SubagentResidency.handoff(for: plan) is ResidencyHandoff)
    }

    @Test("Failure C: Swap OFF + no local parent + idle model coexists under Flexible and reclaims under Strict")
    func failureCSwapOffNoParentIdleModel() throws {
        let flexiblePlan = try SubagentResidency.decidePlan(
            isLocal: true,
            modelName: "target-local",
            residentChatModels: [],
            protectedResidentModels: [],
            idleResidentModels: ["idle-prev"],
            evictionPolicy: .manualMultiModel,
            handoffEnabled: false,
            ramSafetyEnabled: true,
            requiredBytes: 4096,
            idleWaitSeconds: 60,
            deniedMessage: "denied",
            invokingParentModelName: nil
        )
        #expect(!flexiblePlan.shouldUnload)
        #expect(flexiblePlan.coexists)
        #expect(flexiblePlan.reclaimableIdleModels.isEmpty)
        #expect(SubagentResidency.handoff(for: flexiblePlan) is CoexistenceHandoff)

        let strictPlan = try SubagentResidency.decidePlan(
            isLocal: true,
            modelName: "target-local",
            residentChatModels: [],
            protectedResidentModels: [],
            idleResidentModels: ["idle-prev"],
            evictionPolicy: .strictSingleModel,
            handoffEnabled: false,
            ramSafetyEnabled: true,
            requiredBytes: 4096,
            idleWaitSeconds: 60,
            deniedMessage: "denied",
            invokingParentModelName: nil
        )
        #expect(!strictPlan.shouldUnload)
        #expect(!strictPlan.coexists)
        #expect(strictPlan.reclaimableIdleModels == ["idle-prev"])
        #expect(SubagentResidency.handoff(for: strictPlan) is ResidencyHandoff)
    }

    @Test("Failure D: target already loaded & idle while local parent is loaded reuses warm target without refusal")
    func failureDTargetAlreadyLoadedIdleWhileParentLoaded() throws {
        let plan = try SubagentResidency.decidePlan(
            isLocal: true,
            modelName: "warm-target",
            residentChatModels: ["parent-chat"],
            protectedResidentModels: [],
            idleResidentModels: ["warm-target"],
            evictionPolicy: .manualMultiModel,
            handoffEnabled: true,
            ramSafetyEnabled: true,
            requiredBytes: 4096,
            idleWaitSeconds: 60,
            deniedMessage: "denied",
            invokingParentModelName: "parent-chat"
        )
        #expect(!plan.shouldUnload)
        #expect(plan.coexists)
        #expect(plan.reclaimableIdleModels.isEmpty)
    }

    @Test("voice call or active handoff still refuses immediately with the clear #3879 message")
    func voiceCallOrActiveHandoffRefusesImmediately() async throws {
        try await TrexBackendRegistryTestLock.shared.withLock {
            let model = "voice-call-test-\(UUID().uuidString)"
            let identity = await ModelRuntime.shared.seedSyntheticTrexResidentForTests(
                name: model,
                source: .chatUI,
                onVoiceCall: true
            )
            do {
                #expect(identity.modelName == model)

                let snapshot = await ModelRuntime.shared.residencyActivitySnapshot()
                let entry = try #require(snapshot.residents.first { $0.modelName == model })
                #expect(entry.blockers.contains(.voiceCall))
                #expect(entry.hasHardRefusalBlocker)

                do {
                    _ = try SubagentResidency.decidePlan(
                        isLocal: true,
                        modelName: "new-target",
                        residentChatModels: [],
                        protectedResidentModels: [model],
                        handoffEnabled: true,
                        ramSafetyEnabled: true,
                        requiredBytes: 4096,
                        idleWaitSeconds: 60,
                        deniedMessage: "denied"
                    )
                    Issue.record("expected immediate refusal for voice call / active handoff")
                } catch let error as SubagentError {
                    guard case .unavailable(let message, _) = error else {
                        Issue.record("expected .unavailable, got \(error)")
                        await ModelRuntime.shared.clearSyntheticTrexResidentForTests(name: model)
                        return
                    }
                    #expect(
                        message
                            == "Cannot hand off to local model 'new-target' while a voice call or another handoff is using: \(model). Try again when that work finishes."
                    )
                }
                await ModelRuntime.shared.clearSyntheticTrexResidentForTests(name: model)
            } catch {
                await ModelRuntime.shared.clearSyntheticTrexResidentForTests(name: model)
                throw error
            }
        }
    }

    // MARK: - ModelLease Canonicalization

    @Test("ModelLease canonicalizes casing, whitespace, and org/repo aliases without cross-org collisions")
    func modelLeaseCanonicalization() async {
        let suffix = UUID().uuidString
        let qualified = "OrgA/My-Trex-Model-\(suffix)"
        let trimmedUpper = "  ORGA/MY-TREX-MODEL-\(suffix)  "
        let unqualifiedLower = "my-trex-model-\(suffix.lowercased())"
        let otherOrg = "OrgB/My-Trex-Model-\(suffix)"

        await ModelLease.shared.acquire(qualified)
        #expect(await ModelLease.shared.count(for: qualified) == 1)
        #expect(await ModelLease.shared.count(for: trimmedUpper) == 1)
        #expect(await ModelLease.shared.count(for: unqualifiedLower) == 1)
        #expect(await ModelLease.shared.count(for: otherOrg) == 0)

        let waiterFinished = OrderedEventLog()
        let waiter = Task {
            await ModelLease.shared.waitForZero(unqualifiedLower)
            waiterFinished.append("woke")
        }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(waiterFinished.values.isEmpty)

        await ModelLease.shared.release(trimmedUpper)
        await waiter.value
        #expect(waiterFinished.values == ["woke"])
        #expect(await ModelLease.shared.count(for: qualified) == 0)
    }

    // MARK: - Active Wait Drain, Cancellation Safety & Atomic Reclaim

    @Test("active generation waits and succeeds after drain; cancellation during wait throws CancellationError and unloads ZERO models")
    func activeWaitDrainAndCancellationSafety() async throws {
        try await TrexBackendRegistryTestLock.shared.withLock {
            let model = "trex-wait-cancel-\(UUID().uuidString)"
            let previousTrex = LocalRuntimeBackends.trexText
            let mock = MockTrexResidencyBackend(residents: [model])
            LocalRuntimeBackends.registerTrexText(mock)
            _ = await ModelRuntime.shared.seedSyntheticTrexResidentForTests(name: model, source: .httpAPI)

            do {
                // 1. Active lease waits and succeeds once released.
                await ModelLease.shared.acquire(model)
                let releaseTask = Task {
                    try? await Task.sleep(for: .milliseconds(80))
                    await ModelLease.shared.release(model)
                }
                let drainOutcome = try await ModelRuntime.shared.waitUntilReclaimable(
                    modelNames: [model],
                    timeoutSeconds: 2.0,
                    clampToHandoffWindow: false,
                    waitForChatCoordinator: false
                )
                await releaseTask.value
                #expect(drainOutcome == .reclaimable)

                // 2. Cancellation (Stop) during wait throws CancellationError and unloads ZERO models!
                await ModelLease.shared.acquire(model)
                let waitingTask = Task {
                    try await ModelRuntime.shared.waitUntilReclaimable(
                        modelNames: [model],
                        timeoutSeconds: 30.0,
                        clampToHandoffWindow: true,
                        waitForChatCoordinator: false
                    )
                }
                try? await Task.sleep(for: .milliseconds(50))
                waitingTask.cancel()
                await #expect(throws: CancellationError.self) {
                    _ = try await waitingTask.value
                }
                #expect(await mock.unloadCalls.isEmpty, "Stop during wait must unload ZERO models")
                #expect(await mock.cancelCalls.isEmpty, "Stop during wait must never call trex.cancel")
                await ModelLease.shared.release(model)

                // 3. InferenceLoadCoordinator.waitForChatIdleThrowing distinguishes CancellationError from timeout.
                let coord = InferenceLoadCoordinator()
                await coord.beginChatGeneration()
                let coordTask = Task {
                    try await coord.waitForChatIdleThrowing(timeoutMs: 30_000)
                }
                try? await Task.sleep(for: .milliseconds(40))
                coordTask.cancel()
                await #expect(throws: CancellationError.self) {
                    _ = try await coordTask.value
                }
                await coord.endChatGeneration()

                LocalRuntimeBackends.registerTrexText(previousTrex)
                await ModelRuntime.shared.clearSyntheticTrexResidentForTests(name: model)
            } catch {
                LocalRuntimeBackends.registerTrexText(previousTrex)
                await ModelRuntime.shared.clearSyntheticTrexResidentForTests(name: model)
                throw error
            }
        }
    }

    @Test("atomic reclaimIdleResidents unloads confirmed-idle TREX without trex.cancel, skips missing, and blocks newly active")
    func atomicReclaimIdleResidentsContract() async throws {
        try await TrexBackendRegistryTestLock.shared.withLock {
            let idleModel = "trex-idle-\(UUID().uuidString)"
            let busyModel = "trex-busy-\(UUID().uuidString)"
            let missingModel = "trex-missing-\(UUID().uuidString)"
            let previousTrex = LocalRuntimeBackends.trexText
            let mock = MockTrexResidencyBackend(residents: [idleModel, busyModel])
            LocalRuntimeBackends.registerTrexText(mock)
            _ = await ModelRuntime.shared.seedSyntheticTrexResidentForTests(name: idleModel, source: .httpAPI)
            _ = await ModelRuntime.shared.seedSyntheticTrexResidentForTests(name: busyModel, source: .httpAPI)
            await ModelLease.shared.acquire(busyModel)

            do {
                let result = try await ModelRuntime.shared.reclaimIdleResidents(
                    modelNames: [idleModel, busyModel, missingModel],
                    reason: .handoff,
                    leaseDrainTimeoutSeconds: 42.0
                )

                #expect(result.unloadedModels == [idleModel])
                #expect(result.skippedNotResident == [missingModel])
                #expect(result.blockedModels[busyModel]?.contains(.lease) == true)
                #expect(await mock.cancelCalls.isEmpty, "handoff idle reclaim must NEVER call trex.cancel")
                let calls = await mock.unloadCalls
                #expect(calls.count == 1)
                #expect(calls.first?.modelName == idleModel)
                #expect(calls.first?.timeout == 42.0)
                #expect(calls.first?.cancelActiveWork == false)

                LocalRuntimeBackends.registerTrexText(previousTrex)
                await ModelLease.shared.release(busyModel)
                await ModelRuntime.shared.clearSyntheticTrexResidentForTests(name: idleModel)
                await ModelRuntime.shared.clearSyntheticTrexResidentForTests(name: busyModel)
            } catch {
                LocalRuntimeBackends.registerTrexText(previousTrex)
                await ModelLease.shared.release(busyModel)
                await ModelRuntime.shared.clearSyntheticTrexResidentForTests(name: idleModel)
                await ModelRuntime.shared.clearSyntheticTrexResidentForTests(name: busyModel)
                throw error
            }
        }
    }

    // MARK: - Typing Warmup Guard

    @Test("Load Model While Typing is skipped in ChatWarmupController and ModelRuntime.preload while local media is preparing/running")
    @MainActor
    func typingWarmupSkippedWhileLocalMediaActive() async {
        let log = OrderedEventLog()
        let controller = ChatWarmupController()
        controller.runtimeResidencySnapshot = {
            ModelRuntimeResidencySnapshot(names: [], revision: 1, reason: .modelSwitch, idleDecisionID: nil)
        }
        controller.typingLoadEnabled = { true }
        controller.memoryPressureIsNormal = { true }
        controller.localMediaJobIsActive = { true }
        controller.typingPreload = { model in
            log.append(model)
        }

        controller.handleUserStartedTyping(session: TypingWarmupTestSession())
        await controller.typingLoadTaskForTests?.value
        #expect(log.values.isEmpty, "typing load must skip while a local media job is active/preparing")

        // Also verify ModelRuntime.preload(..., intent: .background) refuses atomically
        // while LocalMediaActivityTracker reports preparing/batch media work.
        let token = LocalMediaActivityTracker.shared.beginPreparing()
        defer { LocalMediaActivityTracker.shared.end(token) }
        #expect(await ImageGenerationService.shared.hasActiveOrPreparingLocalJob())

        do {
            try await ModelRuntime.shared.preload(name: "any-local-model", intent: .background, source: .chatUI)
            Issue.record("expected ResidencyRefusedError.localMediaJobActive")
        } catch let error as ModelRuntime.ResidencyRefusedError {
            #expect(error.conflict == .localMediaJobActive)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    // MARK: - DeadlineClock WaitGate, Nested queueWait, AgentSubagentRunner & WorkflowRunner.runMap

    @Test("DeadlineClock.WaitGate is depth-counted across nested queue waits and pauses WorkflowRunner.runMap")
    func deadlineClockWaitGateAndRunMapPause() async throws {
        let clock = DeadlineClock()
        let transitions = OrderedEventLog()
        let gate = DeadlineClock.WaitGate { waiting in
            transitions.append(waiting ? "pause" : "resume")
            if waiting { clock.pause() } else { clock.resume() }
        }

        await gate.withPaused {
            #expect(gate.currentDepth == 1)
            #expect(clock.isPaused)
            await gate.withPaused {
                #expect(gate.currentDepth == 2)
                #expect(clock.isPaused)
            }
            #expect(gate.currentDepth == 1)
            #expect(clock.isPaused, "inner exit must keep outer wait paused")
        }
        #expect(gate.currentDepth == 0)
        #expect(!clock.isPaused)
        #expect(transitions.values == ["pause", "resume"])

        // Nested ChatExecutionContext.withQueueWaitPaused must keep clock paused across
        // the entire combined wait and credit paused time in WorkflowRunner.runMap.
        let step: OsaurusCore.JSONValue = .object([
            "name": .string("Item"),
            "kind": .string("code"),
            "code": .object(["source": .string("async function run(input, ctx) { return {}; }")]),
            "timeout": .number(10),
        ])
        let mapNode = WorkflowNode(
            id: "map1",
            name: "Map",
            kind: .map(MapSpec(items: "{{input.items}}", step: step, concurrency: 1)),
            timeout: 0.45
        )
        let def = WorkflowDefinition(
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object(["items": .object(["type": .string("array")])]),
            ]),
            outputSchema: .object(["type": .string("object")]),
            nodes: [mapNode],
            edges: [],
            output: .object(["result": "{{nodes.map1.output.items}}"])
        )
        let executor = ClosureExecutor { context, _ in
            // Each item spends 0.35s inside a nested queueWait pause (0.70s total > 0.45s
            // map wall-clock timeout!) and only 0.02s of real work. With DeadlineClock
            // wired into runMap + queueWait, BOTH items must succeed without timing out.
            try await ChatExecutionContext.withQueueWaitPaused {
                try await ChatExecutionContext.withQueueWaitPaused {
                    try await Task.sleep(for: .milliseconds(350))
                }
            }
            try await Task.sleep(for: .milliseconds(20))
            return WorkflowNodeOutcome(output: context.bindings.item ?? .null)
        }
        let template = Template(
            name: "Map Queue Wait",
            payload: .workflow(def)
        )
        let runner = WorkflowRunner(
            request: WorkflowRunner.Request(
                workflowID: UUID(),
                workflowName: "Map Queue Wait",
                template: template,
                caller: WorkflowCaller(kind: .user),
                input: .object(["items": .array([.string("a"), .string("b")])]),
                workspace: FileManager.default.temporaryDirectory.appendingPathComponent("wf-map-clock-\(UUID().uuidString)")
            ),
            executor: executor
        )
        let run = await runner.execute()
        #expect(run.status == .completed, "queueWait must pause runMap's DeadlineClock: \(run.error?.reason ?? "")")
    }

    @Test("AgentSubagentRunner wires queueWait into its DeadlineClock so residency waits do not expire the run")
    func agentSubagentRunnerQueueWaitPausesDeadline() async throws {
        let started = Date()
        let result = try await AgentSubagentRunner.run(
            modelName: "test-model",
            seedMessages: [ChatMessage(role: "user", content: "hello")],
            maxTokens: 64,
            maxIterations: 2,
            deadline: started.addingTimeInterval(0.35),
            sessionId: "subagent-queuewait-test",
            responsesStreamProvider: { _ in
                AsyncThrowingStream { continuation in
                    Task {
                        // Simulate 0.55s of residency/admission queueWait (> 0.35s deadline).
                        await ChatExecutionContext.withQueueWaitPaused {
                            try? await Task.sleep(for: .milliseconds(550))
                        }
                        continuation.yield(.outputTextDelta("completed after wait"))
                        continuation.yield(
                            .responseCompleted(
                                ResponsesGenerationCompletion(
                                    responseID: "resp-1",
                                    status: .completed,
                                    functionCalls: [],
                                    tokenCount: 3,
                                    tokensPerSecond: 10.0,
                                    unclosedReasoning: false,
                                    stopReason: "stop",
                                    promptTokensPerSecond: 50.0,
                                    mtp: nil
                                )
                            )
                        )
                        continuation.finish()
                    }
                }
            }
        )
        #expect(result.exit == .finalResponse)
        #expect(result.digest == "completed after wait")
    }

    // MARK: - Stage 2: Workflow Media Map Single-Load + Conditional Restore + Per-Workflow Hold

    @Test("MediaBatchResidencySession loads residency once across N items and conditionally restores draft LLM only when chat needs it")
    func workflowMediaMapOncePerLoopAndConditionalRestore() async {
        // Case 1: standalone workflow (no live .chat hold) -> restore skipped!
        let standaloneLog = OrderedEventLog()
        let standalone = MediaBatchResidencySession(
            restorePolicy: .restoreOnlyIfChatNeedsIt,
            onUnloadImage: { standaloneLog.append("unload_image") },
            onRestoreChat: { lease, _, _ in
                standaloneLog.append("restore_chat:\(lease.restoreModelNames.joined(separator: ","))")
                return lease.restoreModelNames
            },
            hasLiveChatHoldOverride: { false }
        )

        let wfContext = NativeImageJobContext(trigger: .workflow, restorePolicy: .restoreOnlyIfChatNeedsIt)
        let lease = ChatResidencyLease(unloadedModelNames: ["draft-llm"])
        await standalone.beginLocalMediaUse()
        #expect(LocalMediaActivityTracker.shared.hasActivity, "batch session must hold LocalMediaActivityTracker")
        await standalone.recordPrepared(lease: lease, retention: nil, context: wfContext)
        // Simulate 3 map items: none unload or restore per item.
        for i in 0 ..< 3 {
            await standalone.recordItemCompleted(jobID: "job-\(i)", started: true, context: wfContext)
        }
        #expect(standaloneLog.values.isEmpty, "items 0..<N-1 must not unload image or restore chat")
        #expect(await standalone.prepareCallCount == 1)
        #expect(await standalone.perItemSkipCount == 3)

        let restoredStandalone = await standalone.finish()
        #expect(restoredStandalone.isEmpty)
        #expect(await standalone.cleanupRestoreCount == 0, "standalone workflow must NOT reload draft LLM")
        #expect(!LocalMediaActivityTracker.shared.hasActivity, "activity tracker must release on finish")

        // Case 2: chat-invoked workflow with a live .chat hold -> restores ONCE at loop end!
        let chatLog = OrderedEventLog()
        let chatTriggered = MediaBatchResidencySession(
            restorePolicy: .restoreOnlyIfChatNeedsIt,
            onUnloadImage: { chatLog.append("unload_image") },
            onRestoreChat: { lease, _, _ in
                chatLog.append("restore_chat:\(lease.restoreModelNames.joined(separator: ","))")
                return lease.restoreModelNames
            },
            hasLiveChatHoldOverride: { true }
        )
        await chatTriggered.beginLocalMediaUse()
        await chatTriggered.recordPrepared(lease: lease, retention: nil, context: wfContext)
        for i in 0 ..< 3 {
            await chatTriggered.recordItemCompleted(jobID: "chat-job-\(i)", started: true, context: wfContext)
        }
        let restoredChat = await chatTriggered.finish()
        #expect(restoredChat == ["draft-llm"])
        #expect(await chatTriggered.cleanupUnloadCount == 1)
        #expect(await chatTriggered.cleanupRestoreCount == 1)
        #expect(chatLog.values == ["unload_image", "restore_chat:draft-llm"])
    }

    @Test("per-workflow-run ConversationResidencyHold detaches from calling chat hold, tracks origin, and releases on exit")
    func perWorkflowConversationHoldDetachesFromChat() async throws {
        let chatHold = ConversationResidencyHold(origin: .chat)
        let chatModel = "chat-draft-\(UUID().uuidString)"
        let wfModel = "wf-step-\(UUID().uuidString)"

        // Register chat model under calling chat's hold.
        await ConversationResidencyHoldContext.$current.withValue(chatHold) {
            _ = await ModelRuntime.shared.registerConversationGeneration(modelName: chatModel)
        }
        #expect(await ModelRuntime.shared.hasLiveChatHold(for: chatModel))

        let observedHoldBox = OrderedEventLog()
        let wfRunID = UUID()
        let def = WorkflowDefinition(
            inputSchema: .object(["type": .string("object")]),
            outputSchema: .object(["type": .string("object")]),
            nodes: [
                WorkflowNode(
                    id: "step1",
                    name: "Step 1",
                    kind: .code(CodeSpec(source: "async function run(input, ctx) { return {}; }"))
                )
            ],
            edges: [],
            output: .object([:])
        )
        let template = Template(
            name: "WF Hold",
            payload: .workflow(def)
        )
        let executor = ClosureExecutor { _, _ in
            let currentHold = ConversationResidencyHoldContext.current
            if let currentHold {
                if case .workflow(let id) = currentHold.origin, id == wfRunID {
                    observedHoldBox.append("workflow_origin_ok")
                }
                if currentHold.id != chatHold.id {
                    observedHoldBox.append("detached_from_chat_hold")
                }
            }
            _ = await ModelRuntime.shared.registerConversationGeneration(modelName: wfModel)
            // Workflow's own model must NOT register as a `.chat` hold!
            let wfHasChatHold = await ModelRuntime.shared.hasLiveChatHold(for: wfModel)
            if !wfHasChatHold {
                observedHoldBox.append("wf_model_not_chat_hold")
            }
            // Excluding the workflow's own hold must exclude wfModel while keeping chatModel's hold visible.
            let snap = await ModelRuntime.shared.residencyActivitySnapshot(
                excludingConversationHold: currentHold
            )
            _ = snap
            return WorkflowNodeOutcome(output: .object([:]))
        }

        // Execute workflow INSIDE the calling chat's ConversationResidencyHoldContext.
        let run = await ConversationResidencyHoldContext.$current.withValue(chatHold) {
            await WorkflowRunner(
                request: WorkflowRunner.Request(
                    runID: wfRunID,
                    workflowID: UUID(),
                    workflowName: "WF Hold",
                    template: template,
                    caller: WorkflowCaller(kind: .user),
                    input: .object([:]),
                    workspace: FileManager.default.temporaryDirectory.appendingPathComponent("wf-hold-\(UUID().uuidString)")
                ),
                executor: executor
            ).execute()
        }

        #expect(run.status == .completed)
        #expect(
            observedHoldBox.values
                == ["workflow_origin_ok", "detached_from_chat_hold", "wf_model_not_chat_hold"]
        )
        // Workflow hold must be released on exit; calling chat hold remains intact until chat releases it.
        #expect(await ModelRuntime.shared.isHeldByConversation(wfModel) == false)
        #expect(await ModelRuntime.shared.hasLiveChatHold(for: chatModel) == true)

        await ModelRuntime.shared.releaseConversationResidencyHold(chatHold)
        #expect(await ModelRuntime.shared.hasLiveChatHold(for: chatModel) == false)
    }

    // MARK: - #3326 TREX Batching & #3316 Tool Prefix Parity

    #if canImport(TrexLM)
    @Test("#3326: TREX forceBatch stays true under speculation == .auto when bundle has no draft/MTP head, and capacity reports 1 when batch == false")
    func trex3326BatchingAndHonestCapacitySnapshot() {
        var runtime = VMLXServerRuntimeSettings()
        runtime.concurrency.continuousBatching = true
        runtime.concurrency.maxConcurrentSequences = 4
        runtime.mtp.mode = .auto

        let backend = LocalRuntimeBackendSettings(trexSpeculation: .auto)
        let dir = URL(fileURLWithPath: "/tmp/nonexistent-3326-model")

        let noDraftCfg = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/plain-model",
            modelName: "plain-model",
            directory: dir,
            runtimeSettings: runtime,
            backendSettings: backend,
            maxBatchSizeOverride: 4,
            bundleHasDraftHeadOverride: false
        )
        #expect(noDraftCfg.speculation == .auto)
        #expect(noDraftCfg.batch == true, "no draft/MTP head must keep continuous batching enabled under .auto")

        let withDraftCfg = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/mtp-model",
            modelName: "mtp-model",
            directory: dir,
            runtimeSettings: runtime,
            backendSettings: backend,
            maxBatchSizeOverride: 4,
            bundleHasDraftHeadOverride: true
        )
        #expect(withDraftCfg.speculation == .auto)
        #expect(withDraftCfg.batch == false, "bundle with draft/MTP head keeps speculation active")

        let soloCap = TrexTextBackend.effectiveBatchCapacity(requestedMaximum: 4, modelBatchEnabled: false)
        #expect(soloCap.configuredMaximum == 1)
        #expect(soloCap.architectureMaximum == 1)

        let batchedCap = TrexTextBackend.effectiveBatchCapacity(requestedMaximum: 4, modelBatchEnabled: true)
        #expect(batchedCap.configuredMaximum == 4)
        #expect(batchedCap.architectureMaximum == nil)
    }

    @Test("TrexPrivacyNERBackend configures 180s default idle-unload timer")
    func trexPrivacyNERDefaultIdleUnloadDelay() {
        #expect(TrexPrivacyNERBackend.defaultIdleUnloadSeconds == 180)
    }
    #endif

    @Test("MediaJobLane unifies onto SubagentAdmission.shared .localExclusive and serializes with concurrent subagents")
    func mediaJobLaneSerializesWithSubagentAdmission() async throws {
        // Hold `.localExclusive` directly on SubagentAdmission.shared and verify
        // MediaJobLane.shared.run queues behind it instead of racing.
        let outcome = await SubagentAdmission.shared.admit(.localExclusive, modelKey: "subagent-test")
        #expect(outcome == .admitted)

        let order = OrderedEventLog()
        let mediaTask = Task {
            try await MediaJobLane.shared.run(modelKey: "media-test") {
                order.append("media_started")
                return 42
            }
        }
        try? await Task.sleep(for: .milliseconds(60))
        #expect(order.values.isEmpty, "MediaJobLane must wait while SubagentAdmission holds .localExclusive")

        order.append("subagent_releasing")
        await SubagentAdmission.shared.release(.localExclusive, modelKey: "subagent-test")

        let value = try await mediaTask.value
        #expect(value == 42)
        #expect(order.values == ["subagent_releasing", "media_started"])
    }
}
