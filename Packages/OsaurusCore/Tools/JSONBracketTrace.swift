//
//  JSONBracketTrace.swift
//  osaurus
//
//  Where the brackets of JSON text stand at the point a parser gave up, in
//  the words a model needs to find its own slip: what is still open there,
//  and what the longest run of closers before it closed. The parser reports
//  where it broke, which is after the slip (a `}` too many inside a nested
//  schema breaks at the next item), so "it breaks at …" alone has the model
//  resend the same text.
//

import Foundation

struct JSONBracketTrace: Equatable {
    /// A run of closers and what each closed, in order.
    struct Run: Equatable {
        var closers: String
        /// The text just before the run.
        var after: String
        /// The path each closer closed, innermost first.
        var closed: [String]
    }

    /// One container still open.
    struct Open: Equatable {
        var path: String
        var opener: Character
    }

    /// Containers still open at the offset, outermost first.
    var open: [Open] = []
    /// The longest run of three or more closers in the top-level item the
    /// offset is in, or the one that had just closed.
    var run: Run?
    /// A string had just closed at the offset.
    var afterString = false

    private struct Frame {
        var opener: UInt8
        var path: String
        var index = 0
        var key: String?
    }

    /// Reads `bytes` up to `limit`, naming the outermost container `root`.
    /// Stops early at a closer that closes nothing or the wrong bracket.
    static func scan(_ bytes: [UInt8], upTo limit: Int, root: String) -> JSONBracketTrace {
        var stack: [Frame] = []
        var trace = JSONBracketTrace()
        var inString = false
        var escaped = false
        var stringStart = 0
        var lastString: String?
        var runStart = 0
        var runClosers: [UInt8] = []
        var runClosed: [String] = []

        func endRun() {
            defer {
                runClosers = []
                runClosed = []
            }
            guard runClosers.count >= 3, runClosers.count >= (trace.run?.closers.count ?? 0) else { return }
            trace.run = Run(
                closers: String(decoding: runClosers, as: UTF8.self),
                after: String(decoding: bytes[max(0, runStart - 40) ..< runStart], as: UTF8.self),
                closed: runClosed)
        }

        scan: for i in 0 ..< min(max(limit, 0), bytes.count) {
            let byte = bytes[i]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                    lastString = String(decoding: bytes[(stringStart + 1) ..< i], as: UTF8.self)
                    trace.afterString = true
                }
                continue
            }
            switch byte {
            case UInt8(ascii: " "), UInt8(ascii: "\n"), UInt8(ascii: "\t"), UInt8(ascii: "\r"):
                continue
            case UInt8(ascii: "\""):
                endRun()
                inString = true
                stringStart = i
                trace.afterString = false
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                endRun()
                trace.afterString = false
                let path: String
                if let parent = stack.last {
                    path =
                        parent.opener == UInt8(ascii: "[")
                        ? "\(parent.path)[\(parent.index)]" : "\(parent.path).\(parent.key ?? "?")"
                } else {
                    path = root
                }
                // A new top-level item: the runs of the one before it are
                // no longer where the break is.
                if stack.count == 1 { trace.run = nil }
                stack.append(Frame(opener: byte, path: path))
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                trace.afterString = false
                guard let top = stack.last, (top.opener == UInt8(ascii: "{")) == (byte == UInt8(ascii: "}")) else {
                    break scan
                }
                stack.removeLast()
                if runClosers.isEmpty { runStart = i }
                runClosers.append(byte)
                runClosed.append(top.path)
            case UInt8(ascii: ":"):
                endRun()
                trace.afterString = false
                if !stack.isEmpty, stack[stack.count - 1].opener == UInt8(ascii: "{") {
                    stack[stack.count - 1].key = lastString
                }
            case UInt8(ascii: ","):
                endRun()
                trace.afterString = false
                if !stack.isEmpty, stack[stack.count - 1].opener == UInt8(ascii: "[") {
                    stack[stack.count - 1].index += 1
                }
            default:
                endRun()
                trace.afterString = false
            }
        }
        endRun()
        trace.open = stack.map { Open(path: $0.path, opener: Character(UnicodeScalar($0.opener))) }
        return trace
    }

    /// `ops[1].output_schema.properties.from` as `from`; `ops[1]` as itself.
    static func short(_ path: String) -> String {
        guard let dot = path.lastIndex(of: ".") else { return path }
        return String(path[path.index(after: dot)...])
    }

    /// "In the item before it, `}}}` after `…` closed, in order: a, b, c."
    var runSentence: String? {
        guard let run else { return nil }
        return "Before that, `\(run.closers)` after `…\(run.after)` closed, in order: "
            + run.closed.map { "`\(Self.short($0))`" }.joined(separator: ", ")
            + ". If one of those should still be open after it, that run has a bracket too many; if one more "
            + "should have closed, one too few."
    }

    /// "`a` ({), `ops` ([)", innermost first: the order they close in.
    var openList: String {
        open.reversed().map { "`\(Self.short($0.path))` (`\($0.opener)`)" }.joined(separator: ", ")
    }
}
