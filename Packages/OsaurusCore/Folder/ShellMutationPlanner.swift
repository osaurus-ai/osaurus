//
//  ShellMutationPlanner.swift
//  osaurus
//
//  Conservative pre-exec planner that names the paths a COMMON-CASE
//  `shell_run` filesystem mutation (`mv` / `cp` / `rm` / `mkdir`, simple
//  forms only) will touch. `shell_run` is normally captured by a full
//  before/after scan of the folder; this planner is the fallback when the
//  folder is too large to scan, letting the file history snapshot just the
//  named paths instead of refusing to track the call.
//
//  Design constraints:
//    - All-or-nothing per command: if ANY part can't be mapped faithfully
//      (pipes, globs, quoting, paths outside the root), the planner returns
//      nil and the call is treated as untrackable — naming the wrong paths
//      would make a revert restore the wrong files.
//    - Read-only commands, alone or chained with pipes and `&&`/`||`/`;`,
//      return an empty list: nothing to snapshot.
//

import Foundation

enum ShellMutationPlanner {

    private static let mutationCommands: Set<String> = ["mv", "cp", "rm", "mkdir"]

    /// Shell metacharacters that put a command beyond faithful parsing.
    private static let shellMetaCharacters: [String] = [
        "|", "&&", "||", ";", ">", "<", "`", "$(", "\n", "&",
    ]

    /// Root-relative paths `command` will mutate: `[]` when it isn't a
    /// filesystem mutation, nil when it can't be parsed faithfully.
    static func targets(command: String, rootPath: URL) -> [String]? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let head = trimmed.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        guard mutationCommands.contains(head) else {
            // Anything else might still write (redirects, scripts): only
            // read-only commands, alone or chained, are safely "nothing".
            return isReadOnlyChain(trimmed) ? [] : nil
        }
        for meta in shellMetaCharacters where trimmed.contains(meta) { return nil }
        if trimmed.contains("\"") || trimmed.contains("'") || trimmed.contains("\\") { return nil }
        if trimmed.contains("*") || trimmed.contains("?") || trimmed.contains("[") { return nil }

        var tokens = trimmed.split(separator: " ").map(String.init)
        tokens.removeFirst()
        var flags: [String] = []
        var paths: [String] = []
        for token in tokens {
            if paths.isEmpty, token.hasPrefix("-") {
                flags.append(token)
            } else {
                paths.append(token)
            }
        }
        guard !paths.isEmpty else { return nil }
        var relatives: [String] = []
        for raw in paths {
            guard let rel = relativePath(raw, rootPath: rootPath) else { return nil }
            relatives.append(rel)
        }

        switch head {
        case "mv":
            guard flags.allSatisfy({ $0 == "-f" }), relatives.count == 2 else { return nil }
            return transferTargets(source: relatives[0], destination: relatives[1], rootPath: rootPath)
        case "cp":
            guard flags.allSatisfy({ ["-f", "-r", "-R", "-rf", "-fr", "-a", "-p"].contains($0) }),
                relatives.count == 2
            else { return nil }
            return transferTargets(source: relatives[0], destination: relatives[1], rootPath: rootPath)
        case "rm":
            guard flags.allSatisfy({ ["-f", "-r", "-R", "-rf", "-fr"].contains($0) }) else { return nil }
            return relatives
        case "mkdir":
            guard flags.allSatisfy({ $0 == "-p" }) else { return nil }
            return relatives
        default:
            return nil
        }
    }

    /// Programs that never write when invoked plainly. `find` (`-delete`,
    /// `-exec`), `tree` (`-o file`) and `env` (`env cmd …`) can mutate, so
    /// they are deliberately absent and get a full shadow capture.
    private static let readOnlyCommands: Set<String> = [
        "ls", "cat", "head", "tail", "wc", "grep", "rg", "pwd", "echo", "stat", "file",
        "du", "df", "which", "whoami", "date", "printenv", "cd",
    ]

    /// Options that make an otherwise read-only program run or write
    /// something: `rg --pre` runs a preprocessor per file, `file -C`
    /// compiles a magic file into the working directory.
    private static func hasWritingOption(program: String, arguments: [String]) -> Bool {
        let flags = arguments.map { $0.filter { $0 != "\"" && $0 != "'" } }
        switch program {
        case "rg":
            return flags.contains { $0.hasPrefix("--pre") }
        case "file":
            return flags.contains {
                $0.hasPrefix("--compile") || ($0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("C"))
            }
        default:
            return false
        }
    }

    /// True when `command` is one or more read-only programs joined by
    /// `|`, `||`, `&&`, `;` or newlines, and nothing in it can run other
    /// code or write a file.
    static func isReadOnlyChain(_ command: String) -> Bool {
        guard let segments = chainSegments(command) else { return false }
        var sawCommand = false
        for segment in segments {
            let words = segment.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard let program = words.first else { continue }
            guard readOnlyCommands.contains(program),
                !hasWritingOption(program: program, arguments: Array(words.dropFirst()))
            else { return false }
            sawCommand = true
        }
        return sawCommand
    }

    /// The commands of a chain, split on `|`, `||`, `&&`, `;` and newlines
    /// outside quotes, with redirects to `/dev/null` and between file
    /// descriptors dropped. Nil when anything else could write or run code:
    /// another redirect, `&`, `<>`, parentheses (subshells, process
    /// substitution, zsh glob qualifiers), `$(`, `${(`, `$'` or backticks
    /// (the last ones even inside double quotes), or an unclosed quote.
    static func chainSegments(_ command: String) -> [String]? {
        let chars = Array(command)
        var segments: [String] = []
        var current = ""
        var quote: Character?
        var i = 0
        func at(_ index: Int) -> Character? { index < chars.count ? chars[index] : nil }
        func isBoundary(_ index: Int) -> Bool {
            guard let c = at(index) else { return true }
            return c.isWhitespace || c == ";" || c == "|" || c == "&"
        }
        /// Index just past a redirect target starting at `index` (after the
        /// `>`/`>>`), or nil when the target isn't `/dev/null` or an fd.
        func redirectEnd(_ start: Int) -> Int? {
            var j = start
            if at(j) == "&" {
                j += 1
                guard let c = at(j), c.isNumber || c == "-" else { return nil }
                return isBoundary(j + 1) ? j + 1 : nil
            }
            while let c = at(j), c == " " || c == "\t" { j += 1 }
            let target = "/dev/null"
            guard String(chars[j ..< min(chars.count, j + target.count)]) == target,
                isBoundary(j + target.count)
            else { return nil }
            return j + target.count
        }
        while i < chars.count {
            let c = chars[i]
            if quote == "'" {
                current.append(c)
                if c == "'" { quote = nil }
                i += 1
                continue
            }
            if c == "\\" {
                current.append(c)
                if let next = at(i + 1) { current.append(next) }
                i += 2
                continue
            }
            if c == "`" { return nil }
            if c == "$", let next = at(i + 1) {
                if next == "(" || next == "'" { return nil }
                if next == "{", at(i + 2) == "(" { return nil }
            }
            if quote == "\"" {
                current.append(c)
                if c == "\"" { quote = nil }
                i += 1
                continue
            }
            switch c {
            case "'", "\"":
                quote = c
                current.append(c)
                i += 1
            case "(", ")":
                return nil
            case "<":
                if at(i + 1) == ">" { return nil }
                current.append(c)
                i += 1
            case ">":
                let start = at(i + 1) == ">" ? i + 2 : i + 1
                guard let end = redirectEnd(start) else { return nil }
                i = end
            case "&":
                if at(i + 1) == "&" {
                    segments.append(current)
                    current = ""
                    i += 2
                } else if at(i + 1) == ">" {
                    let start = at(i + 2) == ">" ? i + 3 : i + 2
                    guard let end = redirectEnd(start) else { return nil }
                    i = end
                } else {
                    return nil
                }
            case "|":
                if at(i + 1) == "&" { return nil }
                segments.append(current)
                current = ""
                i += at(i + 1) == "|" ? 2 : 1
            case ";", "\n":
                segments.append(current)
                current = ""
                i += 1
            default:
                current.append(c)
                i += 1
            }
        }
        guard quote == nil else { return nil }
        segments.append(current)
        return segments
    }

    /// `mv a dir/` lands at `dir/basename(a)`; name both ends.
    private static func transferTargets(source: String, destination: String, rootPath: URL) -> [String] {
        var dest = destination
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(
            atPath: rootPath.appendingPathComponent(destination).path, isDirectory: &isDir),
            isDir.boolValue
        {
            dest = (destination as NSString).appendingPathComponent((source as NSString).lastPathComponent)
        }
        return [source, dest]
    }

    /// Resolve a (relative or absolute) token against the root and return
    /// its root-relative form, or nil when it escapes the working folder.
    private static func relativePath(_ raw: String, rootPath: URL) -> String? {
        let root = rootPath.standardized.path
        let resolved: String
        if raw.hasPrefix("/") {
            resolved = (raw as NSString).standardizingPath
        } else {
            resolved = rootPath.appendingPathComponent(raw).standardized.path
        }
        if resolved == root { return nil }
        guard resolved.hasPrefix(root + "/") else { return nil }
        return String(resolved.dropFirst(root.count + 1))
    }
}
