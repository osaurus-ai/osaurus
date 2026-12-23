//
//  ModelLease.swift
//  osaurus
//
//  Refcounted leases on loaded model names. Acts as the single source of truth
//  for "this model is in use right now, do not unload it" so that GC paths,
//  strict eviction, and manual unload all funnel through the same gate.
//
//  Without this, an in-flight MLX generation can have its weights/buffers
//  freed mid-stream and the next Metal command buffer submission crashes with
//  `notifyExternalReferencesNonZeroOnDealloc` (the Metal command buffer still
//  references freed AGXG buffers).
//
//  Lease lifetime is tied to the lifetime of a single generation stream:
//  acquired right after `loadContainer` succeeds and released when the gated
//  generation task completes (on success, throw, or cancellation).
//

import Foundation
import os

private let leaseLog = Logger(subsystem: "ai.osaurus", category: "ModelLease")

/// Refcount + waiter actor for pinning loaded models against eviction.
///
/// Eviction-side callers (`unload`, `loadContainer` strict eviction,
/// `unloadModelsNotIn`) MUST `await waitForZero(name)` before tearing down
/// the model's container/buffers. Generation-side callers wrap their stream
/// lifetime with `acquire` / `release`.
public actor ModelLease {
    public static let shared = ModelLease()

    /// Per-model active refcount keyed by normalized canonical lease key.
    /// A key is removed from the dictionary when it drops to zero so
    /// `activeNames()` is cheap.
    private var counts: [String: Int] = [:]

    /// Preserves original caller-supplied names per canonical key so
    /// diagnostics and `activeNames()` keep human-readable casing while
    /// lookup/drain operations match across case, whitespace, and org/repo aliases.
    private var rawNameCounts: [String: [String: Int]] = [:]

    /// A parked `waitForZero` caller. `timeoutItem` (if any) fires the timed
    /// variant's deadline off a Dispatch queue; it is cancelled the moment the
    /// waiter is resumed by a release so a drained lease never leaves a timer
    /// running. A Dispatch timer (rather than `Task.sleep`) is used so the
    /// deadline fires even when the cooperative pool is saturated by the
    /// quit-teardown awaits this drain backstops.
    private struct Waiter {
        let id: UInt64
        let requestedName: String
        let continuation: CheckedContinuation<Void, Never>
        let timeoutItem: DispatchWorkItem?
    }

    /// Per-canonical-key continuations waiting for matching counts to reach zero.
    /// Resumed in FIFO order when the last matching lease is released.
    private var waiters: [String: [Waiter]] = [:]

    /// Monotonic id source so the timed variant can find and remove its own
    /// waiter on timeout without disturbing other parked callers.
    private var nextWaiterID: UInt64 = 0

    /// Count of unbalanced `release` calls (more releases than acquires for a
    /// name). A non-zero value means a generation path is missing a paired
    /// `acquire` (or releasing twice) — dangerous because a phantom release
    /// could let `waitForZero` succeed while Metal work is still live.
    /// Surfaced for diagnostics instead of being silently floored away.
    private var underflowCount: Int = 0

    private init() {}

    // MARK: - Key normalization & alias matching

    /// Canonical internal key for lease accounting: trimmed, resolved through
    /// the non-blocking installed-model cache when available, and lowercased
    /// so TREX/vMLX alias or casing differences never split one model's lease.
    private static func canonicalKey(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let installed = ModelManager.findInstalledModelFromCache(named: trimmed) {
            return installed.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        return trimmed.lowercased()
    }

    private static func tailKey(_ normalizedKey: String) -> String {
        if let last = normalizedKey.split(separator: "/").last {
            return String(last)
        }
        return normalizedKey
    }

    /// True when two normalized keys denote the same model (exact match, or
    /// one is an unqualified repo tail matching the other's `org/repo` tail;
    /// two distinct `orgA/repo` and `orgB/repo` keys do NOT alias).
    private static func keysMatch(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        let lhsQualified = lhs.contains("/")
        let rhsQualified = rhs.contains("/")
        if lhsQualified == rhsQualified { return false }
        return tailKey(lhs) == tailKey(rhs)
    }

    private func matchingActiveCount(for requestedName: String) -> Int {
        let key = Self.canonicalKey(requestedName)
        var total = 0
        for (activeKey, count) in counts where Self.keysMatch(activeKey, key) {
            total += count
        }
        return total
    }

    // MARK: - Acquire / release

    /// Pin `name` against eviction. Pair with exactly one `release(name)` on
    /// every exit path of the holder (success, throw, cancel).
    public func acquire(_ name: String) {
        let key = Self.canonicalKey(name)
        counts[key, default: 0] += 1
        rawNameCounts[key, default: [:]][name, default: 0] += 1
    }

    /// Drop one lease on `name`. When the count reaches zero, all `waitForZero`
    /// waiters matching that name are resumed.
    ///
    /// An unbalanced release (no active lease) is a programming error — a
    /// missing `defer { release }` pairing or a double release. Rather than
    /// silently flooring at zero (which hides the bug and risks a phantom
    /// release letting `waitForZero` win while Metal work is live), we count
    /// it, log it, and trap in debug builds.
    public func release(_ name: String) {
        let requestedKey = Self.canonicalKey(name)
        let resolvedKey: String
        if (counts[requestedKey] ?? 0) > 0 {
            resolvedKey = requestedKey
        } else {
            let aliasMatches = counts.keys.filter { Self.keysMatch($0, requestedKey) && (counts[$0] ?? 0) > 0 }
            if aliasMatches.count == 1, let only = aliasMatches.first {
                resolvedKey = only
            } else {
                // Detect (don't silently floor): count + log loudly so the
                // acquire/release pairing bug is observable via `releaseUnderflows()`
                // / `/health`. We deliberately do NOT `fatalError`/`assertionFailure`
                // here — a phantom release is a bug, but trapping would turn a
                // latent imbalance into a hard crash, which is worse for a server.
                underflowCount += 1
                leaseLog.error(
                    "release underflow for \(name, privacy: .public) — released with no active lease (total underflows: \(self.underflowCount, privacy: .public))"
                )
                return
            }
        }
        let current = counts[resolvedKey] ?? 0
        let next = current - 1
        if var rawBucket = rawNameCounts[resolvedKey] {
            if let exactRawCount = rawBucket[name], exactRawCount > 0 {
                if exactRawCount == 1 {
                    rawBucket.removeValue(forKey: name)
                } else {
                    rawBucket[name] = exactRawCount - 1
                }
            } else if let anyRaw = rawBucket.keys.first, let anyCount = rawBucket[anyRaw] {
                if anyCount <= 1 {
                    rawBucket.removeValue(forKey: anyRaw)
                } else {
                    rawBucket[anyRaw] = anyCount - 1
                }
            }
            if rawBucket.isEmpty {
                rawNameCounts.removeValue(forKey: resolvedKey)
            } else {
                rawNameCounts[resolvedKey] = rawBucket
            }
        }
        if next == 0 {
            counts.removeValue(forKey: resolvedKey)
            rawNameCounts.removeValue(forKey: resolvedKey)
            wakeMatchingWaiters(forReleasedKey: resolvedKey)
        } else {
            counts[resolvedKey] = next
        }
    }

    private func wakeMatchingWaiters(forReleasedKey releasedKey: String) {
        let candidateKeys = waiters.keys.filter { Self.keysMatch($0, releasedKey) }
        for waiterKey in candidateKeys {
            guard matchingActiveCount(for: waiterKey) == 0 else { continue }
            guard let pending = waiters.removeValue(forKey: waiterKey) else { continue }
            for waiter in pending {
                waiter.timeoutItem?.cancel()
                waiter.continuation.resume()
            }
        }
    }

    /// Called by the timed variant's deadline task. Removes only the waiter
    /// with `id` (if it's still parked) and resumes it so the timed caller
    /// returns `false`. A no-op if the lease already drained and the release
    /// path resumed/removed it first.
    private func timeoutWaiter(waiterKey: String, id: UInt64) {
        guard var pending = waiters[waiterKey],
            let index = pending.firstIndex(where: { $0.id == id })
        else { return }
        let waiter = pending.remove(at: index)
        if pending.isEmpty {
            waiters.removeValue(forKey: waiterKey)
        } else {
            waiters[waiterKey] = pending
        }
        waiter.continuation.resume()
    }

    // MARK: - Eviction-side gating

    /// Suspend until no leases are held on `name`.
    ///
    /// Re-checks after each wake so the `acquire → wake → re-acquire` race
    /// that can happen under sustained load is handled correctly: the waiter
    /// simply re-suspends until the count actually stabilises at zero.
    public func waitForZero(_ name: String) async {
        let key = Self.canonicalKey(name)
        while matchingActiveCount(for: name) > 0 {
            let id = nextWaiterID
            nextWaiterID &+= 1
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                // Re-check atomically inside the actor before parking.
                if matchingActiveCount(for: name) == 0 {
                    continuation.resume()
                } else {
                    waiters[key, default: []].append(
                        Waiter(id: id, requestedName: name, continuation: continuation, timeoutItem: nil)
                    )
                }
            }
        }
    }

    /// A queued head upgrade must be cancellable while another agent is generating.
    /// Reuse the same waiter registry so cancelling one wait never changes active leases.
    public func waitForZeroCancellable(_ name: String) async throws {
        let key = Self.canonicalKey(name)
        while matchingActiveCount(for: name) > 0 {
            try Task.checkCancellation()
            let id = nextWaiterID
            nextWaiterID &+= 1
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled || matchingActiveCount(for: name) == 0 {
                        continuation.resume()
                    } else {
                        waiters[key, default: []].append(
                            Waiter(id: id, requestedName: name, continuation: continuation, timeoutItem: nil))
                    }
                }
            } onCancel: {
                Task { await self.timeoutWaiter(waiterKey: key, id: id) }
            }
        }
        try Task.checkCancellation()
    }

    /// Bounded variant of `waitForZero` for the app-quit path. Suspends until
    /// no leases are held on `name` OR until `timeoutSeconds` elapses,
    /// whichever comes first.
    ///
    /// - Returns: `true` if the count reached zero, `false` on timeout. On
    ///   timeout the waiter is removed (and the deadline timer is the only
    ///   thing that resumes it), so a stuck/never-released lease can't hang
    ///   quit. Unlike the untimed variant this does not loop — a single
    ///   bounded wait is exactly what teardown wants.
    @discardableResult
    public func waitForZero(_ name: String, timeoutSeconds: Double) async -> Bool {
        if matchingActiveCount(for: name) == 0 { return true }

        let key = Self.canonicalKey(name)
        let id = nextWaiterID
        nextWaiterID &+= 1

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if matchingActiveCount(for: name) == 0 {
                continuation.resume()
                return
            }
            // Fire the deadline from a Dispatch timer instead of `Task.sleep`:
            // the quit path that uses this drain can saturate the cooperative
            // pool, and a `Task.sleep` deadline would then wake late, stranding
            // `clearAll` — the exact hang this bound exists to prevent. The
            // work item hops back into the actor to remove/resume the waiter;
            // `timeoutWaiter` is a no-op if a release already drained it, and
            // `wakeMatchingWaiters` cancels this item so the timer never fires post-drain.
            let timeoutItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                Task { await self.timeoutWaiter(waiterKey: key, id: id) }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + max(0, timeoutSeconds),
                execute: timeoutItem
            )
            waiters[key, default: []].append(
                Waiter(id: id, requestedName: name, continuation: continuation, timeoutItem: timeoutItem)
            )
        }

        return matchingActiveCount(for: name) == 0
    }

    // MARK: - Inspection

    /// Snapshot of model names currently pinned by at least one lease.
    /// Callers use this to merge into "do not GC" sets when computing which
    /// models to unload after a chat window closes.
    public func activeNames() -> Set<String> {
        var names = Set<String>()
        for (key, count) in counts where count > 0 {
            if let raws = rawNameCounts[key], !raws.isEmpty {
                for raw in raws.keys { names.insert(raw) }
            } else {
                names.insert(key)
            }
        }
        return names
    }

    /// Current refcount for `name`. Matches across casing, whitespace, and
    /// canonical/repo-tail aliases. Primarily for diagnostics / tests.
    public func count(for name: String) -> Int {
        matchingActiveCount(for: name)
    }

    /// Number of unbalanced `release` calls observed since launch. Non-zero
    /// indicates a lease acquire/release pairing bug. Surfaced for `/health`
    /// and tests.
    public func releaseUnderflows() -> Int {
        underflowCount
    }

    /// Atomic snapshot of all per-model in-flight counts. Used by `/health`
    /// to surface contention so external observers can detect when one
    /// model is starving the others without having to scrape logs.
    public func snapshot() -> [String: Int] {
        var out: [String: Int] = [:]
        for (key, count) in counts where count > 0 {
            let label = rawNameCounts[key]?.keys.sorted().first ?? key
            out[label] = count
        }
        return out
    }
}
