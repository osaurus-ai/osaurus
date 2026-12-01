//
//  BrowserStateFormatterTests.swift
//  OsaurusCore — Native Browser Use
//
//  The page view and outcome lines every Browser Use model reads.
//

import Foundation
import Testing

@testable import OsaurusCore

struct BrowserStateFormatterTests {

    private func page(_ items: [BrowserPageState.Item], screens: Int = 1) -> BrowserPageState {
        BrowserPageState(url: "https://shop.example/cart", title: "Cart", screen: 1, screens: screens, items: items)
    }

    @Test func rendersHeaderHeadingsTextAndControlLines() {
        let state = page(
            [
                .heading("Your cart"),
                .text("2 items"),
                .control(.init(id: 3, role: "textbox", name: "Coupon", value: "", states: ["required"])),
                .control(
                    .init(
                        id: 4,
                        role: "select",
                        name: "Shipping",
                        value: "Standard",
                        options: ["Standard", "Express"],
                        moreOptions: 2
                    )
                ),
                .control(.init(id: 5, role: "link", name: "Help", href: "/help")),
                .control(.init(id: 6, role: "button", name: "Checkout", states: ["disabled"], isNew: true)),
                .frame("https://pay.example/frame"),
            ],
            screens: 3
        )
        let view = BrowserStateFormatter.render(state, budget: 4000)
        #expect(
            view == """
                [page] Cart | https://shop.example/cart | screen 1 of 3
                ## Your cart
                2 items
                [3] textbox "Coupon" = "" required
                [4] select "Shipping" = "Standard"  options: Standard | Express | ... 2 more
                [5] link "Help" -> /help
                *[6] button "Checkout" disabled
                (embedded frame from https://pay.example/frame; its content can't be read)
                [/page]
                """
        )
    }

    @Test func emptyAndUntitledPagesSayso() {
        let view = BrowserStateFormatter.render(
            BrowserPageState(url: "about:blank", title: "", items: []),
            budget: 4000
        )
        #expect(view.hasPrefix("[page] (untitled) | about:blank | screen 1 of 1"))
        #expect(view.contains("(the page is empty)"))
    }

    @Test func longPagesKeepHeadAndTailAndSayHowToSeeTheRest() throws {
        let items = (1 ... 400).map { BrowserPageState.Item.text("Paragraph number \($0) of the article body.") }
        let state = page(items)
        let view = BrowserStateFormatter.render(state, budget: 4000)
        #expect(view.contains("Paragraph number 1 of"))
        #expect(view.contains("Paragraph number 400 of"))
        #expect(!view.contains("Paragraph number 200 of"))
        let note = try #require(view.split(separator: "\n").first { $0.hasPrefix("... ") && $0.contains("not shown") })
        #expect(note.contains("browser_look(offset: "))
        #expect(note.contains("browser_look(find: "))
        #expect(view.count < 4000 + 400, "the view stays near its budget")

        let offset = try #require(Int(note.split(separator: "offset: ")[1].prefix { $0.isNumber }))
        let next = BrowserStateFormatter.render(state, budget: 4000, offset: offset)
        let firstContinued = try #require(next.split(separator: "\n").dropFirst(2).first)
        let lastHead = try #require(
            view.split(separator: "\n").last { $0.hasPrefix("Paragraph") && !view.hasSuffix(String($0)) }
        )
        #expect(firstContinued != lastHead)
        #expect(next.contains("... more below: browser_look(offset: "))
    }

    @Test func longTextIsWrappedAtSentencesThenSpaces() {
        let sentences = (1 ... 40).map { "Sentence \($0) is here." }.joined(separator: " ")
        let lines = BrowserStateFormatter.wrap(sentences)
        #expect(lines.count > 1)
        #expect(lines.allSatisfy { $0.count <= BrowserStateFormatter.maxTextLine })
        #expect(lines.dropLast().allSatisfy { $0.hasSuffix(".") }, "cuts land on sentence ends")
        #expect(lines.joined(separator: " ") == sentences, "nothing is lost")

        let words = Array(repeating: "word", count: 300).joined(separator: " ")
        #expect(BrowserStateFormatter.wrap(words).allSatisfy { $0.count <= BrowserStateFormatter.maxTextLine })
        let unbroken = String(repeating: "x", count: 1_200)
        #expect(BrowserStateFormatter.wrap(unbroken).map(\.count) == [500, 500, 200])
        #expect(BrowserStateFormatter.wrap("short") == ["short"])
    }

    @Test func oneHugeParagraphCanStillBeReadToTheEnd() throws {
        let filler = (1 ... 600).map { "Filler sentence \($0) says nothing." }.joined(separator: " ")
        let state = page([.text(filler + " The answer is 512 MB. " + filler)])
        let view = BrowserStateFormatter.render(state, budget: 4000)
        #expect(!view.contains("512 MB"))
        var offset = try #require(Int(view.split(separator: "offset: ")[1].prefix { $0.isNumber }))
        var found = false
        for _ in 0 ..< 20 {
            let next = BrowserStateFormatter.render(state, budget: 4000, offset: offset)
            if next.contains("512 MB") { found = true; break }
            guard let more = next.split(separator: "\n").first(where: { $0.hasPrefix("... more below") }) else { break }
            offset = try #require(Int(more.split(separator: "offset: ")[1].prefix { $0.isNumber }))
        }
        #expect(found, "paging with offset reaches the middle of a single paragraph")
        let hit = BrowserStateFormatter.render(state, budget: 4000, find: "answer is")
        #expect(hit.contains("The answer is 512 MB."))
        #expect(hit.count < 4000)
    }

    @Test func pagesUnderBudgetAreNotCut() {
        let view = BrowserStateFormatter.render(page([.text("short")]), budget: 4000)
        #expect(!view.contains("not shown"))
    }

    @Test func offsetPastTheEndSaysSo() {
        let view = BrowserStateFormatter.render(page([.text("short")]), budget: 4000, offset: 99_999)
        #expect(view.contains("past the end of the page"))
    }

    @Test func findSearchesTheWholePageWithContext() {
        var items = (1 ... 400).map { BrowserPageState.Item.text("Filler line \($0) with nothing to see.") }
        items.insert(.text("Return policy: 30 days."), at: 250)
        items.insert(.control(.init(id: 77, role: "link", name: "Start a return", href: "/returns")), at: 251)
        let view = BrowserStateFormatter.render(page(items), budget: 4000, find: "return")
        #expect(view.contains("find \"return\": 2 matches"))
        #expect(view.contains("Return policy: 30 days."))
        #expect(view.contains("[77] link \"Start a return\" -> /returns"))
        #expect(view.contains("Filler line 250 with"), "one line of context before")
        #expect(!view.contains("Filler line 100 with"))
        let none = BrowserStateFormatter.render(page(items), budget: 4000, find: "warranty")
        #expect(none.contains("find \"warranty\": no matches on this page"))
    }

    @Test func budgetScalesWithContextAndIsClamped() {
        #expect(BrowserStateFormatter.budget(forContextWindow: 2_000) == 4_000)
        #expect(BrowserStateFormatter.budget(forContextWindow: 16_384) == 14_336)
        #expect(BrowserStateFormatter.budget(forContextWindow: 1_000_000) == 24_000)
    }

    @Test func outcomeLinesAndFailureDetection() {
        let target = BrowserStateFormatter.reference(id: 9, role: "button", name: "Send")
        let ok = BrowserStateFormatter.success(action: "click", target: target, result: "page changed")
        #expect(ok == "[ok] click [9] button \"Send\" -> page changed")
        #expect(!BrowserStateFormatter.isFailure(ok))
        let failed = BrowserStateFormatter.failure(
            action: "click",
            target: target,
            reason: "disabled",
            hint: "Fill the required fields first."
        )
        #expect(failed == "click [9] button \"Send\" failed: disabled. Fill the required fields first.")
        #expect(BrowserStateFormatter.isFailure(failed))
        #expect(BrowserStateFormatter.isFailure("[denied] the user declined"))
        #expect(BrowserStateFormatter.reference(id: 2, role: "clickable", name: "") == "[2] clickable")
    }

    @Test func condensingPageViewKeepsTheOutcomeAndTextButNoControls() {
        let state = page([
            .heading("Your cart"),
            .text("Total: $42.10"),
            .control(.init(id: 3, role: "button", name: "Checkout")),
        ])
        let view = BrowserStateFormatter.render(state, budget: 4000)
        let result = "[ok] click [1] button \"Go\" -> page changed\n" + view + "\nthe page showed an alert"
        let condensed = BrowserStateFormatter.condensingPageView(result)
        #expect(
            condensed
                == "[ok] click [1] button \"Go\" -> page changed\n"
                + "(earlier page Cart: text only, its controls are gone)\n## Your cart\nTotal: $42.10\n"
                + "the page showed an alert"
        )
        #expect(BrowserStateFormatter.condensingPageView("no page here") == "no page here")
    }

    @Test func condensingCapsTheText() {
        let state = page([.text(String(repeating: "word ", count: 200))])
        let view = BrowserStateFormatter.render(state, budget: 4000)
        let condensed = BrowserStateFormatter.condensingPageView(view, limit: 100)
        #expect(condensed.count < 220, "\(condensed.count)")
        #expect(condensed.hasSuffix("(rest of this page cut)"))
        #expect(!condensed.contains("[page]"))
    }

    @Test func decodesTheEngineObservation() throws {
        let raw: [String: Any] = [
            "url": "https://a.example/", "title": "A", "screen": 2, "screens": 5.0, "truncated": false,
            "items": [
                ["t": "h", "level": 1, "text": "Welcome"],
                ["t": "x", "text": "Hello"],
                ["t": "c", "id": 4.0, "role": "button", "name": "Go", "states": ["disabled"], "isNew": true],
                ["t": "c", "id": 5, "role": "select", "name": "Size", "options": ["S", "M"], "more": 3],
                ["t": "c", "role": "button", "name": "no id is dropped"],
                ["t": "f", "src": "https://x.example/"],
                ["t": "?", "text": "unknown kinds are dropped"],
            ],
        ]
        let state = try #require(BrowserPageState(script: raw))
        #expect(state.screen == 2 && state.screens == 5)
        #expect(state.items.count == 5)
        #expect(state.control(id: 4)?.isNew == true)
        #expect(state.control(id: 4)?.states == ["disabled"])
        #expect(state.control(id: 5)?.moreOptions == 3)
        #expect(BrowserPageState(script: "nope") == nil)
    }
}
