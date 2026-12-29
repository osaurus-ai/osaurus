//
//  ThemesView.swift
//  osaurus
//
//  General → Appearance → Theme. The bundled presets and the user's themes
//  as a card grid: pick one, make a new one, duplicate, edit (simple
//  editor or JSON), import and export, publish to store.osaurus.ai and
//  install from it. Files live in `~/.osaurus/themes/library`; external
//  edits are picked up when the window regains focus.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ThemesView: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var store = ThemeLibraryStore.shared
    @ObservedObject private var registryRecords = WorkflowRegistryRecordStore.shared
    @ObservedObject private var managementState = ManagementStateManager.shared
    @StateObject private var previews = ThemePreviewCache()

    let onBack: () -> Void

    @State private var editing: ThemeEditorRequest?
    @State private var editingJSON: ThemeDocument?
    /// Opened once the editor sheet has finished dismissing.
    @State private var pendingJSON: ThemeDocument?
    @State private var pendingDelete: ThemeDocument?
    @State private var errorMessage: String?
    @State private var hasAppeared = false
    @State private var sharing: ThemeShareRequest?
    @State private var installing: ThemeInstallRequest?
    @State private var pendingTakeDown: ThemeDocument?

    private var activeId: UUID { themeManager.activeThemeId ?? ThemePresets.osaurusID }

    var body: some View {
        SettingsPage {
            SettingsPageHeader(
                title: "Themes",
                subtitle: "Colors, type and readability for every window",
                count: store.all.count,
                primary: {
                    SettingsButton(.primary, "New Theme", icon: "plus") {
                        editing = ThemeEditorRequest(document: store.makeNew(basedOn: themeManager.activeTheme), isNew: true)
                    }
                },
                overflow: {
                    Button { importTheme() } label: {
                        Label(L("Import Theme…"), systemImage: "square.and.arrow.down")
                    }
                    Button { export(themeManager.activeTheme) } label: {
                        Label(L("Export Active Theme…"), systemImage: "square.and.arrow.up")
                    }
                    Button { NSWorkspace.shared.open(ThemeStoreCopy.storeURL) } label: {
                        Label(L("Browse Themes in Store"), systemImage: "bag")
                    }
                    Divider()
                    Button {
                        try? FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(store.directory)
                    } label: {
                        Label(L("Show Themes Folder"), systemImage: "folder")
                    }
                }
            )
        } content: {
            if themeManager.systemIncreaseContrast {
                SettingsCallout(
                    icon: "circle.lefthalf.filled",
                    title: L("Increase Contrast is on"),
                    message: L("macOS Increase Contrast is on, so every theme uses its high-contrast colors.")
                )
            }
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 300), spacing: theme.libraryGridGap, alignment: .top)],
                spacing: theme.libraryGridGap
            ) {
                ForEach(Array(store.all.enumerated()), id: \.element.id) { index, document in
                    card(document, index: index)
                }
            }
            .settingsLandingAnchor("settings.general.themes")
        }
        .settingsBackDestination("General") { onBack() }
        .sheet(item: $editing, onDismiss: {
            editingJSON = pendingJSON
            pendingJSON = nil
        }) { request in
            ThemeEditorSheet(
                original: request.document,
                isNew: request.isNew,
                onEditJSON: { saved in
                    pendingJSON = saved
                    editing = nil
                },
                onClose: { editing = nil }
            )
        }
        .sheet(item: $editingJSON) { document in
            ThemeJSONSheet(original: document, onClose: { editingJSON = nil })
        }
        .sheet(item: $sharing) { request in
            ShareWorkflowSheet(template: request.template, entry: request.entry, onDone: { sharing = nil })
        }
        .sheet(item: $installing) { request in
            ThemeInstallSheet(
                template: request.template, document: request.document, registry: request.registry,
                onClose: { installing = nil })
        }
        .themedAlert(
            WorkflowShareCopy.takeDownTitle(.theme),
            isPresented: Binding(get: { pendingTakeDown != nil }, set: { if !$0 { pendingTakeDown = nil } }),
            message: pendingTakeDown.map { WorkflowShareCopy.unpublishMessage($0.name) },
            primaryButton: .destructive(L("Take Down")) {
                if let document = pendingTakeDown { takeDown(document) }
                pendingTakeDown = nil
            },
            secondaryButton: .cancel(L("Cancel")) { pendingTakeDown = nil }
        )
        .onPendingRequest(managementState.$pendingTemplateImport) { consumePendingImport() }
        .onPendingRequest(managementState.$pendingThemeShare) { consumePendingShare() }
        .themedAlert(
            L("Delete Theme?"),
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            message: pendingDelete.map { L("“\($0.name)” will be moved to the Trash.") },
            primaryButton: .destructive(L("Delete")) {
                if let document = pendingDelete { delete(document) }
                pendingDelete = nil
            },
            secondaryButton: .cancel(L("Cancel")) { pendingDelete = nil }
        )
        .themedAlert(
            L("Theme Error"),
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }),
            message: errorMessage,
            primaryButton: .cancel(L("OK")) { errorMessage = nil }
        )
        .onAppear {
            store.reload()
            hasAppeared = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.reload()
        }
        .task(id: PreviewKey(documents: store.all, highContrast: themeManager.systemIncreaseContrast)) {
            await previews.refresh(store.all, highContrast: themeManager.systemIncreaseContrast)
        }
    }

    private struct PreviewKey: Equatable {
        let documents: [ThemeDocument]
        let highContrast: Bool
    }

    // MARK: Card

    private func card(_ document: ThemeDocument, index: Int) -> some View {
        let isPreset = store.isPreset(document.id)
        let isActive = document.id == activeId
        let entry = previews.entry(for: document)
        let record = isPreset ? nil : registryRecords.record(for: document.id)
        return LibraryCard(
            title: document.name,
            subtitle: ThemeStoreCopy.summary(document),
            isSelected: isActive,
            minHeight: 0,
            help: L("Use this theme"),
            animationDelay: Double(index) * 0.03,
            hasAppeared: hasAppeared,
            action: { themeManager.setActiveTheme(document.id) },
            hero: {
                if let entry {
                    SettingsThemeCardHero(modes: entry.modes)
                } else {
                    SettingsThemeCardHero(modes: [theme])
                }
            },
            leading: { EmptyView() },
            badges: {
                if isActive { StatusChip(L("Active"), tone: .accent) }
                if isPreset { StatusChip(L("Built-in")) }
                if let record { LiveBadge(record: record) { share(document, entry: .manage) } }
                if let entry, !entry.contrastFindings.isEmpty {
                    StatusChip(
                        L("Low contrast"), tone: .warning, icon: "exclamationmark.triangle",
                        help: entry.contrastFindings.prefix(3).map(\.message).joined(separator: "\n")
                    )
                }
            },
            menu: {
                if !isPreset {
                    Button { editing = ThemeEditorRequest(document: document, isNew: false) } label: {
                        Label(L("Edit…"), systemImage: "pencil")
                    }
                }
                Button { duplicate(document) } label: {
                    Label(L("Duplicate"), systemImage: "doc.on.doc")
                }
                if !isPreset {
                    Button { editingJSON = document } label: {
                        Label(L("Edit JSON…"), systemImage: "curlybraces")
                    }
                }
                Button { export(document) } label: {
                    Label(L("Export…"), systemImage: "square.and.arrow.up")
                }
                if !isPreset {
                    PublishMenuItems(
                        record: record, version: WorkflowShareService.themeVersion(for: document, record: record),
                        onPublish: { share(document, entry: .publish) },
                        onManage: { share(document, entry: .manage) },
                        onTakeDown: { pendingTakeDown = document })
                    Button { store.revealInFinder(id: document.id) } label: {
                        Label(L("Reveal in Finder"), systemImage: "folder")
                    }
                    Divider()
                    Button(role: .destructive) { pendingDelete = document } label: {
                        Label(L("Delete…"), systemImage: "trash")
                    }
                }
            }
        )
    }

    // MARK: Store

    private func share(_ document: ThemeDocument, entry: ShareWorkflowSheet.Entry) {
        let author = OsaurusIDService.shared.claimedHandle.map { "@" + $0 }
        sharing = ThemeShareRequest(
            template: WorkflowShareService.shared.themeTemplate(for: document, authorName: author), entry: entry)
    }

    private func takeDown(_ document: ThemeDocument) {
        Task { @MainActor in
            do {
                try await WorkflowShareService.shared.unpublish(templateID: document.id)
                _ = ToastManager.shared.success(
                    L("Took down \"\(document.name)\""), message: L("Its page no longer works. Publish again to bring it back."))
            } catch {
                _ = ToastManager.shared.error(L("Take Down"), message: error.localizedDescription)
            }
        }
    }

    private func consumePendingShare() {
        guard let id = managementState.pendingThemeShare else { return }
        managementState.pendingThemeShare = nil
        guard let document = store.themes.first(where: { $0.id == id }) else { return }
        share(document, entry: .manage)
    }

    /// A theme template from a store link or a file opened in Finder.
    private func consumePendingImport() {
        guard let pending = managementState.pendingTemplateImport, pending.kind == .theme else { return }
        managementState.pendingTemplateImport = nil
        do {
            let template = try Template.parse(pending.text)
            guard let document = template.themeDocument else {
                throw TemplateError.wrongKind(expected: .theme, got: template.kind)
            }
            installing = ThemeInstallRequest(template: template, document: document, registry: pending.registry)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Actions

    private func duplicate(_ document: ThemeDocument) {
        do {
            let copy = try store.duplicate(id: document.id)
            editing = ThemeEditorRequest(document: copy, isNew: false)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func delete(_ document: ThemeDocument) {
        do {
            try store.delete(id: document.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func importTheme() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = TemplateFileExport.importTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = L("Choose Osaurus theme files to import")
        guard panel.runModal() == .OK else { return }
        // A store file is signed; it goes through the same review sheet as a store link.
        if panel.urls.count == 1, let text = try? TemplateFileExport.readFile(panel.urls[0]),
            (try? Template.parse(text)) != nil
        {
            TemplateImportRouter.present(text: text)
            return
        }
        var failures: [String] = []
        var lastImported: ThemeDocument?
        for url in panel.urls {
            do {
                lastImported = try store.importTheme(from: url)
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if let lastImported, failures.isEmpty, panel.urls.count == 1 {
            themeManager.setActiveTheme(lastImported.id)
        }
        if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
    }

    private func export(_ document: ThemeDocument) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(document.name).json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.export(id: document.id, to: url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct ThemeEditorRequest: Identifiable {
    let document: ThemeDocument
    let isNew: Bool
    var id: UUID { document.id }
}

struct ThemeShareRequest: Identifiable {
    let template: Template
    let entry: ShareWorkflowSheet.Entry
    var id: UUID { template.id }
}

struct ThemeInstallRequest: Identifiable {
    let id = UUID()
    let template: Template
    let document: ThemeDocument
    let registry: RegistryImportSource?
}

// MARK: - Preview Cache

/// Compiled light/dark themes for the cards, built off the main actor.
@MainActor
final class ThemePreviewCache: ObservableObject {
    struct Entry {
        let modes: [any ThemeProtocol]
        let contrastFindings: [ThemeContrastFinding]
    }

    @Published private var entries: [ThemeDocument: Entry] = [:]
    private var highContrast = false

    func entry(for document: ThemeDocument) -> Entry? { entries[document] }

    func refresh(_ documents: [ThemeDocument], highContrast: Bool) async {
        if highContrast != self.highContrast {
            entries = [:]
            self.highContrast = highContrast
        }
        let wanted = Set(documents)
        entries = entries.filter { wanted.contains($0.key) }
        for document in documents where entries[document] == nil {
            guard !Task.isCancelled else { return }
            guard let compiled = try? await ThemeCompiler.compileDetached(document, highContrast: highContrast) else {
                continue
            }
            entries[document] = Self.entry(document, compiled)
        }
    }

    static func entry(_ document: ThemeDocument, _ compiled: ThemeCompiledTheme) -> Entry {
        let scale = ThemeManager.fontScale
        let light = CustomizableTheme(resolved: compiled.snapshot.light, fontScale: scale, designSnapshot: compiled.snapshot)
        let dark = CustomizableTheme(resolved: compiled.snapshot.dark, fontScale: scale, designSnapshot: compiled.snapshot)
        let modes: [any ThemeProtocol]
        switch document.appearance {
        case .both: modes = [light, dark]
        case .light: modes = [light]
        case .dark: modes = [dark]
        }
        return Entry(modes: modes, contrastFindings: compiled.contrastFindings)
    }
}
