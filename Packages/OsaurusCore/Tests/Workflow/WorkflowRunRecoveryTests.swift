//
//  WorkflowRunRecoveryTests.swift
//  OsaurusCoreTests
//
//  What a failed run's page offers to fix in place: the keys the failed
//  step read, the Set Up step that holds the fix, and whose value the run
//  used when an agent keeps its own.
//

import Foundation
import Testing

@testable import OsaurusCore

struct WorkflowRunRecoveryTests {

    private static let token = SecretRequirement(key: "X_BEARER_TOKEN", label: "X API bearer token")
    private static let other = SecretRequirement(key: "OTHER_KEY", label: "Other")

    private func definition(_ failing: WorkflowNode) -> WorkflowDefinition {
        WorkflowDefinition(
            inputSchema: WF.object([:]), outputSchema: WF.object([:]),
            nodes: [WorkflowNode(id: "clean", name: "Clean up your handle", kind: .code(CodeSpec(source: "x"))), failing])
    }

    private func failedRun(
        at nodeID: String, kind: String, fixIn: NodeRunFailure.FixIn = .setup,
        caller: WorkflowCaller = WorkflowCaller(kind: .user)
    ) -> WorkflowRun {
        var run = WorkflowRun(
            workflowID: UUID(), workflowName: "My X recap", templateID: UUID(), templateVersion: 1, caller: caller,
            input: .object([:]), nodeIDs: ["clean", nodeID])
        run.status = .failed
        run.update(nodeID) { $0.status = .failed }
        run.error = WorkflowRunError(
            nodeID: nodeID, reason: "http failed (http_401)",
            failure: NodeRunFailure(kind: kind, retryable: false, errorType: "x", fixIn: fixIn))
        return run
    }

    private func http(_ auth: HTTPAuth) -> WorkflowNode {
        WorkflowNode(
            id: "find", name: "Find your account",
            kind: .http(HTTPSpec(url: "https://api.x.com/2/users/by/username/x", auth: auth)))
    }

    @Test
    func aRefusedBearer_namesTheStepsKey_asDeclared() {
        let def = definition(http(.bearer(secret: "X_BEARER_TOKEN")))
        let run = failedRun(at: "find", kind: "http_401")
        let secrets = WorkflowRunRecovery.secrets(for: run, definition: def, declared: [Self.other, Self.token])
        #expect(secrets == [Self.token])
        #expect(secrets.first?.label == "X API bearer token")
    }

    @Test
    func headerQueryAndBasicAuth_nameTheirKeys() {
        let header = definition(http(.header(name: "X-Api-Key", secret: "X_BEARER_TOKEN")))
        #expect(
            WorkflowRunRecovery.secrets(for: failedRun(at: "find", kind: "http_403"), definition: header, declared: [])
                .map(\.key) == ["X_BEARER_TOKEN"])
        let basic = definition(http(.basic(userSecret: "USER", passwordSecret: "PASS")))
        #expect(
            WorkflowRunRecovery.secrets(for: failedRun(at: "find", kind: "http_401"), definition: basic, declared: [])
                .map(\.key) == ["USER", "PASS"])
    }

    @Test
    func aCodeStepsMissingKey_namesItsSecrets() {
        let code = WorkflowNode(
            id: "find", name: "Find", kind: .code(CodeSpec(source: "x", secrets: ["OTHER_KEY"])))
        let secrets = WorkflowRunRecovery.secrets(
            for: failedRun(at: "find", kind: "missing_key"), definition: definition(code), declared: [Self.token, Self.other])
        #expect(secrets == [Self.other])
    }

    @Test
    func aKeyFailureWithNoKeyOnTheStep_fallsBackToTheOnlyKey() {
        let tool = WorkflowNode(id: "find", name: "Find", kind: .tool(ToolNodeSpec(tool: ToolRef(name: "fetch"))))
        let run = failedRun(at: "find", kind: "http_401")
        #expect(WorkflowRunRecovery.secrets(for: run, definition: definition(tool), declared: [Self.token]) == [Self.token])
        #expect(WorkflowRunRecovery.secrets(for: run, definition: definition(tool), declared: [Self.token, Self.other]).isEmpty)
    }

    @Test
    func otherFailures_offerNoKey() {
        let def = definition(http(.bearer(secret: "X_BEARER_TOKEN")))
        for kind in ["http_404", "http_500", "timed_out", "provider_auth"] {
            let run = failedRun(at: "find", kind: kind, fixIn: .workflow)
            #expect(WorkflowRunRecovery.secrets(for: run, definition: def, declared: [Self.token]).isEmpty, "\(kind)")
        }
    }

    @Test
    func setupFocus_opensTheStepThatHoldsTheFix() {
        func focus(_ kind: String, _ fixIn: NodeRunFailure.FixIn = .setup) -> WorkflowSetupWizardView.Step? {
            WorkflowRunRecovery.setupFocus(
                for: NodeRunFailure(kind: kind, retryable: false, errorType: "x", fixIn: fixIn))
        }
        #expect(focus("http_401") == .secrets)
        #expect(focus("sign_in_needed") == .secrets)
        #expect(focus("connection_missing") == .secrets)
        #expect(focus("missing_key") == .secrets)
        #expect(focus("no_model") == .models)
        #expect(focus("model_unavailable") == .models)
        #expect(focus("command_not_found") == .dependencies)
        #expect(focus("remote_agent_unavailable") == .agents)
        #expect(focus("router_no_identity") == nil, "not something Set Up holds")
        #expect(focus("http_401", .workflow) == nil, "the fix is not in Set Up")
        #expect(focus("timed_out", .retry) == nil)
    }

    @Test
    func theWizard_opensOnItsFocus_whenItHasThatStep() {
        let steps: [WorkflowSetupWizardView.Step] = [.models, .secrets, .review]
        #expect(WorkflowSetupWizardView.openingStep(steps, focus: .secrets) == .secrets)
        #expect(WorkflowSetupWizardView.openingStep(steps, focus: .dependencies) == .models)
        #expect(WorkflowSetupWizardView.openingStep(steps, focus: nil) == .models)
        #expect(WorkflowSetupWizardView.openingStep([], focus: .secrets) == .review)
    }

    @Test
    func anAgentsOwnValue_isTheOneTheRunUsed() {
        CredentialStore._withIsolatedStoreForTesting {
            let store = CredentialStore.current
            let workflowID = UUID()
            let scout = UUID()
            let effective = WorkflowCredentials.slot(scope: workflowID, key: "X_BEARER_TOKEN").effectiveKey(in: store)
            store.save(effective, scope: .agent(scout), value: "scout-only", kind: .secret, origin: .workflow)

            let byScout = failedRun(at: "find", kind: "http_401", caller: WorkflowCaller(kind: .agent, agentID: scout))
            #expect(
                WorkflowRunRecovery.ownValueAgent(
                    run: byScout, workflowID: workflowID, key: "X_BEARER_TOKEN", bindings: InstallBindings(), store: store)
                    == scout)

            let byMe = failedRun(at: "find", kind: "http_401")
            #expect(
                WorkflowRunRecovery.ownValueAgent(
                    run: byMe, workflowID: workflowID, key: "X_BEARER_TOKEN", bindings: InstallBindings(), store: store)
                    == nil)

            var connected = InstallBindings()
            connected.secrets["X_BEARER_TOKEN"] = WorkflowSecretsKeychain.connectionBinding(id: UUID())
            #expect(
                WorkflowRunRecovery.ownValueAgent(
                    run: byScout, workflowID: workflowID, key: "X_BEARER_TOKEN", bindings: connected, store: store)
                    == nil, "a connection is not a Vault value")
        }
    }
}
