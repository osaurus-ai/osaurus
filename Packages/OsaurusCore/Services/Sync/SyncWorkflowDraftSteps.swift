//
//  SyncWorkflowDraftSteps.swift
//  osaurus
//
//  A draft's steps changed from the iPhone, as the Mac's preview card
//  changes them (`ArchitectPreviewPanel.stepDetail`): the Edit Step sheet
//  (`stepForm`, `editStep`), the model a step runs on (`setStepModel`),
//  and the … menu's Bypass, Delete and Test From This Step. The sheet's
//  values go through `WorkflowStepEdits`, as the Mac's sheet's do, so a
//  save from either lands the same.
//

import Foundation

extension SyncDeviceFeedContract {
    /// The Edit Step sheet for one step, as the phone draws it: the Mac's fields for its kind, in order.
    struct DraftStepForm: Codable, Equatable, Sendable {
        var stepId: String
        /// "Edit Step"'s caption: what kind of step ("Uses a model", "Asks you").
        var kind: String
        var icon: String
        var fields: [DraftStepField]
        /// The Bypass This Step switch, for a step with a kind: on or off, and what bypassing does.
        var bypassed: Bool?
        var bypassNote: String?
    }

    /// One field of the sheet. `style`: text, longText, code (monospaced), number (a number, or a `{{…}}` binding),
    /// menu (one of `options`; `value` the chosen option's id), toggle (`value` "true" or "false"), readOnly (shown,
    /// not edited), note (`label` alone, a line of help) or warning (`label` alone, a problem to fix).
    struct DraftStepField: Codable, Equatable, Sendable {
        var key: String
        var label: String
        var style: String
        var value: String?
        var placeholder: String?
        var options: [DraftStepOption]?
        /// Help under the field.
        var note: String?
        /// Changing it changes which fields there are (a media step's Makes, its model): the phone asks for the
        /// form again with its unsaved values (`workflowDraftStepForm`'s `values`).
        var reloads: Bool?
        /// A `model` field whose slot runs only on this Mac's own models: the phone offers only local ones.
        var localOnly: Bool?
    }

    struct DraftStepOption: Codable, Equatable, Sendable {
        var id: String
        var title: String
        /// The menu's section ("Built-in", "On This Mac", "Shared in …"); nil for none.
        var section: String?
    }
}

extension SyncWorkflowDrafts {
    typealias StepField = SyncDeviceFeedContract.DraftStepField

    /// The draft and its step `stepId`, when the Architect isn't changing the draft for another device: an edit
    /// then would be overwritten by its next patch, as Undo's refusal says.
    private static func step(
        sessionId: String?, draftId: String?, stepId: String?, idle: Bool = true
    ) -> Result<(WorkflowDraft, WorkflowNode), RequestFailure> {
        guard let stepId, !stepId.isEmpty else { return .failure(.badRequest("Expected stepId")) }
        switch draft(sessionId: sessionId, draftId: draftId) {
        case .success(let draft):
            if idle, isGenerating(draft) { return .failure(.draftBusy) }
            guard let node = draft.definition.node(stepId) else { return .failure(.stepNotFound) }
            return .success((draft, node))
        case .failure(let failure):
            return .failure(failure)
        }
    }

    // MARK: Edit Step

    /// The Edit Step sheet for the step, its fields filled with the step's values, or with `values`, the phone's
    /// unsaved ones, after a field that `reloads` changed. Read while the Architect works too: the phone opens the
    /// sheet then, its Save waiting.
    static func stepForm(
        sessionId: String?, draftId: String?, stepId: String?, values: [String: JSONValue]? = nil
    ) -> Result<SyncDeviceFeedContract.DraftStepForm, RequestFailure> {
        switch step(sessionId: sessionId, draftId: draftId, stepId: stepId, idle: false) {
        case .success(let (draft, node)):
            switch edits(of: node, with: values) {
            case .success(let (edits, model)):
                return .success(form(node, in: draft, edits: edits, model: model))
            case .failure(let failure):
                return .failure(failure)
            }
        case .failure(let failure):
            return .failure(failure)
        }
    }

    /// The sheet's Save: `values` by field key onto the step, as the Mac's sheet saves; the model, when changed,
    /// as its model menu sets it.
    static func editStep(
        sessionId: String?, draftId: String?, stepId: String?, values: [String: JSONValue]?
    ) -> Result<Void, RequestFailure> {
        let draft: WorkflowDraft
        let node: WorkflowNode
        switch step(sessionId: sessionId, draftId: draftId, stepId: stepId) {
        case .success(let found): (draft, node) = found
        case .failure(let failure): return .failure(failure)
        }
        let edits: WorkflowStepEdits
        let model: String??
        switch Self.edits(of: node, with: values) {
        case .success(let found): (edits, model) = found
        case .failure(let failure): return .failure(failure)
        }
        // A model the slot can't run (local only, tools, typed results), refused as this Mac's menu leaves it out.
        if let model, case .inference(let spec) = node.kind,
            let why = Self.modelRefusal(
                model, for: Self.requirement(slot: spec.modelSlot, in: draft),
                bound: draft.bindings.models[spec.modelSlot])
        {
            return .failure(.invalidInput(why))
        }
        let edited: WorkflowNode
        do {
            edited = try edits.apply(to: node)
        } catch {
            return .failure(.invalidInput(L("That isn't valid JSON. Check the brackets and quotes.")))
        }
        let store = WorkflowDraftStore.shared
        if edited != node {
            store.applyUserEdit(draft.id) { draft in
                if let i = draft.definition.nodes.firstIndex(where: { $0.id == node.id }) {
                    draft.definition.nodes[i] = edited
                }
            }
        }
        if let model, case .inference(let spec) = edited.kind {
            setModel(model, slot: spec.modelSlot, in: draft.id)
        }
        let (step, id) = (node.id, draft.id.uuidString)
        log.notice("edited step \(step, privacy: .public) of draft \(id, privacy: .public) from another device")
        // Which fields, never their values: they can hold a key or a prompt.
        ArchitectParityLog.write(
            "step-edit", [("from", "phone"), ("step", step), ("fields", (values ?? [:]).keys.sorted())])
        return .success(())
    }

    /// The step's values with the phone's `values` over them, by field key; the model apart (`model`: unchanged when
    /// nil, the workflow's choice when `.some(nil)`), as the Mac's menu sets it apart from the sheet's Save.
    private static func edits(
        of node: WorkflowNode, with values: [String: JSONValue]?
    ) -> Result<(WorkflowStepEdits, model: String??), RequestFailure> {
        var edits = WorkflowStepEdits(node)
        var model: String??
        for (key, value) in values ?? [:] {
            let text: String
            switch value {
            case .string(let string): text = string
            case .bool(let flag): text = flag ? "true" : "false"
            case .number(let number): text = Int(exactly: number).map { "\($0)" } ?? "\(number)"
            case .null: text = ""
            default: return .failure(.badRequest("Expected text for \(key)"))
            }
            if key == "model" {
                model = .some(text.isEmpty ? nil : text)
                continue
            }
            if set(key, to: text, in: &edits) { continue }
            switch setMedia(key, to: text, in: &edits.media) {
            case true?: continue
            case false?: return .failure(.invalidInput(L("Use a number, or a {{…}} value from the run.")))
            case nil: return .failure(.badRequest("Unknown field \(key)"))
            }
        }
        return .success((edits, model))
    }

    /// One field's value into `edits`, by the key `form` gave it; false for a key it never gives.
    private static func set(_ key: String, to text: String, in edits: inout WorkflowStepEdits) -> Bool {
        switch key {
        case "name": edits.name = text
        case "intent": edits.intent = text
        case "slot": edits.slot = text
        case "instructions": edits.instructions = text
        case "options": edits.options = text
        case "title": edits.title = text
        case "message": edits.message = text
        case "source": edits.source = text
        case "network": edits.network = text
        case "arguments": edits.arguments = text
        case "stateTable": edits.stateTable = text
        case "stateKey": edits.stateKey = text
        case "stateValue": edits.stateValue = text
        case "stateBy": edits.stateBy = text
        case "replyText": edits.replyText = text
        case "replyFile": edits.replyFile = text
        case "replyCaption": edits.replyCaption = text
        case "agentTask": edits.agentTask = text
        case "bypassed": edits.bypassed = text == "true"
        case "tool":
            guard let entry = WorkflowToolCatalog.entries().first(where: { $0.name == text }) else { return false }
            edits.tool = entry.ref
        case "agent":
            guard let agent = agentChoice(text) else { return false }
            edits.agentName = agent.name
            edits.agentRef = agent.ref
        default: return false
        }
        return true
    }

    // MARK: The … menu

    /// The model the step's slot runs on, as the Mac's "Runs on" menu sets it (every step sharing the slot).
    static func setStepModel(
        sessionId: String?, draftId: String?, stepId: String?, model: String?
    ) -> Result<Void, RequestFailure> {
        switch step(sessionId: sessionId, draftId: draftId, stepId: stepId) {
        case .success(let (draft, node)):
            guard case .inference(let spec) = node.kind else { return .failure(.badRequest("Not a model step")) }
            if let why = Self.modelRefusal(
                model, for: Self.requirement(slot: spec.modelSlot, in: draft),
                bound: draft.bindings.models[spec.modelSlot])
            {
                return .failure(.invalidInput(why))
            }
            setModel(model.flatMap { $0.isEmpty ? nil : $0 }, slot: spec.modelSlot, in: draft.id)
            return .success(())
        case .failure(let failure):
            return .failure(failure)
        }
    }

    /// `WorkflowStepModelMenu.pick`'s change: the binding, and a line for the Architect's next turn.
    private static func setModel(_ model: String?, slot: String, in draftID: UUID) {
        let drafts = WorkflowDraftStore.shared
        guard var bindings = drafts.draft(id: draftID)?.bindings, bindings.models[slot] != model else { return }
        bindings.models[slot] = model
        drafts.setBindings(draftID, bindings)
        drafts.notePending(
            draftID,
            model.map { "The user set model slot \"\(slot)\" to \($0)." }
                ?? "The user reset model slot \"\(slot)\" to the workflow's choice.")
    }

    /// Bypass This Step, or Run This Step.
    static func setStepBypassed(
        sessionId: String?, draftId: String?, stepId: String?, bypassed: Bool
    ) -> Result<Void, RequestFailure> {
        switch step(sessionId: sessionId, draftId: draftId, stepId: stepId) {
        case .success(let (draft, node)):
            guard node.kind != nil else { return .failure(.badRequest("This step can't be bypassed yet")) }
            WorkflowStepActions.setBypassed(bypassed, node, in: draft.id)
            return .success(())
        case .failure(let failure):
            return .failure(failure)
        }
    }

    /// Delete Step.
    static func deleteStep(sessionId: String?, draftId: String?, stepId: String?) -> Result<Void, RequestFailure> {
        switch step(sessionId: sessionId, draftId: draftId, stepId: stepId) {
        case .success(let (draft, node)):
            WorkflowStepActions.delete(node, in: draft.id)
            let (step, id) = (node.id, draft.id.uuidString)
            log.notice("deleted step \(step, privacy: .public) of draft \(id, privacy: .public) from another device")
            return .success(())
        case .failure(let failure):
            return .failure(failure)
        }
    }

    /// Test From This Step: this step and the ones after it again, the latest test's results reused before it.
    static func testFromStep(
        sessionId: String?, draftId: String?, stepId: String?
    ) -> Result<UUID, RequestFailure> {
        switch step(sessionId: sessionId, draftId: draftId, stepId: stepId) {
        case .success(let (draft, node)):
            switch WorkflowDraftTester.startFromStep(draftID: draft.id, nodeID: node.id, sessionID: draft.sessionID) {
            case .success(let runId):
                // Started from the phone: its forms and approvals go there, as Try It's do (`phoneTries`).
                notePhoneTry(runId)
                return .success(runId)
            case .failure(let refusal): return .failure(.cantTestFromStep(refusal.message))
            }
        case .failure(let failure):
            return .failure(failure)
        }
    }

    // MARK: The form

    /// The fields the Mac's sheet shows for the step's kind (`WorkflowNodeEditor.form`), in its order and words.
    @MainActor
    static func form(
        _ node: WorkflowNode, in draft: WorkflowDraft, edits: WorkflowStepEdits? = nil, model: String?? = nil
    ) -> SyncDeviceFeedContract.DraftStepForm {
        let edits = edits ?? WorkflowStepEdits(node)
        var fields: [StepField] = []
        func add(
            _ key: String, _ label: String, _ style: String, _ value: String?, placeholder: String? = nil,
            options: [SyncDeviceFeedContract.DraftStepOption]? = nil, note: String? = nil
        ) {
            fields.append(
                StepField(
                    key: key, label: label, style: style, value: value, placeholder: placeholder, options: options,
                    note: note))
        }
        func note(_ text: String) { add("", text, "note", nil) }

        add("name", L("Name"), "text", edits.name, placeholder: L("Name"))
        if node.kind == nil {
            add("intent", L("What it should do"), "text", edits.intent, placeholder: L("What this step does"))
        }
        switch node.kind {
        case .inference(let spec):
            // The model is picked on the phone from its own model list (the chat's picker): the whole list here
            // was more than an answer may carry. The workflow's choice is the placeholder, and a local-only slot
            // says so, for the phone to offer only local models (this Mac refuses any other: `modelRefusal`).
            let requirement = Self.requirement(slot: spec.modelSlot, in: draft)
            add(
                "model", L("Runs on"), "model", (model ?? draft.bindings.models[spec.modelSlot]) ?? "",
                placeholder: Self.unboundTitle(requirement),
                note: sharedModelNote(node, slot: spec.modelSlot, in: draft))
            if requirement.locality == .localOnly { fields[fields.count - 1].localOnly = true }
            add("instructions", L("Instructions"), "longText", edits.instructions, placeholder: L("Instructions"))
            if case .decide = spec.mode {
                add("options", L("Paths to pick from"), "text", edits.options, placeholder: L("Comma-separated"))
            }
            add(
                "slot", L("Slot id"), "code", edits.slot, placeholder: "main",
                note: L("Steps with the same slot id share one model."))
        case .dialog:
            add("title", L("Title"), "text", edits.title, placeholder: L("Title"))
            add("message", L("Message"), "longText", edits.message, placeholder: L("Message"))
            note(L("Edit the form's fields on your Desktop."))
        case .code(let spec):
            if spec.language == .javascript {
                add("network", L("Allowed hosts"), "code", edits.network, placeholder: "api.example.com")
            } else {
                note(L("Python runs in this workflow's sandbox, where its pip dependencies are installed."))
            }
            add("source", L("Source"), "code", edits.source)
        case .tool:
            let entries = WorkflowToolCatalog.entries()
            add(
                "tool", L("Tool"), "menu", edits.tool?.name,
                options: entries.map {
                    let section = $0.providerLabel == "builtin" ? L("Built-in") : $0.providerLabel
                    return .init(id: $0.name, title: $0.name, section: section)
                },
                note: edits.tool.flatMap { tool in entries.first { $0.name == tool.name }?.description })
            add(
                "arguments", L("Arguments"), "code", edits.arguments,
                note: L("JSON passed to the tool. Use {{input.x}} or {{nodes.<id>.output.y}} for values from earlier steps."))
        case .http(let spec):
            add("", L("Request"), "readOnly", "\(spec.method) \(spec.url)")
            note(L("Edit the method, URL, headers, body, and auth on your Desktop."))
        case .wait(let spec):
            if let seconds = spec.seconds {
                note(L("Waits \(seconds) seconds."))
            } else if let until = spec.until {
                note(L("Waits until \(until)."))
            }
            note(L("Edit the wait on your Desktop."))
        case .map(let spec):
            add("", L("For each item in"), "readOnly", spec.items)
            note(L("Runs its step once per item, \(spec.concurrency) at a time. Edit the step on your Desktop."))
        case .workflow(let spec):
            add("", L("Workflow"), "readOnly", spec.workflow)
            add(
                "arguments", L("Input"), "code", edits.arguments,
                note: L("JSON passed as that workflow's input. Use {{input.x}} or {{nodes.<id>.output.y}} for values from earlier steps."))
        case .state(let spec):
            add("", L("Action"), "readOnly", spec.action.rawValue)
            add("stateTable", L("Table"), "code", edits.stateTable, placeholder: StateSpec.defaultTable)
            if spec.action != .list && spec.action != .clear {
                add("stateKey", L("Key"), "code", edits.stateKey, placeholder: L("Key"))
            }
            if spec.action == .set { add("stateValue", L("Value"), "code", edits.stateValue) }
            if spec.action == .increment { add("stateBy", L("By"), "code", edits.stateBy, placeholder: "1") }
            note(L("Stored data stays with this workflow between runs. Table, key, and value may use {{input.x}} or {{nodes.<id>.output.y}}."))
        case .reply:
            add("replyText", L("Message"), "longText", edits.replyText, placeholder: L("Message"))
            add("replyFile", L("File"), "code", edits.replyFile, placeholder: "{{nodes.<id>.output.path}}")
            add(
                "replyCaption", L("Caption"), "text", edits.replyCaption, placeholder: L("Caption"),
                note: L("With a file only."))
        case .media:
            // The media editor's fields (`SyncWorkflowDraftMedia`), with the workflow's inputs to flag a link to one
            // it lacks.
            let properties = draft.definition.inputSchema.objectValue?["properties"]?.objectValue
            fields += mediaFields(edits.media, inputKeys: properties.map { Set($0.keys) })
        case .agent:
            let agents = agentOptions()
            let chosen = edits.agentRef.map(agentId) ?? (edits.agentName.isEmpty ? nil : "local:\(edits.agentName)")
            add("agent", L("Agent"), "menu", chosen, options: agents)
            add("agentTask", L("Task"), "longText", edits.agentTask, placeholder: L("What to ask the agent"))
        case nil:
            break
        }
        return .init(
            stepId: node.id, kind: WorkflowSummary.kind(node), icon: WorkflowFlowStyle.icon(node), fields: fields,
            bypassed: node.kind == nil ? nil : edits.bypassed,
            bypassNote: node.kind == nil
                ? nil
                : node.bypassPassesData
                    ? L("Skips the step and hands its input to the next one. Turn it off to run it again.")
                    : L("Skips the step. It has no input to hand on, so later steps get an empty value."))
    }

    /// The slot's requirement in the draft as it stands: local only, tools, a preferred model.
    @MainActor
    static func requirement(slot: String, in draft: WorkflowDraft) -> ModelRequirement {
        let template = DraftRevisionCache.template(draft)
        return template.requirements.models.first { $0.slot == slot } ?? ModelRequirement(slot: slot)
    }

    /// Why `model` can't run the slot, as this Mac's Set Up menu would leave it out; nil when it can, for the
    /// workflow's choice (nil or empty), or for the model it's already bound to.
    @MainActor
    static func modelRefusal(_ model: String?, for requirement: ModelRequirement, bound: String?) -> String? {
        guard let model, !model.isEmpty, model != bound else { return nil }
        return WorkflowModelChoices.refusal(model, for: requirement)
    }

    /// What "no model chosen" means for the slot: the workflow's own choice, else the default model.
    @MainActor
    static func unboundTitle(_ requirement: ModelRequirement) -> String {
        WorkflowModelChoices.suggested(requirement).map {
            L("Workflow's choice (\(WorkflowModelChoices.displayName($0)))")
        } ?? L("Default model")
    }

    /// The Runs On menu for a model slot, a draft's or a saved workflow's: the workflow's choice first (id ""),
    /// then the models that can run the slot, and the bound one kept when it no longer can.
    @MainActor
    static func modelOptions(
        for requirement: ModelRequirement, bound: String?
    ) -> [SyncDeviceFeedContract.DraftStepOption] {
        var options: [SyncDeviceFeedContract.DraftStepOption] = [.init(id: "", title: unboundTitle(requirement))]
        options += WorkflowModelChoices.choices(for: requirement).usable.map { .init(id: $0.id, title: $0.displayName) }
        if let bound, !options.contains(where: { $0.id == bound }) {
            options.append(.init(id: bound, title: WorkflowModelChoices.runsOn(bound)))
        }
        return options
    }

    /// "Summarize uses this model too; changing it changes both."
    private static func sharedModelNote(_ node: WorkflowNode, slot: String, in draft: WorkflowDraft) -> String? {
        let shared = draft.definition.nodes.filter { other in
            guard other.id != node.id, case .inference(let spec) = other.kind else { return false }
            return spec.modelSlot == slot
        }
        guard !shared.isEmpty else { return nil }
        return shared.count == 1
            ? L("\(shared[0].name) uses this model too; changing it changes both.")
            : L("\(WorkflowSummary.list(shared.map(\.name))) use this model too; changing it changes all of them.")
    }

    // MARK: Agents

    /// `WorkflowAgentMenu`'s choices: this Mac's agents, then each workspace's shared ones.
    @MainActor
    private static func agentOptions() -> [SyncDeviceFeedContract.DraftStepOption] {
        var options = AgentManager.shared.agents.filter { $0.id != Agent.defaultId }.map {
            SyncDeviceFeedContract.DraftStepOption(id: "local:\($0.name)", title: $0.name, section: L("On This Mac"))
        }
        for roster in WorkspaceRosterStore.shared.rosters {
            for shared in roster.agents {
                let ref = WorkspaceAgentRef(workspaceId: roster.id, agentAddress: shared.agentAddress)
                options.append(
                    .init(
                        id: agentId(ref), title: shared.displayName ?? AgentTargetResolver.displayName(for: ref),
                        section: L("Shared in \(roster.workspace.name)")))
            }
        }
        return options
    }

    private static func agentId(_ ref: WorkspaceAgentRef) -> String {
        "shared:\(ref.workspaceId)|\(ref.agentAddress)"
    }

    /// An agent option's id back to the step's agent: its name, and the workspace for a shared one.
    @MainActor
    private static func agentChoice(_ id: String) -> (name: String, ref: WorkspaceAgentRef?)? {
        if id.hasPrefix("local:") {
            let name = String(id.dropFirst("local:".count))
            return AgentManager.shared.agents.contains(where: { $0.name == name }) ? (name, nil) : nil
        }
        return agentOptions().first { $0.id == id }.flatMap { option in
            for roster in WorkspaceRosterStore.shared.rosters {
                for shared in roster.agents {
                    let ref = WorkspaceAgentRef(workspaceId: roster.id, agentAddress: shared.agentAddress)
                    if agentId(ref) == id { return (option.title, ref) }
                }
            }
            return nil
        }
    }
}
