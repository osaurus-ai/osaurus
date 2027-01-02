//
//  MemoryDiagnosticsViews.swift
//  osaurus
//
//  All view-builders + helpers used by the Memory > Diagnostics card.
//  Moved out of `MemoryView.swift` so the parent file stays focused on
//  identity / agents / configuration / data-loading concerns. The
//  `@State` variables that drive these views still live on `MemoryView`
//  itself — this file is purely presentation + lightweight orchestration.
//
//  Layout:
//   * `diagnosticsSection`           — card + alert wiring
//   * Backfill banners + `runBackfill`
//   * Probe banner + `runBufferProbe`
//   * Pipeline-state group + headline
//   * Per-agent memory list
//   * Recent processing log list
//   * Shared `diagnosticBanner` + `diagnosticRow` chrome
//

import SwiftUI

extension MemoryView {
    // MARK: - Section

    /// Surfaces the actual write-pipeline state. The fastest way to
    /// localise "memory not building" to one of:
    ///   * `bufferTurn` never called      → pending = 0, log empty
    ///   * buffered but never distilled   → pending > 0, log empty
    ///   * distill running but skipping   → log full of "skipped" rows
    ///   * distill calling an unhealthy model → log full of "error" rows
    var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: theme.space.s16) {
            pipelineCard
            perAgentMemoryCard
            recentProcessingLogCard
        }
        .themedAlert(
            L("Backfill chat history?"),
            isPresented: $showBackfillConfirm,
            message:
                L(
                    "This walks every chat session in your history, buffers their turns into pending_signals, then runs distillation. It can take a while if you have hundreds of sessions — each one is a single LLM call against your core model. Already-distilled sessions are skipped."
                ),
            primaryButton: .primary(L("Start backfill")) { runBackfill() },
            secondaryButton: .cancel(L("Cancel"))
        )
        .themedAlert(
            L("Reset memory store?"),
            isPresented: $showMemoryResetConfirm,
            message:
                L(
                    "The unreadable database is moved to ~/.osaurus/quarantine/ (never deleted) and a fresh, empty memory store is created so memory and search work again. Distilled facts and episodes in the old file stay in quarantine — export a plaintext backup first if you might recover the key."
                ),
            primaryButton: .destructive(L("Reset store")) { runMemoryRecovery(reset: true) },
            secondaryButton: .cancel(L("Cancel"))
        )
    }

    /// Top diagnostics card: an at-a-glance health headline, then the
    /// write-pipeline state split into "Status" (config gates that decide
    /// whether the pipeline can run) and "Activity" (throughput counters).
    /// The backfill / probe actions live in the card header and surface
    /// their progress inline.
    private var pipelineCard: some View {
        SettingsSection(
            title: "Pipeline"
        ) {
            SettingsButton(.secondary, backfillButtonTitle, icon: "tray.and.arrow.down", size: .compact) {
                showBackfillConfirm = true
            }
            .disabled(backfillRunning || !config.enabled)

            SettingsButton(.secondary, probeBufferRunning ? "Probing..." : "Test buffer", icon: "syringe", size: .compact) {
                runBufferProbe()
            }
            .disabled(probeBufferRunning)
        } content: {
            VStack(alignment: .leading, spacing: theme.space.s14) {
                pipelineHeadlineBanner

                if backfillRunning {
                    backfillProgressBanner
                } else if let backfillSummary {
                    backfillSummaryBanner(backfillSummary)
                }
                if let probeBufferResult {
                    bufferProbeResultBanner(probeBufferResult)
                }

                diagnosticSubsection(L("Status")) {
                    statusRows
                }

                ThemeHairlineDivider()

                diagnosticSubsection(L("Activity")) {
                    activityRows
                }
            }
        }
    }

    /// At-a-glance pipeline health derived from `diagnosticHeadline()`.
    /// Replaces the old collapsed one-liner now that diagnostics is its
    /// own always-expanded tab.
    private var pipelineHeadlineBanner: some View {
        let summary = diagnosticHeadline()
        return HStack(spacing: theme.space.s8) {
            Circle()
                .fill(summary.color)
                .frame(width: 8, height: 8)
            Text(summary.text)
                .font(SettingsFont.compactLabel)
                .foregroundColor(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(theme.space.s8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.tinted(summary.color))
    }

    /// Uppercase sub-header + grouped content, matching the per-agent /
    /// recent-activity section chrome used elsewhere in this tab.
    @ViewBuilder
    private func diagnosticSubsection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            Text(title)
                .font(SettingsFont.compactLabel)
                .foregroundColor(theme.text.tertiary)
            content()
        }
    }

    // MARK: - Backfill

    var backfillButtonTitle: String {
        guard backfillRunning else { return L("Backfill history") }
        switch backfillProgress.stage {
        case .buffering: return L("Buffering...")
        case .distilling: return L("Distilling...")
        case .done, .cancelled: return L("Backfilling...")
        }
    }

    var backfillProgressBanner: some View {
        let p = backfillProgress
        let stageText: String
        switch p.stage {
        case .buffering:
            stageText =
                "Buffering session \(p.sessionsProcessed + p.sessionsSkipped)/\(p.sessionsTotal)"
        case .distilling:
            stageText =
                "Distilling \(p.sessionsProcessed) buffered session\(p.sessionsProcessed == 1 ? "" : "s")..."
        case .done, .cancelled:
            stageText = "Wrapping up..."
        }
        return HStack(alignment: .top, spacing: theme.space.s10) {
            SettingsSpinner()
            SettingsRowText(compact: true) {
                Text(stageText)
            } description: {
                if let title = p.lastSessionTitle, !title.isEmpty {
                    Text(localized: "Last: \(title)")
                        .lineLimit(1)
                }
                Text(
                    "buffered \(p.turnsBuffered) turn\(p.turnsBuffered == 1 ? "" : "s") · skipped \(p.sessionsSkipped) session\(p.sessionsSkipped == 1 ? "" : "s")"
                )
            }
            Spacer()
            Button {
                backfillTask?.cancel()
            } label: {
                StatusChip(L("Cancel"), tone: .error)
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(theme.space.s8)
        .settingsChrome(.selected)
    }

    func backfillSummaryBanner(_ message: String) -> some View {
        diagnosticBanner(
            icon: "checkmark.circle.fill",
            iconColor: theme.status.success.foreground,
            text: message,
            monospaced: false,
            onDismiss: { backfillSummary = nil }
        )
    }

    func runBackfill() {
        guard !backfillRunning else { return }
        backfillRunning = true
        backfillSummary = nil
        backfillProgress = MemoryBackfillProgress()
        backfillTask = Task.detached {
            let final = await MemoryService.shared.backfillFromChatHistory(
                distillAfterBuffering: true
            ) { snapshot in
                backfillProgress = snapshot
            }
            await MainActor.run {
                backfillSummary = Self.summarize(backfill: final)
                backfillRunning = false
                loadData()
            }
        }
    }

    private static func summarize(backfill final: MemoryBackfillProgress) -> String {
        let sessions =
            final.sessionsProcessed == 1
            ? L("1 session")
            : L("\(final.sessionsProcessed) sessions")
        let turns =
            final.turnsBuffered == 1
            ? L("1 turn")
            : L("\(final.turnsBuffered) turns")
        switch final.stage {
        case .cancelled:
            return L(
                "Backfill cancelled after \(sessions) — \(turns) buffered. Run 'Distill pending' to drain them."
            )
        default:
            return L(
                "Backfill complete: \(sessions) buffered (\(turns)), \(final.sessionsSkipped) skipped. Distillation finished."
            )
        }
    }

    // MARK: - Probe

    func bufferProbeResultBanner(_ outcome: BufferProbeOutcome) -> some View {
        diagnosticBanner(
            icon: outcome.isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
            iconColor: outcome.isSuccess ? theme.status.success.foreground : theme.status.warning.foreground,
            text: outcome.displayText,
            monospaced: true,
            onDismiss: { probeBufferResult = nil }
        )
    }

    func runBufferProbe() {
        guard !probeBufferRunning else { return }
        probeBufferRunning = true
        probeBufferResult = nil
        Task.detached {
            let outcome = await MemoryDiagnostics.runBufferProbe()
            await MainActor.run {
                probeBufferResult = outcome
                probeBufferRunning = false
                loadData()
            }
        }
    }

    // MARK: - Pipeline state

    /// Configuration gates that decide whether the pipeline can run at
    /// all: global enable, DB health, extraction mode, and core model.
    @ViewBuilder
    var statusRows: some View {
        diagnosticRow(
            label: "Memory enabled",
            value: config.enabled ? L("yes") : L("no"),
            statusColor: config.enabled ? theme.status.success.foreground : theme.status.error.foreground
        )
        memoryDBStatusRow
        diagnosticRow(
            label: "Extraction mode",
            value: extractionModeDescription(config.extractionMode),
            statusColor: config.extractionMode == .sessionEnd
                ? theme.status.success.foreground : theme.status.warning.foreground,
            detail: config.extractionMode == .manual
                ? L("Manual mode never auto-distills. Use 'Distill pending' or set to sessionEnd.")
                : nil
        )
        diagnosticRow(
            label: "Core model",
            value: coreModelStatusText(coreModelStatus),
            statusColor: coreModelStatusColor(coreModelStatus),
            detail: coreModelStatusDetail(coreModelStatus)
        )
    }

    // MARK: - Memory DB health + recovery

    /// The "Memory DB open" row. When closed, it classifies the *real*
    /// cause (key-locked vs corrupt vs migration, via `PersistenceHealth`)
    /// instead of the old generic string, and offers in-place recovery —
    /// Retry the open, or Reset (quarantine + recreate) the store.
    @ViewBuilder
    var memoryDBStatusRow: some View {
        if memoryDBOpen {
            diagnosticRow(label: "Memory DB open", value: L("yes"), statusColor: theme.status.success.foreground)
        } else {
            let issue = PersistenceHealth.shared.storeIssue(
                for: StorageRecoveryService.Store.memory.rawValue
            )
            VStack(alignment: .leading, spacing: theme.space.s8) {
                diagnosticRow(
                    label: "Memory DB open",
                    value: L("no"),
                    statusColor: theme.status.error.foreground,
                    detail: memoryDBFailureDetail(issue)
                )
                memoryRecoveryControls
            }
        }
    }

    /// Plain-language cause for a closed memory DB, derived from the
    /// classified `StorageStoreIssue` and the database's last open error.
    private func memoryDBFailureDetail(_ issue: StorageStoreIssue?) -> String {
        let cause: String
        switch issue?.kind {
        case .locked:
            cause = L(
                "The storage encryption key is unavailable on this Mac (Keychain reset, app re-sign, or migration without iCloud Keychain). Your encrypted memory can't be unlocked with the current key."
            )
        case .corrupt:
            cause = L(
                "The database file is unreadable — it may be corrupt or was encrypted with a different key."
            )
        case .migration:
            cause = L(
                "A schema migration failed, so the database couldn't be upgraded to this build's format."
            )
        case .forwardVersion:
            // Your memories are fine. Say so first: the previous copy read as
            // a fault and the offered remedy was Reset, which would have
            // destroyed exactly the data the user came here worried about.
            cause = L(
                "Your memories are intact. This database was written by a newer version of Osaurus, and this build is older than the format it uses. Update Osaurus to open it again, and don't reset the store."
            )
        case .unknown:
            cause = L("The memory database failed to open for an unrecognized reason.")
        case .none:
            cause = L(
                "The memory database isn't open. It may still be initializing, or it failed silently — try Retry."
            )
        }
        let underlying = issue?.message ?? MemoryDatabase.shared.lastOpenErrorDescription
        if let underlying, !underlying.isEmpty {
            return cause + "\n\n" + L("Details: \(underlying)")
        }
        return cause
    }

    /// Retry / Reset buttons shown under a closed memory DB row.
    private var memoryRecoveryControls: some View {
        HStack(spacing: theme.space.s8) {
            recoveryButton(
                title: L("Retry open"),
                icon: "arrow.clockwise",
                tint: theme.action.primary.default.background,
                disabled: memoryRecoveryRunning
            ) {
                runMemoryRecovery(reset: false)
            }
            recoveryButton(
                title: L("Reset store…"),
                icon: "trash",
                tint: theme.status.error.foreground,
                disabled: memoryRecoveryRunning
            ) {
                showMemoryResetConfirm = true
            }
            if memoryRecoveryRunning {
                SettingsSpinner()
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, theme.space.s16)
    }

    private func recoveryButton(
        title: String,
        icon: String,
        tint: Color,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            StatusChip(title, tint: tint, icon: icon)
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(disabled)
    }

    /// Run a recovery action against the memory store off the main actor,
    /// then refresh diagnostics so the row reflects the new state.
    func runMemoryRecovery(reset: Bool) {
        guard !memoryRecoveryRunning else { return }
        memoryRecoveryRunning = true
        Task {
            if reset {
                let dest = await StorageRecoveryService.shared.resetStore(.memory)
                await MainActor.run {
                    if let dest {
                        showToast(L("Memory store reset. Old file kept at \(dest.lastPathComponent)."))
                    } else {
                        showToast(L("Memory store reset."))
                    }
                }
            } else {
                let ok = await StorageRecoveryService.shared.retryStore(.memory)
                await MainActor.run {
                    showToast(
                        ok ? L("Memory database reopened.") : L("Still can't open memory — try Reset."),
                        isError: !ok
                    )
                }
            }
            await MainActor.run {
                memoryRecoveryRunning = false
                loadData()
            }
        }
    }

    /// Throughput counters that show whether turns are flowing through the
    /// pipeline: pending signals, episodes, pinned facts, live chat,
    /// distill queue, and buffer telemetry.
    @ViewBuilder
    var activityRows: some View {
        diagnosticRow(
            label: "Pending signals",
            value:
                L(
                    "\(pendingSignals.totalSignals) pending · \(pendingSignals.processedSignals) processed · \(pendingSignals.deadLetteredSignals) dead · \(pendingSignals.allTimeSignals) all-time"
                ),
            statusColor: pendingSignalsStatusColor,
            detail: pendingSignalsStatusDetail
        )
        // Inline drain: the banner used to point at a button on a
        // different tab (Identity). Offer the action right where the
        // backlog is reported.
        if pendingSignals.totalSignals > 0 {
            HStack {
                Spacer()
                Button(action: runDistillPending) {
                    HStack(spacing: theme.space.s6) {
                        Image(systemName: "wand.and.stars")
                            .glyphSize(.footnote)
                        Text(isDistilling ? L("Distilling...") : L("Distill pending"))
                            .font(SettingsFont.compactLabel)
                    }
                }
                .assignedSettingsButtonStyle()
                .disabled(isDistilling || !config.enabled)
                .localizedHelp("Distill buffered turns now, loading the core model if needed")
            }
        }
        if pendingSignals.deadLetteredSignals > 0 {
            HStack {
                Spacer()
                Button(action: runRetryDeadLettered) {
                    HStack(spacing: theme.space.s6) {
                        Image(systemName: "arrow.clockwise")
                            .glyphSize(.footnote)
                        Text(isDistilling ? L("Distilling...") : L("Retry failed sessions"))
                            .font(SettingsFont.compactLabel)
                    }
                }
                .assignedSettingsButtonStyle()
                .disabled(isDistilling || !config.enabled)
                .localizedHelp("Distill the sessions that hit the retry cap again, loading the core model if needed")
            }
        }
        diagnosticRow(
            label: "Distillation results",
            value:
                L(
                    "\(processingStats.successCount) ok · \(processingStats.skippedCount) skipped · \(processingStats.errorCount) err · \(processingStats.emptyCount) empty · \(processingStats.deadLetterCount) dead"
                ),
            statusColor: processingResultsStatusColor,
            detail: processingResultsDetail
        )
        diagnosticRow(
            label: "Episodes",
            value: "\(totalEpisodes)",
            statusColor: totalEpisodes == 0 ? theme.status.error.foreground : theme.status.success.foreground
        )
        diagnosticRow(
            label: "Pinned facts",
            value: "\(totalPinned)",
            statusColor: totalPinned == 0 ? theme.text.tertiary : theme.status.success.foreground
        )
        // The two coordinators added in 2026-05 to make
        // distillation safe on heavy MLX core models. "Live chat"
        // shows whether ChatEngine has any in-flight generation;
        // "Distill queue" shows the DistillationCoordinator's
        // single-flight depth + whether a body is executing right
        // now. Together they explain "why is my distillation
        // pausing?" without the user needing to read logs.
        diagnosticRow(
            label: "Live chat",
            value: chatActive ? L("active") : L("idle"),
            statusColor: chatActive ? theme.status.warning.foreground : theme.status.success.foreground,
            detail: chatActive
                ? L(
                    """
                    Background distillation is paused while a chat \
                    generation is streaming — they share GPU/unified memory.
                    """
                )
                : nil
        )
        diagnosticRow(
            label: "Distill queue",
            value: distillQueueValueText,
            statusColor: distillQueueStatusColor
        )
        bufferTelemetryRow
    }

    private var distillQueueValueText: String {
        let q = distillSnapshot.queued
        let activeMarker = distillSnapshot.active ? L("running") : L("idle")
        if q == 0 { return L("0 queued · \(activeMarker)") }
        return L("\(q) queued · \(activeMarker)")
    }

    private var distillQueueStatusColor: Color {
        if distillSnapshot.active { return theme.status.info.foreground }
        if distillSnapshot.queued > 0 { return theme.status.warning.foreground }
        return theme.text.tertiary
    }

    private var pendingSignalsStatusColor: Color {
        if pendingSignals.deadLetteredSignals > 0 {
            return deadLetterNeedsAttention ? theme.status.error.foreground : theme.status.warning.foreground
        }
        if pendingSignals.allTimeSignals == 0 { return theme.status.error.foreground }
        if pendingSignals.totalSignals == 0 { return theme.status.success.foreground }
        return theme.status.warning.foreground
    }

    private var pendingSignalsStatusDetail: String? {
        if pendingSignals.deadLetteredSignals > 0 {
            if !deadLetterNeedsAttention {
                return
                    L(
                        """
                        Some older buffered turns were dead-lettered after retry failures, \
                        but later distillation has succeeded.
                        """
                    )
            }
            return
                L(
                    """
                    Some buffered turns hit the retry cap and were dead-lettered. \
                    Check Recent Activity for the failing reason, fix the \
                    model/configuration problem, then choose Retry failed sessions.
                    """
                )
        }
        if pendingSignals.allTimeSignals == 0 {
            return
                L(
                    """
                    No turns have ever reached the database. The chat code \
                    never calls bufferTurn for this install — see Buffer Telemetry below.
                    """
                )
        }
        if pendingSignals.totalSignals == 0 {
            return
                L(
                    """
                    All buffered turns have been distilled (or purged). \
                    The pipeline is healthy when episodes are growing.
                    """
                )
        }
        return
            L(
                """
                Buffered turns are waiting to be distilled. They drain \
                automatically the next time the core model is loaded, or \
                you can distill them now.
                """
            )
    }

    private var processingResultsStatusColor: Color {
        if deadLetterNeedsAttention { return theme.status.error.foreground }
        if processingErrorNeedsAttention { return theme.status.error.foreground }
        if processingEmptyNeedsAttention { return theme.status.warning.foreground }
        if processingStats.skippedCount > 0 && processingStats.successCount == 0 { return theme.status.warning.foreground }
        if processingStats.successCount > 0 { return theme.status.success.foreground }
        return theme.text.tertiary
    }

    private var processingResultsDetail: String? {
        if deadLetterNeedsAttention {
            return L("At least one session exceeded the distillation retry cap and stopped retrying.")
        }
        if processingErrorNeedsAttention {
            return L("Recent distillation attempts are failing. Check Recent Activity for the error details.")
        }
        if processingEmptyNeedsAttention {
            return L("The model ran but returned no usable episode for at least one session.")
        }
        if processingStats.skippedCount > 0 && processingStats.successCount == 0 {
            return L("Distillation has only skipped so far; common causes are no core model, model unavailable, or not resident.")
        }
        return nil
    }

    private var latestProcessingStatus: String? {
        recentLogs.first?.status.lowercased()
    }

    private var processingHasNoSuccessOrEpisode: Bool {
        processingStats.successCount == 0 && totalEpisodes == 0
    }

    private var processingErrorNeedsAttention: Bool {
        processingStats.errorCount > 0
            && (latestProcessingStatus == "error" || processingHasNoSuccessOrEpisode)
    }

    private var processingEmptyNeedsAttention: Bool {
        processingStats.emptyCount > 0 && processingHasNoSuccessOrEpisode
    }

    private var deadLetterNeedsAttention: Bool {
        (processingStats.deadLetterCount > 0 || pendingSignals.deadLetteredSignals > 0)
            && (latestProcessingStatus == "dead_letter" || processingHasNoSuccessOrEpisode)
    }

    private var bufferTelemetryRow: some View {
        let t = bufferTelemetry
        let valueText: String
        let detail: String?
        let color: Color
        if t.attempts == 0 {
            valueText = L("0 attempts since launch")
            detail =
                L(
                    """
                    MemoryService.bufferTurn has not been invoked since the app started. \
                    The chat finalization path isn't reaching it — likely an upstream gate \
                    (per-agent disableMemory, hasContent=false, or a non-default chat path).
                    """
                )
            color = theme.status.error.foreground
        } else if t.insertSuccesses == 0 {
            let buckets = [
                t.earlyReturnsEmptyMessage > 0 ? "\(t.earlyReturnsEmptyMessage) empty msg" : nil,
                t.earlyReturnsDisabled > 0 ? "\(t.earlyReturnsDisabled) memory off" : nil,
                t.insertFailures > 0 ? "\(t.insertFailures) insert err" : nil,
            ]
            .compactMap { $0 }
            .joined(separator: ", ")
            valueText = "\(t.attempts) attempts, 0 successes"
            detail =
                "bufferTurn ran but every call bailed (\(buckets.isEmpty ? "no breakdown" : buckets))."
                + (t.lastError.map { " Last error: \($0)" } ?? "")
            color = theme.status.warning.foreground
        } else {
            valueText = "\(t.insertSuccesses)/\(t.attempts) successful"
            detail = nil
            color = theme.status.success.foreground
        }
        return diagnosticRow(
            label: "Buffer telemetry (this run)",
            value: valueText,
            statusColor: color,
            detail: detail
        )
    }

    // MARK: - Per-agent memory

    var perAgentMemoryCard: some View {
        SettingsSection(
            title: "Per-Agent Memory",
            caption: agentManager.agents.isEmpty ? nil : "\(agentManager.agents.count)"
        ) {
            if agentManager.agents.isEmpty {
                Text("No agents configured. Create an agent first.", bundle: .module)
                    .font(SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
                    .padding(.vertical, theme.space.s2)
            } else {
                VStack(alignment: .leading, spacing: theme.space.s6) {
                    ForEach(agentManager.agents, id: \.id) { agent in
                        perAgentMemoryRow(agent)
                    }
                }
            }
        }
    }

    private func perAgentMemoryRow(_ agent: Agent) -> some View {
        let globalDisabled = !config.enabled
        let perAgentDisabled = !agent.memoryEnabled
        let isOff = globalDisabled || perAgentDisabled
        let stateText: String
        let stateColor: Color
        if globalDisabled {
            stateText = "off (global)"
            stateColor = theme.status.error.foreground
        } else if perAgentDisabled {
            stateText = "off (this agent)"
            stateColor = theme.status.warning.foreground
        } else {
            stateText = "on"
            stateColor = theme.status.success.foreground
        }
        let canEnableHere = perAgentDisabled && !agent.isBuiltIn
        return HStack(spacing: theme.space.s10) {
            Circle()
                .fill(stateColor)
                .frame(width: 7, height: 7)
            Text(agent.displayName)
                .font(SettingsFont.compactLabel)
                .foregroundColor(theme.text.primary)
                .lineLimit(1)
            Spacer()
            Text(LocalizedStringKey(stateText), bundle: .module)
                .font(SettingsFont.rowDescription)
                .foregroundColor(stateColor)
            if canEnableHere {
                Button {
                    enableMemory(for: agent)
                } label: {
                    StatusChip(L("Enable"), tone: .accent)
                }
                .buttonStyle(PlainButtonStyle())
            } else if globalDisabled, isOff {
                Text("toggle below", bundle: .module)
                    .font(SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
            }
        }
        .padding(.vertical, theme.space.s2)
    }

    func enableMemory(for agent: Agent) {
        guard !agent.isBuiltIn else { return }
        var updated = agent
        updated.memoryEnabled = true
        agentManager.update(updated)
        showToast(L("Memory enabled for \(agent.displayName)"))
    }

    // MARK: - Recent processing log

    var recentProcessingLogCard: some View {
        SettingsSection(
            title: "Recent Activity",
            caption: recentLogs.isEmpty ? nil : "\(recentLogs.count)"
        ) {
            if recentLogs.isEmpty {
                Text(
                    "No processing log entries yet. If you've been chatting, the distill pipeline never reached the model.",
                    bundle: .module
                )
                .font(SettingsFont.rowDescription)
                .foregroundColor(theme.text.tertiary)
                .padding(.vertical, theme.space.s2)
            } else {
                VStack(alignment: .leading, spacing: theme.space.s0) {
                    ForEach(recentLogs) { row in
                        processingLogRow(row)
                        if row.id != recentLogs.last?.id {
                            ThemeHairlineDivider()
                        }
                    }
                }
            }
        }
    }

    private func processingLogRow(_ row: ProcessingLogRow) -> some View {
        HStack(spacing: theme.space.s8) {
            StatusChip(processingLogStatusBadge(row.status), tint: processingLogStatusColor(row.status))
            VStack(alignment: .leading, spacing: theme.space.s2) {
                HStack(spacing: theme.space.s6) {
                    Text(row.taskType)
                        .font(SettingsFont.smallLabel)
                        .foregroundColor(theme.text.primary)
                    if let model = row.model, !model.isEmpty {
                        Text("·")
                            .font(SettingsFont.rowDescription)
                            .foregroundColor(theme.text.tertiary)
                        Text(model)
                            .font(SettingsFont.rowDescription)
                            .foregroundColor(theme.text.secondary)
                            .lineLimit(1)
                    }
                }
                if let details = row.details, !details.isEmpty {
                    Text(details)
                        .font(SettingsFont.footnote)
                        .foregroundColor(theme.text.tertiary)
                        .lineLimit(2)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: theme.space.s2) {
                Text(MemoryView.formatRelativeDate(row.createdAt))
                    .font(SettingsFont.footnote)
                    .foregroundColor(theme.text.tertiary)
                if let ms = row.durationMs, ms > 0 {
                    Text("\(ms)ms")
                        .font(SettingsFont.footnote)
                        .foregroundColor(theme.text.tertiary)
                }
            }
        }
        .padding(.vertical, theme.space.s4)
    }

    // MARK: - Shared chrome

    /// Single shared banner (icon + text + dismiss "x" on a tertiary
    /// background). Used by the buffer-probe outcome AND the backfill
    /// summary; the only knobs are the icon, the icon tint, and whether
    /// to render the body in monospaced text (probe banner attaches a
    /// multi-line schema dump on `SQLITE_CONSTRAINT` failures).
    @ViewBuilder
    func diagnosticBanner(
        icon: String,
        iconColor: Color,
        text: String,
        monospaced: Bool,
        onDismiss: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .top, spacing: theme.space.s10) {
            Image(systemName: icon)
                .glyphSize(.body, weight: .medium)
                .foregroundColor(iconColor)
            Text(text)
                .font(monospaced ? SettingsFont.monoSmall : SettingsFont.rowDescription)
                .foregroundColor(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer()
            SettingsIconButton("xmark", help: "Dismiss", size: .compact, action: onDismiss)
        }
        .padding(theme.space.s8)
        .settingsChrome(.inset)
    }

    private func diagnosticRow(
        label: String,
        value: String,
        statusColor: Color,
        detail: String? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s2) {
            HStack(spacing: theme.space.s10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                Text(LocalizedStringKey(label), bundle: .module)
                    .font(SettingsFont.compactLabel)
                    .foregroundColor(theme.text.secondary)
                Spacer()
                Text(value)
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.text.primary)
                    .lineLimit(1)
            }
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
                    .padding(.leading, theme.space.s16)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Status helpers

    private func extractionModeDescription(_ mode: MemoryExtractionMode) -> String {
        switch mode {
        case .sessionEnd: return L("session-end (default)")
        case .manual: return L("manual")
        }
    }

    private func coreModelStatusText(_ status: CoreModelStatus) -> String {
        switch status {
        case .unset: return L("unset")
        case .available(let modelId, _, _): return "\(modelId) (available)"
        case .unavailable(let modelId, _): return "\(modelId) (unavailable)"
        case .breakerOpen(let modelId, _): return "\(modelId ?? "unset") (breaker open)"
        }
    }

    private func coreModelStatusColor(_ status: CoreModelStatus) -> Color {
        switch status {
        case .available: return theme.status.success.foreground
        case .unset, .unavailable: return theme.status.error.foreground
        case .breakerOpen: return theme.status.warning.foreground
        }
    }

    private func coreModelStatusDetail(_ status: CoreModelStatus) -> String? {
        switch status {
        case .unset:
            return L("Distillation is silently disabled. Pick a Core Model in Models → Model Defaults.")
        case .unavailable(_, let reason):
            return reason
        case .breakerOpen(_, let until):
            let secs = max(1, Int(until.timeIntervalSinceNow))
            return
                "Cooling down for ~\(secs)s after consecutive failures. Titles and follow-ups run on your active chat model meanwhile; distillation waits, then the next call probes the core model."
        case .available:
            return nil
        }
    }

    private func processingLogStatusBadge(_ status: String) -> String {
        switch status.lowercased() {
        case "success": return L("OK")
        case "error": return L("ERR")
        case "empty": return L("NIL")
        case "skipped": return L("SKP")
        case "dead_letter": return L("DED")
        default: return status.uppercased()
        }
    }

    private func processingLogStatusColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "success": return theme.status.success.foreground
        case "error": return theme.status.error.foreground
        case "empty": return theme.status.warning.foreground
        case "skipped": return theme.text.tertiary
        case "dead_letter": return theme.status.error.foreground
        default: return theme.status.info.foreground
        }
    }

    // MARK: - Headline

    struct DiagnosticHeadline {
        let text: String
        let color: Color
    }

    func diagnosticHeadline() -> DiagnosticHeadline {
        if !config.enabled {
            return DiagnosticHeadline(text: L("Memory disabled globally."), color: theme.status.error.foreground)
        }
        if case .unavailable = coreModelStatus {
            return DiagnosticHeadline(text: L("Core model unavailable."), color: theme.status.error.foreground)
        }
        if case .unset = coreModelStatus {
            return DiagnosticHeadline(text: L("Core model not configured."), color: theme.status.error.foreground)
        }
        if pendingSignals.totalSignals == 0 && totalEpisodes == 0 {
            if deadLetterNeedsAttention {
                return DiagnosticHeadline(text: L("Memory signals dead-lettered after repeated failures."), color: theme.status.error.foreground)
            }
            if processingErrorNeedsAttention {
                return DiagnosticHeadline(text: L("Distillation is failing before writing episodes."), color: theme.status.error.foreground)
            }
            if processingEmptyNeedsAttention {
                return DiagnosticHeadline(text: L("Distillation ran but produced no usable episode."), color: theme.status.warning.foreground)
            }
            if processingStats.skippedCount > 0 && processingStats.successCount == 0 {
                return DiagnosticHeadline(text: L("Turns reached memory, but distillation is skipping."), color: theme.status.warning.foreground)
            }
            return DiagnosticHeadline(
                text: L("No buffered turns and no episodes — check per-agent memory."),
                color: theme.status.warning.foreground
            )
        }
        if pendingSignals.totalSignals > 0 && latestProcessingStatus != "success" {
            if let latest = recentLogs.first {
                switch latest.status.lowercased() {
                case "error":
                    return DiagnosticHeadline(text: L("Buffered turns are blocked by a distillation error."), color: theme.status.error.foreground)
                case "dead_letter":
                    return DiagnosticHeadline(text: L("Buffered turns reached the retry cap."), color: theme.status.error.foreground)
                case "empty":
                    return DiagnosticHeadline(text: L("Latest distillation produced no usable episode."), color: theme.status.warning.foreground)
                case "skipped":
                    return DiagnosticHeadline(text: L("Buffered turns are pending because distillation skipped."), color: theme.status.warning.foreground)
                default:
                    break
                }
            }
            return DiagnosticHeadline(
                text: L("\(pendingSignals.totalSignals) buffered turns waiting on distillation."),
                color: theme.status.warning.foreground
            )
        }
        return DiagnosticHeadline(text: L("Pipeline healthy."), color: theme.status.success.foreground)
    }
}
