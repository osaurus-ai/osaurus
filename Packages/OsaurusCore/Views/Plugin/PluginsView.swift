//
//  PluginsView.swift
//  osaurus
//
//  Manage plugins: browse repository, install, update, and configure installed plugins.
//

import Foundation
import OsaurusRepository
import SwiftUI

struct PluginsView: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    private let repoService = PluginRepositoryService.shared

    private var theme: any ThemeProtocol { themeManager.currentTheme }

    @State private var selectedTab: PluginsTab = .installed
    @State private var searchText: String = ""
    @State private var hasAppeared = false
    @State private var isRefreshButtonLoading = false

    @State private var isRepoRefreshing = false
    @State private var isUpdatingAll = false
    @State private var updatesAvailableCount = 0
    @State private var repoLastError: String?
    @State private var missingPermissionsPerPlugin: [String: [SystemPermission]] = [:]

    @State private var filteredPlugins: [PluginState] = []
    @State private var installedPlugins: [PluginState] = []
    @State private var pluginsWithMissingPermissionsCount = 0

    @State private var showSecretsSheet: Bool = false
    @State private var secretsSheetPluginId: String?
    @State private var secretsSheetPluginName: String?
    @State private var secretsSheetPluginVersion: String?
    @State private var secretsSheetSecrets: [PluginManifest.SecretSpec] = []

    // Detail navigation
    @State private var selectedPlugin: PluginState?

    @ObservedObject private var managementState = ManagementStateManager.shared
    /// Skill packs live on the Skills page; this only decides whether the
    /// Installed tab shows the row pointing there.
    private let skillManager = SkillManager.shared

    // Success toast
    @State private var successMessage: String?

    @ViewBuilder
    private var pluginDetailOverlay: some View {
        if let plugin = selectedPlugin {
            PluginDetailView(
                plugin: plugin,
                missingPermissions: missingPermissionsPerPlugin[plugin.pluginId] ?? [],
                onBack: {
                    withAnimation(theme.motion.springAnimation) {
                        selectedPlugin = nil
                    }
                },
                onUpgrade: { try await repoService.upgrade(pluginId: plugin.pluginId) },
                onUninstall: {
                    try await repoService.uninstall(pluginId: plugin.pluginId)
                    withAnimation(theme.motion.springAnimation) {
                        selectedPlugin = nil
                    }
                },
                onInstall: { try await repoService.install(pluginId: plugin.pluginId) },
                onChange: { reload() }
            )
            .transition(.opacity.combined(with: .move(edge: .trailing)))
        }
    }

    @ViewBuilder
    private var successToastOverlay: some View {
        if let message = successMessage {
            VStack {
                Spacer()
                ThemedToastView(message, type: .success)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .padding(.bottom, theme.space.s16)
            }
            .zIndex(100)
        }
    }

    var body: some View {
        ZStack {
            if selectedPlugin == nil {
                gridContent
                    .transition(.opacity.combined(with: .move(edge: .leading)))
            }

            pluginDetailOverlay
            successToastOverlay
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.surface.canvas)
        .environment(\.theme, theme)
        .onAppear {
            reload()
            if repoService.plugins.isEmpty {
                Task {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    await repoService.refresh()
                    applyPendingPluginDetailRequest()
                }
            }
            withAnimation(theme.motion.standard.delay(0.1)) {
                hasAppeared = true
            }
            applyPendingPluginDetailRequest()
        }
        .onPendingRequest(managementState.$pendingPluginDetailId) {
            applyPendingPluginDetailRequest()
        }
        .task(id: searchText) {
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            await updateFilteredLists()
        }
        .onReceive(PluginRepositoryService.shared.$plugins) { newPlugins in
            if let selected = selectedPlugin,
                let updated = newPlugins.first(where: { $0.pluginId == selected.pluginId })
            {
                selectedPlugin = updated
            }
            Task { await updateFilteredLists() }
            applyPendingPluginDetailRequest(in: newPlugins)
        }
        .onReceive(PluginRepositoryService.shared.$isRefreshing) { isRepoRefreshing = $0 }
        .onReceive(PluginRepositoryService.shared.$updatesAvailableCount) { updatesAvailableCount = $0 }
        .onReceive(PluginRepositoryService.shared.$lastError) { repoLastError = $0 }
        .onPendingRequest(PluginRepositoryService.shared.$pendingSecretsPlugin) {
            if let pluginId = repoService.pendingSecretsPlugin {
                showSecretsSheetForPlugin(pluginId: pluginId)
                repoService.pendingSecretsPlugin = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .toolsListChanged)) { _ in
            reload()
        }
        .sheet(isPresented: $showSecretsSheet) {
            if let pluginId = secretsSheetPluginId {
                ToolSecretsSheet(
                    pluginId: pluginId,
                    agentId: nil,
                    pluginName: secretsSheetPluginName ?? pluginId,
                    pluginVersion: secretsSheetPluginVersion,
                    secrets: secretsSheetSecrets,
                    onSave: { reload() }
                )
            }
        }
    }

    private var totalUpdatesAvailable: Int { updatesAvailableCount }

    /// Upgrade every installed plugin that has an update available. Updates
    /// run serially so we don't race on the shared plugin manager; a single
    /// failure is skipped rather than aborting the rest. Surfaces a summary
    /// toast when finished.
    private func updateAllPlugins() async {
        guard !isUpdatingAll else { return }
        isUpdatingAll = true
        defer { isUpdatingAll = false }

        let outdatedRepo = repoService.plugins.filter { $0.hasUpdate }
        let total = outdatedRepo.count
        guard total > 0 else { return }

        var succeeded = 0
        for plugin in outdatedRepo {
            do {
                try await repoService.upgrade(pluginId: plugin.pluginId)
                succeeded += 1
            } catch {
                // Skip this plugin and continue with the rest.
            }
        }

        reload()
        if succeeded == total {
            showSuccess(succeeded == 1 ? L("Updated 1 plugin") : L("Updated \(succeeded) plugins"))
        } else {
            showSuccess(L("Updated \(succeeded) of \(total) plugins"))
        }
    }

    /// Skill packs moved to the Skills page; one row here says so.
    private var hasSkillPacks: Bool {
        skillManager.skills.contains { $0.pluginId.map(ClaudePluginInstalled.isClaudePluginId) ?? false }
            || !ClaudePluginManifestStore.all().isEmpty
    }

    private var skillPacksRow: some View {
        SettingsLinkRow(
            title: "Skill Packs",
            description: "Skill packs are on the Skills page.",
            icon: "arrow.right",
            actionTitle: "Open Skills",
            anchorId: "plugins.skillPacks"
        ) {
            AppDelegate.shared?.showManagementWindow(initialTab: .skills)
        }
    }

    /// Honor a pending `osaurus://plugins-install?tool=<id>` deeplink request.
    /// switch to the right tab, open the plugin's detail view, then clear the request.
    /// called both on appear and whenever the repo's plugin list updates so the
    /// request can resolve as soon as the plugin becomes known
    private func applyPendingPluginDetailRequest(in plugins: [PluginState]? = nil) {
        guard let pluginId = managementState.pendingPluginDetailId, !pluginId.isEmpty else { return }
        let source = plugins ?? repoService.plugins
        guard let plugin = source.first(where: { $0.pluginId == pluginId }) else {
            // repo not loaded yet so leave the request in place and let the
            // `$plugins` receiver retry once it arrives
            return
        }

        // A superseded plugin that isn't installed has no Browse card to land
        // on (a native feature replaced it) — send the deeplink to the owning
        // native settings tab instead of dead-ending.
        if PluginManager.supersededPluginIds.contains(pluginId), !plugin.isInstalled {
            managementState.pendingPluginDetailId = nil
            AppDelegate.shared?.showManagementWindow(
                initialTab: PluginManager.nativeSettingsTab(forSupersededPlugin: pluginId)
                    ?? .tools
            )
            return
        }

        if !installedPlugins.contains(where: { $0.pluginId == pluginId }) {
            selectedTab = .browse
        }
        withAnimation(theme.motion.springAnimation) {
            selectedPlugin = plugin
        }
        managementState.pendingPluginDetailId = nil
    }

    private func showSecretsSheetForPlugin(pluginId: String) {
        guard let loaded = PluginManager.shared.plugins.first(where: { $0.plugin.id == pluginId }),
            let secrets = loaded.plugin.manifest.secrets,
            !secrets.isEmpty
        else {
            return
        }

        secretsSheetPluginId = pluginId
        secretsSheetPluginName = loaded.plugin.manifest.name ?? pluginId
        secretsSheetPluginVersion = loaded.plugin.manifest.version
        secretsSheetSecrets = secrets
        showSecretsSheet = true
    }

    // MARK: - Grid Content

    private var gridContent: some View {
        VStack(spacing: theme.space.s0) {
            headerBar

            Group {
                switch selectedTab {
                case .installed:
                    installedTabContent
                case .browse:
                    browseTabContent
                }
            }
            .opacity(hasAppeared ? 1 : 0)
        }
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        SettingsPageHeader(
            title: "Plugins",
            subtitle: "Browse and manage plugins",
            onRefresh: {
                Task {
                    isRefreshButtonLoading = true
                    await repoService.refresh()
                    await PluginManager.shared.loadAll()
                    reload()
                    isRefreshButtonLoading = false
                }
            },
            refreshHelp: "Refresh repository",
            isRefreshing: isRefreshButtonLoading,
            toolbar: {
                SettingsTabsRow(
                    selection: $selectedTab,
                    counts: [
                        .installed: installedPlugins.count,
                        .browse: filteredPlugins.count,
                    ],
                    badges: updatesAvailableCount > 0 ? [.installed: updatesAvailableCount] : nil,
                    searchText: $searchText,
                    searchPlaceholder: "Search plugins"
                )
            }
        )
    }

    // MARK: - Installed Tab

    private var installedTabContent: some View {
        Group {
            if installedPlugins.isEmpty {
                VStack(spacing: theme.settingsSectionGap) {
                    if hasSkillPacks {
                        skillPacksRow
                            .padding(.top, theme.settingsPageTop)
                            .settingsPageColumn()
                    }
                    SettingsEmptyState(
                        inline: "puzzlepiece.extension",
                        title: "No plugins installed",
                        hint: searchText.isEmpty ? "Browse the repository" : "Try a different search term"
                    )
                    .frame(maxHeight: .infinity)
                }
            } else {
                ScrollView {
                    SettingsPageContent {
                        if hasSkillPacks {
                            skillPacksRow
                        }
                        if totalUpdatesAvailable > 0 {
                            UpdateAllPluginsBanner(
                                count: totalUpdatesAvailable,
                                isUpdating: isUpdatingAll,
                                action: { Task { await updateAllPlugins() } }
                            )
                        }
                        if pluginsWithMissingPermissionsCount > 0 {
                            ToolPermissionBanner(count: pluginsWithMissingPermissionsCount, subject: .plugins)
                        }

                        LazyVGrid(columns: responsiveGrid, spacing: theme.libraryGridGap) {
                            ForEach(Array(installedPlugins.enumerated()), id: \.element.id) { index, plugin in
                                PluginCard(
                                    plugin: plugin,
                                    missingPermissions: missingPermissionsPerPlugin[plugin.pluginId] ?? [],
                                    animationDelay: Double(index) * 0.05,
                                    hasAppeared: hasAppeared,
                                    onSelect: {
                                        withAnimation(theme.motion.springAnimation) {
                                            selectedPlugin = plugin
                                        }
                                    },
                                    onUpgrade: { try await repoService.upgrade(pluginId: plugin.pluginId) },
                                    onUninstall: {
                                        try await repoService.uninstall(pluginId: plugin.pluginId)
                                        reload()
                                    },
                                    onChange: { reload() }
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Browse Tab

    /// Keep cards readable in the management window's compact layout, while
    /// still using multiple columns when the window has enough room.
    private var responsiveGrid: [GridItem] {
        [
            GridItem(.adaptive(minimum: 340), spacing: theme.libraryGridGap, alignment: .top)
        ]
    }

    private var browseTabContent: some View {
        Group {
            if let errorMessage = repoLastError {
                VStack(spacing: theme.space.s12) {
                    offlineBanner(message: errorMessage)
                        .padding(.top, theme.settingsPageTop)
                        .settingsPageColumn()
                    nativeBrowseGrid
                }
            } else if isRepoRefreshing && filteredPlugins.isEmpty {
                loadingState
            } else if filteredPlugins.isEmpty {
                SettingsEmptyState(
                    inline: "puzzlepiece.extension",
                    title: searchText.isEmpty ? "No plugins available" : "No plugins match your search",
                    hint: searchText.isEmpty ? "" : "Try a different search term"
                )
                .frame(maxHeight: .infinity)
            } else {
                nativeBrowseGrid
            }
        }
    }

    private var loadingState: some View {
        VStack(spacing: theme.space.s16) {
            SettingsSpinner(size: .large)
            Text("Loading repository...", bundle: .module)
                .catalogTypography(.body, theme: theme, fallback: SettingsFont.body)
                .foregroundColor(theme.text.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, theme.space.s64)
    }

    private var nativeBrowseGrid: some View {
        ScrollView {
            SettingsPageContent {
                GitHubTokenCard()
                LazyVGrid(columns: responsiveGrid, spacing: theme.libraryGridGap) {
                    ForEach(Array(filteredPlugins.enumerated()), id: \.element.id) { index, plugin in
                    PluginCard(
                        plugin: plugin,
                        missingPermissions: [],
                        animationDelay: Double(index) * 0.05,
                        hasAppeared: hasAppeared,
                        onSelect: {
                            withAnimation(theme.motion.springAnimation) {
                                selectedPlugin = plugin
                            }
                        },
                        onUpgrade: { try await repoService.upgrade(pluginId: plugin.pluginId) },
                        onUninstall: {
                            try await repoService.uninstall(pluginId: plugin.pluginId)
                            reload()
                        },
                        onInstall: { try await repoService.install(pluginId: plugin.pluginId) },
                        onChange: { reload() }
                    )
                    }
                }
            }
        }
    }

    // MARK: - Empty / Loading States

    private func offlineBanner(message: String) -> some View {
        HStack(spacing: theme.space.s8) {
            Image(systemName: "wifi.slash")
                .glyphSize(.body)
                .foregroundColor(theme.status.warning.foreground)

            Text(message)
                .catalogTypography(.body, theme: theme, fallback: SettingsFont.body)
                .foregroundColor(theme.text.secondary)

            Spacer()

            Button(action: {
                Task {
                    isRefreshButtonLoading = true
                    await repoService.refresh()
                    isRefreshButtonLoading = false
                }
            }) {
                Text("Retry", bundle: .module)
                    .catalogTypography(.label, theme: theme, fallback: SettingsFont.compactLabel)
                    .foregroundColor(theme.text.link)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(isRepoRefreshing)
        }
        .padding(.horizontal, theme.space.s12).padding(.vertical, theme.space.s12)
        .settingsChrome(.status(.warning))
    }

    // MARK: - Success Toast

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

    // MARK: - Helpers

    // Matching policy for all three plugin lists: fuzzy subsequence matching
    // is reserved for short identifier fields (name / id), where it enables
    // abbreviation-style queries. Prose fields (description, keywords,
    // author, category) use token / substring matching only — a query's
    // characters almost always appear in order somewhere in a description,
    // so subsequence matching there surfaced completely unrelated plugins.

    /// Repository plugins hidden from the Browse tab's discovery list (but
    /// not superseded — an installed copy still loads and keeps its
    /// Installed-tab card). Telegram connections are set up from Settings →
    /// Channels now, so its plugin card only confused discovery.
    nonisolated static let hiddenFromBrowsePluginIds: Set<String> = [
        TelegramCredentialStore.pluginId  // "osaurus.telegram"
    ]

    nonisolated private static func pluginMatchesQuery(_ plugin: PluginState, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let prepared = SearchService.PreparedQuery(query)
        return SearchService.matches(prepared, in: plugin.pluginId)
            || SearchService.matches(prepared, in: plugin.name ?? "")
            || SearchService.matches(prepared, in: plugin.pluginDescription ?? "", allowFuzzy: false)
    }

    private func updateFilteredLists() async {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentPlugins = repoService.plugins

        let (browseResult, installedResult) =
            await Task.detached(priority: .userInitiated) {
                // Superseded plugins (native search replaced osaurus.search)
                // are hidden from Browse unless already installed — new users
                // shouldn't be offered a plugin whose tools never register.
                // Existing installs keep their card (with the "Built into
                // Osaurus" banner) so the uninstall path stays reachable.
                // `hiddenFromBrowsePluginIds` entries are likewise discovery-
                // hidden only: installed copies keep working and stay
                // manageable from the Installed tab.
                let browse = currentPlugins.filter {
                    Self.pluginMatchesQuery($0, query: query)
                        && ($0.isInstalled
                            || (!PluginManager.supersededPluginIds.contains($0.pluginId)
                                && !Self.hiddenFromBrowsePluginIds.contains($0.pluginId)))
                }
                let installed =
                    currentPlugins
                    .filter { $0.isInstalled && Self.pluginMatchesQuery($0, query: query) }
                    .sorted { $0.displayName < $1.displayName }
                return (browse, installed)
            }.value

        guard !Task.isCancelled else { return }

        filteredPlugins = browseResult
        installedPlugins = installedResult

        var permissionCount = 0
        var missingPerms: [String: [SystemPermission]] = [:]
        for plugin in installedResult {
            let toolNames = (plugin.capabilities?.tools ?? []).map { $0.name }
            var missing = Set<SystemPermission>()
            for name in toolNames {
                if let info = ToolRegistry.shared.policyInfo(for: name) {
                    for (perm, granted) in info.systemPermissionStates where !granted {
                        missing.insert(perm)
                    }
                }
            }
            if !missing.isEmpty {
                missingPerms[plugin.pluginId] = Array(missing).sorted { $0.rawValue < $1.rawValue }
                permissionCount += 1
            }
        }
        missingPermissionsPerPlugin = missingPerms
        pluginsWithMissingPermissionsCount = permissionCount
    }

    private func reload() {
        updatesAvailableCount = repoService.updatesAvailableCount
        Task { await updateFilteredLists() }
    }
}

#if DEBUG && canImport(PreviewsMacros)
    #Preview {
        PluginsView()
    }
#endif

// MARK: - Plugin Card (Grid)

private struct PluginCard: View {
    @Environment(\.theme) private var inheritedTheme
    @Environment(\.isEnabled) private var inspectionEnabled
    private var theme: any ThemeProtocol { inheritedTheme }
    let plugin: PluginState
    let missingPermissions: [SystemPermission]
    let animationDelay: Double
    let hasAppeared: Bool
    let onSelect: () -> Void
    var onUpgrade: (() async throws -> Void)?
    var onUninstall: (() async throws -> Void)?
    var onInstall: (() async throws -> Void)?
    var onChange: (() -> Void)?

    @State private var errorMessage: String?
    @State private var showError = false
    @State private var showKeyMismatch = false
    @State private var hasMissingSecrets = false
    @State private var cachedSecrets: [PluginManifest.SecretSpec] = []
    @State private var showSecretsSheet = false

    private var hasMissingPermissions: Bool { !missingPermissions.isEmpty }
    private var pluginColor: Color {
        plugin.hasLoadError
            ? theme.status.error.foreground
            : hasMissingPermissions || hasMissingSecrets
                ? theme.status.warning.foreground
                : theme.action.primary.default.background
    }

    private func handleInstallError(_ error: Error) {
        if let installError = error as? PluginInstallError, case .authorKeyMismatch = installError {
            showKeyMismatch = true
        } else {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    var body: some View {
        LibraryCard(
            title: plugin.displayName,
            animationDelay: animationDelay,
            hasAppeared: hasAppeared,
            action: onSelect
        ) {
            LibraryIcon(
                symbol: plugin.hasLoadError ? "exclamationmark.triangle.fill" : "puzzlepiece.extension.fill",
                tint: pluginColor
            )
        } badges: {
            if let version = plugin.installedVersion ?? plugin.latestVersion {
                StatusChip(L("v\(version.description)"), tone: .neutral)
            }
            statusBadge
            if plugin.isInstalling {
                SettingsSpinner(size: .mini)
            }
        } content: {
            if let description = plugin.pluginDescription {
                LibraryCardPreview(text: description)
            }
        } footer: {
            LibraryStatRow(stats: stats)
        } menu: {
            menuItems
        }
        .onAppear {
            if let loaded = PluginManager.shared.plugins.first(where: { $0.plugin.id == plugin.pluginId }) {
                cachedSecrets = loaded.plugin.manifest.secrets ?? []
            }
            updateSecretsStatus()
        }
        .themedAlert(
            "Error",
            isPresented: $showError,
            message: errorMessage ?? "Unknown error",
            primaryButton: .primary("OK") {}
        )
        .themedAlert(
            "Signing Key Changed",
            isPresented: $showKeyMismatch,
            message:
                "The signing key for \"\(plugin.displayName)\" has changed. Uninstall the plugin and reinstall it to accept the new key.",
            primaryButton: .destructive("Uninstall") {
                guard let onUninstall else { return }
                Task {
                    do {
                        try await onUninstall()
                        onChange?()
                    } catch {
                        errorMessage = error.localizedDescription
                        showError = true
                    }
                }
            },
            secondaryButton: .cancel("Cancel")
        )
        .sheet(isPresented: $showSecretsSheet) {
            ToolSecretsSheet(
                pluginId: plugin.pluginId,
                agentId: nil,
                pluginName: plugin.displayName,
                pluginVersion: plugin.installedVersion?.description,
                secrets: cachedSecrets,
                onSave: {
                    updateSecretsStatus()
                    onChange?()
                }
            )
        }
    }

    // MARK: - Status Badge

    @ViewBuilder
    private var statusBadge: some View {
        if PluginManager.supersededPluginIds.contains(plugin.pluginId) && plugin.isInstalled {
            StatusChip(L("Built into Osaurus"), tone: .accent, icon: "checkmark.seal.fill")
        } else if plugin.hasLoadError {
            StatusChip(L("Error"), tone: .error, icon: "exclamationmark.triangle.fill")
        } else if hasMissingSecrets {
            StatusChip(L("Key Required"), tone: .warning, icon: "key.fill")
        } else if hasMissingPermissions {
            StatusChip(L("Permission"), tone: .warning, icon: "lock.shield")
        } else if plugin.hasUpdate {
            StatusChip(L("Update"), tone: .warning, icon: "arrow.up.circle.fill")
        } else if plugin.isInstalled {
            StatusChip(L("Installed"), tone: .success, icon: "checkmark.circle.fill")
        }
    }

    // MARK: - Card Menu

    @ViewBuilder
    private var menuItems: some View {
        Button(action: onSelect) {
            Label {
                Text("View Details", bundle: .module)
            } icon: {
                Image(systemName: "info.circle")
            }
        }
        if plugin.hasUpdate, let onUpgrade {
            Button {
                Task {
                    do { try await onUpgrade() } catch { handleInstallError(error) }
                }
            } label: {
                Label {
                    Text("Update", bundle: .module)
                } icon: {
                    Image(systemName: "arrow.up.circle.fill")
                }
            }
        }
        if !cachedSecrets.isEmpty {
            Button {
                showSecretsSheet = true
            } label: {
                Label(
                    hasMissingSecrets ? L("Configure Secrets") : L("Edit Secrets"),
                    systemImage: "key.fill"
                )
            }
        }
        if !plugin.isInstalled, let onInstall {
            Button {
                Task {
                    do { try await onInstall() } catch { handleInstallError(error) }
                }
            } label: {
                Label {
                    Text("Install", bundle: .module)
                } icon: {
                    Image(systemName: "arrow.down.circle.fill")
                }
            }
        }
        if plugin.isInstalled, let onUninstall {
            Divider()
            Button(role: .destructive) {
                Task {
                    do { try await onUninstall() } catch {
                        errorMessage = error.localizedDescription
                        showError = true
                    }
                }
            } label: {
                Label {
                    Text("Uninstall", bundle: .module)
                } icon: {
                    Image(systemName: "trash")
                }
            }
        }
    }

    private var stats: [LibraryStat] {
        var stats: [LibraryStat] = []
        let toolCount = plugin.capabilities?.tools?.count ?? 0
        let skillCount = plugin.capabilities?.skills?.count ?? 0
        if toolCount > 0 { stats.append(LibraryStat(icon: "wrench.and.screwdriver", text: "\(toolCount)")) }
        if skillCount > 0 { stats.append(LibraryStat(icon: "lightbulb", text: "\(skillCount)")) }
        if let authors = plugin.authors, !authors.isEmpty {
            stats.append(LibraryStat(icon: "person", text: authors.joined(separator: ", ")))
        }
        if let license = plugin.license { stats.append(LibraryStat(icon: "doc.text", text: license)) }
        return stats
    }

    private func updateSecretsStatus() {
        guard !cachedSecrets.isEmpty else {
            hasMissingSecrets = false
            return
        }
        let specs = cachedSecrets
        let pluginId = plugin.pluginId
        let agentIds = AgentManager.shared.agents.map(\.id)
        Task {
            hasMissingSecrets = await PluginSecretsStatus.anyAgentMissing(
                specs: specs,
                pluginId: pluginId,
                agentIds: agentIds
            )
        }
    }
}

// MARK: - Plugin Detail View

private struct PluginDetailView: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var agentManager = AgentManager.shared

    private var theme: any ThemeProtocol { themeManager.currentTheme }

    let plugin: PluginState
    let missingPermissions: [SystemPermission]
    let onBack: () -> Void
    let onUpgrade: () async throws -> Void
    let onUninstall: () async throws -> Void
    let onInstall: () async throws -> Void
    let onChange: () -> Void

    @State private var errorMessage: String?
    @State private var showError = false
    @State private var showKeyMismatch = false
    @State private var showSecretsSheet = false
    @State private var showDeleteConfirm = false
    /// Confirmation gate for the failed-plugin Retry button — keeps
    /// "tap Retry" separate from "unquarantine + reload" so a user
    /// can't accidentally crash-loop the host on a still-broken
    /// plugin.
    @State private var showRetryConfirm = false
    @State private var readmeContent: String?
    @State private var changelogContent: String?
    @State private var hasMissingSecrets = false
    @State private var cachedSecrets: [PluginManifest.SecretSpec] = []

    private var loadedPlugin: PluginManager.LoadedPlugin? {
        PluginManager.shared.loadedPlugin(for: plugin.pluginId)
    }

    private var pluginColor: Color {
        plugin.hasLoadError ? theme.status.error.foreground : theme.action.primary.default.background
    }

    private func handleInstallError(_ error: Error) {
        if let installError = error as? PluginInstallError, case .authorKeyMismatch = installError {
            showKeyMismatch = true
        } else {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    var body: some View {
        SettingsPage {
            detailHeader
        } content: {
            heroMetadata

            if isSuperseded {
                supersededBanner
            }

            if plugin.hasLoadError {
                errorSection
            }

            if hasMissingSecrets && !plugin.hasLoadError && !isSuperseded {
                secretsBanner
            }

            if !missingPermissions.isEmpty && !plugin.hasLoadError && !isSuperseded {
                permissionsBanner
            }

            if readmeContent != nil {
                readmeSection
            }

            capabilitiesSection

            if plugin.isInstalled && !plugin.hasLoadError {
                routesSection
            }

            if changelogContent != nil {
                changelogSection
            }

            externalLinksSection
        }
        .settingsBackDestination("Plugins") { onBack() }
        .onAppear { loadPluginData() }
        .themedAlert(
            L("Error"),
            isPresented: $showError,
            message: errorMessage ?? L("Unknown error"),
            primaryButton: .primary(L("OK")) {}
        )
        .themedAlert(
            L("Signing Key Changed"),
            isPresented: $showKeyMismatch,
            message:
                L(
                    "The signing key for \"\(plugin.displayName)\" has changed. Uninstall the plugin and reinstall it to accept the new key."
                ),
            primaryButton: .destructive(L("Uninstall")) {
                Task {
                    do {
                        try await onUninstall()
                        onChange()
                    } catch {
                        errorMessage = error.localizedDescription
                        showError = true
                    }
                }
            },
            secondaryButton: .cancel(L("Cancel"))
        )
        .themedAlert(
            L("Uninstall Plugin"),
            isPresented: $showDeleteConfirm,
            message: L("Are you sure you want to uninstall \"\(plugin.displayName)\"? This action cannot be undone."),
            primaryButton: .destructive(L("Uninstall")) {
                Task {
                    do {
                        try await onUninstall()
                    } catch {
                        errorMessage = error.localizedDescription
                        showError = true
                    }
                }
            },
            secondaryButton: .cancel(L("Cancel"))
        )
        .themedAlert(
            L("Retry plugin load?"),
            isPresented: $showRetryConfirm,
            message:
                L(
                    "The host quarantined this plugin after it caused a crash during load. Retrying re-runs the same dylib against the same host build, so if the underlying bug (most often a misaligned `osr_host_api` mirror in the plugin) is unfixed it will crash again. Use this only after the plugin has been rebuilt or re-installed. Otherwise, use Uninstall to remove it."
                ),
            primaryButton: .destructive(L("Retry Anyway")) {
                PluginManager.removeFromQuarantine(plugin.pluginId)
                Task {
                    await PluginManager.shared.loadAll(forceReload: true)
                    onChange()
                }
            },
            secondaryButton: .cancel(L("Cancel"))
        )
        .sheet(isPresented: $showSecretsSheet) {
            ToolSecretsSheet(
                pluginId: plugin.pluginId,
                agentId: nil,
                pluginName: plugin.displayName,
                pluginVersion: plugin.installedVersion?.description,
                secrets: cachedSecrets,
                onSave: {
                    updateSecretsStatus()
                    onChange()
                }
            )
        }
    }

    // MARK: - Header

    @ViewBuilder
    private var detailHeader: some View {
        if plugin.isInstalled {
            detailHeader {
                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Text("Uninstall", bundle: .module)
                }
            }
        } else {
            detailHeader { EmptyView() }
        }
    }

    private func detailHeader<Overflow: View>(@ViewBuilder overflow: @escaping () -> Overflow) -> some View {
        SettingsPageHeader(
            title: plugin.displayName,
            verbatimTitle: true,
            subtitle: plugin.pluginDescription,
            verbatimSubtitle: true,
            leading: {
                SettingsIconTile(
                    icon: plugin.hasLoadError ? "exclamationmark.triangle.fill" : "puzzlepiece.extension.fill",
                    size: 32,
                    tint: pluginColor
                )
            },
            status: {
                if let version = plugin.installedVersion ?? plugin.latestVersion {
                    StatusChip(L("v\(version.description)"), tone: .neutral)
                }
            },
            secondary: {
                if plugin.isInstalled && !plugin.hasLoadError, let webConfig = loadedPlugin?.webConfig {
                    SettingsButton(.secondary, "Open Web App", icon: "globe") { openWebApp(webConfig) }
                }
            },
            primary: {
                if plugin.isInstalling {
                    SettingsSpinner()
                } else if plugin.hasUpdate {
                    SettingsButton(.primary, "Update", icon: "arrow.up.circle.fill") {
                        Task {
                            do { try await onUpgrade() } catch { handleInstallError(error) }
                        }
                    }
                } else if !plugin.isInstalled {
                    SettingsButton(.primary, "Install", icon: "arrow.down.circle.fill") {
                        Task {
                            do { try await onInstall() } catch { handleInstallError(error) }
                        }
                    }
                }
            },
            overflow: overflow
        )
    }

    private func openWebApp(_ webConfig: PluginManifest.WebSpec) {
        let port = loadServerPort()
        // Browsers cannot set the X-Osaurus-Agent-Id header
        // on top-level navigation; pass the agent id via the
        // `osr_agent` query param so the server accepts the
        // initial GET. The injected `window.__osaurus.fetch`
        // helper then carries it forward to subsequent calls.
        let agentId = Agent.defaultId.uuidString
        let url = URL(
            string:
                "http://127.0.0.1:\(port)/plugins/\(plugin.pluginId)\(webConfig.mount)?osr_agent=\(agentId)"
        )!
        NSWorkspace.shared.open(url)
    }

    // MARK: - Metadata

    @ViewBuilder
    private var heroMetadata: some View {
        let toolCount = plugin.capabilities?.tools?.count ?? 0
        let skillCount = plugin.capabilities?.skills?.count ?? 0
        let authors = plugin.authors ?? []
        if !authors.isEmpty || plugin.license != nil || toolCount > 0 || skillCount > 0
            || loadedPlugin?.webConfig != nil
        {
            HStack(spacing: theme.space.s12) {
                if !authors.isEmpty {
                    heroStatBadge(icon: "person", text: authors.joined(separator: ", "), color: theme.text.tertiary)
                }
                if let license = plugin.license {
                    heroStatBadge(icon: "doc.text", text: license, color: theme.text.tertiary)
                }
                if toolCount > 0 {
                    heroStatBadge(
                        icon: "wrench.and.screwdriver",
                        text: toolCount == 1 ? L("1 tool") : L("\(toolCount) tools"),
                        color: theme.dataInk(.orange)
                    )
                }
                if skillCount > 0 {
                    heroStatBadge(
                        icon: "lightbulb",
                        text: skillCount == 1 ? L("1 skill") : L("\(skillCount) skills"),
                        color: theme.dataInk(.cyan)
                    )
                }
                if loadedPlugin?.webConfig != nil {
                    heroStatBadge(icon: "globe", text: L("Web App"), color: theme.dataInk(.purple))
                }
            }
        }
    }

    private func heroStatBadge(icon: String, text: String, color: Color) -> some View {
        HStack(spacing: theme.space.s4) {
            Image(systemName: icon)
                .glyphSize(.micro)
            Text(text)
                .catalogTypography(.label, theme: theme, fallback: SettingsFont.smallLabel)
                .lineLimit(1)
        }
        .foregroundColor(color)
    }

    // MARK: - Error Section

    private var errorSection: some View {
        Group {
            if let loadError = plugin.loadError {
                if loadError.hasPrefix(PluginManager.PluginLoadError.consentRequiredPrefix) {
                    detailCard {
                        HStack(spacing: theme.space.s12) {
                            Image(systemName: "lock.shield.fill")
                                .glyphSize(.xlarge)
                                .foregroundColor(theme.status.warning.foreground)

                            VStack(alignment: .leading, spacing: theme.space.s2) {
                                Text("Approval Required", bundle: .module)
                                    .catalogTypography(.heading, theme: theme, fallback: SettingsFont.cardTitle)
                                    .foregroundColor(theme.text.primary)
                                Text("This plugin needs your approval before it can load.", bundle: .module)
                                    .catalogTypography(.caption, theme: theme, fallback: SettingsFont.caption)
                                    .foregroundColor(theme.text.secondary)
                            }

                            Spacer()

                            Button {
                                Task {
                                    do {
                                        try PluginManager.shared.grantConsent(pluginId: plugin.pluginId)
                                        await PluginManager.shared.loadAll()
                                        onChange()
                                    } catch {
                                        errorMessage = error.localizedDescription
                                        showError = true
                                    }
                                }
                            } label: {
                                HStack(spacing: theme.space.s4) {
                                    Image(systemName: "checkmark.shield.fill").glyphSize(.micro)
                                    Text("Allow", bundle: .module).catalogTypography(.label, theme: theme, fallback: SettingsFont.compactLabel)
                                }
                            }
                            .assignedSettingsButtonStyle(.primary)
                        }
                    }
                } else {
                    detailCard {
                        HStack(spacing: theme.space.s12) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .glyphSize(.xlarge)
                                .foregroundColor(theme.status.error.foreground)

                            VStack(alignment: .leading, spacing: theme.space.s2) {
                                Text("Failed to load plugin", bundle: .module)
                                    .catalogTypography(.heading, theme: theme, fallback: SettingsFont.cardTitle)
                                    .foregroundColor(theme.status.error.foreground)
                                Text(loadError)
                                    .catalogTypography(.caption, theme: theme, fallback: SettingsFont.caption)
                                    .foregroundColor(theme.text.secondary)
                                    .lineLimit(5)
                            }

                            Spacer()

                            Button {
                                showRetryConfirm = true
                            } label: {
                                HStack(spacing: theme.space.s4) {
                                    Image(systemName: "arrow.clockwise").glyphSize(.footnote)
                                    Text("Retry", bundle: .module).catalogTypography(.label, theme: theme, fallback: SettingsFont.compactLabel)
                                }
                            }
                            .assignedSettingsButtonStyle(.primary, size: .compact)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Superseded Banner

    private var isSuperseded: Bool {
        PluginManager.supersededPluginIds.contains(plugin.pluginId) && plugin.isInstalled
    }

    /// A native feature replaced this plugin's tools; point the user at the
    /// owning settings tab instead of the plugin's own configuration.
    private var supersededBanner: some View {
        let nativeTab = PluginManager.nativeSettingsTab(forSupersededPlugin: plugin.pluginId)
        let appleApp = AppleApp.allCases.first { $0.supersededPluginId == plugin.pluginId }
        let detail: LocalizedStringKey =
            switch plugin.pluginId {
            case "osaurus.browser":
                "The browser is now a native feature. This plugin's tools and skill are no longer loaded — enable Browser Use on a custom agent under Abilities → Subagents, and manage sessions in Settings → Browser Use. You can uninstall this plugin."
            case "osaurus.search":
                "Web search is now a native feature. This plugin's tools are no longer loaded — configure providers in Settings → Search. You can uninstall this plugin."
            default:
                if let appleApp {
                    "\(appleApp.displayName) tools are now built into Osaurus. This plugin's tools are no longer loaded — turn \(appleApp.displayName) on for a custom agent under Agents → Abilities → Tools (off by default). You can uninstall this plugin."
                } else {
                    "This plugin's functionality is now built into Osaurus. Its tools are no longer loaded. You can uninstall this plugin."
                }
            }
        return detailCard {
            HStack(spacing: theme.space.s12) {
                Image(systemName: "checkmark.seal.fill")
                    .glyphSize(.xlarge)
                    .foregroundColor(theme.text.link)

                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text("Built into Osaurus", bundle: .module)
                        .catalogTypography(.heading, theme: theme, fallback: SettingsFont.cardTitle)
                        .foregroundColor(theme.text.primary)
                    Text(detail, bundle: .module)
                        .catalogTypography(.caption, theme: theme, fallback: SettingsFont.caption)
                        .foregroundColor(theme.text.secondary)
                }

                Spacer()

                if let nativeTab {
                    Button {
                        AppDelegate.shared?.showManagementWindow(initialTab: nativeTab)
                    } label: {
                        HStack(spacing: theme.space.s4) {
                            Image(systemName: nativeTab.icon).glyphSize(.micro)
                            Text("Open \(nativeTab.label) Settings", bundle: .module)
                        }
                    }
                    .assignedSettingsButtonStyle(.primary)
                }

                // One-click cleanup: routes to the same destructive-confirm
                // alert the header trash button uses.
                Button {
                    showDeleteConfirm = true
                } label: {
                    HStack(spacing: theme.space.s4) {
                        Image(systemName: "trash").glyphSize(.micro)
                        Text("Uninstall", bundle: .module)
                            .catalogTypography(.label, theme: theme, fallback: SettingsFont.compactLabel)
                    }
                    .foregroundColor(theme.status.error.foreground)
                    .padding(.horizontal, theme.space.s12)
                    .padding(.vertical, theme.space.s8)
                    .settingsChrome(.status(.error))
                }
                .buttonStyle(PlainButtonStyle())
            }
        }
    }

    // MARK: - Secrets Banner

    private var secretsBanner: some View {
        detailCard {
            HStack(spacing: theme.space.s12) {
                Image(systemName: "key.fill")
                    .glyphSize(.xlarge)
                    .foregroundColor(theme.status.warning.foreground)

                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text("API Keys Required", bundle: .module)
                        .catalogTypography(.heading, theme: theme, fallback: SettingsFont.cardTitle)
                        .foregroundColor(theme.text.primary)
                    Text("This plugin requires credentials to function properly.", bundle: .module)
                        .catalogTypography(.caption, theme: theme, fallback: SettingsFont.caption)
                        .foregroundColor(theme.text.secondary)
                }

                Spacer()

                Button {
                    showSecretsSheet = true
                } label: {
                    HStack(spacing: theme.space.s4) {
                        Image(systemName: "key.fill").glyphSize(.micro)
                        Text("Configure", bundle: .module).catalogTypography(.label, theme: theme, fallback: SettingsFont.compactLabel)
                    }
                }
                .assignedSettingsButtonStyle(.primary)
            }
        }
    }

    // MARK: - Permissions Banner

    private var permissionsBanner: some View {
        detailCard {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                HStack(spacing: theme.space.s8) {
                    Image(systemName: "lock.shield.fill")
                        .glyphSize(.xlarge)
                        .foregroundColor(theme.status.warning.foreground)

                    VStack(alignment: .leading, spacing: theme.space.s2) {
                        Text("System Permissions Required", bundle: .module)
                            .catalogTypography(.heading, theme: theme, fallback: SettingsFont.cardTitle)
                            .foregroundColor(theme.text.primary)
                        Text("Grant the following permissions to use all features:", bundle: .module)
                            .catalogTypography(.caption, theme: theme, fallback: SettingsFont.caption)
                            .foregroundColor(theme.text.secondary)
                    }

                    Spacer()
                }

                HStack(spacing: theme.space.s8) {
                    ForEach(missingPermissions, id: \.rawValue) { perm in
                        Button {
                            SystemPermissionService.shared.requestPermission(perm)
                            onChange()
                        } label: {
                            HStack(spacing: theme.space.s6) {
                                Image(systemName: perm.systemIconName).glyphSize(.footnote)
                                Text("Grant \(perm.displayName)", bundle: .module)
                                    .componentInspectionText(48, role: .caption, fallback: .footnote, weight: 500, theme: theme)
                            }
                        }
                        .assignedSettingsButtonStyle(.primary)
                    }

                    Spacer()

                    Button {
                        if let firstPerm = missingPermissions.first {
                            SystemPermissionService.shared.openSystemSettings(for: firstPerm)
                        }
                    } label: {
                        HStack(spacing: theme.space.s4) {
                            Image(systemName: "gear").glyphSize(.micro)
                            Text("Open Settings", bundle: .module).catalogTypography(.label, theme: theme, fallback: SettingsFont.smallLabel)
                        }
                        .foregroundColor(theme.text.secondary)
                        .padding(.horizontal, theme.space.s8)
                        .padding(.vertical, theme.space.s6)
                        .settingsChrome(.inset)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
        }
    }

    // MARK: - README Section

    private var readmeSection: some View {
        detailSection(title: L("README"), icon: "doc.text.fill") {
            if let content = readmeContent {
                MarkdownMessageView(text: content, baseWidth: 600)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func loadServerPort() -> Int {
        let url = OsaurusPaths.serverConfigFile()
        guard let data = try? Data(contentsOf: url),
            let config = try? JSONDecoder().decode(ServerConfiguration.self, from: data)
        else { return 1337 }
        return config.port
    }

    // MARK: - Capabilities Section

    @ViewBuilder
    private var capabilitiesSection: some View {
        let specTools = plugin.capabilities?.tools ?? []
        let specSkills = plugin.capabilities?.skills ?? []
        if !specTools.isEmpty || !specSkills.isEmpty {
            detailSection(title: L("Capabilities"), icon: "wrench.and.screwdriver.fill") {
                PluginProvidesSummary(tools: specTools, skills: specSkills)
            }
        }
    }

    // MARK: - Routes Section

    @ViewBuilder
    private var routesSection: some View {
        if let loaded = loadedPlugin, !loaded.routes.isEmpty {
            detailSection(title: L("HTTP Routes"), icon: "arrow.left.arrow.right") {
                PluginRoutesSummary(pluginId: plugin.pluginId, routes: loaded.routes)
            }
        }
    }

    // MARK: - Changelog Section

    private var changelogSection: some View {
        detailSection(title: L("Changelog"), icon: "clock.arrow.circlepath") {
            if let content = changelogContent {
                ScrollView {
                    Text(content)
                        .catalogTypography(.caption, theme: theme, fallback: SettingsFont.caption)
                        .foregroundColor(theme.text.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 300)
            }
        }
    }

    // MARK: - External Links Section

    @ViewBuilder
    private var externalLinksSection: some View {
        if let loaded = loadedPlugin,
            let links = loaded.plugin.manifest.docs?.links,
            !links.isEmpty
        {
            detailSection(title: L("Links"), icon: "link") {
                HStack(spacing: theme.space.s12) {
                    ForEach(links, id: \.url) { link in
                        Button {
                            if let url = URL(string: link.url) {
                                NSWorkspace.shared.open(url)
                            }
                        } label: {
                            HStack(spacing: theme.space.s4) {
                                Image(systemName: "link").glyphSize(.micro)
                                Text(link.label).catalogTypography(.label, theme: theme, fallback: SettingsFont.compactLabel)
                            }
                            .foregroundColor(theme.text.link)
                            .padding(.horizontal, theme.space.s8)
                            .padding(.vertical, theme.space.s6)
                            .settingsChrome(.selected)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
            }
        }
    }

    // MARK: - Section Helpers

    private func detailSection<Content: View>(
        title: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            HStack(spacing: theme.space.s8) {
                Image(systemName: icon)
                    .glyphSize(.caption, weight: .semibold)
                    .foregroundColor(theme.text.link)
                Text(title)
                    .catalogTypography(.heading, theme: theme, fallback: SettingsFont.cardTitle)
                    .foregroundColor(theme.text.primary)
            }

            content()
        }
        .padding(.horizontal, theme.space.s16).padding(.vertical, theme.space.s16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.card)
    }

    private func detailCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.horizontal, theme.space.s16).padding(.vertical, theme.space.s16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .settingsChrome(.card)
    }

    // MARK: - Data Loading

    private func loadPluginData() {
        if let loaded = PluginManager.shared.plugins.first(where: { $0.plugin.id == plugin.pluginId }) {
            cachedSecrets = loaded.plugin.manifest.secrets ?? []
        }
        updateSecretsStatus()

        if let loaded = loadedPlugin {
            if let path = loaded.readmePath {
                readmeContent = try? String(contentsOf: path, encoding: .utf8)
            }
            if let path = loaded.changelogPath {
                changelogContent = try? String(contentsOf: path, encoding: .utf8)
            }
        }
    }

    private func updateSecretsStatus() {
        guard !cachedSecrets.isEmpty else {
            hasMissingSecrets = false
            return
        }
        let specs = cachedSecrets
        let pluginId = plugin.pluginId
        let agentIds = agentManager.agents.map(\.id)
        Task {
            hasMissingSecrets = await PluginSecretsStatus.anyAgentMissing(
                specs: specs,
                pluginId: pluginId,
                agentIds: agentIds
            )
        }
    }
}

// MARK: - Plugin Secrets Status

/// Off-main required-secret check for plugin cards and the detail view.
/// Cards run this on every appear while the grid scrolls, so the keychain
/// lookups must never land on the main thread.
enum PluginSecretsStatus {
    static func anyAgentMissing(
        specs: [PluginManifest.SecretSpec],
        pluginId: String,
        agentIds: [UUID]
    ) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            agentIds.contains { agentId in
                !PluginCredentials.missingRequired(specs: specs, pluginId: pluginId, agentId: agentId).isEmpty
            }
        }.value
    }
}

// MARK: - Shared Components

private struct PluginProvidesSummary: View {
    @Environment(\.theme) private var inheritedTheme
    @Environment(\.isEnabled) private var inspectionEnabled
    private var theme: any ThemeProtocol { inheritedTheme }

    let tools: [RegistryCapabilities.ToolSummary]
    let skills: [RegistryCapabilities.SkillSummary]

    var body: some View {
        if !tools.isEmpty || !skills.isEmpty {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                PluginFlowLayout(spacing: theme.space.s6) {
                    ForEach(tools, id: \.name) { tool in
                        StatusChip(tool.name, tone: .neutral, icon: "function")
                            .help(tool.description)
                    }

                    ForEach(skills, id: \.name) { skill in
                        StatusChip(skill.name, tone: .accent, icon: "lightbulb")
                            .help(skill.description)
                    }
                }
            }
        }
    }
}

// MARK: - Flow Layout for Tool Tags

private struct PluginFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let result = arrange(proposal: proposal, subviews: subviews)
        return result.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(proposal: proposal, subviews: subviews)
        for (index, position) in result.positions.enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + position.x, y: bounds.minY + position.y),
                proposal: .unspecified
            )
        }
    }

    private func arrange(proposal: ProposedViewSize, subviews: Subviews) -> (size: CGSize, positions: [CGPoint]) {
        let maxWidth = proposal.width ?? .infinity
        var positions: [CGPoint] = []
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)

            if currentX + size.width > maxWidth && currentX > 0 {
                currentX = 0
                currentY += lineHeight + spacing
                lineHeight = 0
            }

            positions.append(CGPoint(x: currentX, y: currentY))
            lineHeight = max(lineHeight, size.height)
            currentX += size.width + spacing
        }

        return (CGSize(width: maxWidth, height: currentY + lineHeight), positions)
    }
}

// MARK: - Routes Summary

private struct PluginRoutesSummary: View {
    @Environment(\.theme) private var inheritedTheme
    @Environment(\.isEnabled) private var inspectionEnabled
    private var theme: any ThemeProtocol { inheritedTheme }

    let pluginId: String
    let routes: [PluginManifest.RouteSpec]

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            ForEach(routes, id: \.id) { route in
                HStack(spacing: theme.space.s8) {
                    Text(route.methods.joined(separator: ", "))
                        .catalogTypography(.body, theme: theme, fallback: SettingsFont.monoSmall)
                        .foregroundColor(theme.text.link)
                        .padding(.horizontal, theme.space.s6)
                        .padding(.vertical, theme.space.s2)
                        .settingsChrome(.selected)

                    Text("/plugins/\(pluginId)\(route.path)", bundle: .module)
                        .catalogTypography(.body, theme: theme, fallback: SettingsFont.monoSmall)
                        .foregroundColor(theme.text.primary)
                        .lineLimit(1)

                    Spacer()

                    StatusChip(route.auth.rawValue, tint: authColor(route.auth))
                }
            }
        }
    }

    private func authColor(_ auth: PluginManifest.RouteAuth) -> Color {
        switch auth {
        case .none: return theme.dataInk(.green)
        case .verify: return theme.dataInk(.orange)
        case .owner: return theme.dataInk(.blue)
        }
    }
}

// MARK: - Marketplace Skeleton Card

/// Subtle shimmering placeholder shown while the marketplace catalog loads,
/// so the Browse tab feels alive instead of blank.
struct MarketplaceSkeletonCard: View {
    @Environment(\.theme) private var inheritedTheme
    @Environment(\.isEnabled) private var inspectionEnabled
    private var theme: any ThemeProtocol { inheritedTheme }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            HStack(spacing: theme.space.s12) {
                SettingsSkeletonBar(width: 36, height: 36)
                VStack(alignment: .leading, spacing: theme.space.s6) {
                    bar(width: 120, height: 12)
                    bar(width: 64, height: 9)
                }
                Spacer()
            }
            bar(width: nil, height: 10)
            bar(width: 220, height: 10)
            Spacer(minLength: 0)
            bar(width: 90, height: 9)
        }
        .frame(height: 132, alignment: .top)
        .padding(.horizontal, theme.space.s16).padding(.vertical, theme.space.s16)
        .settingsChrome(.card)
        .settingsShimmer()
    }

    @ViewBuilder
    private func bar(width: CGFloat?, height: CGFloat) -> some View {
        SettingsSkeletonBar(width: width, height: height)
    }
}

// MARK: - Update All Plugins Banner

/// Full-width banner surfaced at the top of the Installed tab whenever one or
/// more installed plugins (repository + Claude) have an update available.
/// Mirrors `ToolPermissionBanner`'s styling so the two call-to-action cards
/// read as a family. A single tap upgrades every outdated plugin.
struct UpdateAllPluginsBanner: View {
    @Environment(\.theme) private var inheritedTheme
    @Environment(\.isEnabled) private var inspectionEnabled
    private var theme: any ThemeProtocol { inheritedTheme }
    let count: Int
    let isUpdating: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: theme.space.s12) {
            ZStack {
                Circle()
                    .fill(theme.status.info.background)
                    .frame(width: 36, height: 36)
                Image(systemName: "arrow.up.circle.fill")
                    .glyphSize(.medium)
                    .foregroundColor(theme.text.link)
            }

            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(
                    "\(count) plugin\(count == 1 ? "" : "s") ha\(count == 1 ? "s" : "ve") an update available",
                    bundle: .module
                )
                .catalogTypography(.heading, theme: theme, fallback: SettingsFont.sectionTitle)
                .foregroundColor(theme.text.primary)
                Text("Update them all at once", bundle: .module)
                    .catalogTypography(.body, theme: theme, fallback: SettingsFont.rowDescription)
                    .foregroundColor(theme.text.secondary)
            }

            Spacer()

            Button(action: action) {
                HStack(spacing: theme.space.s4) {
                    if isUpdating {
                        SettingsSpinner(size: .mini)
                    } else {
                        Image(systemName: "arrow.up.circle")
                            .glyphSize(.footnote)
                    }
                    Text(isUpdating ? "Updating..." : "Update all", bundle: .module)
                        .catalogTypography(.label, theme: theme, fallback: SettingsFont.compactLabel)
                }
                .foregroundColor(theme.text.link)
                .padding(.horizontal, theme.space.s12)
                .padding(.vertical, theme.space.s8)
                .settingsChrome(.selected)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(isUpdating)
        }
        .padding(.horizontal, theme.space.s12).padding(.vertical, theme.space.s12)
        .settingsChrome(.selected)
    }
}

// MARK: - Native Plugins Browse (shared with the Tools manager)

/// The native-plugin browse catalog (repository plugins plus the GitHub token
/// card), extracted so the Tools manager's "Native Plugins" tab shows the same
/// list as the Plugins section's Browse tab. Installed plugins are listed
/// first, followed by ones not yet installed. Reuses `PluginCard` and
/// `PluginDetailView` so behaviour stays identical to the Browse tab.
struct NativePluginsBrowseView: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var repoService = PluginRepositoryService.shared

    private var theme: any ThemeProtocol { themeManager.currentTheme }

    @State private var hasAppeared = false
    @State private var selectedPlugin: PluginState?

    /// Keep cards readable in the management window's compact layout, while
    /// still using multiple columns when the window has enough room. Mirrors
    /// `PluginsView.responsiveGrid`.
    private var responsiveGrid: [GridItem] {
        [GridItem(.adaptive(minimum: 340), spacing: theme.libraryGridGap, alignment: .top)]
    }

    /// Installed plugins first, then not-yet-installed ones. Superseded and
    /// browse-hidden plugins are dropped unless already installed, matching the
    /// Plugins Browse tab.
    private var browsePlugins: [PluginState] {
        let visible = repoService.plugins.filter {
            $0.isInstalled
                || (!PluginManager.supersededPluginIds.contains($0.pluginId)
                    && !PluginsView.hiddenFromBrowsePluginIds.contains($0.pluginId))
        }
        func byName(_ lhs: PluginState, _ rhs: PluginState) -> Bool {
            lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
        return visible.filter { $0.isInstalled }.sorted(by: byName)
            + visible.filter { !$0.isInstalled }.sorted(by: byName)
    }

    var body: some View {
        ZStack {
            if selectedPlugin == nil {
                browseGrid
                    .transition(.opacity.combined(with: .move(edge: .leading)))
            }
            detailOverlay
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.surface.canvas)
        .environment(\.theme, theme)
        .onAppear {
            // Populate the repository the first time this tab is shown so the
            // not-installed cards appear without opening the Plugins section.
            if repoService.plugins.isEmpty {
                Task {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    await repoService.refresh()
                }
            }
            withAnimation(theme.motion.standard.delay(0.1)) {
                hasAppeared = true
            }
        }
        .onReceive(repoService.$plugins) { newPlugins in
            // Keep an open detail surface in sync with install/uninstall.
            if let selected = selectedPlugin,
                let updated = newPlugins.first(where: { $0.pluginId == selected.pluginId })
            {
                selectedPlugin = updated
            }
        }
    }

    private var browseGrid: some View {
        Group {
            if browsePlugins.isEmpty {
                emptyState
            } else {
                ScrollView {
                    SettingsPageContent {
                        GitHubTokenCard()
                        LazyVGrid(columns: responsiveGrid, spacing: theme.libraryGridGap) {
                            ForEach(Array(browsePlugins.enumerated()), id: \.element.id) { index, plugin in
                                PluginCard(
                                    plugin: plugin,
                                    missingPermissions: [],
                                    animationDelay: Double(index) * 0.05,
                                    hasAppeared: hasAppeared,
                                    onSelect: {
                                        withAnimation(theme.motion.springAnimation) {
                                            selectedPlugin = plugin
                                        }
                                    },
                                    onUpgrade: { try await repoService.upgrade(pluginId: plugin.pluginId) },
                                    onUninstall: { try await repoService.uninstall(pluginId: plugin.pluginId) },
                                    onInstall: { try await repoService.install(pluginId: plugin.pluginId) },
                                    onChange: {}
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var detailOverlay: some View {
        if let plugin = selectedPlugin {
            PluginDetailView(
                plugin: plugin,
                missingPermissions: [],
                onBack: {
                    withAnimation(theme.motion.springAnimation) {
                        selectedPlugin = nil
                    }
                },
                onUpgrade: { try await repoService.upgrade(pluginId: plugin.pluginId) },
                onUninstall: {
                    try await repoService.uninstall(pluginId: plugin.pluginId)
                    withAnimation(theme.motion.springAnimation) {
                        selectedPlugin = nil
                    }
                },
                onInstall: { try await repoService.install(pluginId: plugin.pluginId) },
                onChange: {}
            )
            .transition(.opacity.combined(with: .move(edge: .trailing)))
        }
    }

    private var emptyState: some View {
        SettingsEmptyState(inline: "puzzlepiece.extension", title: "No plugins available")
            .frame(maxHeight: .infinity)
    }
}
