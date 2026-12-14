//
//  WorkflowRunAccessTests.swift
//  OsaurusCoreTests
//
//  What a run needs from macOS before it starts: the missing permissions in
//  step order, which steps need each and whether they may fail, map bodies
//  and the workflows a step runs, what the person went without, and a chat
//  start that asks first instead of failing at the step.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct WorkflowRunAccessTests {
    private static let permissions: [String: [SystemPermission]] = [
        "calendar_events": [.calendar], "reminders_fetch": [.reminders], "mail_list": [.automationMail],
        "contacts_search": [.contacts],
    ]

    private static func environment(
        granted: Set<SystemPermission> = [], workflows: [InstalledWorkflow] = []
    ) -> WorkflowRunAccess.Environment {
        WorkflowRunAccess.Environment(
            toolSystemPermissions: { permissions[$0] ?? [] },
            isGranted: { granted.contains($0) },
            workflowNamed: { name in workflows.first { $0.name == name } })
    }

    private static func workflow(_ nodes: String, name: String = "Brief") throws -> InstalledWorkflow {
        let def = try JSONDecoder().decode(WorkflowDefinition.self, from: Data(#"{"nodes": [\#(nodes)]}"#.utf8))
        return InstalledWorkflow(template: WF.template(def, name: name), bindings: InstallBindings())
    }

    private static let brief = """
        {"id": "events", "name": "Read today's calendar", "kind": "tool", "tool": "calendar_events"},
        {"id": "due", "name": "Read what is due", "kind": "tool", "tool": "reminders_fetch", "on_error": "continue"},
        {"id": "mail", "name": "Read unread mail", "kind": "tool", "tool": "mail_list", "on_error": "continue"},
        {"id": "brief", "name": "Write the brief", "kind": "code", "code": {"source": "function run() { return {}; }"}}
        """

    @Test
    func needs_followTheSteps_andMarkTheOnesThatMayFail() throws {
        let needs = WorkflowRunAccess.needs(try Self.workflow(Self.brief), environment: Self.environment())
        #expect(needs.map(\.permission) == [.calendar, .reminders, .automationMail])
        #expect(needs.map(\.steps) == [["Read today's calendar"], ["Read what is due"], ["Read unread mail"]])
        #expect(needs.map(\.optional) == [false, true, true])
    }

    @Test
    func needs_leaveOutWhatIsGranted() throws {
        let needs = WorkflowRunAccess.needs(
            try Self.workflow(Self.brief), environment: Self.environment(granted: [.calendar, .automationMail]))
        #expect(needs.map(\.permission) == [.reminders])
    }

    @Test
    func aPermissionAnyStepCannotDoWithout_isRequired() throws {
        let workflow = try Self.workflow(
            """
            {"id": "a", "name": "Check the week", "kind": "tool", "tool": "calendar_events", "on_error": "continue"},
            {"id": "b", "name": "Book the room", "kind": "tool", "tool": "calendar_events"}
            """)
        let needs = WorkflowRunAccess.needs(workflow, environment: Self.environment())
        #expect(needs.count == 1)
        #expect(needs.first?.steps == ["Check the week", "Book the room"])
        #expect(needs.first?.optional == false)
    }

    @Test
    func mapBodies_andAgenticSteps_count() throws {
        let workflow = try Self.workflow(
            """
            {"id": "each", "name": "Look up each guest", "kind": "map",
             "map": {"items": "{{input.guests}}", "step": {"name": "Find", "kind": "tool", "tool": "contacts_search"}}},
            {"id": "plan", "name": "Plan", "kind": "inference",
             "inference": {"mode": "agentic", "instructions": "Plan", "tools": [{"name": "calendar_events"}]}}
            """)
        let needs = WorkflowRunAccess.needs(workflow, environment: Self.environment())
        #expect(needs.map(\.permission) == [.contacts, .calendar])
        #expect(needs.first?.steps == ["Look up each guest"])
    }

    @Test
    func aWorkflowStep_bringsWhatItsWorkflowNeeds_once() throws {
        let child = try Self.workflow(
            #"{"id": "due", "name": "Read what is due", "kind": "tool", "tool": "reminders_fetch"}"#, name: "Due Today")
        let looping = try Self.workflow(
            #"{"id": "back", "name": "Back", "kind": "workflow", "workflow": "Brief"}"#, name: "Loops Back")
        let parent = try Self.workflow(
            """
            {"id": "sub", "name": "What is due", "kind": "workflow", "workflow": "Due Today", "on_error": "continue"},
            {"id": "loop", "name": "Loop", "kind": "workflow", "workflow": "Loops Back"}
            """)
        let needs = WorkflowRunAccess.needs(
            parent, environment: Self.environment(workflows: [child, looping, parent]))
        #expect(needs.map(\.permission) == [.reminders])
        #expect(needs.first?.steps == ["What is due"])
        #expect(needs.first?.optional == true, "the parent step may fail")
    }

    @Test
    func wentWithout_isKeptPerWorkflow() throws {
        let defaults = try #require(UserDefaults(suiteName: "run-access-\(UUID().uuidString)"))
        let id = UUID()
        #expect(WorkflowRunAccess.skipped(for: id, defaults: defaults).isEmpty)
        WorkflowRunAccess.setSkipped([.reminders], for: id, defaults: defaults)
        #expect(WorkflowRunAccess.skipped(for: id, defaults: defaults) == [.reminders])
        #expect(WorkflowRunAccess.skipped(for: UUID(), defaults: defaults).isEmpty)
        WorkflowRunAccess.setSkipped([], for: id, defaults: defaults)
        #expect(WorkflowRunAccess.skipped(for: id, defaults: defaults).isEmpty)
    }

    @Test
    func theCardNamesTheAppsAndTheSteps() {
        func need(_ permission: SystemPermission) -> WorkflowRunAccess.Need {
            WorkflowRunAccess.Need(permission: permission, steps: [], optional: false)
        }
        #expect(WorkflowRunAccess.list([need(.calendar)]) == "Calendar")
        #expect(WorkflowRunAccess.list([need(.calendar), need(.reminders)]) == "Calendar and Reminders")
        #expect(
            WorkflowRunAccess.list([need(.calendar), need(.reminders), need(.contacts)])
                == "Calendar, Reminders and Contacts")
        #expect(
            WorkflowRunAccess.list([need(.calendar), need(.reminders), need(.automationMail)])
                == "Calendar, Reminders and Mail", "an Automation permission is named by its app")

        let optional = WorkflowRunAccess.Need(permission: .reminders, steps: ["Read what is due"], optional: true)
        #expect(WorkflowAccessView.caption(optional, title: "Today") == "For “Read what is due”. Today still runs without it.")
        let required = WorkflowRunAccess.Need(permission: .calendar, steps: ["Read today's calendar"], optional: false)
        #expect(WorkflowAccessView.caption(required, title: "Today") == "For “Read today's calendar”")
        #expect(WorkflowAccessView.caption(need(.calendar), title: "Today") == nil)
    }

    @Test
    func aRunCarriesWhatThePersonWentWithout_toItsSteps() throws {
        var caller = WorkflowCaller(kind: .user)
        caller.skippedPermissions = ["reminders", "not_a_permission"]
        let data = try JSONEncoder().encode(caller)
        #expect(try JSONDecoder().decode(WorkflowCaller.self, from: data).skippedPermissions == caller.skippedPermissions)
        let plain = try JSONEncoder().encode(WorkflowCaller(kind: .user))
        #expect(String(decoding: plain, as: UTF8.self).contains("skipped_permissions") == false)
        #expect(try JSONDecoder().decode(WorkflowCaller.self, from: plain).skippedPermissions.isEmpty)
    }
}

/// A chat start asks on the access card before the run, through the live
/// tool registry and permission cache, so it runs with the gate's suites.
extension SystemPermissionGateTests {
    @Test("a run from chat asks first, and Not Now refuses it by name with nothing started")
    func chatStart_asksBeforeTheRun() async throws {
        try await withCalendarWorkflow { installed, _ in
            let caller = WorkflowCaller(kind: .user)

            let asked = Asked()
            let refused = await WorkflowAccessPrompt.$presentationOverrideForTests.withValue({ needs in
                asked.add(needs.map(\.permission))
                return false
            }) {
                await WorkflowToolCall.askForAccess(workflowID: installed.id, caller: caller, tool: "workflow_today")
            }
            #expect(asked.values == [[.calendar]])
            let envelope = try #require(refused.refusal?.envelope)
            let object = try #require(JSONValue.parse(envelope)?.objectValue)
            #expect(ToolEnvelope.isError(envelope))
            #expect(object["kind"]?.stringValue == "permission_denied")
            #expect(object["permission"]?.stringValue == "calendar")
            #expect(object["permission_outcome"]?.stringValue == "not_now")
            #expect(WorkflowRunStore.shared.recentRuns().allSatisfy { $0.workflowID != installed.id })

            let allowed = await WorkflowAccessPrompt.$presentationOverrideForTests.withValue({ _ in true }) {
                await WorkflowToolCall.askForAccess(workflowID: installed.id, caller: caller, tool: "workflow_today")
            }
            #expect(allowed.asked && allowed.refusal == nil)

            var scheduled = WorkflowCaller(kind: .event)
            scheduled.background = true
            let unattended = await WorkflowAccessPrompt.$presentationOverrideForTests.withValue({ _ in
                Issue.record("an automation cannot ask")
                return false
            }) {
                await WorkflowToolCall.askForAccess(workflowID: installed.id, caller: scheduled, tool: "workflow_today")
            }
            #expect(!unattended.asked && unattended.refusal == nil)
        }
    }

    /// An installed workflow whose step needs Calendar, with Calendar off
    /// in the permission cache. `extraTool` adds a step calling a tool
    /// that is not on this Mac (a real setup blocker); `required` an input
    /// field the form asks for.
    private func withCalendarWorkflow(
        extraTool: String? = nil, required: Bool = false,
        _ body: @MainActor (InstalledWorkflow, InstalledWorkflowStore) async throws -> Void
    ) async throws {
        // Storage, then catalog. The reverse deadlocks a full `swift test`:
        // other suites take StoragePathsTestLock and then this catalog lock.
        try await ChatHistoryTestStorage.run {
            try await DynamicCatalogTestLock.shared.run {
                let store = InstalledWorkflowStore.shared
                store.reload()
                defer { store.resetForTesting() }
                let tool = "calendar_access_probe_" + UUID().uuidString
                let registry = ToolRegistry.shared
                registry.registerPluginTool(AccessProbeTool(name: tool))
                registry.setEnabled(true, for: tool)
                defer { registry.unregister(names: [tool]) }
                let service = SystemPermissionService.shared
                let before = service.cachedState(.calendar)
                service.updatePermissionState(.calendar, isGranted: false)
                defer { if let before { service.updatePermissionState(.calendar, isGranted: before) } }

                var nodes = [
                    WorkflowNode(
                        id: "events", name: "Read today's calendar", kind: .tool(ToolNodeSpec(tool: ToolRef(name: tool))))
                ]
                if let extraTool {
                    nodes.append(
                        WorkflowNode(id: "extra", name: "Extra", kind: .tool(ToolNodeSpec(tool: ToolRef(name: extraTool)))))
                }
                let def = WorkflowDefinition(
                    inputSchema: required ? WF.object(["day": WF.string], required: ["day"]) : WF.object([:]),
                    nodes: nodes)
                let installed = try store.install(WF.template(def, name: "Today Probe"), bindings: InstallBindings())
                try await body(installed, store)
            }
        }
    }

    @Test("a widget's Run asks for access before starting, and starts nothing until then")
    func widgetRun_needsAccess() async throws {
        try await withCalendarWorkflow(required: true) { workflow, _ in
            let agent = Agent.defaultId
            #expect(HomeWidgetRunner.run(workflow, windowAgent: agent) == .needsAccess)
            #expect(HomeWidgetRunner.run(workflow, inputs: ["day": .string("today")], windowAgent: agent) == .needsAccess)
            #expect(WorkflowRunStarter.play(workflow, windowAgent: agent) == .needsAccess)
            #expect(WorkflowRunStore.shared.recentRuns().allSatisfy { $0.workflowID != workflow.id })
            // Once the card ran, the form comes next.
            #expect(HomeWidgetRunner.run(workflow, windowAgent: agent, checkAccess: false) == .needsInput)
            #expect(WorkflowRunStarter.play(workflow, windowAgent: agent, checkAccess: false) == .needsInput)
        }
    }

    @Test("Run clears a needs-setup an automation left when only access is missing, and opens no wizard")
    func widgetRun_clearsAStaleNeedsSetup() async throws {
        try await withCalendarWorkflow { workflow, store in
            store.setNeedsSetup(true, id: workflow.id)
            let stale = try #require(store.workflow(id: workflow.id))
            #expect(HomeWidgetRunner.run(stale, windowAgent: Agent.defaultId) == .needsAccess)
            #expect(store.workflow(id: workflow.id)?.needsSetup == false)
            #expect(ManagementStateManager.shared.pendingSetupSubject == nil)
        }
    }

    @Test("a real setup blocker keeps needs-setup and blocks Run in place")
    func widgetRun_realBlockerStaysBlocked() async throws {
        try await withCalendarWorkflow(extraTool: "no_such_tool_" + UUID().uuidString) { workflow, store in
            store.setNeedsSetup(true, id: workflow.id)
            let blocked = try #require(store.workflow(id: workflow.id))
            #expect(HomeWidgetRunner.run(blocked, windowAgent: Agent.defaultId) == .blocked)
            #expect(store.workflow(id: workflow.id)?.needsSetup == true)
            #expect(WorkflowRunStarter.runOrSetUp(blocked, windowAgent: Agent.defaultId) == .setUp)
            #expect(ManagementStateManager.shared.pendingSetupSubject == nil)
        }
    }

    final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var _values: [[SystemPermission]] = []
        var values: [[SystemPermission]] {
            lock.lock()
            defer { lock.unlock() }
            return _values
        }
        func add(_ value: [SystemPermission]) {
            lock.lock()
            _values.append(value)
            lock.unlock()
        }
    }
}

private struct AccessProbeTool: OsaurusTool, PermissionedTool {
    let name: String
    let description = "Calendar access probe"
    let requirements: [String] = [SystemPermission.calendar.rawValue]
    let defaultPermissionPolicy: ToolPermissionPolicy = .auto
    let parameters: JSONValue? = .object(["type": .string("object"), "properties": .object([:])])
    func execute(argumentsJSON: String) async throws -> String { "ran" }
}
