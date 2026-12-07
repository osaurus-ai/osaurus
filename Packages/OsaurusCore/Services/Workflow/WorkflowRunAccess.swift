//
//  WorkflowRunAccess.swift
//  osaurus
//
//  The macOS access a workflow run needs and does not have yet, worked out
//  before the run starts so the person is asked once, up front, one dialog
//  at a time, instead of mid-run with dialogs stacking. Read from the steps
//  in order (tool steps, map bodies, agentic steps' tools, and the
//  workflows a step runs) with the same tool lookup as `SetupChecker`.
//  Steps an agent picks tools for at run time are not known ahead; the tool
//  gate still asks for those.
//

import Foundation

@MainActor
enum WorkflowRunAccess {
    /// One permission the run needs and does not have.
    struct Need: Equatable, Identifiable, Sendable {
        let permission: SystemPermission
        /// The steps that need it, in order. Empty for a permission the
        /// workflow declares for itself.
        var steps: [String]
        /// Every step that needs it may fail and the run goes on.
        var optional: Bool

        var id: String { permission.rawValue }
    }

    /// What the check reads, injectable for tests.
    struct Environment {
        var toolSystemPermissions: @MainActor (String) -> [SystemPermission]
        var isGranted: @MainActor (SystemPermission) -> Bool
        var workflowNamed: @MainActor (String) -> InstalledWorkflow? = { _ in nil }

        @MainActor
        static func live() -> Environment {
            WorkflowToolCatalog.ensureRegistered()
            return Environment(
                toolSystemPermissions: { ToolRegistry.shared.policyInfo(for: $0)?.systemPermissions ?? [] },
                isGranted: { SystemPermissionService.shared.cachedIsGranted($0) },
                workflowNamed: { InstalledWorkflowStore.shared.workflow(named: $0) })
        }
    }

    /// The permissions `workflow` needs that are not granted, in the order
    /// its steps use them, leaving out the ones the person chose to go
    /// without for steps that may fail.
    static func missing(_ workflow: InstalledWorkflow) -> [Need] {
        let skipped = skipped(for: workflow.id)
        return needs(workflow, environment: .live()).filter { !($0.optional && skipped.contains($0.permission)) }
    }

    /// Every permission `workflow` needs that `env` says is not granted.
    static func needs(_ workflow: InstalledWorkflow, environment env: Environment) -> [Need] {
        var needs: [Need] = []
        for permission in workflow.template.requirements.systemPermissions where !env.isGranted(permission) {
            add(permission, step: nil, optional: false, to: &needs)
        }
        var visited: Set<UUID> = [workflow.id]
        collect(workflow.definition, optional: false, environment: env, visited: &visited, into: &needs)
        return needs
    }

    private static func collect(
        _ definition: WorkflowDefinition, optional: Bool, asStep outerStep: String? = nil, environment env: Environment,
        visited: inout Set<UUID>, into needs: inout [Need]
    ) {
        for node in definition.nodes {
            let trimmed = node.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = outerStep ?? (trimmed.isEmpty ? node.id : trimmed)
            let mayFail = optional || node.onError != .fail
            for tool in node.calledTools {
                for permission in env.toolSystemPermissions(tool.name) where !env.isGranted(permission) {
                    add(permission, step: name, optional: mayFail, to: &needs)
                }
            }
            if case .workflow(let spec) = node.kind, let child = env.workflowNamed(spec.workflow),
                visited.insert(child.id).inserted
            {
                for permission in child.template.requirements.systemPermissions where !env.isGranted(permission) {
                    add(permission, step: name, optional: mayFail, to: &needs)
                }
                collect(
                    child.definition, optional: mayFail, asStep: name, environment: env, visited: &visited,
                    into: &needs)
            }
        }
    }

    private static func add(_ permission: SystemPermission, step: String?, optional: Bool, to needs: inout [Need]) {
        if let index = needs.firstIndex(where: { $0.permission == permission }) {
            if let step, !needs[index].steps.contains(step) { needs[index].steps.append(step) }
            needs[index].optional = needs[index].optional && optional
        } else {
            needs.append(Need(permission: permission, steps: step.map { [$0] } ?? [], optional: optional))
        }
    }

    // MARK: - Going without

    private static func skippedKey(_ workflowID: UUID) -> String { "WorkflowRunAccess.skipped.\(workflowID.uuidString)" }

    /// Permissions the person went without for this workflow's steps that
    /// may fail. Its runs do not ask for them again until they are on.
    static func skipped(for workflowID: UUID, defaults: UserDefaults = .standard) -> Set<SystemPermission> {
        Set((defaults.stringArray(forKey: skippedKey(workflowID)) ?? []).compactMap(SystemPermission.init(rawValue:)))
    }

    static func setSkipped(_ permissions: Set<SystemPermission>, for workflowID: UUID, defaults: UserDefaults = .standard) {
        if permissions.isEmpty {
            defaults.removeObject(forKey: skippedKey(workflowID))
        } else {
            defaults.set(permissions.map(\.rawValue).sorted(), forKey: skippedKey(workflowID))
        }
    }

    // MARK: - Asking

    /// Where one permission stands right now.
    enum Status: Equatable, Sendable {
        case granted
        /// macOS shows its own dialog when asked.
        case askable
        /// Turned off before, or one macOS never asks for: only System
        /// Settings turns it on.
        case inSettings
    }

    /// The live status of `permission`, read off the main thread. Automation
    /// is read from what the last probe found, since probing opens the app.
    static func status(of permission: SystemPermission) async -> Status {
        let service = SystemPermissionService.shared
        if permission.isAutomationBased {
            switch service.cachedState(permission) {
            case true?: return .granted
            case false?: return .inSettings
            case nil: return .askable
            }
        }
        if await service.missingPermissions(from: [permission.rawValue]).isEmpty { return .granted }
        guard permission.promptsWhenMissing else { return .inSettings }
        return await service.macOSCanAsk(permission) ? .askable : .inSettings
    }

    /// Rechecks a permission turned on in System Settings. Automation needs
    /// a probe, which does not ask: macOS only asks the first time.
    static func recheck(_ permission: SystemPermission) async -> Bool {
        if permission.isAutomationBased {
            return await SystemPermissionService.shared.requestPermissionDecision(permission) == .granted
        }
        return await SystemPermissionService.shared.missingPermissions(from: [permission.rawValue]).isEmpty
    }

    /// The apps named for the person: "Calendar, Reminders and Mail".
    static func list(_ needs: [Need]) -> String {
        list(needs.map { name($0.permission) })
    }

    static func list(_ names: [String]) -> String {
        guard names.count > 1, let last = names.last else { return names.first ?? "" }
        return L("\(names.dropLast().joined(separator: ", ")) and \(last)")
    }

    /// A permission as the person thinks of it: the app for an Automation
    /// permission that scripts one, else its System Settings name.
    static func name(_ permission: SystemPermission) -> String {
        switch permission {
        case .automationMail: return L("Mail")
        case .automationMessages: return L("Messages")
        case .automationMusic: return L("Music")
        default: return permission.displayName
        }
    }
}