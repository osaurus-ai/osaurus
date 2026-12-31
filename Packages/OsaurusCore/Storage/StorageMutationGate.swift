//
//  StorageMutationGate.swift
//  osaurus
//
//  Slim readiness gate for at-rest storage. The only thing the gate
//  guards is key rotation: `StorageExportService.rotateStorageKey`
//  calls `beginMutating()` before it quiesces + rekeys every database and
//  `endMutating()` after. While `isMutating` is true, any
//  `*Database.open()` that hits `blockingAwaitNotMutating()` parks so
//  it can't open a half-rekeyed file with the wrong key.
//
//  Fast path is completely lock-free and main-actor-free: a single
//  atomic load that returns immediately when no rotation is running
//  (the overwhelmingly common case, including every launch).
//

import Foundation
import os

@MainActor
public final class StorageMutationGate {
    public static let shared = StorageMutationGate()

    /// True only while a key rotation is actively re-encrypting
    /// databases. Mirrored to the lock-free `Self.isMutatingAtomic`
    /// so `blockingAwaitNotMutating()` can poll without hopping onto
    /// the main actor.
    public private(set) var isMutating: Bool = false {
        didSet { Self.isMutatingAtomic.store(isMutating) }
    }

    /// Cross-thread mirror of `isMutating` for the blocking fast
    /// path. Reads happen from arbitrary threads (every
    /// `*Database.open()` hits the gate defensively); writes happen
    /// on the main actor via the `didSet` above.
    nonisolated private static let isMutatingAtomic = AtomicBool(false)

    /// Lock-free check for main-actor launch paths that prefer to defer
    /// (and retry later) rather than park the UI while a rotation runs.
    nonisolated public static var isRotationInFlight: Bool { isMutatingAtomic.load() }

    /// Monotonic count of mutations that have ever *begun*. Lets an open
    /// path close the check-then-open TOCTOU: snapshot the epoch after the
    /// gate clears, open, then verify the epoch is unchanged (and no
    /// mutation is in flight). If it moved, a quiesce/swap/rekey ran while
    /// the file was being opened and the fresh connection may span the
    /// swap — close and retry (see `PluginDatabase.open()`).
    nonisolated private static let mutationEpochAtomic = OSAllocatedUnfairLock<UInt64>(
        initialState: 0)

    nonisolated public static var mutationEpoch: UInt64 {
        mutationEpochAtomic.withLock { $0 }
    }

    /// Posted after a key rotation finishes (`endMutating`). Launch paths
    /// that skipped a load while a rotation was in flight observe this to
    /// retry once storage has settled.
    public static let didFinishMutatingNotification = Notification.Name(
        "StorageMutationGate.didFinishMutating"
    )

    /// Continuations parked by `awaitNotMutating` while a rotation is
    /// in flight. Drained by `endMutating()`.
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private init() {}

    /// Isolated instance for unit tests. The park/resume semantics tests
    /// must not use `shared`: other suites running in parallel (storage
    /// migration, key rotation) call `endMutating()` on the singleton and
    /// wake the test's parked probes early. Note the `isMutating` didSet
    /// still mirrors into the process-wide atomic; harmless under tests,
    /// where `blockingAwaitNotMutating()` early-returns anyway.
    static func makeForTesting() -> StorageMutationGate {
        StorageMutationGate()
    }

    // MARK: - Rotation hooks

    /// Called by `StorageExportService.rotateStorageKey` before it
    /// starts re-encrypting. Blocks every subsequent
    /// `blockingAwaitNotMutating` / `awaitNotMutating` caller until
    /// `endMutating()` runs.
    public func beginMutating() {
        Self.mutationEpochAtomic.withLock { $0 &+= 1 }
        isMutating = true
    }

    /// Companion to `beginMutating`. Wakes up everything parked in
    /// `awaitNotMutating`.
    public func endMutating() {
        isMutating = false
        let parked = waiters
        waiters.removeAll()
        for cont in parked { cont.resume() }
        NotificationCenter.default.post(name: Self.didFinishMutatingNotification, object: nil)
    }

    /// `endMutating()` for a mutation that ran off the main thread. Clears
    /// the lock-free flag before hopping to the main actor, so a main thread
    /// parked in `blockingAwaitNotMutating()` is let go: it is usually inside
    /// a main-actor job, where the hop itself could never run
    /// (APPLE-MACOS-33G).
    nonisolated public func finishMutating() async {
        Self.isMutatingAtomic.store(false)
        await MainActor.run { endMutating() }
    }

    // MARK: - Gating

    /// Async gate: resolves immediately unless a rotation is in
    /// flight, in which case it parks until `endMutating()` runs.
    public func awaitNotMutating() async {
        while isMutating {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if !isMutating {
                    cont.resume()
                } else {
                    waiters.append(cont)
                }
            }
        }
    }

    /// True when `blockingAwaitNotMutating()` is a no-op for this process:
    /// keychain-disabled processes and test runs (tests use isolated
    /// temporary databases and don't rotate the real storage key under the
    /// gate; bypassing prevents Swift Concurrency deadlocks when tests run
    /// on the MainActor and hit the semaphore wait). Open paths that retry
    /// on the mutation epoch must not spin when the gate never parks them.
    nonisolated public static var blockingGateIsBypassed: Bool {
        StorageKeyManager.disablesKeychainForProcess || RuntimeEnvironment.isUnderTests
    }

    /// Synchronous gate for callers that can't go async (the
    /// `*Database.open()` paths). Fast path is a lock-free atomic
    /// poll. The slow path (only while a rotation is running) spins
    /// the main run loop so the UI keeps painting while it waits.
    nonisolated public static func blockingAwaitNotMutating() {
        if blockingGateIsBypassed {
            return
        }

        // Fast path: no rotation running.
        if !isMutatingAtomic.load() {
            return
        }

        // Slow path: park until the rotation finishes.
        if Thread.isMainThread {
            // Ledger entry: the run-loop spin keeps the UI painting, but a
            // rotation that never ends would still be a user-visible stall —
            // the watchdog should attribute it to the storage gate.
            let token = MainThreadOperationLedger.shared.begin(
                subsystem: "storage", operation: "await-key-rotation"
            )
            defer { MainThreadOperationLedger.shared.end(token) }
            parkMainThreadWhileMutating()
        } else {
            let semaphore = DispatchSemaphore(value: 0)
            Task { @MainActor in
                await shared.awaitNotMutating()
                semaphore.signal()
            }
            semaphore.wait()
        }
    }

    /// Spins the main run loop until no mutation is running. Polls the
    /// lock-free flag: a run loop nested in a main-actor job never runs other
    /// main-actor work, so waiting on a `@MainActor` task here deadlocks.
    /// Returns false when `timeout` passed first.
    @discardableResult
    nonisolated static func parkMainThreadWhileMutating(timeout: TimeInterval = .infinity) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while isMutatingAtomic.load() {
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.02)
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        return true
    }
}
