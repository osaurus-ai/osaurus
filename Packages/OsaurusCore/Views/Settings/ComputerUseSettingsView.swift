//
//  ComputerUseSettingsView.swift
//  OsaurusCore — Computer Use
//
//  Capabilities → Computer Use, laid out like Browser Use: setup
//  (permissions), a switch per custom agent, the drill-ins, then how it
//  works. Autonomy (the stance picker, per-agent ceilings, the safety model
//  and, under Advanced, per-app rules / allowlist / cloud vision) and Screen
//  Context (per-agent sharing and a live preview) open as drill-ins.
//

import SwiftUI

// MARK: - Computer Use Items

/// Drill-in pages of Computer Use. Raw values are stable deep-link
/// ids (`computerUseSubTabRequest`). `setup` lands on the overview (where
/// setup now lives); `models` forwards to Local Models → Computer Use.
enum ComputerUseTab: String, CaseIterable, SettingsDrillInItem {
    case setup = "Setup"
    case autonomy = "Autonomy"
    case screenContext = "Screen Context"
    case models = "Models"

    var id: String { rawValue }

    static let drillInItems: [ComputerUseTab] = [.autonomy, .screenContext]

    var title: String {
        switch self {
        case .setup: return L("Setup")
        case .autonomy: return L("Autonomy")
        case .screenContext: return L("Screen Context")
        case .models: return L("Computer Use Models")
        }
    }

    var icon: String {
        switch self {
        case .setup: return "checklist"
        case .autonomy: return "slider.horizontal.3"
        case .screenContext: return "rectangle.on.rectangle.angled"
        case .models: return "arrow.down.circle"
        }
    }

    var subtitle: String {
        switch self {
        case .setup: return ""
        case .autonomy: return L("How much an agent may do on its own; per-app rules, allowlist and cloud vision.")
        case .screenContext: return L("Share a text snapshot of your open windows at the start of each chat.")
        case .models: return L("Download on-device models for Computer Use.")
        }
    }
}

struct ComputerUseSettingsView: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var permissionService = SystemPermissionService.shared
    @ObservedObject private var cloudVisionConsent = CloudVisionConsent.shared
    @ObservedObject private var managementState = ManagementStateManager.shared

    private var theme: ThemeProtocol { themeManager.currentTheme }

    /// The editable autonomy policy, persisted on every change. Seeded from the
    /// store at creation: the drill-in detail closure keeps the state snapshot
    /// of the first render, so a value assigned later in `onAppear` would not
    /// reach it until some other edit re-rendered the page.
    @State private var policy: AutonomyPolicy = ComputerUsePolicyStore.load()
    @State private var newOverrideApp: String = ""
    @State private var newAllowlistApp: String = ""

    /// Power-user controls stay collapsed by default to keep the panel
    /// approachable for a first read.
    @State private var showAdvanced = false

    @State private var selection: ComputerUseTab?
    /// Installed Computer Use catalog models, for the models row badge.
    @State private var installedModelCount = 0

    var body: some View {
        SettingsDrillInHost(rootTitle: L("Computer Use"), selection: $selection) {
            overview
        } detail: { item in
            detail(item)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.surface.canvas)
        .environment(\.theme, themeManager.currentTheme)
        .task { installedModelCount = ComputerUseModelCatalog.installedModels().count }
        .onReceive(NotificationCenter.default.publisher(for: .localModelsChanged)) { _ in
            installedModelCount = ComputerUseModelCatalog.installedModels().count
        }
        .onChange(of: managementState.computerUseSubTabRequest) { _, _ in
            applySubTabRequestIfNeeded()
        }
        .onAppear {
            applySubTabRequestIfNeeded()
            permissionService.startPeriodicRefresh(interval: 2.0)
        }
        .onDisappear {
            permissionService.stopPeriodicRefresh()
        }
    }

    private func applySubTabRequestIfNeeded() {
        guard let requested = managementState.computerUseSubTabRequest else { return }
        managementState.computerUseSubTabRequest = nil
        switch ComputerUseTab(rawValue: requested) {
        case .setup: selection = nil
        case .models: managementState.openLocalModels(kind: .computerUse)
        case let tab?: selection = tab
        case nil: break
        }
    }

    // MARK: - Overview

    private var overview: some View {
        SettingsPage {
            SettingsPageHeader(
                title: "Computer Use",
                subtitle: "Let agents operate macOS apps on your behalf",
                onRefresh: { permissionService.refreshAllPermissions() },
                refreshHelp: "Refresh permission status"
            )
        } content: {
            setupCard
            CapabilityAgentToggles(
                flag: .computerUse,
                subtitle: L(
                    "Turn Computer Use on for each custom agent that should operate your apps. The Default agent can't use it."
                ),
                emptyHint: L("Create an agent in the Agents tab, then turn Computer Use on for it here.")
            )
            .settingsLandingAnchor("computerUse.enable")
            SettingsSection(title: "Settings") {
                SettingsDrillInRows(items: ComputerUseTab.drillInItems) { selection = $0 }
                SettingsNavigationRow(
                    icon: ComputerUseTab.models.icon,
                    title: ComputerUseTab.models.title,
                    subtitle: ComputerUseTab.models.subtitle,
                    badge: installedModelCount,
                    anchorId: "computerUse.models"
                ) {
                    managementState.openLocalModels(kind: .computerUse)
                }
            }
            howItWorksCard
        }
    }

    @ViewBuilder
    private func detail(_ item: ComputerUseTab) -> some View {
        SettingsPage {
            SettingsPageHeader(title: item.title, subtitle: item.subtitle)
        } content: {
            switch item {
            case .screenContext:
                ScreenContextAgentToggles()
                    .settingsLandingAnchor("computerUse.screenContext")
                screenContextCard
            default:
                policyCard
                ComputerUseAgentCeilings()
                    .settingsLandingAnchor("computerUse.agentCeilings")
                consentCard
                advancedCard
            }
        }
    }

    // MARK: - How it works

    private var howItWorksCard: some View {
        SettingsSection(title: "How It Works") {
            CapabilityExplainerRow(
                icon: "eye",
                title: "Reads the screen",
                text: L("Reads what's on screen to understand each app, from on-screen text by default.")
            )
            CapabilityExplainerRow(
                icon: "cursorarrow.click.2",
                title: "Acts for you",
                text: L(
                    "Clicks, types, and scrolls through a goal step by step, showing every action in a live feed in chat."
                )
            )
            CapabilityExplainerRow(
                icon: "checkmark.circle",
                title: "Checks each step",
                text: L(
                    "Confirms each step worked before the next. Anything that changes or sends something follows your Autonomy level, and you can stop a run any time."
                )
            )
        }
    }

    // MARK: - Setup card (readiness + permissions)

    private var isAccessibilityGranted: Bool {
        permissionService.permissionStates[.accessibility] ?? false
    }

    private var setupCard: some View {
        SettingsSection(
            title: "Setup",
            subtitle: isAccessibilityGranted
                ? "Computer Use can control apps once you enable it for an agent."
                : "Grant Accessibility below so agents can read and control apps."
        ) {
            StatusChip(
                isAccessibilityGranted ? L("Ready to use") : L("Needs Accessibility permission"),
                tone: isAccessibilityGranted ? .success : .warning,
                icon: isAccessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
        } content: {
            SettingsPermissionRow(
                permission: .accessibility,
                description: L("Lets agents read on-screen elements and click, type, and scroll for you.")
            )
            SettingsPermissionRow(
                permission: .screenRecording,
                isOptional: true,
                description: L(
                    "Only needed if an agent reads the screen visually (screenshots). The standard mode works without it."
                )
            )
        }
    }

    // MARK: - Consent card (safety)

    private var consentCard: some View {
        SettingsSection(title: "Staying in Control") {
            CapabilityExplainerRow(
                icon: "eye",
                title: "Reading runs on its own",
                text: L("Reading the screen never changes anything, so it always runs automatically."),
                tint: theme.status.success.foreground
            )
            CapabilityExplainerRow(
                icon: "hand.raised",
                title: "Changes ask first",
                text: L(
                    "Actions that change or send something pause for your approval, based on the autonomy level above."
                ),
                tint: theme.status.warning.foreground
            )
            CapabilityExplainerRow(
                icon: "stop.circle",
                title: "Stop any time",
                text: L("Stop a run at any time from the activity feed in chat or the status pill.")
            )
            SettingsToggle(
                title: "Lock App While Working",
                description:
                    "Tints the window the agent is using and blocks your clicks and keystrokes to it until the run ends. Press Esc or Stop on the status pill to take back control.",
                anchorId: "computerUse.lockApp",
                isOn: Binding(
                    get: { policy.lockAppWhileWorking },
                    set: {
                        policy.lockAppWhileWorking = $0
                        persist()
                    }
                )
            )
            SettingsStepperRow(
                label: "Max Steps per Run",
                help:
                    "How many actions one Computer Use run may take before it stops and reports its progress. Agents can ask for fewer, never more.",
                value: Binding(
                    get: { policy.maxStepsPerRun },
                    set: {
                        policy.maxStepsPerRun = DelegatedStepLimit.clamp($0)
                        persist()
                    }
                ),
                range: DelegatedStepLimit.range,
                step: 10,
                anchorId: "computerUse.maxSteps"
            )
        }
    }

    // MARK: - Screen context preview

    private var screenContextCard: some View {
        SettingsSection(
            title: "Preview",
            subtitle: L(
                "What an agent would see right now. It's built from on-screen text only — no screenshots — and is scrubbed by the Privacy Filter before it reaches a cloud model."
            )
        ) {
            ScreenContextPreview(
                accessibilityHint: "Grant Accessibility on the Computer Use page to preview what would be shared."
            )
        }
    }

    // MARK: - Autonomy card

    private var policyCard: some View {
        SettingsSection(title: "Autonomy") {
            VStack(alignment: .leading, spacing: theme.space.s16) {
                bodyText(
                    "Choose how much an agent can do on its own. Per-app rules and each agent's own ceiling can only make this stricter — never less safe."
                )

                VStack(spacing: theme.space.s8) {
                    ForEach(AutonomyPreset.allCases) { preset in
                        presetOptionRow(preset)
                    }
                }

                whatHappensSummary
            }
        }
    }

    private func presetOptionRow(_ preset: AutonomyPreset) -> some View {
        let isSelected = policy.globalPreset == preset
        return Button {
            policy.globalPreset = preset
            persist()
        } label: {
            HStack(spacing: theme.space.s12) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .glyphSize(.medium)
                    .foregroundColor(isSelected ? theme.text.link : theme.text.tertiary)

                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text(preset.displayLabel)
                        .font(SettingsFont.sectionTitle)
                        .foregroundColor(theme.text.primary)
                    Text(preset.detail)
                        .font(SettingsFont.rowDescription)
                        .foregroundColor(theme.text.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
            }
            .padding(theme.space.s12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .settingsChrome(isSelected ? .selected : .control)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }

    /// A live, plain-language readout of what the selected global preset
    /// actually does for each effect class, so the abstract stance becomes
    /// concrete. Mirrors `AutonomyPreset.disposition(for:)` exactly.
    private var whatHappensSummary: some View {
        VStack(alignment: .leading, spacing: theme.space.s10) {
            Text("What this means right now", bundle: .module)
                .font(SettingsFont.smallLabel)
                .foregroundColor(theme.text.secondary)

            VStack(spacing: theme.space.s8) {
                ForEach(EffectClass.allCases, id: \.self) { effect in
                    effectSummaryRow(effect)
                }
            }
        }
        .padding(theme.space.s12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.inset)
    }

    private func effectSummaryRow(_ effect: EffectClass) -> some View {
        let info = effectInfo(effect)
        let disposition = policy.globalPreset.disposition(for: effect)
        return HStack(spacing: theme.space.s10) {
            Image(systemName: info.icon)
                .glyphSize(.caption)
                .foregroundColor(theme.text.secondary)
                .frame(width: 18, alignment: .center)

            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(LocalizedStringKey(info.title), bundle: .module)
                    .font(SettingsFont.compactLabel)
                    .foregroundColor(theme.text.primary)
                Text(LocalizedStringKey(info.example), bundle: .module)
                    .font(SettingsFont.footnote)
                    .foregroundColor(theme.text.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            dispositionPill(disposition)
        }
    }

    private func dispositionPill(_ disposition: AutonomyDisposition) -> some View {
        let color = dispositionColor(disposition)
        return StatusChip(disposition.displayLabel, tint: color)
    }

    private func dispositionColor(_ disposition: AutonomyDisposition) -> Color {
        switch disposition {
        case .allow: return theme.status.success.foreground
        case .confirm: return theme.status.warning.foreground
        case .deny: return theme.status.error.foreground
        }
    }

    /// Icon + plain-language label + example for each effect class, shown in
    /// the "What this means right now" summary.
    private func effectInfo(_ effect: EffectClass) -> (icon: String, title: String, example: String) {
        switch effect {
        case .read:
            return ("eye", "Looking", "Reading and finding things on screen")
        case .navigate:
            return ("cursorarrow.click", "Navigating", "Clicking links, scrolling, switching apps")
        case .edit:
            return ("pencil", "Editing", "Typing and changing values")
        case .consequential:
            return ("exclamationmark.triangle", "Risky actions", "Sending, deleting, or purchasing")
        }
    }

    // MARK: - Advanced (collapsed)

    private var advancedCard: some View {
        SettingsSection(title: "Advanced") {
            DisclosureGroup(isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: theme.space.s16) {
                    perAppSection
                    allowlistSection
                    cloudVisionSection
                    ComputerUseDiagnosticsPanel(policy: policy)
                }
                .padding(.top, theme.space.s16)
            } label: {
                HStack(spacing: theme.space.s8) {
                    Text("Per-app rules, app allowlist, and cloud vision.", bundle: .module)
                        .font(SettingsFont.rowDescription)
                        .foregroundColor(theme.text.tertiary)
                    Spacer()
                }
                .contentShape(Rectangle())
                // The native DisclosureGroup only toggles on the caret; make the
                // whole label row toggle it too.
                .onTapGesture {
                    withAnimation(theme.motion.quick) {
                        showAdvanced.toggle()
                    }
                }
            }
            .tint(theme.text.tertiary)
        }
    }

    private var perAppSection: some View {
        VStack(alignment: .leading, spacing: theme.space.s10) {
            sectionTitle(L("Per-app rules"))
            hintText(
                "Hold a specific app to a stricter stance than your default. A rule can only add caution, never remove it."
            )

            if sortedOverrideKeys.isEmpty {
                SettingsEmptyState(inline: "app.dashed", title: "No rules yet", hint: "Every app uses your default above.")
            } else {
                ForEach(sortedOverrideKeys, id: \.self) { appKey in
                    appRow(icon: "app.dashed", iconColor: theme.text.secondary, name: appKey) {
                        let current = policy.perApp[appKey] ?? .cautious
                        presetPickerMenu(
                            Binding(
                                get: { current },
                                set: {
                                    policy.perApp[appKey] = $0
                                    persist()
                                }
                            ),
                            // Per-app rules can only TIGHTEN (strictest-wins merge), so
                            // a looser preset would silently no-op. Only offer presets
                            // at least as strict as the global default (plus whatever's
                            // currently selected, so a pre-existing rule stays visible).
                            options: perAppPresetOptions(current: current)
                        )
                        removeButton(help: L("Remove rule")) { removeOverride(appKey) }
                    }
                }
            }

            appAddRow(
                placeholder: L("App name (e.g. Mail)"),
                text: $newOverrideApp,
                action: addOverride
            )
        }
    }

    private var allowlistSection: some View {
        VStack(alignment: .leading, spacing: theme.space.s10) {
            sectionTitle(L("App allowlist"))
            hintText(
                "Leave empty to allow Computer Use in any app. Add apps to restrict it to ONLY those — every other app is blocked before any action."
            )

            if (policy.allowlist ?? []).isEmpty {
                SettingsEmptyState(
                    inline: "checkmark.shield",
                    title: "No apps on the allowlist",
                    hint: "Computer Use is allowed in any app."
                )
            } else {
                ForEach(policy.allowlist ?? [], id: \.self) { app in
                    appRow(icon: "checkmark.shield", iconColor: theme.status.success.foreground, name: app) {
                        removeButton(help: L("Remove from allowlist")) { removeAllowlisted(app) }
                    }
                }
            }

            appAddRow(
                placeholder: L("App name to allow"),
                text: $newAllowlistApp,
                action: addAllowlisted
            )
        }
    }

    private var cloudVisionSection: some View {
        VStack(alignment: .leading, spacing: theme.space.s10) {
            sectionTitle(L("Cloud vision"))
            hintText(
                "Perception stays on this Mac by default. If an agent uses a cloud model, you can let it send screenshots for the rare cases on-screen text isn't enough — but only after sensitive text is masked on-device first."
            )

            SettingsToggle(
                title: "Allow Masked Screenshots to Reach a Cloud Model",
                description: "Off by default. Nothing is sent without this and on-device masking.",
                isOn: Binding(
                    get: { cloudVisionConsent.isPersistentlyGranted },
                    set: { cloudVisionConsent.setPersistent($0) }
                )
            )

            // Redaction mode: mask everything (default, safest) vs. mask only
            // detected PII (less strict — leaves non-sensitive text readable).
            SettingsToggle(
                title: "Mask Only Detected Sensitive Text",
                description:
                    "Off (recommended): mask ALL on-screen text before sending. On: send a screenshot where only detected sensitive text (names, emails, numbers, secrets) is masked — other text stays readable to the model.",
                isOn: Binding(
                    get: { cloudVisionConsent.masksOnlyDetectedPII },
                    set: { cloudVisionConsent.setMasksOnlyDetectedPII($0) }
                )
            )

            hintText(
                "Masking runs on-device using OCR + the Privacy Filter (your configured rules plus an on-device model for names/addresses/dates/secrets). Detection isn't perfect — it can miss text OCR can't read or the model doesn't recognize — so \"mask only sensitive text\" trades some privacy for the model seeing more context. Screenshots also require Screen Recording permission; without it the agent stays on accessibility text only."
            )
        }
    }

    // MARK: - Advanced row helpers

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(SettingsFont.compactLabel)
            .foregroundColor(theme.text.primary)
    }

    @ViewBuilder
    private func appRow<Trailing: View>(
        icon: String,
        iconColor: Color,
        name: String,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: theme.space.s10) {
            Image(systemName: icon)
                .glyphSize(.caption)
                .foregroundColor(iconColor)
            Text(name)
                .font(SettingsFont.compactLabel)
                .foregroundColor(theme.text.primary)
            Spacer()
            trailing()
        }
        .padding(.horizontal, theme.space.s8)
        .padding(.vertical, theme.space.s8)
        .settingsChrome(.control)
    }

    private func removeButton(help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "trash")
                .glyphSize(.caption)
                .foregroundColor(theme.status.error.foreground)
        }
        .buttonStyle(PlainButtonStyle())
        .help(Text(help))
    }

    @ViewBuilder
    private func presetPickerMenu(
        _ selection: Binding<AutonomyPreset>,
        options: [AutonomyPreset] = AutonomyPreset.allCases
    ) -> some View {
        SettingsMenuPicker(selection: selection) {
            ForEach(options) { preset in
                Text(preset.displayLabel).tag(preset)
            }
        }
    }

    @ViewBuilder
    private func appAddRow(placeholder: String, text: Binding<String>, action: @escaping () -> Void)
        -> some View
    {
        HStack(spacing: theme.space.s8) {
            SettingsTextField(placeholder: placeholder, text: text, onSubmit: action)
            Button(action: action) {
                Label(L("Add"), systemImage: "plus")
            }
            .assignedSettingsButtonStyle(.secondary, size: .compact)
        }
    }

    // MARK: - Policy mutations

    private var sortedOverrideKeys: [String] {
        policy.perApp.keys.sorted()
    }

    /// Presets a per-app rule may pick: those at least as strict as the global
    /// default on every effect (a looser one would silently no-op under the
    /// strictest-wins merge), plus the currently selected value so an existing
    /// rule never vanishes from its own menu.
    private func perAppPresetOptions(current: AutonomyPreset) -> [AutonomyPreset] {
        let global = policy.globalPreset
        let effects: [EffectClass] = [.navigate, .edit, .consequential]
        return AutonomyPreset.allCases.filter { preset in
            if preset == current { return true }
            return effects.allSatisfy {
                preset.disposition(for: $0) >= global.disposition(for: $0)
            }
        }
    }

    private func persist() {
        if let list = policy.allowlist, list.isEmpty { policy.allowlist = nil }
        ComputerUsePolicyStore.save(policy)
    }

    private func addOverride() {
        let name = newOverrideApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        policy.perApp[AutonomyPolicy.normalize(name)] = .cautious
        newOverrideApp = ""
        persist()
    }

    private func removeOverride(_ key: String) {
        policy.perApp.removeValue(forKey: key)
        persist()
    }

    private func addAllowlisted() {
        let name = newAllowlistApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let normalized = AutonomyPolicy.normalize(name)
        var list = policy.allowlist ?? []
        if !list.contains(where: { AutonomyPolicy.normalize($0) == normalized }) {
            list.append(normalized)
        }
        policy.allowlist = list
        newAllowlistApp = ""
        persist()
    }

    private func removeAllowlisted(_ app: String) {
        policy.allowlist?.removeAll { $0 == app }
        persist()
    }

    // MARK: - Card shell

    /// Standard panel paragraph: 12pt secondary text that wraps freely.
    private func bodyText(_ text: String) -> some View {
        Text(LocalizedStringKey(text), bundle: .module)
            .font(SettingsFont.caption)
            .foregroundColor(theme.text.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Smaller 11pt tertiary helper/caption text.
    private func hintText(_ text: String) -> some View {
        Text(LocalizedStringKey(text), bundle: .module)
            .font(SettingsFont.rowDescription)
            .foregroundColor(theme.text.tertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Compact permission row

/// A compact status + action row for a single system permission. Lighter
/// than `PermissionsView`'s row (no diagnostic test button) since this
/// panel only needs to show grant status and route to System Settings.
/// `isOptional` softens the unmet state (a neutral "Optional" tag instead of
/// an alarming "Not Granted"), and `subtitleOverride` lets the caller supply
/// Computer-Use-specific copy in place of the generic plugin description.
