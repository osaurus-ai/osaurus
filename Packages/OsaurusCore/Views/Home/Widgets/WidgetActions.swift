//
//  WidgetActions.swift
//  osaurus
//
//  What a widget's buttons and rows may do, resolved against the data the
//  widget shows. A widget only ever runs its own workflow, opens only
//  `https` links (after the frame shows the host), opens only files its
//  run produced or that sit in a folder the workflow declares, and puts a
//  message in a chat's composer without sending it.
//

import AppKit
import Foundation

enum WidgetAction: Equatable {
    /// Run this workflow now, with these inputs when there are any.
    case run(inputs: [String: JSONValue])
    case openResult
    case openWorkflow
    /// A path as the output gives it: absolute, `~`, or inside one of the
    /// workflow's folders.
    case openFile(String)
    case openURL(URL)
    case askAgent(agent: String, message: String)
    case copy(String)

    /// The action an `action` value names, read with `resolver`; nil when
    /// it is malformed or its target is not allowed.
    static func resolve(_ value: JSONValue?, resolver: WidgetResolver) -> WidgetAction? {
        guard case .object(let o)? = value, let type = o["type"]?.stringValue else { return nil }
        switch type {
        case "run":
            var inputs: [String: JSONValue] = [:]
            for (name, field) in o["inputs"]?.objectValue ?? [:] {
                if let resolved = resolver.resolve(field), resolved != .null { inputs[name] = resolved }
            }
            return .run(inputs: inputs)
        case "open_result":
            return .openResult
        case "open_workflow":
            return .openWorkflow
        case "open_file":
            let path = resolver.text(o["file"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty, !path.contains("://") else { return nil }
            return .openFile(path)
        case "open_url":
            guard let url = httpsURL(resolver.text(o["url"])) else { return nil }
            return .openURL(url)
        case "ask_agent":
            guard let agent = o["agent"]?.stringValue, !agent.isEmpty else { return nil }
            return .askAgent(agent: agent, message: resolver.text(o["message"]))
        case "copy":
            let text = resolver.text(o["text"])
            return text.isEmpty ? nil : .copy(text)
        default:
            return nil
        }
    }

    /// `text` as an `https` link with a host, else nil.
    static func httpsURL(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
            url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty
        else { return nil }
        return url
    }

    /// The words a screen reader says for a row or button that does this.
    var accessibilityHint: String {
        switch self {
        case .run: return L("Runs the workflow")
        case .openResult: return L("Opens the result")
        case .openWorkflow: return L("Opens the workflow")
        case .openFile(let path): return L("Opens \((path as NSString).lastPathComponent)")
        case .openURL(let url): return L("Opens \(url.host ?? "") in your browser")
        case .askAgent(let agent, _): return L("Starts a message to \(agent)")
        case .copy: return L("Copies the text")
        }
    }
}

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
        case .run(let inputs):
            HomeWidgetRunner.run(workflow, inputs: inputs, in: windowState)
        case .openResult:
            windowState.showWorkflowRun(workflowID: workflow.id, runID: target.run?.id, agentId: windowState.agentId)
        case .openWorkflow:
            windowState.selectWorkflowsPage(.workflow(workflow.id))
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
        case .askAgent(let name, let message):
            let agents = AgentManager.shared.agents
            let agent =
                WorkflowStepAgent.resolve(name, in: agents)
                ?? agents.first { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }
            windowState.showMainSurface(.chat)
            windowState.startNewChat(with: agent?.id ?? Agent.defaultId)
            windowState.session.input = message
        case .copy(let text):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }
}

/// The run button on a widget: what Run does everywhere else, staying on
/// Home when the run starts so the widget shows it going.
@MainActor
enum HomeWidgetRunner {
    static func run(_ workflow: InstalledWorkflow, inputs: [String: JSONValue] = [:], in windowState: ChatWindowState) {
        if workflow.needsSetup {
            ManagementStateManager.shared.pendingSetupSubject = .workflow(.setup(workflow))
            windowState.showWorkflowsHome()
            return
        }
        if !inputs.isEmpty {
            let form = WorkflowRunForm(workflow: workflow)
            switch start(workflow, inputs: inputs, windowAgent: windowState.agentId) {
            case .started: return
            case .blocked, .needsInput:
                WorkflowRunLauncher.stagePrefill(form.values.merging(inputs) { _, new in new }, for: workflow.id)
                WorkflowRunLauncher.openTab(workflowID: workflow.id, agentId: windowState.agentId)
                return
            }
        }
        switch WorkflowRunStarter.play(workflow, windowAgent: windowState.agentId) {
        case .started: break
        case .needsInput, .blocked:
            WorkflowRunLauncher.openTab(workflowID: workflow.id, agentId: windowState.agentId)
        }
    }

    /// Starts with `inputs` over the saved answers; the form opens when
    /// they still do not fit.
    static func start(_ workflow: InstalledWorkflow, inputs: [String: JSONValue], windowAgent: UUID) -> WorkflowRunStarter.Outcome {
        guard !WorkflowRunStarter.setupReport(workflow, windowAgent: windowAgent).hasBlockers else { return .blocked }
        let form = WorkflowRunForm(workflow: workflow)
        form.fill(form.values.merging(inputs) { _, new in new })
        return form.start(workflow, windowAgent: windowAgent).map(WorkflowRunStarter.Outcome.started) ?? .needsInput
    }
}
