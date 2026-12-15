//
//  ModelResidencyManager.swift
//  osaurus
//
//  Actor-isolated idle timers for local model memory residency.
//

import Foundation

/// Schedules idle unloads after a model's final generation lease drops.
///
/// The actor owns only Osaurus policy state. `ModelRuntime` remains the
/// authority for loading/unloading containers, while `ModelLease` remains the
/// crash-safety boundary that proves no stream is still using model buffers.
public actor ModelResidencyManager {
    public struct Snapshot: Equatable, Sendable {
        public var modelName: String
        public var ownerDecisionID: UInt64?
        public var lastUsedAt: Date
        public var unloadAt: Date?
        public var policy: ModelIdleResidencyPolicy
    }

    public typealias Sleep = @Sendable (UInt64) async -> Void

    public static let shared = ModelResidencyManager()

    private struct Entry {
        var generation: UInt64
        /// Runtime-owned identity for the idle policy decision that installed
        /// this timer. `nil` is reserved for non-runtime/test callers. Keeping
        /// it alongside the manager generation lets a focus activation cancel
        /// only the timer it observed without deleting a newer replacement.
        var ownerDecisionID: UInt64?
        var lastUsedAt: Date
        var unloadAt: Date?
        var policy: ModelIdleResidencyPolicy
        var task: Task<Void, Never>?
        /// The guarded fire path, kept so `fireOverdue` can run it after sleep.
        var callbacks: Callbacks?
    }

    private struct Callbacks {
        var unload: @Sendable (String) async -> Void
        var leaseCount: @Sendable (String) async -> Int
        var isResident: @Sendable (String) async -> Bool
        var shouldStillUnload: @Sendable (String) async -> Bool
    }

    private var entries: [String: Entry] = [:]
    private var nextGeneration: UInt64 = 0
    private let sleep: Sleep

    public init(
        sleep: @escaping Sleep = { nanoseconds in
            try? await Task.sleep(nanoseconds: nanoseconds)
        }
    ) {
        self.sleep = sleep
    }

    /// Mark a model as actively used and cancel any pending idle timer.
    public func markActive(modelName: String, now: Date = Date()) {
        nextGeneration &+= 1
        let existing = entries[modelName]
        existing?.task?.cancel()
        entries[modelName] = Entry(
            generation: nextGeneration,
            ownerDecisionID: nil,
            lastUsedAt: now,
            unloadAt: nil,
            policy: existing?.policy ?? .never,
            task: nil,
            callbacks: nil
        )
    }

    /// Schedule the policy decision that runs after a generation lease drops.
    public func scheduleIdleUnload(
        modelName: String,
        policy: ModelIdleResidencyPolicy,
        ownerDecisionID: UInt64? = nil,
        now: Date = Date(),
        unload: @Sendable @escaping (String) async -> Void,
        leaseCount: @Sendable @escaping (String) async -> Int,
        isResident: @Sendable @escaping (String) async -> Bool,
        shouldStillUnload: @Sendable @escaping (String) async -> Bool = { _ in true }
    ) {
        nextGeneration &+= 1
        let generation = nextGeneration
        entries[modelName]?.task?.cancel()
        let callbacks = Callbacks(
            unload: unload,
            leaseCount: leaseCount,
            isResident: isResident,
            shouldStillUnload: shouldStillUnload
        )

        let unloadAt: Date?
        let delayNanoseconds: UInt64?
        switch policy {
        case .immediately:
            unloadAt = now
            delayNanoseconds = 0
        case .afterSeconds(let seconds):
            let clamped = max(0, seconds)
            unloadAt = now.addingTimeInterval(TimeInterval(clamped))
            delayNanoseconds = UInt64(clamped) * 1_000_000_000
        case .never, .automatic:
            // No deadline. An `.automatic` entry keeps its owner decision so a
            // release reason (window close, finished run) can shorten it.
            entries[modelName] = Entry(
                generation: generation,
                ownerDecisionID: ownerDecisionID,
                lastUsedAt: now,
                unloadAt: nil,
                policy: policy,
                task: nil,
                callbacks: policy == .automatic ? callbacks : nil
            )
            return
        }

        let task = Task { [sleep] in
            if let delayNanoseconds, delayNanoseconds > 0 {
                await sleep(delayNanoseconds)
            }
            guard !Task.isCancelled else { return }
            await self.fire(
                modelName: modelName,
                generation: generation,
                unload: unload,
                leaseCount: leaseCount,
                isResident: isResident,
                shouldStillUnload: shouldStillUnload
            )
        }

        entries[modelName] = Entry(
            generation: generation,
            ownerDecisionID: ownerDecisionID,
            lastUsedAt: now,
            unloadAt: unloadAt,
            policy: policy,
            task: task,
            callbacks: callbacks
        )
    }

    /// Shorten an already-scheduled idle unload to fire after `grace` seconds
    /// (zero fires on the next actor hop, i.e. immediately).
    ///
    /// Used when the last chat window referencing a model closes: instead of
    /// waiting out the full idle policy, the model is
    /// released right away — with the fire-time guards below still deciding
    /// whether the unload is safe.
    ///
    /// Semantics — all deliberate, to stay race-free against API traffic:
    /// - Only ever SHORTENS a pending deadline; if the existing deadline is
    ///   already sooner, this is a no-op.
    /// - No-op when the model has no pending unload timer (model is actively
    ///   generating, or policy is `.never`). An idle `.automatic` entry has no
    ///   deadline and counts as infinitely far off, so it can be shortened.
    ///   An active generation's release re-arms the full policy afterwards,
    ///   so API usage always wins.
    /// - Participates in the generation counter: any `markActive` (a new
    ///   chat/API generation starting) cancels the accelerated timer exactly
    ///   like a policy timer.
    /// - The fire path re-checks lease count, residency, and the optional
    ///   `shouldStillUnload` guard (e.g. "no open chat window re-selected
    ///   this model") before unloading.
    public func accelerateIdleUnload(
        modelName: String,
        grace: TimeInterval,
        ownerDecisionID: UInt64? = nil,
        now: Date = Date(),
        unload: @Sendable @escaping (String) async -> Void,
        leaseCount: @Sendable @escaping (String) async -> Int,
        isResident: @Sendable @escaping (String) async -> Bool,
        shouldStillUnload: @Sendable @escaping (String) async -> Bool = { _ in true }
    ) {
        guard let existing = entries[modelName],
            ownerDecisionID == nil || existing.ownerDecisionID == ownerDecisionID
        else { return }
        let existingUnloadAt: Date
        if existing.task != nil, let unloadAt = existing.unloadAt {
            existingUnloadAt = unloadAt
        } else if existing.policy == .automatic, existing.unloadAt == nil {
            existingUnloadAt = .distantFuture
        } else {
            return
        }

        let clampedGrace = max(0, grace)
        let target = now.addingTimeInterval(clampedGrace)
        guard target < existingUnloadAt else { return }

        nextGeneration &+= 1
        let generation = nextGeneration
        existing.task?.cancel()

        let delayNanoseconds = UInt64(clampedGrace * 1_000_000_000)
        let task = Task { [sleep] in
            if delayNanoseconds > 0 {
                await sleep(delayNanoseconds)
            }
            guard !Task.isCancelled else { return }
            await self.fire(
                modelName: modelName,
                generation: generation,
                unload: unload,
                leaseCount: leaseCount,
                isResident: isResident,
                shouldStillUnload: shouldStillUnload
            )
        }

        entries[modelName] = Entry(
            generation: generation,
            ownerDecisionID: existing.ownerDecisionID,
            lastUsedAt: existing.lastUsedAt,
            unloadAt: target,
            policy: existing.policy,
            task: task,
            callbacks: Callbacks(
                unload: unload,
                leaseCount: leaseCount,
                isResident: isResident,
                shouldStillUnload: shouldStillUnload
            )
        )
    }

    /// Fire every timer whose deadline has already passed. Deadlines are
    /// wall-clock dates, but a sleeping task does not advance while the Mac
    /// is asleep, so wake calls this to apply time spent asleep. Each fire
    /// goes through the same guards as a timer firing on its own.
    public func fireOverdue(now: Date = Date()) async {
        let overdue = entries.compactMap { name, entry -> (String, UInt64, Callbacks)? in
            guard entry.task != nil, let unloadAt = entry.unloadAt, unloadAt <= now,
                let callbacks = entry.callbacks
            else { return nil }
            return (name, entry.generation, callbacks)
        }
        for (name, generation, callbacks) in overdue {
            guard let entry = entries[name], entry.generation == generation else { continue }
            entry.task?.cancel()
            await fire(
                modelName: name,
                generation: generation,
                unload: callbacks.unload,
                leaseCount: callbacks.leaseCount,
                isResident: callbacks.isResident,
                shouldStillUnload: callbacks.shouldStillUnload
            )
        }
    }

    /// Cancel the current entry. When an owner decision is supplied, a newer
    /// replacement entry is deliberately left untouched.
    public func cancel(modelName: String, ownerDecisionID: UInt64? = nil) {
        guard let entry = entries[modelName] else { return }
        guard ownerDecisionID == nil || entry.ownerDecisionID == ownerDecisionID else { return }
        entry.task?.cancel()
        entries.removeValue(forKey: modelName)
    }

    public func cancelAll() {
        for entry in entries.values {
            entry.task?.cancel()
        }
        entries.removeAll()
    }

    public func snapshots(_: Date = Date()) -> [Snapshot] {
        entries.map { modelName, entry in
            Snapshot(
                modelName: modelName,
                ownerDecisionID: entry.ownerDecisionID,
                lastUsedAt: entry.lastUsedAt,
                unloadAt: entry.unloadAt,
                policy: entry.policy
            )
        }
        .sorted { lhs, rhs in
            lhs.modelName < rhs.modelName
        }
    }

    private func fire(
        modelName: String,
        generation: UInt64,
        unload: @Sendable @escaping (String) async -> Void,
        leaseCount: @Sendable @escaping (String) async -> Int,
        isResident: @Sendable @escaping (String) async -> Bool,
        shouldStillUnload: @Sendable @escaping (String) async -> Bool = { _ in true }
    ) async {
        guard let entry = entries[modelName], entry.generation == generation else { return }

        guard await leaseCount(modelName) == 0 else {
            clearCompletedTimer(modelName: modelName, generation: generation)
            return
        }

        guard await isResident(modelName) else {
            entries.removeValue(forKey: modelName)
            return
        }

        // Caller-supplied late guard (e.g. chat-close acceleration re-checks
        // that no reopened window wants the model). On refusal the entry is
        // kept without a timer — the next generation's release re-arms the
        // normal policy — mirroring the lease-held case above.
        guard await shouldStillUnload(modelName) else {
            clearCompletedTimer(modelName: modelName, generation: generation)
            return
        }

        guard let current = entries[modelName], current.generation == generation else { return }
        entries.removeValue(forKey: modelName)
        await unload(modelName)
    }

    private func clearCompletedTimer(modelName: String, generation: UInt64) {
        guard var entry = entries[modelName], entry.generation == generation else { return }
        entry.unloadAt = nil
        entry.task = nil
        entries[modelName] = entry
    }
}
