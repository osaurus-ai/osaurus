//
//  ChatWindowManager.swift
//  osaurus
//
//  Manages multiple chat windows, each representing an independent session.
//  Handles window lifecycle, focus tracking, and VAD routing.
//

import AppKit
import Combine
import SwiftUI

/// Represents an active chat window with its associated session
public struct ChatWindowInfo: Identifiable, Sendable {
    public let id: UUID
    public let agentId: UUID
    public let sessionId: UUID?
    public let createdAt: Date

    public init(id: UUID = UUID(), agentId: UUID, sessionId: UUID? = nil, createdAt: Date = Date()) {
        self.id = id
        self.agentId = agentId
        self.sessionId = sessionId
        self.createdAt = createdAt
    }
}

/// Behavior of the ⌘N shortcut in the File menu. On (default), ⌘N opens a
/// new chat tab in the frontmost chat window, staying in its project, and
/// "New Window" moves to ⇧⌘N. Off keeps ⌘N on "New Window". Toggled in
/// Chat settings, read by the app's File menu commands.
public enum NewChatShortcutSetting {
    public static let defaultsKey = "chatCmdNStartsNewChatInCurrentWindow"
    public static let defaultValue = true

    public static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) == nil
            ? defaultValue
            : UserDefaults.standard.bool(forKey: defaultsKey)
    }
}

/// Settings ▸ Chat ▸ "Check Spelling While Typing": run the macOS spell
/// checker (red underline + right-click suggestions) in the chat composer
/// and the clarify-prompt input. Default off, matching the raw-input feel
/// the composer has always had; autocorrect and smart substitutions stay
/// off regardless so text is never rewritten under the user.
public enum ComposerSpellCheckSetting {
    public static let defaultsKey = "chatComposerSpellCheckEnabled"
    public static let defaultValue = false

    /// Current value for callers outside SwiftUI.
    public static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) == nil
            ? defaultValue
            : UserDefaults.standard.bool(forKey: defaultsKey)
    }
}

/// Settings ▸ Conversation ▸ "Collapse Long Pastes": turn a large paste
/// into the composer into a pasted-content attachment chip instead of
/// inserting it as text. Default on. Turning it off keeps every paste as
/// plain text in the field, which dictation and automation tools that paste
/// and then read the field back over Accessibility rely on (#3271).
public enum ComposerPasteCollapseSetting {
    public static let defaultsKey = "chatComposerCollapseLongPastes"
    public static let defaultValue = true
}

/// Menu items observe only changes in availability, not streaming tokens or
/// all of the chat window manager's published state.
@MainActor
public final class WindowShortcutAvailability: ObservableObject {
    public static let shared = WindowShortcutAvailability()
    @Published public private(set) var enabled: Set<AppShortcut> = []
    private var workflowObserver: AnyCancellable?
    private weak var target: ChatWindowState?

    func focus(_ state: ChatWindowState?) {
        target = state
        workflowObserver = nil
        update()
    }

    func update() {
        if target?.visibleWorkflowRunID == nil {
            workflowObserver = nil
        } else if workflowObserver == nil {
            workflowObserver = WorkflowRunStore.shared.$live.dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.update() }
        }
        let shortcuts = target?.availableWindowShortcuts ?? []
        if enabled != shortcuts { enabled = shortcuts }
    }
}

/// Manages multiple chat windows in the application
@MainActor
public final class ChatWindowManager: NSObject, ObservableObject {
    public static let shared = ChatWindowManager()

    // MARK: - Published State

    /// All active chat windows
    @Published public private(set) var windows: [UUID: ChatWindowInfo] = [:]

    /// The last focused chat window ID (for hotkey toggle)
    @Published public private(set) var lastFocusedWindowId: UUID?

    // MARK: - Private State

    private var nsWindows: [UUID: NSWindow] = [:]
    private var windowDelegates: [UUID: ChatWindowDelegate] = [:]
    private var windowStates: [UUID: ChatWindowState] = [:]
    private var sessionCallbacks: [UUID: () -> Void] = [:]
    private var taskRegisteredCancellable: AnyCancellable?

    private override init() {
        super.init()
    }

    /// Start listening for newly registered runs so each becomes a tab of
    /// its agent in the frontmost chat window (see `surfaceRegisteredTask`).
    /// Armed on first window creation rather than in `init`: the two
    /// singletons reference each other, and `BackgroundTaskManager`'s own
    /// init already consults this manager, so subscribing from `init` could
    /// re-enter a singleton still being constructed.
    private func ensureTaskRegistrationObserver() {
        guard taskRegisteredCancellable == nil else { return }
        taskRegisteredCancellable = BackgroundTaskManager.shared.taskRegistered
            .sink { [weak self] state in
                self?.surfaceRegisteredTask(state)
            }
    }

    // MARK: - Public API

    /// Create a new chat window with default agent
    /// - Parameters:
    ///   - agentId: The agent for this window (defaults to active agent)
    ///   - showImmediately: Whether to show the window immediately (default: true)
    /// - Returns: The window identifier
    @discardableResult
    public func createWindow(agentId: UUID? = nil, showImmediately: Bool = true) -> UUID {
        return createWindowInternal(agentId: agentId, sessionData: nil, showImmediately: showImmediately)
    }

    /// The first chat after onboarding: opens at `initialFrame` instead of
    /// the remembered or full-screen size, fully transparent so the caller
    /// can crossfade it in. The frame still becomes the remembered one.
    @discardableResult
    func createWindow(
        agentId: UUID? = nil,
        initialFrame: NSRect,
        surface: ChatWindowState.MainSurface = .chat
    ) -> UUID {
        let id = createWindowInternal(
            agentId: agentId, sessionData: nil, showImmediately: false, initialFrame: initialFrame)
        if surface != .chat { windowStates[id]?.showMainSurfaceFromRail(surface) }
        nsWindows[id]?.alphaValue = 0
        showWindow(id: id)
        return id
    }

    /// Create a new chat window with existing session data
    /// - Parameters:
    ///   - agentId: The agent for this window (defaults to active agent)
    ///   - sessionData: Optional existing session to load
    ///   - showImmediately: Whether to show the window immediately (default: true)
    /// - Returns: The window identifier
    @discardableResult
    func createWindow(
        agentId: UUID? = nil,
        sessionData: ChatSessionData?,
        showImmediately: Bool = true
    ) -> UUID {
        return createWindowInternal(agentId: agentId, sessionData: sessionData, showImmediately: showImmediately)
    }

    /// "Open in New Window": move a conversation into a window of its own.
    /// `createWindow(sessionData:)` focuses the tab that already holds a
    /// chat, so the owning tab is released first; the new window then
    /// hydrates the saved transcript, or re-attaches the live run the
    /// registry adopted. A blank chat has nothing to move and gets a blank
    /// window for its agent.
    @discardableResult
    func openSessionInNewWindow(_ sessionData: ChatSessionData, agentId: UUID? = nil) -> UUID {
        let agentId = agentId ?? sessionData.agentId
        guard let owner = windowStates.values.first(where: { state in
            state.tabs.contains { $0.session.sessionId == sessionData.id }
        }) else {
            return createWindow(agentId: agentId, sessionData: sessionData)
        }
        guard owner.releaseTab(forSessionId: sessionData.id) else {
            return createWindow(agentId: agentId)
        }
        // `releaseTab` saves any unsaved turns via `saveAsync` (putting the
        // latest snapshot in `pendingSaves`). Prefer that in-memory snapshot;
        // otherwise hand the metadata row to the new window, which hydrates
        // off the main actor instead of blocking on `SyncConversationStore`.
        let released = ChatSessionStore.pendingSave(id: sessionData.id) ?? sessionData
        return createWindow(agentId: agentId, sessionData: released)
    }

    /// Internal implementation for creating windows
    private func createWindowInternal(
        agentId: UUID?,
        sessionData: ChatSessionData?,
        showImmediately: Bool,
        initialFrame: NSRect? = nil
    ) -> UUID {
        if let sessionId = sessionData?.id,
            let owner = revealOpenSession(sessionId, showImmediately: showImmediately)
        {
            return owner
        }
        // Reopening a chat the registry is still running: attach the live
        // in-memory session (same `ChatSession` instance, stream keeps
        // rendering) instead of hydrating a stale copy from disk.
        if let sessionId = sessionData?.id,
            let liveTask = BackgroundTaskManager.shared.liveTask(forSessionId: sessionId),
            let context = liveTask.executionContext
        {
            let windowId = createWindowForContext(context, showImmediately: showImmediately)
            BackgroundTaskManager.shared.bindWindow(windowId, toTask: liveTask.id)
            return windowId
        }

        let windowId = UUID()
        // A brand-new chat opens on the new-chat agent (the Orchestrator
        // unless `new_chat_agent` says otherwise) — not on whichever agent
        // the last window happened to be browsing.
        let effectiveAgentId = agentId ?? AgentManager.shared.newChatAgentId
        // Agent mode has one conversation, so it never needs a second window.
        if sessionData == nil, effectiveAgentId == Agent.defaultId, let home = ChatWindowState.homeConversationId,
            let owner = revealOpenSession(home, showImmediately: showImmediately)
        {
            return owner
        }

        let info = ChatWindowInfo(
            id: windowId,
            agentId: effectiveAgentId,
            sessionId: sessionData?.id,
            createdAt: Date()
        )

        windows[windowId] = info

        // Create the actual NSWindow
        let window = createNSWindow(
            windowId: windowId,
            agentId: effectiveAgentId,
            sessionData: sessionData,
            initialFrame: initialFrame
        )

        nsWindows[windowId] = window
        ensureTaskRegistrationObserver()
        ensureScreenParametersObserver()
        if let state = windowStates[windowId] {
            // Remembered tabs first (so a hibernated stand-in never shadows
            // a live run: `restoreTabs` skips registry-owned ids), then the
            // registry's own runs.
            restoreRememberedTabs(into: state)
            attachRegistryRuns(to: state)
            observeTabLayout(of: state)
            // In agent mode a plain window is the Orchestrator's conversation.
            if sessionData == nil { _ = state.showHomeConversation(for: effectiveAgentId) }
        }

        // Show the window if requested
        if showImmediately {
            showWindow(id: windowId)
        }

        print(
            "[ChatWindowManager] Created window \(windowId) for agent \(effectiveAgentId) (shown: \(showImmediately))"
        )

        return windowId
    }

    /// Warm the Swift generic-metadata and protocol-conformance caches for
    /// `ChatView`'s very deep view tree, once, off the user's first interactive
    /// open.
    ///
    /// The first time a `ChatView`-hosting `NSHostingController` is mounted, the
    /// runtime has to demangle and instantiate metadata for the entire body type
    /// and recursively resolve its conformances — multi-second main-thread CPU on
    /// slower machines (the dominant cost behind the chat-window open hangs). That
    /// realization is process-global, so paying it here against a throwaway
    /// controller means the first real window the user opens reuses warmed caches
    /// instead of stalling on screen. No window is registered or shown, so this
    /// stays out of the `windowCount`-based launch/cascade logic.
    private var didPrewarmChatView = false
    func prewarmChatView() {
        guard !didPrewarmChatView else { return }
        // A live chat window already paid (and warmed) this cost.
        guard windowCount == 0 else { return }
        // Constructing ChatWindowState pulls up ChatSessionsManager, which opens the
        // chat store and needs the storage key. If the launch-time key prewarm is still
        // stuck inside a slow Keychain read, that lookup would park the main thread
        // behind it, so only prewarm once the key is already resident. Skipping is
        // safe: the first real window pays the realization cost on demand instead.
        guard StorageKeyManager.shared.isStorageReadyForWrites else { return }
        didPrewarmChatView = true

        // Wrap the throwaway view tree in an autorelease pool so its teardown
        // — including SwiftUI's `dismantleNSView` (which clears the prewarmed
        // message table's hover closures) and the release of every cell's
        // tracking areas — is drained deterministically when this call
        // returns, instead of deferring to a later pool drain during the
        // sensitive launch window where the tracking-area SIGABRT was seen
        // (issue #1632).
        autoreleasepool {
            let windowState = ChatWindowState(
                windowId: UUID(),
                agentId: AgentManager.shared.activeAgentId
            )
            let chatView = ChatView(windowState: windowState)
                .environment(\.theme, windowState.theme)
            let hostingController = NSHostingController(rootView: chatView)
            // Forcing layout evaluates the SwiftUI body once, which realizes
            // the metadata. The controller is never attached to a visible
            // window, so `onAppear` / `task` side effects don't fire.
            hostingController.view.layoutSubtreeIfNeeded()

            // Tear the throwaway state down so its session/observers don't
            // linger; `deinit` removes the notification observers as it
            // deallocates.
            windowState.cleanup()
        }
        print("[ChatWindowManager] Prewarmed ChatView metadata")
    }

    /// Whether a chat in any window is generating or waiting on the user's
    /// answer to a question it asked.
    var hasSessionInProgress: Bool {
        windowStates.values.contains { state in
            state.tabs.contains { $0.session.isStreaming || $0.session.awaitingClarify != nil }
        }
    }

    /// Stop all active sessions (chat and work) across all windows.
    /// Called during app termination to prevent crashes from in-flight inference.
    public func stopAllSessions() {
        // Quit path: record every window's tabs BEFORE the teardown below
        // drops the inactive ones, and stop listening so the teardown's own
        // change signals cannot overwrite that record with the lone
        // survivor. Termination is deferred, so the windows stay on screen
        // while this runs; order them out so the user does not watch the
        // tabs disappear.
        persistTabLayoutNow()
        for (id, state) in windowStates {
            state.onTabLayoutChanged = nil
            nsWindows[id]?.orderOut(nil)
        }
        for (_, state) in windowStates {
            state.cleanup()
        }
    }

    /// Close a chat window by ID. Closing never stops execution: a mid-run
    /// session is auto-detached into the `BackgroundTaskManager` registry by
    /// `windowWillClose`, so there is no confirmation gate.
    public func closeWindow(id: UUID) {
        guard let window = nsWindows[id] else {
            print("[ChatWindowManager] No window found for ID \(id)")
            return
        }

        // Close will trigger the delegate which handles cleanup
        window.close()
    }

    /// Show/focus a window by ID
    public func showWindow(id: UUID) {
        guard let window = nsWindows[id] else {
            print("[ChatWindowManager] No window found for ID \(id)")
            return
        }
        if let state = windowStates[id], state.isSetAside {
            _ = state.showHomeConversation(for: Agent.defaultId)
            if state.isSetAside { return }
        }

        // Unhide app if hidden
        NSApp.unhide(nil)

        // Deminiaturize if needed
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }

        // Activate app and bring this specific window forward
        if #available(macOS 14.0, *) {
            _ = NSRunningApplication.current.activate(options: .activateAllWindows)
        } else {
            _ = NSRunningApplication.current.activate(options: .activateIgnoringOtherApps)
        }
        NSApp.activate(ignoringOtherApps: true)

        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)

        // Update last focused
        lastFocusedWindowId = id

        // One-shot activation signal, armed by onboarding completion. Firing
        // here (the only place chat windows become visible) rather than in
        // the onboarding completion handler means it reports the window
        // actually on screen, and still fires on a later launch if the user
        // quit before the post-onboarding window opened.
        FeatureTelemetry.firstTimeChatShown()
        SparkleChatGate.markChatVisible()
        if let state = windowStates[id] {
            OnboardingFirstRun.shared.windowShown(state.session, surface: state.mainSurface)
        }
    }

    /// Hide a window by ID
    public func hideWindow(id: UUID) {
        guard let window = nsWindows[id] else { return }
        window.orderOut(nil)
        print("[ChatWindowManager] Hid window \(id)")
    }

    /// Toggle the last focused window (or create new if none exist)
    public func toggleLastFocused() {
        if let lastId = lastFocusedWindowId, let window = nsWindows[lastId] {
            // smart toggle: only hide if the window is already visible, frontmost, and the app is active
            // otherwise, toggling should just bring it to the front
            let isFrontmost = window.isVisible && window.isKeyWindow && NSApp.isActive

            if isFrontmost {
                hideWindow(id: lastId)
            } else {
                showWindow(id: lastId)
            }
        } else if let firstId = windows.keys.first {
            // No last focused, show first available
            showWindow(id: firstId)
        } else {
            // No windows exist, create new one
            createWindow()
        }
    }

    /// Start a new chat in the frontmost chat window, mirroring the sidebar
    /// "New Chat" button. Targets the last-focused window as long as it still
    /// exists, even when hidden, and brings it to the front first. Returns
    /// false when no chat window exists so the caller can fall back to
    /// creating a new window.
    @discardableResult
    public func startNewChatInLastFocusedWindow() -> Bool {
        let targetId: UUID? =
            if let lastId = lastFocusedWindowId, windowStates[lastId] != nil {
                lastId
            } else {
                windowStates.keys.first
            }
        guard let targetId, let state = windowStates[targetId] else { return false }
        showWindow(id: targetId)
        state.startNewChatInCurrentProject()
        return true
    }

    /// Start a new chat on `agentId` in the frontmost chat window, the same
    /// way picking that agent in the sidebar does: the agent's existing tabs
    /// are shown, a blank active tab is repurposed, otherwise a new tab
    /// opens. Returns false when no chat window exists.
    @discardableResult
    public func startNewChatInLastFocusedWindow(agentId: UUID) -> Bool {
        let targetId: UUID? =
            if let lastId = lastFocusedWindowId, windowStates[lastId] != nil {
                lastId
            } else {
                windowStates.keys.first
            }
        guard let targetId, let state = windowStates[targetId] else { return false }
        showWindow(id: targetId)
        state.startNewChat(with: agentId)
        return true
    }

    /// The chat window app-menu keyboard shortcuts act on: the key chat
    /// window when one is focused, otherwise the last-focused window as long
    /// as it is still visible. Hidden windows are excluded — unlike ⌘N these
    /// shortcuts toggle in-window UI, and mutating a window the user cannot
    /// see (without bringing it forward) would just be silent confusion.
    private var shortcutTargetState: ChatWindowState? {
        if let keyId = nsWindows.first(where: { $0.value.isKeyWindow })?.key {
            return windowStates[keyId]
        }
        if let lastId = lastFocusedWindowId, let window = nsWindows[lastId], window.isVisible {
            return windowStates[lastId]
        }
        return nil
    }

    /// The window the person is in, if one is on screen.
    var focusedWindowState: ChatWindowState? { shortcutTargetState }

    /// The AppKit window of `focusedWindowState`.
    var focusedNSWindow: NSWindow? { shortcutTargetState.flatMap { nsWindows[$0.windowId] } }

    /// Whether `window` is one of the main windows.
    func isChatWindow(_ window: NSWindow) -> Bool { nsWindows.values.contains { $0 === window } }

    /// The window the person is in, else a new one.
    func currentOrNewWindowState() -> ChatWindowState? {
        if let current = shortcutTargetState { return current }
        return windowStates[createWindow()]
    }

    /// Route every legacy Settings/Workflows entry into the main app surface.
    /// `tab` opens the Workflows home on that tab with nothing pushed.
    func showWorkflowsSurface(tab: ChatWindowState.WorkflowsTab? = nil) {
        showWorkflowsSurface(destination: tab.map { .home($0) })
    }

    /// All chats in the window the person is in (else a new one): the
    /// `osaurus://chats/all` deep link.
    func showAllChats(_ request: AllChatsRequest) {
        let state: ChatWindowState
        if let current = shortcutTargetState {
            state = current
        } else {
            let id = createWindow()
            guard let created = windowStates[id] else { return }
            state = created
        }
        state.showAllChats(request)
        showWindow(id: state.windowId)
    }

    /// Where a Settings search result for Workflows lands.
    func showWorkflowsSurface(destination: ChatWindowState.WorkflowsDestination?) {
        let state: ChatWindowState
        if let current = shortcutTargetState {
            state = current
        } else {
            let id = createWindow()
            guard let created = windowStates[id] else { return }
            state = created
        }
        state.showWorkflows(destination)
        showWindow(id: state.windowId)
    }

    /// Settings in the window the person is in (else a new one), on `tab`
    /// when given. Every Settings entry point lands here.
    func showSettingsSurface(tab: ManagementTab? = nil) {
        let state: ChatWindowState
        if let current = shortcutTargetState {
            state = current
        } else {
            let id = createWindow()
            guard let created = windowStates[id] else { return }
            state = created
        }
        state.showSettings(tab: tab)
        showWindow(id: state.windowId)
    }

    /// Insights in the window the person is in (else a new one). Every
    /// Insights entry point, including legacy Settings links, lands here.
    func showInsightsSurface() {
        let state: ChatWindowState
        if let current = shortcutTargetState {
            state = current
        } else {
            let id = createWindow()
            guard let created = windowStates[id] else { return }
            state = created
        }
        state.showMainSurface(.insights)
        showWindow(id: state.windowId)
    }

    /// Help in the window the person is in (else a new one), with the report
    /// form already on `category` when given.
    func showHelpSurface(category: SupportCategory? = nil) {
        if let category { SupportService.shared.preselect(category) }
        let state: ChatWindowState
        if let current = shortcutTargetState {
            state = current
        } else {
            let id = createWindow()
            guard let created = windowStates[id] else { return }
            state = created
        }
        state.showMainSurface(.help)
        showWindow(id: state.windowId)
    }

    /// Help ▸ Osaurus Help (⌘?).
    public func showHelpInFocusedWindow() { showHelpSurface() }

    /// Help ▸ Report a Bug…
    public func reportBugInFocusedWindow() { showHelpSurface(category: .bug) }

    /// Whether any window has Home on screen.
    var isShowingHome: Bool { windowStates.values.contains { $0.mainSurface == .home } }

    /// Spaces in the window the person is in (else a new one): the
    /// `osaurus://home` and `osaurus://spaces/<id>` deep links and settings
    /// search. `board` picks the board it shows (nil keeps the one picked
    /// last); `customizing` opens Customize Home over Home (settings search).
    func showHomeSurface(board: SpaceBoard? = nil, customizing: Bool = false) {
        let state: ChatWindowState
        if let current = shortcutTargetState {
            state = current
            state.showMainSurface(.home)
        } else {
            let id = createWindow(showImmediately: false)
            guard let created = windowStates[id] else { return }
            state = created
            state.showMainSurfaceFromRail(.home)
        }
        if let board = customizing ? .home : board { state.selectSpace(board) }
        if customizing { state.homeCustomizeRequested = true }
        showWindow(id: state.windowId)
    }

    /// ⌃⌘S (and ⌘B): hide/show the focused chat window's session sidebar, mirroring
    /// the toolbar's sidebar button.
    public func toggleSidebarInFocusedWindow() {
        guard let state = keyChatWindowState else { return }
        if state.mainSurface == .settings {
            withAnimation(state.theme.motion.springAnimation) { state.isSettingsSidebarCollapsed.toggle() }
            return
        }
        if state.mainSurface == .insights || state.mainSurface == .help {
            return
        }
        withAnimation(state.theme.motion.quick) {
            state.toggleSidebar()
        }
    }

    /// The key chat window only. Find, Focus Message Field and Stop act on
    /// text and runs the person is looking at, so a sheet or another app
    /// window in front makes them no-ops.
    private var keyChatWindowState: ChatWindowState? {
        guard let keyId = nsWindows.first(where: { $0.value.isKeyWindow && $0.value.attachedSheet == nil })?.key else { return nil }
        return windowStates[keyId]
    }

    /// The last-focused chat window brought forward, else a new window.
    private func frontmostOrNewWindowState() -> ChatWindowState? {
        let targetId: UUID? =
            if let lastId = lastFocusedWindowId, windowStates[lastId] != nil {
                lastId
            } else {
                windowStates.keys.first
            }
        if let targetId, let state = windowStates[targetId] {
            showWindow(id: targetId)
            return state
        }
        createWindow()
        return nil
    }

    /// File ▸ New Chat (⌘N): a new tab in the frontmost chat window, staying
    /// in the current project. Opens a window when there is none.
    public func newChatTabInFrontmostWindow() {
        frontmostOrNewWindowState()?.newTabInCurrentProject()
    }

    /// File ▸ New Tab (⌘T).
    public func newTabInFrontmostWindow() {
        frontmostOrNewWindowState()?.openNewTab()
    }

    /// View ▸ Command Palette (⌘K).
    public func toggleCommandPaletteInFocusedWindow() {
        keyChatWindowState?.toggleCommandPalette()
    }

    /// File ▸ Reopen Closed Tab (⇧⌘T).
    public func reopenLastClosedTabInFocusedWindow() {
        keyChatWindowState?.reopenLastClosedTab()
    }

    /// Window ▸ Show Next Tab (+1) / Show Previous Tab (-1).
    public func selectAdjacentTabInFocusedWindow(offset: Int) {
        keyChatWindowState?.selectAdjacentTab(offset: offset)
    }

    /// Edit ▸ Find ▸ Find… (⌘F).
    public func showFindInFocusedWindow() {
        keyChatWindowState?.dismissCommandPalette()
        keyChatWindowState?.showFindBar()
    }

    /// Edit ▸ Find ▸ Find Next (+1) / Find Previous (-1).
    public func stepFindInFocusedWindow(by delta: Int) {
        keyChatWindowState?.dismissCommandPalette()
        keyChatWindowState?.stepFindMatch(by: delta)
    }

    /// Edit ▸ Find ▸ Search Chats (⌥⌘F).
    public func searchChatsInFocusedWindow() {
        keyChatWindowState?.dismissCommandPalette()
        keyChatWindowState?.focusNavigatorSearch()
    }

    /// View ▸ Toggle Context Panel (⌃⌘I): the toolbar's context button,
    /// which only exists on a chat that has a context panel.
    public func toggleContextPanelInFocusedWindow() {
        guard let state = keyChatWindowState, state.mainSurface == .chat, state.showsConversation, state.hasContextPanel else { return }
        withAnimation(state.theme.motion.quick) { state.toggleContextPanel() }
    }

    /// View ▸ Back (⌘[), when no back button on screen took the key.
    public func goBackInFocusedWindow() {
        guard let state = keyChatWindowState else { return }
        withAnimation(state.theme.motion.quick) { state.goBackFromMenu() }
    }

    /// Chat ▸ Stop Generating (⌘.).
    public func stopGeneratingInFocusedWindow() {
        keyChatWindowState?.stopActiveRun()
    }

    /// Chat ▸ Focus Message Field (⌘L).
    public func focusMessageFieldInFocusedWindow() {
        keyChatWindowState?.dismissCommandPalette()
        keyChatWindowState?.focusComposer()
    }

    /// Next Agent (+1) / Previous Agent (-1): switch the focused chat window
    /// to the adjacent agent, wrapping at both ends. Mirrors picking that
    /// entry in the toolbar's agent pill, so it is a no-op while a remote
    /// agent is selected (cycling covers local agents only, matching what
    /// `agentId` points at).
    public func cycleAgentInFocusedWindow(offset: Int = 1) {
        guard let state = keyChatWindowState, state.showsConversation else { return }
        // Legacy (non-workspace) Mode 2 selections aren't part of the cycle;
        // team-agent tabs are, in sidebar order after the local agents.
        if state.workspaceAgentAddress == nil,
            state.selectedRelayAgent != nil
        {
            return
        }
        enum Entry: Equatable {
            case local(UUID)
            case workspace(String, String)
        }
        var entries: [Entry] = state.agents.map { .local($0.id) }
        let localAgents = state.agents
        for roster in WorkspaceRosterStore.shared.rosters {
            for agent in roster.agents
            where !WorkspaceRosterStore.isHostedHere(address: agent.agentAddress, localAgents: localAgents)
            {
                let entry = Entry.workspace(agent.agentAddress.lowercased(), roster.id)
                if !entries.contains(entry) { entries.append(entry) }
            }
        }
        guard entries.count > 1 else { return }
        let current: Entry =
            state.workspaceAgentAddress.map { .workspace($0, state.session.workspaceContext?.workspaceId ?? "") } ?? .local(state.agentId)
        let count = entries.count
        let target: Int =
            if let index = entries.firstIndex(of: current) {
                ((index + offset) % count + count) % count
            } else {
                offset > 0 ? 0 : count - 1
            }
        switch entries[target] {
        case .local(let id): state.switchAgent(to: id)
        case .workspace(let address, let workspaceId): state.switchToWorkspaceAgent(address: address, workspaceId: workspaceId)
        }
    }

    /// Open (or focus) a chat window on a workspace teammate's shared agent,
    /// the same way the sidebar row does (used by Settings ▸ Workspaces
    /// "Chat" actions and deep links).
    public func openChat(withWorkspaceAgentAddress address: String, workspaceId: String? = nil) {
        let targetId: UUID
        if let lastId = lastFocusedWindowId, windowStates[lastId] != nil {
            targetId = lastId
            showWindow(id: lastId)
        } else if let firstId = windowStates.keys.first {
            targetId = firstId
            showWindow(id: firstId)
        } else {
            targetId = createWindow()
        }
        guard let state = windowStates[targetId] else { return }
        state.switchToWorkspaceAgent(address: address, workspaceId: workspaceId)
    }

    /// A fresh chat with `agentId` in the last-focused window, its message
    /// field holding `input`, unsent. Opens a window when there is none.
    func openDraftChat(agentId: UUID, input: String) {
        let targetId = lastFocusedWindowId.flatMap { windowStates[$0] == nil ? nil : $0 } ?? windowStates.keys.first
        if let targetId, let state = windowStates[targetId] {
            showWindow(id: targetId)
            state.openDraft(agentId: agentId, input: input)
        } else {
            let id = createWindow(agentId: agentId)
            windowStates[id]?.session.input = input
        }
    }

    /// Open (or focus) a chat window on one of THIS Mac's agents (used by
    /// Settings ▸ Workspaces "Chat" on an own shared agent).
    public func openChat(withAgentId agentId: UUID) {
        let targetId: UUID
        if let lastId = lastFocusedWindowId, windowStates[lastId] != nil {
            targetId = lastId
            showWindow(id: lastId)
        } else if let firstId = windowStates.keys.first {
            targetId = firstId
            showWindow(id: firstId)
        } else {
            targetId = createWindow()
        }
        guard let state = windowStates[targetId] else { return }
        state.switchAgent(to: agentId)
    }

    /// Open a workflow's run (or its form) in the Workflows view: the window
    /// already showing that workflow, else the last focused one, else a new
    /// window.
    func openWorkflowTab(workflowID: UUID, runID: UUID?, agentId: UUID) {
        let targetId: UUID
        if let existing = windowStates.first(where: { $0.value.workflowsPath.last?.workflowID == workflowID })?.key {
            targetId = existing
        } else if let lastId = lastFocusedWindowId, windowStates[lastId] != nil {
            targetId = lastId
        } else if let firstId = windowStates.keys.first {
            targetId = firstId
        } else {
            targetId = createWindow(agentId: agentId)
        }
        showWindow(id: targetId)
        windowStates[targetId]?.openWorkflowTab(workflowID: workflowID, runID: runID, agentId: agentId)
    }

    /// Always open a NEW window on a shared agent (sidebar row context menu
    /// "Open in New Window"), leaving the current window where it is.
    public func openNewChatWindow(withWorkspaceAgentAddress address: String, workspaceId: String? = nil) {
        let id = createWindow()
        guard let state = windowStates[id] else { return }
        state.switchToWorkspaceAgent(address: address, workspaceId: workspaceId)
    }

    /// Open (or focus) a chat window and select the paired remote agent that
    /// owns `providerId`, so the conversation routes to that agent instead of
    /// whatever the window was last pointed at. Every paired agent — a
    /// workspace teammate's or one shared directly through an invite link —
    /// takes the shared-agent tab path (`switchToWorkspaceAgent`): history
    /// keyed by address, the sidebar row selected, connect queued through
    /// the window state. It is the same path the sidebar's workspace and
    /// "Shared with you" rows use, so opening an agent from Settings lands
    /// in the same place as clicking its row.
    public func openChat(withRemoteAgentProviderId providerId: UUID) {
        let targetId: UUID
        if let lastId = lastFocusedWindowId, windowStates[lastId] != nil {
            targetId = lastId
            showWindow(id: lastId)
        } else if let firstId = windowStates.keys.first {
            targetId = firstId
            showWindow(id: firstId)
        } else {
            targetId = createWindow()
        }

        guard let state = windowStates[targetId] else { return }
        // Refresh so the relay list reflects the latest paired providers before
        // we look up the target agent (e.g. just-paired agents).
        state.refreshPairedRelayAgents()
        guard let relay = state.pairedRelayAgents.first(where: { $0.providerId == providerId })
        else { return }

        state.switchToWorkspaceAgent(address: relay.remoteAgentAddress,
            workspaceId: RemoteAgentManager.shared.remoteAgent(forProviderId: providerId)?.workspaceId ?? ""
        )
    }

    /// Find windows by agent ID
    public func findWindows(byAgentId agentId: UUID) -> [ChatWindowInfo] {
        windows.values.filter { $0.agentId == agentId }
    }

    /// Find a window by session ID. Consults the live per-window state
    /// (sessions are replaceable — a window can switch chats after
    /// creation), falling back to the creation-time info for windows whose
    /// state hasn't been registered yet.
    public func findWindow(bySessionId sessionId: UUID) -> ChatWindowInfo? {
        if let (windowId, _) = windowStates.first(where: { state in
            state.value.tabSessions.contains { $0.sessionId == sessionId }
        }) {
            return windows[windowId]
        }
        return windows.values.first { $0.sessionId == sessionId }
    }

    /// A persisted conversation has one mutable window/tab owner. Hydrating
    /// another idle copy lets either window's cleanup overwrite later edits.
    /// Consult live tabs, not creation-time window metadata, which can be stale.
    @discardableResult
    func revealOpenSession(
        _ sessionId: UUID,
        excludingWindowId: UUID? = nil,
        showImmediately: Bool = true
    ) -> UUID? {
        guard let (id, state) = windowStates.first(where: {
            $0.key != excludingWindowId
                && $0.value.tabSessions.contains { $0.sessionId == sessionId }
        }) else { return nil }
        if showImmediately {
            guard state.focusTab(forSessionId: sessionId) else { return nil }
            showWindow(id: id)
        }
        return id
    }

    #if DEBUG
        /// Exercise ownership routing without constructing an NSWindow or
        /// loading a model. Registration is scoped to this synchronous body.
        func withRegisteredWindowStateForTesting<T>(
            _ state: ChatWindowState, _ body: () throws -> T
        ) rethrows -> T {
            let previous = windowStates[state.windowId]
            windowStates[state.windowId] = state
            defer { windowStates[state.windowId] = previous }
            return try body()
        }

        func withRegisteredWindowStateForTesting<T>(
            _ state: ChatWindowState, _ body: () async throws -> T
        ) async rethrows -> T {
            let previous = windowStates[state.windowId]
            windowStates[state.windowId] = state
            defer { windowStates[state.windowId] = previous }
            return try await body()
        }
    #endif

    /// Every open window's active chat and held chats, for `PromptHostRouting`.
    var promptRoutingWindows: [PromptHostRouting.Window] {
        windowStates.map { id, state in
            PromptHostRouting.Window(
                id: id,
                activeSessionId: state.session.sessionId,
                heldSessionIds: Set(state.tabSessions.compactMap(\.sessionId))
            )
        }
    }

    /// The live `ChatSession` currently showing the given persisted session
    /// id in any open window. Used by `SessionActivityMonitor.stop` to route
    /// a sidebar Stop to the owning window's run when it isn't a detached
    /// registry task.
    func session(forSessionId sessionId: UUID) -> ChatSession? {
        // Prefer the visible (active-tab) instance, then any inactive tab.
        if let active = windowStates.values.first(where: { $0.session.sessionId == sessionId }) {
            return active.session
        }
        for state in windowStates.values {
            if let match = state.liveTabSessions.first(where: { $0.sessionId == sessionId }) {
                return match
            }
        }
        return nil
    }

    /// The window whose active or hydrated tabs hold `session` itself.
    func windowState(holding session: ChatSession) -> ChatWindowState? {
        windowStates.values.first { state in
            state.session === session || state.liveTabSessions.contains { $0 === session }
        }
    }

    /// Every hydrated tab's session in every window, active tabs included.
    var allLiveTabSessions: [ChatSession] {
        var seen = Set<ObjectIdentifier>()
        return windowStates.values.flatMap { [$0.session] + $0.liveTabSessions }
            .filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// Every hydrated tab showing the given persisted session id.
    func sessions(forSessionId sessionId: UUID) -> [ChatSession] {
        windowStates.values.flatMap { $0.liveTabSessions.filter { $0.sessionId == sessionId } }
    }

    /// Session IDs of the currently selected conversation in each open interactive
    /// chat window PLUS any live tab currently streaming a reply (so switching tabs
    /// mid-turn never removes SSD cache protection while write-behind saves are finishing).
    func activeInteractiveSessionIds() -> Set<String> {
        var ids = Set(windowStates.values.compactMap { $0.session.sessionId?.uuidString })
        for state in windowStates.values {
            for tabSession in state.liveTabSessions where tabSession.isStreaming {
                if let id = tabSession.sessionId?.uuidString {
                    ids.insert(id)
                }
            }
        }
        return ids
    }

    /// Syncs the active interactive main-chat session IDs into vMLX's disk-cache
    /// quota planner so subagents, workflows, and API traffic cannot evict them.
    func syncProtectedDiskCacheChains(including extraSessionId: String? = nil) {
        var protected = activeInteractiveSessionIds()
        if let extraSessionId, !extraSessionId.isEmpty {
            protected.insert(extraSessionId)
        }
        ModelRuntime.setProtectedDiskCacheChains(protected)
    }

    /// Whether `sessionId` is the active tab of the key window while the app
    /// is frontmost — the person is looking at it, so its own inline card
    /// is enough and a notification would be noise.
    func isSessionFrontmost(_ sessionId: UUID) -> Bool {
        guard NSApp.isActive else { return false }
        return windowStates.contains { id, state in
            state.session.sessionId == sessionId && nsWindows[id]?.isKeyWindow == true
        }
    }

    /// Check if any windows are visible
    public var hasVisibleWindows: Bool {
        nsWindows.values.contains { $0.isVisible }
    }

    /// True when any open chat session — or any active registry-owned
    /// background run — is currently streaming a model response.
    public var isAnySessionStreaming: Bool {
        windowStates.values.contains { $0.tabSessions.contains { $0.isStreaming } }
            || BackgroundTaskManager.shared.activeTaskSessions().contains { $0.isStreaming }
    }

    /// True while any chat window has a blocking in-chat prompt (secret or
    /// clarify card) mounted. Surfaces the otherwise-private per-window
    /// `promptQueue` state so app-level announcement dialogs (see
    /// `AppDelegate.presentAnnouncementIfEligible`) can defer instead of
    /// stacking on top of a deliberate pause that's waiting on the user.
    public var hasAnyBlockingPromptOverlay: Bool {
        windowStates.values.contains { $0.session.promptQueue.current != nil }
    }

    /// Returns true when another session streaming `streamingModel` would be evicted by
    /// loading `requestedModel`. Two sessions targeting the exact same local model share
    /// the resident weights and `BatchEngine` cleanly (continuously batching when
    /// `maxBatchSize > 1`, or queueing sequentially when `maxBatchSize == 1`), so only a
    /// different local model is an eviction conflict.
    static func localModelConflicts(streamingModel: String?, requestedModel: String?) -> Bool {
        guard let requested = requestedModel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !requested.isEmpty
        else { return true }
        guard let streaming = streamingModel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !streaming.isEmpty
        else { return true }
        return streaming.caseInsensitiveCompare(requested) != .orderedSame
    }

    /// True when a chat window OTHER than `excluding` is currently streaming a
    /// DIFFERENT local model, or a detached registry task is. Loading a second
    /// model would evict the first and cancel its in-flight stream; requests for
    /// the same already-loaded local model share the resident `BatchEngine`.
    func isOtherWindowStreamingLocalModel(
        excluding windowId: UUID?,
        forModel targetModel: String? = nil
    ) -> Bool {
        // Exclude only the excluded window's ACTIVE session — a sibling tab
        // in the same window streaming a different local model contends for
        // model residency exactly like another window does.
        let excludedSession = windowId.flatMap { windowStates[$0]?.session }
        return windowStates.values.contains { state in
            state.tabSessions.contains {
                $0 !== excludedSession
                    && $0.isStreamingLocalModel
                    && Self.localModelConflicts(
                        streamingModel: $0.selectedModel,
                        requestedModel: targetModel
                    )
            }
        }
            || BackgroundTaskManager.shared.isAnyDetachedTaskStreamingLocalModel(
                excludingSession: excludedSession,
                forModel: targetModel
            )
    }

    /// True when ANY chat window or detached registry task is currently
    /// streaming a local model. Used to defer speculative model warm-up while
    /// a user stream is in flight.
    var isAnyWindowStreamingLocalModel: Bool {
        windowStates.values.contains { $0.tabSessions.contains { $0.isStreamingLocalModel } }
            || BackgroundTaskManager.shared.isAnyDetachedTaskStreamingLocalModel()
    }

    /// Get the count of active windows
    public var windowCount: Int {
        windows.count
    }

    /// Check if a specific window exists
    public func windowExists(id: UUID) -> Bool {
        windows[id] != nil
    }

    /// Get the NSWindow for a specific window ID (for event matching)
    public func getNSWindow(id: UUID) -> NSWindow? {
        nsWindows[id]
    }

    /// Reverse lookup: the window id that owns a given NSWindow, if it's a
    /// chat window. Lets AppKit views deep inside the chat hierarchy resolve
    /// their own window id (e.g. to scope a ThemedAlert to this chat window)
    /// without threading it down through the view tree.
    public func windowId(for window: NSWindow) -> UUID? {
        nsWindows.first(where: { $0.value === window })?.key
    }

    /// Get window info by ID
    public func windowInfo(id: UUID) -> ChatWindowInfo? {
        windows[id]
    }

    /// Get the window state for a specific window (for accessing session/agent)
    func windowState(id: UUID) -> ChatWindowState? {
        windowStates[id]
    }

    /// A chat's title or flags changed from outside any window (the paired
    /// phone). The sidebar callbacks sync only their own window's open
    /// chat; this updates every tab holding it, so none of their next full
    /// saves writes the old values back, and refreshes every sidebar.
    func syncOpenSessions(id: UUID, _ update: (ChatSession) -> Void) {
        for state in windowStates.values {
            for session in state.tabSessions where session.sessionId == id {
                update(session)
            }
            state.refreshSessions()
        }
    }

    /// Deletes a chat everywhere: the sidebar, the tab strip, and the paired
    /// phone all come through here. Cancels a registry-owned run,
    /// moves every window off the chat (a save from one would resurrect the
    /// row), deletes, refreshes every sidebar.
    func deleteSession(id: UUID) {
        if let liveTask = BackgroundTaskManager.shared.liveTask(forSessionId: id) {
            BackgroundTaskManager.shared.cancelTask(liveTask.id)
        }
        for state in windowStates.values {
            state.prepareForSessionDeletion(id: id)
        }
        ChatSessionsManager.shared.delete(id: id)
        for state in windowStates.values {
            state.refreshSessions()
        }
    }

    /// Every open window's state, for refreshes that span windows.
    var allWindowStates: [ChatWindowState] { Array(windowStates.values) }

    /// `deleteSession(id:)` for several chats (the sidebar's batch delete):
    /// the same per-chat steps, then one database batch instead of a
    /// synchronous transaction per chat.
    func deleteSessions(ids: Set<UUID>) async {
        guard !ids.isEmpty else { return }
        for id in ids {
            if let liveTask = BackgroundTaskManager.shared.liveTask(forSessionId: id) {
                BackgroundTaskManager.shared.cancelTask(liveTask.id)
            }
            for state in windowStates.values {
                state.prepareForSessionDeletion(id: id)
            }
        }
        await ChatSessionsManager.shared.delete(ids: ids)
        for state in windowStates.values {
            state.refreshSessions()
        }
    }

    /// Returns the set of local model names selected by currently-open chat
    /// windows plus any active registry-owned (detached) background tasks.
    /// Used as a "keep loaded for next interaction" hint for GC.
    ///
    /// Safety against unloading a model mid-stream is enforced by `ModelLease`
    /// inside `ModelRuntime.unloadModelsNotIn` — this set only needs to cover
    /// the UX heuristic of "the user still has a window (or live background
    /// run) with this model selected, don't pay reload cost on their next
    /// keystroke".
    func activeLocalModelNames() -> Set<String> {
        let windowSessions = windowStates.values.flatMap { $0.tabSessions }
        let detachedSessions = BackgroundTaskManager.shared.activeTaskSessions()
        return Set(
            (windowSessions + detachedSessions).compactMap { session in
                guard let model = session.selectedModel,
                    // Cache-only: runs on the main actor; a cold-cache miss
                    // just means the model can't be resident yet anyway.
                    let found = ModelManager.findInstalledModelFromCache(named: model)
                else { return nil }
                return found.name
            }
        )
    }

    /// Stop visible and detached chat work that owns `name`, and cancel every
    /// matching session's speculative warm-up before an explicit cache unload.
    /// The runtime remains authoritative for HTTP/plugin consumers; this
    /// bridge exists so chat-owned cancellation also updates chat lifecycle
    /// state (`stopRequested`, terminal controls, and post-run warm-up policy).
    @discardableResult
    func prepareSessionsForExplicitModelUnload(named name: String) -> Int {
        let sessions =
            windowStates.values.flatMap { $0.tabSessions }
            + BackgroundTaskManager.shared.activeTaskSessions()
        var seen: Set<ObjectIdentifier> = []
        var prepared = 0

        for session in sessions {
            guard seen.insert(ObjectIdentifier(session)).inserted,
                let selectedModel = session.selectedModel,
                ChatWarmupController.isSelectedModelResident(
                    selectedModel,
                    in: [name]
                )
            else { continue }

            session.prepareForExplicitModelUnload()
            prepared += 1
        }
        return prepared
    }

    /// True only for the visible key chat while Osaurus is frontmost. Runtime
    /// residency notifications use this stronger predicate instead of
    /// `lastFocusedWindowId`, which can still refer to a hidden/background
    /// window and must never authorize a speculative replacement warm-up.
    func isChatWindowActive(id: UUID) -> Bool {
        guard NSApp.isActive, let window = nsWindows[id] else { return false }
        return window.isVisible && window.isKeyWindow
    }

    /// Re-arm speculative warm-up on the active chat window after a
    /// registry-owned background run reaches a terminal state. While that run
    /// streamed, `shouldAttemptWarmup` refused every warm-up; nothing else
    /// re-triggers one until the user refocuses the window, so a chat left
    /// open through a dispatched run stayed cold indefinitely. Only the
    /// visible key window re-arms — hidden windows warm on their next focus,
    /// by which point the finished run's residency release has settled.
    func rearmChatWarmupAfterBackgroundWork() {
        for (id, state) in windowStates where isChatWindowActive(id: id) {
            state.session.notifySessionBecameActive()
        }
    }

    /// Set a callback to be invoked when window is about to close (for session saving)
    public func setCloseCallback(for windowId: UUID, callback: @escaping () -> Void) {
        sessionCallbacks[windowId] = callback
    }

    /// Sync a window's native full-screen state into its `ChatWindowState`
    /// so the content can swap the NSToolbar for the themed in-content header.
    fileprivate func windowFullScreenChanged(id: UUID, isFullScreen: Bool) {
        windowStates[id]?.isFullScreen = isFullScreen
    }

    // MARK: - Screen fit

    /// The largest content area `screen` can show for `panel`: the visible
    /// frame (menu bar and Dock excluded) minus the window's own titlebar /
    /// toolbar chrome. `.zero` when no screen is known, which
    /// `updateMinimumContentSize` treats as "keep the design minimum".
    private static func availableContentSize(for panel: NSWindow, on screen: NSScreen?) -> CGSize {
        guard let vf = screen?.visibleFrame else { return .zero }
        // With `.fullSizeContentView` the content view runs under the
        // toolbar, but the SwiftUI root lays out inside the safe area, so
        // the hosting controller's minimum includes that strip on top of the
        // root's `.frame(minHeight:)`. Leave room for it.
        let chrome = max(0, panel.frame.height - panel.contentLayoutRect.height)
        return CGSize(width: vf.width, height: vf.height - chrome)
    }

    /// Clamp `windowState`'s minimum content size to what `screen` can show.
    private func pushMinimumContentSize(for panel: NSWindow, on screen: NSScreen?, windowState: ChatWindowState) {
        windowState.updateMinimumContentSize(
            availableContentSize: Self.availableContentSize(for: panel, on: screen)
        )
    }

    /// Keep `panel` inside its screen's visible frame: clamp the floor the
    /// SwiftUI root enforces, then shrink the frame if it is larger than the
    /// screen and move it back on screen. Runs after creation (the restored
    /// autosave frame may come from a larger display) and whenever the
    /// window lands on another screen. A window taller than its screen could
    /// otherwise only be shown with its top under the menu bar and its
    /// bottom, where the composer lives, cut off (#2728).
    ///
    /// `repositions` also pulls a window that FITS but sits partly off
    /// screen back into view; only creation wants that. A window the user
    /// dragged partly off screen on purpose is left alone, and nothing moves
    /// while a mouse button is down (a drag between displays is in
    /// progress; snapping mid-drag would fight the user). Full screen is
    /// left to AppKit.
    private func fitToScreen(_ panel: NSWindow, windowState: ChatWindowState, repositions: Bool) {
        guard !panel.styleMask.contains(.fullScreen),
            let screen = panel.screen ?? NSScreen.main
        else { return }
        pushMinimumContentSize(for: panel, on: screen, windowState: windowState)
        guard NSEvent.pressedMouseButtons == 0 else { return }
        let vf = screen.visibleFrame
        var frame = panel.frame
        frame.size.width = min(frame.width, vf.width)
        frame.size.height = min(frame.height, vf.height)
        if repositions || frame.size != panel.frame.size {
            frame.origin.x = min(max(frame.minX, vf.minX), vf.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, vf.minY), vf.maxY - frame.height)
        }
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true)
    }

    fileprivate func windowDidChangeScreen(id: UUID) {
        guard let panel = nsWindows[id], let state = windowStates[id] else { return }
        fitToScreen(panel, windowState: state, repositions: false)
    }

    private var screenParametersCancellable: AnyCancellable?

    /// Re-fit every window when a display's resolution or arrangement
    /// changes (e.g. switching to "Larger Text" scaling, or unplugging the
    /// external display the window was on). Armed on first window creation
    /// like `ensureTaskRegistrationObserver`.
    private func ensureScreenParametersObserver() {
        guard screenParametersCancellable == nil else { return }
        screenParametersCancellable = NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                for (id, panel) in self.nsWindows {
                    guard let state = self.windowStates[id] else { continue }
                    self.fitToScreen(panel, windowState: state, repositions: false)
                }
            }
    }

    /// Set window pinned (float on top) state
    public func setWindowPinned(id: UUID, pinned: Bool) {
        guard let window = nsWindows[id] else { return }
        window.level = pinned ? .floating : .normal
        print("[ChatWindowManager] Window \(id) pinned: \(pinned)")
    }

    /// Every chat window, shown or not, for the Dock reopen
    /// (`AppDelegate.presentInitialWindow`).
    var nsWindowsByID: [UUID: NSWindow] { nsWindows }

    // MARK: - Background Task Window Support

    /// Lazily create a window from an `ExecutionContext`, reusing its sessions.
    /// Called when the user taps "View" on a dispatch toast.
    @discardableResult
    public func createWindowForContext(
        _ context: ExecutionContext,
        showImmediately: Bool = true
    ) -> UUID {
        let windowId = UUID()
        let windowState = ChatWindowState(windowId: windowId, executionContext: context)

        windows[windowId] = ChatWindowInfo(
            id: windowId,
            agentId: context.agentId,
            createdAt: Date()
        )

        let window = createNSWindowForBackgroundTask(windowId: windowId, windowState: windowState)
        nsWindows[windowId] = window
        windowStates[windowId] = windowState
        ensureTaskRegistrationObserver()
        ensureScreenParametersObserver()
        // A window opened for a run ("View" on a toast) also brings the
        // remembered tabs back: it is the window the user has now.
        restoreRememberedTabs(into: windowState)
        attachRegistryRuns(to: windowState)
        observeTabLayout(of: windowState)

        if showImmediately { showWindow(id: windowId) }

        print("[ChatWindowManager] Created window \(windowId) for context \(context.id)")
        return windowId
    }

    // MARK: - Agent mode

    /// Shows the other mode's chats in every open window. Call it once the
    /// mode has changed.
    func orchestratorModeChanged(from previous: OrchestratorMode) {
        persistTabLayoutNow(mode: previous)
        ChatSessionsManager.shared.refresh()
        // The conversation opens in the window the user is in.
        let states = windowStates.values.sorted { a, b in
            a.windowId == lastFocusedWindowId && b.windowId != lastFocusedWindowId
        }
        for state in states {
            let wasSetAside = state.isSetAside
            if !state.switchMode() { restoreRememberedTabs(into: state) }
            guard state.isSetAside != wasSetAside, let window = nsWindows[state.windowId] else { continue }
            if state.isSetAside { hideWindow(id: state.windowId) } else { window.orderBack(nil) }
        }
    }

    // MARK: - Remembered Tabs

    /// Coalesces the per-window change signals into one write per run-loop
    /// turn: `tabs` / `activeTabId` mutate several times inside a single
    /// tab operation.
    private var tabLayoutPersistScheduled = false

    private func observeTabLayout(of state: ChatWindowState) {
        state.onTabLayoutChanged = { [weak self] in
            self?.scheduleTabLayoutPersist()
        }
    }

    private func scheduleTabLayoutPersist() {
        guard !tabLayoutPersistScheduled else { return }
        tabLayoutPersistScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.tabLayoutPersistScheduled = false
            self.persistTabLayoutNow()
        }
    }

    /// Write every open window's tabs to `ChatTabLayoutStore`. Records of
    /// windows that are no longer open are left as they are: they are what
    /// the next window restores.
    func persistTabLayoutNow(mode: OrchestratorMode? = nil) {
        let store = ChatTabLayoutStore.of(mode ?? DefaultAgentConfigurationStore.load().orchestratorMode)
        // Collect snapshots on the main thread; windowStates is main-actor state.
        let snapshots: [UUID: ChatTabLayoutRecord] = windowStates.reduce(into: [:]) { result, pair in
            result[pair.key] = pair.value.tabLayoutSnapshot()
        }
        // Perform the UserDefaults read and write on a background queue to
        // avoid blocking the main thread with a synchronous IPC to cfprefsd.
        // ChatTabLayoutStore is @unchecked Sendable and UserDefaults is
        // documented as thread-safe, so this is safe.
        DispatchQueue.global(qos: .utility).async {
            var layout = store.load()
            for (id, record) in snapshots {
                layout.windows[id] = record
            }
            store.save(layout)
        }
    }

    /// Adopt the tabs of every window that is not open any more (the
    /// previous launch's windows, or one closed earlier in this run) into a
    /// freshly created window, then forget those records so nothing is
    /// restored twice.
    private func restoreRememberedTabs(into state: ChatWindowState) {
        let store = ChatTabLayoutStore.of(DefaultAgentConfigurationStore.load().orchestratorMode)
        let orphans = store.orphanRecords(openWindowIds: Set(windowStates.keys))
        guard !orphans.isEmpty else { return }
        // Remove claimed orphan records immediately so a second window opened
        // while metadata is loading off-main cannot adopt them twice.
        store.remove(windowIds: orphans.map(\.id))

        let allIds = orphans.flatMap { $0.record.tabs.compactMap(\.sessionId) }
        let needsDiskLookup = allIds.contains { ChatSessionsManager.shared.session(for: $0) == nil }
        if !needsDiskLookup || RuntimeEnvironment.isUnderTests {
            var restored = 0
            for orphan in orphans {
                restored += state.restoreTabs(from: orphan.record)
            }
            if restored > 0 {
                print("[ChatWindowManager] Restored \(restored) remembered tab(s) into window \(state.windowId)")
            }
            return
        }

        // Load missing session metadata off the main actor so window creation
        // never blocks on SyncConversationStore's write queue (APPLE-MACOS-40B).
        let windowId = state.windowId
        Task { @MainActor [weak self, weak state] in
            guard let self, let state, self.windowStates[windowId] === state else { return }
            let stubs = await state.transcriptStubsAsync(for: allIds)
            guard self.windowStates[windowId] === state else { return }
            var restored = 0
            for orphan in orphans {
                restored += state.restoreTabs(from: orphan.record, preloadedStubs: stubs)
            }
            if restored > 0 {
                print("[ChatWindowManager] Restored \(restored) remembered tab(s) into window \(windowId)")
            }
        }
    }

    // MARK: - Background Runs as Tabs

    /// The window new background tabs go to: the last focused one, else any.
    private func preferredWindowId() -> UUID? {
        if let lastId = lastFocusedWindowId, windowStates[lastId] != nil { return lastId }
        return windowStates.keys.first
    }

    /// A run was just registered: surface it as a tab of its agent in the
    /// frontmost window, without stealing focus. Runs the user detached by
    /// closing their tab or window (`.chat` source) are skipped — they were
    /// hidden deliberately, keep executing, and come back as tabs in the next
    /// window that opens or when reopened from history. No window is created
    /// for a headless launch.
    private func surfaceRegisteredTask(_ state: BackgroundTaskState) {
        guard state.source != .chat else { return }
        if findWindow(bySessionId: state.id) != nil { return }
        guard let targetId = preferredWindowId(), let target = windowStates[targetId] else { return }
        target.attachBackgroundTab(for: state)
    }

    /// Surface every registry run not shown in another window as tabs of a
    /// freshly created window: live runs attach their in-memory session,
    /// runs retained across relaunch become hibernated tabs.
    private func attachRegistryRuns(to state: ChatWindowState) {
        var uncachedRetained: [BackgroundTaskState] = []
        for task in BackgroundTaskManager.shared.tasksForTabs() {
            if let shownIn = findWindow(bySessionId: task.id), shownIn.id != state.windowId { continue }
            if task.chatSession != nil {
                state.attachBackgroundTab(for: task)
            } else if ChatSessionsManager.shared.session(for: task.id) != nil || RuntimeEnvironment.isUnderTests {
                state.attachRetainedTab(for: task)
            } else {
                uncachedRetained.append(task)
            }
        }
        guard !uncachedRetained.isEmpty else { return }
        let windowId = state.windowId
        Task { @MainActor [weak self, weak state] in
            guard let self, let state, self.windowStates[windowId] === state else { return }
            let stubs = await state.transcriptStubsAsync(for: uncachedRetained.map(\.id))
            guard self.windowStates[windowId] === state else { return }
            for task in uncachedRetained {
                if let shownIn = self.findWindow(bySessionId: task.id), shownIn.id != windowId { continue }
                guard let stub = stubs[task.id] else { continue }
                state.attachRetainedTab(for: task, preloadedStub: stub)
            }
        }
    }

    /// Bring a registry run on screen as a tab of its agent: focus the tab
    /// that already shows it (in whichever window), else attach it to the
    /// frontmost window and select it, else open a window for it. Mirrors
    /// have no chat of their own and are ignored.
    /// Open a persisted session (e.g. a finished delegated worker chat from
    /// Settings → Orchestrator → Delegations) as a tab: focuses the tab that
    /// already shows it, else opens it in the preferred window, creating a
    /// window only when none is open.
    public func openHistorySession(_ session: ChatSessionData) {
        if let shownIn = findWindow(bySessionId: session.id), let host = windowStates[shownIn.id] {
            host.focusTab(forSessionId: session.id)
            showWindow(id: shownIn.id)
            return
        }
        if let targetId = preferredWindowId(), let target = windowStates[targetId] {
            target.openSessionInNewTab(session)
            showWindow(id: targetId)
            return
        }
        let windowId = createWindow(agentId: session.agentId, showImmediately: true)
        windowStates[windowId]?.openSessionInNewTab(session)
    }

    public func revealTask(_ taskId: UUID) {
        guard let state = BackgroundTaskManager.shared.taskState(for: taskId) else { return }
        if let shownIn = findWindow(bySessionId: state.id), let host = windowStates[shownIn.id] {
            host.focusTab(forSessionId: state.id)
            showWindow(id: shownIn.id)
            return
        }
        guard let context = BackgroundTaskManager.shared.executionContextForReveal(taskId) else { return }
        if let targetId = preferredWindowId(), let target = windowStates[targetId] {
            target.attachBackgroundTab(for: state)
            target.focusTab(forSessionId: state.id)
            showWindow(id: targetId)
            return
        }
        let windowId = createWindowForContext(context, showImmediately: true)
        BackgroundTaskManager.shared.bindWindow(windowId, toTask: taskId)
    }

    /// Create an NSWindow for viewing a background task (reuses existing window state)
    private func createNSWindowForBackgroundTask(
        windowId: UUID,
        windowState: ChatWindowState
    ) -> NSWindow {
        let hostingController = makeHostingController(for: windowState)

        let panel = createChatPanel(windowId: windowId, windowState: windowState)
        applyWindowFramePersistence(panel: panel)
        fitToScreen(panel, windowState: windowState, repositions: true)
        attach(hostingController, to: panel)

        return panel
    }

    // MARK: - Private Helpers

    private func createNSWindow(
        windowId: UUID,
        agentId: UUID,
        sessionData: ChatSessionData?,
        initialFrame: NSRect? = nil
    ) -> NSWindow {
        // Create per-window state container (isolates from shared singletons)
        let windowState = ChatWindowState(
            windowId: windowId,
            agentId: agentId,
            sessionData: sessionData
        )
        windowStates[windowId] = windowState

        let hostingController = makeHostingController(for: windowState)

        // Final frame first: the root's first layout must already see the
        // size the window opens at (see `attach`).
        let panel = createChatPanel(windowId: windowId, windowState: windowState)
        applyWindowFramePersistence(panel: panel, initialFrame: initialFrame)
        fitToScreen(panel, windowState: windowState, repositions: true)
        attach(hostingController, to: panel)

        return panel
    }

    /// Default size for a brand-new chat window (before any frame autosave
    /// exists): the whole visible area of the target screen, i.e. everything
    /// but the menu bar and Dock. The chat is the app's main surface, so it
    /// opens full-size and the user shrinks it if they want; their choice is
    /// then remembered by frame autosave. `WindowConfiguration.chat` is only
    /// the fallback when no screen is known.
    static func defaultWindowSize(fitting screen: NSScreen?) -> NSSize {
        guard let vf = screen?.visibleFrame else { return WindowConfiguration.chat.defaultSize }
        return vf.size
    }

    /// The chat root in a controller that never sizes the window. With
    /// `sizingOptions = [.minSize]` SwiftUI republished the window's content
    /// size extrema on every constraint pass, and a column animating during
    /// the first layout raised AppKit's "more Update Constraints passes than
    /// views" exception (see `AppKitOwnedWindowHostingController`). The
    /// floor reaches `contentMinSize` through `preferredMinimumSize` instead,
    /// from the same `minimumContentSize` the root applies as
    /// `.frame(minWidth:minHeight:)`.
    private func makeHostingController(for windowState: ChatWindowState) -> NSViewController {
        let controller = AppKitOwnedWindowHostingController(
            rootView: ChatWindowRootView(windowState: windowState),
            minimumContentSize: windowState.minimumContentSize)
        floorSubscriptions[windowState.windowId] = windowState.$minimumContentSize
            .sink { [weak controller] size in controller?.minimumContentSize = size }
        return controller
    }

    /// Forwards each window's clamped floor to its hosting controller.
    private var floorSubscriptions: [UUID: AnyCancellable] = [:]

    /// Install the SwiftUI root. AppKit owns chat window size via the
    /// default size and frame autosave.
    ///
    /// The hosting view must already have the window's content size when it
    /// is installed. A zero-sized view collapses the window to its content
    /// for one pass, so SwiftUI lays the shell out at its minimum (the
    /// compact breakpoint) and then animates every column out to the real
    /// size as the window opens.
    private func attach(_ hostingController: NSViewController, to panel: ChatPanel) {
        let contentSize = panel.contentRect(forFrameRect: panel.frame).size
        hostingController.view.frame = NSRect(origin: .zero, size: contentSize)
        panel.contentViewController = hostingController
        panel.setContentSize(contentSize)
    }

    /// Shared logic for creating the basic ChatPanel with its toolbar and delegate.
    private func createChatPanel(windowId: UUID, windowState: ChatWindowState) -> ChatPanel {
        // Calculate centered position on active screen, with offset for multiple windows
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let defaultSize = Self.defaultWindowSize(fitting: screen)

        // Cascade offset based on number of existing windows (25pt per window)
        // Use count - 1 so the first window starts at the base position
        let cascadeOffset = CGFloat(max(0, windows.count - 1)) * 25.0

        let initialRect: NSRect
        if let s = screen {
            let vf = s.visibleFrame
            let baseOrigin = NSPoint(
                x: vf.midX - defaultSize.width / 2,
                y: vf.midY - defaultSize.height / 2
            )
            var origin = NSPoint(
                x: baseOrigin.x + cascadeOffset,
                y: baseOrigin.y - cascadeOffset
            )
            if origin.x + defaultSize.width > vf.maxX {
                origin.x = vf.minX + 50
            }
            if origin.y < vf.minY {
                origin.y = vf.maxY - defaultSize.height - 50
            }
            initialRect = NSRect(origin: origin, size: defaultSize)
        } else {
            initialRect = NSRect(origin: .zero, size: defaultSize)
        }

        let panel = ChatPanel(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        Self.applyOpaqueChrome(to: panel)
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.worksWhenModal = true
        panel.isReleasedWhenClosed = false
        // No AppKit snapshot restoration. Frame autosave (below, via
        // `applyWindowFramePersistence`) handles position persistence.
        panel.isRestorable = false
        panel.collectionBehavior = [.fullScreenPrimary, .managed]

        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        // No hairline under the toolbar in full screen, where the transparent
        // titlebar look otherwise breaks down.
        panel.titlebarSeparatorStyle = .none
        panel.isMovableByWindowBackground = false
        panel.acceptsMouseMovedEvents = true

        let toolbar = NSToolbar(identifier: "ChatToolbar")
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        // No centered item: the tab strip is leading-aligned and its track
        // fills the free width; the single flexible space pushes the
        // action/pin items to the trailing edge.

        let toolbarDelegate = ChatToolbarDelegate(windowState: windowState)
        toolbar.delegate = toolbarDelegate
        panel.chatToolbarDelegate = toolbarDelegate
        panel.chatWindowState = windowState
        // The shared SwiftUI header owns the exact 44pt Figma geometry.
        // Retain native window controls, but avoid NSToolbar's extra vertical inset.
        panel.toolbar = nil
        panel.alignTrafficLightsWithHeader()

        // Set up delegate for lifecycle events
        let delegate = ChatWindowDelegate(windowId: windowId, manager: self)
        windowDelegates[windowId] = delegate
        panel.delegate = delegate

        // The root view's floor must already fit the target screen when the
        // hosting controller attaches: its first layout pass mirrors that
        // floor into `contentMinSize`, and a too-tall floor at that point
        // would grow the window past the screen after `fitToScreen` ran.
        pushMinimumContentSize(for: panel, on: screen, windowState: windowState)

        return panel
    }

    /// Common method for window frame persistence and cascading.
    private func applyWindowFramePersistence(panel: NSPanel, initialFrame: NSRect? = nil) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let cascadeOffset = CGFloat(max(0, windows.count - 1)) * 25.0

        if let initialFrame {
            panel.setFrame(initialFrame, display: false)
        } else {
            // Try to load saved frame for ALL windows to get the user's preferred size
            _ = panel.setFrameUsingName(WindowFrameAutosaveKey.chat.rawValue)
        }

        if windows.count > 1 {
            // Recalculate origin for subsequent windows in case the size changed from default
            let currentSize = panel.frame.size
            if let s = screen {
                let vf = s.visibleFrame
                let baseOrigin = NSPoint(
                    x: vf.midX - currentSize.width / 2,
                    y: vf.midY - currentSize.height / 2
                )
                var origin = NSPoint(
                    x: baseOrigin.x + cascadeOffset,
                    y: baseOrigin.y - cascadeOffset
                )
                if origin.x + currentSize.width > vf.maxX {
                    origin.x = vf.minX + 50
                }
                if origin.y < vf.minY {
                    origin.y = vf.maxY - currentSize.height - 50
                }
                panel.setFrameOrigin(origin)
            }
        }

        // Only the first window will save its changes back to the slot
        if windows.count == 1 {
            panel.setFrameAutosaveName(WindowFrameAutosaveKey.chat.rawValue)
        }
    }

    // Called by delegate when window becomes key
    fileprivate func windowDidBecomeKey(id: UUID) {
        lastFocusedWindowId = id
        WindowShortcutAvailability.shared.focus(windowStates[id])
        // Refresh the residency-backed dot. Focus never loads a model or
        // cancels its idle deadline; the next Send loads on demand.
        windowStates[id]?.session.notifySessionBecameActive()
        // Distinguishes "user was in a chat window" from a management tab when
        // localizing a layout-engine app hang (no first-party frame in stack).
        CrashReportingService.recordBreadcrumb(category: "navigation", message: "chat.window focused")
        print("[ChatWindowManager] Window \(id) became key")
    }

    // Called by delegate to determine if window should close (for Cmd+W, etc.)
    // Always true: closing a window only detaches the view — a mid-run
    // session is handed to the BackgroundTaskManager registry below.
    fileprivate func windowShouldClose(id: UUID) -> Bool {
        return true
    }

    // Called by delegate when window will close
    fileprivate func windowWillClose(id: UUID) {
        print("[ChatWindowManager] Window \(id) will close")
        if let session = windowStates[id]?.session {
            OnboardingFirstRun.shared.windowClosing(session)
        }
        if windowStates[id]?.mainSurface == .home { HomeLastVisitStore.record() }

        // Snapshot the tabs while they are all still here: the teardown
        // below drops the inactive ones, and this record is what the next
        // window (or the next launch) brings back.
        persistTabLayoutNow()
        windowStates[id]?.onTabLayoutChanged = nil

        // A window closing over a live run automatically detaches the
        // session into the registry (execution continues; the run comes back
        // as a tab of its agent in the next window that opens, and its
        // agent's sidebar row keeps reporting progress meanwhile). No-op when
        // idle or when the session is already registry-owned.
        BackgroundTaskManager.shared.detachChatWindow(windowId: id)

        let isDetachedToBackground = BackgroundTaskManager.shared.isWindowDetachedToBackground(windowId: id)

        // Only invoke save callback and cleanup if NOT detached to background
        // (background task needs the session to keep running)
        if !isDetachedToBackground {
            if let callback = sessionCallbacks[id] {
                callback()
            }
            windowStates[id]?.cleanup()
        } else if let state = windowStates[id] {
            // The ACTIVE session's run survives the window in the registry,
            // but inactive tabs are not covered by that detach — save/stop
            // (or hand off) each of them before the state is dropped.
            state.teardownInactiveTabSessions()
            // The run survives the window: break only the view links so the
            // detached session can't push alerts or sidebar refreshes into a
            // dead window state. Execution is untouched.
            if state.session.windowState === state {
                state.session.windowState = nil
            }
            state.session.onSessionChanged = nil
        }

        // Clean up all local references. BackgroundTaskState independently retains
        // the ChatSession/ExecutionContext it needs, so removing it here is always safe.
        sessionCallbacks.removeValue(forKey: id)
        windowDelegates.removeValue(forKey: id)
        windowStates.removeValue(forKey: id)
        syncProtectedDiskCacheChains()

        let closedSessionId = windows[id]?.sessionId
        let closedAgentId = windows[id]?.agentId
        let noOpenWindowsRemaining = windowStates.isEmpty
        Task {
            if noOpenWindowsRemaining {
                await PIIModelDownloadGate.shared.unregisterPresenter()
            }
            if let sid = closedSessionId {
                PluginHostContext.invalidateSessionToolCache(sessionId: sid.uuidString)
            }
            if let aid = closedAgentId {
                // Drop any 10-second-TTL memory context snapshot so a freshly
                // opened window for the same agent rebuilds from current state.
                // Without this, a user who edits memory in window B and closes
                // window A could briefly see the stale A-era assembly on the
                // next compose pass.
                await MemoryContextAssembler.shared.invalidateCache(agentId: aid.uuidString)
            }
            // Residency on window close (note: hotkey HIDE is not close — a
            // hidden window keeps its model warm for the quick-toggle flow):
            // - .immediately: unload anything no remaining window references.
            // - .automatic / .afterSeconds: evict chat-sourced models
            //   immediately (zero grace) instead of waiting, so a closed chat
            //   doesn't pin gigabytes of unified memory. Models last used by
            //   the HTTP API keep their full residency; the fire-time guard
            //   re-checks lease count and open windows, so an in-flight
            //   generation or an instant reopen keeps the model warm.
            // - .never: explicit user opt-in to permanent residency.
            let idlePolicy =
                ServerConfigurationStore.load()?.modelIdleResidencyPolicy
                ?? ServerConfiguration.default.modelIdleResidencyPolicy
            switch idlePolicy {
            case .immediately:
                let active = self.activeLocalModelNames()
                await ModelRuntime.shared.unloadModelsNotIn(active, cause: .windowClosed)
            case .automatic, .afterSeconds:
                let active = self.activeLocalModelNames()
                await ModelRuntime.shared.accelerateIdleUnloadAfterChatClose(
                    keeping: active,
                    isModelStillWanted: { name in
                        await MainActor.run {
                            ChatWindowManager.shared.activeLocalModelNames().contains(name)
                        }
                    }
                )
            case .never:
                break
            }
        }

        // Sever NSWindow -> NSHostingController link so the SwiftUI view tree
        // and its @State storage are released even if the panel lingers briefly.
        nsWindows[id]?.contentViewController = nil
        floorSubscriptions.removeValue(forKey: id)
        nsWindows.removeValue(forKey: id)
        windows.removeValue(forKey: id)

        // Update last focused if this was the focused window
        if lastFocusedWindowId == id {
            let next = WindowFocusHistory.shared.mostRecentFirst(Array(nsWindows.values)).first
            lastFocusedWindowId = next.flatMap { window in nsWindows.first { $0.value === window }?.key }
        }

        // Post notification for VAD resume
        NotificationCenter.default.post(name: .chatViewClosed, object: id)

        // Now that no view shows the task, drop the window→task binding; the
        // still-running work stays in the registry and is re-surfaced as a
        // tab by the next window that opens.
        BackgroundTaskManager.shared.unbindWindow(id)

        let msg = isDetachedToBackground ? " (detached to background)" : ""
        print("[ChatWindowManager] Window \(id) cleanup complete\(msg), remaining: \(windows.count)")
    }
}

// MARK: - Window Root View

/// Hosting-root wrapper that rebuilds `ChatView` whenever the window's
/// `session` is swapped out (chat switch while a run keeps executing in the
/// registry, or re-attaching a live background session). `ChatView` binds
/// `@ObservedObject` to the session captured at struct construction, so it
/// must be reconstructed — and `.id` keyed on session identity resets its
/// per-conversation `@State` (scroll position, editing, find matches) the
/// same way a fresh window would.
private struct ChatWindowRootView: View {
    @ObservedObject var windowState: ChatWindowState

    var body: some View {
        ChatView(windowState: windowState)
            .id(ObjectIdentifier(windowState.session))
            // AppKit-backed views would take clicks meant for the palette.
            .allowsHitTesting(!windowState.isCommandPalettePresented)
            .overlay(alignment: .top) {
                ChatFullScreenHeaderView(windowState: windowState)
                    .allowsHitTesting(!windowState.isCommandPalettePresented)
            }
            .overlay {
                CommandPaletteHost(windowState: windowState)
            }
            .clipShape(RoundedRectangle(
                cornerRadius: windowState.isFullScreen ? 0 : 16, style: .continuous))
            .ignoresSafeArea()
            .environment(\.theme, windowState.theme)
    }
}

/// Themed replacement for the NSToolbar while in native full screen, where
/// AppKit's toolbar backdrop can't be themed. Mirrors the toolbar layout:
/// sidebar toggle leading, tab strip centered, the File Changes / History /
/// Pin row trailing.
private struct ChatFullScreenHeaderView: View {
    @Environment(\.theme) private var theme
    @ObservedObject var windowState: ChatWindowState
    @State private var headerWidth: CGFloat = 0

    var body: some View {
        HStack(spacing: theme.space.s0) {
            if !windowState.isFullScreen {
                // 58pt native traffic-light group plus 16pt separation.
                Color.clear.frame(width: 74, height: windowState.theme.assignedMetric("component.button.size.small.height", fallback: 28))
                    .allowsHitTesting(false)
            }
            ChatToolbarSidebarView(windowState: windowState)
                .layoutPriority(1)
            if windowState.showsTabStrip {
                ChatTabStripView(
                    windowState: windowState,
                    leadingChromeWidth: ChatShellLayout.toolbarLeadingChromeWidth,
                    trailingChromeWidth: ChatShellLayout.toolbarTrailingChromeWidth,
                    headerWidth: headerWidth
                )
                .frame(maxWidth: .infinity)
            } else {
                Spacer(minLength: windowState.theme.assignedMetric("component.library.43.gap", fallback: windowState.theme.space.s8))
            }
            ChatToolbarTrailingView(windowState: windowState)
                .layoutPriority(1)
        }
        .padding(windowState.theme.assignedMetric("component.library.43.padding", fallback: windowState.theme.space.s8))
        .frame(height: ChatView.headerHeight(windowState.theme))
        .background(Color.clear)
        .coordinateSpace(.named(ChatTabStripView.headerSpace))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { headerWidth = $0 }
    }
}

// MARK: - Chat Panel

/// Custom panel that keeps native traffic lights and hosts a unified toolbar.
extension ChatWindowManager {
    /// Opaque on purpose (#3620). A transparent window makes WindowServer
    /// re-blend the whole window against the desktop on every frame that
    /// anything in it changes; the text cursor's fade alone kept it near 50%
    /// GPU on an idle window. Behind-window blending still shows the blurred
    /// desktop from an opaque window, so `WindowMaterialView` keeps its
    /// frosted look and repaints this background in the theme's color.
    static func applyOpaqueChrome(to window: NSWindow) {
        window.isOpaque = true
        window.backgroundColor = .windowBackgroundColor
    }
}

final class ChatPanel: NSPanel {
    /// Keep toolbar delegate alive (NSToolbar's delegate is weak).
    fileprivate var chatToolbarDelegate: ChatToolbarDelegate?
    /// The window's state container, for browser-style tab shortcuts
    /// (⌘T / ⌘W / ⇧⌘[ / ⇧⌘]).
    weak var chatWindowState: ChatWindowState?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// The view routes Escape. An unhandled cancel (including one passed
    /// through to an input method) must never invoke NSPanel's implicit close.
    override func cancelOperation(_ sender: Any?) {}

    // MARK: Window controls

    private var trafficLightObservers: [NSObjectProtocol] = []

    /// The SwiftUI header (`ChatFullScreenHeaderView`) centers its buttons
    /// in a strip `ChatView.headerHeight` tall, while AppKit places the
    /// window controls for a plain titlebar, higher up. Re-centering them
    /// on the strip keeps the three controls and the header buttons on one
    /// line. AppKit lays the titlebar out again on resize, key changes,
    /// screen changes and full-screen exit, so each of those re-applies it.
    func alignTrafficLightsWithHeader() {
        if trafficLightObservers.isEmpty {
            let names: [Notification.Name] = [
                NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                NSWindow.didChangeScreenNotification, NSWindow.didExitFullScreenNotification,
            ]
            trafficLightObservers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: self, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.layoutTrafficLights() }
                }
            }
            trafficLightObservers.append(
                NotificationCenter.default.addObserver(
                    forName: NSWindow.willCloseNotification, object: self, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.trafficLightObservers.forEach(NotificationCenter.default.removeObserver)
                        self.trafficLightObservers = []
                    }
                })
        }
        layoutTrafficLights()
    }

    private func layoutTrafficLights() {
        guard !styleMask.contains(.fullScreen), let theme = chatWindowState?.theme,
            let close = standardWindowButton(.closeButton),
            let titlebar = close.superview, let container = titlebar.superview
        else { return }
        let height = ChatView.headerHeight(theme)
        // The controls' container must be as tall as the strip, or the
        // re-centered buttons would hang below it.
        if abs(container.frame.height - height) > 0.5 {
            var frame = container.frame
            frame.size.height = height
            frame.origin.y = (container.superview?.bounds.height ?? self.frame.height) - height
            container.frame = frame
        }
        if titlebar.frame != container.bounds { titlebar.frame = container.bounds }
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = standardWindowButton(type), let parent = button.superview else { continue }
            let top = ((height - button.frame.height) / 2).rounded()
            let y = parent.isFlipped ? top : parent.bounds.height - top - button.frame.height
            if abs(button.frame.origin.y - y) > 0.5 {
                button.setFrameOrigin(NSPoint(x: button.frame.origin.x, y: y))
            }
        }
    }

    /// ⌘W (the Close menu item) closes the active TAB, like a browser: the
    /// last conversation tab is replaced by a blank chat so the
    /// window stays up (Osaurus is a menu-bar app, so closing its only
    /// window reads as quitting). Only a lone blank tab closes the window.
    /// With the command palette open, ⌘W closes the palette.
    override func performClose(_ sender: Any?) {
        if let state = chatWindowState, state.isCommandPalettePresented {
            state.dismissCommandPalette()
            return
        }
        if let state = chatWindowState, state.closeActiveTabIfPossible() {
            return
        }
        super.performClose(sender)
    }

    /// The keys the menu bar cannot own (every other shortcut is a menu
    /// item, see `AppShortcut`). AppKit asks the key window before the menu
    /// bar, so returning true here keeps the menu item from firing.
    ///
    /// Before the views: ⌘N is New Workflow in the Workflows library, and
    /// ⌃⇥ / ⌃⇧⇥ cycle tabs (⌃⇧⇥ arrives as a back-tab, which the menu's ⇥
    /// item never matches). After the views, so a view's own shortcut still
    /// wins: ⌘1…⌘9 pick a tab, and the hidden aliases ⌘B (sidebar) and
    /// ⇧⌘] / ⇧⌘[ (tabs).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // While an IME composition is active, unmodified Esc belongs to the
        // input method (e.g. reverting a kanji conversion), not to a
        // `.keyboardShortcut(.cancelAction)` button in the window (#3689).
        if event.type == .keyDown,
            event.keyCode == 53,
            event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
            hasActiveIMEComposition
        {
            return false
        }
        guard let state = chatWindowState else { return super.performKeyEquivalent(with: event) }
        if state.isCommandPalettePresented, event.window === self,
            CommandPaletteController.route(event, in: self, state: state)
        {
            return true
        }
        if handleShortcutBeforeViews(event, state: state) { return true }
        if super.performKeyEquivalent(with: event) { return true }
        return handleShortcutAfterViews(event, state: state)
    }

    /// Plain keys (arrows, Return, Escape) reach the open command palette
    /// ahead of the views behind it.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, let state = chatWindowState, state.isCommandPalettePresented,
            CommandPaletteController.route(event, in: self, state: state)
        {
            return
        }
        super.sendEvent(event)
    }

    private func handleShortcutBeforeViews(_ event: NSEvent, state: ChatWindowState) -> Bool {
        let inWorkflowsLibrary = state.mainSurface == .workflows && state.showsWorkflowLibrary
        switch AppShortcut.matching(event, among: [.commandPalette, .newWorkflow, .showNextTab, .showPreviousTab]) {
        case .commandPalette?:
            // Ahead of the views, so a text view never takes ⌘K for itself.
            guard attachedSheet == nil else { return false }
            if !event.isARepeat { state.toggleCommandPalette() }
            return true
        case .newWorkflow? where inWorkflowsLibrary:
            withAnimation(state.theme.motion.quick) { state.showNewWorkflow() }
            return true
        case .showNextTab? where AppShortcut.showNextTab.keys.matches(event):
            state.selectAdjacentTab(offset: 1)
            return true
        case .showPreviousTab? where AppShortcut.showPreviousTab.keys.matches(event):
            state.selectAdjacentTab(offset: -1)
            return true
        default:
            return false
        }
    }

    private func handleShortcutAfterViews(_ event: NSEvent, state: ChatWindowState) -> Bool {
        if let index = AppShortcut.tabIndex(for: event, tabCount: state.stripTabs.count) {
            state.selectTab(atStripIndex: index)
            return true
        }
        switch AppShortcut.matchingAlias(event, among: [.toggleSidebar, .showNextTab, .showPreviousTab]) {
        case .toggleSidebar?:
            ChatWindowManager.shared.toggleSidebarInFocusedWindow()
            return true
        case .showNextTab?:
            state.selectAdjacentTab(offset: 1)
            return true
        case .showPreviousTab?:
            state.selectAdjacentTab(offset: -1)
            return true
        default:
            return false
        }
    }
}

// MARK: - Chat Toolbar

/// Toolbar delegate that places each control in its own `NSToolbarItem`
/// so macOS applies native per-item styling (pill backgrounds, spacing).
@MainActor
private final class ChatToolbarDelegate: NSObject, NSToolbarDelegate {
    fileprivate static let sidebarItem = NSToolbarItem.Identifier("ChatToolbar.sidebar")
    /// The centered slot. Hosted the agent pill until the pill moved into
    /// the sidebar's Chats tab; now hosts the chat tab strip. (The old
    /// "ChatToolbar.agent" identifier falls through to `default: nil` if
    /// AppKit ever replays it from stale persisted state.)
    fileprivate static let tabsItem = NSToolbarItem.Identifier("ChatToolbar.tabs")
    /// The trailing item: File Changes, History and Pin as one row of
    /// identically sized buttons. Named `pin` for backward identity
    /// continuity. (The retired "ChatToolbar.action" identifier, which
    /// once held the File Changes chip in its own item, falls through to
    /// `default: nil` if AppKit replays it from persisted state.)
    fileprivate static let pinItem = NSToolbarItem.Identifier("ChatToolbar.pin")

    /// Layout: sidebar on the leading edge, the tab strip filling the middle,
    /// the trailing button row on the right. The strip item is flexible (see
    /// `makeTabStripItem`), so it doubles as the space that pushes the
    /// trailing item to the right edge.
    /// Any stale identifiers AppKit may have persisted in user defaults
    /// fall through to `default: nil` in `itemForItemIdentifier`, which
    /// renders them as no-ops rather than crashing.
    // The trailing slot is a SINGLE item. Every button that can hide (File
    // Changes before the chat touches a file, all of them on the project
    // page) lives inside it: a hidden item of its own would still reserve
    // AppKit's inter-item spacing and leave a dead gap at the right edge,
    // and the buttons would not share one spacing rule.
    private static let itemIdentifiers: [NSToolbarItem.Identifier] = [
        sidebarItem, .flexibleSpace, pinItem,
    ]

    private weak var windowState: ChatWindowState?
    private var inspectionSizing: AnyCancellable?

    init(windowState: ChatWindowState) {
        self.windowState = windowState
        super.init()
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.itemIdentifiers
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.itemIdentifiers
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let windowState else { return nil }

        switch itemIdentifier {
        case Self.sidebarItem:
            return makeHostingItem(
                identifier: itemIdentifier,
                rootView:
                    ChatToolbarSidebarView(windowState: windowState)
            )

        case Self.tabsItem:
            return makeTabStripItem(
                identifier: itemIdentifier,
                rootView: ChatTabStripView(windowState: windowState)
            )

        case Self.pinItem:
            return makeHostingItem(
                identifier: itemIdentifier,
                rootView:
                    ChatToolbarTrailingView(windowState: windowState)
            )

        default:
            return nil
        }
    }

    private func makeHostingItem<Content: View>(
        identifier: NSToolbarItem.Identifier,
        rootView: Content
    ) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        let hostingView = NSHostingView(rootView: rootView)
        // Track the SwiftUI content's intrinsic size continuously — the tab
        // strip (and the project back-pill) change width at runtime, and a
        // frame fixed at creation makes those transitions clip/jump.
        if #available(macOS 13.0, *) {
            hostingView.sizingOptions = [.intrinsicContentSize]
        }
        hostingView.frame = NSRect(origin: .zero, size: hostingView.fittingSize)
        item.view = hostingView
        if #available(macOS 13.0, *) {
            item.isBordered = false
        }
        return item
    }

    /// The tab strip's item takes whatever width the toolbar has left, like
    /// a flexible space. AppKit sizes it in the same layout pass as the window
    /// resize, so the strip never waits on a measurement of its own: sizing it
    /// from its content made the whole toolbar squeeze, jump and draw tabs
    /// over the sidebar on a fast resize.
    private func makeTabStripItem<Content: View>(
        identifier: NSToolbarItem.Identifier,
        rootView: Content
    ) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.sizingOptions = []
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        // A min/max RANGE is what makes a toolbar item flexible: AppKit
        // stretches it into the free space. Do not pin a large preferred
        // width instead: the toolbar measures the item's fitting size, reads
        // that width as the space it needs, and hides the item as too wide.
        let minimum = hostingView.widthAnchor.constraint(greaterThanOrEqualToConstant: ChatTabStripView.minimumItemWidth)
        let height = hostingView.heightAnchor.constraint(equalToConstant: ChatTabStripView.stripHeight)
        NSLayoutConstraint.activate([minimum, hostingView.widthAnchor.constraint(lessThanOrEqualToConstant: 10_000), height])
        inspectionSizing = windowState?.$theme.sink { theme in
            minimum.constant = ChatTabStripView.inspectionMinimumItemWidth(theme)
            height.constant = ChatTabStripView.inspectionStripHeight(theme)
        }
        hostingView.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)
        hostingView.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        item.view = hostingView
        item.isBordered = false
        // Fold the action and pin into the overflow menu before the tabs.
        item.visibilityPriority = .high
        return item
    }
}

// MARK: - Toolbar Item Views

/// Sidebar toggle button, then the window's one back button: out of the
/// page pushed on screen, else to the surface a link came from, else out
/// of a New Agent chat to the chat before it.
private struct ChatToolbarSidebarView: View {
    @ObservedObject var windowState: ChatWindowState

    var body: some View {
        HStack(spacing: windowState.theme.space.s8) {
            sidebarControl
            if let page = windowState.pageBack {
                PageBackButton(windowState: windowState, back: page)
            } else if windowState.mainSurface != .workflows, let back = windowState.surfaceBack {
                SurfaceBackButton(windowState: windowState, back: back)
            } else if windowState.isOnAgentCreation {
                SettingsBackButton(title: L("Chat"), verbatim: true) { windowState.leaveAgentCreation() }
            }
        }
        .environment(\.theme, windowState.theme)
    }

    @ViewBuilder
    private var sidebarControl: some View {
        if windowState.isOnAgentCreation {
            AgentCreationSidebarToggle(windowState: windowState, session: windowState.session)
                .environment(\.theme, windowState.theme)
        } else if windowState.mainSurface == .chat {
            ChatSidebarToggle(windowState: windowState)
                .environment(\.theme, windowState.theme)
        } else if windowState.mainSurface == .workflows {
            WorkflowsTitleBarControls(windowState: windowState)
                .environment(\.theme, windowState.theme)
        } else if windowState.mainSurface == .home {
            SpacesTitleBarSidebarControl(windowState: windowState)
                .environment(\.theme, windowState.theme)
        } else if windowState.mainSurface == .settings {
            HeaderActionButton(
                icon: "sidebar.left",
                help: windowState.isSettingsSidebarCollapsed ? "Expand Sidebar" : "Collapse Sidebar"
            ) {
                withAnimation(windowState.theme.motion.springAnimation) {
                    windowState.isSettingsSidebarCollapsed.toggle()
                }
            }
            .environment(\.theme, windowState.theme)
        }
    }
}

/// The chat sidebar's toggle.
private struct ChatSidebarToggle: View {
    @ObservedObject var windowState: ChatWindowState

    var body: some View {
        HeaderActionButton(
            icon: "sidebar.left",
            help: windowState.isSidebarVisible ? "Hide sidebar" : "Show sidebar"
        ) {
            withAnimation(windowState.theme.motion.quick) {
                windowState.toggleSidebar()
            }
        }
    }
}

/// A New Agent chat keeps the sidebar's toggle only while its intro shows:
/// the agent card takes the sidebar's place after. Follows the chat and
/// its draft, which the title bar doesn't otherwise observe.
private struct AgentCreationSidebarToggle: View {
    @ObservedObject var windowState: ChatWindowState
    @ObservedObject var session: ChatSession
    @ObservedObject private var drafts = AgentDraftStore.shared

    var body: some View {
        if !windowState.agentCreationHidesSidebar {
            ChatSidebarToggle(windowState: windowState)
        }
    }
}

/// Back to the surface a link came from, named for the page it returns to.
private struct SurfaceBackButton: View {
    @ObservedObject var windowState: ChatWindowState
    let back: ChatWindowState.SurfaceReturn

    var body: some View {
        SettingsBackButton(title: back.title, verbatim: true) {
            _ = windowState.returnToPreviousSurface()
        }
    }
}

/// Out of a page pushed inside its surface (a Settings child or drill-in,
/// an Insights record, a Help thread), named for the page under it.
private struct PageBackButton: View {
    @ObservedObject var windowState: ChatWindowState
    let back: SettingsTitleBarBack

    var body: some View {
        SettingsBackButton(title: back.destination.title, verbatim: back.destination.verbatim) {
            withAnimation(windowState.theme.motion.quick) { back.destination.action() }
        }
    }
}

/// The Spaces sidebar's toggle.
private struct SpacesTitleBarSidebarControl: View {
    @ObservedObject var windowState: ChatWindowState

    var body: some View {
        HeaderActionButton(
            icon: "sidebar.left",
            help: windowState.isSpacesSidebarVisible ? "Hide sidebar" : "Show sidebar"
        ) {
            withAnimation(windowState.theme.motion.quick) { windowState.toggleSidebar() }
        }
    }
}

/// The Workflows sidebar's toggle while the library has one, then the
/// back button.
private struct WorkflowsTitleBarControls: View {
    @ObservedObject var windowState: ChatWindowState
    @ObservedObject private var installed = InstalledWorkflowStore.shared
    @ObservedObject private var drafts = WorkflowDraftStore.shared
    @ObservedObject private var hostedLinks = HostedWorkflowLinkStore.shared
    @ObservedObject private var workspaces = WorkspacesService.shared

    var body: some View {
        let hasSidebar = windowState.showsWorkflowLibrary
            && !WorkflowsView.isFirstRun(
                installed: installed, drafts: drafts, hostedLinks: hostedLinks, workspaces: workspaces)
        HStack(spacing: windowState.theme.space.s8) {
            if hasSidebar {
                HeaderActionButton(
                    icon: "sidebar.left",
                    help: windowState.isWorkflowsSidebarVisible ? "Hide sidebar" : "Show sidebar"
                ) {
                    withAnimation(windowState.theme.motion.quick) { windowState.toggleSidebar() }
                }
            }
            if windowState.pageBack == nil {
                WorkflowsTitleBarBackButton(
                    windowState: windowState,
                    sidebarShown: hasSidebar && windowState.isWorkflowsSidebarVisible)
            }
        }
    }
}

/// The one back button of every Workflows screen but the home: from the
/// editor to the page under it, or from a pushed page to the one before.
/// While the page a link opened is on screen, back returns to the link.
/// With the sidebar showing, a page picked there has nothing to go back
/// to: the sidebar is the way home. A page opened any other way (New
/// Workflow, a Home tile, an Activity row) always has a way back.
private struct WorkflowsTitleBarBackButton: View {
    @ObservedObject var windowState: ChatWindowState
    var sidebarShown = false

    var body: some View {
        let path = windowState.workflowsPath
        if let back = windowState.surfaceBack {
            SurfaceBackButton(windowState: windowState, back: back)
        } else if !windowState.showsWorkflowLibrary {
            SettingsBackButton(title: WorkflowsView.backTitle(to: path.last), verbatim: true) {
                windowState.goBack()
            }
        } else if path.count > (sidebarShown && windowState.workflowsRootPickedInSidebar ? 1 : 0) {
            let target = path.dropLast().last
            SettingsBackButton(title: target == nil && sidebarShown ? L("Home") : WorkflowsView.backTitle(to: target), verbatim: true) {
                withAnimation(windowState.theme.motion.quick) { _ = windowState.goBack() }
            }
        }
    }
}

extension Notification.Name {
    /// Posted by the `/agent` slash command to pop open the toolbar's agent
    /// picker for the window identified in `userInfo["windowId"]`.
    static let chatToolbarOpenAgentPicker = Notification.Name("chatToolbarOpenAgentPicker")
    /// Posted by `ChatSessionsManager` when a session's project membership
    /// changes (or a whole project is deleted), so open chat windows update
    /// their live `ChatSession.projectId` — the value each turn's compose
    /// reads for project instructions and knowledge grants. userInfo carries
    /// either `sessionId` + `projectId` (single move) or `clearedProjectId`
    /// (project deleted).
    static let chatSessionProjectDidChange = Notification.Name("chatSessionProjectDidChange")
}

/// The single trailing toolbar item: the context panel toggle, then Help
/// in the corner, the same `HeaderActionButton` the sidebar toggle uses at
/// the other end. Requests waiting on the owner are in the menu bar, not
/// here. The context toggle (`sidebar.right`, mirroring the sidebar toggle
/// at the other end) opens the File Changes pane or closes it, rendering
/// active while open. Its glyph is a step under Help's because Help's
/// symbol carries its own ring; at those sizes the two match optically. It only exists once the
/// chat has changed a file; while closed it carries the count of files this
/// chat changed.
///
/// Must observe `windowState` directly: with a plain `let`, SwiftUI sees
/// the unchanged object reference and skips this body when only a
/// published property (e.g. `fileChangesCount` after an undo) changed.
private struct ChatToolbarTrailingView: View {
    @Environment(\.theme) private var theme
    @ObservedObject var windowState: ChatWindowState

    var body: some View {
        HStack(spacing: theme.space.s0) {
            CommandPaletteButton(windowState: windowState)
            if windowState.mainSurface == .chat, windowState.hasContextPanel {
                HeaderActionButton(
                    icon: "sidebar.right",
                    help: contextToggleHelp,
                    isActive: windowState.isContextPanelOpen,
                    badge: windowState.inspectorBadgeCount,
                    glyph: .medium,
                    flushTrailing: true
                ) {
                    withAnimation(windowState.theme.motion.quick) {
                        windowState.toggleContextPanel()
                    }
                }
                .accessibilityLabel(contextToggleAccessibilityLabel)
            }
            ToolbarHelpButton(windowState: windowState)
        }
        .environment(\.theme, windowState.theme)
    }

    /// Key of the toggle's tooltip (a `HeaderActionButton.help` string).
    private var contextToggleHelp: String {
        windowState.isContextPanelOpen ? "Hide File Changes" : "Show File Changes"
    }

    private var contextToggleAccessibilityLabel: Text {
        let base = Text(LocalizedStringKey(contextToggleHelp), bundle: .module)
        guard let count = windowState.inspectorBadgeCount else { return base }
        return base + Text(", ")
            + (count == 1 ? Text("1 file changed", bundle: .module) : Text("\(count) files changed", bundle: .module))
    }
}

// MARK: - Window Delegate

@MainActor
private final class ChatWindowDelegate: NSObject, NSWindowDelegate {
    let windowId: UUID
    weak var manager: ChatWindowManager?

    init(windowId: UUID, manager: ChatWindowManager) {
        self.windowId = windowId
        self.manager = manager
        super.init()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        manager?.windowDidBecomeKey(id: windowId)
    }

    func windowDidResignKey(_ notification: Notification) {
        WindowShortcutAvailability.shared.focus(nil)
    }

    /// Dragged onto another display: re-clamp the minimum size to that
    /// screen and keep the frame inside it.
    func windowDidChangeScreen(_ notification: Notification) {
        manager?.windowDidChangeScreen(id: windowId)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        return manager?.windowShouldClose(id: windowId) ?? true
    }

    func windowWillClose(_ notification: Notification) {
        manager?.windowWillClose(id: windowId)
    }

    // MARK: Full screen

    /// AppKit draws the full-screen toolbar with an opaque system backdrop
    /// that can't be tinted or removed via public API and clashes with custom
    /// themes. Hide the NSToolbar in full screen; the SwiftUI content shows
    /// its own themed header row (`ChatFullScreenHeaderView`) instead.
    /// Toolbar detached during full screen, reattached on exit. Detaching
    /// (rather than `isVisible = false`) is deliberate: AppKit manages
    /// toolbar visibility itself across the full-screen transition and can
    /// override a manual `isVisible` toggle, leaving the toolbar lost.
    private var stashedToolbar: NSToolbar?

    func windowWillEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        stashedToolbar = window.toolbar
        window.toolbar = nil
        manager?.windowFullScreenChanged(id: windowId, isFullScreen: true)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if let toolbar = stashedToolbar {
            window.toolbar = toolbar
            stashedToolbar = nil
        }
        manager?.windowFullScreenChanged(id: windowId, isFullScreen: false)
    }

    /// If the exit transition is interrupted the window stays in full
    /// screen; keep the stashed toolbar for the next successful exit.
    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window.toolbar != nil else { return }
        // Defensive: if AppKit restored a toolbar while entering, drop the
        // stash so we don't attach a second one later.
        stashedToolbar = nil
    }
}
