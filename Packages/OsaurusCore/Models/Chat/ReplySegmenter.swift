//
//  ReplySegmenter.swift
//  osaurus
//
//  Cuts a long reply into parts, each its own transcript row. Only the last
//  part changes while a reply streams, so an update costs the same at 200,000
//  characters as at 5,000, and rows off screen are never laid out.
//
//  Cuts depend only on the text before them plus a minimum length after, so
//  a finished reply, and the same reply loaded later, splits exactly where it
//  did while streaming.
//

import Foundation

/// What meets where a reply was cut. The view turns it into the gap those two
/// blocks would have had inside one row.
struct ReplySeam: Equatable, Sendable {
    enum Edge: Equatable, Sendable {
        case text
        case heading(level: Int)
        case list
        case rule
        /// A view of its own: code, math, an image or a table.
        case code, math, image, table

        init(_ kind: MessageBlock.Kind) {
            switch kind {
            case .paragraph, .blockquote: self = .text
            case let .heading(level, _): self = .heading(level: level)
            case .list: self = .list
            case .horizontalRule: self = .rule
            // A bare fence renders as prose.
            case let .code(_, language):
                self = (language ?? "").trimmingCharacters(in: .whitespaces).isEmpty ? .text : .code
            case .math: self = .math
            case .image: self = .image
            case .table: self = .table
            }
        }

        var isText: Bool {
            switch self {
            case .text, .heading, .list, .rule: return true
            case .code, .math, .image, .table: return false
            }
        }
    }

    let before: Edge
    let after: Edge
}

/// One finished part of a reply.
struct ReplySegment {
    let text: String
    let parts: [ReplyPart]
    /// How this part meets the one after it.
    let seamAfter: ReplySeam
}

struct ReplySegmenter {

    /// Shortest part, in UTF-8 bytes. About two screens of prose: long enough
    /// that ordinary replies stay whole, short enough to lay out in a frame.
    static let minimumLength = 4_000
    /// Text that must follow a cut before it is made, so a cut always happens
    /// well above the words still arriving.
    static let minimumTail = 1_000

    private(set) var finished: [ReplySegment] = []
    /// Where the unfinished part starts, in UTF-8 bytes.
    private(set) var tailStart = 0

    /// Where the next cut may be measured from: the part's first character
    /// that isn't whitespace.
    private var inkStart: Int?
    /// Start of the first line not read yet.
    private var lineStart = 0
    private var fence: CodeFence?
    private var previousLineIsEmpty = false
    private var lastLineIsHeading = false
    /// A cut the parser agreed to, waiting for enough text after it.
    private var pending: (offset: Int, seam: ReplySeam)?
    /// No cut is tried before this offset. Moves on after a refusal, so text
    /// the parser keeps refusing is not parsed again at every blank line.
    private var retryFrom = 0

    /// Reads what `text` gained since the last call. `text` must start with
    /// everything passed before.
    mutating func update(_ text: String) {
        var text = text
        text.makeContiguousUTF8()
        let utf8 = text.utf8
        let end = utf8.count
        while true {
            if let cut = pending {
                guard Self.inkEnd(of: utf8, from: cut.offset) - cut.offset >= Self.minimumTail else { return }
                finish(at: cut.offset, seam: cut.seam, in: utf8)
            }
            guard readLines(of: text, end: end) else { return }
        }
    }

    /// The part after the last cut.
    func tail(of text: String) -> String {
        guard tailStart > 0 else { return text }
        let utf8 = text.utf8
        return String(utf8[utf8.index(utf8.startIndex, offsetBy: tailStart)...]) ?? text
    }

    // MARK: - Private

    /// Walks complete lines until one can start a new part. True when it
    /// found one.
    private mutating func readLines(of text: String, end: Int) -> Bool {
        let utf8 = text.utf8
        var start = utf8.index(utf8.startIndex, offsetBy: lineStart)
        while lineStart < end {
            guard let newline = utf8[start...].firstIndex(of: UInt8(ascii: "\n")) else { return false }
            let next = utf8.index(after: newline)
            let line = text[start ..< newline]
            let offset = lineStart
            let nextOffset = offset + utf8.distance(from: start, to: next)
            let isBlank = line.utf8.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }

            if inkStart == nil, !isBlank { inkStart = offset }

            if !isBlank, fence == nil, previousLineIsEmpty, !lastLineIsHeading,
                let inkStart, offset - inkStart >= Self.minimumLength, offset >= retryFrom,
                Self.canStartPart(line)
            {
                if let seam = seam(at: offset, lineEnd: nextOffset, in: utf8) {
                    pending = (offset, seam)
                    return true
                }
                retryFrom = offset + (offset - tailStart) / 2
            }

            if let open = fence {
                if open.isClosedBy(line) { fence = nil }
            } else {
                fence = parseCodeFenceOpener(line)
            }
            previousLineIsEmpty = line.isEmpty
            if !isBlank { lastLineIsHeading = line.utf8.first == UInt8(ascii: "#") }
            start = next
            lineStart = nextOffset
        }
        return false
    }

    /// Lines that read differently, or sit at a different distance, without
    /// the text above them.
    private static func canStartPart(_ line: Substring) -> Bool {
        let bytes = line.utf8
        guard let first = bytes.first else { return false }
        switch first {
        case 0x20, 0x09, UInt8(ascii: "|"), UInt8(ascii: ">"):
            return false
        case UInt8(ascii: "-"), UInt8(ascii: "*"), UInt8(ascii: "+"):
            let second = bytes.dropFirst().first
            return second != 0x20 && second != 0x09
        case UInt8(ascii: "0") ... UInt8(ascii: "9"):
            let rest = bytes.drop { (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) }
            return rest.first != UInt8(ascii: ".") && rest.first != UInt8(ascii: ")")
        default:
            return true
        }
    }

    /// Asks the Markdown parser whether everything before `offset` is final.
    private func seam(at offset: Int, lineEnd: Int, in utf8: String.UTF8View) -> ReplySeam? {
        guard let head = Self.slice(utf8, tailStart, lineEnd) else { return nil }
        // The parser takes a line as complete once another one follows it.
        let parsed = parseBlocksWithResumePoint(head + "\n")
        guard let resume = parsed.resume, resume.utf8Offset == offset - tailStart, resume.blockCount > 0,
            resume.blockCount < parsed.blocks.count
        else { return nil }
        return ReplySeam(
            before: .init(parsed.blocks[resume.blockCount - 1].kind),
            after: .init(parsed.blocks[resume.blockCount].kind))
    }

    private mutating func finish(at offset: Int, seam: ReplySeam, in utf8: String.UTF8View) {
        let text = Self.slice(utf8, tailStart, Self.inkEnd(of: utf8, from: tailStart, to: offset)) ?? ""
        finished.append(ReplySegment(text: text, parts: ReplyPart.parts(of: text), seamAfter: seam))
        tailStart = offset
        inkStart = nil
        lineStart = offset
        fence = nil
        previousLineIsEmpty = false
        lastLineIsHeading = false
        pending = nil
        retryFrom = offset
    }

    private static func slice(_ utf8: String.UTF8View, _ from: Int, _ to: Int) -> String? {
        let start = utf8.index(utf8.startIndex, offsetBy: from)
        return String(utf8[start ..< utf8.index(start, offsetBy: to - from)])
    }

    /// Offset just past the last byte that isn't whitespace.
    private static func inkEnd(of utf8: String.UTF8View, from: Int, to: Int? = nil) -> Int {
        var end = to ?? utf8.count
        var index = utf8.index(utf8.startIndex, offsetBy: end)
        while end > from {
            let previous = utf8.index(before: index)
            guard [0x20, 0x09, 0x0A, 0x0D].contains(utf8[previous]) else { break }
            index = previous
            end -= 1
        }
        return end
    }
}

/// A stretch of a reply that renders one way.
enum ReplyPart: Equatable {
    case text(String)
    case chart(ChartSpec)

    private static let chartFence = "```chart"

    /// Splits text at ```chart fences. A fence with no closing line yet stays
    /// text and is read again once the rest arrives.
    static func parts(of text: String) -> [ReplyPart] {
        guard utf8Contains(text, chartFence) else { return [.text(text)] }

        var parts: [ReplyPart] = []
        var remaining = text

        while let fenceStart = remaining.range(of: chartFence) {
            let before = String(remaining[..<fenceStart.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !before.isEmpty { parts.append(.text(before)) }

            let afterFence = remaining[fenceStart.upperBound...]
            guard let closeRange = afterFence.range(of: "```") else {
                parts.append(.text(chartFence + String(afterFence)))
                return parts
            }
            let json = String(afterFence[..<closeRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            remaining = String(afterFence[closeRange.upperBound...])

            if let data = json.data(using: .utf8),
                let spec = try? JSONDecoder().decode(ChartSpec.self, from: data)
            {
                parts.append(.chart(spec.normalized))
            } else {
                // Malformed JSON — show as readable code block so user can see what was emitted
                parts.append(.text("⚠️ Could not render chart — invalid spec:\n```\n\(json)\n```"))
            }
        }

        let tail = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { parts.append(.text(tail)) }
        return parts.isEmpty ? [.text(text)] : parts
    }
}
