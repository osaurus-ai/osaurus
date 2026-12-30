import Foundation
import MLXLMCommon
import Testing
@testable import OsaurusCore

@Suite("Muse Glimmer 1.5 model selector, reasoning effort, and agent config wiring")
struct MuseGlimmer15SelectorAndAgentConfigTests {

    @Test("DeclaredReasoningEffort parses Muse Glimmer 1.5 chat.reasoning levels and xhigh default")
    func parsesMuseGlimmer15JangConfig() throws {
        let jangJSON = """
        {
          "chat": {
            "reasoning_default": "xhigh",
            "reasoning": {
              "supported": true,
              "parser": "muse_glimmer",
              "think_in_template": false,
              "template_key": "reasoning_effort",
              "levels": ["low", "medium", "high", "xhigh"],
              "effort_map": {"low": 8, "medium": 32, "high": 256, "xhigh": 512},
              "default_mode": "xhigh"
            }
          }
        }
        """
        let decl = try #require(
            DeclaredReasoningEffort.parseJangDeclaration(data: Data(jangJSON.utf8))
        )
        guard case .modeKwargs(let levels, let defaultLevel, let kwargs) = decl.control else {
            Issue.record("Expected .modeKwargs, got \(String(describing: decl.control))")
            return
        }
        #expect(levels == ["low", "medium", "high", "xhigh"])
        #expect(defaultLevel == "xhigh")
        #expect(kwargs["none"] == nil)
        #expect(kwargs["xhigh"]?["reasoning_effort"] == .string("xhigh"))
        #expect(kwargs["low"]?["reasoning_effort"] == .string("low"))
    }

    @Test("DeclaredReasoningEffort template fallback supports Muse Glimmer 1.0 reasoning_strength")
    func templateFallbackSupportsReasoningStrength() throws {
        let tpl = """
        {%- set rs = reasoning_strength if reasoning_strength is defined else 'high' -%}
        {{- 'Reasoning strength: ' + rs + '.' -}}
        """
        let decl = try #require(DeclaredReasoningEffort.templateDerivedDeclaration(template: tpl))
        guard case .modeKwargs(let levels, let defaultLevel, let kwargs) = decl.control else {
            Issue.record("Expected .modeKwargs for reasoning_strength template")
            return
        }
        #expect(levels == ["low", "medium", "high", "xhigh"])
        #expect(defaultLevel == "high")
        #expect(kwargs["high"]?["reasoning_strength"] == .string("high"))
    }

    @Test("AgentGenerationReasoningChoices resolves local static-profile Muse Glimmer effort options")
    func localStaticProfileMuseGlimmerValidatesInAgentSettings() throws {
        let modelID = "OsaurusAI/Muse-Glimmer-1.5-30B-JANGH2"
        let options = ModelProfileRegistry.options(for: modelID)
        let choices = AgentGenerationReasoningChoices.resolved(
            modelID: modelID,
            localCapability: .none,
            efforts: nil,
            options: options,
            isLocal: true
        )
        let resolvedEfforts = try #require(choices.efforts)
        #expect(resolvedEfforts.levels.map(\.id) == ["low", "medium", "high", "xhigh"])

        var settings = AgentGenerationSettings()
        settings.reasoningEffort = "xhigh"
        try choices.validate(settings: settings)
    }

    @Test("ChatModelControls strips reasoning_strength alias alongside reasoning_effort")
    func chatModelControlsStripsReasoningStrengthAlias() {
        var saved = AgentGenerationSettings()
        saved.templateKwargs = [
            "reasoning_strength": .string("low"),
            "custom_flag": .bool(true),
        ]
        var controls = ChatModelControls()
        controls.chooseReasoningEffort("xhigh")
        let merged = controls.applying(to: saved)
        #expect(merged?.reasoningEffort == "xhigh")
        #expect(merged?.templateKwargs?["reasoning_strength"] == nil)
        #expect(merged?.templateKwargs?["custom_flag"] == .bool(true))
    }

    @Test("SubagentScope canonicalizes org-prefixed vs bare model names for inheritance")
    func subagentScopeCanonicalizesModelNames() {
        let scope = SubagentScope(
            sessionId: "test-session",
            toolCallId: "test-tool",
            agentId: Agent.defaultId,
            parentModelName: "OsaurusAI/Muse-Glimmer-1.5-30B-JANGH2",
            enableThinking: nil,
            reasoningEffort: "xhigh",
            speculativeDecoding: true,
            keepCacheInRAM: true
        )
        #expect(scope.reasoningEffort(forDelegatedModel: "Muse-Glimmer-1.5-30B-JANGH2") == "xhigh")
        #expect(scope.speculativeDecoding(forDelegatedModel: "Muse-Glimmer-1.5-30B-JANGH2") == true)
        #expect(scope.keepCacheInRAM(forDelegatedModel: "Muse-Glimmer-1.5-30B-JANGH2") == true)
        #expect(scope.reasoningEffort(forDelegatedModel: "Other-Model") == nil)
    }

    @Test("Muse Glimmer 1.5 bundle sampling defaults (temp=1.0, top_p=0.95, top_k=64) propagate end-to-end")
    func museGlimmer15BundleSamplingDefaultsPropagateToGenerateParameters() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("muse-glimmer-sampling-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let genConfig = """
        {
          "do_sample": true,
          "temperature": 1.0,
          "top_p": 0.95,
          "top_k": 64
        }
        """
        let jangConfig = """
        {
          "chat": {
            "sampling_defaults": {
              "do_sample": true,
              "temperature": 1.0,
              "top_p": 0.95,
              "top_k": 64
            }
          }
        }
        """
        try Data(genConfig.utf8).write(to: tempDir.appendingPathComponent("generation_config.json"))
        try Data(jangConfig.utf8).write(to: tempDir.appendingPathComponent("jang_config.json"))

        let bundleDefaults = LocalGenerationDefaults.load(fromDirectory: tempDir)
        #expect(bundleDefaults.temperature == 1.0)
        #expect(bundleDefaults.topP == 0.95)
        #expect(bundleDefaults.topK == 64)

        // Fresh user settings leave temperature/topP/topK nil so bundle defaults win.
        let runtimeDefaults = VMLXServerGenerationDefaults(
            streamInterval: 1,
            maxTokens: nil,
            temperature: nil,
            topP: nil,
            topK: nil,
            minP: nil,
            repetitionPenalty: nil
        )
        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "Muse-Glimmer-1.5-30B-JANG_6M",
            generation: GenerationParameters(temperature: nil, maxTokens: 4096),
            runtimeDefaults: runtimeDefaults,
            maxBatchSize: 1,
            modelDefaults: bundleDefaults
        )
        #expect(effective.temperature == 1.0)
        #expect(effective.topP == 0.95)
        #expect(effective.topK == 64)

        let mlxParams = ModelRuntime.makeGenerateParameters(
            temperature: effective.temperature,
            maxTokens: effective.maxTokens,
            topP: effective.topP,
            topK: effective.topK,
            minP: effective.minP,
            repetitionPenalty: effective.repetitionPenalty,
            modelName: "Muse-Glimmer-1.5-30B-JANG_6M"
        )
        #expect(mlxParams.temperature == 1.0)
        #expect(mlxParams.topP == 0.95)
        #expect(mlxParams.topK == 64)

        // Precedence: request > user settings > bundle > engine default.
        var userOverride = runtimeDefaults
        userOverride.topK = 40
        let userEffective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "Muse-Glimmer-1.5-30B-JANG_6M",
            generation: GenerationParameters(temperature: nil, maxTokens: 4096),
            runtimeDefaults: userOverride,
            maxBatchSize: 1,
            modelDefaults: bundleDefaults
        )
        #expect(userEffective.topK == 40)

        let requestEffective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "Muse-Glimmer-1.5-30B-JANG_6M",
            generation: GenerationParameters(temperature: nil, maxTokens: 4096, topKOverride: 20),
            runtimeDefaults: userOverride,
            maxBatchSize: 1,
            modelDefaults: bundleDefaults
        )
        #expect(requestEffective.topK == 20)
    }
}
