//
//  AppShortcutCatalogTests.swift
//  OsaurusCoreTests
//
//  The app's keyboard shortcuts: no two commands share keys, none takes a
//  key macOS or a standard menu owns, every command has a title, and the
//  chat window's key matching (aliases, ⌃⇥, ⌘1…⌘9) reads the same table.
//

import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

struct AppShortcutCatalogTests {
    @Test func arrowsRespectListOrderAndNeverWrapOrActivate() {
        let first = UUID()
        let middle = UUID()
        let last = UUID()
        let rows = [first, middle, last]
        #expect(NavigatorKeys.destination(for: .upArrow, from: middle, in: rows) == first)
        #expect(NavigatorKeys.destination(for: .downArrow, from: middle, in: rows) == last)
        #expect(NavigatorKeys.destination(for: .upArrow, from: first, in: rows) == first)
        #expect(NavigatorKeys.destination(for: .downArrow, from: last, in: rows) == last)
        #expect(NavigatorKeys.destination(for: .home, from: last, in: rows) == first)
        #expect(NavigatorKeys.destination(for: .end, from: first, in: rows) == last)
        #expect(NavigatorKeys.destination(for: .downArrow, from: first, in: [first, last]) == last)
        #expect(NavigatorKeys.destination(for: .downArrow, from: middle, in: [first, last]) == nil)
        #expect(NavigatorKeys.destination(for: .home, from: middle, in: []) == nil)
        #expect(NavigatorKeys.destination(for: .return, from: first, in: rows) == nil)
    }

    @Test func globalHotkeysProtectTypingMenusAndTheOtherBinding() throws {
        for key in ["cmd+w", "cmd+k", "cmd+c", "cmd+.", "cmd+shift+]", "cmd+return", "ctrl+tab", "cmd+1"] {
            let hotkey = try HotkeyText.parse(key).get()
            #expect(!hotkey.canAssign(alongside: nil), "\(key) should be reserved")
        }
        let candidate = try HotkeyText.parse("ctrl+option+k").get()
        let same = Hotkey(keyCode: candidate.keyCode, carbonModifiers: candidate.carbonModifiers, displayString: "other")
        #expect(!candidate.canAssign(alongside: same))
        #expect(candidate.canAssign(alongside: .defaultChat))
        #expect(Hotkey.defaultChat.canAssign(alongside: nil))
        #expect(!HotkeyText.hasTypingModifier(UInt32(shiftKey)))
        #expect(!HotkeyText.hasTypingModifier(0))
    }

    @Test func returnNeverDefaultsToDeleteOrCancel() {
        let buttons: [AlertButtonConfig] = [.cancel("Cancel"), .destructive("Delete") {}]
        #expect(AlertButtonConfig.defaultTitle(in: buttons) == nil)
        #expect(AlertButtonConfig.defaultTitle(in: buttons + [.primary("Archive") {}]) == "Archive")
    }

    /// Keys macOS or a standard menu item owns, plus bindings this app
    /// moved off on purpose (⇧⌘V paste-and-match-style, ⌘; spelling,
    /// ⌥⌘D Dock hiding).
    private static let reserved: [ShortcutKeys] = [
        ShortcutKeys("q"), ShortcutKeys("h"), ShortcutKeys("h", [.command, .option]),
        ShortcutKeys("m"), ShortcutKeys("w"),
        ShortcutKeys("c"), ShortcutKeys("v"), ShortcutKeys("x"), ShortcutKeys("a"),
        ShortcutKeys("z"), ShortcutKeys("z", [.command, .shift]),
        ShortcutKeys("v", [.command, .shift]), ShortcutKeys(";"),
        ShortcutKeys("f", [.command, .control]), ShortcutKeys("d", [.command, .option]),
        ShortcutKeys("q", [.command, .control]),
        ShortcutKeys("3", [.command, .shift]), ShortcutKeys("4", [.command, .shift]),
        ShortcutKeys("5", [.command, .shift]), ShortcutKeys("`"),
        ShortcutKeys(" ", [.command]), ShortcutKeys(.tab),
    ]

    private func allBindings(cmdNStartsNewChat: Bool) -> [(AppShortcut, ShortcutKeys)] {
        AppShortcut.allCases
            .filter { !$0.isContextual }
            .flatMap { command in
                command.boundKeys(cmdNStartsNewChat: cmdNStartsNewChat).map { (command, $0) }
            }
    }

    @Test(arguments: [true, false])
    func noTwoCommandsShareKeys(cmdNStartsNewChat: Bool) {
        var seen: [ShortcutKeys: AppShortcut] = [:]
        for (command, keys) in allBindings(cmdNStartsNewChat: cmdNStartsNewChat) {
            if let other = seen[keys] {
                Issue.record("\(keys.displayString) is bound to both \(other) and \(command)")
            }
            seen[keys] = command
        }
    }

    @Test(arguments: [true, false])
    func noCommandTakesAReservedKey(cmdNStartsNewChat: Bool) {
        let all = AppShortcut.allCases.flatMap { $0.boundKeys(cmdNStartsNewChat: cmdNStartsNewChat) }
        for keys in all {
            #expect(!Self.reserved.contains(keys), "\(keys.displayString) is reserved")
        }
    }

    @Test
    func everyCommandHasAUniqueTitle() {
        let titles = AppShortcut.allCases.map(\.title)
        #expect(titles.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        #expect(Set(titles).count == titles.count)
        for category in AppShortcut.Category.allCases {
            #expect(!category.title.isEmpty)
            #expect(AppShortcut.allCases.contains { $0.category == category }, "\(category) is empty")
        }
    }

    @Test
    func displayStringUsesAppleModifierOrder() {
        #expect(AppShortcut.toggleSidebar.keys.displayString == "⌃⌘S")
        #expect(AppShortcut.findPrevious.keys.displayString == "⇧⌘G")
        #expect(AppShortcut.nextAgent.keys.displayString == "⌥⌘↓")
        #expect(AppShortcut.showPreviousTab.keys.displayString == "⌃⇧⇥")
        #expect(AppShortcut.selectTabByNumber.displayString(cmdNStartsNewChat: true) == "⌘1–⌘9")
    }

    @Test
    func cmdNSettingMovesNewWindowAndDropsNewChat() {
        #expect(AppShortcut.newChat.keys(cmdNStartsNewChat: true) == ShortcutKeys("n"))
        #expect(AppShortcut.newWindow.keys(cmdNStartsNewChat: true) == ShortcutKeys("n", [.command, .shift]))
        #expect(AppShortcut.newChat.keys(cmdNStartsNewChat: false) == nil)
        #expect(AppShortcut.newWindow.keys(cmdNStartsNewChat: false) == ShortcutKeys("n"))
        #expect(AppShortcut.newChat.displayString(cmdNStartsNewChat: false) == nil)
    }

    @Test
    func helpAppendsTheShortcut() {
        let title = "Settings"
        #expect(AppShortcut.settings.help(title) == "Settings (⌘,)")
    }

    // MARK: Event matching

    private func keyEvent(
        _ characters: String, keyCode: Int, _ flags: NSEvent.ModifierFlags
    ) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false,
                keyCode: UInt16(keyCode)))
    }

    @Test
    func aliasesMatchOnlyTheirHiddenKeys() throws {
        let cmdB = try keyEvent("b", keyCode: kVK_ANSI_B, .command)
        let ctrlCmdS = try keyEvent("s", keyCode: kVK_ANSI_S, [.command, .control])
        #expect(AppShortcut.matchingAlias(cmdB, among: [.toggleSidebar]) == .toggleSidebar)
        #expect(AppShortcut.matchingAlias(ctrlCmdS, among: [.toggleSidebar]) == nil)
        #expect(AppShortcut.matching(ctrlCmdS, among: [.toggleSidebar]) == .toggleSidebar)

        let shiftCmdRight = try keyEvent("}", keyCode: kVK_ANSI_RightBracket, [.command, .shift])
        #expect(AppShortcut.matchingAlias(shiftCmdRight, among: [.showNextTab, .showPreviousTab]) == .showNextTab)
    }

    @Test
    func controlTabMatchesByKeyCode() throws {
        let next = try keyEvent("\t", keyCode: kVK_Tab, .control)
        let previous = try keyEvent("\u{19}", keyCode: kVK_Tab, [.control, .shift])
        #expect(AppShortcut.showNextTab.keys.matches(next))
        #expect(!AppShortcut.showPreviousTab.keys.matches(next))
        #expect(AppShortcut.showPreviousTab.keys.matches(previous))
    }

    @Test
    func extraModifiersDoNotMatch() throws {
        let optCmdB = try keyEvent("b", keyCode: kVK_ANSI_B, [.command, .option])
        #expect(AppShortcut.matchingAlias(optCmdB, among: [.toggleSidebar]) == nil)
    }

    @Test
    func tabNumbersPickTheirTab_andNinePicksTheLast() throws {
        let codes = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        func index(_ n: Int, tabs: Int) throws -> Int? {
            AppShortcut.tabIndex(for: try keyEvent("\(n)", keyCode: codes[n - 1], .command), tabCount: tabs)
        }
        #expect(try index(1, tabs: 3) == 0)
        #expect(try index(3, tabs: 3) == 2)
        #expect(try index(4, tabs: 3) == nil)
        #expect(try index(9, tabs: 3) == 2)
        #expect(try index(9, tabs: 12) == 11)
        #expect(try index(1, tabs: 0) == nil)
        let shifted = try keyEvent("1", keyCode: kVK_ANSI_1, [.command, .shift])
        #expect(AppShortcut.tabIndex(for: shifted, tabCount: 3) == nil)
    }
}
