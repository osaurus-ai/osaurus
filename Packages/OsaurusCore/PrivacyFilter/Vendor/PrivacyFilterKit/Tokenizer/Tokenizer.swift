//
//  Tokenizer.swift
//  osaurus / PrivacyFilter (vendored)
//
//  Vendored from https://github.com/kokluch/privacy-filter-swift
//  @ 2bb396cce542155e1923fff1e08520348f1af1c5.
//
//  Osaurus-local rewires:
//    • `import Tokenizers` → `import VMLXTokenizers` (the
//      vendored swift-transformers Tokenizers module shipped
//      by osaurus-ai/vmlx-swift). Avoids dragging a second
//      copy of huggingface/swift-transformers into the graph
//      next to vmlx-swift's vendored fork. The public Tokenizer
//      protocol surface is identical.
//

import Foundation
import VMLXTokenizers

public struct TokenOffset: Sendable, Equatable {
    public let utf8Start: Int
    public let utf8End: Int
}

public struct Encoded: Sendable {
    public let ids: [Int]
    public let offsets: [TokenOffset]
}

/// Wraps swift-transformers' Tokenizer with offset mapping back to UTF-8 byte ranges.
struct TokenizerWrapper {
    private let tokenizer: any Tokenizer

    init(directory: URL) async throws {
        self.tokenizer = try await AutoTokenizer.from(modelFolder: directory)
    }

    func encode(_ text: String) throws -> Encoded {
        let ids = tokenizer.encode(text: text)
        let offsets = OffsetMapper.map(text: text, ids: ids, tokenizer: tokenizer)
        return Encoded(ids: ids, offsets: offsets)
    }
}

enum TokenizerError: Error, Equatable {
    case missingConfig
    case offsetMappingFailed
}

/// Best-effort offset mapper. swift-transformers does not expose offset mapping directly,
/// so we reconstruct it by decoding tokens and locating them in the source text.
/// Multi-byte UTF-8 characters (CJK, emoji) can split across 2–4 byte-level BPE tokens:
/// decoding a partial token yields U+FFFD, so we buffer incomplete runs until the combined
/// tokens decode to valid UTF-8, then assign that whole UTF-8 byte span to every contributing
/// token so `SpanBuilder` always lands on valid character boundaries.
enum OffsetMapper {
    static func map(text: String, ids: [Int], tokenizer: any Tokenizer) -> [TokenOffset] {
        let utf8 = Array(text.utf8)
        var offsets = Array(repeating: TokenOffset(utf8Start: 0, utf8End: 0), count: ids.count)
        var cursor = 0
        var pendingIndices: [Int] = []
        var pendingIds: [Int] = []

        func flushUnmatched() {
            for idx in pendingIndices {
                offsets[idx] = TokenOffset(utf8Start: cursor, utf8End: cursor)
            }
            pendingIndices.removeAll(keepingCapacity: true)
            pendingIds.removeAll(keepingCapacity: true)
        }

        for (index, id) in ids.enumerated() {
            pendingIndices.append(index)
            pendingIds.append(id)

            let piece = tokenizer.decode(tokens: pendingIds)
            // Keep buffering when a split multi-byte UTF-8 sequence still ends in U+FFFD
            // (and we haven't accumulated more than a 4-byte UTF-8 scalar worth of tokens).
            if piece.contains("\u{FFFD}") && pendingIds.count < 4 && index + 1 < ids.count {
                continue
            }

            let pieceBytes = Array(piece.utf8)
            if pieceBytes.isEmpty {
                flushUnmatched()
                continue
            }
            if let found = locate(needle: pieceBytes, in: utf8, from: cursor) {
                let span = TokenOffset(utf8Start: found, utf8End: found + pieceBytes.count)
                for idx in pendingIndices {
                    offsets[idx] = span
                }
                cursor = found + pieceBytes.count
                pendingIndices.removeAll(keepingCapacity: true)
                pendingIds.removeAll(keepingCapacity: true)
            } else {
                flushUnmatched()
            }
        }
        if !pendingIndices.isEmpty {
            flushUnmatched()
        }
        return offsets
    }

    private static func locate(needle: [UInt8], in haystack: [UInt8], from start: Int) -> Int? {
        guard !needle.isEmpty, start <= haystack.count else { return nil }
        let limit = haystack.count - needle.count
        if limit < start { return nil }
        var i = start
        while i <= limit {
            if Array(haystack[i ..< (i + needle.count)]) == needle {
                return i
            }
            i += 1
        }
        return nil
    }
}
