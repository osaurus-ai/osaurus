//
//  BrowserPreviewWindowTests.swift
//  OsaurusCore — Native Browser Use
//
//  The preview window against real WebKit: it shows the session's own view,
//  drops the user's input while the agent drives and lets the agent's
//  through, hands the page over and back, and follows the run's lifecycle.
//  Runs under xcodebuild or with OSAURUS_BROWSER_TESTS=1.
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

@MainActor
struct BrowserPreviewAddressTests {
    @Test func theAddressFieldTakesURLsHostsAndSearches() {
        #expect(
            BrowserPreviewWindow.url(forAddress: "https://example.com/a")?.absoluteString == "https://example.com/a"
        )
        #expect(BrowserPreviewWindow.url(forAddress: "example.com")?.absoluteString == "https://example.com")
        let search = BrowserPreviewWindow.url(forAddress: "osaurus browser")
        #expect(search?.host == "www.google.com")
        #expect(search?.query == "q=osaurus%20browser")
    }

    @Test func theWorkerProfileIsNamedForWhatItIs() {
        #expect(BrowserSessionManager.agentName(for: BuiltInWorker.browser.agentId) == "Browser (built-in)")
        #expect(BrowserSessionManager.agentName(for: Agent.defaultId) == "Osaurus")
    }
}

@MainActor
@Suite(.serialized, .enabled(if: webKitTestsEnabled))
struct BrowserPreviewWindowTests {
    private final class StopFlag: @unchecked Sendable {
        var isOn = false
    }

    @MainActor
    private struct Harness {
        let agentId: UUID
        let session: BrowserSession
        let executor: BrowserToolExecutor
        let base: URL
        let toolCallId: String
        let stop: StopFlag

        func call(_ name: String, _ args: [String: Any] = [:]) async -> String {
            let data = try! JSONSerialization.data(withJSONObject: args)
            return await executor.execute(name: "browser_" + name, argumentsJSON: String(data: data, encoding: .utf8)!)
        }

        func open(_ page: String) async -> String {
            await call("navigate", ["url": base.appendingPathComponent(page).absoluteString])
        }

        func beginRun() -> BrowserRunPresence {
            BrowserRunPresenceRegistry.shared.begin(id: toolCallId, hostToolCallId: toolCallId, agentId: agentId)
        }

        func window() throws -> BrowserPreviewWindow {
            try #require(BrowserPreviewWindow.window(for: agentId))
        }
    }

    private func withHarness(_ body: (Harness) async throws -> Void) async throws {
        let server = try BrowserFixtureServer(root: browserFixturePagesDirectory)
        let base = try await server.start()
        let catalogDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: catalogDir, withIntermediateDirectories: true)
        let previousCatalogDir = BrowserSessionCatalog.overrideDirectory
        BrowserSessionCatalog.overrideDirectory = catalogDir
        BrowserSessionCatalog.resetCacheForTests()
        let suite = "osaurus-preview-tests-\(UUID().uuidString)"
        let previousDefaults = BrowserPreviewWindow.defaults
        BrowserPreviewWindow.defaults = UserDefaults(suiteName: suite)!

        let agentId = UUID()
        let toolCallId = "preview-\(UUID().uuidString)"
        let stop = StopFlag()
        let executor = BrowserToolExecutor(
            agentId: agentId,
            toolCallId: toolCallId,
            gate: BrowserGate(policy: .defaultPolicy),
            isInterrupted: { stop.isOn },
            confirm: { _ in true },
            askUser: { _ in .completed }
        )
        let session = BrowserSessionManager.shared.session(for: agentId)
        BrowserSessionManager.shared.beginRun(for: agentId)
        let harness = Harness(
            agentId: agentId,
            session: session,
            executor: executor,
            base: base,
            toolCallId: toolCallId,
            stop: stop
        )
        func cleanup() async {
            BrowserPreviewWindow.close(for: agentId)
            if let presence = BrowserRunPresenceRegistry.shared.presence(id: toolCallId), presence.isLive {
                BrowserRunPresenceRegistry.shared.end(presence)
            }
            await executor.finish()
            server.stop()
            BrowserSessionManager.shared.handBack(agentId: agentId)
            BrowserSessionManager.shared.endRun(for: agentId)
            await BrowserSessionManager.shared.resetSession(for: agentId)
            BrowserPreviewWindow.defaults.removePersistentDomain(forName: suite)
            BrowserPreviewWindow.defaults = previousDefaults
            BrowserSessionCatalog.overrideDirectory = previousCatalogDir
            BrowserSessionCatalog.resetCacheForTests()
        }
        do {
            try await body(harness)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    private func eventually(_ condition: () -> Bool) async {
        for _ in 0 ..< 50 where !condition() {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// A click from the user, not the session: sent straight to the panel.
    private func userClick(_ window: BrowserPreviewWindow) throws {
        let page = try #require(window.panel.pageView)
        let location = page.convert(NSPoint(x: 640, y: 400), to: nil)
        for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            let event = try #require(
                NSEvent.mouseEvent(
                    with: type,
                    location: location,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.panel.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: type == .mouseMoved ? 0 : 1,
                    pressure: type == .leftMouseDown ? 1 : 0
                )
            )
            window.panel.sendEvent(event)
        }
    }

    private func pageDowns(_ h: Harness) async -> Int {
        (await h.session.evaluateJavaScript("window.__downs || 0").result as? NSNumber)?.intValue ?? -1
    }

    // MARK: - Watching

    @Test func watchingShowsTheSessionsOwnViewAndOnlyTheAgentCanClick() async throws {
        try await withHarness { h in
            let view = await h.open("div-button.html")
            _ = h.beginRun()
            let window = try #require(BrowserPreviewWindow.show(agentId: h.agentId))
            let webView = try #require(h.session.liveWebView)
            #expect(webView.window === window.panel, "the panel shows the session's own view")
            #expect(window.model.mode == .watching)
            #expect(window.panel.blocksPageInput)
            #expect(window.panel.frame.width < 800, "watching is a small panel")
            try await Task.sleep(nanoseconds: 300_000_000)
            let width = await h.session.evaluateJavaScript("window.innerWidth")
            #expect((width.result as? NSNumber)?.intValue == 1280, "the page keeps its layout when scaled")

            _ = await h.session.evaluateJavaScript(
                "window.__downs = 0; document.addEventListener('mousedown', () => window.__downs++, true);"
            )
            try userClick(window)
            #expect(await pageDowns(h) == 0, "the user's click is dropped while the agent drives")

            let save = try #require(
                view.split(separator: "\n").first { $0.contains("\"Save draft\"") }
                    .flatMap { line in Int(line.drop { $0 != "[" }.dropFirst().prefix { $0.isNumber }) }
            )
            let result = await h.call("click", ["id": save])
            #expect(result.contains("Draft saved"), "the agent's click still lands: \(result)")
        }
    }

    // MARK: - Take Over

    @Test func takeOverHandsThePageToTheUserAndResumeGivesItBack() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            _ = h.beginRun()
            let window = try #require(BrowserPreviewWindow.show(agentId: h.agentId))
            let small = window.panel.frame
            _ = await h.session.evaluateJavaScript(
                "window.__downs = 0; document.addEventListener('mousedown', () => window.__downs++, true);"
            )

            window.takeOver()
            #expect(BrowserSessionManager.shared.isHeldByUser(h.agentId))
            #expect(window.model.mode == .userControl)
            #expect(!window.panel.blocksPageInput)
            #expect(window.panel.frame.width > small.width, "the window grows for the user")
            try userClick(window)
            #expect(await pageDowns(h) == 1, "the user's click reaches the page")

            window.resume()
            #expect(!BrowserSessionManager.shared.isHeldByUser(h.agentId))
            #expect(window.model.mode == .watching)
            #expect(window.panel.blocksPageInput)
            #expect(window.panel.frame == small, "it goes back where it was")
        }
    }

    @Test func stopFromTheWindowEndsAPausedRun() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            let presence = h.beginRun()
            let token = InterruptToken()
            SubagentInterruptCenter.shared.register(token, for: presence.id)
            defer { SubagentInterruptCenter.shared.unregister(presence.id) }
            let window = try #require(BrowserPreviewWindow.show(agentId: h.agentId))
            window.takeOver()

            window.stop()
            #expect(token.isInterrupted)
            #expect(!BrowserSessionManager.shared.isHeldByUser(h.agentId))
            #expect(window.model.isStopping)
        }
    }

    @Test func anActionWaitingOnTakeOverIsNotRunAfterStop() async throws {
        try await withHarness { h in
            let view = await h.open("div-button.html")
            let save = try #require(
                view.split(separator: "\n").first { $0.contains("\"Save draft\"") }
                    .flatMap { line in Int(line.drop { $0 != "[" }.dropFirst().prefix { $0.isNumber }) }
            )
            BrowserSessionManager.shared.takeOver(agentId: h.agentId)
            let stop = h.stop
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)
                stop.isOn = true
            }
            let result = await h.call("click", ["id": save])
            #expect(result == "click failed: the user stopped the run", "\(result)")
            let saved = await h.session.evaluateJavaScript("document.body.innerText.includes('Draft saved')")
            #expect(saved.result as? Bool == false, "the pending click never ran")
        }
    }

    // MARK: - Asking the user

    @Test func askingBringsTheWindowWithTheReasonAndDoneContinues() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            _ = h.beginRun()
            let agentId = h.agentId
            let wait = Task { @MainActor in
                await BrowserSessionManager.shared.handToUser(agentId: agentId, reason: "Sign in to example")
            }
            await eventually { BrowserPreviewWindow.window(for: agentId)?.handoff != nil }
            let window = try h.window()
            #expect(window.model.mode == .asking(reason: "Sign in to example"))
            #expect(!window.panel.blocksPageInput, "the user can use the page")
            #expect(window.panel.isVisible)
            let asking = window.panel.frame

            window.handoff?.resolve(.completed)
            #expect(await wait.value == .completed)
            #expect(BrowserPreviewWindow.isOpen(for: agentId), "the window stays open after the question")
            #expect(window.model.mode == .watching)
            #expect(window.panel.frame.width < asking.width, "it shrinks back to the panel it opened as")
        }
    }

    @Test func aQuestionIsAlsoAnAttentionItemThatOpensTheBrowser() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            _ = h.beginRun()
            let agentId = h.agentId
            let wait = Task { @MainActor in
                await BrowserSessionManager.shared.handToUser(agentId: agentId, reason: "Sign in to example")
            }
            await eventually { BrowserPreviewWindow.window(for: agentId)?.handoff != nil }
            let item = try #require(
                AttentionCenter.shared.pending.first { $0.kind == .browserHandoff && $0.body == "Sign in to example" }
            )
            #expect(item.link == .browser(agentId: agentId))
            #expect(item.kind.isBlocking)
            #expect(item.actions.contains(.open) && item.actions.contains(.deny))

            AttentionCenter.shared.resolve(id: item.id, with: AttentionProducers.inline(.denied))
            #expect(await wait.value == .declined, "Decline from the Inbox ends the question")
            #expect(!AttentionCenter.shared.pending.contains { $0.id == item.id })
        }
    }

    @Test func aBackgroundQuestionWaitsWithoutOpeningTheWindowUntilTheUserDoes() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            _ = h.beginRun()
            let agentId = h.agentId
            let wait = Task { @MainActor in
                await BrowserSessionManager.shared.handToUser(
                    agentId: agentId,
                    reason: "Sign in to example",
                    bringsWindowForward: false
                )
            }
            await eventually { BrowserSessionManager.shared.pendingHandoff(for: agentId) != nil }
            #expect(!BrowserPreviewWindow.isOpen(for: agentId), "a background run does not push a window forward")
            let item = try #require(AttentionCenter.shared.pending.first { $0.kind == .browserHandoff })
            #expect(!item.hasInlineCard, "nothing on screen shows it, so notifications do")

            BrowserSessionManager.shared.openSessionWindow(for: agentId)
            let window = try h.window()
            #expect(window.model.mode == .asking(reason: "Sign in to example"), "the opened window shows the question")
            window.handoff?.resolve(.completed)
            #expect(await wait.value == .completed)
            #expect(BrowserSessionManager.shared.pendingHandoff(for: agentId) == nil)
            #expect(!AttentionCenter.shared.pending.contains { $0.id == item.id }, "the item is settled")
        }
    }

    @Test func askingInAnOpenPanelReturnsItToWatching() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            _ = h.beginRun()
            let window = try #require(BrowserPreviewWindow.show(agentId: h.agentId))
            let agentId = h.agentId
            let wait = Task { @MainActor in
                await BrowserSessionManager.shared.handToUser(agentId: agentId, reason: "Solve the CAPTCHA")
            }
            await eventually { window.handoff != nil }
            window.handoff?.resolve(.declined)
            #expect(await wait.value == .declined)
            #expect(BrowserPreviewWindow.isOpen(for: agentId))
            #expect(window.model.mode == .watching)
        }
    }

    @Test func aStoppedOrUnansweredQuestionEndsTheWait() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            _ = h.beginRun()
            let agentId = h.agentId
            let timedOut = await BrowserSessionManager.shared.handToUser(
                agentId: agentId,
                reason: "Sign in",
                timeout: 0.3
            )
            #expect(timedOut == .timedOut)
            #expect(BrowserPreviewWindow.isOpen(for: agentId), "the window stays for the user to look at")
            let window = try h.window()
            #expect(window.model.mode == .watching)

            let token = InterruptToken()
            let stopper = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)
                token.interrupt()
            }
            let stopped = await BrowserSessionManager.shared.handToUser(
                agentId: agentId,
                reason: "Sign in",
                isInterrupted: { token.isInterrupted }
            )
            await stopper.value
            #expect(stopped == .declined)
        }
    }

    @Test func closingTheWindowWhileAskedCountsAsDone() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            _ = h.beginRun()
            let agentId = h.agentId
            let wait = Task { @MainActor in
                await BrowserSessionManager.shared.handToUser(agentId: agentId, reason: "Sign in")
            }
            await eventually { BrowserPreviewWindow.window(for: agentId)?.handoff != nil }
            try h.window().panel.close()
            #expect(await wait.value == .completed)
        }
    }

    // MARK: - Run lifecycle

    @Test func theWindowStaysOpenBetweenRunsWhereTheUserPutIt() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            let first = h.beginRun()
            let window = try #require(BrowserPreviewWindow.show(agentId: h.agentId))
            let webView = try #require(h.session.liveWebView)
            let placed = window.panel.frame.offsetBy(dx: -40, dy: 30)
            window.panel.setFrame(placed, display: true)

            BrowserRunPresenceRegistry.shared.end(first)
            await eventually { window.model.mode == .browsing }
            #expect(BrowserPreviewWindow.window(for: h.agentId) === window, "the run ending keeps the window")
            #expect(window.model.mode == .browsing)
            #expect(!window.panel.blocksPageInput, "between runs the user can browse")
            #expect(window.panel.frame == placed, "and it stays where it was")
            #expect(webView.window === window.panel)

            _ = h.beginRun()
            BrowserPreviewWindow.runDidBegin(agentId: h.agentId)
            #expect(BrowserPreviewWindow.window(for: h.agentId) === window)
            #expect(window.model.mode == .watching)
            #expect(window.panel.frame == placed)
        }
    }

    @Test func anAgentGetsItsWindowBackUntilTheUserClosesIt() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            let other = UUID()
            #expect(!BrowserPreviewWindow.reopens(h.agentId))
            BrowserPreviewWindow.runDidBegin(agentId: h.agentId)
            #expect(!BrowserPreviewWindow.isOpen(for: h.agentId), "a window the user never opened stays closed")

            _ = h.beginRun()
            _ = try #require(BrowserPreviewWindow.show(agentId: h.agentId))
            #expect(BrowserPreviewWindow.reopens(h.agentId))
            #expect(!BrowserPreviewWindow.reopens(other), "per agent")

            BrowserPreviewWindow.close(for: h.agentId)
            #expect(BrowserPreviewWindow.reopens(h.agentId), "the app closing it (quit, session closed) keeps it")
            BrowserPreviewWindow.runDidBegin(agentId: h.agentId)
            let reopened = try h.window()
            #expect(reopened.model.mode == .watching)

            reopened.panel.close()
            #expect(!BrowserPreviewWindow.reopens(h.agentId), "the user closing it means they do not want it")
            BrowserPreviewWindow.runDidBegin(agentId: h.agentId)
            #expect(!BrowserPreviewWindow.isOpen(for: h.agentId))
            #expect(h.session.liveWebView?.window != nil, "the view went back to its host window")
        }
    }

    @Test func theWindowFollowsTheUserToTheirSpace() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            let window = try #require(BrowserPreviewWindow.show(agentId: h.agentId))
            #expect(window.panel.collectionBehavior.contains(.moveToActiveSpace))
            #expect(window.panel.collectionBehavior.contains(.fullScreenAuxiliary))
        }
    }

    @Test func aRunStartingWhileTheUserBrowsesMakesTheWindowReadOnly() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            let window = try #require(BrowserPreviewWindow.show(agentId: h.agentId))
            #expect(window.model.mode == .browsing)
            #expect(!window.panel.blocksPageInput)

            _ = h.beginRun()
            await eventually { window.model.mode == .watching }
            #expect(window.model.mode == .watching)
            #expect(window.panel.blocksPageInput)
        }
    }
}
