//
//  LessonsWindow.swift
//  osaurus
//
//  The Lessons window: a regular window beside the main window that walks
//  the person through a lesson while they work. The rail's Lessons button
//  toggles it; closing it keeps progress and the page for next time.
//

import AppKit
import SwiftUI

@MainActor
enum LessonsWindow {
    static let defaultSize = NSSize(width: 380, height: 600)
    static let minimumSize = NSSize(width: 340, height: 460)
    private static let autosaveName = "LessonsWindow"
    /// Room between the main window and this one.
    private static let gap: CGFloat = 12

    private static var window: NSWindow?
    private static let delegate = Delegate()

    static var isOpen: Bool { window?.isVisible == true }

    /// On screen, not minimized, and no other window of the app over it.
    static var isInFront: Bool {
        guard let window, window.isVisible, !window.isMiniaturized else { return false }
        for other in NSApp.orderedWindows {
            if other === window { return true }
            if other.isVisible, !other.ignoresMouseEvents, other.level == window.level,
                other.frame.intersects(window.frame)
            {
                return false
            }
        }
        return true
    }

    static func present(activate: Bool) {
        let target = window ?? makeWindow()
        if window == nil {
            window = target
            if !target.setFrameUsingName(autosaveName) || !isOnScreen(target.frame) { place(target) }
            target.setFrameAutosaveName(autosaveName)
        } else if !target.isVisible, !isOnScreen(target.frame) {
            place(target)
        }
        if target.isMiniaturized { target.deminiaturize(nil) }
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            target.makeKeyAndOrderFront(nil)
        } else {
            target.orderFront(nil)
            // Navigation can raise the main window on the next turn of the
            // run loop; stay over it.
            DispatchQueue.main.async { if target.isVisible { target.orderFront(nil) } }
        }
    }

    static func close() {
        guard let window, window.isVisible else { return }
        window.close()
    }

    private static func isOnScreen(_ frame: NSRect) -> Bool {
        NSScreen.screens.contains { $0.visibleFrame.intersection(frame).width >= 120 }
    }

    /// Beside the main window's trailing edge, else its leading edge, else
    /// inside its trailing edge; top-aligned and kept on its screen.
    private static func place(_ window: NSWindow) {
        let size = window.frame.size
        guard let main = ChatWindowManager.shared.focusedNSWindow ?? NSApp.mainWindow,
            let visible = (main.screen ?? NSScreen.main)?.visibleFrame
        else {
            window.center()
            return
        }
        let frame = main.frame
        var x = frame.maxX + gap
        if x + size.width > visible.maxX {
            let leading = frame.minX - gap - size.width
            x = leading >= visible.minX ? leading : visible.maxX - size.width - gap
        }
        x = min(max(x, visible.minX), visible.maxX - size.width)
        var y = frame.maxY - size.height
        y = min(max(y, visible.minY), visible.maxY - size.height)
        window.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private static func makeWindow() -> NSWindow {
        let new = NSWindow(
            contentRect: NSRect(origin: .zero, size: defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        new.title = L("Lessons")
        new.titleVisibility = .hidden
        new.titlebarAppearsTransparent = true
        // An empty toolbar gives the title bar the height of the window's
        // header, with the window buttons centred in it.
        new.toolbar = NSToolbar(identifier: "LessonsWindow")
        new.toolbarStyle = .unifiedCompact
        new.titlebarSeparatorStyle = .none
        new.isReleasedWhenClosed = false
        new.tabbingMode = .disallowed
        new.collectionBehavior.insert(.fullScreenAuxiliary)
        new.contentMinSize = minimumSize
        new.delegate = delegate
        let hosting = NSHostingView(rootView: LessonsWindowRoot())
        hosting.sizingOptions = []
        new.contentView = hosting
        return new
    }

    private final class Delegate: NSObject, NSWindowDelegate {
        func windowWillClose(_ notification: Notification) {
            MainActor.assumeIsolated { LessonRunner.shared.windowDidClose() }
        }
    }
}

/// The window's content on the app's theme.
private struct LessonsWindowRoot: View {
    @ObservedObject private var themeManager = ThemeManager.shared

    var body: some View {
        LessonsWindowView(runner: .shared)
            .environment(\.theme, themeManager.currentTheme)
    }
}
