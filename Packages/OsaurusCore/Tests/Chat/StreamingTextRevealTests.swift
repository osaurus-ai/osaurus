//
//  StreamingTextRevealTests.swift
//  osaurusTests
//
//  How streamed text appears: an update touches only the characters that
//  changed and ends up identical to rendering the text in one go, and the
//  words it adds fade in one after another without moving anything.
//

import AppKit
import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct StreamingTextRevealTests {

    // MARK: - Storage edits

    private final class EditRecorder: NSObject, NSTextStorageDelegate {
        /// Only touched on the main thread, where the test edits the storage.
        nonisolated(unsafe) var edits: [(range: NSRange, delta: Int)] = []

        /// Before attribute fixing, which widens the range to the paragraph.
        nonisolated func textStorage(
            _ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions,
            range editedRange: NSRange, changeInLength delta: Int
        ) {
            guard editedMask.contains(.editedCharacters) else { return }
            edits.append((editedRange, delta))
        }
    }

    private func blocks(_ markdown: String) -> [SelectableTextBlock] {
        groupBlocksIntoSegments(parseBlocks(markdown), space: ThemeManager.shared.currentTheme.space).flatMap {
            segment -> [SelectableTextBlock] in
            if case .textGroup(let blocks) = segment.kind { return blocks }
            return []
        }
    }

    private func makeTextView() -> SelectableNSTextView {
        SelectableNSTextView(usingTextLayoutManager: false)
    }

    private func render(_ blocks: [SelectableTextBlock]) -> SelectableTextView {
        SelectableTextView(blocks: blocks, baseWidth: 600, theme: ThemeManager.shared.currentTheme)
    }

    @Test func aStreamedWordIsInsertedWithoutTouchingItsParagraph() throws {
        let textView = makeTextView()
        let storage = try #require(textView.textStorage)
        let coordinator = SelectableTextView.Coordinator()
        let start = "Intro.\n\nA paragraph with **bold**, `code`, a 🎉 and [a link](https://example.com) in it"
        var shown = blocks(start)
        storage.setAttributedString(render(shown).buildAttributedString(coordinator: coordinator))

        let recorder = EditRecorder()
        storage.delegate = recorder
        var text = start
        for word in [" and", " then", " more"] {
            let before = storage.length
            text += word
            let next = blocks(text)
            render(next).updateTextStorageIncrementally(
                textView: textView, oldBlocks: shown, newBlocks: next, coordinator: coordinator)
            shown = next
            let edit = try #require(recorder.edits.last)
            #expect(edit.range == NSRange(location: before, length: word.utf16.count))
            #expect(edit.delta == word.utf16.count)
        }
    }

    @Test(arguments: [
        "Plain text that **turns bold** and [links](https://example.com/a) out.\n\nNext one.",
        "Intro\n\n- first **item**\n- second\n\n1. one\n2. two\n\nAfter the list.",
        "# Title\n\nText\n\n> quoted\n> lines\n\nTail with `code` and 👩‍👩‍👧 family.",
        "| a | b |\n| --- | --- |\n| 1 | 2 |\n| 3 | 4 |\n\nDone.",
    ])
    func streamingEndsWithTheSameTextAsRenderingAtOnce(_ markdown: String) throws {
        for step in [1, 3, 7] {
            let textView = makeTextView()
            let storage = try #require(textView.textStorage)
            let coordinator = SelectableTextView.Coordinator()
            var shown: [SelectableTextBlock] = []
            var end = markdown.startIndex
            while end < markdown.endIndex {
                end = markdown.index(end, offsetBy: step, limitedBy: markdown.endIndex) ?? markdown.endIndex
                let next = blocks(StreamingMarkdownBalancer.balance(String(markdown[..<end])))
                render(next).updateTextStorageIncrementally(
                    textView: textView, oldBlocks: shown, newBlocks: next, coordinator: coordinator)
                shown = next
                #expect(coordinator.blockLengths.reduce(0, +) == storage.length)
                #expect(
                    storage.string == SelectableTextView.attributedString(
                        for: next, width: 600, theme: ThemeManager.shared.currentTheme
                    ).string, "after \(markdown[..<end].debugDescription)")
            }
            // Same attributes too, once both have been through a text storage.
            let whole = NSTextStorage(
                attributedString: SelectableTextView.attributedString(
                    for: shown, width: 600, theme: ThemeManager.shared.currentTheme))
            let full = NSRange(location: 0, length: storage.length)
            for key in [NSAttributedString.Key.font, .foregroundColor, .link, .paragraphStyle] {
                storage.enumerateAttribute(key, in: full) { value, range, _ in
                    whole.enumerateAttribute(key, in: range) { expected, part, _ in
                        // Separators carry no attributes of their own.
                        guard storage.mutableString.substring(with: part) != "\n" else { return }
                        #expect(
                            (value as? NSObject) == (expected as? NSObject),
                            "\(key.rawValue) at \(part), step \(step)")
                    }
                }
            }
        }
    }

    // MARK: - Fade

    private func fadingView(_ text: String) -> (NSTextView, TrailingTextFader) {
        let textView = makeTextView()
        textView.frame = NSRect(x: 0, y: 0, width: 600, height: 200)
        textView.textStorage?.setAttributedString(attributed(text))
        let fader = TrailingTextFader()
        fader.canAnimate = { _ in true }
        fader.resync(textView: textView)
        return (textView, fader)
    }

    private func attributed(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.foregroundColor: NSColor.black])
    }

    private func alpha(_ textView: NSTextView, at index: Int) -> CGFloat {
        let color = textView.layoutManager?.temporaryAttribute(
            .foregroundColor, atCharacterIndex: index, effectiveRange: nil) as? NSColor
        return color?.alphaComponent ?? 1
    }

    @Test func wordsFadeInOneAfterAnother() {
        let (textView, fader) = fadingView("Shown already. ")
        let start = textView.string.utf16.count
        textView.textStorage?.append(attributed("one two three four"))
        fader.recordAppend(textView: textView, now: 100)

        #expect(alpha(textView, at: 0) == 1, "text already shown never dims")
        #expect(alpha(textView, at: start) == 0)
        fader.step(now: 100.05)
        let first = alpha(textView, at: start)
        let last = alpha(textView, at: textView.string.utf16.count - 1)
        #expect(first > last, "earlier words are further along")
        #expect(first > 0 && first < 1)

        fader.step(now: 101)
        #expect(!fader.isAnimating)
        #expect(alpha(textView, at: start) == 1)
        #expect(alpha(textView, at: textView.string.utf16.count - 1) == 1)
    }

    @Test func aLargeBatchFadesInAFewPieces() {
        let (textView, fader) = fadingView("Go. ")
        textView.textStorage?.append(attributed(String(repeating: "word ", count: 400)))
        fader.recordAppend(textView: textView, now: 5)
        #expect(fader.isAnimating, "long batches fade like short ones")
        #expect(fader.activeRanges.count <= TrailingTextFader.maxPiecesPerBatch)
        #expect(fader.activeRanges.reduce(0) { $0 + $1.length } == 2_000)
        fader.step(now: 5 + TrailingTextFader.gapRange.upperBound + TrailingTextFader.fadeDuration)
        #expect(!fader.isAnimating, "and never fall behind")
    }

    @Test func shorteningTheTextKeepsTheFadesBeforeIt() {
        let (textView, fader) = fadingView("See ")
        textView.textStorage?.append(attributed("the guide [here](https"))
        fader.recordAppend(textView: textView, now: 1)
        textView.textStorage?.replaceCharacters(in: NSRange(location: 14, length: 12), with: attributed("here"))
        fader.recordAppend(textView: textView, now: 1.01)
        #expect(fader.isAnimating)
        #expect(fader.activeRanges.allSatisfy { $0.upperBound <= textView.string.utf16.count })
        fader.snap()
        #expect(!fader.isAnimating)
        #expect((0 ..< textView.string.utf16.count).allSatisfy { alpha(textView, at: $0) == 1 })
    }

    @Test func nothingFadesOffScreenOrWithSmoothStreamingOff() {
        let (textView, fader) = fadingView("Shown. ")
        fader.canAnimate = { _ in false }
        textView.textStorage?.append(attributed("more words"))
        fader.recordAppend(textView: textView, now: 1)
        #expect(!fader.isAnimating)
        #expect(alpha(textView, at: textView.string.utf16.count - 1) == 1)

        let key = "chatSmoothStreamingEnabled"
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        UserDefaults.standard.set(false, forKey: key)
        #expect(!TrailingTextFader.isEnabled)
    }

    @Test func wordRangesCoverTheTextAndNeverSplitACharacter() {
        for text in ["one two  three\nfour ", "日本語のテキストがここに続きます。", "👩‍👩‍👧👩‍👩‍👧👩‍👩‍👧👩‍👩‍👧👩‍👩‍👧", " ", "x"] {
            let string = text as NSString
            for limit in [1, 3, 12] {
                let ranges = TrailingTextFader.wordRanges(
                    in: string, range: NSRange(location: 0, length: string.length), limit: limit)
                #expect(ranges.count <= max(limit, 1))
                #expect(ranges.map { string.substring(with: $0) }.joined() == text)
                for range in ranges where range.location > 0 {
                    #expect(string.rangeOfComposedCharacterSequence(at: range.location).location == range.location)
                }
            }
        }
    }
}
