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
//  - Browsing: no run is live. The user browses as the agent.
//
//  Once open, the window stays open until the user closes it: between runs
//  it switches to browsing, and after a question it goes back to what it
//  was. Run start and end keep its size; Take Over and a question grow it
//  and hand back the frame it had. An agent whose window the user left open
//  gets it back on its next run, also after a relaunch.
//
//  The session keeps the WebView's delegates; this window only observes.
//  A popup the page opens shows in place of its page until it closes. When
//  the window closes, the view goes back to the hidden host window.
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

        /// The user needs the page at full size.
        var growsWindow: Bool {
            switch self {
            case .userControl, .asking: true
            case .watching, .browsing: false
            }
        }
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

    /// Window state, not a setting: the agents whose window the user left
    /// open, and where the user left the watching panel.
    static var defaults: UserDefaults = .standard
    static let reopenAgentsKey = "BrowserPreview.reopenAgents"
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

    /// Watch Live, Open Browser, the settings tab's Open, and the next run
    /// after the user left the window open.
    @discardableResult
    static func show(agentId: UUID) -> BrowserPreviewWindow? {
        if let existing = windows[agentId] {
            existing.panel.orderFrontRegardless()
            return existing
        }
        guard let webView = BrowserSessionManager.shared.session(for: agentId).liveWebView else { return nil }
        let controller = BrowserPreviewWindow(agentId: agentId, webView: webView)
        windows[agentId] = controller
        setReopens(true, for: agentId)
        controller.present()
        return controller
    }

    static func runDidBegin(agentId: UUID) {
        if let existing = windows[agentId] {
            existing.refresh()
        } else if reopens(agentId) {
            show(agentId: agentId)
        }
    }

    /// Closes the window for the app (quit, session closed or reset). The
    /// agent keeps its window on the next run; only the user's close stops
    /// that.
    static func close(for agentId: UUID) {
        guard let window = windows[agentId] else { return }
        window.closedByApp = true
        window.panel.close()
    }

    /// Whether the agent's next run opens its window.
    static func reopens(_ agentId: UUID) -> Bool {
        reopenAgents.contains(agentId.uuidString)
    }

    private static var reopenAgents: Set<String> {
        Set(defaults.stringArray(forKey: reopenAgentsKey) ?? [])
    }

    private static func setReopens(_ reopens: Bool, for agentId: UUID) {
        var agents = reopenAgents
        let changed = reopens ? agents.insert(agentId.uuidString).inserted : agents.remove(agentId.uuidString) != nil
        guard changed else { return }
        defaults.set(agents.sorted(), forKey: reopenAgentsKey)
    }

    /// Shows a question in the agent's window. `bringsForward` opens the
    /// window for it; otherwise an open window shows it in place and a
    /// closed one picks it up when the user opens it.
    static func beginHandoff(_ handoff: BrowserHandoff, agentId: UUID, bringsForward: Bool) {
        if bringsForward {
            guard let controller = show(agentId: agentId) else {
                handoff.resolve(.declined)
                return
            }
            controller.begin(handoff, bringsForward: true)
        } else {
            windows[agentId]?.begin(handoff, bringsForward: false)
        }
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
    private var closedByApp = false
    /// The frame to go back to after Take Over or a question grew the window.
    private var frameBeforeGrowing: NSRect?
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
        showPage(webView)

        // `$revision` fires before the registry changes; read it a turn later.
        registryCancellable = BrowserRunPresenceRegistry.shared.$revision
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
    }

    /// Shows the page the agent drives: a popup on top, or the page under
    /// it once the popup closes. Returns false when the window is closed.
    @discardableResult
    static func showPage(_ webView: WKWebView, for agentId: UUID) -> Bool {
        guard let window = windows[agentId] else { return false }
        window.showPage(webView)
        return true
    }

    private func showPage(_ webView: WKWebView) {
        self.webView = webView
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
        if let pending = BrowserSessionManager.shared.pendingHandoff(for: agentId) {
            begin(pending, bringsForward: true)
        }
    }

    // MARK: - Run state

    /// Follows the agent's run: a run that starts while the user browses
    /// turns the window read-only, and when it ends the user can browse
    /// again. The window stays where it is either way.
    func refresh() {
        let live = BrowserRunPresenceRegistry.shared.livePresence(agentId: agentId)
        if let live {
            if model.presence !== live { model.presence = live }
            if model.mode == .browsing { setMode(.watching) }
        } else if model.presence != nil {
            model.presence = nil
            model.isStopping = false
            if model.mode == .watching { setMode(.browsing) }
        }
    }

    private func begin(_ handoff: BrowserHandoff, bringsForward: Bool) {
        guard self.handoff !== handoff else { return }
        self.handoff?.resolve(.declined)
        self.handoff = handoff
        setMode(.asking(reason: handoff.reason))
        session?.retryPendingSignIn()
        guard bringsForward else { return }
        panel.orderFrontRegardless()
        if !NSApplication.shared.isActive {
            NSApplication.shared.requestUserAttention(.informationalRequest)
        }
    }

    private func end(_ handoff: BrowserHandoff) {
        guard self.handoff === handoff else { return }
        self.handoff = nil
        guard case .asking = model.mode else { return }
        setMode(model.presence != nil ? .watching : .browsing)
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

    /// `force` is the first show: a watching panel opens where the user left
    /// it and anything else at full size. After that only Take Over and a
    /// question resize the window, and leaving them puts it back.
    private func setMode(_ mode: BrowserPreviewModel.Mode, force: Bool = false) {
        let previous = model.mode
        guard force || previous != mode else { return }
        if previous == .watching, !force { saveWatchFrame() }
        model.mode = mode
        let watching = mode == .watching
        panel.blocksPageInput = watching
        panel.acceptsKey = !watching
        installPersonPrompts(watching ? nil : session)
        if force {
            frameBeforeGrowing = nil
            panel.setFrame(watching ? watchFrame() : fullFrame(), display: true)
        } else if mode.growsWindow {
            guard frameBeforeGrowing == nil else { return }
            frameBeforeGrowing = panel.frame
            panel.setFrame(fullFrame(), display: true)
        } else if let frame = frameBeforeGrowing {
            frameBeforeGrowing = nil
            panel.setFrame(frame, display: true)
        }
    }

    private var session: BrowserSession? {
        BrowserSessionManager.shared.activeSession(for: agentId)
    }

    /// What only a person answers (an HTTP sign-in, the files to upload),
    /// asked on this window while the user has the page. Nil while the agent
    /// drives.
    private func installPersonPrompts(_ session: BrowserSession?) {
        guard let session else {
            self.session?.credentialPrompter = nil
            self.session?.filePicker = nil
            return
        }
        session.credentialPrompter = { [weak self] host, realm, failedBefore in
            await self?.askForSignIn(host: host, realm: realm, failedBefore: failedBefore)
        }
        session.filePicker = { [weak self] multiple, directories in
            await self?.chooseFiles(allowsMultiple: multiple, allowsDirectories: directories)
        }
    }

    private func chooseFiles(allowsMultiple: Bool, allowsDirectories: Bool) async -> [URL]? {
        let open = NSOpenPanel()
        open.message = L("Choose what to upload to the page")
        open.prompt = L("Upload")
        open.allowsMultipleSelection = allowsMultiple
        open.canChooseDirectories = allowsDirectories
        open.canChooseFiles = true
        let response = await open.beginSheetModal(for: panel)
        return response == .OK ? open.urls : nil
    }

    /// The site's HTTP sign-in, asked on the window while the user has the
    /// page. The credential lasts for this app session only.
    private func askForSignIn(host: String, realm: String?, failedBefore: Bool) async -> URLCredential? {
        let alert = NSAlert()
        alert.messageText = L("Sign in to \(host)")
        if failedBefore {
            alert.informativeText = L("That username or password was not accepted. Try again.")
        } else if let realm, !realm.isEmpty {
            alert.informativeText = L("The site asks for a username and password (\(realm)).")
        } else {
            alert.informativeText = L("The site asks for a username and password.")
        }
        alert.addButton(withTitle: L("Sign In"))
        alert.addButton(withTitle: L("Cancel"))
        let user = NSTextField(frame: NSRect(x: 0, y: 32, width: 260, height: 24))
        user.placeholderString = L("Username")
        let password = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        password.placeholderString = L("Password")
        let fields = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 56))
        fields.addSubview(user)
        fields.addSubview(password)
        alert.accessoryView = fields
        alert.window.initialFirstResponder = user
        let response = await alert.beginSheetModal(for: panel)
        guard response == .alertFirstButtonReturn, !user.stringValue.isEmpty else { return nil }
        return URLCredential(user: user.stringValue, password: password.stringValue, persistence: .forSession)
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
        if !closedByApp { Self.setReopens(false, for: agentId) }
        handoff?.resolve(.completed)
        installPersonPrompts(nil)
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
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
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
        if let shown = self.webView, shown !== webView, shown.superview === self { shown.removeFromSuperview() }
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
