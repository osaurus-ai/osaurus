//
//  WorkflowsView+Library.swift
//  osaurus
//
//  The Workflows window's library: its pages, the one ⋯ menu every
//  workflow shares, filing into collections (with Undo), uninstalling
//  one or many, and the collection sheets.
//

import SwiftUI

extension WorkflowsView {
    // MARK: Library page

    func libraryPage(_ scope: WorkflowLibraryScope) -> some View {
        WorkflowsLibraryPage(
            overview: windowState.workflowsOverview,
            scope: scope,
            actions: WorkflowsLibraryActions(
                open: { openItem($0) },
                run: { runItem($0) },
                menu: { libraryMenu($0) },
                move: { kinds, collectionID in move(kinds, to: collectionID) },
                moveToNewCollection: { collectionNameRequest = .init(purpose: .create(moving: $0)) },
                uninstall: { if !$0.isEmpty { confirmingUninstall = $0 } },
                newWorkflow: { windowState.showNewWorkflow(collectionID: $0) },
                importFile: chooseFile,
                renameCollection: { collectionNameRequest = .init(purpose: .rename($0)) },
                changeLook: { collectionLook = $0 },
                deleteCollection: { confirmingDeleteCollection = $0 }))
    }

    func openItem(_ kind: WorkflowLibraryItem.Kind) {
        switch kind {
        case .installed(let id): windowState.pushWorkflowsPage(.workflow(id))
        case .hosted(let id): runningLink = hostedLinks.link(id: id)
        }
    }

    /// Run…: the run form, never a run. Set Up first when it can't run
    /// yet; a teammate's workflow asks its owner.
    func runItem(_ kind: WorkflowLibraryItem.Kind) {
        switch kind {
        case .installed(let id):
            guard let workflow = installed.workflow(id: id) else { return }
            if workflow.needsSetup {
                setupSubject = .setup(workflow)
            } else {
                windowState.showWorkflowRun(workflowID: id, runID: nil, agentId: windowState.agentId)
            }
        case .hosted(let id):
            runningLink = hostedLinks.link(id: id)
        }
    }

    // MARK: The one menu

    /// A library item's ⋯ menu.
    func libraryMenu(_ kind: WorkflowLibraryItem.Kind, onOwnPage: Bool = false) -> AnyView {
        switch kind {
        case .installed(let id):
            guard let workflow = installed.workflow(id: id) else { return AnyView(EmptyView()) }
            return AnyView(workflowMenu(workflow, onOwnPage: onOwnPage))
        case .hosted(let id):
            guard let link = hostedLinks.link(id: id) else { return AnyView(EmptyView()) }
            return AnyView(
                HostedWorkflowMenuItems(
                    link: link, collections: collections.collections, onRun: { runItem(kind) },
                    onMove: { move([kind], to: $0) },
                    onNewCollection: { collectionNameRequest = .init(purpose: .create(moving: [kind])) }))
        }
    }

    func workflowMenu(_ workflow: InstalledWorkflow, onOwnPage: Bool) -> WorkflowMenuItems {
        let update = installed.availableUpdate(for: workflow)
        let published = registryRecords.record(for: workflow.templateID)
        let latest = latestRun(of: workflow.id)
        let model = WorkflowMenuModel(
            WorkflowMenuModel.Facts(
                onOwnPage: onOwnPage, origin: installed.origin(of: workflow), needsSetup: workflow.needsSetup,
                latestRunFailed: latest?.status == .failed, updateVersion: update?.version,
                isPinned: workflow.isPinned,
                isPaused: workflow.isPaused, hasPublishedRecord: published != nil))
        let kind = WorkflowLibraryItem.Kind.installed(workflow.id)
        let actions = WorkflowMenuActions(
            open: { openItem(kind) },
            run: { runItem(kind) },
            fixIt: { if let latest { ArchitectLauncher.repair(latest, of: workflow, in: windowState) } },
            setUp: { setupSubject = .setup(workflow) },
            edit: { ArchitectLauncher.edit(workflow, in: windowState) },
            designWidget: { confirmingDesignWidget = workflow },
            update: { if let update { setupSubject = .update(workflow, to: update) } },
            togglePin: { try? installed.setPinned(!workflow.isPinned, id: workflow.id) },
            move: { move([kind], to: $0) },
            moveToNewCollection: { collectionNameRequest = .init(purpose: .create(moving: [kind])) },
            rename: { renamingInstalled = workflow },
            versionHistory: { history = templates.latest(id: workflow.templateID) },
            togglePause: { WorkflowPause.toggle(workflow) },
            saveAsFile: { share(workflow.template, entry: .file) },
            publish: { share(workflow.template, entry: .publish) },
            manage: { share(workflow.template, entry: .manage) },
            takeDown: { confirmingTakeDown = workflow },
            uninstall: { confirmingUninstall = [kind] })
        return WorkflowMenuItems(
            model: model, templateVersion: workflow.templateVersion, published: published,
            collections: collections.collections, currentCollection: workflow.collectionID, actions: actions)
    }

    /// The workflow page's ⋯.
    func detailMenu(_ workflow: InstalledWorkflow) -> some View {
        SettingsActionMenu(accessibilityLabel: L("Workflow actions")) {
            workflowMenu(workflow, onOwnPage: true)
        } label: {
            Image(systemName: "ellipsis")
        }
        .buttonStyle(SettingsIconButtonStyle(size: .standard, role: .tertiary))
        .fixedSize()
        .help(L("Workflow actions"))
    }

    /// The newest run of `workflowID` this Mac remembers.
    func latestRun(of workflowID: UUID) -> WorkflowRun? {
        runs.recentRuns().first { $0.workflowID == workflowID }
    }

    // MARK: Filing

    /// Files `kinds` in `collectionID` (nil for No collection), then says
    /// so with Undo.
    func move(_ kinds: [WorkflowLibraryItem.Kind], to collectionID: UUID?) {
        var before: [WorkflowLibraryItem.Kind: UUID?] = [:]
        for kind in kinds {
            switch kind {
            case .installed(let id): if let w = installed.workflow(id: id) { before[kind] = w.collectionID }
            case .hosted(let id): if let l = hostedLinks.link(id: id) { before[kind] = l.collectionID }
            }
        }
        let changed = before.filter { $0.value != collectionID }
        guard !changed.isEmpty else { return }
        Self.file(Array(changed.keys), in: collectionID)
        let place = collectionID.flatMap { collections.collection(id: $0)?.name }
        let title: String
        if changed.count == 1, let kind = changed.keys.first {
            let name = itemName(kind) ?? L("Workflow")
            title = place.map { L("Moved \"\(name)\" to \($0)") } ?? L("Removed \"\(name)\" from its collection")
        } else {
            title = place.map { L("Moved \(changed.count) workflows to \($0)") }
                ?? L("Removed \(changed.count) workflows from their collections")
        }
        let actionID = "workflows.move.undo.\(UUID().uuidString)"
        ToastManager.shared.registerActionHandler(for: actionID) { _ in
            let grouped = Dictionary(grouping: changed, by: { $0.value })
            for (previous, entries) in grouped { Self.file(entries.map(\.key), in: previous) }
        }
        _ = ToastManager.shared.action(title, message: nil, action: .custom(id: actionID), buttonTitle: L("Undo"))
    }

    static func file(_ kinds: [WorkflowLibraryItem.Kind], in collectionID: UUID?) {
        var installedIDs: Set<UUID> = []
        var hostedIDs: Set<UUID> = []
        for kind in kinds {
            switch kind {
            case .installed(let id): installedIDs.insert(id)
            case .hosted(let id): hostedIDs.insert(id)
            }
        }
        if !installedIDs.isEmpty { InstalledWorkflowStore.shared.setCollection(collectionID, ids: installedIDs) }
        if !hostedIDs.isEmpty { HostedWorkflowLinkStore.shared.setCollection(collectionID, ids: hostedIDs) }
    }

    func itemName(_ kind: WorkflowLibraryItem.Kind) -> String? {
        switch kind {
        case .installed(let id): return installed.workflow(id: id)?.name
        case .hosted(let id): return hostedLinks.link(id: id)?.name
        }
    }

    /// Sidebar drop: a library drag's payload onto a collection.
    func dropOnCollection(_ payload: String, collectionID: UUID) {
        let kinds = WorkflowsLibraryModel.kinds(fromDragPayload: payload)
        guard !kinds.isEmpty else { return }
        move(kinds, to: collectionID)
    }

    // MARK: Uninstalling

    func uninstallMessage(_ kinds: [WorkflowLibraryItem.Kind]) -> String {
        if kinds.count == 1, let kind = kinds.first, let name = itemName(kind) {
            if case .hosted = kind {
                return L("Remove \"\(name)\" from your workflows? It keeps running on its owner's Mac for them.")
            }
            return L("Uninstall \"\(name)\"? Its saved answers and run history on this Mac are deleted. The template stays in your library.")
        }
        return L("Uninstall \(kinds.count) workflows? Their saved answers and run history on this Mac are deleted. Teammates' workflows are only removed from your list.")
    }

    func performUninstall(_ kinds: [WorkflowLibraryItem.Kind]) {
        var names: [String] = []
        for kind in kinds {
            switch kind {
            case .installed(let id):
                guard let workflow = installed.workflow(id: id) else { continue }
                if windowState.workflowsPath.last?.workflowID == id { windowState.popWorkflowsPage() }
                installed.delete(id: id)
                names.append(workflow.name)
            case .hosted(let id):
                guard let link = hostedLinks.link(id: id) else { continue }
                hostedLinks.remove(id: id)
                names.append(link.name)
            }
        }
        guard !names.isEmpty else { return }
        _ = ToastManager.shared.success(
            names.count == 1 ? L("Uninstalled \"\(names[0])\"") : L("Uninstalled \(names.count) workflows"))
    }

    // MARK: Dialogs

    /// The library's sheets and confirmations, hung on a clear view so the
    /// window's own chain stays short.
    var libraryDialogs: some View {
        Color.clear
            .sheet(item: $collectionNameRequest) { request in
                WorkflowCollectionNameSheet(
                    request: request,
                    onSave: { name in
                        collectionNameRequest = nil
                        saveCollectionName(name, for: request)
                    },
                    onCancel: { collectionNameRequest = nil })
                .environment(\.theme, theme)
            }
            .sheet(item: $collectionLook) { collection in
                WorkflowCollectionLookSheet(
                    collection: collection,
                    onSave: { glyph, color in
                        collections.setLook(collection.id, glyph: glyph, color: color)
                        collectionLook = nil
                    },
                    onCancel: { collectionLook = nil })
                .environment(\.theme, theme)
            }
            .themedAlert(
                (confirmingUninstall?.count ?? 0) > 1 ? L("Uninstall Workflows") : L("Uninstall Workflow"),
                isPresented: Binding(get: { confirmingUninstall != nil }, set: { if !$0 { confirmingUninstall = nil } }),
                message: confirmingUninstall.map(uninstallMessage) ?? "",
                primaryButton: .destructive(L("Uninstall"), action: {
                    if let kinds = confirmingUninstall { performUninstall(kinds) }
                    confirmingUninstall = nil
                }),
                secondaryButton: .cancel(L("Cancel")))
            .themedAlert(
                L("Take Down Workflow"),
                isPresented: Binding(get: { confirmingTakeDown != nil }, set: { if !$0 { confirmingTakeDown = nil } }),
                message: confirmingTakeDown.map { WorkflowShareCopy.unpublishMessage($0.name) } ?? "",
                primaryButton: .destructive(L("Take Down"), action: {
                    if let workflow = confirmingTakeDown { takeDown(templateID: workflow.templateID, name: workflow.name) }
                    confirmingTakeDown = nil
                }),
                secondaryButton: .cancel(L("Cancel")))
            .themedAlert(
                L("Design a Widget"),
                isPresented: Binding(
                    get: { confirmingDesignWidget != nil }, set: { if !$0 { confirmingDesignWidget = nil } }),
                message: confirmingDesignWidget.map { ArchitectLauncher.designWidgetExplainer($0.name, madeByYou: installed.origin(of: $0) == .mine) } ?? "",
                primaryButton: .primary(L("Start Designing"), action: {
                    if let workflow = confirmingDesignWidget { ArchitectLauncher.designWidget(workflow, in: windowState) }
                    confirmingDesignWidget = nil
                }),
                secondaryButton: .cancel(L("Cancel")))
            .themedAlert(
                L("Delete Collection"),
                isPresented: Binding(
                    get: { confirmingDeleteCollection != nil }, set: { if !$0 { confirmingDeleteCollection = nil } }),
                message: confirmingDeleteCollection.map(deleteCollectionMessage) ?? "",
                primaryButton: .destructive(L("Delete Collection"), action: {
                    if let collection = confirmingDeleteCollection { deleteCollection(collection) }
                    confirmingDeleteCollection = nil
                }),
                secondaryButton: .cancel(L("Cancel")))
    }

    // MARK: Collections

    func saveCollectionName(_ name: String, for request: WorkflowCollectionNameRequest) {
        switch request.purpose {
        case .rename(let collection):
            collections.rename(collection.id, to: name)
        case .create(let moving):
            let created = collections.create(name: name)
            if moving.isEmpty {
                windowState.selectWorkflowsPage(.library(.collection(created.id)), fromSidebar: true)
            } else {
                move(moving, to: created.id)
            }
        }
    }

    func deleteCollection(_ collection: WorkflowCollection) {
        collections.delete(collection.id)
        if windowState.workflowsPath.contains(.library(.collection(collection.id))) {
            windowState.selectWorkflowsPage(.library(.all), fromSidebar: true)
        }
        _ = ToastManager.shared.success(L("Deleted the collection \"\(collection.name)\""))
    }

    func deleteCollectionMessage(_ collection: WorkflowCollection) -> String {
        let count = installed.workflows.filter { $0.collectionID == collection.id }.count
            + hostedLinks.links.filter { $0.collectionID == collection.id }.count
        switch count {
        case 0: return L("Delete the collection \"\(collection.name)\"? It's empty.")
        case 1:
            return L("Delete the collection \"\(collection.name)\"? Its workflow goes back to No collection. No workflow is deleted.")
        default:
            return L("Delete the collection \"\(collection.name)\"? Its \(count) workflows go back to No collection. No workflow is deleted.")
        }
    }
}
