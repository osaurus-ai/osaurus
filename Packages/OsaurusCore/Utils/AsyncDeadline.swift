//
//  AsyncDeadline.swift
//  osaurus
//
//  Best-effort async deadline primitive for the app-quit teardown path.
//
//  The quit chain in `AppDelegate.applicationShouldTerminate` is a sequence
//  of `await`s, several of which can stall indefinitely (a never-released
//  model lease, a synchronous GPU fence, a Linux VM that won't stop, a NIO
//  graceful shutdown waiting on a long-lived SSE stream). A plain
//  `withTaskGroup`-based timeout does NOT help here: structured concurrency
//  re-joins every child task at scope exit, so a child stuck in a
//  non-cancellable / parked await keeps the group — and therefore the
//  caller — blocked forever.
//
//  `runWithDeadline` instead races the operation against a timer using two
//  *unstructured* tasks and a one-shot continuation. Whichever finishes
//  first resumes the caller; if the deadline wins, the operation task is
//  cancelled (cooperative best effort) and simply abandoned. The caller
//  proceeds regardless, which is exactly what a bounded quit teardown needs.
//

import Foundation
import os

/// Thrown by `valueWithDeadline` when the wall-clock deadline fires before
/// the operation completes. Carries the operation name so timeout telemetry
/// and user-facing errors can say *what* exceeded its budget.
public struct DeadlineExceededError: Error, LocalizedError, Sendable {
    public let operationName: String
    public let seconds: Double

    public init(operationName: String, seconds: Double) {
        self.operationName = operationName
        self.seconds = seconds
    }

    public var errorDescription: String? {
        "\(operationName) did not complete within \(Int(seconds.rounded()))s"
    }
}

/// Time a deadline does not count: while a person is deciding on an
/// approval card, a step's or worker's budget stands still. Pauses nest;
/// the clock runs again when every pause has resumed.
public final class DeadlineClock: Sendable {
    private struct State: Sendable {
        var depth = 0
        var pausedSince: Date?
        var pausedTotal: TimeInterval = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func pause(now: Date = Date()) {
        state.withLock { s in
            if s.depth == 0 { s.pausedSince = now }
            s.depth += 1
        }
    }

    public func resume(now: Date = Date()) {
        state.withLock { s in
            guard s.depth > 0 else { return }
            s.depth -= 1
            if s.depth == 0, let since = s.pausedSince {
                s.pausedTotal += max(0, now.timeIntervalSince(since))
                s.pausedSince = nil
            }
        }
    }

    public var isPaused: Bool { state.withLock { $0.depth > 0 } }

    /// Seconds spent paused so far, including a pause still open.
    public func pausedSeconds(now: Date = Date()) -> TimeInterval {
        state.withLock { s in
            s.pausedTotal + (s.pausedSince.map { max(0, now.timeIntervalSince($0)) } ?? 0)
        }
    }

    /// Whether a budget of `seconds` that started at `start` is spent,
    /// not counting paused time. Never spent while paused.
    public func hasElapsed(_ seconds: TimeInterval, since start: Date, now: Date = Date()) -> Bool {
        remaining(seconds, since: start, now: now) <= 0 && !isPaused
    }

    /// Unpaused time left of a `seconds` budget that started at `start`.
    public func remaining(_ seconds: TimeInterval, since start: Date, now: Date = Date()) -> TimeInterval {
        seconds - (now.timeIntervalSince(start) - pausedSeconds(now: now))
    }

    /// Pauses this clock while `outer` is told the same, so nested budgets
    /// (a workflow step running a spawned worker) all stand still together.
    public func observer(
        chainingTo outer: (@Sendable (_ waiting: Bool) async -> Void)?
    ) -> @Sendable (_ waiting: Bool) async -> Void {
        { [self] waiting in
            if waiting { pause() } else { resume() }
            await outer?(waiting)
        }
    }

    /// Depth-counted wait gate for nested queue/residency/approval pauses.
    /// Uses `depth: Int` rather than a single `Bool` so nested waits enter
    /// cleanly (`0 -> 1` pauses once) and only resume on the final matching
    /// exit (`1 -> 0`), preventing inner waits from unpausing an enclosing wait.
    public final class WaitGate: Sendable {
        private let depth = OSAllocatedUnfairLock(initialState: 0)
        private let notify: (@Sendable (_ waiting: Bool) async -> Void)?

        public init(notify: (@Sendable (_ waiting: Bool) async -> Void)?) {
            self.notify = notify
        }

        public var currentDepth: Int { depth.withLock { $0 } }
        public var isPaused: Bool { currentDepth > 0 }

        public func enter() async {
            let shouldNotify = depth.withLock { current -> Bool in
                let entered = (current == 0)
                current += 1
                return entered
            }
            if shouldNotify {
                await notify?(true)
            }
        }

        public func leave() async {
            let shouldNotify = depth.withLock { current -> Bool in
                guard current > 0 else { return false }
                current -= 1
                return current == 0
            }
            if shouldNotify {
                await notify?(false)
            }
        }

        public func withPaused<Value>(
            isolation: isolated (any Actor)? = #isolation,
            _ body: () async throws -> Value
        ) async rethrows -> Value {
            await enter()
            do {
                let value = try await body()
                await leave()
                return value
            } catch {
                await leave()
                throw error
            }
        }
    }

    /// Creates a depth-counted `WaitGate` wired to this clock and chained to `outer`.
    public func waitGate(
        chainingTo outer: (@Sendable (_ waiting: Bool) async -> Void)? = nil
    ) -> WaitGate {
        WaitGate(notify: observer(chainingTo: outer))
    }
}

/// Race `operation` against a wall-clock deadline and the caller's own
/// cancellation, returning its value.
///
/// Unlike a `withThrowingTaskGroup` race, the caller is NEVER re-joined to
/// the operation: structured concurrency waits for every child at scope
/// exit, so a child stuck in a non-cancellable await (an MCP SDK call, an
/// OAuth browser wait, native model-load code) keeps the "timed out"
/// caller blocked forever. Here the operation runs as an *unstructured*
/// task; whichever of {completion, deadline, caller cancellation} happens
/// first resumes the caller, and a non-cooperative operation is cancelled
/// (best effort) and abandoned to finish on its own.
///
/// - Throws: the operation's own error, `DeadlineExceededError` when the
///   deadline fires first, or `CancellationError` when the caller is
///   cancelled while waiting (Stop must unblock immediately even when the
///   underlying work cannot be interrupted).
///
/// With a `clock`, time it spends paused does not count toward `seconds`:
/// the deadline re-arms for the unpaused remainder instead of firing.
public func valueWithDeadline<T: Sendable>(
    seconds: Double,
    clock: DeadlineClock? = nil,
    operationName: String = "operation",
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let start = Date()
    let work = Task(priority: .high) { try await operation() }
    let state = OSAllocatedUnfairLock<CheckedContinuation<T, Error>?>(initialState: nil)

    /// Resolve at most once; later racers find nil and do nothing.
    @Sendable func take() -> CheckedContinuation<T, Error>? {
        state.withLock { held in
            defer { held = nil }
            return held
        }
    }

    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            // If the caller was already cancelled before we stored the
            // continuation, resolve immediately instead of parking.
            if Task.isCancelled {
                work.cancel()
                cont.resume(throwing: CancellationError())
                return
            }
            state.withLock { $0 = cont }

            // Completion racer.
            Task {
                let result: Result<T, Error>
                do { result = .success(try await work.value) } catch { result = .failure(error) }
                take()?.resume(with: result)
            }
            // Deadline racer on a Dispatch timer rather than `Task.sleep`
            // so cooperative-pool saturation cannot delay the bound (see
            // `runWithDeadline` below).
            @Sendable func arm(after delay: Double) {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + max(0, delay)
                ) {
                    if let clock, state.withLock({ $0 != nil }) {
                        // A paused clock has no known end; look again shortly.
                        if clock.isPaused { return arm(after: 1) }
                        let left = clock.remaining(seconds, since: start)
                        if left > 0.001 { return arm(after: left) }
                    }
                    if let cont = take() {
                        work.cancel()
                        cont.resume(
                            throwing: DeadlineExceededError(operationName: operationName, seconds: seconds)
                        )
                    }
                }
            }
            arm(after: seconds)
        }
    } onCancel: {
        work.cancel()
        // Unblock the caller NOW: Stop/turn-cancel must not wait out the
        // remaining deadline behind a non-cooperative operation.
        take()?.resume(throwing: CancellationError())
    }
}

/// Runs `operation`, returning no later than `seconds`.
///
/// - Returns: `true` if `operation` completed before the deadline, `false`
///   if the deadline fired first. On timeout the operation task is
///   cancelled and left to finish (or never finish) on its own — the caller
///   is unblocked immediately. Intended for best-effort teardown where a
///   single stuck step must never block process exit.
@discardableResult
public func runWithDeadline(
    seconds: Double,
    operation: @escaping @Sendable () async -> Void
) async -> Bool {
    let work = Task(priority: .high) { await operation() }
    let resolved = OSAllocatedUnfairLock(initialState: false)

    @Sendable func claim() -> Bool {
        resolved.withLock { done in
            if done { return false }
            done = true
            return true
        }
    }

    return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
        // Completion racer.
        Task {
            await work.value
            if claim() { cont.resume(returning: true) }
        }
        // Deadline racer on a Dispatch timer rather than `Task.sleep`. This
        // backstops the quit teardown, which can saturate the Swift
        // cooperative thread pool (many concurrent shutdown awaits) — and a
        // `Task.sleep`-based deadline would then fire late, exactly when the
        // bound matters most. A Dispatch timer runs on its own thread, so the
        // deadline is honored regardless of cooperative-pool pressure.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + max(0, seconds)
        ) {
            if claim() {
                work.cancel()
                cont.resume(returning: false)
            }
        }
    }
}
