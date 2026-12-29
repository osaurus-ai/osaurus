//
//  AssignedActionMenuTests.swift
//  osaurusTests
//
//  The ⋯ trigger behind SettingsOverflowMenu and the chat sidebar rows.
//  Opening its panel changes the key window, which re-renders the parent;
//  the trigger used to re-show (rebuild) the open panel on every one of
//  those renders and swap its own hosting view's root mid-update.
//

import AppKit
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct AssignedActionMenuTests {
    @MainActor private final class Model: ObservableObject {
        @Published var caption = "Waiting"
        @Published var opened = 0
    }

    private struct Harness: View {
        @ObservedObject var model: Model
        var body: some View {
            HStack {
                Text(verbatim: model.caption)
                SettingsOverflowMenu(help: "More actions", size: .compact) {
                    Button { model.opened += 1 } label: { Text(verbatim: "Open \(model.caption)") }
                    Divider()
                    Button("Delete", role: .destructive) {}
                }
            }
            .padding()
            .environment(\.theme, ThemeManager.shared.currentTheme)
        }
    }

    private static func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
    }

    /// Awaits rather than spinning the run loop: the trigger defers work with
    /// `DispatchQueue.main.async`, which a nested run loop inside this
    /// main-queue test never drains.
    @Test func openMenuShowsOnceAcrossParentRerenders() async throws {
        let model = Model()
        let host = NSHostingView(rootView: Harness(model: model))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 120), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        try await settle()
        let trigger = try #require(Self.all(AssignedActionMenuInput.InputView.self, in: host).first)
        #expect(trigger.frame.width > 10 && trigger.frame.height > 10, "the trigger sizes to its graphic")

        #expect(trigger.accessibilityPerformPress())
        try await settle()
        #expect(trigger.presenter.isPresented)
        #expect(trigger.presenter.showCount == 1)
        let firstMenu = try #require(trigger.openMenu)
        #expect(firstMenu.items.contains { $0.title == "Delete" }, "the menu lists the content's buttons")

        for step in 0 ..< 8 {
            model.caption = "Waiting \(step)"
            try await settle()
            #expect(Self.all(AssignedActionMenuInput.InputView.self, in: host).first === trigger)
            #expect(trigger.presenter.isPresented, "menu closed on re-render \(step)")
            #expect(trigger.presenter.showCount == 1, "menu rebuilt on re-render \(step)")
        }
        #expect(!host.needsLayout, "an idle open menu keeps scheduling layout")

        trigger.cancelPresentation()
        try await settle()
        #expect(!trigger.presenter.isPresented)
        #expect(trigger.accessibilityPerformPress())
        try await settle()
        #expect(trigger.presenter.isPresented, "menu reopens after closing")
        #expect(trigger.presenter.showCount == 2)
        #expect(trigger.openMenu !== firstMenu, "each opening builds its own menu, never swapping a root")
        #expect(
            Self.all(NSHostingView<AnyView>.self, in: trigger).isEmpty,
            "menu triggers must not mount nested NSHostingViews (APPLE-MACOS-1ZM)")
        trigger.cancelPresentation()
    }

    /// The Review menu's items as `NSHostingMenu` builds them.
    private static func reviewMenuItems(encrypted: Bool, overridden: Bool) -> [NSMenuItem] {
        let content = PrivacyComposerMenuContent(
            policy: .ask, defaultPolicy: overridden ? .autoRedact : nil,
            encryptedSummary: encrypted ? "Encrypted summary" : nil,
            redactionCount: 0, canForget: false,
            setPolicy: { _ in }, showRedactions: {}, forget: {}, openSettings: {})
        let menu = NSHostingMenu.fresh(AnyView(content.environment(\.theme, ThemeManager.shared.currentTheme)))
        menu.update()
        return menu.items.filter { !$0.isHidden }
    }

    /// One token per item the renderer draws once edge separators are
    /// trimmed: `—` for a separator, `#Title` for a section header.
    private static func renderedTokens(_ items: [NSMenuItem]) -> [String] {
        let trimmed = AssignedNativeMenuItems.redundantSeparatorIndices(items)
        return items.indices.filter { !trimmed.contains($0) }.map { index in
            let item = items[index]
            return item.isSeparatorItem ? "—" : item.isSectionHeader ? "#" + item.title : item.title
        }
    }

    @Test func rulesOnlySitBetweenItems() {
        func item(_ separator: Bool, hidden: Bool = false) -> NSMenuItem {
            let item = separator ? NSMenuItem.separator() : NSMenuItem(title: "Row", action: nil, keyEquivalent: "")
            item.isHidden = hidden
            return item
        }
        // Edges (0, 2, 7) and the second of a run (5) are skipped; 4 stays.
        let items = [item(true), item(false, hidden: true), item(true), item(false), item(true), item(true),
                     item(false), item(true), item(false, hidden: true)]
        #expect(AssignedNativeMenuItems.redundantSeparatorIndices(items) == [0, 2, 5, 7])
        // A hidden row between two rules still leaves only one.
        let run = [item(false), item(true), item(false, hidden: true), item(true), item(false)]
        #expect(AssignedNativeMenuItems.redundantSeparatorIndices(run) == [3])
        #expect(AssignedNativeMenuItems.redundantSeparatorIndices([item(true), item(true)]) == [0, 1])
        #expect(AssignedNativeMenuItems.redundantSeparatorIndices([]).isEmpty)
    }

    @Test func inlinePickerSectionsDrawNoEdgeRules() {
        let menu = NSHostingMenu.fresh(AnyView(Picker(selection: .constant("System"), content: {
            Text(verbatim: "System").tag("System")
            Text(verbatim: "SF Mono").tag("SF Mono")
        }, label: { EmptyView() }).pickerStyle(.inline)))
        menu.update()
        let items = menu.items.filter { !$0.isHidden }
        let drawn = Self.renderedTokens(items)
        #expect(drawn.first != "—")
        #expect(drawn.last != "—")
    }

    @Test func reviewMenuDrawsOneRuleBetweenGroupsAndAnIconOnEveryRow() {
        let policies = ConversationPrivacyPolicy.allCases.map(\.menuTitle)
        let redactionCount = 0
        let redactions = L("Redactions in This Conversation (\(redactionCount))…")
        let forget = L("Forget Redactions in This Conversation")
        let settings = L("Privacy Filter Settings…")
        let useDefault = L("Use Default (\(ConversationPrivacyPolicy.autoRedact.menuTitle))")
        let cases: [(encrypted: Bool, overridden: Bool, expected: [String])] = [
            (false, false, policies + ["—", redactions, forget, "—", settings]),
            (false, true, policies + [useDefault, "—", redactions, forget, "—", settings]),
            (true, false, policies
                + ["—", redactions, forget, "—", "#" + L("Encrypted Model"), "Encrypted summary", "—", settings]),
        ]
        for testCase in cases {
            let items = Self.reviewMenuItems(encrypted: testCase.encrypted, overridden: testCase.overridden)
            #expect(Self.renderedTokens(items) == testCase.expected,
                    "encrypted=\(testCase.encrypted) overridden=\(testCase.overridden)")
            let actions = items.filter { !$0.isSeparatorItem && !$0.isSectionHeader && $0.title != "Encrypted summary" }
            #expect(actions.allSatisfy { $0.image != nil }, "every action row carries an icon")
        }
    }
}
