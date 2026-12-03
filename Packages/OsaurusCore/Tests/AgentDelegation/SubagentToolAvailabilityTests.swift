//
//  SubagentToolAvailabilityTests.swift
//  osaurusTests
//
//  Pins the base-schema contract for the image tool and the delegation surface.
//  There is no global master switch anymore: image is ALWAYS present in the
//  base schema (a superset), delegation rides `run_workflow` (the retired
//  `spawn_agent` is registered nowhere), and the per-agent narrowing happens in
//  `SystemPromptComposer.resolveTools` (covered by
//  `SubagentCapabilityRegistryTests.delegationVisibilitySemantics`). Here we pin
//  the always-present base contract and the execution-time per-agent rejection.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Agent delegation tool availability", .serialized)
struct SubagentToolAvailabilityTests {
    @Test
    func imageIsAlwaysInTheBaseSchemaAndSpawnAgentIsGone() async throws {
        // No master switch → the base (no-agent-context) schema always carries
        // image. Off-by-default is enforced per agent in `resolveTools`, not by
        // hiding the tools from the base set.
        try await withDelegationSandboxAsync(configuration: .default) {
            let names = await MainActor.run {
                Set(ToolRegistry.shared.alwaysLoadedSpecs(mode: .none).map(\.function.name))
            }
            #expect(names.contains("image"))
            #expect(!names.contains("spawn_agent"))
            #expect(!names.contains("spawn_model"))
            #expect(!names.contains("spawn_batch"))
        }
    }

    @Test
    func imageSpecIsAlwaysLoadable() async throws {
        // The global spec/availability queries no longer apply a delegation
        // gate; they return the spec and carry no "agent delegation is disabled"
        // reason. The agent-scoped narrowing has the agent context these lack.
        try await withDelegationSandboxAsync(configuration: .default) {
            let (imageSpecs, spawnAgentSpecs, imageAvail, spawnAgentAvail) =
                await MainActor.run {
                    (
                        ToolRegistry.shared.specs(forTools: ["image"]).map(\.function.name),
                        ToolRegistry.shared.specs(forTools: ["spawn_agent"]).map(\.function.name),
                        ToolRegistry.shared.availability(forTool: "image"),
                        ToolRegistry.shared.availability(forTool: "spawn_agent")
                    )
                }

            #expect(imageSpecs == ["image"])
            #expect(spawnAgentSpecs.isEmpty)
            #expect(!imageAvail.detail.contains("agent delegation is disabled"))
            #expect(spawnAgentAvail.primaryReason == .notRegistered)
        }
    }

    @Test
    func mainChatImageOffRejectsStaleToolExecution() async throws {
        // The main chat ships with image off; executing the tool anyway is
        // rejected per-agent ("not enabled for this agent"), not by a global
        // master gate.
        try await withDelegationSandboxAsync(configuration: .default) {
            let result = try await ImageTool().execute(
                argumentsJSON: #"{"prompt":"green apple"}"#
            )

            #expect(ToolEnvelope.isError(result))
            #expect(ToolEnvelope.failureMessage(result).contains("not enabled for this agent"))
        }
    }

    @Test
    func delegationRejectsAnAgentOutsideThePool() async throws {
        try await withDelegationSandboxAsync(configuration: .default) {
            let result = await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
                await SubagentSession.run(
                    TextSubagentKind(
                        agentID: UUID(uuidString: "00000000-0000-4000-8000-000000000099")!,
                        input: "Summarize this small function."),
                    tool: RunWorkflowTool.toolName)
            }

            #expect(ToolEnvelope.isError(result))
            #expect(ToolEnvelope.failureMessage(result).contains("not spawnable"))
        }
    }

    private func withDelegationSandboxAsync(
        configuration: SubagentConfiguration,
        body: () async throws -> Void
    ) async throws {
        // Cross-suite lock: `SubagentConfigurationStore` mutates a
        // process-global override + snapshot cache that
        // `SubagentConfigurationStoreTests` also stamps. `.serialized`
        // only orders THIS suite; the lock keeps the global stable while
        // we read the delegation-gated schema. See SubagentStoreTestLock.
        let lease = await acquireSubagentStoreSandbox("agent-delegation-tools")
        defer { lease.release() }
        SubagentConfigurationStore.save(configuration)
        try await body()
    }
}
