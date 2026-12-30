//
//  CommandPaletteController.swift
//  osaurus
//
//  State of one open command palette: the query, the results, the
//  highlighted row and the keys that drive them. `ChatPanel` offers it
//  every key before the views behind the palette see it.
//

import AppKit
import Combine
import Foundation

@MainActor
final class CommandPaletteController: ObservableObject {
    static let fieldIdentifier = NSUserInterfaceItemIdentifier("CommandPaletteField")

    @Published var query = "" {
        didSet {
            guard query != oldValue else { return }
            pickedId = nil
            messageMatches = []
            refresh()
            scheduleMessageSearch()
        }
    }
    @Published private(set) var sections: [CommandPaletteModel.Section] = []
    @Published private(set) var highlightedId: String?
    /// The row the person moved to. Until they do, the highlight follows
    /// the first result, so a message match that arrives late takes it
    /// from the All chats row.
    private var pickedId: String?
    @Published private(set) var isSearchingMessages = false
    /// Bumped when the keyboard moves the highlight, so only then does the
    /// list scroll.
    @Published private(set) var scrollRequest = 0

    private(set) var badges: [UUID: ChatAgentBadge] = [:]
    private var actions: [String: CommandPaletteAction] = [:]
    private var commands: [CommandPaletteModel.Command] = []
    private var chats: [CommandPaletteModel.Chat] = []
    private var messageMatches: Set<UUID> = []
    private var searchTask: Task<Void, Never>?
    /// Return was pressed while message matches could still take the lead.
    private var opensWhenSearched = false
    private var lastPointer = NSEvent.mouseLocation

    private weak var windowState: ChatWindowState?
    private weak var window: NSWindow?
    private weak var field: NSTextView?
    private weak var previousResponder: NSView?
    private var focusTask: Task<Void, Never>?
    /// What was on screen when the palette opened.
    private var openedOn: (surface: ChatWindowState.MainSurface, tab: UUID)?

    var items: [CommandPaletteModel.Item] { CommandPaletteModel.items(in: sections) }

    func action(for command: CommandPaletteModel.Command) -> CommandPaletteAction? {
        actions[command.id]
    }

    // MARK: Lifecycle

    func start(in state: ChatWindowState, window: NSWindow?) {
        guard windowState == nil, state.isCommandPalettePresented else { return }
        windowState = state
        openedOn = (state.mainSurface, state.activeTabId)
        self.window = window
        let found = state.commandPaletteChats(saved: ChatSessionsManager.shared.sessions)
        chats = found.chats
        badges = found.badges
        let offered = state.commandPaletteActions()
        commands = offered.map(\.command)
        actions = Dictionary(offered.map { ($0.command.id, $0) }, uniquingKeysWith: { first, _ in first })
        refresh()

        state.commandPalette = self
        guard let window else { return }
        previousResponder = Self.restorableResponder(in: window)
        if previousResponder?.identifier == Self.fieldIdentifier { previousResponder = nil }
        // The composer takes focus back asynchronously after an update, so
        // claim it again once that has settled.
        focusTask = Task { @MainActor [weak self] in
            for delay: UInt64 in [0, 30_000_000, 150_000_000, 200_000_000] {
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled, let self else { return }
                self.focusField()
            }
        }
    }

    func stop() {
        searchTask?.cancel()
        opensWhenSearched = false
        focusTask?.cancel()
        searchTask = nil
        focusTask = nil
        if let windowState, windowState.commandPalette === self {
            windowState.commandPalette = nil
            if let window, field == nil, let root = window.contentView { field = Self.findField(in: root) }
            restoreFocus(in: windowState)
        }
        windowState = nil
    }

    private func restoreFocus(in state: ChatWindowState) {
        guard let window else { return }
        let responder = window.firstResponder
        // Something picked in the palette may already hold focus.
        guard responder == nil || responder === window || (field != nil && responder === field) else { return }
        if let previousResponder, previousResponder.window === window, !previousResponder.isHiddenOrHasHiddenAncestor,
            (previousResponder as? NSTextView)?.isSelectable ?? true
        {
            window.makeFirstResponder(previousResponder)
        } else {
            if responder !== window { window.makeFirstResponder(nil) }
            state.focusComposer()
        }
    }

    /// The view to give focus back to. A SwiftUI field edits through the
    /// window's shared field editor, so that maps to the field itself.
    private static func restorableResponder(in window: NSWindow) -> NSView? {
        guard let view = window.firstResponder as? NSView else { return nil }
        if let editor = view as? NSTextView, editor.isFieldEditor { return editor.delegate as? NSView }
        return view
    }

    private func focusField() {
        guard let window, windowState?.isCommandPalettePresented == true else { return }
        if field?.window !== window, let root = window.contentView {
            field = Self.findField(in: root)
        }
        guard let field, window.firstResponder !== field else { return }
        (window.firstResponder as? CustomNSTextView)?.focusLockUntil = .distantPast
        window.makeFirstResponder(field)
    }

    private static func findField(in view: NSView) -> NSTextView? {
        if view.identifier == fieldIdentifier, let text = view as? NSTextView { return text }
        for child in view.subviews.reversed() {
            if let found = findField(in: child) { return found }
        }
        return nil
    }

    // MARK: Results

    private func refresh() {
        sections = CommandPaletteModel.sections(
            chats: chats,
            commands: commands,
            query: query,
            messageMatches: messageMatches
        )
        highlightedId = CommandPaletteModel.highlighted(pickedId, in: items)
    }

    private func scheduleMessageSearch() {
        searchTask?.cancel()
        searchTask = nil
        opensWhenSearched = false
        let text = CommandPaletteModel.normalized(query)
        guard CommandPaletteModel.searchesMessages(text) else {
            isSearchingMessages = false
            return
        }
        isSearchingMessages = true
        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            let ids = await ChatSessionStore.sessionIds(withContentContaining: text)
            guard !Task.isCancelled, let self else { return }
            self.messageMatches = ids
            self.isSearchingMessages = false
            self.refresh()
            // Matches landing above a picked command push it down.
            if self.pickedId != nil { self.scrollRequest &+= 1 }
            if self.opensWhenSearched {
                self.opensWhenSearched = false
                self.openHighlighted()
            }
        }
    }

    // MARK: Input

    /// The pointer is over row `id`. Only real movement counts, so a
    /// resting pointer neither takes the highlight on opening nor pulls it
    /// away while the arrow keys scroll the list.
    func hover(_ id: String, pointer: NSPoint = NSEvent.mouseLocation) {
        guard pointer != lastPointer else { return }
        lastPointer = pointer
        pickedId = id
        if highlightedId != id { highlightedId = id }
    }

    func move(by offset: Int) {
        opensWhenSearched = false
        highlightedId = CommandPaletteModel.moved(highlightedId, by: offset, in: items)
        pickedId = highlightedId
        scrollRequest &+= 1
    }

    func openHighlighted() {
        if isSearchingMessages, pickedId == nil,
            CommandPaletteModel.awaitsMessages(chats: chats, commands: commands, query: query)
        {
            opensWhenSearched = true
            return
        }
        guard let item = items.first(where: { $0.id == highlightedId }) else { return }
        open(item)
    }

    func open(_ item: CommandPaletteModel.Item) {
        guard let state = windowState, state.isCommandPalettePresented else { return }
        // Closing gives focus back first, so a command that moves it wins.
        switch item {
        case .chat(let chat):
            previousResponder = nil
            state.openChatFromCommandPalette(id: chat.id)
        case .command(let command):
            guard let action = actions[command.id] else { return }
            state.runCommandPaletteAction(action)
        case .searchAllChats(let text):
            previousResponder = nil
            state.searchAllChatsFromCommandPalette(text)
        }
    }

    /// The window moved on underneath (a tab shortcut, a notification).
    func dismissIfWindowMoved() {
        guard let state = windowState, let openedOn,
            state.mainSurface != openedOn.surface || state.activeTabId != openedOn.tab
        else { return }
        state.dismissCommandPalette()
    }

    func dismiss() {
        windowState?.dismissCommandPalette()
    }

    /// Whether `event` was the palette's. Keys it doesn't use go to its
    /// field, which takes focus first if something behind had it.
    func handle(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard event.type == .keyDown else { return false }
        if self.window == nil { self.window = window }
        let flags = event.modifierFlags
        focusField()
        guard
            let key = CommandPaletteKey.action(
                keyCode: event.keyCode,
                command: flags.contains(.command),
                control: flags.contains(.control),
                option: flags.contains(.option),
                shift: flags.contains(.shift),
                isRepeat: event.isARepeat,
                isComposing: window.hasActiveIMEComposition
            )
        else { return false }
        switch key {
        case .move(let offset): move(by: offset)
        case .open: openHighlighted()
        case .dismiss: dismiss()
        case .ignore: break
        }
        return true
    }

    /// `ChatPanel`'s entry. Before the palette's view is up, Return and
    /// Escape still stay away from the window behind it.
    static func route(_ event: NSEvent, in window: NSWindow, state: ChatWindowState) -> Bool {
        guard state.isCommandPalettePresented, event.type == .keyDown, window.attachedSheet == nil else {
            return false
        }
        if let controller = state.commandPalette { return controller.handle(event, in: window) }
        switch event.keyCode {
        case 53:
            state.dismissCommandPalette()
            return true
        case 36, 76: return true
        default: return false
        }
    }
}
