//
//  SubagentFeed.swift
//  OsaurusCore — Subagent framework
//
//  The unified legibility surface for any nested subagent run. Generalized
//  from `ComputerUseFeed`/`FeedEvent`/`ComputerUseFeedRegistry`/
//  `ComputerUseInterruptCenter` so spawn, image, and computer_use all
//  emit onto ONE feed type and the chat row binds ONE
//  surface (`NativeToolCallGroupView`) for every subagent row.
//
//  `SubagentActivityEvent` is a superset of the old computer-use `FeedEvent`:
//  it keeps the rich perceive/propose/act/verify kinds AND adds generic
//  `phase`/`progress` kinds so a text-spawn handoff or an image generation
//  job can render a live row too (fixing the text-spawn "frozen turn" gap).
//
//  Combine-backed (like `LiveExecRegistry`) so a SwiftUI row binds once and
//  receives the whole event stream plus the terminal status. The loop never
//  blocks on the feed — it just emits.
//

import Combine
import Foundation

// MARK: - Event

/// One entry in a subagent run's activity feed.
public struct SubagentActivityEvent: Sendable, Identifiable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        // Generic lifecycle kinds (every subagent).
        /// A lifecycle phase change (resolving / handoff / running / restoring).
        case phase
        /// Quantitative progress (image gen step %, loop iteration).
        case progress
        /// Free-form human-readable narration.
        case narrate
        /// Model-provided `reasoning_content`. This is an observation channel,
        /// not a synthesized thinking rail.
        case reasoning
        /// Model-provided visible `content`.
        case response
        /// Terminal outcome.
        case outcome
        /// An error step.
        case error

        // Rich computer-use kinds (preserved so computer_use adopts this feed
        // without losing fidelity).
        case perceive
        case propose
        case confirmRequested = "confirm_requested"
        case confirmed
        case denied
        case blocked
        case act
        case verify
        case retry
    }

    public let id: UUID
    public let timestamp: Date
    /// Step index (perceive→act cycle, loop iteration, or image step). `0`
    /// for lifecycle phases that aren't tied to a step.
    public let step: Int
    public let kind: Kind
    public let title: String
    public let detail: String?
    /// For `act`/`verify`/`outcome`: whether it succeeded. `nil` for neutral
    /// events (perceive, propose, narrate, phase).
    public let success: Bool?
    /// For `progress`: completion in `0...1` when known (e.g. image gen).
    public let fraction: Double?
    /// Text the row keeps collapsed until clicked.
    public let expandableText: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        step: Int = 0,
        kind: Kind,
        title: String,
        detail: String? = nil,
        success: Bool? = nil,
        fraction: Double? = nil,
        expandableText: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.step = step
        self.kind = kind
        self.title = title
        self.detail = detail
        self.success = success
        self.fraction = fraction
        self.expandableText = expandableText
    }

    /// SF Symbol the UI uses for this event kind.
    public var iconName: String {
        switch kind {
        case .phase: return "circle.dashed"
        case .progress: return "gauge.with.dots.needle.33percent"
        case .narrate: return "text.bubble"
        case .reasoning: return "brain"
        case .response: return "text.bubble.fill"
        case .outcome: return "flag.checkered"
        case .error: return "exclamationmark.triangle"
        case .perceive: return "eye"
        case .propose: return "lightbulb"
        case .confirmRequested: return "questionmark.circle"
        case .confirmed: return "checkmark.shield"
        case .denied: return "hand.raised"
        case .blocked: return "nosign"
        case .act: return "cursorarrow.rays"
        case .verify: return "checkmark.circle"
        case .retry: return "arrow.clockwise"
        }
    }
}

// MARK: - Status

/// Terminal status of a subagent run, mirrored to the UI so the row can
/// stop its spinner and show the final disposition.
public enum SubagentRunStatus: Sendable, Equatable {
    case running
    case finished(success: Bool, summary: String)
}

// MARK: - Feed

/// Observable activity feed for a single subagent run. Thread-safe: the
/// loop emits from whatever context it runs on; the UI subscribes on main.
public final class SubagentFeed: @unchecked Sendable {
    /// The originating tool-call id — the key the chat row binds by.
    public let toolCallId: String
    /// Stable kind id of the running subagent (`"spawn"`, `"image"`, …).
    public let kindId: String
    /// One-line human label for the row header (the goal / task / prompt).
    public let title: String
    public let startedAt: Date
    /// The agent whose turn launched this run, when the creation site knows
    /// its `SubagentScope`. Lets global observers (the background-task
    /// mirror) group the run under the launching agent.
    public let agentId: UUID?
    /// The parent chat session's id (from `SubagentScope.sessionId`), when
    /// known. Lets global observers suppress duplicate reporting while the
    /// parent chat is visible on screen.
    public let parentSessionId: String?
    /// True when this run executes as a REAL dispatched chat session (true
    /// agent delegation). The dispatched run registers its own background
    /// task with a working "Open Chat", so `SubagentBackgroundTaskBridge`
    /// must not adopt this feed as a second Activity row.
    public let suppressActivityMirror: Bool

    private let lock = NSLock()
    private var _events: [SubagentActivityEvent] = []
    private var _delegatedSessionId: String?
    private var eventRevision: UInt64 = 0
    /// Serializes `CurrentValueSubject.send` without holding the event-buffer
    /// lock across subscriber callbacks. Recursive locking keeps a synchronous
    /// subscriber that emits another event from deadlocking the feed.
    private let eventPublicationLock = NSRecursiveLock()
    private var lastPublishedEventRevision: UInt64 = 0
    /// Deterministic seam for the publication-order regression. Production
    /// construction always leaves it nil.
    private let beforeEventPublicationForTesting:
        (@Sendable (_ revision: UInt64) -> Void)?

    /// Upper bound on retained events. Long computer-use / spawn runs emit
    /// continuously (act/verify/tool rows), and every emission republishes the
    /// full snapshot to the UI — an unbounded buffer grows both the feed and
    /// each published copy. When the cap is hit the oldest rows are dropped;
    /// the UI shows the most recent activity, which is what matters mid-run.
    private static let maxRetainedEvents = 2_000
    /// A streamed reasoning/response row is UI evidence, not the canonical
    /// child transcript. Keep a bounded tail so a verbose reasoning model
    /// cannot make one SwiftUI row retain and lay out tens of thousands of
    /// characters. The runner still retains the complete channel separately.
    private static let maxStreamingDetailCharacters = 4_096

    private nonisolated(unsafe) let eventsSubject: CurrentValueSubject<[SubagentActivityEvent], Never>
    private nonisolated(unsafe) let statusSubject: CurrentValueSubject<SubagentRunStatus, Never>

    public convenience init(
        toolCallId: String,
        kindId: String,
        title: String,
        agentId: UUID? = nil,
        parentSessionId: String? = nil,
        suppressActivityMirror: Bool = false
    ) {
        self.init(
            toolCallId: toolCallId,
            kindId: kindId,
            title: title,
            agentId: agentId,
            parentSessionId: parentSessionId,
            suppressActivityMirror: suppressActivityMirror,
            beforeEventPublicationForTesting: nil
        )
    }

    init(
        toolCallId: String,
        kindId: String,
        title: String,
        agentId: UUID? = nil,
        parentSessionId: String? = nil,
        suppressActivityMirror: Bool = false,
        startedAt: Date = Date(),
        beforeEventPublicationForTesting:
            (@Sendable (_ revision: UInt64) -> Void)?
    ) {
        self.toolCallId = toolCallId
        self.kindId = kindId
        self.title = title
        self.agentId = agentId
        self.parentSessionId = parentSessionId
        self.suppressActivityMirror = suppressActivityMirror
        self.startedAt = startedAt
        self.beforeEventPublicationForTesting =
            beforeEventPublicationForTesting
        self.eventsSubject = CurrentValueSubject([])
        self.statusSubject = CurrentValueSubject(.running)
    }

    public var eventsPublisher: AnyPublisher<[SubagentActivityEvent], Never> {
        eventsSubject.eraseToAnyPublisher()
    }

    public var statusPublisher: AnyPublisher<SubagentRunStatus, Never> {
        statusSubject.eraseToAnyPublisher()
    }

    public func currentEvents() -> [SubagentActivityEvent] {
        lock.lock()
        defer { lock.unlock() }
        return _events
    }

    public func currentStatus() -> SubagentRunStatus { statusSubject.value }

    /// Mutate the event buffer under the lock and publish the resulting
    /// snapshot through a revision-aware serial funnel.
    ///
    /// Buffer mutation and subscriber delivery use separate locks so callbacks
    /// may safely read or mutate the feed. A later mutation is allowed to
    /// publish first, but an older delayed snapshot is then discarded instead
    /// of regressing the subject's current value.
    private func mutateEvents(_ body: (inout [SubagentActivityEvent]) -> Void) {
        lock.lock()
        body(&_events)
        if _events.count > Self.maxRetainedEvents {
            _events.removeFirst(_events.count - Self.maxRetainedEvents)
        }
        let snapshot = _events
        eventRevision &+= 1
        let revision = eventRevision
        lock.unlock()

        beforeEventPublicationForTesting?(revision)
        eventPublicationLock.lock()
        defer { eventPublicationLock.unlock() }
        guard revision > lastPublishedEventRevision else { return }
        lastPublishedEventRevision = revision
        eventsSubject.send(snapshot)
    }

    /// Append an event and notify observers.
    public func emit(_ event: SubagentActivityEvent) {
        mutateEvents { $0.append(event) }
    }

    /// Insert or update an event by identity.
    ///
    /// Batch feeds relay private child snapshots. Progress and streamed text
    /// rows update in place under a stable id, so the parent must replace the
    /// prior value rather than dropping the update or appending duplicate
    /// SwiftUI ids.
    public func upsert(_ event: SubagentActivityEvent) {
        mutateEvents { events in
            if let index = events.firstIndex(where: { $0.id == event.id }) {
                events[index] = event
            } else {
                events.append(event)
            }
        }
    }

    /// Convenience: emit a lifecycle phase row.
    public func emitPhase(_ title: String, detail: String? = nil) {
        emit(SubagentActivityEvent(kind: .phase, title: title, detail: detail))
    }

    /// Convenience: emit a progress row (fraction in `0...1` when known).
    ///
    /// Consecutive progress emissions with the SAME `title` update the existing
    /// row in place — reusing its `id` + `timestamp` so SwiftUI animates the
    /// bar/detail instead of inserting a new row per tick. This keeps an image
    /// job showing ONE "generating" row whose progress advances, rather than a
    /// row per step. A different title, or any non-progress event emitted in
    /// between, starts a fresh row.
    public func emitProgress(
        _ title: String,
        fraction: Double? = nil,
        step: Int = 0,
        detail: String? = nil
    ) {
        mutateEvents { events in
            let coalesce = events.last.map { $0.kind == .progress && $0.title == title } ?? false
            let event = SubagentActivityEvent(
                id: coalesce ? events[events.count - 1].id : UUID(),
                timestamp: coalesce ? events[events.count - 1].timestamp : Date(),
                step: step,
                kind: .progress,
                title: title,
                detail: detail,
                fraction: fraction
            )
            if coalesce {
                events[events.count - 1] = event
            } else {
                events.append(event)
            }
        }
    }

    /// Append a real model-channel delta to the live feed.
    ///
    /// Consecutive deltas on the same channel coalesce into one row. A channel
    /// transition (reasoning → response), a tool event, or any lifecycle event
    /// starts a new row, preserving the actual streamed order without
    /// inventing `<think>` markers or moving text between channels. A
    /// progress tick ("generating") between two deltas does not split the
    /// row: token counts arrive interleaved with the text they count.
    public func emitStreamDelta(
        kind: SubagentActivityEvent.Kind,
        title: String,
        delta: String
    ) {
        guard kind == .reasoning || kind == .response, !delta.isEmpty else {
            return
        }
        mutateEvents { events in
            var target = events.count - 1
            if target > 0, events[target].kind == .progress { target -= 1 }
            let coalesce =
                target >= 0 && events[target].kind == kind && events[target].title == title
            if coalesce {
                let previous = events[target]
                events[target] = SubagentActivityEvent(
                    id: previous.id,
                    timestamp: previous.timestamp,
                    step: previous.step,
                    kind: kind,
                    title: title,
                    detail: Self.cappedStreamingDetail(
                        (previous.detail ?? "") + delta
                    )
                )
            } else {
                events.append(
                    SubagentActivityEvent(
                        kind: kind,
                        title: title,
                        detail: Self.cappedStreamingDetail(delta)
                    )
                )
            }
        }
    }

    private static func cappedStreamingDetail(_ value: String) -> String {
        guard value.count > maxStreamingDetailCharacters else { return value }
        return "…\n" + String(value.suffix(maxStreamingDetailCharacters))
    }

    /// The persisted chat session id of the delegated child run, once the
    /// dispatcher has created it. Lets the in-chat spawn card offer an
    /// "open chat" affordance for a true-delegation run.
    public var delegatedSessionId: String? {
        lock.lock()
        defer { lock.unlock() }
        return _delegatedSessionId
    }

    /// Record the delegated child's chat session id (thread-safe, one-shot in
    /// practice). Re-publishes the event snapshot so bound rows refresh.
    public func setDelegatedSessionId(_ sessionId: String) {
        lock.lock()
        _delegatedSessionId = sessionId
        lock.unlock()
        // Nudge subscribers so a bound card re-reads `delegatedSessionId`.
        mutateEvents { _ in }
    }

    /// Mark the run finished. Idempotent.
    public func finish(success: Bool, summary: String) {
        if case .finished = statusSubject.value { return }
        statusSubject.send(.finished(success: success, summary: summary))
    }
}

// MARK: - Persisted run log

extension SubagentActivityEvent.Kind: Codable {}
extension SubagentActivityEvent: Codable {}

/// A finished run's activity feed, saved with the chat turn so the step log
/// survives the registry's grace-tail drop and app relaunches. UI evidence
/// only: it lives beside the tool result, never inside it, so it is never
/// sent back to the model.
public struct SubagentRunLog: Codable, Sendable, Equatable {
    public let kindId: String
    public let title: String
    public let startedAt: Date
    public let success: Bool
    public let summary: String
    public let events: [SubagentActivityEvent]
    /// Events dropped from the front to fit `maxPersistedEvents`.
    public let truncatedEventCount: Int

    /// Kinds whose step log is worth keeping after the run. Computer Use and
    /// Browser Use narrate every step; other kinds either have their own
    /// transcript (spawn opens a real chat) or nothing to show.
    static let persistedKindIds: Set<String> = [
        SubagentCapabilityRegistry.computerUse.id,
        SubagentCapabilityRegistry.browserUse.id,
    ]
    /// Bounds on what one turn row stores. The live feed already caps at
    /// 2,000 events; a saved log keeps the tail the user cares about.
    static let maxPersistedEvents = 500
    static let maxPersistedDetailCharacters = 2_000
}

extension SubagentFeed {
    /// Snapshot a finished run for persistence. Nil while running, and for
    /// kinds outside `SubagentRunLog.persistedKindIds`.
    public func finishedRunLog() -> SubagentRunLog? {
        guard SubagentRunLog.persistedKindIds.contains(kindId),
            case .finished(let success, let summary) = currentStatus()
        else { return nil }
        let all = currentEvents()
        let kept = all.suffix(SubagentRunLog.maxPersistedEvents).map { event in
            guard let detail = event.detail,
                detail.count > SubagentRunLog.maxPersistedDetailCharacters
            else { return event }
            return SubagentActivityEvent(
                id: event.id,
                timestamp: event.timestamp,
                step: event.step,
                kind: event.kind,
                title: event.title,
                detail: String(detail.suffix(SubagentRunLog.maxPersistedDetailCharacters)),
                success: event.success,
                fraction: event.fraction
            )
        }
        return SubagentRunLog(
            kindId: kindId,
            title: title,
            startedAt: startedAt,
            success: success,
            summary: summary,
            events: Array(kept),
            truncatedEventCount: all.count - kept.count
        )
    }

    /// A finished, read-only feed rebuilt from a saved log, so the same
    /// `SubagentFeedView` renders history exactly as it rendered the run.
    static func restored(toolCallId: String, log: SubagentRunLog) -> SubagentFeed {
        let feed = SubagentFeed(
            toolCallId: toolCallId,
            kindId: log.kindId,
            title: log.title,
            startedAt: log.startedAt,
            beforeEventPublicationForTesting: nil
        )
        feed.mutateEvents { $0 = log.events }
        feed.finish(success: log.success, summary: log.summary)
        return feed
    }
}

/// Finished run logs by tool-call id, for rows whose live feed is gone
/// (grace tail elapsed, or the chat was reopened). Filled when a result
/// lands on a turn and when a saved turn loads. Holds the log values the
/// turns already own (shared copy-on-write storage) and builds a read-only
/// feed per row on demand.
public final class SubagentRunLogArchive: @unchecked Sendable {
    public static let shared = SubagentRunLogArchive()

    private let lock = NSLock()
    private var logs: [String: SubagentRunLog] = [:]
    private var restoredFeeds: [String: SubagentFeed] = [:]
    /// Recency per tool-call id. Both maps are capped: a long session (or
    /// many reopened chats) would otherwise keep every run log and rebuilt
    /// feed for the life of the process. An evicted row falls back to its
    /// markdown summary, and reopening its chat stores the log again.
    private var lastUse: [String: UInt64] = [:]
    private var clock: UInt64 = 0
    static let maxLogs = 256
    static let maxRestoredFeeds = 32

    private init() {}

    public func store(_ log: SubagentRunLog, for toolCallId: String) {
        lock.lock()
        defer { lock.unlock() }
        touch(toolCallId)
        guard logs[toolCallId] != log else { return }
        logs[toolCallId] = log
        restoredFeeds.removeValue(forKey: toolCallId)
        for id in leastRecent(Array(logs.keys), keeping: Self.maxLogs) {
            logs.removeValue(forKey: id)
            restoredFeeds.removeValue(forKey: id)
            lastUse.removeValue(forKey: id)
        }
    }

    public func feed(for toolCallId: String) -> SubagentFeed? {
        lock.lock()
        defer { lock.unlock() }
        guard logs[toolCallId] != nil || restoredFeeds[toolCallId] != nil else { return nil }
        touch(toolCallId)
        if let feed = restoredFeeds[toolCallId] { return feed }
        guard let log = logs[toolCallId] else { return nil }
        let feed = SubagentFeed.restored(toolCallId: toolCallId, log: log)
        restoredFeeds[toolCallId] = feed
        for id in leastRecent(Array(restoredFeeds.keys), keeping: Self.maxRestoredFeeds) {
            restoredFeeds.removeValue(forKey: id)
        }
        return feed
    }

    private func touch(_ id: String) {
        clock &+= 1
        lastUse[id] = clock
    }

    private func leastRecent(_ ids: [String], keeping cap: Int) -> ArraySlice<String> {
        guard ids.count > cap else { return [] }
        return ids.sorted { (lastUse[$0] ?? 0) < (lastUse[$1] ?? 0) }.prefix(ids.count - cap)
    }
}

// MARK: - Registry

/// Process-wide map from a subagent tool-call id to its live `SubagentFeed`,
/// mirroring `LiveExecRegistry` for shell tools. The host registers the feed
/// when a run starts; the chat row binds by tool-call id to render the inline
/// activity pane, and unregisters after a short grace tail so a row that
/// mounts just after a fast run finishes can still replay events + status.
public final class SubagentFeedRegistry: @unchecked Sendable {
    public static let shared = SubagentFeedRegistry()

    private let lock = NSLock()
    private var feeds: [String: SubagentFeed] = [:]
    private var pendingDrops: [String: Task<Void, Never>] = [:]

    private nonisolated(unsafe) let feedsSubject = CurrentValueSubject<[String: SubagentFeed], Never>(
        [:])

    private init() {}

    #if DEBUG
        /// Test-only: an isolated registry so bridge/observer suites never
        /// race feeds registered on `.shared` by concurrently-running tests.
        public static func makeForTesting() -> SubagentFeedRegistry {
            SubagentFeedRegistry()
        }
    #endif

    /// Grace window between `unregister` and the feed being dropped, so a
    /// late-mounting row still binds, replays events, and sees the final
    /// status. Matches `LiveExecRegistry.dropGrace`.
    private static let dropGrace: TimeInterval = 5

    /// Live snapshot of every registered feed. The chat layer subscribes once
    /// and attaches the matching feed to each subagent tool-call row by id.
    public var feedsPublisher: AnyPublisher<[String: SubagentFeed], Never> {
        feedsSubject.eraseToAnyPublisher()
    }

    /// Synchronous lookup so a cell can decide "live pane vs. static result"
    /// inline without awaiting a publisher tick.
    public func feed(for toolCallId: String) -> SubagentFeed? {
        lock.lock()
        defer { lock.unlock() }
        return feeds[toolCallId]
    }

    public func register(_ feed: SubagentFeed) {
        lock.lock()
        pendingDrops.removeValue(forKey: feed.toolCallId)?.cancel()
        feeds[feed.toolCallId] = feed
        let snapshot = feeds
        lock.unlock()
        feedsSubject.send(snapshot)
    }

    /// Schedule the feed for removal after the grace window.
    public func unregister(toolCallId: String) {
        lock.lock()
        pendingDrops.removeValue(forKey: toolCallId)?.cancel()
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.dropGrace * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.drop(toolCallId: toolCallId)
        }
        pendingDrops[toolCallId] = task
        lock.unlock()
    }

    private func drop(toolCallId: String) {
        lock.lock()
        pendingDrops.removeValue(forKey: toolCallId)
        feeds.removeValue(forKey: toolCallId)
        let snapshot = feeds
        lock.unlock()
        feedsSubject.send(snapshot)
    }

    /// Drop a single feed immediately (no grace), without disturbing other
    /// live runs the way `clearAll()` would. Used by the stop path and by
    /// tests that must avoid racing the shared singleton.
    public func removeNow(toolCallId: String) {
        drop(toolCallId: toolCallId)
    }

    /// Test-only: drop everything immediately.
    public func clearAll() {
        lock.lock()
        for (_, task) in pendingDrops { task.cancel() }
        pendingDrops.removeAll()
        feeds.removeAll()
        lock.unlock()
        feedsSubject.send([:])
    }
}

// MARK: - Interrupt center

/// Process-wide registry mapping a run's tool-call id to its `InterruptToken`,
/// so a feed pane's stop button can reach the running loop without tearing
/// down the whole chat turn. Generalized from `ComputerUseInterruptCenter`.
public final class SubagentInterruptCenter: @unchecked Sendable {
    public static let shared = SubagentInterruptCenter()

    private let lock = NSLock()
    private var tokens: [String: InterruptToken] = [:]

    private init() {}

    public func register(_ token: InterruptToken, for toolCallId: String) {
        lock.lock()
        tokens[toolCallId] = token
        lock.unlock()
    }

    public func unregister(_ toolCallId: String) {
        lock.lock()
        tokens.removeValue(forKey: toolCallId)
        lock.unlock()
    }

    /// Trip the token for a run, if one is registered. Returns whether a
    /// token was found.
    @discardableResult
    public func interrupt(_ toolCallId: String) -> Bool {
        lock.lock()
        let token = tokens[toolCallId]
        lock.unlock()
        token?.interrupt()
        return token != nil
    }
}
