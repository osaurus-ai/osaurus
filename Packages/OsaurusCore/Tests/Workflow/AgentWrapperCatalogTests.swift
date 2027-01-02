//
//  AgentWrapperCatalogTests.swift
//  OsaurusCoreTests
//
//  Agent wrappers: derived from the agents and the Orchestrator's pool on
//  every read, run through `run_workflow` as one agent step, and seen by
//  nothing that lists installed workflows.
//

import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

@testable import OsaurusCore

@Suite("Agent wrappers")
struct AgentWrapperCatalogTests {

    static func agent(_ name: String, id: UUID = UUID()) -> Agent {
        Agent(id: id, name: name, description: "\(name) does things.", systemPrompt: "")
    }

    static func config(pool: [UUID]) -> SubagentConfiguration {
        var config = SubagentConfiguration()
        config.spawnableAgentIDs = pool
        return config
    }

    // MARK: Code worker sandbox

    @Test @MainActor func theCodeWorkerHasAFixedSandboxPolicyWhereverTheSandboxRuns() throws {
        let policy = try #require(AgentManager.codeWorkerAutonomousExec(availability: .available))
        #expect(policy.enabled)
        #expect(!policy.pluginCreate)
        #expect(policy.sandboxNetworkEnabled)
        #expect(policy.sandboxAllowedDomains == nil)
        #expect(!policy.backgroundProcessEnabled)
        #expect(!policy.hostServicesEnabled)
        #expect(AgentManager.codeWorkerAutonomousExec(availability: .unavailable(reason: "no VM")) == nil)

        // An agent record claiming the worker's id can't loosen the policy.
        var claimed = Self.agent("Code", id: BuiltInWorker.code.agentId)
        claimed.autonomousExec = AutonomousExecConfig(enabled: true, pluginCreate: true, backgroundProcessEnabled: true)
        #expect(AgentManager.resolvedAutonomousExec(for: claimed, availability: .available) == policy)
    }

    @Test func theCodeWorkerRunsAsItsOwnSandboxMemberAndOtherWorkersHaveNone() async {
        await SandboxTestLock.runWithStoragePaths {
            let codeId = BuiltInWorker.code.agentId
            #expect(SandboxAgentProvisioner.linuxName(for: codeId.uuidString) == "worker-code")

            let previous = SandboxManager.State.shared.availability
            SandboxManager.State.shared.availability = .available
            defer { SandboxManager.State.shared.availability = previous }

            let expected = AgentManager.codeWorkerAutonomousExec(availability: .available)
            #expect(expected != nil)
            let bound = await ChatExecutionContext.$currentAgentId.withValue(codeId) {
                await SandboxToolRequestContext.resolve(fallbackAgentId: Agent.defaultId.uuidString)
            }
            let unbound = await SandboxToolRequestContext.resolve(fallbackAgentId: codeId.uuidString)
            for context in [bound, unbound] {
                #expect(context.agentName == "worker-code")
                #expect(context.home == OsaurusPaths.inContainerAgentHome("worker-code"))
                #expect(context.config == expected)
            }
            #expect(bound.rejection(for: .autonomous, tool: "sandbox_exec") == nil)
            #expect(bound.rejection(for: .pluginCreate, tool: "sandbox_plugin_register") != nil)
            #expect(bound.rejection(for: .backgroundProcess, tool: "sandbox_exec") != nil)

            #expect(AgentManager.shared.effectiveAutonomousExec(for: BuiltInWorker.research.agentId) == nil)
        }
    }

    // MARK: Catalog

    @Test func onlyPooledAgentsGetWrappersAndEveryWorkerDoes() {
        let pooled = Self.agent("Writer")
        let other = Self.agent("Accountant")
        let wrappers = AgentWrapperCatalog.wrappers(agents: [pooled, other], config: Self.config(pool: [pooled.id]))
        #expect(wrappers.map(\.name) == ["Writer", "Research", "Files", "Browser", "Code"])
        #expect(wrappers.first?.agentID == pooled.id)
        #expect(wrappers.dropFirst().allSatisfy { $0.worker != nil })
    }

    @Test func scoutTakesResearchsAsksOnlyWhileItCanSearch() {
        var scout = Self.agent("Scout")
        scout.sourceTemplateID = Teammate.scout.templateID
        let config = Self.config(pool: [scout.id])
        func names() -> [String] { AgentWrapperCatalog.wrappers(agents: [scout], config: config).map(\.name) }
        #expect(names() == ["Scout", "Files", "Browser", "Code"])
        scout.settings.webSearchEnabled = false
        #expect(names() == ["Scout", "Research", "Files", "Browser", "Code"])
        scout.settings.webSearchEnabled = true
        scout.toolsEnabled = false
        #expect(names().contains("Research"))
    }

    @Test func aCustomLauncherGetsItsOwnSubagentsWhileDelegationIsOn() {
        let writer = Self.agent("Writer")
        let editor = Self.agent("Editor")
        var launcher = Self.agent("Planner")
        launcher.settings.spawnableAgentIDs = [writer.id, launcher.id]
        let ref = WorkspaceAgentRef(workspaceId: "ws1", agentAddress: "0xabc")
        launcher.settings.spawnableWorkspaceAgents = [ref]
        let shared = [AgentWrapperCatalog.SharedAgent(ref: ref, name: "Scout@Team", summary: "Searches.")]
        let agents = [writer, editor, launcher]
        let orchestratorPool = Self.config(pool: [editor.id])
        func names(_ launcher: Agent?) -> [String] {
            AgentWrapperCatalog.wrappers(
                agents: agents, config: orchestratorPool, launcher: launcher, sharedAgents: shared
            ).map(\.name)
        }
        #expect(names(launcher).isEmpty, "the list is live only while delegation is on")
        launcher.settings.spawnDelegationEnabled = true
        #expect(names(launcher) == ["Writer", "Scout@Team"], "its own list, never itself, no helpers")
        #expect(names(nil) == ["Editor", "Research", "Files", "Browser", "Code"])
        #expect(names(Self.agent("Default", id: Agent.defaultId)) == names(nil))
    }

    @Test func aSharedAgentsWrapperIsBoundByAddressAndTakesFollowUps() throws {
        let ref = WorkspaceAgentRef(workspaceId: "ws1", agentAddress: "0xabababababababababababababababababababab")
        var config = SubagentConfiguration()
        config.spawnableWorkspaceAgents = [ref]
        let shared = AgentWrapperCatalog.SharedAgent(ref: ref, name: "Scout@Team", summary: "Searches.")
        let listing = AgentWrapperCatalog.listing(agents: [], config: config, sharedAgents: [shared, shared])
        let wrapper = try #require(listing.wrappers.first)
        #expect(listing.wrappers.filter { $0.workspace != nil }.count == 1)
        #expect(wrapper.name == "Scout@Team")
        #expect(wrapper.worker == nil)
        #expect(wrapper.agentID == AgentWrapperCatalog.sharedAgentID(ref))
        #expect(wrapper.id == AgentWrapperCatalog.id(forAgent: wrapper.agentID))
        #expect(
            AgentWrapperCatalog.sharedAgentID(WorkspaceAgentRef(workspaceId: "ws1", agentAddress: "0xABABABABABABABABABABABABABABABABABABABAB"))
                == wrapper.agentID, "the address's casing can't fork the id")
        let installed = wrapper.installed
        #expect(installed.bindings.agents.values.first == ref.key)
        guard case .agent(let spec)? = installed.definition.nodes.first?.kind else {
            Issue.record("expected one agent step")
            return
        }
        #expect(spec.workspace == ref)
        #expect(spec.continueSession == "{{input.continue}}")
        #expect(Self.outputKeys(installed).contains("session_id"))
        #expect(wrapper.doc.inputs.map(\.name) == ["task", "continue"])
        #expect(wrapper.doc.inputs.last?.required == false)
        let directory = AgentNodeExecutor.Directory(
            localAgents: [], sharedAgents: [(ref: ref, name: "Scout")], memberWorkspaceIDs: ["ws1"])
        guard case .target(.workspace(let resolved, _)) = AgentNodeExecutor.resolve(
            spec.requirement, binding: installed.bindings.agents[spec.requirement.id], in: directory)
        else {
            Issue.record("the binding must resolve to the shared agent")
            return
        }
        #expect(resolved == ref)
    }

    @Test func aHelperWrapperTakesOnlyATask() throws {
        let research = try #require(
            AgentWrapperCatalog.wrappers(agents: [], config: SubagentConfiguration()).first { $0.worker == .research })
        #expect(research.doc.inputs.map(\.name) == ["task"])
        guard case .agent(let spec)? = research.installed.definition.nodes.first?.kind else {
            Issue.record("expected one agent step")
            return
        }
        #expect(spec.continueSession == nil)
        #expect(Self.outputKeys(research.installed) == ["text", "needs_input"])
    }

    static func outputKeys(_ installed: InstalledWorkflow) -> Set<String> {
        guard case .object(let fields) = installed.definition.output else { return [] }
        return Set(fields.keys)
    }

    @Test func wrappersFollowEditsWithAStableID() {
        let id = UUID()
        let before = AgentWrapperCatalog.wrappers(agents: [Self.agent("Writer", id: id)], config: Self.config(pool: [id]))
        let after = AgentWrapperCatalog.wrappers(agents: [Self.agent("Editor", id: id)], config: Self.config(pool: [id]))
        let removed = AgentWrapperCatalog.wrappers(agents: [], config: Self.config(pool: [id]))
        let unpooled = AgentWrapperCatalog.wrappers(agents: [Self.agent("Editor", id: id)], config: Self.config(pool: []))
        #expect(before.first?.name == "Writer")
        #expect(after.first?.name == "Editor")
        #expect(before.first?.id == after.first?.id, "a rename keeps the wrapper's id")
        #expect(before.first?.id == AgentWrapperCatalog.id(forAgent: id))
        #expect(!removed.contains { $0.agentID == id })
        #expect(!unpooled.contains { $0.agentID == id })
    }

    @Test func theTeamKnowsWhichAgentsHaveTheirOwnFolder() {
        var builder = Self.agent("Builder")
        builder.workingFolderPath = "/Users/me/project"
        let plain = Self.agent("Writer")
        let wrappers = AgentWrapperCatalog.wrappers(
            agents: [builder, plain], config: Self.config(pool: [builder.id, plain.id]))
        let team = OrchestratorTeam(docs: wrappers.map(\.doc))
        #expect(team.ownFolderAgents == ["Builder"])
        #expect(wrappers.first { $0.name == "Builder" }?.summary == "Builder does things.")
        let line = SystemPromptTemplates.orchestratorTeam(team) ?? ""
        #expect(!line.contains("/Users/me/project"))
    }

    @Test func aCustomAgentKeepsAWorkersName() {
        let research = Self.agent("Research")
        let wrappers = AgentWrapperCatalog.wrappers(agents: [research], config: Self.config(pool: [research.id]))
        #expect(wrappers.filter { $0.name == "Research" }.map(\.agentID) == [research.id])
        #expect(!wrappers.contains { $0.worker == .research })
    }

    @Test func aCustomAgentNamedLikeAWorkerIsReportedAsShadowingIt() {
        let research = Self.agent("research")
        let listing = AgentWrapperCatalog.listing(agents: [research], config: Self.config(pool: [research.id]))
        #expect(listing.shadowed == [.init(name: "research", by: .agent, worker: .research)])
        #expect(listing.shadowed.first?.logLine.contains("custom agent \"research\" shadows the built-in Research worker") == true)
        let unshadowed = AgentWrapperCatalog.listing(agents: [], config: Self.config(pool: []))
        #expect(unshadowed.shadowed.isEmpty)
    }

    @Test func idsAreDistinctVersion5UUIDs() {
        let ids = BuiltInWorker.allCases.map { AgentWrapperCatalog.id(forAgent: $0.agentId) }
        #expect(Set(ids).count == ids.count)
        #expect(ids.allSatisfy { $0.uuidString.dropFirst(14).first == "5" })
        #expect(AgentWrapperCatalog.id(forAgent: BuiltInWorker.code.agentId) == ids[3])
    }

    /// A config document can't bind a wrapper id where an installed workflow
    /// goes; the refusal says why instead of "not installed".
    @Test @MainActor func aConfigDocumentNamingAWrapperIDIsRefused() throws {
        let workerWrapper = AgentWrapperCatalog.id(forAgent: BuiltInWorker.research.agentId)
        let refusal = try #require(AgentWrapperCatalog.configRefusal(workerWrapper.uuidString))
        #expect(refusal.contains("not an installed workflow"))
        #expect(AgentWrapperCatalog.configRefusal(UUID().uuidString) == nil)
        #expect(AgentWrapperCatalog.configRefusal("No Such Workflow") == nil)
    }

    @Test func aWrapperIsOneAgentStepBoundByID() throws {
        let writer = Self.agent("Writer")
        let wrapper = try #require(
            AgentWrapperCatalog.wrappers(agents: [writer], config: Self.config(pool: [writer.id])).first)
        let installed = wrapper.installed
        let nodes = installed.definition.nodes
        #expect(nodes.count == 1)
        guard case .agent(let spec) = nodes.first?.kind else {
            Issue.record("a wrapper runs one agent step")
            return
        }
        #expect(spec.task == "{{input.task}}")
        #expect(spec.workspaceMode == nil)
        #expect(installed.bindings.agents[spec.requirement.id] == writer.id.uuidString)
        #expect(wrapper.doc.inputs.map(\.name) == ["task", "continue"])
        #expect(wrapper.doc.kind == .wrapper)
        #expect(
            JSONSchemaValidator.validate(.object(["task": .string("Draft it")]), against: installed.definition.inputSchema)
                .isEmpty)
        // A `mode` left over from the removed input is ignored, not refused.
        #expect(
            JSONSchemaValidator.validate(
                .object(["task": .string("Build it"), "mode": .string("code")]),
                against: installed.definition.inputSchema
            ).isEmpty)
        #expect(!JSONSchemaValidator.validate(.object([:]), against: installed.definition.inputSchema).isEmpty)
    }

    @Test func helpersAreOnExceptComputer_andASwitchedOffOneIsLeftOut() {
        let names = { (config: SubagentConfiguration) in
            AgentWrapperCatalog.wrappers(agents: [], config: config).compactMap(\.worker)
        }
        var config = SubagentConfiguration()
        #expect(names(config) == [.research, .files, .browser, .code])
        let listing = AgentWrapperCatalog.listing(agents: [], config: config)
        #expect(listing.helperStatus[.computer] == .off)
        #expect(listing.helperStatus[.research] == .offered)

        config.setWorkerEnabled(true, .computer)
        config.setWorkerEnabled(false, .research)
        #expect(names(config) == [.files, .browser, .code, .computer])
        #expect(AgentWrapperCatalog.listing(agents: [], config: config).helperStatus[.research] == .off)
    }

    @Test func aTeammateCoversItsHelper_andASameNamedAgentHidesIt() {
        var builder = Self.agent("Builder")
        builder.sourceTemplateID = Teammate.builder.templateID
        let mine = Self.agent("Files")
        let listing = AgentWrapperCatalog.listing(
            agents: [builder, mine], config: Self.config(pool: [builder.id, mine.id]))
        #expect(listing.helperStatus[.code] == .covered(by: "Builder"))
        #expect(listing.helperStatus[.files] == .shadowed(by: "Files"))
        #expect(!listing.wrappers.contains { $0.worker == .code || $0.worker == .files })
    }

    @Test func helperChipsSayWhyAHelperIsOrIsNotOffered() {
        #expect(OrchestratorHelpersSection.chip(status: .offered, needsSetup: false).text == "On")
        #expect(OrchestratorHelpersSection.chip(status: .offered, needsSetup: true).text == "Needs setup")
        #expect(OrchestratorHelpersSection.chip(status: .off, needsSetup: true).text == "Off")
        #expect(OrchestratorHelpersSection.chip(status: .covered(by: "Builder"), needsSetup: false).text == "Covered by Builder")
        #expect(OrchestratorHelpersSection.chip(status: .shadowed(by: "Files"), needsSetup: false).text == "Hidden by agent Files")
        #expect(OrchestratorReviewSection.countLine(0) == "No decisions saved yet")
        #expect(OrchestratorReviewSection.countLine(1) == "1 decision saved")
        #expect(OrchestratorReviewSection.countLine(12) == "12 decisions saved")
    }

    @Test func theCodeHelperWorksInTheFolderWhenThereIsOne() {
        #expect(BuiltInWorker.code.toolNames(inFolder: true) == BuiltInWorker.codeFolderToolNames)
        #expect(BuiltInWorker.code.toolNames(inFolder: false).contains("sandbox_exec"))
        #expect(BuiltInWorker.code.persona(inFolder: true).contains("working folder"))
        #expect(BuiltInWorker.code.persona(inFolder: false).contains("isolated sandbox"))
        #expect(BuiltInWorker.files.toolNames(inFolder: true) == BuiltInWorker.files.toolNames)
        #expect(BuiltInWorker.allCases.filter(\.runsOwnTool) == [.browser, .computer])
        #expect(BuiltInWorker.computer.toolNames == [ComputerUseTool.toolName])
        #expect(!BuiltInWorker.computer.enabledByDefault)
    }

    @Test func aSwitchedOffHelperIsRefusedBeforeItRuns() async throws {
        let ran = Counter()
        var runtime = AgentNodeExecutor.Runtime.live
        runtime.workerEnabled = { $0 != .research }
        runtime.runWorker = { _, _, _ in
            await ran.bump()
            return AgentNodeExecutor.Delegated(
                sessionID: UUID(), text: "x", needsInput: false, completionTokens: 1, artifacts: [])
        }
        let spec = AgentNodeSpec(agent: "Research", task: "{{input.task}}")
        let input: JSONValue = .object(["task": .string("Solar output")])
        let context = WorkflowNodeContext(
            runID: UUID(), workflowID: UUID(), workflowName: "Research",
            node: WorkflowNode(id: AgentWrapperCatalog.nodeID, name: "Research", kind: .agent(spec)),
            input: input, bindings: BindingContext(input: input, outputs: [:]), model: nil, secretAccounts: [:],
            agentBindings: [spec.requirement.id: BuiltInWorker.research.agentId.uuidString],
            caller: WorkflowCaller(kind: .orchestrator), workspace: WF.tempDir(), attempt: 1, timeout: 60,
            wrapperAgentID: BuiltInWorker.research.agentId)
        await #expect(throws: (any Error).self) {
            try await AgentNodeExecutor.run(spec: spec, context: context, runtime: runtime)
        }
        #expect(await ran.value == 0)
    }

    @Test func theFilesHelperRefusesWithoutAFolder() async {
        let spec = AgentNodeSpec(agent: "Files", task: "{{input.task}}")
        let input: JSONValue = .object(["task": .string("Read the README")])
        let workspace = WF.tempDir()
        func context(folder: URL?) -> WorkflowNodeContext {
            WorkflowNodeContext(
                runID: UUID(), workflowID: UUID(), workflowName: "Files",
                node: WorkflowNode(id: AgentWrapperCatalog.nodeID, name: "Files", kind: .agent(spec)),
                input: input, bindings: BindingContext(input: input, outputs: [:]), model: nil, secretAccounts: [:],
                agentBindings: [:], caller: WorkflowCaller(kind: .orchestrator), workspace: workspace,
                folderRoot: folder, attempt: 1, timeout: 60, wrapperAgentID: BuiltInWorker.files.agentId)
        }
        // The runner passes the workspace itself when the caller has no folder.
        #expect(!context(folder: nil).hasWorkingFolder)
        #expect(!context(folder: workspace).hasWorkingFolder)
        #expect(context(folder: WF.tempDir()).hasWorkingFolder)
        let noFolder = context(folder: workspace)
        do {
            _ = try await BuiltInWorkerRunner.run(.files, task: "Read the README", context: noFolder)
            Issue.record("the Files helper ran with no folder")
        } catch WorkflowNodeError.toolFailed(_, let kind, let message, let retryable) {
            #expect(kind == "unavailable")
            #expect(message.contains("Add folder"))
            #expect(!retryable)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    actor Counter {
        var value = 0
        func bump() { value += 1 }
    }

    @Test func agentNodeExecutorValidatesAndForwardsStepOptions() async throws {
        let coder = Self.agent("Coder")
        final class Capture: @unchecked Sendable {
            private let lock = NSLock()
            private var _options: [AgentNodeExecutor.StepOptions] = []
            func record(_ options: AgentNodeExecutor.StepOptions) { lock.withLock { _options.append(options) } }
            var modes: [DelegationWorkspaceMode?] { lock.withLock { _options.map(\.workspaceMode) } }
            var sessions: [UUID?] { lock.withLock { _options.map(\.continueSessionID) } }
        }
        let capture = Capture()
        let runtime = AgentNodeExecutor.Runtime(
            directory: {
                AgentNodeExecutor.Directory(
                    localAgents: [.init(id: coder.id, name: coder.name, address: nil)],
                    sharedAgents: [],
                    memberWorkspaceIDs: []
                )
            },
            allowed: { _, _ in true },
            policy: { _, _ in .alwaysAllow },
            ask: { _, _ in .allowOnce },
            persistAlwaysAllow: { _, _ in },
            askOwner: { _, _ in nil },
            dispatch: { _, _, _, _ in
                AgentNodeExecutor.Delegated(
                    sessionID: UUID(), text: "fallback", needsInput: false, completionTokens: 1, artifacts: [])
            },
            dispatchStep: { _, _, _, options, _ in
                capture.record(options)
                return AgentNodeExecutor.Delegated(
                    sessionID: UUID(), text: "ok", needsInput: false, completionTokens: 1, artifacts: [])
            },
            insideDelegation: { false }
        )

        let spec = AgentNodeSpec(
            agent: "Coder", task: "{{input.task}}", workspaceMode: "{{input.mode}}", continueSession: "{{input.continue}}")

        func makeContext(input: JSONValue) -> WorkflowNodeContext {
            WorkflowNodeContext(
                runID: UUID(),
                workflowID: UUID(),
                workflowName: "Coder",
                node: WorkflowNode(id: AgentWrapperCatalog.nodeID, name: "Coder", kind: .agent(spec)),
                input: input,
                bindings: BindingContext(input: input, outputs: [:]),
                model: nil,
                secretAccounts: [:],
                agentBindings: [spec.requirement.id: coder.id.uuidString],
                caller: WorkflowCaller(kind: .orchestrator),
                workspace: WF.tempDir(),
                attempt: 1,
                timeout: 60,
                wrapperAgentID: coder.id
            )
        }

        // mode == "code" forwards .code.
        let codeOut = try await AgentNodeExecutor.run(
            spec: spec,
            context: makeContext(input: .object(["task": .string("Scaffold"), "mode": .string("code")])),
            runtime: runtime
        )
        #expect(codeOut.output.objectValue?["text"] == JSONValue.string("ok"))

        // Omitted mode forwards nil.
        let defaultOut = try await AgentNodeExecutor.run(
            spec: spec,
            context: makeContext(input: .object(["task": .string("Summarize")])),
            runtime: runtime
        )
        #expect(defaultOut.output.objectValue?["text"] == JSONValue.string("ok"))
        #expect(capture.modes == [.code, nil])
        #expect(capture.sessions == [nil, nil])

        // A `continue` session id reaches the dispatch; a blank one starts fresh.
        let session = UUID()
        _ = try await AgentNodeExecutor.run(
            spec: spec,
            context: makeContext(input: .object(["task": .string("Go on"), "continue": .string(session.uuidString)])),
            runtime: runtime)
        _ = try await AgentNodeExecutor.run(
            spec: spec, context: makeContext(input: .object(["task": .string("Go"), "continue": .string("  ")])),
            runtime: runtime)
        #expect(capture.sessions == [nil, nil, session, nil])
        do {
            _ = try await AgentNodeExecutor.run(
                spec: spec,
                context: makeContext(input: .object(["task": .string("Go on"), "continue": .string("not-a-session")])),
                runtime: runtime)
            Issue.record("expected invalid_args for a continue that is not a session id")
        } catch let error as WorkflowNodeError {
            #expect(String(describing: error).contains("invalid_args"))
        }
        #expect(capture.sessions.count == 4)

        // Invalid mode throws WorkflowNodeError containing invalid_args and the bad value.
        do {
            _ = try await AgentNodeExecutor.run(
                spec: spec,
                context: makeContext(input: .object(["task": .string("Build"), "mode": .string("bogus")])),
                runtime: runtime
            )
            Issue.record("expected invalid_args for unrecognized workspaceMode")
        } catch let error as WorkflowNodeError {
            let description = String(describing: error)
            #expect(description.contains("invalid_args"))
            #expect(description.contains("bogus"))
        }
    }

    // MARK: Workers

    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _workers: [(BuiltInWorker, String)] = []
        private var _gated = 0
        func worker(_ worker: BuiltInWorker, _ task: String) { lock.withLock { _workers.append((worker, task)) } }
        func gate() { lock.withLock { _gated += 1 } }
        var workers: [(BuiltInWorker, String)] { lock.withLock { _workers } }
        var gated: Int { lock.withLock { _gated } }
    }

    static func runtime(_ calls: Calls) -> AgentNodeExecutor.Runtime {
        AgentNodeExecutor.Runtime(
            directory: { AgentNodeExecutor.Directory(localAgents: [], sharedAgents: [], memberWorkspaceIDs: []) },
            allowed: { _, _ in
                calls.gate()
                return false
            },
            policy: { _, _ in
                calls.gate()
                return .deny
            },
            ask: { _, _ in .denied },
            persistAlwaysAllow: { _, _ in },
            askOwner: { _, _ in nil },
            dispatch: { _, _, _, _ in throw WorkflowNodeError.unsupported("not a worker") },
            insideDelegation: { false },
            runWorker: { worker, task, _ in
                calls.worker(worker, task)
                return AgentNodeExecutor.Delegated(
                    sessionID: UUID(), text: "Found it.", needsInput: false, completionTokens: 7, artifacts: [])
            })
    }

    static func context(wrapperAgentID: UUID?, task: String = "{{input.task}}") -> WorkflowNodeContext {
        WorkflowNodeContext(
            runID: UUID(), workflowID: UUID(), workflowName: "Research", node: WorkflowNode(
                id: AgentWrapperCatalog.nodeID, name: "Research", kind: .agent(AgentNodeSpec(agent: "Research", task: task))),
            input: .object([:]),
            bindings: BindingContext(input: .object(["task": .string("Find the 2025 solar output")]), outputs: [:]),
            model: nil, secretAccounts: [:], caller: WorkflowCaller(kind: .orchestrator), workspace: WF.tempDir(),
            attempt: 1, timeout: 60, wrapperAgentID: wrapperAgentID)
    }

    @Test func aWorkerStepSkipsOnlyThePoolAndSpawnPermission() async throws {
        let calls = Calls()
        let outcome = try await AgentNodeExecutor.run(
            spec: AgentNodeSpec(agent: "Research", task: "{{input.task}}"),
            context: Self.context(wrapperAgentID: BuiltInWorker.research.agentId), runtime: Self.runtime(calls))
        #expect(calls.workers.map(\.0) == [.research])
        #expect(calls.workers.first?.1 == "Find the 2025 solar output")
        #expect(calls.gated == 0, "a worker is not on a pool and has no spawn permission")
        #expect(outcome.output.objectValue?["text"] == .string("Found it."))
        #expect(outcome.outputTokens == 7)
    }

    @Test func aWorkerNameOutsideAWrapperRunIsNotAWorker() async {
        let calls = Calls()
        await #expect(throws: WorkflowNodeError.self) {
            try await AgentNodeExecutor.run(
                spec: AgentNodeSpec(agent: "Research", task: "{{input.task}}"),
                context: Self.context(wrapperAgentID: nil), runtime: Self.runtime(calls))
        }
        #expect(calls.workers.isEmpty)
    }

    @Test func aCustomAgentsWrapperStillChecksThePoolAndPermission() async {
        let calls = Calls()
        await #expect(throws: WorkflowNodeError.self) {
            try await AgentNodeExecutor.run(
                spec: AgentNodeSpec(agent: "Research", task: "{{input.task}}"),
                context: Self.context(wrapperAgentID: UUID()), runtime: Self.runtime(calls))
        }
        #expect(calls.workers.isEmpty)
    }

    @MainActor
    @Test func workerBudgetsFollowTheOrchestratorsDelegationBudgets() {
        let budgets = SpawnFanOutPolicy.effectiveBudgets(
            scope: SubagentScope(sessionId: "", toolCallId: "", agentId: Agent.defaultId))
        let target = BuiltInWorkerRunner.target(for: .files, timeout: 30)
        #expect(target.maxSteps == max(1, budgets.maxDelegateTurns))
        #expect(target.wallClockSeconds <= 30)
        #expect(target.toolNames() == BuiltInWorker.files.toolNames)
        #expect(target.agentId == BuiltInWorker.files.agentId)
        #expect(BuiltInWorker.browser.toolNames == ["browser_use"])
        #expect(Agent.isHiddenBuiltIn(BuiltInWorker.code.agentId))
    }

    @Test func aFailedWorkerEnvelopeIsAStepFailure() {
        let envelope = ToolEnvelope.failure(kind: .unavailable, message: "No sandbox.", tool: "agent", retryable: false)
        #expect(throws: ClassifiedNodeFailure.self) { try BuiltInWorkerRunner.delegated(from: envelope, worker: .code) }
        let ok = ToolEnvelope.success(tool: "agent", result: ["text": "Done.", "usage": ["completion_tokens": 3]])
        #expect((try? BuiltInWorkerRunner.delegated(from: ok, worker: .research))?.text == "Done.")
        let browser = ToolEnvelope.success(tool: "browser_use", result: ["summary": "Signed in."])
        #expect((try? BuiltInWorkerRunner.delegated(from: browser, worker: .browser))?.text == "Signed in.")
        let capped = ToolEnvelope.success(
            tool: "browser_use", result: ["summary": "Stopped after all 10 steps.", "partial": true])
        #expect(
            (try? BuiltInWorkerRunner.delegated(from: capped, worker: .browser))?.text
                == "Stopped after all 10 steps.\n\n" + BuiltInWorkerRunner.continueNote(.browser))
    }

    @MainActor
    @Test func aWorkerWithNoModelToRunOnIsRefusedBeforeARunStarts() throws {
        let worker = try #require(
            AgentWrapperCatalog.wrappers(agents: [], config: Self.config(pool: [])).first { $0.worker == .research })
        let caller = WorkflowCaller(kind: .orchestrator)
        let refused = try #require(
            WorkflowToolCall.wrapperPreflight(
                worker, caller: caller, parentModel: nil, tool: "run_workflow", agentModel: { _ in nil }))
        #expect(refused.reason == "no_model")
        #expect(ToolEnvelope.isError(refused.envelope))
        #expect(refused.envelope.contains("Choose a Model"))

        #expect(
            WorkflowToolCall.wrapperPreflight(
                worker, caller: caller, parentModel: "openai/gpt-5", tool: "run_workflow", agentModel: { _ in nil })
                == nil)
        #expect(
            WorkflowToolCall.wrapperPreflight(
                worker, caller: caller, parentModel: nil, tool: "run_workflow", agentModel: { _ in "foundation" })
                == nil)
    }

    @MainActor
    @Test func aHelperThatCannotRunForThisCallerIsRefusedBeforeARunStarts() throws {
        var config = Self.config(pool: [])
        config.setWorkerEnabled(true, .files)
        config.setWorkerEnabled(true, .computer)
        let wrappers = AgentWrapperCatalog.wrappers(agents: [], config: config)
        let files = try #require(wrappers.first { $0.worker == .files })
        let computer = try #require(wrappers.first { $0.worker == .computer })
        let chat = WorkflowCaller(kind: .orchestrator)
        @MainActor func preflight(_ wrapper: AgentWrapper, _ caller: WorkflowCaller, folder: Bool)
            -> (reason: String, envelope: String)?
        {
            WorkflowToolCall.wrapperPreflight(
                wrapper, caller: caller, parentModel: "foundation", tool: "run_workflow",
                agentModel: { _ in "foundation" }, hasFolder: { _ in folder })
        }

        let noFolder = try #require(preflight(files, chat, folder: false))
        #expect(noFolder.reason == "needs_setup")
        #expect(WorkflowToolCall.setupBlocker(inRefusal: noFolder.envelope) == "working_folder")
        #expect(noFolder.envelope.contains("Add folder"))
        #expect(preflight(files, chat, folder: true) == nil)

        var scheduled = chat
        scheduled.kind = .event
        let unattended = try #require(preflight(computer, scheduled, folder: true))
        #expect(unattended.reason == "agent_unavailable")
        #expect(unattended.envelope.contains(BuiltInWorkerRunner.computerUnattendedMessage))
        #expect(preflight(computer, chat, folder: false) == nil)
    }

    @Test func aContinueNoSessionCanPickUpIsRefusedBeforeARunStarts() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            let planner = Agent(
                name: "Planner \(UUID().uuidString.prefix(6))", description: "", systemPrompt: "")
            AgentManager.shared.add(planner)
            SetupStateStore.shared.clear(planner.id)
            let wrapper = try #require(
                AgentWrapperCatalog.wrappers(agents: [planner], config: Self.config(pool: [planner.id])).first {
                    $0.agentID == planner.id
                })
            @MainActor func preflight(
                _ resume: String?, check: (UUID, AgentDispatchTarget, String) throws -> Void = { _, _, _ in }
            ) -> (reason: String, envelope: String)? {
                var input: [String: JSONValue] = ["task": .string("Go on")]
                if let resume { input["continue"] = .string(resume) }
                return WorkflowToolCall.wrapperPreflight(
                    wrapper, caller: WorkflowCaller(kind: .orchestrator), parentModel: "foundation",
                    tool: "run_workflow", input: .object(input), agentModel: { _ in "foundation" },
                    resumeCheck: check)
            }

            #expect(preflight(nil) == nil)
            #expect(preflight("  ") == nil)
            let malformed = try #require(preflight("not-a-session"))
            #expect(malformed.reason == "invalid_input")
            #expect(JSONValue.parse(malformed.envelope)?.objectValue?["kind"]?.stringValue == "invalid_args")

            let session = UUID()
            var checked: (UUID, AgentDispatchTarget)?
            #expect(preflight(session.uuidString, check: { id, target, _ in checked = (id, target) }) == nil)
            #expect(checked?.0 == session)
            #expect(checked?.1 == .local(planner.id))

            let wrongAgent = try #require(
                preflight(session.uuidString, check: { _, _, _ in
                    throw SubagentError.invalidArgs(message: "Session belongs to a different agent.", field: "agent")
                }))
            #expect(wrongAgent.reason == "invalid_input")
            #expect(wrongAgent.envelope.contains("different agent"))
            _ = await AgentManager.shared.delete(id: planner.id)
        }
    }

    @Test func aMemoryRefusedStepPointsAtMemoryNotTheWorkflow() throws {
        let refused = ToolEnvelope.failure(
            kind: .rejected, message: "agent did not run: not enough free memory.", tool: "agent", retryable: false,
            metadata: ["admission": "stable_memory_refusal"])
        let memory = try #require(
            AgentNodeExecutor.stepError(from: refused, fallback: "x", keepRetryable: true) as? ClassifiedNodeFailure)
        #expect(memory.failure.reason == "memory_refusal")
        #expect(memory.failure.fixIn == .settings)
        #expect(memory.failure.hint == AgentNodeExecutor.memoryRefusalHint)
        #expect(!memory.failure.retryable)

        let waited = ToolEnvelope.failure(
            kind: .unavailable, message: "Local work did not drain.", tool: "agent", retryable: true,
            metadata: ["admission": "timeout"])
        let admission = try #require(
            AgentNodeExecutor.stepError(from: waited, fallback: "x", keepRetryable: true) as? ClassifiedNodeFailure)
        #expect(admission.failure.reason == "admission_timeout")
        #expect(admission.failure.fixIn == .retry)
        #expect(admission.failure.hint == AgentNodeExecutor.admissionWaitHint)
        #expect(admission.failure.retryable)
    }

    @Test func aLocalAgentStepRunsOnTheAgentsOwnModelEvenBeforeItsProviderConnects() {
        // The step's kind resolves the agent's own model with no
        // availability check, so routing waits for the provider or says why.
        #expect(
            SubagentModelResolution.pickModel(evalModel: nil, availableOverride: nil, defaultModel: "mate/ghost-stub")
                == "mate/ghost-stub")
        #expect(SubagentModelResolution.pickModel(evalModel: nil, availableOverride: nil, defaultModel: "  ") == nil)
        #expect(SubagentModelResolution.pickModel(evalModel: nil, availableOverride: nil, defaultModel: nil) == nil)
    }

    @Test func anAgentStepRunsAsAPreauthorizedDelegationOfItsTarget() {
        let id = UUID()
        let step = TextSubagentKind.WorkflowStep(launcherWorkingFolder: nil, maxElapsedSeconds: 60)
        let local = AgentNodeExecutor.delegationKind(for: .local(id, name: "Planner"), task: "Plan it", step: step)
        #expect(local.isDelegatedAgentTarget)
        #expect(local.feedTitle == "Delegated to Planner")
        let ref = WorkspaceAgentRef(workspaceId: "ws", agentAddress: "0xabc")
        let shared = AgentNodeExecutor.delegationKind(for: .workspace(ref, name: "Scout"), task: "Look", step: step)
        #expect(shared.workspaceTargetRef == ref)
        #expect(shared.permissionKindId == SubagentPermissionDefaults.workspaceSpawnKindId)
    }

    @Test func aContinuedStepReattachesToTheAgentsEarlierSession() {
        let session = UUID()
        let step = TextSubagentKind.WorkflowStep(launcherWorkingFolder: nil, maxElapsedSeconds: 60)
        let resumed = AgentNodeExecutor.delegationKind(
            for: .local(UUID(), name: "Planner"), task: "Go on",
            options: .init(continueSessionID: session), step: step)
        #expect(resumed.continueSessionId == session)
        let fresh = AgentNodeExecutor.delegationKind(for: .local(UUID(), name: "Planner"), task: "Go", step: step)
        #expect(fresh.continueSessionId == nil)
    }

    @Test func aFailedAgentStepKeepsTheRunsRetryableVerdict() throws {
        let retryable = ToolEnvelope.failure(kind: .unavailable, message: "Busy", tool: "agent", retryable: true)
        let kept = AgentNodeExecutor.stepError(from: retryable, fallback: "x", keepRetryable: true)
        let failure = try #require(kept as? ClassifiedNodeFailure)
        #expect(failure.failure.kind == "unavailable")
        #expect(failure.message.contains("Busy"))
        #expect(failure.failure.retryable)
        #expect(WorkflowNodeError.isRetryable(kept))
        let helper = AgentNodeExecutor.stepError(from: retryable, fallback: "x")
        #expect(!WorkflowNodeError.isRetryable(helper))
    }

    @Test func aStepTheUserStoppedEndsAsAStopNotAFailure() throws {
        let stopped = ToolEnvelope.failure(
            kind: .userDenied, message: "Stopped by the user.", tool: "agent",
            metadata: [SubagentFailureReason.envelopeKey: "user_stopped"])
        #expect(AgentNodeExecutor.stepError(from: stopped, fallback: "x") is WorkflowStepStopped)
        let legacy = ToolEnvelope.failure(
            kind: .userDenied, message: "Run stopped by the user.", tool: "agent",
            metadata: ["cancelled": true])
        #expect(AgentNodeExecutor.stepError(from: legacy, fallback: "x") is WorkflowStepStopped)
        let declined = ToolEnvelope.failure(
            kind: .userDenied, message: "Declined.", tool: "agent",
            metadata: [SubagentFailureReason.envelopeKey: "approval_declined"])
        let failure = try #require(
            AgentNodeExecutor.stepError(from: declined, fallback: "x", model: "foundation") as? ClassifiedNodeFailure)
        #expect(failure.failure.reason == "approval_declined")
        #expect(failure.model == "foundation")
    }

    @MainActor
    @Test func aCustomAgentThatIsGoneIsRefusedBeforeARunStarts() throws {
        let ghost = Self.agent("Ghostwriter")
        let wrapper = try #require(
            AgentWrapperCatalog.wrappers(agents: [ghost], config: Self.config(pool: [ghost.id])).first {
                $0.agentID == ghost.id
            })
        let refused = try #require(
            WorkflowToolCall.wrapperPreflight(
                wrapper, caller: WorkflowCaller(kind: .orchestrator), parentModel: "foundation", tool: "run_workflow",
                agentModel: { _ in "foundation" }))
        #expect(refused.reason == "agent_unavailable")
    }

    @Test func anAgentOnAHarnessIsRefusedBeforeARunStarts() async throws {
        // Holds the storage lock: adding an agent touches the shared pool
        // other suites snapshot.
        try await SandboxTestLock.runWithStoragePaths {
            let harnessed = Agent(
                name: "Harnessed \(UUID().uuidString.prefix(6))", description: "", systemPrompt: "",
                runtime: .harness(UUID()))
            AgentManager.shared.add(harnessed)
            SetupStateStore.shared.clear(harnessed.id)
            let wrapper = try #require(
                AgentWrapperCatalog.wrappers(agents: [harnessed], config: Self.config(pool: [harnessed.id])).first {
                    $0.agentID == harnessed.id
                })
            let refused = try #require(
                WorkflowToolCall.wrapperPreflight(
                    wrapper, caller: WorkflowCaller(kind: .orchestrator), parentModel: "foundation",
                    tool: "run_workflow", agentModel: { _ in "foundation" }))
            #expect(refused.reason == "harness_unsupported")
            #expect(ToolEnvelope.isError(refused.envelope))
            _ = await AgentManager.shared.delete(id: harnessed.id)
        }
    }

    /// A fresh install's teammate is pinned to the model still downloading:
    /// the hand-off runs on the stand-in instead of being refused, and a
    /// real blocker still refuses it.
    @Test func aTeammateWhoseModelIsDownloadingIsNotRefused() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            let teammate = Agent(
                name: "Planner \(UUID().uuidString.prefix(6))", description: "", systemPrompt: "",
                defaultModel: "mlx-community/Gemma-4-4bit")
            AgentManager.shared.add(teammate)
            SetupStateStore.shared.markNeedsSetup(teammate.id)
            let wrapper = try #require(
                AgentWrapperCatalog.wrappers(agents: [teammate], config: Self.config(pool: [teammate.id])).first {
                    $0.agentID == teammate.id
                })
            @MainActor func preflight(_ item: SetupItem) -> (reason: String, envelope: String)? {
                WorkflowToolCall.wrapperPreflight(
                    wrapper, caller: WorkflowCaller(kind: .orchestrator), parentModel: "foundation",
                    tool: "run_workflow", agentModel: { _ in "mlx-community/Gemma-4-4bit" },
                    setupCheck: { SetupReport(subjectId: $0.id, items: [item]) })
            }
            let downloading = SetupItem(
                kind: .model, severity: .advisory, title: "Model", detail: "Still downloading.",
                value: "mlx-community/Gemma-4-4bit", isModelDownloading: true)
            #expect(preflight(downloading) == nil)
            #expect(SetupStateStore.shared.needsSetup(teammate.id), "the check runs again once the download lands")
            let locked = SetupItem(
                kind: .model, severity: .blocking, title: "Model", detail: "Still downloading.",
                value: "mlx-community/Gemma-4-4bit")
            let refused = try #require(preflight(locked))
            #expect(refused.reason == "needs_setup")
            #expect(WorkflowToolCall.setupBlocker(inRefusal: refused.envelope) == "model")
            SetupStateStore.shared.clear(teammate.id)
            _ = await AgentManager.shared.delete(id: teammate.id)
        }
    }

    @MainActor
    @Test func aSharedAgentNeedsNoLocalModel() throws {
        let ref = WorkspaceAgentRef(workspaceId: "ws1", agentAddress: "0x" + String(repeating: "cd", count: 20))
        var config = SubagentConfiguration()
        config.spawnableWorkspaceAgents = [ref]
        let wrapper = try #require(
            AgentWrapperCatalog.wrappers(
                agents: [], config: config,
                sharedAgents: [.init(ref: ref, name: "Scout@Team")]
            ).first { $0.workspace == ref })
        // Not on a loaded roster here, so the step's own resolution refuses
        // it; the refusal is "gone", never "no model".
        let refused = WorkflowToolCall.wrapperPreflight(
            wrapper, caller: WorkflowCaller(kind: .orchestrator), parentModel: nil, tool: "run_workflow",
            agentModel: { _ in nil })
        #expect(refused?.reason != "no_model")
    }

    // MARK: Runs

    @MainActor
    @Test func aWrapperRunRecordsItsAgentAndIsNeitherResumedNorRetried() throws {
        var run = WorkflowRun(
            workflowID: UUID(), workflowName: "Research", templateID: UUID(), templateVersion: 1,
            caller: WorkflowCaller(kind: .orchestrator), input: .object([:]), nodeIDs: ["agent"])
        run.wrapperAgentID = BuiltInWorker.research.agentId
        let decoded = try JSONDecoder().decode(WorkflowRun.self, from: try JSONEncoder().encode(run))
        #expect(decoded.wrapperAgentID == BuiltInWorker.research.agentId)
        #expect(decoded.isDerived)
        #expect(WorkflowRunService.reasonNotToResume(decoded) != nil)
        run.status = .failed
        #expect(WorkflowRunService.reasonNotToRetry(run) != nil)
    }
}

/// These run the live catalog against `AgentManager.shared`, so they use
/// the Browser worker: no teammate supersedes it, and a team another suite
/// creates meanwhile cannot hide it.
@Suite("Agent wrapper visibility", .serialized)
@MainActor
struct AgentWrapperVisibilityTests {

    /// Open Run on a hand-off goes to the agent's chat, and has nowhere to
    /// go when it failed before the agent started.
    @Test func handoffRunOpensTheAgentsChat_orNothing() {
        let wrapperID = AgentWrapperCatalog.id(forAgent: BuiltInWorker.browser.agentId)
        #expect(AgentWrapperCatalog.isWrapperID(wrapperID))
        var run = WorkflowRun(
            workflowID: wrapperID, workflowName: "Browser", templateID: wrapperID, templateVersion: 1,
            caller: WorkflowCaller(kind: .orchestrator), input: .object([:]), nodeIDs: [AgentWrapperCatalog.nodeID])
        #expect(WorkflowRunLauncher.handoffSessionID(run) == nil)
        let session = UUID()
        run.update(AgentWrapperCatalog.nodeID) {
            $0.output = .object(["text": .string("Done."), "session_id": .string(session.uuidString)])
        }
        #expect(WorkflowRunLauncher.handoffSessionID(run) == session)
        #expect(WorkflowRunLauncher.canOpen(runID: UUID()), "a run not loaded yet keeps its link")
    }

    @Test func wrappersAreRunnableButListedNowhereElse() async throws {
        let wrappers = AgentWrapperCatalog.live()
        #expect(wrappers.contains { $0.worker == .browser })
        let ids = Set(wrappers.map(\.id))
        let names = Set(wrappers.map(\.name))

        #expect(Set(RoutableWorkflowCatalog.names()).isSuperset(of: names))
        #expect(!InstalledWorkflowStore.shared.workflows.contains { ids.contains($0.id) })
        #expect(
            !SettingsEntitySearch.liveCandidates().contains { $0.kind == .workflow && ids.contains(UUID(uuidString: $0.key) ?? UUID()) })
        #expect(!WorkflowRunsTool.workflowsSummary().contains { names.contains($0["name"] as? String ?? "") })

        let status = try await StatusTool().execute(argumentsJSON: "{}")
        let payload = try #require(ToolEnvelope.successPayload(status) as? [String: Any])
        let runnable = try #require(payload["runnable_workflows"] as? [[String: Any]])
        #expect(runnable.contains { $0["name"] as? String == "Browser" })
    }

    /// Every surface that lists workflows or agents, by name: none of them
    /// shows a wrapper's id, or a worker as an agent or a workflow.
    @Test func noListingSurfaceShowsAWrapper() async throws {
        ConfigurationDomainBootstrap.registerBuiltIns()
        let wrappers = AgentWrapperCatalog.live()
        try #require(wrappers.contains { $0.worker == .browser })
        let wrapperIDs = wrappers.map { $0.id.uuidString.lowercased() }
        let workerIDs = BuiltInWorker.allCases.map { $0.agentId.uuidString.lowercased() }
        let workerNames = Set(BuiltInWorker.allCases.map(\.displayName))
        func leaks(_ text: String) -> String? {
            let lower = text.lowercased()
            return (wrapperIDs + workerIDs).first { lower.contains($0) }
        }

        // osaurus_config `workflows` and `export`.
        let config = try await ChatExecutionContext.$currentAgentId.withValue(Agent.configuratorId) {
            (
                workflows: try await OsaurusConfigTool().execute(argumentsJSON: #"{"action":"workflows"}"#),
                export: try await OsaurusConfigTool().execute(argumentsJSON: #"{"action":"export"}"#)
            )
        }
        #expect(ToolEnvelope.isSuccess(config.workflows), "\(config.workflows)")
        let rows = (ToolEnvelope.successPayload(config.workflows) as? [String: Any])?["workflows"] as? [[String: Any]] ?? []
        #expect(!rows.contains { workerNames.contains($0["name"] as? String ?? "") })
        #expect(leaks(config.workflows) == nil)
        #expect(ToolEnvelope.isSuccess(config.export), "\(config.export)")
        #expect(leaks(config.export) == nil)

        // osaurus_inspect `list` and `describe`.
        let inspect = try await ChatExecutionContext.$currentAgentId.withValue(Agent.configuratorId) {
            (
                list: try await OsaurusInspectTool().execute(argumentsJSON: #"{"action":"list","scope":"agents"}"#),
                automations: try await OsaurusInspectTool().execute(
                    argumentsJSON: #"{"action":"list","scope":"automations"}"#),
                describe: try await OsaurusInspectTool().execute(
                    argumentsJSON: #"{"action":"describe","scope":"agents","id":"Research"}"#)
            )
        }
        #expect(ToolEnvelope.isSuccess(inspect.list), "\(inspect.list)")
        #expect(leaks(inspect.list) == nil)
        #expect(leaks(inspect.automations) == nil)
        #expect(ToolEnvelope.isError(inspect.describe), "describe resolved a worker: \(inspect.describe)")

        // workflow_discover: the library and the agents an `agent` step can ask.
        let discover = try await ChatExecutionContext.$currentAgentId.withValue(Agent.architectId) {
            try await WorkflowDiscoverTool().execute(argumentsJSON: #"{"action":"templates"}"#)
        }
        #expect(ToolEnvelope.isSuccess(discover), "\(discover)")
        #expect(leaks(discover) == nil)
        let library = WorkflowDiscoverTool.templates(query: "", limit: 25)
        #expect(!library.contains { workerNames.contains($0["name"] as? String ?? "") })

        // Event and channel pickers read these two stores.
        #expect(!AgentManager.shared.agents.contains { Agent.isHiddenBuiltIn($0.id) })
        #expect(!InstalledWorkflowStore.shared.workflows.contains { wrapperIDs.contains($0.id.uuidString.lowercased()) })
        #expect(!HostedWorkflowLinkStore.shared.links.contains { wrapperIDs.contains($0.id.uuidString.lowercased()) })

        // HTTP: `GET /agents` and `GET /mcp/tools`.
        let server = try await startWrapperVisibilityServer()
        defer { Task { await server.shutdown() } }
        for path in ["/agents", "/mcp/tools"] {
            var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)\(path)")!)
            request.presentOsaurusAppToken()
            let (data, response) = try await URLSession.shared.data(for: request)
            let body = String(decoding: data, as: UTF8.self)
            #expect((response as? HTTPURLResponse)?.statusCode == 200, "\(path): \(body)")
            #expect(leaks(body) == nil, "\(path) listed a wrapper")
            for name in workerNames {
                #expect(!body.contains(#""name":"\#(name)""#), "\(path) listed \(name)")
            }
        }
    }

    private func statusPayload() async throws -> [String: Any] {
        let status = try await StatusTool().execute(argumentsJSON: "{}")
        return try #require(ToolEnvelope.successPayload(status) as? [String: Any])
    }

    @Test func aWorkflowNamedLikeAWorkerShadowsItAndStatusSaysSo() async throws {
        let definition = WorkflowDefinition(
            inputSchema: WF.object(["task": WF.string]), outputSchema: WF.object([:]),
            nodes: [WF.code("echo", input: .object([:]), output: WF.object([:]))], edges: [])
        let template = try TemplateStore.shared.save(WF.template(definition, name: "Browser"))
        let installed = try InstalledWorkflowStore.shared.install(template, bindings: InstallBindings())
        defer {
            InstalledWorkflowStore.shared.delete(id: installed.id)
            try? TemplateStore.shared.delete(id: template.id)
        }
        try InstalledWorkflowStore.shared.setOrchestratorVisible(true, id: installed.id)

        let listing = RoutableWorkflowCatalog.listing()
        #expect(listing.shadowed.contains(.init(name: "Browser", by: .workflow, worker: .browser)))
        #expect(listing.docs.filter { $0.name == "Browser" }.map(\.kind) == [.installed])
        let shadowed = try #require(try await statusPayload()["shadowed_workers"] as? [[String: Any]])
        #expect(shadowed.contains { $0["name"] as? String == "Browser" && $0["shadowed_by"] as? String == "workflow" })
    }

    @Test func aCustomAgentShadowingAWorkerShowsInStatus() async throws {
        let code = Agent(id: UUID(), name: "Code", description: "Mine.", systemPrompt: "")
        var config = SubagentConfiguration()
        config.spawnableAgentIDs = [code.id]
        let saved = RoutableWorkflowCatalog.wrapperListing
        RoutableWorkflowCatalog.wrapperListing = { AgentWrapperCatalog.listing(agents: [code], config: config) }
        defer { RoutableWorkflowCatalog.wrapperListing = saved }

        let shadowed = try #require(try await statusPayload()["shadowed_workers"] as? [[String: Any]])
        #expect(
            shadowed.contains {
                $0["name"] as? String == "Code" && $0["shadowed_by"] as? String == "agent" && $0["worker"] as? String == "Code"
            })
    }

    @Test func runWorkflowRunsAWorkersWrapper() async throws {
        let seen = SeenContext()
        try await WorkflowExecutorOverride.with({
            ClosureExecutor { context, _ in
                await seen.record(context.wrapperAgentID)
                return WorkflowNodeOutcome(
                    output: .object(["text": .string("Three sources."), "agent": .string("Browser"), "needs_input": .bool(false)]))
            }
        }) {
            let result = try await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
                try await ChatExecutionContext.$currentModelName.withValue("foundation") {
                    try await RunWorkflowTool().execute(
                        argumentsJSON: #"{"workflow":"Browser","input":{"task":"Find sources on solar output"}}"#)
                }
            }
            #expect(ToolEnvelope.isSuccess(result), "\(result)")
            #expect(await seen.ids == [BuiltInWorker.browser.agentId])
            let runID = try #require(WorkflowToolCall.runID(inResult: result))
            let run = try #require(WorkflowRunStore.shared.run(id: runID))
            #expect(run.wrapperAgentID == BuiltInWorker.browser.agentId)
            #expect(run.output?.objectValue?["text"] == .string("Three sources."))
            #expect(!WorkflowRunStore.shared.recentRuns().contains { $0.id == runID })

            let missing = try await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
                try await RunWorkflowTool().execute(argumentsJSON: #"{"workflow":"Browser","input":{}}"#)
            }
            #expect(ToolEnvelope.isError(missing))
        }
    }

    /// A custom agent's `run_workflow` reaches only its own agents: a listed
    /// agent runs as one step, a name off its list (or a helper) is refused
    /// with the names it can use, and a delegated session cannot hand off.
    @Test func aCustomAgentsRunWorkflowRunsOnlyItsOwnAgents() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            let target = Agent(
                name: "Writer \(UUID().uuidString.prefix(6))", description: "Writes.", systemPrompt: "",
                defaultModel: "foundation")
            var launcher = Agent(
                name: "Lead \(UUID().uuidString.prefix(6))", description: "Leads.", systemPrompt: "",
                defaultModel: "foundation")
            launcher.settings.spawnDelegationEnabled = true
            launcher.settings.spawnableAgentIDs = [target.id]
            AgentManager.shared.add(target)
            AgentManager.shared.add(launcher)
            SetupStateStore.shared.clear(target.id)
            let launcherID = launcher.id
            let targetID = target.id
            let targetName = target.name

            func call(_ json: String, source: SessionSource = .chat) async throws -> String {
                try await ChatExecutionContext.$currentSessionSource.withValue(source) {
                    try await ChatExecutionContext.$currentAgentId.withValue(launcherID) {
                        try await ChatExecutionContext.$currentModelName.withValue("foundation") {
                            try await RunWorkflowTool().execute(argumentsJSON: json)
                        }
                    }
                }
            }

            let seen = SeenContext()
            try await WorkflowExecutorOverride.with({
                ClosureExecutor { context, _ in
                    await seen.record(context.wrapperAgentID)
                    return WorkflowNodeOutcome(
                        output: .object([
                            "text": .string("Drafted."), "agent": .string(targetName), "needs_input": .bool(false),
                            "session_id": .string(UUID().uuidString), "model": .string("test/writer-model"),
                        ]))
                }
            }) {
                let ran = try await call(#"{"workflow":"\#(targetName)","input":{"task":"Draft the intro"}}"#)
                #expect(ToolEnvelope.isSuccess(ran), "\(ran)")
                let output = (ToolEnvelope.resultPayload(ran) as? [String: Any])?["output"] as? [String: Any]
                #expect(output?["model"] as? String == "test/writer-model")
                #expect(await seen.ids == [targetID])

                let unknown = try await call(#"{"workflow":"Somebody","input":{"task":"x"}}"#)
                #expect(EnvelopeAssertions.failureKind(unknown) == "invalid_args")
                #expect(unknown.contains(targetName))

                let helper = try await call(#"{"workflow":"Browser","input":{"task":"x"}}"#)
                #expect(EnvelopeAssertions.failureKind(helper) == "invalid_args")

                let nested = try await call(
                    #"{"workflow":"\#(targetName)","input":{"task":"x"}}"#, source: .delegation)
                #expect(EnvelopeAssertions.failureKind(nested) == "unavailable")
                #expect(await seen.ids == [targetID])
            }
            _ = await AgentManager.shared.delete(id: targetID)
            _ = await AgentManager.shared.delete(id: launcherID)
        }
    }

    /// Confirm Before Delegating: a declined card runs nothing, an edit runs
    /// the helper the user picked with their task, and a chat no window
    /// shows runs the call as proposed.
    @Test func reviewedRunWorkflowFollowsTheUsersAnswer() async throws {
        let lease = await acquireSubagentStoreSandbox("delegation-review-run")
        defer { lease.release() }
        var config = SubagentConfiguration()
        config.reviewDelegations = true
        config.saveDelegationDecisions = false
        SubagentConfigurationStore.save(config)

        let seen = SeenContext()
        let tasks = ReviewRequests()
        func reviewer(_ answer: DelegationReview.Answer) -> DelegationReview.Reviewer {
            DelegationReview.Reviewer(present: { await tasks.record($0); return answer }, history: { [] })
        }
        func call(_ answer: DelegationReview.Answer) async throws -> String {
            try await DelegationReview.$reviewer.withValue(reviewer(answer)) {
                try await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
                    try await ChatExecutionContext.$currentModelName.withValue("foundation") {
                        try await RunWorkflowTool().execute(
                            argumentsJSON: #"{"workflow":"Browser","input":{"task":"Find sources on solar output"}}"#)
                    }
                }
            }
        }
        try await WorkflowExecutorOverride.with({
            ClosureExecutor { context, _ in
                await seen.record(context.wrapperAgentID)
                return WorkflowNodeOutcome(
                    output: .object(["text": .string("Done."), "agent": .string("x"), "needs_input": .bool(false)]))
            }
        }) {
            let declined = try await call(.decided(.declined))
            #expect(EnvelopeAssertions.failureKind(declined) == "user_denied")
            #expect(await seen.ids.isEmpty)
            let request = try #require(await tasks.requests.first)
            #expect(request.proposal == .task("Find sources on solar output", for: "Browser"))
            #expect(request.proposedKind == .helper)
            #expect(request.roster.contains { $0.name == "Research" && $0.kind == .helper })

            let edited = try await call(.decided(.edited(.task("Solar output in Spain", for: "Research"))))
            #expect(ToolEnvelope.isSuccess(edited), "\(edited)")
            #expect(await seen.ids == [BuiltInWorker.research.agentId])
            let payload = try #require(JSONSerialization.jsonObject(with: Data(edited.utf8)) as? [String: Any])
            #expect((payload["user_edit"] as? String)?.contains("Research ran instead of Browser") == true)
            let runID = try #require(WorkflowToolCall.runID(inResult: edited))
            let run = try #require(WorkflowRunStore.shared.run(id: runID))
            #expect(run.input.objectValue?["task"] == .string("Solar output in Spain"))

            let unattended = try await call(.noWindow)
            #expect(ToolEnvelope.isSuccess(unattended), "\(unattended)")
            #expect(await seen.ids == [BuiltInWorker.research.agentId, BuiltInWorker.browser.agentId])

            let abandoned = try await call(.abandoned)
            #expect(EnvelopeAssertions.failureKind(abandoned) == "user_denied")
            #expect(await seen.ids.count == 2)
        }
    }

    actor ReviewRequests {
        var requests: [DelegationReview.Request] = []
        func record(_ request: DelegationReview.Request) { requests.append(request) }
    }

    @Test func aSingleStepToolAskShowsAStepFeedInChat() async throws {
        let latch = Latch()
        try await WorkflowExecutorOverride.with({
            ClosureExecutor { _, _ in
                await latch.wait()
                return WorkflowNodeOutcome(
                    output: .object(["text": .string("Done."), "agent": .string("Browser"), "needs_input": .bool(false)]))
            }
        }) {
            let toolCallID = "call-step-feed-\(UUID().uuidString)"
            let call = Task {
                try await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
                    try await ChatExecutionContext.$currentModelName.withValue("foundation") {
                        try await ChatExecutionContext.$currentToolCallId.withValue(toolCallID) {
                            try await RunWorkflowTool().execute(
                                argumentsJSON: #"{"workflow":"Browser","input":{"task":"Open the solar output page"}}"#)
                        }
                    }
                }
            }

            var feed: SubagentFeed?
            var stepShown = false
            for _ in 0 ..< 500 where !stepShown {
                feed = SubagentFeedRegistry.shared.feed(for: toolCallID)
                stepShown = feed.map { $0.currentEvents().count >= 2 } ?? false
                if !stepShown { try await Task.sleep(for: .milliseconds(10)) }
            }
            let live = try #require(feed, "the run_workflow tool card has a live feed")
            #expect(live.kindId == WorkflowCallFeed.kindId)
            #expect(live.title == "Browser")
            #expect(stepShown, "a row for the running step, after the run's own: \(live.currentEvents().map(\.title))")

            await latch.release()
            let result = try await call.value
            #expect(ToolEnvelope.isSuccess(result), "\(result)")
            #expect(live.currentStatus() == .finished(success: true, summary: "Finished 1 step"))
        }
    }

    @Test func codeHelperShowsLiveStatusIsolatesChatsAndSettlesCleanly() async throws {
        let parentSessionId = UUID().uuidString
        let otherSessionId = UUID().uuidString
        let previousTaskStore = WorkflowTaskRecorder.store
        let taskStore = TaskStore(database: nil)
        WorkflowTaskRecorder.store = taskStore
        defer { WorkflowTaskRecorder.store = previousTaskStore }

        func runCode(
            toolCallID: String,
            sessionID: String,
            executor: @escaping @Sendable (WorkflowNodeContext, WorkflowAwaitingUserHandler) async throws -> WorkflowNodeOutcome
        ) async throws -> (Task<String, Error>, SubagentFeed, UUID) {
            let factory: @Sendable () -> WorkflowNodeExecuting = { ClosureExecutor(executor) }
            let call = Task {
                try await WorkflowExecutorOverride.with(factory) {
                    try await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
                        try await ChatExecutionContext.$currentModelName.withValue("foundation") {
                            try await ChatExecutionContext.$currentSessionId.withValue(sessionID) {
                                try await ChatExecutionContext.$currentToolCallId.withValue(toolCallID) {
                                    try await RunWorkflowTool().execute(
                                        argumentsJSON: #"{"workflow":"Code","input":{"task":"Write hello world"}}"#)
                                }
                            }
                        }
                    }
                }
            }
            var feed: SubagentFeed?
            var runID: UUID?
            for _ in 0 ..< 500 {
                feed = SubagentFeedRegistry.shared.feed(for: toolCallID)
                runID = WorkflowRunService.shared.liveRunID(forToolCall: toolCallID)
                let ready = (feed?.currentEvents().count ?? 0) >= 2
                    && runID != nil
                    && WorkflowRunService.shared.runningStepTimeout(sessionID: sessionID) != nil
                if ready { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let live = try #require(feed, "Code tool card has a live feed")
            let id = try #require(runID, "Code wrapper run is tracked live")
            return (call, live, id)
        }

        // 1) Success path: live chat card + Tasks + session isolation + inner progress + stall ceiling.
        let okLatch = Gate()
        let okToolCallID = "call-code-ok-\(UUID().uuidString)"
        let (okCall, okFeed, okRunID) = try await runCode(toolCallID: okToolCallID, sessionID: parentSessionId) { context, _ in
            context.onProgress?(WorkflowNodeProgress(fraction: nil, detail: "Starting the sandbox"))
            let innerID = WorkflowCallFeed.agentFeedID(
                runID: context.runID, nodeID: context.node.id, attempt: context.attempt)
            let inner = SubagentFeed(
                toolCallId: innerID, kindId: SubagentCapabilityRegistry.worker(.code).id, title: "Code",
                agentId: Agent.defaultId, parentSessionId: context.caller.sessionID)
            SubagentFeedRegistry.shared.register(inner)
            defer { SubagentFeedRegistry.shared.removeNow(toolCallId: innerID) }
            inner.emitPhase("working")
            inner.emitProgress("generating", step: 42, detail: "42 tokens")
            await okLatch.wait()
            inner.emit(SubagentActivityEvent(step: 1, kind: .outcome, title: "sandbox_exec", success: true))
            return WorkflowNodeOutcome(
                output: .object(["text": .string("Done."), "agent": .string("Code"), "needs_input": .bool(false)]))
        }
        defer { SubagentFeedRegistry.shared.removeNow(toolCallId: okToolCallID) }

        #expect(okFeed.kindId == WorkflowCallFeed.kindId)
        #expect(okFeed.title == "Code")
        #expect(okFeed.parentSessionId == parentSessionId)
        var sawInner = false
        for _ in 0 ..< 500 where !sawInner {
            let events = okFeed.currentEvents()
            sawInner = events.contains { $0.detail == "Starting the sandbox" }
                && events.contains { $0.title == "working" }
                && events.contains { $0.title == "generating" && $0.detail == "42 tokens" }
            if !sawInner { try await Task.sleep(for: .milliseconds(5)) }
        }
        #expect(sawInner, "events: \(okFeed.currentEvents().map { "\($0.kind):\($0.title):\($0.detail ?? "")" })")

        let runningTask = try #require(taskStore.task(id: okRunID))
        #expect(runningTask.state == .running)
        #expect(runningTask.title == "Code")
        #expect(runningTask.sessionId == UUID(uuidString: parentSessionId))
        #expect(WorkflowRunService.shared.runningStepTimeout(sessionID: otherSessionId) == nil)
        #expect(RunProgressLoadingPhase.current(agentId: Agent.defaultId, sessionId: otherSessionId) == .none)
        #expect(
            RunProgressLoadingPhase.current(agentId: Agent.defaultId, sessionId: parentSessionId)
                == .workflowRun(stepTimeout: WorkflowNode.defaultCompositeTimeout))
        // With a 300s step timeout, a quiet same-session run stays active at 120s and stalls at 420s.
        let fiveMinuteStep = RunProgressLoadingPhase.workflowRun(stepTimeout: 300)
        #expect(
            RunProgressEvaluator.state(
                idle: 120, previous: .active, isSustainedStreamBurst: false, clearsLatch: false,
                loadingPhase: fiveMinuteStep) == .active)
        #expect(
            RunProgressEvaluator.state(
                idle: 420, previous: .active, isSustainedStreamBurst: false, clearsLatch: false,
                loadingPhase: fiveMinuteStep) == .stalled)

        await okLatch.open()
        let okResult = try await okCall.value
        #expect(ToolEnvelope.isSuccess(okResult), "\(okResult)")
        #expect(okFeed.currentStatus() == .finished(success: true, summary: "Finished 1 step"))
        #expect(okFeed.currentEvents().contains { $0.title == "sandbox_exec" && $0.success == true })
        #expect(taskStore.task(id: okRunID)?.state == .succeeded)
        #expect(WorkflowRunService.shared.runningStepTimeout(sessionID: parentSessionId) == nil)

        // 2) Failure path: settles feed and task as failed.
        let failLatch = Gate()
        let failToolCallID = "call-code-fail-\(UUID().uuidString)"
        let (failCall, failFeed, failRunID) = try await runCode(toolCallID: failToolCallID, sessionID: parentSessionId) { _, _ in
            await failLatch.wait()
            throw WorkflowNodeError.toolFailed(
                tool: "agent", kind: "execution_error", message: "sandbox crashed", retryable: false)
        }
        defer { SubagentFeedRegistry.shared.removeNow(toolCallId: failToolCallID) }
        await failLatch.open()
        let failResult = try await failCall.value
        #expect(ToolEnvelope.isError(failResult), "\(failResult)")
        guard case .finished(false, let failSummary) = failFeed.currentStatus() else {
            Issue.record("expected failed status, got \(failFeed.currentStatus())")
            return
        }
        #expect(failSummary.contains("sandbox crashed"))
        #expect(taskStore.task(id: failRunID)?.state == .failed)
        #expect(WorkflowRunService.shared.runningStepTimeout(sessionID: parentSessionId) == nil)

        // 3) Cancel path: cancelling the caller cancels the run, feed, and task.
        let cancelLatch = Gate()
        let cancelToolCallID = "call-code-cancel-\(UUID().uuidString)"
        let (cancelCall, cancelFeed, cancelRunID) = try await runCode(
            toolCallID: cancelToolCallID, sessionID: parentSessionId
        ) { _, _ in
            await cancelLatch.wait()
            return WorkflowNodeOutcome(
                output: .object(["text": .string("Late."), "agent": .string("Code"), "needs_input": .bool(false)]))
        }
        defer { SubagentFeedRegistry.shared.removeNow(toolCallId: cancelToolCallID) }
        cancelCall.cancel()
        let cancelResult = try await cancelCall.value
        await cancelLatch.open()
        await WorkflowRunService.shared.drainForTesting()
        #expect(ToolEnvelope.isError(cancelResult), "\(cancelResult)")
        guard case .finished(false, _) = cancelFeed.currentStatus() else {
            Issue.record("expected cancelled terminal status, got \(cancelFeed.currentStatus())")
            return
        }
        #expect(taskStore.task(id: cancelRunID)?.state == .cancelled)
        #expect(WorkflowRunService.shared.runningStepTimeout(sessionID: parentSessionId) == nil)
    }

    @Test func codeHelperApprovalWaitKeepsChatCardLiveInsteadOfParking() async throws {
        let firstApprovalGate = Gate()
        let secondApprovalGate = Gate()
        let finishGate = Gate()
        let parentSessionId = UUID().uuidString
        let toolCallID = "call-code-approval-\(UUID().uuidString)"
        let previousTaskStore = WorkflowTaskRecorder.store
        let taskStore = TaskStore(database: nil)
        WorkflowTaskRecorder.store = taskStore
        defer {
            WorkflowTaskRecorder.store = previousTaskStore
            SubagentFeedRegistry.shared.removeNow(toolCallId: toolCallID)
        }

        let factory: @Sendable () -> WorkflowNodeExecuting = {
            ClosureExecutor { context, awaiting in
                context.onProgress?(WorkflowNodeProgress(fraction: nil, detail: "Starting the sandbox"))
                await awaiting(true)
                await firstApprovalGate.wait()
                await awaiting(false)
                await awaiting(true)
                await secondApprovalGate.wait()
                await awaiting(false)
                await finishGate.wait()
                return WorkflowNodeOutcome(
                    output: .object(["text": .string("Done."), "agent": .string("Code"), "needs_input": .bool(false)]))
            }
        }
        let call = Task {
            try await WorkflowExecutorOverride.with(factory) {
                try await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
                    try await ChatExecutionContext.$currentModelName.withValue("foundation") {
                        try await ChatExecutionContext.$currentSessionId.withValue(parentSessionId) {
                            try await ChatExecutionContext.$currentToolCallId.withValue(toolCallID) {
                                try await RunWorkflowTool().execute(
                                    argumentsJSON: #"{"workflow":"Code","input":{"task":"Run a shell command"}}"#)
                            }
                        }
                    }
                }
            }
        }

        var waiting = false
        for _ in 0 ..< 500 where !waiting {
            waiting = WorkflowRunService.shared.isAwaitingPerson(sessionID: parentSessionId)
            if !waiting { try await Task.sleep(for: .milliseconds(5)) }
        }
        let live = try #require(SubagentFeedRegistry.shared.feed(for: toolCallID))
        #expect(waiting)
        #expect(RunProgressLoadingPhase.current(agentId: Agent.defaultId, sessionId: parentSessionId) == .workflowAwaitingPerson)
        #expect(live.currentStatus() == .running, "approval must not close the Code helper card")
        var sawApprovalLabel = false
        for _ in 0 ..< 500 where !sawApprovalLabel {
            sawApprovalLabel = live.currentEvents().contains {
                $0.title == "Waiting for approval" || $0.detail == "Waiting for approval"
            }
            if !sawApprovalLabel { try await Task.sleep(for: .milliseconds(5)) }
        }
        #expect(sawApprovalLabel, "events: \(live.currentEvents().map { "\($0.kind):\($0.title):\($0.detail ?? "")" })")
        #expect(!live.currentEvents().contains { $0.title.contains("fill in a form") })

        // Resume after first approval and pause again for a second approval:
        // stale "Starting the sandbox" progress must not be re-emitted.
        await firstApprovalGate.open()
        var sawSecondWait = false
        for _ in 0 ..< 500 where !sawSecondWait {
            let approvalPhases = live.currentEvents().filter { $0.title == "Waiting for approval" }.count
            sawSecondWait = approvalPhases >= 2 && WorkflowRunService.shared.isAwaitingPerson(sessionID: parentSessionId)
            if !sawSecondWait { try await Task.sleep(for: .milliseconds(5)) }
        }
        #expect(sawSecondWait)
        let sandboxStarts = live.currentEvents().filter { $0.detail == "Starting the sandbox" }
        #expect(sandboxStarts.count <= 1, "stale sandbox progress re-emitted on resume: \(live.currentEvents())")

        await secondApprovalGate.open()
        await finishGate.open()
        let result = try await call.value
        #expect(ToolEnvelope.isSuccess(result), "\(result)")
        #expect(!result.contains("awaiting_user"), "wrapper must wait inline instead of parking: \(result)")
        #expect(live.currentStatus() == .finished(success: true, summary: "Finished 1 step"))
        let runID = try #require(WorkflowToolCall.runID(inResult: result))
        #expect(taskStore.task(id: runID)?.state == .succeeded)
        let finalSandboxStarts = live.currentEvents().filter { $0.detail == "Starting the sandbox" }
        #expect(finalSandboxStarts.count <= 1, "stale sandbox progress re-emitted after second resume: \(live.currentEvents())")
    }

    actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func open() {
            guard !isOpen else { return }
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    actor SeenContext {
        var ids: [UUID?] = []
        func record(_ id: UUID?) { ids.append(id) }
    }

    actor Latch {
        private var open = false
        func release() { open = true }
        func wait() async {
            while !open { try? await Task.sleep(for: .milliseconds(5)) }
        }
    }
}

// MARK: - Server harness (loopback, no access keys)

private struct WrapperVisibilityServer {
    let group: MultiThreadedEventLoopGroup
    let channel: Channel
    let lease: HTTPServerTestLease
    let host: String
    let port: Int

    func shutdown() async {
        _ = try? await channel.close()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            group.shutdownGracefully { _ in cont.resume() }
        }
        await lease.release()
    }
}

private func startWrapperVisibilityServer() async throws -> WrapperVisibilityServer {
    let config = ServerConfiguration.default
    let lease = await HTTPServerTestLock.shared.acquire()
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    do {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(
                        HTTPHandler(
                            configuration: config, apiKeyValidator: .empty, eventLoop: channel.eventLoop,
                            trustLoopback: true))
                }
            }
        let ch = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        return WrapperVisibilityServer(
            group: group, channel: ch, lease: lease, host: "127.0.0.1", port: ch.localAddress?.port ?? 0)
    } catch {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            group.shutdownGracefully { _ in cont.resume() }
        }
        await lease.release()
        throw error
    }
}
