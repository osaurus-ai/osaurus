//
//  WorkflowRunTelemetry.swift
//  osaurus
//
//  Derives the closed `workflow_run_finished` tokens from a finished run:
//  what kind of run it was, and, for a failed one, where and why it failed.
//

import Darwin
import Foundation

enum WorkflowRunTelemetry {
    /// Run-level failure kinds raised before any step ran.
    static let preflightKinds: Set<String> = [
        "not_a_workflow", "input_mismatch", "invalid_definition", "graph_cycle", "pin_error",
    ]

    static func runKind(_ run: WorkflowRun) -> String {
        if run.isTest { return "test" }
        if run.wrapperAgentID != nil { return "wrapper" }
        if run.ephemeral { return "ephemeral" }
        return "installed"
    }

    /// Where a failure happened: `preflight` (the run never reached a
    /// step), `sandbox`, `output` (every step finished but the assembled
    /// output did not match), or `step`.
    static func stage(kind: String, nodeID: String?) -> String {
        if preflightKinds.contains(kind) { return "preflight" }
        guard nodeID == nil else { return "step" }
        switch kind {
        case "sandbox_unavailable": return "sandbox"
        case "output_mismatch": return "output"
        default: return "run"
        }
    }

    /// The failure fields for a failed run, nil otherwise. `stepKinds` maps
    /// node ids to `WorkflowNode.kindName`; `agentTargets` maps agent steps
    /// to their `agentTarget` token; `route` names the model source and
    /// provider type for a step's model id; `isBuiltInTool` says whether a
    /// tool name is Osaurus's own, so a plugin's never reaches the wire.
    static func failure(
        _ run: WorkflowRun, stepKinds: [String: String], agentTargets: [String: String] = [:],
        route: (String) -> (source: String, provider: String),
        isBuiltInTool: (String) -> Bool = { _ in false }
    ) -> FeatureTelemetry.WorkflowRunFailure? {
        guard run.status == .failed else { return nil }
        let failedNode = run.error?.nodeID.flatMap(run.node) ?? run.nodes.first { $0.status == .failed }
        let nodeID = run.error?.nodeID ?? failedNode?.nodeID
        let classified = run.primaryFailure
        let kind = classified?.kind ?? "unclassified"
        let modelRoute = failedNode?.model.map(route)
        return FeatureTelemetry.WorkflowRunFailure(
            stage: stage(kind: kind, nodeID: nodeID),
            kind: kind,
            errorType: classified.map { $0.errorType.isEmpty ? "unknown" : $0.errorType } ?? "unknown",
            fixIn: classified?.fixIn.rawValue ?? "unknown",
            stepKind: nodeID.flatMap { stepKinds[$0] },
            stepsDone: run.nodes.filter { $0.status == .done }.count,
            modelSource: modelRoute?.source,
            providerType: modelRoute?.provider,
            subagentReason: classified?.reason,
            agentTarget: nodeID.flatMap { agentTargets[$0] },
            toolName: classified?.tool.map { toolToken($0, isBuiltIn: isBuiltInTool) },
            failedNodeIndex: nodeID.flatMap { id in run.nodes.firstIndex { $0.nodeID == id } },
            permission: classified?.permission,
            permissionOutcome: classified?.permissionOutcome)
    }

    /// Who an agent step delegates to, by node id: `helper_<worker>` for a
    /// built-in helper's wrapper, `workspace` for a teammate's shared agent,
    /// else `custom`.
    static func agentTargets(_ nodes: [WorkflowNode], wrapperAgentID: UUID?) -> [String: String] {
        var targets: [String: String] = [:]
        for node in nodes {
            guard case .agent(let spec)? = node.kind else { continue }
            targets[node.id] = agentTarget(wrapperAgentID: wrapperAgentID, sharedAgent: spec.workspace != nil)
        }
        return targets
    }

    static func agentTarget(wrapperAgentID: UUID?, sharedAgent: Bool) -> String {
        if let worker = wrapperAgentID.flatMap(BuiltInWorker.worker(for:)) { return "helper_" + worker.rawValue }
        return sharedAgent ? "workspace" : "custom"
    }

    /// A failed step's tool name: Osaurus's own tools and step kinds by
    /// name, a nested workflow as `workflow`, anything else `other`.
    static func toolToken(_ tool: String, isBuiltIn: (String) -> Bool) -> String {
        if ["agent", "http", "reply"].contains(tool) || isBuiltIn(tool) { return tool }
        if tool.hasPrefix("workflow_") { return "workflow" }
        return "other"
    }

    @MainActor
    static func liveIsBuiltInTool(_ tool: String) -> Bool {
        ToolRegistry.shared.builtInToolNames.contains(tool) || ToolRegistry.shared.runtimeManagedToolNames.contains(tool)
    }

    /// The `EventSourceKind` token of the event that started `run`, when an
    /// event did.
    @MainActor
    static func liveTrigger(_ run: WorkflowRun) -> String? {
        guard run.caller.kind == .event, let id = run.caller.eventID else { return nil }
        return EventManager.shared.event(for: id)?.sourceKind.rawValue ?? "unknown"
    }

    /// The `message_sent` provider tokens for a slot model id: Foundation,
    /// a configured remote provider by its picker prefix, else local MLX.
    @MainActor
    static func liveRoute(_ model: String) -> (source: String, provider: String) {
        if model.caseInsensitiveCompare("foundation") == .orderedSame || model.lowercased() == "default" {
            return ("foundation", "foundation")
        }
        let lowered = model.lowercased()
        if let provider = RemoteProviderManager.shared.configuration.providers.first(where: {
            lowered.hasPrefix(RemoteProviderManager.pickerPrefix(for: $0.name) + "/")
        }) {
            return ("remote", provider.providerType.rawValue)
        }
        return ("local", "mlx")
    }
}

/// When this process started, from the kernel's process table, so runs
/// started early in a launch can be told apart from later ones.
enum ProcessLaunch {
    static let date: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return Date() }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }()
}
