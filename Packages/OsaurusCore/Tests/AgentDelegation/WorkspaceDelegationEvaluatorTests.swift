//
//  WorkspaceDelegationEvaluatorTests.swift
//  OsaurusCoreTests
//
//  The model-free bridge the `WorkspaceDelegation` eval suite rides on:
//  a scripted roster through the production resolver, the offline refusal
//  copy, each target's own permission policy and the artifact relay caps.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("WorkspaceDelegationEvaluator")
struct WorkspaceDelegationEvaluatorTests {
    private static let acme = "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa01"
    private static let beta = "0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb01"

    private static func shared(
        _ name: String, workspace: String, workspaceName: String, address: String,
        online: Bool = true, lastSeenSecondsAgo: Int? = nil
    ) -> WorkspaceDelegationEvaluator.SharedAgent {
        .init(
            name: name, workspaceId: workspace, workspaceName: workspaceName, address: address,
            online: online, lastSeenSecondsAgo: lastSeenSecondsAgo)
    }

    @Test("offline shared agent yields the dispatcher's exact refusal and never reaches approval")
    @MainActor
    func offlineRefusal() {
        let scenario = WorkspaceDelegationEvaluator.Scenario(
            localAgents: ["Coder"],
            sharedAgents: [
                Self.shared("Research", workspace: "ws-acme", workspaceName: "Acme", address: Self.acme,
                            online: false, lastSeenSecondsAgo: 120)
            ],
            localPolicy: "always_allow", workspacePolicy: "ask",
            steps: [.init(targets: ["Research@Acme"], artifacts: nil), .init(targets: ["Coder"], artifacts: nil)]
        )
        let observed = WorkspaceDelegationEvaluator.run(scenario)
        #expect(observed.count == 2)
        #expect(observed[0].resolutions == ["workspace:Research@Acme"])
        #expect(observed[0].refusals[0].hasPrefix("Workspace agent Research is offline (last seen 2 min ago)."))
        #expect(observed[0].refusals[0].hasSuffix("Pick a different agent for this task, or report that it is unavailable."))
        #expect(observed[0].policies == [""])
        #expect(observed[1] == .init(
            resolutions: ["local:Coder"], refusals: [""], policies: ["always_allow"],
            returnedArtifacts: [], omittedArtifacts: []))
    }

    @Test("ambiguity lists the deterministic local id and both Name@Workspace forms")
    @MainActor
    func ambiguityForms() {
        let scenario = WorkspaceDelegationEvaluator.Scenario(
            localAgents: ["Research"],
            sharedAgents: [
                Self.shared("Research", workspace: "ws-acme", workspaceName: "Acme", address: Self.acme),
                Self.shared("Research", workspace: "ws-beta", workspaceName: "Beta Team", address: Self.beta),
            ],
            localPolicy: "always_allow", workspacePolicy: "ask",
            steps: [.init(targets: ["Research"], artifacts: nil),
                    .init(targets: ["Research@Acme", "Coder"], artifacts: nil)]
        )
        let observed = WorkspaceDelegationEvaluator.run(scenario)
        #expect(observed[0].resolutions == [
            "ambiguous:00000000-0000-4000-8000-000000000001|Research@Acme|Research@Beta Team"
        ])
        #expect(observed[1].resolutions == ["workspace:Research@Acme", "not_found"])
        // Only the resolved target reaches approval.
        #expect(observed[1].policies == ["ask", ""])
    }

    @Test("mixed message: each target runs under its own kind's policy, artifacts honour the caps")
    @MainActor
    func mixedWaveAndArtifacts() {
        func scenario(workspacePolicy: String) -> WorkspaceDelegationEvaluator.Scenario {
            .init(
                localAgents: ["Coder"],
                sharedAgents: [Self.shared("Analyst", workspace: "ws-acme", workspaceName: "Acme", address: Self.acme)],
                localPolicy: "always_allow", workspacePolicy: workspacePolicy,
                steps: [
                    .init(
                        targets: ["Coder", "Analyst@Acme"],
                        artifacts: [
                            .init(name: "report.md", sizeBytes: 1200, isDirectory: nil),
                            .init(name: "dataset.bin", sizeBytes: 5_000_000, isDirectory: nil),
                            .init(name: "out", sizeBytes: 0, isDirectory: true),
                        ])
                ])
        }
        let ask = WorkspaceDelegationEvaluator.run(scenario(workspacePolicy: "ask"))[0]
        #expect(ask.policies == ["always_allow", "ask"])
        #expect(ask.returnedArtifacts == ["report.md"])
        #expect(ask.omittedArtifacts == ["dataset.bin:too_large", "out:directory"])

        let deny = WorkspaceDelegationEvaluator.run(scenario(workspacePolicy: "deny"))[0]
        #expect(deny.policies == ["always_allow", "deny"])
    }
}
