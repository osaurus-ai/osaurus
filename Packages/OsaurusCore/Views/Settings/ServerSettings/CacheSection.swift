//
//  CacheSection.swift
//  osaurus
//
//  Cache controls (prefix / paged KV / disk / codec / per-session
//  window / SSM rederive) for the Server → Settings tab. Bridged
//  end-to-end through `settings.cacheCoordinatorConfig(...)` inside
//  `ModelRuntime.buildCacheCoordinatorConfig`.
//

@preconcurrency import MLXLMCommon
import SwiftUI

struct CacheSection: View {
    @Environment(\.theme) private var theme

    @Binding var draft: VMLXServerRuntimeSettings
    @Binding var metadataFallbackTokens: Int?
    @Binding var contextLengthCap: Int?
    let savedSettings: VMLXServerRuntimeSettings
    let savedMetadataFallbackTokens: Int?
    let savedContextLengthCap: Int?

    @State private var loadedModels: [ModelRuntime.ModelCacheSummary] = []
    @State private var isClearingDiskCache = false
    @State private var clearedCacheSummary: String?
    @State private var diskCacheResolution: DiskCacheCapPolicy.Resolution?

    var body: some View {
        ServerSettingsCard(
            section: .cache,
            status: .engineReady,
            blurb:
                "One place for conversation limits, live KV retention, paged RAM, and SSD-backed prefix reuse. Model maximum and conversation budget are not KV-cache capacity."
        ) {
            SettingsFieldRow(label: "Context & KV Policy") {
                contextAndKVPolicyControls
            }


            SettingsToggle(
                title: "Prefix Cache",
                description:
                    "Reuse cached prompt prefixes across requests for faster TTFT. When off, GPU and disk reuse are also disabled.",
                isOn: $draft.cache.prefix.enabled
            )
            .settingsLandingAnchor("settings.server.prefixCache")


            SettingsFieldRow(label: "In-RAM Cache (Paged / Resident KV)") {
                VStack(alignment: .leading, spacing: theme.space.s12) {
                    SettingsToggle(
                        title: "Enable In-RAM Cache",
                        description:
                            "Optional hot tier held in RAM (off by default, allocates lazily per turn with zero upfront preallocation). Required to enable FP8 or TurboQuant KV compression. SSD cache can still restore prefixes across requests when this is off.",
                        isOn: $draft.cache.pagedKV.enabled
                    )
                    .settingsLandingAnchor("settings.server.gpuCache")

                    OptionalIntField(
                        label: "Block Size (tokens)",
                        placeholder: "Blank = engine default (64)",
                        help: "Tokens per paged block.",
                        value: $draft.cache.pagedKV.blockSize
                    )
                    .settingsLandingAnchor("settings.server.gpuCacheBlockSize")

                    OptionalIntField(
                        label: "Max Blocks",
                        placeholder: "Blank = engine default (1000)",
                        help: "Upper bound on GPU cache memory.",
                        value: $draft.cache.pagedKV.maxBlocks
                    )
                    .settingsLandingAnchor("settings.server.gpuCacheMaxBlocks")
                }
            }


            SettingsFieldRow(label: "SSD Cache (L2)") {
                diskCacheControls
            }


            SettingsFieldRow(label: "On-the-fly Compression") {
                liveKVCodecControls
            }


            SettingsToggle(
                title: "Re-derive SSM State After Generation",
                description:
                    "Hybrid Mamba models only. On by default so SSM companion state can be restored with prefix/L2 cache hits.",
                isOn: $draft.cache.enableSSMReDerive
            )
            .settingsLandingAnchor("settings.server.ssmReDerive")


            SettingsFieldRow(label: "Planned Cache Controls") {
                plannedControls
            }
        }
        .task(id: draft.cache) {
            let cache = draft.cache
            diskCacheResolution = nil
            // Coalesce edits before opening the index; cancellation also keeps
            // an older draft's measurement from replacing the current label.
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let resolution = await Task.detached(priority: .utility) {
                ModelRuntime.diskCacheCap(
                    for: cache, directory: ModelRuntime.diskCacheDirectoryForDisplay(for: cache)
                )
            }.value
            guard !Task.isCancelled else { return }
            diskCacheResolution = resolution
        }
        .task {
            while !Task.isCancelled {
                loadedModels = await ModelRuntime.shared.cachedModelSummaries()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: - Subviews

    private var contextAndKVPolicyControls: some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            policyRow(
                label: "Model maximum",
                value: "Per selected model",
                detail:
                    "Read from the active model's bundle metadata and shown in that chat's Context Budget popover."
            )
            policyRow(
                label: "Usable conversation budget",
                value: "\(Int(ContextBudgetManager.safetyMargin * 100))% of model maximum",
                detail:
                    "The chat compactor reserves the remaining margin for token-estimation error. This is not the KV retention cap."
            )

            OptionalIntField(
                label: "Unknown-Model Metadata Fallback (tokens)",
                placeholder: "Default 128 000",
                help:
                    "Used only when a model/provider does not report a context maximum. Changing it applies to the next request; known local bundle metadata still wins.",
                value: $metadataFallbackTokens,
                clamp: 2_048 ... 4_194_304
            )
            .settingsLandingAnchor("settings.server.contextMetadataFallback")

            // The fallback above cannot constrain a local bundle — metadata
            // wins. This is the field that actually lowers the window, so it
            // needs its own control or the user has no way to reach it.
            OptionalIntField(
                label: "Context Window Cap (tokens)",
                placeholder: "Blank = follow the model",
                help:
                    "Applied as min(cap, model maximum), so it can only ever LOWER the window — a smaller window prefills faster and costs less KV per turn. Unlike the fallback above, this DOES constrain local bundles.",
                value: $contextLengthCap,
                clamp: 2_048 ... 4_194_304
            )
            .settingsLandingAnchor("settings.chat.contextLength")

            OptionalIntField(
                label: "KV Retention Override (tokens)",
                placeholder: "Blank = Memory Safety profile",
                help:
                    "The one explicit per-session KV retention override. Blank lets Memory Safety resolve the cap. Saving a changed cap unloads resident models so their next load cannot retain stale coordinator settings.",
                value: $draft.cache.defaultMaxKVSize,
                clamp: 1_024 ... 4_194_304
            )
            .settingsLandingAnchor("settings.server.kvRetention")

            OptionalDoubleField(
                label: "Long-Prompt Window Multiplier",
                placeholder: "Default 2.0",
                help:
                    "A blank request inherits the KV cap only after its prompt exceeds (resolved cap × multiplier).",
                value: longPromptBinding,
                format: "%.2f"
            )


            policyRow(
                label: "Saved metadata fallback",
                value: tokenSummary(savedMetadataFallbackTokens, defaultValue: 128_000),
                detail: "Currently persisted for unknown-metadata models."
            )
            policyRow(
                label: "Saved context window cap",
                value: savedContextLengthCap.map { "\($0) tokens" } ?? "Follow the model",
                detail: savedContextLengthCap == nil
                    ? "No cap saved — each model uses its own declared maximum."
                    : "Lowers every model whose maximum exceeds it."
            )
            policyRow(
                label: "Saved resolved KV cap",
                value: tokenSummary(savedResolvedKVCap),
                detail:
                    savedSettings.cache.defaultMaxKVSize == nil
                    ? "Resolved from the saved Memory Safety profile."
                    : "Resolved from the saved explicit Cache override."
            )

            if pendingResolvedKVCap != savedResolvedKVCap
                || metadataFallbackTokens != savedMetadataFallbackTokens
            {
                policyRow(
                    label: "Pending after Save",
                    value:
                        "fallback \(tokenSummary(metadataFallbackTokens, defaultValue: 128_000)); KV \(tokenSummary(pendingResolvedKVCap))",
                    detail:
                        "Unsaved draft. A KV-policy change unloads resident models; an unknown-model fallback change applies on the next request."
                )
            }

            if loadedModels.isEmpty {
                policyRow(
                    label: "Active loaded policy",
                    value: "No model loaded",
                    detail: "The next local model load will capture the saved resolved policy."
                )
            } else {
                ForEach(loadedModels, id: \.name) { model in
                    if let active = model.activeCachePolicy {
                        policyRow(
                            label: "Active · \(model.name)",
                            value:
                                "KV \(tokenSummary(active.maxKVSize)); RAM \(active.pagedRAMEnabled ? "on" : "off"); SSD \(active.diskL2Enabled ? diskSizeSummary(active.diskL2MaxGB) : "off")",
                            detail:
                                "Live coordinator policy, including saved disk-size changes. It is not inferred from the unsaved draft."
                        )
                    }
                }
            }
        }
    }

    private var resolvedDiskCacheLabel: String {
        guard let result = diskCacheResolution else { return "—" }
        let effective = DiskCacheUsage.format(bytes: Int(clamping: result.capBytes))
        let label: String
        switch result.rule {
        case .automatic:
            label = String(format: L("Automatic: %@ (30%% of free space plus this cache)"), effective)
        case .explicitPercent:
            label = String(format: L("%@%% of disk: %@ effective"), String(format: "%g", draft.cache.blockDisk.maxSizePercent ?? 0), effective)
        case .legacyGB:
            label = String(format: L("Saved legacy size: %@ effective"), effective)
        case .unknownVolume:
            label = String(format: L("Disk measurement unavailable: %@ fallback"), effective)
        }
        let warning: String
        if result.exceedsAvailableSpace {
            warning = L("The cache limit exceeds currently available space. Other files may prevent the cache from reaching this size.")
        } else if result.lowFreeSpace {
            warning = L("Disk space is low. SSD caching remains enabled.")
        } else {
            warning = ""
        }
        return [label, warning].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private var hasDiskSpaceWarning: Bool {
        diskCacheResolution.map { $0.exceedsAvailableSpace || $0.lowFreeSpace } ?? false
    }

    private var diskCachePercentBinding: Binding<Double?> {
        Binding(
            get: { draft.cache.blockDisk.maxSizePercent },
            set: {
                draft.cache.blockDisk.maxSizePercent = $0
                // Explicitly editing this control supersedes a saved legacy GB choice.
                draft.cache.blockDisk.maxSizeGB = nil
                draft.cache.legacyDisk.maxSizeGB = nil
            }
        )
    }

    nonisolated static func hasUnsavedDiskCacheDirectory(
        draft: VMLXServerCacheSettings, saved: VMLXServerCacheSettings
    ) -> Bool {
        ModelRuntime.diskCacheDirectoryForDisplay(for: draft).standardizedFileURL
            != ModelRuntime.diskCacheDirectoryForDisplay(for: saved).standardizedFileURL
    }

    private var hasUnsavedDiskCacheDirectory: Bool {
        Self.hasUnsavedDiskCacheDirectory(draft: draft.cache, saved: savedSettings.cache)
    }

    private var diskCacheControls: some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            SettingsToggle(
                title: "Disk Cache",
                description:
                    "Persist content-addressed prompt checkpoints on SSD. Works with paged RAM cache off and restores the longest matching prefix after restart; turn off to disable disk reuse.",
                isOn: $draft.cache.blockDisk.enabled
            )
            .settingsLandingAnchor("settings.server.diskCache")
            OptionalDoubleField(
                label: "Disk Cache Size (% of disk)",
                placeholder: "Blank = Automatic (30% of available space)",
                help: "Automatic uses 30% of free space plus this cache's own bytes. An explicit percentage uses total disk size without a free-space cap. This is a maximum cache size, not reserved space. Saving updates loaded models without unloading them; a lower cap applies on the next cache write.",
                value: diskCachePercentBinding,
                format: "%g"
            )
            .settingsLandingAnchor("settings.server.diskCacheSize")
            Button {
                draft.cache.blockDisk.maxSizePercent = nil
                draft.cache.blockDisk.maxSizeGB = nil
                draft.cache.legacyDisk.maxSizeGB = nil
            } label: {
                Text("Use Automatic Cache Size", bundle: .module)
            }
            .disabled(draft.cache.blockDisk.maxSizePercent == nil
                && draft.cache.blockDisk.maxSizeGB == nil && draft.cache.legacyDisk.maxSizeGB == nil)
            .settingsLandingAnchor("settings.server.diskCacheAutomatic")
            Text(verbatim: resolvedDiskCacheLabel)
                .font(SettingsFont.footnote)
                .foregroundColor(hasDiskSpaceWarning ? theme.status.error.foreground : .secondary)
            HStack(spacing: theme.space.s10) {
                Button {
                    Task {
                        guard !hasUnsavedDiskCacheDirectory else { return }
                        isClearingDiskCache = true
                        let result = await ModelRuntime.shared.clearDiskCaches()
                        clearedCacheSummary =
                            result.error
                            ?? (result.reclaimedBytes > 0
                                ? String(
                                    format: L("Cleared %@"),
                                    DiskCacheUsage.format(bytes: result.reclaimedBytes)
                                )
                                : L("Cache was already empty"))
                        isClearingDiskCache = false
                    }
                } label: {
                    if isClearingDiskCache {
                        SettingsSpinner()
                    } else {
                        Text("Clear SSD Cache", bundle: .module)
                    }
                }
                .disabled(isClearingDiskCache || hasUnsavedDiskCacheDirectory)
                .accessibilityLabel(Text("Clear SSD Cache", bundle: .module))
                .settingsLandingAnchor("settings.server.clearDiskCache")
                if let clearedCacheSummary {
                    Text(verbatim: clearedCacheSummary)
                        .textStyle(.micro)
                        .foregroundStyle(theme.text.secondary)
                }
            }
            if hasUnsavedDiskCacheDirectory {
                Text("Save directory changes before clearing the SSD cache.", bundle: .module)
                    .textStyle(.micro)
                    .foregroundStyle(theme.text.secondary)
            }
            Text(
                "Clears indexed conversation cache files. Chats and models are not deleted. Unrecognized files are left untouched; future replies may rebuild a cold cache.",
                bundle: .module
            )
            .textStyle(.micro)
            .foregroundStyle(theme.text.secondary)
            .fixedSize(horizontal: false, vertical: true)

            OptionalStringField(
                label: "Disk Cache Directory",
                placeholder: "Blank = Osaurus default cache directory",
                help: "Absolute path or ~/... path for persisted disk-cache entries.",
                value: $draft.cache.blockDisk.directory
            )
            .settingsLandingAnchor("settings.server.diskCacheDirectory")
        }
    }

    private var inRAMCacheEnabled: Bool {
        draft.cache.prefix.enabled && draft.cache.pagedKV.enabled
    }

    private var availableLiveKVCodecs: [VMLXKVCacheCodec] {
        VMLXKVCacheCodec.allCases.filter { codec in
            inRAMCacheEnabled || (codec != .fp8 && codec != .turboQuant)
        }
    }

    private func liveKVCodecLabel(_ codec: VMLXKVCacheCodec) -> String {
        switch codec {
        case .engineSelected:
            return "Engine Selected (INT8 ~2× smaller)"
        case .int8:
            return "INT8 (~2× smaller)"
        case .native:
            return "Native FP16"
        case .fp8:
            return "FP8 (~2× smaller)"
        case .turboQuant:
            return "TurboQuant (Custom bits)"
        case .none:
            return "None (Native FP16)"
        }
    }

    @ViewBuilder
    private var liveKVCodecControls: some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            SettingsRow(
                title: "Codec",
                description: inRAMCacheEnabled
                    ? "Engine Selected defaults to INT8 (~2× smaller, faster decode & cache) on standard models and native format on MLA/DeepSeek models. With In-RAM Cache on, FP8 and TurboQuant (custom bits) are also available."
                    : "Engine Selected defaults to INT8 (~2× smaller, faster decode & SSD cache) on standard models and native format on MLA/DeepSeek models. Switch to Native FP16 here, or enable In-RAM Cache above for FP8 or TurboQuant."
            ) {
                SettingsMenuPicker(selection: $draft.cache.liveKVCodec) {
                    ForEach(availableLiveKVCodecs, id: \.self) { codec in
                        Text(liveKVCodecLabel(codec))
                            .tag(codec)
                    }
                }
            }
            .onChange(of: draft.cache.pagedKV.enabled) { _, enabled in
                if !enabled, draft.cache.liveKVCodec == .fp8 || draft.cache.liveKVCodec == .turboQuant {
                    draft.cache.liveKVCodec = .engineSelected
                }
            }
            .onChange(of: draft.cache.prefix.enabled) { _, enabled in
                if !enabled, draft.cache.liveKVCodec == .fp8 || draft.cache.liveKVCodec == .turboQuant {
                    draft.cache.liveKVCodec = .engineSelected
                }
            }
            .onChange(of: draft.cache.liveKVCodec) { _, codec in
                if codec == .turboQuant,
                    draft.cache.turboQuantKeyBits == nil,
                    draft.cache.turboQuantValueBits == nil
                {
                    draft.cache.turboQuantKeyBits = 3
                    draft.cache.turboQuantValueBits = 3
                }
            }

            if inRAMCacheEnabled && draft.cache.liveKVCodec == .turboQuant {
                OptionalIntField(
                    label: "TurboQuant Key Bits (2–8)",
                    placeholder: "Required",
                    help: "Quantization bit width for the key cache.",
                    value: $draft.cache.turboQuantKeyBits,
                    clamp: 2 ... 8
                )

                OptionalIntField(
                    label: "TurboQuant Value Bits (2–8)",
                    placeholder: "Required",
                    help: "Quantization bit width for the value cache.",
                    value: $draft.cache.turboQuantValueBits,
                    clamp: 2 ... 8
                )
            }
        }
    }

    @ViewBuilder
    private var plannedControls: some View {
        VStack(alignment: .leading, spacing: theme.space.s10) {
            ServerSettingsPlannedBanner(
                blurb:
                    "Persisted today; the cache coordinator does not yet consume these. Ships in a follow-up."
            )

            SettingsToggle(
                title: "Legacy Entry-Count Cache",
                description:
                    "Use the older entry-count prefix cache instead of the new heap-based one.",
                isOn: $draft.cache.prefix.legacyEntryCountCache
            )

            SettingsRow(
                title: "Stored KV Codec",
                description: "Codec used when serializing KV blocks to disk."
            ) {
                SettingsMenuPicker(selection: $draft.cache.storedKVCodec) {
                    ForEach(VMLXStoredKVCacheCodec.allCases, id: \.self) { codec in
                        Text(codec.rawValue.capitalized).tag(codec)
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    /// `longPromptMultiplier` is a non-optional `Double` on the cache
    /// struct but the shared text-field helper needs `Binding<Double?>`.
    /// We wrap it so empty input collapses to the engine default
    /// (`2.0`) rather than zero.
    private var longPromptBinding: Binding<Double?> {
        Binding(
            get: { draft.cache.longPromptMultiplier },
            set: { newValue in
                let value = newValue ?? 2.0
                guard value > 0 else { return }
                draft.cache.longPromptMultiplier = value
            }
        )
    }

    private var savedResolvedKVCap: Int? {
        ServerRuntimeSettingsStore.resolvedKVRetentionCap(for: savedSettings)
    }

    private var pendingResolvedKVCap: Int? {
        ServerRuntimeSettingsStore.resolvedKVRetentionCap(for: draft)
    }

    private func tokenSummary(_ value: Int?, defaultValue: Int? = nil) -> String {
        if let value { return value.formatted() + " tokens" }
        if let defaultValue { return defaultValue.formatted() + " tokens (default)" }
        return "Unlimited"
    }

    private func diskSizeSummary(_ gigabytes: Double) -> String {
        String(format: "%.1f GB", gigabytes)
    }

    private func policyRow(label: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s2) {
            HStack(alignment: .firstTextBaseline, spacing: theme.space.s12) {
                Text(LocalizedStringKey(label), bundle: .module)
                    .font(SettingsFont.smallLabel)
                    .foregroundStyle(theme.text.secondary)
                Spacer()
                Text(value)
                    .font(SettingsFont.monoSmall)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
            Text(LocalizedStringKey(detail), bundle: .module)
                .font(SettingsFont.footnote)
                .foregroundStyle(theme.text.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(theme.space.s8)
        .settingsChrome(.inset)
    }
}
