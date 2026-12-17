//
//  BareURLLinkerTests.swift
//  osaurusTests
//
//  Tests for bare http/https URL linking across SelectableTextView,
//  NativeMarkdownTableView, SwiftUI AttributedString surfaces, CJK/punctuation
//  boundary consistency with RegexEntityDetector, and streaming stability.
//

import AppKit
import Foundation
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct BareURLLinkerTests {
    private let theme: any ThemeProtocol = CustomizableTheme.light()

    private struct LinkedRun: Equatable {
        let text: String
        let url: String
    }

    private func renderParagraph(_ markdown: String) -> NSMutableAttributedString {
        SelectableTextView.attributedString(
            for: [.paragraph(markdown)],
            width: 600,
            theme: theme
        )
    }

    private func linkedRuns(in attr: NSAttributedString) -> [LinkedRun] {
        let ns = attr.string as NSString
        var runs: [LinkedRun] = []
        attr.enumerateAttribute(.link, in: NSRange(location: 0, length: attr.length), options: []) { value, range, _ in
            guard let value else { return }
            let urlStr: String
            if let url = value as? URL {
                urlStr = url.absoluteString
            } else if let str = value as? String {
                urlStr = str
            } else {
                urlStr = String(describing: value)
            }
            runs.append(LinkedRun(text: ns.substring(with: range), url: urlStr))
        }
        return runs
    }

    // MARK: - Step 0 Shapes

    @Test("Step 0: paragraph that is only a bare URL is clickable and link-styled")
    func bareURLOnlyParagraph() {
        let attr = renderParagraph("https://example.com")
        let runs = linkedRuns(in: attr)
        #expect(runs == [LinkedRun(text: "https://example.com", url: "https://example.com")])

        let attrs = attr.attributes(at: 0, effectiveRange: nil)
        #expect(attrs[.foregroundColor] as? NSColor == NSColor(theme.text.link))
        #expect(attrs[.underlineStyle] as? Int == NSUnderlineStyle.single.rawValue)
    }

    @Test("Step 0: two bare URLs separated by ' ； ' are both clickable")
    func twoBareURLsSeparatedByFullwidthSemicolonWithSpaces() {
        let attr = renderParagraph("https://example.com/a ； https://example.com/b")
        #expect(
            linkedRuns(in: attr) == [
                LinkedRun(text: "https://example.com/a", url: "https://example.com/a"),
                LinkedRun(text: "https://example.com/b", url: "https://example.com/b"),
            ]
        )
    }

    @Test("Step 0: two bare URLs separated directly by '；' without spaces are both clickable")
    func twoBareURLsSeparatedByFullwidthSemicolonTight() {
        for input in [
            "https://example.com/a；https://example.com/b",
            "**链接**：https://example.com/a；https://example.com/b",
        ] {
            let attr = renderParagraph(input)
            #expect(
                linkedRuns(in: attr) == [
                    LinkedRun(text: "https://example.com/a", url: "https://example.com/a"),
                    LinkedRun(text: "https://example.com/b", url: "https://example.com/b"),
                ],
                "Failed for input: \(input)"
            )
        }
    }

    @Test("Step 0: bare URL inside a sentence with bold text is clickable")
    func bareURLWithBoldText() {
        let attr = renderParagraph("See **docs** at https://example.com/guide now")
        #expect(
            linkedRuns(in: attr) == [
                LinkedRun(text: "https://example.com/guide", url: "https://example.com/guide")
            ]
        )

        // Italicized bare URL (`_url_`) keeps its link because markdown strips the delimiters.
        let italic = renderParagraph("See _https://example.com/italic_ here")
        #expect(
            linkedRuns(in: italic) == [
                LinkedRun(text: "https://example.com/italic", url: "https://example.com/italic")
            ]
        )
    }

    @Test("Step 0: explicit markdown link [url](url) is linked once without double-linking")
    func markdownLinkURLToURL() {
        let attr = renderParagraph("[https://example.com](https://example.com)")
        #expect(attr.string == "https://example.com")
        #expect(
            linkedRuns(in: attr) == [
                LinkedRun(text: "https://example.com", url: "https://example.com")
            ]
        )
    }

    @Test("Step 0: angle-bracket autolink <url> is clickable")
    func angleBracketAutolink() {
        let attr = renderParagraph("<https://example.com>")
        #expect(attr.string == "https://example.com")
        #expect(
            linkedRuns(in: attr) == [
                LinkedRun(text: "https://example.com", url: "https://example.com")
            ]
        )
    }

    // MARK: - CJK & Punctuation Boundaries

    @Test("URL followed by Chinese clauses stops at CJK fullwidth punctuation on both fast and markdown paths")
    func urlFollowedByChineseClause() {
        let cases: [(String, String)] = [
            ("请访问 https://example.com/docs，然后帮我总结一下。", "https://example.com/docs"),
            ("看看这个链接https://example.com/docs，然后继续。", "https://example.com/docs"),
            ("详情见 https://example.com/a；下一个见说明", "https://example.com/a"),
            ("地址是 https://example.com/a。", "https://example.com/a"),
            ("参考 https://example.com/a：包含完整示例", "https://example.com/a"),
            ("太好了 https://example.com/a！快看", "https://example.com/a"),
            ("是这个吗 https://example.com/a？请确认", "https://example.com/a"),
            ("（https://example.com/a）说明", "https://example.com/a"),
            ("【https://example.com/a】官网", "https://example.com/a"),
            ("《https://example.com/a》手册", "https://example.com/a"),
            ("参考 https://example.com/a、文档", "https://example.com/a"),
            ("「https://example.com/a」与“https://example.com/b”", "https://example.com/a"),
            // Markdown path (bold and underscore trigger NSAttributedString(markdown:))
            ("**重要**：访问 https://example.com/a；查看详情", "https://example.com/a"),
            ("查看 https://example.com/foo_bar，然后告诉我", "https://example.com/foo_bar"),
            ("**维基**：https://zh.wikipedia.org/wiki/北京。", "https://zh.wikipedia.org/wiki/%E5%8C%97%E4%BA%AC"),
        ]

        for (input, expectedURL) in cases {
            let attr = renderParagraph(input)
            let runs = linkedRuns(in: attr)
            #expect(runs.first?.url == expectedURL, "Input: \(input) -> got \(runs)")
            // Ensure no linked run swallowed CJK fullwidth punctuation.
            for run in runs {
                for ch in BareURLLinker.unicodeStopPunctuation {
                    #expect(!run.text.contains(ch), "Run '\(run.text)' swallowed '\(ch)' in input '\(input)'")
                }
            }
        }
    }

    @Test("URL at end of sentence trims trailing ASCII punctuation and unbalanced closers")
    func trimsTrailingASCIIPunctuation() {
        let cases: [(String, String)] = [
            ("Visit https://example.com.", "https://example.com"),
            ("Visit https://example.com...", "https://example.com"),
            ("Check https://example.com, then reply.", "https://example.com"),
            ("See https://example.com; more below.", "https://example.com"),
            ("Link: https://example.com: click it.", "https://example.com"),
            ("Awesome https://example.com!", "https://example.com"),
            ("Did you check https://example.com?", "https://example.com"),
            ("(See https://example.com).", "https://example.com"),
            ("[https://example.com].", "https://example.com"),
            ("{https://example.com}.", "https://example.com"),
            ("\"https://example.com\",", "https://example.com"),
            ("'https://example.com'.", "https://example.com"),
            ("**Note:** {https://example.com}", "https://example.com"),
        ]

        for (input, expected) in cases {
            let attr = renderParagraph(input)
            #expect(
                linkedRuns(in: attr) == [LinkedRun(text: expected, url: expected)],
                "Input: \(input)"
            )
        }
    }

    @Test("Balanced parentheses and brackets inside URLs stay part of the link")
    func balancedParenthesesAndBrackets() {
        let wiki = "https://en.wikipedia.org/wiki/Swift_(programming_language)"
        for input in [
            wiki,
            "Read \(wiki).",
            "(Read \(wiki))",
            "(Read \(wiki)).",
            "See **Swift** at (\(wiki)).",
        ] {
            let attr = renderParagraph(input)
            #expect(
                linkedRuns(in: attr) == [LinkedRun(text: wiki, url: wiki)],
                "Input: \(input)"
            )
        }

        let ipv6 = "http://[::1]:8080/health"
        #expect(
            linkedRuns(in: renderParagraph("Check [\(ipv6)]."))
                == [LinkedRun(text: ipv6, url: ipv6)]
        )
    }

    @Test("URL with query string, ampersands, and fragment stays intact")
    func queryStringWithAmpersands() {
        let url = "https://example.com/search?q=swift&page=2&lang=zh-CN#results"
        let attr = renderParagraph("Results: \(url).")
        #expect(linkedRuns(in: attr) == [LinkedRun(text: url, url: url)])
    }

    // MARK: - Inline Code & Existing Markdown Links

    @Test("URL inside inline code stays unlinked")
    func urlInInlineCodeStaysUnlinked() {
        for input in [
            "`https://example.com`",
            "Run `https://example.com/api?a=1&b=2` in curl.",
            "**`https://example.com`**",
        ] {
            let attr = renderParagraph(input)
            #expect(linkedRuns(in: attr).isEmpty, "Inline code URL should stay unlinked in: \(input)")
        }

        // Mixed: inline code stays unlinked while adjacent bare URL is linked.
        let mixed = renderParagraph("Compare `https://code.example.com` with https://live.example.com.")
        #expect(
            linkedRuns(in: mixed) == [
                LinkedRun(text: "https://live.example.com", url: "https://live.example.com")
            ]
        )
    }

    @Test("URL already inside a markdown link is not double-linked or overwritten")
    func markdownLinkNotDoubleLinked() {
        let same = renderParagraph("[https://example.com](https://example.com)")
        #expect(linkedRuns(in: same) == [LinkedRun(text: "https://example.com", url: "https://example.com")])

        let different = renderParagraph("[https://example.com](https://target.example.org/dest)")
        #expect(
            linkedRuns(in: different) == [
                LinkedRun(text: "https://example.com", url: "https://target.example.org/dest")
            ]
        )

        let embedded = renderParagraph("[visit https://example.com now](https://target.example.org)")
        #expect(
            linkedRuns(in: embedded) == [
                LinkedRun(text: "visit https://example.com now", url: "https://target.example.org")
            ]
        )
    }

    // MARK: - Scheme Restrictions

    @Test("Only http and https schemes are matched; file, custom schemes, and scheme-less paths are ignored")
    func httpAndHttpsOnly() {
        let ignored = [
            "file:///tmp/report.html",
            "file://localhost/Users/test/a.txt",
            "ftp://files.example.com/archive.zip",
            "mailto:alice@example.com",
            "osaurus://settings",
            "osaurus-knowledge://1234/doc.md",
            "custom://foo/bar",
            "report.html",
            "/Users/test/report.html",
            "example.com/path",
            "www.example.com",
            "myhttps://example.com",
            "foo_http://example.com",
            "https://",
            "https://.",
        ]
        for input in ignored {
            #expect(BareURLLinker.matches(in: input).isEmpty, "Should not match: \(input)")
            #expect(linkedRuns(in: renderParagraph(input)).isEmpty, "Paragraph should not link: \(input)")
        }

        // Case-insensitive HTTP/HTTPS and localhost/IPv4/port are matched.
        for valid in [
            "http://example.com",
            "HTTPS://EXAMPLE.COM/Path",
            "http://localhost:8080/v1/models",
            "http://127.0.0.1:1337/health",
            "http://intranet/wiki",
        ] {
            #expect(BareURLLinker.matches(in: valid).count == 1, "Should match: \(valid)")
        }
    }

    // MARK: - Other Rendering Surfaces

    @Test("Inline math segment path links bare URLs alongside math")
    func inlineMathSegmentPathLinksBareURLs() {
        let attr = renderParagraph("Given $x^2 + 1$, see https://example.com/math.")
        #expect(
            linkedRuns(in: attr) == [
                LinkedRun(text: "https://example.com/math", url: "https://example.com/math")
            ]
        )
    }

    @Test("Headings, blockquotes, and list items link bare URLs and preserve link color")
    func otherSelectableTextBlocks() {
        let blocks: [SelectableTextBlock] = [
            .heading(level: 2, text: "Docs: https://example.com/heading"),
            .blockquote("Quoted link https://example.com/quote here."),
            .listItem(text: "Bullet https://example.com/bullet", index: 0, ordered: false, indentLevel: 0),
            .listItem(text: "Ordered https://example.com/ordered", index: 0, ordered: true, indentLevel: 0),
        ]
        let attr = SelectableTextView.attributedString(for: blocks, width: 600, theme: theme)
        let runs = linkedRuns(in: attr)
        #expect(
            runs == [
                LinkedRun(text: "https://example.com/heading", url: "https://example.com/heading"),
                LinkedRun(text: "https://example.com/quote", url: "https://example.com/quote"),
                LinkedRun(text: "https://example.com/bullet", url: "https://example.com/bullet"),
                LinkedRun(text: "https://example.com/ordered", url: "https://example.com/ordered"),
            ]
        )

        // Verify blockquote link keeps theme.text.link instead of being clobbered by theme.text.secondary.
        let ns = attr.string as NSString
        let quoteRange = ns.range(of: "https://example.com/quote")
        #expect(quoteRange.location != NSNotFound)
        let quoteLinkAttrs = attr.attributes(at: quoteRange.location, effectiveRange: nil)
        #expect(quoteLinkAttrs[.foregroundColor] as? NSColor == NSColor(theme.text.link))
        #expect(quoteLinkAttrs[.underlineStyle] as? Int == NSUnderlineStyle.single.rawValue)

        // Plain blockquote text around the link still gets theme.text.secondary.
        let quotedWordRange = ns.range(of: "Quoted")
        #expect(quotedWordRange.location != NSNotFound)
        #expect(attr.attribute(.foregroundColor, at: quotedWordRange.location, effectiveRange: nil) as? NSColor == NSColor(theme.text.secondary))
    }

    @Test("NativeMarkdownTableView header and body cells link bare URLs and skip inline code")
    func tableCellsLinkBareURLs() {
        let table = NativeMarkdownTableView(frame: NSRect(x: 0, y: 0, width: 600, height: 120))
        table.configure(
            headers: ["Resource", "https://example.com/header"],
            rows: [
                ["See https://example.com/row；说明", "`https://example.com/code`"]
            ],
            width: 600,
            theme: theme
        )
        table.layout()

        let cells = table.subviews.compactMap { $0 as? CellTextView }
        #expect(cells.count == 4)

        let allRuns = cells.flatMap { cell -> [LinkedRun] in
            guard let storage = cell.textStorage else { return [] }
            return linkedRuns(in: storage)
        }
        #expect(
            allRuns == [
                LinkedRun(text: "https://example.com/header", url: "https://example.com/header"),
                LinkedRun(text: "https://example.com/row", url: "https://example.com/row"),
            ]
        )
    }

    @Test("SwiftUI AttributedString overload links bare URLs and trims CJK boundaries")
    func swiftUIAttributedStringOverload() {
        var plain = AttributedString("参考 https://example.com/a；详情")
        BareURLLinker.apply(to: &plain)
        let plainLinks = plain.runs.compactMap { run -> String? in
            guard run.link != nil else { return nil }
            return String(plain[run.range].characters)
        }
        #expect(plainLinks == ["https://example.com/a"])

        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if var parsed = try? AttributedString(markdown: "**注意**：https://example.com/a；看这里", options: options) {
            BareURLLinker.apply(to: &parsed)
            let parsedLinks = parsed.runs.compactMap { run -> String? in
                guard run.link != nil else { return nil }
                return String(parsed[run.range].characters)
            }
            #expect(parsedLinks == ["https://example.com/a"])
        }
    }

    // MARK: - Consistency with RegexEntityDetector

    @Test("CJK stop boundaries match RegexEntityDetector")
    func consistentWithRegexEntityDetector() {
        let samples = [
            "看看这个链接https://example.com/docs，然后帮我总结一下上面的内容。",
            "参考 https://example.com/a；https://example.com/b。",
            "（https://example.com/c）与「https://example.com/d」",
        ]
        for sample in samples {
            let privacyURLs = RegexEntityDetector.detect(in: sample)
                .filter { $0.category == .url }
                .map(\.original)
            let ns = sample as NSString
            let linkerURLs = BareURLLinker.matches(in: sample).map { ns.substring(with: $0.range) }
            #expect(linkerURLs == privacyURLs, "Boundary mismatch on: \(sample)")
        }
    }

    // MARK: - Streaming Stability & Performance

    @Test("Streaming a bare URL never flickers back to unlinked or shrinks character length")
    func streamingBareURLDoesNotFlicker() {
        let streams = [
            "Visit https://example.com/docs/index.html?a=1&b=2#top for details.",
            "See https://en.wikipedia.org/wiki/Swift_(programming_language) today.",
            "参考 https://example.com/a；https://example.com/b 详情",
            "**Note:** visit https://example.com/path?q=1&x=2.",
        ]

        for full in streams {
            var seenLinked = false
            var lastLength = 0
            var prefix = ""

            for ch in full {
                prefix.append(ch)
                let attr = renderParagraph(prefix)
                let runs = linkedRuns(in: attr)

                // Plain/bare URL streaming must never drop back to zero links once a URL has formed.
                if seenLinked {
                    #expect(!runs.isEmpty, "Flickered back to unlinked at prefix: '\(prefix)'")
                } else if !runs.isEmpty {
                    seenLinked = true
                }

                // Bare-URL linking must never shrink the rendered string length while characters append.
                if !full.contains("**") {
                    #expect(attr.length >= lastLength, "Length shrank at prefix: '\(prefix)'")
                    lastLength = attr.length
                }
            }
            #expect(seenLinked)
        }
    }

    @Test("Incremental streaming updates keep earlier block selection intact and stay fast on long messages")
    func streamingIncrementalSelectionAndPerformance() {
        let tv = SelectableNSTextView(usingTextLayoutManager: false)
        tv.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        tv.textContainer?.containerSize = NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude)

        let intro = SelectableTextBlock.paragraph("Earlier paragraph with https://example.com/intro.")
        let coord = SelectableTextView.Coordinator()
        let initialView = SelectableTextView(blocks: [intro], baseWidth: 600, theme: theme)
        tv.textStorage?.setAttributedString(initialView.buildAttributedString(coordinator: coord))

        // Select a word inside the first block before streaming appends to a second block.
        let preservedSelection = NSRange(location: 0, length: 7)
        tv.setSelectedRange(preservedSelection)

        var previousBlocks: [SelectableTextBlock] = [intro]
        let streamedTarget = "Check https://example.com/stream/path?a=1&b=2 for updates."
        var current = ""
        for ch in streamedTarget {
            current.append(ch)
            let nextBlocks: [SelectableTextBlock] = [intro, .paragraph(current)]
            let view = SelectableTextView(blocks: nextBlocks, baseWidth: 600, theme: theme)
            view.updateTextStorageIncrementally(
                textView: tv,
                oldBlocks: previousBlocks,
                newBlocks: nextBlocks,
                coordinator: coord
            )
            #expect(tv.selectedRange() == preservedSelection)
            previousBlocks = nextBlocks
        }

        // Performance sanity check on a long (~20 KB) message with and without URLs.
        let plainLong = String(repeating: "This is a long prose sentence without any links in it. ", count: 400)
        let urlLong = String(
            repeating: "See https://example.com/docs/page?a=1&b=2 and https://example.org/other；详情. ",
            count: 250
        )

        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0 ..< 50 {
            #expect(BareURLLinker.matches(in: plainLong).isEmpty)
            #expect(BareURLLinker.matches(in: urlLong).count == 500)
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        #expect(elapsed < 1.0, "BareURLLinker took \(elapsed)s across 50x 20KB scans")
    }
}
