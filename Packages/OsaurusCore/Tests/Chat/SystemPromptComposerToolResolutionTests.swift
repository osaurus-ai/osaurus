//
//  SystemPromptComposerToolResolutionTests.swift
//  osaurusTests
//
//  Verifies the contract of `SystemPromptComposer.resolveTools` across the
//  matrix of (toolMode: auto|manual) x (executionMode: none|sandbox) x
//  (manualNames empty|set). These tests pin down the user-facing spec:
//   - Auto mode = always-loaded built-ins (the fixed hot set) plus tools
//     loaded mid-session via `capabilities_load` (`additionalToolNames`).
//     Under Design C there is no per-turn preflight injection.
//   - Manual mode (pragmatic) = always-loaded built-ins + sandbox/folder
//     runtime when active + user-picked names.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SystemPromptComposerToolResolutionTests {

    // MARK: - Helpers

    /// These schema tests supply explicit request-local model availability;
    /// they never install or load a model to exercise metadata composition.
    private func runnableTargets(_ agents: [Agent]) -> SpawnTargetAvailabilitySnapshot {
        SpawnTargetAvailabilitySnapshot(agentTargets: agents.map { agent in
            .init(descriptor: .init(id: agent.id, name: agent.name, description: agent.description,
                modelId: agent.defaultModel, isLocal: true, providerName: nil), state: .runnable)
        })
    }

    private func withSandboxAgent(
        autonomous: Bool,
        backgroundProcesses: Bool = false,
        manualToolNames: [String]? = nil,
        body: @MainActor @Sendable (UUID) async -> Void
    ) async {
        await SandboxTestLock.runWithStoragePaths {
            let manager = AgentManager.shared
            let agent: Agent
            if let names = manualToolNames {
                agent = Agent(
                    name: "ToolResolutionTestAgent-\(UUID().uuidString.prefix(6))",
                    agentAddress: "test-tool-resolution-\(UUID().uuidString)",
                    autonomousExec: autonomous
                        ? AutonomousExecConfig(
                            enabled: true,
                            backgroundProcessEnabled: backgroundProcesses
                        )
                        : nil,
                    toolSelectionMode: .manual,
                    manualToolNames: names
                )
            } else {
                agent = Agent(
                    name: "ToolResolutionTestAgent-\(UUID().uuidString.prefix(6))",
                    agentAddress: "test-tool-resolution-\(UUID().uuidString)",
                    autonomousExec: autonomous
                        ? AutonomousExecConfig(
                            enabled: true,
                            backgroundProcessEnabled: backgroundProcesses
                        )
                        : nil
                )
            }
            manager.add(agent)
            await body(agent.id)
            _ = await manager.delete(id: agent.id)
        }
    }

    private func withRegisteredSandboxBuiltins(
        backgroundProcesses: Bool = false,
        pluginCreate: Bool = true,
        _ body: @MainActor @Sendable () -> Void
    ) {
        BuiltinSandboxTools.register(
            agentId: "tool-resolution-test",
            agentName: "tool-resolution-test",
            config: AutonomousExecConfig(
                enabled: true,
                pluginCreate: pluginCreate,
                backgroundProcessEnabled: backgroundProcesses
            )
        )
        body()
        ToolRegistry.shared.unregisterAllSandboxTools()
    }

    private func withRegisteredFolderTools(
        projectType: ProjectType = .swift,
        hasOfficeDocuments: Bool = false,
        _ body: @MainActor @Sendable (FolderContext) -> Void
    ) {
        let folder = FolderContext(
            rootPath: URL(fileURLWithPath: "/tmp/osaurus-tool-resolution-\(UUID().uuidString)"),
            projectType: projectType,
            tree: "./\nREADME.md\nSources/App.swift",
            manifest: nil,
            gitStatus: nil,
            isGitRepo: false,
            hasOfficeDocuments: hasOfficeDocuments
        )
        FolderToolManager.shared.ensureFolderToolsRegistered()
        body(folder)
    }

    private func capabilityManifestFixtureTool() -> SandboxPluginTool {
        let plugin = SandboxPlugin(
            name: "Capability Manifest Fixture \(UUID().uuidString.prefix(6))",
            description: "Manifest composition fixture plugin"
        )
        return SandboxPluginTool(
            spec: SandboxToolSpec(
                id: "probe",
                description: "Return a deterministic acknowledgement for manifest tests.",
                parameters: [:],
                run: "echo manifest-fixture"
            ),
            plugin: plugin
        )
    }

    /// Minimal snapshot for the gate tests that exercise `resolveTools`
    /// directly (no `AgentManager` round-trip). A fresh random `agentId`
    /// keeps it off the Default-agent allowlist path so the only thing
    /// under test is the per-capability gate.
    private func makeSnapshot(
        agentId: UUID = UUID(),
        toolMode: ToolSelectionMode = .auto,
        manualToolNames: [String]? = nil,
        autonomousConfig: AutonomousExecConfig? = nil,
        renderChartEnabled: Bool = false,
        webSearchEnabled: Bool = false,
        computerUseEnabled: Bool = false,
        browserUseEnabled: Bool = false,
        spawnDelegationEnabled: Bool = false,
        imageEnabled: Bool = false,
        spawnableAgentIDs: [UUID] = [],
        calculatorEnabled: Bool = false,
        redactionToolsEnabled: Bool = false,
        taskChecklistEnabled: Bool = true,
        clarifyEnabled: Bool = true,
        artifactsEnabled: Bool = true,
        workingFolderReadOnly: Bool = false,
        codeModeEnabled: Bool = false
    ) -> AgentConfigSnapshot {
        AgentConfigSnapshot(
            agentId: agentId,
            toolsDisabled: false,
            memoryDisabled: true,
            autonomousConfig: autonomousConfig,
            toolMode: toolMode,
            model: nil,
            manualToolNames: manualToolNames,
            systemPrompt: "",
            dbEnabled: false,
            renderChartEnabled: renderChartEnabled,
            webSearchEnabled: webSearchEnabled,
            computerUseEnabled: computerUseEnabled,
            browserUseEnabled: browserUseEnabled,
            spawnDelegationEnabled: spawnDelegationEnabled,
            imageEnabled: imageEnabled,
            spawnableAgentIDs: spawnableAgentIDs,
            spawnableAgentNames: [],
            calculatorEnabled: calculatorEnabled,
            redactionToolsEnabled: redactionToolsEnabled,
            taskChecklistEnabled: taskChecklistEnabled,
            clarifyEnabled: clarifyEnabled,
            artifactsEnabled: artifactsEnabled,
            workingFolderReadOnly: workingFolderReadOnly,
            codeModeEnabled: codeModeEnabled
        )
    }

    /// Minimal Default/main-chat snapshot. Its delegation pools and budgets
    /// intentionally come from `SubagentConfigurationStore`, matching the
    /// production Default-agent contract.
    private func makeSnapshotForDefaultAgent() -> AgentConfigSnapshot {
        AgentConfigSnapshot(
            agentId: Agent.defaultId,
            toolsDisabled: false,
            memoryDisabled: true,
            autonomousConfig: nil,
            toolMode: .auto,
            model: nil,
            manualToolNames: nil,
            systemPrompt: "",
            dbEnabled: false
        )
    }

    /// A ready on-device image picker item for the availability-gate tests.
    /// `edit` toggles whether it advertises image editing (`imageEdit`); both
    /// kinds advertise text-to-image so they count as a generation candidate.
    private func readyImageItem(edit: Bool) -> ModelPickerItem {
        ModelPickerItem(
            id: edit ? "test-image-edit" : "test-image-gen",
            displayName: edit ? "Test Edit Model" : "Test Gen Model",
            source: .imageGeneration,
            imageKind: edit ? "image_edit" : "image_generation",
            imageCapabilities: ImageModelCapabilities(textToImage: true, imageEdit: edit),
            imageReady: true
        )
    }

    /// Seed the shared picker cache with `items` for the duration of `body`,
    /// restoring the prior items afterward so seeded image models don't leak
    /// into other suites that read the same singleton. The image-availability
    /// gate in `resolveTools` reads this cache, so the tests must seed it
    /// rather than depend on whatever bundles happen to be on the test machine.
    private func withSeededPickerItems(
        _ items: [ModelPickerItem],
        _ body: @MainActor () -> Void
    ) {
        let previous = ModelPickerItemCache.shared._setItemsForTesting(items)
        defer { ModelPickerItemCache.shared._setItemsForTesting(previous) }
        body()
    }

    /// The property names declared by the resolved `image` tool's schema, used
    /// to assert the generation-only variant drops `source_paths` / `strength`.
    private func imageParameterNames(_ tools: [Tool]) -> Set<String> {
        guard let image = tools.first(where: { $0.function.name == "image" }),
            let params = image.function.parameters,
            case let .object(root) = params,
            let propsValue = root["properties"],
            case let .object(props) = propsValue
        else { return [] }
        return Set(props.keys)
    }

    /// The agent names a custom agent's `run_workflow` schema offers.
    private func delegationEnum(_ tools: [Tool]) -> [String] {
        guard let tool = tools.first(where: { $0.function.name == RunWorkflowTool.toolName }),
            case .object(let root)? = tool.function.parameters,
            case .object(let properties)? = root["properties"],
            case .object(let workflow)? = properties["workflow"],
            case .array(let values)? = workflow["enum"]
        else { return [] }
        return values.compactMap {
            if case .string(let value) = $0 { return value }
            return nil
        }
    }

    // MARK: - Auto mode

    @Test
    func autoMode_includesAlwaysLoadedAndPreflightAdditions() async {
        await withSandboxAgent(autonomous: false) { agentId in
            let tools = SystemPromptComposer.resolveTools(
                agentId: agentId,
                executionMode: .none,
                additionalToolNames: ["render_chart"]
            )
            let names = Set(tools.map { $0.function.name })
            #expect(!names.contains("capabilities_discover"))
            #expect(!names.contains("capabilities_load"))
            #expect(names.isSuperset(of: SystemPromptComposer.agentLoopToolNames))
            #expect(names.contains("render_chart"))
        }
    }

    @Test
    func queryWordingDoesNotChangeCompactGatewayBaseline() {
        let pluginQuery = SystemPromptComposer.resolveTools(
            snapshot: makeSnapshot(),
            executionMode: .none,
            query: "Use an installed plugin capability for this task"
        )
        let unrelatedQuery = SystemPromptComposer.resolveTools(
            snapshot: makeSnapshot(),
            executionMode: .none,
            query: "Summarize these notes"
        )
        let names = Set(pluginQuery.map(\.function.name))
        #expect(names.contains("capabilities"))
        #expect(!names.contains("capabilities_discover"))
        #expect(!names.contains("capabilities_load"))
        #expect(
            pluginQuery.map { $0.canonicalHashPayload() }
                == unrelatedQuery.map { $0.canonicalHashPayload() }
        )
    }

    @Test("Revocation or unregister during permission resolution cannot execute", arguments: [false, true])
    func revocationWhilePermissionGateSuspends(unregister: Bool) async {
        await withSandboxAgent(autonomous: false) { agentId in
            await DynamicCatalogTestLock.shared.run {
                let name = "permission_revoke_" + UUID().uuidString
                let fixture = RevokingPermissionFixture(name: name) {
                    await Task.yield()
                    await MainActor.run {
                        if unregister {
                            ToolRegistry.shared.unregister(names: [name])
                        } else {
                            AgentManager.shared.updateEnabledToolNames([], for: agentId)
                        }
                    }
                    return .auto
                }
                let registry = ToolRegistry.shared
                registry.registerPluginTool(fixture)
                registry.setEnabled(true, for: name)
                defer { registry.unregister(names: [name]) }
                AgentManager.shared.updateEnabledToolNames([name], for: agentId)
                let scope = ToolExecutionScope(exposed: registry.specs(forTools: [name]))
                await ChatExecutionContext.$currentAgentId.withValue(agentId) {
                    await ChatExecutionContext.$toolExecutionScope.withValue(scope) {
                        do {
                            let result = try await registry.execute(name: name, argumentsJSON: "{}")
                            #expect(result != RevocableToolFixture.executed)
                            #expect(result.contains("not available"))
                        } catch {
                            Issue.record("Unexpected permission probe error: \(error)")
                        }
                    }
                }
            }
        }
    }

    @Test("Unknown sandbox tools retain the retryable initialization response")
    func unknownSandboxToolRetainsInitializationEnvelope() async throws {
        let name = "sandbox_not_registered_" + UUID().uuidString
        let result = try await ToolRegistry.shared.execute(name: name, argumentsJSON: "{}")
        #expect(result.contains("still initializing"))
        #expect(result.contains("unavailable"))
    }

    @Test("A loaded dynamic tool is removed and refused after its grant is revoked")
    func loadedToolRevocationAppliesToComposeAndDispatch() async {
        await withSandboxAgent(autonomous: false) { agentId in
            await DynamicCatalogTestLock.shared.run {
                let fixture = RevocableToolFixture(name: "revocation_probe_" + UUID().uuidString)
                let registry = ToolRegistry.shared
                registry.registerPluginTool(fixture)
                registry.setEnabled(true, for: fixture.name)
                defer { registry.unregister(names: [fixture.name]) }
                AgentManager.shared.updateEnabledToolNames([fixture.name], for: agentId)
                let first = SystemPromptComposer.resolveTools(
                    agentId: agentId,
                    executionMode: .none,
                    additionalToolNames: [fixture.name]
                )
                #expect(first.contains { $0.function.name == fixture.name })
                #expect(
                    TextSubagentKind.agentChildToolSpecs(agentId: agentId)
                        .contains { $0.function.name == fixture.name }
                )
                let staleScope = ToolExecutionScope(exposed: first)
                AgentManager.shared.updateEnabledToolNames([], for: agentId)
                let second = SystemPromptComposer.resolveTools(
                    agentId: agentId,
                    executionMode: .none,
                    additionalToolNames: [fixture.name],
                    frozenToolSpecs: first
                )
                #expect(!second.contains { $0.function.name == fixture.name })
                #expect(
                    !TextSubagentKind.agentChildToolSpecs(agentId: agentId)
                        .contains { $0.function.name == fixture.name }
                )
                await ChatExecutionContext.$currentAgentId.withValue(agentId) {
                    await ChatExecutionContext.$toolExecutionScope.withValue(staleScope) {
                        do {
                            let result = try await registry.execute(
                                name: fixture.name,
                                argumentsJSON: "{}",
                                permissionGateResolved: true
                            )
                            #expect(result != RevocableToolFixture.executed)
                            #expect(result.contains("not available"))
                        } catch {
                            Issue.record("Unexpected dispatch error: \(error)")
                        }
                    }
                }
                // Restoring the agent grant does not override a global disable.
                AgentManager.shared.updateEnabledToolNames([fixture.name], for: agentId)
                registry.setEnabled(false, for: fixture.name)
                let disabled = SystemPromptComposer.resolveTools(
                    agentId: agentId,
                    executionMode: .none,
                    additionalToolNames: [fixture.name]
                )
                #expect(!disabled.contains { $0.function.name == fixture.name })
                #expect(
                    !TextSubagentKind.agentChildToolSpecs(agentId: agentId)
                        .contains { $0.function.name == fixture.name }
                )
                registry.setEnabled(true, for: fixture.name)
                let restored = SystemPromptComposer.resolveTools(
                    agentId: agentId,
                    executionMode: .none,
                    additionalToolNames: [fixture.name]
                )
                #expect(restored.contains { $0.function.name == fixture.name })
            }
        }
    }

    @Test("An inaccessible plugin metadata update does not invalidate this agent's prefix")
    func unrelatedDynamicCatalogChangePreservesIdentity() async {
        await withSandboxAgent(autonomous: false) { agentId in
            await DynamicCatalogTestLock.shared.run {
                let a = CatalogIdentityFixture(name: "catalog_a_" + UUID().uuidString, description: "A")
                let b = CatalogIdentityFixture(name: "catalog_b_" + UUID().uuidString, description: "B v1")
                let registry = ToolRegistry.shared
                registry.registerPluginTool(a)
                registry.registerPluginTool(b)
                registry.setEnabled(true, for: a.name)
                registry.setEnabled(true, for: b.name)
                defer { registry.unregister(names: [a.name, b.name]) }
                AgentManager.shared.updateEnabledToolNames([a.name], for: agentId)
                let first = registry.toolGrantSnapshot(agentId: agentId)
                #expect(first.schemas[b.name] == nil)
                registry.registerPluginTool(CatalogIdentityFixture(name: b.name, description: "B v2"))
                #expect(registry.toolGrantSnapshot(agentId: agentId) == first)
                AgentManager.shared.updateEnabledToolNames([a.name, b.name], for: agentId)
                let granted = registry.toolGrantSnapshot(agentId: agentId)
                #expect(granted != first)
                #expect(granted.schemas[b.name] != nil)
                registry.registerPluginTool(CatalogIdentityFixture(name: b.name, description: "B v3"))
                #expect(registry.toolGrantSnapshot(agentId: agentId) != granted)
            }
        }
    }

    @Test("Disabling web or all tools refuses a stale native dynamic scope")
    func nativeFeatureRevocationRefusesStaleScope() async {
        await withSandboxAgent(autonomous: false) { agentId in
            await DynamicCatalogTestLock.shared.run {
                let registry = ToolRegistry.shared
                guard var agent = AgentManager.shared.agent(for: agentId) else {
                    Issue.record("Missing fixture agent")
                    return
                }
                agent.settings.webSearchEnabled = true
                AgentManager.shared.update(agent)
                let scope = ToolExecutionScope(exposed: registry.specs(forTools: ["search_and_extract"]))
                #expect(registry.isDynamicToolGranted("search_and_extract", agentId: agentId))
                agent.settings.webSearchEnabled = false
                AgentManager.shared.update(agent)
                #expect(!registry.isDynamicToolGranted("search_and_extract", agentId: agentId))
                await ChatExecutionContext.$currentAgentId.withValue(agentId) {
                    await ChatExecutionContext.$toolExecutionScope.withValue(scope) {
                        do {
                            // Malformed args guarantee this never performs network
                            // work even if a regression bypasses the grant check.
                            let result = try await registry.execute(name: "search_and_extract", argumentsJSON: "{")
                            #expect(result.contains("not available"))
                        } catch { Issue.record("Unexpected native gate error: \(error)") }
                    }
                }
                // An explicit pick remains a separate grant; all-tools OFF wins.
                AgentManager.shared.updateEnabledToolNames(["search_and_extract"], for: agentId)
                #expect(registry.isDynamicToolGranted("search_and_extract", agentId: agentId))
                guard var latest = AgentManager.shared.agent(for: agentId) else { return }
                latest.toolsEnabled = false
                AgentManager.shared.update(latest)
                #expect(!registry.isDynamicToolGranted("search_and_extract", agentId: agentId))
            }
        }
    }

    @Test("Charts and web edits refresh frozen baseline names in both directions")
    func capabilityTogglesRefreshFrozenBaseline() async {
        await withSandboxAgent(autonomous: false) { agentId in
            await DynamicCatalogTestLock.shared.run {
                let store = SessionToolStateStore()
                let registry = ToolRegistry.shared
                for enabled in [false, true, false] {
                    guard var agent = AgentManager.shared.agent(for: agentId) else {
                        Issue.record("Missing fixture agent")
                        return
                    }
                    agent.settings.renderChartEnabled = enabled
                    agent.settings.webSearchEnabled = enabled
                    AgentManager.shared.update(agent)
                    await store.reconcileToolGrants("caps", current: registry.toolGrantSnapshot(agentId: agentId))
                    let state = await store.get("caps")
                    let context = await SystemPromptComposer.composeChatContext(
                        agentId: agentId,
                        executionMode: .none,
                        model: "gpt-5",
                        frozenAlwaysLoadedNames: state?.initialAlwaysLoadedNames,
                        frozenToolSpecs: state?.initialToolSpecs,
                        frozenManifest: state?.frozenManifest
                    )
                    let names = Set(context.tools.map(\.function.name))
                    #expect(names.contains("render_chart") == enabled)
                    #expect(names.contains("web_search") == enabled)
                    #expect(names.contains("search_and_extract") == enabled)
                    await store.setInitial(
                        "caps",
                        alwaysLoadedNames: context.alwaysLoadedNames,
                        toolSpecs: context.initialToolSpecs,
                        manifest: context.enabledManifest
                    )
                }
                let caps = AgentManager.shared.effectiveCapabilities(for: agentId)
                var unrelated = caps
                unrelated.memoryEnabled.toggle()
                unrelated.screenContextEnabled.toggle()
                #expect(caps.toolExposureIdentity == unrelated.toolExposureIdentity)
            }
        }
    }

    @Test("Grant edits refresh the next message manifest without changing an unchanged prefix")
    func nextMessageManifestReflectsEditedGrants() async {
        await withSandboxAgent(autonomous: false) { agentId in
            await DynamicCatalogTestLock.shared.run {
                let a = capabilityManifestFixtureTool()
                let b = capabilityManifestFixtureTool()
                let registry = ToolRegistry.shared
                registry.registerPluginTool(a)
                registry.registerPluginTool(b)
                registry.setEnabled(true, for: a.name)
                registry.setEnabled(true, for: b.name)
                defer { registry.unregister(names: [a.name, b.name]) }
                let store = SessionToolStateStore()
                AgentManager.shared.updateEnabledToolNames([a.name], for: agentId)
                await store.reconcileToolGrants("manifest", current: registry.toolGrantSnapshot(agentId: agentId))
                let first = await SystemPromptComposer.composeChatContext(
                    agentId: agentId,
                    executionMode: .none,
                    model: "gpt-5"
                )
                #expect(first.enabledManifest?.contains("tool/\(a.name)") == true)
                await store.setInitial(
                    "manifest",
                    alwaysLoadedNames: [],
                    toolSpecs: first.initialToolSpecs,
                    manifest: first.enabledManifest
                )
                await store.reconcileToolGrants("manifest", current: registry.toolGrantSnapshot(agentId: agentId))
                #expect(await store.get("manifest")?.frozenManifest == first.enabledManifest)
                // Addition and revocation in one save: the next message must
                // publish B, not the stale A-only manifest.
                AgentManager.shared.updateEnabledToolNames([b.name], for: agentId)
                await store.reconcileToolGrants("manifest", current: registry.toolGrantSnapshot(agentId: agentId))
                let state = await store.get("manifest")
                let second = await SystemPromptComposer.composeChatContext(
                    agentId: agentId,
                    executionMode: .none,
                    model: "gpt-5",
                    frozenToolSpecs: state?.initialToolSpecs,
                    frozenManifest: state?.frozenManifest
                )
                #expect(second.enabledManifest?.contains("tool/\(b.name)") == true)
                #expect(second.enabledManifest?.contains("tool/\(a.name)") != true)
            }
        }
    }

    @Test("custom plain chat publishes an enabled-tool manifest for the unified gateway")
    func customPlainChatPublishesGatewayAlignedManifest() async {
        // Lock order: Storage → Sandbox (inside `withSandboxAgent`) with the
        // catalog lock INNERMOST — the canonical nesting (see
        // `TotalPromptBudgetTests`). Taking the catalog lock outermost here
        // deadlocks against suites that nest it canonically.
        await withSandboxAgent(autonomous: false) { agentId in
            await DynamicCatalogTestLock.shared.run {
                let fixture = capabilityManifestFixtureTool()
                ToolRegistry.shared.registerPluginTool(fixture)
                ToolRegistry.shared.setEnabled(true, for: fixture.name)
                defer { ToolRegistry.shared.unregister(names: [fixture.name]) }

                AgentManager.shared.updateEnabledToolNames([fixture.name], for: agentId)
                let context = await SystemPromptComposer.composeChatContext(
                    agentId: agentId,
                    executionMode: .none,
                    model: "gpt-5"
                )
                let schemaNames = Set(context.tools.map(\.function.name))
                let manifest = context.enabledManifest ?? ""
                let sectionIds = context.manifest.sections.map(\.id)

                #expect(schemaNames.contains("capabilities"))
                #expect(!schemaNames.contains("capabilities_load"))
                #expect(!schemaNames.contains("capabilities_discover"))
                #expect(manifest.contains("tool/\(fixture.name)"))
                #expect(sectionIds.contains("enabledManifest"))
                #expect(context.prompt.contains("`capabilities`"))
                #expect(!context.prompt.contains("capabilities_load"))
                #expect(!context.prompt.contains("capabilities_discover"))
            }
        }
    }

    @Test("compact Gemma prompt distinguishes plugin ids from callable tools")
    func compactGemmaPromptTeachesGatewayLoadShape() async {
        // Canonical lock order: Storage → Sandbox → Catalog (innermost).
        await withSandboxAgent(autonomous: false) { agentId in
            await DynamicCatalogTestLock.shared.run {
                let fixture = capabilityManifestFixtureTool()
                ToolRegistry.shared.registerPluginTool(fixture)
                ToolRegistry.shared.setEnabled(true, for: fixture.name)
                defer { ToolRegistry.shared.unregister(names: [fixture.name]) }

                AgentManager.shared.updateEnabledToolNames([fixture.name], for: agentId)
                // `ContextSizeResolver` intentionally treats a cold model-cache
                // miss as verbose. Seed a real temporary local model config so
                // this exercises Gemma 12B's production compact branch without
                // a process-wide experiment override that could race other
                // suites.
                let org = "CapabilityPromptTests-\(UUID().uuidString)"
                let repo = "gemma-4-12B-it-MXFP8"
                let modelId = "\(org)/\(repo)"
                let orgDirectory = DirectoryPickerService.effectiveModelsDirectory()
                    .appendingPathComponent(org, isDirectory: true)
                let modelDirectory = orgDirectory.appendingPathComponent(repo, isDirectory: true)
                try? FileManager.default.createDirectory(
                    at: modelDirectory,
                    withIntermediateDirectories: true
                )
                let config = #"{"model_type":"gemma4","max_position_embeddings":32768}"#
                try? Data(config.utf8).write(
                    to: modelDirectory.appendingPathComponent("config.json")
                )
                defer { try? FileManager.default.removeItem(at: orgDirectory) }
                guard ModelInfo.load(modelId: modelId) != nil else {
                    Issue.record("failed to seed compact Gemma model metadata")
                    return
                }
                AgentManager.shared.updateDefaultModel(for: agentId, model: modelId)

                let context = await SystemPromptComposer.composeChatContext(
                    agentId: agentId,
                    executionMode: .none,
                    model: modelId
                )
                let schemaNames = Set(context.tools.map(\.function.name))
                let manifest = context.enabledManifest ?? ""

                #expect(schemaNames.contains("capabilities"))
                #expect(!schemaNames.contains(fixture.name))
                #expect(
                    manifest.contains("plugin/\(fixture.plugin.id)")
                        || manifest.contains("tool/\(fixture.name)")
                )
                #expect(
                    manifest.contains("capability ids, not callable function names")
                        || manifest.contains("capability id, not a callable function name")
                )
                #expect(
                    manifest.contains("with its `ids` array")
                        || manifest.contains("with its id exactly as shown")
                )
            }
        }
    }

    @Test("custom sandbox keeps manifest static and uses gateway vocabulary in SOUL")
    func customSandboxPublishesGatewayAlignedManifestBeforeDynamics() async {
        // Canonical lock order: Storage → Sandbox → Catalog (innermost).
        await withSandboxAgent(autonomous: true) { agentId in
            await DynamicCatalogTestLock.shared.run {
                let fixture = capabilityManifestFixtureTool()
                ToolRegistry.shared.registerPluginTool(fixture)
                ToolRegistry.shared.setEnabled(true, for: fixture.name)
                defer { ToolRegistry.shared.unregister(names: [fixture.name]) }

                AgentManager.shared.updateEnabledToolNames([fixture.name], for: agentId)
                BuiltinSandboxTools.register(
                    agentId: agentId.uuidString,
                    agentName: "capability-manifest-sandbox",
                    config: AutonomousExecConfig(enabled: true)
                )
                defer { ToolRegistry.shared.unregisterAllSandboxTools() }

                let context = await SystemPromptComposer.composeChatContext(
                    agentId: agentId,
                    executionMode: .sandbox(hostRead: nil),
                    model: "gpt-5",
                    frozenSoul: "- use the assigned plugin when it applies"
                )
                let manifest = context.enabledManifest ?? ""
                let sections = context.manifest.sections
                let manifestIndex = sections.firstIndex { $0.id == "enabledManifest" }
                let firstDynamicIndex = sections.firstIndex { $0.cacheability == .dynamic }

                #expect(manifest.contains("tool/\(fixture.name)"))
                #expect(manifestIndex != nil)
                if let manifestIndex, let firstDynamicIndex {
                    #expect(manifestIndex < firstDynamicIndex)
                }
                #expect(context.prompt.contains("only with an exact capability id"))
                #expect(context.prompt.contains("libraries are not capabilities"))
                #expect(context.prompt.contains("install exact missing package names with sandbox_install"))
                #expect(!context.prompt.contains("capabilities_load"))
                #expect(!context.prompt.contains("capabilities_discover"))
            }
        }
    }

    @Test("custom sandbox never exposes channel publish without matching binding context")
    func customSandboxChannelPublishSchemaMatchesDestinationContext() async {
        await withSandboxAgent(autonomous: true) { agentId in
            let previousDirectory = AgentChannelConfigurationStore.overrideDirectory
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("channel-publish-context-\(UUID().uuidString)")
            AgentChannelConfigurationStore.overrideDirectory = directory
            defer {
                AgentChannelConfigurationStore.overrideDirectory = previousDirectory
                try? FileManager.default.removeItem(at: directory)
                ToolRegistry.shared.unregisterAllSandboxTools()
            }

            BuiltinSandboxTools.register(
                agentId: agentId.uuidString,
                agentName: "channel-publish-context",
                config: AutonomousExecConfig(enabled: true)
            )

            func binding(
                id: String,
                sources: [AgentChannelBindingRunSource]
            ) -> AgentChannelBinding {
                AgentChannelBinding(
                    id: id,
                    agentId: agentId,
                    connectionId: "discord",
                    roomId: "room-1",
                    label: "Calendar summaries",
                    guidance: "Publish only completed calendar summaries.",
                    allowedSources: sources,
                    outboundMode: .autonomous
                )
            }

            do {
                try AgentChannelConfigurationStore.save(
                    AgentChannelConfiguration(
                        bindings: [binding(id: "schedule-only", sources: [.schedule])]
                    )
                )
            } catch {
                Issue.record("failed to save schedule-only channel fixture: \(error)")
                return
            }

            let unavailable = await ChatExecutionContext.$currentSessionSource.withValue(.chat) {
                await SystemPromptComposer.composeChatContext(
                    agentId: agentId,
                    executionMode: .sandbox(hostRead: nil),
                    model: "gpt-5"
                )
            }
            #expect(
                !unavailable.tools.map(\.function.name)
                    .contains(AgentChannelPublishTool.toolName)
            )
            #expect(!unavailable.manifest.sections.map(\.id).contains("channelDestinations"))

            do {
                try AgentChannelConfigurationStore.save(
                    AgentChannelConfiguration(
                        bindings: [binding(id: "chat-calendar", sources: [.chat])]
                    )
                )
            } catch {
                Issue.record("failed to save chat channel fixture: \(error)")
                return
            }

            let available = await ChatExecutionContext.$currentSessionSource.withValue(.chat) {
                await SystemPromptComposer.composeChatContext(
                    agentId: agentId,
                    executionMode: .sandbox(hostRead: nil),
                    model: "gpt-5"
                )
            }
            #expect(
                available.tools.map(\.function.name)
                    .contains(AgentChannelPublishTool.toolName)
            )
            #expect(available.manifest.sections.map(\.id).contains("channelDestinations"))
            #expect(available.prompt.contains("binding_id: `chat-calendar`"))
            #expect(available.prompt.contains("never invent destinations"))
        }
    }

    @Test("send, warmup, and preview resolve the same channel surface under one bound source")
    func sourceBoundComposesAgreeOnChannelSurface() async {
        // Regression guard for the warmup/send divergence: warmup and the
        // context popover used to compose WITHOUT the session source bound,
        // so a channel-bound agent's warmup built a prompt with no publish
        // tool and no Where It Can Post section while the send built both.
        // The warmed prefill diverged mid-schema and re-prefilled every send.
        // Warmup and the popover now bind the session's source before
        // composing; this test pins that all source-bound composes agree,
        // and that the unbound shape they used to produce is genuinely
        // different (the divergence was real, not cosmetic).
        await withSandboxAgent(autonomous: true) { agentId in
            let previousDirectory = AgentChannelConfigurationStore.overrideDirectory
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("warmup-send-parity-\(UUID().uuidString)")
            AgentChannelConfigurationStore.overrideDirectory = directory
            defer {
                AgentChannelConfigurationStore.overrideDirectory = previousDirectory
                try? FileManager.default.removeItem(at: directory)
                ToolRegistry.shared.unregisterAllSandboxTools()
            }

            BuiltinSandboxTools.register(
                agentId: agentId.uuidString,
                agentName: "warmup-send-parity",
                config: AutonomousExecConfig(enabled: true)
            )

            do {
                try AgentChannelConfigurationStore.save(
                    AgentChannelConfiguration(
                        bindings: [
                            AgentChannelBinding(
                                id: "chat-calendar",
                                agentId: agentId,
                                connectionId: "discord",
                                roomId: "room-1",
                                label: "Calendar summaries",
                                guidance: "Publish only completed calendar summaries.",
                                allowedSources: [.chat],
                                outboundMode: .autonomous
                            )
                        ]
                    )
                )
            } catch {
                Issue.record("failed to save chat channel fixture: \(error)")
                return
            }

            let send = await ChatExecutionContext.$currentSessionSource.withValue(.chat) {
                await SystemPromptComposer.composeChatContext(
                    agentId: agentId,
                    executionMode: .sandbox(hostRead: nil),
                    model: "gpt-5"
                )
            }
            let preview = ChatExecutionContext.$currentSessionSource.withValue(.chat) {
                SystemPromptComposer.composePreviewContext(
                    agentId: agentId,
                    executionMode: .sandbox(hostRead: nil),
                    model: "gpt-5"
                )
            }
            let unbound = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .sandbox(hostRead: nil),
                model: "gpt-5"
            )

            let sendNames = Set(send.tools.map(\.function.name))
            let previewNames = Set(preview.tools.map(\.function.name))
            #expect(sendNames.contains(AgentChannelPublishTool.toolName))
            #expect(sendNames == previewNames)
            // The static prefix hash is the warm/send cache identity; a
            // mismatch here is exactly the wasted-warmup symptom.
            #expect(send.cacheHint == preview.cacheHint)
            #expect(
                send.manifest.sections.map(\.id).contains("channelDestinations")
                    == preview.manifest.sections.map(\.id).contains("channelDestinations")
            )

            // The unbound compose (the old warmup/popover shape) must differ,
            // proving the source binding is load-bearing for this agent.
            #expect(!unbound.tools.map(\.function.name).contains(AgentChannelPublishTool.toolName))
            #expect(unbound.cacheHint != send.cacheHint)
        }
    }

    @Test
    func workspaceWebAppRequestKeepsCapabilityGatewayWithoutDisabledSearch() {
        withRegisteredFolderTools { folder in
            let tools = SystemPromptComposer.resolveTools(
                snapshot: makeSnapshot(),
                executionMode: .hostFolder(folder),
                query: "Create a polished single-file web app in index.html"
            )
            let names = Set(tools.map(\.function.name))
            #expect(names.isSuperset(of: ToolRegistry.coreWorkspaceToolNames))
            #expect(names.contains("capabilities"))
            #expect(!names.contains("web_search"))
        }
    }

    /// The folder prompt tells the model to review and undo with these; the
    /// real request must carry them, not just the five-tool core. Redaction
    /// is a per-agent opt-in.
    @Test
    func hostFolderSchemaCarriesHistoryAndCopyTools_redactionOnlyWhenEnabled() {
        withRegisteredFolderTools(hasOfficeDocuments: true) { folder in
            let lean = Set(
                SystemPromptComposer.resolveTools(
                    snapshot: makeSnapshot(),
                    executionMode: .hostFolder(folder),
                    query: "Undo the last change to report.docx"
                ).map(\.function.name)
            )
            for name in ["file_undo", "file_operation_history", "file_copy"] {
                #expect(lean.contains(name), "missing \(name)")
            }
            #expect(lean.isDisjoint(with: ToolRegistry.redactionToolNames))

            let optedIn = Set(
                SystemPromptComposer.resolveTools(
                    snapshot: makeSnapshot(redactionToolsEnabled: true),
                    executionMode: .hostFolder(folder),
                    query: "Undo the last change to report.docx"
                ).map(\.function.name)
            )
            #expect(optedIn.isSuperset(of: ToolRegistry.redactionToolNames))
        }
    }

    /// A read-only working folder keeps the read tools and loses every
    /// write, in auto and manual mode, even when the write is ticked or
    /// loaded this session.
    @Test
    func readOnlyFolder_stripsEveryWriteTool_withNoBypass() {
        withRegisteredFolderTools(hasOfficeDocuments: true) { folder in
            let writes = ToolRegistry.readOnlyFolderBlockedToolNames
            for mode in [ToolSelectionMode.auto, .manual] {
                let names = Set(
                    SystemPromptComposer.resolveTools(
                        snapshot: makeSnapshot(
                            toolMode: mode, manualToolNames: Array(writes), redactionToolsEnabled: true,
                            workingFolderReadOnly: true),
                        executionMode: .hostFolder(folder),
                        additionalToolNames: LoadedTools(writes)
                    ).map(\.function.name))
                #expect(names.isDisjoint(with: writes), "\(mode): \(names.intersection(writes))")
                #expect(names.isDisjoint(with: ToolRegistry.hostFolderHistoryToolNames), "\(mode)")
                #expect(names.isSuperset(of: ["file_read", "file_search"]), "\(mode)")
            }
            let writable = Set(
                SystemPromptComposer.resolveTools(
                    snapshot: makeSnapshot(redactionToolsEnabled: true), executionMode: .hostFolder(folder)
                ).map(\.function.name))
            #expect(writable.isSuperset(of: ["file_write", "file_edit", "shell_run", "redact_file"]))
            #expect(writable.isSuperset(of: ToolRegistry.hostFolderHistoryToolNames))
        }
    }

    @Test("A read-only working folder refuses a write at execute, folder bound")
    func readOnlyFolder_refusesAWriteAtExecute() async {
        await SandboxTestLock.runWithStoragePaths {
            var agent = Agent(name: "ReadOnlyProbe-\(UUID().uuidString.prefix(6))")
            agent.settings.workingFolderReadOnly = true
            AgentManager.shared.add(agent)
            FolderToolManager.shared.ensureFolderToolsRegistered()
            let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ro-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let result = await ChatExecutionContext.$currentAgentId.withValue(agent.id) {
                await ChatExecutionContext.$currentFolderRoot.withValue(root) {
                    (try? await ToolRegistry.shared.execute(
                        name: "file_write", argumentsJSON: #"{"path":"a.txt","content":"x"}"#)) ?? ""
                }
            }
            #expect(result.contains("read only"), "\(result)")
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("a.txt").path))
            _ = await AgentManager.shared.delete(id: agent.id)
        }
    }

    @Test
    func calculatorIsOptInForCustomAgents() {
        withRegisteredFolderTools { folder in
            @MainActor func names(_ snapshot: AgentConfigSnapshot) -> Set<String> {
                Set(
                    SystemPromptComposer.resolveTools(
                        snapshot: snapshot,
                        executionMode: .hostFolder(folder),
                        query: "Total the April statement"
                    ).map(\.function.name)
                )
            }
            #expect(!names(makeSnapshot()).contains(CalculatorTool.toolName))
            #expect(names(makeSnapshot(calculatorEnabled: true)).contains(CalculatorTool.toolName))
        }
    }

    @Test
    func agentLoopToolsCanBeSwitchedOffPerAgent() {
        withRegisteredFolderTools(hasOfficeDocuments: true) { folder in
            @MainActor func names(_ snapshot: AgentConfigSnapshot) -> Set<String> {
                Set(
                    SystemPromptComposer.resolveTools(
                        snapshot: snapshot,
                        executionMode: .hostFolder(folder),
                        query: "Refactor the parser in three steps"
                    ).map(\.function.name)
                )
            }
            let defaults = names(makeSnapshot())
            #expect(defaults.isSuperset(of: ["todo", "complete", "clarify", "share_artifact"]))
            let off = names(
                makeSnapshot(taskChecklistEnabled: false, clarifyEnabled: false, artifactsEnabled: false)
            )
            #expect(off.isDisjoint(with: ["todo", "complete", "clarify", "share_artifact"]))
            // A manual pick still keeps a switched-off tool.
            let manual = names(
                makeSnapshot(toolMode: .manual, manualToolNames: ["todo"], taskChecklistEnabled: false)
            )
            #expect(manual.contains("todo"))
        }
    }

    @Test
    func workspacePreservesEnabledCapabilitiesWithoutQueryHints() {
        withRegisteredFolderTools(hasOfficeDocuments: true) { folder in
            let tools = SystemPromptComposer.resolveTools(
                snapshot: makeSnapshot(
                    renderChartEnabled: true,
                    webSearchEnabled: true,
                    browserUseEnabled: true
                ),
                executionMode: .hostFolder(folder),
                query: "Update the project documentation"
            )
            let names = Set(tools.map(\.function.name))
            #expect(names.isSuperset(of: ToolRegistry.coreWorkspaceToolNames))
            #expect(names.contains("capabilities"))
            #expect(names.contains("render_chart"))
            #expect(names.contains("web_search"))
            #expect(names.contains("search_and_extract"))
            #expect(names.contains(BrowserUseTool.toolName))
        }
    }

    @Test
    func sandboxPreservesEnabledCapabilitiesWithoutQueryHints() async {
        // Registers and unregisters the shared sandbox tools, so it must hold SandboxTestLock like every
        // other sandbox-registry test (unlocked, it wiped BuiltinSandboxToolsTests' tools mid-call).
        await SandboxTestLock.shared.run { @MainActor in
            withRegisteredSandboxBuiltins {
                let tools = SystemPromptComposer.resolveTools(
                    snapshot: makeSnapshot(
                        renderChartEnabled: true,
                        webSearchEnabled: true,
                        browserUseEnabled: true
                    ),
                    executionMode: .sandbox(hostRead: nil),
                    query: "Update the project documentation"
                )
                let names = Set(tools.map(\.function.name))
                #expect(names.isSuperset(of: ToolRegistry.coreWorkspaceToolNames))
                #expect(names.contains("capabilities"))
                #expect(names.contains("render_chart"))
                #expect(names.contains("web_search"))
                #expect(names.contains("search_and_extract"))
                #expect(names.contains(BrowserUseTool.toolName))
            }
        }
    }

    @Test
    func settingsLibraryPluginIsDiscoverableAndManuallyCallable() {
        let plugin = SandboxPlugin(
            name: "Settings Schema \(UUID().uuidString)",
            description: "Settings-created custom tool fixture",
            tools: [
                .init(
                    id: "test_tool",
                    description: "Run the test tool",
                    run: "echo Hi"
                )
            ]
        )
        let toolName = "\(plugin.id)_test_tool"
        defer {
            ToolRegistry.shared.unregisterSandboxPluginTools(pluginId: plugin.id)
        }

        SandboxToolRegistrar.shared.activateLibraryPlugin(plugin)
        let snapshot = makeSnapshot(
            toolMode: .manual,
            manualToolNames: [toolName],
            autonomousConfig: AutonomousExecConfig(enabled: true)
        )
        let names = Set(
            SystemPromptComposer.resolveTools(
                snapshot: snapshot,
                executionMode: .sandbox,
                query: "Run the test tool and display its output"
            ).map(\.function.name)
        )
        let manifestNames = Set(
            SystemPromptComposer.deriveEnabledManifest(agentId: snapshot.agentId)
                .flatMap(\.tools)
                .map(\.name)
        )

        #expect(names.contains(toolName))
        #expect(manifestNames.contains(toolName))
    }

    @Test
    func workspaceToolSchemaIsQueryInvariant() {
        withRegisteredFolderTools(hasOfficeDocuments: true) { folder in
            let snapshot = makeSnapshot(
                renderChartEnabled: true,
                webSearchEnabled: true,
                browserUseEnabled: true
            )
            let documentationQuery = SystemPromptComposer.resolveTools(
                snapshot: snapshot,
                executionMode: .hostFolder(folder),
                query: "Update the project documentation"
            )
            let chartQuery = SystemPromptComposer.resolveTools(
                snapshot: snapshot,
                executionMode: .hostFolder(folder),
                query: "Render a chart from data.csv in the workspace"
            )
            let names = Set(chartQuery.map(\.function.name))
            #expect(names.isSuperset(of: ToolRegistry.coreWorkspaceToolNames))
            #expect(names.contains("render_chart"))
            #expect(names.contains("web_search"))
            #expect(names.contains(BrowserUseTool.toolName))
            #expect(
                documentationQuery.map { $0.canonicalHashPayload() }
                    == chartQuery.map { $0.canonicalHashPayload() }
            )
        }
    }

    @Test
    func workspaceUsesCompactSchemasWithThirtyPercentSurfaceReduction() {
        withRegisteredFolderTools { folder in
            let compact = SystemPromptComposer.resolveTools(
                snapshot: makeSnapshot(),
                executionMode: .hostFolder(folder),
                query: "Create a polished single-file web app in index.html"
            )
            let full = ToolRegistry.shared.specs(
                forTools: Array(ToolRegistry.coreWorkspaceToolNames)
            )
            let compactWorkspace = compact.filter {
                ToolRegistry.coreWorkspaceToolNames.contains($0.function.name)
            }
            let compactTokens = ToolRegistry.shared.totalEstimatedTokens(for: compactWorkspace)
            let fullTokens = ToolRegistry.shared.totalEstimatedTokens(for: full)
            #expect(compactTokens * 10 <= fullTokens * 7)

            let shell = compact.first { $0.function.name == "shell_run" }
            guard case .object(let root)? = shell?.function.parameters,
                case .object(let properties)? = root["properties"]
            else {
                Issue.record("missing compact shell schema")
                return
            }
            #expect(Set(properties.keys) == ["command", "timeout"])
        }
    }

    @Test
    func workspaceKeywordsDoNotChangeToolSchema() {
        withRegisteredFolderTools { folder in
            let ordinary = SystemPromptComposer.resolveTools(
                snapshot: makeSnapshot(),
                executionMode: .hostFolder(folder),
                query: "Update one paragraph in README.md"
            )
            let keywordHeavy = SystemPromptComposer.resolveTools(
                snapshot: makeSnapshot(),
                executionMode: .hostFolder(folder),
                query: "Plot the latest results today and start a server"
            )
            let names = Set(ordinary.map(\.function.name))
            #expect(names.contains("get_current_time"))
            #expect(!names.contains("render_chart"))
            #expect(
                ordinary.map { $0.canonicalHashPayload() }
                    == keywordHeavy.map { $0.canonicalHashPayload() }
            )
        }
    }

    @Test("baseline tool payloads are canonically stable across repeated resolves")
    func baselineToolPayloads_areStableAcrossRepeatedResolves() async {
        await withSandboxAgent(autonomous: false) { agentId in
            // Turn 1: the payloads captured here become the session's frozen
            // baseline in production.
            let first = SystemPromptComposer.resolveTools(
                agentId: agentId,
                executionMode: .none,
                query: "what time is it?"
            )
            #expect(first.contains { $0.function.name == "get_current_time" })

            // Turn 2 (frozen fields echoed like ChatView / PluginHostAPI do):
            // every baseline tool must resolve to the exact same canonical
            // payload, in the same canonical order, so the tokenizer prefix —
            // and with it the KV cache — survives the turn boundary.
            let second = SystemPromptComposer.resolveTools(
                agentId: agentId,
                executionMode: .none,
                query: "what time is it?",
                frozenAlwaysLoadedNames: Set(first.map(\.function.name)),
                frozenToolSpecs: first
            )
            #expect(first.map(\.function.name) == second.map(\.function.name))
            for (a, b) in zip(first, second) {
                #expect(
                    a.canonicalHashPayload() == b.canonicalHashPayload(),
                    "baseline payload drifted for \(a.function.name)"
                )
            }
            #expect(
                PromptPrefixHasher.hash(systemContent: "prefix", tools: second)
                    == PromptPrefixHasher.hash(systemContent: "prefix", tools: first)
            )

            // A fresh un-frozen resolve must ALSO be identical: baseline
            // schemas are immutable by contract, so the freeze is a backstop
            // for dynamically registered tools, not a crutch that hides
            // mutable built-in schemas.
            let fresh = SystemPromptComposer.resolveTools(
                agentId: agentId,
                executionMode: .none,
                query: "what time is it?"
            )
            #expect(
                PromptPrefixHasher.hash(systemContent: "prefix", tools: fresh)
                    == PromptPrefixHasher.hash(systemContent: "prefix", tools: first)
            )

            // Explicit loading remains an intentional schema upgrade: it
            // replaces the compact bootstrap baseline with the full contract.
            let explicitlyLoaded = SystemPromptComposer.resolveTools(
                agentId: agentId,
                executionMode: .none,
                query: "what time is it?",
                additionalToolNames: ["web_search"],
                frozenAlwaysLoadedNames: Set(first.map(\.function.name)),
                frozenToolSpecs: first
            )
            let loadedWeb = explicitlyLoaded.first { $0.function.name == "web_search" }
            #expect(loadedWeb != nil)
        }
    }

    // MARK: - Manual mode (pragmatic)

    @Test
    func manualMode_includesAlwaysLoadedBuiltinsAndUserPicks() async {
        await withSandboxAgent(autonomous: false, manualToolNames: ["render_chart"]) { agentId in
            let tools = SystemPromptComposer.resolveTools(
                agentId: agentId,
                executionMode: .none
            )
            let names = Set(tools.map { $0.function.name })
            // User pick is present, and enabled Overview lifecycle built-ins
            // survive in manual mode (they are gated by Overview toggles, not
            // the dynamic tool picker).
            #expect(names.contains("render_chart"))
            #expect(names.isSuperset(of: SystemPromptComposer.agentLoopToolNames))
            #expect(!names.contains("capabilities_discover"))
            #expect(!names.contains("capabilities_load"))
        }
    }

    @Test
    func manualMode_includesSandboxBuiltinsWhenSandboxActive() async {
        await withSandboxAgent(autonomous: true, manualToolNames: ["render_chart"]) { agentId in
            withRegisteredSandboxBuiltins {
                let tools = SystemPromptComposer.resolveTools(
                    agentId: agentId,
                    executionMode: .sandbox(hostRead: nil)
                )
                let names = Set(tools.map { $0.function.name })
                #expect(names.contains("render_chart"))
                #expect(names.isSuperset(of: ToolRegistry.coreWorkspaceToolNames))
                #expect(!names.contains("sandbox_exec"))
                #expect(names.isSuperset(of: SystemPromptComposer.agentLoopToolNames))
            }
        }
    }

    @Test
    func manualMode_emptyManualNames_keepsBaselineWhenSandboxActive() async {
        await withSandboxAgent(autonomous: true, manualToolNames: []) { agentId in
            withRegisteredSandboxBuiltins {
                let baseline = Set(
                    SystemPromptComposer.resolveTools(
                        agentId: agentId,
                        executionMode: .none
                    ).map(\.function.name)
                )
                let tools = SystemPromptComposer.resolveTools(
                    agentId: agentId,
                    executionMode: .sandbox(hostRead: nil)
                )
                let names = Set(tools.map { $0.function.name })
                #expect(names.isSuperset(of: ToolRegistry.coreWorkspaceToolNames))
                #expect(names.isSuperset(of: baseline))
            }
        }
    }

    // MARK: - db_* capability gate (manual keep-set consistency)

    @Test
    func autoMode_stripsDbToolsWhenDbDisabled() async {
        // dbEnabled defaults false; auto mode trims the always-loaded db_*
        // baseline so the schema stays lean.
        await withSandboxAgent(autonomous: false) { agentId in
            let tools = SystemPromptComposer.resolveTools(
                agentId: agentId,
                executionMode: .none
            )
            let names = Set(tools.map { $0.function.name })
            #expect(!names.contains("db_schema"))
            #expect(!names.contains("db_query"))
        }
    }

    @Test
    func autoMode_keepsManuallyLoadedDbTool() async {
        // A db tool pulled in via additionalToolNames is a deliberate
        // "I want this" signal and survives the gate even with db off.
        await withSandboxAgent(autonomous: false) { agentId in
            let tools = SystemPromptComposer.resolveTools(
                agentId: agentId,
                executionMode: .none,
                additionalToolNames: ["db_query"]
            )
            let names = Set(tools.map { $0.function.name })
            #expect(names.contains("db_query"))
        }
    }

    @Test
    func manualMode_doesNotAddUnselectedDbToolsWhenDbDisabled() async {
        await withSandboxAgent(autonomous: false, manualToolNames: ["render_chart"]) { agentId in
            let tools = SystemPromptComposer.resolveTools(
                agentId: agentId,
                executionMode: .none
            )
            let names = Set(tools.map { $0.function.name })
            #expect(!names.contains("db_schema"))
        }
    }

    // MARK: - Computer Use gate (authoritative; auto-injected, never discovered)

    @Test
    func autoMode_injectsComputerUseWhenEnabled() {
        // Opting in must auto-inject `computer_use` into the baseline schema —
        // the user should never have to discover/load it via capabilities.
        let tools = SystemPromptComposer.resolveTools(
            snapshot: makeSnapshot(computerUseEnabled: true),
            executionMode: .none
        )
        let names = Set(tools.map { $0.function.name })
        #expect(names.contains(ComputerUseTool.toolName))
    }

    @Test
    func autoMode_stripsComputerUseWhenDisabled() {
        let tools = SystemPromptComposer.resolveTools(
            snapshot: makeSnapshot(computerUseEnabled: false),
            executionMode: .none
        )
        let names = Set(tools.map { $0.function.name })
        #expect(!names.contains(ComputerUseTool.toolName))
    }

    @Test
    func computerUseHasNoCapabilitiesLoadCarveOut() {
        // Unlike the lean-by-default built-ins, `computer_use` is stripped even
        // when a stray `capabilities_load` names it — the gate is authoritative.
        let tools = SystemPromptComposer.resolveTools(
            snapshot: makeSnapshot(computerUseEnabled: false),
            executionMode: .none,
            additionalToolNames: [ComputerUseTool.toolName]
        )
        let names = Set(tools.map { $0.function.name })
        #expect(!names.contains(ComputerUseTool.toolName))
    }

    @Test
    func manualMode_injectsComputerUseWhenEnabled() {
        let tools = SystemPromptComposer.resolveTools(
            snapshot: makeSnapshot(
                toolMode: .manual,
                manualToolNames: ["render_chart"],
                computerUseEnabled: true
            ),
            executionMode: .none
        )
        let names = Set(tools.map { $0.function.name })
        #expect(names.contains(ComputerUseTool.toolName))
    }

    @Test
    func computerUseIsBuiltInButExcludedFromDiscovery() {
        // Registered as a built-in so the runtime can execute it and ChatView
        // can intercept its feed, but it must stay out of the dynamic discovery
        // catalog (`listDynamicTools`) and be flagged non-discoverable so the
        // index sync keeps it out of `capabilities_discover`.
        #expect(ToolRegistry.shared.builtInToolNames.contains(ComputerUseTool.toolName))
        #expect(ToolRegistry.nonDiscoverableBuiltInToolNames.contains(ComputerUseTool.toolName))
        let dynamicNames = Set(ToolRegistry.shared.listDynamicTools().map(\.name))
        #expect(!dynamicNames.contains(ComputerUseTool.toolName))
    }

    // MARK: - Browser Use gate (authoritative; auto-injected, never discovered)

    @Test
    func autoMode_injectsBrowserUseWhenEnabled() {
        // Opting in must auto-inject `browser_use` into the baseline schema —
        // the user should never have to discover/load it via capabilities.
        let tools = SystemPromptComposer.resolveTools(
            snapshot: makeSnapshot(browserUseEnabled: true),
            executionMode: .none
        )
        let names = Set(tools.map { $0.function.name })
        #expect(names.contains(BrowserUseTool.toolName))
    }

    @Test
    func autoMode_stripsBrowserUseWhenDisabled() {
        let tools = SystemPromptComposer.resolveTools(
            snapshot: makeSnapshot(browserUseEnabled: false),
            executionMode: .none
        )
        let names = Set(tools.map { $0.function.name })
        #expect(!names.contains(BrowserUseTool.toolName))
    }

    @Test
    func browserUseHasNoCapabilitiesLoadCarveOut() {
        // Like `computer_use`, `browser_use` is stripped even when a stray
        // `capabilities_load` names it — the per-agent gate is authoritative.
        let tools = SystemPromptComposer.resolveTools(
            snapshot: makeSnapshot(browserUseEnabled: false),
            executionMode: .none,
            additionalToolNames: [BrowserUseTool.toolName]
        )
        let names = Set(tools.map { $0.function.name })
        #expect(!names.contains(BrowserUseTool.toolName))
    }

    @Test
    func browserUseIsBuiltInButExcludedFromDiscovery() {
        #expect(ToolRegistry.shared.builtInToolNames.contains(BrowserUseTool.toolName))
        #expect(ToolRegistry.nonDiscoverableBuiltInToolNames.contains(BrowserUseTool.toolName))
        let dynamicNames = Set(ToolRegistry.shared.listDynamicTools().map(\.name))
        #expect(!dynamicNames.contains(BrowserUseTool.toolName))
        let manifestNames = Set(
            SystemPromptComposer.deriveEnabledManifest(agentId: UUID())
                .flatMap(\.tools)
                .map(\.name)
        )
        #expect(!manifestNames.contains(BrowserUseTool.toolName))
        #expect(!manifestNames.contains("image"))
    }

    @Test
    func httpClientToolsCannotReintroduceAWithheldRegisteredCapability() async throws {
        func spec(_ name: String) -> Tool {
            Tool(
                type: "function",
                function: ToolFunction(name: name, description: "test", parameters: nil)
            )
        }

        let externalName = "client_callback_\(UUID().uuidString)"
        let resolved = await HTTPHandler.mergeAgentContextTools(
            [],
            clientTools: [spec(BrowserUseTool.toolName), spec(externalName)]
        )
        let merged = try #require(resolved)
        let names = Set(merged.map(\.function.name))
        #expect(!names.contains(BrowserUseTool.toolName))
        #expect(names.contains(externalName))
    }

    /// Like `computer_use`, Browser Use is a custom-agent capability: the
    /// Default agent must NEVER see `browser_use` — even if a stray snapshot
    /// carries the flag, the configure-surface allowlist strips it.
    @Test
    func defaultAgent_neverGetsBrowserUse() {
        for strayFlag in [true, false] {
            let snapshot = AgentConfigSnapshot(
                agentId: Agent.defaultId,
                toolsDisabled: false,
                memoryDisabled: true,
                autonomousConfig: nil,
                toolMode: .auto,
                model: nil,
                manualToolNames: nil,
                systemPrompt: "",
                dbEnabled: false,
                browserUseEnabled: strayFlag
            )
            let tools = SystemPromptComposer.resolveTools(snapshot: snapshot, executionMode: .none)
            let names = Set(tools.map { $0.function.name })
            #expect(
                !names.contains(BrowserUseTool.toolName),
                "the Default agent must never get browser_use (flag=\(strayFlag))"
            )
        }
    }

    @Test
    func hostFolderModeAddsWorkspaceToolsWithoutDroppingBaseline() async {
        await withSandboxAgent(autonomous: false) { agentId in
            withRegisteredFolderTools(hasOfficeDocuments: true) { folder in
                let baseline = Set(
                    SystemPromptComposer.resolveTools(
                        agentId: agentId,
                        executionMode: .none
                    ).map(\.function.name)
                )
                let tools = SystemPromptComposer.resolveTools(
                    agentId: agentId,
                    executionMode: .hostFolder(folder)
                )
                let names = Set(tools.map { $0.function.name })
                #expect(names.isSuperset(of: ToolRegistry.coreWorkspaceToolNames))
                #expect(names.isSuperset(of: baseline))
            }
        }
    }

    @Test
    func legacyCombinedConstructor_resolvesToPureVMContract() async {
        await withSandboxAgent(autonomous: true) { agentId in
            withRegisteredSandboxBuiltins {
                withRegisteredFolderTools { folder in
                    let tools = SystemPromptComposer.resolveTools(
                        agentId: agentId,
                        executionMode: .sandbox(hostRead: folder)
                    )
                    let names = Set(tools.map { $0.function.name })
                    #expect(names.isSuperset(of: ToolRegistry.coreWorkspaceToolNames))
                    #expect(names.contains("capabilities"))
                }
            }
        }
    }

    @Test
    func legacyWritableCombinedConstructor_cannotRestoreHostBridge() async {
        await withSandboxAgent(autonomous: true) { agentId in
            withRegisteredSandboxBuiltins {
                withRegisteredFolderTools { folder in
                    let tools = SystemPromptComposer.resolveTools(
                        agentId: agentId,
                        executionMode: .sandbox(hostRead: folder, hostWrite: true)
                    )
                    let names = Set(tools.map { $0.function.name })
                    #expect(names.isSuperset(of: ToolRegistry.coreWorkspaceToolNames))
                    #expect(names.contains("capabilities"))
                    let callable = ToolRegistry.shared.specs(forTools: ["sandbox_write_file"])
                    #expect(callable.count == 1)
                }
            }
        }
    }

    @Test
    func vmAndHostUseIdenticalPublicWorkspaceSchemas() async {
        await withSandboxAgent(autonomous: true) { _ in
            withRegisteredSandboxBuiltins {
                withRegisteredFolderTools { folder in
                    let host = ToolRegistry.shared.specs(
                        forTools: Array(ToolRegistry.coreWorkspaceToolNames)
                    )
                    let vm = ToolRegistry.shared.alwaysLoadedSpecs(mode: .sandbox)
                        .filter { ToolRegistry.coreWorkspaceToolNames.contains($0.function.name) }
                    let hostPayloads = Dictionary(
                        uniqueKeysWithValues: host.map {
                            ($0.function.name, $0.canonicalHashPayload())
                        }
                    )
                    let vmPayloads = Dictionary(
                        uniqueKeysWithValues: vm.map {
                            ($0.function.name, $0.canonicalHashPayload())
                        }
                    )
                    #expect(
                        hostPayloads == vmPayloads
                    )
                    let vmNames = Set(vm.map(\.function.name))
                    #expect(
                        vmNames.isDisjoint(
                            with: ToolRegistry.sandboxBackendAdapterToolNames
                        )
                    )
                    _ = folder
                }
            }
        }
    }

    @Test
    func vmBackendAliasesRemainPrivateButCallable() async {
        await withSandboxAgent(autonomous: true) { _ in
            withRegisteredSandboxBuiltins {
                let publicNames = Set(
                    ToolRegistry.shared.alwaysLoadedSpecs(mode: .sandbox).map(\.function.name)
                )
                #expect(!publicNames.contains("sandbox_read_file"))
                #expect(!publicNames.contains("sandbox_write_file"))
                #expect(ToolRegistry.shared.specs(forTools: ["sandbox_read_file"]).count == 1)
            }
        }
    }

    @Test("sandbox control-plane schema follows agent feature gates")
    func sandboxControlPlaneVisibilityMatrix() async {
        // Rewrites the shared sandbox tool registration: hold SandboxTestLock (see sandboxPreservesEnabled…).
        await SandboxTestLock.shared.run { @MainActor in
            FolderToolManager.shared.ensureFolderToolsRegistered()

            for autonomousEnabled in [false, true] {
                for pluginCreate in [false, true] {
                    for backgroundEnabled in [false, true] {
                        let config = AutonomousExecConfig(
                            enabled: autonomousEnabled,
                            pluginCreate: pluginCreate,
                            backgroundProcessEnabled: backgroundEnabled
                        )
                        BuiltinSandboxTools.register(
                            agentId: "control-plane-matrix",
                            agentName: "control-plane-matrix",
                            config: config
                        )

                        let snapshot = makeSnapshot(autonomousConfig: config)
                        let sandboxNames = Set(
                            SystemPromptComposer.resolveTools(
                                snapshot: snapshot,
                                executionMode: .sandbox
                            ).map(\.function.name)
                        )

                        #expect(
                            sandboxNames.isDisjoint(
                                with: ToolRegistry.sandboxBackendAdapterToolNames
                            )
                        )
                        #expect(sandboxNames.isSuperset(of: ToolRegistry.coreWorkspaceToolNames))
                        #expect(sandboxNames.contains("capabilities"))
                        #expect(sandboxNames.contains("share_artifact"))
                        if autonomousEnabled {
                            #expect(sandboxNames.contains("sandbox_install"))
                            #expect(sandboxNames.contains("sandbox_secret_check"))
                            #expect(sandboxNames.contains("sandbox_secret_set"))
                            #expect(
                                sandboxNames.contains("sandbox_plugin_register")
                                    == pluginCreate
                            )
                            #expect(
                                sandboxNames.contains("sandbox_process")
                                    == backgroundEnabled
                            )
                        } else {
                            #expect(
                                sandboxNames.isDisjoint(
                                    with: ToolRegistry.sandboxControlPlaneToolNames
                                )
                            )
                        }

                        let nonSandboxNames = Set(
                            SystemPromptComposer.resolveTools(
                                snapshot: snapshot,
                                executionMode: .none
                            ).map(\.function.name)
                        )
                        #expect(
                            nonSandboxNames.isDisjoint(
                                with: ToolRegistry.sandboxControlPlaneToolNames
                            )
                        )

                        ToolRegistry.shared.unregisterAllSandboxTools()
                    }
                }
            }
        }
    }

    @Test("disabled sandbox controls cannot be restored by a loaded-tool name")
    func sandboxControlPlaneLoadedNameBypassFailsClosed() async {
        // Rewrites the shared sandbox tool registration: hold SandboxTestLock (see sandboxPreservesEnabled…).
        await SandboxTestLock.shared.run { @MainActor in
            let config = AutonomousExecConfig(
                enabled: true,
                pluginCreate: false,
                backgroundProcessEnabled: false
            )
            BuiltinSandboxTools.register(
                agentId: "control-plane-bypass",
                agentName: "control-plane-bypass",
                config: AutonomousExecConfig(
                    enabled: true,
                    pluginCreate: true,
                    backgroundProcessEnabled: true
                )
            )
            defer { ToolRegistry.shared.unregisterAllSandboxTools() }

            let names = Set(
                SystemPromptComposer.resolveTools(
                    snapshot: makeSnapshot(autonomousConfig: config),
                    executionMode: .sandbox,
                    additionalToolNames: [
                        "sandbox_exec",
                        "sandbox_plugin_register",
                        "sandbox_process",
                    ]
                ).map(\.function.name)
            )
            #expect(!names.contains("sandbox_exec"))
            #expect(!names.contains("sandbox_plugin_register"))
            #expect(!names.contains("sandbox_process"))
        }
    }

    @Test
    func vmBackgroundModeIncludesProcessControlAndBackgroundArgument() async {
        await withSandboxAgent(autonomous: true, backgroundProcesses: true) { agentId in
            withRegisteredSandboxBuiltins(backgroundProcesses: true) {
                withRegisteredFolderTools { _ in
                    let tools = SystemPromptComposer.resolveTools(
                        agentId: agentId,
                        executionMode: .sandbox,
                        query: "Start a background server and keep it running"
                    )
                    let unrelated = SystemPromptComposer.resolveTools(
                        agentId: agentId,
                        executionMode: .sandbox,
                        query: "Summarize the source tree"
                    )
                    let names = Set(tools.map(\.function.name))
                    #expect(names.contains("sandbox_process"))
                    #expect(
                        tools.map { $0.canonicalHashPayload() }
                            == unrelated.map { $0.canonicalHashPayload() }
                    )
                    let byName = Dictionary(
                        uniqueKeysWithValues: tools.map { ($0.function.name, $0) }
                    )
                    guard let shell = byName["shell_run"],
                        case .object(let schema)? = shell.function.parameters,
                        case .object(let properties)? = schema["properties"]
                    else {
                        Issue.record(
                            "shell_run should expose an object schema; names=\(tools.map(\.function.name))"
                        )
                        return
                    }
                    #expect(Set(properties.keys) == ["command", "timeout", "background"])
                }
            }
        }
    }

    @Test
    func vmDefaultKeepsBackgroundAffordancesHidden() async {
        await withSandboxAgent(autonomous: true) { agentId in
            withRegisteredSandboxBuiltins {
                withRegisteredFolderTools { _ in
                    let tools = SystemPromptComposer.resolveTools(
                        agentId: agentId,
                        executionMode: .sandbox
                    )
                    #expect(!tools.contains { $0.function.name == "sandbox_process" })
                    let byName = Dictionary(
                        uniqueKeysWithValues: tools.map { ($0.function.name, $0) }
                    )
                    guard let shell = byName["shell_run"],
                        case .object(let schema)? = shell.function.parameters,
                        case .object(let properties)? = schema["properties"]
                    else {
                        Issue.record(
                            "shell_run should expose an object schema; names=\(tools.map(\.function.name))"
                        )
                        return
                    }
                    #expect(Set(properties.keys) == ["command", "timeout"])
                }
            }
        }
    }

    @Test
    func compactWorkspaceSchemasKeepEveryPublicArgumentAndDocumentContract() async {
        await withSandboxAgent(autonomous: false) { agentId in
            withRegisteredFolderTools(hasOfficeDocuments: true) { folder in
                let tools = SystemPromptComposer.resolveTools(
                    agentId: agentId,
                    executionMode: .hostFolder(folder)
                )
                let byName = Dictionary(
                    uniqueKeysWithValues: tools.map { ($0.function.name, $0) }
                )

                func propertyNames(_ name: String) -> Set<String> {
                    guard let parameters = byName[name]?.function.parameters,
                        case .object(let schema) = parameters,
                        case .object(let properties)? = schema["properties"]
                    else {
                        Issue.record("\(name) should expose an object schema")
                        return []
                    }
                    return Set(properties.keys)
                }

                #expect(
                    propertyNames("file_read") == [
                        "path", "max_depth", "sheet_name", "start_line", "end_line",
                        "tail_lines", "max_chars", "max_rows", "max_columns", "mode", "paths", "pages",
                    ]
                )
                let readDescription = byName["file_read"]?.function.description ?? ""
                #expect(readDescription.contains("PowerPoint"))
                #expect(readDescription.contains("do not unzip"))
                #expect(
                    propertyNames("file_search") == [
                        "pattern", "path", "target", "file_pattern", "max_results", "offset",
                    ]
                )
                #expect(
                    propertyNames("file_write") == ["path", "content", "source_path", "mode", "dry_run"]
                )
                // Batch (`edits`) and `replace_all` forms must stay reachable
                // from the compact schema.
                #expect(
                    propertyNames("file_edit") == [
                        "path", "old_string", "new_string", "edits", "replace_all", "dry_run", "operations",
                    ]
                )
                #expect(propertyNames("shell_run") == ["command", "timeout"])
            }
        }
    }

    @Test
    func compactVMSchemaAdvertisesDocumentAndImageReads() async {
        // `/workspace` is a VirtioFS share of the container workspace, so
        // documents and images in the VM are served by the same host
        // extractors as a trusted folder (`WorkspaceShareRoute`). The VM
        // schema must advertise that instead of steering to shell
        // extraction.
        await withSandboxAgent(autonomous: true) { agentId in
            withRegisteredSandboxBuiltins {
                let tools = SystemPromptComposer.resolveTools(
                    agentId: agentId,
                    executionMode: .sandbox
                )
                let readDescription =
                    tools.first { $0.function.name == "file_read" }?.function.description ?? ""
                #expect(readDescription.contains("VM"))
                #expect(readDescription.contains("PDF"))
                #expect(readDescription.contains("images"))
                #expect(readDescription.contains("do not unzip"))
                #expect(!readDescription.contains("shell/code extraction"))
                #expect(!readDescription.lowercased().contains("raw text only"))

                let writeDescription =
                    tools.first { $0.function.name == "file_write" }?.function.description ?? ""
                #expect(writeDescription.contains(".xlsx"))
                #expect(writeDescription.contains(".docx"))
                #expect(writeDescription.contains("`.pptx` from Markdown"))

                var editProps: [String: JSONValue] = [:]
                if case .object(let schema)? = tools.first(where: { $0.function.name == "file_edit" })?
                    .function.parameters,
                    case .object(let properties)? = schema["properties"]
                {
                    editProps = properties
                }
                #expect(editProps["edits"] != nil)
                #expect(editProps["replace_all"] != nil)
                // `/workspace` documents are edited in place through the share, so the VM route
                // advertises `operations` and must not steer models into regenerating them.
                #expect(editProps["operations"] != nil)
                let editDescription = tools.first { $0.function.name == "file_edit" }?.function.description ?? ""
                #expect(editDescription.contains("`operations`"))
                #expect(!editDescription.contains("regenerate with file_write"))
                #expect(writeDescription.contains("formula"))
            }
        }
    }

    @Test
    func folderMode_compactSchemaAdvertisesInPlaceDocumentEdits() async {
        await withSandboxAgent(autonomous: false) { agentId in
            withRegisteredFolderTools(hasOfficeDocuments: true) { folder in
                let tools = SystemPromptComposer.resolveTools(
                    agentId: agentId,
                    executionMode: .hostFolder(folder)
                )
                func properties(_ name: String) -> [String: JSONValue] {
                    guard case .object(let schema)? = tools.first(where: { $0.function.name == name })?.function.parameters,
                        case .object(let props)? = schema["properties"]
                    else { return [:] }
                    return props
                }
                #expect(properties("file_edit")["operations"] != nil)
                #expect(properties("file_read")["mode"] != nil)
                let editDescription = tools.first { $0.function.name == "file_edit" }?.function.description ?? ""
                #expect(editDescription.contains("`operations`"))
                #expect(!editDescription.contains("regenerate with file_write"))
            }
        }
    }

    @Test
    func pureFolderMode_readToolDescriptionsHaveNoSandboxRoutingNote() async {
        // The routing note is combined-mode only — pure folder schemas must
        // not mention `/workspace/...` (there is no sandbox to route to).
        await withSandboxAgent(autonomous: false) { _ in
            withRegisteredFolderTools { folder in
                let specs = ToolRegistry.shared.alwaysLoadedSpecs(
                    mode: .hostFolder(folder)
                )
                let byName = Dictionary(
                    uniqueKeysWithValues: specs.map { ($0.function.name, $0) }
                )
                for readTool in ["file_read", "file_search"] {
                    let desc = byName[readTool]?.function.description ?? ""
                    #expect(!desc.contains("/workspace/"))
                }
                // `file_tree` no longer exists as a separate tool.
                #expect(byName["file_tree"] == nil)
                // `file_copy` is the tracked, undoable byte copy in folder
                // mode (host→host); its description must not frame it as a
                // sandbox bridge when no sandbox is attached.
                let copy = byName["file_copy"]
                #expect(copy != nil)
                let copyDescription = copy?.function.description ?? ""
                #expect(copyDescription.contains("/workspace/") == false)
            }
        }
    }

    @Test
    func fileCopyAndBackendExecAreHiddenFromVMContract() async {
        await withSandboxAgent(autonomous: true) { agentId in
            withRegisteredSandboxBuiltins {
                let names = Set(
                    SystemPromptComposer.resolveTools(
                        agentId: agentId,
                        executionMode: .sandbox
                    ).map { $0.function.name }
                )
                #expect(names.isSuperset(of: ToolRegistry.coreWorkspaceToolNames))
                #expect(names.contains("capabilities"))
                #expect(!names.contains("file_copy"))
                #expect(!names.contains("sandbox_exec"))
            }
        }
    }

    // MARK: - Lifecycle tool contract

    @Test
    func autoModeKeepsCompleteLifecycleContract() async {
        let modes: [ExecutionMode] = [.none]
        for mode in modes {
            await withSandboxAgent(autonomous: false) { agentId in
                let names = Set(
                    SystemPromptComposer.resolveTools(agentId: agentId, executionMode: mode)
                        .map { $0.function.name }
                )
                #expect(names.isSuperset(of: SystemPromptComposer.agentLoopToolNames))
                #expect(names.contains("get_current_time"))
            }
        }

        await withSandboxAgent(autonomous: true) { agentId in
            withRegisteredSandboxBuiltins {
                let names = Set(
                    SystemPromptComposer.resolveTools(agentId: agentId, executionMode: .sandbox(hostRead: nil))
                        .map { $0.function.name }
                )
                #expect(names.isSuperset(of: SystemPromptComposer.agentLoopToolNames))
                #expect(names.contains("get_current_time"))
            }
        }
    }

    @Test
    func defaultAgentGetsOnlyTheRoutingSurface() {
        let tools = SystemPromptComposer.resolveTools(
            snapshot: makeSnapshotForDefaultAgent(),
            executionMode: .none
        )
        let names = Set(tools.map { $0.function.name })
        #expect(names.isSubset(of: ToolRegistry.orchestratorAllowedToolNames))
        #expect(names.contains("clarify"))
        #expect(!names.contains("todo"))
        #expect(!names.contains("get_current_time"))
    }

    @Test
    func vmContractHasStableCoreOrderAndCapabilityGateway() async {
        await withSandboxAgent(autonomous: true) { agentId in
            withRegisteredSandboxBuiltins {
                let names = SystemPromptComposer.resolveTools(
                    agentId: agentId,
                    executionMode: .sandbox(hostRead: nil)
                ).map { $0.function.name }
                #expect(Set(names).isSuperset(of: ToolRegistry.coreWorkspaceToolNames))
                #expect(names.contains("capabilities"))
                #expect(
                    names.filter { ToolRegistry.coreWorkspaceToolNames.contains($0) }
                        == ["file_edit", "file_read", "file_search", "file_write", "shell_run"]
                )
            }
        }
    }

    // MARK: - Tools disabled

    @Test
    func toolsDisabled_returnsEmpty() async {
        await withSandboxAgent(autonomous: true) { agentId in
            withRegisteredSandboxBuiltins {
                let tools = SystemPromptComposer.resolveTools(
                    agentId: agentId,
                    executionMode: .sandbox(hostRead: nil),
                    toolsDisabled: true
                )
                #expect(tools.isEmpty)
            }
        }
    }

    // MARK: - Effective-query fallback

    @Test
    func resolveEffectiveQuery_prefersExplicitQuery() {
        let messages: [ChatMessage] = [
            ChatMessage(role: "user", content: "old question")
        ]
        let resolved = SystemPromptComposer.resolveEffectiveQuery(
            query: "fresh question",
            messages: messages
        )
        #expect(resolved == "fresh question")
    }

    @Test
    func resolveEffectiveQuery_fallsBackToLastUserMessageWhenQueryEmpty() {
        let messages: [ChatMessage] = [
            ChatMessage(role: "user", content: "first"),
            ChatMessage(role: "assistant", content: "ok"),
            ChatMessage(role: "user", content: "second"),
        ]
        let resolved = SystemPromptComposer.resolveEffectiveQuery(
            query: "",
            messages: messages
        )
        #expect(resolved == "second")
    }

    @Test
    func resolveEffectiveQuery_searchesADelegatedTaskWithoutItsContract() {
        let prompt = AgentDelegationDispatcher.delegatedPrompt(input: "Explain the word lantern.")
        #expect(
            SystemPromptComposer.resolveEffectiveQuery(query: prompt, messages: []) == "Explain the word lantern.")
        #expect(
            SystemPromptComposer.resolveEffectiveQuery(
                query: "", messages: [ChatMessage(role: "user", content: prompt)]) == "Explain the word lantern.")
    }

    @Test
    func resolveEffectiveQuery_returnsEmptyWhenNothingAvailable() {
        let resolved = SystemPromptComposer.resolveEffectiveQuery(
            query: "",
            messages: []
        )
        #expect(resolved.isEmpty)
    }

    // MARK: - additionalToolNames

    @Test
    func resolveTools_autoMode_mergesAdditionalToolNames() async {
        await withSandboxAgent(autonomous: false) { agentId in
            // share_artifact is a built-in always-loaded tool; ask the
            // resolver to also include `search_memory` via additionalToolNames
            // and verify the union has no duplicates (search_memory is already
            // a built-in but additional should still be a no-op merge).
            let tools = SystemPromptComposer.resolveTools(
                agentId: agentId,
                executionMode: .none,
                additionalToolNames: ["search_memory"]
            )
            let names = tools.map { $0.function.name }
            #expect(names.contains("search_memory"))
            #expect(Set(names).count == names.count)
        }
    }

    // MARK: - Per-agent built-in tool gates

    /// With default agent settings (every feature gate off, including the
    /// self-scheduling opt-in) the `render_chart` / `speak` / `search_memory`
    /// built-ins and the scheduler trio are all stripped from the auto-mode
    /// schema — that's the lean default surface.
    @Test
    func autoMode_stripsGatedBuiltInsByDefault() async {
        await withSandboxAgent(autonomous: false) { agentId in
            let names = Set(
                SystemPromptComposer.resolveTools(agentId: agentId, executionMode: .none)
                    .map { $0.function.name }
            )
            #expect(!names.contains("render_chart"))
            #expect(!names.contains("speak"))
            #expect(!names.contains("search_memory"))
            // Self-scheduling defaults off → scheduler trio stripped.
            #expect(!names.contains("schedule_next_run"))
            #expect(!names.contains("cancel_next_run"))
            #expect(!names.contains("notify"))
        }
    }

    /// Enabling each per-agent gate surfaces the matching built-in; the
    /// self-scheduling opt-in surfaces the scheduler trio independently of
    /// the schedule-mode picker.
    @Test
    func autoMode_includesGatedBuiltInsWhenEnabled() async {
        await withSandboxAgent(autonomous: false) { agentId in
            let manager = AgentManager.shared
            guard var agent = manager.agent(for: agentId) else {
                Issue.record("agent vanished")
                return
            }
            agent.settings.renderChartEnabled = true
            agent.settings.speakEnabled = true
            agent.settings.searchMemoryEnabled = true
            agent.settings.selfSchedulingEnabled = true
            manager.update(agent)

            let names = Set(
                SystemPromptComposer.resolveTools(agentId: agentId, executionMode: .none)
                    .map { $0.function.name }
            )
            #expect(names.contains("render_chart"))
            #expect(names.contains("speak"))
            #expect(names.contains("search_memory"))
            // Self-scheduling on → scheduler trio present.
            #expect(names.contains("schedule_next_run"))
            #expect(names.contains("cancel_next_run"))
            #expect(names.contains("notify"))
        }
    }

    /// The self-scheduling gate is decoupled from the schedule-mode picker:
    /// an ambient-mode agent that hasn't opted into self-scheduling still has
    /// the scheduler trio stripped.
    @Test
    func autoMode_scheduleModeDoesNotImplySelfScheduling() async {
        await withSandboxAgent(autonomous: false) { agentId in
            let manager = AgentManager.shared
            guard var agent = manager.agent(for: agentId) else {
                Issue.record("agent vanished")
                return
            }
            agent.settings.schedule = AgentScheduleSettings.defaults(for: .ambient)
            agent.settings.selfSchedulingEnabled = false
            manager.update(agent)

            let names = Set(
                SystemPromptComposer.resolveTools(agentId: agentId, executionMode: .none)
                    .map { $0.function.name }
            )
            #expect(!names.contains("schedule_next_run"))
            #expect(!names.contains("cancel_next_run"))
            #expect(!names.contains("notify"))
        }
    }

    // MARK: - Delegation gates (spawn / image — per-capability, per-agent)

    /// Run `body` in an isolated subagent-store sandbox with a default global
    /// config, then reset. There is no master switch anymore; delegation
    /// visibility is driven entirely by the per-agent snapshot in `resolveTools`.
    /// Mirrors `SubagentToolAvailabilityTests`' cross-suite lock so the global
    /// config stays stable while we read the delegation-gated schema.
    private func withSubagentSandbox(_ body: @MainActor @Sendable () async -> Void) async {
        let lease = await acquireSubagentStoreSandbox("composer-delegation")
        defer { lease.release() }
        await ServerConfigStoreTestLock.shared.run {
            let previousRuntimeDirectory = ServerRuntimeSettingsStore.overrideDirectory
            ServerRuntimeSettingsStore.overrideDirectory = lease.sandbox
            ServerRuntimeSettingsStore.invalidateSnapshot()
            defer {
                ServerRuntimeSettingsStore.overrideDirectory = previousRuntimeDirectory
                ServerRuntimeSettingsStore.invalidateSnapshot()
            }
            saveServerBatchLimit(3)
            SubagentConfigurationStore.save(SubagentConfiguration())
            await body()
        }
    }

    private func saveServerBatchLimit(_ value: Int) {
        var settings = ServerRuntimeSettingsStore.snapshot()
        settings.concurrency.maxConcurrentSequences = value
        ServerRuntimeSettingsStore.save(settings)
    }

    /// A custom agent surfaces `image` purely on its OWN `imageEnabled` toggle,
    /// independent of spawn — `image` is its own per-agent flag now, and
    /// `resolveTools` resolves each delegation capability separately.
    @Test
    func autoMode_customAgentSurfacesImageIndependentlyOfSpawn() async {
        await withSubagentSandbox {
            // A ready edit-capable model is installed, so `image` surfaces.
            withSeededPickerItems([readyImageItem(edit: true)]) {
                let names = Set(
                    SystemPromptComposer.resolveTools(
                        snapshot: makeSnapshot(imageEnabled: true),
                        executionMode: .none
                    ).map { $0.function.name }
                )
                #expect(names.contains("image"))
                // No spawn toggle / list → spawn stays hidden even though image is on.
                #expect(!names.contains("spawn_agent"))
                #expect(!names.contains("spawn_model"))
                #expect(!names.contains("spawn_batch"))
            }
        }
    }

    /// Installed-capability gate: with the image toggle on but NO ready image
    /// model on device, `image` must stay out of the schema entirely — the
    /// model is never offered an image capability the runtime can't satisfy.
    @Test
    func autoMode_imageWithheldWhenNoImageModelInstalled() async {
        await withSubagentSandbox {
            withSeededPickerItems([]) {
                let names = Set(
                    SystemPromptComposer.resolveTools(
                        snapshot: makeSnapshot(imageEnabled: true),
                        executionMode: .none
                    ).map { $0.function.name }
                )
                #expect(!names.contains("image"))
            }
        }
    }

    /// With a generation model but NO ready edit model, `image` surfaces but as
    /// the generation-only variant: the edit-only `source_paths` / `strength`
    /// fields are absent so the model can't request an edit it can't run.
    @Test
    func autoMode_imageSchemaIsGenerationOnlyWhenNoEditModel() async {
        await withSubagentSandbox {
            withSeededPickerItems([readyImageItem(edit: false)]) {
                let tools = SystemPromptComposer.resolveTools(
                    snapshot: makeSnapshot(imageEnabled: true),
                    executionMode: .none
                )
                #expect(tools.contains { $0.function.name == "image" })
                let props = imageParameterNames(tools)
                #expect(props.contains("prompt"))
                #expect(!props.contains("source_paths"))
                #expect(!props.contains("strength"))
            }
        }
    }

    /// With a ready edit model installed, `image` keeps its full schema: the
    /// edit affordance (`source_paths`) is present.
    @Test
    func autoMode_imageSchemaIsFullWhenEditModelReady() async {
        await withSubagentSandbox {
            withSeededPickerItems([readyImageItem(edit: true)]) {
                let tools = SystemPromptComposer.resolveTools(
                    snapshot: makeSnapshot(imageEnabled: true),
                    executionMode: .none
                )
                let props = imageParameterNames(tools)
                #expect(props.contains("prompt"))
                #expect(props.contains("source_paths"))
            }
        }
    }

    /// A custom agent surfaces `run_workflow` only with its own toggle AND a
    /// non-empty per-agent agent list; `image` stays hidden when its own
    /// toggle is off. There is no other delegation tool.
    @Test
    func autoMode_customAgentSurfacesDelegationOnlyWithToggleAndTargets() async {
        await withSubagentSandbox {
            let helperID = UUID(uuidString: "40000000-0000-4000-8000-000000000001")!
            let helper = Agent(id: helperID, name: "Description fixture", description: "Handles independent test tasks.")
            AgentManager.shared.add(helper)
            let tools = SystemPromptComposer.resolveTools(
                snapshot: makeSnapshot(
                    spawnDelegationEnabled: true,
                    spawnableAgentIDs: [helperID]
                ),
                executionMode: .none,
                spawnTargets: runnableTargets([helper])
            )
            let withAgents = Set(tools.map { $0.function.name })
            #expect(withAgents.contains(RunWorkflowTool.toolName))
            #expect(!withAgents.contains("spawn_agent"))
            #expect(!withAgents.contains("spawn_model"))
            #expect(!withAgents.contains("spawn_batch"))
            #expect(!withAgents.contains("image"))
            #expect(delegationEnum(tools) == [helper.name])

            // A delegated session never hands work on.
            let delegated = ChatExecutionContext.$currentSessionSource.withValue(.delegation) {
                SystemPromptComposer.resolveTools(
                    snapshot: makeSnapshot(spawnDelegationEnabled: true, spawnableAgentIDs: [helperID]),
                    executionMode: .none,
                    spawnTargets: runnableTargets([helper])
                )
            }
            #expect(!delegated.contains { $0.function.name == RunWorkflowTool.toolName })

            // Toggle on but the list is empty → nothing to delegate to → hidden.
            let noTargets = Set(
                SystemPromptComposer.resolveTools(
                    snapshot: makeSnapshot(
                        spawnDelegationEnabled: true,
                        spawnableAgentIDs: []
                    ),
                    executionMode: .none
                ).map { $0.function.name }
            )
            #expect(!noTargets.contains(RunWorkflowTool.toolName))
            _ = await AgentManager.shared.delete(id: helperID)
        }
    }

    @Test("frozen delegation schema stays byte-stable while launcher settings are unchanged")
    func frozenDelegationSchemaIsStableForUnchangedSettings() async {
        await withSubagentSandbox {
            let manager = AgentManager.shared
            let worker = Agent(
                name: "Frozen delegation target",
                description: "Handles a stable delegated task.",
                defaultModel: "local/frozen-agent-model",
                autonomousExec: AutonomousExecConfig(enabled: false)
            )
            manager.add(worker)
            let config = SubagentConfiguration(
                spawnableAgentIDs: [worker.id],
                budgets: SubagentBudgets(maxParallelSpawns: 4)
            )
            saveServerBatchLimit(4)
            SubagentConfigurationStore.save(config)

            let snapshot = makeSnapshot(spawnDelegationEnabled: true, spawnableAgentIDs: [worker.id])
            let first = SystemPromptComposer.resolveTools(
                snapshot: snapshot,
                executionMode: .none,
                spawnTargets: runnableTargets([worker])
            )
            let frozenFollowup = SystemPromptComposer.resolveTools(
                snapshot: snapshot,
                executionMode: .none,
                frozenAlwaysLoadedNames: Set(first.map(\.function.name)),
                frozenToolSpecs: first,
                spawnTargets: runnableTargets([worker])
            )

            #expect(delegationEnum(first) == ["Frozen delegation target"])
            #expect(delegationEnum(first) == delegationEnum(frozenFollowup))
            #expect(
                PromptPrefixHasher.hash(systemContent: "prefix", tools: first)
                    == PromptPrefixHasher.hash(
                        systemContent: "prefix",
                        tools: frozenFollowup
                    )
            )
            _ = await manager.delete(id: worker.id)
        }
    }

    @Test("repairing the first runnable target adds delegation to a frozen conversation")
    func repairedTargetJoinsFrozenConversation() async {
        await withSubagentSandbox {
            let manager = AgentManager.shared
            var worker = Agent(
                name: "Legacy routing worker", description: "",
                defaultModel: "local/repair-worker-model",
                autonomousExec: AutonomousExecConfig(enabled: false)
            )
            manager.add(worker)
            let snapshot = makeSnapshot(spawnDelegationEnabled: true, spawnableAgentIDs: [worker.id])
            let first = SystemPromptComposer.resolveTools(
                snapshot: snapshot, executionMode: .none, spawnTargets: runnableTargets([])
            )
            #expect(!first.contains { $0.function.name == RunWorkflowTool.toolName })
            worker.description = "Checks arithmetic when a separate numerical review is requested."
            manager.update(worker)
            let repaired = SystemPromptComposer.resolveTools(
                snapshot: snapshot, executionMode: .none,
                frozenAlwaysLoadedNames: Set(first.map(\.function.name)),
                frozenToolSpecs: first, spawnTargets: runnableTargets([worker])
            )
            #expect(delegationEnum(repaired) == [worker.name])
            let unavailableAgain = SystemPromptComposer.resolveTools(
                snapshot: snapshot, executionMode: .none,
                frozenAlwaysLoadedNames: Set(repaired.map(\.function.name)),
                frozenToolSpecs: repaired, spawnTargets: runnableTargets([])
            )
            #expect(!unavailableAgain.contains { $0.function.name == RunWorkflowTool.toolName })
            _ = await manager.delete(id: worker.id)
        }
    }

    /// Descriptions live in the prompt's delegation section, so editing one
    /// leaves the schema (names only) byte-stable.
    @Test("description edits leave the frozen delegation schema byte-stable")
    func descriptionEditKeepsFrozenDelegationSchema() async {
        await withSubagentSandbox {
            let manager = AgentManager.shared
            var worker = Agent(
                name: "Stable identity worker",
                description: "Reviews provided source code.",
                defaultModel: "local/description-edit-model",
                autonomousExec: AutonomousExecConfig(enabled: false)
            )
            manager.add(worker)
            let snapshot = makeSnapshot(spawnDelegationEnabled: true, spawnableAgentIDs: [worker.id])
            let first = SystemPromptComposer.resolveTools(
                snapshot: snapshot, executionMode: .none, spawnTargets: runnableTargets([worker])
            )
            worker.description = "Checks documentation against supplied sources."
            manager.update(worker)
            let refreshed = SystemPromptComposer.resolveTools(
                snapshot: snapshot, executionMode: .none,
                frozenAlwaysLoadedNames: Set(first.map(\.function.name)),
                frozenToolSpecs: first, spawnTargets: runnableTargets([worker])
            )
            #expect(delegationEnum(first) == [worker.name])
            #expect(delegationEnum(refreshed) == delegationEnum(first))
            #expect(
                PromptPrefixHasher.hash(systemContent: "prefix", tools: first)
                    == PromptPrefixHasher.hash(systemContent: "prefix", tools: refreshed)
            )
            _ = await manager.delete(id: worker.id)
        }
    }

    @Test("current delegation constraints override stale frozen delegation schemas")
    func currentDelegationConstraintsOverrideFrozenSpecs() async {
        await withSubagentSandbox {
            let manager = AgentManager.shared
            let oldAgent = Agent(
                name: "Stale delegation target",
                description: "Handles the previously allowed task.",
                defaultModel: "local/old-agent-model",
                autonomousExec: AutonomousExecConfig(enabled: false)
            )
            let newAgent = Agent(
                name: "Fresh delegation target",
                description: "Handles the newly allowed task.",
                defaultModel: "local/new-agent-model",
                autonomousExec: AutonomousExecConfig(enabled: false)
            )
            manager.add(oldAgent)
            manager.add(newAgent)
            let original = SubagentConfiguration(
                spawnableAgentIDs: [oldAgent.id],
                budgets: SubagentBudgets(maxParallelSpawns: 2)
            )
            saveServerBatchLimit(2)
            SubagentConfigurationStore.save(original)

            let launcherId = UUID()
            let frozen = SystemPromptComposer.resolveTools(
                snapshot: makeSnapshot(
                    agentId: launcherId, spawnDelegationEnabled: true, spawnableAgentIDs: [oldAgent.id]),
                executionMode: .none,
                spawnTargets: runnableTargets([oldAgent])
            )
            #expect(delegationEnum(frozen) == ["Stale delegation target"])

            let updated = SubagentConfiguration(
                spawnableAgentIDs: [newAgent.id],
                budgets: SubagentBudgets(maxParallelSpawns: 6, maxRemoteParallelSpawns: 3)
            )
            saveServerBatchLimit(6)
            SubagentConfigurationStore.save(updated)

            let refreshed = SystemPromptComposer.resolveTools(
                snapshot: makeSnapshot(
                    agentId: launcherId, spawnDelegationEnabled: true, spawnableAgentIDs: [newAgent.id]),
                executionMode: .none,
                frozenAlwaysLoadedNames: Set(frozen.map(\.function.name)),
                frozenToolSpecs: frozen,
                spawnTargets: runnableTargets([newAgent])
            )

            #expect(delegationEnum(refreshed) == ["Fresh delegation target"])
            #expect(
                PromptPrefixHasher.hash(systemContent: "prefix", tools: refreshed)
                    != PromptPrefixHasher.hash(systemContent: "prefix", tools: frozen)
            )
            _ = await manager.delete(id: oldAgent.id)
            _ = await manager.delete(id: newAgent.id)
        }
    }

    @Test("legacy snapshots use Server concurrency instead of a stale Spawn mirror")
    func legacySnapshotFallbackUsesCanonicalServerBatchLimit() async {
        await withSubagentSandbox {
            let researcherID = Agent.builtInAgents.first!.id
            saveServerBatchLimit(2)
            SubagentConfigurationStore.save(
                SubagentConfiguration(
                    spawnableAgentIDs: [researcherID],
                    budgets: SubagentBudgets(maxParallelSpawns: 7)
                )
            )

            // Server concurrency (2) wins over the stale Spawn mirror (7) for
            // the local lane; the remote lane keeps its own default ceiling.
            let limits = SpawnFanOutPolicy.effectiveFanOutLimits(
                scope: SubagentScope(sessionId: "s", toolCallId: "t", agentId: Agent.defaultId))
            #expect(limits.local == 2)
            #expect(limits.remote == SubagentBudgets.defaultMaxRemoteParallelSpawns)
        }
    }

    /// Off-by-default now lives at the per-agent level (there is no master kill
    /// switch): a custom agent that opted into nothing surfaces no delegation
    /// tools — even when the main chat's OWN pool / image switch are populated,
    /// they must not leak to another agent.
    @Test
    func autoMode_customAgentWithNoOptInHidesAllDelegationTools() async {
        let lease = await acquireSubagentStoreSandbox("composer-no-optin")
        defer { lease.release() }
        SubagentConfigurationStore.save(
            SubagentConfiguration(spawnableAgentIDs: [UUID()])
        )
        let names = Set(
            SystemPromptComposer.resolveTools(
                snapshot: makeSnapshot(
                    spawnDelegationEnabled: false,
                    imageEnabled: false,
                    spawnableAgentIDs: []
                ),
                executionMode: .none
            ).map { $0.function.name }
        )
        #expect(!names.contains("image"))
        #expect(!names.contains("spawn_agent"))
        #expect(!names.contains("spawn_model"))
        #expect(!names.contains("spawn_batch"))
    }

    // MARK: - canonicalToolOrder

    @Test
    func canonicalToolOrder_isStableAcrossInvocations() async {
        await withSandboxAgent(autonomous: true) { agentId in
            withRegisteredSandboxBuiltins {
                // Two compositions with identical inputs must return the
                // exact same tool ordering — that's what makes the rendered
                // <tools> block byte-stable across sends.
                let a = SystemPromptComposer.resolveTools(agentId: agentId, executionMode: .sandbox(hostRead: nil))
                let b = SystemPromptComposer.resolveTools(agentId: agentId, executionMode: .sandbox(hostRead: nil))
                let aNames = a.map { $0.function.name }
                let bNames = b.map { $0.function.name }
                #expect(aNames == bNames)

                // Sandbox built-ins must come first, capability tools next.
                if let firstSandbox = aNames.firstIndex(where: { $0.hasPrefix("sandbox_") }),
                    let firstCapability = aNames.firstIndex(of: "capabilities_discover")
                {
                    #expect(firstSandbox < firstCapability)
                }
            }
        }
    }

    @Test("web search alone exposes retrieval — no charts required")
    func webSearchAloneExposesSearchAndExtract() {
        // The discovery→retrieval transition advertised inside `web_search`
        // results must be callable on turn 1. Retrieval used to be composed
        // in only for Charts+Web or the orchestrator; ordinary web-enabled
        // chat got discovery alone, and models either rephrased the same
        // query in a loop or hallucinated a fetch tool (`web_fetch`).
        let tools = SystemPromptComposer.resolveTools(
            snapshot: makeSnapshot(webSearchEnabled: true),
            executionMode: .none,
            query: "What changed in the latest mlx release?"
        )
        let names = Set(tools.map(\.function.name))
        #expect(names.contains("web_search"))
        #expect(names.contains("search_and_extract"))

        // And the web gate still strips BOTH halves when off.
        let withoutWeb = SystemPromptComposer.resolveTools(
            snapshot: makeSnapshot(webSearchEnabled: false),
            executionMode: .none,
            query: "What changed in the latest mlx release?"
        )
        let namesWithoutWeb = Set(withoutWeb.map(\.function.name))
        #expect(!namesWithoutWeb.contains("web_search"))
        #expect(!namesWithoutWeb.contains("search_and_extract"))
    }

    // MARK: - Code-Only Workspace Lean Tool Surface

    @Test("code-only host folder defers non-coding & secondary folder tools and trims Office schemas")
    func codeOnlyWorkspaceDefersNonCodingToolsAndTrimsOfficeSchemas() {
        withRegisteredFolderTools(projectType: .python, hasOfficeDocuments: false) { folder in
            #expect(folder.isCodeOnlyWorkspace)
            let snapshot = makeSnapshot(webSearchEnabled: true, artifactsEnabled: true)
            let tools = SystemPromptComposer.resolveTools(
                snapshot: snapshot,
                executionMode: .hostFolder(folder),
                query: "Fix the failing pytest cases in solver.py"
            )
            let byName = Dictionary(uniqueKeysWithValues: tools.map { ($0.function.name, $0) })
            let names = Set(byName.keys)

            // Core coding tools remain eager.
            #expect(names.isSuperset(of: ToolRegistry.coreWorkspaceToolNames))
            #expect(names.contains("capabilities"))

            // Non-coding built-ins and secondary folder history/copy tools are deferred.
            for deferred in [
                "web_search", "search_and_extract", "share_artifact",
                "file_copy", "file_undo", "file_operation_history",
            ] {
                #expect(!names.contains(deferred), "expected \(deferred) deferred on code-only workspace")
            }

            // Office/PDF schema bloat is trimmed from file_read, file_write, file_edit.
            func propertyNames(_ name: String) -> Set<String> {
                guard case .object(let schema)? = byName[name]?.function.parameters,
                    case .object(let props)? = schema["properties"]
                else { return [] }
                return Set(props.keys)
            }
            #expect(propertyNames("file_edit") == ["path", "old_string", "new_string", "edits", "replace_all", "dry_run"])
            #expect(propertyNames("file_read") == ["path", "paths", "max_depth", "start_line", "end_line", "tail_lines", "max_chars"])
            #expect(propertyNames("file_write") == ["path", "content", "mode", "dry_run"])

            // Lean tool surface stays well below 2,300 tokens so the full
            // first-step prompt + tools lands <= 3,000 tokens.
            let estimatedTokens = ToolRegistry.shared.totalEstimatedTokens(for: tools)
            #expect(estimatedTokens <= 2300, "code-only tool surface estimated \(estimatedTokens) tokens")

            // Query-invariant and byte-stable across unrelated queries.
            let otherQuery = SystemPromptComposer.resolveTools(
                snapshot: snapshot,
                executionMode: .hostFolder(folder),
                query: "Search the web for Python 3.13 typing docs"
            )
            #expect(tools.map { $0.canonicalHashPayload() } == otherQuery.map { $0.canonicalHashPayload() })

            // Folder prompt omits Office-doc / copy / undo / share_artifact prose.
            let folderSection = SystemPromptTemplates.folderContext(from: folder, toolNames: names)
            #expect(!folderSection.contains("file_operation_history"))
            #expect(!folderSection.contains("file_undo"))
            #expect(!folderSection.contains("file_copy"))
            #expect(!folderSection.contains("share_artifact"))
            #expect(!folderSection.contains(".docx"))
        }
    }

    @Test("code-only workspace restores paired web tools and full document schemas on explicit load")
    func codeOnlyWorkspaceRestoresDeferredToolsOnDemand() {
        withRegisteredFolderTools(projectType: .swift, hasOfficeDocuments: false) { folder in
            let snapshot = makeSnapshot(webSearchEnabled: true, artifactsEnabled: true)
            let loaded = SystemPromptComposer.resolveTools(
                snapshot: snapshot,
                executionMode: .hostFolder(folder),
                additionalToolNames: ["web_search", "share_artifact", "file_undo", "file_edit"]
            )
            let byName = Dictionary(uniqueKeysWithValues: loaded.map { ($0.function.name, $0) })
            let names = Set(byName.keys)

            // Paired-web invariant: loading web_search restores search_and_extract too.
            #expect(names.contains("web_search"))
            #expect(names.contains("search_and_extract"))
            #expect(names.contains("share_artifact"))
            #expect(names.contains("file_undo"))

            // Explicit file_edit load upgrades to the full document-capable schema.
            if case .object(let schema)? = byName["file_edit"]?.function.parameters,
                case .object(let props)? = schema["properties"]
            {
                #expect(props["operations"] != nil)
            } else {
                Issue.record("expected object parameters on upgraded file_edit")
            }

            // Without webSearchEnabled, passing web_search does not auto-pair search_and_extract.
            let closedWeb = SystemPromptComposer.resolveTools(
                snapshot: makeSnapshot(webSearchEnabled: false, artifactsEnabled: false),
                executionMode: .hostFolder(folder),
                additionalToolNames: ["web_search"]
            )
            let closedNames = Set(closedWeb.map(\.function.name))
            #expect(!closedNames.contains("search_and_extract"))
            #expect(!closedNames.contains("share_artifact"))
        }
    }

    @Test("capabilities load pairs web_search + search_and_extract and gates folder history tools")
    func capabilityToolsLoadsWorkspaceDeferredToolsSafely() async throws {
        await SandboxTestLock.runWithStoragePaths {
            FolderToolManager.shared.ensureFolderToolsRegistered()
            var agent = Agent(name: "DeferredLoadProbe-\(UUID().uuidString.prefix(6))")
            agent.settings.webSearchEnabled = true
            agent.settings.artifactsEnabled = true
            agent.settings.workingFolderReadOnly = false
            AgentManager.shared.add(agent)
            defer { Task { _ = await AgentManager.shared.delete(id: agent.id) } }

            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("osaurus-deferred-cap-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let buffer = CapabilityLoadBuffer()
            let webResult = try? await ChatExecutionContext.$currentAgentId.withValue(agent.id) {
                try await ChatExecutionContext.$currentFolderRoot.withValue(root) {
                    try await CapabilityLoadBuffer.$overrideForTests.withValue(buffer) {
                        try await CapabilitiesTool(agentId: agent.id).execute(
                            argumentsJSON: #"{"ids":["tool/web_search"]}"#
                        )
                    }
                }
            }
            #expect(webResult?.contains("web_search") == true)
            #expect(webResult?.contains("search_and_extract") == true)
            let loadedWeb = Set(await buffer.drain().map(\.function.name))
            #expect(loadedWeb.contains("web_search"))
            #expect(loadedWeb.contains("search_and_extract"))

            let undoResult = try? await ChatExecutionContext.$currentAgentId.withValue(agent.id) {
                try await ChatExecutionContext.$currentFolderRoot.withValue(root) {
                    try await CapabilityLoadBuffer.$overrideForTests.withValue(buffer) {
                        try await CapabilitiesTool(agentId: agent.id).execute(
                            argumentsJSON: #"{"ids":["tool/file_undo"]}"#
                        )
                    }
                }
            }
            #expect(undoResult?.contains("file_undo") == true)
            let loadedUndo = Set(await buffer.drain().map(\.function.name))
            #expect(loadedUndo.contains("file_undo"))

            // Without a folder attached, file_undo refuses to load.
            let noFolderResult = try? await ChatExecutionContext.$currentAgentId.withValue(agent.id) {
                try await ChatExecutionContext.$currentFolderRoot.withValue(nil) {
                    try await CapabilityLoadBuffer.$overrideForTests.withValue(buffer) {
                        try await CapabilitiesTool(agentId: agent.id).execute(
                            argumentsJSON: #"{"ids":["tool/file_undo"]}"#
                        )
                    }
                }
            }
            #expect(noFolderResult?.contains("writable working folder") == true)
            #expect(await buffer.drain().isEmpty)

            // When webSearchEnabled / artifactsEnabled are off on an agent,
            // capabilities fails closed and refuses to load them.
            var disabledAgent = Agent(name: "DeferredDisabledProbe-\(UUID().uuidString.prefix(6))")
            disabledAgent.settings.webSearchEnabled = false
            disabledAgent.settings.artifactsEnabled = false
            AgentManager.shared.add(disabledAgent)
            defer { Task { _ = await AgentManager.shared.delete(id: disabledAgent.id) } }

            let disabledWebResult = try? await ChatExecutionContext.$currentAgentId.withValue(disabledAgent.id) {
                try await ChatExecutionContext.$currentFolderRoot.withValue(root) {
                    try await CapabilityLoadBuffer.$overrideForTests.withValue(buffer) {
                        try await CapabilitiesTool(agentId: disabledAgent.id).execute(
                            argumentsJSON: #"{"ids":["tool/web_search","tool/share_artifact"]}"#
                        )
                    }
                }
            }
            #expect(disabledWebResult?.contains("gated built-in") == true)
            #expect(await buffer.drain().isEmpty)
        }
    }

    @Test("deferred code-workspace tools are found by search and list, and reported loadable")
    func deferredWorkspaceToolsAreDiscoverable() async throws {
        await SandboxTestLock.runWithStoragePaths {
            FolderToolManager.shared.ensureFolderToolsRegistered()
            var agent = Agent(name: "DeferredDiscovery-\(UUID().uuidString.prefix(6))")
            agent.settings.webSearchEnabled = true
            agent.settings.artifactsEnabled = true
            agent.settings.workingFolderReadOnly = false
            AgentManager.shared.add(agent)
            defer { Task { _ = await AgentManager.shared.delete(id: agent.id) } }
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("osaurus-deferred-discovery-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let folder = FolderContext(
                rootPath: root, projectType: .python, tree: "./\ncalc.py", manifest: nil,
                gitStatus: nil, isGitRepo: false, hasSourceCodeFiles: true)
            let lean = await MainActor.run {
                SystemPromptComposer.resolveTools(agentId: agent.id, executionMode: .hostFolder(folder))
            }
            let leanNames = Set(lean.map(\.function.name))
            #expect(!leanNames.contains("share_artifact"))
            let scope = ToolExecutionScope(exposed: lean)

            let agentId = agent.id
            @Sendable func run(_ json: String) async -> String {
                let envelope =
                    (try? await ChatExecutionContext.$currentAgentId.withValue(agentId) {
                        try await ChatExecutionContext.$currentFolderRoot.withValue(root) {
                            try await ChatExecutionContext.$toolExecutionScope.withValue(scope) {
                                try await CapabilitiesTool(agentId: agentId).execute(argumentsJSON: json)
                            }
                        }
                    }) ?? ""
                guard let data = envelope.data(using: .utf8),
                    let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let result = object["result"] as? [String: Any],
                    let text = result["text"] as? String
                else { return envelope }
                return text
            }

            // T6: the exact name used to return "No additional enabled capabilities".
            let byName = await run(#"{"query":"share_artifact"}"#)
            #expect(byName.contains("tool/share_artifact"), "got: \(byName)")
            #expect(byName.contains("loadable_via_capabilities"), "got: \(byName)")
            #expect(!byName.contains("No additional enabled capabilities"), "got: \(byName)")
            // Runtime-managed tools are never indexed; aliases still find them.
            let undo = await run(#"{"query":"undo my last change"}"#)
            #expect(undo.contains("tool/file_undo"), "got: \(undo)")
            let web = await run(#"{"query":"web search"}"#)
            #expect(web.contains("tool/web_search"), "got: \(web)")
            let copy = await run(#"{"query":"duplicate a file"}"#)
            #expect(copy.contains("tool/file_copy"), "got: \(copy)")

            let buffer = CapabilityLoadBuffer()
            let loaded = await CapabilityLoadBuffer.$overrideForTests.withValue(buffer) {
                await run(#"{"ids":["tool/file_copy"]}"#)
            }
            #expect(loaded.contains("'file_copy' loaded"), "got: \(loaded)")
            #expect(!loaded.contains("capabilities or capabilities"), "got: \(loaded)")

            let listed = await run(#"{"list":"enabled"}"#)
            #expect(listed.contains("<Deferred in this workspace>"), "got: \(listed)")
            for name in ["web_search", "share_artifact", "file_undo", "file_operation_history", "file_copy"] {
                #expect(listed.contains("tool/\(name)"), "\(name) missing from list: \(listed)")
            }

            // Live Raptor run: the id `tool/web_search` came back as the
            // function name `tool_web_search`. It must get the load hint, not
            // an opaque "not available".
            for guessed in ["tool_web_search", "tool/web_search"] {
                let refusal =
                    (try? await ChatExecutionContext.$currentAgentId.withValue(agentId) {
                        try await ChatExecutionContext.$currentFolderRoot.withValue(root) {
                            try await ChatExecutionContext.$toolExecutionScope.withValue(scope) {
                                try await ToolRegistry.shared.execute(name: guessed, argumentsJSON: #"{"query":"x"}"#)
                            }
                        }
                    }) ?? ""
                let object =
                    refusal.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }
                    as? [String: Any]
                let message = object?["message"] as? String ?? ""
                #expect(message.contains(#"ids: ["tool/web_search"]"#), "\(guessed) got: \(refusal)")
                #expect(object?["retryable"] as? Bool == true, "\(guessed) got: \(refusal)")
            }

            await ChatExecutionContext.$currentAgentId.withValue(agent.id) {
                await ChatExecutionContext.$currentFolderRoot.withValue(root) {
                    await MainActor.run {
                        let availability = ToolRegistry.shared.availability(
                            forTool: "share_artifact", selectedPreflightNames: leanNames)
                        #expect(availability.reasonCodes == [.loadableViaCapabilitiesLoad])
                        let undoAvailability = ToolRegistry.shared.availability(
                            forTool: "file_undo", selectedPreflightNames: leanNames)
                        #expect(undoAvailability.reasonCodes == [.loadableViaCapabilitiesLoad])
                        let recovery = ToolRegistry.shared.announcedToolCallRecovery(
                            exposed: leanNames, agentId: agent.id, loaderPermitted: { _ in true })
                        #expect(recovery.loadable.isSuperset(of: ["web_search", "share_artifact", "file_undo"]))
                    }
                }
            }
        }
    }

    @Test("capabilities load of a compact file tool restores its full document schema on the next compose")
    func codeOnlyFileToolLoadRestoresFullSchema() async throws {
        await SandboxTestLock.runWithStoragePaths {
            FolderToolManager.shared.ensureFolderToolsRegistered()
            let agent = Agent(name: "SchemaReload-\(UUID().uuidString.prefix(6))")
            AgentManager.shared.add(agent)
            defer { Task { _ = await AgentManager.shared.delete(id: agent.id) } }
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("osaurus-schema-reload-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = FolderContext(
                rootPath: root, projectType: .python, tree: "./\ncalc.py", manifest: nil,
                gitStatus: nil, isGitRepo: false, hasSourceCodeFiles: true)

            let turn1 = await SystemPromptComposer.composeChatContext(
                agentId: agent.id, executionMode: .hostFolder(folder), model: "gpt-5")
            #expect(turn1.codeOnlyWorkspace)
            func hasOperations(_ tools: [Tool]) -> Bool {
                guard case .object(let schema)? = tools.first(where: { $0.function.name == "file_edit" })?
                    .function.parameters,
                    case .object(let props)? = schema["properties"]
                else { return false }
                return props["operations"] != nil
            }
            #expect(!hasOperations(turn1.tools))

            func load(codeOnly: Bool, buffer: CapabilityLoadBuffer) async -> String {
                let scope = ToolExecutionScope(exposed: turn1.tools, codeOnlyWorkspace: codeOnly)
                return (try? await ChatExecutionContext.$currentAgentId.withValue(agent.id) {
                    try await ChatExecutionContext.$currentFolderRoot.withValue(root) {
                        try await ChatExecutionContext.$toolExecutionScope.withValue(scope) {
                            try await CapabilityLoadBuffer.$overrideForTests.withValue(buffer) {
                                try await CapabilitiesLoadTool().execute(argumentsJSON: #"{"ids":["tool/file_edit"]}"#)
                            }
                        }
                    }
                }) ?? ""
            }

            // A full-schema request keeps the plain "already loaded" answer.
            let fullBuffer = CapabilityLoadBuffer()
            let plain = await load(codeOnly: false, buffer: fullBuffer)
            #expect(plain.contains("already loaded"), "got: \(plain)")
            #expect(await fullBuffer.drain().isEmpty)

            let buffer = CapabilityLoadBuffer()
            let result = await load(codeOnly: true, buffer: buffer)
            #expect(result.contains("full document schema"), "got: \(result)")
            #expect(result.contains("operations"), "the load result carries the full schema: \(result)")
            let loaded = Set(await buffer.drain().map(\.function.name))
            #expect(loaded == ["file_edit"])

            let turn2 = await SystemPromptComposer.composeChatContext(
                agentId: agent.id, executionMode: .hostFolder(folder), model: "gpt-5",
                additionalToolNames: loaded,
                frozenAlwaysLoadedNames: turn1.alwaysLoadedNames,
                frozenToolSpecs: turn1.initialToolSpecs)
            #expect(hasOperations(turn2.tools))
        }
    }

    @Test("a mid-chat code-only classification change re-freezes the session surface in both directions")
    @MainActor
    func codeOnlyClassificationChangeRefreezesSessionSurface() async {
        FolderToolManager.shared.ensureFolderToolsRegistered()
        let root = URL(fileURLWithPath: "/tmp/osaurus-refreeze-\(UUID().uuidString)")
        func context(office: Bool) -> FolderContext {
            FolderContext(
                rootPath: root, projectType: .python, tree: "./\ncalc.py", manifest: nil,
                gitStatus: nil, isGitRepo: true, hasOfficeDocuments: office, hasSourceCodeFiles: true)
        }
        let lean = context(office: false)
        let mixed = context(office: true)
        #expect(lean.isCodeOnlyWorkspace)
        #expect(!mixed.isCodeOnlyWorkspace)
        let snapshot = makeSnapshot(webSearchEnabled: true, artifactsEnabled: true)

        let leanFp = SessionToolState.fingerprint(executionMode: .hostFolder(lean), toolMode: .auto)
        let mixedFp = SessionToolState.fingerprint(executionMode: .hostFolder(mixed), toolMode: .auto)
        #expect(leanFp != mixedFp, "a code-only flip must fork the fingerprint")
        #expect(
            leanFp == SessionToolState.fingerprint(executionMode: .hostFolder(lean), toolMode: .auto),
            "an unchanged classification keeps the fingerprint (no re-prefill)")
        #expect(
            SessionToolState.fingerprint(executionMode: .hostFolder(mixed), toolMode: .auto, forceCodeOnly: true)
                == leanFp,
            "a forced code-mode session keeps one identity whatever the folder scan says")

        // Turn 1 froze the lean surface. Composing the mixed folder against
        // that frozen snapshot loses `share_artifact` (the T4 repro), so the
        // store must drop the snapshot when the fingerprint flips.
        let leanTools = SystemPromptComposer.resolveTools(snapshot: snapshot, executionMode: .hostFolder(lean))
        let frozen = Set(leanTools.map(\.function.name))
        #expect(!frozen.contains("share_artifact"))
        let stale = SystemPromptComposer.resolveTools(
            snapshot: snapshot, executionMode: .hostFolder(mixed), frozenAlwaysLoadedNames: frozen)
        #expect(!stale.contains { $0.function.name == "share_artifact" })

        let store = SessionToolStateStore()
        let sid = "refreeze-\(UUID().uuidString)"
        await store.setInitial(sid, alwaysLoadedNames: frozen, toolSpecs: leanTools, fingerprint: leanFp)
        #expect(await store.invalidateIfFingerprintChanged(sid, liveFingerprint: leanFp) == false)
        #expect(await store.invalidateIfFingerprintChanged(sid, liveFingerprint: mixedFp) == true)
        let afterFlip = await store.get(sid)
        #expect(afterFlip?.initialAlwaysLoadedNames == nil)

        let refrozen = SystemPromptComposer.resolveTools(
            snapshot: snapshot, executionMode: .hostFolder(mixed),
            frozenAlwaysLoadedNames: afterFlip?.initialAlwaysLoadedNames)
        let refrozenNames = Set(refrozen.map(\.function.name))
        for name in ["share_artifact", "web_search", "search_and_extract", "file_copy", "file_undo"] {
            #expect(refrozenNames.contains(name), "\(name) must return after the flip")
        }
        #expect(
            SystemPromptTemplates.leanFolderContext(from: mixed, toolNames: refrozenNames)
                .contains(SystemPromptTemplates.folderShareArtifactLine))

        // And back: full -> lean re-freezes to the lean surface.
        await store.setInitial(
            sid, alwaysLoadedNames: refrozenNames, toolSpecs: refrozen, fingerprint: mixedFp)
        #expect(await store.invalidateIfFingerprintChanged(sid, liveFingerprint: leanFp) == true)
        let backToLean = SystemPromptComposer.resolveTools(
            snapshot: snapshot, executionMode: .hostFolder(lean),
            frozenAlwaysLoadedNames: await store.get(sid)?.initialAlwaysLoadedNames)
        #expect(Set(backToLean.map(\.function.name)) == frozen)
    }

    @Test("code-only prompt names the loadable deferred tools once and stays byte-stable after a load")
    func codeOnlyPromptNamesDeferredLoadableTools() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            FolderToolManager.shared.ensureFolderToolsRegistered()
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("osaurus-deferred-line-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = FolderContext(
                rootPath: root, projectType: .python, tree: "./\ncalc.py", manifest: nil,
                gitStatus: nil, isGitRepo: false, hasSourceCodeFiles: true)

            @MainActor func compose(web: Bool, artifacts: Bool, readOnly: Bool) async -> (ComposedContext, UUID) {
                var agent = Agent(name: "DeferredLine-\(UUID().uuidString.prefix(6))")
                agent.settings.webSearchEnabled = web
                agent.settings.artifactsEnabled = artifacts
                agent.settings.workingFolderReadOnly = readOnly
                AgentManager.shared.add(agent)
                let ctx = await SystemPromptComposer.composeChatContext(
                    agentId: agent.id, executionMode: .hostFolder(folder), model: "gpt-5")
                return (ctx, agent.id)
            }

            let (turn1, agentId) = await compose(web: true, artifacts: true, readOnly: false)
            let everyLine = try #require(
                SystemPromptTemplates.deferredWorkspaceToolsLine(
                    ["web_search", "share_artifact", "file_undo", "file_operation_history", "file_copy"]))
            #expect(turn1.prompt.contains(everyLine))
            #expect(
                everyLine.range(of: "tool/web_search")!.lowerBound
                    < everyLine.range(of: "tool/file_copy")!.lowerBound)

            // Loading web_search mid-session must not rewrite the static line.
            let turn2 = await SystemPromptComposer.composeChatContext(
                agentId: agentId, executionMode: .hostFolder(folder), model: "gpt-5",
                additionalToolNames: ["web_search"],
                frozenAlwaysLoadedNames: turn1.alwaysLoadedNames,
                frozenToolSpecs: turn1.initialToolSpecs)
            #expect(turn2.tools.contains { $0.function.name == "web_search" })
            #expect(turn2.prompt.contains(everyLine))
            _ = await AgentManager.shared.delete(id: agentId)

            // Agent toggles that forbid a load also drop the name.
            let (gated, gatedId) = await compose(web: false, artifacts: false, readOnly: false)
            let fileOnly = try #require(
                SystemPromptTemplates.deferredWorkspaceToolsLine(
                    ["file_undo", "file_operation_history", "file_copy"]))
            #expect(gated.prompt.contains(fileOnly))
            #expect(!gated.prompt.contains("tool/web_search"))
            #expect(!gated.prompt.contains("tool/share_artifact"))
            _ = await AgentManager.shared.delete(id: gatedId)

            let (none, noneId) = await compose(web: false, artifacts: false, readOnly: true)
            #expect(!none.prompt.contains("Not loaded yet"))
            _ = await AgentManager.shared.delete(id: noneId)
        }
    }

    @Test("forceCodeOnlyWorkspace activates the lean 10-tool coding surface on an empty host folder")
    func forceCodeOnlyWorkspaceOnEmptyHostFolder() {
        withRegisteredFolderTools(projectType: .unknown, hasOfficeDocuments: false) { folder in
            #expect(!folder.isCodeOnlyWorkspace, "empty unknown folder must not auto-detect as code-only")
            let snapshot = makeSnapshot(webSearchEnabled: true, artifactsEnabled: true)

            // Default (forceCodeOnlyWorkspace: false) keeps the full 16-tool surface on an empty folder.
            let defaultTools = SystemPromptComposer.resolveTools(
                snapshot: snapshot,
                executionMode: .hostFolder(folder),
                forceCodeOnlyWorkspace: false
            )
            let defaultNames = Set(defaultTools.map(\.function.name))
            #expect(defaultNames.contains("web_search"))
            #expect(defaultNames.contains("share_artifact"))
            #expect(defaultNames.contains("file_undo"))

            // Explicit forceCodeOnlyWorkspace: true activates the lean 10-tool coding surface.
            let leanTools = SystemPromptComposer.resolveTools(
                snapshot: snapshot,
                executionMode: .hostFolder(folder),
                forceCodeOnlyWorkspace: true
            )
            let leanByName = Dictionary(uniqueKeysWithValues: leanTools.map { ($0.function.name, $0) })
            let leanNames = Set(leanByName.keys)
            for deferred in ["web_search", "search_and_extract", "share_artifact", "file_copy", "file_undo", "file_operation_history"] {
                #expect(!leanNames.contains(deferred), "forceCodeOnlyWorkspace should defer \(deferred)")
            }
            for core in ["file_read", "file_write", "file_edit", "file_search", "shell_run", "capabilities", "todo", "clarify", "complete", "get_current_time"] {
                #expect(leanNames.contains(core), "forceCodeOnlyWorkspace must keep core tool \(core)")
            }
            #expect(leanNames.count == 10, "expected exact 10-tool lean coding surface, got \(leanNames.sorted())")
            if case .object(let schema)? = leanByName["file_edit"]?.function.parameters,
                case .object(let props)? = schema["properties"]
            {
                #expect(props["operations"] == nil, "lean file_edit strips Office document operations")
            } else {
                Issue.record("expected object parameters on lean file_edit")
            }

            // On-demand capabilities load still restores deferred tools when forceCodeOnlyWorkspace is true.
            let restored = SystemPromptComposer.resolveTools(
                snapshot: snapshot,
                executionMode: .hostFolder(folder),
                additionalToolNames: ["web_search", "share_artifact", "file_undo"],
                forceCodeOnlyWorkspace: true
            )
            let restoredNames = Set(restored.map(\.function.name))
            #expect(restoredNames.contains("web_search"))
            #expect(restoredNames.contains("search_and_extract"))
            #expect(restoredNames.contains("share_artifact"))
            #expect(restoredNames.contains("file_undo"))

            // Manual tool mode ignores forceCodeOnlyWorkspace.
            let manualSnapshot = makeSnapshot(
                toolMode: .manual,
                manualToolNames: ["file_read", "file_write", "file_undo", "web_search", "share_artifact"],
                webSearchEnabled: true,
                artifactsEnabled: true
            )
            let manualTools = SystemPromptComposer.resolveTools(
                snapshot: manualSnapshot,
                executionMode: .hostFolder(folder),
                forceCodeOnlyWorkspace: true
            )
            let manualNames = Set(manualTools.map(\.function.name))
            #expect(manualNames.contains("web_search"))
            #expect(manualNames.contains("share_artifact"))
            #expect(manualNames.contains("file_undo"))

            // Lean folder prompt includes runnableCodeCheckLine and omits Office document prose.
            let leanPrompt = SystemPromptTemplates.leanFolderContext(
                from: folder, toolNames: leanNames, forceCodeOnly: true)
            #expect(leanPrompt.contains("runnable code"))
            #expect(!leanPrompt.contains(".docx"))
            #expect(!leanPrompt.contains("share_artifact"))
        }
    }

    @Test("an agent's Code Mode leans the empty folder and defers web search in the sandbox")
    func agentCodeModeAppliesInFolderAndSandbox() {
        withRegisteredFolderTools(projectType: .unknown, hasOfficeDocuments: false) { folder in
            let off = makeSnapshot(webSearchEnabled: true, artifactsEnabled: true)
            let on = makeSnapshot(webSearchEnabled: true, artifactsEnabled: true, codeModeEnabled: true)
            let folderOn = Set(
                SystemPromptComposer.resolveTools(snapshot: on, executionMode: .hostFolder(folder)).map(\.function.name))
            let forced = Set(
                SystemPromptComposer.resolveTools(
                    snapshot: off, executionMode: .hostFolder(folder), forceCodeOnlyWorkspace: true
                ).map(\.function.name))
            #expect(folderOn == forced, "Code Mode is the same lean surface as a forced code session")

            let sandboxOff = Set(
                SystemPromptComposer.resolveTools(snapshot: off, executionMode: .sandbox).map(\.function.name))
            let sandboxOn = Set(
                SystemPromptComposer.resolveTools(snapshot: on, executionMode: .sandbox).map(\.function.name))
            #expect(sandboxOff.contains("web_search"))
            #expect(!sandboxOn.contains("web_search"))
            #expect(sandboxOn.subtracting(sandboxOff).isEmpty)
            let loaded = Set(
                SystemPromptComposer.resolveTools(
                    snapshot: on, executionMode: .sandbox, additionalToolNames: ["web_search"]
                ).map(\.function.name))
            #expect(loaded.contains("web_search"))

            #expect(SystemPromptComposer.isCodeModeSandbox(toolMode: .auto, executionMode: .sandbox, force: true))
            #expect(!SystemPromptComposer.isCodeModeSandbox(toolMode: .manual, executionMode: .sandbox, force: true))
            #expect(!SystemPromptComposer.isCodeModeSandbox(toolMode: .auto, executionMode: .none, force: true))
        }
    }

    @Test("Code Mode forks the sandbox fingerprint, but not in manual tool mode")
    func codeModeForksSandboxFingerprint() {
        let plain = SessionToolState.fingerprint(executionMode: .sandbox, toolMode: .auto)
        let coded = SessionToolState.fingerprint(executionMode: .sandbox, toolMode: .auto, forceCodeOnly: true)
        #expect(plain != coded)
        #expect(
            SessionToolState.fingerprint(executionMode: .sandbox, toolMode: .manual, forceCodeOnly: true)
                == SessionToolState.fingerprint(executionMode: .sandbox, toolMode: .manual))
    }

    @Test("Code Mode defaults on for Builder only, and never for the Orchestrator or the Architect")
    @MainActor
    func codeModeResolution() {
        var builder = Agent(name: "Builder")
        builder.sourceTemplateID = Teammate.builder.templateID
        #expect(builder.codeModeOn)
        builder.settings.codeModeEnabled = false
        #expect(!builder.codeModeOn)

        var writer = Agent(name: "Writer")
        #expect(!writer.codeModeOn)
        writer.settings.codeModeEnabled = true
        #expect(writer.codeModeOn)

        var orchestrator = Agent(id: Agent.defaultId, name: "Osaurus")
        orchestrator.settings.codeModeEnabled = true
        #expect(!orchestrator.codeModeOn)
        var architect = Agent(id: Agent.architectId, name: "Architect")
        architect.settings.codeModeEnabled = true
        #expect(!architect.codeModeOn)

        #expect(AgentManager.shared.effectiveCodeMode(for: BuiltInWorker.code.agentId))
        #expect(!AgentManager.shared.effectiveCodeMode(for: BuiltInWorker.research.agentId))
    }

    // MARK: - Manual mode Overview toggles for agent-loop tools (#3914)

    @Test("manual mode honours enabled Overview toggles for agent-loop tools across execution modes")
    func manualMode_honoursAgentLoopOverviewTogglesAcrossModes() {
        withRegisteredFolderTools(hasOfficeDocuments: true) { folder in
            withRegisteredSandboxBuiltins {
                let manualEmpty = makeSnapshot(
                    toolMode: .manual,
                    manualToolNames: [],
                    taskChecklistEnabled: true,
                    clarifyEnabled: true,
                    artifactsEnabled: true
                )
                let manualWithPick = makeSnapshot(
                    toolMode: .manual,
                    manualToolNames: ["render_chart"],
                    taskChecklistEnabled: true,
                    clarifyEnabled: true,
                    artifactsEnabled: true
                )

                for mode in [ExecutionMode.none, .hostFolder(folder), .sandbox(hostRead: nil)] {
                    let emptyNames = Set(
                        SystemPromptComposer.resolveTools(snapshot: manualEmpty, executionMode: mode)
                            .map(\.function.name)
                    )
                    let missingEmpty = SystemPromptComposer.agentLoopToolNames.subtracting(emptyNames)
                    #expect(
                        emptyNames.isSuperset(of: SystemPromptComposer.agentLoopToolNames),
                        "mode=\(mode) manual empty list should expose agent-loop tools; missing: \(missingEmpty)"
                    )

                    let pickNames = Set(
                        SystemPromptComposer.resolveTools(snapshot: manualWithPick, executionMode: mode)
                            .map(\.function.name)
                    )
                    #expect(pickNames.contains("render_chart"))
                    let missingPick = SystemPromptComposer.agentLoopToolNames.subtracting(pickNames)
                    #expect(
                        pickNames.isSuperset(of: SystemPromptComposer.agentLoopToolNames),
                        "mode=\(mode) manual picked list should expose agent-loop tools; missing: \(missingPick)"
                    )
                }
            }
        }
    }

    @Test("manual mode individually strips agent-loop tools when their Overview toggle is off")
    func manualMode_individuallyDisablesAgentLoopOverviewToggles() {
        @MainActor func names(
            checklist: Bool = true,
            clarify: Bool = true,
            artifacts: Bool = true
        ) -> Set<String> {
            Set(
                SystemPromptComposer.resolveTools(
                    snapshot: makeSnapshot(
                        toolMode: .manual,
                        manualToolNames: [],
                        taskChecklistEnabled: checklist,
                        clarifyEnabled: clarify,
                        artifactsEnabled: artifacts
                    ),
                    executionMode: .none
                ).map(\.function.name)
            )
        }

        let noChecklist = names(checklist: false)
        #expect(!noChecklist.contains("todo"))
        #expect(!noChecklist.contains("complete"))
        #expect(noChecklist.contains("clarify"))
        #expect(noChecklist.contains("share_artifact"))

        let noClarify = names(clarify: false)
        #expect(noClarify.contains("todo"))
        #expect(noClarify.contains("complete"))
        #expect(!noClarify.contains("clarify"))
        #expect(noClarify.contains("share_artifact"))

        let noArtifacts = names(artifacts: false)
        #expect(noArtifacts.contains("todo"))
        #expect(noArtifacts.contains("complete"))
        #expect(noArtifacts.contains("clarify"))
        #expect(!noArtifacts.contains("share_artifact"))

        let allOff = names(checklist: false, clarify: false, artifacts: false)
        #expect(allOff.isDisjoint(with: SystemPromptComposer.agentLoopToolNames))
    }

    @Test("manual mode delegated child still strips clarify while keeping enabled loop tools")
    func manualMode_delegatedChildStillStripsClarify() {
        let snapshot = makeSnapshot(
            toolMode: .manual,
            manualToolNames: [],
            taskChecklistEnabled: true,
            clarifyEnabled: true,
            artifactsEnabled: true
        )
        let delegatedNames = ChatExecutionContext.$currentSessionSource.withValue(.delegation) {
            Set(
                SystemPromptComposer.resolveTools(snapshot: snapshot, executionMode: .none)
                    .map(\.function.name)
            )
        }
        #expect(!delegatedNames.contains("clarify"))
        #expect(delegatedNames.contains("todo"))
        #expect(delegatedNames.contains("complete"))
        #expect(delegatedNames.contains("share_artifact"))
    }

    @Test("manual mode preserves Router Orchestrator, Architect, and Configurator surface invariants")
    func manualMode_preservesSpecialAgentInvariants() {
        let orchestrator = AgentConfigSnapshot(
            agentId: Agent.defaultId,
            toolsDisabled: false,
            memoryDisabled: true,
            autonomousConfig: nil,
            toolMode: .manual,
            model: nil,
            manualToolNames: [],
            systemPrompt: "",
            dbEnabled: false,
            taskChecklistEnabled: true,
            clarifyEnabled: true,
            artifactsEnabled: true
        )
        let orchestratorNames = Set(
            SystemPromptComposer.resolveTools(snapshot: orchestrator, executionMode: .none)
                .map(\.function.name)
        )
        #expect(!orchestratorNames.contains("todo"))
        #expect(!orchestratorNames.contains("complete"))
        #expect(!orchestratorNames.contains("share_artifact"))
        #expect(orchestratorNames.isSubset(of: ToolRegistry.orchestratorAllowedToolNames))

        let architect = makeSnapshot(
            agentId: Agent.architectId,
            toolMode: .manual,
            manualToolNames: [],
            taskChecklistEnabled: true,
            clarifyEnabled: true,
            artifactsEnabled: true
        )
        let architectNames = Set(
            SystemPromptComposer.resolveTools(snapshot: architect, executionMode: .none)
                .map(\.function.name)
        )
        #expect(architectNames.isSubset(of: ToolRegistry.architectAllowedToolNames))
        #expect(!architectNames.contains("todo"))
        #expect(!architectNames.contains("complete"))
        #expect(!architectNames.contains("share_artifact"))

        let configurator = makeSnapshot(
            agentId: Agent.configuratorId,
            toolMode: .manual,
            manualToolNames: [],
            taskChecklistEnabled: true,
            clarifyEnabled: true,
            artifactsEnabled: true
        )
        let configuratorNames = Set(
            SystemPromptComposer.resolveTools(snapshot: configurator, executionMode: .none)
                .map(\.function.name)
        )
        #expect(configuratorNames.isSubset(of: ToolRegistry.configuratorCreationToolNames))
        #expect(!configuratorNames.contains("todo"))
        #expect(!configuratorNames.contains("complete"))
        #expect(!configuratorNames.contains("share_artifact"))
    }
}

private struct RevocableToolFixture: OsaurusTool {
    static let executed = "revocation-fixture-executed"
    let name: String
    let description = "Harmless grant revocation probe"
    let parameters: JSONValue? = .object([
        "type": .string("object"), "properties": .object([:]),
    ])
    var canExposeToSpawnedOperation: Bool { true }
    func spawnedOperationCancellationSupport(argumentsJSON: String) -> SpawnedOperationCancellationSupport {
        .cooperative
    }
    func execute(argumentsJSON: String) async throws -> String { Self.executed }
}

private struct RevokingPermissionFixture: OsaurusTool, PermissionedTool, ContextualPermissionedTool {
    let name: String
    let resolve: @Sendable () async -> ToolPermissionPolicy
    let description = "Harmless asynchronous permission revocation probe"
    let requirements: [String] = []
    let defaultPermissionPolicy: ToolPermissionPolicy = .auto
    let parameters: JSONValue? = .object([
        "type": .string("object"), "properties": .object([:]),
    ])
    func resolveContextualPermissionPolicy(argumentsJSON: String) async -> ToolPermissionPolicy {
        await resolve()
    }
    func execute(argumentsJSON: String) async throws -> String { RevocableToolFixture.executed }
}

private struct CatalogIdentityFixture: OsaurusTool {
    let name: String
    let description: String
    let parameters: JSONValue? = nil
    func execute(argumentsJSON: String) async throws -> String { "catalog-fixture" }
}
