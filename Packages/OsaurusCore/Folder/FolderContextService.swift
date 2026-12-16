//
//  FolderContextService.swift
//  osaurus
//
//  Stateless utilities for working-folder support: security-scoped bookmark
//  helpers and `FolderContext` building (project type detection, file tree
//  generation, git status). Per-chat folder OWNERSHIP lives on each
//  `ChatSession`'s `ChatFolderState` — this service holds no process-wide
//  "current folder" state.
//

import AppKit
import Foundation

/// Bookmark + context-building utilities for working folders.
@MainActor
public final class FolderContextService {
    public static let shared = FolderContextService()

    private init() {}

    // MARK: - Bookmark helpers

    /// Create a security-scoped bookmark for `url`, suitable for persisting on
    /// an `Agent` (`Agent.workingFolderBookmark`) so the agent's working
    /// folder survives relaunch. Mirrors the bookmark `setFolder` creates, but does
    /// not mutate the process-wide folder context. Returns nil if the bookmark
    /// can't be created.
    public nonisolated static func makeSecurityScopedBookmark(for url: URL) -> Data? {
        try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    /// Resolve a persisted security-scoped bookmark back to a URL without
    /// touching the global folder context. The caller MUST balance a
    /// successful `startAccessingSecurityScopedResource()` on the returned URL
    /// with `stopAccessingSecurityScopedResource()`. Returns nil when the
    /// bookmark can't be resolved (e.g. the folder was deleted) or is stale.
    public nonisolated static func resolveSecurityScopedURL(from bookmark: Data) -> URL? {
        var isStale = false
        guard
            let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ), !isStale
        else { return nil }
        return url
    }

    /// Open the directory rather than relying on access(2): a provider can
    /// resolve a bookmark even when the directory cannot actually be opened.
    /// Read project instructions before the first send, but don't walk the tree.
    nonisolated func initialContext(from url: URL) throws -> FolderContext {
        guard let directory = opendir(url.path) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        closedir(directory)
        return FolderContext(
            rootPath: url, projectType: .unknown, tree: "", manifest: nil,
            gitStatus: nil, isGitRepo: false, contextFiles: readContextFiles(url),
            isIndexing: true
        )
    }

    /// Build context from a URL (assumes access is already granted)
    public func buildContext(from url: URL) async -> FolderContext {
        await buildContext(from: url, initial: nil)
    }

    func buildContext(from url: URL, initial: FolderContext?) async -> FolderContext {
        // The tree walk, manifest/context-file reads and extension scan are all
        // synchronous filesystem I/O. Run them off the main actor so picking a
        // large folder can't hang the UI.
        let (
            projectType, tree, manifest, isGitRepo, contextFiles, detectedExtensions,
            hasOfficeDocuments, hasSourceCodeFiles, shownFiles, totalFiles
        ) =
            await Task.detached(priority: .userInitiated) { [self] in
                let projectType = detectProjectType(url)
                let options = FileTreeOptions(
                    ignorePatterns: projectType.ignorePatterns
                )
                let built = buildFileTree(url, options: options)
                let tree = built.tree
                let manifest = readManifest(url, projectType: projectType)
                let isGitRepo = checkIsGitRepo(url)
                let contextFiles = initial == nil ? readContextFiles(url) : initial?.contextFiles
                let scanned = Self.scanFolderExtensions(
                    url,
                    ignorePatterns: projectType.ignorePatterns
                )
                return (
                    projectType, tree, manifest, isGitRepo, contextFiles, scanned.watchedExtensions,
                    scanned.hasOfficeDocuments, scanned.hasSourceCodeFiles,
                    built.shownFiles, built.totalFiles
                )
            }.value
        let gitStatus = isGitRepo ? await getGitStatus(url) : nil

        return FolderContext(
            rootPath: url,
            projectType: projectType,
            tree: tree,
            manifest: manifest,
            gitStatus: gitStatus,
            isGitRepo: isGitRepo,
            contextFiles: contextFiles,
            detectedFileExtensions: detectedExtensions,
            hasOfficeDocuments: hasOfficeDocuments,
            hasSourceCodeFiles: hasSourceCodeFiles,
            treeShownFiles: shownFiles,
            treeTotalFiles: totalFiles
        )
    }

    // MARK: - Extension Scanner

    /// Hard limit on the number of filesystem entries the scanner will
    /// inspect before giving up. Picked a folder like `~/Downloads` should
    /// not pay for tens of thousands of `resourceValues` calls when the
    /// answer is "we already saw an .xlsx in the first 200 files".
    nonisolated private static let extensionScanMaxEntries: Int = 5_000

    /// Walk under `url` looking for files whose extension is in
    /// `FolderPluginHints.watchedExtensions`. Returns the set of matched
    /// extensions (lowercased, no leading dot). Early-exits the moment
    /// every watched extension has been seen — folders dominated by the
    /// "first match wins" case (e.g. a typical reports folder full of
    /// `.xlsx`) finish in a handful of `readdir` calls.
    ///
    /// `ignorePatterns` mirrors the file-tree builder so we don't dive
    /// into `.git` / `node_modules` / `.build` looking for spreadsheets
    /// that the agent would never see anyway. Hidden files are skipped
    /// for the same reason.
    /// Office and PDF extensions that keep document-editing schemas and
    /// document tools loaded eagerly even inside a code repository.
    nonisolated internal static let officeDocumentExtensions: Set<String> = [
        "docx", "doc", "rtf", "pdf", "xlsx", "xls", "pptx", "ppt",
    ]

    /// Programming-language source extensions that identify a code workspace
    /// even when no top-level manifest or `.git` directory is present. Plain
    /// text, markdown, CSV, JSON, HTML, YAML, SQL, and shell helper scripts
    /// (`.sh`/`.bash`/`.zsh`) are deliberately excluded so document, data, and
    /// DB folders with a helper script keep the full document/artifact surface.
    nonisolated internal static let sourceCodeExtensions: Set<String> = [
        "swift", "py", "pyi", "js", "mjs", "cjs", "jsx", "ts", "mts", "cts", "tsx",
        "rs", "go", "c", "cc", "cpp", "cxx", "h", "hh", "hpp", "m", "mm",
        "java", "kt", "kts", "rb", "php", "cs", "zig", "lua",
        "ex", "exs", "erl", "hs", "ml", "mli", "scala", "r", "jl", "dart",
        "vue", "svelte", "proto", "graphql", "tf", "hcl",
    ]

    nonisolated internal static func scanForKnownExtensions(
        _ url: URL,
        ignorePatterns: [String]
    ) -> Set<String> {
        scanFolderExtensions(url, ignorePatterns: ignorePatterns).watchedExtensions
    }

    /// Dependency and build output directories skipped by the extension scan
    /// whatever the detected project type, so a vendored PDF (a `venv`
    /// package's test fixture) or generated code does not reclassify the
    /// folder.
    nonisolated internal static let dependencyDirectoryNames: [String] = [
        "node_modules", ".venv", "venv", "__pycache__", ".build", "target", "dist", "build",
    ]

    nonisolated internal static func scanFolderExtensions(
        _ url: URL,
        ignorePatterns: [String]
    ) -> (watchedExtensions: Set<String>, hasOfficeDocuments: Bool, hasSourceCodeFiles: Bool) {
        let ignorePatterns = ignorePatterns + dependencyDirectoryNames
        let watched = FolderPluginHints.watchedExtensions
        guard !watched.isEmpty || !officeDocumentExtensions.isEmpty || !sourceCodeExtensions.isEmpty else {
            return ([], false, false)
        }

        let fm = FileManager.default
        guard
            let enumerator = fm.enumerator(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        else { return ([], false, false) }

        var found: Set<String> = []
        var hasOfficeDocuments = false
        var hasSourceCodeFiles = false
        var inspected = 0

        for case let fileURL as URL in enumerator {
            inspected += 1
            if inspected > Self.extensionScanMaxEntries { break }

            let name = fileURL.lastPathComponent
            if shouldIgnore(name, patterns: ignorePatterns) {
                enumerator.skipDescendants()
                continue
            }

            let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir { continue }

            let ext = fileURL.pathExtension.lowercased()
            guard !ext.isEmpty else { continue }

            if watched.contains(ext) {
                found.insert(ext)
            }
            if officeDocumentExtensions.contains(ext) {
                hasOfficeDocuments = true
            }
            if sourceCodeExtensions.contains(ext) {
                hasSourceCodeFiles = true
            }
            if found.count == watched.count && hasOfficeDocuments && hasSourceCodeFiles { break }
        }

        return (found, hasOfficeDocuments, hasSourceCodeFiles)
    }

    // MARK: - Context Files

    /// Maximum total size for the loaded context block (~5K tokens). Big
    /// enough for a typical AGENTS.md / CLAUDE.md, small enough that it
    /// can't crowd out the rest of the system prompt.
    nonisolated private static let contextFileMaxChars = 20_000

    /// Search order for the project-level context file. First found wins —
    /// loading multiple would either confuse the model with conflicting
    /// guidance or balloon the static prefix and hurt KV-cache reuse.
    nonisolated private static let contextFileCandidates: [String] = [
        ".hermes.md", "HERMES.md",
        "AGENTS.md", "agents.md",
        "CLAUDE.md", "claude.md",
        ".cursorrules",
    ]

    /// Find and read the first present project-context file from `url`.
    /// Returns a pre-formatted `## <filename>\n\n<content>` block, truncated
    /// to `contextFileMaxChars`, or `nil` if no candidate exists.
    nonisolated private func readContextFiles(_ url: URL) -> String? {
        for name in Self.contextFileCandidates {
            let candidate = url.appendingPathComponent(name)
            guard let raw = try? String(contentsOf: candidate, encoding: .utf8) else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            return "## \(name)\n\n\(Self.truncateContextContent(trimmed, label: name))"
        }
        return nil
    }

    /// Head + tail truncation with a `[truncated ...]` marker in the middle.
    /// 70% head / 20% tail — the head usually contains the most important
    /// framing (project intro, conventions) while the tail catches
    /// sign-off / configuration that often appears at the bottom.
    nonisolated private static func truncateContextContent(_ content: String, label: String) -> String {
        guard content.count > contextFileMaxChars else { return content }
        let headChars = Int(Double(contextFileMaxChars) * 0.7)
        let tailChars = Int(Double(contextFileMaxChars) * 0.2)
        let head = String(content.prefix(headChars))
        let tail = String(content.suffix(tailChars))
        let marker =
            "\n\n[truncated \(label): kept \(headChars)+\(tailChars) of \(content.count) chars]\n\n"
        return head + marker + tail
    }

    // MARK: - Project Type Detection

    nonisolated private func detectProjectType(_ url: URL) -> ProjectType {
        let fm = FileManager.default

        // Check for manifest files in order of specificity
        for projectType in ProjectType.allCases where projectType != .unknown {
            for manifestFile in projectType.manifestFiles {
                let manifestPath = url.appendingPathComponent(manifestFile)
                if fm.fileExists(atPath: manifestPath.path) {
                    return projectType
                }
            }
        }

        return .unknown
    }

    // MARK: - File Tree Building

    /// Check if a filename matches any ignore pattern (wildcard or exact)
    nonisolated private static func shouldIgnore(_ name: String, patterns: [String]) -> Bool {
        for pattern in patterns {
            if pattern.contains("*") {
                let regex = pattern.replacingOccurrences(of: ".", with: "\\.")
                    .replacingOccurrences(of: "*", with: ".*")
                if name.range(of: "^\(regex)$", options: .regularExpression) != nil {
                    return true
                }
            } else if name == pattern {
                return true
            }
        }
        return false
    }

    /// The rendered tree plus its file accounting: `shownFiles` is how many
    /// files the tree represents (listed individually or folded into an
    /// extension-group line), `totalFiles` how many visible files exist under
    /// the root at any depth (ignore patterns honoured, enumeration capped at
    /// 10,000). The prompt states the gap so the model never mistakes a
    /// 300-file tree for a 350-file folder.
    nonisolated internal func buildFileTree(
        _ url: URL,
        options: FileTreeOptions
    ) -> (tree: String, shownFiles: Int, totalFiles: Int) {
        // Adaptive depth: inspect top-level item count to choose depth automatically.
        // This prevents bloated trees for broad directories like ~/Downloads (2000+ files)
        // while preserving full detail for well-structured projects (e.g., a Swift package).
        let adaptiveMaxDepth = computeAdaptiveDepth(url, options: options)
        var adaptiveOptions = options
        adaptiveOptions.maxDepth = adaptiveMaxDepth

        var result = ""
        var fileCount = 0
        // Files the tree accounts for via a "(N files, M folders)" summary
        // line rather than by name — still visible to the model as a count,
        // so they are "shown" for truncation accounting but do not consume
        // the per-name `maxFiles` budget.
        var summarizedFiles = 0
        let maxFiles = adaptiveOptions.maxFiles
        let patterns = adaptiveOptions.ignorePatterns

        func traverse(_ currentURL: URL, depth: Int, prefix: String) {
            guard depth <= adaptiveOptions.maxDepth else { return }
            guard fileCount < maxFiles else { return }

            let fm = FileManager.default
            guard
                let contents = try? fm.contentsOfDirectory(
                    at: currentURL,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )
            else { return }

            // Filter out ignored items first
            let visible = contents.filter {
                !Self.shouldIgnore($0.lastPathComponent, patterns: patterns)
            }

            // Sort: directories first, then files, both alphabetically
            let sorted = visible.sorted { a, b in
                let aIsDir = (try? a.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let bIsDir = (try? b.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if aIsDir != bIsDir { return aIsDir }
                return a.lastPathComponent.lowercased() < b.lastPathComponent.lowercased()
            }

            // Separate directories and files
            let directories = sorted.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            }
            let files = sorted.filter {
                !((try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false)
            }

            // If this level has > 50 visible files, use extension-grouped summary
            if files.count > 50 {
                // List directories individually
                for (index, dir) in directories.enumerated() {
                    guard fileCount < maxFiles else { break }
                    let name = dir.lastPathComponent
                    let isLastOverall = index == directories.count - 1 && files.isEmpty
                    let connector = isLastOverall ? "└── " : "├── "
                    let childPrefix = isLastOverall ? "    " : "│   "

                    let visibleSubCount = visibleChildCount(of: dir, patterns: patterns)

                    if depth == adaptiveOptions.maxDepth || visibleSubCount > 50 {
                        let (f, d) = countContents(dir, patterns: patterns)
                        result += "\(prefix)\(connector)\(name)/     (\(f) files, \(d) folders)\n"
                        summarizedFiles += f
                    } else {
                        result += "\(prefix)\(connector)\(name)/\n"
                        traverse(dir, depth: depth + 1, prefix: prefix + childPrefix)
                    }
                }

                // Render extension-grouped summary for files
                let groups = groupFilesByExtension(files)
                for (groupIndex, group) in groups.enumerated() {
                    let isLast = groupIndex == groups.count - 1
                    let connector = isLast ? "└── " : "├── "
                    result += "\(prefix)\(connector)\(group.count) \(group.ext) files\n"
                }
                result += "\(prefix)    (\(files.count) files total)\n"
                fileCount += files.count

            } else {
                // Standard per-item listing
                for (index, item) in sorted.enumerated() {
                    guard fileCount < maxFiles else {
                        if adaptiveOptions.summarizeAboveThreshold {
                            result += "\(prefix)... (truncated, >\(maxFiles) files)\n"
                        }
                        return
                    }

                    let name = item.lastPathComponent
                    let isLast = index == sorted.count - 1
                    let connector = isLast ? "└── " : "├── "
                    let childPrefix = isLast ? "    " : "│   "

                    let isDirectory =
                        (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false

                    if isDirectory {
                        let visibleSubCount = visibleChildCount(of: item, patterns: patterns)

                        if depth == adaptiveOptions.maxDepth || visibleSubCount > 50 {
                            let (f, d) = countContents(item, patterns: patterns)
                            result +=
                                "\(prefix)\(connector)\(name)/     (\(f) files, \(d) folders)\n"
                            summarizedFiles += f
                        } else {
                            result += "\(prefix)\(connector)\(name)/\n"
                            traverse(item, depth: depth + 1, prefix: prefix + childPrefix)
                        }
                    } else {
                        result += "\(prefix)\(connector)\(name)\n"
                        fileCount += 1
                    }
                }
            }
        }

        result = "./\n"
        traverse(url, depth: 1, prefix: "")

        let shown = fileCount + summarizedFiles
        let total = countContents(url, patterns: patterns).files
        return (result, min(shown, total), max(total, shown))
    }

    /// Count visible (non-ignored) children of a directory
    nonisolated private func visibleChildCount(of url: URL, patterns: [String]) -> Int {
        let subContents =
            (try? FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
        return subContents.filter { !Self.shouldIgnore($0.lastPathComponent, patterns: patterns) }.count
    }

    /// Compute adaptive max depth based on top-level item count.
    /// Well-structured projects (<=50 top-level items): depth 3 (full detail)
    /// Medium directories (51-200): depth 2
    /// Broad flat directories (>200, e.g. Downloads): depth 1 + extension grouping
    nonisolated private func computeAdaptiveDepth(_ url: URL, options: FileTreeOptions) -> Int {
        let visibleCount = visibleChildCount(of: url, patterns: options.ignorePatterns)

        if visibleCount <= 50 {
            return min(options.maxDepth, 3)
        } else if visibleCount <= 200 {
            return min(options.maxDepth, 2)
        } else {
            return min(options.maxDepth, 1)
        }
    }

    /// Group files by extension for dense directory summaries
    nonisolated private func groupFilesByExtension(_ files: [URL]) -> [(ext: String, count: Int)] {
        var groups: [String: Int] = [:]
        for file in files {
            let ext = file.pathExtension.lowercased()
            let key = ext.isEmpty ? "other" : ".\(ext)"
            groups[key, default: 0] += 1
        }
        return groups.sorted { $0.value > $1.value }.map { (ext: $0.key, count: $0.value) }
    }

    nonisolated private func countContents(_ url: URL, patterns: [String]) -> (files: Int, dirs: Int) {
        let fm = FileManager.default
        var files = 0
        var dirs = 0

        guard
            let enumerator = fm.enumerator(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return (0, 0)
        }

        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            if Self.shouldIgnore(name, patterns: patterns) {
                enumerator.skipDescendants()
                continue
            }

            let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                dirs += 1
            } else {
                files += 1
            }

            // Limit enumeration for performance
            if files + dirs > 10000 {
                break
            }
        }

        return (files, dirs)
    }

    // MARK: - Manifest Reading

    nonisolated private func readManifest(_ url: URL, projectType: ProjectType) -> String? {
        guard let manifestFile = projectType.primaryManifest else { return nil }

        let manifestURL = url.appendingPathComponent(manifestFile)
        guard FileManager.default.fileExists(atPath: manifestURL.path) else { return nil }

        do {
            let content = try String(contentsOf: manifestURL, encoding: .utf8)
            // Truncate if too long
            if content.count > 5000 {
                return String(content.prefix(5000)) + "\n... (truncated)"
            }
            return content
        } catch {
            return nil
        }
    }

    // MARK: - Git Integration

    /// A `.git` directory, or a `.git` file (linked worktrees and submodules
    /// point at their git dir with one).
    nonisolated private func checkIsGitRepo(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path)
    }

    private func getGitStatus(_ url: URL) async -> String? {
        do {
            let (output, _) = try await FolderToolHelpers.runGitCommand(
                arguments: ["status", "--short", "--branch"],
                in: url
            )

            // Truncate if too long
            if output.count > 2000 {
                return String(output.prefix(2000)) + "\n... (truncated)"
            }

            return output.isEmpty ? nil : output
        } catch {
            return nil
        }
    }
}
