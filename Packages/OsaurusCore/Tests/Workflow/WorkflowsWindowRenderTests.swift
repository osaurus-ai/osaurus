//
//  WorkflowsWindowRenderTests.swift
//  osaurusTests
//
//  Renders the Workflows window's surfaces (its home on each tab, New
//  Workflow, a workflow's page, a run's page, the Architect's guided start and draft
//  pane) seeded with runs that are going, waiting, failed, and started by
//  an automation, and fails if any render comes out blank. Set
//  `WORKFLOW_RENDER_DIR=/some/dir` to render every surface in light and
//  dark at 760, 1024, and 1440pt and at the largest text size, and write
//  each as a PNG for review; reference images are not kept in the repo.
//

import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct WorkflowsWindowRenderTests {
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    private static let outputDir = ProcessInfo.processInfo.environment["WORKFLOW_RENDER_DIR"]
    private static var widths: [CGFloat] { outputDir == nil ? [1024] : [760, 1024, 1440] }

    private struct Look {
        let name: String
        let dark: Bool
        let fontScale: Double
    }

    private static var looks: [Look] {
        outputDir == nil
            ? [Look(name: "dark", dark: true, fontScale: 1)]
            : [
                Look(name: "light", dark: false, fontScale: 1),
                Look(name: "dark", dark: true, fontScale: 1),
                Look(name: "dark-largeText", dark: true, fontScale: ServerConfiguration.fontSizeMultiplierRange.upperBound),
            ]
    }

    /// Applies `look` app-wide (the Workflows window reads the app theme)
    /// and renders `view` in an offscreen window; returns the distinct
    /// colours a coarse grid of the bitmap holds.
    private func render<V: View>(_ name: String, width: CGFloat, height: CGFloat, look: Look, _ view: V)
        async throws -> Int
    {
        let manager = ThemeManager.shared
        manager.setAppearanceMode(look.dark ? .dark : .light, persist: false)
        manager.setDesignInspectionScale(look.fontScale)
        let theme = manager.currentTheme
        let root = view
            .frame(width: width, height: height)
            .background(theme.surface.canvas)
            .environment(\.theme, theme)
            .tint(theme.action.primary.default.background)
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = KeyWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: look.dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        var colours = 0
        for attempt in 1...5 {
            try await Task.sleep(nanoseconds: UInt64(attempt) * 400_000_000)
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            colours = Self.distinctColours(rep)
            if colours > 8 || attempt == 5 {
                if let dir = Self.outputDir {
                    try rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(Int(width))-\(look.name).png"))
                }
                break
            }
        }
        return colours
    }

    private static func distinctColours(_ rep: NSBitmapImageRep) -> Int {
        var seen = Set<Int>()
        for y in stride(from: 0, to: rep.pixelsHigh, by: 12) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 12) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                seen.insert(Int(c.redComponent * 31) << 10 | Int(c.greenComponent * 31) << 5 | Int(c.blueComponent * 31))
            }
        }
        return seen.count
    }

    private static func installed(_ id: UUID) -> InstalledWorkflow? { InstalledWorkflowStore.shared.workflow(id: id) }

    /// Workflows with its sidebar laid out for the window's width, as
    /// `ChatView` does.
    private struct WorkflowsWithSidebar: View {
        let window: ChatWindowState

        var body: some View {
            GeometryReader { proxy in
                let layout = ChatShellLayout.sidebarDestination(
                    windowWidth: proxy.size.width, showsSidebar: true, isDrawerPresented: false,
                    preferredSidebarWidth: 260, railWidth: 0)
                WorkflowsView(
                    windowState: window, sidebar: WorkflowsSidebarColumn(mode: layout.sidebarMode, width: layout.sidebarWidth))
            }
        }
    }

    /// Spaces with its sidebar laid out for the window's width, as
    /// `ChatView` does.
    private struct SpacesWithSidebar: View {
        let window: ChatWindowState
        let drawer: Bool

        var body: some View {
            GeometryReader { proxy in
                let layout = ChatShellLayout.sidebarDestination(
                    windowWidth: proxy.size.width, showsSidebar: true, isDrawerPresented: drawer,
                    preferredSidebarWidth: 260, railWidth: 0)
                SpacesView(
                    windowState: window, sidebar: WorkflowsSidebarColumn(mode: layout.sidebarMode, width: layout.sidebarWidth))
            }
        }
    }

    /// The window's (empty) title bar over the page.
    private struct WindowFrame<Content: View>: View {
        @Environment(\.theme) private var theme
        let windowState: ChatWindowState
        let content: Content

        var body: some View {
            VStack(spacing: 0) {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                ThemeHairlineDivider()
                content
            }
        }
    }

    // MARK: - Fixtures

    private static func noInput(_ steps: [String]) -> WorkflowDefinition {
        WorkflowDefinition(
            inputSchema: WF.object([:]), outputSchema: WF.object([:]),
            nodes: steps.enumerated().map { i, name in
                var node = WF.code("s\(i)")
                node.name = name
                return node
            },
            edges: zip(steps.indices, steps.indices.dropFirst()).map { WorkflowEdge(from: "s\($0)", to: "s\($1)") },
            output: .object([:]))
    }

    private static func run(
        _ workflow: InstalledWorkflow, _ status: WorkflowRunStatus, ago: TimeInterval, took: TimeInterval? = nil,
        caller: WorkflowCaller = WorkflowCaller(kind: .user)
    ) -> WorkflowRun {
        let ids = workflow.definition.nodes.map(\.id)
        var run = WorkflowRun(
            workflowID: workflow.id, workflowName: workflow.name, templateID: workflow.templateID,
            templateVersion: workflow.templateVersion, caller: caller, input: .object([:]), nodeIDs: ids)
        let start = Date().addingTimeInterval(-ago)
        run.status = status
        run.startedAt = start
        let reached: Int
        switch status {
        case .completed: reached = ids.count
        case .running, .awaitingUser: reached = max(1, ids.count / 2)
        default: reached = max(0, ids.count - 1)
        }
        for (i, id) in ids.enumerated() {
            run.update(id) {
                $0.startedAt = start.addingTimeInterval(Double(i) * 4)
                if i < reached {
                    $0.status = .done
                    $0.attempts = 1
                    $0.finishedAt = start.addingTimeInterval(Double(i) * 4 + 3)
                } else if i == reached {
                    switch status {
                    case .running:
                        $0.status = .running
                        $0.progress = WorkflowNodeProgress(fraction: 0.4, detail: "Reading 12 of 30 messages")
                    case .awaitingUser: $0.status = .awaitingUser
                    case .failed:
                        $0.status = .failed
                        $0.error = "The mail server refused the connection."
                    default: break
                    }
                }
            }
        }
        if status == .failed {
            run.error = WorkflowRunError(reason: "The mail server refused the connection.")
        }
        if let took { run.finishedAt = start.addingTimeInterval(took) }
        return run
    }

    private struct Seeded {
        let window: ChatWindowState
        let inbox: InstalledWorkflow
        let longName: InstalledWorkflow
        let runningRun: WorkflowRun
        let failedRun: WorkflowRun
        let draftSession: UUID
        let blankSession: UUID
    }

    /// A library someone has used for a while: a run going, one waiting on
    /// an answer, one an automation started, a failure, a long name, a
    /// published workflow, and two drafts.
    private static func seed() throws -> Seeded {
        let installed = InstalledWorkflowStore.shared
        let inbox = try installed.install(
            WF.template(noInput(["Fetch new mail", "Sort by sender", "Summarize threads", "Draft replies"]), name: "Inbox Sorter"),
            bindings: InstallBindings())
        let intake = try installed.install(WF.template(WF.intake(), name: "Client Intake"), bindings: InstallBindings())
        let digest = try installed.install(
            WF.template(noInput(["Collect headlines", "Rank by relevance", "Write the digest"]), name: "Morning Digest"),
            bindings: InstallBindings())
        let longName = try installed.install(
            WF.template(
                noInput(["Choose the visual direction", "Render both sides", "Export the print-ready PDF"]),
                name: "Quarterly Investor Update Deck With Charts From The Finance Spreadsheet"),
            bindings: InstallBindings())
        _ = try installed.install(WF.template(noInput(["Transcribe", "Summarize"]), name: "Meeting Notes"), bindings: InstallBindings())

        let store = WorkflowRunStore.shared
        let runningRun = run(inbox, .running, ago: 20)
        store.record(run(inbox, .completed, ago: 3600, took: 14))
        store.record(run(inbox, .completed, ago: 86_400, took: 18))
        store.record(runningRun)
        store.record(run(intake, .awaitingUser, ago: 90))
        let automation = WorkflowCaller(kind: .event, eventID: UUID(), eventName: "Every weekday at 8")
        store.record(run(digest, .running, ago: 8, caller: automation))
        store.record(run(digest, .completed, ago: 86_400, took: 41, caller: automation))
        let failedRun = run(longName, .failed, ago: 7200, took: 9)
        store.record(failedRun)

        var published = WorkflowRegistryRecord(
            templateID: digest.templateID, registryID: "reg-digest", slug: "morning-digest", version: 1,
            contentHash: "sha256:00", url: URL(string: "https://web.test/w/morning-digest")!,
            rawURL: URL(string: "https://registry.test/raw")!, deepLink: URL(string: "osaurus://templates-import")!,
            address: "0xabc", registry: WorkflowRegistryRecordStore.registryKey(WorkflowsRegistryAPIClient.defaultBaseURL),
            sharedAt: Date().addingTimeInterval(-86_400 * 3))
        published.registryLatestVersion = 1
        published.liveVersion = 1
        published.listed = true
        WorkflowRegistryRecordStore.shared.set(published)

        let daily = WorkflowCollectionStore.shared.create(name: "Daily")
        installed.setCollection(daily.id, ids: [inbox.id, digest.id])
        try installed.setPinned(true, id: digest.id)

        let drafts = WorkflowDraftStore.shared
        let draftSession = UUID()
        _ = drafts.create(
            sessionID: draftSession.uuidString,
            from: WF.template(noInput(["Watch the folder", "Rename by date", "Move to archive"]), name: "Receipt Filer"))
        let blankSession = UUID()
        _ = drafts.create(sessionID: blankSession.uuidString)

        let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
        return Seeded(
            window: window, inbox: inbox, longName: longName, runningRun: runningRun, failedRun: failedRun,
            draftSession: draftSession, blankSession: blankSession)
    }

    private static func tearDown(_ seeded: Seeded?) {
        seeded?.window.cleanup()
        if let digest = InstalledWorkflowStore.shared.workflows.first(where: { $0.name == "Morning Digest" }) {
            WorkflowRegistryRecordStore.shared.remove(templateID: digest.templateID)
        }
        WorkflowDraftStore.shared.resetForTesting()
        for collection in WorkflowCollectionStore.shared.collections { WorkflowCollectionStore.shared.delete(collection.id) }
        // The run database outlives the test root: open runs left in it
        // would read as abandoned to later tests.
        for workflow in InstalledWorkflowStore.shared.workflows {
            WorkflowRunStore.shared.deleteRuns(workflowID: workflow.id)
        }
        WorkflowRunStore.shared.resetForTesting()
        InstalledWorkflowStore.shared.resetForTesting()
        ThemeManager.shared.setDesignInspectionScale(1)
        ThemeManager.shared.setAppearanceMode(
            ServerConfigurationStore.load()?.appearanceMode ?? .system, persist: false)
    }

    // MARK: - Renders

    private func renderEverywhere<V: View>(_ name: String, height: CGFloat = 900, _ view: () -> V) async throws {
        for look in Self.looks {
            for width in Self.widths {
                let colours = try await render(name, width: width, height: height, look: look, view())
                #expect(colours > 8, "\(name) rendered blank @\(Int(width)) \(look.name)")
            }
        }
    }

    @Test func firstRun_showsOnlyNewWorkflow() async throws {
        try await ChatHistoryTestStorage.run {
            InstalledWorkflowStore.shared.reload()
            WorkflowDraftStore.shared.resetForTesting()
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { Self.tearDown(nil); window.cleanup() }
            try await renderEverywhere("01-first-run") {
                WindowFrame(windowState: window, content: WorkflowsWithSidebar(window: window))
            }
        }
    }

    @Test func workflowsHomeSidebarAndNewWorkflow_withLiveWaitingAutomatedAndFailedRuns() async throws {
        try await ChatHistoryTestStorage.run {
            InstalledWorkflowStore.shared.reload()
            let seeded = try Self.seed()
            defer { Self.tearDown(seeded) }
            let window = seeded.window

            window.showWorkflowsHome()
            try await renderEverywhere("02-workflows-home", height: 1100) {
                WindowFrame(windowState: window, content: WorkflowsWithSidebar(window: window))
            }

            window.showWorkflowsActivity(.init(focusRunning: true))
            try await renderEverywhere("02-workflows-activity", height: 1100) {
                WindowFrame(windowState: window, content: WorkflowsWithSidebar(window: window))
            }

            window.showWorkflowsHome()
            try Self.installed(seeded.inbox.id).map { try InstalledWorkflowStore.shared.setPinned(true, id: $0.id) }
            window.showWorkflowsHome(tab: .drafts)
            try await renderEverywhere("03-workflows-sidebar-pinned-and-drafts") {
                WindowFrame(windowState: window, content: WorkflowsWithSidebar(window: window))
            }

            window.showNewWorkflow()
            #expect(window.workflowsPath == [.create])
            try await renderEverywhere("03-new-workflow") {
                WindowFrame(windowState: window, content: WorkflowsWithSidebar(window: window))
            }

            window.showWorkflowsHome(tab: .all)
            window.pushWorkflowsPage(.workflow(seeded.inbox.id))
            try await renderEverywhere("04-workflow-page") {
                WindowFrame(windowState: window, content: WorkflowsWithSidebar(window: window))
            }

            window.showWorkflowRun(workflowID: seeded.inbox.id, runID: seeded.runningRun.id, agentId: Agent.defaultId)
            try await renderEverywhere("05-run-page-running") {
                WindowFrame(windowState: window, content: WorkflowsWithSidebar(window: window))
            }

            window.showWorkflowsHome()
            window.showWorkflowRun(workflowID: seeded.longName.id, runID: seeded.failedRun.id, agentId: Agent.defaultId)
            try await renderEverywhere("06-run-page-failed-long-name") {
                WindowFrame(windowState: window, content: WorkflowsWithSidebar(window: window))
            }

            window.showWorkflowsHome()
            window.showWorkflowRun(workflowID: seeded.inbox.id, runID: nil, agentId: Agent.defaultId)
            try await renderEverywhere("07-run-page-new") {
                WindowFrame(windowState: window, content: WorkflowsWithSidebar(window: window))
            }
        }
    }

    @Test func fiftyWorkflows_stayOneReadableList() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            defer { Self.tearDown(nil) }
            for i in 1...52 {
                _ = try installed.install(
                    WF.template(Self.noInput(["Step one", "Step two"]), name: "Workflow number \(i)"),
                    bindings: InstallBindings())
            }
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            window.showWorkflowsHome(tab: .all)
            try await renderEverywhere("08-fifty-workflows") {
                WindowFrame(windowState: window, content: WorkflowsWithSidebar(window: window))
            }
        }
    }

    @Test func architect_guidedStartEditStartAndDraftPane() async throws {
        try await ChatHistoryTestStorage.run {
            InstalledWorkflowStore.shared.reload()
            let seeded = try Self.seed()
            defer { Self.tearDown(seeded) }

            try await renderEverywhere("10-architect-start") {
                ArchitectChatEmptyState(
                    mode: .start, quickActions: AgentQuickAction.architectQuickActions, onPick: { _ in }, onBrowse: {})
            }
            try await renderEverywhere("11-architect-edit") {
                ArchitectChatEmptyState(
                    mode: .edit(workflowName: "Receipt Filer", stepCount: 3, isSaved: true),
                    quickActions: AgentQuickAction.architectEditQuickActions(workflowName: "Receipt Filer"),
                    onPick: { _ in })
            }
            for (name, session) in [("12-architect-pane-steps", seeded.draftSession), ("13-architect-pane-empty", seeded.blankSession)] {
                try await renderEverywhere(name) {
                    ArchitectPreviewPanel(sessionId: session, isGenerating: false)
                }
            }
            if let draft = WorkflowDraftStore.shared.draft(forSession: seeded.draftSession.uuidString),
                let first = WorkflowSummary.steps(draft.definition).first
            {
                WorkflowDraftStore.shared.select(nodeID: first.id, in: draft.id)
                try await renderEverywhere("12-architect-pane-step-open") {
                    ArchitectPreviewPanel(sessionId: seeded.draftSession, isGenerating: false)
                }
                WorkflowDraftStore.shared.select(nodeID: nil, in: draft.id)
            }
            try await renderEverywhere("14-architect-pane-building") {
                ArchitectPreviewPanel(sessionId: seeded.draftSession, isGenerating: true)
            }
            for status in [WorkflowRunStatus.running, .failed] {
                let run = Self.run(seeded.inbox, status, ago: 20)
                try await renderEverywhere("15-architect-steps-\(status.rawValue)", height: 500) {
                    WorkflowStoryView(definition: seeded.inbox.definition, run: run)
                        .padding(24)
                        .frame(width: 460)
                }
            }
        }
    }

    // MARK: - Forms

    /// Every kind of field a workflow asks for, as an Architect writes them.
    private static let businessCardInput = JSONValue.parse(
        #"""
        {"type": "object",
         "x-order": ["full_name", "job_title", "contact", "tagline", "size", "finish", "copies", "bleed"],
         "required": ["full_name", "job_title", "contact", "size", "copies"],
         "properties": {
           "full_name": {"type": "string", "title": "Full name",
                         "description": "Enter the name exactly as it should appear on the card."},
           "job_title": {"type": "string", "title": "Job title or role", "description": "Enter the person's title or role."},
           "contact": {"type": "string", "title": "Contact details",
                       "description": "Enter the phone, email, website, and address to include, one per line."},
           "tagline": {"type": "string", "title": "Tagline",
                       "description": "An optional slogan or short positioning statement."},
           "size": {"type": "string", "title": "Card size", "enum": ["Standard", "Square", "Mini"]},
           "finish": {"type": "string", "title": "Paper finish",
                      "enum": ["Matte", "Gloss", "Soft-touch laminate", "Uncoated recycled"],
                      "description": "Leave unset to let the printer choose."},
           "copies": {"type": "integer", "title": "Copies", "description": "How many to print."},
           "bleed": {"type": "boolean", "title": "Add bleed marks",
                     "description": "For printers that trim after cutting."}
         }}
        """#)!

    private static let businessCardPrefill = JSONValue.parse(
        #"""
        {"full_name": "Maya Chen", "job_title": "Landscape Architect",
         "contact": "maya@verdantstudio.com\n+1 555 0142\nverdantstudio.com", "size": "Standard", "copies": 250}
        """#)!.objectValue!

    private func renderLooks<V: View>(_ name: String, width: CGFloat, height: CGFloat, _ view: () -> V) async throws {
        for look in Self.looks {
            let colours = try await render(name, width: width, height: height, look: look, view())
            #expect(colours > 8, "\(name) rendered blank \(look.name)")
        }
    }

    /// Home ▸ Add widget: a widget whose last run is from before its output
    /// changed (drawn from its sample), a capture widget, a full-width
    /// table, and a workflow with no widget.
    @Test func addWidgetGallery_drawsEachWidgetAtItsBoardSize() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { Self.tearDown(nil); window.cleanup() }
            var added: [String: InstalledWorkflow] = [:]
            for name in ["end-of-day", "research-brief", "new-download"] {
                let template = try #require(TeamSeeder.loadBundled("default-workflow-\(name)"))
                added[name] = try installed.install(template, bindings: InstallBindings())
            }
            let notes = try installed.install(
                Template(
                    name: "Weekly Notes", summary: "Sums up the week's meeting notes.",
                    payload: .workflow(Self.noInput(["Collect the notes", "Sum them up"]))),
                bindings: InstallBindings())
            var old = Self.run(try #require(added["end-of-day"]), .completed, ago: 3600, took: 12)
            old.output = .object(["wrap_up": .string("Two reminders carry over.")])
            WorkflowRunStore.shared.record(old)
            var summed = Self.run(notes, .completed, ago: 600, took: 4)
            summed.output = .object(["summary": .string("Three decisions and two follow-ups this week.")])
            WorkflowRunStore.shared.record(summed)

            let picks: [(String, UUID)] = [
                ("end-of-day", try #require(added["end-of-day"]).id),
                ("research-brief", try #require(added["research-brief"]).id),
                ("new-download", try #require(added["new-download"]).id),
                ("no-widget", notes.id),
            ]
            for (name, id) in picks {
                try await renderLooks(
                    "20-add-widget-\(name)", width: HomeAddWidgetSheet.width, height: HomeAddWidgetSheet.height
                ) {
                    HomeAddWidgetSheet(windowState: window, initialSelection: id, onClose: {})
                }
            }
        }
    }

    /// Home ▸ Widgets on a new setup: the starter widgets and Research
    /// Brief's ask field, none run yet, each drawn as its own shape with its
    /// labels and no values.
    @Test func homeBoard_beforeAnyRun_drawsEachWidgetsShape() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            let board = SpaceBoardStore.shared
            let before = board.homeEntries
            defer {
                board.homeEntries.forEach { board.remove($0, from: .home) }
                for (index, entry) in before.enumerated() { board.insert(entry, at: index, in: .home) }
                Self.tearDown(nil)
                window.cleanup()
            }
            board.homeEntries.forEach { board.remove($0, from: .home) }
            let names = [
                "morning-brief", "mail-triage", "meeting-prep", "end-of-day", "new-download", "research-brief", "repo-digest",
            ]
            let all = try names.map { name in
                try installed.install(
                    try #require(TeamSeeder.loadBundled("default-workflow-\(name)")), bindings: InstallBindings())
            }
            for entry in HomeBoardStarters.seed([], seeded: [], workflows: all).entries {
                board.add(entry.workflowID, widgetID: entry.widgetID, size: entry.size, to: .home)
            }
            let research = HomeBoardStarters.firstEntry(try #require(all.first { $0.name == "Research Brief" }))
            board.add(research.workflowID, widgetID: research.widgetID, size: .full, to: .home)
            try await renderLooks("21-home-board-first-day", width: HomeLayout.leftLaneWidth, height: 640) {
                ScrollView {
                    HomeBoardSection(windowState: window, board: .home, editing: .constant(false), onAddWidget: {})
                        .padding(.vertical, 16)
                }
            }
            // Editing must not move the title row or the widgets.
            for editing in [false, true] {
                try await renderLooks(
                    "21-home-board-\(editing ? "editing" : "viewing")", width: HomeLayout.leftLaneWidth, height: 320
                ) {
                    VStack(alignment: .leading, spacing: 24) {
                        HomeBoardSection(windowState: window, board: .home, editing: .constant(editing), onAddWidget: {})
                            .frame(height: 120, alignment: .top)
                            .clipped()
                        HomeBoardSection(
                            windowState: window, board: .home, editing: .constant(editing),
                            title: AnyView(Text(verbatim: "Untitled Space").font(SettingsFont.pageTitle)),
                            onAddWidget: {}
                        )
                        .frame(height: 120, alignment: .top)
                        .clipped()
                    }
                    .padding(.vertical, 16)
                }
            }
        }
    }

    /// Spaces: the sidebar beside Home, a Space with widgets, a new empty
    /// Space with the cursor in its name, and a narrow window with the
    /// sidebar as a drawer.
    @Test func spaces_sidebarHomeSpacesAndDrawer() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            let store = SpaceBoardStore.shared
            let homeBefore = store.homeEntries
            let spacesBefore = Set(store.spaces.map(\.id))
            defer {
                for space in store.spaces where !spacesBefore.contains(space.id) { store.delete(space.id) }
                store.homeEntries.forEach { store.remove($0, from: .home) }
                for (index, entry) in homeBefore.enumerated() { store.insert(entry, at: index, in: .home) }
                Self.tearDown(nil)
                window.cleanup()
            }
            store.homeEntries.forEach { store.remove($0, from: .home) }
            let all = try ["morning-brief", "meeting-prep", "end-of-day", "repo-digest"].map { name in
                try installed.install(
                    try #require(TeamSeeder.loadBundled("default-workflow-\(name)")), bindings: InstallBindings())
            }
            for entry in HomeBoardStarters.seed([], seeded: [], workflows: all).entries {
                store.add(entry.workflowID, widgetID: entry.widgetID, size: entry.size, to: .home)
            }
            let work = try #require(store.createSpace(named: "Work"))
            for workflow in all.suffix(2) {
                let entry = HomeBoardStarters.firstEntry(workflow)
                store.add(entry.workflowID, widgetID: entry.widgetID, size: entry.size, to: .space(work.id))
            }
            let meeting = HomeBoardStarters.firstEntry(all[1])
            store.add(meeting.workflowID, widgetID: meeting.widgetID, size: .full, to: .space(work.id))
            store.createSpace(named: "Errands")

            window.selectSpace(.home)
            try await renderLooks("22-spaces-home", width: 1200, height: 820) {
                SpacesWithSidebar(window: window, drawer: false)
            }
            window.selectSpace(.space(work.id))
            try await renderLooks("23-space-filled", width: 1200, height: 820) {
                SpacesWithSidebar(window: window, drawer: false)
            }
            window.createSpace()
            let untitled = window.spacesSelection
            var editors: [ChatWindowState] = []
            defer { editors.forEach { $0.cleanup() } }
            try await renderLooks("24-space-new-naming", width: 1200, height: 640) {
                // Earlier looks' hosts stay alive and would take the rename request first.
                let editor = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
                editor.spacesSelection = untitled
                if case .space(let id) = untitled { editor.spaceRenameRequest = id }
                editors.append(editor)
                return SpacesWithSidebar(window: editor, drawer: false)
            }
            window.selectSpace(.space(work.id))
            try await renderLooks("25-spaces-narrow-drawer", width: 640, height: 720) {
                SpacesWithSidebar(window: window, drawer: true)
            }
        }
    }

    /// Home right after setup: the welcome header over Start here and
    /// Lessons, as `HomeView` lays out a newcomer's left lane.
    private struct FirstRunHome: View {
        @Environment(\.theme) private var theme
        let window: ChatWindowState
        let runner: LessonRunner

        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: theme.space.s32) {
                    HomeHeader(
                        windowState: window, welcomes: runner.store.isNewcomer,
                        lessonsLine: HomeHeader.lessonsLine(runner))
                    VStack(alignment: .leading, spacing: theme.space.s32) {
                        HomeStartHereSection(windowState: window, runner: runner)
                        HomeLessonsSection(runner: runner)
                    }
                    .frame(maxWidth: HomeLayout.leftLaneWidth, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .mainPageColumn(theme)
            }
        }
    }

    private static func lessonRunner(
        _ change: (inout LessonProgress) -> Void = { _ in }, host: FakeLessonHost = FakeLessonHost()
    ) -> LessonRunner {
        let name = "lessons-render-\(UUID().uuidString)"
        let store = LessonProgressStore(defaults: UserDefaults(suiteName: name)!)
        store.update {
            $0.freshInstall = true
            change(&$0)
        }
        return LessonRunner(catalog: .bundled, store: store, host: host, polls: false, actionDelay: 0)
    }

    /// Home right after setup, and each page of the Lessons window at its
    /// default size: the overview (fresh, and with a plan, progress and
    /// milestones), the plan, a step with a model note and its offer, a
    /// permission step, a manual step just after one finished, a step whose
    /// target is off screen, the interview, and a finished lesson (also at
    /// halfway and with every lesson done).
    @Test func homeLessons_everyState() async throws {
        let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
        defer { window.cleanup() }

        try await renderEverywhere("30-home-welcome") { FirstRunHome(window: window, runner: Self.lessonRunner()) }
        try await renderEverywhere("30-home-welcome-progress") {
            FirstRunHome(
                window: window,
                runner: Self.lessonRunner {
                    $0.plan = ["creating-a-workflow", "connect-to-calendar"]
                    $0.interviewCompletedAt = Date()
                    $0.lessons["start-a-chat"] = .init(doneSteps: ["open", "reply", "find"], completedAt: Date())
                    $0.lessons["creating-a-workflow"] = .init(doneSteps: ["describe"], startedAt: Date())
                })
        }

        let width = LessonsWindow.defaultSize.width
        let height = LessonsWindow.defaultSize.height
        func page(_ name: String, _ runner: LessonRunner, targetVisible: Bool = true) async throws {
            try await renderLooks(name, width: width, height: height) {
                LessonsWindowView(runner: runner, targetVisible: targetVisible)
            }
        }

        try await page("37-lessons-overview", Self.lessonRunner())
        let progressed = Self.lessonRunner {
            $0.plan = ["creating-a-workflow", "scheduling-work"]
            $0.interviewCompletedAt = Date()
            $0.lessons["start-a-chat"] = .init(doneSteps: ["open", "reply", "find"], completedAt: Date())
            $0.lessons["creating-a-workflow"] = .init(doneSteps: ["describe"], startedAt: Date())
            $0.activeLesson = "creating-a-workflow"
            $0.milestones = ["first-chat": Date(timeIntervalSinceNow: -60), "local-model": Date()]
        }
        progressed.showOverview()
        try await page("37-lessons-overview-progress", progressed)

        let planned = Self.lessonRunner()
        planned.openInterview()
        for question in planned.catalog.interview.questions {
            planned.choose(question.options[0], in: question)
            planned.nextQuestion()
        }
        #expect(planned.page == .plan)
        try await page("39-lessons-plan", planned)

        let host = FakeLessonHost()
        host.current.model = .init(id: "small", displayName: "Small Model", kinds: [.local, .smallLocal])
        host.models = [.osaurusCloud: "DeepSeek Flash", .largestLocal: "Raptor 0.7"]
        let workflow = Self.lessonRunner(host: host)
        workflow.open(lesson: "creating-a-workflow", source: .index)
        try await page("38-lessons-step-model-note", workflow)

        let calendar = Self.lessonRunner()
        calendar.open(lesson: "connect-to-calendar", source: .index)
        try await page("38-lessons-step-permission", calendar)

        let manual = Self.lessonRunner()
        manual.open(lesson: "customizing-home", source: .index)
        manual.completeStep()
        #expect(manual.justFinishedStep?.id == "edit")
        try await page("38-lessons-step-just-done", manual)

        let offScreen = Self.lessonRunner()
        offScreen.open(lesson: "creating-a-space", source: .index)
        try await page("38-lessons-step-show-me", offScreen, targetVisible: false)

        let interview = Self.lessonRunner()
        interview.openInterview()
        let goal = try #require(interview.catalog.interview.questions.first)
        interview.choose(goal.options[0], in: goal)
        interview.choose(goal.options[3], in: goal)
        try await page("39-lessons-interview", interview)

        func finished(_ change: @escaping (inout LessonProgress) -> Void = { _ in }) -> LessonRunner {
            let runner = Self.lessonRunner(change)
            runner.open(lesson: "start-a-chat", source: .index)
            for _ in 0 ..< 3 { runner.completeStep() }
            return runner
        }
        let one = finished()
        #expect(one.page == .finished("start-a-chat"))
        try await page("39-lessons-finished", one)
        let lessons = LessonCatalog.bundled.orderedLessons.filter { $0.id != "start-a-chat" }
        let halfway = finished { progress in
            for lesson in lessons.prefix((lessons.count + 2) / 2 - 1) {
                progress.lessons[lesson.id] = .init(completedAt: Date())
            }
        }
        #expect(halfway.moment == .halfway)
        try await page("39-lessons-finished-halfway", halfway)
        let all = finished { progress in
            for lesson in lessons { progress.lessons[lesson.id] = .init(completedAt: Date()) }
        }
        #expect(all.moment == .allDone)
        try await page("39-lessons-finished-all", all)
    }

    /// A workflow's page leads with its widget, drawn as Home draws it.
    @Test func workflowPage_latestResultWidget() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer {
                Self.tearDown(nil)
                window.cleanup()
            }
            let workflow = try installed.install(
                try #require(TeamSeeder.loadBundled("default-workflow-morning-brief")), bindings: InstallBindings())
            #expect(!workflow.definition.widgets.isEmpty)
            try await renderLooks("26-workflow-page-latest-result", width: 1200, height: 900) {
                WorkflowDetailPage(
                    windowState: window, workflowID: workflow.id, onSetUp: { _ in }, onRun: { _ in },
                    onOpenRun: { _ in }, onShare: { _ in }, onSeeAllRuns: { _ in },
                    actionMenu: { _ in EmptyView() })
            }
        }
    }

    /// A workflow's page with its form under Run With, the last run's
    /// result, and a settings search opening Who Can Start It.
    @Test func workflowPage_runWithResultAndOpenSetting() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer {
                SettingsHighlightCoordinator.shared.pending = nil
                Self.tearDown(nil)
                window.cleanup()
            }
            var definition = Self.noInput(["Lay out both sides", "Export the PDF"])
            definition.inputSchema = Self.businessCardInput
            definition.outputSchema = JSONValue.parse(
                #"{"type": "object", "properties": {"summary": {"type": "string", "title": "Summary"}}}"#)!
            let workflow = try installed.install(
                Template(
                    name: "Business Card Maker",
                    summary: "Designs a two-sided business card and exports a print-ready PDF with bleed.",
                    payload: .workflow(definition)),
                bindings: InstallBindings())
            var done = Self.run(workflow, .completed, ago: 3600, took: 72)
            done.input = .object(Self.businessCardPrefill)
            done.output = .object([
                "summary": .string(
                    "A standard card for Maya Chen, Landscape Architect: name and title on the front, contact details on the back, 250 copies with bleed."
                )
            ])
            WorkflowRunStore.shared.record(done)
            let page = {
                WorkflowDetailPage(
                    windowState: window, workflowID: workflow.id, onSetUp: { _ in }, onRun: { _ in },
                    onOpenRun: { _ in }, onShare: { _ in }, onSeeAllRuns: { _ in },
                    actionMenu: { _ in EmptyView() })
            }
            try await renderLooks("27-workflow-page-run-with-result", width: 1200, height: 1100, page)
            SettingsHighlightCoordinator.shared.pending = "workflows.teammatesCanRun"
            try await renderLooks("28-workflow-page-open-setting", width: 1200, height: 1100, page)
        }
    }

    /// A long workflow on each tab: Run with an 18-field form, required
    /// fields first and the rest under More Details; Steps with 20
    /// numbered steps; Automations; Versions with three saved versions.
    @Test func workflowPage_tabsWithLongFormAndSteps() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer {
                SettingsHighlightCoordinator.shared.pending = nil
                Self.tearDown(nil)
                window.cleanup()
            }
            let steps = [
                "Ask about the character", "Roll the stats", "Pick a race", "Pick a class", "Choose a background",
                "Choose skills", "Choose spells", "Pick equipment", "Work out armour class", "Work out hit points",
                "Write the backstory", "Write personality traits", "Write ideals and bonds", "Name the character",
                "Describe the look", "Make the portrait", "Check the portrait", "Lay out the sheet",
                "Export the PDF", "Save to Characters",
            ]
            var definition = Self.noInput(steps)
            definition.inputSchema = Self.characterInput
            let base = Template(
                name: "D&D Character Forge", summary: "Builds a character sheet and portrait from a few choices.",
                payload: .workflow(definition))
            try TemplateStore.shared.save(base, changelog: "First version.")
            try TemplateStore.shared.save(base, changelog: "Adds a portrait step.\n- Asks for a portrait style")
            let latest = try TemplateStore.shared.save(
                base,
                changelog: "- Exports the sheet as a PDF\n- Saves it to Characters\n- Asks fewer questions up front")
            let workflow = try installed.install(latest, bindings: InstallBindings())
            WorkflowRunStore.shared.record(Self.run(workflow, .completed, ago: 3600, took: 23))
            WorkflowRunStore.shared.record(Self.run(workflow, .completed, ago: 86_400 * 2, took: 180))
            let page = {
                WorkflowDetailPage(
                    windowState: window, workflowID: workflow.id, onSetUp: { _ in }, onRun: { _ in },
                    onOpenRun: { _ in }, onShare: { _ in }, onSeeAllRuns: { _ in },
                    actionMenu: { _ in EmptyView() })
            }
            try await renderLooks("41-workflow-page-run-long-form", width: 1200, height: 1100, page)
            SettingsHighlightCoordinator.shared.pending = "workflows.whatItDoes"
            try await renderLooks("42-workflow-page-steps", width: 1200, height: 1300, page)
            SettingsHighlightCoordinator.shared.pending = "workflows.teammatesCanRun"
            try await renderLooks("43-workflow-page-automations-1200", width: 1200, height: 1000, page)
            try await renderLooks("43-workflow-page-automations-860", width: 860, height: 1300, page)
            SettingsHighlightCoordinator.shared.pending = "workflows.pageVersions"
            try await renderLooks("44-workflow-page-versions-1200", width: 1200, height: 900, page)
            try await renderLooks("44-workflow-page-versions-860", width: 860, height: 1300, page)
            SettingsHighlightCoordinator.shared.pending = "workflows.tags"
            try await renderLooks("45-workflow-page-tags", width: 1200, height: 500, page)
        }
    }

    /// A paused, published workflow with starting defaults, one agent and
    /// teammates allowed: the header switch and Sharing card on Run, the
    /// named list of who and what starts it, and How It Works with a step
    /// open on the model it runs on.
    @Test func workflowPage_pausedSharedAgentsAndDefaults() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            let workflow = try installed.install(WF.template(WF.intake(), name: "Client Intake"), bindings: InstallBindings())
            try installed.setInputDefaults(["client": .string("Acme")], id: workflow.id)
            try installed.setTeammatesCanRun(true, id: workflow.id)
            try installed.setPaused(true, id: workflow.id)
            var agent = Agent(name: "Ops Desk")
            agent.settings.enabledWorkflowIDs = [workflow.id]
            AgentManager.shared.add(agent)
            let spare = Agent(name: "Research Desk")
            AgentManager.shared.add(spare)
            var published = WorkflowRegistryRecord(
                templateID: workflow.templateID, registryID: "reg-intake", slug: "client-intake", version: 1,
                contentHash: "sha256:00", url: URL(string: "https://web.test/w/client-intake")!,
                rawURL: URL(string: "https://registry.test/raw")!, deepLink: URL(string: "osaurus://templates-import")!,
                address: "0xabc", registry: WorkflowRegistryRecordStore.registryKey(WorkflowsRegistryAPIClient.defaultBaseURL),
                sharedAt: Date().addingTimeInterval(-86_400 * 3))
            published.registryLatestVersion = 1
            published.liveVersion = 1
            published.installCount = 12
            WorkflowRegistryRecordStore.shared.set(published)
            defer {
                Task {
                    _ = await AgentManager.shared.delete(id: agent.id)
                    _ = await AgentManager.shared.delete(id: spare.id)
                }
                WorkflowRegistryRecordStore.shared.remove(templateID: workflow.templateID)
                SettingsHighlightCoordinator.shared.pending = nil
                Self.tearDown(nil)
                window.cleanup()
            }
            WorkflowRunStore.shared.record(Self.run(workflow, .completed, ago: 3600, took: 12))
            let page = {
                WorkflowDetailPage(
                    windowState: window, workflowID: workflow.id, onSetUp: { _ in }, onRun: { _ in },
                    onOpenRun: { _ in }, onShare: { _ in }, onSeeAllRuns: { _ in },
                    actionMenu: { _ in EmptyView() })
            }
            for width: CGFloat in [860, 1200] {
                SettingsHighlightCoordinator.shared.pending = "workflows.sharing"
                try await renderLooks("46-workflow-page-paused-sharing-\(Int(width))", width: width, height: 1000, page)
                SettingsHighlightCoordinator.shared.pending = "workflows.agentsCanRun"
                try await renderLooks("47-workflow-page-who-starts-it-\(Int(width))", width: width, height: 1000, page)
                SettingsHighlightCoordinator.shared.pending = "workflows.stepModel"
                try await renderLooks("48-workflow-page-how-it-works-\(Int(width))", width: width, height: 1000, page)
            }
        }
    }

    private static let characterInput = JSONValue.parse(
        #"""
        {"type": "object", "required": ["name", "race", "class", "level"],
         "properties": {
          "name": {"type": "string", "title": "Character name"},
          "race": {"type": "string", "title": "Race", "enum": ["Human", "Elf", "Dwarf", "Halfling", "Tiefling"]},
          "class": {"type": "string", "title": "Class", "enum": ["Fighter", "Wizard", "Rogue", "Cleric", "Bard"]},
          "level": {"type": "integer", "title": "Level", "default": 1},
          "background": {"type": "string", "title": "Background"},
          "alignment": {"type": "string", "title": "Alignment"},
          "age": {"type": "integer", "title": "Age"},
          "height": {"type": "string", "title": "Height"},
          "eyes": {"type": "string", "title": "Eyes"},
          "hair": {"type": "string", "title": "Hair"},
          "homeland": {"type": "string", "title": "Homeland"},
          "deity": {"type": "string", "title": "Deity"},
          "traits": {"type": "string", "title": "Personality traits"},
          "ideals": {"type": "string", "title": "Ideals"},
          "bonds": {"type": "string", "title": "Bonds"},
          "flaws": {"type": "string", "title": "Flaws"},
          "art_style": {"type": "string", "title": "Portrait style"},
          "notes": {"type": "string", "title": "Anything else"}
         }}
        """#)!

    /// The side column with When It Runs, the header's collection and tags,
    /// and Versions with its store listing, at
    /// the narrowest width that still shows it beside the reading column.
    @Test func workflowPage_openSettingsStayInTheirColumn() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            let workflow = try installed.install(
                WF.template(Self.noInput(["Read pull requests", "Write the digest", "Post to Slack"]), name: "GitHub to Slack Digest"),
                bindings: InstallBindings())
            try installed.setTags(["dev", "work"], id: workflow.id)
            let event = EventManager.shared.create(
                OsaurusEvent(
                    name: "Digest \(UUID().uuidString.prefix(6))", isEnabled: false,
                    source: .schedule(ScheduleSourceConfig(frequency: .daily(hour: 9, minute: 0))),
                    action: .workflow(WorkflowEventAction(workflowID: workflow.id))))
            var published = WorkflowRegistryRecord(
                templateID: workflow.templateID, registryID: "reg-digest", slug: "github-to-slack-digest", version: 1,
                contentHash: "sha256:00", url: URL(string: "https://web.test/w/github-to-slack-digest")!,
                rawURL: URL(string: "https://registry.test/raw")!, deepLink: URL(string: "osaurus://templates-import")!,
                address: "0xabc", registry: WorkflowRegistryRecordStore.registryKey(WorkflowsRegistryAPIClient.defaultBaseURL),
                sharedAt: Date().addingTimeInterval(-86_400 * 3))
            published.registryLatestVersion = 1
            published.liveVersion = 1
            published.installCount = 214
            published.review = WorkflowsRegistryReview(
                status: .rejected, version: 1, message: "Add an example run so people can see what it posts.",
                submittedAt: Date().addingTimeInterval(-86_400 * 2), decidedAt: Date().addingTimeInterval(-86_400))
            WorkflowRegistryRecordStore.shared.set(published)
            defer {
                _ = EventManager.shared.delete(id: event.id)
                WorkflowRegistryRecordStore.shared.remove(templateID: workflow.templateID)
                SettingsHighlightCoordinator.shared.pending = nil
                Self.tearDown(nil)
                window.cleanup()
            }
            let automation = WorkflowCaller(kind: .event, eventID: event.id, eventName: event.name)
            WorkflowRunStore.shared.record(Self.run(workflow, .failed, ago: 3600, took: 60, caller: automation))
            WorkflowRunStore.shared.record(Self.run(workflow, .completed, ago: 86_400, took: 60, caller: automation))
            let page = {
                WorkflowDetailPage(
                    windowState: window, workflowID: workflow.id, onSetUp: { _ in }, onRun: { _ in },
                    onOpenRun: { _ in }, onShare: { _ in }, onSeeAllRuns: { _ in },
                    actionMenu: { _ in EmptyView() })
            }
            for width: CGFloat in [860, 1200] {
                SettingsHighlightCoordinator.shared.pending = "workflows.automate"
                try await renderLooks("29-workflow-page-when-it-runs-\(Int(width))", width: width, height: 900, page)
                SettingsHighlightCoordinator.shared.pending = "workflows.tags"
                try await renderLooks("30-workflow-page-collection-\(Int(width))", width: width, height: 900, page)
                SettingsHighlightCoordinator.shared.pending = "workflows.pageVersions"
                try await renderLooks("31-workflow-page-versions-published-\(Int(width))", width: width, height: 900, page)
            }
        }
    }

    /// A run's steps: a short run that worked with its steps open, a short
    /// run that failed partway, and a long one.
    @Test func runSteps_shortOpenFailedAndLong() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            defer { Self.tearDown(nil) }
            let short = try installed.install(
                WF.template(Self.noInput(["Read today's calendar", "Read new email", "Read the news", "Write the brief"]), name: "Daily Brief"),
                bindings: InstallBindings())
            var worked = Self.run(short, .completed, ago: 60, took: 8)
            for id in short.definition.nodes.map(\.id) {
                worked.update(id) {
                    $0.output = .object(["resumed_at": .string("2026-12-20T06:11:29Z"), "waited_seconds": .number(2)])
                }
            }
            let long = try installed.install(
                WF.template(Self.noInput((1...32).map { "Process section \($0) of the quarterly report" }), name: "Report Builder"),
                bindings: InstallBindings())
            let steps = { (run: WorkflowRun, definition: WorkflowDefinition, open: Set<String>) in
                ScrollView {
                    WorkflowRunView(run: run, definition: definition, showsOutput: false, header: .none, initiallyOpen: open)
                        .padding(24)
                }
            }
            try await renderLooks("31-run-steps-open", width: 620, height: 620) {
                steps(worked, short.definition, Set(short.definition.nodes.map(\.id)))
            }
            try await renderLooks("32-run-steps-failed", width: 620, height: 420) {
                steps(Self.run(short, .failed, ago: 60, took: 9), short.definition, [])
            }
            try await renderLooks("33-run-steps-long", width: 620, height: 1400) {
                steps(Self.run(long, .failed, ago: 60, took: 90), long.definition, [])
            }
        }
    }

    @Test func flowView_numbersTimeAndSelectedStep() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            defer { Self.tearDown(nil) }
            let workflow = try installed.install(
                WF.template(
                    Self.noInput(["Ask about the character", "Roll the stats", "Write the backstory", "Choose a class"]),
                    name: "D&D Character Forge"),
                bindings: InstallBindings())
            let ids = workflow.definition.nodes.map(\.id)
            var run = Self.run(workflow, .completed, ago: 60, took: 22)
            for id in ids {
                run.update(id) {
                    $0.output = .object(["resumed_at": .string("2026-12-20T06:11:29Z"), "waited_seconds": .number(2)])
                }
            }
            run.update(ids[3]) { $0.finishedAt = $0.startedAt?.addingTimeInterval(14.4) }
            WorkflowRunStore.shared.record(run)
            defer { WorkflowRunStore.shared.deleteRuns(ids: [run.id]) }

            try await renderLooks("60-flow-view", width: 1200, height: 560) {
                WorkflowFlowViewer(root: .run(runID: run.id, workflowID: workflow.id))
            }
            let snapshot = try #require(WorkflowFlowSnapshot.resolve(.run(runID: run.id, workflowID: workflow.id)))
            var model = WorkflowFlowCanvas.Model(
                definition: workflow.definition, rows: WorkflowFlowLayout.rows(workflow.definition), run: run,
                compact: false, selected: ids[1])
            model.numbers = WorkflowFlowStory.numbers(workflow.definition)
            model.time = WorkflowFlowStory.timeShare(run)
            try await renderLooks("61-flow-canvas-selected", width: 1500, height: 360) {
                FlowCanvasHost(model: model)
            }
            try await renderLooks("62-flow-inspector", width: WorkflowFlowInspector.width, height: 620) {
                WorkflowFlowInspector(
                    snapshot: snapshot, node: workflow.definition.nodes[3], badges: [], modelName: nil,
                    canOpenNested: false, onEdit: { _ in }, onAsk: nil, onOpenNested: {}, onSelect: { _ in },
                    onClose: {})
            }
        }
    }

    /// The canvas with the frames it reports, so its lines draw.
    private struct FlowCanvasHost: View {
        let model: WorkflowFlowCanvas.Model
        @State private var frames: [String: CGRect] = [:]

        var body: some View {
            WorkflowFlowCanvas(
                model: model, frames: $frames, expandedMaps: .constant([]), openEdge: .constant(nil),
                onSelect: { _ in }, onOpenNested: { _ in })
        }
    }

    @Test func forms_runSheetTestInputAndFollowUps() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            defer { Self.tearDown(nil) }
            var definition = Self.noInput(["Lay out both sides", "Export the PDF"])
            definition.inputSchema = Self.businessCardInput
            let workflow = try installed.install(
                Template(
                    name: "Print-Ready Business Card Maker",
                    summary: "Designs a two-sided business card and exports a print-ready PDF with bleed.",
                    payload: .workflow(definition)),
                bindings: InstallBindings())
            let prefill = Self.businessCardPrefill

            try await renderLooks("14-run-sheet", width: 640, height: 1100) {
                WorkflowRunInputSheet(
                    workflow: workflow, windowAgent: Agent.defaultId, prefill: prefill,
                    onStarted: { _ in }, onSetUp: { _ in }, onClose: {})
            }

            var headshots = Self.noInput(["Retouch", "Render looks"])
            headshots.inputSchema = JSONValue.parse(
                #"""
                {"type": "object", "x-order": ["photo", "looks", "style"], "required": ["photo", "looks"],
                 "properties": {
                   "photo": {"type": "string", "format": "file", "title": "Your photo",
                             "description": "A clear, front-facing photo of yourself (selfie works)."},
                   "looks": {"type": "integer", "title": "Number of looks", "description": "How many headshots to make."},
                   "style": {"type": "string", "title": "Style", "enum": ["Corporate", "Creative", "Casual", "Startup", "Editorial"]}
                 }}
                """#)!
            headshots.examples = [
                WorkflowExample(name: "Corporate", input: .object(["photo": .string("/Users/maya/Pictures/selfie.jpg"), "looks": .number(3)])),
                WorkflowExample(name: "Creative", input: .object(["looks": .number(4)])),
            ]
            let headshotStudio = try installed.install(
                Template(
                    name: "LinkedIn Headshot Studio",
                    summary: "Turns one selfie into a set of polished LinkedIn headshots. Pick how many looks you want and a style; "
                        + "each look gets its own lighting, background and wardrobe, retouched for a natural finish, and exported "
                        + "at LinkedIn's recommended size with a matching banner.",
                    payload: .workflow(headshots)),
                bindings: InstallBindings())
            try await renderLooks("14b-run-sheet-file", width: 640, height: 900) {
                WorkflowRunInputSheet(
                    workflow: headshotStudio, windowAgent: Agent.defaultId, prefill: [:],
                    onStarted: { _ in }, onSetUp: { _ in }, onClose: {})
            }
            try await renderLooks("14c-run-sheet-file-chosen", width: 640, height: 900) {
                WorkflowRunInputSheet(
                    workflow: headshotStudio, windowAgent: Agent.defaultId,
                    prefill: headshots.examples[0].input.objectValue,
                    onStarted: { _ in }, onSetUp: { _ in }, onClose: {})
            }

            let fields = WorkflowFormFields.fields(fromInputSchema: Self.businessCardInput)
            #expect(fields.first { $0.key == "contact" }?.type == .longText)
            try await renderLooks("15-test-input", width: 460, height: 1000) {
                ScrollView {
                    WorkflowFormView(
                        fields: fields,
                        values: .constant(WorkflowFormFields.initialValues(fields, prefill: prefill)),
                        issues: ["job_title": "Required."])
                        .padding(16)
                }
            }

            var cardMaker = Self.noInput(["Lay out both sides", "Export the PDF"])
            cardMaker.nodes.insert(
                WorkflowNode(
                    id: "write", name: "Write greeting and art direction",
                    kind: .inference(InferenceSpec(modelSlot: "writer", instructions: "Write the card copy."))),
                at: 0)
            cardMaker.nodes.insert(
                WorkflowNode(
                    id: "plan", name: "Plan the layout",
                    kind: .inference(InferenceSpec(modelSlot: "layout", instructions: "Plan both sides."))),
                at: 1)
            cardMaker.modelSlots = [
                ModelRequirement(slot: "writer", preferred: "default"),
                ModelRequirement(slot: "layout", preferred: "OsaurusAI/Not-Downloaded-27B", needsToolUse: true),
            ]
            cardMaker.examples = [WorkflowExample(name: "Maya's cards", input: .object(prefill))]
            let template = WF.template(cardMaker, name: "Print-Ready Business Card Maker")
            let report = SetupChecker.check(template, bindings: InstallBindings(), subjectId: template.id)
            try await renderLooks("17-setup-models", width: 560, height: 720) {
                WorkflowModelsStep(
                    template: template, bindings: InstallBindings(),
                    items: report.items.filter { $0.kind == .model }, onlySlots: nil,
                    setModel: { _, _ in }, onLeave: { _ in })
                    .padding(24)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
            try await renderLooks("18-setup-review", width: 560, height: 720) {
                WorkflowReviewStep(
                    subject: WorkflowSetupSubject(
                        mode: .install, template: template,
                        bindings: InstallBindings(models: ["layout": "OsaurusAI/Qwen3.8-27B-JANGH2"]),
                        name: template.name),
                    report: report, exampleToRun: .constant(nil), onRename: { _ in })
                    .padding(24)
                    .frame(maxHeight: .infinity, alignment: .top)
            }

            try await renderLooks("16-follow-ups", width: 380, height: 360) {
                FollowUpSuggestionsBar(
                    suggestions: [
                        "What are CNN's top stories right now?",
                        "Can you show me the latest CNN politics news?",
                        "What are the newest CNN sports headlines?",
                        "Can you include summaries and direct links for each story?",
                    ],
                    animate: false, onSelect: { _ in }
                )
                .padding(16)
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
    }
}
