//
//  WidgetActions.swift
//  osaurus
//
//  Carries out what a widget's buttons and rows do (`WidgetAction`). A
//  widget only ever runs its own workflow, opens only `https` links (after
//  the frame shows the host) and Osaurus pages, opens only files its run
//  produced or that sit in a folder the workflow declares, and puts a
//  message in a chat's composer without sending it.
//

import AppKit
import Foundation

/// Which files a widget may show or open.
enum WidgetFileAccess {
    /// A file `run` produced, or one inside a folder bound for the
    /// workflow. Symlinks are resolved first, so a link cannot reach out.
    static func isAllowed(_ url: URL, run: WorkflowRun?, folders: [String]) -> Bool {
        let target = url.standardizedFileURL.resolvingSymlinksInPath().path
        for artifact in run?.artifacts ?? [] {
            let produced = URL(fileURLWithPath: artifact.path).standardizedFileURL.resolvingSymlinksInPath().path
            if produced == target { return true }
            if artifact.isDirectory, target.hasPrefix(produced.hasSuffix("/") ? produced : produced + "/") { return true }
        }
        for folder in folders {
            let root = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path
            if target.hasPrefix(root.hasSuffix("/") ? root : root + "/") { return true }
        }
        return false
    }

    /// `path` as an allowed file: an absolute or `~` path as is, a relative
    /// one inside the first folder that holds it. Nil when it is not
    /// allowed or not there.
    static func locate(_ path: String, run: WorkflowRun?, folders: [String]) -> URL? {
        let expanded = (path as NSString).expandingTildeInPath
        let candidates: [URL] =
            expanded.hasPrefix("/")
            ? [URL(fileURLWithPath: expanded)]
            : folders.map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(expanded) }
        return candidates.first { url in
            FileManager.default.fileExists(atPath: url.path) && isAllowed(url, run: run, folders: folders)
        }
    }

    /// The folders a workflow's widget may show files from: those bound
    /// at setup, and the working folder of each agent its steps read with.
    @MainActor
    static func folders(of workflow: InstalledWorkflow) -> [String] {
        var folders = Array(workflow.bindings.folders.values)
        var refs: [String] = []
        func visit(_ node: WorkflowNode) {
            switch node.kind {
            case .tool(let spec): if let agent = spec.tool.agent { refs.append(agent) }
            case .map(let spec): visit(spec.body(parentID: node.id))
            default: break
            }
        }
        workflow.definition.nodes.forEach(visit)
        for ref in Set(refs) {
            guard let agent = WorkflowStepAgent.resolve(ref, in: AgentManager.shared.agents),
                let folder = WorkflowStepAgent.workingFolderURL(of: agent)
            else { continue }
            if !folders.contains(folder.path) { folders.append(folder.path) }
        }
        return folders
    }
}

/// Carries out a widget's action. The frame owns what needs a question
/// first (an `https` link) and hands everything else here.
@MainActor
enum WidgetActionPerformer {
    struct Target {
        let workflow: InstalledWorkflow
        /// The run the widget shows.
        let run: WorkflowRun?
        let windowState: ChatWindowState
    }

    static func perform(_ action: WidgetAction, _ target: Target) {
        let workflow = target.workflow
        let windowState = target.windowState
        switch action {
        case .run(let input, _):
            let agent = windowState.agentId
            if HomeWidgetRunner.run(workflow, inputs: input, windowAgent: agent) == .needsAccess {
                WorkflowAccessPrompt.runWhenReady(workflow) {
                    HomeWidgetRunner.run(workflow, inputs: input, windowAgent: agent, checkAccess: false)
                }
            }
        case .openRun:
            windowState.showWorkflowRun(workflowID: workflow.id, runID: target.run?.id, agentId: windowState.agentId)
        case .openRoute(let url):
            NSWorkspace.shared.open(url)
        case .openFile(let path):
            guard
                let url = WidgetFileAccess.locate(
                    path, run: target.run, folders: WidgetFileAccess.folders(of: workflow))
            else { return }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return }
            if isDirectory.boolValue {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                NSWorkspace.shared.open(url)
            }
        case .openURL(let url):
            NSWorkspace.shared.open(url)
        case .ask(let name, let message):
            let agents = AgentManager.shared.agents
            let agent =
                WorkflowStepAgent.resolve(name, in: agents)
                ?? agents.first { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }
            windowState.showMainSurface(.chat)
            windowState.startNewChat(with: agent?.id ?? Agent.defaultId)
            windowState.session.input = message
        }
    }
}

/// The run button on a widget: what Run does everywhere else, without
/// leaving Home. A run that starts shows in the widget; one that needs
/// input or setup does not start, and the widget asks for what is missing.
@MainActor
enum HomeWidgetRunner {
    /// `widget`: the placed widget it runs for, whose id its run carries,
    /// and whose own last input (`base`) fills what `inputs` leaves out, never
    /// another copy's.
    /// `checkAccess` false: the access card already ran.
    @discardableResult
    static func run(
        _ workflow: InstalledWorkflow, inputs: [String: JSONValue] = [:], windowAgent: UUID,
        widget: UUID? = nil, base: [String: JSONValue]? = nil, checkAccess: Bool = true
    ) -> WorkflowRunStarter.Outcome {
        guard WorkflowRunStarter.clearStaleSetup(workflow, windowAgent: windowAgent) else { return .blocked }
        if inputs.isEmpty, base == nil {
            return WorkflowRunStarter.play(
                workflow, windowAgent: windowAgent, widgetInstanceID: widget, checkAccess: checkAccess)
        }
        return start(
            workflow, inputs: inputs, windowAgent: windowAgent, widget: widget, base: base, checkAccess: checkAccess)
    }

    /// Set Up: the keys in Vault when only keys are missing, else the
    /// workflow's setup.
    static func openSetup(_ workflow: InstalledWorkflow, in windowState: ChatWindowState) {
        let report = WorkflowRunStarter.setupReport(workflow, windowAgent: windowState.agentId)
        if !workflow.needsSetup, SetupChecker.onlyKeysMissing(report) {
            WorkflowRunLauncher.openKeys(
                agentId: WorkflowRunLauncher.runAgent(for: workflow.id, windowAgent: windowState.agentId))
            return
        }
        ManagementStateManager.shared.pendingSetupSubject = .workflow(.setup(workflow))
        windowState.showWorkflowsHome()
    }

    /// Starts with `inputs` over the saved answers; the form opens when
    /// they still do not fit.
    static func start(
        _ workflow: InstalledWorkflow, inputs: [String: JSONValue], windowAgent: UUID, widget: UUID? = nil,
        base: [String: JSONValue]? = nil, checkAccess: Bool = true
    ) -> WorkflowRunStarter.Outcome {
        guard !WorkflowRunStarter.setupBlocks(workflow, windowAgent: windowAgent) else { return .blocked }
        if checkAccess, !WorkflowRunAccess.missing(workflow).isEmpty { return .needsAccess }
        let form = WorkflowRunForm(workflow: workflow, prefill: base)
        form.widgetInstanceID = widget
        form.fill(form.values.merging(inputs) { _, new in new })
        return form.start(workflow, windowAgent: windowAgent).map(WorkflowRunStarter.Outcome.started) ?? .needsInput
    }
}
