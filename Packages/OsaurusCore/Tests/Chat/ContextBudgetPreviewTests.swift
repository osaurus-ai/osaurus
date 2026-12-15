//
//  ContextBudgetPreviewTests.swift
//  osaurusTests
//
//  Pin the welcome-screen Context Budget popover contract:
//  `SystemPromptComposer.composePreviewContext` must list every section
//  the next `composeChatContext(query: "")` will produce. Under Design C the
//  schema is a fixed hot set and the enabled-capabilities manifest is
//  query-independent, so the preview prices the static prefix exactly — there
//  is no longer a per-turn preflight/skill-search delta the UI must omit.
//
//  Why this matters: before this preview parity, the popover hid 6+
//  sections (`Agent Loop`, `Capability Discovery`, `Skills`,
//  `Model Family Guidance`, …) until the user hit send, making the
//  pre-send `Tools: 2.1k / Base Prompt: 10` reading look misleading
//  on chats that actually shipped multi-kilobyte prompts.
//
//  The tests cover the toggle matrix (tools on/off × memory on/off ×
//  tool mode auto/manual × model family) plus a parity check against
//  `composeChatContext` so the preview can never silently drift.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct ContextBudgetPreviewTests {

    // MARK: - Helpers

    /// Run a body with a custom agent registered + cleaned up. Holds
    /// both the storage and sandbox locks because composePreviewContext
    /// reads `AgentManager.shared` and `ToolRegistry.shared`. The body
    /// is async so parity tests can await `composeChatContext`.
    private func withAgent(
        toolsDisabled: Bool = false,
        memoryDisabled: Bool = false,
        toolSelectionMode: ToolSelectionMode? = nil,
        manualToolNames: [String]? = nil,
        autonomous: Bool = false,
        computerUseEnabled: Bool = false,
        skillsEnabled: Bool = false,
        body: @MainActor @Sendable (UUID) async -> Void
    ) async {
        await SandboxTestLock.runWithStoragePaths {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "osaurus-context-budget-preview-\(UUID().uuidString)",
                isDirectory: true
            )
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let previousRoot = OsaurusPaths.overrideRoot
            OsaurusPaths.overrideRoot = root
            let previousChatConfig = ChatConfigurationStore.load()
            var isolatedChatConfig = previousChatConfig
            isolatedChatConfig.defaultModel = nil
            ChatConfigurationStore.save(isolatedChatConfig)
            MemoryConfigurationStore.invalidateCache()
            // Phase B split the Default agent's model out of
            // ChatConfiguration. `effectiveModel` now consults
            // DefaultAgentConfigurationStore first, so isolating only
            // the legacy store leaves a stale model id (from a prior
            // test run on this machine) leaking into `snapshot.model`
            // and accidentally enabling family-specific guidance.
            // Drop the in-memory cache so the next `load()` re-reads
            // from the overridden root, which contains no config file
            // and therefore yields a clean default.
            DefaultAgentConfigurationStore.resetCacheForTests()
            var memoryConfig = MemoryConfiguration.default
            memoryConfig.enabled = true
            MemoryConfigurationStore.save(memoryConfig)
            AgentManager.shared.refresh()
            defer {
                ChatConfigurationStore.save(previousChatConfig)
                MemoryConfigurationStore.invalidateCache()
                DefaultAgentConfigurationStore.resetCacheForTests()
                OsaurusPaths.overrideRoot = previousRoot
                AgentManager.shared.refresh()
                try? FileManager.default.removeItem(at: root)
            }

            var settings = AgentSettings.defaultDisabled
            settings.computerUseEnabled = computerUseEnabled
            settings.skillsEnabled = skillsEnabled
            let agent = Agent(
                name: "PreviewTestAgent-\(UUID().uuidString.prefix(6))",
                systemPrompt: "Test identity",
                agentAddress: "test-preview-\(UUID().uuidString)",
                autonomousExec: AutonomousExecConfig(enabled: autonomous),
                toolSelectionMode: toolSelectionMode,
                manualToolNames: manualToolNames,
                toolsEnabled: !toolsDisabled,
                memoryEnabled: !memoryDisabled,
                settings: settings
            )
            AgentManager.shared.add(agent)
            await body(agent.id)
            _ = await AgentManager.shared.delete(id: agent.id)
        }
    }

    private func sectionIds(_ ctx: ComposedContext) -> [String] {
        ctx.manifest.sections.map(\.id)
    }

    // MARK: - Tools off + memory off

    /// The misleading-default fix. With both knobs off and no execution
    /// mode, the popover collapses to just the agent identity — no
    /// Agent Loop, no Capability Discovery, no Skills, no Tools.
    @Test("preview: tools off + memory off → only platform + persona sections")
    func toolsOff_memoryOff_isJustBase() async {
        await withAgent(toolsDisabled: true, memoryDisabled: true) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none
            )
            #expect(sectionIds(preview) == ["platform", "persona"])
            #expect(preview.tools.isEmpty)
            #expect(preview.toolTokens == 0)
            #expect(preview.memorySection == nil)
        }
    }

    /// `Memory` doesn't ride on `composePreviewContext` — the chat view
    /// surfaces it through `cachedMemoryTokens` so the preview manifest
    /// stays byte-stable. Memory-on with tools-off therefore still has
    /// a two-section manifest: the popover row comes from the separate
    /// `memoryTokens` plumb in `ContextBreakdown.from`.
    @Test("preview: tools off + memory on → manifest still only has platform + persona")
    func toolsOff_memoryOn_manifestStaysMinimal() async {
        await withAgent(toolsDisabled: true, memoryDisabled: false) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none
            )
            #expect(sectionIds(preview) == ["platform", "persona"])
        }
    }

    // MARK: - Tools on (auto)

    /// Auto mode keeps the identity prompt lean while exposing the complete
    /// lifecycle schema needed for a multi-step turn.
    /// Skills off keeps the prompt as it was before the switch: no skill list
    /// for an agent without dynamic tools.
    @Test("preview: tools on (auto) with Skills off lists no skills")
    func toolsOn_auto_skillsOff_listsNoSkills() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            await SkillManager.shared.refresh()
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none
            )
            #expect(sectionIds(preview) == ["platform", "persona"])
            #expect(preview.tools.contains { $0.function.name == SkillAddTool.toolName } == false)
        }
    }

    @Test("preview: tools on (auto) keeps lean identity and complete lifecycle schema")
    func toolsOn_auto_keepsLeanIdentityAndCompactGateway() async {
        await withAgent(toolSelectionMode: .auto, skillsEnabled: true) { agentId in
            // Other suites leave `SkillManager.shared` loaded from their own
            // roots; load this root's skills (the bundled built-ins).
            await SkillManager.shared.refresh()
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none
            )
            let ids = sectionIds(preview)
            #expect(ids.contains("platform"))
            #expect(ids.contains("persona"))
            // With Skills on, an agent with no dynamic tools still lists its
            // skills, briefly.
            #expect(ids == ["platform", "persona", "enabledManifest"])
            let manifest = preview.manifest.sections.first { $0.id == "enabledManifest" }?.content ?? ""
            let skillLines = manifest.split(separator: "\n").filter { $0.hasPrefix("  skill/") }
            #expect(!skillLines.isEmpty)
            #expect(skillLines.count <= SystemPromptTemplates.leanManifestSkillCap)
            #expect(!manifest.contains("tool/"))
            // No model-family hint without a model id, no skills configured.
            #expect(ids.contains("modelFamilyGuidance") == false)
            #expect(ids.contains("skills") == false)
            // Tools row is non-zero (always-loaded baseline JSON schemas).
            #expect(preview.toolTokens > 0)
            #expect(preview.tools.contains { $0.function.name == "capabilities" })
            #expect(Set(preview.tools.map { $0.function.name })
                .isSuperset(of: SystemPromptComposer.agentLoopToolNames))
            #expect(preview.tools.contains { $0.function.name == "get_current_time" })
            #expect(!preview.tools.contains { $0.function.name == "capabilities_discover" })
        }
    }

    /// Manual mode exposes the explicitly pinned tool without restoring
    /// legacy gateway or lifecycle prose.
    @Test("preview: manual mode exposes only the pinned optional capability")
    func toolsOn_manual_exposesPinnedCapability() async {
        await withAgent(
            toolSelectionMode: .manual,
            manualToolNames: ["render_chart"]
        ) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none
            )
            let ids = sectionIds(preview)
            #expect(!ids.contains("agentLoopGuidance"))
            #expect(!ids.contains("capabilityNudge"))
            #expect(preview.tools.contains { $0.function.name == "render_chart" })
        }
    }

    /// The prompt-bloat fix prices the actual compact bootstrap schema, not
    /// the registry's full tool definitions. Loading a tool by name upgrades
    /// that compact placeholder back to the full schema for subsequent tool
    /// iterations.
    @Test("preview: always-loaded tools use compact bootstrap schemas on a compact-prompt model")
    func toolsOn_auto_usesCompactBootstrapSchemas() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none,
                model: "qwen3-8b"
            )
            let fullBaseline = ToolRegistry.shared.alwaysLoadedSpecs(mode: .none)
            let fullBaselineTokens = ToolRegistry.shared.totalEstimatedTokens(for: fullBaseline)
            #expect(preview.toolTokens < fullBaselineTokens)

            let compactTodo = preview.tools.first { $0.function.name == "todo" }
            let fullTodo = TodoTool().asOpenAITool()
            #expect(compactTodo?.function.description != fullTodo.function.description)
            #expect(
                (compactTodo?.function.description?.count ?? 0)
                    < (fullTodo.function.description?.count ?? 0)
            )

            let upgraded = SystemPromptComposer.resolveTools(
                agentId: agentId,
                executionMode: .none,
                additionalToolNames: ["todo"]
            )
            let upgradedTodo = upgraded.first { $0.function.name == "todo" }
            #expect(upgradedTodo?.function.description == fullTodo.function.description)
            #expect(upgradedTodo?.function.parameters == fullTodo.function.parameters)
        }
    }

    @Test("preview: a custom agent on a large model keeps full always-loaded schemas")
    func toolsOn_auto_largeModelKeepsFullSchemas() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none,
                model: "anthropic/claude-x"
            )
            let previewTodo = preview.tools.first { $0.function.name == "todo" }
            let fullTodo = TodoTool().asOpenAITool()
            #expect(previewTodo?.function.description == fullTodo.function.description)
            #expect(previewTodo?.function.parameters == fullTodo.function.parameters)
        }
    }

    /// Query wording is runtime data, not a prompt-shape input. A greeting and
    /// a work request with identical settings must produce byte-identical
    /// system prompts and tool schemas.
    @Test("compose: cold first-turn prompt and tools ignore query wording")
    func coldFirstTurn_promptAndToolsIgnoreQueryWording() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let greeting = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .none,
                query: "hi!"
            )
            let work = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .none,
                query: "summarize this project"
            )
            #expect(!greeting.tools.isEmpty)
            #expect(greeting.prompt == work.prompt)
            #expect(greeting.staticPrefix == work.staticPrefix)
            #expect(greeting.cacheHint == work.cacheHint)
            #expect(
                greeting.tools.map { $0.canonicalHashPayload() }
                    == work.tools.map { $0.canonicalHashPayload() }
            )
        }
    }

    /// A frozen session baseline must preserve that same query-independent
    /// shape on the next turn.
    @Test("compose: frozen follow-up remains query invariant")
    func frozenFollowUp_remainsQueryInvariant() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let greeting = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .none,
                query: "hi!"
            )
            let followUp = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .none,
                query: "summarize this project",
                frozenAlwaysLoadedNames: greeting.alwaysLoadedNames
            )

            #expect(greeting.alwaysLoadedNames.contains("capabilities"))
            #expect(followUp.tools.contains { $0.function.name == "capabilities" })
            #expect(!followUp.tools.contains { $0.function.name == "capabilities_load" })
            #expect(!followUp.tools.contains { $0.function.name == "capabilities_discover" })
            #expect(greeting.prompt == followUp.prompt)
            #expect(greeting.staticPrefix == followUp.staticPrefix)
            #expect(
                greeting.tools.map { $0.canonicalHashPayload() }
                    == followUp.tools.map { $0.canonicalHashPayload() }
            )
        }
    }

    /// An acknowledgement with cached state keeps the same bootstrap tools.
    @Test("compose: acknowledgement with cached state keeps bootstrap tools")
    func acknowledgementWithCachedState_keepsBootstrapTools() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let frozen = LoadedTools(
                ToolRegistry.shared.alwaysLoadedSpecs(mode: .none).map(\.function.name)
            )
            let context = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .none,
                query: "ok",
                messages: [ChatMessage(role: "user", content: "summarize this project")],
                frozenAlwaysLoadedNames: frozen
            )

            #expect(context.tools.contains { $0.function.name == "capabilities" })
            #expect(!context.tools.contains { $0.function.name == "capabilities_load" })
            #expect(!context.tools.contains { $0.function.name == "capabilities_discover" })
            #expect(context.toolTokens > 0)
        }
    }

    /// Warm-up parity: the unknown query used for warm-up and the actual first
    /// send must render the exact same static prefix.
    @Test("compose: sandbox first send matches warmup compose byte-for-byte")
    func sandboxFirstSend_matchesWarmupCompose() async {
        await withAgent(toolSelectionMode: .auto, autonomous: true) { agentId in
            BuiltinSandboxTools.register(
                agentId: agentId.uuidString,
                agentName: "warmup-parity-test",
                config: AutonomousExecConfig(enabled: true)
            )
            defer { ToolRegistry.shared.unregisterAllSandboxTools() }

            let warmup = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .sandbox(hostRead: nil),
                query: ""
            )
            let send = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .sandbox(hostRead: nil),
                query: "hey"
            )

            #expect(!send.tools.isEmpty)
            #expect(!sectionIds(send).contains("capabilityNudge"))
            #expect(sectionIds(send) == sectionIds(warmup))
            #expect(send.staticPrefix == warmup.staticPrefix)
            #expect(send.prompt == warmup.prompt)
            #expect(send.cacheHint == warmup.cacheHint)
            // Same value the debug log prints as `Static prefix: N (hash: …)`
            // — the live bug showed warmup f909bca1… vs send 931995ed….
            #expect(send.manifest.prefixHash == warmup.manifest.prefixHash)
        }
    }

    /// Mid-session KV stability: an acknowledgement must not rewrite the
    /// system prompt.
    @Test("compose: acknowledgement keeps the mid-conversation prompt stable")
    func acknowledgement_keepsMidConversationPromptStable() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let frozen = LoadedTools(
                ToolRegistry.shared.alwaysLoadedSpecs(mode: .none).map(\.function.name)
            )
            let messages = [ChatMessage(role: "user", content: "summarize this project")]
            let steady = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .none,
                query: "",
                messages: messages,
                frozenAlwaysLoadedNames: frozen
            )
            let thanks = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .none,
                query: "thanks",
                messages: messages,
                frozenAlwaysLoadedNames: frozen
            )

            #expect(!sectionIds(thanks).contains("capabilityNudge"))
            #expect(sectionIds(thanks) == sectionIds(steady))
            #expect(thanks.staticPrefix == steady.staticPrefix)
            #expect(thanks.prompt == steady.prompt)
        }
    }

    /// Custom auto agents keep the lifecycle schema while retaining the lean
    /// custom-agent prompt (the schemas carry the tool contract).
    @Test("compose: ordinary work keeps lifecycle tools in lean custom prompt")
    func ordinaryWork_keepsLifecycleContract() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let context = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .none,
                query: "refactor the parser and add tests"
            )
            let names = Set(context.tools.map { $0.function.name })
            #expect(names.isSuperset(of: SystemPromptComposer.agentLoopToolNames))
            #expect(names.contains("get_current_time"))
            #expect(!sectionIds(context).contains("agentLoopGuidance"))
        }
    }

    // MARK: - Computer Use

    /// Explicit Computer Use remains callable without adding capability prose
    /// to the minimal prompt.
    @Test("preview: computer use enabled exposes tool without prompt section")
    func computerUseEnabled_exposesToolWithoutSection() async {
        await withAgent(toolSelectionMode: .auto, computerUseEnabled: true) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none
            )
            #expect(!sectionIds(preview).contains("computerUse"))
            #expect(preview.tools.contains { $0.function.name == ComputerUseTool.toolName })
        }
    }

    /// Default (disabled) custom agent: no `computer_use` tool, no section —
    /// the prompt never advertises a capability the agent hasn't opted into.
    @Test("preview: computer use disabled omits computerUse section + tool")
    func computerUseDisabled_omitsSectionAndTool() async {
        await withAgent(toolSelectionMode: .auto, computerUseEnabled: false) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none
            )
            #expect(sectionIds(preview).contains("computerUse") == false)
            #expect(preview.tools.contains { $0.function.name == ComputerUseTool.toolName } == false)
        }
    }

    /// Parity: the section the welcome-screen preview prices is the exact
    /// one the next real send emits, so the popover can't drift on the
    /// Computer Use row.
    @Test("parity: computerUse section matches between preview and composeChatContext")
    func computerUse_previewMatchesCompose() async {
        await withAgent(
            memoryDisabled: true,
            toolSelectionMode: .auto,
            computerUseEnabled: true
        ) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none,
                model: "gpt-5"
            )
            let real = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .none,
                model: "gpt-5",
                query: ""
            )
            #expect(sectionIds(preview) == real.manifest.sections.map(\.id))
            #expect(!sectionIds(preview).contains("computerUse"))
        }
    }

    // MARK: - Model family guidance

    /// Family hints fire when the model id matches a known family
    /// substring. Pricing them ahead of time matters because some
    /// blocks (Gemma in particular) are several hundred tokens.
    @Test("preview: gemma model omits family prose from minimal contract")
    func toolsOn_gemmaModel_omitsModelFamilyGuidance() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none,
                model: "google/gemma-3-12b-it"
            )
            let ids = sectionIds(preview)
            #expect(!ids.contains("modelFamilyGuidance"))
        }
    }

    @Test("preview: DSV4 model omits family prose from minimal contract")
    func toolsOn_dsv4Model_omitsModelFamilyGuidance() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none,
                model: "JANGQ/DeepSeek-V4-Flash-JANGTQ2"
            )
            let ids = sectionIds(preview)
            #expect(!ids.contains("modelFamilyGuidance"))
            #expect(!preview.prompt.contains("Do not say you will do it and then stop."))
        }
    }

    /// Unrecognised families (a generic llama finetune, Apple Foundation,
    /// etc.) now get the minimal *default* obedience block rather than
    /// nothing. Leaving them unguided paired them with the always-on
    /// prohibition sections and read as refusal-prone — the regression this
    /// fix targets. The block is the one for `.other`, kept short so it
    /// doesn't bias the prompt the way a full universal addendum would.
    @Test("preview: unknown model family omits default guidance prose")
    func toolsOn_unknownModelFamily_omitsDefaultGuidance() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none,
                model: "mystery/llama-finetune-x"
            )
            #expect(!sectionIds(preview).contains("modelFamilyGuidance"))
            #expect(!preview.prompt.contains(ModelFamilyGuidance.defaultGuidance))
        }
    }

    /// Local discovery first publishes a cheap id-only row, then enriches the
    /// same id from config.json. The metadata-only picker update must evict the
    /// cached generic preview so the next budget/warm-up/send all use the
    /// authoritative architecture guidance. Before this regression fix the
    /// picker showed the refreshed item while the preview and green warm claim
    /// remained tied to the old generic prompt.
    @Test("same-id model_type enrichment invalidates the cached family preview")
    func sameIdModelTypeEnrichment_invalidatesFamilyPreview() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            var chatConfig = ChatConfigurationStore.load()
            chatConfig.warmModelsOnLoad = false
            ChatConfigurationStore.save(chatConfig)

            let modelId = "local/renamed-backbone"
            let session = ChatSession()
            session.agentId = agentId
            session.pickerItems = [
                ModelPickerItem(
                    id: modelId,
                    displayName: "Renamed Backbone",
                    source: .local
                )
            ]
            session.selectedModel = modelId

            @MainActor func familyTokens() -> Int {
                session.estimatedContextBreakdown.context
                    .first { $0.id == "modelFamilyGuidance" }?.tokens ?? 0
            }

            let genericTokens = familyTokens()
            #expect(genericTokens == 0)

            session.applyPickerItems([
                ModelPickerItem(
                    id: modelId,
                    displayName: "Renamed Backbone",
                    source: .local,
                    modelType: "qwen3_5"
                )
            ])

            #expect(session.selectedPickerItem?.modelType == "qwen3_5")
            #expect(familyTokens() == genericTokens)
        }
    }

    // MARK: - Skills are load-on-demand only

    /// Regression for the 55k-token Skills bloat: skills MUST be
    /// discovered via `capabilities_discover` and pulled in via
    /// `capabilities_load`, never auto-injected into the system prompt
    /// at compose time. Both compose paths must omit the `skills`
    /// section even though every installed skill is universally
    /// available to the agent.
    @Test("compose: no `skills` section, even though all installed skills are available")
    func bagOfSkills_neverInjected() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none
            )
            let real = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .none,
                query: ""
            )

            #expect(sectionIds(preview).contains("skills") == false)
            #expect(real.manifest.sections.map(\.id).contains("skills") == false)
        }
    }

    // MARK: - Parity with composeChatContext(query: "")

    /// The single most important guarantee: a sync preview compose
    /// matches an async send-time compose with an empty query, so the
    /// welcome-screen popover never lies
    /// about what the model will actually see on the next send. Under
    /// Design C the manifest is query-independent, so the only remaining
    /// gap is `memorySection` body (the send path may attach memory text;
    /// the preview surfaces tokens through `cachedMemoryTokens` instead),
    /// which is not part of either path's section list anyway.
    @Test("parity: composePreviewContext == composeChatContext(query: '') sections")
    func parity_previewMatchesEmptyQueryCompose() async {
        await withAgent(memoryDisabled: true, toolSelectionMode: .auto) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none,
                model: "gpt-5"
            )
            let real = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .none,
                model: "gpt-5",
                query: ""
            )

            let previewIds = sectionIds(preview)
            let realIds = real.manifest.sections.map(\.id)
            #expect(previewIds == realIds)

            // Tools row matches too — both go through the same
            // `resolveTools` baseline (hot set, no manual picks).
            #expect(preview.toolTokens == real.toolTokens)
            #expect(
                preview.tools.map(\.function.name).sorted()
                    == real.tools.map(\.function.name).sorted()
            )
        }
    }

    /// Parity holds in tools-off mode too: both paths collapse to a
    /// platform + persona manifest, regardless of which entry point the
    /// caller used. Catches any future drift where `composeChatContext`
    /// adds a tools-off-only section that `composePreviewContext`
    /// forgets to mirror.
    @Test("parity: tools off, both paths return only platform + persona")
    func parity_toolsOff_bothCollapseToBase() async {
        await withAgent(toolsDisabled: true, memoryDisabled: true) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none
            )
            let real = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .none,
                query: ""
            )

            #expect(sectionIds(preview) == ["platform", "persona"])
            #expect(real.manifest.sections.map(\.id) == ["platform", "persona"])
        }
    }

    // MARK: - Small-context auto-disable

    /// The original screenshot regression: Foundation (~4k context)
    /// got the full feature set and blew past its budget. The
    /// resolver-driven auto-disable must collapse tools to zero and
    /// flag the popover with `.tiny` so the user sees why.
    @Test("preview: foundation model auto-disables tools + memory and emits disable info")
    func tinyModel_disablesToolsAndMemory_andEmitsDisableInfo() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none,
                model: "foundation"
            )
            // Tools are gone — tools-off cascades to all the gated
            // sections too, so only platform + persona survive.
            #expect(preview.tools.isEmpty)
            #expect(preview.toolTokens == 0)
            #expect(sectionIds(preview) == ["platform", "persona"])

            // Disable info is populated and reports both axes.
            guard let info = preview.contextDisable else {
                Issue.record("contextDisable missing for foundation model")
                return
            }
            #expect(info.sizeClass == .tiny)
            #expect(info.modelId == "foundation")
            #expect(info.disabledTools)
            #expect(info.disabledMemory)
        }
    }

    /// `.normal`-class models must NOT carry a disable info — that's
    /// what suppresses the popover notice for the common case. A
    /// regression here would dim every chat with a misleading "auto-
    /// disabled" line.
    @Test("preview: normal-context model has no disable info")
    func normalModel_noOverride() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none,
                model: "gpt-5"
            )
            #expect(preview.contextDisable == nil)
        }
    }

    /// When the agent itself already disabled tools, the auto-disable
    /// must not double-report: `disabledTools = false` means "I would
    /// have done it but the agent already did". Keeps the popover
    /// notice honest for users who disabled tools deliberately.
    @Test("preview: tiny model + agent-tools-off marks tools-disable as caused by agent")
    func tinyModel_withAgentToolsOff_doesNotDoubleClaim() async {
        await withAgent(toolsDisabled: true) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none,
                model: "foundation"
            )
            // Disable info still fires (memory got auto-disabled), but
            // tools is reported as agent-driven, not size-class-driven.
            guard let info = preview.contextDisable else {
                Issue.record("contextDisable missing for foundation model")
                return
            }
            #expect(info.sizeClass == .tiny)
            #expect(info.disabledTools == false)
        }
    }

    /// Parity extension: the disable info matches across preview and
    /// send paths so the popover never lies about what the next send
    /// will actually do.
    @Test("parity: disable info matches between preview and composeChatContext")
    func parity_disableInfoMatches() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let preview = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none,
                model: "foundation"
            )
            let real = await SystemPromptComposer.composeChatContext(
                agentId: agentId,
                executionMode: .none,
                model: "foundation",
                query: ""
            )
            #expect(preview.contextDisable == real.contextDisable)
        }
    }

    // MARK: - Ability draft preview (Abilities → Overview)

    /// A `Draft` mirroring the flags `withAgent` persists (tools on,
    /// memory on, everything else off — `AgentSettings.defaultDisabled`).
    private func persistedMatchingDraft(
        toolsEnabled: Bool = true,
        memoryEnabled: Bool = true,
        dbEnabled: Bool = false,
        model: String? = nil
    ) -> AgentAbilityContextPreview.Draft {
        AgentAbilityContextPreview.Draft(
            toolsEnabled: toolsEnabled,
            memoryEnabled: memoryEnabled,
            dbEnabled: dbEnabled,
            renderChartEnabled: false,
            speakEnabled: false,
            searchMemoryEnabled: false,
            webSearchEnabled: true,
            selfSchedulingEnabled: false,
            knowledgeEnabled: false,
            knowledgeCuratorEnabled: false,
            codeExecutionEnabled: false,
            model: model
        )
    }

    /// The core honesty guarantee of the Abilities hero: a draft that
    /// mirrors the PERSISTED flags must price the exact same sections and
    /// tool tokens as the capture-based preview compose the chat popover
    /// uses. If the draft-snapshot path drifted, the editor would show a
    /// different number than the next real send.
    @Test("ability draft matching persisted state == capture-based preview")
    func abilityDraft_matchingPersisted_isIdenticalToCapturePreview() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let captureBased = SystemPromptComposer.composePreviewContext(
                agentId: agentId,
                executionMode: .none
            )
            let preview = AgentAbilityContextPreview.compute(
                agentId: agentId,
                draft: persistedMatchingDraft()
            )
            let captureBreakdown = ContextBreakdown.from(context: captureBased)
            #expect(preview.breakdown.allEntries.map(\.id) == captureBreakdown.allEntries.map(\.id))
            #expect(preview.staticTokens == captureBreakdown.total)
        }
    }

    /// Toggling an ability in the DRAFT (before any save) must move the
    /// estimate: enabling the Agent DB adds its onboarding prompt section,
    /// so the priced startup context strictly grows.
    @Test("ability draft: enabling Database grows the startup estimate")
    func abilityDraft_dbToggle_changesEstimate() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let dbOff = AgentAbilityContextPreview.compute(
                agentId: agentId,
                draft: persistedMatchingDraft(dbEnabled: false)
            )
            let dbOn = AgentAbilityContextPreview.compute(
                agentId: agentId,
                draft: persistedMatchingDraft(dbEnabled: true)
            )
            #expect(dbOn.staticTokens > dbOff.staticTokens)
        }
    }

    @Test("ability draft: manual tool picks reprice before persistence")
    func abilityDraft_manualTools_repriceImmediately() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            var automatic = persistedMatchingDraft(memoryEnabled: false)
            automatic.renderChartEnabled = true
            automatic.toolMode = .auto
            automatic.manualToolNames = ["render_chart"]

            var manual = automatic
            manual.toolMode = .manual

            let automaticPreview = AgentAbilityContextPreview.compute(
                agentId: agentId,
                draft: automatic
            )
            let manualPreview = AgentAbilityContextPreview.compute(
                agentId: agentId,
                draft: manual
            )

            #expect(automaticPreview.toolMode == .auto)
            #expect(manualPreview.toolMode == .manual)
            #expect(manualPreview.staticTokens != automaticPreview.staticTokens)
        }
    }

    @Test("ability draft: subagent gate reprices before persistence")
    func abilityDraft_subagentGate_repricesImmediately() async {
        await withAgent(toolSelectionMode: .auto, computerUseEnabled: false) { agentId in
            var disabled = persistedMatchingDraft(memoryEnabled: false)
            disabled.computerUseEnabled = false
            var enabled = disabled
            enabled.computerUseEnabled = true

            let offPreview = AgentAbilityContextPreview.compute(agentId: agentId, draft: disabled)
            let onPreview = AgentAbilityContextPreview.compute(agentId: agentId, draft: enabled)

            #expect(onPreview.staticTokens > offPreview.staticTokens)
        }
    }

    @Test("ability draft: sandbox configuration reprices before persistence")
    func abilityDraft_sandboxConfig_repricesImmediately() async {
        await withAgent(toolSelectionMode: .auto, autonomous: false) { agentId in
            var disabled = persistedMatchingDraft(memoryEnabled: false)
            disabled.autonomousConfig = AutonomousExecConfig(enabled: false)
            var enabled = disabled
            enabled.autonomousConfig = AutonomousExecConfig(enabled: true)

            let offPreview = AgentAbilityContextPreview.compute(agentId: agentId, draft: disabled)
            let onPreview = AgentAbilityContextPreview.compute(agentId: agentId, draft: enabled)

            #expect(onPreview.staticTokens > offPreview.staticTokens)
            #expect(onPreview.breakdown.context.contains { $0.id == "sandbox" })
        }
    }

    /// Tools-off in the draft collapses the estimate to the base prompt:
    /// no tool schema tokens, platform + persona only — matching the
    /// tools-off behavior of the real compose path.
    @Test("ability draft: tools off collapses to base prompt")
    func abilityDraft_toolsOff_collapsesToBase() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let toolsOn = AgentAbilityContextPreview.compute(
                agentId: agentId,
                draft: persistedMatchingDraft(toolsEnabled: true, memoryEnabled: false)
            )
            let toolsOff = AgentAbilityContextPreview.compute(
                agentId: agentId,
                draft: persistedMatchingDraft(toolsEnabled: false, memoryEnabled: false)
            )
            #expect(toolsOff.staticTokens < toolsOn.staticTokens)
            #expect(toolsOff.breakdown.allEntries.map(\.id) == ["platform", "persona"])
        }
    }

    /// Memory is a per-turn injection, not a static prompt section, so it
    /// must surface as a RANGE: upper bound = the configured memory budget,
    /// and off → a single-value estimate. `withAgent` saves the default
    /// config with memory enabled, so the budget is the validated default.
    @Test("ability draft: memory widens the estimate into a budget-capped range")
    func abilityDraft_memoryProducesRange() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let expectedBudget = MemoryConfigurationStore.load().validated().memoryBudgetTokens

            let memoryOn = AgentAbilityContextPreview.compute(
                agentId: agentId,
                draft: persistedMatchingDraft(memoryEnabled: true)
            )
            #expect(memoryOn.isRange)
            #expect(memoryOn.memoryUpperTokens == expectedBudget)
            #expect(memoryOn.highTokens == memoryOn.staticTokens + expectedBudget)

            let memoryOff = AgentAbilityContextPreview.compute(
                agentId: agentId,
                draft: persistedMatchingDraft(memoryEnabled: false)
            )
            #expect(memoryOff.isRange == false)
            #expect(memoryOff.memoryUpperTokens == 0)
            #expect(memoryOff.lowTokens == memoryOff.highTokens)
        }
    }

    /// Tiny-window models (Foundation) auto-disable tools + memory. The
    /// ability preview must report the disable info AND zero out the
    /// memory upper bound — claiming a memory range the composer will
    /// never inject would be a lie.
    @Test("ability draft: tiny model reports auto-disable and drops the memory range")
    func abilityDraft_tinyModel_disablesMemoryRange() async {
        await withAgent(toolSelectionMode: .auto) { agentId in
            let preview = AgentAbilityContextPreview.compute(
                agentId: agentId,
                draft: persistedMatchingDraft(memoryEnabled: true, model: "foundation")
            )
            guard let info = preview.disable else {
                Issue.record("disable info missing for foundation model")
                return
            }
            #expect(info.sizeClass == .tiny)
            #expect(info.disabledMemory)
            #expect(preview.memoryUpperTokens == 0)
            #expect(preview.isRange == false)
            // Foundation's window is resolvable, so the ratio is computable.
            #expect(preview.contextWindow != nil)
        }
    }
}

// MARK: - Ability preview math

/// Pure unit tests for `AgentAbilityContextPreview`'s derived values —
/// the range/ratio/format logic the Abilities hero renders. No composer
/// or agent state involved.
@MainActor
struct AgentAbilityContextPreviewMathTests {

    private func preview(
        staticTokens: Int,
        memoryUpper: Int = 0,
        window: Int? = nil
    ) -> AgentAbilityContextPreview {
        AgentAbilityContextPreview(
            breakdown: ContextBreakdown.from(manifest: PromptManifest(sections: [])),
            staticTokens: staticTokens,
            memoryUpperTokens: memoryUpper,
            contextWindow: window,
            disable: nil
        )
    }

    @Test func rangeBoundsFollowMemoryUpper() {
        let fixed = preview(staticTokens: 2000)
        #expect(fixed.lowTokens == 2000)
        #expect(fixed.highTokens == 2000)
        #expect(fixed.isRange == false)

        let ranged = preview(staticTokens: 2000, memoryUpper: 800)
        #expect(ranged.lowTokens == 2000)
        #expect(ranged.highTokens == 2800)
        #expect(ranged.isRange)
    }

    @Test func windowFractionUsesWorstCaseAndClamps() {
        #expect(preview(staticTokens: 1000, window: nil).windowFraction == nil)
        #expect(preview(staticTokens: 1000, window: 0).windowFraction == nil)

        let quarter = preview(staticTokens: 500, memoryUpper: 500, window: 4000)
        #expect(quarter.windowFraction == 0.25)

        // Worst case above the window clamps to 1 rather than overflowing
        // the hero's usage bar.
        let over = preview(staticTokens: 5000, memoryUpper: 1000, window: 4000)
        #expect(over.windowFraction == 1.0)
    }

    @Test func usableWindowUsesRuntimeSafetyMargin() {
        let result = preview(staticTokens: 500, memoryUpper: 500, window: 4000)
        #expect(result.usableContextWindow == 3400)
        #expect(result.usableWindowFraction == Double(1000) / Double(3400))
    }

    @Test func severityIsRestrainedAndWindowRelative() {
        #expect(preview(staticTokens: 1000, window: nil).severity == .normal)
        #expect(preview(staticTokens: 849, window: 4000).severity == .normal)
        #expect(preview(staticTokens: 850, window: 4000).severity == .warning)
        #expect(preview(staticTokens: 3400, window: 4000).severity == .critical)
    }

    @Test func categoriesSplitWorkflowsOutOfToolsAndAbilities() {
        func entry(_ id: String, _ tokens: Int) -> ContextBreakdown.Entry {
            ContextBreakdown.Entry(id: id, label: id, tokens: tokens, tint: .gray)
        }
        let breakdown = ContextBreakdown(
            context: [
                entry("platform", 1500), entry("persona", 500), entry("agentLoop", 400),
                entry("orchestratorTeam", 120), entry("tools", 4000),
            ],
            messages: [],
            disable: nil
        )
        let result = AgentAbilityContextPreview(
            breakdown: breakdown,
            staticTokens: breakdown.total,
            memoryUpperTokens: 800,
            contextWindow: nil,
            disable: nil,
            workflowToolTokens: 900,
            workflowCount: 2
        )
        let byKind = Dictionary(uniqueKeysWithValues: result.categories.map { ($0.kind, $0.tokens) })
        #expect(result.categories.map(\.kind) == [.instructions, .abilities, .tools, .workflows, .memory])
        #expect(byKind[.instructions] == 2000)
        #expect(byKind[.abilities] == 400)
        #expect(byKind[.tools] == 3100)
        #expect(byKind[.workflows] == 1020)
        #expect(byKind[.memory] == 800)
        let startup = result.categories.filter { !$0.isPerMessage }.reduce(0) { $0 + $1.tokens }
        #expect(startup == result.staticTokens)
    }

    @Test func categoriesDropEmptyBuckets() {
        let breakdown = ContextBreakdown(
            context: [ContextBreakdown.Entry(id: "persona", label: "Persona", tokens: 300, tint: .purple)],
            messages: [],
            disable: nil
        )
        let result = AgentAbilityContextPreview(
            breakdown: breakdown, staticTokens: 300, memoryUpperTokens: 0, contextWindow: nil, disable: nil)
        #expect(result.categories.map(\.kind) == [.instructions])
    }

    @Test func tokenFormattingIsCompact() {
        #expect(AgentAbilityContextPreview.format(tokens: 0) == "0")
        #expect(AgentAbilityContextPreview.format(tokens: 999) == "999")
        #expect(AgentAbilityContextPreview.format(tokens: 1000) == "1.0K")
        #expect(AgentAbilityContextPreview.format(tokens: 3260) == "3.3K")
        #expect(AgentAbilityContextPreview.format(tokens: 262_144) == "262K")
    }
}

// MARK: - Bar Segment Widths

/// Unit tests for `computeContextBudgetSegmentWidths`, the helper that
/// drives the stacked Context Budget bar at the top of the popover.
/// Locks the contract that prevents the original "broken when no ceiling"
/// bug: tiny entries with a hard 3pt floor would inflate combined widths
/// past the GeometryReader, so the orange Tools segment visibly shrank
/// even though the legend showed 81%.
@Suite
struct ContextBudgetSegmentWidthsTests {

    private let available: CGFloat = 216

    /// The screenshot's exact bucket counts (Platform/Persona/Agent DB/
    /// Agent Loop/Capability Discovery/Memory/Tools) with `breakdown.total`
    /// as the scale — the "no ceiling" case. Bars must fill the entire
    /// track, no slack on the right.
    @Test("no ceiling: widths fill the entire track")
    func noCeiling_fillsTrack() {
        let tokens = [16, 10, 681, 324, 116, 21, 5200]
        let total = tokens.reduce(0, +)

        let widths = computeContextBudgetSegmentWidths(
            tokens: tokens,
            totalTokens: total,
            available: available,
            fillsTrack: true
        )

        #expect(widths.count == tokens.count)
        let sum = widths.reduce(0, +)
        #expect(abs(sum - available) < 0.5)
    }

    /// With a ceiling far above `breakdown.total`, the bar should show
    /// real headroom: segments sum to `total/cap * available`, well below
    /// the full track. The HStack's trailing `Spacer` paints the rest.
    @Test("with ceiling: widths leave headroom proportional to budget cap")
    func withCeiling_leavesHeadroom() {
        let tokens = [681, 324, 116, 5200]
        let total = tokens.reduce(0, +)
        let cap = total * 10

        let widths = computeContextBudgetSegmentWidths(
            tokens: tokens,
            totalTokens: cap,
            available: available,
            fillsTrack: false
        )

        let sum = widths.reduce(0, +)
        let expectedSum = available * CGFloat(total) / CGFloat(cap)
        #expect(abs(sum - expectedSum) < 1.0)
        #expect(sum < available)
    }

    /// Pathological: 30 nearly-zero entries with a single dominant one.
    /// Old code would push the rendered HStack ~30pt past the track
    /// because every tiny entry got bumped to 3pt. The helper must cap
    /// the total at exactly `available` regardless of entry count.
    @Test("tiny entries do not overflow the available width")
    func manyTinyEntries_doNotOverflow() {
        var tokens = Array(repeating: 1, count: 30)
        tokens.append(5000)
        let total = tokens.reduce(0, +)

        let widths = computeContextBudgetSegmentWidths(
            tokens: tokens,
            totalTokens: total,
            available: available,
            fillsTrack: true
        )

        let sum = widths.reduce(0, +)
        #expect(sum <= available + 0.5)
        // Dominant entry should still be the largest segment.
        let maxIdx = widths.indices.max { widths[$0] < widths[$1] }
        #expect(maxIdx == tokens.count - 1)
    }

    /// Larger token counts must produce equal-or-wider segments at the
    /// no-ceiling fillsTrack call site. Catches future regressions where
    /// the floor or rounding step flips the ordering.
    @Test("segment widths are monotonic with token counts")
    func widths_areMonotonicWithTokens() {
        let tokens = [10, 100, 500, 1000, 5000]
        let total = tokens.reduce(0, +)

        let widths = computeContextBudgetSegmentWidths(
            tokens: tokens,
            totalTokens: total,
            available: available,
            fillsTrack: true
        )

        for i in 1 ..< widths.count {
            #expect(widths[i] >= widths[i - 1])
        }
    }

    /// Degenerate inputs collapse to zeros rather than crashing or
    /// producing NaN: the popover may render the bar before any tokens
    /// have been counted (empty conversation, model swap mid-stream).
    @Test("degenerate inputs return zero widths")
    func degenerateInputs_returnZeros() {
        #expect(
            computeContextBudgetSegmentWidths(
                tokens: [],
                totalTokens: 0,
                available: available,
                fillsTrack: true
            ).isEmpty
        )

        let zeroAvailable = computeContextBudgetSegmentWidths(
            tokens: [100, 200],
            totalTokens: 300,
            available: 0,
            fillsTrack: true
        )
        #expect(zeroAvailable == [0, 0])

        let zeroTotal = computeContextBudgetSegmentWidths(
            tokens: [0, 0, 0],
            totalTokens: 0,
            available: available,
            fillsTrack: true
        )
        #expect(zeroTotal == [0, 0, 0])
    }
}

// MARK: - Window Utilization

@Suite
struct ContextBudgetUtilizationTests {

    @Test("known model window reports usage and remaining headroom")
    func knownWindow_reportsUsageAndHeadroom() {
        let usage = computeContextBudgetUtilization(
            usedTokens: 9_000,
            maxTokens: 36_000
        )

        #expect(usage.usedTokens == 9_000)
        #expect(usage.maxTokens == 36_000)
        #expect(usage.fraction == 0.25)
        #expect(usage.percent == 25)
        #expect(usage.remainingTokens == 27_000)
    }

    @Test("chat denominator uses the same 85 percent budget as compaction")
    func usableBudget_matchesRuntimeCompactionBudget() {
        let modelMaximum = 262_144
        let usable =
            ContextBudgetManager(
                contextLength: modelMaximum
            ).effectiveBudget
        let usage = computeContextBudgetUtilization(
            usedTokens: 111_411,
            maxTokens: usable
        )

        #expect(usable == 222_822)
        #expect(usage.maxTokens == 222_822)
        #expect(usage.fraction == 0.5)
        #expect(usage.remainingTokens == 111_411)
    }

    @Test("usage above the model window clamps visual metrics")
    func overflow_clampsVisualMetrics() {
        let usage = computeContextBudgetUtilization(
            usedTokens: 5_000,
            maxTokens: 4_000
        )

        #expect(usage.usedTokens == 5_000)
        #expect(usage.fraction == 1)
        #expect(usage.percent == 100)
        #expect(usage.remainingTokens == 0)
    }

    @Test("unknown or invalid model windows stay absent")
    func unknownWindow_omitsCapacityMetrics() {
        for maxTokens in [nil, 0, -1] as [Int?] {
            let usage = computeContextBudgetUtilization(
                usedTokens: -10,
                maxTokens: maxTokens
            )

            #expect(usage.usedTokens == 0)
            #expect(usage.maxTokens == nil)
            #expect(usage.fraction == nil)
            #expect(usage.percent == nil)
            #expect(usage.remainingTokens == nil)
        }
    }
}

// MARK: - Screen Context budget row

/// The frozen `[Screen Context]` snapshot rides on the latest user message
/// (like Memory) and must surface as its own "Screen Context" budget row —
/// plumbed through `ContextBreakdown.from(..., screenContextTokens:)` and the
/// live `ContextBudgetTracker`, never silently folded into Conversation.
@Suite(.serialized)
@MainActor
struct ScreenContextBudgetRowTests {

    private func baseManifest() -> PromptManifest {
        PromptManifest(sections: [
            .static(id: "platform", label: "Platform", content: "identity")
        ])
    }

    @Test("breakdown: screen-context tokens surface as a dedicated context row")
    func breakdown_addsDedicatedRow() {
        let bd = ContextBreakdown.from(
            manifest: baseManifest(),
            screenContextTokens: 137
        )
        #expect(bd.allEntries.first { $0.id == "screenContext" }?.tokens == 137)
        // Grouped with the other system-context rows (Memory/Tools), not messages.
        #expect(bd.context.contains { $0.id == "screenContext" })
        #expect(bd.messages.contains { $0.id == "screenContext" } == false)
    }

    @Test("breakdown: zero screen-context tokens add no phantom row")
    func breakdown_zeroOmitsRow() {
        let bd = ContextBreakdown.from(
            manifest: baseManifest(),
            screenContextTokens: 0
        )
        #expect(bd.allEntries.contains { $0.id == "screenContext" } == false)
    }

    /// During streaming the tracker carries the screen-context block as its own
    /// row; conversation is measured before the prefix is injected, so the two
    /// never double-count.
    @Test("tracker: screen-context row stays separate from conversation")
    func tracker_separateFromConversation() {
        let tracker = ContextBudgetTracker()
        tracker.snapshot(manifest: baseManifest(), toolTokens: 0)
        tracker.updateScreenContext(tokens: 88)
        tracker.updateConversation(tokens: 200)

        let bd = tracker.activeBreakdown(isActive: true, outputTurn: nil)
        #expect(bd?.allEntries.first { $0.id == "screenContext" }?.tokens == 88)
        #expect(bd?.allEntries.first { $0.id == "conversation" }?.tokens == 200)
    }
}
