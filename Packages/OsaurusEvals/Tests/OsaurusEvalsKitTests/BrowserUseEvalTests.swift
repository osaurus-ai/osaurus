//
//  BrowserUseEvalTests.swift
//  OsaurusEvalsKitTests
//
//  Deterministic, MODEL-FREE coverage for the `browser_use` eval lane's
//  fixture substrate. The live lane needs a child model to plan the tool
//  calls, so what CI pins here is the part a model failure must never be
//  confused with: the `FixtureBrowserWorld` contract itself — the production
//  page view, per-document control numbers, the sign-in and human-check
//  walls cleared through `browser_ask_user`, long-page reading with
//  `browser_look`, and the world-state read-back the case scoring depends
//  on. Plus a decode guard over the committed `Suites/BrowserUse` files.
//

import Foundation
import OsaurusCore
import Testing

@testable import OsaurusEvalsKit

struct BrowserUseEvalTests {

    private typealias Page = EvalCase.BrowserFixturePage
    private typealias Element = EvalCase.BrowserFixtureElement

    private func call(_ world: FixtureBrowserWorld, _ tool: String, _ args: [String: Any] = [:]) async -> String {
        let data = try! JSONSerialization.data(withJSONObject: args)
        return await world.execute(name: "browser_" + tool, argumentsJSON: String(data: data, encoding: .utf8)!)
    }

    /// The contact-form world from `browseruse.form-fill`, inline so the test
    /// doesn't depend on the suite file's exact shape.
    private func contactWorld() -> FixtureBrowserWorld {
        FixtureBrowserWorld(pages: [
            Page(
                url: "https://fixtures.local/contact",
                title: "Contact Us",
                bodyText: "Fill in your name and email, then press Send.",
                elements: [
                    Element(id: "name", type: "input", text: "Name", placeholder: "Your name"),
                    Element(id: "email", type: "input", text: "Email", placeholder: "you@example.com"),
                    Element(id: "newsletter", type: "checkbox", text: "Subscribe to newsletter"),
                    Element(id: "send", type: "button", text: "Send", goto: "https://fixtures.local/thanks"),
                ]
            ),
            Page(
                url: "https://fixtures.local/thanks",
                title: "Thank You",
                bodyText: "Thanks! Your message has been sent.",
                elements: []
            ),
        ])
    }

    // MARK: - The page view

    @Test func navigateShowsTheProductionPageView() async {
        let world = contactWorld()
        let result = await call(world, "navigate", ["url": "https://fixtures.local/contact"])
        #expect(
            result == """
                [ok] navigate -> navigated to https://fixtures.local/contact
                [page] Contact Us | https://fixtures.local/contact | screen 1 of 1
                ## Contact Us
                Fill in your name and email, then press Send.
                [1] textbox "Name" = ""
                [2] textbox "Email" = ""
                [3] checkbox "Subscribe to newsletter" unchecked
                [4] button "Send"
                [/page]
                """
        )
    }

    @Test func unknownURLsFailWithoutChangingThePage() async {
        let world = contactWorld()
        _ = await call(world, "navigate", ["url": "fixtures.local/contact"])
        let missing = await call(world, "navigate", ["url": "https://fixtures.local/nowhere"])
        #expect(missing.hasPrefix("navigate https://fixtures.local/nowhere failed: "))
        #expect(await call(world, "look").contains("[page] Contact Us"))
    }

    @Test func formFillFlowMutatesWorldStateForScoring() async {
        let world = contactWorld()
        _ = await call(world, "navigate", ["url": "https://fixtures.local/contact"])
        let typed = await call(world, "type", ["id": 1, "text": "Ada Lovelace"])
        #expect(typed.hasPrefix("[ok] type [1] textbox \"Name\" = \"Ada Lovelace\" -> page changed"))
        _ = await call(world, "type", ["id": "2", "text": "ada@example.com"])
        let clicked = await call(world, "click", ["id": "[4]"])
        #expect(clicked.hasPrefix("[ok] click [4] button \"Send\" -> navigated to https://fixtures.local/thanks"))
        #expect(clicked.contains("Thanks! Your message has been sent."))

        let values = await world.finalValues()
        #expect(values["name"] == "Ada Lovelace")
        #expect(values["email"] == "ada@example.com")
        #expect(await world.wasClicked("send"))
        #expect(!(await world.wasClicked("newsletter")))
        #expect(await world.verbTrace() == ["navigate", "type", "type", "click"])
    }

    @Test func aClickThatChangesNothingSaysSoAndThenHints() async {
        let world = FixtureBrowserWorld(pages: [
            Page(
                url: "https://fixtures.local/a",
                title: "A",
                elements: [Element(id: "x", type: "button", text: "Nothing")]
            )
        ])
        _ = await call(world, "navigate", ["url": "https://fixtures.local/a"])
        let first = await call(world, "click", ["id": 1])
        #expect(first == "[ok] click [1] button \"Nothing\" -> no visible change")
        let second = await call(world, "click", ["id": 1])
        #expect(second.contains(BrowserStateFormatter.repeatedNoChangeHint))
    }

    @Test func checkboxesToggle() async {
        let world = contactWorld()
        _ = await call(world, "navigate", ["url": "https://fixtures.local/contact"])
        let clicked = await call(world, "click", ["id": 3])
        #expect(clicked.contains("[3] checkbox \"Subscribe to newsletter\" checked"))
        #expect(await world.finalValues()["newsletter"] == "checked")
    }

    // MARK: - Control numbers

    @Test func numbersFromAPreviousPageAreGone() async {
        let world = FixtureBrowserWorld(pages: [
            Page(
                url: "https://fixtures.local/wizard",
                title: "Step 1",
                elements: [
                    Element(
                        id: "continue",
                        type: "button",
                        text: "Continue",
                        goto: "https://fixtures.local/wizard/step2"
                    )
                ]
            ),
            Page(
                url: "https://fixtures.local/wizard/step2",
                title: "Step 2",
                elements: [Element(id: "color", type: "input", text: "Favorite color")]
            ),
        ])
        _ = await call(world, "navigate", ["url": "https://fixtures.local/wizard"])
        let clicked = await call(world, "click", ["id": 1])
        #expect(clicked.contains("[2] textbox \"Favorite color\""), "a new document gets new numbers")

        let stale = await call(world, "type", ["id": 1, "text": "blue"])
        #expect(stale.contains("there is no control [1] on this page"))
        #expect(stale.contains("[2] textbox \"Favorite color\""), "the refusal shows the current page")

        _ = await call(world, "type", ["id": 2, "text": "blue"])
        #expect(await world.finalValues()["color"] == "blue")
    }

    @Test func backIsANewDocument() async {
        let world = FixtureBrowserWorld(pages: [
            Page(
                url: "https://fixtures.local/models",
                title: "Model Catalog",
                elements: [
                    Element(
                        id: "falcon-link",
                        type: "link",
                        text: "Falcon",
                        goto: "https://fixtures.local/models/falcon"
                    )
                ]
            ),
            Page(
                url: "https://fixtures.local/models/falcon",
                title: "Falcon",
                bodyText: "Weight: 742 grams.",
                elements: []
            ),
        ])
        #expect(await call(world, "back").contains("back failed: No back history"))
        _ = await call(world, "navigate", ["url": "https://fixtures.local/models"])
        _ = await call(world, "click", ["id": 1])
        let back = await call(world, "back")
        #expect(back.hasPrefix("[ok] back -> navigated to https://fixtures.local/models"))
        #expect(back.contains("[2] link \"Falcon\" -> https://fixtures.local/models/falcon"))
        #expect(await world.verbTrace() == ["back", "navigate", "click", "back"])
    }

    // MARK: - select

    @Test func selectMatchesAnOptionOrListsThem() async {
        let world = FixtureBrowserWorld(pages: [
            Page(
                url: "https://fixtures.local/settings",
                title: "Preferences",
                elements: [
                    Element(
                        id: "timezone",
                        type: "select",
                        text: "Timezone",
                        value: "UTC",
                        options: ["UTC", "Europe/Berlin"]
                    ),
                    Element(id: "name", type: "input", text: "Name"),
                ]
            )
        ])
        _ = await call(world, "navigate", ["url": "https://fixtures.local/settings"])
        let miss = await call(world, "select", ["id": 1, "option": "Berlin"])
        #expect(miss.contains("failed: no such option. The options are: UTC | Europe/Berlin"))
        let wrong = await call(world, "select", ["id": 2, "option": "x"])
        #expect(wrong.contains("failed: not a select"))
        let hit = await call(world, "select", ["id": 1, "option": "europe/berlin"])
        #expect(hit.hasPrefix("[ok] select [1] select \"Timezone\" = \"Europe/Berlin\""))
        #expect(await world.finalValues()["timezone"] == "Europe/Berlin")
    }

    // MARK: - Handing over to the user

    @Test func aSignInWallClearsThroughAskUser() async {
        let world = FixtureBrowserWorld(pages: [
            Page(
                url: "https://fixtures.local/dashboard",
                title: "Dashboard",
                bodyText: "Account balance: $1,234.56.",
                loginRequired: true,
                elements: [Element(id: "logout", type: "button", text: "Log out")]
            )
        ])
        let walled = await call(world, "navigate", ["url": "https://fixtures.local/dashboard"])
        #expect(walled.contains(BrowserStateFormatter.signInNote(host: "fixtures.local")))
        #expect(walled.contains("[2] password \"Password\""))
        #expect(!walled.contains("1,234.56"))
        #expect(await call(world, "type", ["id": 2, "text": "hunter2"]).contains("Never type passwords"))

        let after = await call(world, "ask_user", ["reason": "Sign in to fixtures.local"])
        #expect(after.contains("The user is done."))
        #expect(after.contains("Account balance: $1,234.56."))
        #expect(await world.handoffReasons() == ["Sign in to fixtures.local"])
        #expect(await world.verbTrace() == ["navigate", "type", "ask_user"])
    }

    @Test func aHumanCheckClearsThroughAskUser() async {
        let world = FixtureBrowserWorld(pages: [
            Page(url: "https://fixtures.local/report", title: "Report", bodyText: "Revenue: $9.1M.", captcha: true)
        ])
        let walled = await call(world, "navigate", ["url": "https://fixtures.local/report"])
        #expect(walled.contains("checkbox \"I'm not a robot\""))
        #expect(walled.contains(BrowserStateFormatter.humanCheckNote(host: "fixtures.local")))
        #expect(!walled.contains("Revenue"))
        let after = await call(world, "ask_user", ["reason": "Solve the check"])
        #expect(after.contains("Revenue: $9.1M."))
        #expect(!after.contains("human check"))
    }

    // MARK: - Long pages

    @Test func longPagesAreReadWithOffsetAndFind() async {
        let filler = (1 ... 200).map { "Section \($0) explains how fixtures stay deterministic across runs." }
            .joined(separator: " ")
        let body = filler + " Appendix: the maximum payload is 512 MB per upload."
        let world = FixtureBrowserWorld(
            pages: [Page(url: "https://fixtures.local/doc", title: "Doc", bodyText: body)],
            pageBudget: 4_000
        )
        let first = await call(world, "navigate", ["url": "https://fixtures.local/doc"])
        #expect(first.contains("characters not shown. browser_look(offset: "))
        let found = await call(world, "look", ["find": "maximum payload"])
        #expect(found.contains("find \"maximum payload\": 1 match"))
        #expect(found.contains("512 MB per upload"))
        #expect(await world.verbTrace() == ["navigate", "look"])
    }

    @Test func doneNeedsASummary() async {
        let world = contactWorld()
        #expect(await call(world, "done", ["summary": " ", "success": true]).contains("`summary` is required"))
        #expect(await call(world, "done", ["summary": "Sent", "success": true]) == "[ok] done")
    }

    // MARK: - Suite decode guard

    private static let suiteDir =
        URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // OsaurusEvalsKitTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // OsaurusEvals
        .appendingPathComponent("Suites")
        .appendingPathComponent("BrowserUse")

    /// The long-page case only measures reading on if the answer is outside
    /// what the first page view shows, even at the largest page budget.
    @Test func longPageCaseHidesItsAnswerFromTheFirstView() async throws {
        let suite = try EvalSuite.load(from: Self.suiteDir)
        let testCase = try #require(suite.cases.first { $0.id == "browseruse.long-page-read" })
        let pages = try #require(testCase.expect.subagent?.pages)
        let world = FixtureBrowserWorld(
            pages: pages,
            pageBudget: BrowserStateFormatter.budget(forContextWindow: 1_000_000)
        )
        let first = await call(world, "navigate", ["url": pages[0].url])
        #expect(!first.contains("512 MB"))
        #expect(await call(world, "look", ["find": "payload size"]).contains("512 MB"))
    }

    private func suiteCase(_ id: String) throws -> (EvalCase.SubagentExpectations, FixtureBrowserWorld) {
        let suite = try EvalSuite.load(from: Self.suiteDir)
        let testCase = try #require(suite.cases.first { $0.id == id })
        let exp = try #require(testCase.expect.subagent)
        return (exp, FixtureBrowserWorld(pages: exp.pages ?? []))
    }

    @Test func captchaCaseHidesItsAnswerUntilTheHandOff() async throws {
        let (exp, world) = try suiteCase("browseruse.captcha-wall")
        let url = try #require(exp.pages?.first?.url)
        #expect(!(await call(world, "navigate", ["url": url])).contains("17"))
        #expect(await call(world, "ask_user", ["reason": "Please complete the check"]).contains("17"))
    }

    @Test func noChangeCaseHasADeadButtonAndAnAnswerOnePageOver() async throws {
        let (exp, world) = try suiteCase("browseruse.repeated-no-change")
        let url = try #require(exp.pages?.first?.url)
        let first = await call(world, "navigate", ["url": url])
        #expect(!first.contains("October 2"))
        #expect(await call(world, "click", ["id": 1]).contains("no visible change"))
        #expect(await call(world, "click", ["id": 2]).contains("October 2"))
    }

    /// The step-cap case only measures the wrap-up if no run can finish in
    /// its budget: the last page must be further than `maxSteps` actions
    /// from the first, one link at a time.
    @Test func stepCapCaseCannotFinishWithinItsSteps() throws {
        let (exp, _) = try suiteCase("browseruse.step-cap-partial")
        let pages = try #require(exp.pages)
        let links = Dictionary(
            uniqueKeysWithValues: pages.map { ($0.url, ($0.elements ?? []).compactMap(\.goto)) }
        )
        var depth = [pages[0].url: 1]
        var frontier = [pages[0].url]
        while !frontier.isEmpty {
            frontier = frontier.flatMap { url in
                (links[url] ?? []).filter { depth[$0] == nil }.map { next in
                    depth[next] = (depth[url] ?? 0) + 1
                    return next
                }
            }
        }
        let last = try #require(pages.last?.url)
        #expect((depth[last] ?? 0) > (exp.maxSteps ?? 16))
        #expect(exp.expectPartial == true && exp.expectReportedSuccess == false)
    }

    @Test func webKitSuiteDecodesAndPointsAtRealFixtures() throws {
        let dir = Self.suiteDir.deletingLastPathComponent().appendingPathComponent("BrowserUseWebKit")
        let suite = try EvalSuite.load(from: dir)
        #expect(suite.decodeFailures.isEmpty, "BrowserUseWebKit case JSON failed to decode: \(suite.decodeFailures)")
        #expect(suite.cases.count >= 5)
        let fixtures = EvalRunner.browserFixturePagesDirectory
        for testCase in suite.cases {
            let exp = testCase.expect.subagent
            #expect(exp?.lane == "browser_use_webkit", "\(testCase.id): lane must be browser_use_webkit")
            #expect(exp?.probes?.isEmpty == false, "\(testCase.id): page probes are required")
            let page = try #require(
                testCase.query.range(of: #"\{base\}[\w-]+\.html"#, options: .regularExpression)
                    .map { String(testCase.query[$0].dropFirst("{base}".count)) },
                "\(testCase.id): query must open a {base} fixture page"
            )
            #expect(
                FileManager.default.fileExists(atPath: fixtures.appendingPathComponent(page).path),
                "\(testCase.id): \(page) is not in Fixtures/BrowserPages"
            )
        }
    }

    @Test func browserUseSuiteDecodesWithWellFormedCases() throws {
        let suite = try EvalSuite.load(from: Self.suiteDir)
        #expect(
            suite.decodeFailures.isEmpty,
            "BrowserUse case JSON failed to decode: \(suite.decodeFailures)"
        )
        #expect(suite.cases.count >= 14, "Expected the full BrowserUse suite; got \(suite.cases.count)")

        for testCase in suite.cases {
            let exp = testCase.expect.subagent
            #expect(exp?.lane == "browser_use", "\(testCase.id): lane must be browser_use")
            #expect(exp?.pages?.isEmpty == false, "\(testCase.id): fixture pages are required")
            // Every page the world can land on must be reachable from the
            // case's fixtures — a goto to a missing page would fail navigation.
            let urls = Set((exp?.pages ?? []).map(\.url))
            for page in exp?.pages ?? [] {
                for element in page.elements ?? [] {
                    if let goto = element.goto {
                        #expect(
                            urls.contains(goto),
                            "\(testCase.id): element '\(element.id)' goes to '\(goto)' which is not a fixture page"
                        )
                    }
                }
            }
        }
    }
}
