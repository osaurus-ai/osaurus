//
//  MemoryManagementConsoleAlertTests.swift
//  osaurusTests
//
//  Regression tests for osaurus-ai/osaurus#3911:
//  Confirmation dialogs for disabling or forgetting items in a long
//  Memories list must present through the window-level ThemedAlertHost
//  (centered in the visible viewport) rather than `.contained` inside
//  the tall ScrollView content.
//

import AppKit
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite("Memory Management Console Alerts", .serialized)
struct MemoryManagementConsoleAlertTests {
    private static let viewportSize = CGSize(width: 800, height: 600)

    /// Walks a SwiftUI view value via `Mirror` and returns the type names of
    /// all nested values whose type name contains `"ThemedAlert"`.
    private static func themedAlertModifierTypes(in root: Any) -> [String] {
        var found: [String] = []
        var stack: [Any] = [root]
        var steps = 0

        while let current = stack.popLast(), steps < 2_000 {
            steps += 1
            let typeName = String(describing: type(of: current))
            if typeName.contains("ThemedAlert"), !typeName.contains("<") {
                found.append(typeName)
            }
            let mirror = Mirror(reflecting: current)
            for child in mirror.children {
                stack.append(child.value)
            }
        }
        return found
    }

    private struct TallScrollListAlertHarness: View {
        let scope: ThemedAlertScope
        let style: ThemedAlertPresentationStyle
        let theme: any ThemeProtocol
        @Binding var isPresented: Bool
        var onCancel: () -> Void = {}

        var body: some View {
            ZStack {
                ScrollView {
                    VStack(spacing: 0) {
                        Color.clear
                            .frame(maxWidth: .infinity)
                            .frame(height: 4_000)
                    }
                    .background(theme.surface.canvas)
                    .themedAlert(
                        "Forget Memory?",
                        isPresented: $isPresented,
                        message: "This permanently deletes the selected memory row.",
                        primaryButton: .destructive("Forget") {},
                        secondaryButton: .cancel("Cancel", action: onCancel),
                        presentationStyle: style
                    )
                }
            }
            .frame(width: viewportSize.width, height: viewportSize.height)
            .background(theme.surface.canvas)
            .environment(\.theme, theme)
            .themedAlertScope(scope)
            .overlay(
                ThemedAlertHost(scope: scope)
                    .environment(\.theme, theme)
            )
        }
    }

    private static func renderBitmap(
        of rootView: some View,
        size: CGSize
    ) async throws -> (NSWindow, NSHostingView<AnyView>, NSBitmapImageRep) {
        let frame = NSRect(origin: .zero, size: size)
        let host = NSHostingView(rootView: AnyView(rootView))
        host.frame = frame
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()

        try await Task.sleep(nanoseconds: 400_000_000)
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return (window, host, rep)
    }

    private static func distinctCenterColors(in rep: NSBitmapImageRep) -> Int {
        var seen = Set<UInt32>()
        let minX = rep.pixelsWide / 4
        let maxX = (rep.pixelsWide * 3) / 4
        let minY = rep.pixelsHigh / 4
        let maxY = (rep.pixelsHigh * 3) / 4
        for x in stride(from: minX, to: maxX, by: 2) {
            for y in stride(from: minY, to: maxY, by: 2) {
                guard let color = rep.colorAt(x: x, y: y) else { continue }
                let r = UInt32(color.redComponent * 255)
                let g = UInt32(color.greenComponent * 255)
                let b = UInt32(color.blueComponent * 255)
                seen.insert((r << 16) | (g << 8) | b)
            }
        }
        return seen.count
    }

    @Test("MemoryManagementConsoleView routes confirmation alert through window presenter, not .contained")
    func consoleViewUsesWindowAlertPresenterNotContained() {
        let view = MemoryManagementConsoleView(
            agents: Agent.builtInAgents,
            onMemoryChanged: {},
            showToast: { _, _ in }
        )
        let modifierTypes = Self.themedAlertModifierTypes(in: view.body)

        #expect(
            modifierTypes.contains("ThemedAlertPresenterModifier"),
            "Expected window-level ThemedAlertPresenterModifier, got: \(modifierTypes)"
        )
        #expect(
            !modifierTypes.contains("ThemedAlertModifier"),
            "MemoryManagementConsoleView must not use .contained ThemedAlertModifier, got: \(modifierTypes)"
        )
    }

    @Test("Long ScrollView .window alert centers visibly in viewport while .contained renders off-screen")
    func tallScrollViewAlertVisibilityAndDismissal() async throws {
        let theme: any ThemeProtocol = CustomizableTheme.dark()

        // 1. Reproduce the bug geometry: `.contained` on a 4000pt ScrollView child
        //    never routes to ThemedAlertCenter and places the dialog off-screen
        //    (~2000pt down), leaving the visible 800x600 viewport center blank/dimmed.
        let containedScope = ThemedAlertScope.chat(UUID())
        var containedPresented = true
        let containedBinding = Binding(
            get: { containedPresented },
            set: { containedPresented = $0 }
        )
        let (containedWindow, _, containedRep) = try await Self.renderBitmap(
            of: TallScrollListAlertHarness(
                scope: containedScope,
                style: .contained,
                theme: theme,
                isPresented: containedBinding
            ),
            size: Self.viewportSize
        )
        defer { containedWindow.orderOut(nil) }

        #expect(ThemedAlertCenter.shared.active(for: containedScope) == nil)
        let containedCenterColors = Self.distinctCenterColors(in: containedRep)
        #expect(
            containedCenterColors <= 2,
            "Expected .contained dialog on 4000pt ScrollView to render off-screen, got \(containedCenterColors) colors"
        )

        // 2. Verify the fix geometry: `.window` routes to ThemedAlertCenter + ThemedAlertHost
        //    and draws the dialog visibly centered inside the 800x600 viewport.
        let windowScope = ThemedAlertScope.chat(UUID())
        var windowPresented = true
        var cancelInvoked = false
        let windowBinding = Binding(
            get: { windowPresented },
            set: { windowPresented = $0 }
        )
        let (alertWindow, _, alertRep) = try await Self.renderBitmap(
            of: TallScrollListAlertHarness(
                scope: windowScope,
                style: .window,
                theme: theme,
                isPresented: windowBinding,
                onCancel: { cancelInvoked = true }
            ),
            size: Self.viewportSize
        )
        defer {
            if let active = ThemedAlertCenter.shared.active(for: windowScope) {
                ThemedAlertCenter.shared.dismiss(scope: windowScope, id: active.id)
            }
            alertWindow.orderOut(nil)
        }

        #expect(ThemedAlertCenter.shared.active(for: windowScope)?.title == "Forget Memory?")
        let windowCenterColors = Self.distinctCenterColors(in: alertRep)
        #expect(
            windowCenterColors > 8,
            "Expected .window dialog centered in 800x600 viewport, got \(windowCenterColors) colors"
        )

        // 3. Escape / cancelActive cleanly runs cancel action and resets the binding.
        #expect(ThemedAlertCenter.shared.cancelActive(scope: windowScope))
        #expect(cancelInvoked)
        #expect(windowPresented == false)
        #expect(ThemedAlertCenter.shared.active(for: windowScope) == nil)
    }
}
