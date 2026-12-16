//
//  WorkflowRunRecovery.swift
//  osaurus
//
//  What a failed run's page offers to fix it in place: the keys the failed
//  step read when the service refused them or they were missing, the Set Up
//  step that holds the fix, and whose value the run used when an agent
//  keeps its own.
//

import Foundation

enum WorkflowRunRecovery {
    /// Failures a new value for one of the step's keys can fix.
    static let credentialKinds: Set<String> = [
        "http_401", "http_403", "missing_key", "sign_in_needed", "connection_missing",
    ]

    static let modelKinds: Set<String> = [
        "no_model", "model_unavailable", "unsupported_model", "no_media_model", "image_model_unavailable",
        "provider_model_unavailable",
    ]

    /// The step the run stopped at, and why.
    static func failedStep(_ run: WorkflowRun) -> (nodeID: String?, failure: NodeRunFailure?) {
        let nodeID = run.error?.nodeID ?? run.nodes.last { $0.status == .failed }?.nodeID
        let failure = run.error?.failure ?? nodeID.flatMap(run.node)?.failure
        return (nodeID, failure)
    }

    /// The keys the failed step reads, as the workflow declares them, when
    /// the failure is about a key. A step that names none falls back to
    /// the workflow's only key.
    static func secrets(
        for run: WorkflowRun, definition: WorkflowDefinition?, declared: [SecretRequirement]
    ) -> [SecretRequirement] {
        let (nodeID, failure) = failedStep(run)
        guard let failure, credentialKinds.contains(failure.kind) else { return [] }
        let keys = nodeID.flatMap { definition?.node($0) }.map(secretKeys) ?? []
        if keys.isEmpty { return declared.count == 1 ? declared : [] }
        return keys.map { key in declared.first { $0.key == key } ?? SecretRequirement(key: key) }
    }

    static func secretKeys(_ node: WorkflowNode) -> [String] {
        switch node.kind {
        case .http(let spec)?: return spec.secretKeys
        case .code(let spec)?: return spec.secrets
        default: return []
        }
    }

    /// The Set Up step that holds the fix; nil when the fix is not in Set Up.
    static func setupFocus(for failure: NodeRunFailure) -> WorkflowSetupWizardView.Step? {
        guard failure.fixIn == .setup else { return nil }
        if credentialKinds.contains(failure.kind) { return .secrets }
        if modelKinds.contains(failure.kind) { return .models }
        switch failure.kind {
        case "command_not_found": return .dependencies
        case "remote_agent_unavailable": return .agents
        default: return nil
        }
    }

    /// The agent whose own value the run used for `key`: a new shared value
    /// would not reach its runs. Nil for a key bound to a connection.
    static func ownValueAgent(
        run: WorkflowRun, workflowID: UUID, key: String, bindings: InstallBindings,
        store: CredentialStore = .current
    ) -> UUID? {
        guard let agent = run.caller.credentialAgentID else { return nil }
        if let bound = bindings.secrets[key], WorkflowSecretsKeychain.isConnectionAccount(bound) { return nil }
        return WorkflowCredentials.agentsWithOwnValue(scope: workflowID, key: key, store: store).contains(agent)
            ? agent : nil
    }
}
