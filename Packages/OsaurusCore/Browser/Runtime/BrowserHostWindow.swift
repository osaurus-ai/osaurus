//
//  BrowserHostWindow.swift
//  OsaurusCore — Native Browser Use
//
//  Keeps an agent's WebView in an ordered window while nothing on screen
//  shows it. WebKit treats an unparented or off-screen view as a hidden
//  page: `document.visibilityState` is "hidden", `requestAnimationFrame`
//  never fires and timers are throttled, so pages that animate or lazy-load
//  stall. A borderless window ordered behind everything at alpha 0, ignoring
//  the mouse, reads as visible (measured with
//  scripts/live-proof/browser-host-visibility-probe.swift) and is invisible
//  and unclickable for the user.
//
//  Each view gets its own window. Native input is hit-tested by the window,
//  so two sessions stacked in one window would receive each other's clicks.
//

import AppKit
import WebKit

@MainActor
final class BrowserHostWindow {
    private var windows: [ObjectIdentifier: NSWindow] = [:]

    /// Parents the view in its own hidden window unless something else on
    /// screen already shows it.
    func adopt(_ webView: WKWebView) {
        let key = ObjectIdentifier(webView)
        let window = windows[key] ?? Self.makeWindow()
        windows[key] = window
        if let current = webView.window, current !== window { return }
        if let container = window.contentView, webView.superview !== container {
            webView.removeFromSuperview()
            webView.frame = container.bounds
            container.addSubview(webView)
        }
        if let screen = NSScreen.main {
            window.setFrameOrigin(NSPoint(x: screen.visibleFrame.minX, y: screen.visibleFrame.minY))
        }
        window.orderBack(nil)
    }

    func release(_ webView: WKWebView) {
        guard let window = windows.removeValue(forKey: ObjectIdentifier(webView)) else { return }
        if webView.window === window { webView.removeFromSuperview() }
        window.orderOut(nil)
    }

    private static func makeWindow() -> NSWindow {
        let frame = NSRect(origin: .zero, size: BrowserSession.viewportSize)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isExcludedFromWindowsMenu = true
        window.sharingType = .none
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary, .canJoinAllSpaces]
        window.contentView = NSView(frame: frame)
        return window
    }
}
