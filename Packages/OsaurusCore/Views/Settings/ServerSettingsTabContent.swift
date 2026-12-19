//
//  ServerSettingsTabContent.swift
//  osaurus
//
//  Server → Settings panel. Two-pane layout with a sticky action bar:
//
//   ┌──────────────┬──────────────────────────────────────────┐
//   │ Sidebar      │  [Validation banner — only on errors]    │
//   │ (grouped     │                                          │
//   │  anchors,    │  ScrollView of section cards             │
//   │  pure nav)   │                                          │
//   ├──────────────┴──────────────────────────────────────────┤
//   │ [● Unsaved]  [⟳ Restart required]    [Reset] [Save]     │
//   └─────────────────────────────────────────────────────────┘
//
//  Click an anchor → `ScrollViewReader.scrollTo(...)`. Save / Reset
//  live in the full-width sticky `ServerSettingsActionBar` at the
//  bottom of the window so they're always in the user's eye line and
//  feel anchored to the entire panel, not just the content pane. The
//  restart-required signal lives as a chip in that same bar (not a
//  top banner) since it's "state about what happens when you Save".
//

import AppKit
@preconcurrency import MLXLMCommon
import SwiftUI

struct ServerRuntimeSettingsDraftReconciliation: Equatable {
    let settings: VMLXServerRuntimeSettings
    let conflictingSections: Set<String>
}

/// Three-way merge for a Settings form that remains open while another
/// authority (for example `/admin/runtime-settings`) saves the canonical
/// runtime document. Untouched sections adopt the external value, independent
/// local sections survive, and same-section edits are retained but marked as
/// conflicts so Save cannot silently overwrite the newer persisted value.
enum ServerRuntimeSettingsDraftReconciler {
    static func reconcile(
        draft: VMLXServerRuntimeSettings,
        baseline: VMLXServerRuntimeSettings,
        external: VMLXServerRuntimeSettings,
        existingConflicts: Set<String> = []
    ) -> ServerRuntimeSettingsDraftReconciliation {
        var merged = draft
        var conflicts = existingConflicts

        merge(
            \.network,
            section: "network",
            draft: draft,
            baseline: baseline,
            external: external,
            merged: &merged,
            conflicts: &conflicts
        )
        merge(
            \.concurrency,
            section: "concurrency",
            draft: draft,
            baseline: baseline,
            external: external,
            merged: &merged,
            conflicts: &conflicts
        )
        merge(
            \.cache,
            section: "cache",
            draft: draft,
            baseline: baseline,
            external: external,
            merged: &merged,
            conflicts: &conflicts
        )
        merge(
            \.power,
            section: "power",
            draft: draft,
            baseline: baseline,
            external: external,
            merged: &merged,
            conflicts: &conflicts
        )
        merge(
            \.generation,
            section: "generation",
            draft: draft,
            baseline: baseline,
            external: external,
            merged: &merged,
            conflicts: &conflicts
        )
        merge(
            \.tools,
            section: "tools",
            draft: draft,
            baseline: baseline,
            external: external,
            merged: &merged,
            conflicts: &conflicts
        )
        merge(
            \.multimodal,
            section: "multimodal",
            draft: draft,
            baseline: baseline,
            external: external,
            merged: &merged,
            conflicts: &conflicts
        )
        merge(
            \.mtp,
            section: "mtp",
            draft: draft,
            baseline: baseline,
            external: external,
            merged: &merged,
            conflicts: &conflicts
        )
        merge(
            \.memorySafety,
            section: "memorySafety",
            draft: draft,
            baseline: baseline,
            external: external,
            merged: &merged,
            conflicts: &conflicts
        )
        merge(
            \.performance,
            section: "performance",
            draft: draft,
            baseline: baseline,
            external: external,
            merged: &merged,
            conflicts: &conflicts
        )

        return .init(
            settings: merged,
            conflictingSections: conflicts
        )
    }

    private static func merge<Value: Equatable>(
        _ keyPath: WritableKeyPath<VMLXServerRuntimeSettings, Value>,
        section: String,
        draft: VMLXServerRuntimeSettings,
        baseline: VMLXServerRuntimeSettings,
        external: VMLXServerRuntimeSettings,
        merged: inout VMLXServerRuntimeSettings,
        conflicts: inout Set<String>
    ) {
        let local = draft[keyPath: keyPath]
        let original = baseline[keyPath: keyPath]
        let remote = external[keyPath: keyPath]

        if local == original {
            merged[keyPath: keyPath] = remote
            conflicts.remove(section)
        } else if remote == local {
            merged[keyPath: keyPath] = local
            conflicts.remove(section)
        } else if remote == original {
            merged[keyPath: keyPath] = local
        } else {
            // Preserve the user's unsaved value for inspection, but block
            // Save until they explicitly Reset/reapply against the new base.
            merged[keyPath: keyPath] = local
            conflicts.insert(section)
        }
    }
}

struct ServerSettingsTabContent: View {
    @EnvironmentObject var server: ServerController
    @ObservedObject private var themeManager = ThemeManager.shared
    @Environment(\.settingsLandingPending) private var pendingLandingAnchor
    @State private var renderedLandingAnchors: Set<String> = []
    @State private var tabWidth: CGFloat = 0

    /// Local working copy — saved to disk only on "Save Changes" so
    /// typing in a text field doesn't restart the NIO server every
    /// keystroke.
    @State private var draft: VMLXServerRuntimeSettings = .init()
    @State private var runtimeBaseline: VMLXServerRuntimeSettings = .init()
    @State private var runtimeConflictSections: Set<String> = []

    /// Companion edit state for legacy fields that still live on
    /// `ServerConfiguration` (model eviction policy, idle residency,
    /// max body sizes).
    @State private var draftLegacy: ServerConfiguration = .default
    /// Fallback conversation window for models/providers whose metadata does
    /// not declare a maximum. It is edited beside the KV/cache controls so a
    /// user cannot mistake it for the loaded model's cache window.
    @State private var draftMetadataFallbackTokens: Int?
    @State private var savedMetadataFallbackTokens: Int?
    @State private var draftContextLengthCap: Int?
    @State private var savedContextLengthCap: Int?

    @State private var hasLoaded: Bool = false
    @State private var saving: Bool = false
    @State private var successMessage: String?
    @State private var activeSection: ServerSettingsSection = .connection

    @StateObject private var decimalEdits = OptionalDoubleFieldCommitter()
    @ObservedObject private var managementState = ManagementStateManager.shared
    /// Section that just received a settings-search landing, briefly glowing.
    @State private var landedSection: ServerSettingsSection?
    @State private var landedClearTask: Task<Void, Never>?

    private var theme: ThemeProtocol { themeManager.currentTheme }

    /// Honour a settings-search result that targets a Server section: scroll to
    /// it and glow it once. Clears the one-shot request after applying.
    private func applySectionRequest() {
        guard let raw = managementState.serverSectionRequest,
            let section = ServerSettingsSection(rawValue: raw)
        else { return }
        managementState.serverSectionRequest = nil
        activeSection = section
        landedClearTask?.cancel()
        landedSection = section
        landedClearTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_200_000_000)
            guard !Task.isCancelled else { return }
            if landedSection == section { landedSection = nil }
        }
    }

    /// Fields that require a NIO restart or a host-side rebind.
    private var pendingRestart: Bool {
        draft.network.port != server.runtimeSettings.network.port
            || draft.network.host != server.runtimeSettings.network.host
            || draft.network.corsOrigins != server.runtimeSettings.network.corsOrigins
            || draftLegacy.modelEvictionPolicy != server.configuration.modelEvictionPolicy
            || draftLegacy.maxRequestBodyBytes != server.configuration.maxRequestBodyBytes
            || draftLegacy.maxPairingBodyBytes != server.configuration.maxPairingBodyBytes
            || ServerController.networkAdapterChangeRequiresRestart(
                previous: server.configuration,
                next: draftAdapterConfiguration
            )
            // Compiled decode is exported to vmlx via `setenv` at model load
            // and latched into a process-lifetime constant on first read —
            // a mid-session flip saves cleanly but cannot take effect until
            // the app restarts. Without the chip the toggle reads ON while
            // the engine still runs the old policy.
            || (draft.performance?.compiledDecode ?? false)
                != (server.runtimeSettings.performance?.compiledDecode ?? false)
    }

    private var hasUnsavedChanges: Bool {
        decimalEdits.hasPendingChanges || draft != server.runtimeSettings
            || draftMetadataFallbackTokens != savedMetadataFallbackTokens
            || draftContextLengthCap != savedContextLengthCap
            || draftLegacy.modelEvictionPolicy != server.configuration.modelEvictionPolicy
            || draftLegacy.globalProxyURL != server.configuration.globalProxyURL
            || draftLegacy.modelIdleResidencyPolicy != server.configuration.modelIdleResidencyPolicy
            || draftLegacy.modelAutomaticIdleLimitSeconds != server.configuration.modelAutomaticIdleLimitSeconds
            || draftLegacy.loadModelWhileTyping != server.configuration.loadModelWhileTyping
            || draftLegacy.maxRequestBodyBytes != server.configuration.maxRequestBodyBytes
            || draftLegacy.maxPairingBodyBytes != server.configuration.maxPairingBodyBytes
            || draftLegacy.networkInterface != server.configuration.networkInterface
            || draftLegacy.bindToNetworkInterface != server.configuration.bindToNetworkInterface
    }

    /// The saved configuration with the draft's exposure and adapter, so the
    /// restart chip judges a single-adapter change against the exposure the
    /// save will apply.
    private var draftAdapterConfiguration: ServerConfiguration {
        var next = server.configuration
        next.exposeToNetwork = draft.network.host == "0.0.0.0"
        next.networkInterface = draftLegacy.networkInterface
        next.bindToNetworkInterface = draftLegacy.bindToNetworkInterface
        return next
    }

    private var validationIssues: [VMLXServerSettingsIssue] {
        draft.validationIssues()
            + runtimeConflictSections.sorted().map { section in
                .error(
                    field: "runtimeSettings.\(section)",
                    message:
                        "This section changed through another settings writer while the form had unsaved edits. Reset and reapply the edit against the current saved value."
                )
            }
    }

    /// True when the current draft would force a server-side rebind on
    /// save AND the server is actually running. Drives the inline
    /// "Restart required" chip in `ServerSettingsActionBar`.
    private var requiresRestart: Bool { pendingRestart && server.isRunning }

    /// `.error`-severity issues block Save. Until now the banner showed the
    /// error while Save proceeded anyway — which is how a 0 GB disk-cache
    /// cap (silent self-eviction of every entry) could reach the engine.
    private var hasBlockingIssues: Bool {
        validationIssues.contains { $0.severity == .error }
    }

    /// A saved change to settings captured by the loaded container cannot be
    /// applied in place. Surface the exact lifecycle before the user saves:
    /// resident models are unloaded, then lazily reloaded on the next request.
    private var requiresModelReload: Bool {
        ServerController.loadedModelRuntimeInputsRequireRefresh(
            previous: server.runtimeSettings,
            next: ServerRuntimeSettingsStore.canonicalizedContextAndKVPolicy(draft)
        )
    }

    private static let sidebarWidth: CGFloat = 220

    /// The minimap and the sections share the page column; the sections'
    /// scroller stays at the window's edge, so the column is placed by
    /// insetting the minimap rather than by capping the whole tab.
    private var columnGutter: CGFloat {
        max(0, (tabWidth - MainPageLayout.contentWidth - 2 * theme.settingsPageInset) / 2)
    }

    private var sectionsColumnWidth: CGFloat {
        MainPageLayout.contentWidth + 2 * theme.settingsPageInset - Self.sidebarWidth
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: theme.space.s0) {
                HStack(spacing: theme.space.s0) {
                    ServerSettingsSidebarNav(selection: $activeSection)
                        .frame(width: Self.sidebarWidth)
                        .padding(.leading, columnGutter)

                    contentPane
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { tabWidth = $0 }

                ServerSettingsActionBar(
                    hasUnsavedChanges: hasUnsavedChanges,
                    hasBlockingIssues: decimalEdits.blocksSaveAttempt(
                        hasBlockingIssues: hasBlockingIssues),
                    requiresRestart: requiresRestart,
                    requiresModelReload: requiresModelReload,
                    saving: saving,
                    onSave: { Task { await save() } },
                    onReset: resetToDefaults
                )
            }

            if let message = successMessage {
                ThemedToastView(message, type: .success)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .padding(.bottom, theme.space.s64)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.surface.canvas)
        .environment(\.optionalDoubleFieldCommitter, decimalEdits)
        .onAppear {
            // Defer a beat so the section scroll runs after first layout.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                applySectionRequest()
            }
            guard !hasLoaded else { return }
            hasLoaded = true
            draft = server.runtimeSettings
            runtimeBaseline = server.runtimeSettings
            draftLegacy = server.configuration
            let chatConfig = ChatConfigurationStore.load()
            let fallback = chatConfig.contextLength
            draftMetadataFallbackTokens = fallback
            savedMetadataFallbackTokens = fallback
            draftContextLengthCap = chatConfig.contextLengthCap
            savedContextLengthCap = chatConfig.contextLengthCap
        }
        .onChange(of: managementState.serverSectionRequest) { _, _ in
            applySectionRequest()
        }
        .onChange(of: server.runtimeSettings) { _, newValue in
            guard hasLoaded else { return }
            let reconciliation =
                ServerRuntimeSettingsDraftReconciler.reconcile(
                    draft: draft,
                    baseline: runtimeBaseline,
                    external: newValue,
                    existingConflicts: runtimeConflictSections
                )
            draft = reconciliation.settings
            runtimeBaseline = newValue
            runtimeConflictSections = reconciliation.conflictingSections
        }
        .onChange(of: server.configuration) { _, newValue in
            if !hasUnsavedChanges { draftLegacy = newValue }
        }
    }

    // MARK: - Content pane

    private var contentPane: some View {
        VStack(spacing: theme.space.s0) {
            validationBanner
            sectionScroll
        }
    }

    /// Top-of-content validation banner. Restart-required state is
    /// shown inline in `ServerSettingsActionBar`, so the top region is
    /// reserved for actionable error detail only.
    @ViewBuilder
    private var validationBanner: some View {
        if !validationIssues.isEmpty {
            ServerSettingsValidationBanner(issues: validationIssues)
                .padding(EdgeInsets(top: 18, leading: 24, bottom: 6, trailing: 24))
                .frame(maxWidth: sectionsColumnWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var controlLandingTarget: String? {
        pendingLandingAnchor.flatMap { renderedLandingAnchors.contains($0) ? $0 : nil }
    }

    private var sectionScroll: some View {
        ScrollViewReader { proxy in
            ScrollView {
                SettingsPageContent {
                    settingsSections
                }
                .frame(maxWidth: sectionsColumnWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Gives `scrollTo(_:anchor: .top)` a breathing-room buffer so
            // anchored sections don't kiss the top edge of the scroll.
            .safeAreaInset(edge: .top, spacing: 0) {
                Color.clear.frame(height: 12)
            }
            .onPreferenceChange(SettingsLandingAnchorsKey.self) { anchors in
                renderedLandingAnchors = anchors
            }
            .onChange(of: activeSection) { _, new in
                withAnimation(theme.motion.slow) {
                    if let controlLandingTarget {
                        proxy.scrollTo(controlLandingTarget, anchor: .center)
                    } else {
                        proxy.scrollTo(new, anchor: .top)
                    }
                }
            }
            .task(id: controlLandingTarget) {
                guard let target = controlLandingTarget else { return }
                // A search may create this pane before its controls lay out.
                // Cancellation prevents an earlier result stealing the scroll.
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                withAnimation(theme.motion.slow) {
                    proxy.scrollTo(target, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private var settingsSections: some View {
        ConnectionSection(draft: $draft, legacy: $draftLegacy)
            .id(ServerSettingsSection.connection)
            .settingsSearchHighlight(landedSection == .connection)
        GlobalProxySection(draft: $draftLegacy)
            .id(ServerSettingsSection.globalProxy)
            .settingsSearchHighlight(landedSection == .globalProxy)
        AuthenticationSection(draft: $draft)
            .id(ServerSettingsSection.authentication)
            .settingsSearchHighlight(landedSection == .authentication)
        GenerationDefaultsSection(draft: $draft)
            .id(ServerSettingsSection.sampling)
            .settingsSearchHighlight(landedSection == .sampling)
        ConcurrencySection(draft: $draft)
            .id(ServerSettingsSection.concurrency)
            .settingsSearchHighlight(landedSection == .concurrency)
        CacheSection(
            draft: $draft,
            metadataFallbackTokens: $draftMetadataFallbackTokens,
            contextLengthCap: $draftContextLengthCap,
            savedSettings: server.runtimeSettings,
            savedMetadataFallbackTokens: savedMetadataFallbackTokens,
            savedContextLengthCap: savedContextLengthCap
        )
        .id(ServerSettingsSection.cache)
        .settingsSearchHighlight(landedSection == .cache)
        MemorySafetySection(draft: $draft)
            .id(ServerSettingsSection.memorySafety)
            .settingsSearchHighlight(landedSection == .memorySafety)
        DecodePerformanceSection(draft: $draft)
            .id(ServerSettingsSection.decodePerformance)
            .settingsSearchHighlight(landedSection == .decodePerformance)
        MTPSection(draft: $draft)
            .id(ServerSettingsSection.speculative)
            .settingsSearchHighlight(landedSection == .speculative)
        LiveActivitySection()
            .id(ServerSettingsSection.liveActivity)
            .settingsSearchHighlight(landedSection == .liveActivity)
        MultimodalSection(draft: $draft)
            .id(ServerSettingsSection.multimodal)
            .settingsSearchHighlight(landedSection == .multimodal)
        ToolsTemplatesSection(draft: $draft)
            .id(ServerSettingsSection.tools)
            .settingsSearchHighlight(landedSection == .tools)
        ModelResidencySection(draft: $draftLegacy)
            .id(ServerSettingsSection.modelMemory)
            .settingsSearchHighlight(landedSection == .modelMemory)
        PowerSection(draft: $draft)
            .id(ServerSettingsSection.power)
            .settingsSearchHighlight(landedSection == .power)
        AdvancedHTTPSection(draft: $draftLegacy)
            .id(ServerSettingsSection.requestLimits)
            .settingsSearchHighlight(landedSection == .requestLimits)
    }

    // MARK: - Actions

    private func resetToDefaults() {
        decimalEdits.discard()
        draft = ServerRuntimeSettingsStore.resetDefaults(
            serverConfiguration: .default
        )
        runtimeConflictSections = []
        draftMetadataFallbackTokens = ChatConfiguration.default.contextLength
        draftContextLengthCap = ChatConfiguration.default.contextLengthCap
        let defaults = ServerConfiguration.default
        var reset = draftLegacy
        reset.modelEvictionPolicy = defaults.modelEvictionPolicy
        reset.modelIdleResidencyPolicy = defaults.modelIdleResidencyPolicy
        reset.modelAutomaticIdleLimitSeconds = defaults.modelAutomaticIdleLimitSeconds
        reset.loadModelWhileTyping = defaults.loadModelWhileTyping
        reset.globalProxyURL = defaults.globalProxyURL
        reset.maxRequestBodyBytes = defaults.maxRequestBodyBytes
        reset.maxPairingBodyBytes = defaults.maxPairingBodyBytes
        reset.networkInterface = defaults.networkInterface
        reset.bindToNetworkInterface = defaults.bindToNetworkInterface
        draftLegacy = reset
    }

    private func save() async {
        decimalEdits.commit()
        guard !hasBlockingIssues else { return }
        // A same-section external edit must be resolved explicitly. Sending
        // this stale draft would overwrite a newer API/store value.
        guard runtimeConflictSections.isEmpty else { return }

        saving = true
        defer { saving = false }

        // Persist legacy fields first so projection inside
        // `saveRuntimeSettings` reads the latest base.
        let previousConfig = server.configuration
        var updatedConfig = server.configuration
        updatedConfig.networkInterface = draftLegacy.networkInterface
        updatedConfig.bindToNetworkInterface = draftLegacy.bindToNetworkInterface
        updatedConfig.modelEvictionPolicy = draftLegacy.modelEvictionPolicy
        updatedConfig.modelIdleResidencyPolicy = draftLegacy.modelIdleResidencyPolicy
        updatedConfig.modelAutomaticIdleLimitSeconds = draftLegacy.modelAutomaticIdleLimitSeconds
        updatedConfig.loadModelWhileTyping = draftLegacy.loadModelWhileTyping
        updatedConfig.globalProxyURL = draftLegacy.globalProxyURL
        updatedConfig.maxRequestBodyBytes = draftLegacy.maxRequestBodyBytes
        updatedConfig.maxPairingBodyBytes = draftLegacy.maxPairingBodyBytes
        if updatedConfig != server.configuration {
            server.configuration = updatedConfig
            server.saveConfiguration()
        }

        if draftMetadataFallbackTokens != savedMetadataFallbackTokens
            || draftContextLengthCap != savedContextLengthCap
        {
            var chat = ChatConfigurationStore.load()
            chat.contextLength = draftMetadataFallbackTokens
            chat.contextLengthCap = draftContextLengthCap
            ChatConfigurationStore.save(chat)
            savedMetadataFallbackTokens = draftMetadataFallbackTokens
            savedContextLengthCap = draftContextLengthCap
        }

        let effects = await server.saveRuntimeSettings(draft)
        await server.applyNetworkAdapterChange(
            from: previousConfig,
            serverAlreadyRestarted: effects.restartedServer
        )
        // The controller canonicalizes legacy ownership before persisting
        // (including old Memory Safety KV overrides). Re-read its published
        // value so the form cannot remain dirty against a canonical save.
        draft = server.runtimeSettings
        runtimeBaseline = server.runtimeSettings
        runtimeConflictSections = []
        if effects.unloadedModelCount > 0 {
            showSuccess(
                L(
                    "Settings saved. \(effects.unloadedModelCount) loaded model(s) were unloaded and will reload with the new runtime policy on the next request."
                )
            )
        } else {
            showSuccess(L("Settings saved successfully"))
        }
    }

    private func showSuccess(_ message: String) {
        withAnimation(theme.motion.springAnimation) {
            successMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            withAnimation(theme.motion.quick) {
                successMessage = nil
            }
        }
    }
}
