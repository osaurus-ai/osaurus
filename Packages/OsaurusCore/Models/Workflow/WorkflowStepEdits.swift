//
//  WorkflowStepEdits.swift
//  osaurus
//
//  The Edit Step form's values, apart from any view: read from a step
//  (`init(_:)`) and written back onto it (`apply(to:)`). The Mac's sheet
//  (`WorkflowNodeEditor`) binds its fields to one; the iPhone's sheet edits
//  the same values through `SyncWorkflowDrafts`, so both save the same way.
//

import Foundation

struct WorkflowStepEdits: Equatable {
    var name = ""
    var intent = ""
    var slot = ""
    var instructions = ""
    var options = ""
    var title = ""
    var message = ""
    var source = ""
    var network = ""
    var tool: ToolRef?
    var arguments = ""
    var stateTable = ""
    var stateKey = ""
    var stateValue = ""
    var stateBy = ""
    var replyText = ""
    var replyFile = ""
    var replyCaption = ""
    var media = MediaSpec()
    var agentName = ""
    var agentRef: WorkspaceAgentRef?
    var agentTask = ""
    var bypassed = false

    init() {}

    init(_ node: WorkflowNode) {
        name = node.name
        intent = node.intent ?? ""
        bypassed = node.mode == .bypass
        switch node.kind {
        case .inference(let spec):
            slot = spec.modelSlot
            instructions = spec.instructions
            if case .decide(let opts) = spec.mode { options = opts.joined(separator: ", ") }
        case .dialog(let spec):
            title = spec.title
            message = spec.message
        case .code(let spec):
            source = spec.source
            network = spec.network.joined(separator: ", ")
        case .tool(let spec):
            tool = spec.tool
            arguments = WorkflowDiff.pretty(node.input)
        case .workflow:
            arguments = WorkflowDiff.pretty(node.input)
        case .state(let spec):
            stateTable = spec.table ?? ""
            stateKey = spec.key ?? ""
            stateValue = spec.value ?? ""
            stateBy = spec.by ?? ""
        case .reply(let spec):
            replyText = spec.text
            replyFile = spec.file ?? ""
            replyCaption = spec.caption ?? ""
        case .media(let spec):
            media = spec
        case .agent(let spec):
            agentName = spec.agent
            agentRef = spec.workspace
            agentTask = spec.task
        case .http, .wait, .map, nil:
            break
        }
    }

    /// `node` with these values; throws when a JSON field (a tool's arguments, a workflow's input) doesn't parse.
    func apply(to node: WorkflowNode) throws -> WorkflowNode {
        var edited = node
        edited.name = name.trimmingCharacters(in: .whitespaces).isEmpty ? node.id : name
        edited.intent = intent.isEmpty ? node.intent : intent
        func list(_ text: String) -> [String] {
            text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        func binding(_ text: String) throws -> WorkflowBinding {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty
                ? .object([:]) : try JSONDecoder().decode(WorkflowBinding.self, from: Data(trimmed.utf8))
        }
        switch node.kind {
        case .inference(var spec):
            spec.modelSlot = slot.trimmingCharacters(in: .whitespaces)
            spec.instructions = instructions
            if case .decide = spec.mode { spec.mode = .decide(options: list(options)) }
            edited.kind = .inference(spec)
        case .dialog(var spec):
            spec.title = title
            spec.message = message
            edited.kind = .dialog(spec)
        case .code(var spec):
            spec.source = source
            spec.network = list(network)
            edited.kind = .code(spec)
        case .tool(var spec):
            if let tool { spec.tool = tool }
            edited.kind = .tool(spec)
            edited.input = try binding(arguments)
        case .workflow:
            edited.input = try binding(arguments)
        case .state(var spec):
            func blank(_ s: String) -> String? {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            spec.table = blank(stateTable)
            spec.key = blank(stateKey)
            spec.value = blank(stateValue)
            spec.by = blank(stateBy)
            edited.kind = .state(spec)
        case .reply(var spec):
            let file = replyFile.trimmingCharacters(in: .whitespacesAndNewlines)
            let caption = replyCaption.trimmingCharacters(in: .whitespacesAndNewlines)
            spec.text = replyText
            spec.file = file.isEmpty ? nil : file
            spec.caption = file.isEmpty || caption.isEmpty ? nil : caption
            edited.kind = .reply(spec)
        case .media:
            edited.kind = .media(media)
        case .agent:
            edited.kind = .agent(AgentNodeSpec(agent: agentName, workspace: agentRef, task: agentTask))
        case .http, .wait, .map, nil:
            break
        }
        if node.kind != nil { edited.mode = bypassed ? .bypass : .always }
        return edited
    }
}
