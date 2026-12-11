//
//  BrowserWebKitSmokeTests.swift
//  OsaurusCore — Native Browser Use
//
//  The eleven `browser_*` tools end to end: `BrowserToolExecutor` against
//  real WebKit and the fixture pages in Packages/OsaurusEvals/Fixtures/
//  BrowserPages, through the real autonomy gate. Asserts what the model reads
//  (outcome lines, page views, hints) and what the page ends up doing.
//
//  These need a full application context for `WKWebView`: they run under
//  xcodebuild (`make ci-test`) or with OSAURUS_BROWSER_TESTS=1, and are
//  skipped in plain `swift test`.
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
@Suite(.serialized, .enabled(if: webKitTestsEnabled))
struct BrowserWebKitSmokeTests {

    /// Records every approval card the executor raised and answers them.
    @MainActor
    private final class Approvals {
        var shown: [ActionPreview] = []
        var answer: (ActionPreview) -> Bool = { _ in true }
    }

    @MainActor
    private struct Harness {
        let executor: BrowserToolExecutor
        let session: BrowserSession
        let agentId: UUID
        let base: URL
        let approvals: Approvals
        let presence: BrowserRunPresence

        func call(_ name: String, _ args: [String: Any] = [:]) async -> String {
            let data = try! JSONSerialization.data(withJSONObject: args)
            return await executor.execute(name: "browser_" + name, argumentsJSON: String(data: data, encoding: .utf8)!)
        }

        func open(_ page: String) async -> String {
            await call("navigate", ["url": base.appendingPathComponent(page).absoluteString])
        }

        /// The number the page view gives the control with this name.
        func id(_ view: String, _ name: String) throws -> Int {
            let line = try #require(
                view.split(separator: "\n").first { $0.contains("\"\(name)\"") && $0.contains("[") },
                "no control \"\(name)\" in:\n\(view)"
            )
            let digits = line.drop { $0 != "[" }.dropFirst().prefix { $0.isNumber }
            return try #require(Int(digits))
        }

        func pageText(_ elementId: String) async -> String? {
            await session.evaluateJavaScript("document.getElementById('\(elementId)').textContent").result as? String
        }

        func value(_ elementId: String) async -> String? {
            await session.evaluateJavaScript("document.getElementById('\(elementId)').value").result as? String
        }
    }

    private func withHarness(
        answerer: BrowserAnswerer = .present,
        askUser: (@MainActor (String) async -> BrowserUserHandoffResult)? = nil,
        _ body: (Harness) async throws -> Void
    ) async throws {
        let server = try BrowserFixtureServer(root: browserFixturePagesDirectory)
        let base = try await server.start()
        let catalogDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-executor-smoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: catalogDir, withIntermediateDirectories: true)
        let previousCatalogDir = BrowserSessionCatalog.overrideDirectory
        BrowserSessionCatalog.overrideDirectory = catalogDir
        BrowserSessionCatalog.resetCacheForTests()
        let agentId = UUID()
        let approvals = Approvals()
        let toolCallId = "smoke-\(UUID().uuidString)"
        let presence = BrowserRunPresence(id: toolCallId, hostToolCallId: toolCallId, agentId: agentId)
        let executor = BrowserToolExecutor(
            agentId: agentId,
            toolCallId: toolCallId,
            gate: BrowserGate(policy: .defaultPolicy),
            presence: presence,
            answerer: answerer,
            confirm: { preview in
                approvals.shown.append(preview)
                return approvals.answer(preview)
            },
            askUser: askUser ?? { _ in .completed }
        )
        let session = BrowserSessionManager.shared.session(for: agentId)
        // Pinned like a live run, so another suite's idle reap can't close it.
        BrowserSessionManager.shared.beginRun(for: agentId)
        let harness = Harness(
            executor: executor,
            session: session,
            agentId: agentId,
            base: base,
            approvals: approvals,
            presence: presence
        )
        do {
            try await body(harness)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()

        func cleanup() async {
            await executor.finish()
            server.stop()
            BrowserSessionManager.shared.handBack(agentId: agentId)
            BrowserSessionManager.shared.endRun(for: agentId)
            await BrowserSessionManager.shared.resetSession(for: agentId)
            BrowserSessionCatalog.overrideDirectory = previousCatalogDir
            BrowserSessionCatalog.resetCacheForTests()
        }
    }

    // MARK: - What the model reads

    @Test func navigateAnswersWithTheOutcomeAndThePageView() async throws {
        try await withHarness { h in
            let result = await h.open("disabled-submit.html")
            #expect(result.hasPrefix("[ok] navigate -> navigated to http://127.0.0.1:"), "\(result)")
            #expect(result.contains("[page] Newsletter | http://127.0.0.1:"))
            #expect(result.contains("button \"Subscribe\" disabled"))
            #expect(result.hasSuffix("[/page]"))
        }
    }

    @Test func clickingWithoutAVisibleEffectSaysSoAndThenSuggestsSomethingElse() async throws {
        try await withHarness { h in
            let view = await h.open("login.html")
            let help = try h.id(view, "Help")
            let first = await h.call("click", ["id": help])
            #expect(first.hasPrefix("[ok] click [\(help)] button \"Help\" -> no visible change"), "\(first)")
            #expect(!first.contains("[page]"), "an unchanged page is not repeated")
            let second = await h.call("click", ["id": help])
            #expect(second.contains("changed nothing twice"), "\(second)")
        }
    }

    @Test func idsAreAcceptedInTheShapesSmallModelsSendThem() async throws {
        try await withHarness { h in
            let view = await h.open("login.html")
            let help = try h.id(view, "Help")
            for raw in [help as Any, Double(help) as Any, "\(help)" as Any, "[\(help)]" as Any] {
                let result = await h.call("click", ["id": raw])
                #expect(result.hasPrefix("[ok] click [\(help)]"), "id \(raw): \(result)")
            }
            let bad = await h.call("click", ["id": "E5"])
            #expect(bad.contains("`id` must be a control number"), "\(bad)")
        }
    }

    @Test func aMissingControlAnswersWithTheCurrentPage() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            let result = await h.call("click", ["id": 9999])
            #expect(result.contains("there is no control [9999] on this page"), "\(result)")
            #expect(result.contains("[page] Sign in"))
        }
    }

    @Test func typingReportsTheValueThePageNowHolds() async throws {
        try await withHarness { h in
            let view = await h.open("react-input.html")
            let name = try h.id(view, "Full name")
            let typed = await h.call("type", ["id": name, "text": "Ada Lovelace"])
            #expect(
                typed.hasPrefix("[ok] type [\(name)] textbox \"Full name\" = \"Ada Lovelace\" -> page changed"),
                "\(typed)"
            )
            #expect(typed.contains("button \"Continue\""))
            #expect(!typed.contains("button \"Continue\" disabled"), "the app saw the typing")
            #expect(h.approvals.shown.first?.typedText == "Ada Lovelace", "typing is shown on the approval card")
        }
    }

    @Test func scriptLikeTextIsTypedLiterally() async throws {
        try await withHarness { h in
            let view = await h.open("login.html")
            let email = try h.id(view, "Email")
            let payload = #"x"); document.title = "pwned"; ("\n'`${1}`"#
            _ = await h.call("type", ["id": email, "text": payload])
            let typed = await h.value("email")
            #expect(typed == payload.replacingOccurrences(of: "\n", with: " "), "\(typed ?? "nil")")
            #expect(h.session.currentTitle == "Sign in")
        }
    }

    @Test func passwordsAreRefusedAndPointToAskUser() async throws {
        try await withHarness { h in
            let view = await h.open("login.html")
            #expect(
                view.contains("browser_ask_user(reason: \"Sign in to 127.0.0.1\")"),
                "sign-in pages say how to proceed"
            )
            let password = try h.id(view, "Password")
            let result = await h.call("type", ["id": password, "text": "hunter2"])
            #expect(result.contains("failed: password. Never type passwords. Call browser_ask_user"), "\(result)")
            #expect(h.approvals.shown.isEmpty, "the refusal comes before any approval card")
            #expect(await h.value("password") == "")
        }
    }

    @Test func selectChoosesByLabelAndListsTheOptionsOnAMiss() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            _ = await h.session.evaluateJavaScript(
                "document.body.insertAdjacentHTML('beforeend', '<label>Country <select id=\"c\">"
                    + "<option value=\"\">Choose</option><option value=\"us\">United States</option>"
                    + "<option value=\"ca\">Canada</option></select></label>')"
            )
            let view = await h.call("look")
            let country = try h.id(view, "Country")
            let miss = await h.call("select", ["id": country, "option": "Mexico"])
            #expect(miss.contains("The options are: Choose | United States | Canada"), "\(miss)")
            let hit = await h.call("select", ["id": country, "option": "Canada"])
            #expect(hit.hasPrefix("[ok] select [\(country)] select \"Country\" = \"Canada\""), "\(hit)")
            #expect(await h.value("c") == "ca")
        }
    }

    // MARK: - Approvals

    @Test func aDeclinedConsequentialClickDoesNotHappen() async throws {
        try await withHarness { h in
            h.approvals.answer = { _ in false }
            let view = await h.open("confirm-delete.html")
            let remove = try h.id(view, "Remove file")
            let result = await h.call("click", ["id": remove])
            #expect(result.hasPrefix("[denied] the user declined"), "\(result)")
            #expect(h.approvals.shown.count == 1)
            #expect(await h.pageText("result") == "File kept")
        }
    }

    @Test func pageConfirmDialogsGoThroughTheGate() async throws {
        try await withHarness { h in
            h.approvals.answer = { preview in preview.actionLabel == "Click" }
            let view = await h.open("confirm-delete.html")
            let remove = try h.id(view, "Remove file")
            let result = await h.call("click", ["id": remove])
            #expect(h.approvals.shown.map(\.actionLabel) == ["Click", "Confirm page dialog"])
            #expect(h.approvals.shown.last?.targetLabel == "Delete old-notes.txt permanently?")
            #expect(
                result.contains("the page asked \"Delete old-notes.txt permanently?\" and it was cancelled"),
                "\(result)"
            )
            #expect(await h.pageText("result") == "File kept")

            h.approvals.answer = { _ in true }
            _ = await h.call("click", ["id": remove])
            #expect(await h.pageText("result") == "File deleted")
        }
    }

    @Test func approvalTimeDoesNotCountAgainstTheRun() async throws {
        try await withHarness { h in
            let view = await h.open("react-input.html")
            let name = try h.id(view, "Full name")
            let waits = WaitLog()
            _ = await ChatExecutionContext.$approvalWait.withValue(.init(notify: { waits.append($0) })) {
                await h.call("type", ["id": name, "text": "Ada"])
            }
            #expect(waits.values == [true, false])
        }
    }

    // MARK: - What the user sees

    @Test func theRunCardFollowsThePageAndTheStep() async throws {
        try await withHarness { h in
            _ = await h.executor.stepLabel(name: "browser_navigate", argumentsJSON: #"{"url":"example.com"}"#)
            #expect(h.presence.step == "Opening example.com")
            let view = await h.open("confirm-delete.html")
            #expect(h.presence.title == "Files")
            #expect(h.presence.url.hasSuffix("/confirm-delete.html"))
            #expect(h.presence.visited.map(\.url) == [h.presence.url])
            let thumbnail = try #require(h.presence.thumbnail, "a thumbnail after the page settles")
            #expect(thumbnail.size.width > 0)

            let remove = try h.id(view, "Remove file")
            let label = await h.executor.stepLabel(name: "browser_click", argumentsJSON: "{\"id\":\(remove)}")
            #expect(label == "Clicking “Remove file”")
            #expect(h.presence.stepCount == 2)

            var stateDuringApproval: BrowserRunPresence.State?
            h.approvals.answer = { _ in
                stateDuringApproval = h.presence.state
                return false
            }
            _ = await h.call("click", ["id": remove])
            #expect(stateDuringApproval == .waitingForApproval)
            #expect(h.presence.state == .running)
        }
    }

    // MARK: - Handing the browser to the user

    @Test func askUserHandsOverAndContinuesOnTheSamePage() async throws {
        var reasons: [String] = []
        try await withHarness(askUser: { reason in
            reasons.append(reason)
            return .completed
        }) { h in
            _ = await h.open("login.html")
            let result = await h.call("ask_user", ["reason": "Sign in to example"])
            #expect(reasons == ["Sign in to example"])
            #expect(result.contains("The user is done."))
            #expect(result.contains("[page] Sign in"))
        }
    }

    @Test func theCardShowsTheReasonWhileTheUserHasTheBrowser() async throws {
        @MainActor final class Seen {
            var presence: BrowserRunPresence?
            var state: BrowserRunPresence.State?
        }
        let seen = Seen()
        try await withHarness(askUser: { _ in
            seen.state = seen.presence?.state
            return .completed
        }) { h in
            seen.presence = h.presence
            _ = await h.open("login.html")
            _ = await h.call("ask_user", ["reason": "Sign in to example"])
            #expect(seen.state == .waitingForUser(reason: "Sign in to example"))
            #expect(h.presence.state == .running)
        }
    }

    @Test func aDeclinedHandoffTellsTheModelToStop() async throws {
        try await withHarness(askUser: { _ in .declined }) { h in
            _ = await h.open("login.html")
            let result = await h.call("ask_user", ["reason": "Solve the CAPTCHA"])
            #expect(result.contains("failed: the user declined. Do not ask again."), "\(result)")
        }
    }

    @Test func withNobodyToAnswerApprovalsAndQuestionsFailFast() async throws {
        let asked = WaitLog()
        try await withHarness(
            answerer: .nobody,
            askUser: { _ in
                asked.append(true)
                return .completed
            }
        ) { h in
            let view = await h.open("confirm-delete.html")
            let remove = try h.id(view, "Remove file")
            let click = await h.call("click", ["id": remove])
            #expect(click.hasPrefix("[denied] nobody is here to approve"), "\(click)")
            #expect(h.approvals.shown.isEmpty, "no card nobody could answer")
            #expect(await h.pageText("result") == "File kept")

            let question = await h.call("ask_user", ["reason": "Sign in to example"])
            #expect(question.contains("failed: nobody is here to take the browser"), "\(question)")
            #expect(question.contains("Sign in to example"), "the model is told what the user must do")
            #expect(asked.values.isEmpty, "the window is never asked to wait")
        }
    }

    @Test func takeOverPausesTheNextActionUntilHandBack() async throws {
        try await withHarness { h in
            let view = await h.open("login.html")
            let help = try h.id(view, "Help")
            let manager = BrowserSessionManager.shared
            manager.takeOver(agentId: h.agentId)
            let agentId = h.agentId
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 400_000_000)
                _ = await h.session.evaluateJavaScript(
                    "document.getElementById('result').textContent = 'User was here'"
                )
                manager.handBack(agentId: agentId)
            }
            let started = Date()
            let result = await h.call("click", ["id": help])
            #expect(Date().timeIntervalSince(started) >= 0.35, "the action waited for the user")
            #expect(result.contains("The user took over the browser and has handed it back"), "\(result)")
            #expect(result.contains("User was here"), "the fresh page view shows what the user did")
        }
    }

    @Test func doneNeedsASummary() async throws {
        try await withHarness { h in
            #expect(await h.call("done", ["summary": "", "success": true]).contains("`summary` is required"))
            #expect(await h.call("done", ["summary": "Found it", "success": true]) == "[ok] done")
        }
    }

    // MARK: - Hardening

    @Test func fileURLsAreRefused() async throws {
        try await withHarness { h in
            let result = await h.call("navigate", ["url": "file:///etc/hosts"])
            #expect(result.contains("Local file URLs are blocked"), "\(result)")
        }
    }

    @Test func barePagesGetHTTPS() async throws {
        try await withHarness { h in
            let result = await h.call("navigate", ["url": "127.0.0.1:1/x"])
            #expect(result.contains("https://127.0.0.1:1/x"), "\(result)")
        }
    }

    @Test func backWithoutHistoryFailsPlainly() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            let result = await h.call("back")
            #expect(result.contains("back failed: No back history"), "\(result)")
        }
    }

    @Test func backReturnsToThePreviousPage() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            _ = await h.open("confirm-delete.html")
            let result = await h.call("back")
            #expect(result.contains("[page] Sign in"), "\(result)")
        }
    }

    @Test func waitForTextReportsWhenItAppears() async throws {
        try await withHarness { h in
            let view = await h.open("spa-delay.html")
            let missing = await h.call("wait", ["text": "Result 3", "seconds": 1])
            #expect(missing.contains("failed: it did not appear within 1 seconds"), "\(missing)")
            _ = await h.call("click", ["id": try h.id(view, "Show results")])
            let result = await h.call("wait", ["text": "Result 3", "seconds": 10])
            #expect(result.contains("\"Result 3\" is on the page"), "\(result)")
        }
    }

    private func openFileChooser(_ h: Harness) async {
        _ = await h.session.evaluateJavaScript(
            "const f = document.createElement('input'); f.type = 'file'; f.id = 'upload'; document.body.appendChild(f);"
        )
        _ = await h.session.evaluateJavaScript("document.getElementById('upload').click()")
    }

    @Test func theAgentNeverPicksFilesAndIsToldToAskTheUser() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            await openFileChooser(h)
            let next = await h.call("look")
            #expect(next.contains("only the user chooses files to upload"), "\(next)")
            #expect(next.contains("Call browser_ask_user with a reason like \"Choose the file to upload to 127.0.0.1\""))
        }
        try await withHarness(answerer: .nobody) { h in
            _ = await h.open("login.html")
            await openFileChooser(h)
            let next = await h.call("look")
            #expect(next.contains("nobody can in this run"), "\(next)")
            #expect(!next.contains("browser_ask_user"), "no question nobody could answer")
        }
    }

    @Test func theUserChoosesTheFileToUpload() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("osaurus-upload-\(UUID()).txt")
        try "hello".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        try await withHarness { h in
            _ = await h.open("login.html")
            var asked = 0
            h.session.filePicker = { _, _ in
                asked += 1
                return [file]
            }
            await openFileChooser(h)
            try? await Task.sleep(nanoseconds: 300_000_000)
            let count = await h.session.evaluateJavaScript("document.getElementById('upload').files.length").result
            #expect(asked == 1)
            #expect((count as? Int) == 1, "the page got the file the user chose: \(String(describing: count))")
        }
    }

    // MARK: - HTTP sign-in and the page process

    @Test func anHTTPSignInGoesToTheUserNotTheAgent() async throws {
        try await withHarness { h in
            let url = h.base.appendingPathComponent("auth/basic")
            let result = await h.call("navigate", ["url": url.absoluteString])
            #expect(result.contains("asks for a username and password"), "\(result)")
            #expect(result.contains("Call browser_ask_user"), "\(result)")
            #expect(h.session.pendingSignInURL?.path == "/auth/basic")

            // The question gives the user the page; the window's prompt
            // answers the retried sign-in. A wrong password asks again.
            var answers: [Bool] = []
            h.session.credentialPrompter = { _, _, failedBefore in
                answers.append(failedBefore)
                let password = answers.count == 1 ? "wrong" : BrowserFixtureServer.basicPassword
                return URLCredential(user: BrowserFixtureServer.basicUser, password: password, persistence: .none)
            }
            h.session.retryPendingSignIn()
            #expect(h.session.pendingSignInURL == nil)
            var text = ""
            for _ in 0 ..< 50 where !text.contains("Signed in as ada") {
                try? await Task.sleep(nanoseconds: 100_000_000)
                text = await h.session.evaluateJavaScript("document.body ? document.body.textContent : ''").result
                    as? String ?? ""
            }
            #expect(text.contains("Signed in as ada"), "\(text)")
            #expect(answers == [false, true])
        }
    }

    @Test func aPageWhoseProcessQuitsIsReloadedOnceThenLeft() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            let webView = try #require(h.session.liveWebView)
            h.session.webViewWebContentProcessDidTerminate(webView)
            let first = await h.call("look")
            #expect(first.contains("its web process quit) and was reloaded"), "\(first)")
            h.session.webViewWebContentProcessDidTerminate(webView)
            let second = await h.call("look")
            #expect(second.contains("so it was left blank"), "\(second)")
        }
    }

    // MARK: - Popups

    @Test func aPopupOpensOnTopAndClosesBackToItsPage() async throws {
        try await withHarness { h in
            let view = await h.open("popup-signin.html")
            let opened = await h.call("click", ["id": try h.id(view, "Sign in with Fixture ID")])
            #expect(opened.contains("opened a new window (127.0.0.1) and you are in it now"), "\(opened)")
            #expect(opened.contains("[page] Fixture ID"), "\(opened)")
            #expect(h.session.openPageCount == 2)

            let closed = await h.call("click", ["id": try h.id(opened, "Continue as Ada")])
            #expect(closed.contains("the window closed itself"), "\(closed)")
            #expect(closed.contains("[page] Checkout"), "\(closed)")
            #expect(h.session.openPageCount == 1)
            #expect(await h.pageText("result") == "Signed in as Ada", "the opener heard from its popup")
        }
    }

    @Test func backFromAPopupsFirstPageClosesIt() async throws {
        try await withHarness { h in
            let view = await h.open("popup-signin.html")
            _ = await h.call("click", ["id": try h.id(view, "Sign in with Fixture ID")])
            #expect(h.session.openPageCount == 2)
            let back = await h.call("back")
            #expect(back.contains("you are back on the page that opened it"), "\(back)")
            #expect(back.contains("[page] Checkout"), "\(back)")
            #expect(h.session.openPageCount == 1)
        }
    }

    @Test func popupsStopStackingAtTheLimit() async throws {
        try await withHarness { h in
            for opened in 1 ... BrowserSession.maxPages {
                let view = await h.open("popup.html")
                let result = await h.call("click", ["id": try h.id(view, "Open the editor")])
                if opened < BrowserSession.maxPages {
                    #expect(result.contains("opened a new window"), "\(result)")
                } else {
                    #expect(!result.contains("opened a new window"), "the last one loads in place: \(result)")
                    #expect(result.contains("[page] Editor"), "\(result)")
                }
            }
            #expect(h.session.openPageCount == BrowserSession.maxPages)
        }
    }

    // MARK: - Downloads

    private func withDownloadsFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-downloads-\(UUID().uuidString)", isDirectory: true)
        let previous = BrowserSession.downloadsDirectory
        BrowserSession.downloadsDirectory = folder
        defer {
            BrowserSession.downloadsDirectory = previous
            try? FileManager.default.removeItem(at: folder)
        }
        try await body(folder)
    }

    @Test func aDownloadIsApprovedThenSavedWithoutOverwriting() async throws {
        try await withDownloadsFolder { folder in
            try await withHarness { h in
                let view = await h.open("download.html")
                let link = try h.id(view, "Download the report")
                let first = await h.call("click", ["id": link])
                #expect(first.contains("the page downloaded \"report.csv\""), "\(first)")
                #expect(h.approvals.shown.contains { $0.summary.contains("report.csv") }, "the gate asked first")
                let saved = folder.appendingPathComponent("report.csv")
                #expect(try String(contentsOf: saved, encoding: .utf8).contains("Ada,42"))

                let second = await h.call("click", ["id": link])
                #expect(second.contains("\"report (2).csv\""), "\(second)")
                #expect(h.executor.downloads == [saved.path, folder.appendingPathComponent("report (2).csv").path])
            }
        }
    }

    @Test func aDeclinedDownloadSavesNothing() async throws {
        try await withDownloadsFolder { folder in
            try await withHarness { h in
                h.approvals.answer = { _ in false }
                let view = await h.open("download.html")
                let result = await h.call("click", ["id": try h.id(view, "Download the report")])
                #expect(result.contains("saving it was declined"), "\(result)")
                #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("report.csv").path))
                #expect(h.executor.downloads.isEmpty)
            }
        }
    }

    @Test func navigatingToAFileReportsTheDownload() async throws {
        try await withDownloadsFolder { _ in
            try await withHarness { h in
                let url = h.base.appendingPathComponent("download/report.csv").absoluteString
                let result = await h.call("navigate", ["url": url])
                #expect(result.contains("-> a file download"), "\(result)")
                #expect(result.contains("the page downloaded \"report.csv\""), "\(result)")
            }
        }
    }

    @Test func pendingNavigationIsResolvedWhenSuperseded() async throws {
        try await withHarness { h in
            let fixture = h.base.appendingPathComponent("login.html").absoluteString
            let hanging = Task { await h.session.navigate(to: "https://10.255.255.1/never", timeout: 30) }
            try? await Task.sleep(nanoseconds: 300_000_000)
            let second = await h.session.navigate(to: fixture, timeout: 10)
            #expect(second.success, "the superseding navigation must succeed")
            let first = await hanging.value
            #expect(!first.success, "the superseded navigation must resolve with an error, not hang")
        }
    }

    @Test func idleSessionsAreReapedButRunsAreNot() async throws {
        try await withHarness { h in
            _ = await h.open("login.html")
            let manager = BrowserSessionManager.shared
            manager.reapIdleSessions(now: Date(timeIntervalSinceNow: 3600))
            #expect(manager.activeAgentIds().contains(h.agentId), "the harness pins it like a run")
            manager.endRun(for: h.agentId)
            manager.reapIdleSessions(now: Date(timeIntervalSinceNow: 3600))
            #expect(!manager.activeAgentIds().contains(h.agentId))
        }
    }
}

private final class WaitLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [Bool] = []
    var values: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return log
    }
    func append(_ value: Bool) {
        lock.lock()
        log.append(value)
        lock.unlock()
    }
}
