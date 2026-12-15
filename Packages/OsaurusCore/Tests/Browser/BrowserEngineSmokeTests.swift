//
//  BrowserEngineSmokeTests.swift
//  OsaurusCore — Native Browser Use
//
//  The page engine against real WebKit: each fixture in
//  Packages/OsaurusEvals/Fixtures/BrowserPages is served over loopback HTTP
//  and driven through `BrowserSession`'s isolated-world engine, then the
//  page's own state is read back. Same gate as the other WebKit suites:
//  xcodebuild, or `OSAURUS_BROWSER_TESTS=1 swift test`.
//

import AppKit
import Foundation
import Testing
import WebKit

@testable import OsaurusCore

private var webKitTestsEnabled: Bool {
    let env = ProcessInfo.processInfo.environment
    return env["XCTestBundlePath"] != nil || env["OSAURUS_BROWSER_TESTS"] == "1"
}

/// Packages/OsaurusEvals/Fixtures/BrowserPages, found from this file.
let browserFixturePagesDirectory: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // Browser
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // OsaurusCore
    .deletingLastPathComponent()  // Packages
    .appendingPathComponent("OsaurusEvals/Fixtures/BrowserPages", isDirectory: true)

@MainActor
@Suite(.serialized, .enabled(if: webKitTestsEnabled))
struct BrowserEngineSmokeTests {

    private struct Harness {
        let session: BrowserSession
        let base: URL

        func open(_ page: String) async throws -> BrowserPageState {
            let result = await session.navigate(to: base.appendingPathComponent(page).absoluteString)
            #expect(result.success, "navigate \(page): \(result.error ?? "")")
            await session.settle()
            return try await look()
        }

        func look() async throws -> BrowserPageState {
            let observed = await session.observe()
            return try #require(observed.state, "observe failed: \(observed.error ?? "")")
        }

        func control(_ state: BrowserPageState, named name: String, role: String? = nil) throws
            -> BrowserPageState.Control
        {
            try #require(
                state.controls.first {
                    $0.name.localizedCaseInsensitiveContains(name) && (role == nil || $0.role == role)
                },
                "no control named \(name) in:\n\(BrowserStateFormatter.render(state, budget: 8000))"
            )
        }

        func text(_ state: BrowserPageState) -> String {
            BrowserStateFormatter.render(state, budget: 20_000)
        }
    }

    private func withHarness(
        _ mode: BrowserSession.InputMode = .native,
        _ body: (Harness) async throws -> Void
    ) async throws {
        let previousMode = BrowserSession.inputMode
        BrowserSession.inputMode = mode
        let server = try BrowserFixtureServer(root: browserFixturePagesDirectory)
        let base = try await server.start()
        let catalogDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-engine-smoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: catalogDir, withIntermediateDirectories: true)
        let previousCatalogDir = BrowserSessionCatalog.overrideDirectory
        BrowserSessionCatalog.overrideDirectory = catalogDir
        BrowserSessionCatalog.resetCacheForTests()
        let agentId = UUID()
        let session = BrowserSessionManager.shared.session(for: agentId)
        // Pinned like a live run, so another suite's idle reap can't close it.
        BrowserSessionManager.shared.beginRun(for: agentId)
        do {
            try await body(Harness(session: session, base: base))
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()

        func cleanup() async {
            server.stop()
            BrowserSessionManager.shared.endRun(for: agentId)
            await BrowserSessionManager.shared.resetSession(for: agentId)
            BrowserSessionCatalog.overrideDirectory = previousCatalogDir
            BrowserSessionCatalog.resetCacheForTests()
            BrowserSession.inputMode = previousMode
        }
    }

    @Test func pageViewListsHeadingsTextAndControlsInOrder() async throws {
        try await withHarness { h in
            let state = try await h.open("disabled-submit.html")
            let view = h.text(state)
            #expect(view.hasPrefix("[page] Newsletter | http://127.0.0.1:"))
            let heading = try #require(view.range(of: "## Join the newsletter"))
            let email = try #require(view.range(of: "textbox \"Email\" = \"\" required"))
            let terms = try #require(view.range(of: "checkbox \"I agree to the terms\" unchecked required"))
            let send = try #require(view.range(of: "button \"Subscribe\" disabled"))
            #expect(heading.lowerBound < email.lowerBound && email.lowerBound < terms.lowerBound)
            #expect(terms.lowerBound < send.lowerBound)
            #expect(!view.contains("Email Email"), "a label's text is the control's name, not repeated text")
        }
    }

    @Test func idsAreStableWithinADocumentAndNeverReusedAfterNavigation() async throws {
        try await withHarness { h in
            let first = try await h.open("div-button.html")
            let again = try await h.look()
            #expect(first.controls.map(\.id) == again.controls.map(\.id))
            #expect(again.controls.allSatisfy { !$0.isNew })
            let maxFirst = first.controls.map(\.id).max() ?? 0
            let next = try await h.open("confirm-delete.html")
            #expect(next.controls.allSatisfy { $0.id > maxFirst }, "ids must not be reused across documents")
            let stale = await h.session.click(id: maxFirst, expect: nil)
            #expect(stale.error == "gone")
        }
    }

    @Test(arguments: BrowserSession.InputMode.allCases)
    func reactStyleControlledInputUpdatesAppState(mode: BrowserSession.InputMode) async throws {
        try await withHarness(mode) { h in
            let state = try await h.open("react-input.html")
            let field = try h.control(state, named: "Full name")
            let typed = await h.session.type(id: field.id, text: "Ada Lovelace", submit: false)
            #expect(typed.ok, "\(typed.error ?? "")")
            #expect(typed.value == "Ada Lovelace")
            await h.session.settle()
            let after = try await h.look()
            #expect(h.text(after).contains("Saved name: Ada Lovelace"), "\(h.text(after))")
            let go = try h.control(after, named: "Continue")
            #expect(!go.states.contains("disabled"))
            _ = await h.session.click(id: go.id, expect: go.name)
            await h.session.settle()
            #expect(h.text(try await h.look()).contains("Welcome, Ada Lovelace!"))
        }
    }

    @Test(arguments: BrowserSession.InputMode.allCases)
    func pointerDownMenuOpensAndNewItemsAreMarked(mode: BrowserSession.InputMode) async throws {
        try await withHarness(mode) { h in
            let state = try await h.open("pointer-menu.html")
            let account = try h.control(state, named: "Account")
            #expect(account.states.contains("collapsed"))
            #expect(state.controls.first { $0.name == "Billing" } == nil, "closed menu items are hidden")
            let clicked = await h.session.click(id: account.id, expect: account.name)
            #expect(clicked.ok)
            await h.session.settle()
            let open = try await h.look()
            let billing = try h.control(open, named: "Billing", role: "menuitem")
            #expect(billing.isNew, "items that appeared since the last look are starred")
            #expect(BrowserStateFormatter.line(for: billing).hasPrefix("*["))
            _ = await h.session.click(id: billing.id, expect: billing.name)
            await h.session.settle()
            #expect(h.text(try await h.look()).contains("Opened Billing"))
        }
    }

    @Test(arguments: BrowserSession.InputMode.allCases)
    func divWithAClickListenerIsAClickableControl(mode: BrowserSession.InputMode) async throws {
        try await withHarness(mode) { h in
            let state = try await h.open("div-button.html")
            let save = try h.control(state, named: "Save draft", role: "clickable")
            _ = await h.session.click(id: save.id, expect: save.name)
            await h.session.settle()
            #expect(h.text(try await h.look()).contains("Draft saved"))
        }
    }

    @Test(arguments: BrowserSession.InputMode.allCases)
    func customAutocompleteSuggestionsCanBePicked(mode: BrowserSession.InputMode) async throws {
        try await withHarness(mode) { h in
            let state = try await h.open("autocomplete.html")
            let city = try h.control(state, named: "Destination city")
            #expect(city.role == "combobox")
            _ = await h.session.type(id: city.id, text: "Pr", submit: false)
            await h.session.settle()
            let open = try await h.look()
            let prague = try h.control(open, named: "Prague", role: "option")
            #expect(prague.isNew)
            _ = await h.session.click(id: prague.id, expect: prague.name)
            await h.session.settle()
            #expect(h.text(try await h.look()).contains("Destination: Prague"))
        }
    }

    @Test(arguments: BrowserSession.InputMode.allCases)
    func clickOnACoveredTargetNamesTheCover(mode: BrowserSession.InputMode) async throws {
        try await withHarness(mode) { h in
            let state = try await h.open("cookie-banner.html")
            let download = try h.control(state, named: "Download report")
            let blocked = await h.session.click(id: download.id, expect: download.name)
            #expect(blocked.error == "covered")
            let accept = try h.control(state, named: "Accept cookies")
            #expect(blocked.coveredBy?.contains("[\(accept.id)]") == true, "\(blocked.coveredBy ?? "nil")")
            #expect(blocked.coveredBy?.contains("Accept cookies") == true)
            _ = await h.session.click(id: accept.id, expect: accept.name)
            await h.session.settle()
            let ok = await h.session.click(id: download.id, expect: download.name)
            #expect(ok.ok, "\(ok.error ?? "")")
            await h.session.settle()
            #expect(h.text(try await h.look()).contains("Report downloaded"))
        }
    }

    @Test(arguments: BrowserSession.InputMode.allCases)
    func confirmDialogsGoThroughTheApproverAndAreReported(mode: BrowserSession.InputMode) async throws {
        try await withHarness(mode) { h in
            var asked: [String] = []
            h.session.dialogApprover = { message in
                asked.append(message)
                return false
            }
            defer { h.session.dialogApprover = nil }
            let state = try await h.open("confirm-delete.html")
            let remove = try h.control(state, named: "Remove file")
            _ = await h.session.click(id: remove.id, expect: remove.name)
            await h.session.settle()
            #expect(asked == ["Delete old-notes.txt permanently?"])
            #expect(h.text(try await h.look()).contains("File kept"))
            #expect(h.session.drainDialogNotes().first?.contains("was cancelled") == true)

            h.session.dialogApprover = { _ in true }
            _ = await h.session.click(id: remove.id, expect: remove.name)
            await h.session.settle()
            #expect(h.text(try await h.look()).contains("File deleted"))
        }
    }

    @Test(arguments: BrowserSession.InputMode.allCases)
    func disabledSubmitEnablesOnceTheFormIsValidAndSubmitsThroughTheApp(mode: BrowserSession.InputMode) async throws {
        try await withHarness(mode) { h in
            let state = try await h.open("disabled-submit.html")
            let send = try h.control(state, named: "Subscribe")
            #expect(await h.session.click(id: send.id, expect: send.name).error == "disabled")
            let email = try h.control(state, named: "Email")
            _ = await h.session.type(id: email.id, text: "ada@example.com", submit: false)
            let terms = try h.control(state, named: "I agree")
            _ = await h.session.click(id: terms.id, expect: terms.name)
            await h.session.settle()
            let ready = try await h.look()
            #expect(try h.control(ready, named: "I agree").states.contains("checked"))
            #expect(!(try h.control(ready, named: "Subscribe").states.contains("disabled")))
            let submitted = await h.session.type(id: email.id, text: "ada@example.com", submit: true)
            #expect(submitted.submitted)
            await h.session.settle()
            #expect(h.text(try await h.look()).contains("Subscribed ada@example.com"))
        }
    }

    @Test(arguments: BrowserSession.InputMode.allCases)
    func settleWaitsForDelayedSPAContent(mode: BrowserSession.InputMode) async throws {
        try await withHarness(mode) { h in
            let state = try await h.open("spa-delay.html")
            let load = try h.control(state, named: "Show results")
            _ = await h.session.click(id: load.id, expect: load.name)
            let started = Date()
            await h.session.settle()
            let view = h.text(try await h.look())
            #expect(
                view.contains("Result 1") && view.contains("Result 3"),
                "settle returned before the fetch landed:\n\(view)"
            )
            #expect(Date().timeIntervalSince(started) < 4)
        }
    }

    @Test(arguments: BrowserSession.InputMode.allCases)
    func scrollingLoadsMoreOfALazyList(mode: BrowserSession.InputMode) async throws {
        try await withHarness(mode) { h in
            let state = try await h.open("lazy-list.html")
            #expect(state.screens > 1)
            #expect(!h.text(state).contains("Item 25"))
            for _ in 0 ..< 4 {
                _ = await h.session.scrollPage(direction: "down", id: nil)
                await h.session.settle()
            }
            let view = h.text(try await h.look())
            #expect(view.contains("Item 25"), "\(view)")
        }
    }

    @Test(arguments: BrowserSession.InputMode.allCases)
    func openShadowRootsAndSlotsAreRead(mode: BrowserSession.InputMode) async throws {
        try await withHarness(mode) { h in
            let state = try await h.open("shadow.html")
            #expect(h.text(state).contains("Codes are case-sensitive."))
            let code = try h.control(state, named: "Coupon code")
            _ = await h.session.type(id: code.id, text: "SPRING10", submit: false)
            let apply = try h.control(state, named: "Apply")
            _ = await h.session.click(id: apply.id, expect: apply.name)
            await h.session.settle()
            #expect(h.text(try await h.look()).contains("Applied SPRING10"))
        }
    }

    @Test(arguments: BrowserSession.InputMode.allCases)
    func sameOriginIframeControlsAreReachable(mode: BrowserSession.InputMode) async throws {
        try await withHarness(mode) { h in
            let state = try await h.open("iframe.html")
            let holder = try h.control(state, named: "Name on card")
            _ = await h.session.type(id: holder.id, text: "Ada", submit: false)
            let pay = try h.control(state, named: "Pay now")
            let clicked = await h.session.click(id: pay.id, expect: pay.name)
            #expect(clicked.ok, "\(clicked.error ?? "")")
            await h.session.settle()
            #expect(h.text(try await h.look()).contains("Paid as Ada"))
        }
    }

    @Test func clickRefusesWhenTheApprovedLabelChanged() async throws {
        try await withHarness { h in
            let state = try await h.open("div-button.html")
            let save = try h.control(state, named: "Save draft")
            let report = await h.session.click(id: save.id, expect: "Publish")
            #expect(report.changed)
            #expect(report.name == "Save draft")
            #expect(h.text(try await h.look()).contains("Not saved"), "nothing may be clicked on a label mismatch")
        }
    }

    @Test(arguments: BrowserSession.InputMode.allCases)
    func selectMatchesByLabelAndListsOptionsOnAMiss(mode: BrowserSession.InputMode) async throws {
        try await withHarness(mode) { h in
            let html = """
                <!DOCTYPE html><html><head><title>Ship</title></head><body>
                <label>Country <select id="c"><option value="">Choose</option><option value="us">United States</option>
                <option value="ca">Canada</option></select></label><p id="r"></p>
                <script>document.getElementById('c').addEventListener('change', e => { document.getElementById('r').textContent = 'Ship to ' + e.target.value; });</script>
                </body></html>
                """
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("osu-select-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(html.utf8).write(to: dir.appendingPathComponent("select.html"))
            let server = try BrowserFixtureServer(root: dir)
            let base = try await server.start()
            defer { server.stop() }
            _ = await h.session.navigate(to: base.appendingPathComponent("select.html").absoluteString)
            await h.session.settle()
            let state = try await h.look()
            let country = try h.control(state, named: "Country", role: "select")
            #expect(BrowserStateFormatter.line(for: country).contains("options: Choose | United States | Canada"))
            let miss = await h.session.select(id: country.id, option: "Mexico")
            #expect(miss.error == "no such option")
            #expect(miss.options.contains("Canada"))
            let hit = await h.session.select(id: country.id, option: "canada")
            #expect(hit.ok && hit.value == "Canada")
            #expect(h.text(try await h.look()).contains("Ship to ca"))
        }
    }

    @Test(arguments: BrowserSession.InputMode.allCases)
    func passwordFieldsAreRefusedAndMasked(mode: BrowserSession.InputMode) async throws {
        try await withHarness(mode) { h in
            let html = """
                <!DOCTYPE html><html><head><title>Login</title></head><body>
                <label>Password <input id="p" type="password" value="hunter2"></label></body></html>
                """
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("osu-pw-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(html.utf8).write(to: dir.appendingPathComponent("login.html"))
            let server = try BrowserFixtureServer(root: dir)
            let base = try await server.start()
            defer { server.stop() }
            _ = await h.session.navigate(to: base.appendingPathComponent("login.html").absoluteString)
            let state = try await h.look()
            let field = try h.control(state, named: "Password", role: "password")
            #expect(!h.text(state).contains("hunter2"))
            #expect(await h.session.type(id: field.id, text: "x", submit: false).error == "password")
        }
    }

    @Test func pageScriptsCannotSeeTheEngine() async throws {
        try await withHarness { h in
            _ = try await h.open("div-button.html")
            let probe = await h.session.evaluateJavaScript("typeof window.__osu + '|' + typeof globalThis.__osu")
            #expect(probe.result as? String == "undefined|undefined")
        }
    }

    /// Sessions are parented in the hidden host window from creation. The
    /// visibility WebKit reports there needs a running NSApplication, which
    /// this harness only has once it is launched as an accessory app.
    @Test func sessionsLiveInTheHiddenHostWindow() async throws {
        try await withHarness { h in
            _ = try await h.open("div-button.html")
            let webView = try #require(h.session.liveWebView)
            let window = try #require(webView.window, "sessions are hosted from creation")
            #expect(window.alphaValue == 0)
            #expect(window.ignoresMouseEvents)
            #expect(window.sharingType == .none)
            NSApplication.shared.setActivationPolicy(.accessory)
            NSApplication.shared.finishLaunching()
            try await Task.sleep(nanoseconds: 600_000_000)
            let probe = try? await h.session.liveWebView?.callAsyncJavaScript(
                """
                return await new Promise(r => { let done = false;
                  requestAnimationFrame(() => { done = true; r(document.visibilityState + '|raf'); });
                  setTimeout(() => { if (!done) r(document.visibilityState + '|noraf'); }, 600); });
                """,
                arguments: [:],
                in: nil,
                contentWorld: .page
            )
            print(
                "HOST-VISIBILITY \(probe as? String ?? "error") occlusion=\(window.occlusionState.contains(.visible))"
            )
        }
    }

    /// Popups open from a click, on top of the page that opened them.
    @Test(arguments: BrowserSession.InputMode.allCases)
    func popupsOpenOnTopOfTheirPage(mode: BrowserSession.InputMode) async throws {
        try await withHarness(mode) { h in
            let state = try await h.open("popup.html")
            let open = try h.control(state, named: "Open the editor")
            _ = await h.session.click(id: open.id, expect: open.name)
            await h.session.settle()
            let after = try await h.look()
            #expect(after.title == "Editor", "popup did not open: \(after.title)")
            #expect(h.session.openPageCount == 2)
        }
    }

    @Test func nativeClicksAndKeysAreTrusted() async throws {
        try await withHarness(.native) { h in
            let state = try await h.open("div-button.html")
            _ = await h.session.evaluateJavaScript(
                "window.__trust = []; document.addEventListener('click', e => __trust.push(e.isTrusted), true);"
            )
            let save = try h.control(state, named: "Save draft")
            _ = await h.session.click(id: save.id, expect: save.name)
            await h.session.settle()
            let trust = await h.session.evaluateJavaScript("JSON.stringify(window.__trust)")
            #expect(trust.result as? String == "[true]", "\(String(describing: trust))")
        }
    }

    @Test func nativeKeysMoveFocusAndSubmitForms() async throws {
        try await withHarness(.native) { h in
            let state = try await h.open("disabled-submit.html")
            let email = try h.control(state, named: "Email")
            _ = await h.session.type(id: email.id, text: "ada@example.com", submit: false)
            _ = await h.session.press(key: "Tab")
            _ = await h.session.press(key: "Space")
            await h.session.settle()
            let ready = try await h.look()
            #expect(try h.control(ready, named: "I agree").states.contains("checked"), "Tab then Space checks the box")
            _ = await h.session.press(key: "Enter")
            await h.session.settle()
            #expect(h.text(try await h.look()).contains("Subscribed ada@example.com"))
        }
    }

    /// The preview shows the live view scaled down by giving its container
    /// a smaller frame than its bounds. The page keeps its 1280-wide
    /// viewport and native clicks still land on target.
    @Test func scaledHostKeepsTheViewportAndClickMapping() async throws {
        try await withHarness(.native) { h in
            let state = try await h.open("div-button.html")
            let webView = try #require(h.session.liveWebView)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 480, height: 300),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 300))
            container.setBoundsSize(BrowserSession.viewportSize)
            window.contentView = container
            webView.removeFromSuperview()
            webView.frame = NSRect(origin: .zero, size: BrowserSession.viewportSize)
            container.addSubview(webView)
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderBack(nil)
            defer {
                webView.removeFromSuperview()
                window.orderOut(nil)
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            let width = await h.session.evaluateJavaScript("window.innerWidth")
            #expect((width.result as? NSNumber)?.intValue == 1280)
            let save = try h.control(state, named: "Save draft")
            _ = await h.session.click(id: save.id, expect: save.name)
            await h.session.settle()
            #expect(h.text(try await h.look()).contains("Draft saved"))
            let image = await h.session.thumbnail(width: 480)
            #expect(image != nil)
        }
    }

    @Test func nativeKeyNamesParse() {
        #expect(BrowserSession.nativeKey(named: "Enter")?.keyCode == 36)
        #expect(BrowserSession.nativeKey(named: "cmd+a")?.flags.contains(.command) == true)
        #expect(BrowserSession.nativeKey(named: "cmd+a")?.keyCode == 0)
        #expect(BrowserSession.nativeKey(named: "shift+Tab")?.flags.contains(.shift) == true)
        #expect(BrowserSession.nativeKey(named: "ctrl++")?.characters == "+")
        #expect(BrowserSession.nativeKey(named: "ArrowDown")?.flags.contains(.function) == true)
        #expect(BrowserSession.nativeKey(named: "hyper+x") == nil)
        #expect(BrowserSession.nativeKey(named: "F13") == nil)
    }
}
