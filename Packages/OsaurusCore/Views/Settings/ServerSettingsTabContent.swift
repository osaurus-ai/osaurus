//
//  ServerSettingsTabContent.swift
//  osaurus
//
//  One Server sub-page (Network & Access, Generation, Performance, Memory &
//  Power, Connect Apps): its section cards over a sticky action bar that
//  saves or resets only this page's settings.
//
//  Click-through from settings search scrolls to the section (or control)
//  and glows it once. The restart-required signal lives as a chip in the
//  action bar since it's "state about what happens when you Save".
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

/// Reset to Defaults on one Server sub-page: restores only the settings
/// that page edits.
enum ServerSettingsPageReset {
    static func runtime(_ draft: VMLXServerRuntimeSettings, page: ServerTab) -> VMLXServerRuntimeSettings {
        let defaults = ServerRuntimeSettingsStore.resetDefaults(serverConfiguration: .default)
        var next = draft
        for section in page.sections {
            switch section {
            case .connection, .authentication: next.network = defaults.network
            case .sampling: next.generation = defaults.generation
            case .tools: next.tools = defaults.tools
            case .multimodal: next.multimodal = defaults.multimodal
            case .concurrency: next.concurrency = defaults.concurrency
            case .cache: next.cache = defaults.cache
            case .decodePerformance: next.performance = defaults.performance
            case .speculative: next.mtp = defaults.mtp
            case .memorySafety: next.memorySafety = defaults.memorySafety
            case .power: next.power = defaults.power
            case .accessKeys, .cliAccess, .routerSpend, .requestLimits, .globalProxy, .runtime, .liveActivity,
                .modelMemory, .commandLineTool, .codexSetup:
                break
            }
        }
        return next
    }

    static func legacy(_ draft: ServerConfiguration, page: ServerTab) -> ServerConfiguration {
        let defaults = ServerConfiguration.default
        var next = draft
        for section in page.sections {
            switch section {
            case .requestLimits:
                next.maxRequestBodyBytes = defaults.maxRequestBodyBytes
                next.maxPairingBodyBytes = defaults.maxPairingBodyBytes
            case .globalProxy:
                next.globalProxyURL = defaults.globalProxyURL
            case .modelMemory:
                next.modelEvictionPolicy = defaults.modelEvictionPolicy
                next.modelIdleResidencyPolicy = defaults.modelIdleResidencyPolicy
                next.modelAutomaticIdleLimitSeconds = defaults.modelAutomaticIdleLimitSeconds
                next.loadModelWhileTyping = defaults.loadModelWhileTyping
            default:
                break
            }
        }
        return next
    }
}

/// Header tabs whose settings differ from what is saved, so each can show
/// an unsaved-changes dot while the page's one Save bar covers them all.
enum ServerSettingsUnsavedTabs {
    static func tabs(
        draft: VMLXServerRuntimeSettings,
        saved: VMLXServerRuntimeSettings,
        draftLegacy: ServerConfiguration,
        savedLegacy: ServerConfiguration,
        contextChanged: Bool = false
    ) -> Set<ServerSettingsTab> {
        var tabs: Set<ServerSettingsTab> = []
        func mark(_ tab: ServerSettingsTab, _ changed: Bool) {
            if changed { tabs.insert(tab) }
        }
        let authChanged =
            draft.network.logLevel != saved.network.logLevel
            || draft.network.rateLimitRequestsPerMinute != saved.network.rateLimitRequestsPerMinute
            || draft.network.timeoutSeconds != saved.network.timeoutSeconds
        var connectionDraft = draft.network
        connectionDraft.logLevel = saved.network.logLevel
        connectionDraft.rateLimitRequestsPerMinute = saved.network.rateLimitRequestsPerMinute
        connectionDraft.timeoutSeconds = saved.network.timeoutSeconds
        mark(
            .connection,
            connectionDraft != saved.network
        )
        mark(.authentication, authChanged)
        mark(
            .requestLimits,
            draftLegacy.maxRequestBodyBytes != savedLegacy.maxRequestBodyBytes
                || draftLegacy.maxPairingBodyBytes != savedLegacy.maxPairingBodyBytes
        )
        mark(.proxy, draftLegacy.globalProxyURL != savedLegacy.globalProxyURL)
        mark(.sampling, draft.generation != saved.generation)
        mark(.tools, draft.tools != saved.tools)
        mark(.multimodal, draft.multimodal != saved.multimodal)
        mark(.concurrency, draft.concurrency != saved.concurrency)
        mark(.cache, draft.cache != saved.cache || contextChanged)
        mark(.decode, draft.performance != saved.performance)
        mark(.speculative, draft.mtp != saved.mtp)
        mark(.memorySafety, draft.memorySafety != saved.memorySafety)
        mark(
            .modelMemory,
            draftLegacy.modelEvictionPolicy != savedLegacy.modelEvictionPolicy
                || draftLegacy.modelIdleResidencyPolicy != savedLegacy.modelIdleResidencyPolicy
                || draftLegacy.modelAutomaticIdleLimitSeconds != savedLegacy.modelAutomaticIdleLimitSeconds
                || draftLegacy.loadModelWhileTyping != savedLegacy.loadModelWhileTyping
        )
        mark(.power, draft.power != saved.power)
        return tabs
    }
}

struct ServerUnsavedTabsKey: PreferenceKey {
    static let defaultValue: Set<ServerSettingsTab> = []
    static func reduce(value: inout Set<ServerSettingsTab>, nextValue: () -> Set<ServerSettingsTab>) {
        value.formUnion(nextValue())
    }
}

struct ServerSettingsTabContent: View {
    let page: ServerTab
    /// The header tab on screen. The draft and Save bar span every tab.
    let tab: ServerSettingsTab

    @EnvironmentObject var server: ServerController
    @ObservedObject private var themeManager = ThemeManager.shared
    @Environment(\.settingsLandingPending) private var pendingLandingAnchor
    @State private var renderedLandingAnchors: Set<String> = []

    /// Local working copy — saved to disk only on "Save Changes" so
    /// typing in a text field doesn't restart the NIO server every
    /// keystroke. Holds every runtime setting, but this page only edits
    /// its own sections.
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
    @State private var scrollTarget: ServerSettingsSection?

    @StateObject private var decimalEdits = OptionalDoubleFieldCommitter()
    @ObservedObject private var managementState = ManagementStateManager.shared
    /// Section that just received a settings-search landing, briefly glowing.
    @State private var landedSection: ServerSettingsSection?
    @State private var landedClearTask: Task<Void, Never>?

    private var theme: ThemeProtocol { themeManager.currentTheme }

    /// Honour a settings-search result that targets a section on this page:
    /// scroll to it and glow it once. Clears the one-shot request after applying.
    private func applySectionRequest() {
        guard let raw = managementState.serverSectionRequest,
            let section = ServerSettingsSection(rawValue: raw),
            section.page == page
        else { return }
        managementState.serverSectionRequest = nil
        scrollTarget = section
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
    }

    private var unsavedTabs: Set<ServerSettingsTab> {
        ServerSettingsUnsavedTabs.tabs(
            draft: draft,
            saved: server.runtimeSettings,
            draftLegacy: draftLegacy,
            savedLegacy: server.configuration,
            contextChanged: draftMetadataFallbackTokens != savedMetadataFallbackTokens
                || draftContextLengthCap != savedContextLengthCap
        )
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

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: theme.space.s0) {
                validationBanner
                sectionScroll

                // A tab that acts immediately hides the bar unless another
                // tab on the page still holds unsaved edits.
                if page.hasSaveBar, tab.sections.contains(where: \.isSavedWithPage) || hasUnsavedChanges {
                    ServerSettingsActionBar(
                        hasUnsavedChanges: hasUnsavedChanges,
                        hasBlockingIssues: decimalEdits.blocksSaveAttempt(
                            hasBlockingIssues: hasBlockingIssues),
                        requiresRestart: requiresRestart,
                        requiresModelReload: requiresModelReload,
                        saving: saving,
                        onSave: { Task { await save() } },
                        onReset: resetPageToDefaults
                    )
                }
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
        .preference(key: ServerUnsavedTabsKey.self, value: hasLoaded ? unsavedTabs : [])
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

    /// Top-of-content validation banner. Restart-required state is
    /// shown inline in `ServerSettingsActionBar`, so the top region is
    /// reserved for actionable error detail only.
    @ViewBuilder
    private var validationBanner: some View {
        if !validationIssues.isEmpty {
            ServerSettingsValidationBanner(issues: validationIssues)
                .padding(.top, theme.space.s16)
                .settingsPageColumn()
        }
    }

    private var controlLandingTarget: String? {
        pendingLandingAnchor.flatMap { renderedLandingAnchors.contains($0) ? $0 : nil }
    }

    private var sectionScroll: some View {
        ScrollViewReader { proxy in
            ScrollView {
                SettingsPageContent {
                    ForEach(tab.sections) { section in
                        sectionView(section)
                            .id(section)
                            .settingsSearchHighlight(landedSection == section)
                    }
                }
            }
            .id(tab)
            .onPreferenceChange(SettingsLandingAnchorsKey.self) { anchors in
                renderedLandingAnchors = anchors
            }
            .task(id: scrollTarget) {
                guard let new = scrollTarget else { return }
                // A search that switches tabs lands before the new tab's
                // sections lay out.
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                withAnimation(theme.motion.slow) {
                    if let controlLandingTarget {
                        proxy.scrollTo(controlLandingTarget, anchor: .center)
                    } else {
                        proxy.scrollTo(new, anchor: .top)
                    }
                }
                scrollTarget = nil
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
    private func sectionView(_ section: ServerSettingsSection) -> some View {
        switch section {
        case .connection: ConnectionSection(draft: $draft)
        case .authentication: AuthenticationSection(draft: $draft)
        case .accessKeys: AccessKeysSection()
        case .cliAccess: CLIAccessSection()
        case .routerSpend: LocalRouterSpendSection()
        case .requestLimits: AdvancedHTTPSection(draft: $draftLegacy)
        case .globalProxy: GlobalProxySection(draft: $draftLegacy)
        case .sampling: GenerationDefaultsSection(draft: $draft)
        case .tools: ToolsTemplatesSection(draft: $draft)
        case .multimodal: MultimodalSection(draft: $draft)
        case .runtime: InferenceRuntimeSection()
        case .concurrency: ConcurrencySection(draft: $draft)
        case .cache:
            CacheSection(
                draft: $draft,
                metadataFallbackTokens: $draftMetadataFallbackTokens,
                contextLengthCap: $draftContextLengthCap,
                savedSettings: server.runtimeSettings,
                savedMetadataFallbackTokens: savedMetadataFallbackTokens,
                savedContextLengthCap: savedContextLengthCap
            )
        case .decodePerformance: DecodePerformanceSection(draft: $draft)
        case .speculative: MTPSection(draft: $draft)
        case .liveActivity: LiveActivitySection()
        case .memorySafety: MemorySafetySection(draft: $draft)
        case .modelMemory: ModelResidencySection(draft: $draftLegacy)
        case .power: PowerSection(draft: $draft)
        case .commandLineTool: CommandLineToolSection()
        case .codexSetup: CodexCLISetupSection()
        }
    }

    // MARK: - Actions

    /// Resets only the settings this page edits; other pages keep theirs.
    private func resetPageToDefaults() {
        decimalEdits.discard()
        draft = ServerSettingsPageReset.runtime(draft, page: page)
        draftLegacy = ServerSettingsPageReset.legacy(draftLegacy, page: page)
        runtimeConflictSections = []
        if page.sections.contains(.cache) {
            draftMetadataFallbackTokens = ChatConfiguration.default.contextLength
            draftContextLengthCap = ChatConfiguration.default.contextLengthCap
        }
        if page.sections.contains(.runtime) {
            LocalRuntimeBackendStore.shared.reset()
        }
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
        var updatedConfig = server.configuration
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
