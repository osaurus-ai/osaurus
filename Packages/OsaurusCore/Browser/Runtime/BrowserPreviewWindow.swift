//
//  BrowserPreviewWindow.swift
//  OsaurusCore — Native Browser Use
//
//  The one visible window for an agent's browser. It shows the session's
//  own WebView, so the user sees the page the agent is on, never a copy:
//
//  - Watching: a small floating panel while a run drives the page. The page
//    keeps its 1280x800 layout, scaled down. The user's clicks and keys are
//    dropped so they cannot disturb the run, and the panel never takes focus.
//  - Take Over: the run pauses before its next action, the window grows to
//    full size and the page takes input until the user hands it back.
//  - Asking: the agent called `browser_ask_user`. The window comes forward
//    with the reason and Done / Decline.
//  - Browsing: no run is live (opened from Settings). The user browses as
//    the agent.
//
//  The session keeps the WebView's delegates; this window only observes.
//  When it closes, the view goes back to the hidden host window.
//

import AppKit
import Combine
import SwiftUI
import WebKit

/// One `browser_ask_user` wait. The window resolves it with the user's
/// answer; the manager resolves it on Stop, cancellation or timeout.
@MainActor
final class BrowserHandoff {
    let reason: String
    private(set) var result: BrowserUserHandoffResult?

    init(reason: String) {
        self.reason = reason
    }

    func resolve(_ result: BrowserUserHandoffResult) {
        guard self.result == nil else { return }
        self.result = result
    }
}

@MainActor
final class BrowserPreviewModel: ObservableObject {
    enum Mode: Equatable {
        case watching
        case userControl
        case asking(reason: String)
        case browsing
    }

    @Published var mode: Mode = .browsing
    @Published var presence: BrowserRunPresence?
    @Published var address = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isStopping = false
    let agentName: String

    init(agentName: String) {
        self.agentName = agentName
    }
}

struct BrowserPreviewActions {
    var takeOver: () -> Void = {}
    var resume: () -> Void = {}
    var stop: () -> Void = {}
    var done: () -> Void = {}
    var decline: () -> Void = {}
    var back: () -> Void = {}
    var forward: () -> Void = {}
    var reload: () -> Void = {}
    var go: (String) -> Void = { _ in }
}

@MainActor
final class BrowserPreviewWindow: NSObject, NSWindowDelegate {
    private static var windows: [UUID: BrowserPreviewWindow] = [:]

    /// Window state, not a setting: whether the panel was open when the last
    /// run ended, and where the user left it.
    static var defaults: UserDefaults = .standard
    static let reopenKey = "BrowserPreview.reopensOnNextRun"
    static let watchFrameKey = "BrowserPreview.watchFrame"

    static let watchContentSize = NSSize(width: 480, height: 300 + watchBarHeight)
    private static let watchBarHeight: CGFloat = 44
    private static let fullBarHeight: CGFloat = 96

    // MARK: - Entry points

    static func isOpen(for agentId: UUID) -> Bool {
        windows[agentId] != nil
    }

    static func window(for agentId: UUID) -> BrowserPreviewWindow? {
        windows[agentId]
    }

    /// Watch Live, the settings tab's Open, and the next run after the user
    /// left the panel open.
    @discardableResult
    static func show(agentId: UUID) -> BrowserPreviewWindow? {
        if let existing = windows[agentId] {
            existing.panel.orderFrontRegardless()
            return existing
        }
        guard let webView = BrowserSessionManager.shared.session(for: agentId).liveWebView else { return nil }
        let controller = BrowserPreviewWindow(agentId: agentId, webView: webView)
        windows[agentId] = controller
        controller.present()
        return controller
    }

    static func runDidBegin(agentId: UUID) {
        if let existing = windows[agentId] {
            existing.refresh()
        } else if defaults.bool(forKey: reopenKey) {
            show(agentId: agentId)
        }
    }

    static func close(for agentId: UUID) {
        windows[agentId]?.panel.close()
    }

    static func beginHandoff(agentId: UUID, reason: String) -> BrowserHandoff {
        let handoff = BrowserHandoff(reason: reason)
        let wasOpen = isOpen(for: agentId)
        guard let controller = show(agentId: agentId) else {
            handoff.resolve(.declined)
            return handoff
        }
        controller.begin(handoff, closesAfter: !wasOpen)
        return handoff
    }

    static func endHandoff(_ handoff: BrowserHandoff, agentId: UUID) {
        windows[agentId]?.end(handoff)
    }

    // MARK: - Instance

    let agentId: UUID
    let model: BrowserPreviewModel
    let panel: BrowserPreviewPanel
    private let viewport = BrowserViewportView()
    private var bar: NSHostingView<HostedBrowserPreviewBar>!
    private weak var webView: WKWebView?
    private(set) var handoff: BrowserHandoff?
    private var closesAfterHandoff = false
    private var closedByRunEnd = false
    private var observations: [NSKeyValueObservation] = []
    private var registryCancellable: AnyCancellable?

    private init(agentId: UUID, webView: WKWebView) {
        self.agentId = agentId
        self.webView = webView
        model = BrowserPreviewModel(agentName: BrowserSessionManager.agentName(for: agentId))
        panel = BrowserPreviewPanel(contentRect: NSRect(origin: .zero, size: Self.watchContentSize))
        super.init()
        bar = NSHostingView(rootView: HostedBrowserPreviewBar(model: model, actions: makeActions()))
        build(webView)
    }

    private func build(_ webView: WKWebView) {
        panel.title = L("Browser") + " — " + model.agentName
        panel.delegate = self

        let content = NSView()
        bar.sizingOptions = [.intrinsicContentSize]
        bar.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bar.translatesAutoresizingMaskIntoConstraints = false
        viewport.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(bar)
        content.addSubview(viewport)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            viewport.topAnchor.constraint(equalTo: bar.bottomAnchor),
            viewport.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            viewport.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            viewport.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        panel.contentView = content
        panel.pageView = viewport
        viewport.show(webView)

        observations = [
            webView.observe(\.url, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.updateNavigation() }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.updateNavigation() }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.updateNavigation() }
            },
        ]
        updateNavigation()

        // `$revision` fires before the registry changes; read it a turn later.
        registryCancellable = BrowserRunPresenceRegistry.shared.$revision
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
    }

    private func makeActions() -> BrowserPreviewActions {
        BrowserPreviewActions(
            takeOver: { [weak self] in self?.takeOver() },
            resume: { [weak self] in self?.resume() },
            stop: { [weak self] in self?.stop() },
            done: { [weak self] in self?.handoff?.resolve(.completed) },
            decline: { [weak self] in self?.handoff?.resolve(.declined) },
            back: { [weak self] in self?.webView?.goBack() },
            forward: { [weak self] in self?.webView?.goForward() },
            reload: { [weak self] in self?.webView?.reload() },
            go: { [weak self] address in self?.go(to: address) }
        )
    }

    private func present() {
        let live = BrowserRunPresenceRegistry.shared.livePresence(agentId: agentId)
        model.presence = live
        setMode(live != nil ? .watching : .browsing, force: true)
        panel.orderFrontRegardless()
    }

    // MARK: - Run state

    /// Follows the agent's run: a run that starts while the user browses
    /// turns the window read-only; when the run ends a watching panel closes
    /// and the next run reopens it.
    func refresh() {
        let live = BrowserRunPresenceRegistry.shared.livePresence(agentId: agentId)
        if let live {
            if model.presence !== live { model.presence = live }
            if model.mode == .browsing { setMode(.watching) }
        } else if model.presence != nil {
            model.presence = nil
            model.isStopping = false
            if model.mode == .watching {
                Self.defaults.set(true, forKey: Self.reopenKey)
                closedByRunEnd = true
                panel.close()
            } else {
                setMode(.browsing)
            }
        }
    }

    private func begin(_ handoff: BrowserHandoff, closesAfter: Bool) {
        self.handoff?.resolve(.declined)
        self.handoff = handoff
        closesAfterHandoff = closesAfter
        setMode(.asking(reason: handoff.reason))
        panel.orderFrontRegardless()
        if !NSApplication.shared.isActive {
            NSApplication.shared.requestUserAttention(.informationalRequest)
        }
    }

    private func end(_ handoff: BrowserHandoff) {
        guard self.handoff === handoff else { return }
        self.handoff = nil
        guard case .asking = model.mode else { return }
        if closesAfterHandoff {
            closesAfterHandoff = false
            closedByRunEnd = true
            panel.close()
        } else {
            setMode(model.presence != nil ? .watching : .browsing)
        }
    }

    func takeOver() {
        guard model.presence != nil, model.mode == .watching else { return }
        BrowserSessionManager.shared.takeOver(agentId: agentId)
        setMode(.userControl)
        panel.makeKeyAndOrderFront(nil)
    }

    func resume() {
        BrowserSessionManager.shared.handBack(agentId: agentId)
        setMode(model.presence != nil ? .watching : .browsing)
    }

    /// The same Stop as the chat card, and it also ends any wait on the user
    /// so a paused run sees it straight away.
    func stop() {
        guard let presence = model.presence else { return }
        model.isStopping = true
        SubagentInterruptCenter.shared.interrupt(presence.id)
        ComputerUsePromptQueue.shared.cancelAll(forToolCallId: presence.id)
        handoff?.resolve(.declined)
        BrowserSessionManager.shared.handBack(agentId: agentId)
        if model.mode != .watching { setMode(.watching) }
    }

    private func go(to raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let url = Self.url(forAddress: text) else { return }
        webView?.load(URLRequest(url: url))
    }

    /// What the address field loads: a URL, a bare host, or a web search.
    static func url(forAddress text: String) -> URL? {
        if text.contains("://") { return URL(string: text) }
        if text.contains("."), !text.contains(" ") { return URL(string: "https://" + text) }
        var search = URLComponents(string: "https://www.google.com/search")
        search?.queryItems = [URLQueryItem(name: "q", value: text)]
        return search?.url
    }

    private func updateNavigation() {
        model.canGoBack = webView?.canGoBack ?? false
        model.canGoForward = webView?.canGoForward ?? false
        if let url = webView?.url?.absoluteString, url.hasPrefix("http") {
            model.address = url
        }
    }

    // MARK: - Mode and frame

    private func setMode(_ mode: BrowserPreviewModel.Mode, force: Bool = false) {
        let previous = model.mode
        guard force || previous != mode else { return }
        if previous == .watching, !force { saveWatchFrame() }
        model.mode = mode
        let watching = mode == .watching
        panel.blocksPageInput = watching
        panel.acceptsKey = !watching
        if watching {
            panel.setFrame(watchFrame(), display: true)
        } else if previous == .watching || force {
            panel.setFrame(fullFrame(), display: true)
        }
    }

    private func saveWatchFrame() {
        Self.defaults.set(NSStringFromRect(panel.frame), forKey: Self.watchFrameKey)
    }

    private func watchFrame() -> NSRect {
        if let saved = Self.defaults.string(forKey: Self.watchFrameKey).map(NSRectFromString),
            saved.width > 0,
            NSScreen.screens.contains(where: { $0.visibleFrame.intersects(saved) })
        {
            return saved
        }
        let size = panel.frameRect(forContentRect: NSRect(origin: .zero, size: Self.watchContentSize)).size
        guard let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else {
            return NSRect(origin: .zero, size: size)
        }
        let margin: CGFloat = 20
        return NSRect(
            x: visible.maxX - size.width - margin,
            y: visible.minY + margin,
            width: size.width,
            height: size.height
        )
    }

    /// The page at its real size under the full bar, shrunk to fit the
    /// screen when it is smaller.
    private func fullFrame() -> NSRect {
        let viewport = BrowserSession.viewportSize
        let content = NSSize(width: viewport.width, height: viewport.height + Self.fullBarHeight)
        var size = panel.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
        guard let visible = (panel.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else {
            return NSRect(origin: .zero, size: size)
        }
        let room = visible.insetBy(dx: 20, dy: 20)
        let factor = min(1, room.width / size.width, room.height / size.height)
        size = NSSize(width: size.width * factor, height: size.height * factor)
        return NSRect(
            x: visible.midX - size.width / 2,
            y: visible.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        if model.mode == .watching { saveWatchFrame() }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        if model.mode == .watching { saveWatchFrame() }
    }

    func windowWillClose(_ notification: Notification) {
        let manager = BrowserSessionManager.shared
        if model.presence != nil, !closedByRunEnd {
            Self.defaults.set(false, forKey: Self.reopenKey)
        }
        handoff?.resolve(.completed)
        if model.mode == .userControl { manager.handBack(agentId: agentId) }
        if model.presence == nil, let url = webView?.url?.absoluteString, url.hasPrefix("http") {
            manager.recordNavigation(agentId: agentId, url: url, title: webView?.title)
        }
        observations = []
        registryCancellable = nil
        webView?.removeFromSuperview()
        Self.windows.removeValue(forKey: agentId)
        manager.rehost(agentId: agentId)
    }
}

/// A floating panel that never activates Osaurus. While the agent drives,
/// the user's input to the page is dropped; the session's own events, which
/// travel through the same window, still land.
final class BrowserPreviewPanel: NSPanel {
    var blocksPageInput = true
    var acceptsKey = false
    weak var pageView: NSView?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = false
        collectionBehavior = [.fullScreenAuxiliary]
        contentMinSize = NSSize(width: 320, height: 240)
    }

    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if blocksPageInput, !BrowserSession.isSendingAgentInput, isPageInput(event) { return }
        super.sendEvent(event)
    }

    private func isPageInput(_ event: NSEvent) -> Bool {
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            return true
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged, .mouseMoved, .mouseEntered, .mouseExited,
            .cursorUpdate, .scrollWheel, .magnify, .smartMagnify, .swipe, .rotate, .pressure, .beginGesture,
            .endGesture:
            guard let pageView else { return false }
            return pageView.bounds.contains(pageView.convert(event.locationInWindow, from: nil))
        default:
            return false
        }
    }
}

/// Shows a WebView at the fixed viewport size, scaled down to fit. The page
/// lays out at 1280x800 whatever the window size, and native clicks still map
/// to the right point through the bounds transform.
final class BrowserViewportView: NSView {
    private(set) weak var webView: WKWebView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(ThemeManager.shared.currentTheme.surface.subtle).cgColor
    }

    required init?(coder: NSCoder) { nil }

    func show(_ webView: WKWebView) {
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = []
        addSubview(webView)
        self.webView = webView
        fit()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fit()
    }

    override func layout() {
        super.layout()
        fit()
    }

    private func fit() {
        let viewport = BrowserSession.viewportSize
        guard frame.width > 0, frame.height > 0 else { return }
        let scale = min(1, frame.width / viewport.width, frame.height / viewport.height)
        let size = NSSize(width: frame.width / scale, height: frame.height / scale)
        if bounds.size != size { setBoundsSize(size) }
        let origin = NSPoint(x: -(size.width - viewport.width) / 2, y: -(size.height - viewport.height) / 2)
        if bounds.origin != origin { setBoundsOrigin(origin) }
        let pageFrame = NSRect(origin: .zero, size: viewport)
        if let webView, webView.frame != pageFrame { webView.frame = pageFrame }
    }
}
