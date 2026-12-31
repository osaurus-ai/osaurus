//
//  StorageMutationGateTests.swift
//  osaurusTests
//
//  Coverage for the rotation-parking semantics on
//  `StorageMutationGate`:
//
//  - `awaitNotMutating()` blocks while `isMutating == true`, then
//    unblocks once `endMutating()` is called (the contract used
//    by `StorageExportService.rotateStorageKey`).
//  - `endMutating()` drains every parked waiter.
//  - the lock-free `blockingAwaitNotMutating()` fast path returns
//    without hopping onto the main actor when no rotation is running.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct StorageMutationGateTests {

    @Test
    @MainActor
    func awaitNotMutating_parksWhileMutatingAndUnblocksOnEnd() async throws {
        // Isolated instance: parallel suites (storage migration/rotation)
        // call `endMutating()` on `shared` and would wake the probe early.
        let gate = StorageMutationGate.makeForTesting()

        // Park `awaitNotMutating` in a Task so we can observe whether
        // it returns prematurely.
        gate.beginMutating()
        // Monotonic clock: wall-clock `Date` values can tie (or step
        // backward under NTP slew) at this resolution, which made the
        // ordering assertion flaky.
        let probe = Task { @MainActor in
            await gate.awaitNotMutating()
            return ContinuousClock.now
        }

        // Sleep a tick to let the probe park.
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(!probe.isCancelled)

        let beforeEnd = ContinuousClock.now
        gate.endMutating()
        let returnedAt = await probe.value
        // Probe must have returned after we called endMutating.
        #expect(returnedAt >= beforeEnd)
    }

    @Test
    @MainActor
    func endMutating_drainsAllParkedWaiters() async throws {
        let gate = StorageMutationGate.makeForTesting()
        gate.beginMutating()

        // Park multiple awaiters concurrently.
        let probes: [Task<Void, Never>] = (0 ..< 5).map { _ in
            Task { @MainActor in
                await gate.awaitNotMutating()
            }
        }
        try await Task.sleep(nanoseconds: 50_000_000)

        gate.endMutating()
        for p in probes {
            await p.value
        }
        // All five resumed without us having to call endMutating again.
        #expect(true)
    }

    /// APPLE-MACOS-33G: a main-actor job that opened a database during the
    /// launch conversion parked the main thread, and the conversion could
    /// only finish on the main actor. This test body is such a job.
    @Test
    @MainActor
    func parkedMainThread_isReleasedWithoutTheMainActor() async {
        let gate = StorageMutationGate.makeForTesting()
        gate.beginMutating()
        let finish = Task.detached {
            try? await Task.sleep(for: .milliseconds(100))
            await gate.finishMutating()
        }
        #expect(StorageMutationGate.parkMainThreadWhileMutating(timeout: 10))
        #expect(gate.isMutating, "the main-actor half can't have run while this thread was parked")
        await finish.value
        #expect(!gate.isMutating)
    }

    @Test
    @MainActor
    func finishMutating_resumesParkedWaiters() async {
        let gate = StorageMutationGate.makeForTesting()
        gate.beginMutating()
        let probe = Task { @MainActor in await gate.awaitNotMutating() }
        await Task.yield()
        await gate.finishMutating()
        await probe.value
        #expect(!gate.isMutating)
    }

    /// Pins the lock-free fast path of `blockingAwaitNotMutating`.
    /// When no rotation is running the call must return without
    /// scheduling a Task, hopping onto the main actor, or pumping
    /// the run loop. We verify by hammering the gate from many
    /// threads.
    @Test
    @MainActor
    func blockingAwaitNotMutating_fastPathDoesNotTouchMainActor() async throws {
        // 16 background hammerers + a deadline. 16 × 1000 = 16k
        // calls. Even at 10µs per atomic load on slow hardware
        // that's 160ms total.
        let start = Date()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 16 {
                group.addTask {
                    for _ in 0 ..< 1000 {
                        StorageMutationGate.blockingAwaitNotMutating()
                    }
                }
            }
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 2.0, "16k blockingAwaitNotMutating calls took \(elapsed)s — fast path regressed")
    }
}
