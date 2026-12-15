//
//  InlineCodeChineseRenderTests.swift
//  osaurusTests
//
//  Regression tests for issue #3740: CJK (Chinese/Japanese/Korean) and emoji
//  characters inside Markdown inline code spans must resolve fallback glyphs
//  instead of rendering zero-width null glyphs in TextKit 1.
//

import AppKit
import Foundation
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct InlineCodeChineseRenderTests {
    private static func layoutTextView(markdown: String, width: CGFloat = 600) -> SelectableNSTextView {
        let theme: ThemeProtocol = CustomizableTheme.dark()
        let attr = SelectableTextView.attributedString(
            for: [.paragraph(markdown)],
            width: width,
            theme: theme
        )
        let tv = SelectableNSTextView(usingTextLayoutManager: false)
        tv.frame = NSRect(x: 0, y: 0, width: width, height: 120)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = true
        tv.backgroundColor = NSColor(theme.surface.canvas)
        tv.textContainer?.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.lineFragmentPadding = 8
        tv.textStorage?.setAttributedString(attr)
        tv.layoutManager?.ensureLayout(for: tv.textContainer!)
        return tv
    }

    private static func glyphMetrics(in tv: SelectableNSTextView, substring: String, backwards: Bool = false)
        -> (glyphs: [CGGlyph], rect: NSRect)
    {
        let storage = tv.textStorage!
        let lm = tv.layoutManager!
        let ns = storage.string as NSString
        let range = ns.range(of: substring, options: backwards ? .backwards : [])
        precondition(range.location != NSNotFound, "Missing substring \(substring)")
        let gr = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var glyphs = [CGGlyph](repeating: 0, count: gr.length)
        lm.getGlyphs(in: gr, glyphs: &glyphs, properties: nil, characterIndexes: nil, bidiLevels: nil)
        let rect = lm.boundingRect(forGlyphRange: gr, in: tv.textContainer!)
        return (glyphs, rect)
    }

    @Test func chineseInlineCodeRendersVisibleNonZeroGlyphs() throws {
        let markdown = """
            Plain Chinese [中文] | Inline Chinese [`中文`] | Inline English [`Assistant`]
            Japanese [`日本語`] | Korean [`한국어`] | Mixed [`变量_name`]
            """
        let tv = Self.layoutTextView(markdown: markdown)

        let plainCN = Self.glyphMetrics(in: tv, substring: "中文", backwards: false)
        let codeCN = Self.glyphMetrics(in: tv, substring: "中文", backwards: true)
        let codeJP = Self.glyphMetrics(in: tv, substring: "日本語")
        let codeKR = Self.glyphMetrics(in: tv, substring: "한국어")

        #expect(plainCN.glyphs.count == 2)
        #expect(plainCN.glyphs.allSatisfy { $0 != 0 })
        #expect(codeCN.glyphs.count == 2, "Expected 2 CJK glyphs in inline code, got \(codeCN.glyphs)")
        #expect(codeCN.glyphs.allSatisfy { $0 != 0 }, "Null glyph in Chinese inline code: \(codeCN.glyphs)")
        #expect(codeCN.rect.width >= 16, "Chinese inline code collapsed to width \(codeCN.rect.width)")
        #expect(codeJP.glyphs.allSatisfy { $0 != 0 } && codeJP.rect.width >= 20)
        #expect(codeKR.glyphs.allSatisfy { $0 != 0 } && codeKR.rect.width >= 20)

        // Verify `.inlineCodeSpan` marker is preserved for downstream consumers (e.g. table headers),
        // while `.inlinePresentationIntent` has been stripped so TextKit 1 CJK fallback stays active.
        let ns = tv.textStorage!.string as NSString
        let codeRange = ns.range(of: "中文", options: .backwards)
        let attrs = tv.textStorage!.attributes(at: codeRange.location, effectiveRange: nil)
        #expect(attrs[.inlineCodeSpan] as? Bool == true)
        #expect(attrs[.inlinePresentationIntent] == nil)

        // Verify subsequent background-highlight edits (find-in-chat) do not regress the fixed font.
        tv.textStorage?.addAttribute(.backgroundColor, value: NSColor.yellow.withAlphaComponent(0.3), range: codeRange)
        tv.layoutManager?.ensureLayout(for: tv.textContainer!)
        let afterHighlight = Self.glyphMetrics(in: tv, substring: "中文", backwards: true)
        #expect(afterHighlight.glyphs.allSatisfy { $0 != 0 } && afterHighlight.rect.width >= 16)

        // Optional visual PNG dump for live inspection.
        if let dir = ProcessInfo.processInfo.environment["WORKFLOW_RENDER_DIR"] {
            let used = tv.layoutManager!.usedRect(for: tv.textContainer!)
            tv.frame = NSRect(x: 0, y: 0, width: 600, height: max(64, ceil(used.height) + 24))
            if let rep = tv.bitmapImageRepForCachingDisplay(in: tv.bounds) {
                tv.cacheDisplay(in: tv.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("inline-code-chinese.png"))
            }
        }
    }

    @Test func markdownTableChineseInlineCodeRendersVisibleGlyphs() throws {
        let theme: ThemeProtocol = CustomizableTheme.dark()
        let table = NativeMarkdownTableView()
        table.frame = NSRect(x: 0, y: 0, width: 520, height: 120)
        table.configure(
            headers: ["语言", "`中文标题`"],
            rows: [["Chinese", "[`中文`] / [`Assistant`]"]],
            width: 520,
            theme: theme
        )
        table.layoutSubtreeIfNeeded()

        // Find all child NSTextViews inside the table and confirm every `中文` span has non-zero glyphs.
        var foundHeaderCode = false
        var foundCellCode = false
        func visit(_ view: NSView) {
            if let tv = view as? NSTextView, let storage = tv.textStorage, let lm = tv.layoutManager,
                let tc = tv.textContainer
            {
                lm.ensureLayout(for: tc)
                let ns = storage.string as NSString
                for needle in ["中文标题", "中文"] {
                    let r = ns.range(of: needle)
                    guard r.location != NSNotFound else { continue }
                    let gr = lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
                    var glyphs = [CGGlyph](repeating: 0, count: gr.length)
                    lm.getGlyphs(in: gr, glyphs: &glyphs, properties: nil, characterIndexes: nil, bidiLevels: nil)
                    let rect = lm.boundingRect(forGlyphRange: gr, in: tc)
                    #expect(!glyphs.isEmpty && glyphs.allSatisfy { $0 != 0 })
                    #expect(rect.width >= 16)
                    if needle == "中文标题" { foundHeaderCode = true }
                    if needle == "中文" && storage.string.contains("Assistant") { foundCellCode = true }
                }
            }
            for sub in view.subviews { visit(sub) }
        }
        visit(table)
        #expect(foundHeaderCode)
        #expect(foundCellCode)
    }
}
