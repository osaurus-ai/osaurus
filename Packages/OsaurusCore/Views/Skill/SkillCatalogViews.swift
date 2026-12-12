//
//  SkillCatalogViews.swift
//  osaurus
//
//  Browse tab and detail page for the skills catalog. One card shape and
//  one Add button for skills and packs; the detail page answers what it
//  does, what you get, who made it, and what it can do on this Mac, with
//  source, license and files under Details.
//

import AppKit
import SwiftUI

// MARK: - Card

struct SkillCatalogCard: View {
    @Environment(\.theme) private var theme

    let entry: SkillCatalogEntry
    let isAdded: Bool
    let isBusy: Bool
    var animationDelay: Double = 0
    var hasAppeared: Bool = true
    let onOpen: () -> Void
    let onAdd: () -> Void

    var body: some View {
        LibraryCard(
            title: entry.name,
            minHeight: 128,
            animationDelay: animationDelay,
            hasAppeared: hasAppeared,
            action: onOpen
        ) {
            LibraryIcon(symbol: SkillCatalogPresentation.icon(for: entry), tint: theme.dataInk(seed: entry.name))
        } accessory: {
            SkillCatalogAddButton(isAdded: isAdded, isBusy: isBusy, size: .compact, action: onAdd)
        } content: {
            LibraryCardPreview(text: entry.summary, lines: 2)
        } footer: {
            HStack(spacing: theme.space.s6) {
                LibraryStatRow(stats: [LibraryStat(icon: "person", text: entry.publisher)])
                Spacer(minLength: 0)
                ForEach(SkillCatalogPresentation.chips(for: entry), id: \.self) { chip in
                    StatusChip(chip, tone: .neutral)
                }
            }
        }
    }
}

/// Add, which becomes Added.
struct SkillCatalogAddButton: View {
    let isAdded: Bool
    let isBusy: Bool
    var size: SettingsButtonSize = .regular
    let action: () -> Void

    var body: some View {
        SettingsButton(
            isAdded ? .secondary : .primary,
            isAdded ? L("Added") : L("Add"),
            icon: isAdded ? "checkmark" : "plus",
            isLoading: isBusy,
            size: size,
            verbatim: true,
            action: action
        )
        .disabled(isAdded || isBusy)
    }
}

enum SkillCatalogPresentation {
    static func icon(for entry: SkillCatalogEntry) -> String {
        entry.kind == .pack ? "shippingbox.fill" : "sparkles"
    }

    /// At most two: what kind of thing it is (packs only) and whether it
    /// ships code. Shown in the card footer so the header row keeps its
    /// room for the name; a pack's contents are on its detail page.
    static func chips(for entry: SkillCatalogEntry) -> [String] {
        var chips: [String] = []
        if entry.kind == .pack { chips.append(L("Pack")) }
        if entry.runsCode { chips.append(L("Runs code")) }
        return chips
    }
}

// MARK: - Browse

struct SkillCatalogBrowseView: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var catalog = SkillCatalogService.shared
    private var skillManager = SkillManager.shared

    let searchText: String
    let hasAppeared: Bool
    let onOpen: (SkillCatalogEntry) -> Void
    let onAdd: (SkillCatalogEntry) -> Void
    let onOpenSettings: () -> Void

    @State private var selectedCategory: String?
    @State private var selectedCollection: String?

    init(
        searchText: String,
        hasAppeared: Bool,
        onOpen: @escaping (SkillCatalogEntry) -> Void,
        onAdd: @escaping (SkillCatalogEntry) -> Void,
        onOpenSettings: @escaping () -> Void
    ) {
        self.searchText = searchText
        self.hasAppeared = hasAppeared
        self.onOpen = onOpen
        self.onAdd = onAdd
        self.onOpenSettings = onOpenSettings
    }

    private var grid: [GridItem] {
        [GridItem(.adaptive(minimum: 300), spacing: theme.libraryGridGap, alignment: .top)]
    }

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var enabledCollections: [SkillCatalogCollection] { catalog.collections.filter(\.enabled) }

    /// Search or the full list, narrowed by collection; categories are
    /// counted before the category chip applies so every chip keeps a count.
    private var scoped: [SkillCatalogEntry] {
        let base = query.isEmpty ? catalog.entries : catalog.search(query, limit: 400)
        guard let selectedCollection else { return base }
        return base.filter { $0.repo.lowercased() == selectedCollection }
    }

    private var shown: [SkillCatalogEntry] {
        var list = scoped
        if let selectedCategory { list = list.filter { $0.categoryKey == selectedCategory } }
        if showsFeatured {
            let featuredIds = Set(catalog.featured.map(\.id))
            list = list.filter { !featuredIds.contains($0.id) }
        }
        return list
    }

    private var showsFeatured: Bool {
        query.isEmpty && selectedCategory == nil && selectedCollection == nil && !catalog.featured.isEmpty
    }

    private var categoryCounts: [(key: String, count: Int)] {
        var counts: [String: Int] = [:]
        for entry in scoped { counts[entry.categoryKey, default: 0] += 1 }
        return counts.map { (key: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.key < $1.key }
    }

    var body: some View {
        ScrollView {
            SettingsPageContent {
                statusCallouts
                if catalog.entries.isEmpty {
                    if catalog.isRefreshing || catalog.failures.isEmpty {
                        LazyVGrid(columns: grid, spacing: theme.libraryGridGap) {
                            ForEach(0 ..< 6, id: \.self) { _ in MarketplaceSkeletonCard() }
                        }
                    } else {
                        SettingsEmptyState(
                            inline: "wifi.slash", title: "The catalog could not be loaded",
                            hint: "Check your connection, then try again.")
                    }
                } else {
                    filters
                    if showsFeatured {
                        SettingsSection(title: "Featured", layout: .plain) {
                            cards(catalog.featured)
                        }
                        SettingsSection(title: "Everything Else", layout: .plain) {
                            cards(shown)
                        }
                    } else if shown.isEmpty {
                        SettingsEmptyState(
                            inline: "sparkle.magnifyingglass",
                            title: query.isEmpty ? L("Nothing in this category") : L("No skills match \"\(query)\""))
                    } else {
                        cards(shown)
                    }
                }
            }
        }
        .opacity(hasAppeared ? 1 : 0)
        .onChange(of: catalog.collections) { _, collections in
            if let selectedCollection, !collections.contains(where: { $0.id == selectedCollection && $0.enabled }) {
                self.selectedCollection = nil
            }
        }
    }

    @ViewBuilder
    private var statusCallouts: some View {
        if catalog.isRateLimited {
            SettingsCallout(
                icon: "hourglass",
                title: L("GitHub Is Limiting Requests"),
                message: L("Some collections could not refresh. Sign in to GitHub in Catalog Settings to raise the limit."),
                tone: .warning
            ) {
                SettingsButton(.secondary, L("Catalog Settings"), size: .compact, verbatim: true, action: onOpenSettings)
            }
        } else if !catalog.failures.isEmpty, !catalog.entries.isEmpty {
            SettingsCallout(
                icon: "wifi.exclamationmark",
                title: L("Some Collections Did Not Refresh"),
                message: L("Showing what was saved last time."),
                tone: .info
            ) {
                SettingsButton(.secondary, L("Try Again"), size: .compact, verbatim: true) {
                    Task { await catalog.refresh(force: true) }
                }
            }
        }
    }

    private var filters: some View {
        HStack(spacing: theme.space.s8) {
            FilterChipRow(
                categoryCounts.map(\.key),
                selection: $selectedCategory,
                allCount: scoped.count,
                title: { ClaudeMarketplaceCategory(id: $0, count: 0).displayName },
                count: { key in categoryCounts.first { $0.key == key }?.count }
            )
            if enabledCollections.count > 1 {
                SettingsMenuButton(.secondary, collectionTitle, icon: "square.stack") {
                    Button(L("All Collections")) { selectedCollection = nil }
                    Divider()
                    ForEach(enabledCollections) { collection in
                        Button(collection.title) { selectedCollection = collection.id }
                    }
                }
                .fixedSize()
            }
        }
    }

    private var collectionTitle: String {
        guard let selectedCollection, let match = enabledCollections.first(where: { $0.id == selectedCollection })
        else { return L("All Collections") }
        return match.title
    }

    private func cards(_ entries: [SkillCatalogEntry]) -> some View {
        LazyVGrid(columns: grid, spacing: theme.libraryGridGap) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                SkillCatalogCard(
                    entry: entry,
                    isAdded: catalog.isAdded(entry),
                    isBusy: catalog.busyEntryIds.contains(entry.id),
                    animationDelay: Double(min(index, 12)) * 0.03,
                    hasAppeared: hasAppeared,
                    onOpen: { onOpen(entry) },
                    onAdd: { onAdd(entry) }
                )
            }
        }
    }
}

// MARK: - Detail

struct SkillCatalogDetailView: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var catalog = SkillCatalogService.shared
    private var skillManager = SkillManager.shared

    let entry: SkillCatalogEntry
    let onBack: () -> Void
    let onAdd: () -> Void
    let onRemove: () -> Void

    @State private var showDetails = false
    @State private var instructions: String?
    @State private var isLoadingInstructions = false

    init(
        entry: SkillCatalogEntry,
        onBack: @escaping () -> Void,
        onAdd: @escaping () -> Void,
        onRemove: @escaping () -> Void
    ) {
        self.entry = entry
        self.onBack = onBack
        self.onAdd = onAdd
        self.onRemove = onRemove
    }

    private var isAdded: Bool { catalog.isAdded(entry) }
    private var isBusy: Bool { catalog.busyEntryIds.contains(entry.id) }
    private var collection: SkillCatalogCollection? { catalog.collection(for: entry) }
    private var installed: Skill? { catalog.installedSkill(for: entry) }
    private var hasUpdate: Bool { installed.map(catalog.hasUpdate) ?? false }

    var body: some View {
        SettingsPage {
            SettingsPageHeader(
                title: entry.name,
                verbatimTitle: true,
                subtitle: entry.summary.isEmpty ? nil : entry.summary,
                verbatimSubtitle: true,
                leading: {
                    SettingsIconTile(
                        icon: SkillCatalogPresentation.icon(for: entry), size: 32,
                        tint: theme.dataInk(seed: entry.name))
                },
                secondary: {
                    if isAdded {
                        SettingsButton(.secondary, L("Remove"), icon: "trash", verbatim: true, action: onRemove)
                            .disabled(isBusy)
                    }
                },
                primary: {
                    if hasUpdate {
                        SettingsButton(
                            .primary, L("Update"), icon: "arrow.down.circle", isLoading: isBusy, verbatim: true,
                            action: onAdd)
                    } else {
                        SkillCatalogAddButton(isAdded: isAdded, isBusy: isBusy, action: onAdd)
                    }
                }
            )
        } content: {
            whatYouGet
            whoMadeIt
            onThisMac
            details
        }
        .settingsBackDestination("Skills") { onBack() }
    }

    // MARK: Sections

    private var whatYouGet: some View {
        SettingsSection(title: "What You Get") {
            switch entry.kind {
            case .skill:
                SettingsRow(
                    title: L("One skill"),
                    description: fileSummary,
                    verbatimTitle: true,
                    verbatimDescription: true,
                    leading: { SettingsIconTile(icon: "sparkles", size: 28, tint: theme.text.link) },
                    trailing: { EmptyView() })
                SettingsRow(
                    title: L("Use it in chat"),
                    description: L("Agents load it when a task calls for it, or type /\(entry.slug) to use it now."),
                    verbatimTitle: true,
                    verbatimDescription: true,
                    leading: { SettingsIconTile(icon: "text.bubble", size: 28, tint: theme.text.link) },
                    trailing: { EmptyView() })
            case .pack:
                let skillNames = catalog.installedPackSkillNames(for: entry)
                    ?? catalog.packContents(for: entry)?.skills
                SettingsRow(
                    title: packSkillTitle(skillNames),
                    description: skillNames?.joined(separator: ", ") ?? "",
                    verbatimTitle: true,
                    verbatimDescription: true,
                    leading: { SettingsIconTile(icon: "sparkles", size: 28, tint: theme.text.link) },
                    trailing: { EmptyView() })
                if let extras = entry.packExtras {
                    SettingsRow(
                        title: L("Also included"),
                        description: extras,
                        verbatimTitle: true,
                        verbatimDescription: true,
                        leading: { SettingsIconTile(icon: "shippingbox", size: 28, tint: theme.text.link) },
                        trailing: { EmptyView() })
                }
                SettingsRow(
                    title: L("Added and removed together"),
                    description: L("Everything in a pack shows as one item on the Installed tab."),
                    verbatimTitle: true,
                    verbatimDescription: true,
                    leading: { SettingsIconTile(icon: "square.stack", size: 28, tint: theme.text.link) },
                    trailing: { EmptyView() })
            }
        }
    }

    private var whoMadeIt: some View {
        SettingsSection(title: "Who Made It") {
            SettingsRow(
                title: entry.publisher,
                description: collection.map { L("Listed in \($0.title)") } ?? L("Added from a link"),
                verbatimTitle: true,
                verbatimDescription: true,
                leading: { SettingsIconTile(icon: "person", size: 28, tint: theme.text.secondary) },
                trailing: { EmptyView() })
        }
    }

    private var onThisMac: some View {
        SettingsSection(
            title: "What It Can Do on This Mac",
            footer: "Osaurus does not review catalog skills. Add the ones whose publisher you trust."
        ) {
            ForEach(SkillCatalogDetailFacts.capabilities(for: entry, packContents: catalog.packContents(for: entry))) {
                fact in
                SettingsRow(
                    title: fact.title,
                    description: fact.detail,
                    verbatimTitle: true,
                    verbatimDescription: true,
                    leading: { SettingsIconTile(icon: fact.icon, size: 28, tint: theme.text.secondary) },
                    trailing: { EmptyView() })
            }
        }
    }

    @ViewBuilder
    private var details: some View {
        SettingsSection(title: "Details") {
            SettingsRow(
                title: L("Source, license, and files"),
                description: "",
                verbatimTitle: true,
                leading: { EmptyView() },
                trailing: {
                    SettingsButton(
                        .tertiary, showDetails ? L("Hide") : L("Show"),
                        icon: showDetails ? "chevron.up" : "chevron.down", size: .compact, verbatim: true
                    ) {
                        withAnimation(theme.motion.quick) { showDetails.toggle() }
                        if showDetails { loadInstructions() }
                    }
                })
            if showDetails {
                if let url = entry.githubURL {
                    SettingsRow(
                        title: L("Source"),
                        description: sourceLabel,
                        verbatimTitle: true,
                        verbatimDescription: true,
                        leading: { EmptyView() },
                        trailing: {
                            SettingsButton(.tertiary, L("Open"), icon: "arrow.up.right.square", size: .compact, verbatim: true) {
                                NSWorkspace.shared.open(url)
                            }
                        })
                }
                SettingsRow(
                    title: L("License"),
                    description: entry.license ?? collection?.license ?? L("Not stated"),
                    verbatimTitle: true,
                    verbatimDescription: true,
                    leading: { EmptyView() },
                    trailing: { EmptyView() })
                if entry.kind == .skill {
                    SettingsRow(
                        title: L("Files"),
                        description: (["SKILL.md"] + entry.files).joined(separator: "\n"),
                        verbatimTitle: true,
                        verbatimDescription: true,
                        leading: { EmptyView() },
                        trailing: { EmptyView() })
                    instructionsRow
                }
            }
        }
    }

    @ViewBuilder
    private var instructionsRow: some View {
        if isLoadingInstructions {
            SettingsEmptyState(loading: "Loading instructions")
        } else if let instructions {
            ScrollView {
                Text(verbatim: instructions)
                    .catalogTypography(.body, theme: theme, fallback: SettingsFont.monoSmall)
                    .foregroundColor(theme.text.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 260)
            .padding(theme.space.s12)
            .settingsChrome(.control)
        }
    }

    // MARK: Text

    private var fileSummary: String {
        let scripts = entry.files.filter { $0.hasPrefix("scripts/") || SkillCatalogIndexer.isScript($0) }.count
        let others = entry.files.count - scripts
        switch (others, scripts) {
        case (0, 0): return L("Instructions only.")
        case (_, 0): return others == 1 ? L("Instructions plus 1 reference file.") : L("Instructions plus \(others) reference files.")
        case (0, _): return scripts == 1 ? L("Instructions plus 1 script.") : L("Instructions plus \(scripts) scripts.")
        default: return L("Instructions plus \(others) reference files and \(scripts) scripts.")
        }
    }

    private func packSkillTitle(_ skillNames: [String]?) -> String {
        let count = skillNames?.count ?? entry.skillCount ?? 0
        if count == 0 { return L("Skills and tools from \(entry.publisher)") }
        return count == 1 ? L("1 skill") : L("\(count) skills")
    }

    private var sourceLabel: String {
        var label = entry.kind == .skill ? "\(entry.repo)/\(entry.path)" : entry.repo
        if let commit = entry.commit { label += " @ \(commit.prefix(7))" }
        return label
    }

    private func loadInstructions() {
        guard entry.kind == .skill, instructions == nil, !isLoadingInstructions else { return }
        isLoadingInstructions = true
        Task {
            let text = await catalog.instructions(for: entry)
            instructions = text ?? L("The instructions could not be loaded.")
            isLoadingInstructions = false
        }
    }
}

/// Plain statements about what an entry can do once added.
enum SkillCatalogDetailFacts {
    struct Fact: Identifiable {
        let icon: String
        let title: String
        let detail: String
        var id: String { title }
    }

    static func capabilities(
        for entry: SkillCatalogEntry,
        packContents: ClaudeMarketplaceImportabilityCatalog.ComponentSummary?
    ) -> [Fact] {
        var facts: [Fact] = []
        if entry.runsCode {
            facts.append(
                Fact(
                    icon: "terminal",
                    title: L("Runs code"),
                    detail: L("Ships scripts. They run only inside an agent's sandbox, never directly on your Mac.")))
        }
        if let tools = entry.allowedTools, !tools.isEmpty {
            facts.append(
                Fact(
                    icon: "wrench.and.screwdriver",
                    title: L("Expects these tools"),
                    detail: tools.joined(separator: ", ")))
        }
        if let compatibility = entry.compatibility, !compatibility.isEmpty {
            facts.append(Fact(icon: "checklist", title: L("Needs"), detail: compatibility))
        }
        if entry.kind == .pack, packContents?.mcp == true {
            facts.append(
                Fact(
                    icon: "link",
                    title: L("Connects to an outside service"),
                    detail: L("Adds a connection you can sign in to after adding. It stays off until you do.")))
        }
        if entry.kind == .pack, let commands = packContents?.commands, !commands.isEmpty {
            facts.append(
                Fact(
                    icon: "command",
                    title: L("Adds chat commands"),
                    detail: commands.map { "/\($0)" }.joined(separator: ", ")))
        }
        if facts.isEmpty {
            facts.append(
                Fact(
                    icon: "text.alignleft",
                    title: L("Instructions only"),
                    detail: L("It cannot run anything by itself. An agent follows it using the tools it already has.")))
        }
        return facts
    }
}
