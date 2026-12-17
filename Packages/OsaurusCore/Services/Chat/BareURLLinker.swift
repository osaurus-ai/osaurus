//
//  BareURLLinker.swift
//  osaurus
//
//  Detects bare http:// and https:// URLs in rendered chat text and attaches
//  `.link` attributes with consistent boundary, punctuation, and streaming
//  behavior across paragraphs, headings, lists, blockquotes, and table cells.
//

import AppKit
import Foundation
import SwiftUI

public enum BareURLLinker {
    public struct Match: Equatable, Sendable {
        /// UTF-16 range in the source string.
        public let range: NSRange
        /// Validated http/https URL.
        public let url: URL

        public init(range: NSRange, url: URL) {
            self.range = range
            self.url = url
        }
    }

    /// CJK fullwidth punctuation that terminates a bare URL.
    /// Shared with `RegexEntityDetector`'s URL pattern so privacy scrubbing
    /// and chat bare-URL linking agree on URL boundaries.
    public static let cjkStopPunctuation = "，。；：！？（）【】《》、"

    /// CJK corner brackets and typographic quotes that terminate a bare URL.
    public static let quoteStopPunctuation = "「」『』“”‘’"

    /// Full Unicode punctuation stop set (every character is a single BMP UTF-16 code unit).
    public static let unicodeStopPunctuation = cjkStopPunctuation + quoteStopPunctuation

    // MARK: - Detection

    /// Fast O(n) byte-level gate (`memchr` on contiguous UTF-8, `.literal`
    /// fallback otherwise) to skip paragraphs that contain no `://` without
    /// Unicode grapheme/canonical-equivalence scanning or `NSColor` bridging.
    @inline(__always)
    public static func mayContainSchemeSeparator(_ text: String) -> Bool {
        if let hit = text.utf8.withContiguousStorageIfAvailable({ buf -> Bool in
            guard let base = buf.baseAddress, buf.count >= 3 else { return false }
            var offset = 0
            let limit = buf.count - 2
            while offset < limit {
                guard let found = memchr(base + offset, 0x3A, limit - offset) else { return false }
                let idx = UnsafePointer<UInt8>(found.assumingMemoryBound(to: UInt8.self)) - base
                if base[idx + 1] == 0x2F && base[idx + 2] == 0x2F { return true }
                offset = idx + 1
            }
            return false
        }) {
            return hit
        }
        return (text as NSString).range(of: "://", options: .literal).location != NSNotFound
    }

    /// Find all bare `http://` and `https://` URLs in `text`.
    /// Returns UTF-16 `NSRange`s so matches align directly with `NSAttributedString`.
    public static func matches(in text: String) -> [Match] {
        guard mayContainSchemeSeparator(text) else { return [] }

        let ns = text as NSString
        let length = ns.length
        var results: [Match] = []
        var cursor = 0

        while cursor < length {
            let sep = ns.range(
                of: "://",
                options: .literal,
                range: NSRange(location: cursor, length: length - cursor)
            )
            guard sep.location != NSNotFound else { break }

            let bodyStart = sep.location + 3
            guard let schemeStart = httpSchemeStart(in: ns, beforeSeparatorAt: sep.location) else {
                cursor = bodyStart
                continue
            }

            // ASCII word boundary (`(?<![A-Za-z0-9_])`): allows CJK-adjacent URLs
            // like `链接https://example.com` while rejecting `myhttps://example.com`.
            if schemeStart > 0, isASCIIWordUnit(ns.character(at: schemeStart - 1)) {
                cursor = bodyStart
                continue
            }

            // Consume characters until whitespace, control char, attachment,
            // angle bracket, double quote, backtick, or CJK/typographic punctuation.
            var end = bodyStart
            while end < length {
                if isHardStopUnit(ns.character(at: end)) { break }
                end += 1
            }

            // Trim trailing ASCII prose punctuation and unbalanced closing
            // brackets/quotes while keeping balanced `()` / `[]` / `{}` inside URLs.
            end = trimTrailingPunctuation(in: ns, schemeStart: schemeStart, bodyStart: bodyStart, end: end)

            if end > bodyStart {
                let candidateRange = NSRange(location: schemeStart, length: end - schemeStart)
                let candidate = ns.substring(with: candidateRange)
                if let url = validatedHTTPURL(from: candidate) {
                    results.append(Match(range: candidateRange, url: url))
                }
            }

            cursor = max(end, bodyStart)
        }

        return results
    }

    // MARK: - NSMutableAttributedString Application

    /// Attach clickable links to bare `http://` and `https://` URLs on `attrString`.
    /// Existing `.link` ranges (e.g. explicit markdown `[label](url)` links) and
    /// inline code spans are left untouched. Over-extended bare autolinks emitted
    /// by Foundation's markdown parser across CJK punctuation or unbalanced `}`
    /// are repaired so every rendering path obeys the same boundary rules.
    public static func apply(
        to attrString: NSMutableAttributedString,
        linkColor: NSColor,
        defaultTextColor: NSColor
    ) {
        let string = attrString.string
        guard !string.isEmpty, mayContainSchemeSeparator(string) else { return }

        ChatPerfTrace.shared.time("markdown.bareURLLinks") {
            let fullRange = NSRange(location: 0, length: attrString.length)

            repairOverExtendedAutolinks(
                in: attrString,
                fullRange: fullRange,
                defaultTextColor: defaultTextColor
            )

            let found = matches(in: string)
            guard !found.isEmpty else { return }

            for match in found {
                guard match.range.location + match.range.length <= attrString.length else { continue }
                var hasBlockedAttribute = false
                attrString.enumerateAttributes(in: match.range, options: []) { attrs, _, stop in
                    if attrs[.link] != nil
                        || (attrs[.inlineCodeSpan] as? Bool) == true
                        || SelectableTextView.inlineIntent(attrs).contains(.code)
                    {
                        hasBlockedAttribute = true
                        stop.pointee = true
                    }
                }
                guard !hasBlockedAttribute else { continue }

                attrString.addAttribute(.link, value: match.url, range: match.range)
                attrString.addAttribute(.foregroundColor, value: linkColor, range: match.range)
                attrString.addAttribute(
                    .underlineStyle,
                    value: NSUnderlineStyle.single.rawValue,
                    range: match.range
                )
            }
        }
    }

    // MARK: - SwiftUI AttributedString Application

    /// Normalize and attach bare `http://` and `https://` URLs on a SwiftUI
    /// `AttributedString`, skipping existing links and inline code runs.
    public static func apply(to attrString: inout AttributedString) {
        let plain = String(attrString.characters)
        guard !plain.isEmpty, mayContainSchemeSeparator(plain) else { return }

        var toClear: [Range<AttributedString.Index>] = []
        for run in attrString.runs {
            guard let url = run.link else { continue }
            if let intent = run.inlinePresentationIntent, intent.contains(.code) {
                continue
            }
            let displayText = String(attrString[run.range].characters)
            guard isAutolinkedBareHTTPURL(displayText: displayText, linkURL: url) else {
                continue
            }
            let gluedToWordPrefix: Bool = {
                guard run.range.lowerBound > attrString.startIndex else { return false }
                let prevIdx = attrString.characters.index(before: run.range.lowerBound)
                guard let scalar = attrString.characters[prevIdx].unicodeScalars.last, scalar.value <= 0xFFFF else {
                    return false
                }
                return isASCIIWordUnit(unichar(scalar.value))
            }()
            if !gluedToWordPrefix {
                let cleaned = matches(in: displayText)
                let utf16Len = (displayText as NSString).length
                if cleaned.count == 1, cleaned[0].range == NSRange(location: 0, length: utf16Len) {
                    continue
                }
            }
            toClear.append(run.range)
        }
        for range in toClear {
            attrString[range].link = nil
        }

        let found = matches(in: plain)
        guard !found.isEmpty else { return }

        for match in found {
            guard let stringRange = Range(match.range, in: plain),
                let attrRange = Range(stringRange, in: attrString)
            else {
                continue
            }
            var blocked = false
            for run in attrString[attrRange].runs {
                if run.link != nil || (run.inlinePresentationIntent?.contains(.code) == true) {
                    blocked = true
                    break
                }
            }
            guard !blocked else { continue }
            attrString[attrRange].link = match.url
        }
    }

    // MARK: - Autolink Repair

    /// Strip `.link` from any GFM bare autolink run that Foundation's markdown
    /// parser over-extended past our boundary rules (for example, swallowing CJK
    /// fullwidth punctuation + a following Chinese clause, or an unbalanced `}`),
    /// so the subsequent bare-URL pass re-links only the clean URL span(s).
    /// Explicit markdown links (`[label](url)`) are never touched.
    private static func repairOverExtendedAutolinks(
        in attrString: NSMutableAttributedString,
        fullRange: NSRange,
        defaultTextColor: NSColor
    ) {
        let ns = attrString.string as NSString
        var rangesToStrip: [NSRange] = []

        attrString.enumerateAttribute(.link, in: fullRange, options: []) { value, range, _ in
            guard let value, range.length > 0 else { return }
            if (attrString.attribute(.inlineCodeSpan, at: range.location, effectiveRange: nil) as? Bool) == true {
                return
            }
            guard let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:)) else {
                return
            }
            let displayText = ns.substring(with: range)
            guard isAutolinkedBareHTTPURL(displayText: displayText, linkURL: url) else {
                return
            }
            let gluedToWordPrefix =
                range.location > 0 && isASCIIWordUnit(ns.character(at: range.location - 1))
            if !gluedToWordPrefix {
                let cleaned = matches(in: displayText)
                if cleaned.count == 1, cleaned[0].range == NSRange(location: 0, length: range.length) {
                    return
                }
            }
            rangesToStrip.append(range)
        }

        for range in rangesToStrip {
            attrString.removeAttribute(.link, range: range)
            attrString.removeAttribute(.underlineStyle, range: range)
            attrString.addAttribute(.foregroundColor, value: defaultTextColor, range: range)
        }
    }

    /// True when a `.link` run's URL was derived directly from `displayText` as a
    /// bare `http(s)://` autolink rather than an explicit `[label](destination)` link.
    private static func isAutolinkedBareHTTPURL(displayText: String, linkURL: URL) -> Bool {
        let lower = displayText.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return false }
        guard let scheme = linkURL.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        let abs = linkURL.absoluteString
        if abs == displayText { return true }
        if let decodedURL = abs.removingPercentEncoding,
            let decodedDisplay = displayText.removingPercentEncoding,
            decodedURL == decodedDisplay
        {
            return true
        }
        return false
    }

    // MARK: - Private Scanning Helpers

    @inline(__always)
    private static func asciiLower(_ cu: unichar) -> unichar {
        (cu >= 0x41 && cu <= 0x5A) ? (cu + 32) : cu
    }

    @inline(__always)
    private static func isASCIIWordUnit(_ cu: unichar) -> Bool {
        (cu >= 0x41 && cu <= 0x5A)
            || (cu >= 0x61 && cu <= 0x7A)
            || (cu >= 0x30 && cu <= 0x39)
            || cu == 0x5F  // _
    }

    private static func httpSchemeStart(in ns: NSString, beforeSeparatorAt sep: Int) -> Int? {
        if sep >= 5,
            asciiLower(ns.character(at: sep - 5)) == 0x68,  // h
            asciiLower(ns.character(at: sep - 4)) == 0x74,  // t
            asciiLower(ns.character(at: sep - 3)) == 0x74,  // t
            asciiLower(ns.character(at: sep - 2)) == 0x70,  // p
            asciiLower(ns.character(at: sep - 1)) == 0x73   // s
        {
            return sep - 5
        }
        if sep >= 4,
            asciiLower(ns.character(at: sep - 4)) == 0x68,  // h
            asciiLower(ns.character(at: sep - 3)) == 0x74,  // t
            asciiLower(ns.character(at: sep - 2)) == 0x74,  // t
            asciiLower(ns.character(at: sep - 1)) == 0x70   // p
        {
            return sep - 4
        }
        return nil
    }

    @inline(__always)
    private static func isHardStopUnit(_ cu: unichar) -> Bool {
        // ASCII whitespace & control characters
        if cu <= 0x20 || cu == 0x7F { return true }
        switch cu {
        // ASCII delimiters that never belong raw in a bare URL: < > " `
        case 0x22, 0x3C, 0x3E, 0x60:
            return true
        // Unicode whitespace, line separators, zero-width / attachment chars
        case 0x00A0, 0x2000 ... 0x200B, 0x2028, 0x2029, 0x3000, 0xFEFF, 0xFFFC:
            return true
        // CJK fullwidth punctuation: ，。；：！？（）【】《》、
        case 0xFF0C, 0x3002, 0xFF1B, 0xFF1A, 0xFF01, 0xFF1F,
            0xFF08, 0xFF09, 0x3010, 0x3011, 0x300A, 0x300B, 0x3001:
            return true
        // CJK corner brackets & typographic quotes: 「」『』“”‘’
        case 0x300C, 0x300D, 0x300E, 0x300F, 0x201C, 0x201D, 0x2018, 0x2019:
            return true
        default:
            return false
        }
    }

    private static func trimTrailingPunctuation(
        in ns: NSString,
        schemeStart: Int,
        bodyStart: Int,
        end initialEnd: Int
    ) -> Int {
        var end = initialEnd
        while end > bodyStart {
            let last = ns.character(at: end - 1)
            switch last {
            // Trailing ASCII prose punctuation: . , ; : ! ?
            case 0x2E, 0x2C, 0x3B, 0x3A, 0x21, 0x3F:
                end -= 1

            // Trailing single quote `'`: trim when unbalanced inside the URL
            // or when matching an opening `'` immediately before the URL.
            case 0x27:
                let count = countUnit(0x27, in: ns, from: schemeStart, to: end)
                let precededBySingleQuote = schemeStart > 0 && ns.character(at: schemeStart - 1) == 0x27
                if count % 2 == 1 || precededBySingleQuote {
                    end -= 1
                } else {
                    return end
                }

            // Trailing closing brackets `)`, `]`, `}`: keep when balanced inside the URL.
            case 0x29:  // )
                if hasExcessClose(open: 0x28, close: 0x29, in: ns, from: schemeStart, to: end) {
                    end -= 1
                } else {
                    return end
                }

            case 0x5D:  // ]
                if hasExcessClose(open: 0x5B, close: 0x5D, in: ns, from: schemeStart, to: end) {
                    end -= 1
                } else {
                    return end
                }

            case 0x7D:  // }
                if hasExcessClose(open: 0x7B, close: 0x7D, in: ns, from: schemeStart, to: end) {
                    end -= 1
                } else {
                    return end
                }

            default:
                return end
            }
        }
        return end
    }

    private static func countUnit(_ target: unichar, in ns: NSString, from start: Int, to end: Int) -> Int {
        var count = 0
        var i = start
        while i < end {
            if ns.character(at: i) == target { count += 1 }
            i += 1
        }
        return count
    }

    private static func hasExcessClose(
        open: unichar,
        close: unichar,
        in ns: NSString,
        from start: Int,
        to end: Int
    ) -> Bool {
        var openCount = 0
        var closeCount = 0
        var i = start
        while i < end {
            let cu = ns.character(at: i)
            if cu == open {
                openCount += 1
            } else if cu == close {
                closeCount += 1
            }
            i += 1
        }
        return closeCount > openCount
    }

    private static func validatedHTTPURL(from candidate: String) -> URL? {
        guard let url = URL(string: candidate),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = url.host,
            !host.isEmpty
        else {
            return nil
        }

        if host.hasPrefix(".") || host.hasSuffix(".") || host.contains("..") {
            return nil
        }

        // Require a complete host so partial streaming prefixes like `https://e`
        // or `https://example` don't flicker as single-label links before a TLD,
        // port, or path arrives.
        let lowerHost = host.lowercased()
        let isValidHost =
            host.contains(".")
            || lowerHost == "localhost"
            || host.contains(":")
            || url.port != nil
            || !url.path.isEmpty
        guard isValidHost else { return nil }

        return url
    }
}
