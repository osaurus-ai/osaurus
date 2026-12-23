//
//  SubagentAdmission.swift
//  OsaurusCore — Subagent framework
//
//  Process-wide admission control for subagent runs. The TaskLocal recursion
//  guard in `SubagentSession` only protects one task tree; a parallel tool
//  batch (or chat + HTTP surfaces racing) can start two subagent runs
//  CONCURRENTLY. Two concurrent local runs are exactly the historical
//  concurrent-GPU crash class (BUG G: MLX async tails racing the next Metal
//  producer), and two concurrent residency handoffs can strand the
//  orchestrator (A unloads chat → B snapshots "nothing resident" → A restores
//  while B loads).
//
//  Rules, by residency class:
//    - `.remote`         — no local GPU involvement; admitted up to the
//                          launching agent's "Max remote subagents at once"
//                          (keyed by the `modelKey` the caller passes).
//    - `.localInPlace`   — drives a local model with no unload (same-model
//                          computer_use, coexistence spawns); admitted unless
//                          an exclusive run holds the GPU.
//    - `.localExclusive` — performs a residency handoff (unload → run →
//                          restore) or otherwise owns the GPU alone; admitted
//                          only when NO other local run is active.
//
//  Blocked runs WAIT (bounded) rather than refuse: a parallel batch of two
//  local spawns serializes here — second run starts when the first releases —
//  which matches what the model expects from issuing two tool calls. The wait
//  is polled so cancellation of the waiting task exits promptly; on timeout
//  the caller returns a typed retryable envelope instead of crashing into a
//  concurrent handoff.
//

import Foundation

/// Residency class of one subagent run, derived by the kind AFTER model
/// resolution (so it reflects the live residency plan, not static config).
public enum SubagentAdmissionClass: String, Sendable {
    /// Remote/router model — no local GPU residency involvement.
    case remote
    /// Local model driven in place (no unload of resident chat models).
    case localInPlace = "local_in_place"
    /// Local run that unloads/loads models (residency handoff) and must own
    /// the GPU exclusively.
    case localExclusive = "local_exclusive"
}

/// Process-wide gate that serializes local subagent runs while letting remote
/// runs fan out. An actor: admission checks and counter updates are atomic;
/// waiting is a poll loop so the actor is never held across a suspension.
public actor SubagentAdmission {
    public static let shared = SubagentAdmission()

    /// How long a blocked run waits for the GPU before returning the typed
    /// busy envelope. Generous: a local handoff (unload + run + restore) on
    /// big bundles legitimately takes minutes.
    public static let defaultWaitTimeoutSeconds: TimeInterval = 300

    private var exclusiveActive = 0
    /// Active in-place runs keyed by canonical local model identity. Runs for
    /// the SAME model may overlap (the shared BatchEngine/load-coalescing
    /// path); a different local model waits so two cold local loads can never
    /// race from an initially empty residency snapshot.
    private var inPlaceByModel: [String: Int] = [:]
    private var remoteActive = 0
    /// Active remote runs per caller key (the launching agent).
    private var remoteByKey: [String: Int] = [:]
    /// Once an exclusive handoff is queued, new in-place work must not keep
    /// extending the residency lease indefinitely. Existing in-place work
    /// drains; the exclusive waiter then wins before another in-place
    /// reservation is admitted.
    private var exclusiveWaiters = 0

    /// Test seam: poll interval for blocked waiters.
    private let pollNanoseconds: UInt64

    public init(pollNanoseconds: UInt64 = 100_000_000) {
        self.pollNanoseconds = pollNanoseconds
    }

    /// Outcome of an admission attempt.
    public enum Outcome: Sendable, Equatable {
        case admitted
        /// Wait budget elapsed while another local run held the GPU.
        case timedOut(activeDescription: String)
        /// The waiting task itself was cancelled.
        case cancelled
    }

    /// Slot-aware outcome used by same-model BatchEngine consumers.
    ///
    /// A batch asks for its desired number of sequence slots and receives the
    /// currently available subset atomically. This prevents two independent
    /// waves from each planning against the full engine/RAM
    /// ceiling and collectively oversubscribing it.
    public enum SlotOutcome: Sendable, Equatable {
        case admitted(slots: Int)
        case timedOut(activeDescription: String)
        case cancelled
    }

    /// Admit a run of `admissionClass`, waiting (bounded) while conflicting
    /// runs hold the GPU. `onWait` fires once, only if the run actually has
    /// to queue (feed "waiting" row). Every `.admitted` return MUST be paired
    /// with exactly one `release(_:)`.
    public func admit(
        _ admissionClass: SubagentAdmissionClass,
        modelKey: String? = nil,
        remoteCapacity: Int? = nil,
        timeoutSeconds: TimeInterval = SubagentAdmission.defaultWaitTimeoutSeconds,
        onWait: (@Sendable (_ activeDescription: String) -> Void)? = nil,
        cancellationRequested: (@Sendable () -> Bool)? = nil
    ) async -> Outcome {
        let normalizedModelKey = Self.normalizedModelKey(modelKey)
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var signaledWait = false
        var registeredExclusiveWaiter = false
        let queueWaitNotify = ChatExecutionContext.queueWait?.notify
        var pausedQueueWait = false
        while !canAdmit(admissionClass, modelKey: normalizedModelKey, remoteCapacity: remoteCapacity) {
            if admissionClass == .localExclusive, !registeredExclusiveWaiter {
                exclusiveWaiters += 1
                registeredExclusiveWaiter = true
            }
            if !signaledWait {
                signaledWait = true
                onWait?(admissionClass == .remote ? remoteDescription(normalizedModelKey) : activeDescription)
            }
            if !pausedQueueWait, let queueWaitNotify {
                pausedQueueWait = true
                await queueWaitNotify(true)
            }
            if Task.isCancelled || cancellationRequested?() == true {
                if registeredExclusiveWaiter { exclusiveWaiters -= 1 }
                if pausedQueueWait, let queueWaitNotify { await queueWaitNotify(false) }
                return .cancelled
            }
            if Date() >= deadline {
                if registeredExclusiveWaiter { exclusiveWaiters -= 1 }
                if pausedQueueWait, let queueWaitNotify { await queueWaitNotify(false) }
                return .timedOut(
                    activeDescription: admissionClass == .remote
                        ? remoteDescription(normalizedModelKey) : activeDescription)
            }
            // Suspending releases the actor so concurrent release()/admit()
            // proceed.
            try? await Task.sleep(nanoseconds: pollNanoseconds)
        }
        if registeredExclusiveWaiter { exclusiveWaiters -= 1 }
        if pausedQueueWait, let queueWaitNotify { await queueWaitNotify(false) }
        take(admissionClass, modelKey: normalizedModelKey)
        return .admitted
    }

    /// Reserve up to `requestedSlots` for one already-resident canonical local
    /// model. The aggregate reservation never exceeds `slotCapacity`.
    ///
    /// This is intentionally separate from `admit(.localInPlace)`: ordinary
    /// one-worker callers keep the compatibility API, while batching callers
    /// receive the exact granted width they must use for their subwaves.
    public func reserveLocalInPlace(
        modelKey: String?,
        requestedSlots: Int,
        slotCapacity: Int,
        timeoutSeconds: TimeInterval = SubagentAdmission.defaultWaitTimeoutSeconds,
        onWait: (@Sendable (_ activeDescription: String) -> Void)? = nil,
        cancellationRequested: (@Sendable () -> Bool)? = nil
    ) async -> SlotOutcome {
        let key = Self.normalizedModelKey(modelKey)
        let requested = max(1, requestedSlots)
        let capacity = max(1, slotCapacity)
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var signaledWait = false
        let queueWaitNotify = ChatExecutionContext.queueWait?.notify
        var pausedQueueWait = false

        while true {
            if canReserveInPlace(modelKey: key, capacity: capacity) {
                let active = inPlaceByModel[key] ?? 0
                let granted = min(requested, max(0, capacity - active))
                if granted > 0 {
                    if pausedQueueWait, let queueWaitNotify { await queueWaitNotify(false) }
                    inPlaceByModel[key, default: 0] += granted
                    return .admitted(slots: granted)
                }
            }
            if !signaledWait {
                signaledWait = true
                onWait?(activeDescription)
            }
            if !pausedQueueWait, let queueWaitNotify {
                pausedQueueWait = true
                await queueWaitNotify(true)
            }
            if Task.isCancelled || cancellationRequested?() == true {
                if pausedQueueWait, let queueWaitNotify { await queueWaitNotify(false) }
                return .cancelled
            }
            if Date() >= deadline {
                if pausedQueueWait, let queueWaitNotify { await queueWaitNotify(false) }
                return .timedOut(activeDescription: activeDescription)
            }
            try? await Task.sleep(nanoseconds: pollNanoseconds)
        }
    }

    /// Acquire a `.localExclusive` slot on `self` for the duration of `body`
    /// while handling re-entrancy safely:
    /// - If the current task already holds `.localExclusive` on `self` (e.g.
    ///   `VideoSubagentKind` calling `MediaGenerationCoordinator`, or a
    ///   workflow `MediaBatchResidencySession` calling `MediaJobLane`), runs
    ///   `body` directly without deadlocking.
    /// - If the current task holds a shared `.localInPlace` ancestor lease on
    ///   `self`, yields it via `SubagentAdmissionLease.suspending` and acquires
    ///   `.localExclusive` for `body`.
    /// - Otherwise admits `.localExclusive`, binds a `SubagentAdmissionLease`
    ///   into `SubagentAdmissionContext.current`, and releases it on exit.
    nonisolated func withLocalExclusiveAdmission<Value: Sendable>(
        modelKey: String?,
        timeoutSeconds: TimeInterval = SubagentAdmission.defaultWaitTimeoutSeconds,
        cancellationRequested: (@Sendable () -> Bool)? = nil,
        onWait: (@Sendable (_ activeDescription: String) -> Void)? = nil,
        _ body: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        if let existing = SubagentAdmissionContext.current,
            await existing.belongs(to: self)
        {
            if await existing.isHoldingExclusive {
                return try await body()
            }
            let result: Result<Value, Error> = try await existing.suspending(
                cancellationRequested: cancellationRequested ?? { false },
                onWait: { onWait?("another subagent") }
            ) {
                await SubagentAdmissionContext.$current.withValue(nil) {
                    do {
                        let value = try await self.withLocalExclusiveAdmission(
                            modelKey: modelKey,
                            timeoutSeconds: timeoutSeconds,
                            cancellationRequested: cancellationRequested,
                            onWait: onWait,
                            body
                        )
                        return .success(value)
                    } catch {
                        return .failure(error)
                    }
                }
            }
            return try result.get()
        }

        let outcome = await admit(
            .localExclusive,
            modelKey: modelKey,
            timeoutSeconds: timeoutSeconds,
            onWait: onWait,
            cancellationRequested: cancellationRequested
        )
        switch outcome {
        case .cancelled:
            throw CancellationError()
        case .timedOut(let active):
            throw SubagentError.unavailable(
                "Local GPU admission timed out while waiting for \(active) to finish. Retry when that work completes.",
                reason: .modelBusy
            )
        case .admitted:
            let lease = SubagentAdmissionLease(
                gate: self,
                admissionClass: .localExclusive,
                modelKey: modelKey,
                slots: 0,
                requiresCleanupAdmission: false
            )
            do {
                let value = try await SubagentAdmissionContext.$current.withValue(lease) {
                    try await body()
                }
                await lease.finish()
                return value
            } catch {
                await lease.finish()
                throw error
            }
        }
    }

    /// Release a slot-aware same-model reservation.
    public func releaseLocalInPlace(modelKey: String?, slots: Int) {
        let key = Self.normalizedModelKey(modelKey)
        let remaining = max(0, (inPlaceByModel[key] ?? 0) - max(0, slots))
        if remaining == 0 {
            inPlaceByModel.removeValue(forKey: key)
        } else {
            inPlaceByModel[key] = remaining
        }
    }

    /// Atomically resize one caller's existing same-model reservation after a
    /// fresh Server/RAM plan. Callers pass the exact slot count returned by
    /// `reserveLocalInPlace`; the actor subtracts that ownership before
    /// granting the new width, so concurrent batches cannot each retain a
    /// stale pre-change capacity.
    ///
    /// Returning zero means the caller's reservation was fully released
    /// because sibling reservations already consume the new capacity. The
    /// caller must not start any local work in that case.
    public func resizeLocalInPlace(
        modelKey: String?,
        heldSlots: Int,
        requestedSlots: Int,
        slotCapacity: Int
    ) -> Int {
        let key = Self.normalizedModelKey(modelKey)
        let active = inPlaceByModel[key] ?? 0
        let owned = min(max(0, heldSlots), active)
        let siblingSlots = max(0, active - owned)
        let capacity = max(0, slotCapacity)
        let available = max(0, capacity - siblingSlots)
        // A queued exclusive handoff has writer preference. A current owner
        // may retain or shrink its reservation while draining, but must not
        // expand it and postpone the exclusive run.
        let requested =
            exclusiveWaiters > 0
            ? min(max(0, requestedSlots), owned)
            : max(0, requestedSlots)
        let granted = min(requested, available)
        let updated = siblingSlots + granted
        if updated == 0 {
            inPlaceByModel.removeValue(forKey: key)
        } else {
            inPlaceByModel[key] = updated
        }
        return granted
    }

    /// Release a previously admitted run.
    public func release(_ admissionClass: SubagentAdmissionClass, modelKey: String? = nil) {
        switch admissionClass {
        case .remote:
            remoteActive = max(0, remoteActive - 1)
            let key = Self.normalizedModelKey(modelKey)
            let remaining = max(0, (remoteByKey[key] ?? 0) - 1)
            if remaining == 0 {
                remoteByKey.removeValue(forKey: key)
            } else {
                remoteByKey[key] = remaining
            }
        case .localInPlace:
            let key = Self.normalizedModelKey(modelKey)
            let remaining = max(0, (inPlaceByModel[key] ?? 0) - 1)
            if remaining == 0 {
                inPlaceByModel.removeValue(forKey: key)
            } else {
                inPlaceByModel[key] = remaining
            }
        case .localExclusive: exclusiveActive = max(0, exclusiveActive - 1)
        }
    }

    /// Live counters (tests + diagnostics).
    public func snapshot() -> (exclusive: Int, inPlace: Int, remote: Int) {
        (exclusiveActive, inPlaceByModel.values.reduce(0, +), remoteActive)
    }

    // MARK: - Internals

    private func canAdmit(
        _ admissionClass: SubagentAdmissionClass,
        modelKey: String,
        remoteCapacity: Int? = nil
    ) -> Bool {
        switch admissionClass {
        case .remote:
            // Remote never touches the local GPU; even an exclusive handoff
            // in flight is irrelevant. Only the caller's own remote count limits it.
            guard let remoteCapacity else { return true }
            return (remoteByKey[modelKey] ?? 0) < max(1, remoteCapacity)
        case .localInPlace:
            guard exclusiveActive == 0 else { return false }
            guard exclusiveWaiters == 0 else { return false }
            return inPlaceByModel.isEmpty
                || (inPlaceByModel.count == 1 && inPlaceByModel[modelKey] != nil)
        case .localExclusive:
            return exclusiveActive == 0 && inPlaceByModel.isEmpty
        }
    }

    private func canReserveInPlace(modelKey: String, capacity: Int) -> Bool {
        guard exclusiveActive == 0, exclusiveWaiters == 0 else { return false }
        guard
            inPlaceByModel.isEmpty
                || (inPlaceByModel.count == 1 && inPlaceByModel[modelKey] != nil)
        else {
            return false
        }
        return (inPlaceByModel[modelKey] ?? 0) < capacity
    }

    private func take(_ admissionClass: SubagentAdmissionClass, modelKey: String) {
        switch admissionClass {
        case .remote:
            remoteActive += 1
            remoteByKey[modelKey, default: 0] += 1
        case .localInPlace: inPlaceByModel[modelKey, default: 0] += 1
        case .localExclusive: exclusiveActive += 1
        }
    }

    private var activeDescription: String {
        var parts: [String] = []
        if exclusiveActive > 0 { parts.append("\(exclusiveActive) local handoff") }
        let inPlaceActive = inPlaceByModel.values.reduce(0, +)
        if inPlaceActive > 0 {
            let models = inPlaceByModel.keys.sorted().joined(separator: ", ")
            parts.append("\(inPlaceActive) local run [\(models)]")
        }
        return parts.isEmpty ? "another subagent" : parts.joined(separator: " + ")
    }

    private func remoteDescription(_ key: String) -> String {
        let active = remoteByKey[key] ?? 0
        return "\(active) remote subagent\(active == 1 ? "" : "s") (the Max remote subagents at once limit)"
    }

    private static func normalizedModelKey(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "<unspecified-local-model>" : trimmed.lowercased()
    }
}
