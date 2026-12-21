//
//  LiveActivitySection.swift
//  osaurus
//
//  Read-only "what is the engine doing right now" card. Pulls the
//  aggregated `BatchEngine` snapshot from `MLXBatchAdapter` every two
//  seconds while the user is on the Settings tab.
//

import SwiftUI

struct LiveActivitySection: View {
    @State private var snapshot: BatchDiagnosticsSnapshot?
    @State private var effectiveGeneration:
        [String: MLXBatchAdapter.EffectiveGenerationSettings] = [:]
    /// What the adaptive MTP controller ACTUALLY settled on last turn, per
    /// model. Completion-time, so it explains the common surprise — asking for
    /// depth 3 and getting depth 1 because acceptance collapsed — that the
    /// load-scoped MTP section (a request, not a result) cannot show.
    @State private var lastMTP: [String: MTPStatsSummary] = [:]
    @State private var loadedModels: [ModelRuntime.ModelCacheSummary] = []
    @State private var inferenceActivities: [InferenceActivitySnapshot] = []
    @State private var refreshTimer: Timer?
    @Environment(\.theme) private var theme

    var body: some View {
        ServerSettingsCard(
            section: .liveActivity,
            status: .engineReady,
            blurb:
                "Live inference readout across every loaded local model (vMLX and TREX). Refreshes every 2 seconds.",
            spacing: theme.space.s16
        ) {
            if snapshot != nil || loadedModels.isEmpty {
                BatchDiagnosticsView(snapshot: snapshot)
            }

            if !loadedModels.isEmpty {
                residentModelsReadout
            }

            inferenceActivityReadout

            if !effectiveGeneration.isEmpty {
                effectiveSamplerReadout
            }

            if !lastMTP.isEmpty {
                mtpRuntimeReadout
            }
        }
        .onAppear { start() }
        .onDisappear { stop() }
        .onReceive(NotificationCenter.default.publisher(for: .modelRuntimeResidencyChanged)) { _ in
            refresh()
        }
    }

    private var residentModelsReadout: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            Text(L("Resident models"))
                .font(SettingsFont.smallLabel)
                .foregroundColor(theme.text.secondary)

            ForEach(loadedModels, id: \.name) { item in
                HStack(alignment: .center, spacing: theme.space.s8) {
                    VStack(alignment: .leading, spacing: theme.space.s2) {
                        HStack(spacing: theme.space.s6) {
                            Text(verbatim: item.name)
                                .font(SettingsFont.smallLabel)
                                .foregroundColor(theme.text.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let engine = Self.engineBadgeText(for: item) {
                                StatusChip(
                                    engine,
                                    tone: engine.caseInsensitiveCompare("TREX") == .orderedSame ? .info : .neutral
                                )
                            }
                            if item.isCurrent {
                                StatusChip(L("Active"), tone: .success, showsDot: true)
                            }
                            if let spec = Self.speculationBadgeText(for: item) {
                                StatusChip(spec, tone: .accent, icon: "hare")
                            }
                        }
                        Text(verbatim: Self.residentDetailLine(for: item))
                            .font(SettingsFont.footnote.monospacedDigit())
                            .foregroundColor(theme.text.tertiary)
                            .textSelection(.enabled)
                    }
                    Spacer()
                }
                .padding(.horizontal, theme.space.s8)
                .padding(.vertical, theme.space.s6)
                .settingsChrome(.inset)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func engineBadgeText(for item: ModelRuntime.ModelCacheSummary) -> String? {
        guard let label = item.engineLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
            !label.isEmpty
        else { return nil }
        return label
    }

    private static func speculationBadgeText(for item: ModelRuntime.ModelCacheSummary) -> String? {
        guard let raw = item.draftStrategyDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        else { return nil }
        let lower = raw.lowercased()
        if lower == "none" || lower == "off" || lower == "disabled" {
            return nil
        }
        if lower.hasPrefix("trex:") {
            let suffix = raw.dropFirst("trex:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            let suffixLower = suffix.lowercased()
            if suffixLower.isEmpty || suffixLower == "none" || suffixLower == "off"
                || suffixLower == "disabled" || suffixLower == "auto" || suffixLower == "ar"
            {
                return nil
            }
            return suffixLower == "auto" ? "Spec" : suffix
        }
        return raw
    }

    private static func residentDetailLine(for item: ModelRuntime.ModelCacheSummary) -> String {
        var parts: [String] = []
        if item.bytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .memory))
        } else {
            parts.append("~0 MB")
        }
        if let ram = item.residentRAMStats, ram.bytes > 0 || ram.entries > 0 {
            let ramUsed = ByteCountFormatter.string(fromByteCount: Int64(ram.bytes), countStyle: .memory)
            parts.append("RAM cache \(ramUsed) (\(ram.entries) entries, \(ram.hits) hits)")
        }
        return parts.joined(separator: " · ")
    }

    private var inferenceActivityReadout: some View {
        VStack(alignment: .leading, spacing: theme.space.s10) {
            Text(L("Inference now"))
                .font(SettingsFont.smallLabel)
                .foregroundColor(theme.text.secondary)

            if inferenceActivities.isEmpty {
                Text(L("Idle — no active or queued inference"))
                    .font(SettingsFont.footnote)
                    .foregroundColor(theme.text.tertiary)
            }

            ForEach(inferenceActivities) { activity in
                HStack(alignment: .top, spacing: theme.space.s10) {
                    VStack(alignment: .leading, spacing: theme.space.s2) {
                        Text(activity.modelName)
                            .font(SettingsFont.smallLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(
                            "\(activity.phase.displayName) · \(activity.source.displayName) · "
                                + "\(Self.shortID(activity.id))"
                        )
                        .font(SettingsFont.footnote.monospacedDigit())
                        .foregroundColor(theme.text.tertiary)
                        .textSelection(.enabled)
                    }
                    Spacer(minLength: 8)
                    Button(activity.cancellationRequested ? L("Stopping…") : L("Stop")) {
                        Task {
                            _ = await InferenceActivityRegistry.shared.cancel(id: activity.id)
                            await refreshActivities()
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(!activity.canCancel || activity.cancellationRequested)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func shortID(_ id: UUID) -> String {
        String(id.uuidString.prefix(8)).lowercased()
    }

    /// The sampler the model ACTUALLY ran with, per model, after every
    /// merge step.
    ///
    /// `MLXBatchAdapter.effectiveGenerationSettings` resolves per-request
    /// values over the user's Sampling Defaults over the bundle's shipped
    /// `generation_config.json`, and until now the result was reachable only
    /// through the HTTP admin endpoint's `last_effective_generation`. So the
    /// panel showed what was *requested* and nothing showed what *ran* — the
    /// exact gap that let the Sampling Defaults sit inert behind bundle
    /// defaults without anyone seeing it. Warm-up prefills are excluded
    /// upstream by `shouldRecordAsLastEffectiveGeneration`, so this describes
    /// a real turn.
    private var effectiveSamplerReadout: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            Text(L("Sampler last used"))
                .font(SettingsFont.smallLabel)
                .foregroundColor(theme.text.secondary)

            ForEach(effectiveGeneration.keys.sorted(), id: \.self) { model in
                if let effective = effectiveGeneration[model] {
                    VStack(alignment: .leading, spacing: theme.space.s2) {
                        Text(model)
                            .font(SettingsFont.smallLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(Self.describe(effective))
                            .font(SettingsFont.rowDescription.monospacedDigit())
                            .foregroundColor(theme.text.tertiary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// What speculative decoding did on the last real turn, per model.
    ///
    /// The MTP Mode picker and depth field are a REQUEST; the adaptive
    /// controller downshifts depth on the fly when draft acceptance drops
    /// (depth 3 → 2 below 0.60, → 1 below 0.50), and on prose depth-3 drafts
    /// are accepted only a few percent of the time — so "auto" or a requested
    /// depth 3 legitimately RUNS at depth 1–2. Without this line that correct
    /// behaviour looks like the control is ignored. Shown per model, populated
    /// only for turns that actually ran native MTP.
    private var mtpRuntimeReadout: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            Text(L("Speculative decoding last run"))
                .font(SettingsFont.smallLabel)
                .foregroundColor(theme.text.secondary)

            ForEach(lastMTP.keys.sorted(), id: \.self) { model in
                if let stats = lastMTP[model] {
                    VStack(alignment: .leading, spacing: theme.space.s2) {
                        Text(model)
                            .font(SettingsFont.smallLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(Self.describeMTP(stats))
                            .font(SettingsFont.rowDescription.monospacedDigit())
                            .foregroundColor(theme.text.tertiary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func describeMTP(_ stats: MTPStatsSummary) -> String {
        var parts: [String] = []
        // Requested depth vs the depth adaptive control actually held. The
        // arrow is the whole point: it names the undershoot instead of hiding
        // it, so a depth-3 request that ran at 1 reads as a decision, not a bug.
        if stats.depth == stats.activeDepth {
            parts.append("depth \(stats.activeDepth)")
        } else {
            parts.append("depth \(stats.depth) → \(stats.activeDepth)")
        }
        if stats.adaptiveDownshifts > 0 {
            parts.append(
                "\(stats.adaptiveDownshifts) downshift"
                    + (stats.adaptiveDownshifts == 1 ? "" : "s"))
        }
        // How much speculation actually paid, in wall-clock terms: tokens
        // committed per verify cycle. 1.0 is break-even (no better than plain
        // decode), depth+1 is the ceiling. This is the artifact-free number —
        // NOT accepted/(accepted+rejected), which reads high at depth ≥ 2
        // because rejects count once per cycle. A low value here IS why a deep
        // request downshifted.
        parts.append(String(format: "%.1f tok/verify", stats.avgCommittedPerVerify))
        if stats.arFallbackTokens > 0 {
            parts.append("AR fallback \(stats.arFallbackTokens) tok")
        }
        // The controller's own machine reason, when it bailed to AR decode.
        if let reason = stats.adaptiveFallbackReason, !reason.isEmpty {
            parts.append(reason)
        }
        return parts.joined(separator: " · ")
    }

    static func describe(
        _ effective: MLXBatchAdapter.EffectiveGenerationSettings
    ) -> String {
        var parts = [
            "temp \(trim(effective.temperature))",
            "top-p \(trim(effective.topP))",
            "top-k \(effective.topK)",
            "min-p \(trim(effective.minP))",
            "max \(effective.maxTokens)",
        ]
        if let penalty = effective.repetitionPenalty {
            parts.append("rep \(trim(penalty))")
        }
        // 0 is OpenAI's "no penalty" default and is treated as unset by
        // `makeGenerateParameters`, so printing it would claim an effect that
        // is not applied.
        if let presence = effective.presencePenalty, presence != 0 {
            parts.append("presence \(trim(presence))")
        }
        if let frequency = effective.frequencyPenalty, frequency != 0 {
            parts.append("frequency \(trim(frequency))")
        }
        // Temperature 0 is argmax, which makes top-p/top-k/min-p inert. Say
        // so rather than printing values that cannot have applied.
        if effective.temperature == 0 {
            parts.append("(greedy — top-p/top-k/min-p inert)")
        }
        // What actually drafted the tokens. The MTP Mode picker is a request,
        // not a result: a bundle whose tuning artifact never asserted
        // `output_equivalent` cannot run speculative decoding even on Force-On.
        // Without this line the picker looks inert on exactly those models, and
        // the reason — already computed, already logged — reaches nobody.
        // This flag requests an eligible engine path; it does not confirm a
        // compiled forward ran. The global compile gate and cache promotion
        // can still refuse it. Do not present eligibility as execution evidence.
        parts.append(effective.compiledBatchDecode ? "compile requested" : "compile not requested")
        if let strategy = effective.draftStrategy {
            parts.append("draft \(strategy)")
        } else if let reason = effective.mtpFallbackReason {
            parts.append("MTP off — \(reason)")
        } else {
            parts.append("draft none")
        }
        return parts.joined(separator: " · ")
    }

    private static func trim(_ value: Float) -> String {
        String(format: "%g", value)
    }

    private func start() {
        refresh()
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
            Task { @MainActor in refresh() }
        }
    }

    private func stop() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    private func refresh() {
        Task { @MainActor in
            snapshot = await MLXBatchAdapter.snapshotDiagnostics()
            loadedModels = await ModelRuntime.shared.cachedModelSummaries()
            effectiveGeneration =
                await MLXBatchAdapter.lastEffectiveGenerationSettingsSnapshot()
            lastMTP = await MLXBatchAdapter.lastMTPStatsSnapshot()
            await refreshActivities()
        }
    }

    @MainActor
    private func refreshActivities() async {
        inferenceActivities = await InferenceActivityRegistry.shared.snapshot()
    }
}
