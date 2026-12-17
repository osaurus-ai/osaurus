//
//  FileHistoryIgnore.swift
//  osaurus
//
//  Which entries a shadow scan honors besides the built-in excluded names:
//  the root's `.git/info/exclude` and every `.gitignore` the walk reaches,
//  each scoped to its own directory with deeper files winning, as in git.
//  Ignored directories are pruned, so their bytes never count toward a
//  shadow's budget and are never cloned.
//

import Foundation

/// The ignore files one scan honored. A capture pins the set its pre-scan
/// read and reuses it for the post-scan, so a command that edits a
/// `.gitignore` can't make an un-ignored file look newly created (which a
/// revert would delete).
struct FileHistoryIgnoreFiles: Codable, Sendable, Equatable {
    /// The root's `.git/info/exclude`.
    var exclude: String?
    /// Root-relative directory ("" for the root) → its `.gitignore`.
    var gitignores: [String: String] = [:]

    /// Larger files are not ignore files anyone wrote by hand; skip them.
    static let maxFileBytes = 1 << 20
}

/// Per-walk state: the ignore layers that apply to the entry being visited.
/// Fed in pre-order (`fts`), so a directory is entered before its children
/// and every layer deeper than the current entry belongs to a finished
/// sibling subtree.
struct FileHistoryIgnoreWalk {
    private struct Layer {
        /// fts level of the directory holding the file (0 = root).
        let level: Int
        /// Root-relative directory, "" for the root.
        let directory: String
        let rules: KnowledgeIgnoreRules
    }

    private let rootPath: String
    private let pinned: FileHistoryIgnoreFiles?
    private var layers: [Layer] = []
    /// What this walk honored: the pinned set, or what it read from disk.
    private(set) var files: FileHistoryIgnoreFiles

    /// `pinned` replays a set read earlier; nil reads the live tree.
    init(rootPath: String, pinned: FileHistoryIgnoreFiles?) {
        self.rootPath = rootPath
        self.pinned = pinned
        if let pinned {
            files = pinned
        } else {
            files = FileHistoryIgnoreFiles()
            files.exclude = Self.read(rootPath + "/.git/info/exclude")
        }
        if let exclude = files.exclude { push(text: exclude, level: 0, directory: "") }
        enter(directory: "", level: 0)
    }

    /// Whether `rel` (fts `level`) is ignored by the layers above it.
    mutating func isIgnored(_ rel: String, level: Int, isDirectory: Bool) -> Bool {
        while let last = layers.last, last.level >= level { layers.removeLast() }
        var ignored = false
        for layer in layers {
            let local = layer.directory.isEmpty ? rel : String(rel.dropFirst(layer.directory.count + 1))
            if let decision = layer.rules.entryDecision(local, isDirectory: isDirectory) {
                ignored = decision
            }
        }
        return ignored
    }

    /// The walk descends into `directory` (not ignored): its `.gitignore`
    /// applies to everything below it.
    mutating func enter(directory: String, level: Int) {
        let text: String?
        if pinned != nil {
            text = files.gitignores[directory]
        } else {
            let path = directory.isEmpty ? rootPath + "/.gitignore" : rootPath + "/" + directory + "/.gitignore"
            text = Self.read(path)
            if let text { files.gitignores[directory] = text }
        }
        if let text { push(text: text, level: level, directory: directory) }
    }

    private mutating func push(text: String, level: Int, directory: String) {
        let rules = KnowledgeIgnoreRules.parse(text)
        guard !rules.isEmpty else { return }
        layers.append(Layer(level: level, directory: directory, rules: rules))
    }

    private static func read(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path),
            data.count <= FileHistoryIgnoreFiles.maxFileBytes
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
