//
//  FileSearchRegexRetryTests.swift
//
//  `file_search` content mode: a case-insensitive substring first, and a
//  case-insensitive regex retry only when that finds nothing anywhere and
//  the pattern is unmistakable regex syntax. Every search that matches
//  literally keeps its results.
//

import Foundation
import Testing

@testable import OsaurusCore

struct FileSearchRegexRetryTests {
    private typealias Pattern = FileSearchTool.ContentSearchPattern

    @Test func literalTreatsRegexSyntaxAsText() {
        let pattern = Pattern.literal("running_min|running_max")
        #expect(!pattern.matches("def running_min(iterable):"))
        #expect(pattern.matches("x = 'RUNNING_MIN|RUNNING_MAX'"))
    }

    @Test func regexRetryNeedsUnmistakableSyntaxThatCompiles() {
        #expect(Pattern.regexRetry("running_min|running_max")?.matches("def running_max(it):") == true)
        #expect(Pattern.regexRetry("class And\\(")?.matches("class And(ParseExpression):") == true)
        #expect(Pattern.regexRetry("^[=-]+$")?.matches("=-=-") == true)
        #expect(Pattern.regexRetry("def .*min")?.matches("def running_min(x)") == true)
        #expect(Pattern.regexRetry("^class$")?.matches("subclass") == false)
        // Globs, filenames, and plain words stay literal so an empty content
        // search keeps falling through to files mode.
        for text in ["test_*", "config.json", "a.b", "*.py", "TODO", "why?"] {
            #expect(Pattern.regexRetry(text) == nil, "\(text) must not be retried as a regex")
        }
        #expect(Pattern.regexRetry("class And(") == nil, "an uncompilable pattern has no retry")
    }

    // MARK: - Tool behavior

    private func folder(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-search-regex-\(UUID().uuidString)")
        for (name, body) in files {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    private func search(_ root: URL, _ args: [String: Any]) async throws -> String {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        let output = try await FileSearchTool(rootPath: root).execute(argumentsJSON: json)
        return (ToolEnvelope.successPayload(output) as? [String: Any])?["text"] as? String ?? output
    }

    @Test func literalHitsAreUnchangedForTextThatLooksLikeRegex() async throws {
        let root = try folder([
            "notes.txt": "Learn C++ today\nPrice: $100 (approx)\nversion a.b here\n",
            "other.txt": "aXb should not match a literal a.b\n",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        for pattern in ["C++", "$100", "(approx)"] {
            let text = try await search(root, ["pattern": pattern])
            #expect(text.contains("notes.txt:"), "\(pattern): \(text)")
            #expect(!text.contains("No literal match"), "\(pattern) matched literally")
        }
        let dotted = try await search(root, ["pattern": "a.b"])
        #expect(dotted.contains("notes.txt:3:"))
        #expect(dotted.contains("other.txt:1:"), "literal a.b also appears in other.txt's text")
        #expect(!dotted.contains("No literal match"))
    }

    @Test func emptyLiteralSearchRetriesGrepSyntax() async throws {
        let root = try folder([
            "recipes.py": "def running_min(iterable):\n    pass\ndef running_max(iterable):\n    pass\n",
            "core.py": "class And(ParseExpression):\n",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let alternation = try await search(root, ["pattern": "running_min|running_max"])
        #expect(alternation.hasPrefix("No literal match for 'running_min|running_max'; showing regular-expression matches."))
        #expect(alternation.contains("recipes.py:1:") && alternation.contains("recipes.py:3:"))
        let escaped = try await search(root, ["pattern": "class And\\("])
        #expect(escaped.contains("core.py:1:"))
    }

    @Test func regexRetryPagesConsistently() async throws {
        let body = (1...5).map { "alpha_\($0) beta_\($0)" }.joined(separator: "\n")
        let root = try folder(["a.txt": body])
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await search(root, ["pattern": "alpha_[0-9]", "max_results": 2])
        #expect(first.contains("a.txt:1:") && first.contains("a.txt:2:"))
        #expect(first.contains("next_offset=2"))
        let second = try await search(root, ["pattern": "alpha_[0-9]", "max_results": 2, "offset": 2])
        #expect(second.hasPrefix("No literal match"))
        #expect(second.contains("a.txt:3:") && second.contains("a.txt:4:"))
        #expect(!second.contains("a.txt:1:"))
    }

    @Test func literalMatchesEarlierPreventARetryOnALaterPage() async throws {
        let root = try folder(["a.txt": "x|y\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        let past = try await search(root, ["pattern": "x|y", "offset": 5])
        #expect(past.contains("earlier pages held every match"), "\(past)")
    }

    @Test func doubleMissKeepsTheExistingNoMatchAnswer() async throws {
        let root = try folder(["a.txt": "nothing relevant\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        let text = try await search(root, ["pattern": "foo|bar"])
        #expect(text.hasPrefix("No matches found for 'foo|bar'"), "\(text)")
    }
}
