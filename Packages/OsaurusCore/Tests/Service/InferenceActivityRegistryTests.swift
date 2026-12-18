import Foundation
import Testing
@testable import OsaurusCore

@Suite("Inference activity registry")
struct InferenceActivityRegistryTests {
    private final class CancellationProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []

        func record(_ id: String) {
            lock.withLock { storage.append(id) }
        }

        var ids: [String] {
            lock.withLock { storage }
        }
    }

    @Test("tracks source and lifecycle phase until terminal cleanup")
    func lifecycle() async {
        let registry = InferenceActivityRegistry()
        let id = UUID()

        await registry.begin(
            id: id,
            modelName: "example/model",
            source: .channel,
            sessionID: "channel-7",
            phase: .loading
        )
        await registry.update(id: id, phase: .prefilling)

        let active = await registry.snapshot()
        #expect(active.count == 1)
        #expect(active.first?.id == id)
        #expect(active.first?.source == .channel)
        #expect(active.first?.sessionID == "channel-7")
        #expect(active.first?.phase == .prefilling)
        #expect(active.first?.canCancel == false)

        await registry.update(id: id, phase: .unloading)
        #expect(await registry.snapshot().first?.phase == .unloading)

        await registry.finish(id: id)
        #expect(await registry.snapshot().isEmpty)
    }

    @Test("cancels only the selected request when two requests share a model")
    func exactRequestCancellation() async {
        let registry = InferenceActivityRegistry()
        let probe = CancellationProbe()
        let first = UUID()
        let second = UUID()

        for id in [first, second] {
            await registry.begin(
                id: id,
                modelName: "same/model",
                source: .httpAPI,
                sessionID: nil,
                phase: .queued
            )
        }
        await registry.installCancellation(id: first) {
            probe.record("first")
        }
        await registry.installCancellation(id: second) {
            probe.record("second")
        }

        #expect(await registry.cancel(id: first))
        #expect(probe.ids == ["first"])
        let active = await registry.snapshot()
        #expect(active.count == 2)
        #expect(active.first(where: { $0.id == first })?.cancellationRequested == true)
        #expect(active.first(where: { $0.id == second })?.cancellationRequested == false)
    }

    @Test("preserves distinct producer attribution")
    func producerAttribution() {
        #expect(SessionSource.delegation.inferenceSource == .chatUI)
        #expect(SessionSource.channel.inferenceSource == .channel)
        #expect(SessionSource.schedule.inferenceSource == .schedule)
        #expect(SessionSource.watcher.inferenceSource == .watcher)
        #expect(SessionSource.selfSchedule.inferenceSource == .selfSchedule)
        #expect(SessionSource.http.inferenceSource == .httpAPI)

        let channel = GenerationParameters(
            temperature: nil,
            maxTokens: 32,
            requestSource: .channel
        )
        #expect(channel.activitySource == .channel)

        let delegated = GenerationParameters(
            temperature: nil,
            maxTokens: 32,
            activitySource: .agent,
            requestSource: .chatUI
        )
        #expect(delegated.requestSource == .chatUI)
        #expect(delegated.activitySource == .agent)
    }

    @Test("holds a single latency-critical App Nap assertion across concurrent requests and releases on idle")
    func systemActivityAssertionRefCount() async {
        final class ActivityCounters: @unchecked Sendable {
            private let lock = NSLock()
            var begins = 0
            var ends = 0
            var lastOptions: ProcessInfo.ActivityOptions = []

            func recordBegin(_ options: ProcessInfo.ActivityOptions) -> NSObjectProtocol {
                lock.withLock {
                    begins += 1
                    lastOptions = options
                }
                return NSObject()
            }

            func recordEnd() {
                lock.withLock { ends += 1 }
            }
        }

        let counters = ActivityCounters()
        let registry = InferenceActivityRegistry(
            beginSystemActivity: { options, _ in counters.recordBegin(options) },
            endSystemActivity: { _ in counters.recordEnd() }
        )

        let id1 = UUID()
        let id2 = UUID()

        await registry.begin(id: id1, modelName: "m", source: .httpAPI, sessionID: nil, phase: .loading)
        #expect(counters.begins == 1)
        #expect(counters.ends == 0)
        #expect(counters.lastOptions.contains(.latencyCritical))
        #expect(counters.lastOptions.contains(.userInitiatedAllowingIdleSystemSleep))

        // Second concurrent request reuses the existing assertion.
        await registry.begin(id: id2, modelName: "m", source: .chatUI, sessionID: nil, phase: .prefilling)
        #expect(counters.begins == 1)
        #expect(counters.ends == 0)

        // Finishing the first keeps the assertion active for the second.
        await registry.finish(id: id1)
        #expect(counters.ends == 0)

        // Finishing the last releases the assertion cleanly.
        await registry.finish(id: id2)
        #expect(counters.ends == 1)

        // A later request acquires a fresh assertion cleanly.
        let id3 = UUID()
        await registry.begin(id: id3, modelName: "m", source: .httpAPI, sessionID: nil, phase: .generating)
        #expect(counters.begins == 2)
        await registry.finish(id: id3)
        #expect(counters.ends == 2)

        // Duplicate begin with the same ID refcounts instead of letting the old finish drop the new lease.
        let dupID = UUID()
        await registry.begin(id: dupID, modelName: "m", source: .httpAPI, sessionID: nil, phase: .loading)
        await registry.begin(id: dupID, modelName: "m", source: .httpAPI, sessionID: nil, phase: .generating)
        #expect(counters.begins == 3)
        await registry.finish(id: dupID)
        #expect(counters.ends == 2)
        #expect(await registry.snapshot().count == 1)
        await registry.finish(id: dupID)
        #expect(counters.ends == 3)
        #expect(await registry.snapshot().isEmpty)

        // Idle `.unloading` entries do NOT acquire a `.latencyCritical` OS power assertion.
        let unloadID = UUID()
        await registry.begin(id: unloadID, modelName: "m", source: .chatUI, sessionID: nil, phase: .unloading)
        #expect(counters.begins == 3)
        await registry.finish(id: unloadID)
        #expect(counters.ends == 3)
    }
}
