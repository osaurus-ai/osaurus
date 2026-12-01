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

    /// URL currently holding security-scoped access. Every successful
    /// `startAccessingSecurityScopedResource()` is balanced on clear,
    /// replacement, or deinit.
    private var securityScopedURL: URL?

    /// Monotonic guard so a slow restore/set can't clobber a newer one.
    private var generation = 0

    /// Generation of the in-flight default-folder adoption, if any. Any
    /// later set/clear/restore supersedes it.
    private var hostAdoptionGeneration: Int?

    /// Fired after a USER-initiated mutation (`setFolder` / `clearFolder`)
    /// — never for persistence restores — so the owning session can mark
    /// itself dirty and save promptly. Without this, a folder picked
    /// mid-conversation is only persisted by the next turn/teardown save
    /// and is lost on a crash or force-quit.
    public var onFolderMutated: (() -> Void)?

    public init() {}

    deinit {
        securityScopedURL?.stopAccessingSecurityScopedResource()
        Self.updateLiveRoot(for: ObjectIdentifier(self), path: nil)
    }

    // MARK: - Derived state

    public var hasActiveFolder: Bool { context != nil }

    /// True while a default folder (project or agent working folder) is
    /// resolving on its way to turning the agent's sandbox off. Until that
    /// finishes the agent still reads as sandboxed, so the composer's
    /// "sandbox on ⇒ no folder" rule must leave this folder alone.
    public var isAdoptingHostFolder: Bool { hostAdoptionGeneration == generation }

    /// Root of the active folder, nil when none is selected.
    public var rootPath: URL? { context?.rootPath }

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
    public func selectFolder(from window: NSWindow? = nil, message: String? = nil) async -> FolderContext? {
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
        let selected = await setFolder(url)
        if selected == nil {
            ToastManager.shared.error(L("Could not open folder"),
                message: L("Folder access could not be granted. Try selecting the folder again."))
        }
        return selected
    }

    /// Set a folder programmatically: mint a security-scoped bookmark, start
    /// access, and build the context. Replaces any previous folder on this
    /// chat only.
    @discardableResult
    public func setFolder(_ url: URL) async -> FolderContext? {
        generation += 1
        let myGeneration = generation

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

        let built = await FolderContextService.shared.buildContext(from: accessURL)
        guard generation == myGeneration else {
            accessURL.stopAccessingSecurityScopedResource()
            return nil
        }

        releaseCurrentScope()
        securityScopedURL = accessURL
        bookmark = bookmarkData
        lastKnownPath = url.standardizedFileURL.path
        RecentFoldersStore.shared.record(path: url.standardizedFileURL.path, bookmark: bookmarkData)
        // Folder tools register lazily on first mount anywhere in the
        // process; their bodies resolve the root per execution scope.
        FolderToolManager.shared.ensureFolderToolsRegistered()
        context = built
        onFolderMutated?()
        return built
    }

    /// Clear this chat's folder and release security-scoped access.
    public func clearFolder() {
        generation += 1
        releaseCurrentScope()
        let hadFolder = bookmark != nil || context != nil || lastKnownPath != nil
        bookmark = nil
        lastKnownPath = nil
        context = nil
        // The clear supersedes any in-flight restore (its generation is now
        // stale, so it can't apply). Drop the handle too, so "is a restore
        // pending?" checks (`ChatWindowState.adoptAgentWorkingFolder`) see a
        // genuinely empty state after `reset()` reuses this session.
        pendingRestore = nil
        // Only a real clear counts as a mutation — `reset()` and restores
        // call this on already-empty state and must not dirty the session.
        if hadFolder {
            onFolderMutated?()
        }
    }

    /// Rebuild the context (tree, git status, …) for the current folder.
    public func refreshContext() async {
        guard let url = securityScopedURL else { return }
        let myGeneration = generation
        let built = await FolderContextService.shared.buildContext(from: url)
        guard generation == myGeneration else { return }
        context = built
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
    public func restore(bookmark: Data?, path: String?) {
        generation += 1
        let myGeneration = generation
        pendingRestore = Task {
            await self.performRestore(bookmark: bookmark, path: path, generation: myGeneration)
        }
    }

    /// `restore` for a default folder that will replace the agent's sandbox.
    /// Returns a token for `endHostFolderAdoption` once the sandbox decision
    /// is made.
    public func beginHostFolderAdoption(bookmark: Data?, path: String?) -> Int {
        restore(bookmark: bookmark, path: path)
        hostAdoptionGeneration = generation
        return generation
    }

    public func endHostFolderAdoption(_ token: Int) {
        if hostAdoptionGeneration == token { hostAdoptionGeneration = nil }
    }

    /// Restore folder state and wait for the context build. Returns the
    /// restored context, or nil when there is no bookmark, the bookmark is
    /// stale, or access could not be started.
    @discardableResult
    public func restoreAndWait(bookmark bookmarkData: Data?, path: String?) async -> FolderContext? {
        generation += 1
        let myGeneration = generation
        let task = Task {
            await self.performRestore(bookmark: bookmarkData, path: path, generation: myGeneration)
        }
        pendingRestore = task
        return await task.value
    }

    /// The folder context this chat should compose with, waiting for an
    /// in-flight restore first. Returns immediately when a context is
    /// already built or no restore is pending.
    public func contextWaitingForRestore() async -> FolderContext? {
        if let context { return context }
        if let pendingRestore { return await pendingRestore.value }
        return nil
    }

    /// `contextWaitingForRestore()` with a deadline, for the send path: a
    /// folder on an unreachable volume can block bookmark resolution or the
    /// tree scan for minutes. `timedOut` is true when the restore was still
    /// running at the deadline; it keeps running and applies when done, so
    /// only the waiting send goes without the folder.
    public func contextWaitingForRestore(timeout: Duration) async -> (context: FolderContext?, timedOut: Bool) {
        if let context { return (context, false) }
        guard let restore = pendingRestore else { return (nil, false) }
        return await Self.waitForRestore(restore, timeout: timeout)
    }

    static func waitForRestore(
        _ restore: Task<FolderContext?, Never>, timeout: Duration
    ) async -> (context: FolderContext?, timedOut: Bool) {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            let timer = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                if !Task.isCancelled { once.resume((nil, true)) }
            }
            Task { @MainActor in
                let restored = await restore.value
                timer.cancel()
                once.resume((restored, false))
            }
        }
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
        releaseCurrentScope()
        context = nil
        bookmark = bookmarkData
        lastKnownPath = path

        guard let bookmarkData else {
            // Path-only restore: a dispatch (e.g. an orchestrator-created
            // Watcher) can carry a plain folder path with no picker bookmark.
            return await restorePathOnly(path, generation: myGeneration)
        }

        // Resolving a security-scoped bookmark does synchronous IPC to the
        // scoped-bookmarks agent; keep it off the main actor.
        let resolved: URL? = await Task.detached(priority: .userInitiated) {
            FolderContextService.resolveSecurityScopedURL(from: bookmarkData)
        }.value

        guard generation == myGeneration else { return nil }
        guard let url = resolved else {
            // Stale bookmark (folder moved/deleted): drop it, keep the
            // display path so persistence/UI can still say what it was —
            // and try the plain path before giving up. The app is not
            // App-Sandboxed, so a readable path works without a scope; the
            // Watcher engine itself already falls back to the plain
            // `watchPath` on a stale bookmark (`resolveWatchPath`), so
            // without this fallback a Watcher could detect changes in a
            // folder its own dispatch then failed to open.
            bookmark = nil
            folderLog.error(
                "bookmark restore: bookmark is stale or unresolvable — falling back to the plain path '\(path ?? "nil", privacy: .public)'"
            )
            return await restorePathOnly(path, generation: myGeneration)
        }
        guard url.startAccessingSecurityScopedResource() else {
            folderLog.error(
                "bookmark restore: security scope could not be started for '\(url.path, privacy: .public)' — falling back to the plain path"
            )
            return await restorePathOnly(path ?? url.path, generation: myGeneration)
        }

        let built = await FolderContextService.shared.buildContext(from: url)
        guard generation == myGeneration else {
            url.stopAccessingSecurityScopedResource()
            return nil
        }
        securityScopedURL = url
        lastKnownPath = url.standardizedFileURL.path
        FolderToolManager.shared.ensureFolderToolsRegistered()
        context = built
        return built
    }

    /// Plain-path restore body, shared by the path-only dispatch case and
    /// the bookmark fallback. No security scope to start/stop for a plain
    /// path, so `securityScopedURL` stays nil. The caller has already
    /// claimed `myGeneration` and reset `context`/`bookmark`/`lastKnownPath`.
    ///
    /// Readability is checked HERE because `buildContext` cannot fail:
    /// (Scope note: `isReadableFile` is access(2)/POSIX bits; a
    /// TCC-managed folder can still pass it and fail only at
    /// open/readdir, so this catches missing/deleted/POSIX-unreadable
    /// dirs — the TCC costume may need a deeper probe if observed.)
    /// an unreadable, TCC-denied, or deleted directory yields a
    /// plausible context with an EMPTY tree, and the run then reports
    /// "the monitored folder is empty" over a folder that has files —
    /// the live Watcher failure, recurring in a new costume for every
    /// protected location. (An earlier comment claimed buildContext
    /// fails and we fall through to nil; that fallback was
    /// unreachable.) Returning nil is honest: the caller can then say
    /// the folder could not be read instead of running over a lie.
    private func restorePathOnly(_ path: String?, generation myGeneration: Int) async -> FolderContext? {
        guard let path, !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(
            atPath: url.path, isDirectory: &isDirectory)
        guard exists, isDirectory.boolValue,
            FileManager.default.isReadableFile(atPath: url.path)
        else {
            folderLog.error(
                "path-only restore: '\(url.path, privacy: .public)' is missing, not a directory, or unreadable (TCC?) — returning nil instead of an empty-tree context"
            )
            return nil
        }
        let built = await FolderContextService.shared.buildContext(from: url)
        guard generation == myGeneration else { return nil }
        lastKnownPath = url.standardizedFileURL.path
        FolderToolManager.shared.ensureFolderToolsRegistered()
        context = built
        return built
    }

    private func releaseCurrentScope() {
        securityScopedURL?.stopAccessingSecurityScopedResource()
        securityScopedURL = nil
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
        restore(bookmark: data, path: nil)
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

/// Resumes a continuation with whichever result arrives first.
@MainActor
private final class ResumeOnce<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Value) {
        continuation?.resume(returning: value)
        continuation = nil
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
