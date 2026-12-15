//
//  SkillsView.swift
//  osaurus
//
//  The one home for skills: Installed (your skills, added skills and
//  packs, built-ins) and Browse (the public catalog). One search covers
//  both tabs; every route to a new skill ends at the same Add button.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Skills View

struct SkillsView: View {
    @ObservedObject private var badgeStore = ManagementBadgeStore.shared
    @ObservedObject private var themeManager = ThemeManager.shared
    private var skillManager = SkillManager.shared
    @ObservedObject private var catalog = SkillCatalogService.shared
    @ObservedObject private var highlightCoordinator = SettingsHighlightCoordinator.shared
    @StateObject private var packs = InstalledClaudePluginsAggregator()

    private var theme: any ThemeProtocol { themeManager.currentTheme }

    @State private var isCreating = false
    @State private var editingSkill: Skill?
    @State private var hasAppeared = false
    @State private var toastMessage: (text: String, isError: Bool)?
    @State private var exportingSkill: Skill?
    @State private var isProcessing = false
    @State private var showProgress = false
    @State private var searchText = ""
    @State private var selectedTab: SkillsTab = .installed
    @State private var installedFilter: InstalledKind?
    @State private var pendingOverwriteImportURL: URL?
    @State private var pendingOverwriteSkillName = ""
    @State private var showOverwriteConfirmation = false
    @State private var showLinkSheet = false
    @State private var showCatalogSettings = false
    @State private var catalogDetail: SkillCatalogEntry?
    @State private var selectedPackId: String?
    @State private var pendingRemoval: SkillCatalogEntry?
    @State private var packConfigTarget: ClaudePluginInstalled?
    @State private var isUpdatingAll = false

    // MARK: Installed items

    /// How something got onto the Installed tab.
    enum InstalledKind: String, CaseIterable, Hashable {
        case createdByMe
        case added
        case builtIn

        var title: String {
            switch self {
            case .createdByMe: return L("Created by Me")
            case .added: return L("Added")
            case .builtIn: return L("Built-in")
            }
        }
    }

    enum InstalledItem: Identifiable {
        case skill(Skill)
        case pack(ClaudePluginInstalled)

        var id: String {
            switch self {
            case .skill(let skill): return skill.id.uuidString
            case .pack(let pack): return pack.pluginId
            }
        }

        var name: String {
            switch self {
            case .skill(let skill): return skill.name
            case .pack(let pack): return pack.displayName
            }
        }

        var kind: InstalledKind {
            switch self {
            case .pack: return .added
            case .skill(let skill):
                if skill.isBuiltIn { return .builtIn }
                if skill.source != nil || skill.isFromPlugin { return .added }
                return .createdByMe
            }
        }

        func matches(_ query: String) -> Bool {
            switch self {
            case .skill(let skill):
                return skill.name.lowercased().contains(query)
                    || skill.description.lowercased().contains(query)
                    || (skill.category?.lowercased().contains(query) ?? false)
                    || skill.keywords.contains { $0.lowercased().contains(query) }
            case .pack(let pack):
                return pack.displayName.lowercased().contains(query)
                    || (pack.snapshot?.description?.lowercased().contains(query) ?? false)
                    || pack.skills.contains { $0.name.lowercased().contains(query) }
            }
        }
    }

    /// Skills from a pack show as the pack's one row.
    private var allInstalled: [InstalledItem] {
        let packIds = Set(packs.plugins.map(\.pluginId))
        let loose = skillManager.skills
            .filter { skill in
                guard let pluginId = skill.pluginId else { return true }
                return !packIds.contains(pluginId)
            }
            .map(InstalledItem.skill)
        return (loose + packs.plugins.map(InstalledItem.pack))
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var shownInstalled: [InstalledItem] {
        var items = allInstalled
        if let installedFilter { items = items.filter { $0.kind == installedFilter } }
        let lowered = query.lowercased()
        if !lowered.isEmpty { items = items.filter { $0.matches(lowered) } }
        return items
    }

    private var presentKinds: [InstalledKind] {
        let kinds = Set(allInstalled.map(\.kind))
        return InstalledKind.allCases.filter(kinds.contains)
    }

    private var moreInBrowse: Int {
        guard !query.isEmpty else { return 0 }
        return catalog.search(query, limit: 400).filter { !catalog.isAdded($0) }.count
    }

    private var updateCount: Int { catalog.skillsWithUpdates.count + catalog.packsWithUpdates.count }

    private var tabCounts: [SkillsTab: Int] {
        [.installed: allInstalled.count, .browse: catalog.entries.count]
    }

    private var selectedPack: ClaudePluginInstalled? {
        selectedPackId.flatMap { id in packs.plugins.first { $0.pluginId == id } }
    }

    // MARK: Body

    var body: some View {
        alerts(sheets(page))
            .onChange(of: isProcessing || skillManager.isRefreshing) { _, newValue in
                if newValue {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_500_000_000)
                        if isProcessing || skillManager.isRefreshing {
                            withAnimation(theme.motion.quick) { showProgress = true }
                        }
                    }
                } else {
                    withAnimation(theme.motion.quick) { showProgress = false }
                }
            }
            .onChange(of: skillManager.skills) { _, _ in packs.refresh() }
            .onChange(of: presentKinds) { _, kinds in
                if let installedFilter, !kinds.contains(installedFilter) { self.installedFilter = nil }
            }
            .onAppear {
                catalog.loadIfNeeded()
                routeSettingsLanding(highlightCoordinator.pending)
                Task { @MainActor in
                    await skillManager.refresh()
                    packs.refresh()
                    withAnimation(theme.motion.standard.delay(0.05)) { hasAppeared = true }
                }
            }
            .onChange(of: highlightCoordinator.pending) { _, pending in routeSettingsLanding(pending) }
            .onChange(of: exportingSkill) { _, skill in
                if let skill { Task { @MainActor in exportSkill(skill) } }
            }
    }

    private var page: some View {
        ZStack {
            if let entry = catalogDetail {
                SkillCatalogDetailView(
                    entry: entry,
                    onBack: { withAnimation(theme.motion.springAnimation) { catalogDetail = nil } },
                    onAdd: { add(entry) },
                    onRemove: { pendingRemoval = entry }
                )
                .transition(.opacity.combined(with: .move(edge: .trailing)))
            } else if let pack = selectedPack {
                packDetail(pack)
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
            } else {
                mainPage
                    .transition(.opacity.combined(with: .move(edge: .leading)))
            }

            if let toast = toastMessage {
                VStack {
                    Spacer()
                    ThemedToastView(toast.text, type: toast.isError ? .error : .success)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .padding(.bottom, theme.space.s16)
                }
                .zIndex(100)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.surface.canvas)
        .environment(\.theme, theme)
    }

    private func sheets<Content: View>(_ content: Content) -> some View {
        content
            .sheet(isPresented: $isCreating) {
                SkillEditorSheet(
                    mode: .create,
                    onSave: { skill in
                        Task { @MainActor in
                            isProcessing = true
                            defer { isProcessing = false }
                            await skillManager.create(
                                name: skill.name,
                                description: skill.description,
                                version: skill.version,
                                author: skill.author,
                                category: skill.category,
                                keywords: skill.keywords,
                                instructions: skill.instructions
                            )
                            isCreating = false
                            showToast(L("Created \"\(skill.name)\""))
                        }
                    },
                    onCancel: { isCreating = false }
                )
            }
            .sheet(item: $editingSkill) { skill in
                SkillEditorSheet(
                    mode: .edit(skill),
                    onSave: { updated in
                        Task { @MainActor in
                            isProcessing = true
                            defer { isProcessing = false }
                            await skillManager.update(updated)
                            editingSkill = nil
                            showToast(L("Updated \"\(updated.name)\""))
                        }
                    },
                    onCancel: { editingSkill = nil }
                )
            }
            .sheet(isPresented: $showLinkSheet) {
                SkillCatalogLinkSheet(onAdd: { add($0) }, onClose: { showLinkSheet = false })
                    .environment(\.theme, theme)
            }
            .sheet(isPresented: $showCatalogSettings) {
                SkillCatalogSettingsSheet(
                    onAddFromLink: {
                        showCatalogSettings = false
                        showLinkSheet = true
                    },
                    onClose: { showCatalogSettings = false }
                )
                .environment(\.theme, theme)
            }
            .sheet(item: $packConfigTarget) { target in
                if let snapshot = target.snapshot {
                    ClaudePluginUserConfigSheet(
                        pluginId: target.pluginId,
                        pluginName: target.displayName,
                        pluginVersion: target.version,
                        fields: snapshot.userConfigSpec,
                        onSave: {
                            packConfigTarget = nil
                            packs.refresh()
                        }
                    )
                }
            }
    }

    private func alerts<Content: View>(_ content: Content) -> some View {
        content
            .alert(L("Replace Existing Skill?"), isPresented: $showOverwriteConfirmation) {
                Button(L("Cancel"), role: .cancel) {
                    pendingOverwriteImportURL = nil
                    pendingOverwriteSkillName = ""
                }
                Button(L("Replace"), role: .destructive) {
                    guard let url = pendingOverwriteImportURL else { return }
                    pendingOverwriteImportURL = nil
                    pendingOverwriteSkillName = ""
                    Task { @MainActor in
                        await performSkillImport(from: url, overwriteExisting: true)
                    }
                }
            } message: {
                Text(overwriteMessage)
            }
            .themedAlert(
                L("Remove \(pendingRemoval?.name ?? "")?"),
                isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
                message: removalMessage,
                primaryButton: .destructive(L("Remove")) {
                    if let entry = pendingRemoval { remove(entry) }
                },
                secondaryButton: .cancel(L("Cancel"))
            )
    }

    private var overwriteMessage: String {
        L(
            "A skill named \"\(pendingOverwriteSkillName)\" already exists. Replacing it overwrites its instructions and files."
        )
    }

    private var removalMessage: String {
        pendingRemoval?.kind == .pack
            ? L("Removes every skill, command, and connection this pack added.")
            : L("Removes the skill from this Mac. You can add it again from Browse.")
    }

    /// Search results for controls in Catalog Settings open the sheet.
    private func routeSettingsLanding(_ pending: String?) {
        guard let pending, SkillCatalogSettingsSheet.anchorIds.contains(pending) else { return }
        catalogDetail = nil
        selectedPackId = nil
        showCatalogSettings = true
    }

    private var mainPage: some View {
        VStack(spacing: theme.space.s0) {
            headerView

            if showProgress {
                SettingsProgressBar(value: nil, height: 2)
                    .transition(.opacity)
            } else {
                Spacer().frame(height: 2)
            }

            switch selectedTab {
            case .installed:
                installedTab
            case .browse:
                SkillCatalogBrowseView(
                    searchText: searchText,
                    hasAppeared: hasAppeared,
                    onOpen: open,
                    onAdd: add,
                    onOpenSettings: { showCatalogSettings = true }
                )
            }
        }
    }

    // MARK: Installed tab

    private var installedTab: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: theme.space.s8) {
                availabilityHint

                if updateCount > 0 {
                    SettingsCallout(
                        icon: "arrow.down.circle",
                        title: L("Updates Available"),
                        message: updateCount == 1
                            ? L("1 skill or pack has a newer version.")
                            : L("\(updateCount) skills or packs have newer versions."),
                        tone: .info
                    ) {
                        SettingsButton(
                            .primary, L("Update All"), isLoading: isUpdatingAll, size: .compact, verbatim: true,
                            action: updateAll)
                    }
                }

                if presentKinds.count > 1 {
                    FilterChipRow(
                        presentKinds,
                        selection: $installedFilter,
                        allCount: allInstalled.count,
                        title: { $0.title },
                        count: { kind in allInstalled.filter { $0.kind == kind }.count }
                    )
                }

                let shown = shownInstalled
                if shown.isEmpty {
                    emptyState
                } else {
                    SettingsGroup {
                        ForEach(shown) { item in
                            switch item {
                            case .skill(let skill):
                                SkillRow(
                                    skill: skill,
                                    origin: origin(for: skill),
                                    hasUpdate: catalog.hasUpdate(skill),
                                    catalogEntry: catalog.entry(for: skill),
                                    onEdit: { editingSkill = skill },
                                    onExport: { exportingSkill = skill },
                                    onUpdate: { update(skill) },
                                    onOpenCatalog: { entry in open(entry) },
                                    onDelete: { delete(skill) }
                                )
                            case .pack(let pack):
                                PackRow(
                                    pack: pack,
                                    hasUpdate: catalog.packHasUpdate(pluginId: pack.pluginId) || pack.hasUpdate,
                                    onOpen: {
                                        withAnimation(theme.motion.springAnimation) { selectedPackId = pack.pluginId }
                                    }
                                )
                            }
                        }
                    }
                }

                if moreInBrowse > 0 {
                    HStack {
                        Spacer()
                        SettingsButton(
                            .tertiary,
                            moreInBrowse == 1 ? L("1 more in Browse") : L("\(moreInBrowse) more in Browse"),
                            icon: "arrow.right",
                            size: .compact,
                            verbatim: true
                        ) { selectedTab = .browse }
                        Spacer()
                    }
                }
            }
            .settingsPageInsets()
        }
        .opacity(hasAppeared ? 1 : 0)
    }

    /// Who a skill came from, in the row's one origin chip.
    private func origin(for skill: Skill) -> String? {
        if skill.isBuiltIn { return L("Built-in") }
        if let source = skill.source {
            return catalog.collections.first { $0.id == source.repo.lowercased() }?.publisher ?? source.owner
        }
        if let pluginId = skill.pluginId,
            let plugin = PluginRepositoryService.shared.plugins.first(where: { $0.pluginId == pluginId })
        {
            return plugin.displayName
        }
        return nil
    }

    private var availabilityHint: some View {
        HStack(spacing: theme.space.s8) {
            Image(systemName: "info.circle")
                .glyphSize(.footnote, weight: .medium)
                .foregroundColor(theme.text.link)
            Text(
                "A skill loads only when it is relevant. Type /skill-name in chat to use one explicitly.",
                bundle: .module
            )
            .catalogTypography(.body, theme: theme, fallback: SettingsFont.rowDescription)
            .foregroundColor(theme.text.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, theme.space.s12)
        .padding(.vertical, theme.space.s8)
        .settingsChrome(.selected)
    }

    @ViewBuilder
    private var emptyState: some View {
        if query.isEmpty {
            SettingsEmptyState(
                inline: "sparkles",
                title: installedFilter == .createdByMe ? "No skills of your own yet" : "No skills here",
                action: .init(title: "Browse Skills", icon: "square.grid.2x2", handler: { selectedTab = .browse })
            )
            .padding(.vertical, theme.settingsSectionGap)
        } else {
            SettingsEmptyState(inline: "magnifyingglass", title: L("No installed skills match \"\(query)\""))
                .padding(.vertical, theme.settingsSectionGap)
        }
    }

    // MARK: Header

    private var headerView: some View {
        SettingsPageHeader(
            title: "Skills",
            subtitle: "Reusable instructions agents load when a task calls for them",
            count: badgeStore.headerCount(for: .skills),
            onRefresh: {
                Task { @MainActor in
                    await skillManager.refresh()
                    packs.refresh()
                    await catalog.refresh(force: true)
                }
            },
            refreshHelp: "Refresh skills and the catalog",
            isRefreshing: skillManager.isRefreshing || catalog.isRefreshing,
            utilities: {
                SettingsIconButton("gearshape", help: L("Catalog Settings")) { showCatalogSettings = true }
                    .settingsLandingAnchor("skills.catalog.settings")
            },
            primary: {
                SettingsMenuButton(.primary, "Add Skill", icon: "plus") {
                    Button(action: { isCreating = true }) {
                        Label(L("Create Skill"), systemImage: "plus")
                    }
                    Button(action: { showLinkSheet = true }) {
                        Label(L("Add from Link…"), systemImage: "link")
                    }
                    Button(action: { importSkill() }) {
                        Label(L("Add from File…"), systemImage: "doc")
                    }
                }
                .disabled(isProcessing || skillManager.isRefreshing)
            },
            toolbar: {
                SettingsTabsRow(
                    selection: $selectedTab,
                    counts: tabCounts,
                    searchText: $searchText,
                    searchPlaceholder: "Search skills"
                )
            }
        )
    }

    // MARK: Pack detail

    private func packDetail(_ pack: ClaudePluginInstalled) -> some View {
        ClaudePluginDetailView(
            plugin: pack,
            onBack: { withAnimation(theme.motion.springAnimation) { selectedPackId = nil } },
            onUpdate: { try await updatePack(pack) },
            onUninstall: {
                _ = await skillManager.batchUpdates {
                    await ClaudePluginInstaller.shared.uninstall(pluginId: pack.pluginId)
                }
                await skillManager.refresh()
                packs.refresh()
                withAnimation(theme.motion.springAnimation) { selectedPackId = nil }
                showToast(L("Removed \"\(pack.displayName)\""))
            },
            onConfigure: { packConfigTarget = pack },
            onChange: { packs.refresh() }
        )
    }

    // MARK: Actions

    private func open(_ entry: SkillCatalogEntry) {
        withAnimation(theme.motion.springAnimation) {
            if entry.kind == .pack, let id = catalog.packId(for: entry), packs.plugins.contains(where: { $0.pluginId == id }) {
                selectedPackId = id
            } else {
                catalogDetail = entry
            }
        }
    }

    private func add(_ entry: SkillCatalogEntry) {
        Task { @MainActor in
            do {
                let wasAdded = catalog.isAdded(entry)
                try await catalog.add(entry)
                packs.refresh()
                if entry.kind == .pack, let report = catalog.lastPackReport {
                    catalog.lastPackReport = nil
                    if report.requiresAttention {
                        showToast(L("Added \"\(entry.name)\". \(report.totalAttentionItems) need setup."))
                        if let id = catalog.packId(for: entry) {
                            withAnimation(theme.motion.springAnimation) {
                                catalogDetail = nil
                                selectedPackId = id
                            }
                        }
                        return
                    }
                }
                showToast(wasAdded ? L("Updated \"\(entry.name)\"") : L("Added \"\(entry.name)\""))
            } catch {
                showToast(L("Could not add \"\(entry.name)\": \(error.localizedDescription)"), isError: true)
            }
        }
    }

    private func remove(_ entry: SkillCatalogEntry) {
        pendingRemoval = nil
        Task { @MainActor in
            await catalog.remove(entry)
            await skillManager.refresh()
            packs.refresh()
            showToast(L("Removed \"\(entry.name)\""))
        }
    }

    private func update(_ skill: Skill) {
        Task { @MainActor in
            do {
                try await catalog.update(skill)
                showToast(L("Updated \"\(skill.name)\""))
            } catch {
                showToast(L("Could not update \"\(skill.name)\": \(error.localizedDescription)"), isError: true)
            }
        }
    }

    private func updateAll() {
        guard !isUpdatingAll else { return }
        isUpdatingAll = true
        Task { @MainActor in
            defer { isUpdatingAll = false }
            let failed = await catalog.updateAll()
            packs.refresh()
            if failed.isEmpty {
                showToast(L("Everything is up to date"))
            } else {
                showToast(L("Could not update \(failed.joined(separator: ", "))"), isError: true)
            }
        }
    }

    private func delete(_ skill: Skill) {
        Task { @MainActor in
            isProcessing = true
            defer { isProcessing = false }
            await skillManager.delete(id: skill.id)
            showToast(L("Removed \"\(skill.name)\""))
        }
    }

    /// Packs from an indexed collection update from the catalog; older
    /// installs re-read their own repository.
    private func updatePack(_ pack: ClaudePluginInstalled) async throws {
        if catalog.packEntry(forPluginId: pack.pluginId) != nil {
            try await catalog.updatePack(pluginId: pack.pluginId)
        } else if let snap = pack.snapshot {
            let repo = GitHubRepo(owner: snap.sourceOwner, name: snap.sourceRepo, branch: snap.sourceBranch ?? "main")
            let result = try await GitHubSkillService.shared.fetchPlugins(
                from: "https://github.com/\(snap.sourceOwner)/\(snap.sourceRepo)")
            guard let manifest = result.plugins.first(where: { $0.name == snap.name }) else {
                throw GitHubSkillError.noSkillsFound
            }
            _ = await skillManager.batchUpdates {
                await ClaudePluginInstaller.shared.install(
                    selections: [ClaudePluginSelection(manifest: manifest)], from: repo, replaceExisting: true)
            }
        }
        await skillManager.refresh()
        packs.refresh()
    }

    // MARK: Export

    @MainActor
    private func exportSkill(_ skill: Skill) {
        let panel = NSSavePanel()

        if skill.hasAssociatedFiles {
            panel.allowedContentTypes = [.zip]
            panel.nameFieldStringValue = "\(skill.xplaceholder_agentSkillsNamex).zip"
            panel.title = L("Export Skill (Agent Skills Format)")
            panel.message = L("Export as ZIP archive with all associated files")
        } else {
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
            panel.nameFieldStringValue = "SKILL.md"
            panel.title = L("Export Skill (Agent Skills Format)")
            panel.message = L("Export as Agent Skills compatible SKILL.md file")
        }

        panel.begin { response in
            if response == .OK, let url = panel.url {
                Task { @MainActor in
                    self.isProcessing = true
                    defer { self.isProcessing = false }
                    do {
                        if skill.hasAssociatedFiles {
                            let zipURL = try await skillManager.exportSkillAsZip(skill)
                            try FileManager.default.copyItem(at: zipURL, to: url)
                            try? FileManager.default.removeItem(at: zipURL)
                            self.showToast(L("Exported \"\(skill.name)\" as ZIP"))
                        } else {
                            let content = skillManager.exportSkillAsAgentSkills(skill)
                            try content.write(to: url, atomically: true, encoding: .utf8)
                            self.showToast(L("Exported \"\(skill.name)\" as SKILL.md"))
                        }
                    } catch {
                        self.showToast(L("Export failed: \(error.localizedDescription)"), isError: true)
                    }
                }
            }
            self.exportingSkill = nil
        }
    }

    // MARK: Add from File

    /// A `SKILL.md` file or a ZIP of a skill folder. Uses an AppKit
    /// `NSOpenPanel` (not SwiftUI `.fileImporter`) to avoid the dialog
    /// freeze that previously affected the import flow.
    @MainActor
    private func importSkill() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.zip, UTType(filenameExtension: "md") ?? .plainText]
        panel.title = L("Add Skill from File")
        panel.message = L("Choose a SKILL.md file or a ZIP of a skill folder")

        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                await self.performSkillImport(from: url, overwriteExisting: false)
            }
        }
    }

    @MainActor
    private func performSkillImport(from url: URL, overwriteExisting: Bool) async {
        isProcessing = true
        defer { isProcessing = false }
        do {
            if url.pathExtension.lowercased() == "zip" {
                let result = try await skillManager.importSkillFromZip(url, overwriteExisting: overwriteExisting)
                showImportSuccess(for: result.skill, notes: result.notes)
            } else {
                // Read off the main thread so a large file can't hang the UI.
                let content = try await Task.detached(priority: .userInitiated) {
                    try String(contentsOf: url, encoding: .utf8)
                }.value
                let skill = try await skillManager.importSkillFromMarkdown(
                    content,
                    overwriteExisting: overwriteExisting
                )
                showImportSuccess(for: skill, notes: [])
            }
        } catch SkillFileError.skillAlreadyExists(let name) {
            pendingOverwriteImportURL = url
            pendingOverwriteSkillName = name
            showOverwriteConfirmation = true
        } catch {
            showToast(L("Could not add the file: \(error.localizedDescription)"), isError: true)
        }
    }

    @MainActor
    private func showImportSuccess(for skill: Skill, notes: [String]) {
        let note = notes.first.map { " \($0)" } ?? ""
        showToast(L("Added \"\(skill.name)\"") + note)
    }

    // MARK: Toast

    @MainActor
    private func showToast(_ message: String, isError: Bool = false) {
        withAnimation(theme.motion.springAnimation) {
            toastMessage = (message, isError)
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64((isError ? 3.5 : 2.5) * 1_000_000_000))
            withAnimation(theme.motion.quick) {
                toastMessage = nil
            }
        }
    }
}

// MARK: - Skill Row

private struct SkillRow: View {
    @Environment(\.theme) private var inheritedTheme
    private var theme: any ThemeProtocol { inheritedTheme }

    let skill: Skill
    let origin: String?
    let hasUpdate: Bool
    let catalogEntry: SkillCatalogEntry?
    let onEdit: () -> Void
    let onExport: () -> Void
    let onUpdate: () -> Void
    let onOpenCatalog: (SkillCatalogEntry) -> Void
    let onDelete: () -> Void

    @State private var isExpanded = false
    @State private var showDeleteConfirm = false

    private var skillColor: Color { theme.dataInk(seed: skill.name) }
    private var isAdded: Bool { skill.source != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            LibraryRow(
                title: skill.name,
                subtitle: skill.description.isEmpty ? L("No description") : skill.description,
                action: {
                    withAnimation(theme.motion.springAnimation) {
                        isExpanded.toggle()
                    }
                }
            ) {
                SettingsIconTile(icon: "sparkles", size: 32, tint: skillColor)
            } badges: {
                if let origin {
                    StatusChip(origin, tone: .neutral)
                }
                if hasUpdate {
                    StatusChip(L("Update"), tone: .accent, icon: "arrow.down.circle")
                }
            } trailing: {
                SettingsChevron()
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            } menu: {
                Button(action: onEdit) {
                    Label(
                        skill.isBuiltIn || skill.isFromPlugin ? L("View") : L("Edit"),
                        systemImage: skill.isBuiltIn || skill.isFromPlugin ? "eye" : "pencil"
                    )
                }
                if hasUpdate {
                    Button(action: onUpdate) {
                        Label(L("Update"), systemImage: "arrow.down.circle")
                    }
                }
                if let catalogEntry {
                    Button(action: { onOpenCatalog(catalogEntry) }) {
                        Label(L("Details"), systemImage: "info.circle")
                    }
                }
                if !skill.isFromPlugin {
                    Button(action: onExport) {
                        Label(L("Export"), systemImage: "square.and.arrow.up")
                    }
                }
                if !skill.isBuiltIn && !skill.isFromPlugin {
                    Divider()
                    Button(role: .destructive) { showDeleteConfirm = true } label: {
                        Label(isAdded ? L("Remove") : L("Delete"), systemImage: "trash")
                    }
                }
            }

            if isExpanded {
                expandedContent
                    .padding(.leading, 32 + theme.space.s12)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .themedAlert(
            isAdded ? L("Remove Skill") : L("Delete Skill"),
            isPresented: $showDeleteConfirm,
            message: isAdded
                ? L("Remove \"\(skill.name)\" from this Mac? You can add it again from Browse.")
                : L("Are you sure you want to delete \"\(skill.name)\"? This action cannot be undone."),
            primaryButton: .destructive(isAdded ? L("Remove") : L("Delete"), action: onDelete),
            secondaryButton: .cancel(L("Cancel"))
        )
    }

    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            LibraryStatRow(stats: metaStats)

            ScrollView {
                Text(skill.instructions)
                    .catalogTypography(.body, theme: theme, fallback: SettingsFont.monoSmall)
                    .foregroundColor(theme.text.primary)
                    .lineSpacing(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 180)
            .padding(.horizontal, theme.space.s12).padding(.vertical, theme.space.s12)
            .settingsChrome(.control)
        }
        .padding(.bottom, theme.space.s6)
    }

    private var metaStats: [LibraryStat] {
        var stats: [LibraryStat] = [LibraryStat(icon: "tag", text: L("v\(skill.version)"))]
        if let author = skill.author {
            stats.append(LibraryStat(icon: "person", text: author))
        }
        if let category = skill.category {
            stats.append(LibraryStat(icon: "square.grid.2x2", text: category))
        }
        if skill.hasAssociatedFiles {
            stats.append(
                LibraryStat(
                    icon: "folder",
                    text: skill.totalFileCount == 1 ? L("1 file") : L("\(skill.totalFileCount) files")))
        }
        return stats
    }
}

// MARK: - Pack Row

private struct PackRow: View {
    @Environment(\.theme) private var theme

    let pack: ClaudePluginInstalled
    let hasUpdate: Bool
    let onOpen: () -> Void

    private var subtitle: String {
        if let description = pack.snapshot?.description, !description.isEmpty { return description }
        let count = pack.counts.skill
        return count == 1 ? L("1 skill") : L("\(count) skills")
    }

    private var publisher: String {
        pack.snapshot?.authorName ?? pack.snapshot?.sourceOwner ?? pack.sourceLabel
    }

    var body: some View {
        LibraryRow(title: pack.displayName, subtitle: subtitle, action: onOpen) {
            SettingsIconTile(icon: "shippingbox.fill", size: 32, tint: theme.dataInk(seed: pack.displayName))
        } badges: {
            StatusChip(publisher, tone: .neutral)
            if hasUpdate {
                StatusChip(L("Update"), tone: .accent, icon: "arrow.down.circle")
            } else if pack.needsPostInstallAttention {
                StatusChip(L("Needs setup"), tone: .warning)
            }
        } trailing: {
            SettingsChevron()
        }
    }
}

#if DEBUG && canImport(PreviewsMacros)
    #Preview {
        SkillsView()
    }
#endif
