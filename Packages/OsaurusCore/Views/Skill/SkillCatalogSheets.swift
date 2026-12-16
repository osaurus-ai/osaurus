//
//  SkillCatalogSheets.swift
//  osaurus
//
//  Add from Link reads any GitHub link or `owner/repo` and lists the
//  skills or packs it holds, each with the same Add button as Browse.
//  Catalog Settings holds the agent-suggestion switch and the collection
//  list; GitHub sign-in shows only after GitHub limited a request.
//

import SwiftUI

// MARK: - Add from Link

struct SkillCatalogLinkSheet: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var catalog = SkillCatalogService.shared
    private var skillManager = SkillManager.shared

    let onAdd: (SkillCatalogEntry) -> Void
    let onClose: () -> Void

    @State private var link = ""
    @State private var isLooking = false
    @State private var preview: SkillCatalogLinkPreview?
    @State private var errorMessage: String?
    @State private var keepCollection = false

    init(onAdd: @escaping (SkillCatalogEntry) -> Void, onClose: @escaping () -> Void) {
        self.onAdd = onAdd
        self.onClose = onClose
    }

    private var canLookUp: Bool { !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isLooking }

    private var isAlreadyCollection: Bool {
        guard let preview else { return false }
        return catalog.collections.contains { $0.id == preview.collection.id && $0.enabled }
    }

    var body: some View {
        SettingsSheet(
            icon: "link",
            title: "Add from Link",
            subtitle: "Paste a GitHub link or owner/repo. Osaurus finds the skills inside.",
            width: SettingsSheetWidth.regular,
            maxBodyHeight: 480,
            primary: preview == nil
                ? .init(label: "Look Up", isEnabled: canLookUp, isLoading: isLooking, handler: lookUp)
                : .init(label: "Done", handler: finish),
            secondary: .init(label: "Cancel", handler: onClose),
            onClose: onClose
        ) {
            VStack(alignment: .leading, spacing: theme.space.s12) {
                SettingsTextField(
                    placeholder: L("github.com/owner/repo"),
                    text: $link,
                    icon: "link",
                    autofocus: true,
                    onSubmit: { if canLookUp { lookUp() } }
                )
                .onChange(of: link) { _, _ in
                    preview = nil
                    errorMessage = nil
                }

                if let errorMessage {
                    SettingsCallout(
                        icon: "exclamationmark.triangle", title: L("Nothing Found"), message: errorMessage,
                        verbatimMessage: true, tone: .warning)
                }

                if let preview {
                    SettingsSection(title: foundTitle(preview), verbatimTitle: true) {
                        ForEach(preview.entries) { entry in
                            SettingsRow(
                                title: entry.name,
                                description: entry.summary,
                                verbatimTitle: true,
                                verbatimDescription: true,
                                leading: {
                                    SettingsIconTile(
                                        icon: SkillCatalogPresentation.icon(for: entry), size: 28,
                                        tint: theme.dataInk(seed: entry.name))
                                },
                                trailing: {
                                    SkillCatalogAddButton(
                                        isAdded: catalog.isAdded(entry),
                                        isBusy: catalog.busyEntryIds.contains(entry.id),
                                        size: .compact
                                    ) { onAdd(entry) }
                                })
                        }
                    }
                    if !preview.isScoped, !isAlreadyCollection {
                        SettingsToggle(
                            title: "Keep this collection in Browse",
                            description: "New skills from \(preview.collection.repo) appear in Browse and in agents' suggestions.",
                            style: .checkbox,
                            isOn: $keepCollection
                        )
                    }
                }
            }
        }
    }

    private func foundTitle(_ preview: SkillCatalogLinkPreview) -> String {
        let count = preview.entries.count
        if preview.collection.shape == .packs {
            return count == 1 ? L("Found 1 Pack") : L("Found \(count) Packs")
        }
        return count == 1 ? L("Found 1 Skill") : L("Found \(count) Skills")
    }

    private func lookUp() {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        isLooking = true
        errorMessage = nil
        Task {
            defer { isLooking = false }
            do {
                let found = try await catalog.preview(link: text)
                guard link.trimmingCharacters(in: .whitespacesAndNewlines) == text else { return }
                preview = found
                keepCollection = false
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func finish() {
        if keepCollection, let preview { catalog.keepCollection(from: preview) }
        onClose()
    }
}

// MARK: - Catalog Settings

struct SkillCatalogSettingsSheet: View {
    static let anchorIds: Set<String> = ["skills.catalog.agentSuggestions", "skills.catalog.collections"]

    @Environment(\.theme) private var theme
    @ObservedObject private var catalog = SkillCatalogService.shared

    let onAddFromLink: () -> Void
    let onClose: () -> Void

    var body: some View {
        SettingsSheet(
            icon: "gearshape",
            title: "Catalog Settings",
            subtitle: "Choose where Browse finds skills and whether agents can suggest them.",
            width: SettingsSheetWidth.regular,
            maxBodyHeight: 540,
            primary: .init(label: "Done", handler: onClose),
            onClose: onClose
        ) {
            VStack(alignment: .leading, spacing: theme.settingsSectionGap) {
                SettingsSection(title: "Agents") {
                    SettingsToggle(
                        title: "Let Agents Suggest Skills",
                        description:
                            "When an agent with Skills on has no skill for a task, it can suggest one from the catalog. You approve every addition.",
                        anchorId: "skills.catalog.agentSuggestions",
                        isOn: $catalog.agentSuggestionsEnabled
                    )
                }

                SettingsSection(
                    title: "Collections",
                    footer: "Collections are lists of skills published on GitHub.",
                    anchorId: "skills.catalog.collections"
                ) {
                    ForEach(catalog.collections) { collection in
                        if collection.isBundled {
                            SettingsToggle(
                                title: collection.title,
                                description: description(for: collection),
                                verbatim: true,
                                isOn: Binding(
                                    get: { collection.enabled },
                                    set: { catalog.setCollection(collection.id, enabled: $0) })
                            )
                        } else {
                            SettingsRow(
                                title: collection.title,
                                description: description(for: collection),
                                verbatimTitle: true,
                                verbatimDescription: true,
                                leading: { EmptyView() },
                                trailing: {
                                    SettingsButton(.tertiary, L("Remove"), size: .compact, verbatim: true) {
                                        catalog.removeCollection(collection.id)
                                    }
                                })
                        }
                    }
                    SettingsLinkRow(
                        title: "Add a Collection",
                        description: "Paste a GitHub link and tick Keep this collection in Browse.",
                        icon: "link",
                        actionTitle: "Add from Link",
                        action: onAddFromLink
                    )
                }

                if catalog.isRateLimited {
                    SettingsSection(
                        title: "GitHub",
                        footer: "GitHub limits how often Osaurus can check collections without an account.")
                    {
                        GitHubTokenCard()
                    }
                }
            }
        }
    }

    private func description(for collection: SkillCatalogCollection) -> String {
        var parts = [collection.publisher]
        if let count = catalog.entryCount(for: collection.id) {
            let noun = collection.shape == .packs ? (count == 1 ? L("pack") : L("packs")) : (count == 1 ? L("skill") : L("skills"))
            parts.append("\(count) \(noun)")
        }
        if let failure = catalog.failures[collection.id] { parts.append(failure) }
        return parts.joined(separator: " · ")
    }
}
