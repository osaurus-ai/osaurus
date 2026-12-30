//
//  ChatFolderState.swift
//  osaurus
//
//  Per-chat-session working-folder state. Each `ChatSession` owns one of
//  these; picking, refreshing, or clearing a folder affects ONLY that chat.
//  The state owns its security-scoped URL (balanced start/stop), the
//  persistable bookmark, and the built `FolderContext` used for prompt
//  composition and tool scoping.
//

import AppKit
import Foundation
import os.log

private let folderLog = Logger(subsystem: "ai.osaurus", category: "FolderState")

/// One line per folder mutation and grant release, in the unified log
/// (`log stream --predicate 'subsystem == "ai.osaurus" AND category == "FolderState"'`)
/// and the debug log, so a lost folder can be traced to its caller.
func folderTrace(_ message: String) {
    FolderTrace.sinkForTests?(message)
    folderLog.notice("\(message, privacy: .public)")
    debugLog("[FolderState] " + message)
}

enum FolderTrace {
    @TaskLocal static var sinkForTests: (@Sendable (String) -> Void)?
}

/// Why a chat's folder selection changed. Logged with every mutation.
public enum FolderMutationReason: String, Sendable {
    /// Folder chip or Recent Folders pick.
    case userPick
    /// Folder chip Clear.
    case chipClear
    /// `prompt_working_folder` pick.
    case toolPick
    /// A pick whose sandbox handoff failed is rolled back.
    case pickRollback
    /// A failed replacement restores the previous selection.
    case replacementFailed
    /// `ChatSession.load` restoring the persisted folder.
    case sessionLoad
    /// New chat / reset / hosted-agent stamp starts folder-less.
    case sessionReset
    /// A background dispatch binds (or drops) its folder.
    case dispatch
    /// A project or agent default folder adopted by a fresh chat.
    case defaultAdoption
    /// One-time migration of the pre-per-chat global bookmark.
    case legacyAdoption
    /// The agent's sandbox is on, so a host folder can't be used.
    case sandboxEnabled
    /// Retrying an unavailable folder.
    case accessRetry
    /// Rebuild the context of the current folder.
    case contextRefresh
}

/// The session, an in-flight scan and a bound run may all outlive one
/// another. Balance the scope only when its last user has finished.
final class FolderAccess: Sendable {
    let url: URL
    private let scoped: Bool

    init(_ url: URL, scoped: Bool) {
        self.url = url
        self.scoped = scoped
    }

    deinit {
        folderTrace("release grant folder=\(url.lastPathComponent) scoped=\(scoped)")
        if scoped { url.stopAccessingSecurityScopedResource() }
    }
}

enum FolderAccessIssue: Equatable, Sendable {
    case loading
    case unavailable(String)

    var message: String {
        let state = switch self {
        case .loading: "still loading"
        case .unavailable(let reason): "unavailable: \(reason)"
        }
        return "The selected working folder is \(state). Wait and retry when access is available. "
            + "If it remains unavailable, report the problem."
    }
}

/// Session-scoped working-folder state. Replaces the old process-wide
/// `FolderContextService.currentContext` singleton state so concurrent chats
/// can each work against their own folder.
@MainActor
public final class ChatFolderState: ObservableObject {

    /// The built folder context for this chat, nil when no folder is active.
    @Published public private(set) var context: FolderContext? {
        didSet {
            Self.updateLiveRoot(for: ObjectIdentifier(self), path: context?.rootPath.standardizedFileURL.path)
        }
    }

    /// Security-scoped bookmark persisted with the owning chat session so the
    /// folder survives relaunch. Kept in lockstep with `context`.
    public private(set) var bookmark: Data?

    /// Last known display path (non-sensitive). Survives a stale bookmark so
    /// the UI/persistence can still show where the folder used to live.
    public private(set) var lastKnownPath: String?

    /// The chat's folder on the device that runs it (another Mac or a PC), to
    /// show and to keep. Never opened here: this Mac has no such folder, or a
    /// different one at the same path.
    @Published private(set) var elsewherePath: String?

    private(set) var access: FolderAccess?
    @Published private(set) var issue: FolderAccessIssue?
    var hasSelection: Bool { context != nil || issue != nil }
    var isLoading: Bool { issue == .loading || isAdoptingHostFolder }
    var displayName: String {
        if let path = lastKnownPath { return (path as NSString).lastPathComponent }
        return context?.rootPath.lastPathComponent ?? L("Folder")
    }
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private let prepare: @MainActor (URL) async throws -> FolderContext
    private let index: @MainActor (FolderContext) async -> FolderContext

    /// Monotonic guard so a slow restore/set can't clobber a newer one.
    private(set) var generation = 0

    /// Generation of the in-flight default-folder adoption, if any. Any
    /// later set/clear/restore supersedes it.
    private var hostAdoptionGeneration: Int?

    /// Fired after a USER-initiated mutation (`setFolder` / `clearFolder`)
    /// — never for persistence restores — so the owning session can mark
    /// itself dirty and save promptly. Without this, a folder picked
    /// mid-conversation is only persisted by the next turn/teardown save
    /// and is lost on a crash or force-quit.
    public var onFolderMutated: (() -> Void)?

    public convenience init() {
        self.init(
            prepare: { url in
                let service = FolderContextService.shared
                return try await Task.detached(priority: .userInitiated) {
                    try service.initialContext(from: url)
                }.value
            },
            index: { initial in
                await FolderContextService.shared.buildContext(from: initial.rootPath, initial: initial)
            }
        )
    }

    init(
        prepare: @escaping @MainActor (URL) async throws -> FolderContext,
        index: @escaping @MainActor (FolderContext) async -> FolderContext
    ) {
        self.prepare = prepare
        self.index = index
    }

    deinit {
        Self.updateLiveRoot(for: ObjectIdentifier(self), path: nil)
    }

    // MARK: - Derived state

    public var hasActiveFolder: Bool { context != nil }

    /// True while a default folder (project or agent working folder) is
    /// resolving on its way to turning the agent's sandbox off. Until that
    /// finishes the agent still reads as sandboxed, so the "sandbox on ⇒ no
    /// folder" rule (`ChatSession.applySandboxExclusivity`) must leave this
    /// folder alone.
    public var isAdoptingHostFolder: Bool { hostAdoptionGeneration == generation }

    /// Root of the active folder, nil when none is selected.
    public var rootPath: URL? { context?.rootPath }

    // MARK: - Run lease

    /// Runs whose `ChatFolderBinding` holds this folder.
    private(set) var runLeases = 0

    /// True while a run is working in this folder. Observers and lifecycle
    /// events must not take it away; only an explicit user action may.
    var isInUseByRun: Bool { runLeases > 0 }

    /// A sandbox-on clear that arrived while a run held the folder. The
    /// owning session re-checks the setting once the run ends.
    private(set) var hasPendingSandboxClear = false

    func beginRunLease() {
        runLeases += 1
    }

    func endRunLease() {
        runLeases = max(0, runLeases - 1)
    }

    /// Apply the "sandbox on ⇒ no host folder" rule, deferred while a run
    /// holds the folder. Returns true when the folder was cleared now.
    @discardableResult
    func clearForSandbox(file: StaticString = #fileID, line: UInt = #line) -> Bool {
        guard hasSelection || bookmark != nil || lastKnownPath != nil else {
            hasPendingSandboxClear = false
            return false
        }
        if isInUseByRun {
            hasPendingSandboxClear = true
            trace("defer clear", .sandboxEnabled, file: file, line: line)
            return false
        }
        clearFolder(reason: .sandboxEnabled, file: file, line: line)
        return true
    }

    /// Drop a deferred sandbox clear whose setting has since turned off.
    func cancelPendingSandboxClear(file: StaticString = #fileID, line: UInt = #line) {
        guard hasPendingSandboxClear else { return }
        hasPendingSandboxClear = false
        trace("cancel deferred clear", .sandboxEnabled, file: file, line: line)
    }

    private func trace(_ action: String, _ reason: FolderMutationReason, file: StaticString, line: UInt) {
        let issueText = issue.map { "\($0)" } ?? "none"
        folderTrace(
            "\(action) reason=\(reason.rawValue) caller=\(file):\(line) gen=\(generation) "
                + "folder=\(lastKnownPath.map { ($0 as NSString).lastPathComponent } ?? "none") "
                + "active=\(context != nil) issue=\(issueText) inRun=\(isInUseByRun)"
        )
    }

    // MARK: - Selection

    /// Open the system folder picker and set the chosen folder on this chat.
    /// Pass the owning chat window so the picker presents as a sheet attached
    /// to it — a detached panel has to fight the (floating-capable) chat
    /// panel for key status and z-order, which flickers; a sheet can't, and
    /// it makes visually obvious WHICH chat the folder is being attached to.
    /// Falls back to a detached panel when no window is available.
    /// `message` overrides the panel's explanatory line — the
    /// `prompt_working_folder` tool passes the model's reason so the user
    /// sees WHY the agent is asking for a folder.
    @discardableResult
    public func selectFolder(
        from window: NSWindow? = nil,
        message: String? = nil,
        reason: FolderMutationReason,
        file: StaticString = #fileID,
        line: UInt = #line
    ) async -> FolderContext? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = L("Select Working Directory")
        panel.message = message ?? L("Choose a folder for the AI to work with")
        panel.prompt = L("Select")

        let response: NSApplication.ModalResponse
        if let window {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = await panel.beginModal()
        }
        guard response == .OK, let url = panel.url else {
            return nil
        }
        let selected = await setFolder(url, reason: reason, file: file, line: line)
        if selected == nil {
            ToastManager.shared.error(L("Could not open folder"),
                message: L("Folder access could not be granted. Try selecting the folder again."))
        }
        return selected
    }

    /// Set a folder programmatically: mint a security-scoped bookmark, start
    /// access, and return the first usable context. Indexing continues in
    /// the background, so the picker can finish the sandbox handoff now.
    @discardableResult
    public func setFolder(
        _ url: URL,
        reason: FolderMutationReason,
        file: StaticString = #fileID,
        line: UInt = #line
    ) async -> FolderContext? {
        trace("set \(url.lastPathComponent)", reason, file: file, line: line)
        generation += 1
        elsewherePath = nil
        let myGeneration = generation
        pendingRestore = nil
        hasPendingSandboxClear = false
        let priorIssue = issue
        issue = .loading
        defer {
            if generation == myGeneration, issue == .loading {
                // A failed replacement must not strand a previous selection
                // whose pending restore or scan we superseded.
                if priorIssue == .loading || context?.isIndexing == true {
                    restore(bookmark: bookmark, path: lastKnownPath, reason: .replacementFailed)
                } else {
                    issue = priorIssue
                    resumeWaiters()
                }
            }
        }

        // Creating a security-scoped bookmark does synchronous IPC and can
        // stall for seconds; keep it off the main actor so it doesn't trip
        // the app-hang watchdog.
        let bookmarkData: Data
        do {
            bookmarkData = try await Task.detached(priority: .userInitiated) {
                try url.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            }.value
        } catch {
            folderLog.error("folder selection: bookmark creation failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        guard generation == myGeneration else { return nil }
        let accessURL: URL
        if url.startAccessingSecurityScopedResource() {
            accessURL = url
        } else {
            // A custom-sandboxed development app can create the bookmark
            // without the picker's original URL carrying an active scope.
            // Activate the actual bookmark, as the restore path already does.
            let resolved = await Task.detached(priority: .userInitiated) {
                FolderContextService.resolveSecurityScopedURL(from: bookmarkData)
            }.value
            guard generation == myGeneration else { return nil }
            guard let resolved, resolved.startAccessingSecurityScopedResource() else {
                folderLog.error("folder selection: security scope could not be started")
                return nil
            }
            accessURL = resolved
        }

        let grant = FolderAccess(accessURL, scoped: true)
        guard let initial = try? await prepare(accessURL), generation == myGeneration else { return nil }
        bookmark = bookmarkData
        publish(initial, grant: grant)
        RecentFoldersStore.shared.record(path: url.standardizedFileURL.path, bookmark: bookmarkData)
        pendingRestore = Task {
            await self.finishIndexing(initial, grant: grant, generation: myGeneration)
        }
        onFolderMutated?()
        return initial
    }

    /// Clear this chat's folder and release security-scoped access.
    public func clearFolder(reason: FolderMutationReason, file: StaticString = #fileID, line: UInt = #line) {
        if hasSelection || bookmark != nil || lastKnownPath != nil {
            trace("clear", reason, file: file, line: line)
        }
        generation += 1
        elsewherePath = nil
        hasPendingSandboxClear = false
        access = nil
        let hadFolder = bookmark != nil || context != nil || lastKnownPath != nil
        bookmark = nil
        lastKnownPath = nil
        context = nil
        issue = nil
        // The clear supersedes any in-flight restore (its generation is now
        // stale, so it can't apply). Drop the handle too, so "is a restore
        // pending?" checks (`ChatWindowState.adoptAgentWorkingFolder`) see a
        // genuinely empty state after `reset()` reuses this session.
        pendingRestore = nil
        resumeWaiters()
        // Only a real clear counts as a mutation — `reset()` and restores
        // call this on already-empty state and must not dirty the session.
        if hadFolder {
            onFolderMutated?()
        }
    }

    /// Rebuild the context (tree, git status, …) for the current folder.
    public func refreshContext(
        reason: FolderMutationReason, file: StaticString = #fileID, line: UInt = #line
    ) async {
        trace("refresh", reason, file: file, line: line)
        if case .unavailable = issue, bookmark != nil || lastKnownPath != nil {
            // A retry is the same selection, not a new grant. A send that
            // reported the failure can pick it up on its next tool call.
            issue = .loading
            let token = generation
            let data = bookmark
            let path = lastKnownPath
            pendingRestore = Task {
                await self.performRestore(bookmark: data, path: path, generation: token)
            }
            await waitForAccess()
            return
        }
        guard let access, context?.isIndexing == false else { return }
        let myGeneration = generation
        let built = await FolderContextService.shared.buildContext(from: access.url)
        guard generation == myGeneration else { return }
        context = built
    }

    // MARK: - A folder on another device

    /// Shows `path` as the chat's folder on the device that runs it, and lets
    /// go of any folder here. The path is still saved with the chat.
    func showElsewhere(path: String, file: StaticString = #fileID, line: UInt = #line) {
        guard elsewherePath != path || hasSelection else { return }
        trace("show elsewhere", .sessionLoad, file: file, line: line)
        generation += 1
        hasPendingSandboxClear = false
        access = nil
        bookmark = nil
        context = nil
        issue = nil
        lastKnownPath = path
        elsewherePath = path
        pendingRestore = nil
        resumeWaiters()
    }

    /// Whether `path` can't be a Mac's: a Windows path (`C:\Users\…`,
    /// `\\server\share`). A Mac's is absolute or starts at the home folder.
    nonisolated static func isOtherSystemsPath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.hasPrefix("~")
    }

    /// The last part of a path from either system.
    nonisolated static func folderName(_ path: String) -> String {
        guard isOtherSystemsPath(path) else { return (path as NSString).lastPathComponent }
        return path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? path
    }

    // MARK: - Persistence round-trip

    /// Snapshot for `ChatSessionData` persistence.
    public var persistedBookmark: Data? { bookmark }
    public var persistedPath: String? { lastKnownPath ?? context?.rootPath.standardizedFileURL.path }

    /// In-flight restore, exposed so the send path can wait for a folder
    /// that is still resolving (e.g. immediately after a session switch or
    /// app launch) instead of silently composing folder-less. Awaiting a
    /// completed task returns instantly; each new restore replaces it.
    public private(set) var pendingRestore: Task<FolderContext?, Never>?

    /// Restore folder state from persisted session data. Fire-and-forget:
    /// resolution happens off the main actor and applies when done (unless a
    /// newer set/clear/restore superseded it). The generation is claimed
    /// synchronously HERE — not when the spawned task gets scheduled — so a
    /// later `restoreAndWait` (e.g. an explicit dispatch bookmark) always
    /// supersedes this restore even if this task hasn't started yet.
    public func restore(
        bookmark: Data?,
        path: String?,
        reason: FolderMutationReason,
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        if hasSelection || bookmark != nil || path?.isEmpty == false {
            let target = path.map { ($0 as NSString).lastPathComponent } ?? (bookmark != nil ? "bookmark" : "none")
            trace("restore \(target)", reason, file: file, line: line)
        }
        generation += 1
        elsewherePath = nil
        hasPendingSandboxClear = false
        let myGeneration = generation
        // Claim the selection before scheduling any work. In particular a
        // send in the same actor turn must not see a previous chat's root.
        access = nil
        context = nil
        self.bookmark = bookmark
        lastKnownPath = path
        issue = bookmark != nil || path?.isEmpty == false ? .loading : nil
        resumeWaiters()
        pendingRestore = Task {
            await self.performRestore(bookmark: bookmark, path: path, generation: myGeneration)
        }
    }

    /// `restore` for a default folder that will replace the agent's sandbox.
    /// Returns a token for `endHostFolderAdoption` once the sandbox decision
    /// is made.
    public func beginHostFolderAdoption(
        bookmark: Data?, path: String?, file: StaticString = #fileID, line: UInt = #line
    ) -> Int {
        restore(bookmark: bookmark, path: path, reason: .defaultAdoption, file: file, line: line)
        return beginSandboxHandoff()
    }

    func beginSandboxHandoff() -> Int {
        hostAdoptionGeneration = generation
        return generation
    }

    public func endHostFolderAdoption(_ token: Int) {
        if hostAdoptionGeneration == token {
            hostAdoptionGeneration = nil
            resumeWaiters()
        }
    }

    /// Restore folder state and wait for the context build. Returns the
    /// restored context, or nil when there is no bookmark, the bookmark is
    /// stale, or access could not be started.
    @discardableResult
    public func restoreAndWait(
        bookmark bookmarkData: Data?,
        path: String?,
        reason: FolderMutationReason,
        file: StaticString = #fileID,
        line: UInt = #line
    ) async -> FolderContext? {
        restore(bookmark: bookmarkData, path: path, reason: reason, file: file, line: line)
        return await pendingRestore?.value
    }

    /// The folder context this chat should compose with, waiting for an
    /// in-flight restore first. Returns immediately when a context is
    /// already built or no restore is pending.
    public func contextWaitingForRestore() async -> FolderContext? {
        if let pendingRestore, issue == .loading || context?.isIndexing == true {
            return await pendingRestore.value
        }
        return context
    }

    /// Waiting on an unstructured task's value cannot be cancelled. Give
    /// each send its own waiter so Stop never needs to cancel shared I/O.
    func waitForAccess(includingAdoption: Bool = true) async {
        while !Task.isCancelled && (issue == .loading || (includingAdoption && isAdoptingHostFolder)) {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiters[id] = $0 }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.waiters.removeValue(forKey: id)?.resume()
                }
            }
        }
    }

    private func resumeWaiters() {
        let pending = waiters.values
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    /// Shared restore body. `generation` was claimed by the caller at
    /// request time; if a newer set/clear/restore claimed the counter since,
    /// this restore is stale and must not touch any state.
    private func performRestore(
        bookmark bookmarkData: Data?,
        path: String?,
        generation myGeneration: Int
    ) async -> FolderContext? {
        guard generation == myGeneration else { return nil }
        guard issue == .loading else { return nil }

        // Resolving a security-scoped bookmark does synchronous IPC to the
        // scoped-bookmarks agent; keep it off the main actor.
        let resolved: URL? = await Task.detached(priority: .userInitiated) {
            bookmarkData.flatMap { FolderContextService.resolveSecurityScopedURL(from: $0) }
        }.value

        guard generation == myGeneration else { return nil }
        if resolved == nil { bookmark = nil }
        let grant: FolderAccess
        if let resolved, resolved.startAccessingSecurityScopedResource() {
            grant = FolderAccess(resolved, scoped: true)
        } else if let path = path ?? resolved?.path, !path.isEmpty {
            // Watchers and stale bookmarks may still have a readable plain path.
            grant = FolderAccess(URL(fileURLWithPath: path, isDirectory: true), scoped: false)
        } else {
            issue = .unavailable(L("The folder bookmark could not be resolved."))
            folderTrace("restore unavailable gen=\(myGeneration): bookmark could not be resolved")
            resumeWaiters()
            return nil
        }
        let initial: FolderContext
        do {
            initial = try await prepare(grant.url)
        } catch {
            guard generation == myGeneration else { return nil }
            issue = .unavailable(error.localizedDescription)
            folderTrace("restore unavailable gen=\(myGeneration): \(error.localizedDescription)")
            resumeWaiters()
            return nil
        }
        guard generation == myGeneration else { return nil }
        publish(initial, grant: grant)
        return await finishIndexing(initial, grant: grant, generation: myGeneration)
    }

    private func publish(_ initial: FolderContext, grant: FolderAccess) {
        access = grant
        lastKnownPath = grant.url.standardizedFileURL.path
        FolderToolManager.shared.ensureFolderToolsRegistered()
        context = initial
        issue = nil
        resumeWaiters()
    }

    private func finishIndexing(
        _ initial: FolderContext, grant: FolderAccess, generation myGeneration: Int
    ) async -> FolderContext? {
        guard generation == myGeneration else { return nil }
        defer { withExtendedLifetime(grant) {} }
        let built = await index(initial)
        guard generation == myGeneration else { return nil }
        context = built
        return built
    }

    // MARK: - Legacy global-bookmark migration

    private static let legacyBookmarkKey = "FolderContextBookmark"
    private static var legacyAdoptionResolved = false

    /// One-time migration of the pre-per-chat global folder bookmark: the
    /// first eligible (non-Default-agent) chat opened after the update adopts
    /// the legacy folder, then the global key is deleted. It is never used as
    /// a default for any other chat.
    public func adoptLegacyGlobalBookmarkIfNeeded() {
        guard !Self.legacyAdoptionResolved else { return }
        guard bookmark == nil, context == nil else { return }
        Self.legacyAdoptionResolved = true
        guard let data = UserDefaults.standard.data(forKey: Self.legacyBookmarkKey) else { return }
        UserDefaults.standard.removeObject(forKey: Self.legacyBookmarkKey)
        restore(bookmark: data, path: nil, reason: .legacyAdoption)
    }

    /// Test seam: reset the once-per-process legacy adoption latch.
    static func _resetLegacyAdoptionForTesting() {
        legacyAdoptionResolved = false
    }

    // MARK: - Live root registry (process diagnostics / sandbox tripwire)

    /// Roots of every live chat folder in the process, lock-protected so
    /// non-main paths (sandbox boot tripwire) can read without an actor hop.
    nonisolated private static let liveRootsLock = NSLock()
    nonisolated(unsafe) private static var liveRoots: [ObjectIdentifier: String] = [:]

    /// Distinct roots of every live chat folder in the process. Used by the
    /// sandbox boot tripwire to assert the workspace mount is never any
    /// chat's user folder.
    public nonisolated static var liveRootPaths: [String] {
        liveRootsLock.lock()
        defer { liveRootsLock.unlock() }
        return Array(Set(liveRoots.values))
    }

    private nonisolated static func updateLiveRoot(for key: ObjectIdentifier, path: String?) {
        liveRootsLock.lock()
        defer { liveRootsLock.unlock() }
        if let path {
            liveRoots[key] = path
        } else {
            liveRoots.removeValue(forKey: key)
        }
    }
}

#if OSAURUS_DESIGN_INSPECTOR
extension ChatFolderState {
    /// A display-only folder; no bookmark/access grant, indexing or persisted chat mutation.
    static func inspectorMenuSample() -> ChatFolderState {
        let state = ChatFolderState()
        state.context = FolderContext(rootPath: URL(fileURLWithPath: "/tmp/osaurus-menu-check"), projectType: .unknown, tree: "menu-sample.txt", manifest: nil, gitStatus: nil, isGitRepo: false)
        return state
    }
}
#endif
