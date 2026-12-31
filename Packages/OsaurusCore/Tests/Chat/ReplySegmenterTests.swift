//
//  ReplySegmenterTests.swift
//  osaurusTests
//
//  A long reply is cut into rows. The cuts must not change what the reply
//  says or how it reads, must not move while it streams, and must land in the
//  same places once it is finished.
//

import AppKit
import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct ReplySegmenterTests {

    // MARK: - Fixtures

    private static let sentence = "The parser keeps **finished** blocks and reads the `tail` again. "

    /// Every block kind, with the shapes that are easy to cut wrongly: blank
    /// lines inside fences and math, loose lists, tables, nested fences.
    private static let mixedUnit = """
        ## Section

        \(String(repeating: sentence, count: 5))

        \(String(repeating: sentence, count: 3))

        - First point

        - Second point, after a blank line

          still the second point

        1. One

        2. Two

        ```swift
        let a = 1

        let b = 2

        func after() {}
        ```

        | Name | Value |
        | --- | --- |
        | a | 1 |

        > A quote.

        > Another quote.

        $$
        x^2

        + y^2
        $$

        ````markdown
        ```swift
        nested

        fence
        ```
        ````

        ---

        Closing words for the section.


        """

    private static func repeated(_ unit: String, atLeast length: Int) -> String {
        var text = ""
        while text.utf8.count < length { text += unit }
        return text
    }

    private static func rows(of text: String) -> [String] {
        let turn = ChatTurn(role: .assistant, content: "")
        let reply = turn.finishedReply(text)
        return reply.finished.map(\.text) + [reply.tail]
    }

    private static func streamedRows(of text: String, chunk: Int) -> [String] {
        let turn = ChatTurn(role: .assistant, content: "")
        var rest = Substring(text)
        var seen: [String] = []
        while !rest.isEmpty {
            turn.appendContent(String(rest.prefix(chunk)))
            rest = rest.dropFirst(chunk)
            let finished = turn.liveReply().finished.map(\.text)
            // A finished part never changes again.
            #expect(Array(finished.prefix(seen.count)) == seen)
            seen = finished
        }
        let reply = turn.liveReply()
        return reply.finished.map(\.text) + [reply.tail]
    }

    private static func trimmed(_ rows: [String]) -> [String] {
        rows.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    // MARK: - Cuts

    @Test func ordinaryRepliesStayWhole() {
        let text = String(repeating: Self.sentence + "\n\n", count: 40)
        #expect(text.utf8.count < ReplySegmenter.minimumLength)
        #expect(Self.rows(of: text) == [text])
    }

    @Test func cutsKeepEveryBlock() {
        let text = Self.repeated(Self.mixedUnit, atLeast: 60_000)
        let rows = Self.rows(of: text)
        #expect(rows.count > 8)
        #expect(rows.flatMap { parseBlocks($0).map(\.kind) } == parseBlocks(text).map(\.kind))
        for row in rows.dropLast() {
            #expect(row.utf8.count < ReplySegmenter.minimumLength * 3)
        }
    }

    @Test(arguments: [7, 61, 997])
    func cutsLandInTheSamePlacesStreamedAndFinished(chunk: Int) {
        let text = Self.repeated(Self.mixedUnit, atLeast: 24_000)
        let whole = Self.trimmed(Self.rows(of: text.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(Self.trimmed(Self.streamedRows(of: "\n\n" + text, chunk: chunk)) == whole)
    }

    @Test func aFenceIsNeverCut() {
        let code = "```python\n" + String(repeating: "value = 1\n\n", count: 2_000) + "```"
        let rows = Self.rows(of: "Intro.\n\n" + code + "\n\n" + String(repeating: Self.sentence, count: 40))
        #expect(rows.contains { $0.contains(code) })
    }

    @Test func numberedListsKeepCounting() {
        let list = (1 ... 400).map { "\($0). \(Self.sentence)" }.joined(separator: "\n\n")
        #expect(Self.rows(of: list).count == 1)
    }

    @Test func aHeadingStaysWithItsText() {
        let unit = "## Heading\n\n" + String(repeating: Self.sentence, count: 6) + "\n\n"
        for row in Self.rows(of: Self.repeated(unit, atLeast: 40_000)) {
            #expect(!(row.split(separator: "\n").last ?? "").hasPrefix("#"))
        }
    }

    @Test func windowsLineEndingsStayWhole() {
        let text = String(repeating: Self.sentence + "\r\n\r\n", count: 300)
        #expect(Self.rows(of: text) == [text])
    }

    @Test func replacingTheTextStartsOver() {
        let turn = ChatTurn(role: .assistant, content: "")
        turn.appendContent(Self.repeated(Self.mixedUnit, atLeast: 20_000))
        #expect(!turn.liveReply().finished.isEmpty)
        turn.content = "Short."
        let reply = turn.liveReply()
        #expect(reply.finished.isEmpty)
        #expect(reply.tail == "Short.")
    }

    // MARK: - Blocks

    private static func blocks(_ turn: ChatTurn, streaming: Bool) -> [ContentBlock] {
        ContentBlock.generateBlocks(from: [turn], streamingTurnId: streaming ? turn.id : nil, agentName: "Osaurus")
    }

    private static func paragraphs(_ blocks: [ContentBlock]) -> [ContentBlock] {
        blocks.filter { if case .paragraph = $0.kind { return true } else { return false } }
    }

    @Test func onlyTheLastRowStreams() {
        let turn = ChatTurn(role: .assistant, content: "")
        turn.appendContent(Self.repeated(Self.mixedUnit, atLeast: 30_000))
        let before = Self.paragraphs(Self.blocks(turn, streaming: true))
        turn.appendContent("a few more words")
        let after = Self.paragraphs(Self.blocks(turn, streaming: true))
        #expect(before.count > 3)
        #expect(before.dropLast() == after.dropLast())
        #expect(before.last?.id == after.last?.id)
        let streaming = after.map { block -> Bool in
            if case let .paragraph(_, _, isStreaming, _) = block.kind { return isStreaming } else { return false }
        }
        #expect(streaming == Array(repeating: false, count: after.count - 1) + [true])
        #expect(after.map(\.continuesReply) == [false] + Array(repeating: true, count: after.count - 1))
        #expect(after.map { $0.seamAfter != nil } == Array(repeating: true, count: after.count - 1) + [false])
    }

    @Test func finishingKeepsEveryRow() {
        let turn = ChatTurn(role: .assistant, content: "")
        turn.appendContent(Self.repeated(Self.mixedUnit, atLeast: 30_000))
        let streaming = Self.paragraphs(Self.blocks(turn, streaming: true))
        let finished = Self.paragraphs(Self.blocks(turn, streaming: false))
        #expect(streaming.map(\.id) == finished.map(\.id))
        for (before, after) in zip(streaming, finished).dropLast() {
            #expect(before.kind == after.kind)
            #expect(before.position == after.position, "\(before.id)")
            #expect(before.seamBefore == after.seamBefore && before.seamAfter == after.seamAfter)
        }
    }

    @Test func chartsSurviveCuts() {
        let chart = "```chart\n{\"chartType\":\"bar\",\"categories\":[\"a\"],\"series\":[{\"name\":\"s\",\"data\":[1]}]}\n```\n\n"
        let prose = String(repeating: Self.sentence, count: 5) + "\n\n"
        let text = Self.repeated(prose, atLeast: 6_000) + chart + Self.repeated(prose, atLeast: 12_000)
        let turn = ChatTurn(role: .assistant, content: text)
        let blocks = Self.blocks(turn, streaming: false)
        #expect(blocks.filter { if case .chart = $0.kind { return true } else { return false } }.count == 1)
        #expect(Set(blocks.map(\.id)).count == blocks.count)
    }

    @Test func aLongReplyDoesNotPushOutEarlierMessages() {
        let question = ChatTurn(role: .user, content: "The first question")
        let reply = ChatTurn(role: .assistant, content: "")
        reply.appendContent(Self.repeated(Self.mixedUnit, atLeast: 600_000))
        let blocks = BlockMemoizer().blocks(
            from: [question, reply], streamingTurnId: reply.id, agentName: "Osaurus")
        #expect(blocks.count > 80)
        #expect(blocks.contains { $0.turnId == question.id })
    }

    @Test func olderRowsStayWhenAReplyStartsAndEnds() {
        var turns: [ChatTurn] = []
        for i in 0 ..< 60 {
            turns.append(ChatTurn(role: .user, content: "Question \(i)"))
            turns.append(ChatTurn(role: .assistant, content: "Answer \(i)"))
        }
        let memoizer = BlockMemoizer()
        let before = memoizer.blocks(from: turns, streamingTurnId: nil, agentName: "Osaurus")
        #expect(before.count > 80)
        let reply = ChatTurn(role: .assistant, content: "Now")
        turns += [ChatTurn(role: .user, content: "One more"), reply]
        let during = memoizer.blocks(from: turns, streamingTurnId: reply.id, agentName: "Osaurus")
        let after = memoizer.blocks(from: turns, streamingTurnId: nil, agentName: "Osaurus")
        #expect(during.first?.id == before.first?.id)
        #expect(after.first?.id == before.first?.id)
    }

    // MARK: - Layout

    private static func rowHeight(_ block: ContentBlock, width: CGFloat, theme: any ThemeProtocol) -> CGFloat {
        guard case let .paragraph(_, text, isStreaming, role) = block.kind else { return 0 }
        let scoped = theme.catalogFamily(29)
        let view = NativeMarkdownView()
        view.setJoins(previous: block.seamBefore != nil, next: block.seamAfter != nil)
        view.configure(text: text, width: width, theme: scoped, cacheKey: nil, isStreaming: isStreaming)
        return view.measuredHeight(for: width)
            + NativeMessageCellView.paragraphTopInset(for: block, role: role, theme: scoped)
            + NativeMessageCellView.paragraphBottomInset(for: block, role: role, theme: scoped)
    }

    /// The rows together are as tall as the reply in one row, so making a cut
    /// moves nothing on screen.
    @Test func cutRowsTakeTheSameSpace() {
        let theme = ThemeManager.shared.currentTheme
        let text =
            Self.repeated("## Section\n\n" + String(repeating: Self.sentence, count: 7) + "\n\n", atLeast: 20_000)
        let turn = ChatTurn(role: .assistant, content: text)
        let rows = Self.paragraphs(Self.blocks(turn, streaming: false))
        #expect(rows.count > 3)
        let split = rows.map { Self.rowHeight($0, width: 700, theme: theme) }.reduce(0, +)
        let whole = Self.rowHeight(
            .paragraph(
                turnId: turn.id, index: 0, text: text, isStreaming: false, role: .assistant, position: .middle),
            width: 700, theme: theme)
        // Each row rounds its height up to a whole point.
        #expect(abs(split - whole) <= CGFloat(rows.count), "split \(split), whole \(whole)")
    }

    @Test func seamGapsMatchTheGapInsideARow() {
        let theme = ThemeManager.shared.currentTheme
        func gap(_ first: String, _ second: String) -> CGFloat {
            func height(_ text: String) -> CGFloat {
                let view = NativeMarkdownView()
                view.configure(
                    text: text, width: 600, theme: theme.catalogFamily(29), cacheKey: nil, isStreaming: false)
                return view.measuredHeight(for: 600)
            }
            return height(first + "\n\n" + second) - height(first) - height(second)
        }
        let kinds = ["Plain words.", "## Heading", "#### Small heading", "---"]
        let padding = ReplySeam.textPaddingTop + ReplySeam.textPaddingBottom
        for after in kinds {
            let blocks = parseBlocks("Plain words.\n\n" + after)
            let seam = ReplySeam(before: .init(blocks[0].kind), after: .init(blocks[1].kind))
            // Two rows apart carry one more set of paddings than one row.
            #expect(abs(gap("Plain words.", after) + padding - seam.gap(theme: theme)) <= 1, "\(after)")
        }
    }

    // MARK: - One reply across rows

    private typealias Thread = ChatThreadSmoothnessTests.Thread

    private static func longThread(_ reply: String) async -> Thread {
        let thread = Thread(width: 900, height: 700)
        thread.turns = [
            ChatTurn(role: .user, content: "Write at length."), ChatTurn(role: .assistant, content: reply),
        ]
        thread.apply()
        await thread.settle(0.3)
        return thread
    }

    /// Numbered so every part of the text can be told apart.
    private static func numberedProse(_ count: Int) -> String {
        (1 ... count).map { "Item number \($0) here. " + String(repeating: sentence, count: 3) }
            .joined(separator: "\n\n")
    }

    private static func textViews(_ view: NSView) -> [SelectableNSTextView] {
        view.subviews.flatMap { ($0 as? SelectableNSTextView).map { [$0] } ?? textViews($0) }
    }

    @Test func everyRowStartsAtTheSameEdge() async {
        let thread = await Self.longThread(Self.numberedProse(120))
        defer { thread.window.close() }
        var edges: Set<CGFloat> = []
        var widths: Set<CGFloat> = []
        var rows = 0
        for row in 0 ..< thread.tableView.numberOfRows {
            thread.userScroll(toY: thread.tableView.rect(ofRow: row).minY)
            await thread.settle(0.05)
            guard let cell = thread.tableView.view(atColumn: 0, row: row, makeIfNecessary: true)
                    as? NativeMessageCellView,
                cell.currentBlockId?.hasPrefix("para-") == true
            else { continue }
            rows += 1
            for view in Self.textViews(cell) {
                let frame = view.convert(view.bounds, to: thread.tableView)
                edges.insert(frame.minX)
                widths.insert(frame.width)
            }
        }
        #expect(rows > 3)
        #expect(edges.count == 1, "\(edges)")
        #expect(widths.count == 1, "\(widths)")
    }

    /// A drag from the first line to the last one passes rows that are gone
    /// from the screen, and from the table, by the time it ends.
    @Test func aSelectionKeepsRowsThatScrolledAway() async {
        let thread = await Self.longThread(Self.numberedProse(120))
        let selection = ChatCrossSelection.shared
        defer {
            selection.clear()
            thread.window.close()
        }
        thread.userScroll(toY: 0)
        await thread.settle(0.1)
        let table = thread.tableView
        let first = Self.textViews(table).filter { $0.string.contains("Item number 1 here") }.first
        guard let first else {
            Issue.record("the first row is not on screen")
            return
        }
        let start = first.convert(NSPoint(x: 0, y: 6), to: table)
        var y: CGFloat = 0
        while y < table.frame.height - thread.clip.bounds.height {
            y = min(y + 200, table.frame.height - thread.clip.bounds.height)
            thread.userScroll(toY: y)
            thread.layout()
            selection.updateSelection(
                in: table, from: start, to: NSPoint(x: 600, y: thread.clip.bounds.maxY - 1))
        }
        let numbers = selection.selectionString.matches(of: /Item number (\d+) here/).compactMap { Int($0.1) }
        #expect(numbers == Array(1 ... 120))

        // Rows filled again on the way back up show their highlight.
        thread.userScroll(toY: 0)
        await thread.settle(0.1)
        let visible = Self.textViews(table).filter { $0.string.contains("Item number") && !$0.visibleRect.isEmpty }
        #expect(!visible.isEmpty)
        #expect(visible.allSatisfy { ($0.crossSelectionRange?.length ?? 0) > 0 })

        // Dragging back up lets go of everything below.
        selection.updateSelection(in: table, from: start, to: NSPoint(x: 600, y: start.y + 60))
        #expect(!selection.selectionString.contains("Item number 100 here"))

        selection.clear()
        #expect(Self.textViews(table).allSatisfy { $0.crossSelectionRange == nil })
    }

    @Test func findCountsTheSameAcrossRows() async {
        let text = Self.numberedProse(120)
        let turn = ChatTurn(role: .assistant, content: text)
        let rows = Self.paragraphs(Self.blocks(turn, streaming: false))
        #expect(rows.count > 3)
        for query in ["parser", "number 7", "the `tail`", "e"] {
            let split = rows.compactMap(\.searchableText)
                .map { ChatFindMatcher.occurrenceCount(of: query, in: $0) }.reduce(0, +)
            #expect(split == ChatFindMatcher.occurrenceCount(of: query, in: text), "\(query)")
        }
    }

    @Test func redactionsAreMarkedInEveryRow() async {
        let phone = "555-010-7788"
        let text = (1 ... 90).map { "Line \($0): call \(phone). " + String(repeating: Self.sentence, count: 3) }
            .joined(separator: "\n\n")
        let turn = ChatTurn(role: .assistant, content: text)
        let rows = Self.paragraphs(Self.blocks(turn, streaming: false))
        #expect(rows.count > 3)
        let theme = ThemeManager.shared.currentTheme
        var marked = 0
        for row in rows {
            guard case let .paragraph(_, text, _, _) = row.kind else { continue }
            let view = NativeMarkdownView()
            view.configure(text: text, width: 600, theme: theme, cacheKey: nil, isStreaming: false)
            view.setRedactionHighlights(
                [phone: RedactionHighlight(placeholderToken: "[PHONE_1]", direction: .inbound)], theme: theme)
            for storage in Self.textViews(view).compactMap(\.textStorage) {
                storage.enumerateAttribute(
                    .redactionPlaceholder, in: NSRange(location: 0, length: storage.length)
                ) { value, _, _ in if value != nil { marked += 1 } }
            }
        }
        #expect(marked == 90)
    }

    // MARK: - Growing blocks

    /// Streams `text` into one view and checks it always holds what a view
    /// given the whole text at once would.
    private static func expectStreamedTextMatches(_ text: String, chunk: Int, from start: Int) {
        let theme = ThemeManager.shared.currentTheme
        func textViews(_ view: NSView) -> [NSTextView] {
            view.subviews.flatMap { ($0 as? NSTextView).map { [$0] } ?? textViews($0) }
        }
        func contents(_ view: NativeMarkdownView) -> [NSAttributedString] {
            textViews(view).map {
                let text = NSMutableAttributedString(attributedString: $0.textStorage!)
                // A formula is an image drawn anew each time.
                text.removeAttribute(.attachment, range: NSRange(location: 0, length: text.length))
                return text
            }
        }
        let streamed = NativeMarkdownView()
        var end = start
        while end <= text.count {
            let shown = String(text.prefix(end))
            streamed.configure(text: shown, width: 600, theme: theme, cacheKey: nil, isStreaming: true)
            let whole = NativeMarkdownView()
            whole.configure(text: shown, width: 600, theme: theme, cacheKey: nil, isStreaming: true)
            let (a, b) = (contents(streamed), contents(whole))
            #expect(a.map(\.string) == b.map(\.string), "at \(end)")
            #expect(a == b, "attributes at \(end)")
            #expect(streamed.measuredHeight(for: 600) == whole.measuredHeight(for: 600), "at \(end)")
            if a != b { return }
            end += chunk
        }
    }

    @Test(arguments: [
        "Plain words, with *emphasis, over a comma* and **bold text. More bold** then `code, with. stops` here. ",
        "A [link, with a comma](https://example.com/a,b) and https://example.com/x, then snake_case_name, 2 * 3 * 4. ",
        "One, two, three, four, five, six, seven, eight, nine, ten, ",
        "Costs $5, or $x^2, y$ in math. Then ~~struck, out~~ and <https://example.com>. ",
        "Emoji 👩‍👩‍👧, accents é, 中文，字符. And a line\nbreak, inside. ",
    ])
    func aGrowingParagraphIsStyledLikeAWholeOne(sentence: String) {
        Self.expectStreamedTextMatches(String(repeating: sentence, count: 40), chunk: 37, from: 1_480)
    }

    @Test func anOpenFenceGrowsLikeAWholeOne() {
        let fences = [
            "Intro.\n\n```swift\nfunc a() {\n\n    b()\n}\n```\n\nAfter `it`.",
            "  ```python\n  indented\n    more\n  ```\nText",
            "````md\n```swift\nlet a = 1\n```\n\n````\n\nDone",
            "~~~\nplain\n~~~\n\n```\nbare\n\nfence\n```",
            "$$\n```\nx\n$$\ny^2\n```\n",
            "```js\r\nlet a\r\n\r\nlet b\r\n```\r\nText",
            "```swift\n\n\nlet late = 1\n",
        ]
        for text in fences {
            var parser = StreamingMarkdownParser()
            for end in 1 ... text.count {
                let shown = String(text.prefix(end))
                #expect(
                    parser.parse(shown).map(\.kind) == parseBlocks(StreamingMarkdownBalancer.balance(shown)).map(\.kind),
                    "\(shown.debugDescription)")
            }
        }
    }
}
