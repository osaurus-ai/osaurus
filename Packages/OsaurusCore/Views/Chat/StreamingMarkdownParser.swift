//
//  StreamingMarkdownParser.swift
//  osaurus
//
//  Parses a growing markdown message without re-parsing its finished blocks

import Foundation

/// Gives the same blocks as `parseBlocks(StreamingMarkdownBalancer.balance(text))`
/// for each successive streamed `text`, but parses only the part after the last
/// resume point it has seen, as long as the balanced text still matches the
/// bytes through the end of that resume line.
struct StreamingMarkdownParser {
    private struct Checkpoint {
        /// Balanced text through the end of the resume line.
        let verifiedPrefix: String
        /// UTF-8 offset of the resume line, where parsing restarts.
        let resumeUTF8Offset: Int
        /// Blocks before the resume line.
        let blocks: [MessageBlock]
    }

    private var checkpoint: Checkpoint?
    private var fenceScan = StreamingMarkdownBalancer.FenceScan()
    /// A fence still open at the end of the text. Its lines are only added
    /// to, so a model writing a whole file is not read again on every update.
    private struct OpenFence {
        let fence: CodeFence
        /// Everything before the code block.
        let blocks: [MessageBlock]
        /// Text through the last complete line.
        var scanned: String
        /// Complete code lines, each with its newline.
        var code: String
    }

    private var openFence: OpenFence?
    /// Blocks the last `parse` took from the checkpoint instead of parsing.
    private(set) var reusedBlockCount = 0

    mutating func reset() {
        checkpoint = nil
        openFence = nil
        fenceScan = StreamingMarkdownBalancer.FenceScan()
        reusedBlockCount = 0
    }

    mutating func parse(_ text: String) -> [MessageBlock] {
        if let blocks = continueOpenFence(text) { return blocks }
        let blocks = parseFromCheckpoint(text)
        openFence = Self.openFence(in: text, blocks: blocks, fence: fenceScan.openFence)
        return blocks
    }

    /// The blocks for `text` when all it did was add lines to the open fence.
    private mutating func continueOpenFence(_ text: String) -> [MessageBlock]? {
        guard var open = openFence, utf8HasPrefix(text, open.scanned) else { return nil }
        openFence = nil
        let utf8 = text.utf8
        var start = utf8.index(utf8.startIndex, offsetBy: open.scanned.utf8.count)
        let added = text[start...]
        // The parser rewrites Windows line endings across the whole text.
        guard !added.utf8.contains(UInt8(ascii: "\r")) else { return nil }
        while let newline = utf8[start...].firstIndex(of: UInt8(ascii: "\n")) {
            let line = text[start ..< newline]
            guard !open.fence.isClosedBy(line) else { return nil }
            open.code += open.fence.strippingIndent(line)
            open.code += "\n"
            start = utf8.index(after: newline)
        }
        let partial = text[start...]
        guard !open.fence.isClosedBy(partial) else { return nil }
        open.scanned += text[added.startIndex ..< start]

        let code: String
        if partial.isEmpty {
            code = String(open.code.utf8.dropLast()) ?? open.code
        } else {
            code = open.code + open.fence.strippingIndent(partial)
        }
        openFence = open
        reusedBlockCount = open.blocks.count
        let language = open.fence.info.isEmpty ? nil : open.fence.info
        return open.blocks + [MessageBlock(index: open.blocks.count, kind: .code(code, language))]
    }

    private static func openFence(in text: String, blocks: [MessageBlock], fence: CodeFence?) -> OpenFence? {
        // An unclosed math opener can still swallow the fence, so leave that
        // to the parser.
        guard let fence, case let .code(code, _)? = blocks.last?.kind, !code.isEmpty,
            !utf8Contains(text, "\r"), !utf8Contains(text, "$$"), !utf8Contains(text, "\\[")
        else { return nil }
        let endsInNewline = text.utf8.last == UInt8(ascii: "\n")
        guard let scannedEnd = text.utf8.lastIndex(of: UInt8(ascii: "\n")) else { return nil }
        let lines: String
        if endsInNewline {
            lines = code + "\n"
        } else if let lastNewline = code.utf8.lastIndex(of: UInt8(ascii: "\n")) {
            lines = String(code[...lastNewline])
        } else {
            lines = ""
        }
        return OpenFence(
            fence: fence, blocks: Array(blocks.dropLast()), scanned: String(text[...scannedEnd]), code: lines)
    }

    private mutating func parseFromCheckpoint(_ text: String) -> [MessageBlock] {
        let balanced = StreamingMarkdownBalancer.balance(text, scan: &fenceScan)
        let utf8 = balanced.utf8

        var reused: Checkpoint?
        var prefixBlocks: [MessageBlock] = []
        var start = 0
        var tail = balanced
        if let checkpoint, utf8HasPrefix(balanced, checkpoint.verifiedPrefix),
            let rest = String(utf8[utf8.index(utf8.startIndex, offsetBy: checkpoint.resumeUTF8Offset)...])
        {
            reused = checkpoint
            prefixBlocks = checkpoint.blocks
            start = checkpoint.resumeUTF8Offset
            tail = rest
        }
        reusedBlockCount = prefixBlocks.count

        let parsed = parseBlocksWithResumePoint(tail)

        var blocks = prefixBlocks
        blocks.reserveCapacity(prefixBlocks.count + parsed.blocks.count)
        let indexOffset = prefixBlocks.count
        for block in parsed.blocks {
            blocks.append(MessageBlock(index: block.index + indexOffset, kind: block.kind))
        }

        if let resume = parsed.resume,
            let verified = String(utf8[..<utf8.index(utf8.startIndex, offsetBy: start + resume.lineEndUTF8Offset)])
        {
            checkpoint = Checkpoint(
                verifiedPrefix: verified,
                resumeUTF8Offset: start + resume.utf8Offset,
                blocks: Array(blocks.prefix(indexOffset + resume.blockCount))
            )
        } else {
            checkpoint = reused
        }
        return blocks
    }
}
