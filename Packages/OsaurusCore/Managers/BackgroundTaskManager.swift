//
//  BackgroundTaskManager.swift
//  osaurus
//
//  Single owner of all backgrounded work — dispatched chat tasks (from
//  schedules, shortcuts, plugins, HTTP, watchers). Drives the sidebar Activity section,
//  provides completion signaling, and handles lazy window creation.
//

import Combine
import Foundation

/// Durable metadata for a user-owned terminal Activity tab. The live chat
/// session is deliberately not encoded; `ChatSessionStore` remains the
/// canonical transcript store and is hydrated on demand.
private struct RetainedActivityTabRecord: Codable {
    enum TerminalKind: String, Codable {
        case completed
        case failed
        case cancelled
    }

    let id: UUID
    let title: String
    let agentId: UUID
    let kind: TerminalKind
    let summary: String?
    let createdAt: Date
    let source: SessionSource
    let sourcePluginId: String?
    let externalSessionKey: String?
    let contextPreview: [BackgroundTaskContextMessage]
    /// Optional for records written before inbound shared-agent runs
    /// became retained tabs.
    let isInboundRun: Bool?
    /// Trigger kind for `.automation` tabs; nil for older records.
    let automationKind: EventSourceKind?

    @MainActor
    init?(state: BackgroundTaskState) {
        let kind: TerminalKind
        let summary: String?
        switch state.status {
        case .completed(let value):
            kind = .completed
            summary = value
        case .failed(let value):
            kind = .failed
            summary = value
        case .cancelled:
            kind = .cancelled
            summary = nil
        case .queued, .running, .waitingForInput:
            return nil
        }
        self.id = state.id
        self.title = state.taskTitle
        self.agentId = state.agentId
        self.kind = kind
        self.summary = summary
        self.createdAt = state.createdAt
        self.source = state.source
        self.sourcePluginId = state.sourcePluginId
        self.externalSessionKey = state.externalSessionKey
        self.contextPreview = state.contextPreview
        self.isInboundRun = state.isInboundRun
        self.automationKind = state.automationKind
    }

    var status: BackgroundTaskStatus {
        switch kind {
        case .completed: return .completed(summary: summary ?? "Chat completed")
        case .failed: return .failed(summary: summary ?? "Chat failed")
        case .cancelled: return .cancelled
        }
    }
}

/// Ordered off-main writes of immutable retained-tab snapshots. UserDefaults
/// supports concurrent use; this wrapper serializes this manager's mutations so
/// an older completion cannot overwrite a newer update or resurrect a clear.
/// Actor-owned task/session state never crosses onto the writing queue.
private final class RetainedActivityTabWriter: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key: String
    private let queue = DispatchQueue(label: "ai.osaurus.retained-activity-tabs", qos: .utility)

    init(defaults: UserDefaults, key: String) {
        self.defaults = defaults
        self.key = key
    }

    func enqueue(_ data: Data?) {
        queue.async { [self] in
            if let data {
                defaults.set(data, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
    }

    /// Drain calls enqueued so far. Quit invokes this on a flush worker,
    /// within the app's existing overall deadline; never wait on main here.
    func flush(timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        return done.wait(timeout: .now() + timeout) == .success
    }
}

// MARK: - Background Task Manager

/// Single owner of all backgrounded chat tasks (dispatched).
@MainActor
public final class BackgroundTaskManager: ObservableObject {
    public static let shared: BackgroundTaskManager = {
        let manager = BackgroundTaskManager()
        sharedIfInitialized = manager
        return manager
    }()

    /// Canonical chat renames must synchronize a retained owner when one
    /// exists, without paying this registry's initial defaults read otherwise.
    private(set) static var sharedIfInitialized: BackgroundTaskManager?

    // MARK: - Published State

    /// All background tasks keyed by task ID
    @Published public private(set) var backgroundTasks: [UUID: BackgroundTaskState] = [:]

    /// Why the most recent `dispatchChat` for a workspace target returned
    /// nil, per agent. `dispatchChat`'s nil is otherwise silent (the local
    /// guards log and drop); the spawn tools, schedule and watcher managers
    /// read this once to report the real reason (offline host, lapsed key…).
    private var workspaceDispatchRefusals: [WorkspaceAgentRef: String] = [:]

    /// Take (and clear) the refusal reason recorded for `ref`.
    public func consumeWorkspaceDispatchRefusal(for ref: WorkspaceAgentRef) -> String? {
        workspaceDispatchRefusals.removeValue(forKey: ref)
    }

    /// Ordering of visible tasks (`showToast == true`) not currently shown
    /// in a chat window, sorted by status priority then recency. Background
    /// runs surface as tabs of their agent, so no view lists this directly
    /// any more; it still backs `closeAgentTaskGroup` and tests. Recomputed
    /// only when the task set or a task's observable state changes;
    /// refreshes piggyback on the manager's `objectWillChange`, so this
    /// stays a plain stored property.
    public private(set) var sortedToastTasks: [BackgroundTaskState] = []

    /// Fires synchronously from `registerTask` for every run a chat window
    /// should surface as a tab of its agent: visible (`showToast`), not a
    /// mirror, and backed by a live `ChatSession`. `ChatWindowManager`
    /// listens and attaches the run to the frontmost window's strip.
    public let taskRegistered = PassthroughSubject<BackgroundTaskState, Never>()

    // MARK: - Private State

    /// Combined cancellables for each task (session + state observers)
    private var taskObservers: [UUID: Set<AnyCancellable>] = [:]

    /// Continuations for callers awaiting task completion (e.g. AgentTurnWorker)
    /// Value-only terminal metadata is copied while the task still owns its
    /// live session. It cannot be lost when cleanup releases that session.
    struct CompletionWithToolFailure: Sendable {
        let result: DispatchResult
        let terminalToolFailure: DelegatedToolFailure?
    }
    private var completionContinuations: [UUID: CheckedContinuation<CompletionWithToolFailure, Never>] = [:]

    /// Tracks the number of turns already processed per chat task so we only log new tool calls.
    private var chatTurnCounts: [UUID: Int] = [:]

    /// Scheduled auto-finalize timers for completed/cancelled tasks
    private var autoFinalizeTasks: [UUID: Task<Void, Never>] = [:]

    /// Production managers persist terminal Activity tabs across relaunches.
    /// Isolated test managers disable this so suites never read or mutate the
    /// user's retained-tab defaults.
    private let persistsRetainedTabs: Bool
    private let retainedTabsDefaults: UserDefaults
    private let retainedTabsWriter: RetainedActivityTabWriter
    private static let retainedTabsDefaultsKey = "retainedNotchTabs.v1"

    /// Production managers hold an idle-sleep assertion while work is
    /// running or queued. Isolated test managers inject nil so unit tests
    /// never alter the host machine's power state.
    private let powerManager: AgentRunPowerManager?

    /// Tasks whose dispatch() hasn't returned to the plugin yet; events are
    /// buffered in `heldTaskEvents` until `releaseEventsForDispatch` flushes them.
    private var dispatchHoldTasks: Set<UUID> = []
    private var heldTaskEvents: [UUID: [(type: TaskEventType, json: String)]] = [:]

    /// Tasks for which `ChatSession.isStreaming` has flipped to `true` at
    /// least once. Guards `markCompleted` against the synchronous initial
    /// `(false, nil)` tuple that `Publishers.CombineLatest` emits the instant
    /// `observeChatTask` subscribes (well before `ChatSession.send`'s async
    /// Task body runs). See `handleChatStreamingChange`.
    private var streamingObserved: Set<UUID> = []

    /// Background-task id keyed by the chat window currently bound to it.
    /// Populated by `detachChatWindow`, `openTaskWindow`, and
    /// `bindWindow(_:toTask:)`; consulted by `ChatWindowManager` in
    /// `windowWillClose` to decide whether to skip `cleanup()` (which would
    /// otherwise call `session.stop()` and kill the in-flight stream).
    /// Window attachment is pure view state — it never affects execution.
    private var taskIdByWindow: [UUID: UUID] = [:]

    /// Admission for every dispatched run: the Default (or requested) queue's
    /// concurrency limit plus the per-agent safety cap. Each run's slots
    /// follow its status (see `schedulingStatusChanged`).
    let scheduler: TaskScheduler

    /// Scheduler task id by background-task id, when they differ (an
    /// automation's task reattached to an earlier session).
    private var schedulerTaskIds: [UUID: UUID] = [:]

    /// Background tasks whose task record this manager owns. The rest were
    /// admitted by another owner (an automation), which ends the record and
    /// frees the lane when its worker returns.
    private var ownedTaskRecords: Set<UUID> = []

    /// Last lease renewal per background-task id (see `renewLease`).
    private var leaseRenewedAt: [UUID: Date] = [:]

    /// Subject for batching view updates with throttling
    private let viewUpdateSubject = PassthroughSubject<Void, Never>()
    private var viewUpdateCancellable: AnyCancellable?

    // MARK: - Initialization

    private init(
        persistsRetainedTabs: Bool = true,
        retainedTabsDefaults: UserDefaults = .standard,
        powerManager: AgentRunPowerManager? = .shared,
        scheduler: TaskScheduler? = nil
    ) {
        self.persistsRetainedTabs = persistsRetainedTabs
        self.retainedTabsDefaults = retainedTabsDefaults
        self.retainedTabsWriter = RetainedActivityTabWriter(
            defaults: retainedTabsDefaults, key: Self.retainedTabsDefaultsKey
        )
        self.powerManager = powerManager
        self.scheduler = scheduler ?? .shared
        viewUpdateCancellable =
            viewUpdateSubject
            .throttle(for: .milliseconds(50), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] in
                guard let self else { return }
                // A task's own state (status / createdAt-relative ordering)
                // may have changed, so refresh the cached ordering before
                // driving the throttled view update.
                self.recomputeSortedToastTasks()
                self.objectWillChange.send()
            }
        restoreRetainedTabs()
    }

    // MARK: - Toast Ordering

    /// Status ordering for the Activity section: awaiting input first, then running,
    /// then queued, then terminal states. Lower sorts earlier.
    private static func statusSortPriority(_ status: BackgroundTaskStatus) -> Int {
        switch status {
        case .waitingForInput: return 0
        case .running: return 1
        case .queued: return 2
        case .completed: return 3
        case .failed: return 3
        case .cancelled: return 4
        }
    }

    /// Rebuild `sortedToastTasks` from the current task set. Cheap (the set
    /// is capped at a handful of tasks) but kept off the per-render path by
    /// only running when the set or a task's state actually changes.
    private func recomputeSortedToastTasks() {
        sortedToastTasks =
            backgroundTasks.values
            // Headless dispatchers (e.g. webhook responders) opt out of the
            // Activity section by setting `showToast = false`. The task is still tracked
            // for completion signaling — it just doesn't render.
            .filter { $0.showToast }
            // A task attached to a live chat window surfaces its state in
            // that window; the Activity section/toast only reports detached work so
            // completion/failure never double-announces (or leaks into) the
            // chat the user is currently looking at.
            .filter { !isTaskAttachedToWindow($0.id) }
            // Same rule for spawned-helper mirrors: while the launching chat
            // is visible in a window, its in-chat spawn card already reports
            // the run, so the Activity section stays quiet. Detached launchers
            // (closed windows) surface the helper here.
            .filter { !isMirrorParentVisibleInChatWindow($0) }
            .sorted { a, b in
                let ap = Self.statusSortPriority(a.status), bp = Self.statusSortPriority(b.status)
                if ap != bp { return ap < bp }
                return a.createdAt > b.createdAt
            }
        refreshPowerAssertion()
    }

    // MARK: - Public API

    /// Re-evaluate idle-sleep prevention after task state or the user
    /// preference changes. Waiting-for-input sessions intentionally do not
    /// keep the Mac awake indefinitely.
    func refreshPowerAssertion() {
        powerManager?.update(for: backgroundTasks.values.map(\.status))
    }

    var isPreventingIdleSystemSleep: Bool {
        powerManager?.isPreventingIdleSystemSleep ?? false
    }

    /// Check if a task ID corresponds to a background task
    public func isBackgroundTask(_ id: UUID) -> Bool {
        backgroundTasks[id] != nil
    }

    /// Get background task state by ID
    public func taskState(for id: UUID) -> BackgroundTaskState? {
        backgroundTasks[id]
    }

    /// An approval card for a running task is waiting on a person
    /// (`AttentionProducers.markWaiting`). Waiting releases the task's
    /// execution slot like a clarification; answering it resumes the run.
    func setAwaitingApproval(_ id: UUID, waiting: Bool, step: String) {
        guard let state = backgroundTasks[id] else { return }
        if waiting {
            guard state.status == .running else { return }
            state.status = .waitingForInput
            state.currentStep = step
            pumpQueue()
        } else if state.status == .waitingForInput, state.chatSession?.awaitingClarify == nil {
            // The caller only ends a wait once none of this task's cards are
            // open; a clarification still showing keeps the task waiting.
            state.status = .running
            state.currentStep = "Running..."
        }
    }

    /// Resolve a still-retained channel conversation so an inbound follow-up
    /// can answer a clarification or continue the same task without creating
    /// a second session.
    public func replyableTaskId(
        source: SessionSource,
        externalSessionKey: String,
        agentId: UUID
    ) -> UUID? {
        replyableTaskId(source: source, externalSessionKey: externalSessionKey, target: .local(agentId))
    }

    /// `replyableTaskId` keyed by dispatch target so a channel conversation
    /// routed to a shared workspace agent reattaches the same way a local
    /// one does.
    public func replyableTaskId(
        source: SessionSource,
        externalSessionKey: String,
        target: AgentDispatchTarget
    ) -> UUID? {
        backgroundTasks.values.first { state in
            guard state.source == source,
                  state.externalSessionKey == externalSessionKey,
                  state.target == target
            else { return false }
            switch state.status {
            case .waitingForInput, .completed:
                return true
            case .queued, .running, .failed, .cancelled:
                return false
            }
        }?.id
    }

    /// Rename an Activity session and its canonical persisted conversation.
    /// There is intentionally no Activity-only alias: the same title appears in
    /// the Activity section, Chat window, and conversation sidebar.
    @discardableResult
    public func renameTask(_ id: UUID, title: String) -> Bool {
        guard let state = backgroundTasks[id] else { return false }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        state.taskTitle = trimmed
        if let session = state.chatSession {
            session.title = trimmed
            session.save()
        }
        ChatSessionsManager.shared.rename(id: id, title: trimmed)
        persistRetainedTabs()
        recomputeSortedToastTasks()
        objectWillChange.send()
        return true
    }

    /// Follow a canonical Chat rename without calling `renameTask` back into
    /// ChatSessionsManager. The canonical store already owns that title write
    /// and its updatedAt policy; only this registry's alias needs persistence.
    func synchronizeCanonicalTitle(_ id: UUID, title: String) {
        guard let state = backgroundTasks[id] else { return }
        let changed = state.taskTitle != title
        if changed { state.taskTitle = title }
        if let session = state.chatSession, session.title != title {
            session.title = title
        }
        guard changed else { return }
        persistRetainedTabs()
        recomputeSortedToastTasks()
        objectWillChange.send()
    }

    /// Background-task id (if any) the given window is bound to. Returns
    /// nil for plain chat windows that were never detached.
    public func taskId(forWindowId windowId: UUID) -> UUID? {
        taskIdByWindow[windowId]
    }

    /// Whether this window is bound to a still-tracked background task.
    /// False if the window was never detached or its task already finalized.
    public func isWindowDetachedToBackground(windowId: UUID) -> Bool {
        guard let id = taskIdByWindow[windowId] else { return false }
        return backgroundTasks[id] != nil
    }

    /// Whether a spawned-helper mirror's launching chat session is currently
    /// visible in an open chat window (where the in-chat spawn card already
    /// reports the run). Always false for non-mirror tasks.
    private func isMirrorParentVisibleInChatWindow(_ state: BackgroundTaskState) -> Bool {
        guard let parent = state.subagentParentSessionId,
            let sessionId = UUID(uuidString: parent)
        else { return false }
        return ChatWindowManager.shared.findWindow(bySessionId: sessionId) != nil
    }

    /// Whether any live chat window is currently bound to (viewing) this
    /// task. Attached tasks surface their state in the window instead of
    /// the Activity section/toast.
    func isTaskAttachedToWindow(_ taskId: UUID) -> Bool {
        taskIdByWindow.contains { windowId, boundTask in
            boundTask == taskId && ChatWindowManager.shared.windowExists(id: windowId)
        }
    }

    /// Bind a window to a task so closing/switching that window is treated
    /// as detaching the view rather than stopping execution, and so the
    /// Activity section/toast stops double-reporting a chat the user can already see.
    public func bindWindow(_ windowId: UUID, toTask taskId: UUID) {
        taskIdByWindow[windowId] = taskId
        recomputeSortedToastTasks()
        viewUpdateSubject.send()
    }

    /// Remove a window's task binding (window closed or switched to another
    /// chat). The task itself is untouched; if it is still active it
    /// resurfaces in the Activity section/toast.
    public func unbindWindow(_ windowId: UUID) {
        guard taskIdByWindow.removeValue(forKey: windowId) != nil else { return }
        recomputeSortedToastTasks()
        viewUpdateSubject.send()
    }

    /// The live (active) registry task currently driving the given persisted
    /// session id, if any. Used by chat windows to re-attach the exact
    /// in-memory `ChatSession` when the user reopens a running chat instead
    /// of hydrating a stale copy from disk.
    public func liveTask(forSessionId sessionId: UUID) -> BackgroundTaskState? {
        backgroundTasks.values.first { state in
            state.status.isActive && state.chatSession?.sessionId == sessionId
        }
    }

    /// Sessions of all still-active registry tasks. Residency GC uses this
    /// so a detached run's model counts as "still wanted" exactly like a
    /// model selected in an open window.
    func activeTaskSessions() -> [ChatSession] {
        backgroundTasks.values.compactMap { state in
            guard state.status.isActive else { return nil }
            return state.chatSession
        }
    }

    /// True when any registry-owned session is mid-stream on a local model.
    /// Feeds the "one local generation at a time" admission check so a run
    /// detached from its window still blocks a competing local send — the
    /// shared inference context can only run one, and loading a second
    /// would evict the first and cancel its stream. Sessions currently
    /// attached to a window are excluded (the window-scan side of the check
    /// already counts those).
    func isAnyDetachedTaskStreamingLocalModel(
        excludingSession excluded: ChatSession? = nil,
        forModel targetModel: String? = nil
    ) -> Bool {
        detachedTaskStreamingLocalModel(excludingSession: excluded, forModel: targetModel) != nil
    }

    /// The detached task currently holding the single local-model slot, if any.
    ///
    /// Same predicate as ``isAnyDetachedTaskStreamingLocalModel(excludingSession:forModel:)``,
    /// but returning the id instead of a bool, because a caller that has just
    /// refused the user's send needs to be able to *act* on that run — stop it,
    /// or reopen its window. Answering only "yes, something is running" is what
    /// left the busy alert telling people to wait for a window that no longer
    /// exists.
    func detachedTaskStreamingLocalModel(
        excludingSession excluded: ChatSession? = nil,
        forModel targetModel: String? = nil
    ) -> UUID? {
        backgroundTasks.values.first { state in
            guard let session = state.chatSession, session !== excluded else { return false }
            guard !isTaskAttachedToWindow(state.id) else { return false }
            guard session.isStreamingLocalModel else { return false }
            guard targetModel != nil else { return true }
            return ChatWindowManager.localModelConflicts(
                streamingModel: session.selectedModel,
                requestedModel: targetModel
            )
        }?.id
    }

    /// Adopt a live in-flight `ChatSession` into the registry so its
    /// execution lifecycle is owned here, independent of any window. Reuses
    /// the existing instance verbatim (no new session, no disk hydration) so
    /// all publishers keep firing uninterrupted.
    ///
    /// Returns the task id, or nil if the session isn't streaming. If the
    /// session is already registry-owned, returns the existing task id.
    @discardableResult
    func adoptSession(_ session: ChatSession, windowId: UUID? = nil) -> UUID? {
        // Already tracked? Just (re)bind the window.
        if let existing = backgroundTasks.values.first(where: { $0.chatSession === session }) {
            if let windowId { taskIdByWindow[windowId] = existing.id }
            return existing.id
        }
        // Adoptable while executing OR paused on a clarify prompt — a run
        // waiting for input is still alive and must survive the view going
        // away. (The clarify observer installed below immediately replays
        // the pause into `.waitingForInput`.)
        guard session.isStreaming || session.awaitingClarify != nil || !session.awaitingWorkflowRuns.isEmpty
        else { return nil }

        // Registry-shared sessions are co-owned by their registering
        // owner, which keeps an in-flight run alive after every window
        // stops viewing it; adopting one here would create a second
        // execution owner (double stop/finalize/save). Refusing makes the
        // window-close path fall through to `ChatWindowState.cleanup()`,
        // whose shared branch unlinks without stopping the run.
        guard !LiveChatSessionRegistry.shared.isShared(session) else { return nil }

        // Persist before adopting so the sidebar and `openTaskWindow` reload
        // path both see a real saved row for this session.
        session.save()

        let context = ExecutionContext(adopting: session)
        let state = BackgroundTaskState(
            id: context.id,
            taskTitle: session.title,
            agentId: context.agentId,
            chatSession: session,
            executionContext: context,
            status: .running,
            currentStep: "Running...",
            source: .chat,
            sourcePluginId: nil,
            externalSessionKey: nil,
            showToast: true
        )
        registerTask(state)
        observeChatTask(state, session: session)
        if let windowId { taskIdByWindow[windowId] = state.id }
        recomputeSortedToastTasks()
        return state.id
    }

    /// Detach a streaming chat window's session into a background task so
    /// the user can close the window without killing the in-flight stream.
    /// The detached task keeps its agent's sidebar row live, comes back as a
    /// tab of that agent in the next window that opens, and can be re-opened
    /// via `openTaskWindow(_:)`.
    ///
    /// No-op if the window doesn't exist, isn't streaming, or was already
    /// detached.
    public func detachChatWindow(windowId: UUID) {
        guard taskIdByWindow[windowId] == nil,
            let session = ChatWindowManager.shared.windowState(id: windowId)?.session
        else { return }
        if let taskId = adoptSession(session, windowId: windowId) {
            print("[BackgroundTaskManager] Detached chat window \(windowId) as task \(taskId)")
        }
    }

    /// Bring a background task's conversation on screen: the tab that already
    /// shows it is focused, else it opens as a tab of its agent in the
    /// frontmost chat window (a window is created only when none is open).
    public func openTaskWindow(_ backgroundId: UUID) {
        guard let state = backgroundTasks[backgroundId] else { return }

        // A spawned-helper mirror has no chat of its own to open — its
        // transcript lives inside the launching turn. Tapping a finished
        // mirror just dismisses it; an active one is a no-op.
        if state.isSubagentMirror {
            if !state.status.isActive { finalizeTask(backgroundId) }
            return
        }

        ChatWindowManager.shared.revealTask(backgroundId)
    }

    /// Remove a background task from management, cancelling all observers and timers.
    public func finalizeTask(_ backgroundId: UUID) {
        guard let state = backgroundTasks[backgroundId] else { return }

        // Ensure plugins always receive a terminal event before cleanup.
        if state.status.isActive, state.sourcePluginId != nil {
            state.status = .cancelled
            emitPluginEvent(
                state,
                type: .cancelled,
                json: PluginHostContext.serializeCancelledEvent(taskTitle: state.taskTitle)
            )
            state.agentRunId = nil
        }

        dispatchHoldTasks.remove(backgroundId)
        if let events = heldTaskEvents.removeValue(forKey: backgroundId) {
            for event in events {
                emitPluginEvent(state, type: event.type, json: event.json)
            }
        }

        resumeCompletion(for: backgroundId, result: resultFromState(state))
        cancelAutoFinalize(backgroundId)

        taskObservers[backgroundId]?.forEach { $0.cancel() }
        taskObservers.removeValue(forKey: backgroundId)
        chatTurnCounts.removeValue(forKey: backgroundId)
        streamingObserved.remove(backgroundId)
        // Drop any window→task bindings pointing here so a still-open
        // window's close path stops thinking the task is alive.
        taskIdByWindow = taskIdByWindow.filter { $0.value != backgroundId }
        // Free its slots and drop any deferred start so a finalized queued
        // task can't launch.
        scheduler.cancelPending(schedulerTaskId(backgroundId))
        detachScheduling(state)

        state.releaseReferences()

        backgroundTasks.removeValue(forKey: backgroundId)
        persistRetainedTabs()
        recomputeSortedToastTasks()
        pumpQueue()
    }

    /// Cancel all active background tasks. Called during app termination.
    /// Queued requests are cancelled FIRST: cancelling a running task frees
    /// its slot and pumps the queue, so doing it the other way around would
    /// briefly promote (and start) queued work mid-shutdown.
    public func cancelAllTasks() {
        for (id, state) in backgroundTasks where state.status == .queued {
            cancelTask(id)
        }
        for (id, state) in backgroundTasks where state.status.isActive {
            cancelTask(id)
        }
    }

    /// Update a task's running token / cost counters and cancel the
    /// task when either dimension crosses its configured ceiling (spec
    /// §11.3). Safe to call from any actor — we hop to MainActor
    /// internally because `BackgroundTaskState` is `@MainActor`.
    ///
    /// Streaming engines call this after each provider chunk. When the
    /// per-chunk USD cost isn't known, callers may pass nil and rely
    /// on token counts alone.
    public func recordUsage(
        backgroundId: UUID,
        tokensInDelta: Int = 0,
        tokensOutDelta: Int = 0,
        costUSDDelta: Double = 0
    ) {
        guard let state = backgroundTasks[backgroundId] else { return }
        state.tokensIn += max(0, tokensInDelta)
        state.tokensOut += max(0, tokensOutDelta)
        state.costUSD += max(0, costUSDDelta)
        renewLease(backgroundId)
        if let reason = state.budgetExceededReason() {
            state.budgetExhaustedReason = reason
            print("[BackgroundTaskManager] budget exhausted (\(reason)) — cancelling \(backgroundId)")
            cancelTask(backgroundId)
        }
    }

    /// Cancel a background task (queued or running)
    public func cancelTask(_ backgroundId: UUID) {
        guard let state = backgroundTasks[backgroundId] else { return }

        // A spawned-helper mirror has no session to stop — trip the run's
        // interrupt token (same path as the in-chat card's Stop button) and
        // mark the row cancelled immediately for a responsive Activity section. The
        // feed's terminal status arrives later and is ignored because the
        // mirror is no longer active.
        if let toolCallId = state.subagentToolCallId {
            SubagentInterruptCenter.shared.interrupt(toolCallId)
            if state.status.isActive {
                state.status = .cancelled
                state.appendActivity(kind: .info, title: "Stopped")
            }
            scheduleAutoFinalize(backgroundId)
            recomputeSortedToastTasks()
            return
        }

        // An inbound shared-agent run: the session here is a read-only
        // transcript with no stream of its own to stop. The bridge trips the
        // run's interrupt token and ends the SSE response so the host really
        // stops serving the remote caller; the row is marked cancelled right
        // away for a responsive tab, and the run's late `finish` is a no-op.
        if state.isInboundRun {
            InboundSharedRunBridge.shared.stopRequested(taskId: backgroundId)
            if state.status.isActive {
                state.status = .cancelled
                state.currentStep = nil
                state.appendActivity(kind: .info, title: "Stopped")
                state.captureContextPreview()
                state.chatSession?.save()
            }
            scheduleAutoFinalize(backgroundId)
            persistRetainedTabs()
            recomputeSortedToastTasks()
            return
        }

        finishChatCancellation(state, stopSession: true)
    }

    /// Shared terminal path for Activity Stop and the delegated chat's own
    /// Stop button. The latter has already stopped the session; do not enter
    /// its cleanup a second time from the synchronous streaming observer.
    private func finishChatCancellation(_ state: BackgroundTaskState, stopSession: Bool) {
        let backgroundId = state.id
        // A queued task never started — drop its deferred start so a later
        // pump can't resurrect it.
        scheduler.cancelPending(schedulerTaskId(backgroundId))

        // stop() synchronously publishes isStreaming=false. Mark cancellation
        // first so the streaming observer cannot resume a delegation waiter
        // with .completed and promote its buffered partial answer to success.
        state.status = .cancelled
        if stopSession { state.chatSession?.stop() }
        state.captureContextPreview()
        if let runId = state.agentRunId {
            Self.writeRunTrace(
                runId: runId,
                state: state,
                status: .cancelled,
                endedAt: Date(),
                errorMessage: state.budgetExhaustedReason.map { "Budget exhausted: \($0)" }
            )
            state.agentRunId = nil
        }
        resumeCompletion(for: backgroundId, result: .cancelled)
        emitPluginEvent(
            state,
            type: .cancelled,
            json: PluginHostContext.serializeCancelledEvent(taskTitle: state.taskTitle)
        )
        releaseResidencyAndRearmChatWarmup(after: state)
        scheduleAutoFinalize(backgroundId)
        persistRetainedTabs()
        recomputeSortedToastTasks()
        pumpQueue()
    }

    /// Close an Activity agent tab: cancel every active (running / queued /
    /// waiting) Activity-visible task for the agent and finalize the whole
    /// group atomically. Terminal tasks in the group are finalized without
    /// a cancel pass.
    ///
    /// The group's deferred queued starts are dropped up front:
    /// `cancelTask` pumps the queue after each cancellation, and a running
    /// task's freed slot must not briefly promote (and start) this agent's
    /// own queued work mid-close.
    public func closeAgentTaskGroup(agentId: UUID) {
        let ids = sortedToastTasks.filter { $0.agentId == agentId }.map(\.id)
        guard !ids.isEmpty else { return }

        for id in ids {
            scheduler.cancelPending(schedulerTaskId(id))
        }
        for id in ids where backgroundTasks[id]?.status.isActive == true {
            cancelTask(id)
        }
        for id in ids {
            finalizeTask(id)
        }
    }

    /// Submit a quick reply (channels, plugins) straight into a task's retained
    /// `ChatSession`, using the same canonical send path as the chat
    /// window. For a `.waitingForInput` task this answers the pending
    /// clarify prompt (`send` clears `awaitingClarify` and resumes the
    /// loop); for a `.completed` task it starts a follow-up turn and
    /// revives the session before terminal cleanup dehydrates it.
    ///
    /// Returns false when the task is missing, its session is gone, the
    /// text is empty, or the task is not in a replyable state (running /
    /// queued work takes input via the chat window; failed / cancelled
    /// runs are view-only).
    @discardableResult
    public func submitQuickReply(_ backgroundId: UUID, text: String, author: ParticipantRef? = nil) -> Bool {
        submitReply(backgroundId, text: text, author: author, external: false, trustedChannelSender: false)
    }

    /// `submitQuickReply` for a message that arrived on an Agent Channel: the
    /// follow-up turn runs as an external surface, like the channel's first
    /// turn, with the sender's trust.
    @discardableResult
    func submitChannelReply(
        _ backgroundId: UUID, text: String, author: ParticipantRef? = nil, trustedChannelSender: Bool
    ) -> Bool {
        submitReply(
            backgroundId, text: text, author: author, external: true, trustedChannelSender: trustedChannelSender)
    }

    /// Runs `body` (which starts the turn's `Task`) under an external
    /// surface when `external`; otherwise leaves the caller's context as is,
    /// so an in-app reply never narrows an inherited external context.
    /// Trust is narrow-only, as in `resolvedTrustedChannelSender`.
    private static func withReplySurface(external: Bool, trustedChannelSender: Bool, _ body: () -> Void) {
        guard external else { return body() }
        let trusted =
            ChatExecutionContext.isExternalSurface
            ? ChatExecutionContext.isTrustedChannelSender && trustedChannelSender
            : trustedChannelSender
        ChatExecutionContext.$isExternalSurface.withValue(true) {
            ChatExecutionContext.$isTrustedChannelSender.withValue(trusted) {
                body()
            }
        }
    }

    private func submitReply(
        _ backgroundId: UUID, text: String, author: ParticipantRef?, external: Bool, trustedChannelSender: Bool
    ) -> Bool {
        // Inbound shared-agent runs are the remote caller's conversation —
        // read-only on the host, never replyable from here.
        guard let state = backgroundTasks[backgroundId], !state.isSubagentMirror, !state.isInboundRun
        else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        switch state.status {
        case .waitingForInput, .completed:
            break
        case .queued, .running, .failed, .cancelled:
            return false
        }

        // A completed task is already on its terminal-cleanup timer; a
        // follow-up revives the run, so stop dehydration before dispatching.
        cancelAutoFinalize(backgroundId)
        let wasRetained = state.chatSession == nil
        guard let context = state.executionContext ?? hydrateRetainedTask(state),
            let session = state.chatSession
        else { return false }
        if taskObservers[backgroundId] == nil {
            observeChatTask(state, session: session)
        }
        if wasRetained {
            state.status = .running
            state.currentStep = "Preparing follow-up..."
            persistRetainedTabs()
            recomputeSortedToastTasks()
            Self.withReplySurface(external: external, trustedChannelSender: trustedChannelSender) {
                Task { @MainActor in
                    await context.prepare()
                    session.nextSendAuthor = author
                    session.send(trimmed)
                }
            }
            return true
        }
        // Headless conversations follow the agent's current default model
        // on every turn (no-op for window chats); the retained branch above
        // gets the same treatment via `context.prepare()`.
        session.applyAgentDefaultModelForDispatch()
        // `send` clears any clarify pause / stale prompt overlay and starts
        // the next run; the streaming observer transitions the task back to
        // `.running`, so no status write is needed here.
        session.nextSendAuthor = author
        Self.withReplySurface(external: external, trustedChannelSender: trustedChannelSender) {
            session.send(trimmed)
        }
        return true
    }

    /// The task currently streaming for this grouping key, or nil. The
    /// running twin of `replyableTaskId`, used to steer a live turn.
    public func runningTaskId(
        source: SessionSource,
        externalSessionKey: String,
        target: AgentDispatchTarget
    ) -> UUID? {
        backgroundTasks.values.first { state in
            guard state.source == source,
                state.externalSessionKey == externalSessionKey,
                state.target == target,
                case .running = state.status
            else { return false }
            return state.chatSession?.isStreaming == true
        }?.id
    }

    /// Hand a running task a new user message without stopping it. The text
    /// joins the conversation at the loop's next iteration boundary, so the
    /// agent sees it after the current tool call returns. Text that misses
    /// the last boundary stays queued for `takeRemoteSteers`. Returns false
    /// when the task is not streaming, so the caller dispatches normally.
    public func steerTask(_ backgroundId: UUID, text: String) -> Bool {
        // Inbound shared-agent runs belong to the remote caller; the host
        // cannot write into their conversation.
        guard let state = backgroundTasks[backgroundId], !state.isSubagentMirror, !state.isInboundRun,
            let session = state.chatSession, session.isStreaming
        else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        session.remoteSteers.append(trimmed)
        return true
    }

    /// Steers that arrived too late for the run's last iteration boundary.
    /// The caller that queued them sends these as the follow-up turn.
    public func takeRemoteSteers(_ backgroundId: UUID) -> [String] {
        guard let session = backgroundTasks[backgroundId]?.chatSession else { return [] }
        let leftover = session.remoteSteers
        session.remoteSteers = []
        return leftover
    }

    /// Soft-stop a running task by cancelling its current stream.
    ///
    /// When `message` is non-empty, the trimmed content is appended to the
    /// session as a `user`-role turn before the stream is cancelled. The
    /// model picks the message up on the next user turn — i.e. when the
    /// user opens the chat window, when the plugin dispatches a follow-up,
    /// or when the session is otherwise resumed. This is the documented
    /// behavior of `dispatch_interrupt` on the v3 surface.
    ///
    /// Empty / whitespace-only messages just cancel the stream, matching
    /// the original soft-stop semantics. The chat task can always be
    /// resumed by the user opening its window and sending a follow-up.
    public func interruptTask(_ backgroundId: UUID, message: String?) {
        guard let state = backgroundTasks[backgroundId], state.status.isActive else { return }
        // The host cannot inject into a remote caller's conversation; a
        // soft-stop on an inbound run is a plain Stop.
        if state.isInboundRun {
            cancelTask(backgroundId)
            return
        }
        if let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            // Inject as a user-role turn so the next user-driven completion
            // round (which the user or another dispatch will trigger) sees
            // it as part of the conversation history.
            state.chatSession?.appendInterruptMessage(trimmed)
        }
        // Programmatic redirect, not the user's Stop button: the interrupt
        // turn itself is the transcript record, so no cancelled marker.
        state.chatSession?.stop(preservesCancelledMarker: false)
    }

    /// Emit a draft event to the originating plugin.
    func emitDraftEvent(_ state: BackgroundTaskState, draftJSON: String) {
        emitPluginEvent(
            state,
            type: .draft,
            json: PluginHostContext.serializeDraftEvent(draftJSON: draftJSON, taskTitle: state.taskTitle)
        )
    }

    // MARK: - Subagent Mirrors

    /// Register a visibility-only mirror of a live spawned-helper run.
    /// Called by `SubagentBackgroundTaskBridge` when a spawn feed appears in
    /// the registry. Mirrors reuse the ordinary task pipeline (Activity row,
    /// activity feed, power assertion) but are excluded from execution-slot
    /// accounting and relaunch persistence.
    func registerSubagentMirror(_ state: BackgroundTaskState) {
        guard state.isSubagentMirror else { return }
        registerTask(state)
    }

    /// Append an activity row to a mirror and nudge the throttled view
    /// update (mirrors have no `observeChatTask` observers forwarding
    /// their state changes).
    func appendSubagentMirrorActivity(
        _ backgroundId: UUID,
        kind: BackgroundTaskActivityItem.Kind,
        title: String,
        detail: String? = nil
    ) {
        guard let state = backgroundTasks[backgroundId], state.isSubagentMirror else { return }
        state.appendActivity(kind: kind, title: title, detail: detail)
        viewUpdateSubject.send()
    }

    /// Update a mirror's one-line current step (latest feed phase/progress).
    func updateSubagentMirrorStep(_ backgroundId: UUID, step: String) {
        guard let state = backgroundTasks[backgroundId],
            state.isSubagentMirror,
            state.status.isActive
        else { return }
        state.currentStep = step
        viewUpdateSubject.send()
    }

    /// Transition a mirror to its terminal state when the mirrored feed
    /// finishes. No-op once the mirror is already terminal (e.g. the user
    /// cancelled from the Activity section and the run's own failure lands later).
    func finishSubagentMirror(_ backgroundId: UUID, success: Bool, summary: String) {
        guard let state = backgroundTasks[backgroundId],
            state.isSubagentMirror,
            state.status.isActive
        else { return }
        state.status = success ? .completed(summary: summary) : .failed(summary: summary)
        state.currentStep = nil
        state.appendActivity(kind: success ? .success : .error, title: summary)
        scheduleAutoFinalize(backgroundId)
        persistRetainedTabs()
        recomputeSortedToastTasks()
    }

    // MARK: - Inbound Shared-Agent Runs

    /// Register a session-backed task hosting a remote caller's run of a
    /// shared agent. Goes through the ordinary `registerTask` path, so the
    /// run surfaces as a tab of its agent (`taskRegistered`) and is retained
    /// across relaunch once terminal. Driven by `InboundSharedRunBridge`.
    func registerInboundRun(_ state: BackgroundTaskState) {
        guard state.isInboundRun else { return }
        registerTask(state)
    }

    /// Bring a terminal inbound-run task back to `.running` for a follow-up
    /// remote turn on the same conversation (same caller + `session_id`).
    /// Returns the live session to mirror turns into: a window already
    /// showing the conversation lends its instance (so the visible tab keeps
    /// updating), otherwise the retained row is hydrated from disk. nil when
    /// the task isn't an inbound run or its history row is gone.
    func reviveInboundRun(_ backgroundId: UUID) -> ChatSession? {
        guard let state = backgroundTasks[backgroundId], state.isInboundRun else { return nil }
        cancelAutoFinalize(backgroundId)
        if state.chatSession == nil {
            if let shown = ChatWindowManager.shared.session(forSessionId: backgroundId) {
                state.restoreReferences(context: ExecutionContext(adopting: shown))
            } else if hydrateRetainedTask(state) == nil {
                return nil
            }
        }
        guard let session = state.chatSession else { return nil }
        if !state.status.isActive {
            state.status = .running
            state.currentStep = "Starting…"
            state.appendActivity(kind: .info, title: "Follow-up turn")
            persistRetainedTabs()
            recomputeSortedToastTasks()
        }
        viewUpdateSubject.send()
        return session
    }

    /// Update an inbound run's one-line current step (model / tool phase).
    func updateInboundRunStep(_ backgroundId: UUID, step: String) {
        guard let state = backgroundTasks[backgroundId], state.isInboundRun, state.status.isActive
        else { return }
        state.currentStep = step
        viewUpdateSubject.send()
    }

    /// Append an activity row to an inbound run (tool started / finished).
    func appendInboundRunActivity(
        _ backgroundId: UUID,
        kind: BackgroundTaskActivityItem.Kind,
        title: String,
        detail: String? = nil
    ) {
        guard let state = backgroundTasks[backgroundId], state.isInboundRun else { return }
        state.appendActivity(kind: kind, title: title, detail: detail)
        viewUpdateSubject.send()
    }

    /// Transition an inbound run to its terminal state once the host finished
    /// serving it. No-op when already terminal (e.g. the owner pressed Stop
    /// and the run's own "Stopped" lands later). The transcript is saved so
    /// the retained tab / History row carry the final turn.
    func finishInboundRun(_ backgroundId: UUID, success: Bool, summary: String) {
        guard let state = backgroundTasks[backgroundId], state.isInboundRun, state.status.isActive
        else { return }
        state.status = success ? .completed(summary: summary) : .failed(summary: summary)
        state.currentStep = nil
        state.appendActivity(kind: success ? .success : .error, title: summary)
        state.captureContextPreview()
        state.chatSession?.save()
        scheduleAutoFinalize(backgroundId)
        persistRetainedTabs()
        recomputeSortedToastTasks()
    }

    // MARK: - Dispatch

    /// External-surface flag bound around the dispatched run. Widen-only:
    /// a request marked external (non-loopback HTTP dispatch) or a dispatch
    /// issued from an already-external execution context runs external; a
    /// trusted loopback/plugin/schedule request never clears an inherited
    /// external context.
    nonisolated static func resolvedExternalSurface(for request: DispatchRequest) -> Bool {
        request.externalSurface || ChatExecutionContext.isExternalSurface
    }

    /// Trusted-channel-sender flag bound around the dispatched run.
    /// Narrow-only: inside an external context the run inherits that
    /// context's trust and a request cannot add any, so an HTTP or MCP
    /// parent never mints trust for its child. Outside one (the channel
    /// relay, or a queued child starting from the scheduler) the request's
    /// own flag decides. Meaningless without an external surface.
    nonisolated static func resolvedTrustedChannelSender(for request: DispatchRequest) -> Bool {
        guard resolvedExternalSurface(for: request) else { return false }
        if ChatExecutionContext.isExternalSurface {
            return ChatExecutionContext.isTrustedChannelSender
        }
        return request.trustedChannelSender
    }

    /// Binds a run's surface: external-ness and channel-sender trust.
    static func withSurface(
        external: Bool,
        trustedChannelSender: Bool,
        _ body: () async -> Void
    ) async {
        await ChatExecutionContext.$isExternalSurface.withValue(external) {
            await ChatExecutionContext.$isTrustedChannelSender.withValue(external && trustedChannelSender) {
                await body()
            }
        }
    }

    /// An unattended, app-authored trigger (an automation or a self-scheduled
    /// wake-up) fires with no interactive user to answer an approval card.
    /// Marked only when NOT external, so the narrow `.ask` auto-approval it
    /// unlocks can never be reached from a loopback/HTTP/MCP/plugin dispatch.
    nonisolated static func isUnattended(_ request: DispatchRequest, externalSurface: Bool) -> Bool {
        guard !externalSurface else { return false }
        let source = request.runtimeSource
        return request.unattended
            || source == .schedule
            || source == .selfSchedule
            || source == .watcher
    }

    /// Reveal a dispatched run's chat (notification and toast taps); a no-op
    /// for anything that isn't a managed background run.
    public func openTaskWindowIfPresent(_ id: UUID) {
        guard isBackgroundTask(id) else { return }
        openTaskWindow(id)
    }

    /// Dispatch a chat task for background execution. The run is a task on
    /// `request.queueId` (Default when nil) and waits there while the queue
    /// or the agent is at its limit. `admittedTaskId` is set when another
    /// owner already admitted the task (an automation's lane): the run then
    /// starts at once and the owner ends the task.
    /// Binds a hosted run's voice call and Privacy Filter choice for the run;
    /// everything else inherits.
    static func withHostedRunContext(
        _ hosted: DispatchRequest.HostedRunChoices?,
        _ body: () async -> Void
    ) async {
        guard let hosted else { return await body() }
        await ChatExecutionContext.$isVoiceCall.withValue(hosted.voiceCall) {
            await ChatExecutionContext.$voiceCallPrivacy.withValue(hosted.privacy) {
                await body()
            }
        }
    }

    public func dispatchChat(_ request: DispatchRequest, admittedTaskId: UUID? = nil) async -> DispatchHandle? {
        do { try request.generationOverrides?.validate(forWorkspaceAgent: request.workspaceTarget != nil) }
        catch {
            print("[BackgroundTaskManager] Invalid generation controls: \(error.localizedDescription)")
            return nil
        }

        // A teammate's shared workspace agent runs on THEIR Mac: the local
        // built-in-agent guard, per-agent tool grants and DB run logging
        // don't apply, and the run must be refused up front (offline host,
        // lapsed key, unshared) instead of failing mid-stream. Everything
        // after preparation — registration, queueing, observation,
        // completion — is the same funnel every local dispatch uses.
        var workspacePrepared: WorkspaceAgentRunClient.Prepared?
        if let ref = request.workspaceTarget {
            // The relay probe + connect are network calls; HTTP callers never
            // reach here (`/agents` resolves local only), so this is spawn,
            // schedule, watcher or channel.
            do {
                workspacePrepared = try await WorkspaceAgentRunClient.shared.prepare(ref)
            } catch {
                let name = AgentTargetResolver.displayName(for: ref)
                let message = WorkspaceAgentRunClient.message(for: error, agentName: name)
                let reason = (error as? WorkspaceAgentRunError)?.auditReason ?? "error"
                Task {
                    await WorkspaceAuditLog.shared.recordOutboundRunRefused(
                        ref: ref, agentName: name, source: request.source, reason: reason
                    )
                }
                print("[BackgroundTaskManager] Refusing workspace dispatch to \(ref.key): \(message)")
                workspaceDispatchRefusals[ref] = message
                return nil
            }
        } else if request.syncReviewerScope == nil {
            // Background dispatch is an external surface (HTTP / plugins /
            // schedules). Built-in agents (the Default agent) are only
            // reachable from the in-app Chat — refuse to route any non-Chat
            // traffic to them, and refuse to silently default to the built-in
            // agent when an anonymous request comes in. A chat hosted for one
            // of the user's own synced devices (only `SyncHostRunner` sets
            // `syncReviewerScope`) is the in-app Chat on that device.
            if Agent.rejectBuiltInForExternalSurface(
                request.agentId,
                source: "background/dispatchChat"
            ) != nil {
                return nil
            }
        }

        guard isDispatchRequestValid(source: request.source, agentId: request.agentId) else { return nil }

        // KPI: an agent run accepted via background dispatch (HTTP dispatch
        // endpoint, plugin, or schedule).
        FeatureTelemetry.agentRun(source: "dispatch")

        // The reattach lookup below opens the chat-history DB, which needs the
        // storage key. On a cold-start race the launch prewarm may not have
        // landed yet, and `db.open()` would run the keychain read synchronously
        // on the main actor and hang the UI. Warm it off the cooperative
        // executor first so the open hits the in-memory cache. Idempotent.
        try? await StorageKeyManager.shared.prewarmCurrentKeyOffCooperativeExecutor()

        // Opt-in conversation grouping: when `external_session_key` is set
        // and a non-active matching session exists, reattach to it so the
        // new prompt becomes the next turn instead of starting a fresh row.
        let reattach = lookupReattachableSession(for: request)
        if let id = request.continueSessionId, reattach == nil {
            print("[BackgroundTaskManager] Refusing to continue session \(id): not found, busy or not this agent's")
            return nil
        }
        let callingAgentId = workspacePrepared == nil ? nil : Self.remoteCallingAgentId()
        let context: ExecutionContext
        if let existing = reattach {
            // Same folder resolution as a fresh context: an explicit dispatch
            // folder, else the agent's sticky working folder. A workspace
            // (remote teammate) target never gets a local folder.
            let folder = workspacePrepared == nil ? Self.resolveDispatchFolder(for: request) : nil
            context = ExecutionContext(
                reattaching: existing.data,
                reusing: existing.live,
                folderBookmark: folder?.bookmark,
                folderPath: folder?.path,
                workspace: workspacePrepared,
                loadIntent: request.loadIntent,
                delegationBudget: request.delegationContract,
                delegationModel: request.delegationModel,
                delegationWorkspaceMode: request.delegationWorkspaceMode,
                callingAgentId: callingAgentId
            )
        } else if let workspacePrepared {
            context = ExecutionContext(
                id: request.id,
                workspace: workspacePrepared,
                title: request.title,
                source: request.source,
                automationKind: request.automationKind,
                externalSessionKey: request.externalSessionKey,
                loadIntent: request.loadIntent,
                delegationBudget: request.delegationContract,
                callingAgentId: callingAgentId
            )
        } else {
            context = createContext(for: request)
        }
        context.followsAgentModel = request.syncReviewerScope != nil
        if let hosted = request.hostedRun {
            context.pinnedModel = hosted.model
            context.chatSession.pendingRunInstructions = hosted.instructions
            context.chatSession.pendingHostedImageSettings = hosted.image
        }
        // Registered as `.queued` before admission so `awaitCompletion`
        // always finds the task; admission (below) starts it now or leaves
        // it waiting for the scheduler to promote it.
        let state = BackgroundTaskState(
            id: context.id,
            taskTitle: context.title ?? "Chat",
            agentId: context.agentId,
            chatSession: context.chatSession,
            executionContext: context,
            status: .queued,
            currentStep: "Queued",
            source: request.source,
            sourcePluginId: request.sourcePluginId,
            externalSessionKey: request.externalSessionKey,
            showToast: request.showToast,
            target: request.target ?? .local(context.agentId)
        )
        state.automationKind = request.automationKind
        if let workspacePrepared {
            state.workspaceAgentName = workspacePrepared.displayName
            let runKey = context.id.uuidString
            let source = request.source
            Task {
                await WorkspaceAuditLog.shared.recordOutboundRunStarted(
                    ref: workspacePrepared.ref,
                    agentName: workspacePrepared.displayName,
                    runKey: runKey,
                    source: source
                )
            }
        }

        // Plugin-originated dispatches buffer their `.started` event until
        // the trampoline returns, so the plugin's `on_task_event` callback
        // doesn't fire before its `dispatch()` C call has unwound. Hold here
        // (now that we know the real task id, which may differ from
        // `request.id` after a reattach) and let the trampoline release.
        if request.sourcePluginId != nil {
            holdEventsForDispatch(taskId: context.id)
        }
        registerTask(state)
        // A run dispatched from inside a chat turn (delegation, a tool's
        // dispatch) is awaited by that turn; holding it behind the turn's
        // own reservation would stall both. Delegation has its own RAM
        // admission and residency handoff.
        let dispatchedFromTurn = request.isDelegatedRun || ChatExecutionContext.currentSessionSource != nil
        let claim: ResourceClaim? =
            workspacePrepared == nil && !dispatchedFromTurn ? ResourceArbiter.claim(forAgent: context.agentId) : nil
        if admittedTaskId == nil {
            recordTask(for: request, state: state, claim: claim)
        }
        attachScheduling(state, owned: admittedTaskId == nil, taskId: admittedTaskId)
        observeChatTask(state, session: context.chatSession)
        let taskId = admittedTaskId ?? context.id

        // Pre-seed the per-run budget caps from `Agent.settings.limits`
        // (spec §11.3). `tokensIn/Out` and `costUSD` start at 0 and are
        // updated mid-stream by `recordUsage(...)`; the dispatcher
        // cancels the task once either threshold is crossed. Workspace
        // runs bill the host (or its workspace pool), never a local agent's
        // budget.
        if workspacePrepared == nil, let agent = AgentManager.shared.agent(for: context.agentId) {
            state.runTokensLimit = agent.settings.limits.runTokensLimit
            state.runCostUSDLimit = agent.settings.limits.runCostUSDLimit
        }

        // The actual execution start. Runs immediately when a slot is
        // available, or later from `pumpQueue()` when queued. Everything
        // that marks a run as "started" (the `agent_runs` row, the
        // task-local bindings, `context.start`) lives here so a queued
        // request has no execution side effects until promoted.
        // A queued closure runs in pumpQueue's task, not the invoker's task.
        // Capture residency authority now; otherwise a delayed child loses its
        // keep-parent hold/cleanup ownership, or borrows another job's token.
        let residencyContext = DelegationResidencyContext.capture(source: request.source)
        let startWork: @MainActor () async -> Void = { [weak state] in
            guard let state, state.status.isActive else { return }
            // Register the single conversation owner BEFORE the first await.
            // Reopening a tab during picker preparation must attach to it,
            // and another grouped dispatch must see an active reservation.
            await context.prepare()
            guard state.status.isActive else { return }

            // Reconcile revoked plugin grants before appending the current
            // host-validated whitelist. Workspace runs expose no local tools.
            if reattach != nil, workspacePrepared == nil,
                let granted = AgentManager.shared.effectiveEnabledToolNames(for: context.agentId)
            {
                let revoked = await SessionToolStateStore.shared.retainLoadedTools(
                    context.id.uuidString,
                    allowed: Set(granted),
                    among: ToolRegistry.shared.registeredPluginToolNames
                )
                if !revoked.isEmpty {
                    debugLog(
                        "[Dispatch] revoked plugin tools dropped on reattach: \(revoked.sorted().joined(separator: ", "))"
                    )
                }
            }
            if !request.requestedToolNames.isEmpty, workspacePrepared == nil {
                await SessionToolStateStore.shared.appendLoadedTools(
                    context.id.uuidString,
                    names: request.requestedToolNames,
                    fallbackAlwaysLoadedNames: nil
                )
            }
            guard state.status.isActive else { return }

            // Agent DB attribution (spec §1.4 + §8). Only DB-enabled agents
            // bind `currentRunId` (the run's task id) and write a run
            // trace; for every other agent this is a no-op.
            var boundRunId: UUID? = nil
            var boundActor: String = "user"
            if context.workspaceTarget == nil, AgentManager.shared.effectiveDBEnabled(for: context.agentId) {
                boundRunId = taskId
                state.agentRunId = taskId
                boundActor = "agent"
            }
            // Bind the run-id + actor + background-task id for the entire
            // chat task. `chatSession.send` creates an unstructured
            // `Task { @MainActor in ... }` inside `ExecutionContext.start`
            // — unstructured Tasks inherit task locals captured at the
            // moment of creation, so any `db_*` tool call or streaming
            // producer dispatched from the inference loop picks these up
            // without needing per-call wiring. `currentBackgroundId` is
            // the same `BackgroundTaskState.id` we just registered, so
            // streaming layers can call `recordUsage(backgroundId:)` for
            // mid-stream budget enforcement (spec §11.3).
            //
            // `isExternalSurface` is rebound here from request metadata so the
            // externally-denied tool policy holds at the dispatcher layer even if
            // an upstream task-local binding (e.g. the HTTP handler's wrapper)
            // were lost across the dispatch pipeline. External-ness can only be
            // widened, never narrowed: an inherited external context stays
            // external for loopback/plugin/schedule requests too.
            let externalSurface = Self.resolvedExternalSurface(for: request)
            let trustedChannelSender = Self.resolvedTrustedChannelSender(for: request)
            // An unattended, app-authored trigger (recurring schedule, self-
            // scheduled wake-up, or watcher) fires with no interactive user to
            // answer an approval card. Marked only when NOT external, so the
            // narrow `.ask` auto-approval it unlocks can never be reached from a
            // loopback/HTTP/MCP/plugin dispatch.
            let unattended = Self.isUnattended(request, externalSurface: externalSurface)
            await ChatExecutionContext.$currentSessionSource.withValue(request.runtimeSource) {
                await ChatExecutionContext.$isUnattendedDispatch.withValue(unattended) {
                    await Self.withSurface(external: externalSurface, trustedChannelSender: trustedChannelSender) {
                        await ChatExecutionContext.$currentRunId.withValue(boundRunId) {
                            await ChatExecutionContext.$currentRunActor.withValue(boundActor) {
                                await ChatExecutionContext.$currentBackgroundId.withValue(context.id) {
                                    await ChatExecutionContext.$currentTaskId.withValue(taskId) {
                                        await ChatExecutionContext.$currentParticipant.withValue(
                                            request.author ?? ChatExecutionContext.currentParticipant
                                        ) {
                                            await residencyContext.run {
                                                await ChatExecutionContext.$syncReviewerScope.withValue(
                                                    request.syncReviewerScope
                                                ) {
                                                    await Self.withHostedRunContext(request.hostedRun) {
                                                        await ChatExecutionContext.$inferenceSourceOverride.withValue(
                                                            request.inferenceSourceOverride
                                                        ) {
                                                            context.chatSession.nextSendAuthor = request.author
                                                            if let startFailure = await context.start(
                                                                prompt: request.prompt, taskIntent: request.taskIntent,
                                                                generationOverrides: request.generationOverrides)
                                                            {
                                                                // A rejected start never flips isStreaming. Complete this
                                                                // registered task explicitly rather than waiting forever
                                                                // for the ordinary streaming-observed terminal path.
                                                                self.markCompleted(state, success: false, summary: startFailure)
                                                                self.pumpQueue()
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // Stopped from the registration callback, before admission: it
        // never starts, and its slots were never taken.
        guard state.status.isActive else {
            if admittedTaskId == nil {
                scheduler.store.transition(
                    taskId, to: .cancelled, kind: .cancelled, actor: .system("background"), reason: "stopped")
            }
            return DispatchHandle(id: context.id, request: request)
        }
        if admittedTaskId != nil {
            state.status = .running
            state.currentStep = "Running..."
            await startWork()
        } else if admit(state, queueId: request.queueId, claim: claim, startWork: startWork) {
            await startWork()
        }

        let reattachNote = reattach == nil ? "" : " (reattached to session \(context.id))"
        print("[BackgroundTaskManager] Dispatched chat task: \(request.title ?? "untitled")\(reattachNote)")
        // Return the resolved task id (may differ from request.id after a
        // reattach) so callers awaiting completion poll the actual live task.
        return DispatchHandle(id: context.id, request: request)
    }

    /// Returns an existing persisted session for this dispatch when the
    /// request opts into grouping via `external_session_key`. Skips reattach
    /// if a live in-memory task is already driving that session, to avoid
    /// double-stream into the same `ChatSession`.
    func lookupReattachableSession(for request: DispatchRequest) -> (data: ChatSessionData, live: ChatSession?)? {
        if let id = request.continueSessionId {
            return lookupContinuedSession(
                id,
                agentId: request.agentId,
                workspace: request.workspaceTarget,
                hostContinuation: request.taskIntent == .hostContinuation,
                bringsHostText: !request.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
        guard request.reattachSession,
            let key = request.externalSessionKey,
            !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }

        // A workspace run is hosted under the Default agent (like a shared-
        // agent chat tab); the row is disambiguated by its workspace stamp.
        let agentId = request.workspaceTarget != nil ? Agent.defaultId : request.agentId

        let liveDuplicate = backgroundTasks.values.contains { state in
            guard state.status.isActive,
                state.externalSessionKey == key,
                state.source == request.source
            else { return false }
            // For plugin-sourced dispatches also require the same plugin id
            // so two plugins that happen to use the same key don't collide.
            if request.source == .plugin {
                return state.sourcePluginId == request.sourcePluginId
            }
            return true
        }
        if liveDuplicate { return nil }

        let db = ConversationStores.current
        // Open the store so the lookup doesn't no-op on cold start.
        do { try db.open() } catch {
            print("[BackgroundTaskManager] Failed to open chat history db for reattach: \(error)")
            return nil
        }

        // Plugin source has a guaranteed sourcePluginId; HTTP / scheduler /
        // watcher dispatches don't, so fall back to the source-based index.
        let metadata: ChatSessionData?
        if request.source == .plugin, let pluginId = request.sourcePluginId {
            metadata = db.findSession(pluginId: pluginId, externalKey: key, agentId: agentId)
        } else {
            // Automation conversations started before `.automation` was
            // written still live under their trigger-specific source.
            let runtime = request.runtimeSource
            metadata =
                db.findSession(source: request.source, externalKey: key, agentId: agentId)
                ?? (runtime != request.source
                    ? db.findSession(source: runtime, externalKey: key, agentId: agentId) : nil)
        }
        guard let metadata else { return nil }
        if let ref = request.workspaceTarget {
            // Never append a shared-agent turn to a local conversation (or
            // to a different teammate's agent) that happens to share the key.
            guard let stamped = metadata.workspace,
                stamped.agentAddress == ref.agentAddress,
                stamped.workspaceId == ref.workspaceId
            else { return nil }
        } else if metadata.workspace != nil {
            return nil
        }
        // Window ownership remains after a terminal task is dehydrated. Never
        // create a second mutable copy merely because that task is no longer
        // active. Also consult director/shared owners and retained headless runs.
        let live = ChatWindowManager.shared.session(forSessionId: metadata.id)
            ?? LiveChatSessionRegistry.shared.liveSession(for: metadata.id)
            ?? backgroundTasks[metadata.id]?.chatSession
        if let live {
            guard live.isAvailableForDispatchReattachment else { return nil }
        }
        guard backgroundTasks[metadata.id]?.status.isActive != true,
            let data = db.loadSession(id: metadata.id)
        else { return nil }
        return (data, live)
    }

    /// The stored session `id`, when it belongs to `agentId` and nothing else
    /// is running it. Its latest turn must be the one to answer, unless the
    /// run is a `.hostContinuation` that brings its own (host text, a
    /// helper's report, becomes that turn) or picks up after a tool row (a
    /// parked workflow call whose result has landed).
    private func lookupContinuedSession(
        _ id: UUID,
        agentId: UUID?,
        workspace: WorkspaceAgentRef? = nil,
        hostContinuation: Bool = false,
        bringsHostText: Bool = false
    ) -> (data: ChatSessionData, live: ChatSession?)? {
        let db = ConversationStores.current
        do { try db.open() } catch {
            print("[BackgroundTaskManager] Failed to open chat history db to continue \(id): \(error)")
            return nil
        }
        guard backgroundTasks[id]?.status.isActive != true,
            let data = db.loadSession(id: id),
            Self.continues(data, agentId: agentId, workspace: workspace),
            data.turns.last?.role == .user
                || (hostContinuation && (bringsHostText || data.turns.last?.role == .tool))
        else { return nil }
        let live = ChatWindowManager.shared.session(forSessionId: id)
            ?? LiveChatSessionRegistry.shared.liveSession(for: id)
            ?? backgroundTasks[id]?.chatSession
        if let live {
            guard live.isAvailableForDispatchReattachment else { return nil }
            // A live copy outranks the stored one, so it must already have
            // the turn to answer.
            if live.turns.last?.id != data.turns.last?.id {
                guard live.canApplyRemoteChanges else { return nil }
                live.applyRemoteChanges(from: data)
                guard live.turns.last?.id == data.turns.last?.id else { return nil }
            }
        }
        return (data, live)
    }

    /// A local agent's chat continues under that agent; a chat with a
    /// teammate's shared agent continues only toward that same agent.
    static func continues(_ data: ChatSessionData, agentId: UUID?, workspace: WorkspaceAgentRef?) -> Bool {
        guard let workspace else { return data.agentId == agentId && data.workspace == nil }
        guard data.isWorkspaceAgentChat, let stored = data.workspace else { return false }
        return stored.workspaceId == workspace.workspaceId && stored.agentAddress.lowercased() == workspace.agentAddress
    }

    // MARK: - Completion Signaling

    /// Await completion of a background task. Suspends until the task completes, is cancelled, finalized, or times out.
    /// A 30-minute timeout prevents indefinite hangs if a task never reaches a terminal state.
    public func awaitCompletion(_ id: UUID, timeoutSeconds: UInt64 = 1800) async -> DispatchResult {
        await awaitCompletionWithToolFailure(id, timeoutSeconds: timeoutSeconds).result
    }

    func awaitCompletionWithToolFailure(_ id: UUID, timeoutSeconds: UInt64 = 1800) async -> CompletionWithToolFailure {
        if let state = backgroundTasks[id], !state.status.isActive {
            return completionSnapshot(for: id, result: resultFromState(state))
        }
        guard backgroundTasks[id] != nil else {
            return CompletionWithToolFailure(result: .failed("Background task not found"), terminalToolFailure: nil)
        }

        // Start a watchdog that will resume the continuation with a timeout error
        // if the task doesn't complete within the deadline.
        let timeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            completionContinuations.removeValue(forKey: id)?.resume(returning:
                CompletionWithToolFailure(result: .failed("Background task timed out"), terminalToolFailure: nil))
        }

        let result = await withCheckedContinuation { continuation in
            completionContinuations[id] = continuation
        }

        timeoutTask.cancel()
        return result
    }

    #if DEBUG
        func hasCompletionWaiterForTesting(_ id: UUID) -> Bool {
            completionContinuations[id] != nil
        }
    #endif

    // MARK: - Private: Dispatch Helpers

    /// Structural validity of a dispatch request. Capacity is NOT checked
    /// here — a valid request that arrives while the limits are saturated is
    /// accepted and queued rather than rejected.
    private func isDispatchRequestValid(source: SessionSource, agentId: UUID?) -> Bool {
        // Plugin / sandbox callers must supply an agentId. Without one, the
        // per-agent cap would be silently skipped — letting a single
        // sandboxed plugin saturate every slot. The bridge always provides
        // an id post-fix, so a nil here is a programmer error.
        if source == .plugin, agentId == nil {
            print("[BackgroundTaskManager] Refusing plugin dispatch without agentId")
            return false
        }
        return true
    }

    /// Admit waiting runs into free slots (the scheduler skips a run whose
    /// agent is at its cap, so it never blocks other agents' work).
    private func pumpQueue() {
        scheduler.pump()
    }

    // MARK: - Private: Scheduling

    /// The scheduler id of a background task.
    private func schedulerTaskId(_ stateId: UUID) -> UUID {
        schedulerTaskIds[stateId] ?? stateId
    }

    /// The slots a dispatched run holds: its queue and its agent's cap.
    private func limits(for state: BackgroundTaskState) -> [TaskScheduler.Limit] {
        guard !state.target.isWorkspace else { return [] }
        return [.agent(state.agentId)]
    }

    /// Wires a registered run's status to its slots and task record.
    /// Spawned-helper mirrors are visibility-only (the spawn is admitted
    /// inside its parent turn), and inbound shared-agent runs are admitted
    /// by the HTTP surface's inference gate, so neither holds a slot.
    private func attachScheduling(_ state: BackgroundTaskState, owned: Bool, taskId: UUID? = nil) {
        guard !state.isSubagentMirror, !state.isInboundRun else { return }
        if let taskId, taskId != state.id { schedulerTaskIds[state.id] = taskId }
        if owned { ownedTaskRecords.insert(state.id) } else { ownedTaskRecords.remove(state.id) }
        state.onStatusChange = { [weak self, weak state] old, new in
            guard let self, let state else { return }
            self.schedulingStatusChanged(state, from: old, to: new)
        }
        if state.status.consumesExecutionSlot {
            occupySlots(state)
        }
    }

    /// Forced and idempotent: a run admitted by the scheduler already holds
    /// its slots; a run that turned `.running` on its own takes them.
    private func occupySlots(_ state: BackgroundTaskState) {
        let id = schedulerTaskId(state.id)
        let queueId = scheduler.store.task(id: id)?.queueId ?? TaskQueue.defaultID
        let queueLimit = TaskScheduler.Limit(
            key: TaskScheduler.Limit.queue(queueId), capacity: scheduler.store.policy(for: queueId).maxConcurrent)
        scheduler.occupy(id, queueId: queueId, limits: [queueLimit] + limits(for: state))
    }

    /// Slots follow status: a run that starts holds them, a run waiting on
    /// the user gives them back (it is never demoted to the queue), and a
    /// finished run frees them.
    private func schedulingStatusChanged(
        _ state: BackgroundTaskState, from old: BackgroundTaskStatus, to new: BackgroundTaskStatus
    ) {
        let id = schedulerTaskId(state.id)
        let store = scheduler.store
        let owned = ownedTaskRecords.contains(state.id)
        switch new {
        case .running:
            if old == .waitingForInput {
                scheduler.resume(id)
                store.transition(id, to: .running, kind: .resumed, actor: .system("background")) {
                    if owned { $0.lease = TaskLease(owner: "background") }
                }
            } else {
                occupySlots(state)
                guard owned else { return }
                store.transition(id, to: .running, kind: .started, actor: .system("background")) {
                    $0.sessionId = state.id
                    $0.lease = TaskLease(owner: "background")
                }
            }
        case .waitingForInput:
            scheduler.suspend(id)
            store.transition(
                id, to: .waitingUser, kind: .waitingUser, actor: .system("background"),
                data: Self.waitingData(taskId: id, sessionId: state.chatSession?.sessionId ?? state.id))
        case .queued:
            break
        case .completed, .failed, .cancelled:
            guard owned else {
                // The owner (an automation) ends the record and its lane.
                scheduler.suspend(id)
                return
            }
            scheduler.finish(id)
            let finalState = TaskState(new)
            let summary: String? = {
                switch new {
                case .completed(let s), .failed(let s): return s
                default: return state.budgetExhaustedReason.map { "Budget exhausted: \($0)" }
                }
            }()
            let tokensIn = state.tokensIn
            let tokensOut = state.tokensOut
            let cost = state.costUSD
            store.transition(
                id, to: finalState, kind: finalState == .cancelled ? .cancelled : .finished,
                actor: .system("background"), reason: finalState == .failed ? summary : nil
            ) { task in
                task.lastError = finalState == .failed ? summary : nil
                task.result = TaskResult(
                    summary: summary, producedIds: [task.sessionId?.uuidString].compactMap { $0 },
                    tokensIn: tokensIn > 0 ? tokensIn : nil, tokensOut: tokensOut > 0 ? tokensOut : nil,
                    costUSD: cost > 0 ? cost : nil)
            }
        }
    }

    /// Renews a running task's lease from the run's own progress (token
    /// usage, tool calls, status), at most once per heartbeat interval. A
    /// run that stops producing anything goes Stale.
    private func renewLease(_ stateId: UUID) {
        guard let state = backgroundTasks[stateId], !state.isSubagentMirror, !state.isInboundRun else { return }
        let now = Date()
        let id = schedulerTaskId(stateId)
        guard let task = scheduler.store.task(id: id), task.state == .running else { return }
        let stepChanged = state.currentStep != nil && state.currentStep != task.progressNote
        if !stepChanged, let last = leaseRenewedAt[stateId], now.timeIntervalSince(last) < TaskLease.heartbeatInterval {
            return
        }
        leaseRenewedAt[stateId] = now
        scheduler.store.heartbeat(id, owner: "background", note: state.currentStep)
    }

    /// Frees a run's slots when it leaves management without a terminal
    /// status change (finalized while still active).
    private func detachScheduling(_ state: BackgroundTaskState) {
        state.onStatusChange = nil
        leaseRenewedAt.removeValue(forKey: state.id)
        let id = schedulerTaskId(state.id)
        if ownedTaskRecords.remove(state.id) != nil {
            scheduler.finish(id)
            if scheduler.store.task(id: id)?.state.isTerminal == false {
                scheduler.store.transition(id, to: .cancelled, kind: .cancelled, actor: .system("background"))
            }
        } else {
            scheduler.suspend(id)
        }
        schedulerTaskIds.removeValue(forKey: state.id)
    }

    /// Submits an owned run. Returns true when it starts now (the caller
    /// runs `startWork` inline); false when it waits (the scheduler starts
    /// it later) or was refused (the run is marked failed).
    private func admit(
        _ state: BackgroundTaskState, queueId: UUID?, claim: ResourceClaim?,
        startWork: @escaping @MainActor () async -> Void
    ) -> Bool {
        let queue = scheduler.store.resolvedQueue(queueId)
        let admission = scheduler.submit(
            TaskScheduler.Submission(
                id: state.id,
                queueId: queue.id,
                limits: limits(for: state),
                claim: claim,
                onStart: { [weak self, weak state] in
                    guard let self, let state, state.status == .queued else { return }
                    state.status = .running
                    state.currentStep = "Running..."
                    state.appendActivity(kind: .info, title: "Started")
                    self.recomputeSortedToastTasks()
                    print("[BackgroundTaskManager] Promoted queued task \(state.id)")
                    Task { @MainActor in await startWork() }
                },
                onDrop: { [weak self, weak state] reason in
                    guard let self, let state else { return }
                    self.refuse(state, reason: reason)
                }
            ))
        switch admission {
        case .started:
            state.status = .running
            state.currentStep = "Running..."
            return true
        case .queued:
            state.status = .queued
            state.currentStep = "Queued"
            let waitingOn = scheduler.waitReason(state.id) == "foreground_active" ? " for the chat to finish" : ""
            state.appendActivity(kind: .info, title: "Queued — waiting\(waitingOn) for a free slot")
            print("[BackgroundTaskManager] Queued chat task \(state.id) on \(queue.slug)")
            return false
        case .rejected(let reason):
            refuse(state, reason: reason)
            return false
        }
    }

    /// A run the queue would not take (full, dropped by overflow).
    private func refuse(_ state: BackgroundTaskState, reason: String) {
        let summary = reason == "queue_full" ? "The queue is full" : "Dropped from the queue (\(reason))"
        scheduler.store.update(state.id) { $0.reason = reason }
        state.status = .failed(summary: summary)
        state.currentStep = nil
        resumeCompletion(for: state.id, result: .failed(summary))
        scheduleAutoFinalize(state.id)
        recomputeSortedToastTasks()
    }

    /// Records the task an owned dispatch is.
    private func recordTask(for request: DispatchRequest, state: BackgroundTaskState, claim: ResourceClaim?) {
        let parent = ChatExecutionContext.currentTaskId.flatMap { scheduler.store.task(id: $0) }
        let createdBy: TaskActor
        if let pluginId = request.sourcePluginId {
            createdBy = .system("plugin:\(pluginId)")
        } else if let parentAgent = parent?.agentId {
            createdBy = .agent(parentAgent)
        } else {
            createdBy = .user
        }
        var task = OsaurusTask(
            id: state.id,
            title: state.taskTitle,
            rootId: parent?.rootId,
            parentId: parent?.id,
            depth: parent.map { $0.depth + 1 } ?? 0,
            queueId: scheduler.store.resolvedQueue(request.queueId).id,
            subscriptionId: request.subscriptionId,
            origin: request.taskOrigin ?? TaskOrigin(source: request.source),
            createdBy: createdBy,
            work: .agentTurn(
                AgentTurnWork(
                    agentId: request.workspaceTarget == nil ? state.agentId : nil,
                    targetKey: request.workspaceTarget?.key,
                    source: request.source,
                    externalSessionKey: request.externalSessionKey)),
            orderingKey: request.externalSessionKey,
            claim: claim)
        task.sessionId = state.id
        task.originSessionId = OsaurusTask.originSessionId(
            parent: parent, interactive: ChatExecutionContext.interactiveSessionId)
        task.transition(to: .queued)
        scheduler.store.record(
            task,
            event: TaskEvent(
                taskId: state.id, kind: .enqueued, actor: createdBy, data: ["source": request.source.rawValue]))
        if let parent {
            scheduler.store.journal(parent.id, .childSpawned, actor: createdBy, data: ["task_id": state.id.uuidString])
        }
    }

    /// Register a new task state and log an initial activity entry.
    private func registerTask(_ state: BackgroundTaskState) {
        // A grouped dispatch reuses the task id, but not the previous run's
        // completion observation or terminal cleanup timer. An initial false
        // streaming publication must not complete the new run prematurely.
        cancelAutoFinalize(state.id)
        taskObservers.removeValue(forKey: state.id)?.forEach { $0.cancel() }
        streamingObserved.remove(state.id)
        backgroundTasks[state.id] = state
        persistRetainedTabs()
        recomputeSortedToastTasks()
        state.appendActivity(kind: .info, title: "Running in background")
        emitPluginEvent(state, type: .started, json: PluginHostContext.serializeStartedEvent(state: state))
        if Self.isTabWorthy(state), state.chatSession != nil {
            taskRegistered.send(state)
        }
    }

    /// Whether a task belongs in a chat window's tab strip: user-visible and
    /// not a mirror (mirrors have no chat of their own).
    private static func isTabWorthy(_ state: BackgroundTaskState) -> Bool {
        state.showToast && !state.isSubagentMirror
    }

    /// Every registered run a freshly opened chat window should surface as a
    /// tab: live runs (any status) and terminal runs retained across
    /// relaunch. Mirrors and headless (`showToast == false`) runs excluded.
    public func tasksForTabs() -> [BackgroundTaskState] {
        backgroundTasks.values
            .filter(Self.isTabWorthy)
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// The registry task whose run `session` displays, if any: the live
    /// instance itself, or — for a hibernated / retained stand-in — the task
    /// whose id is the session's persisted id (dispatch task id == session
    /// id by construction). Mirrors never own a session.
    func task(owning session: ChatSession) -> BackgroundTaskState? {
        if let live = backgroundTasks.values.first(where: { $0.chatSession === session }) {
            return live
        }
        guard let sessionId = session.sessionId, let byId = backgroundTasks[sessionId],
            !byId.isSubagentMirror
        else { return nil }
        return byId
    }

    /// Rebuild the live execution context of a retained (dehydrated)
    /// terminal task so a window can show its transcript again. Returns the
    /// existing context for live tasks; nil for mirrors or when the chat
    /// history row is gone.
    public func executionContextForReveal(_ taskId: UUID) -> ExecutionContext? {
        guard let state = backgroundTasks[taskId], !state.isSubagentMirror else { return nil }
        return state.executionContext ?? hydrateRetainedTask(state)
    }

    #if DEBUG
        /// Test-only: a fully isolated manager instance. Scheduler tests —
        /// especially ones exercising `cancelAllTasks` (app shutdown) —
        /// must not run against `.shared`, where they would cancel tasks
        /// registered by other concurrently-running suites.
        /// Each test manager gets its own scheduler and in-memory task store,
        /// so saturating its queue never holds another suite's work.
        static func isolatedScheduler() -> TaskScheduler {
            TaskScheduler(store: TaskStore(database: nil), reservations: ForegroundReservationCenter())
        }

        static func makeForTesting() -> BackgroundTaskManager {
            BackgroundTaskManager(
                persistsRetainedTabs: false,
                powerManager: nil,
                scheduler: isolatedScheduler()
            )
        }

        static func makeForTesting(powerManager: AgentRunPowerManager) -> BackgroundTaskManager {
            BackgroundTaskManager(
                persistsRetainedTabs: false,
                powerManager: powerManager,
                scheduler: isolatedScheduler()
            )
        }

        static func makeForTestingRetaining(defaults: UserDefaults) -> BackgroundTaskManager {
            BackgroundTaskManager(
                persistsRetainedTabs: true,
                retainedTabsDefaults: defaults,
                powerManager: nil,
                scheduler: isolatedScheduler()
            )
        }

        /// Test-only: insert a pre-built `BackgroundTaskState` directly so
        /// regression tests can exercise `observeChatTask` without spinning up
        /// a real `ExecutionContext` + MLX-backed engine. A running state
        /// holds its slots like any dispatched run.
        func registerTaskForTesting(_ state: BackgroundTaskState) {
            backgroundTasks[state.id] = state
            attachScheduling(state, owned: true)
            recomputeSortedToastTasks()
        }

        /// Test-only: register through the production `registerTask` path
        /// (initial activity entry + `taskRegistered` signal), for tests
        /// that pin what chat windows get told about.
        func registerTaskThroughProductionPathForTesting(_ state: BackgroundTaskState) {
            registerTask(state)
        }

        /// Test-only: register a task through the same admission gate
        /// `dispatchChat` uses — it starts immediately when capacity is
        /// available, or lands in the FIFO queue with its start deferred
        /// until `pumpQueue()` promotes it. Lets scheduler tests exercise
        /// queueing, promotion order, and cancellation without a real
        /// dispatch pipeline.
        func admitTaskForTesting(
            _ state: BackgroundTaskState,
            start: @escaping @MainActor () async -> Void
        ) {
            state.status = .queued
            state.currentStep = "Queued"
            backgroundTasks[state.id] = state
            attachScheduling(state, owned: true)
            recomputeSortedToastTasks()
            if admit(state, queueId: nil, claim: nil, startWork: start) {
                Task { @MainActor in await start() }
            }
        }

        /// Test-only: record the task an owned dispatch is, as `dispatchChat`
        /// does before admission.
        func recordTaskForTesting(_ request: DispatchRequest, state: BackgroundTaskState) {
            recordTask(for: request, state: state, claim: nil)
        }

        func taskRecordForTesting(_ id: UUID) -> OsaurusTask? {
            scheduler.store.task(id: schedulerTaskId(id))
        }

        /// Test-only: run a queue promotion pass.
        func pumpQueueForTesting() {
            pumpQueue()
        }

        /// Test-only: whether a dispatch for `agentId` would be admitted
        /// right now (Default queue + per-agent slot limits).
        func hasExecutionCapacityForTesting(agentId: UUID?) -> Bool {
            let queueKey = TaskScheduler.Limit.queue(TaskQueue.defaultID)
            let queueCap = scheduler.store.policy(for: TaskQueue.defaultID).maxConcurrent
            guard scheduler.runningCount(key: queueKey) < queueCap else { return false }
            guard let agentId else { return true }
            return scheduler.runningCount(key: TaskScheduler.Limit.agent(agentId).key) < TaskScheduler.maxTasksPerAgent
        }

        /// Test-only: set the Default queue's concurrency limit.
        func setDefaultQueueMaxConcurrentForTesting(_ value: Int) {
            var queue = scheduler.store.defaultQueue
            queue.policy.maxConcurrent = TaskQueuePolicy.clampConcurrent(value)
            scheduler.store.updateQueue(queue)
        }

        /// Test-only: whether terminal cleanup is pending. Visible tasks
        /// dehydrate into durable tabs; headless tasks finalize completely.
        func hasPendingAutoFinalizeForTesting(_ id: UUID) -> Bool {
            autoFinalizeTasks[id] != nil
        }

        /// Test-only: run the terminal resource-release path immediately
        /// instead of sleeping for the production cleanup delay.
        func dehydrateTaskForTesting(_ id: UUID) {
            dehydrateTerminalTask(id)
        }

        func isTaskDehydratedForTesting(_ id: UUID) -> Bool {
            guard let state = backgroundTasks[id] else { return false }
            return state.chatSession == nil && state.executionContext == nil
        }

        /// Exposes the REAL `createContext` conversion (DispatchRequest →
        /// ExecutionContext, including the delegation-contract mapping) so
        /// the full-chain regression can execute the production path
        /// instead of re-deriving it.
        func makeContextForTesting(_ request: DispatchRequest) -> ExecutionContext {
            createContext(for: request)
        }
    #endif

    private func createContext(for request: DispatchRequest) -> ExecutionContext {
        // `dispatchChat` rejects requests with `agentId == nil || ==
        // Agent.defaultId` before reaching here (see the
        // `rejectBuiltInForExternalSurface` guard at the top of
        // `dispatchChat`). The Sync hosted runs it lets through always
        // continue a stored session, so they never get here. The historical `?? Agent.defaultId` fallback
        // would silently route anonymous traffic to the built-in Default
        // agent — we keep the precondition explicit instead of restoring
        // the fallback.
        precondition(
            request.agentId != nil && request.agentId != Agent.defaultId,
            "BackgroundTaskManager.createContext invoked with nil or default agentId; dispatchChat should have rejected the request."
        )
        let folder = Self.resolveDispatchFolder(for: request)
        return ExecutionContext(
            id: request.id,
            agentId: request.agentId!,
            title: request.title,
            folderBookmark: folder?.bookmark,
            folderPath: folder?.path,
            source: request.source,
            automationKind: request.automationKind,
            sourcePluginId: request.sourcePluginId,
            externalSessionKey: request.externalSessionKey,
            loadIntent: request.loadIntent,
            delegationBudget: request.delegationContract,
            delegationModel: request.delegationModel,
            delegationWorkspaceMode: request.delegationWorkspaceMode
        )
    }

    /// Who a task is waiting on, for its `waiting_user` event: the newest
    /// blocking request on it, who asked, and what it is about. Names only.
    static func waitingData(
        taskId: UUID, sessionId: UUID, center: AttentionCenter = .shared
    ) -> [String: String] {
        guard
            let item = center.pending.last(where: {
                $0.kind.isBlocking && ($0.taskId == taskId || $0.sessionId == sessionId)
            })
        else { return [:] }
        var data = ["attention_id": item.id.uuidString, "attention_kind": item.kind.rawValue]
        if let tool = item.toolName { data["tool"] = tool }
        if let requester = item.requester { data["who"] = ParticipantFormatter.short(requester) }
        data["asked"] = item.kind == .ownerApproval ? "agent_owner" : "owner"
        return data
    }

    /// The agent sending a run to a teammate's agent: the one whose tool call
    /// is dispatching, when it has its own key to sign `osaurus_caller` with.
    static func remoteCallingAgentId() -> UUID? {
        guard let id = ChatExecutionContext.currentAgentId,
            let agent = AgentManager.shared.agent(for: id),
            !agent.isBuiltIn, agent.agentAddress?.isEmpty == false, agent.agentKeyPath != nil
        else { return nil }
        return id
    }

    /// The folder a local dispatch runs in: the request's own folder when it
    /// names one (a Watcher's watched folder, a Schedule's folder, a plugin's
    /// `folder_bookmark`), otherwise the target agent's sticky working folder
    /// (`Agent.workingFolderBookmark`) so schedules and watchers created
    /// without a folder, self-schedules, delegation, channel relays, and
    /// `/agents/{id}/dispatch` all work where the agent's chats do. Nil when
    /// neither is set — the run then uses the agent's sandbox/none mode as
    /// before. Internal so the fallback contract is unit-testable.
    static func resolveDispatchFolder(
        for request: DispatchRequest
    ) -> (bookmark: Data?, path: String?)? {
        if request.folderBookmark != nil || request.folderPath?.isEmpty == false {
            return (request.folderBookmark, request.folderPath)
        }
        guard let agentId = request.agentId else { return nil }
        return AgentManager.shared.workingFolder(for: agentId)
    }

    // MARK: - Private: Completion Helpers

    private func resultFromState(_ state: BackgroundTaskState) -> DispatchResult {
        switch state.status {
        case .completed:
            return .completed(sessionId: state.executionContext?.chatSession.sessionId)
        case .failed(let summary):
            return .failed(summary)
        case .cancelled:
            return .cancelled
        default:
            return .failed("Task ended unexpectedly")
        }
    }

    private func completionSnapshot(for id: UUID, result: DispatchResult) -> CompletionWithToolFailure {
        var failure: DelegatedToolFailure?
        if case .failed = result,
            let session = backgroundTasks[id]?.executionContext?.chatSession,
            session.sessionId == id
        {
            failure = session.delegatedToolFailure.current
        }
        return CompletionWithToolFailure(result: result, terminalToolFailure: failure)
    }

    private func resumeCompletion(for id: UUID, result: DispatchResult) {
        let snapshot = completionSnapshot(for: id, result: result)
        completionContinuations.removeValue(forKey: id)?.resume(returning: snapshot)
    }

    /// Mark a task as completed and signal callers.
    /// The toast persists until the user views it or dismisses manually.
    private func markCompleted(_ state: BackgroundTaskState, success: Bool, summary: String) {
        state.status = success ? .completed(summary: summary) : .failed(summary: summary)
        state.currentStep = nil
        state.captureContextPreview()
        state.executionContext?.chatSession.save()
        if let ref = state.target.workspaceRef {
            let name = state.workspaceAgentName
            let runKey = state.id.uuidString
            let source = state.source
            // A billing/membership verdict from the host's router means our
            // side of the relationship changed (left the workspace, agent
            // unshared, pool dry); refresh so the roster and spawn pool
            // reflect it before the next dispatch.
            if !success, ChatErrorMessages.isStaleWorkspaceBillingError(summary) {
                WorkspacesService.scheduleBillingReconciliation()
                Task { await WorkspaceRosterStore.shared.refresh(reason: .manual) }
            }
            Task {
                await WorkspaceAuditLog.shared.recordOutboundRunFinished(
                    ref: ref, agentName: name, runKey: runKey, source: source,
                    success: success, summary: summary
                )
            }
        }
        // Persist the per-run JSON trace for DB-enabled agents BEFORE we
        // null out `agentRunId` so subsequent retries/observers can't
        // accidentally write it twice (spec §1.8).
        if let runId = state.agentRunId {
            Self.writeRunTrace(
                runId: runId,
                state: state,
                status: success ? .success : .error,
                endedAt: Date(),
                errorMessage: success ? nil : summary
            )
            state.agentRunId = nil
        }
        resumeCompletion(for: state.id, result: resultFromState(state))

        let eventType: TaskEventType = success ? .completed : .failed
        let outputText = state.chatSession?.turns.last?.content
        let json = PluginHostContext.serializeCompletedEvent(
            success: success,
            summary: summary,
            sessionId: state.executionContext?.id,
            taskTitle: state.taskTitle,
            outputText: outputText
        )
        emitPluginEvent(state, type: eventType, json: json)
        releaseResidencyAndRearmChatWarmup(after: state)
        // Schedule terminal cleanup. Toast-visible sessions become lightweight
        // durable tabs (observers and live session released); truly headless
        // runs finalize completely. Both paths prevent stale observers from
        // colliding with a later external-session reattach.
        scheduleAutoFinalize(state.id)
        persistRetainedTabs()
        recomputeSortedToastTasks()
        pumpQueue()
    }

    /// A dispatched run that reached a terminal state no longer needs its
    /// model, but nothing released it: the run's generations carry a
    /// non-chat request source, so the chat-close acceleration skips the
    /// model by design and it sat resident until the full idle policy
    /// expired — while every speculative chat warm-up refused to displace
    /// it ("a different model is resident"). Release the finished run's
    /// residency claim, then re-arm warm-up on the active chat window.
    ///
    /// Eviction protections all stay in place: the runtime releases only a
    /// resident owned by this task's source class, keeps anything an open
    /// window or still-active task references (this task itself is already
    /// terminal, so it no longer pins its model), re-checks wants and leases
    /// at fire time, and the re-armed warm-up still loads with background
    /// intent — it fills the freed slot and can never evict.
    private func releaseResidencyAndRearmChatWarmup(after state: BackgroundTaskState) {
        let taskSource = state.runtimeSource.inferenceSource
        let modelName = state.chatSession?.selectedModel
        Task { @MainActor in
            // The terminal transition can observably fire before the run's
            // engine teardown releases its model lease and schedules the
            // idle decision the acceleration below shortens. Give that
            // teardown a beat; if it still hasn't settled, the guards
            // no-op the release and the model simply follows the full idle
            // policy (the freed-slot rewarm covers the chat either way).
            try? await Task.sleep(for: .milliseconds(300))
            // Detached chat runs also release after completion, once their
            // window has closed. The runtime still checks source ownership,
            // open windows, other active tasks and generation leases.
            if let modelName, !modelName.isEmpty {
                await ModelRuntime.shared.accelerateIdleUnloadAfterBackgroundTaskCompleted(
                    modelName: modelName,
                    taskSource: taskSource,
                    keeping: ChatWindowManager.shared.activeLocalModelNames(),
                    isModelStillWanted: { name in
                        await MainActor.run {
                            ChatWindowManager.shared.activeLocalModelNames().contains(name)
                        }
                    }
                )
            }
            // Re-arm regardless of source (a detached chat-owned run blocks
            // other windows' warm-ups the same way while it streams). The
            // same-model window coalesces onto the still-resident model; a
            // different-model window warms once the release lands — the
            // freed-slot path in ChatWarmupController covers the case where
            // this re-arm still races the unload.
            ChatWindowManager.shared.rearmChatWarmupAfterBackgroundWork()
        }
    }

    // MARK: - Private: Run-Trace Persistence

    /// Capture the terminal state of a chat task as a `RunTrace` and
    /// write it to disk under `~/.osaurus/agents/<id>/runs/<run_id>.json`
    /// (spec §1.8). Static + MainActor so the call site doesn't need
    /// to hop actors; the actual file write is synchronous but
    /// best-effort — failures are logged and swallowed.
    private static func writeRunTrace(
        runId: UUID,
        state: BackgroundTaskState,
        status: AgentRunStatus,
        endedAt: Date,
        errorMessage: String?
    ) {
        let turns: [RunTrace.Turn] = (state.chatSession?.turns ?? []).map { turn in
            let callSnapshots: [RunTrace.ToolCallSnapshot]? = turn.toolCalls.flatMap {
                $0.isEmpty
                    ? nil
                    : $0.map {
                        RunTrace.ToolCallSnapshot(
                            id: $0.id,
                            name: $0.function.name,
                            arguments: $0.function.arguments
                        )
                    }
            }
            return RunTrace.Turn(
                id: turn.id,
                role: turn.role.rawValue,
                content: turn.content,
                thinking: turn.thinkingIsEmpty ? nil : turn.thinking,
                toolCalls: callSnapshots,
                toolCallId: turn.toolCallId,
                toolResults: turn.toolResults.isEmpty ? nil : turn.toolResults
            )
        }
        let trace = RunTrace(
            runId: runId,
            agentId: state.agentId,
            sessionId: state.id.uuidString,
            triggerSource: state.runtimeSource.rawValue,
            status: status.rawValue,
            startedAt: state.createdAt,
            endedAt: endedAt,
            tokensIn: state.tokensIn > 0 ? state.tokensIn : nil,
            tokensOut: state.tokensOut > 0 ? state.tokensOut : nil,
            costUSD: state.costUSD > 0 ? state.costUSD : nil,
            errorMessage: errorMessage,
            turns: turns
        )
        RunTraceWriter.write(trace)
    }

    // MARK: - Private: Plugin Event Emission

    /// Emit a unified task lifecycle event to the originating plugin.
    /// If the task's dispatch() call hasn't returned yet, the event is
    /// buffered and will be flushed by `releaseEventsForDispatch`.
    private func emitPluginEvent(_ state: BackgroundTaskState, type: TaskEventType, json: String) {
        guard let pluginId = state.sourcePluginId else { return }

        if dispatchHoldTasks.contains(state.id) {
            heldTaskEvents[state.id, default: []].append((type: type, json: json))
            return
        }

        if let loaded = PluginManager.shared.loadedPlugin(for: pluginId),
            loaded.plugin.hasTaskEventHandler
        {
            loaded.plugin.notifyTaskEvent(
                taskId: state.id.uuidString,
                eventType: type,
                eventJSON: json,
                agentId: state.agentId
            )
        }
    }

    // MARK: - Dispatch Event Gating

    /// Begin holding task events for a dispatch in flight. Call on the main
    /// actor *before* `dispatchChat` so the hold is in place before
    /// `registerTask` emits the `.started` event.
    func holdEventsForDispatch(taskId: UUID) {
        dispatchHoldTasks.insert(taskId)
    }

    /// Release held events after the dispatch() C call has returned to the
    /// plugin. Flushes all buffered events in order via `emitPluginEvent`.
    func releaseEventsForDispatch(taskId: UUID) {
        dispatchHoldTasks.remove(taskId)
        if let events = heldTaskEvents.removeValue(forKey: taskId),
            let state = backgroundTasks[taskId]
        {
            for event in events {
                emitPluginEvent(state, type: event.type, json: event.json)
            }
        }
    }

    // MARK: - Private: Retained Activity Tabs

    private func restoreRetainedTabs() {
        guard persistsRetainedTabs,
            let data = retainedTabsDefaults.data(forKey: Self.retainedTabsDefaultsKey),
            let records = try? JSONDecoder().decode([RetainedActivityTabRecord].self, from: data)
        else { return }

        for record in records {
            let state = BackgroundTaskState(
                retainedId: record.id,
                taskTitle: record.title,
                agentId: record.agentId,
                status: record.status,
                createdAt: record.createdAt,
                source: record.source,
                sourcePluginId: record.sourcePluginId,
                externalSessionKey: record.externalSessionKey,
                contextPreview: record.contextPreview
            )
            state.isInboundRun = record.isInboundRun ?? false
            state.automationKind = record.automationKind
            backgroundTasks[record.id] = state
        }
        recomputeSortedToastTasks()
    }

    /// The existing quit fan-out drains queued tab snapshots before hard exit.
    /// This does not synchronize cfprefsd's disk cache or extend the quit budget.
    nonisolated func flushRetainedTabWrites(timeout: TimeInterval = 2.5) -> Bool {
        retainedTabsWriter.flush(timeout: timeout)
    }

    private func persistRetainedTabs() {
        guard persistsRetainedTabs else { return }
        let records =
            backgroundTasks.values
            // Mirrors have no persisted session to rehydrate — a retained
            // mirror tab would be a dead row after relaunch.
            .filter { $0.showToast && $0.status.isTerminal && !$0.isSubagentMirror }
            .compactMap(RetainedActivityTabRecord.init(state:))
            .sorted { $0.createdAt < $1.createdAt }
        guard !records.isEmpty else {
            retainedTabsWriter.enqueue(nil)
            return
        }
        if let data = try? JSONEncoder().encode(records) {
            retainedTabsWriter.enqueue(data)
        }
    }

    /// Rebuild a live execution context from the canonical chat-history row.
    /// Called only after an explicit reply/open action on a dehydrated tab.
    private func hydrateRetainedTask(_ state: BackgroundTaskState) -> ExecutionContext? {
        if let context = state.executionContext { return context }
        // A window tab (or a shared director/registry owner) may still hold
        // the live instance of this conversation after terminal cleanup
        // dropped the registry's reference. Reuse that exact object: hydrating
        // a second copy from disk would route follow-up turns (e.g. the next
        // channel message) into an instance the visible tab never observes,
        // and let tab-close save the stale transcript over them.
        if let shown = ChatWindowManager.shared.session(forSessionId: state.id)
            ?? LiveChatSessionRegistry.shared.liveSession(for: state.id),
            !shown.isHydratingTranscript
        {
            let context = ExecutionContext(adopting: shown)
            state.restoreReferences(context: context)
            return context
        }
        guard var sessionData = ChatSessionStore.load(id: state.id) else { return nil }
        // The retained record is the user's latest explicit rename. If a
        // storage-key transition deferred the original DB rename, reconcile
        // it before hydration so opening/replying cannot resurrect an old
        // sidebar title.
        if sessionData.title != state.taskTitle {
            sessionData.title = state.taskTitle
            // Title-only reconciliation: a targeted async update instead of a
            // full synchronous saveSession (encode + transaction of the whole
            // transcript on the calling thread).
            ChatSessionStore.renameTitleAsync(id: state.id, title: state.taskTitle)
        }
        let context = ExecutionContext(reattaching: sessionData)
        state.restoreReferences(context: context)
        state.taskTitle = sessionData.title
        return context
    }

    /// Release the expensive live session and Combine observers while leaving
    /// a lightweight, persisted terminal tab in the Activity section.
    private func dehydrateTerminalTask(_ taskId: UUID) {
        guard let state = backgroundTasks[taskId], state.status.isTerminal else { return }
        state.captureContextPreview()
        cancelAutoFinalize(taskId)
        taskObservers[taskId]?.forEach { $0.cancel() }
        taskObservers.removeValue(forKey: taskId)
        chatTurnCounts.removeValue(forKey: taskId)
        streamingObserved.remove(taskId)
        taskIdByWindow = taskIdByWindow.filter { $0.value != taskId }
        state.releaseReferences()
        persistRetainedTabs()
        recomputeSortedToastTasks()
        objectWillChange.send()
    }

    // MARK: - Private: Terminal Cleanup

    /// After 15 seconds, release live resources for a terminal task. Visible
    /// Activity tabs remain as durable lightweight records until the user closes
    /// them; headless tasks still finalize completely.
    private func scheduleAutoFinalize(_ taskId: UUID) {
        cancelAutoFinalize(taskId)
        autoFinalizeTasks[taskId] = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled else { return }
            guard let state = backgroundTasks[taskId], !state.status.isActive else { return }
            guard !dispatchHoldTasks.contains(taskId) else { return }
            if state.showToast {
                dehydrateTerminalTask(taskId)
            } else {
                finalizeTask(taskId)
            }
        }
    }

    private func cancelAutoFinalize(_ taskId: UUID) {
        autoFinalizeTasks[taskId]?.cancel()
        autoFinalizeTasks.removeValue(forKey: taskId)
    }

    // MARK: - Private: Chat Observation

    /// Internal (rather than private) so regression tests can drive the
    /// streaming observer directly. Production callers go through `dispatchChat`.
    func observeChatTask(_ state: BackgroundTaskState, session: ChatSession) {
        var cancellables = Set<AnyCancellable>()
        let taskId = state.id

        // Snapshot current turn count so we don't replay history
        chatTurnCounts[taskId] = session.turns.count

        // Forward state changes with throttling
        state.objectWillChange
            .sink { [weak self] _ in
                self?.viewUpdateSubject.send()
            }
            .store(in: &cancellables)

        // `objectWillChange` fires before the mutation; the hop reads the
        // run's new step rather than the one it is leaving.
        state.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.renewLease(taskId) }
            .store(in: &cancellables)

        // A cold model load or a tool still running produces no progress
        // events. The run's liveness monitor already allows for those phases
        // (it only calls a run stalled after their own thresholds), so the
        // lease follows it rather than going Stale a minute into a load.
        // The hop matters: a waiting AppleScript fires main-run-loop timers on
        // its worker thread (see `onMainRunLoopTick`).
        Timer.publish(every: TaskLease.heartbeatInterval, on: .main, in: .common)
            .autoconnect()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak session] _ in
                guard let session, session.isStreaming, session.runProgress.state != .stalled else { return }
                self?.renewLease(taskId)
            }
            .store(in: &cancellables)

        // Streaming state + error drive running/completed/failed transitions.
        Publishers.CombineLatest(
            session.$isStreaming,
            session.$lastStreamError
        )
        .sink { [weak self] isStreaming, lastError in
            self?.handleChatStreamingChange(taskId: taskId, isStreaming: isStreaming, lastError: lastError)
        }
        .store(in: &cancellables)

        // Observe turn count changes for tool call activity.
        // Map to count + removeDuplicates avoids processing when only content within
        // existing turns changes (e.g. streaming text into an assistant turn).
        session.$turns
            .map(\.count)
            .removeDuplicates()
            .sink { [weak self] newCount in
                self?.handleChatTurnCountChange(taskId: taskId, newCount: newCount, session: session)
            }
            .store(in: &cancellables)

        // Observe clarify pause state. Both the chat-layer intercept
        // (which sets `awaitingClarify`) and the resume path in
        // `ChatSession.send(...)` (which clears it) run on the main
        // actor before `isStreaming` flips, so the clarify update
        // always reaches `handleChatClarifyChange` ahead of the
        // streaming-end tick — that ordering gates the COMPLETED
        // suppression in `handleChatStreamingChange`.
        session.$awaitingClarify
            .removeDuplicates()
            .sink { [weak self] payload in
                self?.handleChatClarifyChange(taskId: taskId, payload: payload)
            }
            .store(in: &cancellables)

        // Workflow calls parked on forms wait like clarify; the session
        // resumes itself once every run has ended.
        session.$awaitingWorkflowRuns
            .map { !$0.isEmpty }
            .removeDuplicates()
            .sink { [weak self] parked in
                self?.handleWorkflowParkChange(taskId: taskId, parked: parked)
            }
            .store(in: &cancellables)

        taskObservers[taskId] = cancellables
    }

    private func handleChatStreamingChange(taskId: UUID, isStreaming: Bool, lastError: String?) {
        guard let state = backgroundTasks[taskId] else { return }

        if isStreaming {
            streamingObserved.insert(taskId)
            state.status = .running
            state.currentStep = "Running..."
        } else if state.status == .running, streamingObserved.contains(taskId) {
            defer { pumpQueue() }
            if state.chatSession?.stopRequested == true {
                finishChatCancellation(state, stopSession: false)
                return
            }
            // Belt-and-suspenders: if the streaming-end tick somehow
            // races ahead of the clarify sink, inspect the live session
            // before tripping the terminal branch. The `.running` guard
            // above already excludes the normal post-bridge case.
            if state.chatSession?.awaitingClarify != nil { return }
            if state.chatSession?.awaitingWorkflowRuns.isEmpty == false { return }
            if let lastError {
                markCompleted(state, success: false, summary: lastError)
            } else {
                markCompleted(state, success: true, summary: "Chat completed")
            }
        }
    }

    /// Bridge `ChatSession.awaitingClarify` into the per-task plugin event
    /// surface. Setting a payload transitions the task to
    /// `.waitingForInput` and emits `OSR_TASK_EVENT_CLARIFICATION`.
    /// Clearing it is a no-op here — the next streaming tick is the
    /// single writer for the `.running` transition.
    private func handleChatClarifyChange(taskId: UUID, payload: ClarifyPayload?) {
        guard let state = backgroundTasks[taskId], let payload else { return }
        state.status = .waitingForInput
        state.currentStep = "Waiting for clarification"
        emitPluginEvent(
            state,
            type: .clarification,
            json: PluginHostContext.serializeClarificationEvent(payload: payload)
        )
        // Waiting requests stay alive but release their execution slot so
        // queued work isn't starved by a task idling on the user.
        pumpQueue()
    }

    private func handleWorkflowParkChange(taskId: UUID, parked: Bool) {
        guard let state = backgroundTasks[taskId], parked else { return }
        state.status = .waitingForInput
        state.currentStep = "Waiting for a workflow form"
        pumpQueue()
    }

    /// Scan newly added turns for tool calls and record them as activity.
    ///
    /// Tool calls are appended to an existing assistant turn *before* the tool-result
    /// and next-assistant turns are added. By the time the turn count changes, the
    /// assistant turn we previously scanned (empty at the time) now has `toolCalls`.
    /// To catch them, we also re-check the turn immediately before the new range.
    private func handleChatTurnCountChange(taskId: UUID, newCount: Int, session: ChatSession) {
        guard let state = backgroundTasks[taskId] else { return }

        let previousCount = chatTurnCounts[taskId] ?? 0
        guard newCount > previousCount else { return }

        // `$turns` emits on willSet, so `session.turns` still holds the OLD
        // array here while `newCount` describes the incoming one. A session
        // load that replaces a long history with a shorter array can leave
        // `previousCount` past the readable bounds — clamp both ends or the
        // range constructor traps.
        let turns = session.turns
        let scanEnd = min(newCount, turns.count)
        let scanStart = min(max(0, previousCount - 1), scanEnd)
        for turn in turns[scanStart ..< scanEnd] {
            if let toolCalls = turn.toolCalls {
                for call in toolCalls {
                    state.appendActivity(kind: .tool, title: "Tool", detail: call.function.name)
                    emitPluginEvent(
                        state,
                        type: .activity,
                        json: PluginHostContext.serializeActivityEvent(
                            kind: .tool,
                            title: "Tool",
                            detail: call.function.name
                        )
                    )
                }
            }
        }

        chatTurnCounts[taskId] = newCount
    }
}
