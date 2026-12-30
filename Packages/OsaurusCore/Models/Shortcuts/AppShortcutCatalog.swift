//
//  AppShortcutCatalog.swift
//  osaurus
//
//  Every app-level keyboard shortcut. The menu bar, the chat window's own
//  key handling, tooltips and the Keyboard Shortcuts window all read this
//  list, so a binding is changed in one place.
//

import AppKit
import SwiftUI

/// One key plus its modifiers.
public struct ShortcutKeys: Hashable, Sendable {
    public let key: KeyEquivalent
    public let modifiers: EventModifiers

    public init(_ key: KeyEquivalent, _ modifiers: EventModifiers = .command) {
        self.key = key
        self.modifiers = modifiers
    }

    public static func == (lhs: ShortcutKeys, rhs: ShortcutKeys) -> Bool {
        lhs.key.character == rhs.key.character && lhs.modifiers.rawValue == rhs.modifiers.rawValue
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(key.character)
        hasher.combine(modifiers.rawValue)
    }

    public var keyboardShortcut: KeyboardShortcut {
        KeyboardShortcut(key, modifiers: modifiers)
    }

    /// Menu-style glyphs in Apple's modifier order: ⌃⌥⇧⌘ then the key.
    public var displayString: String {
        var glyphs = ""
        if modifiers.contains(.control) { glyphs += "⌃" }
        if modifiers.contains(.option) { glyphs += "⌥" }
        if modifiers.contains(.shift) { glyphs += "⇧" }
        if modifiers.contains(.command) { glyphs += "⌘" }
        return glyphs + Self.label(for: key)
    }

    private static func label(for key: KeyEquivalent) -> String {
        switch key {
        case .upArrow: return "↑"
        case .downArrow: return "↓"
        case .leftArrow: return "←"
        case .rightArrow: return "→"
        case .tab: return "⇥"
        case .return: return "↩"
        case .escape: return "⎋"
        case .delete: return "⌫"
        case .space: return L("Space")
        default: return String(key.character).uppercased()
        }
    }

    var eventModifierFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.control) { flags.insert(.control) }
        return flags
    }

    /// Whether `event` is this key press. Compares the unshifted character,
    /// so ⇧⌘] matches whether the layout reports "]" or "}".
    func matches(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard flags == eventModifierFlags else { return false }
        // ⌃⇧⇥ arrives as a back-tab character, so Tab matches by key code.
        if key == .tab { return event.keyCode == 48 }
        guard let typed = event.characters(byApplyingModifiers: [])?.lowercased() else { return false }
        return typed == String(key.character).lowercased()
    }
}

/// An app-level command and the keys bound to it.
public enum AppShortcut: String, CaseIterable, Identifiable, Sendable {
    case newChat
    case newTab
    case newWindow
    case reopenClosedTab
    case showNextTab
    case showPreviousTab
    case selectTabByNumber
    case find
    case findNext
    case findPrevious
    case searchChats
    case commandPalette
    case toggleSidebar
    case toggleContextPanel
    case back
    case zoomIn
    case zoomOut
    case actualSize
    case stopGenerating
    case focusMessageField
    case nextAgent
    case previousAgent
    case toggleVoiceDetection
    case newWorkflow
    case runWorkflow
    case settings
    case keyboardShortcuts
    case help

    public var id: String { rawValue }

    public enum Category: String, CaseIterable, Identifiable, Sendable {
        case tabs
        case find
        case view
        case chat
        case workflows
        case app

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .tabs: LCached("Tabs and Windows")
            case .find: LCached("Find")
            case .view: LCached("View")
            case .chat: LCached("Chat")
            case .workflows: LCached("Workflows")
            case .app: LCached("App")
            }
        }
    }

    public var category: Category {
        switch self {
        case .newChat, .newTab, .newWindow, .reopenClosedTab, .showNextTab, .showPreviousTab, .selectTabByNumber:
            .tabs
        case .find, .findNext, .findPrevious, .searchChats: .find
        case .commandPalette, .toggleSidebar, .toggleContextPanel, .back, .zoomIn, .zoomOut, .actualSize: .view
        case .stopGenerating, .focusMessageField, .nextAgent, .previousAgent, .toggleVoiceDetection: .chat
        case .newWorkflow, .runWorkflow: .workflows
        case .settings, .keyboardShortcuts, .help: .app
        }
    }

    public var title: String {
        switch self {
        case .newChat: LCached("New Chat")
        case .newTab: LCached("New Tab")
        case .newWindow: LCached("New Window")
        case .reopenClosedTab: LCached("Reopen Closed Tab")
        case .showNextTab: LCached("Show Next Tab")
        case .showPreviousTab: LCached("Show Previous Tab")
        case .selectTabByNumber: LCached("Show Tab by Number")
        case .find: LCached("Find…")
        case .findNext: LCached("Find Next")
        case .findPrevious: LCached("Find Previous")
        case .searchChats: LCached("Search Chats")
        case .commandPalette: LCached("Command Palette")
        case .toggleSidebar: LCached("Toggle Sidebar")
        case .toggleContextPanel: LCached("Toggle Context Panel")
        case .back: LCached("Back")
        case .zoomIn: LCached("Zoom In")
        case .zoomOut: LCached("Zoom Out")
        case .actualSize: LCached("Actual Size")
        case .stopGenerating: LCached("Stop Generating")
        case .focusMessageField: LCached("Focus Message Field")
        case .nextAgent: LCached("Next Agent")
        case .previousAgent: LCached("Previous Agent")
        case .toggleVoiceDetection: LCached("Toggle Voice Detection")
        case .newWorkflow: LCached("New Workflow")
        case .runWorkflow: LCached("Run Workflow")
        case .settings: LCached("Settings…")
        case .keyboardShortcuts: LCached("Keyboard Shortcuts")
        case .help: LCached("Osaurus Help")
        }
    }

    /// The binding shown in menus, with "⌘N Starts a New Chat" on.
    public var keys: ShortcutKeys {
        switch self {
        case .newChat: ShortcutKeys("n")
        case .newTab: ShortcutKeys("t")
        case .newWindow: ShortcutKeys("n", [.command, .shift])
        case .reopenClosedTab: ShortcutKeys("t", [.command, .shift])
        case .showNextTab: ShortcutKeys(.tab, .control)
        case .showPreviousTab: ShortcutKeys(.tab, [.control, .shift])
        case .selectTabByNumber: ShortcutKeys("1")
        case .find: ShortcutKeys("f")
        case .findNext: ShortcutKeys("g")
        case .findPrevious: ShortcutKeys("g", [.command, .shift])
        case .searchChats: ShortcutKeys("f", [.command, .option])
        case .commandPalette: ShortcutKeys("k")
        case .toggleSidebar: ShortcutKeys("s", [.command, .control])
        case .toggleContextPanel: ShortcutKeys("i", [.command, .control])
        case .back: ShortcutKeys("[")
        // "=" is the unshifted key under "+", so ⌘+ works without Shift.
        case .zoomIn: ShortcutKeys("=")
        case .zoomOut: ShortcutKeys("-")
        case .actualSize: ShortcutKeys("0")
        case .stopGenerating: ShortcutKeys(".")
        case .focusMessageField: ShortcutKeys("l")
        case .nextAgent: ShortcutKeys(.downArrow, [.command, .option])
        case .previousAgent: ShortcutKeys(.upArrow, [.command, .option])
        case .toggleVoiceDetection: ShortcutKeys("v", [.command, .control])
        case .newWorkflow: ShortcutKeys("n")
        case .runWorkflow: ShortcutKeys(.return)
        case .settings: ShortcutKeys(",")
        case .keyboardShortcuts: ShortcutKeys("/")
        case .help: ShortcutKeys("?")
        }
    }

    /// Bindings the chat window accepts without a menu item of their own.
    public var aliases: [ShortcutKeys] {
        switch self {
        case .toggleSidebar: [ShortcutKeys("b")]
        case .showNextTab: [ShortcutKeys("]", [.command, .shift])]
        case .showPreviousTab: [ShortcutKeys("[", [.command, .shift])]
        case .selectTabByNumber: (2...9).map { ShortcutKeys(KeyEquivalent(Character("\($0)"))) }
        default: []
        }
    }

    /// Bound only on one page (the Workflows library, a workflow's page),
    /// where it takes over a key the rest of the app uses.
    public var isContextual: Bool {
        self == .newWorkflow || self == .runWorkflow
    }

    /// The binding in effect. ⌘N goes to New Window, and New Chat has no
    /// key, when "⌘N Starts a New Chat in the Current Window" is off.
    public func keys(cmdNStartsNewChat: Bool) -> ShortcutKeys? {
        switch self {
        case .newChat: cmdNStartsNewChat ? keys : nil
        case .newWindow: cmdNStartsNewChat ? keys : ShortcutKeys("n")
        default: keys
        }
    }

    public func keyboardShortcut(cmdNStartsNewChat: Bool) -> KeyboardShortcut? {
        keys(cmdNStartsNewChat: cmdNStartsNewChat)?.keyboardShortcut
    }

    /// Every key this command answers to, aliases included.
    public func boundKeys(cmdNStartsNewChat: Bool) -> [ShortcutKeys] {
        (keys(cmdNStartsNewChat: cmdNStartsNewChat).map { [$0] } ?? []) + aliases
    }

    public func displayString(cmdNStartsNewChat: Bool = NewChatShortcutSetting.isEnabled) -> String? {
        if self == .selectTabByNumber { return "⌘1–⌘9" }
        return keys(cmdNStartsNewChat: cmdNStartsNewChat)?.displayString
    }

    /// "Title (⌘N)" for a tooltip. `localizedTitle` is already localized.
    public func help(_ localizedTitle: String) -> String {
        guard let shortcut = displayString() else { return localizedTitle }
        return "\(localizedTitle) (\(shortcut))"
    }

    /// The command bound to `event`, among `candidates`.
    static func matching(
        _ event: NSEvent,
        among candidates: [AppShortcut],
        cmdNStartsNewChat: Bool = NewChatShortcutSetting.isEnabled
    ) -> AppShortcut? {
        candidates.first { shortcut in
            shortcut.boundKeys(cmdNStartsNewChat: cmdNStartsNewChat).contains { $0.matches(event) }
        }
    }

    /// The command whose hidden alias is `event`, among `candidates`.
    static func matchingAlias(_ event: NSEvent, among candidates: [AppShortcut]) -> AppShortcut? {
        candidates.first { $0.aliases.contains { $0.matches(event) } }
    }

    /// The tab ⌘1…⌘9 selects: its position, with ⌘9 always the last tab.
    static func tabIndex(for event: NSEvent, tabCount: Int) -> Int? {
        guard tabCount > 0,
            matching(event, among: [.selectTabByNumber]) != nil,
            let typed = event.characters(byApplyingModifiers: []),
            let number = Int(typed)
        else { return nil }
        if number == 9 { return tabCount - 1 }
        return number <= tabCount ? number - 1 : nil
    }
}

/// Keys handled by a field or the window itself rather than a command:
/// listed in the Keyboard Shortcuts window beside the catalog.
public struct KeyboardShortcutReference: Identifiable, Sendable {
    public enum Section: String, CaseIterable, Sendable {
        case messageField
        case navigation
        case tabs

        public var title: String {
            switch self {
            case .messageField: LCached("Message Field")
            case .navigation: LCached("Keyboard Navigation")
            case .tabs: AppShortcut.Category.tabs.title
            }
        }
    }

    public let id: String
    public let section: Section
    public let title: String
    public let keys: String

    public static var all: [KeyboardShortcutReference] {
        [
            .init(id: "send", section: .messageField, title: LCached("Send Message"), keys: "↩"),
            .init(id: "newline", section: .messageField, title: LCached("New Line"), keys: "⇧↩"),
            .init(
                id: "history", section: .messageField,
                title: LCached("Recall Sent Messages from an Empty Field"), keys: "↑ ↓"),
            .init(id: "commands", section: .messageField, title: LCached("Commands"), keys: "/"),
            .init(id: "files", section: .messageField, title: LCached("Mention a File"), keys: "@"),
            .init(
                id: "escape", section: .messageField,
                title: LCached("Dismiss the Current Interaction or Stop the Run"), keys: "⎋"),
            .init(id: "focus", section: .navigation, title: LCached("Move Between Controls"), keys: "⇥ / ⇧⇥"),
            .init(id: "rows", section: .navigation, title: LCached("Move Between Sidebar Rows"), keys: "↑ ↓"),
            .init(id: "groups", section: .navigation, title: LCached("Collapse or Expand a Group"), keys: "← →"),
            .init(id: "open", section: .navigation, title: LCached("Open the Focused Row"), keys: "↩"),
            .init(id: "select", section: .navigation, title: LCached("Toggle Chat Selection"), keys: "␣"),
            .init(id: "closeTab", section: .tabs, title: LCached("Close Tab"), keys: "⌘W"),
        ]
    }
}
