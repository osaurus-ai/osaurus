//
//  MemoryService.swift
//  osaurus
//
//  v2 write pipeline: deferred, debounced, single-call distillation.
//
//  Public entry points:
//    - bufferTurn(...)           — no LLM; just persists a pending signal and
//                                  re-arms the per-conversation debounce
//    - flushSession(...)         — forces immediate distillation for a session
//                                  (used by chat nav-away and HTTP `flush=true`)
//    - syncNow()                 — distills every pending conversation
//    - recoverOrphanedSignals()  — startup hook; same as syncNow with a guard
//
//  Distillation is one LLM call per session, not per turn. The prompt is
//  schema-constrained: episode digest + entities + identity delta + pinned
//  candidates, all in a single response.
//

import Foundation
import os

public actor MemoryService {
    public static let shared = MemoryService()

    private let db = MemoryDatabase.shared
    /// Chats deleted since launch, see `removeTranscriptIfDeleted`.
    private var deletedChats: Set<String> = []

    nonisolated(unsafe) private static let iso8601Formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        return f
    }()

    private static func iso8601Now() -> String {
        iso8601Formatter.string(from: Date())
    }

    /// A SQLite `datetime('now')` value (UTC, no zone) as ISO 8601.
    private static func iso8601(fromSQLite value: String) -> String? {
        let text = value.replacingOccurrences(of: " ", with: "T") + "Z"
        return iso8601Formatter.date(from: text) == nil ? nil : text
    }

    private var debounceTasks: [String: Task<Void, Never>] = [:]
    private var activeConversation: [String: String] = [:]
    private var conversationSessionDates: [String: String] = [:]
    /// Project membership captured at `bufferTurn` time, keyed by
    /// conversation id. Recorded when the turn happens — while the live
    /// session unambiguously knows its project — so the mirror doesn't
    /// have to re-derive membership at distill time (a later session reset,
    /// agent switch, or not-yet-persisted new chat could make that lookup
    /// return nil and silently skip the project mirror).
    private var conversationProjectIds: [String: UUID] = [:]

    /// Reset on every process launch — see `BufferTurnTelemetry`.
    private var telemetry = BufferTurnTelemetry()

    public func bufferTelemetry() -> BufferTurnTelemetry {
        telemetry
    }

    /// Test-visibility accessor for the session-switch tracking map: the
    /// conversation currently considered "live" for an agent. Lets tests
    /// assert `bufferDelegatedTurn` never re-points it (the contract that
    /// keeps a spawn from force-distilling the agent's live chat early).
    func activeConversationId(forAgent agentId: String) -> String? {
        activeConversation[agentId]
    }

    private init() {}

    /// Test seam for the distill model call, receiving (prompt, system
    /// prompt, timeout). Nil in production, where `CoreModelService` answers.
    private var distillGenerateOverride: (@Sendable (String, String, TimeInterval) async throws -> String)?

    func setDistillGenerateOverrideForTests(_ override: (@Sendable (String, String) async throws -> String)?) {
        guard let override else {
            distillGenerateOverride = nil
            return
        }
        distillGenerateOverride = { prompt, system, _ in try await override(prompt, system) }
    }

    func setTimedDistillGenerateOverrideForTests(
        _ override: @escaping @Sendable (String, String, TimeInterval) async throws -> String
    ) {
        distillGenerateOverride = override
    }

    // MARK: - Buffer Turn (no LLM)

    public enum TurnProvenance: Sendable, Equatable {
        case user
        case delegated
    }

    /// Buffer a conversation turn for later distillation. This is the hot
    /// path for every chat turn — no LLM call, no extraction, no scoring.
    /// The debounce timer is (re)armed; if no new turn arrives within
    /// `summaryDebounceSeconds`, the session is distilled. Switching to a
    /// different conversation flushes the previous session immediately.
    /// A real delegated ChatSession uses this same tracking path, but its
    /// captured provenance prevents the agent's words writing user identity.
    public func bufferTurn(
        userMessage: String,
        assistantMessage: String?,
        agentId: String,
        conversationId: String,
        sessionDate: String? = nil,
        projectId: UUID? = nil,
        provenance: TurnProvenance = .user,
        source: MemorySource? = nil
    ) async {
        await bufferTurnCore(
            userMessage: userMessage,
            assistantMessage: assistantMessage,
            agentId: agentId,
            conversationId: conversationId,
            sessionDate: sessionDate,
            projectId: projectId,
            startsSession: true,
            delegated: provenance == .delegated,
            source: source
        )
    }

    /// Buffer a turn produced on the agent's behalf by a delegated run
    /// (spawned subagent) rather than the agent's own live chat. Identical
    /// to `bufferTurn` EXCEPT it never re-points `activeConversation`: a
    /// spawn landing mid-direct-chat must not force-distill the target
    /// agent's live session early or steal its session-switch tracking.
    /// The spawn's own conversation id still gets a pending signal and a
    /// debounce, so it distills on its own schedule.
    public func bufferDelegatedTurn(
        userMessage: String,
        assistantMessage: String?,
        agentId: String,
        conversationId: String,
        sessionDate: String? = nil
    ) async {
        await bufferTurnCore(
            userMessage: userMessage,
            assistantMessage: assistantMessage,
            agentId: agentId,
            conversationId: conversationId,
            sessionDate: sessionDate,
            startsSession: false,
            delegated: true
        )
    }

    private func bufferTurnCore(
        userMessage: String,
        assistantMessage: String?,
        agentId: String,
        conversationId: String,
        sessionDate: String?,
        projectId: UUID? = nil,
        startsSession: Bool,
        delegated: Bool = false,
        source: MemorySource? = nil
    ) async {
        // Telemetry intentionally precedes the early-return guards so
        // "attempts" reflects every caller invocation. The diagnostics
        // panel uses (attempts == 0) to localise "the chat code never
        // even called bufferTurn" vs "called but bailed early".
        telemetry.attempts += 1
        telemetry.lastAttemptAt = Date()

        guard !userMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            telemetry.earlyReturnsEmptyMessage += 1
            return
        }

        let config = MemoryConfigurationStore.load()
        guard config.enabled else {
            telemetry.earlyReturnsDisabled += 1
            return
        }

        do {
            // Record provenance before a signal can become eligible for any
            // distillation path (including restart recovery). If this fails,
            // do not enqueue an agent's instructions as the user's words.
            if delegated {
                try db.markDelegatedConversation(conversationId)
            }
            let signal = PendingSignal(
                agentId: agentId,
                conversationId: conversationId,
                userMessage: userMessage,
                assistantMessage: assistantMessage
            )
            if let source {
                try db.insertPendingSignal(signal, source: source)
            } else {
                try db.insertPendingSignal(signal)
            }
            telemetry.insertSuccesses += 1
            telemetry.lastSuccessAt = Date()
            telemetry.lastError = nil
        } catch {
            telemetry.insertFailures += 1
            telemetry.lastError = error.localizedDescription
            MemoryLogger.service.error("Failed to buffer turn: \(error)")
            return
        }

        if let sessionDate, !sessionDate.isEmpty {
            conversationSessionDates[conversationId] = sessionDate
        }
        // Capture membership at turn time (see `conversationProjectIds`).
        // Reflect the live value exactly — set when in a project, clear
        // when not — so a chat MOVED OUT of a project stops mirroring to
        // it. The live `session.projectId` is authoritative here: it's the
        // same value compose uses each turn, kept in sync by
        // `chatSessionProjectDidChange`, so it is never transiently nil for
        // a real project chat at turn time (unlike the distill-time manager
        // lookup this replaces).
        if let projectId {
            conversationProjectIds[conversationId] = projectId
        } else {
            conversationProjectIds[conversationId] = nil
        }

        // Session change → flush the previous conversation. Delegated turns
        // skip this: they ride alongside whatever session the agent is
        // actually in and must not hijack it.
        if startsSession {
            let previous = activeConversation[agentId]
            activeConversation[agentId] = conversationId
            if let prev = previous, prev != conversationId {
                debounceTasks[prev]?.cancel()
                debounceTasks[prev] = nil
                let prevDate = conversationSessionDates[prev]
                Task { await self.distillSession(agentId: agentId, conversationId: prev, sessionDate: prevDate) }
            }
        }

        guard config.extractionMode == .sessionEnd else { return }

        // Re-arm debounce for this session.
        debounceTasks[conversationId]?.cancel()
        let debounceSeconds = config.summaryDebounceSeconds
        let capturedDate = conversationSessionDates[conversationId]
        debounceTasks[conversationId] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(debounceSeconds))
            guard !Task.isCancelled else { return }
            await self?.distillSession(
                agentId: agentId,
                conversationId: conversationId,
                sessionDate: capturedDate
            )
        }
    }

    /// Force immediate distillation for a session. Called from the chat UI
    /// when the user navigates away. Fire-and-forget: the caller doesn't
    /// wait for (or learn) the outcome. For the request/response path
    /// (`POST /memory/ingest`) use `flushSessionAndWait` instead.
    public func flushSession(agentId: String, conversationId: String) {
        debounceTasks[conversationId]?.cancel()
        debounceTasks[conversationId] = Task { [weak self] in
            await self?.distillSession(agentId: agentId, conversationId: conversationId)
        }
    }

    /// Force immediate distillation for a session and await the outcome.
    ///
    /// Used by `POST /memory/ingest` so the HTTP response can report
    /// whether an episode was actually written (issue #1632) instead of
    /// returning a blind `{"status":"ok"}` while the coordinator silently
    /// skipped a heavy, non-resident core model. Forces
    /// `requireResident: false` so the cold load happens on demand
    /// (matching the user-driven "Distill pending" / backfill semantics).
    /// The load still routes through the gated `load:<model>` path, so it
    /// stays GPU-safe.
    @discardableResult
    public func flushSessionAndWait(
        agentId: String,
        conversationId: String,
        sessionDate: String? = nil
    ) async -> DistillOutcome {
        // Cancel any armed debounce so we don't double-distill this
        // session; we drive the distill directly below and await it.
        debounceTasks[conversationId]?.cancel()
        debounceTasks[conversationId] = nil
        return await distillSession(
            agentId: agentId,
            conversationId: conversationId,
            sessionDate: sessionDate,
            requireResident: false
        )
    }

    /// The user asked to try the sessions distillation gave up on again. Puts
    /// them back in the queue, then drains it like "Distill pending" does.
    /// Returns how many sessions were put back.
    @discardableResult
    public func retryDeadLettered() async throws -> Int {
        let sessions = try db.requeueDeadLettered()
        if sessions > 0 { await syncNow(force: true) }
        return sessions
    }

    /// Distill every pending conversation and run identity regeneration if needed.
    ///
    /// `force = false` (the default) means background paths
    /// (`recoverOrphanedSignals` at launch, the per-turn debounced
    /// flow indirectly): skip when the core model would require an
    /// expensive cold load — pending signals stay pending. `force =
    /// true` is the user-driven path (the "Distill pending" button,
    /// the chat-history backfill) where the user has explicitly opted
    /// into the cold load.
    ///
    /// Either way, each `distillSession` still routes through
    /// `DistillationCoordinator`, so the calls inside this loop are
    /// *guaranteed serial across the whole app* and yield to live
    /// chat. Pre-coordinator, three windows going idle simultaneously
    /// could still produce three concurrent reentries here.
    public func syncNow(force: Bool = false) async {
        let config = MemoryConfigurationStore.load()
        guard config.enabled else { return }
        guard await hasCoreModel() else {
            // Promoted from .info to .warning — the diagnostics panel
            // surfaces this elsewhere, but the Console log is the
            // fallback for support. Background consolidation has no
            // per-turn chat model to fall back to, so it stays opt-in
            // via Settings → Core Model.
            MemoryLogger.service.warning(
                "syncNow: no core model configured; memory consolidation skipped (configure one in Settings → Core Model)"
            )
            return
        }
        if !force, !(await canDistillCheaply()) {
            MemoryLogger.service.info(
                "syncNow: deferring — core model not resident or too large to cold-load (use force=true to override)"
            )
            return
        }

        let conversations: [(agentId: String, conversationId: String)]
        do { conversations = try db.pendingConversations() } catch {
            MemoryLogger.service.error("syncNow: failed to load pending conversations: \(error)")
            return
        }

        for conv in conversations {
            // `requireResident: !force` — match the same gate at the
            // coordinator layer so a force-sync still proceeds while a
            // background-sync skips per-conversation if the residency
            // status changes mid-loop (e.g. the model gets evicted by
            // a chat closing its lease while we're partway through).
            await distillSession(
                agentId: conv.agentId,
                conversationId: conv.conversationId,
                requireResident: !force
            )
        }
    }

    /// Startup hook: drain anything that didn't get distilled before the
    /// previous launch was killed. The `canDistillCheaply` guard inside
    /// `syncNow(force: false)` is the same gate that used to live here
    /// — kept the wrapper for callsite clarity at the AppDelegate.
    public func recoverOrphanedSignals() async {
        await syncNow(force: false)
    }

    // MARK: - Residency-triggered Drain

    private var residencyDrainTask: Task<Void, Never>?
    private var residencyObserverArmed = false

    /// Drain pending signals whenever the core model becomes resident.
    ///
    /// A large (>2B) local core model never passes the background
    /// residency gate on its own, so without this, buffered turns sit
    /// pending until the user finds the manual "Distill pending" button.
    /// Observing `.modelRuntimeResidencyChanged` turns "signals wait
    /// forever" into "signals drain the next time the model is loaded
    /// for anything". Every drain still routes through `syncNow(force:
    /// false)`, so the existing gates (enabled, cheap-to-distill,
    /// chat-idle yield via the coordinator) all keep applying — an
    /// eviction event or an unrelated model load is a cheap no-op.
    public func armResidencyDrainOnModelLoad() {
        guard !residencyObserverArmed else { return }
        residencyObserverArmed = true
        NotificationCenter.default.addObserver(
            forName: .modelRuntimeResidencyChanged, object: nil, queue: nil
        ) { _ in
            Task { await MemoryService.shared.residencyDidChange() }
        }
    }

    private func residencyDidChange() {
        // Debounce: residency can flap during model switches/handoffs;
        // wait for it to settle so a load immediately followed by an
        // eviction doesn't start a doomed distill.
        residencyDrainTask?.cancel()
        residencyDrainTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            await self?.drainPendingIfCheap()
        }
    }

    private func drainPendingIfCheap() async {
        let config = MemoryConfigurationStore.load()
        guard config.enabled else { return }
        // Cheap DB check first — the residency notification fires on
        // every load/eviction and most of the time there is nothing
        // pending, so don't touch the model catalog for a no-op.
        let pending = (try? db.pendingConversations()) ?? []
        guard !pending.isEmpty else { return }
        guard await canDistillCheaply() else { return }
        MemoryLogger.service.info(
            "residency drain: core model resident with \(pending.count) pending conversation(s); draining"
        )
        await syncNow(force: false)
    }

    /// Best-effort flush of every armed debounce task at app quit. Cancels
    /// each pending sleep so distillation runs immediately, then awaits up
    /// to `timeoutSeconds` for them to finish before returning. Callers
    /// (specifically `applicationShouldTerminate`) should invoke this
    /// BEFORE tearing down MLX / NIO / SQLCipher — otherwise the in-flight
    /// distillation calls hit a closed database or a freed model runtime.
    ///
    /// The pre-fix behaviour was: if the user closed the chat window /
    /// quit the app inside the 60s debounce window, the pending signal
    /// stayed in the database forever until the next launch, AND
    /// `recoverOrphanedSignals` self-defers when the core model isn't
    /// resident. This converts that case into "distilled now".
    public func flushAllPending(timeoutSeconds: TimeInterval = 5) async {
        let config = MemoryConfigurationStore.load()
        guard config.enabled else { return }

        // Snapshot the dictionary so we can safely cancel + iterate even
        // if more debounce tasks land while we're flushing.
        let armed = debounceTasks
        debounceTasks.removeAll(keepingCapacity: false)

        // Conversations the actor may still have buffered but never armed
        // a debounce for (e.g. .manual extractionMode, or an in-flight
        // `bufferTurn` that hasn't reached the debounce-arm step).
        let pendingFromDb: [(agentId: String, conversationId: String)] =
            (try? db.pendingConversations()) ?? []
        let armedConvIds = Set(armed.keys)
        let extras = pendingFromDb.filter { !armedConvIds.contains($0.conversationId) }

        guard !armed.isEmpty || !extras.isEmpty else { return }

        MemoryLogger.service.info(
            "flushAllPending: draining \(armed.count) armed + \(extras.count) extra conversation(s) (timeout=\(timeoutSeconds)s)"
        )

        // Cancel every armed sleep so the per-debounce Task wakes up
        // and exits immediately. We don't run distillation through
        // those cancelled tasks (they'd see Task.isCancelled and
        // return) — we drive performDistillSession directly below.
        for (_, task) in armed { task.cancel() }

        // Build the full drain list. `extras` already have their
        // agent ids; for the armed conversations, look up the agent
        // via the actor's `activeConversation` map first (set by the
        // most recent `bufferTurn`), then fall back to the DB row in
        // case the map is stale.
        let pendingByConvId = Dictionary(
            pendingFromDb.map { ($0.conversationId, $0.agentId) },
            uniquingKeysWith: { first, _ in first }
        )
        let agentByConv: (String) -> String? = { [activeConversation] convId in
            if let agentId = activeConversation.first(where: { $0.value == convId })?.key {
                return agentId
            }
            return pendingByConvId[convId]
        }
        let armedDrain: [(agentId: String, conversationId: String)] = armed.keys.compactMap { convId in
            guard let agentId = agentByConv(convId) else { return nil }
            return (agentId: agentId, conversationId: convId)
        }
        let toDrain = extras + armedDrain

        // Serial drain bounded by a wallclock deadline. Pre-fix this
        // ran every distill in parallel via a `withTaskGroup` — at
        // app quit, exactly when MLX/NIO/SQLCipher are being torn
        // down. Multiple concurrent prefills against unified memory
        // at the worst possible moment was the documented OOM /
        // jetsam-kill class on heavy MLX core models. Sequential
        // execution against a deadline trades "drain everything" for
        // "drain what we safely can"; whatever doesn't fit gets
        // recovered next launch via `recoverOrphanedSignals`.
        //
        // We bypass the DistillationCoordinator on purpose here —
        // shutdown can't afford to wait for chat-idle, and there
        // shouldn't be a live chat at this point anyway because
        // ChatWindowManager.stopAllSessions ran before us in the
        // applicationShouldTerminate sequence.
        let started = Date()
        let deadline = started.addingTimeInterval(timeoutSeconds)
        var drained = 0
        for conv in toDrain {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            // Per-session cap on the *remaining* budget. The coarse
            // between-sessions check above isn't enough: a single
            // `performDistillSession` that stalls in MLX prefill during
            // teardown would otherwise blow the whole quit budget with no
            // way to bail. If a session exceeds the remaining time we
            // abandon it (cooperatively cancelled) and stop draining —
            // whatever's left is recovered next launch via
            // `recoverOrphanedSignals`.
            let finished = await runWithDeadline(seconds: remaining) { [weak self] in
                await self?.performDistillSession(
                    agentId: conv.agentId,
                    conversationId: conv.conversationId
                )
            }
            if finished {
                drained += 1
            } else {
                MemoryLogger.service.info(
                    "flushAllPending: session for conv=\(conv.conversationId, privacy: .public) exceeded remaining budget; abandoning drain"
                )
                break
            }
        }

        let elapsed = Int(Date().timeIntervalSince(started) * 1000)
        MemoryLogger.service.info(
            "flushAllPending: drained \(drained)/\(toDrain.count) in \(elapsed)ms"
        )
    }

    /// Foundation/remote: always cheap. Local MLX: cheap iff already
    /// cached or small (<= `coldLoadParamBudgetBillions`). Unknown
    /// param count is treated as large.
    ///
    /// Internal (not private) so `DistillationCoordinator` can use it
    /// as the residency gate before yielding to chat-idle. Both live
    /// under `Services/Memory/` so the coupling is intentional.
    func canDistillCheaply() async -> Bool {
        // Resolve via the router first. The pre-fix code matched the raw
        // `coreModelIdentifier` against `discoverLocalModels()` and returned
        // `true` on a *miss* — so an unroutable core model (deleted MLX
        // model, Foundation on pre-26 macOS, disconnected remote) reported
        // "cheap", the coordinator proceeded, and `generate` threw
        // `modelUnavailable` on every attempt → endless `error` rows
        // (issue #1632 D3). Routing through `resolveStatus()` makes an
        // unroutable / unset / breaker-open model report "not cheap" so the
        // background path skips it (signals stay pending) instead of looping.
        let status = await CoreModelService.shared.resolveStatus()
        switch status {
        case .unset, .unavailable, .breakerOpen:
            return false
        case .available(let modelId, _, let effectiveModel):
            // Only locally-hosted MLX models carry a cold-load cost. A
            // routable model that isn't a discoverable local model
            // (Foundation, remote provider) is cheap — no load required.
            guard
                let local = ModelManager.discoverLocalModels()
                    .first(where: {
                        $0.id.caseInsensitiveCompare(modelId) == .orderedSame
                            || $0.name.caseInsensitiveCompare(modelId) == .orderedSame
                            || $0.id.caseInsensitiveCompare(effectiveModel) == .orderedSame
                            || $0.name.caseInsensitiveCompare(effectiveModel) == .orderedSame
                    })
            else { return true }

            if await ModelRuntime.shared.isResident(name: local.name) { return true }
            if let params = local.parameterCountBillions, params <= Self.coldLoadParamBudgetBillions {
                return true
            }
            return false
        }
    }

    private static let coldLoadParamBudgetBillions: Double = 2.0

    // MARK: - Chat-history Backfill

    /// Walk every session in the conversation store, buffer its turns into
    /// `pending_signals`, then drain everything via `syncNow()` so each
    /// session becomes an episode.
    ///
    /// Idempotent: skips sessions whose `(agent_id, conversation_id)`
    /// already has an active episode, and skips conversations that
    /// already have buffered signals waiting (so re-running after a
    /// partial run doesn't double-buffer).
    ///
    /// Why this exists: prior to v7 of `MemoryDatabase` the
    /// `pending_signals` table had an orphan `signal_type NOT NULL`
    /// column from a pre-shipping schema iteration. Every `bufferTurn`
    /// hit `SQLITE_CONSTRAINT_NOTNULL` (extended 1299) and the silent
    /// `executeUpdate` swallowed the failure, so for affected installs
    /// the entire chat history accumulated without ever reaching the
    /// memory pipeline. This backfill closes the gap.
    ///
    /// - Parameters:
    ///   - distillAfterBuffering: when true (default), runs `syncNow()`
    ///     after all sessions are buffered. Set to false if the caller
    ///     wants to drive distillation explicitly (e.g. via the
    ///     "Distill pending" button) so the user can scrub a giant
    ///     backfill into the foreground or background as they like.
    ///   - progress: callback fired on the MainActor whenever the
    ///     buffering phase advances by one session AND on stage
    ///     transitions. The diagnostics panel uses this to render a
    ///     live progress UI without polling.
    /// - Returns: a final `MemoryBackfillProgress` summarising what got
    ///   buffered. The `stage` will be `.done` on success or
    ///   `.cancelled` when the parent task is cancelled mid-flight.
    @discardableResult
    public func backfillFromChatHistory(
        distillAfterBuffering: Bool = true,
        progress: @escaping @Sendable @MainActor (MemoryBackfillProgress) -> Void
    ) async -> MemoryBackfillProgress {
        let config = MemoryConfigurationStore.load()
        guard config.enabled else {
            let snapshot = MemoryBackfillProgress(stage: .done)
            await MainActor.run { progress(snapshot) }
            return snapshot
        }

        let sessionMetadata: [ChatSessionData] = ConversationStores.current.loadAllMetadata()

        // Pre-compute dedupe sets so we don't pay one DB round-trip
        // per session.
        let alreadyDistilled =
            (try? MemoryDatabase.shared.distilledConversationIds()) ?? []
        let alreadyBuffered =
            (try? MemoryDatabase.shared.bufferedConversationIds()) ?? []

        var snapshot = MemoryBackfillProgress(
            stage: .buffering,
            sessionsTotal: sessionMetadata.count,
            sessionsProcessed: 0,
            sessionsSkipped: 0,
            turnsBuffered: 0,
            lastSessionTitle: nil
        )
        let initial = snapshot
        await MainActor.run { progress(initial) }

        for meta in sessionMetadata {
            if Task.isCancelled {
                snapshot.stage = .cancelled
                let final = snapshot
                await MainActor.run { progress(final) }
                return snapshot
            }

            let convId = meta.id.uuidString
            if alreadyDistilled.contains(convId) || alreadyBuffered.contains(convId) {
                snapshot.sessionsSkipped += 1
                snapshot.lastSessionTitle = meta.title
                let snap = snapshot
                await MainActor.run { progress(snap) }
                continue
            }

            // Hydrate turns for this session. `loadSession(id:)` opens
            // the database queue once per call, which is fine — the
            // backfill is a one-shot UX action, not a hot path.
            guard
                let full = ConversationStores.current.loadSession(id: meta.id)
            else {
                snapshot.sessionsSkipped += 1
                continue
            }

            let pairs = Self.pairTurnsForBackfill(full.turns)
            guard !pairs.isEmpty else {
                snapshot.sessionsSkipped += 1
                continue
            }

            let agentId = (full.agentId ?? Agent.defaultId).uuidString
            let sessionDate = Self.iso8601Formatter.string(from: full.createdAt)

            var bufferedThisSession = 0
            for pair in pairs {
                do {
                    try MemoryDatabase.shared.insertPendingSignal(
                        PendingSignal(
                            agentId: agentId,
                            conversationId: convId,
                            userMessage: pair.user,
                            assistantMessage: pair.assistant,
                            createdAt: sessionDate
                        )
                    )
                    bufferedThisSession += 1
                } catch {
                    MemoryLogger.service.error(
                        "backfill: insertPendingSignal failed for \(convId): \(error)"
                    )
                }
            }

            // Cache the session date so distillSession's resolved-date
            // logic picks up the original conversation timestamp instead
            // of "now". Matches what bufferTurn does on the live path.
            if bufferedThisSession > 0 {
                conversationSessionDates[convId] = sessionDate
            }

            snapshot.sessionsProcessed += 1
            snapshot.turnsBuffered += bufferedThisSession
            snapshot.lastSessionTitle = meta.title
            let snap = snapshot
            await MainActor.run { progress(snap) }
        }

        guard distillAfterBuffering else {
            snapshot.stage = .done
            let final = snapshot
            await MainActor.run { progress(final) }
            return snapshot
        }

        snapshot.stage = .distilling
        let beforeDistill = snapshot
        await MainActor.run { progress(beforeDistill) }

        // `force: true` because the user explicitly clicked Backfill;
        // they've opted into the cold load if the core model isn't
        // resident. The coordinator's chat-idle wait still applies
        // per-distill, so backfill yields to live chat regardless.
        await syncNow(force: true)

        snapshot.stage = .done
        let final = snapshot
        await MainActor.run { progress(final) }
        return snapshot
    }

    /// Walk a session's turns in seq order and produce `(user, assistant?)`
    /// pairs in the same shape `bufferTurn` would have buffered them
    /// during a live conversation:
    ///
    /// - A `user` turn opens a new pair.
    /// - The next `assistant` turn closes the current pair.
    /// - Non-text turns (tool, system) are skipped — they don't belong
    ///   in the distillation prompt.
    /// - Empty `content` turns are skipped.
    ///
    /// If the session ends with an unmatched `user` turn (assistant
    /// response was never produced), we still emit it with
    /// `assistantMessage = nil` so the user's message participates in
    /// the episode.
    nonisolated static func pairTurnsForBackfill(
        _ turns: [ChatTurnData]
    ) -> [(user: String, assistant: String?)] {
        var pairs: [(user: String, assistant: String?)] = []
        var pendingUser: String?

        for turn in turns {
            let trimmed = turn.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            switch turn.role {
            case .user:
                // Two user turns in a row: emit the previous one with
                // no assistant before opening the new pair.
                if let prev = pendingUser {
                    pairs.append((user: prev, assistant: nil))
                }
                pendingUser = trimmed
            case .assistant:
                if let user = pendingUser {
                    pairs.append((user: user, assistant: trimmed))
                    pendingUser = nil
                }
            // System and tool turns don't carry conversational content.
            case .system, .tool:
                continue
            }
        }

        if let trailing = pendingUser {
            pairs.append((user: trailing, assistant: nil))
        }

        return pairs
    }

    // MARK: - Distillation (one LLM call per session)

    /// Public entry point. Routes through `DistillationCoordinator` so
    /// every distill trigger (per-turn debounce, syncNow, backfill,
    /// recoverOrphanedSignals) shares a single-flight queue and yields
    /// to live chat. The actual work is in `performDistillSession`,
    /// which the quit-time `flushAllPending` drain calls *directly* to
    /// bypass the coordinator's chat-idle wait (shutdown can't block
    /// on an active chat stream).
    ///
    /// `requireResident` controls the coordinator's residency gate:
    ///   * `true` (default) — the per-turn debounced flow + background
    ///     recovery: skip when a heavy MLX core model isn't already
    ///     loaded. Pending signals stay pending; they'll get picked up
    ///     next launch or after the model becomes resident.
    ///   * `false` — user explicitly asked (the "Distill pending"
    ///     button + the chat-history backfill): proceed regardless;
    ///     the user has opted into the cold load.
    @discardableResult
    private func distillSession(
        agentId: String,
        conversationId: String,
        sessionDate: String? = nil,
        requireResident: Bool = true
    ) async -> DistillOutcome {
        // Quick global gate before queuing — signals stale-by-the-time-
        // we-run is not an issue because `performDistillSession`
        // re-reads from `pending_signals` inside the coordinator body.
        //
        // Whatever the outcome, this attempt consumed the debounce entry:
        // drop the task reference so `debounceTasks` doesn't accumulate one
        // entry per conversation for the process lifetime (several early
        // outcomes — disabled, not-resident, no-signals — used to leak it).
        // A newer turn re-arms its own entry via `bufferTurn`.
        defer { debounceTasks[conversationId] = nil }

        let config = MemoryConfigurationStore.load()
        guard config.enabled else { return .skipped(reason: "memory_disabled") }

        let outcome = await DistillationCoordinator.shared.runReturning(
            requireResident: requireResident
        ) { [weak self] () -> DistillOutcome in
            guard let self else { return .error("service_released") }
            return await self.performDistillSession(
                agentId: agentId,
                conversationId: conversationId,
                sessionDate: sessionDate
            )
        }
        // `nil` means the coordinator's residency gate short-circuited the
        // run (`requireResident && !canDistillCheaply`); signals stay
        // pending and recover next launch / once the model is resident.
        // Pre-fix this skip wrote no processing-log row at all, so the
        // diagnostics panel showed a healthy-looking idle pipeline while
        // turns silently queued behind a never-resident large core model.
        if outcome == nil {
            logProcessing(
                agentId: agentId,
                taskType: "distill",
                model: "core",
                status: "skipped",
                details: "not_resident"
            )
        }
        return outcome ?? .skipped(reason: "not_resident")
    }

    /// The actual distillation body. Holds every cheap pre-LLM gate
    /// (hasCoreModel, signals empty, low novelty) AND the LLM call —
    /// re-loading signals fresh so we don't miss turns that were
    /// buffered while the call was queued behind another distill.
    ///
    /// Called via `DistillationCoordinator` by `distillSession` and
    /// directly (no coordinator) by `flushAllPending` at app quit.
    @discardableResult
    private func performDistillSession(
        agentId: String,
        conversationId: String,
        sessionDate: String? = nil
    ) async -> DistillOutcome {
        let batches = segments(conversationId)
        var outcome = await distillBatch(agentId: agentId, conversationId: conversationId, sessionDate: sessionDate)
        for _ in 0 ..< max(0, batches - 1) where !Task.isCancelled {
            outcome = await distillBatch(agentId: agentId, conversationId: conversationId, sessionDate: sessionDate)
        }
        return outcome
    }

    /// The exchange each signal came from. Only agent mode records any, and
    /// only agent mode reads them.
    private func sources(of signals: [PendingSignal]) -> [Int: MemorySource] {
        guard DefaultAgentConfigurationStore.currentOrchestratorMode == .agent else { return [:] }
        let found = (try? db.sources(of: .signal, items: signals.map { String($0.id) })) ?? [:]
        return signals.reduce(into: [:]) { $0[$1.id] = found[String($1.id)]?.first }
    }

    /// In how many parts the user's fresh starts split what is waiting.
    private func segments(_ conversationId: String) -> Int {
        guard DefaultAgentConfigurationStore.currentOrchestratorMode == .agent,
            let signals = try? db.loadPendingSignals(conversationId: conversationId)
        else { return 1 }
        let sources = sources(of: signals)
        return Set(signals.map { sources[$0.id]?.segment }).count
    }

    private func forgotten(_ turns: [MemorySource?]) throws -> Set<UUID> {
        try db.removedTurns(of: turns.compactMap { $0?.turn }, forgotten: true)
    }

    /// Takes exchanges of the agent-mode conversation out of memory and its
    /// search index.
    @discardableResult
    func remove(_ removal: MemoryRemoval, from database: MemoryDatabase? = nil) async throws -> RemovedMemory {
        let database = database ?? db
        if !database.isOpen { try database.open() }
        let removed = try database.remove(removal)
        await MemorySearchService.shared.removeVectors(
            removed, conversation: removal.conversation.uuidString, agentId: removal.agentId)
        for fact in try database.loadPinnedFactsByIds(removed.restoredFacts) {
            await MemorySearchService.shared.indexPinnedFact(fact)
        }
        await MemoryContextAssembler.shared.invalidateCache(agentId: removal.agentId)
        return removed
    }

    /// Takes the verbatim turns of deleted chats out of memory and its search
    /// indexes, for the agent and for the project a chat was in. What was
    /// learned from them stays.
    func removeTranscripts(ofDeletedChats chats: Set<String>) async {
        deletedChats.formUnion(chats)
        guard !deletedChats.isEmpty else { return }
        do {
            // All of them, so a removal that failed is tried again.
            for removed in try db.removeTranscripts(of: deletedChats) {
                await MemorySearchService.shared.removeVectors(
                    RemovedMemory(chunks: removed.chunks), conversation: removed.conversation, agentId: removed.agentId)
                await MemoryContextAssembler.shared.invalidateCache(agentId: removed.agentId)
            }
        } catch {
            MemoryLogger.database.error("Failed to remove deleted chats from the transcript: \(error)")
        }
    }

    /// A turn can still be on its way into the transcript when its chat is
    /// deleted. Called once it is written, this takes it out again.
    func removeTranscriptIfDeleted(chat: String, chunks: [Int], agentIds: [String]) async {
        guard deletedChats.contains(chat) else { return }
        await removeTranscripts(ofDeletedChats: [chat])
        for agentId in agentIds {
            await MemorySearchService.shared.removeVectors(
                RemovedMemory(chunks: chunks), conversation: chat, agentId: agentId)
        }
    }

    /// One distiller call, for turns on the same side of every fresh start.
    private func distillBatch(
        agentId: String,
        conversationId: String,
        sessionDate: String?
    ) async -> DistillOutcome {
        let config = MemoryConfigurationStore.load()
        guard config.enabled else { return .skipped(reason: "memory_disabled") }
        guard await hasCoreModel() else {
            // Pre-fix this was an `.info` log, which meant the user
            // had no UI affordance to see why distillation was silently
            // disabled. Now we both warn AND write a `skipped` row to
            // `processing_log` so the diagnostics panel can surface it.
            // Signals stay pending intentionally (no model yet) and this
            // does NOT count toward the dead-letter cap.
            MemoryLogger.service.warning(
                "distill: no core model configured; signals stay pending (configure one in Settings → Core Model)"
            )
            logProcessing(
                agentId: agentId,
                taskType: "distill",
                model: "none",
                status: "skipped",
                details: "core_model_unset"
            )
            return .skipped(reason: "core_model_unset")
        }

        let coreModelId = await coreModelIdentifier()
        let startTime = Date()

        var signals: [PendingSignal]
        do { signals = try db.loadPendingSignals(conversationId: conversationId) } catch {
            MemoryLogger.service.error("distill: failed to load signals for \(conversationId): \(error)")
            return .error(error.localizedDescription)
        }
        guard !signals.isEmpty else { return .noSignals }
        let signalSources = sources(of: signals)
        let segment = signalSources[signals[0].id]?.segment
        signals = signals.filter { signalSources[$0.id]?.segment == segment }
        let turns = signals.map { signalSources[$0.id] }
        let isTracked = turns.contains { $0 != nil }
        /// The turns an entry names, or all of them when it names none.
        func support(_ numbers: [Int]?) -> MemorySupport {
            guard isTracked else { return .outside(agentId: agentId) }
            let named = (numbers ?? []).compactMap { turns.indices.contains($0 - 1) ? turns[$0 - 1] : nil }
            return .turns(named.isEmpty ? turns.compactMap { $0 } : named)
        }
        // Snapshot the ids so we only ever mark *these* signals processed —
        // turns buffered while the LLM call is in flight stay pending (D2).
        let signalIds = signals.map(\.id)

        // Cheap pre-LLM gate: combined char count must clear novelty floor.
        let combinedChars = signals.reduce(0) {
            $0 + $1.userMessage.count + ($1.assistantMessage?.count ?? 0)
        }
        guard combinedChars >= MemoryConfiguration.distillNoveltyMinChars else {
            // Terminal + non-retryable: clear exactly these signals
            // (id-scoped) so a low-novelty session can't loop forever.
            try? db.markSignals(ids: signalIds, status: "processed")
            MemoryLogger.service.warning(
                "distill: skipping low-novelty session \(conversationId) (\(combinedChars) chars)"
            )
            logProcessing(
                agentId: agentId,
                taskType: "distill",
                model: coreModelId,
                status: "skipped",
                details: "low_novelty:\(combinedChars)chars"
            )
            debounceTasks[conversationId] = nil
            return .skipped(reason: "low_novelty:\(combinedChars)chars")
        }

        let identity = (try? db.loadIdentity()) ?? Identity()
        let recentEpisodes =
            (try? db.loadEpisodes(agentId: agentId, days: 90, limit: MemoryConfiguration.distillContextEpisodeCount))
            ?? []

        let resolvedDate: String = {
            if let sessionDate, !sessionDate.isEmpty { return sessionDate }
            // When the last turn was written, not when it is distilled: a
            // recovered or retried session can be weeks old by now.
            return signals.last.flatMap { Self.iso8601(fromSQLite: $0.createdAt) } ?? Self.iso8601Now()
        }()

        // A delegated session's "user" turns are the delegating agent's
        // instructions. They are labeled as such for the distiller, and the
        // session never writes the user's global identity: the replay minted
        // "User's token is BG_TOKEN_9 within the delegated task context" from
        // a helper run and injected it into every later request.
        let delegated: Bool
        do {
            delegated = try db.isDelegatedConversation(conversationId)
        } catch {
            // Unknown provenance must not be downgraded to user identity.
            return .error(error.localizedDescription)
        }
        let prompt = buildDistillPrompt(
            signals: signals,
            identity: identity,
            recentEpisodes: recentEpisodes,
            sessionDate: resolvedDate,
            requesterLabel: delegated ? "Delegating agent" : "User",
            isNumbered: isTracked
        )
        let systemPrompt = isTracked ? distillSystemPrompt + distillSourcesPrompt : distillSystemPrompt

        do {
            let response: String
            let timeout = TimeInterval(config.distillTimeoutSeconds)
            if let distillGenerateOverride {
                response = try await distillGenerateOverride(prompt, systemPrompt, timeout)
            } else {
                response = try await CoreModelService.shared.generate(
                    prompt: prompt,
                    systemPrompt: systemPrompt,
                    timeout: timeout,
                    // Distillation is housekeeping — it runs on ingest and at launch,
                    // unprompted. It must never evict the model the user is chatting
                    // with (or cancel the one they're waiting on) to summarise history.
                    intent: .background,
                    purpose: "memory_distillation"
                )
            }
            // Screen once, before the episode / pinned / project-mirror /
            // identity fan-out, so every sink sees the same distillate.
            let parsed = MemoryDistillateScreen.screen(
                parseDistillResponse(response, withTurns: isTracked),
                userMessages: signals.map(\.userMessage)
            )
            let durationMs = Int(Date().timeIntervalSince(startTime) * 1000)

            // The user removed some of these turns while the model read them,
            // so nothing it wrote counts. The others are read again.
            if isTracked, try !forgotten(turns).isEmpty {
                return await distillBatch(agentId: agentId, conversationId: conversationId, sessionDate: sessionDate)
            }

            guard let episode = parsed.episode else {
                // Terminal: the model ran but produced no usable episode.
                // Mark these signals processed (id-scoped) so an unparseable
                // session is not retried on every launch/ingest forever (D1).
                try? db.markSignals(ids: signalIds, status: "processed")
                MemoryLogger.service.warning("distill: no episode produced for \(conversationId)")
                logProcessing(
                    agentId: agentId,
                    taskType: "distill",
                    model: coreModelId,
                    status: "empty",
                    durationMs: durationMs,
                    details: "no_episode"
                )
                debounceTasks[conversationId] = nil
                return .empty(reason: "no_episode")
            }

            let summaryText = stripPreamble(episode.summary)
            guard !summaryText.isEmpty else {
                try? db.markSignals(ids: signalIds, status: "processed")
                MemoryLogger.service.warning("distill: empty summary for \(conversationId)")
                logProcessing(
                    agentId: agentId,
                    taskType: "distill",
                    model: coreModelId,
                    status: "empty",
                    durationMs: durationMs,
                    details: "empty_summary"
                )
                debounceTasks[conversationId] = nil
                return .empty(reason: "empty_summary")
            }

            let tokenCount = max(1, summaryText.count / MemoryConfiguration.charsPerToken)
            let entitiesCSV = parsed.entities.joined(separator: ", ")
            let topicsCSV = episode.topics.joined(separator: ", ")
            let decisions = episode.decisions.joined(separator: "\n")
            let actionItems = episode.actionItems.joined(separator: "\n")
            let salience = max(0, min(1, episode.salience ?? 0.5))

            let ep = Episode(
                agentId: agentId,
                conversationId: conversationId,
                summary: summaryText,
                topicsCSV: topicsCSV,
                entitiesCSV: entitiesCSV,
                decisions: decisions,
                actionItems: actionItems,
                salience: salience,
                tokenCount: tokenCount,
                model: coreModelId,
                conversationAt: resolvedDate
            )

            // Whether to build THIS agent's own memory. A turn can reach
            // distillation while the agent's own memory is off, purely
            // because it belongs to a project (see the buffer gate in
            // ChatView): projects always share memory. In that case we
            // distill into the project namespace ONLY and never write the
            // agent's own episodes, pinned facts, or identity — the agent's
            // personal-memory opt-out is honored, the project pool is served.
            let agentMemoryOn = await MainActor.run { () -> Bool in
                guard let uuid = UUID(uuidString: agentId) else { return true }
                return !AgentManager.shared.effectiveMemoryDisabled(for: uuid)
            }

            // In agent mode the Orchestrator's one conversation leaves an
            // episode for each fold (`MemoryFoldEpisodes`) instead of one for
            // each session. Its facts are still kept here.
            let isHomeConversation = await MainActor.run {
                let config = DefaultAgentConfigurationStore.load()
                return config.orchestratorMode == .agent
                    && config.agentModeConversations?.home.uuidString == conversationId
            }

            let episodeId: Int
            if agentMemoryOn, !isHomeConversation {
                do {
                    // Id-scoped marking (D2): only the snapshotted ids are
                    // cleared inside the same transaction as the episode insert.
                    episodeId = try db.insertEpisodeAndMarkProcessed(ep, signalIds: signalIds)
                } catch {
                    MemoryLogger.service.error("distill: failed to insert episode for \(conversationId): \(error)")
                    return recordRetryableDistillFailure(
                        message: "episode_insert_failed: \(error.localizedDescription)",
                        agentId: agentId,
                        conversationId: conversationId,
                        coreModelId: coreModelId,
                        signalIds: signalIds,
                        durationMs: durationMs
                    )
                }

                // Index the episode for search.
                var stored = ep
                stored.id = episodeId
                await MemorySearchService.shared.indexEpisode(stored)
            } else {
                // Agent memory off, or an episode comes from folds: clear the
                // snapshotted signals so they don't redistill, and write no
                // episode to the agent namespace. With memory off the project
                // mirror below is the only durable write.
                try? db.markSignals(ids: signalIds, status: "processed")
                episodeId = 0
            }

            // Promote pinned candidates that are explicit, novel, and not
            // already represented — agent namespace only.
            let storedPinned =
                agentMemoryOn
                ? await persistPinnedCandidates(
                    parsed.pinnedCandidates,
                    agentId: agentId,
                    episodeId: episodeId,
                    sessionDate: resolvedDate,
                    support: { support($0.turns) }
                )
                : 0

            // Shared project memory: mirror the distilled episode (and pinned
            // candidates) into the project's namespace so every chat in the
            // project can recall it — including from agents that have their
            // own memory off. Best-effort and additive; no pending signals
            // are ever written under the project namespace.
            await mirrorDistillateToProject(
                episode: ep,
                pinnedCandidates: parsed.pinnedCandidates,
                conversationId: conversationId
            )

            // Apply identity delta: the distillation may declare new
            // identity-grade facts. Agent namespace only, so skip it when
            // the agent isn't building its own memory, and never from a
            // delegated session (its requester is an agent, not the user).
            let identityFactsApplied = agentMemoryOn && !delegated ? parsed.identityFacts.count : 0
            if identityFactsApplied > 0 {
                applyIdentityDelta(
                    facts: parsed.identityFacts,
                    currentIdentity: isTracked ? (try? db.loadIdentity()) ?? identity : identity,
                    model: coreModelId,
                    support: { support(parsed.identityTurns[$0]) }
                )
            }
            // Or while this wrote it down.
            if isTracked, let conversation = turns.compactMap({ $0?.conversation }).first {
                let gone = try forgotten(turns)
                if !gone.isEmpty {
                    try await remove(MemoryRemoval(agentId: agentId, conversation: conversation, turns: gone, forgets: true))
                }
            }

            logProcessing(
                agentId: agentId,
                taskType: "distill",
                model: coreModelId,
                status: "success",
                inputTokens: prompt.count / MemoryConfiguration.charsPerToken,
                outputTokens: response.count / MemoryConfiguration.charsPerToken,
                durationMs: durationMs
            )
            MemoryLogger.service.info(
                "distill: \(conversationId) → episode #\(episodeId), \(storedPinned) pinned, \(identityFactsApplied) identity facts\(delegated ? " (delegated session: identity not written)" : "") (\(durationMs)ms)"
            )

            await MemoryContextAssembler.shared.invalidateCache(agentId: agentId)
            debounceTasks[conversationId] = nil
            return .distilled(
                episodeId: episodeId,
                pinned: storedPinned,
                identityFacts: identityFactsApplied
            )
        } catch is CancellationError {
            // Interrupted (app quitting, caller walked away). Not an error
            // and NOT counted toward the dead-letter cap — signals stay
            // pending and recover next launch. Logged as `skipped` so a
            // mid-flight teardown stops masquerading as a hard `error` row.
            MemoryLogger.service.info("distill: cancelled for \(conversationId)")
            logProcessing(
                agentId: agentId,
                taskType: "distill",
                model: coreModelId,
                status: "skipped",
                durationMs: Int(Date().timeIntervalSince(startTime) * 1000),
                details: "cancelled"
            )
            debounceTasks[conversationId] = nil
            return .skipped(reason: "cancelled")
        } catch let coreErr as CoreModelError {
            let durationMs = Int(Date().timeIntervalSince(startTime) * 1000)
            switch coreErr {
            case .modelUnavailable, .circuitBreakerOpen, .backgroundWouldEvictUserModel:
                // Config-level / transient backend state. Stay pending and
                // recover once the model resolves or the breaker closes; do
                // NOT count toward the cap (a misconfig shouldn't permanently
                // lose the user's turns).
                //
                // `backgroundWouldEvictUserModel` belongs here for the same
                // reason: the model is busy serving the user, so distillation
                // steps aside. The signals stay pending and distil on a later
                // pass, once the runtime is free.
                let reason: String = {
                    switch coreErr {
                    case .circuitBreakerOpen: return "breaker_open"
                    case .backgroundWouldEvictUserModel: return "model_in_use"
                    default: return "core_model_unavailable"
                    }
                }()
                MemoryLogger.service.warning("distill: \(reason) for \(conversationId)")
                logProcessing(
                    agentId: agentId,
                    taskType: "distill",
                    model: coreModelId,
                    status: "skipped",
                    durationMs: durationMs,
                    details: reason
                )
                debounceTasks[conversationId] = nil
                return .skipped(reason: reason)
            case .timedOut, .unresponsive:
                // A persistently-too-slow (or wedged-before-first-token) session
                // DOES count toward the cap so it eventually dead-letters
                // instead of timing out forever.
                MemoryLogger.service.error("distill: timed out for \(conversationId)")
                return recordRetryableDistillFailure(
                    message: coreErr == .timedOut ? "timed_out" : "unresponsive",
                    agentId: agentId,
                    conversationId: conversationId,
                    coreModelId: coreModelId,
                    signalIds: signalIds,
                    durationMs: durationMs
                )
            }
        } catch {
            MemoryLogger.service.error("distill: failed for \(conversationId): \(error)")
            return recordRetryableDistillFailure(
                message: error.localizedDescription,
                agentId: agentId,
                conversationId: conversationId,
                coreModelId: coreModelId,
                signalIds: signalIds,
                durationMs: Int(Date().timeIntervalSince(startTime) * 1000)
            )
        }
    }

    /// Record one retryable distillation failure and dead-letter the
    /// session's signals once they exceed `distillMaxAttempts` (D1). Writes
    /// the matching `processing_log` row (`error` or `dead_letter`) and
    /// returns the corresponding `DistillOutcome`.
    private func recordRetryableDistillFailure(
        message: String,
        agentId: String,
        conversationId: String,
        coreModelId: String,
        signalIds: [Int],
        durationMs: Int
    ) -> DistillOutcome {
        let failure =
            (try? db.recordDistillFailure(
                ids: signalIds,
                maxAttempts: MemoryConfiguration.distillMaxAttempts
            )) ?? (attempts: 0, deadLettered: false)
        logProcessing(
            agentId: agentId,
            taskType: "distill",
            model: coreModelId,
            status: failure.deadLettered ? "dead_letter" : "error",
            durationMs: durationMs,
            details: failure.deadLettered
                ? "dead_letter_after_\(failure.attempts)_attempts: \(message)"
                : message
        )
        debounceTasks[conversationId] = nil
        return failure.deadLettered
            ? .deadLettered(attempts: failure.attempts)
            : .error(message)
    }

    // MARK: - Pinned Candidates

    /// Persist pinned candidates that pass the dedup check. Uses Jaccard
    /// against existing pinned facts (cheap, deterministic) — the
    /// consolidator handles deeper merging later.
    /// Mirror a just-distilled episode into its chat's project namespace
    /// (`project:<uuid>`), when the chat belongs to one.
    ///
    /// Membership resolves to the value captured at `bufferTurn` time
    /// (`conversationProjectIds`) — recorded while the live session
    /// unambiguously knew its project — falling back to the sessions
    /// manager for conversations this process never buffered (e.g. launch
    /// orphan recovery). The captured value is authoritative because a
    /// session reset / agent switch / not-yet-persisted new chat can make
    /// the manager lookup momentarily return nil even for a real project
    /// chat, which would silently skip the mirror. A chat genuinely moved
    /// OUT of a project still writes nothing on the manager-fallback path.
    /// Failures are logged and swallowed — this must never affect the
    /// agent-namespace outcome.
    private func mirrorDistillateToProject(
        episode: Episode,
        pinnedCandidates: [DistillResult.PinnedCandidate],
        conversationId: String
    ) async {
        guard let sessionId = UUID(uuidString: conversationId) else { return }
        let projectId: UUID?
        if let captured = conversationProjectIds[conversationId] {
            projectId = captured
        } else {
            projectId = await MainActor.run {
                ChatSessionsManager.shared.session(for: sessionId)?.projectId
            }
        }
        guard let projectId else { return }
        let namespaceKey = MemoryNamespace.project(projectId).key

        var mirrored = episode
        mirrored.id = 0
        mirrored.agentId = namespaceKey
        do {
            let mirroredId = try db.insertEpisode(mirrored)
            mirrored.id = mirroredId
            await MemorySearchService.shared.indexEpisode(mirrored)
            // Same promotion/dedupe pass as the agent namespace, scoped to
            // the project's own existing facts.
            let pinned = await persistPinnedCandidates(
                pinnedCandidates,
                agentId: namespaceKey,
                episodeId: mirroredId,
                sessionDate: episode.conversationAt
            )
            await MemoryContextAssembler.shared.invalidateCache(agentId: namespaceKey)
            MemoryLogger.service.info(
                "distill: mirrored episode #\(mirroredId) (+\(pinned) pinned) to \(namespaceKey, privacy: .public)"
            )

            // Compact the immediate lane: this episode now covers the
            // conversation's older mirrored transcript turns, so drop them
            // (keep a small recent window for in-flight immediacy). Bounds
            // transcript growth. A namespace whose distillation never runs
            // never reaches here, so its transcripts persist as its memory.
            let prunedChunks =
                (try? db.pruneTranscript(
                    agentId: namespaceKey,
                    conversationId: conversationId,
                    keepLast: Self.projectTranscriptKeepLast
                )) ?? []
            if !prunedChunks.isEmpty {
                await MemorySearchService.shared.removeTranscriptDocs(
                    conversationId: conversationId,
                    chunkIndexes: prunedChunks,
                    agentId: namespaceKey
                )
            }
        } catch {
            MemoryLogger.service.error(
                "distill: project mirror failed for \(conversationId): \(error)")
        }
    }

    /// Recent mirrored transcript turns kept per conversation after a
    /// project episode compacts the rest — a small in-flight window so a
    /// just-said fact stays instantly recallable even in the gap between
    /// distills.
    private static let projectTranscriptKeepLast = 4

    /// Immediately mirror a raw transcript turn into a project's shared
    /// memory namespace (a SQL row keyed by the project namespace + a vector
    /// doc in the project's index), so a fact stated in a project chat is
    /// recallable across the project the moment it's sent — without waiting
    /// on the heavy background distillation. No LLM call; this is the write
    /// half of "immediate" project memory. Runs for every project chat
    /// regardless of the agent's own memory toggle (projects always share),
    /// but stays under the GLOBAL memory switch. Best-effort.
    public func mirrorTranscriptToProject(
        projectId: UUID,
        conversationId: String,
        chunkIndex: Int,
        role: String,
        content: String,
        tokenCount: Int,
        title: String?
    ) async {
        guard MemoryConfigurationStore.load().enabled else { return }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let namespaceKey = MemoryNamespace.project(projectId).key
        do {
            try db.insertTranscriptTurn(
                agentId: namespaceKey,
                conversationId: conversationId,
                chunkIndex: chunkIndex,
                role: role,
                content: content,
                tokenCount: tokenCount,
                title: title
            )
        } catch {
            MemoryLogger.database.warning("project transcript mirror insert failed: \(error)")
        }
        let turn = TranscriptTurn(
            conversationId: conversationId,
            chunkIndex: chunkIndex,
            role: role,
            content: content,
            tokenCount: tokenCount,
            agentId: namespaceKey
        )
        await MemorySearchService.shared.indexTranscriptTurn(turn)
        await MemoryContextAssembler.shared.invalidateCache(agentId: namespaceKey)
    }

    private func persistPinnedCandidates(
        _ candidates: [DistillResult.PinnedCandidate],
        agentId: String,
        episodeId: Int,
        sessionDate: String? = nil,
        support: (DistillResult.PinnedCandidate) -> MemorySupport = { _ in .unrecorded }
    ) async -> Int {
        guard !candidates.isEmpty else { return 0 }
        var stored = 0
        for candidate in candidates {
            let outcome = await screenAndInsertPinned(
                content: candidate.content,
                agentId: agentId,
                salience: candidate.salience ?? 0.6,
                tags: candidate.tags,
                sourceEpisodeId: episodeId,
                statedAt: sessionDate,
                key: candidate.key,
                support: support(candidate)
            )
            switch outcome {
            case .stored, .superseded, .historical: stored += 1
            case .duplicate, .rejected: break
            }
        }
        return stored
    }

    /// Result of writing one pinned fact through the distiller's screen.
    public enum PinnedStoreOutcome: Sendable, Equatable {
        case stored(id: String)
        /// Stored, and these older facts with the same key were marked superseded.
        case superseded(id: String, replacedIds: [String])
        /// Stored as history: a newer fact with the same key already exists.
        case historical(id: String, supersededBy: String)
        /// A near-identical fact already exists; nothing was written.
        case duplicate(existingId: String)
        case rejected(reason: String)
    }

    /// Write one fact into a namespace's pinned pool through the same
    /// screen distillation uses. Shared by the agent-facing `remember`
    /// tool, the sandbox bridge, and eval seeding, so a fact written by
    /// hand can never skip dedupe.
    public func storePinnedFact(
        content: String,
        agentId: String,
        salience: Double = 0.7,
        tags: [String] = [],
        statedAt: String? = nil,
        key: String? = nil,
        support: MemorySupport = .unrecorded
    ) async -> PinnedStoreOutcome {
        guard MemoryConfigurationStore.load().enabled else { return .rejected(reason: "memory_disabled") }
        let outcome = await screenAndInsertPinned(
            content: content,
            agentId: agentId,
            salience: salience,
            tags: tags,
            sourceEpisodeId: nil,
            statedAt: statedAt,
            key: PinnedFactKey.normalize(key),
            support: support
        )
        switch outcome {
        case .stored, .superseded:
            await MemoryContextAssembler.shared.invalidateCache(agentId: agentId)
        case .historical, .duplicate, .rejected:
            break
        }
        return outcome
    }

    /// Dedupe, insert, and (when `key` is set) supersede. Facts sharing the
    /// key are compared by value, not by the 0.6 Jaccard screen: "gym is
    /// Ironwood" and "gym is Basalt" overlap heavily but are an update, not
    /// a repeat. The newest `valid_from` wins, so ingesting older history
    /// after newer history files the older fact as already superseded.
    private func screenAndInsertPinned(
        content: String,
        agentId: String,
        salience: Double,
        tags: [String],
        sourceEpisodeId: Int?,
        statedAt: String? = nil,
        key: String? = nil,
        support: MemorySupport = .unrecorded
    ) async -> PinnedStoreOutcome {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 5 else { return .rejected(reason: "too_short") }

        let sameKey: [PinnedFactKey.Row] =
            key.flatMap { try? db.activePinnedFactKeys(agentId: agentId, key: $0) } ?? []
        let sameKeyIds = Set(sameKey.map(\.factId))
        let existing = (try? db.loadPinnedFacts(agentId: agentId, limit: 200)) ?? []
        let candTokens = TextSimilarity.tokenize(trimmed)
        for fact in existing {
            let similarity = TextSimilarity.jaccardTokenized(TextSimilarity.tokenize(fact.content), candTokens)
            let isRepeat =
                sameKeyIds.contains(fact.id)
                ? similarity >= PinnedFactKey.sameValueSimilarity
                : similarity > 0.6
            if isRepeat {
                MemoryLogger.service.debug("pinned: skip dup '\(trimmed.prefix(60))'")
                record("support") { try db.addSupport(support, of: .fact, item: fact.id) }
                return .duplicate(existingId: fact.id)
            }
        }

        let validFrom = PinnedFactKey.validFrom(statedAt)
        let newer = sameKey.filter { $0.validFrom > validFrom }.max { $0.validFrom < $1.validFrom }
        let fact = PinnedFact(
            agentId: agentId,
            content: trimmed,
            salience: max(0, min(1, salience)),
            sourceCount: 1,
            sourceEpisodeId: sourceEpisodeId,
            status: newer == nil ? "active" : PinnedFactKey.supersededStatus,
            createdAt: statedAt ?? "",
            tagsCSV: tags.isEmpty ? nil : tags.joined(separator: ", ")
        )
        do {
            // Sources first: a fact without them is never removed.
            if case .turns(let turns) = support { try db.recordSources(turns, of: .fact, item: fact.id) }
            try db.insertPinnedFact(fact)
        } catch {
            MemoryLogger.service.error("pinned: insert failed: \(error)")
            return .rejected(reason: "insert_failed")
        }
        guard let key else {
            await MemorySearchService.shared.indexPinnedFact(fact)
            return .stored(id: fact.id)
        }

        do {
            try db.recordPinnedFactKey(
                factId: fact.id, agentId: agentId, key: key, validFrom: validFrom,
                supersededBy: newer?.factId)
            if let newer {
                MemoryLogger.service.info("pinned: '\(key, privacy: .public)' stored as already superseded")
                return .historical(id: fact.id, supersededBy: newer.factId)
            }
            let replaced = sameKey.map(\.factId)
            for oldId in replaced {
                try db.supersedePinnedFact(id: oldId, by: fact.id)
                await MemorySearchService.shared.removeDocument(id: oldId, agentId: agentId)
            }
            await MemorySearchService.shared.indexPinnedFact(fact)
            if replaced.isEmpty { return .stored(id: fact.id) }
            MemoryLogger.service.info(
                "pinned: '\(key, privacy: .public)' superseded \(replaced.count) older fact(s)")
            return .superseded(id: fact.id, replacedIds: replaced)
        } catch {
            MemoryLogger.service.error("pinned: supersession bookkeeping failed: \(error)")
            await MemorySearchService.shared.indexPinnedFact(fact)
            return .stored(id: fact.id)
        }
    }

    // MARK: - Identity Delta

    private func applyIdentityDelta(
        facts: [String],
        currentIdentity: Identity,
        model: String,
        support: (String) -> MemorySupport = { _ in .unrecorded }
    ) {
        var updated = currentIdentity
        var added = 0
        for raw in facts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let known = updated.overrides.first(where: { $0.lowercased() == trimmed.lowercased() }) {
                record("support") { try db.addSupport(support(raw), of: .identity, item: known) }
                continue
            }
            var replaced: [String] = []
            if let slot = MemoryDistillateScreen.identitySlot(trimmed) {
                replaced = updated.overrides.filter { MemoryDistillateScreen.identitySlot($0) == slot }
                updated.overrides.removeAll { MemoryDistillateScreen.identitySlot($0) == slot }
            }
            updated.overrides.append(trimmed)
            added += 1
            if case .turns(let turns) = support(raw) {
                record("identity sources") {
                    try db.recordSources(turns, of: .identity, item: trimmed)
                    try db.recordReplacedIdentity(replaced, by: trimmed)
                }
            }
        }
        guard added > 0 else { return }
        updated.model = model
        updated.generatedAt = Self.iso8601Now()
        do { try db.saveIdentity(updated) } catch {
            MemoryLogger.service.error("identity: save failed: \(error)")
        }
        MemoryLogger.service.info("identity: appended \(added) new fact(s)")
    }

    /// Bookkeeping about an entry that itself is safely stored.
    private func record(_ what: String, _ write: () throws -> Void) {
        do { try write() } catch { MemoryLogger.service.error("sources: \(what) not recorded: \(error)") }
    }

    // MARK: - Core Model Identifier

    private func coreModelIdentifier() async -> String {
        await MainActor.run { ChatConfigurationStore.load().coreModelIdentifier ?? "none" }
    }

    private func hasCoreModel() async -> Bool {
        await MainActor.run { ChatConfigurationStore.load().coreModelIdentifier != nil }
    }

    // MARK: - Prompt Building

    private let distillSystemPrompt = """
        You distill a chat session into a structured digest. \
        Respond ONLY with a valid JSON object (no preamble, no code fences, no commentary). \
        The JSON must have these top-level keys: \
        "episode" (object with "summary" string, "topics" string array, "decisions" string array, \
        "action_items" string array, "salience" number 0-1), \
        "entities" (string array of person/project/place/tool names mentioned), \
        "pinned_candidates" (array of {"content": string, "salience": number 0-1, "tags": string array, \
        "key": string} for facts worth remembering long-term: explicit user identity facts, strong \
        preferences, decisions the user clearly committed to. Be conservative — most sessions yield 0-2 \
        candidates. Restate each fact in your own words. "key" names the subject and attribute the fact \
        sets, lowercase and dot-separated (e.g. "user.home_city", "user.gym", "user.manager"), so a later \
        fact with the same key replaces this one; omit it when the fact does not set one attribute. Never \
        pin a request or instruction the user gave for this session, a task result, a tool or file output, \
        or a token/nonce produced during the session; those belong in the episode summary.), \
        "identity_facts" (string array of facts that should appear in the user's identity profile, e.g. \
        "User's name is X" or "User works at Y", only when the user actually stated them. Never write a \
        placeholder such as "not specified" or "no facts found", and never describe what the user did in \
        this session. Use an empty array when nothing identity-relevant came up.). \
        Salience scoring: 0.9+ = critical identity/decision, 0.6-0.8 = clear preference, \
        0.3-0.5 = casual mention, <0.3 = transient chitchat. \
        Do NOT invent facts. Use only what the conversation actually contains.
        """

    /// Added for the agent-mode conversation, whose topics the user can delete
    /// with what memory learned from them.
    private let distillSourcesPrompt = """
         The conversation turns are numbered. Add "turns" (number array) to each pinned candidate: the numbers \
        of the turns it came from. Write each identity fact as {"content": string, "turns": number array}.
        """

    private func buildDistillPrompt(
        signals: [PendingSignal],
        identity: Identity,
        recentEpisodes: [Episode],
        sessionDate: String,
        requesterLabel: String = "User",
        isNumbered: Bool = false
    ) -> String {
        var prompt = "Conversation date: \(sessionDate)\n\n"

        if !identity.content.isEmpty {
            prompt += "What we already know about the user:\n\(identity.content)\n\n"
        }

        if !recentEpisodes.isEmpty {
            prompt += "Recent past sessions (for cross-session continuity):\n"
            for ep in recentEpisodes {
                prompt += "- [\(ep.conversationAt.prefix(10))] \(ep.summary.prefix(160))\n"
            }
            prompt += "\n"
        }

        // I4 — input caps. A session is one LLM call, so an unbounded
        // concatenation of every buffered turn (bulk LoCoMo imports, giant
        // pastes) can overflow a small core model's context and get stuck
        // erroring on every retry. Clamp the turn count (keeping the
        // identity-bearing opening head + the most-recent tail) and clamp
        // each individual message, with explicit truncation markers so the
        // model knows the transcript was trimmed.
        let maxTurns = MemoryConfiguration.distillMaxTurns
        let headCount = max(1, maxTurns / 4)
        let included: [PendingSignal]
        let omittedCount: Int
        if signals.count > maxTurns {
            let tailCount = maxTurns - headCount
            included = Array(signals.prefix(headCount)) + Array(signals.suffix(tailCount))
            omittedCount = signals.count - included.count
        } else {
            included = signals
            omittedCount = 0
        }

        prompt += "Conversation turns:\n"
        for (i, signal) in included.enumerated() {
            if omittedCount > 0, i == headCount {
                prompt += "\n[... \(omittedCount) middle turn(s) omitted to fit the core model's context ...]\n"
            }
            let number = i < headCount || omittedCount == 0 ? i + 1 : i + 1 + omittedCount
            prompt += "\n" + (isNumbered ? "[\(number)] " : "")
            prompt += "\(requesterLabel): \(Self.clampTurnText(signal.userMessage))"
            if let asst = signal.assistantMessage {
                prompt += "\nAssistant: \(Self.clampTurnText(asst))"
            }
        }

        prompt += "\n\nDistill this session into the JSON digest."
        return prompt
    }

    /// Clamp a single turn's text to `MemoryConfiguration.distillMaxTurnChars`,
    /// appending a marker when truncated so the model doesn't mistake the cut
    /// for the end of the message.
    private static func clampTurnText(_ text: String) -> String {
        let limit = MemoryConfiguration.distillMaxTurnChars
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + " …[truncated \(text.count - limit) chars]"
    }

    // MARK: - Response Parsing

    struct DistillResult {
        struct EpisodeData {
            var summary: String
            var topics: [String]
            var decisions: [String]
            var actionItems: [String]
            var salience: Double?
        }
        struct PinnedCandidate {
            var content: String
            var salience: Double?
            var tags: [String]
            /// Subject/attribute key ("user.home_city"); a later fact with
            /// the same key and a different value supersedes this one.
            var key: String? = nil
            /// The numbers of the turns it came from, where turns are numbered.
            var turns: [Int]? = nil
        }

        var episode: EpisodeData?
        var entities: [String] = []
        var pinnedCandidates: [PinnedCandidate] = []
        var identityFacts: [String] = []
        /// The turns behind an identity fact, where turns are numbered.
        var identityTurns: [String: [Int]] = [:]
    }

    nonisolated func extractJSON(from response: String) -> Data? {
        let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)

        if let data = trimmed.data(using: .utf8),
            (try? JSONSerialization.jsonObject(with: data)) != nil
        {
            return data
        }

        let fencePattern = #"```(?:json)?\s*\n?([\s\S]*?)```"#
        if let regex = try? NSRegularExpression(pattern: fencePattern),
            let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
            let contentRange = Range(match.range(at: 1), in: trimmed)
        {
            let jsonStr = String(trimmed[contentRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let data = jsonStr.data(using: .utf8),
                (try? JSONSerialization.jsonObject(with: data)) != nil
            {
                return data
            }
        }

        if let openIdx = trimmed.firstIndex(of: "{"),
            let closeIdx = trimmed.lastIndex(of: "}"), closeIdx > openIdx
        {
            let jsonStr = String(trimmed[openIdx ... closeIdx])
            if let data = jsonStr.data(using: .utf8),
                (try? JSONSerialization.jsonObject(with: data)) != nil
            {
                return data
            }
        }

        return nil
    }

    nonisolated func parseDistillResponse(_ response: String, withTurns: Bool = false) -> DistillResult {
        guard let data = extractJSON(from: response),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            MemoryLogger.service.error(
                "distill parse: no JSON in response: \(response.prefix(200))"
            )
            return DistillResult()
        }

        var result = DistillResult()

        if let epDict = dict["episode"] as? [String: Any] {
            let summary = (epDict["summary"] as? String) ?? ""
            let topics = (epDict["topics"] as? [String]) ?? []
            let decisions = (epDict["decisions"] as? [String]) ?? []
            let actions = (epDict["action_items"] as? [String]) ?? []
            let salience: Double? =
                (epDict["salience"] as? Double)
                ?? (epDict["salience"] as? String).flatMap(Double.init)
            if !summary.isEmpty {
                result.episode = DistillResult.EpisodeData(
                    summary: summary,
                    topics: topics,
                    decisions: decisions,
                    actionItems: actions,
                    salience: salience
                )
            }
        }

        if let entities = dict["entities"] as? [String] {
            result.entities = entities.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }

        if let pinned = dict["pinned_candidates"] as? [[String: Any]] {
            result.pinnedCandidates = pinned.compactMap { obj in
                guard let content = obj["content"] as? String, !content.isEmpty else { return nil }
                let salience: Double? =
                    (obj["salience"] as? Double)
                    ?? (obj["salience"] as? String).flatMap(Double.init)
                let tags: [String]
                if let arr = obj["tags"] as? [String] {
                    tags = arr
                } else if let single = obj["tags"] as? String {
                    tags = [single]
                } else {
                    tags = []
                }
                return DistillResult.PinnedCandidate(
                    content: content,
                    salience: salience,
                    tags: tags,
                    key: PinnedFactKey.normalize(obj["key"] as? String),
                    turns: withTurns ? obj["turns"] as? [Int] : nil
                )
            }
        }

        if let facts = dict["identity_facts"] as? [String] {
            result.identityFacts = facts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        } else if withTurns, let facts = dict["identity_facts"] as? [[String: Any]] {
            for fact in facts {
                let content = (fact["content"] as? String ?? "").trimmingCharacters(in: .whitespaces)
                guard !content.isEmpty else { continue }
                result.identityFacts.append(content)
                result.identityTurns[content] = fact["turns"] as? [Int]
            }
        }

        return result
    }

    nonisolated func stripPreamble(_ response: String) -> String {
        var text = response.trimmingCharacters(in: .whitespacesAndNewlines)

        let preamblePatterns = [
            #"^(?:certainly|sure|of course|here(?:'s| is| are))[!.,:]?\s*"#,
            #"^here is (?:a |the )?(?:profile|description|summary)[^:]*:\s*"#,
        ]
        for pattern in preamblePatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(text.startIndex..., in: text)
                if let match = regex.firstMatch(in: text, range: range) {
                    let matchEnd = Range(match.range, in: text)!.upperBound
                    text = String(text[matchEnd...]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        return text
    }

    // MARK: - Processing Log Helper

    private func logProcessing(
        agentId: String,
        taskType: String,
        model: String,
        status: String,
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        durationMs: Int = 0,
        details: String? = nil
    ) {
        do {
            try db.insertProcessingLog(
                agentId: agentId,
                taskType: taskType,
                model: model,
                status: status,
                details: details,
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                durationMs: durationMs
            )
        } catch {
            MemoryLogger.service.warning("Failed to write processing log: \(error)")
        }
    }
}
