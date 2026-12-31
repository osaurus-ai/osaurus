//
//  SettledInlineText.swift
//  osaurus
//
//  Finds how much of a growing paragraph can no longer change how it looks.
//
//  Inline Markdown is read a paragraph at a time, so one long paragraph would
//  be styled again in full on every streamed update. Text up to a sentence or
//  phrase end with no open marker before it styles the same whatever follows,
//  so it is styled once.
//

import Foundation

enum SettledInlineText {
    /// Paragraphs shorter than this are styled whole.
    static let minimumLength = 1_500

    /// Length in UTF-8 bytes of the longest settled start of `text`, 0 if
    /// none. Errs toward 0: anything it can't follow is left unsettled.
    static func settledLength(of text: Substring) -> Int {
        text.utf8.withContiguousStorageIfAvailable(scan) ?? Array(text.utf8).withUnsafeBufferPointer(scan)
    }

    private static func scan(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
        var settled = 0
        /// Open emphasis runs, innermost last.
        var open: [(marker: UInt8, length: Int)] = []
        var codeRun = 0
        var brackets = 0
        var parentheses = 0
        var inAngle = false
        var index = 0

        func isSpace(_ i: Int) -> Bool {
            i < 0 || i >= bytes.count || bytes[i] == 0x20 || bytes[i] == 0x0A || bytes[i] == 0x09
        }
        func isWord(_ i: Int) -> Bool {
            guard i >= 0, i < bytes.count else { return false }
            let byte = bytes[i]
            return byte >= 0x80 || (0x30 ... 0x39).contains(byte) || (0x41 ... 0x5A).contains(byte)
                || (0x61 ... 0x7A).contains(byte)
        }

        while index < bytes.count {
            let byte = bytes[index]
            var next = index + 1
            switch byte {
            case UInt8(ascii: "`"):
                while next < bytes.count, bytes[next] == byte { next += 1 }
                if codeRun == 0 { codeRun = next - index } else if codeRun == next - index { codeRun = 0 }
            case _ where codeRun > 0:
                break
            case UInt8(ascii: "$"):
                // Math pairs up over any distance.
                return settled
            case UInt8(ascii: "\\"):
                if next < bytes.count, bytes[next] == UInt8(ascii: "(") || bytes[next] == UInt8(ascii: "[") {
                    return settled
                }
                next += 1
            case UInt8(ascii: "*"), UInt8(ascii: "_"), UInt8(ascii: "~"):
                while next < bytes.count, bytes[next] == byte { next += 1 }
                if byte == UInt8(ascii: "_"), isWord(index - 1), isWord(next) { break }
                let length = next - index
                let canOpen = !isSpace(next)
                let canClose = !isSpace(index - 1)
                if canClose, let last = open.last, last.marker == byte {
                    guard last.length == length else { return settled }
                    open.removeLast()
                } else if canOpen {
                    open.append((byte, length))
                }
            case UInt8(ascii: "["):
                brackets += 1
            case UInt8(ascii: "]"):
                brackets = max(0, brackets - 1)
                if next < bytes.count, bytes[next] == UInt8(ascii: "(") {
                    parentheses += 1
                    next += 1
                }
            case UInt8(ascii: ")"):
                parentheses = max(0, parentheses - 1)
            case UInt8(ascii: "<"):
                inAngle = true
            case UInt8(ascii: ">"):
                inAngle = false
            case 0x20, 0x0A:
                guard index > 0, open.isEmpty, brackets == 0, parentheses == 0, !inAngle else { break }
                let ends: [UInt8] = [
                    UInt8(ascii: "."), UInt8(ascii: ","), UInt8(ascii: ";"), UInt8(ascii: ":"),
                    UInt8(ascii: "!"), UInt8(ascii: "?"),
                ]
                // Two spaces or a break after the cut would change what the
                // space before it means.
                if ends.contains(bytes[index - 1]), next < bytes.count, !isSpace(next) { settled = next }
            default:
                break
            }
            index = next
        }
        return settled
    }
}
