//
//  BrowserSession.swift
//  OsaurusCore — Native Browser Use
//
//  The native, `@MainActor` async WebKit engine behind Browser Use. One
//  instance per agent, keyed by a persistent WebKit profile UUID so cookies /
//  localStorage / IndexedDB survive across runs and stay isolated between
//  agents (`WKWebsiteDataStore(forIdentifier:)`).
//
//  This replaces the MIT `osaurus.browser` plugin's `HeadlessBrowser`: the
//  proven perception / action JavaScript is preserved verbatim for parity, but
//  the plugin's `DispatchSemaphore` bridge (mandated by the synchronous C ABI)
//  is gone — every WebKit call is a real `async` hop, so the runtime composes
//  cleanly with the subagent loop's cancellation and never blocks a thread.
//

import AppKit
import Foundation
import WebKit

@MainActor
final class BrowserSession: NSObject, WKNavigationDelegate, WKUIDelegate {
    /// Per-agent WebKit profile identifier backing the `WKWebsiteDataStore`.
    let profileId: UUID

    private var webView: WKWebView!
    private var navigationContinuation: CheckedContinuation<Error?, Never>?
    /// Identifies which `navigate` call owns `navigationContinuation`, so a
    /// stale timeout timer can never resume a later navigation.
    private var navigationGeneration = 0
    /// The WKNavigation owned by the pending `navigate` call. Delegate
    /// callbacks for a superseded navigation (e.g. the -999 cancellation
    /// WebKit fires when a new load replaces a provisional one) carry the OLD
    /// navigation object and must not resume the new continuation.
    private var currentNavigation: WKNavigation?
    private var hasNavigated = false

    init(profileId: UUID) {
        self.profileId = profileId
        super.init()
        setupWebView()
    }

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: profileId)
        config.applicationNameForUserAgent = Self.desktopSafariUA

        config.userContentController.addUserScript(
            WKUserScript(
                source: BrowserPageScripts.activityScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page
            )
        )
        config.userContentController.add(
            BrowserActivityRelay(session: self),
            contentWorld: .page,
            name: BrowserPageScripts.activityHandlerName
        )

        webView = WKWebView(
            frame: NSRect(origin: .zero, size: Self.viewportSize),
            configuration: config
        )
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.configuration.defaultWebpagePreferences.allowsContentJavaScript = true
    }

    /// The layout size every page is driven at, whatever window shows it.
    static let viewportSize = NSSize(width: 1280, height: 800)

    /// Appended by WebKit to its own `Mozilla/5.0 (Macintosh; …) AppleWebKit/…
    /// (KHTML, like Gecko)` prefix, so the result matches the Safari actually
    /// installed on this Mac.
    static let desktopSafariUA: String = {
        let plist = URL(fileURLWithPath: "/Applications/Safari.app/Contents/Info.plist")
        let installed =
            (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
        return userAgentSuffix(safariVersion: installed)
    }()

    static func userAgentSuffix(safariVersion: String?) -> String {
        "Version/\(safariVersion ?? "18.0") Safari/605.1.15"
    }

    // MARK: - Page engine state

    /// The isolated world every automation call runs in.
    private static let world = WKContentWorld.world(name: BrowserPageScripts.worldName)
    /// Highest element id handed out in any document of this session, so an
    /// id is never reused after a navigation.
    private var idHighWater = 0
    /// Bumped on every committed main-frame navigation.
    private(set) var documentGeneration = 0
    private var inFlightRequests = 0
    private var lastRequestActivity = Date.distantPast

    fileprivate func noteRequestActivity(_ delta: Int) {
        inFlightRequests = max(0, inFlightRequests + delta)
        lastRequestActivity = Date()
    }

    /// Asked when a page calls `confirm()`; nil declines. Set per run by the
    /// executor so the shared autonomy gate decides.
    var dialogApprover: (@MainActor (String) async -> Bool)?
    private var dialogNotes: [String] = []

    /// Dialog and chooser events since the last drain, for the next outcome.
    func drainDialogNotes() -> [String] {
        defer { dialogNotes = [] }
        return dialogNotes
    }

    var isPageLoaded: Bool { hasNavigated }
    var isLoading: Bool { webView?.isLoading ?? false }

    // MARK: - URL scheme policy

    /// Test seam: the WebKit smoke tests load local HTML fixtures over
    /// `file://`. Never set outside tests.
    static var allowFileURLsForTesting = false

    /// Why a URL must not be loaded in an agent-driven session, or nil when it
    /// is allowed. Only `http` / `https` (and `about:blank`) are navigable:
    /// `file://` would let the model read arbitrary local files into its
    /// context, `data:`/`blob:` smuggle attacker-authored documents past the
    /// per-host policy, and unknown schemes can bounce out to other apps.
    /// Enforced BOTH at the tool boundary (`BrowserToolExecutor.navigate`) and
    /// in `decidePolicyFor` (covers redirects, JS navigation, and clicks on
    /// crafted links).
    static func navigationRefusalReason(for url: URL?) -> String? {
        guard let url else { return nil }
        switch (url.scheme ?? "").lowercased() {
        case "http", "https":
            return nil
        case "about":
            // about:blank (initial document / window.open targets).
            return nil
        case "file":
            if allowFileURLsForTesting { return nil }
            return
                "Local file URLs are blocked in the agent browser. Only http(s) pages can be loaded."
        case let scheme:
            return
                "URLs with the '\(scheme)' scheme are blocked in the agent browser. Only http(s) pages can be loaded."
        }
    }

    /// The live `WKWebsiteDataStore` backing this session, grabbed before
    /// teardown so callers can wipe per-agent storage in place via
    /// `removeData(ofTypes:modifiedSince:)` (never the crash-prone
    /// `WKWebsiteDataStore.remove(forIdentifier:)`).
    var websiteDataStore: WKWebsiteDataStore? {
        webView?.configuration.websiteDataStore
    }

    /// The live WebView, exposed so the preview window can show it. The
    /// delegates stay with this session; the window observes URL and title
    /// through KVO.
    var liveWebView: WKWebView? {
        webView
    }

    /// Releases the underlying webview. Safe to call multiple times.
    func tearDown() {
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView?.configuration.userContentController.removeAllScriptMessageHandlers()
        webView = nil
        if let continuation = navigationContinuation {
            navigationContinuation = nil
            continuation.resume(returning: nil)
        }
    }

    // MARK: - Page engine

    /// Runs one engine entry point in the isolated world. Arguments travel
    /// as values, never as source. Returns the result object or an error.
    private func engineCall(_ body: String, _ arguments: [String: Any] = [:]) async -> (
        value: [String: Any]?, error: String?
    ) {
        guard let webView else { return (nil, "Browser session was torn down.") }
        var args = arguments
        args["base"] = idHighWater
        do {
            let raw = try await webView.callAsyncJavaScript(
                body,
                arguments: ["args": args],
                in: nil,
                contentWorld: Self.world
            )
            let dict = raw as? [String: Any]
            if let next = BrowserPageState.int(dict?["nextId"]) { idHighWater = max(idHighWater, next) }
            return (dict, nil)
        } catch {
            return (
                nil,
                (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
            )
        }
    }

    /// The current page as structured state, or the reason it can't be read.
    func observe(maxItems: Int = 1500) async -> (state: BrowserPageState?, error: String?) {
        guard hasNavigated else { return (nil, "No page is open yet. Use browser_navigate first.") }
        let result = await engineCall(BrowserPageScripts.observe, ["maxItems": maxItems])
        if let error = result.error { return (nil, error) }
        guard let state = BrowserPageState(script: result.value) else {
            return (nil, "The page could not be read.")
        }
        return (state, nil)
    }

    /// Role, name, value and states of one element by id. `error` is
    /// `gone` when the id no longer resolves in this document.
    struct ElementDescription: Sendable, Equatable {
        var id: Int
        var role: String
        var name: String
        var value: String?
        var states: [String]
    }

    func describe(id: Int) async -> (element: ElementDescription?, error: String?) {
        let result = await engineCall(BrowserPageScripts.describe, ["id": id])
        if let error = result.error { return (nil, error) }
        guard let dict = result.value else { return (nil, "gone") }
        if let error = dict["error"] as? String { return (nil, error) }
        return (
            ElementDescription(
                id: id,
                role: dict["role"] as? String ?? "element",
                name: dict["name"] as? String ?? "",
                value: dict["value"] as? String,
                states: dict["states"] as? [String] ?? []
            ),
            nil
        )
    }

    /// What one engine action reported. `error` is a short machine reason
    /// (`gone`, `disabled`, `covered`, `hidden`, …); `changed` means the
    /// element's name differs from the one that was approved.
    struct ActionReport: Sendable {
        var ok = false
        var error: String?
        var changed = false
        var role: String?
        var name: String?
        var value: String?
        var coveredBy: String?
        var options: [String] = []
        var moved: Bool?
        var submitted = false
        var keyAction: String?

        init(_ dict: [String: Any]?, scriptError: String?) {
            guard let dict else {
                error = scriptError ?? "no result"
                return
            }
            ok = dict["ok"] as? Bool ?? false
            error = dict["error"] as? String
            changed = dict["changed"] as? Bool ?? false
            role = dict["role"] as? String
            name = dict["name"] as? String
            value = dict["value"] as? String
            coveredBy = dict["by"] as? String
            options = dict["options"] as? [String] ?? []
            moved = dict["moved"] as? Bool
            submitted = dict["submitted"] as? Bool ?? false
            keyAction = dict["action"] as? String
            if let p = dict["point"] as? [Double], p.count == 2 { point = CGPoint(x: p[0], y: p[1]) }
            nativeTyping = dict["native"] as? Bool ?? false
            multiline = dict["multiline"] as? Bool ?? false
            if !ok, error == nil, !changed { error = scriptError ?? "no result" }
        }

        fileprivate var point: CGPoint?
        fileprivate var nativeTyping = false
        fileprivate var multiline = false
    }

    private func report(_ body: String, _ args: [String: Any]) async -> ActionReport {
        let result = await engineCall(body, args)
        return ActionReport(result.value, scriptError: result.error)
    }

    // MARK: - Input delivery

    /// How clicks and keystrokes reach the page. `native` sends real
    /// `NSEvent`s through the view's window: the page sees trusted events
    /// (`isTrusted`), a real caret and WebKit's own key handling. `script`
    /// dispatches synthetic DOM events and is the fallback when the view has
    /// no window. Tab always goes through the script engine: native Tab
    /// follows the system Full Keyboard Access setting and skips checkboxes
    /// and buttons by default.
    enum InputMode: Sendable, CaseIterable { case native, script }
    static var inputMode: InputMode = .native

    /// WebKit drops mouse events sent to a window that is not ordered in.
    private var usesNativeInput: Bool { Self.inputMode == .native && webView?.window?.isVisible == true }
    private var eventNumber = 0

    /// Click with hit-testing. When `expect` is set and the element's name
    /// no longer matches it, nothing is clicked and `changed` comes back so
    /// the caller can re-approve.
    func click(id: Int, expect: String?) async -> ActionReport {
        var args: [String: Any] = ["id": id, "native": usesNativeInput]
        if let expect { args["expect"] = expect }
        let result = await report(BrowserPageScripts.click, args)
        if result.ok, let point = result.point { sendClick(atViewport: point) }
        return result
    }

    func type(id: Int, text: String, clear: Bool = true, submit: Bool) async -> ActionReport {
        var result = await report(
            BrowserPageScripts.type,
            ["id": id, "text": text, "clear": clear, "submit": submit, "native": usesNativeInput]
        )
        guard result.ok, result.nativeTyping else { return result }
        beginLiteralTyping()
        defer { endLiteralTyping() }
        let typedText = result.multiline ? text : text.replacingOccurrences(of: "\n", with: " ")
        if typedText.isEmpty {
            if clear { sendKey("Backspace") }
        } else {
            sendText(typedText)
        }
        var finished = await report(BrowserPageScripts.typed, ["id": id, "commit": false])
        let expected = typedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let deadline = Date().addingTimeInterval(1.5)
        while finished.ok, clear, !expected.isEmpty,
            !(finished.value ?? "").contains(String(expected.suffix(40))), Date() < deadline
        {
            try? await Task.sleep(nanoseconds: 50_000_000)
            finished = await report(BrowserPageScripts.typed, ["id": id, "commit": false])
        }
        _ = await report(BrowserPageScripts.typed, ["id": id, "commit": true])
        result.value = finished.value
        if submit {
            sendKey("Enter")
            result.submitted = true
        }
        return result
    }

    /// WebKit rewrites typed keystrokes with the system text substitutions
    /// (smart quotes and dashes, autocorrect, text replacement), so an agent
    /// typing `"x"` would enter `“x”`. They are switched off while the agent
    /// types and restored afterwards. The setting is app-wide in WebKit, so
    /// nested or concurrent typing restores only when the last one ends.
    private static let substitutionKeys = [
        "automaticQuoteSubstitutionEnabled", "automaticDashSubstitutionEnabled",
        "automaticTextReplacementEnabled", "automaticSpellingCorrectionEnabled",
    ]
    private static var literalTypingDepth = 0
    private static var restoredSubstitutions: [String] = []

    private static func supportsSubstitutionKey(_ key: String, on view: NSView) -> Bool {
        let capitalized = key.prefix(1).uppercased() + key.dropFirst()
        return view.responds(to: NSSelectorFromString("is\(capitalized)"))
            && view.responds(to: NSSelectorFromString("set\(capitalized):"))
    }

    private func beginLiteralTyping() {
        Self.literalTypingDepth += 1
        guard Self.literalTypingDepth == 1, let webView else { return }
        for key in Self.substitutionKeys where Self.supportsSubstitutionKey(key, on: webView) {
            guard webView.value(forKey: key) as? Bool == true else { continue }
            webView.setValue(false, forKey: key)
            Self.restoredSubstitutions.append(key)
        }
    }

    private func endLiteralTyping() {
        Self.literalTypingDepth = max(0, Self.literalTypingDepth - 1)
        guard Self.literalTypingDepth == 0 else { return }
        if let webView {
            for key in Self.restoredSubstitutions { webView.setValue(true, forKey: key) }
        }
        Self.restoredSubstitutions = []
    }

    func select(id: Int, option: String) async -> ActionReport {
        await report(BrowserPageScripts.select, ["id": id, "option": option])
    }

    func press(key: String) async -> ActionReport {
        guard usesNativeInput, let native = Self.nativeKey(named: key), native.keyCode != 48 else {
            return await report(BrowserPageScripts.key, ["key": key])
        }
        sendKey(key)
        var result = ActionReport(["ok": true], scriptError: nil)
        result.keyAction = "pressed"
        return result
    }

    private func viewPoint(fromViewport p: CGPoint) -> NSPoint? {
        guard let webView else { return nil }
        let scale = webView.pageZoom * webView.magnification
        let x = p.x * scale
        let y = p.y * scale
        return NSPoint(x: x, y: webView.isFlipped ? y : webView.bounds.height - y)
    }

    /// True while the session delivers its own native events, so a window
    /// that blocks the user's input while the agent drives lets these in.
    private(set) static var isSendingAgentInput = false

    private static func sendAgentEvent(_ event: NSEvent, to window: NSWindow) {
        isSendingAgentInput = true
        defer { isSendingAgentInput = false }
        window.sendEvent(event)
    }

    private func sendClick(atViewport point: CGPoint) {
        guard let webView, let window = webView.window, let local = viewPoint(fromViewport: point) else { return }
        let location = webView.convert(local, to: nil)
        for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            eventNumber += 1
            guard
                let event = NSEvent.mouseEvent(
                    with: type,
                    location: location,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: eventNumber,
                    clickCount: type == .mouseMoved ? 0 : 1,
                    pressure: type == .leftMouseDown ? 1 : 0
                )
            else { continue }
            Self.sendAgentEvent(event, to: window)
        }
    }

    /// A named key (`Enter`, `ArrowDown`, `cmd+a`, a single character) as
    /// characters, key code and modifier flags.
    static func nativeKey(named raw: String) -> (characters: String, keyCode: UInt16, flags: NSEvent.ModifierFlags)? {
        var parts = raw.split(separator: "+", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        if raw.hasSuffix("+") { parts = Array(parts.dropLast(2)) + ["+"] }
        guard let keyName = parts.popLast(), !keyName.isEmpty else { return nil }
        var flags: NSEvent.ModifierFlags = []
        for modifier in parts.map({ $0.lowercased() }) {
            switch modifier {
            case "cmd", "command", "meta": flags.insert(.command)
            case "ctrl", "control": flags.insert(.control)
            case "alt", "option", "opt": flags.insert(.option)
            case "shift": flags.insert(.shift)
            default: return nil
            }
        }
        func scalar(_ value: Int) -> String { String(UnicodeScalar(UInt32(value)).map(Character.init) ?? " ") }
        let named: [String: (String, UInt16)] = [
            "enter": ("\r", 36), "return": ("\r", 36), "tab": ("\t", 48), "escape": ("\u{1b}", 53),
            "esc": ("\u{1b}", 53), "backspace": ("\u{7f}", 51), "delete": (scalar(NSDeleteFunctionKey), 117),
            "arrowup": (scalar(NSUpArrowFunctionKey), 126), "up": (scalar(NSUpArrowFunctionKey), 126),
            "arrowdown": (scalar(NSDownArrowFunctionKey), 125), "down": (scalar(NSDownArrowFunctionKey), 125),
            "arrowleft": (scalar(NSLeftArrowFunctionKey), 123), "left": (scalar(NSLeftArrowFunctionKey), 123),
            "arrowright": (scalar(NSRightArrowFunctionKey), 124), "right": (scalar(NSRightArrowFunctionKey), 124),
            "home": (scalar(NSHomeFunctionKey), 115), "end": (scalar(NSEndFunctionKey), 119),
            "pageup": (scalar(NSPageUpFunctionKey), 116), "pagedown": (scalar(NSPageDownFunctionKey), 121),
            "space": (" ", 49),
        ]
        if let (characters, code) = named[keyName.lowercased()] {
            if [123, 124, 125, 126, 115, 119, 116, 121, 117].contains(code) {
                flags.insert(.function)
                if code >= 123 { flags.insert(.numericPad) }
            }
            return (characters, code, flags)
        }
        guard keyName.count == 1 else { return nil }
        return (flags.contains(.shift) ? keyName.uppercased() : keyName, Self.keyCode(for: keyName), flags)
    }

    /// US-layout virtual key codes for letters and digits; pages that read
    /// `event.code` see the physical key. Other characters use 0.
    private static func keyCode(for character: String) -> UInt16 {
        let codes: [Character: UInt16] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
            "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
            "9": 25, "7": 26, "8": 28, "0": 29, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40,
            "n": 45, "m": 46, " ": 49,
        ]
        guard let c = character.lowercased().first else { return 0 }
        return codes[c] ?? 0
    }

    private func sendKeyEvents(characters: String, keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        guard let webView, let window = webView.window else { return }
        if window.firstResponder !== webView { window.makeFirstResponder(webView) }
        let unmodified = flags.contains(.shift) ? characters.lowercased() : characters
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard
                let event = NSEvent.keyEvent(
                    with: type,
                    location: .zero,
                    modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    characters: characters,
                    charactersIgnoringModifiers: unmodified,
                    isARepeat: false,
                    keyCode: keyCode
                )
            else { continue }
            Self.sendAgentEvent(event, to: window)
        }
    }

    private func sendKey(_ name: String) {
        guard let key = Self.nativeKey(named: name) else { return }
        sendKeyEvents(characters: key.characters, keyCode: key.keyCode, flags: key.flags)
    }

    /// Types text one character at a time; newlines become Return.
    private func sendText(_ text: String) {
        for character in text {
            if character == "\n" || character == "\r\n" {
                sendKeyEvents(characters: "\r", keyCode: 36, flags: [])
                continue
            }
            let s = String(character)
            let upper = s != s.lowercased() && s.count == 1
            sendKeyEvents(characters: s, keyCode: Self.keyCode(for: s), flags: upper ? [.shift] : [])
        }
    }

    func scrollPage(direction: String, id: Int?) async -> ActionReport {
        var args: [String: Any] = ["direction": direction]
        if let id { args["id"] = id }
        return await report(BrowserPageScripts.scroll, args)
    }

    /// Outlines an element for `milliseconds` (0 keeps it until the next
    /// highlight); nil id clears.
    func highlight(id: Int?, milliseconds: Int = 1200) async {
        guard hasNavigated else { return }
        var args: [String: Any] = ["ms": milliseconds]
        if let id { args["id"] = id }
        _ = await engineCall(BrowserPageScripts.highlight, args)
    }

    func pageContains(_ text: String) async -> Bool {
        let result = await engineCall(BrowserPageScripts.findText, ["text": text])
        return result.value?["found"] as? Bool ?? false
    }

    /// Waits for the page to settle after an action: loads finish, DOM
    /// mutations go quiet for `quietMilliseconds`, and fetch/XHR traffic
    /// drains. Bounded by `maxWait` (longer while a navigation is loading).
    func settle(maxWait: TimeInterval = 4, navigationWait: TimeInterval = 15, quietMilliseconds: Int = 300)
        async
    {
        guard webView != nil else { return }
        let start = Date()
        var deadline = start.addingTimeInterval(maxWait)
        let hardDeadline = start.addingTimeInterval(navigationWait)
        try? await Task.sleep(nanoseconds: 120_000_000)
        while Date() < deadline, !Task.isCancelled {
            if isLoading {
                deadline = min(hardDeadline, max(deadline, Date().addingTimeInterval(1.5)))
            } else {
                let quiet = await engineCall(BrowserPageScripts.quiet)
                let ready = quiet.value?["ready"] as? String ?? "loading"
                let sinceMutation = BrowserPageState.int(quiet.value?["sinceMutation"]) ?? 0
                let networkIdle =
                    inFlightRequests == 0 || Date().timeIntervalSince(lastRequestActivity) > 2.5
                if ready != "loading", sinceMutation >= quietMilliseconds, networkIdle { return }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// A downscaled image of the visible page, for the run card and preview.
    func thumbnail(width: CGFloat = 480) async -> NSImage? {
        guard hasNavigated, let webView else { return nil }
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = NSNumber(value: Double(width))
        return try? await webView.takeSnapshot(configuration: config)
    }

    // MARK: - JavaScript evaluation

    /// Box for the non-Sendable JS result crossing the continuation. Both the
    /// completion handler and the awaiting caller are main-actor, so the
    /// transfer is safe in practice; the box just satisfies strict checking.
    private final class JSResultBox: @unchecked Sendable {
        let result: Any?
        let error: String?
        init(result: Any?, error: String?) {
            self.result = result
            self.error = error
        }
    }

    /// Evaluate a script and return the raw result / error message. Async,
    /// main-actor confined — no semaphore.
    func evaluateJavaScript(_ script: String) async -> (result: Any?, error: String?) {
        guard let webView else { return (nil, "Browser session was torn down.") }
        let box: JSResultBox = await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script) { result, error in
                continuation.resume(
                    returning: JSResultBox(result: result, error: error?.localizedDescription)
                )
            }
        }
        return (box.result, box.error)
    }

    // MARK: - Navigation

    func navigate(
        to urlString: String,
        timeout: TimeInterval = 30
    ) async -> (success: Bool, error: String?) {
        guard let webView else { return (false, "Browser session was torn down.") }
        guard let url = URL(string: urlString) else { return (false, "Invalid URL: \(urlString)") }
        if let refusal = Self.navigationRefusalReason(for: url) { return (false, refusal) }

        // A navigate while one is pending would silently orphan the first
        // awaiter; resolve it explicitly before installing the new one.
        resumeNavigation(with: BrowserNavigationSuperseded())
        navigationGeneration += 1
        let generation = navigationGeneration

        let navError: Error? = await withCheckedContinuation { continuation in
            navigationContinuation = continuation
            let request = URLRequest(url: url, timeoutInterval: timeout)
            currentNavigation = webView.load(request)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self,
                    // A stale timer must never fire into a LATER navigation's
                    // continuation — it only times out its own generation.
                    self.navigationGeneration == generation,
                    let pending = self.navigationContinuation
                else { return }
                self.navigationContinuation = nil
                pending.resume(returning: BrowserTimeout())
            }
        }

        if navError is BrowserTimeout {
            return (false, "Navigation timed out after \(Int(timeout)) seconds")
        }
        if navError is BrowserNavigationSuperseded {
            return (false, "Navigation was superseded by a newer navigation.")
        }
        if let blocked = navError as? BrowserNavigationBlocked {
            return (false, blocked.reason)
        }
        if let navError { return (false, navError.localizedDescription) }
        // WebKit can report a finished load while the view is still on the
        // blank initial document (seen when the host refuses the connection).
        if url.scheme != "about", webView.url.map({ $0.scheme == "about" }) ?? true {
            return (false, "The page did not load (\(urlString)).")
        }

        hasNavigated = true
        return (true, nil)
    }

    /// Navigate back in the session's history and wait for the page to settle.
    func goBack() async -> (success: Bool, error: String?) {
        guard let webView else { return (false, "Browser session was torn down.") }
        guard hasNavigated else { return (false, "No page loaded. Call browser_navigate first.") }
        guard webView.canGoBack else { return (false, "No back history in this session.") }
        webView.goBack()
        try? await Task.sleep(nanoseconds: 300_000_000)
        await settle(maxWait: 10)
        return (true, nil)
    }

    private struct BrowserTimeout: Error {}
    private struct BrowserNavigationSuperseded: Error {}
    struct BrowserNavigationBlocked: Error {
        let reason: String
    }

    // MARK: - Properties

    var currentURL: String? { webView?.url?.absoluteString }
    var currentTitle: String? { webView?.title }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        // Scheme policy applies to EVERY load — tool navigations, redirects,
        // JS-driven navigation, and clicked links (main frame and subframes).
        if let reason = Self.navigationRefusalReason(for: navigationAction.request.url) {
            decisionHandler(.cancel)
            if navigationAction.targetFrame?.isMainFrame != false {
                resumeNavigation(with: BrowserNavigationBlocked(reason: reason))
            }
            return
        }
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        // Non-renderable responses are file downloads; unsupported for now —
        // fail with a typed reason instead of silently doing nothing.
        guard navigationResponse.canShowMIMEType else {
            decisionHandler(.cancel)
            if navigationResponse.isForMainFrame {
                let mime =
                    (navigationResponse.response as? HTTPURLResponse)?
                    .value(forHTTPHeaderField: "Content-Type") ?? "unknown type"
                resumeNavigation(
                    with: BrowserNavigationBlocked(
                        reason:
                            "The page responded with a file download (\(mime)). Downloads aren't supported in the agent browser."
                    )
                )
            }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        documentGeneration += 1
        inFlightRequests = 0
        hasNavigated = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard belongsToPendingNavigate(navigation) else { return }
        resumeNavigation(with: nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard belongsToPendingNavigate(navigation) else { return }
        resumeNavigation(with: error)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        guard belongsToPendingNavigate(navigation) else { return }
        resumeNavigation(with: error)
    }

    /// A superseded load's terminal callback (e.g. the -999 cancellation
    /// WebKit fires when a new load replaces a provisional one) carries the
    /// OLD `WKNavigation` and must not resolve the pending navigate's
    /// continuation. Callbacks with a nil navigation are accepted — better a
    /// resolved awaiter than a hang.
    private func belongsToPendingNavigate(_ navigation: WKNavigation?) -> Bool {
        guard let currentNavigation, let navigation else { return true }
        return navigation === currentNavigation
    }

    private func resumeNavigation(with error: Error?) {
        guard let continuation = navigationContinuation else { return }
        navigationContinuation = nil
        currentNavigation = nil
        continuation.resume(returning: error)
    }

    // MARK: - WKUIDelegate (new windows / uploads)

    /// `target="_blank"` links and `window.open` land here. There are no tabs
    /// in the agent browser, so load the request in the SAME webview (subject
    /// to the scheme policy) — without this, new-window links silently no-op.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url,
            Self.navigationRefusalReason(for: url) == nil
        {
            webView.load(navigationAction.request)
        }
        return nil
    }

    /// File inputs can't hand the page local files (that would be a local-file
    /// exfiltration channel); decline the chooser but record it so the model
    /// sees why the upload did nothing.
    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void
    ) {
        dialogNotes.append("the page opened a file picker; uploads aren't supported, so it was closed")
        completionHandler(nil)
    }

    // MARK: - Dialogs

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable () -> Void
    ) {
        dialogNotes.append("the page showed an alert, which was dismissed: \"\(Self.clip(message))\"")
        completionHandler()
    }

    private static func clip(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > 200 ? String(flat.prefix(199)) + "…" : flat
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        if let approver = dialogApprover {
            Task { @MainActor [weak self] in
                let accepted = await approver(message)
                self?.dialogNotes.append(
                    "the page asked \"\(Self.clip(message))\" and it was \(accepted ? "confirmed" : "cancelled")"
                )
                completionHandler(accepted)
            }
            return
        }
        dialogNotes.append("the page asked \"\(Self.clip(message))\" and it was confirmed")
        completionHandler(true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        dialogNotes.append("the page asked for text input (\"\(Self.clip(prompt))\"), which was dismissed")
        completionHandler(nil)
    }
}

/// Receives the page-world request counter's messages. Holds the session
/// weakly: `WKUserContentController` retains its handlers.
@MainActor
private final class BrowserActivityRelay: NSObject, WKScriptMessageHandler {
    weak var session: BrowserSession?

    init(session: BrowserSession) {
        self.session = session
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let delta = (message.body as? NSNumber)?.intValue, delta == 1 || delta == -1 else { return }
        session?.noteRequestActivity(delta)
    }
}
