import Foundation
import Testing

@testable import OsaurusCore

struct AgentGenerationSettingsTests {
    static let explicit = AgentGenerationSettings(
        topP: 0, topK: 0, minP: 0, repetitionPenalty: 1,
        frequencyPenalty: 0, presencePenalty: 0, seed: -7, stop: [],
        enableThinking: false, reasoningEffort: "low",
        templateKwargs: [
            "custom": .object([
                "enabled": .bool(false), "count": .number(0),
                "values": .array([.null, .string("value")]),
            ])
        ], speculativeDecoding: false
    )

    @Test("agent JSON keeps explicit zero and false without duplicating temperature or token limits")
    func agentJSONRoundTripAndLegacyInheritance() throws {
        let agent = Agent(
            name: "Generation fixture", temperature: 0, maxTokens: 1234,
            generationSettings: Self.explicit,
            autonomousExec: AutonomousExecConfig(enabled: false)
        )
        let data = try JSONEncoder().encode(agent)
        let decoded = try JSONDecoder().decode(Agent.self, from: data)
        #expect(decoded.generationSettings == Self.explicit)
        #expect(decoded.temperature == 0)
        #expect(decoded.maxTokens == 1234)

        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let settings = try #require(json["generationSettings"] as? [String: Any])
        #expect(settings["temperature"] == nil)
        #expect(settings["max_tokens"] == nil)
        #expect(settings["maxTokens"] == nil)
        #expect(settings["topP"] == nil)
        #expect(settings["top_p"] as? Double == 0)
        #expect(settings["enable_thinking"] as? Bool == false)

        json.removeValue(forKey: "generationSettings")
        let legacy = try JSONSerialization.data(withJSONObject: json)
        let inherited = try JSONDecoder().decode(Agent.self, from: legacy)
        #expect(inherited.generationSettings == nil)
        #expect(inherited.temperature == 0)
        #expect(inherited.maxTokens == 1234)
    }

    @Test("empty settings inherit while explicit empty collections remain configured")
    func emptyAndExplicitValues() throws {
        #expect(AgentGenerationSettings().isEmpty)
        #expect(!AgentGenerationSettings(topK: 0).isEmpty)
        #expect(!AgentGenerationSettings(enableThinking: false).isEmpty)
        #expect(!AgentGenerationSettings(stop: []).isEmpty)
        #expect(!AgentGenerationSettings(templateKwargs: [:]).isEmpty)
        try AgentGenerationSettings().validate()
        try Self.explicit.validate()
    }

    @Test("validation shares the request contracts without imposing provider-specific penalty bounds")
    func validatesExistingContracts() throws {
        let invalid = [
            AgentGenerationSettings(topP: -0.1),
            AgentGenerationSettings(topP: 1.1),
            AgentGenerationSettings(topP: .nan),
            AgentGenerationSettings(topK: -1),
            AgentGenerationSettings(minP: .infinity),
            AgentGenerationSettings(repetitionPenalty: 0),
            AgentGenerationSettings(frequencyPenalty: .nan),
            AgentGenerationSettings(presencePenalty: -.infinity),
            AgentGenerationSettings(reasoningEffort: "  "),
            AgentGenerationSettings(templateKwargs: ["messages": .array([])]),
        ]
        for settings in invalid {
            #expect(throws: (any Error).self) { try settings.validate() }
        }
        try AgentGenerationSettings(
            frequencyPenalty: -3, presencePenalty: 3, reasoningEffort: "model-specific-level"
        ).validate()
    }

    @Test("context length cap round-trips, inherits when omitted, and rejects a non-positive value")
    func contextLengthCap() throws {
        let capped = AgentGenerationSettings(contextLengthCap: 32_768)
        #expect(!capped.isEmpty)
        let data = try JSONEncoder().encode(capped)
        let decoded = try JSONDecoder().decode(AgentGenerationSettings.self, from: data)
        #expect(decoded.contextLengthCap == 32_768)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["context_length_cap"] as? Int == 32_768)

        let inherited = try JSONDecoder().decode(AgentGenerationSettings.self, from: Data("{}".utf8))
        #expect(inherited.contextLengthCap == nil)
        #expect(inherited.isEmpty)
        let explicitNull = try JSONDecoder().decode(
            AgentGenerationSettings.self, from: Data(#"{"context_length_cap":null}"#.utf8))
        #expect(explicitNull.contextLengthCap == nil)

        #expect(throws: (any Error).self) {
            try AgentGenerationSettings(contextLengthCap: 0).validate()
        }
        #expect(throws: (any Error).self) {
            try AgentGenerationSettings(contextLengthCap: -32).validate()
        }
        try AgentGenerationSettings(contextLengthCap: 32_768).validate()
    }

    @Test("expert offload mode and percent backward-compat decode, validate 0...100, and derive override")
    func expertOffloadSettings() throws {
        // Backward-compatible decode when keys are omitted or null
        let empty = try JSONDecoder().decode(AgentGenerationSettings.self, from: Data("{}".utf8))
        #expect(empty.expertOffloadMode == nil)
        #expect(empty.expertOffloadPercent == nil)
        #expect(empty.expertOffloadOverride == nil)
        #expect(empty.isEmpty)

        // Round-trip snake_case JSON encoding
        let offload = AgentGenerationSettings(expertOffloadMode: .on, expertOffloadPercent: 75)
        #expect(!offload.isEmpty)
        #expect(offload.expertOffloadOverride == TrexExpertOffloadOverride(mode: .on, offloadPercent: 75))
        let data = try JSONEncoder().encode(offload)
        let decoded = try JSONDecoder().decode(AgentGenerationSettings.self, from: data)
        #expect(decoded == offload)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["expert_offload_mode"] as? String == "on")
        #expect(json["expert_offload_percent"] as? Int == 75)

        // Off/Auto drop offloadPercent on derived override
        let off = AgentGenerationSettings(expertOffloadMode: .off, expertOffloadPercent: 80)
        #expect(off.expertOffloadOverride == TrexExpertOffloadOverride(mode: .off, offloadPercent: nil))
        let auto = AgentGenerationSettings(expertOffloadMode: .auto, expertOffloadPercent: 80)
        #expect(auto.expertOffloadOverride == TrexExpertOffloadOverride(mode: .auto, offloadPercent: nil))

        // Validation enforces 0...100
        try AgentGenerationSettings(expertOffloadMode: .on, expertOffloadPercent: 0).validate()
        try AgentGenerationSettings(expertOffloadMode: .on, expertOffloadPercent: 50).validate()
        try AgentGenerationSettings(expertOffloadMode: .on, expertOffloadPercent: 100).validate()
        #expect(throws: (any Error).self) {
            try AgentGenerationSettings(expertOffloadMode: .on, expertOffloadPercent: -1).validate()
        }
        #expect(throws: (any Error).self) {
            try AgentGenerationSettings(expertOffloadMode: .on, expertOffloadPercent: 101).validate()
        }
    }
}

@MainActor
@Suite(.serialized)
struct AgentGenerationSettingsPersistenceTests {
    @Test("save, refresh and duplicate preserve custom-agent defaults")
    func storeAndDuplicate() async throws {
        try await ChatHistoryTestStorage.run {
            let agent = Agent(
                name: "Generation fixture", temperature: 0, maxTokens: 1234,
                generationSettings: AgentGenerationSettingsTests.explicit,
                autonomousExec: AutonomousExecConfig(enabled: false)
            )
            AgentStore.save(agent)
            AgentManager.shared.refresh()
            #expect(AgentStore.load(id: agent.id)?.generationSettings == agent.generationSettings)
            #expect(AgentManager.shared.effectiveGenerationSettings(for: agent.id) == agent.generationSettings)
            #expect(AgentManager.shared.effectiveGenerationSettings(for: Agent.defaultId) == nil)
            #expect(AgentManager.shared.effectiveGenerationSettings(for: UUID()) == nil)
            let copy = AgentManager.duplicateRecord(from: agent, name: "Generation copy")
            #expect(copy.id != agent.id)
            #expect(copy.generationSettings == agent.generationSettings)
            #expect(copy.temperature == 0)
            #expect(copy.maxTokens == 1234)
        }
    }

    @Test("both backup identity-recovery paths preserve generation settings")
    func recoveryCopies() async throws {
        try await ChatHistoryTestStorage.run {
            let owner = Agent(
                name: "Owner", generationSettings: AgentGenerationSettingsTests.explicit,
                agentAddress: "fixture-address",
                autonomousExec: AutonomousExecConfig(enabled: false)
            )
            AgentStore.save(owner)
            // A cached load can precede the queued mkdir/write. This disk read
            // drains pending writes before the fixture writes adjacent backups.
            #expect(try AgentStore.loadPersisted(id: owner.id).id == owner.id)
            #expect(AgentStore.load(id: owner.id) != nil)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601

            // A UUID conflict creates a new record through recoveredConflictCopy.
            let conflictURL = OsaurusPaths.agents().appendingPathComponent("conflict.json.bak")
            try encoder.encode(owner).write(to: conflictURL)
            let copied = try AgentStore.restoreRecoverableBackup(at: conflictURL)
            #expect(copied.id != owner.id)
            #expect(copied.generationSettings == owner.generationSettings)

            // A distinct UUID with a conflicting address uses clearingRecoveredIdentity.
            let identityConflict = Agent(
                name: "Identity conflict", generationSettings: owner.generationSettings,
                agentAddress: owner.agentAddress,
                autonomousExec: AutonomousExecConfig(enabled: false)
            )
            let identityURL = OsaurusPaths.agents().appendingPathComponent("identity.json.bak")
            try encoder.encode(identityConflict).write(to: identityURL)
            let cleared = try AgentStore.restoreRecoverableBackup(at: identityURL)
            #expect(cleared.id == identityConflict.id)
            #expect(cleared.agentAddress == nil)
            #expect(cleared.generationSettings == owner.generationSettings)
        }
    }
}
