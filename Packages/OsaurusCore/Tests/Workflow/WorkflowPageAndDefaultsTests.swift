//
//  WorkflowPageAndDefaultsTests.swift
//  osaurusTests
//
//  A workflow's page: origins saved at launch, tab pills, the agent
//  starting choice. Starting defaults: what the run form, a one-click run,
//  Shortcuts and an automation's empty fields start from.
//

import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct WorkflowPageTests {
    private func install(_ name: String = "Page") throws -> InstalledWorkflow {
        try InstalledWorkflowStore.shared.install(
            WF.template(WF.intake(), name: "\(name) \(UUID().uuidString.prefix(6))"), bindings: InstallBindings())
    }

    @Test func anOlderRecordReadsWithNoStartingDefaults() throws {
        let store = InstalledWorkflowStore.shared
        let installed = try install()
        defer { store.delete(id: installed.id) }
        var raw = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(installed)) as? [String: Any])
        raw.removeValue(forKey: "input_defaults")
        let older = try JSONDecoder().decode(
            InstalledWorkflow.self, from: JSONSerialization.data(withJSONObject: raw))
        #expect(older.inputDefaults.isEmpty)
    }

    @Test func launchStoresOnlyOriginsTheFileSettles() throws {
        let store = InstalledWorkflowStore.shared
        let own = try install("Own")
        var fromStore = try install("Store")
        defer {
            store.delete(id: own.id)
            store.delete(id: fromStore.id)
        }
        fromStore.source = .init(registryID: "listing-1")
        try store.save(fromStore)
        let updated = try #require(store.workflow(id: fromStore.id)).updatedAt

        store.migrateOrigins()
        #expect(store.workflow(id: own.id)?.origin == nil, "made by you or from a file stays inferred")
        #expect(store.origin(of: try #require(store.workflow(id: own.id))) == .mine)
        #expect(store.workflow(id: fromStore.id)?.origin == .store)
        #expect(store.workflow(id: fromStore.id)?.updatedAt == updated)
    }

    @Test func aReadyMadeWorkflowIsAStarter_notFromAFile() throws {
        let store = InstalledWorkflowStore.shared
        let builtIn = try #require(
            TemplateStore.shared.builtIn.first {
                $0.kind == .workflow && !TeamSeeder.defaultWorkflowTemplateIDs.contains($0.id)
            })
        let preexisting = store.workflow(templateID: builtIn.id)
        var installed = try preexisting ?? store.install(builtIn, bindings: InstallBindings())
        defer { if preexisting == nil { store.delete(id: installed.id) } }
        #expect(InstalledWorkflowStore.inferOrigin(installed) == .starter)

        installed.origin = .file
        try store.save(installed)
        store.migrateOrigins()
        #expect(store.workflow(id: installed.id)?.origin == .starter, "an earlier build's from a file is corrected")
    }

    @Test func tabsSayWhyTheyNeedYou() {
        let none = WorkflowDetailPage<EmptyView>.tabFlags(
            blockedAutomations: false, missingSomething: false, hasUpdate: false, reviewWantsChange: false)
        #expect(none.isEmpty)
        let all = WorkflowDetailPage<EmptyView>.tabFlags(
            blockedAutomations: true, missingSomething: true, hasUpdate: true, reviewWantsChange: true)
        #expect(all[.automations] == "Needs Setup")
        #expect(all[.steps] == "Needs Setup")
        #expect(all[.versions] == "Changes Requested")
        #expect(
            WorkflowDetailPage<EmptyView>.tabFlags(
                blockedAutomations: false, missingSomething: false, hasUpdate: true, reviewWantsChange: false
            )[.versions] == "Update")
    }

    @Test func theAgentChoiceStaysThroughTheFirstAutomation() {
        let choices = WorkflowAutomationsSection.startingChoices
        #expect(choices(0, true) == (agent: true, timeAndEvent: true))
        #expect(choices(1, true) == (agent: true, timeAndEvent: false))
        #expect(choices(2, true) == (agent: false, timeAndEvent: false))
        #expect(choices(0, false) == (agent: false, timeAndEvent: true))
        #expect(choices(1, false) == (agent: false, timeAndEvent: false))
    }

    @Test func atAGlanceLeavesOutAutomationsThatAreOff() throws {
        let store = InstalledWorkflowStore.shared
        let installed = try install()
        defer { store.delete(id: installed.id) }
        func event(_ source: EventSource, on: Bool) -> OsaurusEvent {
            var event = OsaurusEvent(
                name: "E", source: source, action: .workflow(WorkflowEventAction(workflowID: installed.id)))
            event.isEnabled = on
            return event
        }
        let daily = EventSource.schedule(ScheduleSourceConfig(frequency: .daily(hour: 9, minute: 0)))
        let weekly = EventSource.schedule(ScheduleSourceConfig(frequency: .weekly(dayOfWeek: 2, hour: 9, minute: 0)))
        let summary = { WorkflowAutomationsSection.startSummary(installed, automations: $0) }
        let nobody = summary([])

        #expect(summary([event(daily, on: false), event(weekly, on: false)]) == nobody, "off starts nothing")
        let one = summary([event(daily, on: false), event(weekly, on: true)])
        #expect(one.hasPrefix(AutomationSentence.short(event(weekly, on: true))))
        #expect(!one.contains("more"), "the off one is not counted")
    }
}

@MainActor
@Suite(.serialized)
struct WorkflowStartingDefaultsTests {
    private let schema = WF.object(
        [
            "topic": WF.string,
            "count": .object(["type": .string("integer"), "default": .number(3)]),
            "token": .object(["type": .string("string"), "format": .string("password")]),
        ],
        required: ["topic"]
    )

    @Test func emptyValuesAreNotKept_andDefaultsWinOnlyWhereAsked() {
        #expect(
            WorkflowFormFields.withDefaults(["topic": .string("")], ["topic": .string("Swift")])
                == ["topic": .string("Swift")])
        #expect(
            WorkflowFormFields.withDefaults(["topic": .string("Rust")], ["topic": .string("Swift")])
                == ["topic": .string("Rust")])
        #expect(
            WorkflowFormFields.withDefaults(["topic": .string("Rust")], ["topic": .string("Swift")], override: true)
                == ["topic": .string("Swift")])
    }

    @Test func savingKeepsWhatDiffersFromTheFieldsOwnDefault_neverASecret() {
        let fields = WorkflowFormFields.fields(fromInputSchema: schema)
        let values = WorkflowFormFields.initialValues(
            fields, prefill: ["topic": .string("Swift"), "count": .number(3), "token": .string("s3cret")])
        let kept = WorkflowFormFields.startingDefaults(values, fields: fields, schema: schema)
        #expect(kept["topic"] == .string("Swift"))
        #expect(kept["count"] == nil, "the same as the field's own default")
        if fields.contains(where: { $0.key == "token" && $0.type == .secret }) {
            #expect(kept["token"] == nil)
        }
    }

    @Test func aRequiredFieldWithADefaultNeedsNothing() {
        let definition = WorkflowDefinition(inputSchema: schema)
        #expect(WorkflowRunPresentation.needsInput(definition))
        #expect(!WorkflowRunPresentation.needsInput(definition, defaults: ["topic": .string("Swift")]))
        #expect(AutomationDefaults.missingInputs(schema: schema, mapping: [:]).map(\.key) == ["topic"])
        #expect(AutomationDefaults.missingInputs(schema: schema, mapping: [:], defaults: ["topic": .string("x")]).isEmpty)
    }

    @Test func shortcutsStartFromThemUnderWhatTheyGive() throws {
        let fromDefaults = try WorkflowLocalStart.input(
            schema: schema, text: nil, values: nil, defaults: ["topic": .string("Swift")]
        ).get()
        #expect(fromDefaults.objectValue?["topic"] == .string("Swift"))
        let given = try WorkflowLocalStart.input(
            schema: schema, text: nil, values: .object(["topic": .string("Rust")]), defaults: ["topic": .string("Swift")]
        ).get()
        #expect(given.objectValue?["topic"] == .string("Rust"))
    }

    @Test func theStoreDropsEmptyValues_andAnAutomationFillsWhatItLeavesOut() throws {
        let (installed, template) = try EventWorkflowActionTests.installCodeWorkflow()
        defer {
            InstalledWorkflowStore.shared.delete(id: installed.id)
            try? TemplateStore.shared.delete(id: template.id)
        }
        try InstalledWorkflowStore.shared.setInputDefaults(
            ["client": .string("Acme"), "note": .string(""), "gone": .null], id: installed.id)
        #expect(InstalledWorkflowStore.shared.workflow(id: installed.id)?.inputDefaults == ["client": .string("Acme")])

        let filled = WorkflowRunWorker.workflowInput(
            WorkflowEventAction(workflowID: installed.id, inputMapping: [:]), payload: .object([:]))
        guard case .success(let (_, input)) = filled else {
            Issue.record("the default must fill the required input, got \(filled)")
            return
        }
        #expect(input.objectValue?["client"] == .string("Acme"))

        let mapped = WorkflowRunWorker.workflowInput(
            WorkflowEventAction(workflowID: installed.id, inputMapping: ["client": "{{webhook.body.client}}"]),
            payload: EventWorkflowActionTests.webhookPayload(#"{"client":"Globex"}"#))
        guard case .success(let (_, mappedInput)) = mapped else {
            Issue.record("expected the mapping to validate, got \(mapped)")
            return
        }
        #expect(mappedInput.objectValue?["client"] == .string("Globex"))
    }

    @Test func theRunFormStartsFromThem() throws {
        let store = InstalledWorkflowStore.shared
        let installed = try store.install(
            WF.template(WF.intake(), name: "Defaults \(UUID().uuidString.prefix(6))"), bindings: InstallBindings())
        defer { store.delete(id: installed.id) }
        try store.setInputDefaults(["client": .string("Initech")], id: installed.id)
        let workflow = try #require(store.workflow(id: installed.id))
        #expect(!WorkflowRunPresentation.needsInput(workflow))
        let form = WorkflowRunForm(workflow: workflow)
        #expect(form.values["client"] == .string("Initech"))
    }
}
