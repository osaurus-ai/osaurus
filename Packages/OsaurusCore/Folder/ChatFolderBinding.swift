import Foundation

/// One turn's filesystem decision. A missing root may become usable, but
/// never by following a different selection or a changed sandbox setting.
@MainActor
final class ChatFolderBinding {
    private let state: ChatFolderState
    private let generation: Int
    private let fromDispatch: Bool
    let sandboxEnabled: Bool
    private var grant: FolderAccess?
    private(set) var context: FolderContext?
    private(set) var issue: FolderAccessIssue?
    private var holdsLease = false
    private var lostAccess = false

    init(state: ChatFolderState, sandboxEnabled: Bool, fromDispatch: Bool) {
        self.state = state
        self.generation = state.generation
        self.sandboxEnabled = sandboxEnabled
        self.fromDispatch = fromDispatch
        guard !sandboxEnabled || fromDispatch else { return }
        issue = state.issue
        if issue == nil {
            context = state.context
            grant = state.access
        }
        if state.hasSelection {
            state.beginRunLease()
            holdsLease = true
            folderTrace(
                "bind run gen=\(generation) folder=\(context?.rootPath.lastPathComponent ?? state.displayName) "
                    + "dispatch=\(fromDispatch) issue=\(issue.map { "\($0)" } ?? "none")"
            )
        }
    }

    isolated deinit {
        release()
    }

    /// The run is over: observers may apply deferred folder changes.
    func release() {
        guard holdsLease else { return }
        holdsLease = false
        state.endRunLease()
        folderTrace("unbind run gen=\(generation)")
    }

    var root: URL? {
        ChatSession.turnFolderRoot(
            sandboxEnabled: sandboxEnabled, folderFromDispatch: fromDispatch, folderRoot: context?.rootPath
        )
    }

    var executionMode: ExecutionMode {
        ToolRegistry.shared.resolveExecutionMode(
            folderContext: context, autonomousEnabled: sandboxEnabled, preferHostFolder: fromDispatch
        )
    }

    /// Only promote the original pending selection. Re-use the normal
    /// composer gates: a late mount must not grant every registered tool.
    func refresh(scope: ToolExecutionScope, agentId: UUID, toolsDisabled: Bool, forceCodeOnly: Bool) {
        guard issue != nil, state.generation == generation else { return }
        if lostAccess, let root = state.context?.rootPath, !Self.canOpen(root) { return }
        issue = state.issue
        guard issue == nil, let ready = state.context else { return }
        if lostAccess {
            lostAccess = false
            folderTrace("access back gen=\(generation) folder=\(ready.rootPath.lastPathComponent)")
        }
        grant = state.access
        context = ready
        let allowed = SystemPromptComposer.resolveTools(
            agentId: agentId, executionMode: executionMode, toolsDisabled: toolsDisabled,
            forceCodeOnlyWorkspace: forceCodeOnly
        )
        let workspace = ToolRegistry.coreWorkspaceToolNames.union(ToolRegistry.hostFolderExtraToolNames)
        scope.activate(allowed.filter { workspace.contains($0.function.name) })
    }

    /// A folder tool failed. When the root itself no longer opens (a File
    /// Provider that went offline, an unmounted volume, revoked access), the
    /// rest of the turn sees the folder as temporarily unavailable rather
    /// than missing, and `refresh` re-promotes it once the root opens again.
    /// The grant is kept: the selection did not change.
    func noteToolFailure() -> FolderAccessIssue? {
        if lostAccess { return issue }
        guard issue == nil, let root = context?.rootPath, !Self.canOpen(root) else { return nil }
        let lost = FolderAccessIssue.unavailable("\(root.lastPathComponent) cannot be opened right now")
        issue = lost
        lostAccess = true
        context = nil
        folderTrace("access lost gen=\(generation) folder=\(root.lastPathComponent)")
        return lost
    }

    nonisolated static func canOpen(_ root: URL) -> Bool {
        guard let dir = opendir(root.path) else { return false }
        closedir(dir)
        return true
    }

    /// A batch's approvals and executions must see exactly the same root.
    func withScope<T>(_ work: @MainActor () async throws -> T) async rethrows -> T {
        let root = root
        return try await ChatExecutionContext.$currentFolderRoot.withValue(root) {
            try await ChatExecutionContext.$hostFolderIsDispatchTarget.withValue(fromDispatch && root != nil) {
                try await ChatExecutionContext.$folderAccessIssue.withValue(issue) {
                    try await work()
                }
            }
        }
    }
}
