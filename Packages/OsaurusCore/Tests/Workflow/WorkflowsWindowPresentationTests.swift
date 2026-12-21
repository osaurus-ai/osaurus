import Combine
import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct WorkflowsWindowPresentationTests {
    private func run(
        _ status: WorkflowRunStatus, caller: WorkflowCaller = WorkflowCaller(kind: .user),
        startedAt: Date, finishedAt: Date? = nil
    ) -> WorkflowRun {
        var run = WorkflowRun(
            workflowID: UUID(), workflowName: "Inbox Sorter", templateID: UUID(), templateVersion: 1,
            caller: caller, input: .object([:]), nodeIDs: ["a", "b"])
        run.status = status
        run.startedAt = startedAt
        run.finishedAt = finishedAt
        return run
    }

    @Test
    func runningNow_putsWaitingFirst_thenRunning_thenJustEnded_andDropsTestsAndOldRuns() {
        let now = Date()
        let running = run(.running, startedAt: now.addingTimeInterval(-30))
        let newerRunning = run(.running, startedAt: now.addingTimeInterval(-5))
        let waiting = run(.awaitingUser, startedAt: now.addingTimeInterval(-60))
        let justDone = run(.completed, startedAt: now.addingTimeInterval(-20), finishedAt: now.addingTimeInterval(-2))
        let longDone = run(
            .completed, startedAt: now.addingTimeInterval(-120),
            finishedAt: now.addingTimeInterval(-(WorkflowRunPresentation.lingerInterval + 1)))
        let test = run(.running, caller: WorkflowCaller(kind: .test), startedAt: now)

        let shown = WorkflowRunPresentation.activity(
            [running, longDone, justDone, test, newerRunning, waiting], now: now)
        #expect(shown.map(\.id) == [waiting.id, newerRunning.id, running.id, justDone.id])
    }

    @Test
    func aRunAnAutomationStarted_namesTheAutomation() {
        let named = WorkflowCaller(kind: .event, eventID: UUID(), eventName: "Morning digest")
        #expect(WorkflowRunStyle.caller(named) == "Automation · Morning digest")
        #expect(WorkflowRunStyle.caller(WorkflowCaller(kind: .event)) == "An automation")
        #expect(WorkflowRunPresentation.startedByIcon(named) == "bolt.fill")
        #expect(WorkflowRunStyle.caller(WorkflowCaller(kind: .user)) == "You")
        #expect(WorkflowRunPresentation.startedByIcon(WorkflowCaller(kind: .user)) == nil)
    }

    @Test
    func runsGroupByWorkflow_newestFirst_withoutTests() {
        let now = Date()
        let workflowID = UUID()
        var older = run(.completed, startedAt: now.addingTimeInterval(-100), finishedAt: now.addingTimeInterval(-90))
        var newer = run(.failed, startedAt: now.addingTimeInterval(-10), finishedAt: now.addingTimeInterval(-5))
        var test = run(.completed, caller: WorkflowCaller(kind: .test), startedAt: now)
        older.workflowID = workflowID
        newer.workflowID = workflowID
        test.workflowID = workflowID

        let grouped = WorkflowRunPresentation.runsByWorkflow([older, test, newer])
        #expect(grouped[workflowID]?.map(\.id) == [newer.id, older.id])
    }

    @Test
    func makingAWorkflow_readsMakeTryShare_inOrder() {
        #expect(WorkflowMakeStage.allCases.map(\.title) == ["Build", "Run", "Share"])
        #expect(WorkflowMakeStage.make < .tryIt && .tryIt < .share)
    }

    @Test
    func arrowKeys_moveToTheNeighbouringRow_andStopAtTheEnds() {
        let ids = [UUID(), UUID(), UUID()]
        #expect(WorkflowRowFocusRequest.neighbour(of: ids[0], in: ids, delta: 1) == ids[1])
        #expect(WorkflowRowFocusRequest.neighbour(of: ids[2], in: ids, delta: -1) == ids[1])
        #expect(WorkflowRowFocusRequest.neighbour(of: ids[0], in: ids, delta: -1) == nil)
        #expect(WorkflowRowFocusRequest.neighbour(of: ids[2], in: ids, delta: 1) == nil)
        #expect(WorkflowRowFocusRequest.neighbour(of: UUID(), in: ids, delta: 1) == nil)
    }

    @Test
    func statusInk_readsOnTheCanvas_inLightAndDark() {
        for theme in [CustomizableTheme.light(), CustomizableTheme.dark()] as [ThemeProtocol] {
            for kind in [ThemeStatusKind.success, .warning, .error, .info] {
                let ratio = ThemeContrast.ratio(theme.statusInk(kind), theme.surface.canvas)
                #expect(ratio >= 3, "\(kind) ink is \(ratio):1 on the \(theme.isDark ? "dark" : "light") canvas")
            }
        }
    }

    @Test
    func aDraft_showsTheEmptyCanvasUntilItHasStepsOrFields() {
        #expect(ArchitectSidebarPanel.hasNothingDrafted(WorkflowDefinition()))
        var fields = WorkflowDefinition()
        fields.inputSchema = WF.object(["topic": WF.string])
        #expect(!ArchitectSidebarPanel.hasNothingDrafted(fields))
        #expect(!ArchitectSidebarPanel.hasNothingDrafted(WF.intake()))
    }

    @Test
    func installedWorkflows_listInFinderOrder() async throws {
        try await ChatHistoryTestStorage.run {
            let store = InstalledWorkflowStore.shared
            store.reload()
            defer { store.resetForTesting() }
            for name in ["Report 10", "report 2", "Report 1"] {
                _ = try store.install(WF.template(WF.intake(), name: name), bindings: InstallBindings())
            }
            #expect(store.workflows.map(\.name) == ["Report 1", "report 2", "Report 10"])
        }
    }

    @Test
    func aStepGoingBy_leavesTheListAlone_untilTheRunEnds() async throws {
        try await ChatHistoryTestStorage.run {
            let store = WorkflowRunStore.shared
            var live = run(.running, startedAt: Date())
            defer {
                store.deleteRuns(workflowID: live.workflowID)
                store.resetForTesting()
            }
            let glances = WorkflowRunGlances(store: store)
            store.record(live)
            #expect(glances.byWorkflow[live.workflowID]?.liveRunID == live.id)

            var changes = 0
            let watching = glances.objectWillChange.sink { changes += 1 }
            defer { watching.cancel() }
            for i in 1...3 {
                live.update("a") { $0.progress = WorkflowNodeProgress(fraction: Double(i) / 4, detail: "Item \(i)") }
                store.record(live)
            }
            #expect(changes == 0)

            live.status = .completed
            live.finishedAt = Date()
            store.record(live)
            #expect(changes > 0)
            #expect(glances.byWorkflow[live.workflowID]?.liveRunID == nil)
            #expect(glances.byWorkflow[live.workflowID]?.lastRun?.status == .completed)
        }
    }

    @Test
    func chatChanges_doNotReachTheWorkflowsWindow_butItsRouteDoes() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            let route = WorkflowsRouteObserver(window)
            var changes = 0
            let watching = route.objectWillChange.sink { changes += 1 }
            defer { watching.cancel() }

            window.findBarFocusRequestID += 1
            window.showSidebar.toggle()
            #expect(changes == 0)

            window.workflowsSidebarScrollTarget = WorkflowsSidebarSection.drafts
            window.workflowsSidebarScrollTarget = WorkflowsSidebarSection.drafts
            #expect(changes == 1)
            window.pushWorkflowsPage(.workflow(UUID()))
            #expect(changes == 2)
        }
    }

    @Test
    func theArchitect_opensOnWhicheverHalfHasSomethingToShow() {
        #expect(WorkflowCreationPane.opening(hasChat: false, hasSteps: true) == .workflow)
        #expect(WorkflowCreationPane.opening(hasChat: true, hasSteps: true) == .chat)
        #expect(WorkflowCreationPane.opening(hasChat: false, hasSteps: false) == .chat)
    }

    @Test
    func oldTabLinks_openTheirLibraryPage_orScrollTheSidebarToDrafts() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            window.pushWorkflowsPage(.workflow(UUID()))
            let pages: [(ChatWindowState.WorkflowsTab, WorkflowLibraryScope)] = [(.all, .all), (.published, .sharedByMe)]
            for (tab, scope) in pages {
                window.showWorkflowsHome(tab: tab)
                #expect(window.workflowsPath == [.library(scope)], "\(tab) is a library page now")
                #expect(window.mainSurface == .workflows)
            }
            window.showWorkflowsHome(tab: .drafts)
            #expect(window.workflowsPath.isEmpty)
            #expect(window.workflowsSidebarScrollTarget == WorkflowsSidebarSection.drafts)
            window.workflowsSidebarScrollTarget = nil
            window.showWorkflowsHome(tab: .workspaces)
            #expect(window.workflowsPath.isEmpty, "with no workspace, Workspaces lands on the home")
        }
    }

    @Test
    func theSidebarMarksThePageOnTop_aRunAsItsWorkflow() {
        typealias State = ChatWindowState
        let id = UUID()
        #expect(State.workflowsSidebarSelection([]) == .home)
        #expect(State.workflowsSidebarSelection([.workflow(id)]) == .workflow(id))
        #expect(
            State.workflowsSidebarSelection([.workflow(id), .run(workflowID: id, runID: nil, agentId: UUID())])
                == .workflow(id))
        #expect(State.workflowsSidebarSelection([.workspace("w")]) == .workspace("w"))
        #expect(State.workflowsSidebarSelection([.create]) == .create)
        #expect(State.workflowsSidebarSelection([.library(.needsAttention)]) == .library(.needsAttention))
        #expect(
            State.workflowsSidebarSelection([.library(.runsOnItsOwn), .workflow(id)]) == .library(.runsOnItsOwn),
            "a workflow opened from a library page keeps the page marked")
        #expect(
            State.workflowsSidebarSelection([
                .library(.all), .workflow(id), .run(workflowID: id, runID: nil, agentId: UUID()),
            ]) == .library(.all))
    }

    @Test
    func pickingFromTheSidebar_replacesThePages_andClosesTheDrawer() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            let first = UUID()
            let second = UUID()
            window.pushWorkflowsPage(.workflow(first))
            window.showWorkflowRun(workflowID: first, runID: nil)
            window.updateShellBreakpoint(.compact)
            window.toggleSidebar()
            #expect(window.isWorkflowsDrawerPresented)
            #expect(!window.isCompactSidebarPresented, "Workflows' drawer is its own")

            window.selectWorkflowsPage(.workflow(second))
            #expect(window.workflowsPath == [.workflow(second)])
            #expect(!window.isWorkflowsDrawerPresented)
            window.selectWorkflowsPage(nil)
            #expect(window.workflowsPath.isEmpty)

            window.toggleSidebar()
            #expect(window.dismissShellOverlay(), "Esc closes the drawer")
            #expect(!window.isWorkflowsDrawerPresented)
            window.toggleSidebar()
            window.updateShellBreakpoint(.regular)
            #expect(!window.isWorkflowsDrawerPresented, "widening closes the drawer")

            #expect(window.showWorkflowsSidebar)
            window.toggleSidebar()
            #expect(!window.showWorkflowsSidebar)
            #expect(window.showSidebar, "the chat sidebar's choice stays put")
            #expect(!window.isWorkflowsSidebarVisible)
        }
    }

    @Test
    func onlyASidebarPick_hasTheSidebarAsItsWayHome() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            let id = UUID()

            window.selectWorkflowsPage(.workflow(id), fromSidebar: true)
            #expect(window.workflowsRootPickedInSidebar)
            window.showWorkflowRun(workflowID: id, runID: nil)
            #expect(window.workflowsRootPickedInSidebar, "a page pushed over the pick keeps it")

            window.selectWorkflowsPage(nil)
            #expect(!window.workflowsRootPickedInSidebar)
            window.pushWorkflowsPage(.workflow(id))
            #expect(window.workflowsPath == [.workflow(id)])
            #expect(!window.workflowsRootPickedInSidebar, "a Home tile pushes, so Back returns Home")

            window.selectWorkflowsPage(.activity, fromSidebar: true)
            window.popWorkflowsPage()
            window.pushWorkflowsPage(.workflow(id))
            #expect(!window.workflowsRootPickedInSidebar, "emptying the path forgets the pick")

            window.selectWorkflowsPage(.workflow(id))
            #expect(!window.workflowsRootPickedInSidebar, "a search or widget link leaves a way back")
        }
    }

    @Test
    func newWorkflow_pushesItsPage_withTheComposerAskedForOnce() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            _ = try installed.install(WF.template(WF.intake(), name: "Client Intake"), bindings: InstallBindings())
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer {
                window.cleanup()
                installed.resetForTesting()
            }
            window.showWorkflowsHome(tab: .published)
            window.pushWorkflowsPage(.workflow(UUID()))

            let pages = window.workflowsPath
            window.showNewWorkflow()
            #expect(window.workflowsPath == pages + [.create], "over the page on screen, so Back returns there")
            #expect(window.consumeNewWorkflowComposerFocus())
            #expect(!window.consumeNewWorkflowComposerFocus())

            window.showNewWorkflow()
            #expect(window.workflowsPath == pages + [.create])
            window.popWorkflowsPage()
            #expect(window.workflowsPath == pages)

            let collection = UUID()
            window.showNewWorkflow(collectionID: collection)
            #expect(window.newWorkflowCollectionID == collection, "a collection's New Workflow files the draft there")
            window.popWorkflowsPage()

            window.selectWorkflowsPage(nil)
            window.showNewWorkflow()
            #expect(window.workflowsPath == [.create], "from Home, Back returns Home")
        }
    }

    @Test
    func goBack_stepsOutOneLevelAtATime_andStopsAtTheTop() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            #expect(!window.goBack())

            window.showMainSurfaceFromRail(.workflows)
            let workflowID = UUID()
            window.pushWorkflowsPage(.workflow(workflowID))
            window.showWorkflowRun(workflowID: workflowID, runID: nil)
            window.showWorkflowDetail()

            #expect(window.goBack())
            #expect(window.showsWorkflowLibrary)
            #expect(window.workflowsPath.count == 2)
            #expect(window.goBack())
            #expect(window.workflowsPath == [.workflow(workflowID)])
            #expect(window.goBack())
            #expect(window.workflowsPath.isEmpty)
            #expect(!window.goBack())
            #expect(window.mainSurface == .workflows)
        }
    }

    @Test
    func backTitle_namesThePageItReturnsTo() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            defer { installed.resetForTesting() }
            let workflow = try installed.install(WF.template(WF.intake(), name: "Client Intake"), bindings: InstallBindings())

            #expect(WorkflowsView.backTitle(to: nil) == "Workflows")
            #expect(WorkflowsView.backTitle(to: .create) == "New Workflow")
            #expect(WorkflowsView.backTitle(to: .workflow(workflow.id)) == "Client Intake")
            #expect(WorkflowsView.backTitle(to: .workflow(UUID())) == "Workflow")
            #expect(WorkflowsView.backTitle(to: .run(workflowID: workflow.id, runID: nil, agentId: Agent.defaultId)) == "Run")
            #expect(WorkflowsView.backTitle(to: .workspace("not-joined")) == "Workspace")
        }
    }

    /// Back follows where the person came from; the workflow's name above a
    /// run's title follows where the run belongs. When that page is under
    /// the run, the name steps back to it rather than stacking a copy.
    @Test
    func aRunsWorkflowLink_goesBackOnlyWhenTheWorkflowIsUnderIt() {
        let id = UUID()
        let run = ChatWindowState.WorkflowsPage.run(workflowID: id, runID: UUID(), agentId: Agent.defaultId)
        #expect(WorkflowRunPage.workflowIsUnder(path: [.workflow(id), run], workflowID: id))
        #expect(WorkflowRunPage.workflowIsUnder(path: [.activity, .workflow(id), run], workflowID: id))
        #expect(!WorkflowRunPage.workflowIsUnder(path: [.activity, run], workflowID: id), "Back reads Activity")
        #expect(!WorkflowRunPage.workflowIsUnder(path: [run], workflowID: id))
        #expect(!WorkflowRunPage.workflowIsUnder(path: [.workflow(UUID()), run], workflowID: id))
        #expect(!WorkflowRunPage.workflowIsUnder(path: [], workflowID: id), "a chat tab's run page has no Back")

        let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
        defer { window.cleanup() }
        window.selectWorkflowsPage(.activity)
        window.showWorkflowRun(workflowID: id, runID: UUID(), agentId: Agent.defaultId)
        #expect(!WorkflowRunPage.workflowIsUnder(path: window.workflowsPath, workflowID: id))
        window.selectWorkflowsPage(.workflow(id))
        window.showWorkflowRun(workflowID: id, runID: UUID(), agentId: Agent.defaultId)
        #expect(WorkflowRunPage.workflowIsUnder(path: window.workflowsPath, workflowID: id))
    }

    @Test
    func startingADraft_fromNewWorkflow_backSkipsItsEmptiedPage() {
        let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
        defer { window.cleanup() }
        let workflowID = UUID()
        window.workflowsPath = [.workflow(workflowID), .create]

        window.leaveNewWorkflowPage()
        #expect(window.workflowsPath == [.workflow(workflowID)])
        window.leaveNewWorkflowPage()
        #expect(window.workflowsPath == [.workflow(workflowID)], "only New Workflow is dropped")
    }

    @Test
    func newWorkflow_withNoWorkflowsAndNoDrafts_isTheHome_soNothingIsPushed() async throws {
        try await ChatHistoryTestStorage.run {
            InstalledWorkflowStore.shared.reload()
            WorkflowDraftStore.shared.resetForTesting()
            #expect(WorkflowsView.isFirstRun(installed: .shared, drafts: .shared))
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            window.pushWorkflowsPage(.workflow(UUID()))

            window.showNewWorkflow()
            #expect(window.workflowsPath.isEmpty)
            #expect(window.consumeNewWorkflowComposerFocus())
        }
    }

    @Test
    func aTeammatesAddedWorkflow_showsTheHome_notTheFirstRunPage() async throws {
        try await ChatHistoryTestStorage.run {
            InstalledWorkflowStore.shared.reload()
            WorkflowDraftStore.shared.resetForTesting()
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("hosted-links-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: url) }
            let links = HostedWorkflowLinkStore(fileURL: url)
            #expect(WorkflowsView.isFirstRun(installed: .shared, drafts: .shared, hostedLinks: links))

            let offer = HostedWorkflowOffer(
                wire: HostedWorkflowWire(id: UUID(), templateID: UUID(), name: "Digest", summary: nil, inputs: .object([:])),
                workspaceID: "ws-1", agentAddress: "0xagent", agentName: "Scout", ownerName: "Alice")
            let link = links.add(offer, installedNames: [])
            defer { links.remove(id: link.id) }
            #expect(!WorkflowsView.isFirstRun(installed: .shared, drafts: .shared, hostedLinks: links),
                "the All tab is the only place an added teammate's workflow shows")
        }
    }

    @Test
    func searchDestinations_nameATab_orNewWorkflow() {
        typealias Destination = ChatWindowState.WorkflowsDestination
        #expect(Destination(subTab: "workflows") == .home(nil))
        #expect(Destination(subTab: "workflows.all") == .library(.all))
        #expect(Destination(subTab: "workflows.drafts") == .home(.drafts))
        #expect(Destination(subTab: "workflows.published") == .library(.sharedByMe))
        for scope in [WorkflowLibraryScope.all, .runsOnItsOwn, .needsAttention, .sharedByMe, .fromStore] {
            #expect(Destination(subTab: scope.subTab) == .library(scope))
        }
        let collection = UUID()
        #expect(Destination(subTab: WorkflowLibraryScope.collection(collection).subTab) == .library(.collection(collection)))
        #expect(
            Destination(url: URL(string: "osaurus://workflows/collection/\(collection.uuidString)")!)
                == .library(.collection(collection)))
        #expect(Destination(url: URL(string: "osaurus://workflows/library/attention")!) == .library(.needsAttention))
        #expect(Destination(subTab: "workflows.library.nowhere") == nil)
        #expect(Destination(subTab: "workflows.collection.not-an-id") == nil)
        #expect(Destination(subTab: "new") == .newWorkflow)
        #expect(Destination(subTab: "studio") == nil)
        #expect(Destination(subTab: "studio.library") == nil)
        #expect(Destination(subTab: "workflows.nowhere") == nil)
        #expect(Destination(subTab: "settings") == nil)
    }
}
