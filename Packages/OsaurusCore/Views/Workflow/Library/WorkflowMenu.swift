//
//  WorkflowMenu.swift
//  osaurus
//
//  One ⋯ menu for an installed workflow wherever it shows: a library
//  card or row, a sidebar row, and its own page. Same items in the same
//  order everywhere, so it is learned once. `WorkflowMenuModel` decides
//  what shows from plain facts; `WorkflowMenuItems` draws it. The
//  confirmations (Uninstall, Take Down) belong to the Workflows window.
//

import AppKit
import SwiftUI

struct WorkflowMenuModel: Equatable {
    enum Item: Equatable, Hashable {
        case open, run, fixIt, setUp, edit, designWidget
        case update(version: Int)
        case pin(isPinned: Bool)
        case moveTo
        case rename, versionHistory
        case orchestrator(isVisible: Bool)
        case saveAsFile
        /// Publish…, or Manage Published… with Copy Link, Open Page and
        /// Take Down… (`PublishMenuItems`).
        case publishing
        case uninstall
    }

    struct Facts: Equatable {
        /// The menu is on the workflow's own page, so Open would go nowhere.
        var onOwnPage = false
        var origin: WorkflowOrigin = .mine
        var needsSetup = false
        /// Its latest run failed.
        var latestRunFailed = false
        var updateVersion: Int?
        var isPinned = false
        var hasHistory = false
        var orchestratorVisible = false
        /// A registry record exists for it (live, taken down, or removed).
        var hasPublishedRecord = false
    }

    /// Sections, each drawn with a divider between.
    let sections: [[Item]]

    init(_ facts: Facts) {
        var top: [Item] = []
        if !facts.onOwnPage { top.append(.open) }
        top.append(.run)
        let isMine = facts.origin == .mine
        if facts.latestRunFailed && isMine { top.append(.fixIt) }
        if facts.needsSetup { top.append(.setUp) }
        top.append(.edit)
        if isMine { top.append(.designWidget) }
        if let version = facts.updateVersion { top.append(.update(version: version)) }

        var organize: [Item] = [.pin(isPinned: facts.isPinned), .moveTo, .rename]
        if !facts.needsSetup { organize.append(.setUp) }
        if facts.hasHistory { organize.append(.versionHistory) }
        organize.append(.orchestrator(isVisible: facts.orchestratorVisible))

        var share: [Item] = [.saveAsFile]
        if facts.hasPublishedRecord || isMine { share.append(.publishing) }

        sections = [top, organize, share, [.uninstall]]
    }

    var items: [Item] { sections.flatMap { $0 } }
}

/// What each item does. Built by the Workflows window, which owns the
/// sheets and confirmations they open.
struct WorkflowMenuActions {
    var open: () -> Void = {}
    var run: () -> Void = {}
    var fixIt: () -> Void = {}
    var setUp: () -> Void = {}
    var edit: () -> Void = {}
    var designWidget: () -> Void = {}
    var update: () -> Void = {}
    var togglePin: () -> Void = {}
    var move: (UUID?) -> Void = { _ in }
    var moveToNewCollection: () -> Void = {}
    var rename: () -> Void = {}
    var versionHistory: () -> Void = {}
    var toggleOrchestrator: () -> Void = {}
    var saveAsFile: () -> Void = {}
    var publish: () -> Void = {}
    var manage: () -> Void = {}
    var takeDown: () -> Void = {}
    var uninstall: () -> Void = {}
}

struct WorkflowMenuItems: View {
    let model: WorkflowMenuModel
    let templateVersion: Int
    let published: WorkflowRegistryRecord?
    let collections: [WorkflowCollection]
    let currentCollection: UUID?
    let actions: WorkflowMenuActions

    var body: some View {
        ForEach(Array(model.sections.enumerated()), id: \.offset) { index, section in
            if index > 0 { Divider() }
            ForEach(section, id: \.self) { item($0) }
        }
    }

    @ViewBuilder
    private func item(_ item: WorkflowMenuModel.Item) -> some View {
        switch item {
        case .open:
            Button(action: actions.open) { Label(L("Open"), systemImage: "arrow.up.forward.app") }
        case .run:
            Button(action: actions.run) { Label(L("Run…"), systemImage: "play") }
        case .fixIt:
            Button(action: actions.fixIt) { Label(L("Fix It"), systemImage: "wand.and.stars") }
        case .setUp:
            Button(action: actions.setUp) { Label(L("Set Up…"), systemImage: "checklist") }
        case .edit:
            Button(action: actions.edit) { Label(L("Edit with the Architect…"), systemImage: "pencil.and.outline") }
        case .designWidget:
            Button(action: actions.designWidget) { Label(L("Design a Widget…"), systemImage: "square.grid.2x2") }
        case .update(let version):
            Button(action: actions.update) { Label(L("Update to v\(version)…"), systemImage: "arrow.up.circle") }
        case .pin(let isPinned):
            Button(action: actions.togglePin) {
                Label(isPinned ? L("Unpin") : L("Pin"), systemImage: isPinned ? "pin.slash" : "pin")
            }
        case .moveTo:
            WorkflowMoveToMenu(
                collections: collections, current: currentCollection, onMove: actions.move,
                onNewCollection: actions.moveToNewCollection)
        case .rename:
            Button(action: actions.rename) { Label(L("Rename…"), systemImage: "pencil") }
        case .versionHistory:
            Button(action: actions.versionHistory) { Label(L("Version History"), systemImage: "clock.arrow.circlepath") }
        case .orchestrator(let isVisible):
            Button(action: actions.toggleOrchestrator) {
                Label(
                    isVisible ? L("Don't Let Osaurus Run This") : L("Let Osaurus Run This"),
                    systemImage: isVisible ? "eye.slash" : "eye")
            }
        case .saveAsFile:
            Button(action: actions.saveAsFile) { Label(L("Save as File…"), systemImage: "doc.badge.arrow.up") }
        case .publishing:
            PublishMenuItems(
                record: published, version: templateVersion, onPublish: actions.publish, onManage: actions.manage,
                onTakeDown: actions.takeDown)
        case .uninstall:
            Button(role: .destructive, action: actions.uninstall) { Label(L("Uninstall…"), systemImage: "trash") }
        }
    }
}

/// Move to ▸ each collection, No collection, New Collection…. The
/// current place has a checkmark.
struct WorkflowMoveToMenu: View {
    let collections: [WorkflowCollection]
    let current: UUID?
    let onMove: (UUID?) -> Void
    let onNewCollection: () -> Void

    var body: some View {
        Menu {
            ForEach(collections) { collection in
                Button { onMove(collection.id) } label: {
                    if collection.id == current {
                        Label(collection.name, systemImage: "checkmark")
                    } else {
                        Label(collection.name, systemImage: collection.face.glyph)
                    }
                }
            }
            Button { onMove(nil) } label: {
                if current == nil || !collections.contains(where: { $0.id == current }) {
                    Label(L("No Collection"), systemImage: "checkmark")
                } else {
                    Label(L("No Collection"), systemImage: "tray")
                }
            }
            Divider()
            Button(action: onNewCollection) { Label(L("New Collection…"), systemImage: "folder.badge.plus") }
        } label: {
            Label(L("Move To"), systemImage: "folder")
        }
    }
}

/// A teammate's hosted workflow's ⋯: it runs on their Mac, so there is
/// less to do with it here.
struct HostedWorkflowMenuItems: View {
    let link: HostedWorkflowLink
    let collections: [WorkflowCollection]
    let onRun: () -> Void
    let onMove: (UUID?) -> Void
    let onNewCollection: () -> Void

    var body: some View {
        let store = HostedWorkflowLinkStore.shared
        Button(action: onRun) { Label(L("Run…"), systemImage: "play") }
        Divider()
        Button { store.setPinned(!link.isPinned, id: link.id) } label: {
            Label(link.isPinned ? L("Unpin") : L("Pin"), systemImage: link.isPinned ? "pin.slash" : "pin")
        }
        WorkflowMoveToMenu(
            collections: collections, current: link.collectionID, onMove: onMove, onNewCollection: onNewCollection)
        Toggle(
            L("Osaurus can run this for you"),
            isOn: Binding(
                get: { store.link(id: link.id)?.orchestratorVisible ?? false },
                set: { store.setOrchestratorVisible($0, id: link.id) })
        )
        .settingsCheckbox()
        Divider()
        Button(role: .destructive) { store.remove(id: link.id) } label: {
            Label(L("Remove from My Workflows"), systemImage: "minus.circle")
        }
    }
}
