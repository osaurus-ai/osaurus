// Which window hosting keeps a WKWebView's page "visible" (rAF firing) in a
// real app process? Mirrors BrowserHostWindow's configuration in the
// "production host" row. Run:
//   swiftc -o /tmp/host-probe scripts/live-proof/browser-host-visibility-probe.swift && /tmp/host-probe
// The swift test harness has no running NSApplication, so every row reads
// hidden there; only this standalone app gives a meaningful answer.

import AppKit
import WebKit

@MainActor
final class Probe: NSObject, NSApplicationDelegate {
    var rows: [String] = []
    let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            webView.loadHTMLString("<html><body><h1>probe</h1></body></html>", baseURL: nil)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            rows.append("unparented: \(await sample())")
            await host("window not ordered") { _ in }
            await host("ordered offscreen") { w in
                w.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
                w.orderBack(nil)
            }
            await host("production host (alpha 0, behind, no sharing)") { w in
                w.alphaValue = 0
                w.isOpaque = false
                w.hasShadow = false
                w.ignoresMouseEvents = true
                w.isExcludedFromWindowsMenu = true
                w.sharingType = .none
                w.collectionBehavior = [.transient, .ignoresCycle, .stationary, .canJoinAllSpaces]
                w.orderBack(nil)
            }
            await host("ordered alpha 0.01 back") { w in
                w.alphaValue = 0.01
                w.ignoresMouseEvents = true
                w.orderBack(nil)
            }
            await host("ordered alpha 0.01 front") { w in
                w.alphaValue = 0.01
                w.ignoresMouseEvents = true
                w.level = .floating
                w.orderFrontRegardless()
            }
            await host("1x1 visible corner window holding a 1280x800 view") { w in
                w.setContentSize(NSSize(width: 1, height: 1))
                w.alphaValue = 0.01
                w.ignoresMouseEvents = true
                w.level = .floating
                w.orderFrontRegardless()
            }
            print(rows.joined(separator: "\n"))
            NSApp.terminate(nil)
        }
    }

    func sample() async -> String {
        let probe = """
            return await new Promise(r => { let done = false;
              requestAnimationFrame(() => { done = true; r(document.visibilityState + '|raf'); });
              setTimeout(() => { if (!done) r(document.visibilityState + '|noraf'); }, 600); });
            """
        let v = try? await webView.callAsyncJavaScript(probe, arguments: [:], in: nil, contentWorld: .page)
        return v as? String ?? "error"
    }

    func host(_ label: String, configure: (NSWindow) -> Void) async {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
        window.contentView = container
        webView.frame = container.bounds
        container.addSubview(webView)
        configure(window)
        try? await Task.sleep(nanoseconds: 700_000_000)
        let s = await sample()
        rows.append("\(label): \(s) occlusionVisible=\(window.occlusionState.contains(.visible))")
        webView.removeFromSuperview()
        window.orderOut(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MainActor.assumeIsolated { Probe() }
app.delegate = delegate
app.run()
