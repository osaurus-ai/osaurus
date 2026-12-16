//
//  FolderTools.swift
//  osaurus
//
//  Folder-context tools for file operations, code editing, and git
//  integration. Registered by FolderToolManager whenever a working folder
//  is selected; agents use them to operate directly on the host folder.
//

import Darwin
import Foundation

// MARK: - Tool Errors

enum FolderToolError: LocalizedError {
    case invalidArguments(String)
    case pathOutsideRoot(String)
    /// A workflow step named an absolute path outside every folder the run
    /// may use. `absolutePath` is the expanded path the person can be
    /// asked to allow; `allowed` lists the run's folders.
    case pathOutsideWorkflowScopes(path: String, absolutePath: String, allowed: [String])
    /// A workflow step tried to save into a folder it may only read.
    /// `writable` lists where the run may save.
    case pathOutsideWorkflowWriteScope(path: String, absolutePath: String, writable: [String])
    /// A workflow step would replace an existing file on this Mac and the
    /// person did not allow it (or nobody could be asked).
    case replaceDenied(path: String, folder: String)
    case fileNotFound(String)
    case directoryNotFound(String)
    case operationFailed(String)
    /// File at `path` is binary (or otherwise not decodable as text).
    /// `ext` is the lowercased file extension when available; `detail`
    /// is a structured reason the envelope mapper folds into the model-
    /// facing message so the agent sees a single non-retryable signal
    /// instead of opaque `NSCocoaError` text.
    case binaryContent(path: String, ext: String?, detail: BinaryDetail)

    /// Sub-classification on `binaryContent`. Each case carries a tailored
    /// pivot hint (`pivotHint`) so the model gets a concrete next step
    /// instead of a generic "this is binary" message.
    enum BinaryDetail: Sendable {
        /// First-chunk NUL-byte sniff matched.
        case nulByte
        /// Bytes weren't valid UTF-8.
        case decodeFailed
        /// `DocumentParser` returned an image-only PDF (no text layer).
        case imageOnlyPdf
        /// The file is an image (`.png` / `.jpg` / ...); `file_read`
        /// returns text only and cannot surface pixels.
        case image
        /// `DocumentParser` threw `.readFailed` / `.unsupportedFormat` /
        /// `.fileTooLarge`.
        case parseFailed
        /// A recognised document family (`.xls`, `.pages`, `.odt`, ...)
        /// with no built-in adapter. Distinct from `parseFailed` so the
        /// message can name the supported sibling format instead of
        /// implying the file is corrupt.
        case unsupportedFormat(family: WorkspaceFileFormatPolicy.DocumentFamily)

        /// Short, model-facing statement of WHAT went wrong. Never says
        /// "file_read only supports text" — the tool reads documents and
        /// images, and a failure message that denies that teaches the model
        /// the wrong contract for every later turn.
        func explanation(path: String, extLabel: String) -> String {
            switch self {
            case .nulByte, .decodeFailed:
                return
                    "'\(path)' is a binary file\(extLabel) that file_read cannot decode as text, "
                    + "and its extension is not one of the document or image formats file_read opens "
                    + "(\(WorkspaceFileFormatPolicy.readableFormatsSummary))."
            case .imageOnlyPdf:
                return
                    "'\(path)' is a PDF with no extractable text layer (scanned or image-only pages), "
                    + "and OCR of its rendered pages recognised no legible text. "
                    + "file_read extracts PDF text normally; this file simply has none."
            case .image:
                return
                    "'\(path)' is an image\(extLabel). file_read shows images to vision-capable models; "
                    + "the active model cannot view images and no text could be recognised in it."
            case .parseFailed:
                return
                    "'\(path)'\(extLabel) is a document format file_read normally extracts, but this file "
                    + "could not be parsed — it may be encrypted, password-protected, truncated, or malformed."
            case .unsupportedFormat(let family):
                var text =
                    "'\(path)' is a \(family.label)\(extLabel) in a variant file_read cannot extract. "
                    + "file_read opens \(WorkspaceFileFormatPolicy.readableFormatsSummary)."
                if let alternative = family.supportedAlternative {
                    text += " Convert it to \(alternative) and read that"
                }
                return text
            }
        }

        var family: WorkspaceFileFormatPolicy.DocumentFamily? {
            switch self {
            case .unsupportedFormat(let family): return family
            case .imageOnlyPdf: return .pdf
            default: return nil
            }
        }

        /// Whether a shell / sandbox pivot (`pdftotext`, `unzip`, `file`)
        /// is a sensible next step. For an unsupported document variant the
        /// conversion hint is the primary pivot; shell tools are secondary.
        var suggestsShellPivot: Bool {
            switch self {
            case .image: return false
            default: return true
            }
        }

        func pivotHint(hasShell: Bool) -> String? {
            switch self {
            case .imageOnlyPdf:
                return hasShell
                    ? "Use an OCR tool (e.g. `ocrmypdf`, `tesseract`) via shell_run to recover the text."
                    : "It is a scanned PDF with no text layer; tell the user it can't be read here."
            case .image:
                return hasShell
                    ? "Ask the user to attach the image to chat for a vision model, or use an OCR tool via shell_run."
                    : "Ask the user to attach the image to chat for a vision model."
            case .parseFailed, .unsupportedFormat, .nulByte, .decodeFailed:
                return nil
            }
        }
    }

    /// A workflow run's folder limits refused the path; the envelope carries
    /// what the run may ask to allow.
    var isWorkflowScope: Bool {
        switch self {
        case .pathOutsideWorkflowScopes, .pathOutsideWorkflowWriteScope, .replaceDenied: return true
        default: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidArguments(let msg): return "Invalid arguments: \(msg)"
        case .pathOutsideRoot(let path): return "Path is outside working directory: \(path)"
        case .pathOutsideWorkflowScopes(let path, _, _): return "Path is outside the workflow's folders: \(path)"
        case .pathOutsideWorkflowWriteScope(let path, _, _):
            return "The workflow may only read this folder, not save in it: \(path)"
        case .replaceDenied(let path, _): return "Not allowed to replace the existing file: \(path)"
        case .fileNotFound(let path): return "File not found: \(path)"
        case .directoryNotFound(let path): return "Directory not found: \(path)"
        case .operationFailed(let msg): return "Operation failed: \(msg)"
        case .binaryContent(let path, let ext, _):
            if let ext, !ext.isEmpty {
                return "Binary content at \(path) (.\(ext))"
            }
            return "Binary content at \(path)"
        }
    }
}

// MARK: - Tool Helpers

/// Shared utilities for folder tools
enum FolderToolHelpers {
    /// Lines of file content, not separator-delimited fields. A final line
    /// terminator does not introduce another empty line; CRLF is one newline.
    /// Keep the existing single editable-line representation of an empty file.
    static func contentLines(_ text: String) -> [String] {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
            .map(String.init)
        if text.last?.isNewline == true, lines.count > 1 {
            lines.removeLast()
        }
        return lines
    }

    /// Resolve a tool's `path` argument under the working folder.
    /// Accepts a relative path under root (e.g. `src/app.py`) or an
    /// absolute path that lives inside root (e.g. `/Users/x/proj/src/app.py`
    /// when root is `/Users/x/proj`). After `..`/`.` standardisation the
    /// resolved path must equal root or be a strict child (`root + "/"`)
    /// so traversal and sibling directories like `<root>-other` cannot slip
    /// through a substring match.
    static func resolvePath(_ path: String, rootPath: URL, intent: PathIntent = .read) throws -> URL {
        let inWorkflowRun = ChatExecutionContext.currentWorkflowRunId != nil
        // A workflow step has no shell to expand `~`; treat it as the home
        // folder rather than a directory named `~` under the root.
        let relativePath =
            inWorkflowRun && (path == "~" || path.hasPrefix("~/")) ? (path as NSString).expandingTildeInPath : path
        let rootStandardized = rootPath.standardized.path
        let resolvedURL: URL
        if relativePath.hasPrefix("/") {
            let absStandardized = URL(fileURLWithPath: relativePath).standardized.path
            let isWithinRoot =
                absStandardized == rootStandardized
                || absStandardized.hasPrefix(rootStandardized + "/")
            // A workflow run may also use the folders and files the person
            // picked for it (and its own workspace); each granted path is
            // checked as a root of its own, symlink containment included.
            if !isWithinRoot, let granted = workflowGrantedRoot(containing: absStandardized) {
                let url = try resolvePath(relativePath, rootPath: granted)
                if intent == .write { try checkWorkflowWritable(url, path: path) }
                return url
            }
            if !isWithinRoot, inWorkflowRun {
                throw FolderToolError.pathOutsideWorkflowScopes(
                    path: path, absolutePath: absStandardized,
                    allowed: [rootStandardized]
                        + (ChatExecutionContext.workflowGrantedPaths ?? []).map(\.standardized.path)
                        .filter { $0 != rootStandardized })
            }
            guard isWithinRoot else {
                throw FolderToolError.invalidArguments(
                    "path must be relative to the working directory or absolute under it "
                        + "(got '\(relativePath)'). Pass just the file or directory name — "
                        + "e.g. 'README.md' or 'src/app.py'."
                )
            }
            resolvedURL = URL(fileURLWithPath: absStandardized)
        } else {
            resolvedURL = rootPath.appendingPathComponent(relativePath).standardized
        }
        let isWithinRoot =
            resolvedURL.path == rootStandardized
            || resolvedURL.path.hasPrefix(rootStandardized + "/")
        guard isWithinRoot else {
            throw FolderToolError.pathOutsideRoot(relativePath)
        }

        // Symlink-safe containment: the lexical check above only resolves
        // `..` / `.`, so a symlink *inside* the root (e.g. `notes.txt ->
        // ~/.ssh/id_rsa`) would pass it and then be followed out of scope
        // on read. Resolve symlinks and re-check.
        //
        // `resolvingSymlinksInPath()` only rewrites components that exist on
        // disk. Applying it to the *whole* target is asymmetric with the root
        // when the target's trailing component doesn't exist yet: for a
        // firmlinked root like `/tmp` (`/private/tmp`) or `/var`
        // (`/private/var`), the fully-existing root resolves to the `/tmp`
        // side while the new file — its trailing name unresolved — keeps the
        // `/private/tmp` side, so the prefix check falsely fails and every
        // write under such a root is rejected as "outside the working
        // directory". Resolve the *deepest existing ancestor* of the target
        // instead: it flips firmlinks exactly as the root does (symmetry), and
        // an in-root symlink escaping the root still resolves out and is
        // rejected. Components below the existing ancestor don't exist yet, so
        // they can't be symlinks and are safe to treat lexically.
        let realRoot = rootPath.resolvingSymlinksInPath().standardized.path
        var existingAncestor = resolvedURL
        while !FileManager.default.fileExists(atPath: existingAncestor.path) {
            let parent = existingAncestor.deletingLastPathComponent()
            if parent.path == existingAncestor.path { break }
            existingAncestor = parent
        }
        let realExisting = existingAncestor.resolvingSymlinksInPath().standardized.path
        let isWithinRealRoot =
            realExisting == realRoot
            || realExisting.hasPrefix(realRoot + "/")
        guard isWithinRealRoot else {
            throw FolderToolError.pathOutsideRoot(relativePath)
        }
        return resolvedURL
    }

    enum PathIntent: Sendable { case read, write }

    /// A save into a granted workflow folder must land under one of the
    /// run's writable roots. Inert when no writable roots are bound.
    static func checkWorkflowWritable(_ url: URL, path: String) throws {
        guard let writable = ChatExecutionContext.workflowWritableRoots else { return }
        if isWithin(url, anyOf: writable) { return }
        throw FolderToolError.pathOutsideWorkflowWriteScope(
            path: path, absolutePath: url.standardized.path, writable: writable.map(\.standardized.path))
    }

    /// `url` equals or lies under one of `roots`, both lexically and after
    /// resolving symlinks in the parts that exist, so a link inside a
    /// writable folder cannot carry a save out of it.
    static func isWithin(_ url: URL, anyOf roots: [URL]) -> Bool {
        let lexical = url.standardized.path
        let real = realPath(url)
        return roots.contains { root in
            let rootLexical = root.standardized.path
            let rootReal = realPath(root)
            let lexicalInside = lexical == rootLexical || lexical.hasPrefix(rootLexical + "/")
            let realInside = real == rootReal || real.hasPrefix(rootReal + "/")
            return lexicalInside && realInside
        }
    }

    /// The path with symlinks resolved in its deepest existing ancestor and
    /// the not-yet-existing tail kept as written.
    static func realPath(_ url: URL) -> String {
        var existing = url.standardized
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path) {
            let parent = existing.deletingLastPathComponent()
            if parent.path == existing.path { break }
            tail.insert(existing.lastPathComponent, at: 0)
            existing = parent
        }
        var resolved = existing.resolvingSymlinksInPath().standardized
        for part in tail { resolved.appendPathComponent(part) }
        return resolved.path
    }

    /// Before a workflow step replaces or changes a file that already
    /// exists in a folder granted to the run (not its workspace), the
    /// person allows it once per run (or always). Throws `replaceDenied`
    /// when they decline or nobody can be asked. Inert outside a workflow.
    static func confirmWorkflowReplace(_ url: URL, path: String) async throws {
        guard let hooks = ChatExecutionContext.workflowHostFiles,
            FileManager.default.fileExists(atPath: url.path),
            !isWithin(url, anyOf: [hooks.workspace]),
            let root = workflowGrantedRoot(containing: url.standardized.path)
        else { return }
        guard try await hooks.approveReplace(root, url) else {
            throw FolderToolError.replaceDenied(path: path, folder: root.path)
        }
    }

    /// Notes a file a workflow step created or replaced on this Mac outside
    /// the run's workspace, for the run's result summary.
    static func recordWorkflowHostWrite(_ url: URL, replaced: Bool) async {
        guard let hooks = ChatExecutionContext.workflowHostFiles, !isWithin(url, anyOf: [hooks.workspace]) else {
            return
        }
        await hooks.record(url.standardized, replaced)
    }

    /// The granted workflow path `absolutePath` lives under, when the
    /// current execution is a workflow run that was given one. A granted
    /// file counts for itself only; a granted folder for everything in it.
    static func workflowGrantedRoot(containing absolutePath: String) -> URL? {
        guard let granted = ChatExecutionContext.workflowGrantedPaths, !granted.isEmpty else { return nil }
        for root in granted {
            let rootPath = root.standardized.path
            if absolutePath == rootPath {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: rootPath, isDirectory: &isDirectory), !isDirectory.boolValue {
                    return root.deletingLastPathComponent()
                }
                return root
            }
            if absolutePath.hasPrefix(rootPath + "/") { return root }
        }
        return nil
    }

    /// Parse JSON arguments to dictionary
    static func parseArguments(_ json: String) throws -> [String: Any] {
        guard let data = json.data(using: .utf8),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw FolderToolError.invalidArguments("Failed to parse JSON")
        }
        return dict
    }

    /// Detect project type from root path
    static func detectProjectType(_ url: URL) -> ProjectType {
        let fm = FileManager.default
        for projectType in ProjectType.allCases where projectType != .unknown {
            for manifestFile in projectType.manifestFiles
            where fm.fileExists(atPath: url.appendingPathComponent(manifestFile).path) {
                return projectType
            }
        }
        return .unknown
    }

    /// Convert a filename glob (`*` / `?` wildcards) into an anchored regex
    /// with every OTHER regex metacharacter escaped. The old conversion only
    /// escaped `.` and rewrote `*`, so a pattern containing `+ ( [ {` became
    /// a broken (or wrong) regex that silently matched nothing.
    static func globToRegex(_ pattern: String) -> String {
        let body = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        return "^\(body)$"
    }

    /// Root-relative display path for `url`, symlink-safe. FileManager
    /// enumerators return REAL paths (`/private/var/...`) even when the
    /// root handle was created through a symlink/firmlink (`/var/...`,
    /// `/tmp/...`), so a naive `hasPrefix(root.path)` misses and callers
    /// used to fall back to `lastPathComponent` — silently flattening
    /// `src/client.py` to `client.py`. The model then feeds that wrong
    /// path into its next tool call and gets "File not found" for a file
    /// the search itself just reported. Resolve symlinks on BOTH sides
    /// before prefix-matching; fall back to the basename only when the
    /// url genuinely isn't under the root.
    static func displayPath(for url: URL, under rootPath: URL) -> String {
        let root = rootPath.standardized.path
        let path = url.standardized.path
        if path == root { return "." }
        if path.hasPrefix(root + "/") {
            return String(path.dropFirst(root.count + 1))
        }
        let realRoot = rootPath.resolvingSymlinksInPath().standardized.path
        let realPath = url.resolvingSymlinksInPath().standardized.path
        if realPath == realRoot { return "." }
        if realPath.hasPrefix(realRoot + "/") {
            return String(realPath.dropFirst(realRoot.count + 1))
        }
        return url.lastPathComponent
    }

    /// A path a later call can pass back: relative under `rootPath`, and
    /// absolute outside it (a folder granted to a workflow run), where a
    /// bare file name would not resolve.
    static func resultPath(for url: URL, under rootPath: URL) -> String {
        let display = displayPath(for: url, under: rootPath)
        guard display == url.lastPathComponent else { return display }
        let parent = url.deletingLastPathComponent()
        let inRoot =
            parent.standardized.path == rootPath.standardized.path
            || parent.resolvingSymlinksInPath().standardized.path
                == rootPath.resolvingSymlinksInPath().standardized.path
        return inRoot ? display : grantedForm(of: url)
    }

    /// `url` spelled under the granted workflow folder it lives in, so the
    /// scope check accepts it back: enumeration hands out symlink-resolved
    /// URLs (`/private/var/…` for a folder granted as `/var/…`). The last
    /// component stays unresolved, so `resolvePath` still checks a symlink.
    private static func grantedForm(of url: URL) -> String {
        let path = url.standardized.path
        let real =
            url.deletingLastPathComponent().resolvingSymlinksInPath().standardized
            .appendingPathComponent(url.lastPathComponent).path
        for root in ChatExecutionContext.workflowGrantedPaths ?? [] {
            let granted = root.standardized.path
            if path == granted || path.hasPrefix(granted + "/") { return path }
            let realGranted = root.resolvingSymlinksInPath().standardized.path
            if real == realGranted { return granted }
            if real.hasPrefix(realGranted + "/") { return granted + real.dropFirst(realGranted.count) }
        }
        return path
    }

    /// Resolve the working-folder root for a folder tool. Tools registered
    /// process-wide carry no fixed root and resolve the EXECUTING chat's
    /// folder from the TaskLocal scope bound by the send/run surfaces;
    /// fixed-root instances (tests, direct construction) win over it.
    static func resolveRoot(fixed: URL?) -> URL? {
        fixed ?? ChatExecutionContext.currentFolderRoot
    }

    /// Bounded search for files whose basename matches the (missing)
    /// requested path, so a not-found envelope can quote the real
    /// relative paths instead of leaving the model to guess-and-search.
    /// Case-insensitive on the basename; hidden entries skipped; scan
    /// capped so a huge tree can't stall a failing read.
    static func basenameCandidates(
        for relativePath: String,
        rootPath: URL,
        maxResults: Int = 5,
        maxScanned: Int = 5_000
    ) -> [String] {
        let wanted = (relativePath as NSString).lastPathComponent.lowercased()
        guard !wanted.isEmpty else { return [] }
        guard
            let enumerator = FileManager.default.enumerator(
                at: rootPath,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        else { return [] }
        var results: [String] = []
        var scanned = 0
        let rootStandardized = rootPath.standardizedFileURL.path
        for case let url as URL in enumerator {
            scanned += 1
            if scanned > maxScanned { break }
            guard url.lastPathComponent.lowercased() == wanted else { continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            else { continue }
            // Never surface denylisted paths through the recovery hint.
            if shouldRefuseSecret(fileURL: url) { continue }
            let full = url.standardizedFileURL.path
            guard full.hasPrefix(rootStandardized + "/") else { continue }
            results.append(String(full.dropFirst(rootStandardized.count + 1)))
            if results.count >= maxResults { break }
        }
        return results
    }

    static let noActiveFolderMessage = "No working folder is selected for this chat — folder tools are unavailable."

    /// A folder tool ran with no root while its chat has a folder: the call
    /// executed outside the run's `ChatFolderBinding`, or the folder was
    /// taken away from the run.
    static func traceUnboundFolderTool(_ tool: String) {
        guard let box = ChatExecutionContext.currentChatSessionBox else { return }
        #if DEBUG
            let stack = " stack=" + Thread.callStackSymbols.prefix(12).joined(separator: " | ")
        #else
            let stack = ""
        #endif
        Task { @MainActor in
            guard let session = box.session, session.folderState.hasSelection else { return }
            folderTrace(
                "tool \(tool) ran without a folder root while the chat has "
                    + "\(session.folderState.displayName) inRun=\(session.folderState.isInUseByRun)" + stack
            )
        }
    }

    /// Typed failure returned when a folder tool executes with no working
    /// folder in scope (e.g. the model guessed a tool name outside a folder
    /// session, or the folder was cleared mid-run).
    static func noActiveFolderEnvelope(tool: String) -> String {
        if let issue = ChatExecutionContext.folderAccessIssue {
            return ToolEnvelope.failure(kind: .unavailable, message: issue.message, tool: tool, retryable: true)
        }
        traceUnboundFolderTool(tool)
        return ToolEnvelope.failure(
            kind: .unavailable,
            message: noActiveFolderMessage + " " + PromptWorkingFolderTool.attachFolderSteer,
            tool: tool,
            retryable: false
        )
    }

    /// Check if pattern matches filename
    static func matchesPattern(_ name: String, pattern: String) -> Bool {
        if pattern.contains("*") {
            return name.range(of: globToRegex(pattern), options: .regularExpression) != nil
        }
        return name == pattern
    }

    /// Check if name should be ignored based on patterns
    static func shouldIgnore(_ name: String, patterns: [String]) -> Bool {
        patterns.contains { matchesPattern(name, pattern: $0) }
    }

    /// Run a process and wait for completion asynchronously without blocking the main thread.
    /// The termination handler is set before running to avoid race conditions.
    static func runProcessAsync(_ process: Process) async throws {
        try ProcessInputValidation.validate(process)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in
                continuation.resume()
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    /// Run a git command and return the output.
    /// A 30-second timeout prevents indefinite hangs (e.g. credential prompts, network issues).
    ///
    /// `confineWritesToDirectory: true` (mutating commands like add/commit)
    /// wraps git in Seatbelt so its writes stay inside `directory` — `.git`
    /// is in there, so staging/committing works while e.g. `git config
    /// --global` writes get blocked. Fails closed if `sandbox-exec` is
    /// unavailable.
    static func runGitCommand(
        arguments: [String],
        in directory: URL,
        timeout: Int = 30,
        confineWritesToDirectory: Bool = false
    ) async throws -> (output: String, exitCode: Int32) {
        let process = Process()
        if confineWritesToDirectory {
            let invocation = try ShellSandboxProfile.wrappedInvocation(
                executable: "/usr/bin/git",
                arguments: arguments,
                writableRoot: directory
            )
            process.executableURL = invocation.executableURL
            process.arguments = invocation.arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = arguments
        }
        process.currentDirectoryURL = directory

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        // Set up timeout to terminate hung git processes
        let timeoutTask = Task {
            try await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000_000)
            if process.isRunning {
                process.terminate()
            }
        }

        defer {
            timeoutTask.cancel()
        }

        try await runProcessAsync(process)

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        return (output, process.terminationStatus)
    }

    // MARK: - Combined-mode secret denylist

    /// Extensions whose files are treated as secret material (private
    /// keys, certs with keys, keystores). Lowercased, no leading dot.
    private static let secretExtensions: Set<String> = [
        "pem", "key", "p12", "pfx", "keystore", "jks",
    ]

    /// Exact basenames that are secret regardless of extension.
    private static let secretBasenames: Set<String> = [
        ".npmrc", ".netrc", "credentials", ".pypirc", ".dockercfg",
    ]

    /// Suffixes on a `.env` family file that are conventionally NON-secret
    /// (templates / samples) and therefore allowed even under refusal.
    private static let envAllowedSuffixes: [String] = [
        ".example", ".sample", ".template", ".dist",
    ]

    /// True when the current execution is combined sandbox + host-read
    /// mode (`ChatExecutionContext.hostReadOnlyScope` set) and secret
    /// reads are not explicitly allowed for the session. Plain folder
    /// mode (scope `nil`) is always `false`, so its behavior is unchanged.
    private static var secretRefusalActive: Bool {
        ChatExecutionContext.hostReadOnlyScope != nil
            && !ChatExecutionContext.allowHostSecretReads
    }

    /// Whether `fileURL` points at a file that should be refused in
    /// combined read-only mode. Checks the basename, extension, and the
    /// path components so a key under `.ssh/` or `.aws/` is caught even
    /// when its own name looks innocuous. Single source of truth shared
    /// by `file_read` (including its directory listing) and `file_search`.
    static func isSecretPath(fileURL: URL) -> Bool {
        let lowerName = fileURL.lastPathComponent.lowercased()
        let ext = fileURL.pathExtension.lowercased()

        // `.git/config` and `.aws/`, `.ssh/`, `.gnupg/` directory contents
        // routinely carry tokens / private keys.
        let components = fileURL.pathComponents
        let secretDirs: Set<String> = [".aws", ".ssh", ".gnupg"]
        if !secretDirs.isDisjoint(with: Set(components.map { $0.lowercased() })) {
            return true
        }
        if components.count >= 2 {
            let tail = components.suffix(2).map { $0.lowercased() }
            if tail == [".git", "config"] { return true }
        }

        if secretBasenames.contains(lowerName) { return true }

        // SSH/GPG private keys: `id_rsa`, `id_ed25519`, etc. — but allow
        // the matching `.pub` public keys.
        if lowerName.hasPrefix("id_"), ext != "pub" { return true }

        // `.env` family: refuse `.env` and `.env.<anything>` except
        // template/sample suffixes.
        if lowerName == ".env" { return true }
        if lowerName.hasPrefix(".env.") {
            return !envAllowedSuffixes.contains { lowerName.hasSuffix($0) }
        }

        // Public keys (`*.pub`) are safe; secret extensions otherwise.
        if ext == "pub" { return false }
        if secretExtensions.contains(ext) { return true }

        return false
    }

    /// True when `fileURL` must be refused for the current execution
    /// because the combined-mode secret denylist is active and the file
    /// is classified secret. Convenience combiner used by the read tools.
    static func shouldRefuseSecret(fileURL: URL) -> Bool {
        secretRefusalActive && isSecretPath(fileURL: fileURL)
    }

    /// The shared `rejected` envelope returned when a read tool refuses a
    /// secret file in combined mode. `tool` names the refusing tool so
    /// the model-facing message is attributed correctly.
    static func secretRefusalEnvelope(relativePath: String, tool: String) -> String {
        ToolEnvelope.failure(
            kind: .rejected,
            message:
                "Refused to read '\(relativePath)': secret files (.env, private keys, "
                + "credentials) are blocked in read-only sandbox mode to prevent leaking "
                + "secrets into the sandbox. This is not retryable.",
            tool: tool,
            retryable: false
        )
    }

    /// Write-side sibling of `secretRefusalEnvelope`: in writable combined
    /// mode a sandbox-driven agent must not create or overwrite secret
    /// files in the host workspace (same agent-as-bridge rationale as the
    /// read denylist, tampering instead of exfiltration). Same activation
    /// gate — inert in plain folder mode.
    static func secretWriteRefusalEnvelope(relativePath: String, tool: String) -> String {
        ToolEnvelope.failure(
            kind: .rejected,
            message:
                "Refused to write '\(relativePath)': secret files (.env, private keys, "
                + "credentials) cannot be created or modified in sandbox mode. This is "
                + "not retryable.",
            tool: tool,
            retryable: false
        )
    }

    // MARK: - Filename search matching

    /// True when a filename pattern contains glob metacharacters (`*` / `?`).
    /// Shared by the host and sandbox `target:"files"` routes so both decide
    /// substring-vs-glob identically: a bare word is a case-insensitive
    /// substring, a pattern with wildcards is a case-insensitive glob.
    static func patternHasGlobMetacharacters(_ pattern: String) -> Bool {
        pattern.contains("*") || pattern.contains("?")
    }

    // MARK: - Search traversal guards

    /// Build-artifact directories pruned during a recursive host search.
    /// Deliberately conservative: only directories that never hold user
    /// documents, so pruning can't hide real files in a home/Desktop-rooted
    /// workspace. Hidden dirs (`.git`, `.build`, `.venv`, …) are already
    /// dropped by `.skipsHiddenFiles`; this catches the non-hidden ones.
    static let prunedSearchDirectories: Set<String> = ["node_modules", "Pods", "DerivedData"]

    /// Maximum number of filesystem entries a single host search pulls from
    /// the enumerator before stopping and reporting truncation. A
    /// deterministic worst-case traversal bound so a low/zero-match query
    /// over a huge tree can't walk the entire subtree (and blow past the
    /// registry's 120s wall-clock cap with no results). Filename matching at
    /// this count is sub-second; content reads stay separately bounded by
    /// `maxContentSearchFileBytes` + the binary-extension skip.
    static let maxSearchEntriesVisited = 20_000

    /// Shared prune step for a recursive host search enumerator. When
    /// `fileURL` is a directory, prunes build-artifact subtrees (via
    /// `skipDescendants()`) and returns true so the caller skips it; returns
    /// false for regular files so the caller proceeds to match/read them.
    static func pruneSearchDirectory(
        _ fileURL: URL,
        isDirectory: Bool,
        enumerator: FileManager.DirectoryEnumerator?
    ) -> Bool {
        guard isDirectory else { return false }
        if prunedSearchDirectories.contains(fileURL.lastPathComponent) {
            enumerator?.skipDescendants()
        }
        return true
    }

    /// Cancellation + visit-budget gate for one search enumerator step,
    /// shared by both host search loops. Throws `CancellationError` when the
    /// surrounding task is cancelled (so a timed-out search stops instead of
    /// walking on as a background zombie), counts the visited entry, and
    /// returns false once `limit` is exceeded so the caller can stop and mark
    /// the result truncated.
    static func searchStepWithinBudget(visited: inout Int, limit: Int) throws -> Bool {
        try Task.checkCancellation()
        visited += 1
        return visited <= limit
    }

    /// Per-file size cap for a content search. Files larger than this are
    /// skipped before being read into memory, so a workspace full of large
    /// media / data files doesn't load each one only to fail UTF-8 decode.
    static let maxContentSearchFileBytes = 2 * 1024 * 1024

    /// Extensions skipped by a content search before any read: obvious
    /// binary/media/archive types that can't yield a useful text substring
    /// match, plus document families with no extractor (`.xls`, `.key`, …).
    /// Documents WITH an adapter (PDF/DOCX/PPTX/XLSX) are not here — they
    /// are searched through `DocumentTextExtractionCache`. The UTF-8 decode
    /// `nil`-skip remains the backstop.
    static let contentSearchSkippedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "bmp", "tiff", "webp", "heic", "ico", "icns",
        "mov", "mp4", "m4v", "avi", "mkv", "webm",
        "mp3", "wav", "aac", "m4a", "flac", "ogg",
        "zip", "gz", "tar", "tgz", "bz2", "xz", "7z", "rar", "dmg",
        "xls", "ppt", "key", "numbers", "pages", "odt", "ods", "odp",
        "bin", "exe", "dll", "so", "dylib", "o", "a", "class", "wasm",
    ]
}

// MARK: - Core Tools

enum WorkspaceToolContract {
    /// Advisory chunk size quoted to the model AFTER its own output-token
    /// ceiling cut a streamed `file_write` short (`truncatedToolCallNotice`).
    /// It is guidance for the retry, never a validator bound: `content` has
    /// no maximum length. A 30,000-character schema cap used to live here;
    /// it made any generated document above 30K impossible (documents are
    /// rendered whole, so they cannot be appended) and the model looped on
    /// the `retryable` rejection for hours.
    static let recommendedWriteChunkCharacters = 28_000
}

// MARK: File Tree Tool

struct FileTreeTool: OsaurusTool {
    let name = "file_tree"
    let description =
        "List the directory structure of the working directory or a subdirectory. Use this (rather "
        + "than a shell `ls` / `tree`) to inspect the working directory layout. Returns a tree view of "
        + "files and folders. Skips hidden files and truncates at 300 files."
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "path": .object([
                "type": .string("string"),
                "description": .string(
                    "Optional relative path to list (default: root). Use '.' for current directory."
                ),
            ]),
            "max_depth": .object([
                "type": .string("integer"),
                "description": .string("Maximum depth to traverse (default: 3)"),
            ]),
        ]),
        "required": .array([]),
    ])

    private let fixedRootPath: URL?

    init(rootPath: URL? = nil) {
        self.fixedRootPath = rootPath
    }

    /// The executing chat's folder root (TaskLocal scope), or the fixed
    /// root when this instance was built for a known folder.
    private var rootPath: URL? { FolderToolHelpers.resolveRoot(fixed: fixedRootPath) }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        // `path` is optional (defaults to root). Coercion already drops
        // empty-string fillers, so a missing or absent value cleanly
        // falls back to ".".
        let relativePath = (args["path"] as? String) ?? "."
        let maxDepth = coerceInt(args["max_depth"]) ?? 3

        // Combined mode: an absolute `/workspace/...` path is the Linux
        // sandbox, not the host workspace — serve it from the sandbox
        // bridge so this one tool lists either filesystem by path.
        if combinedFileRoute(path: relativePath) == .sandbox,
            let bridge = ChatExecutionContext.sandboxReadBridge
        {
            return try await sandboxBridgeList(bridge, path: relativePath, maxDepth: maxDepth)
        }

        guard let rootPath else { return FolderToolHelpers.noActiveFolderEnvelope(tool: name) }
        let targetURL = try FolderToolHelpers.resolvePath(relativePath, rootPath: rootPath)

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: targetURL.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else {
            throw FolderToolError.directoryNotFound(relativePath)
        }

        return ToolEnvelope.success(tool: name, text: buildTree(targetURL, maxDepth: maxDepth))
    }

    /// Render a directory tree for `targetURL` (already resolved and known
    /// to be a directory). Shared with `file_read`, which lists directories
    /// under the unified read tool — the path argument decides file vs
    /// directory, so this struct is now an internal lister, not a
    /// separately-registered tool.
    func treeText(for targetURL: URL, maxDepth: Int) -> String {
        buildTree(targetURL, maxDepth: maxDepth)
    }

    /// Structured directory listing for `targetURL` (already resolved and
    /// known to be a directory). Returns entries whose `path` is relative to
    /// the working root, so the model can copy a `path` field straight into
    /// the next `file_read` call instead of parsing a glyph tree. Honors the
    /// same ignore/secret/cap rules as `buildTree`. `truncated` is true when
    /// the file cap or a per-directory file cap dropped entries. `recentFirst`
    /// lists each directory's files newest first, before its subdirectories,
    /// with each file's `modified` date, so the per-directory cap keeps the
    /// newest files instead of the first names.
    func entries(for targetURL: URL, maxDepth: Int, recentFirst: Bool = false)
        -> (entries: [[String: Any]], truncated: Bool)
    {
        guard let rootPath else { return ([], false) }
        var out: [[String: Any]] = []
        var fileCount = 0
        var truncated = false
        let maxFiles = Self.maxFiles
        let maxFilesPerDir = Self.maxFilesPerDir
        let ignorePatterns = FolderToolHelpers.detectProjectType(rootPath).ignorePatterns

        func relativePath(_ url: URL) -> String {
            FolderToolHelpers.resultPath(for: url, under: rootPath)
        }

        func traverse(_ currentURL: URL, depth: Int) {
            guard depth <= maxDepth else { return }
            let fm = FileManager.default
            guard
                let contents = try? fm.contentsOfDirectory(
                    at: currentURL,
                    includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                )
            else { return }

            func modified(_ url: URL) -> Date {
                (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    ?? .distantPast
            }
            let sorted = contents.sorted { a, b in
                let aIsDir = (try? a.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let bIsDir = (try? b.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if aIsDir != bIsDir { return recentFirst ? bIsDir : aIsDir }
                if recentFirst, !aIsDir {
                    let (aDate, bDate) = (modified(a), modified(b))
                    if aDate != bDate { return aDate > bDate }
                }
                return a.lastPathComponent.lowercased() < b.lastPathComponent.lowercased()
            }

            var filesShownHere = 0
            for item in sorted {
                guard fileCount < maxFiles else {
                    truncated = true
                    return
                }
                let name = item.lastPathComponent
                if FolderToolHelpers.shouldIgnore(name, patterns: ignorePatterns) { continue }
                if FolderToolHelpers.shouldRefuseSecret(fileURL: item) { continue }

                let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    out.append(["name": name, "path": relativePath(item), "type": "directory"])
                    if depth < maxDepth {
                        traverse(item, depth: depth + 1)
                    }
                } else {
                    if filesShownHere >= maxFilesPerDir {
                        truncated = true
                        continue
                    }
                    var entry: [String: Any] = ["name": name, "path": relativePath(item), "type": "file"]
                    if recentFirst {
                        entry["modified"] = ISO8601DateFormatter().string(from: modified(item))
                    }
                    out.append(entry)
                    filesShownHere += 1
                    fileCount += 1
                }
            }
        }

        traverse(targetURL, depth: 1)
        return (out, truncated)
    }

    /// File-count ceiling — caps how many leaf files the tree enumerates.
    private static let maxFiles = 300
    /// Character ceiling for the rendered tree. A wide/deep layout (many
    /// directories, which don't count toward `maxFiles`) can still bloat the
    /// retained context across every later request, so cap the raw output too.
    private static let maxOutputChars = ToolOutputCaps.tree
    /// Per-directory file ceiling. A flat media folder (hundreds of
    /// screenshots) is collapsed past this so the listing — and the retained
    /// context on every later turn — stays readable. Directories are never
    /// collapsed; the full folder structure is always shown.
    private static let maxFilesPerDir = 20

    private func buildTree(_ url: URL, maxDepth: Int) -> String {
        guard let rootPath else { return "" }
        var result = "./\n"
        var fileCount = 0
        var truncated = false
        let maxFiles = Self.maxFiles
        let maxChars = Self.maxOutputChars
        let maxFilesPerDir = Self.maxFilesPerDir
        let ignorePatterns = FolderToolHelpers.detectProjectType(rootPath).ignorePatterns

        func traverse(_ currentURL: URL, depth: Int, prefix: String) {
            guard depth <= maxDepth else { return }

            let fm = FileManager.default
            guard
                let contents = try? fm.contentsOfDirectory(
                    at: currentURL,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )
            else { return }

            let sorted = contents.sorted { a, b in
                let aIsDir = (try? a.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let bIsDir = (try? b.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if aIsDir != bIsDir { return aIsDir }
                return a.lastPathComponent.lowercased() < b.lastPathComponent.lowercased()
            }

            // Directories sort first, so files form a contiguous tail; track
            // how many files this directory has shown to collapse the rest.
            var filesShownHere = 0
            var filesCollapsedHere = 0
            for (index, item) in sorted.enumerated() {
                guard fileCount < maxFiles, result.count < maxChars else {
                    truncated = true
                    return
                }

                let name = item.lastPathComponent
                if FolderToolHelpers.shouldIgnore(name, patterns: ignorePatterns) { continue }

                // Combined-mode secret denylist: don't even disclose the
                // names of secret files in the tree. Inert in plain folder
                // mode. Directories are never classified secret, so this
                // only prunes individual files.
                if FolderToolHelpers.shouldRefuseSecret(fileURL: item) { continue }

                let isLast = index == sorted.count - 1
                let connector = isLast ? "└── " : "├── "
                let childPrefix = isLast ? "    " : "│   "
                let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false

                if isDir {
                    result += "\(prefix)\(connector)\(name)/\n"
                    if depth < maxDepth {
                        traverse(item, depth: depth + 1, prefix: prefix + childPrefix)
                    }
                } else {
                    if filesShownHere >= maxFilesPerDir {
                        filesCollapsedHere += 1
                        continue
                    }
                    result += "\(prefix)\(connector)\(name)\n"
                    filesShownHere += 1
                    fileCount += 1
                }
            }
            // Collapsed files are the directory's trailing entries, so the
            // summary is its last visual child (`└──`).
            if filesCollapsedHere > 0 {
                result += "\(prefix)└── ... +\(filesCollapsedHere) more files\n"
            }
        }

        traverse(url, depth: 1, prefix: "")
        if truncated {
            result +=
                "... (truncated at \(maxFiles) files / \(maxChars) chars — "
                + "narrow the view with `path` or a smaller `max_depth`)\n"
        }
        return result
    }
}

// MARK: File Read Tool

struct FileReadTool: OsaurusTool {
    let name = "file_read"
    let description =
        "Read a file's contents, or list a directory's contents — the path decides. Handles every "
        + "file type in one call: UTF-8 source/text (including HTML/RTF/SVG) is returned raw; PDF, "
        + "Word (.docx/.doc/.rtfd), and PowerPoint (.pptx) documents are extracted to text; Excel "
        + "(.xlsx) returns a bounded cell preview (`sheet_name`, `max_rows`, `max_columns`); images "
        + "(.png/.jpg/.gif/.webp/.heic/…) are shown to vision models and OCR'd to text otherwise. "
        + "Call it on the document itself — never unzip, convert, or shell out first. Files return "
        + "text with `N|` line-number prefixes plus `format`/`source` metadata; bound large reads with "
        + "start_line/end_line, tail_lines, or max_chars. PDF text is split by `--- Page N of M ---` "
        + "markers (labels and values on one visual row share a line) and `pages: \"3-5\"` reads a page "
        + "range. Directories return a listing; bound with "
        + "max_depth. Pass `mode: \"structure\"` on a .docx/.xlsx/.pptx/.pdf to get the numbered paragraphs, "
        + "cells, slides/shapes, or pages (and form fields) that `file_edit` `operations` address. "
        + "To read several files in one call, put the first in `path` and the rest in `paths`. "
        + "Example: {\"path\": \"src/app.py\", \"start_line\": 1, \"end_line\": 120}"
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "path": .object([
                "type": .string("string"),
                "description": .string("Relative path to the file from the working directory"),
            ]),
            "paths": .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "maxItems": .number(Double(FileReadTool.maxBatchPaths)),
                "description": .string(
                    "Optional more files read with `path` in the same call (\(FileReadTool.maxBatchPaths) total). "
                        + "The other options apply to each file; results come back in order under `files`, "
                        + "and one missing file does not fail the rest."
                ),
            ]),
            "max_depth": .object([
                "type": .string("integer"),
                "description": .string("Optional directory listing depth when path is a directory (default: 3)"),
            ]),
            "sort": .object([
                "type": .string("string"),
                "enum": .array([.string("name"), .string("recent")]),
                "description": .string(
                    "Optional directory listing order: `recent` lists the newest files first, with their modified date"
                ),
            ]),
            "sheet_name": .object([
                "type": .string("string"),
                "description": .string("Optional XLSX worksheet name to preview"),
            ]),
            "start_line": .object([
                "type": .string("integer"),
                "description": .string("Optional start line number or XLSX row number (1-indexed, inclusive)"),
            ]),
            "end_line": .object([
                "type": .string("integer"),
                "description": .string("Optional end line number or XLSX row number (1-indexed, inclusive)"),
            ]),
            "tail_lines": .object([
                "type": .string("integer"),
                "description": .string(
                    "Optional: read the last N lines instead of a range (useful for logs)"
                ),
            ]),
            "max_chars": .object([
                "type": .string("integer"),
                "description": .string("Optional cap on returned characters after line selection"),
            ]),
            "pages": .object([
                "type": .string("string"),
                "description": .string(
                    "Optional PDF page selector: one page (\"3\") or a contiguous range (\"3-5\"). Overrides start_line/end_line."
                ),
            ]),
            "max_rows": .object([
                "type": .string("integer"),
                "description": .string("Optional XLSX preview row cap per sheet (default 8, max 50)"),
            ]),
            "max_columns": .object([
                "type": .string("integer"),
                "description": .string("Optional XLSX preview column cap per row (default 8, max 30)"),
            ]),
            "mode": .object([
                "type": .string("string"),
                "enum": .array([.string("content"), .string("structure")]),
                "description": .string(
                    "Optional. `structure` returns a .docx/.xlsx/.pptx/.pdf outline with the ids `file_edit` operations use (default: content)"
                ),
            ]),
        ]),
        "required": .array([.string("path")]),
    ])

    /// Most files one `paths` call reads.
    static let maxBatchPaths = 10

    /// Characters one `paths` call returns across all its files. Each file
    /// gets a fair share of what is left, so one large file cannot starve
    /// the rest; a file cut short carries its usual continuation range.
    static let batchOutputChars = ToolOutputCaps.fileReadMax

    private let fixedRootPath: URL?
    private let documentRegistry: DocumentFormatRegistry

    init(rootPath: URL? = nil, documentRegistry: DocumentFormatRegistry = .shared) {
        self.fixedRootPath = rootPath
        self.documentRegistry = documentRegistry
    }

    var canExposeToSpawnedOperation: Bool { true }

    /// The schema requires `path`; a call that lists every file in `paths`
    /// gets the first one as its `path` so it reads instead of bouncing.
    func normalizeArgumentsBeforeValidation(_ argumentsJSON: String) -> String {
        guard var args = parseArguments(argumentsJSON),
            ((args["path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let first = Self.batchPaths(args)?.first
        else { return argumentsJSON }
        args["path"] = first
        guard let data = try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys]),
            let json = String(data: data, encoding: .utf8)
        else { return argumentsJSON }
        return json
    }

    func spawnedOperationCancellationSupport(
        argumentsJSON: String
    ) -> SpawnedOperationCancellationSupport {
        if let args = parseArguments(argumentsJSON), let paths = Self.batchPaths(args) {
            var single = args
            single.removeValue(forKey: "paths")
            for path in paths {
                single["path"] = path
                guard let data = try? JSONSerialization.data(withJSONObject: single),
                    let json = String(data: data, encoding: .utf8),
                    case .cooperative = spawnedOperationCancellationSupport(argumentsJSON: json)
                else { return .unsupported }
            }
            return .cooperative
        }
        guard let args = parseArguments(argumentsJSON),
            let relativePath = args["path"] as? String,
            combinedFileRoute(path: relativePath) == .host,
            args["sheet_name"] == nil,
            let rootPath = FolderToolHelpers.resolveRoot(fixed: fixedRootPath),
            let fileURL = try? FolderToolHelpers.resolvePath(relativePath, rootPath: rootPath)
        else {
            return .unsupported
        }
        var isDirectory: ObjCBool = false
        let ext = fileURL.pathExtension.lowercased()
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory),
            !isDirectory.boolValue
        else {
            return .unsupported
        }
        // PDF extraction is the only document route audited for
        // cooperative cancellation (`PDFAdapter` checks between pages —
        // see SpawnedPDFReadTests). Word/RTF parse through one blocking
        // `NSAttributedString(url:)` call and XLSX/PPTX have no drain
        // proof yet, so they stay unsupported for spawned ownership, as do
        // images (attached or OCR'd on a detached task).
        if ext == "pdf" {
            return .cooperative
        }
        guard !WorkspaceFileFormatPolicy.prefersDocumentExtraction(ext),
            WorkspaceFileFormatPolicy.readSupport(for: ext) != .workbook
        else {
            return .unsupported
        }
        if DocumentParser.isImageFile(url: fileURL), ext != "svg" {
            return .unsupported
        }
        return .cooperative
    }

    /// Maximum characters for file_read output to prevent context window exhaustion.
    /// Tiered against shell_run / git_diff via `ToolOutputCaps`.
    private static let maxOutputChars = ToolOutputCaps.fileRead

    /// Maximum raw bytes read for plain text / source / CSV before
    /// decoding. Rich documents and XLSX previews have their own adapter
    /// limits; this cap protects the raw path from loading a huge file
    /// just to emit a 15K-character preview.
    private static let rawReadByteLimit = 5 * 1024 * 1024

    /// Chunk size for bounded raw reads. Keeps peak transient allocation
    /// modest while avoiding tiny syscall loops.
    private static let rawReadChunkBytes = 64 * 1024

    /// First-chunk byte budget for the NUL-byte binary sniff. Catches
    /// off-extension binaries whose UTF-8 decode happens to succeed by
    /// luck. Matches the size most editors / `file(1)` use for the same
    /// heuristic.
    private static let binarySniffBytes = 4096

    /// Where the text came from. Carried into the result payload so the
    /// model can tell raw source from an extracted text layer (a PDF's
    /// "line 12" is a line of extracted prose, not a line of the file).
    enum ContentSource: String {
        case rawText = "raw_text"
        case extractedText = "extracted_text"
        case ocrText = "ocr_text"
    }

    private struct LoadedFileContent {
        let text: String
        let rawRead: RawReadMetadata?
        /// Short format id for the payload (`text`, `pdf`, `docx`, `pptx`, …).
        let format: String
        let source: ContentSource
        /// Cheap structural counts the adapter already computed
        /// (`pages`, `slides`). Empty for raw reads.
        var counts: [String: Int] = [:]
        /// Provenance note surfaced as `note` (e.g. OCR caveats).
        var note: String? = nil
    }

    private enum ImageReadOutcome {
        /// Vision-capable surface: the envelope carries an `image_ref`.
        case attached(String)
        /// Text-only surface: OCR lines flow through the normal `N|` path.
        case recognizedText(LoadedFileContent)
        /// The bytes are not a decodable image; take the ordinary read path.
        case notAnImage
    }

    private struct RawReadMetadata {
        let bytesRead: Int
        let byteLimit: Int
        let fileSize: Int64?
        let truncatedByByteLimit: Bool
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(var args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        if let paths = Self.batchPaths(args) {
            guard paths.count == 1 else { return try await executeBatch(args, paths: paths) }
            args["path"] = paths[0]
        }
        args.removeValue(forKey: "paths")

        let pathReq = requireString(
            args,
            "path",
            expected: "relative path under the working folder (e.g. `src/app.py`), or `paths` for several files",
            tool: name
        )
        guard case .value(let relativePath) = pathReq else {
            return pathReq.failureEnvelope ?? ""
        }

        // Opaque, read-only recovery references are scoped to this exact
        // session and agent. They never resolve to model-supplied host paths.
        // Ordinary permission/exposure gates still run before this tool.
        if relativePath.hasPrefix(RetainedToolResultStore.scheme) {
            let owner = RetainedToolResultStore.Owner.current
            let store = RetainedToolResultStore.current()
            let work = Task.detached(priority: .utility) {
                let arguments = (try? JSONSerialization.jsonObject(
                    with: Data(argumentsJSON.utf8))) as? [String: Any] ?? [:]
                return store.read(path: relativePath, owner: owner, arguments: arguments)
            }
            let result = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            try Task.checkCancellation()
            return result
        }

        // Combined mode: an absolute `/workspace/...` path is the Linux
        // sandbox — serve it from the sandbox bridge, translating the
        // host `start_line`/`end_line` range to the sandbox convention.
        // A directory path falls back to a listing inside the bridge
        // (detected via the "Is a directory" read error).
        if combinedFileRoute(path: relativePath) == .sandbox,
            let bridge = ChatExecutionContext.sandboxReadBridge
        {
            // Documents and images under the VirtioFS share are served
            // host-side (same extractors/OCR as a trusted-folder read);
            // everything else keeps the raw-text bridge.
            if let served = try await Self.readFromWorkspaceShare(
                path: relativePath,
                home: bridge.home,
                args: args
            ) {
                return served
            }
            return try await sandboxBridgeRead(
                bridge,
                path: relativePath,
                startLine: max(coerceInt(args["start_line"]) ?? 0, 0),
                endLine: max(coerceInt(args["end_line"]) ?? 0, 0),
                tailLines: max(coerceInt(args["tail_lines"]) ?? 0, 0),
                maxChars: max(coerceInt(args["max_chars"]) ?? 0, 0),
                maxDepth: max(coerceInt(args["max_depth"]) ?? 0, 0)
            )
        }

        guard let rootPath = FolderToolHelpers.resolveRoot(fixed: fixedRootPath) else {
            return FolderToolHelpers.noActiveFolderEnvelope(tool: name)
        }
        let fileURL = try FolderToolHelpers.resolvePath(relativePath, rootPath: rootPath)

        // Combined sandbox + host-read mode: refuse secret files even
        // though they live inside the scoped workspace. The read channel
        // is the agent-as-bridge surface, so a poisoned README or a
        // steered instruction shouldn't be able to pull `.env` / private
        // keys / credentials into context and exfiltrate them via the
        // sandbox. Plain folder mode is unaffected (the gate is inert
        // when no read-only host scope is bound). Shared with
        // `file_search` so the denylist can't be bypassed by switching
        // tools.
        if FolderToolHelpers.shouldRefuseSecret(fileURL: fileURL) {
            return FolderToolHelpers.secretRefusalEnvelope(relativePath: relativePath, tool: name)
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory) else {
            // Resolve basename candidates before failing: a wrong path
            // guess otherwise costs a failed turn plus one or two
            // `file_search` turns (observed live) before the model finds
            // the file it was told about. Quoting the real relative paths
            // makes the very next call correct.
            let candidates = FolderToolHelpers.basenameCandidates(
                for: relativePath, rootPath: rootPath)
            if !candidates.isEmpty {
                return ToolEnvelope.failure(
                    kind: .notFound,
                    message:
                        "File not found: \(relativePath). Files with a matching name exist at: "
                        + candidates.joined(separator: ", ")
                        + ". Use one of those exact relative paths.",
                    field: "path",
                    expected: "an existing relative path",
                    tool: name
                )
            }
            throw FolderToolError.fileNotFound(relativePath)
        }
        return try await readResolved(
            fileURL: fileURL,
            relativePath: relativePath,
            isDirectory: isDirectory.boolValue,
            rootPath: rootPath,
            args: args
        )
    }

    /// The files a call asks for when it is a batch: the `paths` entries
    /// (an array, or an array encoded as a JSON string) plus a `path` sent
    /// alongside them, deduplicated in order. Nil when `paths` is absent or
    /// empty — models that fill every argument send `"paths": []` with a
    /// plain `path`, which is a single-file read.
    static func batchPaths(_ args: [String: Any]) -> [String]? {
        var raw = args["paths"]
        if let encoded = raw as? String {
            let trimmed = encoded.trimmingCharacters(in: .whitespacesAndNewlines)
            raw = trimmed.hasPrefix("[")
                ? (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) : [trimmed]
        }
        let listed = ((raw as? [Any]) ?? [])
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !listed.isEmpty else { return nil }
        let single = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen: Set<String> = []
        return ([single].compactMap { $0 }.filter { !$0.isEmpty } + listed)
            .filter { seen.insert($0).inserted }
    }

    /// `paths` form: read each file through the single-path contract and
    /// return the per-file results in request order under `files`. A file
    /// that fails (missing, refused, unreadable) becomes an error entry and
    /// the rest still read; only a call where every file fails is an error.
    private func executeBatch(_ args: [String: Any], paths: [String]) async throws -> String {
        guard paths.count <= Self.maxBatchPaths else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    "`paths` holds \(paths.count) files; one call reads at most \(Self.maxBatchPaths). "
                    + "Split them across calls (they can go in the same response).",
                field: "paths",
                expected: "at most \(Self.maxBatchPaths) paths",
                tool: name
            )
        }

        let requestedCap = coerceInt(args["max_chars"]).map { max($0, 1) }
        var remaining = Self.batchOutputChars
        var files: [[String: Any]] = []
        var failures = 0
        for (index, path) in paths.enumerated() {
            try Task.checkCancellation()
            let share = remaining / (paths.count - index)
            var single = args
            single.removeValue(forKey: "paths")
            single["path"] = path
            single["max_chars"] = min(requestedCap ?? share, share)
            let result: String
            do {
                let data = try JSONSerialization.data(withJSONObject: single)
                result = try await execute(argumentsJSON: String(decoding: data, as: UTF8.self))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                result = ToolEnvelope.fromError(error, tool: name)
            }
            if var payload = ToolEnvelope.successPayload(result) as? [String: Any] {
                payload["ok"] = true
                payload["path"] = payload["path"] ?? path
                let text = payload["text"] as? String
                    ?? (payload["kind"] as? String == "tool_result_page" ? payload["content"] as? String : nil)
                remaining -= min(text?.count ?? 0, remaining)
                files.append(payload)
            } else {
                failures += 1
                var entry: [String: Any] = ["path": path, "ok": false]
                if let data = result.data(using: .utf8),
                    let failure = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                {
                    entry["kind"] = failure["kind"]
                    entry["message"] = failure["message"]
                } else {
                    entry["message"] = result
                }
                files.append(entry)
            }
        }
        guard failures < paths.count else {
            let reasons = files.compactMap { entry -> String? in
                guard let path = entry["path"] as? String else { return nil }
                return "\(path): \(entry["message"] as? String ?? "unreadable")"
            }
            return ToolEnvelope.failure(
                kind: .notFound,
                message: "None of the \(paths.count) files could be read. " + reasons.joined(separator: " | "),
                field: "paths",
                expected: "existing relative file paths",
                tool: name
            )
        }
        return ToolEnvelope.success(
            tool: name,
            result: [
                "kind": "files",
                "file_count": files.count,
                "failed_count": failures,
                "files": files,
            ]
        )
    }

    /// Host-side read of a sandbox document/image under the `/workspace`
    /// share (combined mode and VM-only mode). Returns `nil` when the path
    /// is not a share-served format, is rejected by the sandbox sanitizer,
    /// or does not exist host-side — the caller then falls back to the raw
    /// bridge, whose envelopes carry the specific rejection / not-found
    /// reason. `path` in the result is the absolute sandbox path the model
    /// can reuse.
    static func readFromWorkspaceShare(
        path: String,
        home: String,
        args: [String: Any]
    ) async throws -> String? {
        guard let resolved = WorkspaceShareRoute.resolveForRead(path: path, home: home) else {
            return nil
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.hostURL.path, isDirectory: &isDirectory)
        else { return nil }
        // A directory whose name merely ends in a document extension is a
        // listing, which the bridge handles (RTFD packages are directories
        // but extract as documents).
        if isDirectory.boolValue,
            !WorkspaceFileFormatPolicy.prefersDocumentExtraction(resolved.fileExtension)
        {
            return nil
        }
        return try await FileReadTool(rootPath: WorkspaceShareRoute.shareRoot).readResolved(
            fileURL: resolved.hostURL,
            relativePath: resolved.sandboxPath,
            isDirectory: isDirectory.boolValue,
            rootPath: WorkspaceShareRoute.shareRoot,
            args: args
        )
    }

    /// Everything after path resolution: listing, workbook preview, image
    /// attach/OCR, document extraction, and the `N|` rendering contract.
    /// Shared by the host route and the `/workspace` share route.
    private func readResolved(
        fileURL: URL,
        relativePath: String,
        isDirectory isDirectoryFlag: Bool,
        rootPath: URL,
        args: [String: Any]
    ) async throws -> String {
        let isDirectory = ObjCBool(isDirectoryFlag)
        let ext = fileURL.pathExtension.lowercased()

        // A directory path lists rather than reads (the path carries the
        // decision — no separate `file_tree` tool to mis-select). Reuse the
        // internal tree lister, honoring `max_depth`, but stamp the
        // envelope as `file_read` since that's the only file tool now.
        // Document packages such as RTFD are directories on macOS, but remain
        // files at the workspace contract boundary and must use extraction.
        if isDirectory.boolValue,
            !WorkspaceFileFormatPolicy.prefersDocumentExtraction(ext)
        {
            let maxDepth = coerceInt(args["max_depth"]) ?? 3
            let recent = (args["sort"] as? String)?.lowercased() == "recent"
            let listing = FileTreeTool(rootPath: rootPath).entries(for: fileURL, maxDepth: maxDepth, recentFirst: recent)
            return ToolEnvelope.listing(
                tool: name,
                path: relativePath,
                entries: listing.entries,
                truncated: listing.truncated
            )
        }

        if let mode = (args["mode"] as? String)?.lowercased(), mode == "structure" {
            guard DocumentEditService.isEditable(ext), !isDirectory.boolValue else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "`mode: \"structure\"` outlines .docx, .xlsx, .pptx and .pdf files; read other files normally.",
                    field: "mode",
                    expected: "a .docx/.xlsx/.pptx/.pdf path, or omit `mode`",
                    tool: name
                )
            }
            do {
                var outline = try await DocumentEditService.structure(of: fileURL)
                outline["path"] = relativePath
                return ToolEnvelope.success(tool: name, result: outline)
            } catch {
                return ToolEnvelope.failure(
                    kind: .executionError,
                    message: "Couldn't outline \(relativePath): \(error.localizedDescription)",
                    field: "path",
                    tool: name
                )
            }
        }

        // `pages` is a PDF-only selector; reject it up front for other
        // files so the model gets a field-level correction instead of a
        // silently ignored argument.
        let pagesSpec: String? = {
            if let string = args["pages"] as? String {
                return string.trimmingCharacters(in: .whitespaces).lowercased() == "all" ? nil : string
            }
            if let number = coerceInt(args["pages"]) { return String(number) }
            return nil
        }()
        if pagesSpec != nil, ext != "pdf" {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "`pages` selects pages of a PDF; '\(relativePath)' is a .\(ext) file.",
                field: "pages",
                expected: "omit `pages`, or use start_line/end_line",
                tool: name
            )
        }

        let sheetName: String?
        if args.keys.contains("sheet_name") {
            let sheetReq = requireString(
                args,
                "sheet_name",
                expected: "worksheet name in the XLSX workbook",
                tool: name
            )
            guard case .value(let parsedSheetName) = sheetReq else {
                return sheetReq.failureEnvelope ?? ""
            }
            sheetName = parsedSheetName
        } else {
            sheetName = nil
        }

        if let workbookPreview = try await workbookPreviewIfAvailable(
            fileURL: fileURL,
            relativePath: relativePath,
            sheetName: sheetName,
            args: args
        ) {
            var result: [String: Any] = [
                "kind": "workbook",
                "text": workbookPreview.text,
                "path": relativePath,
                "format": "xlsx",
                "source": "workbook_preview",
                "sheets": workbookPreview.sheetCount,
                "sheet_names": workbookPreview.sheetNames,
                "preview_note":
                    "Bounded cell preview (`max_rows`/`max_columns`, `start_line`/`end_line` = rows); "
                    + "pass `sheet_name` to focus one sheet.",
            ]
            if let sheetName { result["sheet_name"] = sheetName }
            return ToolEnvelope.success(tool: name, result: result)
        }

        // Pixel images: attach for a vision model, OCR for everyone else.
        // SVG is XML source and keeps the raw text path.
        let imageByPolicy = WorkspaceFileFormatPolicy.readSupport(for: ext) == .image
        let content: LoadedFileContent
        if ext != "svg", !isDirectory.boolValue,
            imageByPolicy || DocumentParser.isImageFile(url: fileURL)
        {
            switch try await readImage(fileURL: fileURL, relativePath: relativePath, ext: ext) {
            case .attached(let envelope):
                return envelope
            case .recognizedText(let loaded):
                content = loaded
            case .notAnImage:
                // Mislabelled bytes (e.g. source text saved as `.png`):
                // UTF-8 source still wins over the extension.
                content = try await loadFileContent(
                    url: fileURL,
                    relativePath: relativePath,
                    ext: ext
                )
            }
        } else {
            content = try await loadFileContent(
                url: fileURL,
                relativePath: relativePath,
                ext: ext
            )
        }
        let lines = FolderToolHelpers.contentLines(content.text)

        // `pages` (PDF only) maps a page range onto the global gutter via
        // the `--- Page N of M ---` headers, so page reads keep the same
        // line numbering and continuation contract as any other read.
        var pageRange: ClosedRange<Int>?
        if let pagesSpec {
            guard content.format == "pdf", content.source == .extractedText else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: content.source == .ocrText
                        ? "`pages` is unavailable for this PDF: it has no text layer, so the lines are OCR output without page markers."
                        : "`pages` selects pages of a PDF text layer; '\(relativePath)' is not a PDF.",
                    field: "pages",
                    expected: "omit `pages`, or use start_line/end_line",
                    tool: name
                )
            }
            do {
                guard let range = try Self.lineRange(forPages: pagesSpec, in: lines) else {
                    let pageCount = content.counts["pages"] ?? 0
                    return ToolEnvelope.success(
                        tool: name,
                        result: [
                            "kind": "file",
                            "path": relativePath,
                            "format": content.format,
                            "source": content.source.rawValue,
                            "pages": pageCount,
                            "pages_requested": pagesSpec,
                            "text": "Page(s) \(pagesSpec) of this \(pageCount)-page PDF have no extractable text layer.",
                        ]
                    )
                }
                pageRange = range
            } catch let error as PagesArgumentError {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "Invalid `pages` value \"\(pagesSpec)\".",
                    field: "pages",
                    expected: error.expected,
                    tool: name
                )
            }
        }

        // `tail_lines` (last N lines, for logs) overrides an explicit
        // start/end range; `max_chars` optionally tightens the per-call
        // character cap below the hard `maxOutputChars` ceiling.
        let tailLines = max(coerceInt(args["tail_lines"]) ?? 0, 0)
        let maxChars = max(coerceInt(args["max_chars"]) ?? 0, 0)
        let startLine: Int
        let endLine: Int
        if let pageRange {
            startLine = pageRange.lowerBound
            endLine = pageRange.upperBound
        } else if tailLines > 0 {
            endLine = lines.count
            startLine = max(1, lines.count - tailLines + 1)
        } else {
            startLine = coerceInt(args["start_line"]) ?? 1
            endLine = coerceInt(args["end_line"]) ?? lines.count
        }
        let validStart = max(1, min(startLine, lines.count))
        let validEnd = max(validStart, min(endLine, lines.count))
        // Adaptive cap: an explicit `max_chars` may exceed the default tier
        // up to the absolute ceiling, and when the whole file fits under
        // that ceiling it serves in one call — forced chunking of a file
        // the model could hold whole just multiplies agent turns. Files
        // above the ceiling keep the default tier + continuation chunking.
        let charCap: Int
        if maxChars > 0 {
            charCap = min(maxChars, ToolOutputCaps.fileReadMax)
        } else if content.text.count <= ToolOutputCaps.fileReadMax {
            charCap = ToolOutputCaps.fileReadMax
        } else {
            charCap = Self.maxOutputChars
        }

        var output = ""
        var lastLineIncluded = validStart - 1
        var outputTruncated = false
        // Line cut mid-way by the char cap. Tracked separately so it is
        // never counted as "included": treating the cut line as complete
        // made the truncation notice (and `end_line`) overstate what the
        // model actually saw by one line.
        var partialLine: Int? = nil
        for i in (validStart - 1) ..< validEnd {
            try Task.checkCancellation()
            // Gutter format is `N|content` with NO space after the pipe:
            // everything after the first `|` is byte-exact file content.
            // The earlier `N| content` form made a leading gutter space
            // indistinguishable from real leading whitespace — models
            // (gemma-4-12B live, grok-4.3 historically) copied it into
            // `file_write` content / `file_edit` old_string and corrupted
            // whitespace or whiffed the match.
            let line = String(format: "%6d|%@\n", i + 1, lines[i])
            if output.count + line.count > charCap {
                let remaining = charCap - output.count
                if remaining > 0 {
                    output += String(line.prefix(remaining))
                    partialLine = i + 1
                }
                outputTruncated = true
                break
            }
            output += line
            lastLineIncluded = i + 1
        }

        if output.isEmpty {
            return ToolEnvelope.success(tool: name, text: "(empty file)")
        }

        let renderedTruncated = outputTruncated || lastLineIncluded < validEnd
        // Exact continuation boundary when the RENDERED character cap cut the
        // output (issue #2098: a 13.9KB source file whose gutters pushed the
        // render past the cap read "complete" to the model, which reviewed
        // 426 of 499 lines as if it had the whole file). Only offered when:
        //   - the whole file was loaded (a raw byte-capped read cannot reach
        //     unloaded bytes by line number, so a line continuation would lie);
        //   - progress past `validStart` was made (a single line longer than
        //     the cap can never advance — re-reading the same start would loop).
        // The continuation never extends past the caller's requested range end.
        let continuationStart: Int? = {
            guard renderedTruncated, content.rawRead?.truncatedByByteLimit != true else {
                return nil
            }
            let next = partialLine ?? (lastLineIncluded + 1)
            guard next > validStart, next <= validEnd else { return nil }
            return next
        }()

        // If truncated, inform the model and name the exact next range
        if renderedTruncated {
            let totalLabel = Self.lineCountLabel(lines.count, rawRead: content.rawRead)
            let rangeHint: String
            if let continuationStart {
                rangeHint = "continue with start_line=\(continuationStart), end_line=\(validEnd)"
            } else {
                rangeHint = "use start_line/end_line for specific ranges"
            }
            if let partialLine {
                output +=
                    "\n... (truncated mid-line: line \(partialLine) is only PARTIALLY shown; complete lines end at \(lastLineIncluded) of \(totalLabel) — \(rangeHint))"
            } else {
                output +=
                    "\n... (truncated at \(lastLineIncluded) of \(totalLabel) lines — \(rangeHint))"
            }
        }
        if let rawRead = content.rawRead, rawRead.truncatedByByteLimit {
            output +=
                "\n... (raw read capped at \(Self.formatByteCount(Int64(rawRead.bytesRead)))"
                + " of \(Self.formatByteCount(rawRead.fileSize ?? Int64(rawRead.bytesRead)))"
                + " before full-file load; split the file or use a format-specific reader for later content)"
        }

        let text: String
        if validStart > 1 || validEnd < lines.count || content.rawRead?.truncatedByByteLimit == true {
            let totalLines = Self.lineCountLabel(lines.count, rawRead: content.rawRead)
            // When the char cap cut the FIRST line mid-way there is no
            // complete line at all — say so instead of an inverted range.
            let endLabel =
                lastLineIncluded >= validStart
                ? "\(lastLineIncluded)" : "\(validStart) (partial)"
            text = "Lines \(validStart)-\(endLabel) of \(totalLines):\n" + output
        } else {
            text = output
        }
        var result: [String: Any] = [
            "kind": "file",
            "text": text,
            // Self-describing gutter contract, carried WITH the payload:
            // models (gemma-4-12B live) have read `     1|41` as "first
            // number is 1" when the only explanation lived back in the
            // tool schema. One short field per read is cheaper than one
            // wrong-answer retry loop.
            "line_format": "each line is `<line number>|<content>`; content starts after the first `|`",
            "path": relativePath,
            // Self-describing provenance: `format` is the file type that
            // was opened, `source` says whether the lines are the file's
            // own bytes or a text layer extracted from a document. Without
            // this a PDF read is indistinguishable from a `.txt` read and
            // the model reasons about "line 12 of the file" literally.
            "format": content.format,
            "source": content.source.rawValue,
            "start_line": validStart,
            "end_line": lastLineIncluded,
            "total_lines": lines.count,
            "total_lines_exact": content.rawRead?.truncatedByByteLimit != true,
            "truncated": renderedTruncated || content.rawRead?.truncatedByByteLimit == true,
        ]
        // Machine-readable continuation: the exact `start_line`/`end_line`
        // pair that resumes this read where the rendered cap cut it. The
        // harness (`AgentTaskState`) turns these into a next-step notice so
        // a truncated read becomes a continuation action, not a silent gap.
        if let continuationStart {
            result["next_start_line"] = continuationStart
            result["next_end_line"] = validEnd
        }
        for (key, value) in content.counts {
            result[key] = value
        }
        if pageRange != nil, let pagesSpec {
            result["pages_requested"] = pagesSpec
        }
        if let note = content.note {
            result["note"] = note
        }
        // Anti-paging guard: a model on chunk 2+ of a file too large to
        // ever fit is usually sequentially paging the whole thing through
        // context (observed live: 9B model read chunk after chunk of a
        // 15K-line file until stopped — every chunk grows the transcript
        // and the next prefill). Steer to tools that operate on the file
        // without loading it. Stateless: fires on any continuation read of
        // an over-ceiling file, so it needs no per-session tracking.
        if validStart > 1, renderedTruncated,
            content.text.count > ToolOutputCaps.fileReadMax
        {
            // Suggest only tools actually in THIS request's schema — the
            // redaction tools are host-folder-only, and steering a
            // combined/sandbox conversation toward an unoffered tool just
            // trades paging churn for tool_not_found churn. A nil scope
            // means the surface publishes no schema (direct registry use);
            // the full folder surface applies there.
            let scope = ChatExecutionContext.toolExecutionScope
            func offered(_ tool: String) -> Bool { scope?.permits(tool) ?? true }
            var alternatives: [String] = []
            if offered("redact_file") {
                alternatives.append("`redact_file`/`detect_pii` for redaction")
            }
            if offered("file_edit") {
                alternatives.append("`file_edit` with `replace_all`/`edits` for replacements")
            }
            if offered("file_search") {
                alternatives.append("`file_search` to locate specific lines")
            }
            if offered("shell_run") {
                alternatives.append("`shell_run` for anything else")
            }
            var warning =
                "This file is far too large to page through chunk by chunk - each chunk "
                + "permanently grows the context and slows every later turn. Do NOT keep "
                + "reading sequentially."
            if !alternatives.isEmpty {
                warning +=
                    " Act with tools that process the file without loading it: "
                    + alternatives.joined(separator: ", ") + "."
            }
            result["paging_warning"] = warning
        }
        // The numbered gutter cannot express whether the file's last line is
        // terminated — a byte-exact reconstruction (backup copies, `equals`
        // contracts) needs to know if a final `\n` belongs at the end
        // (observed live: a model rebuilt a config from the gutter text and
        // dropped the trailing newline, failing a byte-for-byte check by one
        // byte). Only stated when the read actually reached the end of file.
        if content.rawRead?.truncatedByByteLimit != true {
            result["ends_with_newline"] = content.text.last?.isNewline == true
        }
        if let partialLine {
            result["partial_line"] = partialLine
        }
        if let rawRead = content.rawRead {
            result["bytes_read"] = rawRead.bytesRead
            result["byte_limit"] = rawRead.byteLimit
            result["raw_bytes_truncated"] = rawRead.truncatedByByteLimit
            if let fileSize = rawRead.fileSize {
                result["file_size"] = fileSize
            }
        }
        return ToolEnvelope.success(
            tool: name,
            result: result
        )
    }

    /// Image branch. When the running surface can carry an image to a
    /// vision model (`ChatExecutionContext.toolResultImagesEnabled`), the
    /// bytes are bounded, spilled to `AttachmentBlobStore`, and referenced
    /// from a `kind: "image"` envelope that `ToolResultMediaBridge` turns
    /// into a multimodal tool message. Otherwise Vision OCR recognises the
    /// text so a text-only model still reads the picture; an image with no
    /// recognisable text throws the `.image` binary envelope.
    private func readImage(
        fileURL: URL,
        relativePath: String,
        ext: String
    ) async throws -> ImageReadOutcome {
        let loaded: FileReadImageSupport.LoadedImage
        do {
            loaded = try await Task.detached(priority: .userInitiated) {
                try FileReadImageSupport.load(url: fileURL)
            }.value
        } catch FileReadImageSupport.LoadError.tooLarge(let bytes) {
            throw FolderToolError.operationFailed(
                "'\(relativePath)' is a \(bytes / (1024 * 1024)) MB image, above the "
                    + "\(FileReadImageSupport.maxSourceBytes / (1024 * 1024)) MB limit file_read attaches or OCRs. "
                    + "Downscale it first (e.g. `sips -Z 2048` via shell_run)."
            )
        } catch {
            // Not decodable as an image after all (mislabelled bytes): let
            // the ordinary path read UTF-8 source or raise the binary error.
            return .notAnImage
        }
        try Task.checkCancellation()

        let format =
            loaded.mimeSubtype == "jpeg" && ext != "jpg" && ext != "jpeg" && !loaded.downscaled
            ? loaded.mimeSubtype : (ext.isEmpty ? loaded.mimeSubtype : ext)
        let dimensions = "\(loaded.pixelWidth)x\(loaded.pixelHeight)"

        if ChatExecutionContext.toolResultImagesEnabled {
            let hash: String
            do {
                hash = try AttachmentBlobStore.write(loaded.data)
            } catch {
                throw FolderToolError.operationFailed(
                    "Could not stage the image for the model: \(error.localizedDescription)"
                )
            }
            var text =
                "Image \(relativePath) (\(dimensions), \(format.uppercased()), \(loaded.sourceBytes) bytes) "
                + "is attached to this tool result and visible to you as an image. Describe or analyse it directly; "
                + "do not call a shell tool or OCR to inspect it."
            if loaded.downscaled {
                text += " It was downscaled to \(loaded.pixelWidth)x\(loaded.pixelHeight) JPEG for transport."
            }
            let result: [String: Any] = [
                "kind": "image",
                "path": relativePath,
                "format": format,
                "source": "image",
                "width": loaded.pixelWidth,
                "height": loaded.pixelHeight,
                "bytes": loaded.sourceBytes,
                "image_ref": [
                    "hash": hash,
                    "byte_count": loaded.data.count,
                    "mime": "image/\(loaded.mimeSubtype)",
                ],
                "text": text,
            ]
            return .attached(ToolEnvelope.success(tool: name, result: result))
        }

        let lines = await FileReadImageSupport.recognizeTextLines(in: loaded.data)
        try Task.checkCancellation()
        guard !lines.isEmpty else {
            throw Self.binaryError(path: relativePath, ext: ext, detail: .image)
        }
        return .recognizedText(
            LoadedFileContent(
                text: lines.joined(separator: "\n"),
                rawRead: nil,
                format: format,
                source: .ocrText,
                counts: ["width": loaded.pixelWidth, "height": loaded.pixelHeight],
                note:
                    "The active model cannot view images, so these lines are OCR text recognised in the "
                    + "\(dimensions) image (reading order is approximate; layout, colours, and non-text "
                    + "content are not represented)."
            )
        )
    }

    /// Pull text out of the file at `url`, throwing `binaryContent` when
    /// the file is not text or text-extractable:
    ///   - PDFs use `PDFAdapter` directly so spawned reads remain
    ///     cancellation-cooperative without crossing the synchronous
    ///     `DocumentParser` compatibility shim;
    ///   - other known binary document packages use document extraction;
    ///   - every other UTF-8 file reads as raw source regardless of extension;
    ///   - binary images are refused, while parser-supported binary documents
    ///     fall back to extraction;
    /// Raw reads NUL-sniff the first 4KB, then UTF-8 decode. This keeps
    /// line-numbering and `start_line`/`end_line` semantics, and the
    /// byte-first ordering catches binaries whose UTF-8 prefix happens
    /// to be valid by coincidence.
    private func loadFileContent(
        url: URL,
        relativePath: String,
        ext: String
    ) async throws -> LoadedFileContent {
        if ext == "pdf" {
            return try await extractPDFTextLayer(
                url: url,
                relativePath: relativePath,
                ext: ext
            )
        }

        if case .unsupportedDocument(let family) = WorkspaceFileFormatPolicy.readSupport(for: ext) {
            // Recognised family, no adapter: say so precisely instead of
            // falling through to a "could not be parsed" or binary message.
            throw Self.binaryError(
                path: relativePath,
                ext: ext,
                detail: .unsupportedFormat(family: family)
            )
        }

        if WorkspaceFileFormatPolicy.prefersDocumentExtraction(ext) {
            DocumentAdaptersBootstrap.registerBuiltIns(registry: documentRegistry)
            guard let adapter = documentRegistry.adapter(for: url) else {
                throw Self.binaryError(path: relativePath, ext: ext, detail: .parseFailed)
            }
            return try await extractRichDocumentText(
                adapter: adapter,
                url: url,
                relativePath: relativePath,
                ext: ext
            )
        }

        do {
            let worker = Task.detached(priority: .userInitiated) {
                try Self.loadBoundedRawText(
                    url: url,
                    relativePath: relativePath,
                    ext: ext
                )
            }
            return try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
        } catch let error as FolderToolError {
            guard case .binaryContent = error else { throw error }

            // Raw UTF-8 always wins. Only after strict decoding fails do we
            // reinterpret the bytes as an image or rich binary document.
            if DocumentParser.isImageFile(url: url) {
                throw Self.binaryError(path: relativePath, ext: ext, detail: .image)
            }
            DocumentAdaptersBootstrap.registerBuiltIns(registry: documentRegistry)
            if let adapter = documentRegistry.adapter(for: url),
                adapter.formatId != PlainTextAdapter().formatId,
                !adapter.formatId.hasPrefix("csv")
            {
                return try await extractRichDocumentText(
                    adapter: adapter,
                    url: url,
                    relativePath: relativePath,
                    ext: ext
                )
            }
            throw error
        }
    }

    /// Payload for a PDF text layer: the page-marked text plus the counts
    /// and provenance note that keep a small model from reading the `N|`
    /// gutter as the form's own line numbers (observed live: a 4B model
    /// tried to reconcile "line 9" of the gutter with "line 9" of a 1040).
    /// `pages` is the document page count (same meaning as the `file_write`
    /// payload); pages without a text layer are visible as numbering gaps.
    private static func pdfTextLayerContent(_ document: StructuredDocument) -> LoadedFileContent {
        let text = document.textFallback
        let pageCount =
            text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first
            .flatMap { PDFAdapter.pageMarker(fromHeaderLine: String($0))?.pageCount } ?? 0
        let pagesWithText = (document.representation.underlying as? PDFDocumentRepresentation)?.pages.count ?? 0
        let layoutOrdered = PDFAdapter.layoutOrderedPageIndexes(in: document).count
        let hidden = document.security.findings.first { $0.kind == .hiddenContent }

        var note = "Text layer of a \(pageCount)-page PDF"
        if pagesWithText < pageCount {
            note += " (\(pageCount - pagesWithText) page(s) have no text layer and are absent)"
        }
        note +=
            ". Gutter numbers are line numbers of the extracted text, not the document's own line or field numbers; "
            + "`--- Page N of \(pageCount) ---` lines mark page boundaries; pass `pages` (e.g. \"3\" or \"3-5\") to read a page range."
        if layoutOrdered > 0 {
            note +=
                " \(layoutOrdered) page(s) were rebuilt from layout geometry so each label and its value share a line "
                + "(gaps of three spaces separate columns)."
        }
        if let hidden {
            note += " " + hidden.message
        }
        return LoadedFileContent(
            text: text,
            rawRead: nil,
            format: "pdf",
            source: .extractedText,
            counts: [
                "pages": pageCount,
                "pages_with_text": pagesWithText,
                "pages_layout_ordered": layoutOrdered,
            ],
            note: note
        )
    }

    /// Resolves a `pages` request (`"3"`, `"3-5"`) against the page headers
    /// in the extracted lines. Returns the 1-based inclusive gutter line
    /// range covering those pages (header line included, trailing blank
    /// separator excluded), or `nil` when none of the requested pages has
    /// a text layer. Throws `PagesArgumentError` for malformed or
    /// out-of-range requests.
    static func lineRange(forPages spec: String, in lines: [String]) throws -> ClosedRange<Int>? {
        var headers: [(page: Int, line: Int, pageCount: Int)] = []
        for (index, line) in lines.enumerated() {
            if let marker = PDFAdapter.pageMarker(fromHeaderLine: line) {
                headers.append((marker.page, index + 1, marker.pageCount))
            }
        }
        let pageCount = headers.first?.pageCount ?? 0
        let requested = try Self.parsePagesArgument(spec, pageCount: pageCount)

        let hits = headers.filter { requested.contains($0.page) }
        guard let first = hits.first, let last = hits.last else { return nil }
        let start = first.line
        var end = lines.count
        if let following = headers.first(where: { $0.line > last.line }) {
            end = following.line - 1
            // Pages are separated by a blank line; leave it to the next page.
            if end > start, lines[end - 1].isEmpty { end -= 1 }
        }
        return start ... max(start, end)
    }

    enum PagesArgumentError: Error, Equatable {
        case malformed
        case notContiguous
        case outOfRange(pageCount: Int)

        var expected: String {
            switch self {
            case .malformed, .notContiguous:
                return "one page or a contiguous range of PDF pages, e.g. \"3\" or \"3-5\" (make separate calls for non-adjacent pages)"
            case .outOfRange(let pageCount):
                return "page numbers between 1 and \(pageCount) (the PDF has \(pageCount) page(s))"
            }
        }
    }

    static func parsePagesArgument(_ spec: String, pageCount: Int) throws -> ClosedRange<Int> {
        let trimmed = spec.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw PagesArgumentError.malformed }
        if trimmed.contains(",") { throw PagesArgumentError.notContiguous }
        let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let range: ClosedRange<Int>
        switch parts.count {
        case 1:
            guard let page = Int(parts[0]) else { throw PagesArgumentError.malformed }
            range = page ... page
        case 2:
            guard let lower = Int(parts[0]), let upper = Int(parts[1]), lower <= upper else {
                throw PagesArgumentError.malformed
            }
            range = lower ... upper
        default:
            throw PagesArgumentError.malformed
        }
        guard range.lowerBound >= 1, pageCount == 0 || range.upperBound <= pageCount else {
            throw PagesArgumentError.outOfRange(pageCount: pageCount)
        }
        return range
    }

    /// Extract a PDF text layer without the synchronous `DocumentParser`
    /// bridge. `PDFAdapter` checks cancellation between pages, glyphs, table
    /// phases, and representation construction, so an owning spawned
    /// operation can cancel and drain this work before it returns.
    private func extractPDFTextLayer(
        url: URL,
        relativePath: String,
        ext: String
    ) async throws -> LoadedFileContent {
        do {
            let document = try await PDFAdapter().parse(
                url: url,
                sizeLimit: Int64(DocumentParser.maxFileSize)
            )
            try Task.checkCancellation()
            return Self.pdfTextLayerContent(document)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DocumentAdapterError {
            switch error {
            case .emptyContent:
                // No text layer: scanned pages. OCR a bounded number of
                // rendered pages so the document is still readable here
                // instead of bouncing the model to a shell tool.
                if let ocr = await FileReadImageSupport.ocrImageOnlyPDF(url: url) {
                    try Task.checkCancellation()
                    var note =
                        "This PDF has no text layer; the lines are OCR text recognised from "
                        + "\(ocr.pagesScanned) rendered page(s) (reading order approximate)."
                    if ocr.pagesScanned < ocr.totalPages {
                        note += " Only the first \(ocr.pagesScanned) of \(ocr.totalPages) pages were scanned."
                    }
                    return LoadedFileContent(
                        text: ocr.text,
                        rawRead: nil,
                        format: "pdf",
                        source: .ocrText,
                        counts: ["pages": ocr.totalPages, "pages_scanned": ocr.pagesScanned],
                        note: note
                    )
                }
                throw Self.binaryError(path: relativePath, ext: ext, detail: .imageOnlyPdf)
            case .cancelled:
                throw CancellationError()
            case .unsupportedFormat, .sizeLimitExceeded, .readFailed, .writeFailed:
                throw Self.binaryError(path: relativePath, ext: ext, detail: .parseFailed)
            }
        }
    }

    /// Run a registered non-PDF document adapter directly (async, so the
    /// adapter's own cancellation checks reach the owning task) and fold
    /// the structural counts it already computed into the payload.
    private func extractRichDocumentText(
        adapter: any DocumentFormatAdapter,
        url: URL,
        relativePath: String,
        ext: String
    ) async throws -> LoadedFileContent {
        let document: StructuredDocument
        do {
            document = try await adapter.parse(
                url: url,
                sizeLimit: DocumentLimits.limit(forFormatId: adapter.formatId)
            )
            try Task.checkCancellation()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DocumentAdapterError {
            switch error {
            case .emptyContent:
                // Empty rich doc — surface as empty string; downstream
                // slicing produces the same "(empty)" output the plain-
                // text path would for a zero-byte `.txt`.
                return LoadedFileContent(
                    text: "",
                    rawRead: nil,
                    format: Self.formatLabel(ext: ext, adapter: adapter),
                    source: .extractedText
                )
            case .cancelled:
                throw CancellationError()
            case .unsupportedFormat, .sizeLimitExceeded, .readFailed, .writeFailed:
                throw Self.binaryError(path: relativePath, ext: ext, detail: .parseFailed)
            }
        } catch {
            throw Self.binaryError(path: relativePath, ext: ext, detail: .parseFailed)
        }
        var counts: [String: Int] = [:]
        if let presentation = document.representation.underlying as? PresentationDocument {
            counts["slides"] = presentation.slides.count
        }
        return LoadedFileContent(
            text: document.textFallback,
            rawRead: nil,
            format: Self.formatLabel(ext: ext, adapter: adapter),
            source: .extractedText,
            counts: counts
        )
    }

    /// Payload `format` id: the file extension when it is a known document
    /// extension (`docx`, `pptx`), else the adapter's id (`richdoc`).
    private static func formatLabel(ext: String, adapter: any DocumentFormatAdapter) -> String {
        if !ext.isEmpty, WorkspaceFileFormatPolicy.readSupport(for: ext).isDocument {
            return ext
        }
        return adapter.formatId
    }

    private static func loadBoundedRawText(
        url: URL,
        relativePath: String,
        ext: String
    ) throws -> LoadedFileContent {
        let fileSize: Int64? = {
            guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
                return nil
            }
            return Int64(size)
        }()
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw FolderToolError.operationFailed(
                "Could not read '\(relativePath)': \(error.localizedDescription)"
            )
        }
        defer { try? handle.close() }

        var data = Data()
        let reserve = min(Self.rawReadByteLimit, Int(fileSize ?? Int64(Self.rawReadByteLimit)))
        data.reserveCapacity(max(0, reserve))

        var bytesRead = 0
        do {
            while bytesRead < Self.rawReadByteLimit {
                try Task.checkCancellation()
                let remaining = Self.rawReadByteLimit - bytesRead
                let count = min(Self.rawReadChunkBytes, remaining)
                guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { break }
                data.append(chunk)
                bytesRead += chunk.count
                if data.prefix(Self.binarySniffBytes).contains(0) {
                    throw binaryError(path: relativePath, ext: ext, detail: .nulByte)
                }
                if chunk.count < count { break }
            }
        } catch let error as CancellationError {
            throw error
        } catch let error as FolderToolError {
            throw error
        } catch {
            throw FolderToolError.operationFailed(
                "Could not read '\(relativePath)': \(error.localizedDescription)"
            )
        }

        let truncatedByByteLimit: Bool
        if let fileSize {
            truncatedByByteLimit = Int64(data.count) < fileSize
        } else {
            truncatedByByteLimit = data.count >= Self.rawReadByteLimit
        }
        let decoded = try decodeUTF8(
            data,
            allowTrailingScalarTrim: truncatedByByteLimit,
            relativePath: relativePath,
            ext: ext
        )

        return LoadedFileContent(
            text: decoded.text,
            rawRead: RawReadMetadata(
                bytesRead: decoded.bytesUsed,
                byteLimit: Self.rawReadByteLimit,
                fileSize: fileSize,
                truncatedByByteLimit: truncatedByByteLimit
            ),
            format: ext.isEmpty ? "text" : ext,
            source: .rawText
        )
    }

    private static func decodeUTF8(
        _ data: Data,
        allowTrailingScalarTrim: Bool,
        relativePath: String,
        ext: String
    ) throws -> (text: String, bytesUsed: Int) {
        let maxTrim = allowTrailingScalarTrim ? min(3, data.count) : 0
        for trim in 0 ... maxTrim {
            let candidate: Data
            if trim == 0 {
                candidate = data
            } else {
                candidate = Data(data.dropLast(trim))
            }
            if let text = String(data: candidate, encoding: .utf8) {
                return (text, candidate.count)
            }
        }
        throw binaryError(path: relativePath, ext: ext, detail: .decodeFailed)
    }

    /// Construct a `binaryContent` error, normalising an empty extension
    /// to `nil` so the envelope mapper doesn't emit a bare `(.)` label.
    private static func binaryError(
        path: String,
        ext: String,
        detail: FolderToolError.BinaryDetail
    ) -> FolderToolError {
        .binaryContent(
            path: path,
            ext: ext.isEmpty ? nil : ext,
            detail: detail
        )
    }

    private static func lineCountLabel(_ count: Int, rawRead: RawReadMetadata?) -> String {
        guard rawRead?.truncatedByByteLimit == true else { return "\(count)" }
        return "at least \(count) scanned"
    }

    private static func formatByteCount(_ bytes: Int64) -> String {
        let mib = 1024 * 1024
        if bytes >= Int64(mib), bytes % Int64(mib) == 0 {
            return "\(bytes / Int64(mib)) MiB (\(bytes) bytes)"
        }
        return "\(bytes) bytes"
    }

    struct WorkbookPreview {
        let text: String
        let sheetCount: Int
        let sheetNames: [String]
    }

    private func workbookPreviewIfAvailable(
        fileURL: URL,
        relativePath: String,
        sheetName: String?,
        args: [String: Any]
    ) async throws -> WorkbookPreview? {
        guard let adapter = workbookAdapter(for: fileURL) else { return nil }
        let document = try await adapter.parse(
            url: fileURL,
            sizeLimit: DocumentLimits.limit(forFormatId: adapter.formatId)
        )
        guard let workbook = document.representation.underlying as? Workbook else {
            throw FolderToolError.operationFailed(
                "Registered adapter '\(adapter.formatId)' did not produce a workbook representation."
            )
        }
        if let sheetName, !workbook.sheets.contains(where: { $0.name == sheetName }) {
            throw FolderToolError.operationFailed("Workbook has no sheet named '\(sheetName)'.")
        }

        let maxRows = Self.clamped(coerceInt(args["max_rows"]), fallback: 8, lower: 1, upper: 50)
        let maxColumns = Self.clamped(coerceInt(args["max_columns"]), fallback: 8, lower: 1, upper: 30)
        let startRow = max(1, coerceInt(args["start_line"]) ?? 1)
        let endRow = max(startRow, coerceInt(args["end_line"]) ?? Int.max)

        let text = Self.renderWorkbookPreview(
            document: document,
            workbook: workbook,
            relativePath: relativePath,
            sheetName: sheetName,
            startRow: startRow,
            endRow: endRow,
            maxRows: maxRows,
            maxColumns: maxColumns
        )
        return WorkbookPreview(
            text: text,
            sheetCount: workbook.sheets.count,
            sheetNames: Array(workbook.sheets.map(\.name).prefix(50))
        )
    }

    private func workbookAdapter(for fileURL: URL) -> (any DocumentFormatAdapter)? {
        var adapter = documentRegistry.adapter(for: fileURL)
        if adapter == nil, documentRegistry === DocumentFormatRegistry.shared {
            DocumentAdaptersBootstrap.registerBuiltIns(registry: documentRegistry)
            adapter = documentRegistry.adapter(for: fileURL)
        }

        guard adapter?.formatId.lowercased() == "xlsx" else { return nil }
        return adapter
    }

    private static func renderWorkbookPreview(
        document: StructuredDocument,
        workbook: Workbook,
        relativePath: String,
        sheetName: String?,
        startRow: Int,
        endRow: Int,
        maxRows: Int,
        maxColumns: Int
    ) -> String {
        let sheets = selectedSheets(in: workbook, sheetName: sheetName)
        let sheetNames = workbook.sheets.map(\.name)
        let formulaCount = workbook.sheets.reduce(0) { total, sheet in
            total
                + sheet.rows.reduce(0) { rowTotal, row in
                    rowTotal + row.cells.filter { $0.formula != nil }.count
                }
        }

        var lines: [String] = [
            "Workbook: \(relativePath)",
            "Format: \(document.formatId) (\(document.fileSize) bytes)",
            "Sheets: \(workbook.sheets.count) — \(boundedList(sheetNames, limit: 20))",
            "Formula cells: \(formulaCount)",
            securityLine(for: document.security),
            "",
        ]

        let previewSheets = sheetName == nil ? Array(sheets.prefix(3)) : sheets
        for sheet in previewSheets {
            appendPreview(
                for: sheet,
                startRow: startRow,
                endRow: endRow,
                maxRows: maxRows,
                maxColumns: maxColumns,
                lines: &lines
            )
        }

        if sheetName == nil, sheets.count > previewSheets.count {
            lines.append("")
            lines.append(
                "... \(sheets.count - previewSheets.count) more sheet(s); pass sheet_name to focus the preview."
            )
        }

        return truncatePreview(lines.joined(separator: "\n"))
    }

    private static func appendPreview(
        for sheet: Workbook.Sheet,
        startRow: Int,
        endRow: Int,
        maxRows: Int,
        maxColumns: Int,
        lines: inout [String]
    ) {
        let rowsInRange = sheet.rows.filter { $0.number >= startRow && $0.number <= endRow }
        let visibleRows = Array(rowsInRange.prefix(maxRows))
        let cellCount = sheet.rows.reduce(0) { $0 + $1.cells.count }
        let formulaCount = sheet.rows.reduce(0) { rowTotal, row in
            rowTotal + row.cells.filter { $0.formula != nil }.count
        }
        let maxColumn = sheet.rows.flatMap(\.cells).map(\.columnNumber).max() ?? 0

        lines.append("Sheet \(sheet.index + 1): \(sheet.name)")
        lines.append(
            "Rows: \(sheet.rows.count), columns: \(maxColumn), cells: \(cellCount), formulas: \(formulaCount)"
        )
        if !sheet.mergedRanges.isEmpty {
            lines.append("Merged ranges: \(boundedList(sheet.mergedRanges.map(\.reference), limit: 12))")
        }

        guard !visibleRows.isEmpty else {
            lines.append("Preview: no rows in requested range \(startRow)-\(endRow).")
            lines.append("")
            return
        }

        lines.append("Preview rows \(visibleRows.first?.number ?? startRow)-\(visibleRows.last?.number ?? startRow):")
        for row in visibleRows {
            let cells = row.cells.sorted { $0.columnNumber < $1.columnNumber }
            let visibleCells = cells.prefix(maxColumns).map(formatCell)
            var line = "  row \(row.number): " + visibleCells.joined(separator: " | ")
            if cells.count > maxColumns {
                line += " | ... \(cells.count - maxColumns) more cell(s)"
            }
            lines.append(line)
        }
        if rowsInRange.count > visibleRows.count {
            lines.append("... \(rowsInRange.count - visibleRows.count) more row(s) in this range.")
        }
        lines.append("")
    }

    private static func selectedSheets(in workbook: Workbook, sheetName: String?) -> [Workbook.Sheet] {
        guard let sheetName else { return workbook.sheets }
        return workbook.sheets.filter { $0.name == sheetName }
    }

    private static func formatCell(_ cell: Workbook.Cell) -> String {
        var value = cell.value.fallbackText
        value = value.replacingOccurrences(of: "\n", with: "\\n")
        value = value.replacingOccurrences(of: "\t", with: " ")
        if value.isEmpty { value = "<empty>" }
        if let formula = cell.formula {
            return "\(cell.reference)=\(value) [=\(formula)]"
        }
        return "\(cell.reference)=\(value)"
    }

    private static func securityLine(for security: DocumentSecurityMetadata) -> String {
        var parts = ["inspection=\(security.inspectionStatus.rawValue)"]
        if !security.activeContentTypes.isEmpty {
            let active = security.activeContentTypes.map(\.rawValue).sorted().joined(separator: ",")
            parts.append("active=\(active)")
        }
        if let maximumSeverity = security.maximumSeverity {
            parts.append("max_severity=\(maximumSeverity.rawValue)")
        }

        let notableFindings = security.findings
            .filter { $0.kind != .unsupportedFeature || $0.severity > .informational }
            .prefix(3)
            .map { finding in
                if let count = finding.metadata["count"] {
                    return "\(finding.kind.rawValue)(\(count))"
                }
                return finding.kind.rawValue
            }
        if !notableFindings.isEmpty {
            parts.append("findings=\(notableFindings.joined(separator: ","))")
        }
        return "Security: " + parts.joined(separator: "; ")
    }

    private static func boundedList(_ values: [String], limit: Int) -> String {
        guard !values.isEmpty else { return "(none)" }
        let prefix = values.prefix(limit).joined(separator: ", ")
        if values.count > limit {
            return prefix + ", ... \(values.count - limit) more"
        }
        return prefix
    }

    private static func truncatePreview(_ text: String) -> String {
        guard text.count > maxOutputChars else { return text }
        return String(text.prefix(maxOutputChars)) + "\n... (truncated workbook preview)"
    }

    private static func clamped(_ value: Int?, fallback: Int, lower: Int, upper: Int) -> Int {
        min(max(value ?? fallback, lower), upper)
    }
}

// MARK: File Write Tool

struct FileWriteTool: OsaurusTool, PermissionedTool {
    let name = "file_write"
    let description =
        "Create, overwrite, or append to a text file, or generate a document by extension — always pass `path` (that exact key) as the FIRST argument, before `content`. "
        + "Parent directories are created automatically. You MUST provide the file contents in the "
        + "`content` parameter. Text/code of any extension is written as UTF-8. Documents are generated from text: "
        + "`.xlsx` from CSV/TSV rows or JSON `{\"sheets\":[{\"name\":..,\"rows\":[[..]]}]}` (a cell starting with `=` is a formula, e.g. `=SUM(B2:B9)`; start with `'=` for literal text); `.docx` and `.pdf` from Markdown or HTML; "
        + "`.pptx` from Markdown (each `#`/`##` heading starts a slide, the lines below become its bullets). "
        + "Legacy formats (.doc/.xls/.ppt/.key/…) are not supported. To change part of an existing .docx/.xlsx/.pptx/.pdf, "
        + "use `file_edit` `operations` instead of regenerating it (that keeps its formatting); replacing an existing .xlsx that has "
        + "formatting, layout, validation or other workbook features is refused for that reason. "
        + "Use `mode: \"append\"` for any additive change to a text file so existing content remains intact "
        + "(documents are regenerated whole; append is refused). `content` has no length limit — write a whole file or document in one call. "
        + "If your own output would be cut short on a very large text file, write the first part normally and pass `mode: \"append\"` for the rest. "
        + "To turn a text file that already exists in the workspace into a document, pass `source_path` (e.g. `report.md`) instead of `content` and the document is rendered from that file. "
        + "Pass `dry_run: true` to preview the diff (text) or the document summary without writing. "
        + "For runnable code, a successful write proves only persistence; run an available check before claiming it works. "
        + "Example: {\"path\": \"notes/summary.md\", \"content\": \"# Summary\\n...\"}"
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "path": .object([
                "type": .string("string"),
                "description": .string("Relative path for the file"),
            ]),
            "content": .object([
                "type": .string("string"),
                "description": .string(
                    "Content to write (any length). "
                        + "For `.xlsx`: CSV/TSV rows or JSON `{\"sheets\":[{\"name\",\"rows\"}]}`; for `.docx`/`.pdf`: Markdown or HTML. "
                        + "Omit only when `source_path` is given."
                ),
            ]),
            "source_path": .object([
                "type": .string("string"),
                "description": .string(
                    "Relative path of an existing text file whose contents are used as `content` — e.g. render `report.docx` from a `report.md` you already wrote. Mutually exclusive with `content`."
                ),
            ]),
            "mode": .object([
                "type": .string("string"),
                "enum": .array([.string("overwrite"), .string("append")]),
                "description": .string(
                    "Write mode (default: overwrite). Use append for additive changes or later parts of a text file; generated documents are always regenerated whole."
                ),
            ]),
            "dry_run": .object([
                "type": .string("boolean"),
                "description": .string(
                    "Preview the write, diff, and risk warnings without modifying the filesystem (default: false)"
                ),
            ]),
        ]),
        "required": .array([.string("path")]),
    ])

    var requirements: [String] { [] }
    var defaultPermissionPolicy: ToolPermissionPolicy { .auto }
    var mutatesHostFolder: Bool { true }
    var parameterOrder: [String]? { ["path", "content", "source_path", "mode", "dry_run"] }
    /// `content` is optional (`source_path` can replace it), but `""` is an
    /// empty file, not an omitted argument.
    var preservedEmptyStringArguments: Set<String> { ["content"] }

    func declaredMutationTargets(argumentsJSON: String) -> [String]? {
        FileChangeCapture.declaredPaths(argumentsJSON, keys: ["path"])
    }

    private let fixedRootPath: URL?
    private let documentRegistry: DocumentFormatRegistry
    /// Tool name stamped on document-route envelopes when this instance
    /// serves another tool (`sandbox_write_file` on the share route).
    fileprivate var envelopeToolName: String? = nil

    init(rootPath: URL? = nil, documentRegistry: DocumentFormatRegistry = .shared) {
        self.fixedRootPath = rootPath
        self.documentRegistry = documentRegistry
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let pathReq = requireString(
            args,
            "path",
            expected: "relative path under the working folder (e.g. `src/app.py`)",
            tool: name
        )
        guard case .value(let relativePath) = pathReq else {
            return pathReq.failureEnvelope ?? ""
        }

        // `source_path` takes the content from a text file already in the
        // workspace — the way a document is rendered from Markdown the model
        // assembled with append calls. It replaces `content`; both is an
        // ambiguous request, neither is nothing to write.
        var sourcePath: String? = nil
        if args["source_path"] != nil {
            let sourceReq = requireString(
                args,
                "source_path",
                expected: "relative path of an existing text file (e.g. `report.md`)",
                tool: name
            )
            guard case .value(let value) = sourceReq else {
                return sourceReq.failureEnvelope ?? ""
            }
            sourcePath = value
        }
        if sourcePath != nil, let content = args["content"], (content as? String)?.isEmpty != true {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Pass either `content` or `source_path`, not both.",
                field: "source_path",
                expected: "`content` (the text to write) or `source_path` (an existing text file to take it from)",
                tool: name,
                retryable: false
            )
        }
        if sourcePath == nil, args["content"] == nil {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    "Provide `content` (the text to write; use `\"\"` for an empty file) or `source_path` "
                    + "(an existing text file whose contents become the file or document).",
                field: "content",
                expected: "`content` string or `source_path`",
                tool: name,
                retryable: false
            )
        }
        // `content: ""` is legitimate (truncate-to-zero), so allow empty.
        var content = ""
        if sourcePath == nil {
            let contentReq = requireString(
                args,
                "content",
                expected: "string of file contents (use `\"\"` for an empty file)",
                tool: name,
                allowEmpty: true
            )
            guard case .value(let value) = contentReq else {
                return contentReq.failureEnvelope ?? ""
            }
            content = value
        }
        var mode = "overwrite"
        if args["mode"] != nil {
            let modeReq = requireString(
                args,
                "mode",
                expected: "`overwrite` or `append`",
                tool: name
            )
            guard case .value(let requestedMode) = modeReq else {
                return modeReq.failureEnvelope ?? ""
            }
            guard requestedMode == "overwrite" || requestedMode == "append" else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "`mode` must be `overwrite` or `append`.",
                    field: "mode",
                    expected: "`overwrite` or `append`",
                    tool: name
                )
            }
            mode = requestedMode
        }
        let dryRun = coerceBool(args["dry_run"]) ?? false

        // Writable combined mode: an absolute `/workspace/...` path is the
        // Linux sandbox — route to the sandbox writer so this one tool
        // writes either filesystem by path (mirrors `file_read`).
        if combinedFileRoute(path: relativePath) == .sandbox,
            let bridge = ChatExecutionContext.sandboxReadBridge
        {
            if let sourcePath {
                // The source lives in the VM: read it through the sandbox's
                // own reader (the route `file_read` takes for text under
                // `/workspace`), never host-side on the model's behalf.
                switch try await Self.contentFromSandboxSource(sourcePath, bridge: bridge, tool: name) {
                case .text(let text): content = text
                case .failureEnvelope(let envelope): return envelope
                }
            }
            // Generated documents (.xlsx/.docx/.pdf) under the VirtioFS
            // share are rendered host-side; the bridge only carries text.
            if let served = try await Self.writeDocumentToWorkspaceShare(
                path: relativePath,
                home: bridge.home,
                content: content,
                mode: mode,
                dryRun: dryRun
            ) {
                return served
            }
            if dryRun {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message:
                        "`dry_run` previews are not supported for `/workspace/...` sandbox paths — "
                        + "write directly, or preview host-folder paths only.",
                    field: "dry_run",
                    expected: "omit `dry_run` for sandbox paths",
                    tool: name
                )
            }
            var bridgeArgs = ["path": relativePath, "content": content]
            if mode == "append" { bridgeArgs["mode"] = mode }
            return try await sandboxBridgeWrite(
                bridge,
                tool: name,
                args: bridgeArgs
            )
        }

        guard let rootPath = FolderToolHelpers.resolveRoot(fixed: fixedRootPath) else {
            return FolderToolHelpers.noActiveFolderEnvelope(tool: name)
        }
        let fileURL = try FolderToolHelpers.resolvePath(relativePath, rootPath: rootPath, intent: .write)
        // Writable combined mode: refuse secret-file writes on the host —
        // the write channel is the tampering half of the agent-as-bridge
        // surface. Inert in plain folder mode (no host scope bound).
        if FolderToolHelpers.shouldRefuseSecret(fileURL: fileURL) {
            return FolderToolHelpers.secretWriteRefusalEnvelope(
                relativePath: relativePath,
                tool: name
            )
        }
        if let sourcePath {
            switch Self.contentFromSource(sourcePath, rootPath: rootPath, tool: name) {
            case .text(let text): content = text
            case .failureEnvelope(let envelope): return envelope
            }
        }
        let existed = FileManager.default.fileExists(atPath: fileURL.path)
        if !dryRun { try await FolderToolHelpers.confirmWorkflowReplace(fileURL, path: relativePath) }
        // Document generation by extension (.xlsx / .docx / .pdf) — the
        // content is CSV/TSV/JSON rows or Markdown/HTML, not the bytes.
        if let target = FileWriteDocumentRouting.target(forExtension: fileURL.pathExtension.lowercased()) {
            let result = try await writeDocument(
                target: target,
                content: content,
                mode: mode,
                dryRun: dryRun,
                relativePath: relativePath,
                fileURL: fileURL,
                rootPath: rootPath
            )
            if !dryRun, !ToolEnvelope.isError(result) {
                await FolderToolHelpers.recordWorkflowHostWrite(fileURL, replaced: existed)
            }
            return result
        }

        if let rejected = WorkspaceWriteSafety.structuredTextWriteRejection(
            path: relativePath,
            fileExtension: fileURL.pathExtension.lowercased(),
            toolName: name
        ) {
            return rejected
        }

        let previousContent: String?
        switch WorkspaceWriteSafety.existingText(
            at: fileURL,
            relativePath: relativePath,
            toolName: name
        ) {
        case .success(let content):
            previousContent = content
        case .failureEnvelope(let envelope):
            return envelope
        }
        let proposedContent =
            mode == "append" ? (previousContent ?? "") + content : content

        let parentDir = fileURL.deletingLastPathComponent()
        let createsParentDirectories = !FileManager.default.fileExists(atPath: parentDir.path)
        var preview = WorkspaceWriteSafety.preview(
            path: relativePath,
            previousContent: previousContent,
            proposedContent: proposedContent,
            operation: name,
            dryRun: dryRun,
            overwritesExistingFile: mode != "append",
            createsParentDirectories: createsParentDirectories,
            fileURL: fileURL
        )
        if dryRun {
            return ToolEnvelope.success(
                tool: name,
                result: preview.payload,
                warnings: preview.warnings
            )
        }

        // Create parent directories if needed
        try FileManager.default.createDirectory(
            at: parentDir,
            withIntermediateDirectories: true,
            attributes: nil
        )

        // Write content
        try proposedContent.write(to: fileURL, atomically: true, encoding: .utf8)
        await FolderToolHelpers.recordWorkflowHostWrite(fileURL, replaced: existed)

        if let setId = ChatExecutionContext.currentChangeSetId {
            preview.payload["operation_id"] = setId.uuidString
        }
        preview.payload["file_reference"] = [
            "kind": "workspace_file",
            "path": relativePath,
            "exportable": false,
        ]
        preview.payload["mode"] = mode
        return ToolEnvelope.success(
            tool: name,
            result: preview.payload,
            warnings: preview.warnings
        )
    }

    /// Host-side generated-document write for a sandbox path under the
    /// `/workspace` share (combined mode and VM-only mode). Returns `nil`
    /// when the extension is not a generated document or the path is not a
    /// share path — the caller falls back to the text bridge. `dry_run`
    /// works here (unlike the bridge) because the preview is host-side.
    static func writeDocumentToWorkspaceShare(
        path: String,
        home: String,
        content: String,
        mode: String,
        dryRun: Bool,
        tool: String = "file_write"
    ) async throws -> String? {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        guard let target = FileWriteDocumentRouting.target(forExtension: ext) else { return nil }
        guard let resolved = WorkspaceShareRoute.resolveForWrite(path: path, home: home) else {
            // A generated document that the host cannot reach must never
            // fall through to the text bridge — that would write CSV or
            // Markdown bytes into a `.xlsx`/`.docx`/`.pdf`.
            return documentShareUnavailableRejection(path: path, fileExtension: ext, tool: tool)
        }
        var writer = FileWriteTool(rootPath: WorkspaceShareRoute.shareRoot)
        writer.envelopeToolName = tool
        return try await writer.writeDocument(
            target: target,
            content: content,
            mode: mode,
            dryRun: dryRun,
            relativePath: resolved.sandboxPath,
            fileURL: resolved.hostURL,
            rootPath: WorkspaceShareRoute.shareRoot,
            area: "sandbox"
        )
    }

    enum SourceContent {
        case text(String)
        case failureEnvelope(String)
    }

    /// The `content` a `source_path` supplies on the host-folder route: the
    /// UTF-8 text of an existing file under `rootPath`.
    ///
    /// `source_path` is a read, so it passes exactly the gates
    /// `FileReadTool.execute` applies to `path` on this route, in the same
    /// order: `FolderToolHelpers.resolvePath` (root confinement after
    /// `..`/absolute standardisation AND after symlink resolution, so an
    /// absolute path outside the folder, a `..` escape, or an in-folder
    /// symlink pointing out are all rejected), then
    /// `FolderToolHelpers.shouldRefuseSecret` (the combined-mode secret
    /// denylist, same `secretRefusalEnvelope`), then existence. A generated
    /// document (bytes, not text) and non-UTF-8 data are refused too. Every
    /// refusal is returned as the envelope to hand back; none is retryable as
    /// issued because the arguments must change.
    static func contentFromSource(
        _ sourcePath: String,
        rootPath: URL,
        tool: String
    ) -> SourceContent {
        let sourceURL: URL
        do {
            sourceURL = try FolderToolHelpers.resolvePath(sourcePath, rootPath: rootPath)
        } catch {
            return .failureEnvelope(
                ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "`source_path` was rejected: \(error.localizedDescription)",
                    field: "source_path",
                    expected: "a text file inside the working folder (relative path, no `..`, no symlink out of it)",
                    tool: tool,
                    retryable: false
                )
            )
        }
        if FolderToolHelpers.shouldRefuseSecret(fileURL: sourceURL) {
            return .failureEnvelope(
                FolderToolHelpers.secretRefusalEnvelope(relativePath: sourcePath, tool: tool)
            )
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDirectory),
            !isDirectory.boolValue
        else {
            return .failureEnvelope(
                ToolEnvelope.failure(
                    kind: .notFound,
                    message:
                        "`source_path` '\(sourcePath)' does not exist as a file. Write the text first (e.g. with "
                        + "`file_write` and `mode: \"append\"` for later parts), then render the document from it.",
                    field: "source_path",
                    expected: "relative path of an existing text file",
                    tool: tool
                )
            )
        }
        if let refusal = documentSourceRefusal(displayPath: sourcePath, ext: sourceURL.pathExtension.lowercased(), tool: tool) {
            return .failureEnvelope(refusal)
        }
        guard let text = try? String(contentsOf: sourceURL, encoding: .utf8) else {
            return .failureEnvelope(
                ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "`source_path` '\(sourcePath)' is not UTF-8 text, so it cannot be used as `content`.",
                    field: "source_path",
                    expected: "a UTF-8 text file",
                    tool: tool,
                    retryable: false
                )
            )
        }
        return .text(text)
    }

    /// The `content` a `source_path` supplies on the sandbox route. The
    /// source lives in the VM, so it is read by the sandbox's own reader,
    /// `SandboxReadFileTool` — the same path `file_read` takes for text under
    /// `/workspace` — which applies the VM path sanitizer (agent home or
    /// `/workspace/shared` only) and runs as the agent user. The host never
    /// opens the VirtioFS share on the model's behalf: `file_read` serves the
    /// share host-side only for documents and images, and a generated
    /// document is not a valid source anyway. `max_chars: 0` is that reader's
    /// whole-file mode (plain `cat`), so the text is never truncated. A
    /// reader failure is returned verbatim, re-attributed to this tool and
    /// the `source_path` field.
    static func contentFromSandboxSource(
        _ sourcePath: String,
        bridge: SandboxReadBridge,
        tool: String
    ) async throws -> SourceContent {
        let ext = URL(fileURLWithPath: sourcePath).pathExtension.lowercased()
        if let refusal = documentSourceRefusal(displayPath: sourcePath, ext: ext, tool: tool) {
            return .failureEnvelope(refusal)
        }
        let raw = try await sandboxBridgeReadWholeFile(bridge, path: sourcePath)
        guard !ToolEnvelope.isError(raw) else {
            return .failureEnvelope(reattributedSourceFailure(raw, tool: tool))
        }
        guard let payload = ToolEnvelope.successPayload(raw) as? [String: Any],
            let text = payload["content"] as? String
        else {
            return .failureEnvelope(
                ToolEnvelope.failure(
                    kind: .executionError,
                    message: "`source_path` '\(sourcePath)' could not be read as text from the sandbox.",
                    field: "source_path",
                    tool: tool,
                    retryable: false
                )
            )
        }
        return .text(text)
    }

    /// A generated document is bytes, not text: refuse it as a source with
    /// the text-file pivot instead of rendering ZIP/PDF bytes as Markdown.
    private static func documentSourceRefusal(displayPath: String, ext: String, tool: String) -> String? {
        guard FileWriteDocumentRouting.target(forExtension: ext) != nil else { return nil }
        return ToolEnvelope.failure(
            kind: .invalidArgs,
            message:
                "`source_path` '\(displayPath)' is a generated .\(ext) document, not text. Point `source_path` at the "
                + "Markdown/HTML/CSV file the document should be built from, or read the document with `file_read` "
                + "and pass its text as `content`.",
            field: "source_path",
            expected: "a text file (Markdown, HTML, CSV/TSV, JSON)",
            tool: tool,
            retryable: false
        )
    }

    /// A failure envelope from the sandbox reader, re-labelled with this
    /// tool's name and the `source_path` field; kind, message and
    /// retryability are the reader's own.
    private static func reattributedSourceFailure(_ raw: String, tool: String) -> String {
        guard let data = raw.data(using: .utf8),
            var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return raw }
        object["tool"] = tool
        object["field"] = "source_path"
        // A sanitizer/argument rejection is deterministic for these
        // arguments (same rule as the host route): the path must change.
        if object["kind"] as? String == ToolEnvelope.Kind.invalidArgs.rawValue {
            object["retryable"] = false
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject: object, options: .osaurusCanonical),
            let result = String(data: encoded, encoding: .utf8)
        else { return raw }
        return result
    }

    /// `content` parsed as a `file_edit` operations array: a JSON array
    /// (optionally wrapped as `{"operations": [...]}`) whose every element
    /// is an object with a string `op` that the document editors know.
    /// Anything else — including a bare array of rows for `.xlsx` — is nil.
    static func fileEditOperationsPayload(_ content: String) -> [[String: Any]]? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("[") || trimmed.hasPrefix("{"),
            let data = trimmed.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data)
        else { return nil }
        let list: [[String: Any]]?
        if let array = object as? [[String: Any]] {
            list = array
        } else if let dict = object as? [String: Any], dict.count == 1 {
            list = dict["operations"] as? [[String: Any]]
        } else {
            list = nil
        }
        guard let list, !list.isEmpty else { return nil }
        let known = Set(DocumentEditService.allOperationNames)
        guard list.allSatisfy({ ($0["op"] as? String).map(known.contains) == true }) else { return nil }
        return list
    }

    static func compactJSON(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: .osaurusCanonical),
            let text = String(data: data, encoding: .utf8)
        else { return "[…]" }
        return text.count > 400 ? String(text.prefix(400)) + "…" : text
    }

    /// Rejection for a generated-document write whose sandbox path the host
    /// cannot serve (outside `/workspace`, rejected by the sanitizer, or the
    /// share root is missing). Names the working alternatives instead of
    /// letting text bytes land in a document extension.
    static func documentShareUnavailableRejection(
        path: String,
        fileExtension ext: String,
        tool: String
    ) -> String {
        ToolEnvelope.failure(
            kind: .rejected,
            message:
                "Refused to write '\(path)': .\(ext) documents are generated host-side and this path is not "
                + "under the `\(WorkspaceShareRoute.mountPoint)` share the host can reach. Write the document "
                + "under your sandbox home or `\(WorkspaceShareRoute.mountPoint)/shared`, or write the same "
                + "content as Markdown/CSV text here.",
            field: "path",
            expected: "a `.\(ext)` path under `\(WorkspaceShareRoute.mountPoint)/...`, or a text extension",
            tool: tool,
            retryable: false,
            metadata: ["extension": ext]
        )
    }

    /// Generated-document route for `.xlsx` / `.docx` / `.pdf`. Builds the
    /// document from the model's text and previews it on `dry_run`. The
    /// file history journal snapshots the previous bytes, so `file_undo`
    /// restores an overwritten package exactly.
    private func writeDocument(
        target: FileWriteDocumentRouting.Target,
        content: String,
        mode: String,
        dryRun: Bool,
        relativePath: String,
        fileURL: URL,
        rootPath: URL,
        area: String = "workspace"
    ) async throws -> String {
        let name = envelopeToolName ?? self.name
        let ext = target.rawValue
        if mode == "append" {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    "`mode: \"append\"` is not supported for generated .\(ext) documents — the file is rendered "
                    + "as a whole. Read the current content with `file_read`, then call file_write once with the "
                    + "complete new content (\(target.contentHint); any length), or assemble the text in a workspace "
                    + "file first and render the document from it with `source_path`.",
                field: "mode",
                expected: "omit `mode` (or `overwrite`) for .\(ext); documents are regenerated whole",
                tool: name,
                retryable: false
            )
        }

        // `content` that is a `file_edit` operations array (`[{"op":
        // "fill_form", …}]`) is an edit request typed into the wrong tool,
        // not a document body. Rendering it would overwrite the document
        // (a filled PDF form became one line of JSON text — Raptor no-think
        // `fill-pdf-form-in-place`, twice in one run), so it is refused
        // with the exact call to make instead.
        if let operations = Self.fileEditOperationsPayload(content) {
            let opNames = operations.compactMap { $0["op"] as? String }
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    "`content` is a list of `file_edit` operations (\(opNames.joined(separator: ", "))), not a document body — writing it would replace '\(relativePath)' with that JSON as text. "
                    + "Call `file_edit` with {\"path\": \"\(relativePath)\", \"operations\": \(Self.compactJSON(operations))} instead; the file was not changed.",
                field: "content",
                expected: target.contentHint,
                tool: name,
                retryable: false,
                metadata: [
                    "extension": ext,
                    "retry_with_tool": "file_edit",
                    "retry_with": ["path": relativePath, "operations": operations],
                ]
            )
        }

        // Replacing an existing workbook regenerates it from rows (values and formulas only). If the
        // workbook carries anything else, that would silently drop it, so refuse (file untouched) and name
        // the in-place edit that keeps it. A workbook with plain values only (every one file_write itself
        // generates) can still be regenerated.
        if target == .xlsx, FileManager.default.fileExists(atPath: fileURL.path),
            let existing = try? Data(contentsOf: fileURL)
        {
            let lost = XLSXPreservation.featuresLostByRegeneration(existing)
            if !lost.isEmpty {
                // Host file_write points at file_edit; the VM-only sandbox_write_file takes `operations` itself.
                let editTool = name == "file_write" ? "file_edit" : name
                let operations = DocumentEditService.operationNames(for: "xlsx").joined(separator: ", ")
                // `invalid_args`, not `rejected`: this is a wrong-tool correction the model must get to act on in
                // the same turn. The chat loop ends the turn on `rejected` (policy/security refusals), which left
                // the user's change undone (live: the model never got to call file_edit).
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message:
                        "'\(relativePath)' already exists and has \(lost.joined(separator: ", ")). \(name) rebuilds a "
                        + "workbook from rows (values and formulas only), so replacing it would drop all of that. Edit it in "
                        + "place with `\(editTool)` `operations` instead, which keeps everything else, e.g. {\"path\": \"\(relativePath)\", "
                        + "\"operations\": [{\"op\": \"set_cells\", \"cells\": {\"B2\": 42, \"C2\": \"=SUM(B2:B9)\"}}]} "
                        + "(first sheet unless `sheet` is given; operations: \(operations)). "
                        + "To create a separate workbook, write to a new path. The file was not changed.",
                    field: "path",
                    expected: "\(editTool) operations for an existing workbook, or a new .xlsx path",
                    tool: name,
                    retryable: false,
                    metadata: [
                        "extension": ext,
                        "retry_with_tool": editTool,
                        "features_preserved_by_edit": lost,
                    ]
                )
            }
        }

        let plan: FileWriteDocumentRouting.Plan
        do {
            plan = try FileWriteDocumentRouting.plan(
                target: target,
                content: content,
                filename: fileURL.lastPathComponent
            )
        } catch let error as FileWriteDocumentRouting.RoutingError {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Cannot build the .\(ext) document from `content`: \(error.localizedDescription)",
                field: "content",
                expected: target.contentHint,
                tool: name,
                retryable: false,
                metadata: ["extension": ext]
            )
        }

        let existed = FileManager.default.fileExists(atPath: fileURL.path)
        let parentDir = fileURL.deletingLastPathComponent()
        let createsParentDirectories = !FileManager.default.fileExists(atPath: parentDir.path)

        var payload: [String: Any] = [
            "path": relativePath,
            "format": ext,
            "action": existed ? "overwrite" : "create",
            "input": plan.summary["input"] ?? "",
        ]
        for (key, value) in plan.summary where key != "input" {
            payload[key] = value
        }
        var warnings: [String] = []
        if existed {
            // Only promise an undo when this call is inside a journal capture
            // and the turn can call `file_undo` (sandbox mode hides it).
            let canUndo =
                ChatExecutionContext.currentChangeSetId != nil
                && (ChatExecutionContext.toolExecutionScope?.permits("file_undo") ?? true)
            warnings.append(
                canUndo
                    ? "Overwrites the existing .\(ext) at '\(relativePath)' (previous bytes are captured for `file_undo`)."
                    : "Overwrites the existing .\(ext) at '\(relativePath)'."
            )
        }
        if createsParentDirectories {
            warnings.append("Creates missing parent directories for '\(relativePath)'.")
        }

        if dryRun {
            payload["kind"] = "document_write_preview"
            payload["dry_run"] = true
            payload["applied"] = false
            payload["note"] =
                "Preview only — nothing was written. Call again without `dry_run` to generate the .\(ext)."
            return ToolEnvelope.success(tool: name, result: payload, warnings: warnings.isEmpty ? nil : warnings)
        }

        let written: FileWriteDocumentRouting.Written
        do {
            written = try await FileWriteDocumentRouting.write(plan, to: fileURL, registry: documentRegistry)
        } catch let error as FileWriteDocumentRouting.RoutingError {
            return ToolEnvelope.failure(
                kind: .executionError,
                message: "Failed to generate '\(relativePath)': \(error.localizedDescription)",
                tool: name,
                retryable: false,
                metadata: ["extension": ext]
            )
        } catch let error as WorkbookWorkflowError {
            return ToolEnvelope.failure(
                kind: .executionError,
                message: "Failed to generate '\(relativePath)': \(error.localizedDescription)",
                tool: name,
                retryable: false,
                metadata: ["extension": ext]
            )
        } catch let error as DocumentAdapterError {
            return ToolEnvelope.failure(
                kind: .executionError,
                message: "Failed to generate '\(relativePath)': \(error.localizedDescription)",
                tool: name,
                retryable: false,
                metadata: ["extension": ext]
            )
        }

        if let setId = ChatExecutionContext.currentChangeSetId {
            payload["operation_id"] = setId.uuidString
        }

        payload["kind"] = "document_write_result"
        payload["applied"] = true
        payload["bytes_written"] = written.bytesWritten
        for (key, value) in written.extra {
            payload[key] = value
        }
        payload["file_reference"] = [
            "kind": area == "sandbox" ? "sandbox_file" : "workspace_file",
            "path": relativePath,
            "exportable": true,
        ]
        payload["area"] = area
        payload["verification"] =
            "Generated .\(ext). Open it with `file_read` to confirm the content reads back as intended."
        if let hint = await Self.shareHint() {
            payload["share_hint"] = hint
        }
        return ToolEnvelope.success(tool: name, result: payload, warnings: warnings.isEmpty ? nil : warnings)
    }

    /// Name `share_artifact` only as this request can reach it: callable,
    /// deferred behind `capabilities` (code-only workspace), or not at all
    /// when artifacts are off for the agent.
    static func shareHint() async -> String? {
        let base = "To surface this document as a clickable card in chat, "
        guard let scope = ChatExecutionContext.toolExecutionScope else {
            return base + "call `share_artifact` with this path."
        }
        if scope.permits("share_artifact") {
            return base + "call `share_artifact` with this path."
        }
        let agentId = ChatExecutionContext.currentAgentId
        let loadable = await MainActor.run {
            ToolRegistry.shared.isWorkspaceDeferredLoadableBuiltIn("share_artifact", agentId: agentId)
        }
        guard loadable else { return nil }
        return base + "load `tool/share_artifact` with `capabilities` `ids`, then call it with this path."
    }
}

// MARK: - Coding Tools
//
// `file_move`, `file_copy`, `file_delete`, `dir_create` were dropped in
// favour of `shell_run` (`mv`, `cp`, `rm`, `mkdir`) so the model has one
// tool to learn for filesystem mutations rather than four. Removal also
// trims the schema by ~1KB tokens per turn.

// MARK: File Edit Tool

struct FileEditTool: OsaurusTool, PermissionedTool {
    let name = "file_edit"
    let description =
        "Edit a file by replacing specific text — always pass `path` (that exact key) as the FIRST argument. "
        + "`old_string` must uniquely match exactly one "
        + "location in the file — include surrounding context lines if needed to ensure uniqueness. "
        + "Copy the RAW file text only: never include the `N|` line-number prefixes shown in "
        + "`file_read` output. Small drift is tolerated when the match stays unique — indentation, tabs vs spaces, "
        + "blank-line count, curly vs straight quotes — and the result reports `match_strategy` (\"exact\" when it "
        + "matched byte-for-byte); the file's own whitespace is kept for unchanged lines. "
        + "Fails if `old_string` is not found or matches multiple locations. "
        + "For repeated occurrences of the same text pass `replace_all: true` to replace every one. "
        + "For many distinct replacements pass `edits`: an array of {old_string, new_string} applied "
        + "atomically in one call — if any edit fails to match, nothing is written. Prefer one `edits` "
        + "call over many single-edit calls; for large pattern rewrites consider `shell_run` with `sed`. "
        + "Documents (.docx/.xlsx/.pptx/.pdf) are edited in place with `operations` (formatting, styles, media and "
        + "untouched content are kept): call `file_read` with `mode: \"structure\"` first to get paragraph numbers, "
        + "cell refs, slides/shapes, or pages; on .docx/.pptx a plain old_string/new_string also works (text is "
        + "matched across formatting runs; on .docx each line of a multi-line old_string is one paragraph and each "
        + "line of new_string becomes a paragraph, with `## Heading` / `- bullet` lines styled like `file_write` "
        + "Markdown — leading bullets/numbers are list formatting, not text). Other document types (.doc/.xls/.odt/…) are read with `file_read` and "
        + "regenerated with `file_write`. "
        + "For runnable code, verify the result before claiming it works; a truncated diff is only a shortened review preview, not a partial edit. "
        + "Pass `dry_run: true` to preview the diff without modifying the file. "
        + "Example: {\"path\": \"config.py\", \"old_string\": \"debug = True\", \"new_string\": \"debug = False\"}"
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "path": .object([
                "type": .string("string"),
                "description": .string("Relative path to the file"),
            ]),
            "old_string": .object([
                "type": .string("string"),
                "description": .string(
                    "The exact text to find and replace (must uniquely match one location in the file unless `replace_all` is true). Required unless `edits` is provided."
                ),
            ]),
            "new_string": .object([
                "type": .string("string"),
                "description": .string(
                    "The replacement text. Required unless `edits` is provided."
                ),
            ]),
            "replace_all": .object([
                "type": .string("boolean"),
                "description": .string(
                    "Replace every occurrence of `old_string` (or of each edit's `old_string` when `edits` is used) instead of requiring a unique match (default: false)"
                ),
            ]),
            "edits": .object([
                "type": .string("array"),
                "description": .string(
                    "Batch form: an array of {old_string, new_string} objects applied in order and atomically — if any edit fails, no change is written. Use instead of top-level `old_string`/`new_string` for multiple distinct replacements."
                ),
                "items": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "old_string": .object(["type": .string("string")]),
                        "new_string": .object(["type": .string("string")]),
                    ]),
                    "required": .array([.string("old_string"), .string("new_string")]),
                ]),
            ]),
            "operations": .object([
                "type": .string("array"),
                "description": .string(
                    "Document edits for .docx/.xlsx/.pptx/.pdf, applied in order and atomically (all or nothing), each {\"op\": name, …}; `op` may be left out when the keys name a content edit (e.g. {old_string, new_string} or {cells}). "
                        + "`sheet`, `slide`, `cells`, `page` and every other operation key go INSIDE the operation object, never at the top level of the call. "
                        + ".docx: replace_text {old_string, new_string, replace_all?}, insert_paragraph {text, after|before, style?}, delete_paragraph {index}, "
                        + "set_table_cell {table, row, column, text}, append_markdown {markdown}. "
                        + "Example: {\"path\": \"brief.docx\", \"operations\": [{\"op\": \"replace_text\", \"old_string\": \"Q3\", \"new_string\": \"Q4\", \"replace_all\": true}]}. "
                        + ".xlsx: set_cells {sheet?, cells: {\"B3\": 42, \"C3\": \"=SUM(B1:B2)\", \"D3\": null}}, insert_rows / delete_rows {sheet?, at, count?}, "
                        + "add_sheet {name}, rename_sheet {sheet, name}, delete_sheet {sheet}. "
                        + "Example: {\"path\": \"q3.xlsx\", \"operations\": [{\"op\": \"set_cells\", \"sheet\": \"Summary\", \"cells\": {\"B2\": 1200, \"B3\": \"=B2*1.1\"}}]}. "
                        + ".pptx: replace_text {old_string, new_string, replace_all?, slide?}, set_slide_text {slide, shape: title|subtitle|body|number, text}, "
                        + "duplicate_slide {slide}, delete_slide {slide}, reorder_slides {order}. "
                        + "Example: {\"path\": \"deck.pptx\", \"operations\": [{\"op\": \"set_slide_text\", \"slide\": 2, \"shape\": \"title\", \"text\": \"Roadmap\"}]}. "
                        + ".pdf: delete_pages {pages}, reorder_pages {order}, rotate_pages {pages?, degrees}, merge {files}, fill_form {fields: {\"Name\": \"Ada\", \"Agree\": true, \"Plan\": \"Pro\"}} (`file_read` mode \"structure\" lists form_fields with types and options), "
                        + "add_text {page, text, x?, y?}, add_note {page, text}, highlight {text, page?}. "
                        + "Example: {\"path\": \"intake.pdf\", \"operations\": [{\"op\": \"fill_form\", \"fields\": {\"Name\": \"Ada Lovelace\", \"Agree\": true}}]}. Numbers are 1-based."
                ),
                // Free-form on purpose — see
                // `DocumentEditService.operationItemSchema` for the
                // constrained-decoder evidence.
                "items": DocumentEditService.operationItemSchema,
            ]),
            "dry_run": .object([
                "type": .string("boolean"),
                "description": .string(
                    "Preview the edit and diff without modifying the filesystem (default: false)"
                ),
            ]),
        ]),
        "required": .array([.string("path")]),
    ])

    var requirements: [String] { [] }
    var defaultPermissionPolicy: ToolPermissionPolicy { .auto }
    var mutatesHostFolder: Bool { true }
    /// `old_string` must precede `new_string` on the wire — see
    /// `ToolWirePropertyOrder` for the constrained-decoder evidence.
    var parameterOrder: [String]? {
        ["path", "old_string", "new_string", "replace_all", "edits", "operations", "dry_run"]
    }
    var preservedEmptyStringArguments: Set<String> { ["new_string"] }

    func declaredMutationTargets(argumentsJSON: String) -> [String]? {
        FileChangeCapture.declaredPaths(argumentsJSON, keys: ["path"])
    }

    /// Keys models put at the top level that belong inside an `operations`
    /// entry, with the operation they usually mean. Guidance only.
    static let operationKeyHints: [String: String] = [
        "sheet": "{\"op\": \"set_cells\", \"sheet\": \"Q3\", \"cells\": {\"B2\": 42}}",
        "cells": "{\"op\": \"set_cells\", \"cells\": {\"B2\": 42}}",
        "slide": "{\"op\": \"replace_text\", \"slide\": 3, \"old_string\": \"old\", \"new_string\": \"new\"}",
        "shape": "{\"op\": \"set_slide_text\", \"slide\": 2, \"shape\": \"title\", \"text\": \"…\"}",
        "page": "{\"op\": \"add_note\", \"page\": 1, \"text\": \"…\"}",
        "pages": "{\"op\": \"delete_pages\", \"pages\": [3]}",
        "op": "{\"op\": \"replace_text\", \"old_string\": \"old\", \"new_string\": \"new\"}",
        "text": "{\"op\": \"insert_paragraph\", \"text\": \"…\", \"after\": 3}",
        "markdown": "{\"op\": \"append_markdown\", \"markdown\": \"…\"}",
        "fields": "{\"op\": \"fill_form\", \"fields\": {\"Name\": \"…\"}}",
        "order": "{\"op\": \"reorder_slides\", \"order\": [2, 1, 3]}",
    ]

    func argumentHint(_ property: String) -> String? {
        guard let example = Self.operationKeyHints[property] else { return nil }
        var hint = "`\(property)` belongs inside an `operations` entry: {\"path\": \"…\", \"operations\": [\(example)]}."
        if property == "slide" || property == "sheet" || property == "page" {
            hint += " A plain text swap needs no `\(property)`: top-level `old_string`/`new_string` searches the whole document."
        }
        return hint
    }

    /// Three narrowly documented Raptor-0.6-4B shapes are repaired before
    /// the shared schema validator runs (nothing else about the payload
    /// changes, and the public schema stays strict):
    ///
    /// 1. `edits` / `operations` sent as a JSON **string** (`"edits":
    ///    "[{…}]"`, `edit-docx-in-place`) is decoded so the entries can be
    ///    read below; the shared coercer would decode it later anyway.
    /// 2. A missing top-level `path` whose value every entry carries
    ///    identically (`{"edits": [{"path": "memo.docx", …}, {"path":
    ///    "memo.docx", …}]}`, `edit-docx-in-place` ×3 and
    ///    `fill-pdf-form-in-place` ×2) is hoisted; entries that disagree, or
    ///    a call with no `path` anywhere, still get "Missing required
    ///    property: path".
    /// 3. Document operations under `edits` (`{"edits": [{"op": "set_cells",
    ///    …}]}`, `edit-xlsx-in-place`, `document-drafting-revisions`) move to
    ///    `operations`: `edits.items` requires `old_string`, so the validator
    ///    would otherwise reject them and the model re-guesses shapes. Only an
    ///    array in which at least one entry carries a known document `op`
    ///    moves (text-file batches never do); `{old_string, new_string}`
    ///    entries in the same array become `replace_text` (top-level
    ///    `replace_all` carries over), and a real `operations` array wins.
    func normalizeArgumentsBeforeValidation(_ argumentsJSON: String) -> String {
        Self.normalizingEditShapes(argumentsJSON)
    }

    static func normalizingEditShapes(_ argumentsJSON: String) -> String {
        guard let data = argumentsJSON.data(using: .utf8),
            var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return argumentsJSON }
        var changed = false

        // 1. String-encoded arrays.
        for key in ["edits", "operations"] {
            guard let encoded = object[key] as? String,
                let bytes = encoded.data(using: .utf8),
                let decoded = try? JSONSerialization.jsonObject(with: bytes) as? [[String: Any]]
            else { continue }
            object[key] = decoded
            changed = true
        }

        // 2. `path` carried by every entry instead of the call. The same
        //    resolution lives in `AgentTaskState.sharedEntryPath`, so the
        //    loop's mutation bookkeeping (which sees the raw call) targets
        //    the same file.
        let topPath = (object["path"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        if topPath.isEmpty, let shared = AgentTaskState.sharedEntryPath(object) {
            object["path"] = shared
            for key in ["edits", "operations"] {
                guard let entries = object[key] as? [[String: Any]] else { continue }
                object[key] = entries.map { entry -> [String: Any] in
                    guard let own = entry["path"] as? String,
                        AgentTaskState.canonicalPath(own.trimmingCharacters(in: .whitespaces)) == AgentTaskState.canonicalPath(shared)
                    else { return entry }
                    var stripped = entry
                    stripped.removeValue(forKey: "path")
                    return stripped
                }
            }
            changed = true
        }

        // 3. Document operations under `edits`.
        if let edits = object["edits"] as? [[String: Any]], !edits.isEmpty {
            let known = Set(DocumentEditService.allOperationNames)
            func isOperation(_ entry: [String: Any]) -> Bool {
                guard let op = entry["op"] as? String else { return false }
                return known.contains(op)
            }
            func isPair(_ entry: [String: Any]) -> Bool {
                entry["op"] == nil && entry["old_string"] is String && entry["new_string"] is String
            }
            let hasRealOperations = object["operations"].map { !isContentFree($0) } ?? false
            if !hasRealOperations, edits.contains(where: isOperation), edits.allSatisfy({ isOperation($0) || isPair($0) }) {
                let replaceAll = ArgumentCoercion.bool(object["replace_all"]) ?? false
                object["operations"] = edits.map { entry -> [String: Any] in
                    if isOperation(entry) { return entry }
                    var op = entry
                    op["op"] = "replace_text"
                    if replaceAll, op["all"] == nil, op["replace_all"] == nil { op["all"] = true }
                    return op
                }
                object.removeValue(forKey: "edits")
                changed = true
            }
        }

        guard changed,
            let cleaned = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
            let text = String(data: cleaned, encoding: .utf8)
        else { return argumentsJSON }
        return text
    }

    /// Cap on `edits` entries per call so a runaway batch can't produce an
    /// unreviewably large atomic change.
    static let maxBatchEdits = 100

    private let fixedRootPath: URL?

    init(rootPath: URL? = nil) {
        self.fixedRootPath = rootPath
    }

    /// Constrained decoders that walk the schema in declared order emit
    /// optional collection keys as empty fillers when the model has nothing
    /// to put in them (`"operations": []` next to a real `edits` batch, 5/5
    /// on xAI grok-4.3; the same shape as the `"description": ""` fillers
    /// `SchemaValidator.coerceArguments` already tolerates). An empty array,
    /// `null` or `""` under `edits` / `operations` carries no intent, so it
    /// is dropped whenever another edit form is present instead of being
    /// rejected as "operations on a text file". A request that carries
    /// *only* a filler still reaches the pointed non-empty-array error.
    /// Fillers are content-free values: `null`, `""`, `[]`, `{}`, and
    /// containers holding only such values (`[{}]`, `[{"op": ""}]` — the
    /// same decoders also pad the array with an empty object once they have
    /// opened it).
    static func droppingEditFormFillers(_ args: [String: Any]) -> [String: Any] {
        func isFiller(_ value: Any?) -> Bool {
            guard let value else { return false }
            return Self.isContentFree(value)
        }
        let editForms = ["edits", "operations"]
        let fillers = editForms.filter { isFiller(args[$0]) }
        guard !fillers.isEmpty else { return args }
        let hasOtherForm =
            args["old_string"] != nil
            || editForms.contains { args[$0] != nil && !isFiller(args[$0]) }
        guard hasOtherForm else { return args }
        var cleaned = args
        for key in fillers { cleaned.removeValue(forKey: key) }
        return cleaned
    }

    /// `null`, `""`, and arrays/objects (recursively) made only of those.
    /// Numbers and booleans are content.
    static func isContentFree(_ value: Any) -> Bool {
        if value is NSNull { return true }
        if let string = value as? String { return string.isEmpty }
        if let array = value as? [Any] { return array.allSatisfy(isContentFree) }
        if let object = value as? [String: Any] { return object.values.allSatisfy(isContentFree) }
        return false
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let rawArgs) = argsReq else { return argsReq.failureEnvelope ?? "" }
        let args = Self.droppingEditFormFillers(rawArgs)

        let pathReq = requireString(
            args,
            "path",
            expected: "relative path under the working folder (e.g. `src/app.py`)",
            tool: name
        )
        guard case .value(let relativePath) = pathReq else {
            return pathReq.failureEnvelope ?? ""
        }

        let dryRun = coerceBool(args["dry_run"]) ?? false
        let replaceAll = coerceBool(args["replace_all"]) ?? false

        let documentExtension = URL(fileURLWithPath: relativePath).pathExtension.lowercased()
        if DocumentEditService.isEditable(documentExtension) {
            return try await editDocument(
                args: args, relativePath: relativePath, ext: documentExtension,
                dryRun: dryRun, replaceAll: replaceAll)
        }
        if args["operations"] != nil {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    "`operations` edits .docx, .xlsx, .pptx and .pdf documents. For this file use `old_string`/`new_string` (or `edits`).",
                field: "operations",
                expected: "old_string/new_string for text files",
                tool: name
            )
        }

        // Resolve the requested edits: either the batch `edits` array or the
        // single `old_string`/`new_string` pair. Both funnel into one ordered
        // list so the apply loop below has a single shape.
        let requestedEdits: [(old: String, new: String)]
        let isBatch = args["edits"] != nil
        switch parseRequestedEdits(args, tool: name) {
        case .success(let edits): requestedEdits = edits
        case .failureEnvelope(let envelope): return envelope
        }

        // Writable combined mode: an absolute `/workspace/...` path is the
        // Linux sandbox — route to the sandbox writer's in-place edit
        // branch (`old_string`/`edits` present selects it), mirroring
        // `file_read`. The sandbox writer reads the file back through the
        // bridge and applies the same `applyEdits` matcher host-side, so
        // batches, `replace_all`, `dry_run` and the tolerance cascade behave
        // identically on both routes.
        if combinedFileRoute(path: relativePath) == .sandbox,
            let bridge = ChatExecutionContext.sandboxReadBridge
        {
            // Documents are never text-edited on the sandbox route: the
            // pivot is read (extracted) -> change the text -> regenerate whole.
            if let rejected = WorkspaceWriteSafety.documentEditRejection(
                path: relativePath,
                fileExtension: URL(fileURLWithPath: relativePath).pathExtension.lowercased(),
                toolName: name,
                regenerateHint:
                    "regenerate the whole document with `file_write` (`.docx`/`.pdf` from Markdown or HTML, `.xlsx` from CSV/TSV or JSON rows, `.pptx` from Markdown)."
            ) {
                return rejected
            }
            var forwarded: [String: Any] = ["path": relativePath]
            if isBatch {
                forwarded["edits"] = requestedEdits.map { ["old_string": $0.old, "new_string": $0.new] }
            } else {
                forwarded["old_string"] = requestedEdits[0].old
                forwarded["new_string"] = requestedEdits[0].new
            }
            if replaceAll { forwarded["replace_all"] = true }
            if dryRun { forwarded["dry_run"] = true }
            return try await sandboxBridgeWrite(bridge, tool: name, args: forwarded)
        }

        guard let rootPath = FolderToolHelpers.resolveRoot(fixed: fixedRootPath) else {
            return FolderToolHelpers.noActiveFolderEnvelope(tool: name)
        }
        let fileURL = try FolderToolHelpers.resolvePath(relativePath, rootPath: rootPath, intent: .write)
        // Same secret-write gate as `file_write` — the denylist must not be
        // bypassable by switching to the edit tool.
        if FolderToolHelpers.shouldRefuseSecret(fileURL: fileURL) {
            return FolderToolHelpers.secretWriteRefusalEnvelope(
                relativePath: relativePath,
                tool: name
            )
        }
        if let rejected = WorkspaceWriteSafety.documentEditRejection(
            path: relativePath,
            fileExtension: fileURL.pathExtension.lowercased(),
            toolName: name,
            regenerateHint:
                "regenerate the whole document with `file_write` (`.docx`/`.pdf` from Markdown or HTML, `.xlsx` from CSV/TSV or JSON rows, `.pptx` from Markdown)."
        ) {
            return rejected
        }

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw FolderToolError.fileNotFound(relativePath)
        }

        // Capture pre-edit contents for the operation log (undo support).
        let originalContent: String
        switch WorkspaceWriteSafety.existingText(
            at: fileURL,
            relativePath: relativePath,
            toolName: name
        ) {
        case .success(let content):
            originalContent = content ?? ""
        case .failureEnvelope(let envelope):
            return envelope
        }
        // Apply every requested edit in order against the evolving content.
        // Atomic by construction: content only reaches the filesystem after
        // the whole loop succeeds, so a failing edit means nothing changed.
        let applied: Self.AppliedEdits
        switch Self.applyEdits(
            requestedEdits, to: originalContent, replaceAll: replaceAll, isBatch: isBatch,
            relativePath: relativePath, tool: name
        ) {
        case .success(let result): applied = result
        case .failureEnvelope(let envelope): return envelope
        }
        let content = applied.content
        var preview = WorkspaceWriteSafety.preview(
            path: relativePath,
            previousContent: originalContent,
            proposedContent: content,
            operation: name,
            dryRun: dryRun,
            overwritesExistingFile: false,
            createsParentDirectories: false,
            fileURL: fileURL
        )
        preview.payload["replacements"] = applied.perEditReplacements.reduce(0, +)
        preview.payload["match_strategy"] = applied.overallStrategy.rawValue
        preview.payload["matched_lines"] = applied.matchedLineLabels
        if isBatch {
            preview.payload["edits_applied"] = applied.perEditReplacements
            preview.payload["edit_strategies"] = applied.perEditStrategies.map(\.rawValue)
        }
        preview.warnings.append(contentsOf: applied.warnings)
        if dryRun {
            // Unmissable not-applied signal: observed live, a model read a
            // dry-run preview as completion and told the user "all 3
            // occurrences replaced" while the file was untouched.
            var dryRunWarnings = preview.warnings
            dryRunWarnings.append(
                "PREVIEW ONLY - nothing was written. The file is unchanged. "
                    + "Repeat the same call WITHOUT dry_run to apply the edit."
            )
            return ToolEnvelope.success(
                tool: name,
                result: preview.payload,
                warnings: dryRunWarnings
            )
        }
        try await FolderToolHelpers.confirmWorkflowReplace(fileURL, path: relativePath)
        try content.write(to: fileURL, atomically: true, encoding: .utf8)
        await FolderToolHelpers.recordWorkflowHostWrite(fileURL, replaced: true)

        if let setId = ChatExecutionContext.currentChangeSetId {
            preview.payload["operation_id"] = setId.uuidString
        }
        preview.payload["file_reference"] = [
            "kind": "workspace_file",
            "path": relativePath,
            "exportable": false,
        ]

        return ToolEnvelope.success(
            tool: name,
            result: preview.payload,
            warnings: preview.warnings
        )
    }

    /// In-place document edit: explicit `operations`, or old/new text
    /// mapped onto run-aware `replace_text` for .docx/.pptx. Validated in a
    /// staged copy before the original is swapped (see DocumentEditService).
    private func editDocument(
        args: [String: Any],
        relativePath: String,
        ext: String,
        dryRun: Bool,
        replaceAll: Bool
    ) async throws -> String {
        if combinedFileRoute(path: relativePath) == .sandbox, let bridge = ChatExecutionContext.sandboxReadBridge {
            return try await Self.editDocumentInWorkspaceShare(
                path: relativePath, home: bridge.home, args: args, ext: ext,
                dryRun: dryRun, replaceAll: replaceAll, tool: name)
        }
        guard let rootPath = FolderToolHelpers.resolveRoot(fixed: fixedRootPath) else {
            return FolderToolHelpers.noActiveFolderEnvelope(tool: name)
        }
        let fileURL = try FolderToolHelpers.resolvePath(relativePath, rootPath: rootPath, intent: .write)
        if !dryRun { try await FolderToolHelpers.confirmWorkflowReplace(fileURL, path: relativePath) }
        let result = try await Self.editDocument(
            at: fileURL,
            relativePath: relativePath,
            resolveOperand: { try FolderToolHelpers.resolvePath($0, rootPath: rootPath) },
            args: args, ext: ext, dryRun: dryRun, replaceAll: replaceAll, tool: name)
        if !dryRun, !ToolEnvelope.isError(result) {
            await FolderToolHelpers.recordWorkflowHostWrite(fileURL, replaced: true)
        }
        return result
    }

    /// In-place document edit of a `/workspace/...` path. The share is a host
    /// directory (file_write generates sandbox documents into it the same
    /// way), so the document is edited there rather than regenerated, which
    /// would drop a workbook's formatting and layout. Used by `file_edit`
    /// and by the VM-only `sandbox_write_file` (`operations`).
    static func editDocumentInWorkspaceShare(
        path: String,
        home: String,
        args: [String: Any],
        ext: String,
        dryRun: Bool,
        replaceAll: Bool,
        tool: String
    ) async throws -> String {
        guard let resolved = WorkspaceShareRoute.resolveForWrite(path: path, home: home) else {
            return ToolEnvelope.failure(
                kind: .rejected,
                message:
                    "'\(path)' isn't a document under the `/workspace` share, so it can't be edited in place. "
                    + "Pass a path under your sandbox home (e.g. `/workspace/agents/<you>/file.\(ext)`).",
                field: "path",
                expected: "a `/workspace/...` document path",
                tool: tool,
                retryable: false
            )
        }
        return try await editDocument(
            at: resolved.hostURL,
            relativePath: resolved.sandboxPath,
            resolveOperand: { operand in
                guard let absolute = WorkspaceShareRoute.absoluteSandboxPath(operand, home: home) else {
                    throw FolderToolError.invalidArguments(
                        "'\(operand)' is outside your sandbox home and `\(SandboxAgentPathScope.sharedMountPath)`."
                    )
                }
                return try WorkspaceShareRoute.hostURL(forSandboxPath: absolute, home: home)
            },
            args: args, ext: ext, dryRun: dryRun, replaceAll: replaceAll, tool: tool)
    }

    private static func editDocument(
        at fileURL: URL,
        relativePath: String,
        resolveOperand: @escaping (String) throws -> URL,
        args: [String: Any],
        ext: String,
        dryRun: Bool,
        replaceAll: Bool,
        tool: String
    ) async throws -> String {
        if FolderToolHelpers.shouldRefuseSecret(fileURL: fileURL) {
            return FolderToolHelpers.secretWriteRefusalEnvelope(relativePath: relativePath, tool: tool)
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw FolderToolError.fileNotFound(relativePath)
        }

        let operations: [[String: Any]]
        if let raw = args["operations"] {
            guard let list = raw as? [[String: Any]], !list.isEmpty else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "`operations` must be a non-empty array of {\"op\": …} objects.",
                    field: "operations",
                    expected: "array of operation objects",
                    tool: tool
                )
            }
            operations = list
        } else if args["old_string"] != nil || args["edits"] != nil {
            guard ext == "docx" || ext == "pptx" else {
                let hint =
                    ext == "pdf"
                    ? "PDF body text can't be rewritten in place, and overwriting the PDF with `file_write` would drop its layout, images, form fields and signatures. Use `operations` to add a text box (`add_text`), a note or a highlight, fill forms, or delete/reorder/rotate pages; or edit the source document and export it to a new file name."
                    : "Use `operations` with `set_cells` (e.g. {\"op\": \"set_cells\", \"cells\": {\"B3\": 42}}); `file_read` with `mode: \"structure\"` lists the cells."
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "old_string/new_string text edits aren't supported for .\(ext). \(hint)",
                    field: "old_string",
                    expected: "`operations` for .\(ext)",
                    tool: tool
                )
            }
            // An empty `old_string` with text in `new_string` is an insert,
            // which `replace_text` can't anchor; name the operations that can.
            let insertHint =
                ext == "docx"
                ? " To add text without replacing any, use `operations`: {\"op\": \"append_markdown\", \"markdown\": \"## Heading\\n- item\"} appends styled paragraphs at the end, or {\"op\": \"insert_paragraph\", \"text\": \"…\", \"after\": N} places one after paragraph N (`file_read` mode \"structure\" numbers them)."
                : " To add text without replacing any, use `operations` with `set_slide_text` (or `duplicate_slide` then `set_slide_text` for a new slide)."
            var pairs: [(String, String)] = []
            if let edits = args["edits"] as? [[String: Any]] {
                for (index, edit) in edits.enumerated() {
                    guard let old = edit["old_string"] as? String, !old.isEmpty, let new = edit["new_string"] as? String else {
                        let isInsert = (edit["old_string"] as? String)?.isEmpty == true && edit["new_string"] is String
                        return ToolEnvelope.failure(
                            kind: .invalidArgs,
                            message: "`edits[\(index)]` needs a non-empty `old_string` and a `new_string`." + (isInsert ? insertHint : ""),
                            field: "edits",
                            expected: "{old_string, new_string}",
                            tool: tool
                        )
                    }
                    pairs.append((old, new))
                }
            } else if let old = args["old_string"] as? String, !old.isEmpty, let new = args["new_string"] as? String {
                pairs.append((old, new))
            } else {
                let isInsert = (args["old_string"] as? String)?.isEmpty == true && args["new_string"] is String
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "Pass a non-empty `old_string` and a `new_string`." + (isInsert ? insertHint : ""),
                    field: "old_string",
                    expected: "document text to replace",
                    tool: tool
                )
            }
            operations = pairs.map { ["op": "replace_text", "old_string": $0.0, "new_string": $0.1, "all": replaceAll] }
        } else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    (ext == "docx" || ext == "pptx"
                        ? "Nothing to apply: pass `old_string` + `new_string` (text is matched across runs) or `operations` "
                        : "Pass `operations` ")
                    + "to edit this .\(ext) (\(DocumentEditService.operationNames(for: ext).joined(separator: ", "))). "
                    + "Call `file_read` with `mode: \"structure\"` to see what can be addressed.",
                field: "operations",
                expected: "`operations` array",
                tool: tool
            )
        }

        let prepared: DocumentEditService.PreparedEdit
        do {
            prepared = try await DocumentEditService.prepare(
                fileURL: fileURL,
                displayPath: relativePath,
                operations: operations,
                resolvePath: resolveOperand
            )
        } catch let error as DocumentEditError {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: error.message + (error.message.contains("unchanged") ? "" : " Nothing was changed."),
                field: "operations",
                expected: "operations valid for this document",
                tool: tool
            )
        }

        var payload: [String: Any] = [
            "path": relativePath,
            "format": ext,
            "action": "update",
            "dry_run": dryRun,
            "operations_applied": prepared.summaries,
        ]
        if let diff = prepared.diffText {
            payload["diff"] = diff
            payload["diff_truncated"] = prepared.diffTruncated
        }
        var warnings = prepared.warnings
        if dryRun {
            prepared.discard()
            warnings.append(
                "PREVIEW ONLY - nothing was written. The document is unchanged. Repeat the same call WITHOUT dry_run to apply it.")
            return ToolEnvelope.success(tool: tool, result: payload, warnings: warnings)
        }
        do {
            try prepared.commit()
        } catch let error as DocumentEditError {
            return ToolEnvelope.failure(kind: .executionError, message: error.message, field: "path", tool: tool)
        }
        if let setId = ChatExecutionContext.currentChangeSetId {
            payload["operation_id"] = setId.uuidString
        }
        payload["file_reference"] = [
            "kind": "workspace_file",
            "path": relativePath,
            "exportable": true,
        ]
        return ToolEnvelope.success(tool: tool, result: payload, warnings: warnings)
    }

    // MARK: - Shared text-edit application

    enum RequestedEditsResult {
        case success([(old: String, new: String)])
        case failureEnvelope(String)
    }

    /// Validate the edit request shape — batch `edits` array or single
    /// `old_string`/`new_string` — into one ordered list. Shared by the host
    /// route and the sandbox writer (via `FileEditTool().parseRequestedEdits`)
    /// so both reject malformed requests with the same envelopes. Instance
    /// method only for the protocol's `requireString` helpers; it reads no
    /// state.
    func parseRequestedEdits(_ rawArgs: [String: Any], tool: String) -> RequestedEditsResult {
        let args = Self.droppingEditFormFillers(rawArgs)
        var requestedEdits: [(old: String, new: String)] = []
        if args["edits"] != nil {
            guard let rawEdits = args["edits"] as? [[String: Any]], !rawEdits.isEmpty else {
                return .failureEnvelope(
                    ToolEnvelope.failure(
                        kind: .invalidArgs,
                        message: "`edits` must be a non-empty array of {old_string, new_string} objects.",
                        field: "edits",
                        expected: "non-empty array of {old_string, new_string}",
                        tool: tool
                    ))
            }
            if rawEdits.count > Self.maxBatchEdits {
                return .failureEnvelope(
                    ToolEnvelope.failure(
                        kind: .invalidArgs,
                        message:
                            "`edits` contains \(rawEdits.count) entries; the cap is \(Self.maxBatchEdits) per call. Split into multiple calls.",
                        field: "edits",
                        expected: "at most \(Self.maxBatchEdits) edits per call",
                        tool: tool
                    ))
            }
            for (index, raw) in rawEdits.enumerated() {
                // Empty `old_string` is ambiguous (same rule as the single
                // form); empty `new_string` is the delete-the-match form.
                guard let old = raw["old_string"] as? String, !old.isEmpty else {
                    return .failureEnvelope(
                        ToolEnvelope.failure(
                            kind: .invalidArgs,
                            message: "`edits[\(index)].old_string` must be a non-empty string.",
                            field: "edits",
                            expected: "non-empty exact text for every edit's old_string",
                            tool: tool
                        ))
                }
                guard let new = raw["new_string"] as? String else {
                    return .failureEnvelope(
                        ToolEnvelope.failure(
                            kind: .invalidArgs,
                            message: "`edits[\(index)].new_string` must be a string (use `\"\"` to delete the match).",
                            field: "edits",
                            expected: "replacement text for every edit",
                            tool: tool
                        ))
                }
                requestedEdits.append((old, new))
            }
            return .success(requestedEdits)
        }

        // Empty `old_string` is ambiguous — `requireString` (default
        // `allowEmpty: false`) rejects it with a pointed envelope.
        let oldReq = requireString(
            args,
            "old_string",
            expected: "non-empty exact text that matches the target location (or pass `edits` for a batch)",
            tool: tool
        )
        guard case .value(let oldString) = oldReq else {
            return .failureEnvelope(oldReq.failureEnvelope ?? "")
        }
        guard args["new_string"] != nil else {
            return .failureEnvelope(
                ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message:
                        "`old_string` given without `new_string` — an in-place edit needs both. Use "
                        + "`\"\"` for `new_string` to delete the match.",
                    field: "new_string",
                    expected: "replacement text (use `\"\"` to delete the match)",
                    tool: tool
                ))
        }
        // Empty `new_string` is the supported delete-the-match form.
        let newReq = requireString(
            args,
            "new_string",
            expected: "replacement text (use `\"\"` to delete the match)",
            tool: tool,
            allowEmpty: true
        )
        guard case .value(let newString) = newReq else {
            return .failureEnvelope(newReq.failureEnvelope ?? "")
        }
        return .success([(oldString, newString)])
    }

    /// Result of applying an ordered list of edits to one file's text.
    struct AppliedEdits {
        let content: String
        let perEditReplacements: [Int]
        let perEditStrategies: [FileEditMatcher.Strategy]
        /// `"12"` or `"12-15"` per replaced block, in file order of the
        /// first edit that touched it.
        let matchedLineLabels: [String]
        /// Model-facing notes for relaxed matches (verbatim file text).
        let warnings: [String]

        /// The most relaxed strategy any edit needed.
        var overallStrategy: FileEditMatcher.Strategy {
            let order = FileEditMatcher.Strategy.allCases
            return perEditStrategies.max { order.firstIndex(of: $0)! < order.firstIndex(of: $1)! } ?? .exact
        }
    }

    enum ApplyEditsResult {
        case success(AppliedEdits)
        case failureEnvelope(String)
    }

    /// Apply `edits` in order to `content` with the shared tolerance
    /// cascade. Pure: the caller decides where the result is written. Used
    /// by the host route and the sandbox bridge so both routes have one
    /// matching contract and one set of error envelopes.
    static func applyEdits(
        _ edits: [(old: String, new: String)],
        to content: String,
        replaceAll: Bool,
        isBatch: Bool,
        relativePath: String,
        tool: String
    ) -> ApplyEditsResult {
        var working = content
        var replacements: [Int] = []
        var strategies: [FileEditMatcher.Strategy] = []
        var lineLabels: [String] = []
        var warnings: [String] = []
        for (index, edit) in edits.enumerated() {
            let label = isBatch ? "edits[\(index)].old_string" : "old_string"
            let atomicNote = isBatch ? " No edits were applied — the batch is atomic." : ""
            switch FileEditMatcher.apply(oldString: edit.old, newString: edit.new, to: working, replaceAll: replaceAll) {
            case .noOp:
                return .failureEnvelope(
                    ToolEnvelope.failure(
                        kind: .invalidArgs,
                        message:
                            "`\(label)` and its `new_string` are identical in \(relativePath) — there is nothing to change. "
                            + "If the file already has the intended text, the edit is done; otherwise fix `new_string`.\(atomicNote)",
                        field: "new_string",
                        expected: "replacement text that differs from old_string",
                        tool: tool
                    )
                )
            case .notFound:
                let diagnosis = Self.noMatchDiagnosis(oldString: edit.old, content: working)
                return .failureEnvelope(
                    ToolEnvelope.failure(
                        kind: .invalidArgs,
                        message: "Could not find `\(label)` in \(relativePath). \(diagnosis)\(atomicNote)",
                        field: "old_string",
                        expected: "exact non-empty text present in the target file",
                        tool: tool
                    )
                )
            case .ambiguous(let count, let strategy):
                // Action-first phrasing plus a machine-readable retry hint:
                // observed live, a 9B model got the old hint ("...or pass
                // replace_all...") buried mid-sentence, retried with
                // `dry_run: true` instead, and abandoned the task.
                let how = strategy.isRelaxed ? " (matching \(strategy.explanation))" : ""
                return .failureEnvelope(
                    ToolEnvelope.failure(
                        kind: .invalidArgs,
                        message:
                            "Found \(count) matches for `\(label)` in \(relativePath)\(how). "
                            + "To replace EVERY occurrence, retry the same call with the added "
                            + "argument \"replace_all\": true. To replace only one occurrence, "
                            + "include more surrounding context in `old_string`. Do NOT add "
                            + "dry_run - it only previews and changes nothing.\(atomicNote)",
                        field: "old_string",
                        expected: "the same call plus \"replace_all\": true (or a uniquely matching old_string)",
                        tool: tool,
                        metadata: ["retry_with": ["replace_all": true]]
                    )
                )
            case .applied(let applied):
                working = applied.content
                replacements.append(applied.replacements)
                strategies.append(applied.strategy)
                lineLabels.append(
                    contentsOf: applied.matchedLines.map {
                        $0.lowerBound == $0.upperBound ? "\($0.lowerBound)" : "\($0.lowerBound)-\($0.upperBound)"
                    }
                )
                if applied.strategy.isRelaxed {
                    let where_ = applied.matchedLines.first.map { range in
                        range.lowerBound == range.upperBound
                            ? "line \(range.lowerBound)" : "lines \(range.lowerBound)-\(range.upperBound)"
                    } ?? "the matched region"
                    var note =
                        "`\(label)` did not match the file byte-for-byte; it was matched at \(where_) "
                        + "with \(applied.strategy.explanation). The file's own indentation, blank lines and line "
                        + "endings were kept for unchanged lines"
                    if applied.replacements > 1 { note += " (\(applied.replacements) occurrences)" }
                    note += "."
                    if let matched = applied.matchedText {
                        note += " The file text there was:\n\(Self.boundedQuote(matched))"
                    }
                    warnings.append(note)
                }
            }
        }
        return .success(
            AppliedEdits(
                content: working,
                perEditReplacements: replacements,
                perEditStrategies: strategies,
                matchedLineLabels: lineLabels,
                warnings: warnings
            )
        )
    }

    /// Truthful diagnosis for a 0-match `old_string`, computed against the
    /// already-loaded file content. The generic "make sure it matches"
    /// message left models re-issuing the identical failing call (observed
    /// live: grok-4.3 copied the leading space from `file_read`'s `N| `
    /// line-number formatting into `old_string` and repeated the same edit
    /// until the iteration cap). Whitespace-only, blank-line and unicode
    /// punctuation drift no longer reach this point: `FileEditMatcher`
    /// applies those when the relaxed match is unique. Two checks remain,
    /// cheapest signal first:
    ///   1. `N|` line-number prefixes pasted from `file_read` output.
    ///   2. A closest-line anchor — quote the real file line most similar
    ///      to the first non-empty `old_string` line.
    /// All hints quote VERBATIM file content (never invented text), so the
    /// recovery path stays honest.
    static func noMatchDiagnosis(oldString: String, content: String) -> String {
        let fallback = "Make sure it exactly matches the file content."
        let oldLines = oldString.components(separatedBy: "\n")

        // 1. Line-number prefix contamination (`   42|item 042 ...`).
        let prefixPattern = #"^\s*\d+\|"#
        if oldLines.contains(where: { $0.range(of: prefixPattern, options: .regularExpression) != nil }) {
            return "Your `old_string` contains `N|` line-number prefixes from file_read output — "
                + "those prefixes are display metadata, not file content. Copy the raw file text only."
        }

        let contentLines = content.components(separatedBy: "\n")
        let trimmedOldLines = oldLines.map { $0.trimmingCharacters(in: .whitespaces) }

        // 2. Closest-line anchor: score every file line against the first
        // non-empty trimmed old_string line (containment either way, or
        // shared prefix — cheap but catches the common "the line changed
        // after the model last read it" case) and quote the best one when
        // it is similar enough to be a plausible anchor.
        if let needle = trimmedOldLines.first(where: { !$0.isEmpty }), needle.count >= 4 {
            let needleLower = needle.lowercased()
            var best: (index: Int, line: String, score: Int)?
            for (index, line) in contentLines.enumerated() {
                let trimmedLine = line.trimmingCharacters(in: .whitespaces)
                guard !trimmedLine.isEmpty else { continue }
                let lineLower = trimmedLine.lowercased()
                let score: Int
                if lineLower.contains(needleLower) || needleLower.contains(lineLower) {
                    score = min(needle.count, trimmedLine.count)
                } else {
                    score = zip(needleLower, lineLower).prefix(while: { $0 == $1 }).count
                }
                if score > (best?.score ?? 0) { best = (index, line, score) }
            }
            let minScore = max(4, needle.count / 2)
            if let best, best.score >= minScore {
                return "The closest matching line in the file is line \(best.index + 1):\n"
                    + "\(Self.boundedQuote(best.line))\n"
                    + "Compare it against your `old_string` — they differ. \(fallback)"
            }
        }

        return fallback
    }

    /// Cap a quoted file excerpt so a pathological match can't inflate the
    /// error envelope. Quotes are verbatim up to the cap.
    private static func boundedQuote(_ text: String, cap: Int = 600) -> String {
        guard text.count > cap else { return text }
        return String(text.prefix(cap)) + "… (excerpt truncated)"
    }
}

// MARK: File Operation History Tool

struct FileOperationHistoryTool: OsaurusTool {
    let name = "file_operation_history"
    let description =
        "Show recent file changes made by this chat session, newest first: one entry per tool call "
        + "with every file it created, modified, or deleted. Use this before undo/review or after "
        + "multi-file work to inspect what changed. Optional `path` filters to one file."
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "path": .object([
                "type": .string("string"),
                "description": .string("Optional relative file path to filter history"),
            ]),
            "limit": .object([
                "type": .string("integer"),
                "description": .string("Maximum entries to return (default: 20, max: 100)"),
            ]),
        ]),
        "required": .array([]),
    ])

    private let fixedRootPath: URL?
    private let journal: FileChangeJournal

    init(rootPath: URL? = nil, journal: FileChangeJournal = .shared) {
        self.fixedRootPath = rootPath
        self.journal = journal
    }

    func execute(argumentsJSON: String) async throws -> String {
        guard let sessionId = ChatExecutionContext.currentSessionId, !sessionId.isEmpty else {
            return ToolEnvelope.failure(
                kind: .unavailable,
                message: "`file_operation_history` requires an active chat session.",
                tool: name,
                retryable: false
            )
        }

        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let rootPath = FolderToolHelpers.resolveRoot(fixed: fixedRootPath)
        let pathFilter = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = min(max(coerceInt(args["limit"]) ?? 20, 1), 100)
        let sets = await journal.changeSets(for: sessionId)
        let filtered =
            pathFilter.flatMap { $0.isEmpty ? nil : $0 }.map { raw in
                sets.filter { set in
                    set.entries.contains { Self.matches($0, raw: raw, rootPath: rootPath) }
                }
            } ?? sets
        let recent = Array(filtered.suffix(limit).reversed())
        var payload: [String: Any] = [
            "kind": "file_operation_history",
            "session_id": sessionId,
            "entries": recent.map(Self.historyEntry),
            "operation_count": filtered.count,
            "returned_count": recent.count,
            "limit": limit,
        ]
        if let pathFilter, !pathFilter.isEmpty {
            payload["path"] = pathFilter
        }
        let warnings =
            filtered.count > limit
            ? ["History truncated to the \(limit) most recent matching operations."]
            : nil
        return ToolEnvelope.success(tool: name, result: payload, warnings: warnings)
    }

    /// Whether `entry` is the file the model named: a path relative to
    /// (or absolute under) the host folder, or a sandbox display path.
    static func matches(_ entry: FileChangeEntry, raw: String, rootPath: URL?) -> Bool {
        if entry.displayPath == raw || entry.path == FileChangeJournal.normalize(raw) {
            return true
        }
        if entry.rootKind == .hostFolder, let rootPath,
            case .path(let rel) = FileChangeCapture.resolveHost(raw, folder: rootPath)
        {
            return entry.path == rel
        }
        return false
    }

    static func historyEntry(_ set: FileChangeSet) -> [String: Any] {
        var entry: [String: Any] = [
            "id": set.id.uuidString,
            "tool": set.toolName,
            "origin": set.origin.rawValue,
            "status": set.status.rawValue,
            "timestamp": ISO8601DateFormatter().string(from: set.createdAt),
            "can_undo": set.isRevertible && set.status != .reverted,
            "files": set.entries.map { e -> [String: Any] in
                var file: [String: Any] = [
                    "path": e.rootKind == .hostFolder ? e.path : e.displayPath,
                    "change": e.kind.rawValue,
                    "state": e.state.rawValue,
                ]
                if let from = e.fromPath { file["renamed_from"] = from }
                if e.entryType != .file { file["type"] = e.entryType.rawValue }
                return file
            },
        ]
        if let note = set.note { entry["note"] = note }
        return entry
    }
}

// MARK: File Undo Tool

struct FileUndoTool: OsaurusTool, PermissionedTool {
    let name = "file_undo"
    let description =
        "Revert file changes made by this chat session. With no arguments it undoes the most "
        + "recent change; pass `operation_id` (from `file_operation_history` or a write result) to "
        + "undo one specific tool call, or `path` to restore one file to how it was before this "
        + "chat touched it. If both are given, `operation_id` wins (path is checked against that "
        + "operation's files). Files changed again since (by the user or another chat) are left "
        + "untouched and reported. Check `file_operation_history` first when unsure what would be undone."
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "operation_id": .object([
                "type": .string("string"),
                "description": .string(
                    "ID of one specific operation to undo (from `file_operation_history`)"
                ),
            ]),
            "path": .object([
                "type": .string("string"),
                "description": .string(
                    "Relative file path: restore this file to its state before this chat changed it"
                ),
            ]),
        ]),
        "required": .array([]),
    ])

    var requirements: [String] { [] }
    /// Mutates the working folder — same gate class as `file_write`.
    var defaultPermissionPolicy: ToolPermissionPolicy { .auto }
    // Not a registry-captured mutation: the journal records each revert
    // as its own change set (so an undo can itself be undone).

    private let fixedRootPath: URL?
    private let journal: FileChangeJournal

    init(rootPath: URL? = nil, journal: FileChangeJournal = .shared) {
        self.fixedRootPath = rootPath
        self.journal = journal
    }

    func execute(argumentsJSON: String) async throws -> String {
        guard let sessionId = ChatExecutionContext.currentSessionId, !sessionId.isEmpty else {
            return ToolEnvelope.failure(
                kind: .unavailable,
                message: "`file_undo` requires an active chat session.",
                tool: name,
                retryable: false
            )
        }
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let rootPath = FolderToolHelpers.resolveRoot(fixed: fixedRootPath)
        let operationIdRaw = (args["operation_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPath = (args["path"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sets = await journal.changeSets(for: sessionId)

        let scope: FileChangeJournal.RevertScope
        var undoneSet: FileChangeSet?
        if let operationIdRaw, !operationIdRaw.isEmpty {
            guard let operationId = UUID(uuidString: operationIdRaw) else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "`operation_id` is not a valid operation ID.",
                    field: "operation_id",
                    expected: "UUID from `file_operation_history`",
                    tool: name
                )
            }
            guard let set = sets.first(where: { $0.id == operationId }) else {
                return ToolEnvelope.failure(
                    kind: .notFound,
                    message: "No operation `\(operationIdRaw)` in this session's file history.",
                    field: "operation_id",
                    tool: name
                )
            }
            // Both args together are fine when they AGREE — models
            // routinely echo the path alongside the id (observed live:
            // gemma-4-12B sent `{"operation_id": …, "path":
            // "CHANGELOG.md"}`, got the old "not both" rejection, and
            // spiralled into a blind rewrite instead of the undo).
            // Only an actual DISAGREEMENT is ambiguous and refused.
            if let rawPath, !rawPath.isEmpty,
                !set.entries.contains(where: {
                    FileOperationHistoryTool.matches($0, raw: rawPath, rootPath: rootPath)
                })
            {
                let files = set.entries.map(\.path).joined(separator: "`, `")
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message:
                        "`operation_id` \(operationIdRaw) is an operation on `\(files)`, not "
                        + "`\(rawPath)`. Pass just the `operation_id`, or just `path` to restore "
                        + "that file.",
                    field: "path",
                    expected: "arguments that refer to the same file",
                    tool: name
                )
            }
            guard set.status != .reverted else {
                return ToolEnvelope.failure(
                    kind: .rejected,
                    message: "Operation `\(operationIdRaw)` was already undone.",
                    field: "operation_id",
                    tool: name,
                    retryable: false
                )
            }
            scope = .set(operationId)
            undoneSet = set
        } else if let rawPath, !rawPath.isEmpty {
            let key = sets.flatMap(\.entries)
                .last { FileOperationHistoryTool.matches($0, raw: rawPath, rootPath: rootPath) }?
                .pathKey
            guard let key else {
                return ToolEnvelope.failure(
                    kind: .notFound,
                    message: "No logged operations found for `\(rawPath)` in this session — nothing to undo.",
                    field: "path",
                    tool: name
                )
            }
            scope = .file(key)
        } else {
            guard let latest = await journal.latestRevertibleAgentSet(sessionId: sessionId) else {
                return ToolEnvelope.failure(
                    kind: .notFound,
                    message: "No logged file operations in this session — nothing to undo.",
                    tool: name
                )
            }
            scope = .set(latest.id)
            undoneSet = latest
        }

        let preview = await journal.previewRevert(scope, sessionId: sessionId)
        let summary = await journal.revert(scope, sessionId: sessionId)
        if let blocked = summary.blockedReason {
            return ToolEnvelope.failure(kind: .unavailable, message: blocked, tool: name, retryable: true)
        }
        let conflicted = preview.items.filter(\.isConflict).map { $0.key.displayPath }
        if summary.restored == 0, summary.conflicted + summary.failed > 0 {
            var message = "Nothing was undone."
            if !conflicted.isEmpty {
                message +=
                    " These files changed after this chat's edit and were left untouched: "
                    + conflicted.joined(separator: ", ")
                    + ". Ask the user before overwriting them."
            }
            if !summary.failures.isEmpty { message += " " + summary.failures.joined(separator: "; ") }
            return ToolEnvelope.failure(kind: .executionError, message: message, tool: name, retryable: false)
        }
        var warnings: [String] = []
        if !conflicted.isEmpty {
            warnings.append(
                "Left untouched (changed after this chat's edit): " + conflicted.joined(separator: ", "))
        }
        warnings += summary.failures
        var result: [String: Any] = [
            "kind": "file_undo",
            "undone_count": summary.restored,
            // What actually changed on disk, not what the preview planned.
            "undone": summary.restoredPaths.map {
                ["path": $0.rootKind == .hostFolder ? $0.path : $0.displayPath]
            },
        ]
        if let undoneSet {
            result["undone_operation_id"] = undoneSet.id.uuidString
            result["undone_tool"] = undoneSet.toolName
        }
        if let revertId = summary.revertSetId {
            result["revert_operation_id"] = revertId.uuidString
        }
        return ToolEnvelope.success(tool: name, result: result, warnings: warnings.isEmpty ? nil : warnings)
    }
}

// MARK: File Search Tool

struct FileSearchTool: OsaurusTool {
    typealias ContentReader = @Sendable (URL) async throws -> String?

    let name = "file_search"
    let description =
        "Search files in the working directory. With `target=\"content\"` (default) it finds text by "
        + "case-insensitive substring match; when that finds nothing and the pattern is regex syntax "
        + "(`a|b`, `foo\\(`, `^def`), it is retried as a case-insensitive regex. It returns matching "
        + "lines with file paths and line numbers. "
        + "Content search also looks inside PDF, Word, PowerPoint, and Excel files (extracted text; matches "
        + "carry a `[page N]` / `[slide N]` / `[Sheet row N]` locator instead of a line number). "
        + "With `target=\"files\"` it finds files by name (case-insensitive substring, e.g. `q4` matches "
        + "`q4_sales_report.xlsx`; use `*`/`?` for a glob like `*.swift`). "
        + "Example: {\"pattern\": \"TODO\", \"path\": \"src\", \"file_pattern\": \"*.py\"}"
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "pattern": .object([
                "type": .string("string"),
                "description": .string(
                    "When `target=\"content\"`: text to find (case-insensitive substring; regex syntax "
                        + "is retried as a regex when the substring finds nothing). "
                        + "When `target=\"files\"`: filename to find (case-insensitive substring, e.g. "
                        + "`q4`; use `*`/`?` for a glob like `*.swift`, `test_*`)."
                ),
            ]),
            "target": .object([
                "type": .string("string"),
                "enum": .array([.string("content"), .string("files")]),
                "description": .string(
                    "`content` searches inside file bodies; `files` finds files by name. Default: `content`."
                ),
                "default": .string("content"),
            ]),
            "path": .object([
                "type": .string("string"),
                "description": .string(
                    "Optional directory or file path to search in (default: entire working directory)"
                ),
            ]),
            "file_pattern": .object([
                "type": .string("string"),
                "description": .string(
                    "Optional file name pattern to restrict a content search (e.g., '*.swift'). "
                        + "Ignored when `target=\"files\"` — use `pattern` directly."
                ),
            ]),
            "max_results": .object([
                "type": .string("integer"),
                "description": .string(
                    "Maximum number of results to return per call (default: 50, max: "
                        + "\(ToolOutputCaps.searchMaxResults)). With `target:\"files\"` the result "
                        + "reports `total` and, when more remain, `next_offset`."
                ),
            ]),
            "offset": .object([
                "type": .string("integer"),
                "description": .string(
                    "Skip this many matches (default 0). Pass the previous result's `next_offset` to "
                        + "page through more results than `max_results`. To enumerate every file in the "
                        + "folder: `target:\"files\"`, `pattern:\"*\"`, `max_results:500`, then page."
                ),
            ]),
        ]),
        "required": .array([.string("pattern")]),
    ])

    private let fixedRootPath: URL?
    /// Async seam for cancellation-owned content reads. Production uses a
    /// close-on-cancel `FileHandle` owner; tests inject a suspended read so
    /// cancellation can be asserted deterministically at the mid-read boundary.
    private let contentReader: ContentReader
    /// Entries pulled from the enumerator before a search stops and reports
    /// truncation. Defaults to the shared budget; injectable so tests can
    /// exercise the bound without creating tens of thousands of files.
    private let maxEntriesVisited: Int

    init(
        rootPath: URL? = nil,
        maxEntriesVisited: Int = FolderToolHelpers.maxSearchEntriesVisited,
        contentReader: ContentReader? = nil
    ) {
        self.fixedRootPath = rootPath
        self.maxEntriesVisited = maxEntriesVisited
        self.contentReader =
            contentReader
            ?? { url in
                try await Self.readContentCancellationAware(url)
            }
    }

    /// The executing chat's folder root (TaskLocal scope), or the fixed
    /// root when this instance was built for a known folder. Helpers run
    /// inside `execute`'s task, so they resolve the same root.
    private var rootPath: URL? { FolderToolHelpers.resolveRoot(fixed: fixedRootPath) }

    var canExposeToSpawnedOperation: Bool { true }

    func spawnedOperationCancellationSupport(
        argumentsJSON: String
    ) -> SpawnedOperationCancellationSupport {
        guard let args = parseArguments(argumentsJSON) else {
            return .unsupported
        }
        let searchPath = args["path"] as? String ?? "."
        return combinedFileRoute(path: searchPath) == .host
            ? .cooperative
            : .unsupported
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let target = (args["target"] as? String)?.lowercased() ?? "content"
        // Files mode with an empty pattern means "every file" — the exact
        // call Raptor makes at temperature 0 to enumerate a folder
        // (`{"pattern":"","target":"files"}`, live 2026-09-04). Rejecting it
        // as invalid_args produced a retry loop that the breaker ended with
        // no answer; a content search still needs real search text.
        let patternReq: ArgumentRequirement<String>
        if target == "files", let raw = args["pattern"] as? String,
            raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            patternReq = .value("*")
        } else {
            patternReq = requireString(
                args,
                "pattern",
                expected: "search text (case-insensitive substring, e.g. `TODO`)",
                tool: name
            )
        }
        guard case .value(let pattern) = patternReq else {
            return patternReq.failureEnvelope ?? ""
        }

        let searchPath = (args["path"] as? String) ?? "."
        let filePattern = args["file_pattern"] as? String
        // Clamp to the shared ceiling — an unclamped `max_results: 100000`
        // over a big tree is a one-call context bomb.
        let maxResults = min(max(coerceInt(args["max_results"]) ?? 50, 1), ToolOutputCaps.searchMaxResults)
        let offset = max(0, coerceInt(args["offset"]) ?? 0)

        // Combined mode: an absolute `/workspace/...` path is the Linux
        // sandbox — search it via the sandbox bridge (content or files).
        if combinedFileRoute(path: searchPath) == .sandbox,
            let bridge = ChatExecutionContext.sandboxReadBridge
        {
            return try await sandboxBridgeSearch(
                bridge,
                pattern: pattern,
                path: searchPath,
                target: target,
                filePattern: filePattern,
                maxResults: maxResults,
                offset: offset
            )
        }

        guard let rootPath else { return FolderToolHelpers.noActiveFolderEnvelope(tool: name) }
        let searchURL = try FolderToolHelpers.resolvePath(searchPath, rootPath: rootPath)

        // `target="files"`: filename find (no content read). Mirrors
        // `sandbox_search_files(target:"files")` so the unified family can
        // locate files by name on either filesystem. The tool does the
        // deterministic search mechanics (broaden-on-empty) and returns ALL
        // candidates as structured `entries[]`; which match satisfies the
        // request is the model's judgement, never auto-picked here.
        if target == "files" {
            let found = try searchFilesByName(
                root: searchURL, query: pattern, maxResults: maxResults, offset: offset)
            return filesSearchEnvelope(originalQuery: pattern, found: found)
        }

        // Determine if searching a file or directory
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: searchURL.path, isDirectory: &isDirectory)
        else {
            throw FolderToolError.fileNotFound(searchPath)
        }

        // Combined-mode secret denylist (shared with `file_read`). A
        // single-file search targeting a secret (`path:".env"`) would
        // otherwise leak its contents line-by-line and bypass both the
        // `file_read` refusal and the directory hidden-file filter, so
        // refuse it outright. Directory searches skip secret files
        // per-entry below instead of failing the whole call.
        if !isDirectory.boolValue, FolderToolHelpers.shouldRefuseSecret(fileURL: searchURL) {
            return FolderToolHelpers.secretRefusalEnvelope(relativePath: searchPath, tool: name)
        }

        func scan(_ contentPattern: ContentSearchPattern, maxResults: Int, offset: Int) async throws -> ContentScan {
            try await scanContent(
                searchURL, isDirectory: isDirectory.boolValue, pattern: contentPattern,
                filePattern: filePattern, maxResults: maxResults, offset: offset)
        }
        var content = try await scan(.literal(pattern), maxResults: maxResults, offset: offset)
        // Models write grep syntax (`a|b`, `class Foo\(`). A literal search
        // that finds nothing anywhere (not just on this page) is retried as a
        // regex, so every search that matches literally keeps its results.
        var regexRetried = false
        if content.results.isEmpty, let retry = ContentSearchPattern.regexRetry(pattern) {
            var literalMatchesEarlier = false
            if offset > 0 {
                literalMatchesEarlier = !(try await scan(.literal(pattern), maxResults: 1, offset: 0)).results.isEmpty
            }
            if !literalMatchesEarlier {
                let retried = try await scan(retry, maxResults: maxResults, offset: offset)
                if !retried.results.isEmpty {
                    content = retried
                    regexRetried = true
                }
            }
        }
        let results = content.results
        let totalMatches = content.totalMatches
        let moreMatches = content.moreMatches
        let skippedFiles = content.skippedFiles
        let budgetTruncated = content.budgetTruncated

        if results.isEmpty {
            // Mode correction (deterministic, no NL parsing): a content search
            // that finds nothing is the classic "wanted files, grepped bodies"
            // mistake. Run the files-mode search AT THE SAME OFFSET; if that
            // query has matches, answer in files mode so the reasonable-but-
            // wrong `target` succeeds at the model's actual intent — on every
            // page, not just the first. Live (build #12): Raptor's page 1 of
            // `pattern:"*"` fell back to files (total 350, next_offset 50),
            // it re-issued exactly as told with `offset: 50`, and the old
            // offset-guard below answered "the earlier pages held every
            // match" — twenty identical times. Only fires on empty content,
            // so it never overrides a real content hit.
            let fallback = try searchFilesByName(
                root: searchURL, query: pattern, maxResults: maxResults, offset: offset)
            if !fallback.entries.isEmpty || (offset > 0 && fallback.total > 0) {
                let corrected = FileSearchOutcome(
                    entries: fallback.entries,
                    matchedQuery: fallback.matchedQuery,
                    truncated: fallback.truncated,
                    note: fallback.entries.isEmpty
                        ? fallback.note
                        : "(no content matches for '\(pattern)'; showing files named like '\(fallback.matchedQuery)')",
                    total: fallback.total,
                    offset: fallback.offset
                )
                return filesSearchEnvelope(originalQuery: pattern, found: corrected)
            }
            // Paging overrun: an `offset` past the last match is not "no
            // matches".
            if offset > 0 {
                return ToolEnvelope.success(
                    tool: name,
                    text: "No content matches for '\(pattern)' at offset \(offset) — the earlier "
                        + "pages held every match. Re-issue with a smaller `offset` (or 0)."
                )
            }
            let skippedNote = Self.skippedFilesNote(skippedFiles)
            var base = "No matches found for '\(pattern)'"
            if let skippedNote { base += "\n\n(\(skippedNote))" }
            if budgetTruncated { base += Self.budgetTruncationNote }
            var warnings: [String] = []
            if let skippedNote { warnings.append(skippedNote) }
            if budgetTruncated { warnings.append(Self.searchBudgetWarning) }
            return ToolEnvelope.success(
                tool: name,
                text: base,
                warnings: warnings.isEmpty ? nil : warnings
            )
        }

        var output = regexRetried
            ? "No literal match for '\(pattern)'; showing regular-expression matches.\n" : ""
        output +=
            offset > 0
            ? "Found \(totalMatches) match(es) (offset \(offset)):\n\n"
            : "Found \(totalMatches) match(es):\n\n"
        var body = results.joined(separator: "\n")

        // Character backstop independent of the result-count clamp: a few
        // hundred very long matched lines can outweigh the count limit.
        var charTruncated = false
        if body.count > ToolOutputCaps.fileSearch {
            body = String(body.prefix(ToolOutputCaps.fileSearch))
            charTruncated = true
        }
        output += body

        // Truncation/skip state is ALSO carried as structured `warnings` on
        // the envelope (mirroring files-mode `ToolEnvelope.search`), so the
        // harness and scorers can branch on it without parsing prose.
        var warnings: [String] = []
        if charTruncated {
            let note =
                "Output truncated at \(ToolOutputCaps.fileSearch) chars; narrow the `path`, "
                + "tighten the pattern, or add a `file_pattern` filter."
            output += "\n\n(\(note))"
            warnings.append(note)
        } else if moreMatches {
            let next = offset + totalMatches
            let note =
                "[returned=\(totalMatches), offset=\(offset), next_offset=\(next) — more matches exist. "
                + "Call file_search again with `offset: \(next)` (same pattern/path/max_results) to continue, "
                + "or narrow with `path` / `file_pattern`.]"
            output += "\n\n\(note)"
            warnings.append(note)
        } else if budgetTruncated {
            output += Self.budgetTruncationNote
            warnings.append(Self.searchBudgetWarning)
        }
        if let skippedNote = Self.skippedFilesNote(skippedFiles) {
            output += "\n\n(\(skippedNote))"
            warnings.append(skippedNote)
        }

        return ToolEnvelope.success(
            tool: name,
            text: output,
            warnings: warnings.isEmpty ? nil : warnings
        )
    }

    /// Human/structured note for files the content search never read.
    /// Names the kinds skipped so the model knows whether the file it
    /// cares about was one of them. Returns nil when nothing was skipped.
    static func skippedFilesNote(_ tally: ContentSearchSkipTally) -> String? {
        guard tally.total > 0 else { return nil }
        let mb = FolderToolHelpers.maxContentSearchFileBytes / (1024 * 1024)
        var parts: [String] = []
        if tally.binary > 0 {
            parts.append("\(tally.binary) media/archive/executable file(s)")
        }
        if tally.tooLarge > 0 {
            parts.append("\(tally.tooLarge) text file(s) over \(mb)MB")
        }
        if tally.undecodable > 0 {
            parts.append("\(tally.undecodable) non-UTF-8 file(s)")
        }
        if tally.documents > 0 {
            let exts = tally.documentExtensions.sorted().map { ".\($0)" }.joined(separator: "/")
            parts.append(
                "\(tally.documents) document(s) (\(exts)) that could not be extracted here "
                    + "(over \(DocumentTextExtractionCache.maxDocumentBytes / (1024 * 1024))MB, unparseable, "
                    + "or past the \(maxDocumentsExtractedPerSearch)-document search budget) — open them with `file_read`"
            )
        }
        return "\(tally.total) file(s) skipped: " + parts.joined(separator: "; ")
            + ". Their contents were not searched."
    }

    /// Appended when a search stops at `maxEntriesVisited` rather than from
    /// running out of matches, so the model knows the result is incomplete
    /// because the tree was too large — and what to do about it.
    private static let budgetTruncationNote =
        "\n\n(search stopped after scanning the entry limit; narrow the `path` "
        + "or use a more specific pattern)"

    /// One files-mode search pass: collect basename matches under `root`
    /// (recursive, hidden + secret files skipped, build-artifact dirs pruned)
    /// as structured `{name, path, type}` entries. A bare pattern is a
    /// case-insensitive substring of the basename; a pattern with `*`/`?` is a
    /// case-insensitive glob anchored to the full basename. Mirrors the
    /// sandbox `find … -iname` behaviour. `truncated` is true when the walk
    /// stopped at the visit budget rather than from running out of matches.
    private func collectFileMatches(root: URL, glob: String, maxResults: Int, offset: Int = 0) throws
        -> (entries: [[String: Any]], truncated: Bool, total: Int)
    {
        guard let rootPath else { return ([], false, 0) }
        let regexBody =
            NSRegularExpression.escapedPattern(for: glob)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        let regex =
            FolderToolHelpers.patternHasGlobMetacharacters(glob) ? "^\(regexBody)$" : regexBody

        var entries: [[String: Any]] = []
        var budgetTruncated = false
        // Every match is counted even once the page is full: the walk is the
        // cost we already pay, so an exact `total` is cheap and lets the
        // model page (`offset`) instead of guessing from a capped page.
        var matched = 0
        let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        var visited = 0
        while let fileURL = enumerator?.nextObject() as? URL {
            guard
                try FolderToolHelpers.searchStepWithinBudget(
                    visited: &visited,
                    limit: maxEntriesVisited
                )
            else {
                budgetTruncated = true
                break
            }
            let resourceValues = try? fileURL.resourceValues(forKeys: [
                .isRegularFileKey, .isDirectoryKey,
            ])
            if FolderToolHelpers.pruneSearchDirectory(
                fileURL,
                isDirectory: resourceValues?.isDirectory == true,
                enumerator: enumerator
            ) {
                continue
            }
            guard resourceValues?.isRegularFile == true else { continue }
            if FolderToolHelpers.shouldRefuseSecret(fileURL: fileURL) { continue }
            let entryName = fileURL.lastPathComponent
            let relativePath = FolderToolHelpers.resultPath(for: fileURL, under: rootPath)
            // A query carrying a path separator ("orders/", "src/main.py")
            // can never match a basename — match it against the relative
            // path instead (observed live: a model searched the perfectly
            // reasonable "orders/", got zero hits for three existing files,
            // and asked the user instead of finishing the task).
            let haystack = glob.contains("/") ? relativePath : entryName
            guard haystack.range(of: regex, options: [.regularExpression, .caseInsensitive]) != nil
            else { continue }
            matched += 1
            guard matched > offset, entries.count < maxResults else { continue }
            entries.append(["name": entryName, "path": relativePath, "type": "file"])
        }
        return (entries, budgetTruncated, matched)
    }

    /// The result of a files-mode search after any broadening: the candidate
    /// entries, the query actually matched (post-broaden), whether the walk
    /// hit the visit budget, and an optional human note describing broadening.
    private struct FileSearchOutcome {
        let entries: [[String: Any]]
        let matchedQuery: String
        let truncated: Bool
        let note: String?
        /// Matches under the walk (exact unless `truncated`), this page's
        /// start, and the next page's start when more remain.
        let total: Int
        let offset: Int
        var nextOffset: Int? {
            let next = offset + entries.count
            return next < total ? next : nil
        }
    }

    /// "[total=350, returned=300, next_offset=300 …]" for a files-mode page
    /// that did not exhaust the matches; nil when it did.
    private static func filesPagingNote(_ found: FileSearchOutcome) -> String? {
        guard let next = found.nextOffset else { return nil }
        return
            "[total=\(found.total), returned=\(found.entries.count), offset=\(found.offset), "
            + "next_offset=\(next) — \(found.total - next) more match(es). Call file_search again with "
            + "`offset: \(next)` (same pattern/path/max_results) to continue.]"
    }

    /// Files-mode search with bounded broaden-on-empty. Runs the query as
    /// given; if it finds nothing AND the query has multiple tokens, retries
    /// with the longest token, then the next-longest — at most 2 retries —
    /// returning the first non-empty candidate set. The tokenizer is dumb on
    /// purpose (length-sorted alphanumeric tokens); no natural-language
    /// cleverness. Never decides which match the user meant.
    private func searchFilesByName(root: URL, query: String, maxResults: Int, offset: Int = 0) throws
        -> FileSearchOutcome
    {
        let first = try collectFileMatches(root: root, glob: query, maxResults: maxResults, offset: offset)
        let empty = FileSearchOutcome(
            entries: [],
            matchedQuery: query,
            truncated: first.truncated,
            note: first.total > 0 && offset >= first.total
                ? "(offset \(offset) is past the last match; '\(query)' has \(first.total) match(es) — "
                    + "re-issue with a smaller `offset`)"
                : nil,
            total: first.total,
            offset: offset
        )
        if !first.entries.isEmpty {
            return FileSearchOutcome(
                entries: first.entries,
                matchedQuery: query,
                truncated: first.truncated,
                note: nil,
                total: first.total,
                offset: offset
            )
        }
        // A paging overrun (matches exist, page is past them) is not "no
        // match" — never broaden it onto a different query.
        guard first.total == 0 else { return empty }

        let tokens = Self.broadeningTokens(query)
        guard tokens.count > 1 else { return empty }
        for token in tokens.prefix(2) where token != query {
            let broadened = try collectFileMatches(root: root, glob: token, maxResults: maxResults, offset: offset)
            if !broadened.entries.isEmpty {
                return FileSearchOutcome(
                    entries: broadened.entries,
                    matchedQuery: token,
                    truncated: broadened.truncated,
                    note: "(no match for '\(query)'; broadened to '\(token)')",
                    total: broadened.total,
                    offset: offset
                )
            }
        }
        return empty
    }

    /// Split a filename query into distinctive tokens for broaden-on-empty,
    /// longest first (the distinctive token is usually the longest). Splits on
    /// whitespace / `_` / `-` / `.` and drops tokens with no alphanumerics
    /// (so a bare `*` never becomes a broaden target).
    private static func broadeningTokens(_ query: String) -> [String] {
        let separators = CharacterSet(charactersIn: " \t\n_-.")
        return query.components(separatedBy: separators)
            .filter { token in token.contains(where: { $0.isLetter || $0.isNumber }) }
            .sorted { $0.count > $1.count }
    }

    /// Wrap a files-mode search outcome into a `kind:"search"` envelope. On a
    /// non-empty result the candidates are returned for the model to pick
    /// among; on empty (after any broadening) it returns no candidates plus a
    /// steer to list the parent directory or ask the user — the tool never
    /// guesses which file was meant.
    private func filesSearchEnvelope(originalQuery: String, found: FileSearchOutcome) -> String {
        if found.entries.isEmpty {
            let steer =
                found.note
                ?? "No file names matched '\(originalQuery)'. `target: \"files\"` only matches names; "
                + "search inside files with `target: \"content\"`. List the parent directory with "
                + "`file_read` to see what's there, or ask the user which file they mean."
            return ToolEnvelope.search(
                tool: name,
                query: originalQuery,
                entries: [],
                truncated: found.truncated,
                warnings: found.truncated ? [steer, Self.searchBudgetWarning] : [steer],
                total: found.total,
                offset: found.offset
            )
        }
        var warnings: [String] = []
        if let note = found.note { warnings.append(note) }
        if let paging = Self.filesPagingNote(found) { warnings.append(paging) }
        if found.truncated { warnings.append(Self.searchBudgetWarning) }
        return ToolEnvelope.search(
            tool: name,
            query: found.matchedQuery,
            entries: found.entries,
            truncated: found.truncated,
            warnings: warnings.isEmpty ? nil : warnings,
            total: found.total,
            offset: found.offset,
            nextOffset: found.nextOffset
        )
    }

    /// Warning-array form of `budgetTruncationNote` (no leading newlines) for
    /// the structured `search` envelope.
    private static let searchBudgetWarning =
        "Search stopped after scanning the entry limit; results may be incomplete — narrow the "
        + "`path` or use a more specific token."

    /// One content-search pass: the requested page of matches plus the state
    /// the envelope reports (more-exists probe, skipped files, entry budget).
    struct ContentScan {
        var results: [String] = []
        var totalMatches = 0
        var moreMatches = false
        /// Files the search never looked inside (binary extension, over the
        /// size cap, undecodable, or an unextractable document). Tallied so
        /// "No matches" can't silently mean "the file you care about was
        /// skipped", and so the note names WHICH kinds were left out.
        var skippedFiles = ContentSearchSkipTally()
        var budgetTruncated = false
    }

    private func scanContent(
        _ searchURL: URL,
        isDirectory: Bool,
        pattern contentPattern: ContentSearchPattern,
        filePattern: String?,
        maxResults: Int,
        offset: Int
    ) async throws -> ContentScan {
        var scan = ContentScan()
        // Content paging: skip the first `offset` matches, collect up to
        // `maxResults`, and look for ONE more so the footer can say "more
        // matches exist — call again with offset: N" without reading every
        // remaining file (a full total would cost the whole scan).
        var skipRemaining = offset
        let collectCap = maxResults + 1
        let documentBudget = DocumentSearchBudget()

        if isDirectory {
            // Search directory recursively
            let enumerator = FileManager.default.enumerator(
                at: searchURL,
                includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                options: [.skipsHiddenFiles]
            )

            // Proper glob → regex conversion: all metacharacters escaped, so
            // `*.+(test)*` can't silently become a regex that matches nothing.
            let fileRegex = filePattern.flatMap {
                try? NSRegularExpression(pattern: FolderToolHelpers.globToRegex($0))
            }
            var visited = 0
            while let fileURL = enumerator?.nextObject() as? URL {
                guard scan.totalMatches < collectCap else { break }
                guard
                    try FolderToolHelpers.searchStepWithinBudget(
                        visited: &visited,
                        limit: maxEntriesVisited
                    )
                else {
                    scan.budgetTruncated = true
                    break
                }

                let resourceValues = try? fileURL.resourceValues(forKeys: [
                    .isRegularFileKey, .isDirectoryKey,
                ])
                if FolderToolHelpers.pruneSearchDirectory(
                    fileURL,
                    isDirectory: resourceValues?.isDirectory == true,
                    enumerator: enumerator
                ) {
                    continue
                }
                guard resourceValues?.isRegularFile == true else { continue }

                // Combined-mode secret denylist: never return contents of
                // a non-hidden secret (`server.pem`, `id_rsa`, …). `.env`
                // and other dotfiles are already excluded by
                // `.skipsHiddenFiles`; this catches the rest.
                if FolderToolHelpers.shouldRefuseSecret(fileURL: fileURL) {
                    continue
                }

                if filePattern != nil {
                    let name = fileURL.lastPathComponent
                    guard let fileRegex,
                        fileRegex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
                    else { continue }
                }

                // Search file
                switch try await searchFile(
                    fileURL,
                    pattern: contentPattern,
                    maxResults: collectCap - scan.totalMatches + skipRemaining,
                    documentBudget: documentBudget
                ) {
                case .matches(var matches):
                    let drop = min(skipRemaining, matches.count)
                    skipRemaining -= drop
                    matches.removeFirst(drop)
                    scan.results.append(contentsOf: matches)
                    scan.totalMatches += matches.count
                case .skipped(let reason):
                    scan.skippedFiles.record(reason)
                }
            }
        } else {
            // Search single file
            switch try await searchFile(
                searchURL,
                pattern: contentPattern,
                maxResults: collectCap + skipRemaining,
                documentBudget: documentBudget
            ) {
            case .matches(var matches):
                let drop = min(skipRemaining, matches.count)
                skipRemaining -= drop
                matches.removeFirst(drop)
                scan.results.append(contentsOf: matches)
                scan.totalMatches = matches.count
            case .skipped(let reason):
                scan.skippedFiles.record(reason)
            }
        }
        // The (maxResults + 1)th match is the "more exists" probe, never
        // returned.
        scan.moreMatches = scan.results.count > maxResults
        if scan.moreMatches {
            scan.results.removeLast(scan.results.count - maxResults)
            scan.totalMatches = maxResults
        }
        return scan
    }

    /// Content-search matcher: a case-insensitive substring, or the
    /// case-insensitive regex retried when that substring finds nothing.
    struct ContentSearchPattern: @unchecked Sendable {
        let text: String
        private let regex: NSRegularExpression?

        private init(text: String, regex: NSRegularExpression?) {
            self.text = text
            self.regex = regex
        }

        static func literal(_ text: String) -> ContentSearchPattern {
            ContentSearchPattern(text: text, regex: nil)
        }

        /// The regex retry for a pattern written in grep syntax, or nil. Only
        /// unmistakable regex syntax qualifies (`|()[]\^$+{}`, `.*`, `.+`): a
        /// bare `*`, `?`, or `.` reads as a glob or a filename, and an empty
        /// content search for those keeps falling through to files mode.
        static func regexRetry(_ text: String) -> ContentSearchPattern? {
            let signalsRegex =
                text.contains(where: { "|()[]\\^$+{}".contains($0) })
                || text.contains(".*") || text.contains(".+")
            guard signalsRegex,
                let regex = try? NSRegularExpression(pattern: text, options: [.caseInsensitive])
            else { return nil }
            return ContentSearchPattern(text: text, regex: regex)
        }

        func matches(_ haystack: String) -> Bool {
            guard let regex else { return haystack.localizedCaseInsensitiveContains(text) }
            return regex.firstMatch(in: haystack, range: NSRange(haystack.startIndex..., in: haystack)) != nil
        }
    }

    /// Outcome of attempting a content search of one file. `skipped` is
    /// distinct from "searched and found nothing" so the caller can COUNT
    /// skips — otherwise "No matches" silently lies about files that were
    /// never looked at.
    enum ContentSearchFileOutcome {
        /// File was searched; the array may be empty (no hits).
        case matches([String])
        /// File was never searched: binary extension, over the size cap,
        /// or not decodable as UTF-8.
        case skipped(ContentSearchSkipReason)
    }

    /// Why a file was not searched — tallied so the skipped note can say
    /// which kinds were left out instead of a bare count.
    enum ContentSearchSkipReason: Equatable {
        /// Media/archive/executable extension: never searchable.
        case binaryExtension
        /// Text file over `maxContentSearchFileBytes`.
        case tooLarge
        /// Not decodable as UTF-8 (or unreadable).
        case undecodable
        /// A document (PDF/Word/PowerPoint/Excel) that could not be
        /// extracted: over the document cap, no adapter, parse failure, or
        /// the per-search document budget was spent.
        case document(extension: String)
    }

    /// Tally of skipped files for the search note.
    struct ContentSearchSkipTally {
        var binary = 0
        var tooLarge = 0
        var undecodable = 0
        var documents = 0
        var documentExtensions: Set<String> = []

        var total: Int { binary + tooLarge + undecodable + documents }

        mutating func record(_ reason: ContentSearchSkipReason) {
            switch reason {
            case .binaryExtension: binary += 1
            case .tooLarge: tooLarge += 1
            case .undecodable: undecodable += 1
            case .document(let ext):
                documents += 1
                documentExtensions.insert(ext)
            }
        }
    }

    /// Documents extracted per search before further documents are
    /// reported as skipped — keeps one search from extracting a whole
    /// archive of PDFs cold (the cache makes the next search cheap).
    static let maxDocumentsExtractedPerSearch = 200

    /// Per-search counter of document extractions (cold or cached).
    private final class DocumentSearchBudget: @unchecked Sendable {
        private let lock = NSLock()
        private var extracted = 0
        func take() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard extracted < FileSearchTool.maxDocumentsExtractedPerSearch else { return false }
            extracted += 1
            return true
        }
    }

    private func searchFile(
        _ url: URL,
        pattern: ContentSearchPattern,
        maxResults: Int,
        documentBudget: DocumentSearchBudget
    ) async throws -> ContentSearchFileOutcome {
        try Task.checkCancellation()
        let ext = url.pathExtension.lowercased()
        // Documents are searched through their extracted text (same
        // adapters as `file_read`), with page/slide/sheet locators.
        if DocumentTextExtractionCache.isSearchableDocument(extension: ext) {
            return try await searchDocument(
                url,
                ext: ext,
                pattern: pattern,
                maxResults: maxResults,
                documentBudget: documentBudget
            )
        }
        // Skip obvious binaries by extension and any file over the size cap
        // before loading it into memory; the UTF-8 decode below is the final
        // backstop for misnamed or unexpectedly-large text.
        if FolderToolHelpers.contentSearchSkippedExtensions.contains(ext) {
            return .skipped(.binaryExtension)
        }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
            size > FolderToolHelpers.maxContentSearchFileBytes
        {
            return .skipped(.tooLarge)
        }
        let content: String
        do {
            guard let loaded = try await contentReader(url) else { return .skipped(.undecodable) }
            content = loaded
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .skipped(.undecodable)
        }

        guard let rootPath else { return .skipped(.undecodable) }
        // Most files don't match: one pass over the text instead of
        // splitting it into lines. A match in a line is a match in the text.
        guard pattern.matches(content) else { return .matches([]) }
        let relativePath = FolderToolHelpers.resultPath(for: url, under: rootPath)

        let lines = FolderToolHelpers.contentLines(content)
        var matches: [String] = []

        for (index, line) in lines.enumerated() {
            try Task.checkCancellation()
            guard matches.count < maxResults else { break }

            if pattern.matches(line) {
                let lineNum = index + 1
                matches.append("\(relativePath):\(lineNum): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }

        return .matches(matches)
    }

    /// Content search inside one document. Matches are rendered as
    /// `path [page 3]: text` — the bracketed locator replaces the line
    /// number because the text is an extracted layer, not the file's bytes.
    private func searchDocument(
        _ url: URL,
        ext: String,
        pattern: ContentSearchPattern,
        maxResults: Int,
        documentBudget: DocumentSearchBudget
    ) async throws -> ContentSearchFileOutcome {
        guard documentBudget.take() else { return .skipped(.document(extension: ext)) }
        let extracted: ExtractedDocumentText
        do {
            extracted = try await DocumentTextExtractionCache.shared.units(for: url)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .skipped(.document(extension: ext))
        }
        guard let rootPath else { return .skipped(.document(extension: ext)) }
        let relativePath = FolderToolHelpers.resultPath(for: url, under: rootPath)
        var matches: [String] = []
        for unit in extracted.units {
            try Task.checkCancellation()
            guard matches.count < maxResults else { break }
            if pattern.matches(unit.text) {
                matches.append("\(relativePath) [\(unit.locator)]: \(unit.text)")
            }
        }
        return .matches(matches)
    }

    /// Read at most the content-search byte limit on a detached worker whose
    /// file descriptor remains owned by this call. Cancellation closes the
    /// live handle before draining the worker, so a blocked host/network read
    /// cannot outlive a stopped spawned run. Invalid UTF-8 and files that grow
    /// past the cap retain the prior `skipped` behavior.
    private static func readContentCancellationAware(_ url: URL) async throws -> String? {
        let owner = ContentReadOwner(url: url)
        let worker = Task.detached(priority: .userInitiated) {
            try owner.read(
                maxBytes: FolderToolHelpers.maxContentSearchFileBytes,
                chunkBytes: 64 * 1024
            )
        }

        do {
            let data = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                owner.requestAbort()
                worker.cancel()
            }
            try Task.checkCancellation()
            guard let data else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    /// Synchronous `FileHandle.read` itself does not observe Swift task
    /// cancellation. This owner supplies the missing hard-abort edge by closing
    /// the handle from the cancellation handler, then the caller awaits the
    /// worker's termination before returning.
    private final class ContentReadOwner: @unchecked Sendable {
        private let url: URL
        private let lock = NSLock()
        private var handle: FileHandle?
        private var abortRequested = false

        init(url: URL) {
            self.url = url
        }

        func read(maxBytes: Int, chunkBytes: Int) throws -> Data? {
            try Task.checkCancellation()
            let opened = try FileHandle(forReadingFrom: url)

            lock.lock()
            if abortRequested {
                lock.unlock()
                try? opened.close()
                throw CancellationError()
            }
            handle = opened
            lock.unlock()

            defer { finish(opened) }

            var data = Data()
            data.reserveCapacity(maxBytes)
            while data.count <= maxBytes {
                try Task.checkCancellation()
                let remaining = (maxBytes + 1) - data.count
                let count = min(chunkBytes, remaining)
                guard let chunk = try opened.read(upToCount: count), !chunk.isEmpty else {
                    break
                }
                data.append(chunk)
            }
            try Task.checkCancellation()
            return data.count > maxBytes ? nil : data
        }

        func requestAbort() {
            lock.lock()
            abortRequested = true
            let opened = handle
            handle = nil
            lock.unlock()
            try? opened?.close()
        }

        private func finish(_ opened: FileHandle) {
            lock.lock()
            if handle === opened {
                handle = nil
            }
            lock.unlock()
            try? opened.close()
        }
    }
}

// MARK: Shell Run Tool

struct ShellRunTool: OsaurusTool, PermissionedTool {
    /// The app's environment with the login shell's PATH, so version-manager toolchains (mise, nvm, asdf, …)
    /// resolve the way they do in the user's terminal (#3050). Relative entries are dropped so a file the agent
    /// writes into the working folder cannot shadow a real command.
    static func childEnvironment(inherited: [String: String], loginShellEntries: [String]?) -> [String: String] {
        var env = inherited
        env["PATH"] = ExecutableLocator.childPath(inherited: inherited, loginShellEntries: loginShellEntries)
            .split(separator: ":").filter { $0.hasPrefix("/") }
            .joined(separator: ":")
        return env
    }

    /// Waits for the bounded login-shell probe (5 s, run once and cached) like the MCP transport does: an
    /// early call that read the cache while the launch prewarm was still running would miss nvm/fnm, which
    /// have no static shim directory. A failed probe still gets the inherited PATH plus fallbacks.
    static func resolvedChildEnvironment(
        inherited: [String: String],
        loginShellEntries: (() async -> [String]?)? = nil
    ) async -> [String: String] {
        let entries: [String]?
        if let loginShellEntries {
            entries = await loginShellEntries()
        } else {
            entries = await LoginShellPath.shared.entries()
        }
        return childEnvironment(inherited: inherited, loginShellEntries: entries)
    }

    let name = "shell_run"
    let description =
        "Run a shell command in the working directory. **Reserve this for builds, tests, "
        + "git, processes, network calls, and filesystem mutations (`mv`/`cp`/`rm`/`mkdir`).** "
        + "For file IO, search, edit, write, and directory listing, prefer the dedicated "
        + "`file_*` tools. This action requires approval. Long-running commands stream their "
        + "output live to the chat and the user can press [Terminate] at any time. Output is "
        + "truncated to 10,000 characters (head + tail kept). No built-in timeout: pass "
        + "`timeout: <seconds>` (1-3600) ONLY if you want a hard idle ceiling (kill the "
        + "process if no output for N seconds). Avoid `2>/dev/null` in pipelines — pipefail "
        + "is on and suppressing stderr will trigger an empty-output warning."
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "command": .object([
                "type": .string("string"),
                "description": .string("The shell command to execute"),
            ]),
            "timeout": .object([
                "type": .string("integer"),
                "description": .string(
                    "Optional idle timeout in seconds. Kills the process if it produces no "
                        + "output for this many seconds. Omit to run to completion (the user "
                        + "terminates from the chat card if needed)."
                ),
            ]),
            "background": .object([
                "type": .string("boolean"),
                "description": .string(
                    "VM only. Run a long-lived server or watcher as a tracked background job. "
                        + "Requires Background Processes to be enabled; rejected in Trusted Folder mode."
                ),
            ]),
        ]),
        "required": .array([.string("command")]),
    ])

    var requirements: [String] { ["permission:shell"] }
    var defaultPermissionPolicy: ToolPermissionPolicy { .ask }
    var mutatesHostFolder: Bool { true }

    /// Opaque (full before/after scan); when the folder is too large to
    /// scan, a simple `mv`/`cp`/`rm`/`mkdir` still names its paths.
    func fallbackMutationTargets(argumentsJSON: String) -> [String]? {
        guard let command = FileChangeCapture.declaredPaths(argumentsJSON, keys: ["command"])?.first,
            let root = ChatExecutionContext.currentFolderRoot
        else { return nil }
        return ShellMutationPlanner.targets(command: command, rootPath: root)
    }

    /// Streaming exec opts out of the registry's wall-clock cap. Long
    /// commands rely on the user's [Terminate] button + the optional
    /// `timeout` (idle ceiling) as the safety net.
    var bypassRegistryTimeout: Bool { true }

    private let fixedRootPath: URL?

    init(rootPath: URL? = nil) {
        self.fixedRootPath = rootPath
    }

    /// Rewrites host paths under the container share (the host side of the
    /// VirtioFS mount) to the `/workspace/...` paths the VM sees. Exact
    /// prefix mapping only; nothing else in the command is touched.
    static func mappingShareToVM(_ command: String) -> String {
        let hostRoot = OsaurusPaths.containerWorkspace().standardized.path
        guard !hostRoot.isEmpty, command.contains(hostRoot) else { return command }
        return command.replacingOccurrences(of: hostRoot, with: WorkspaceShareRoute.mountPoint)
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        // A workflow runs every shell step in its own sandbox environment,
        // in the run workspace (which the host shares), whatever folder root
        // the caller has.
        if let workflow = ChatExecutionContext.workflowSandbox {
            if coerceBool(args["background"]) == true {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "`background` is not available in a workflow step.",
                    field: "background",
                    expected: "omit",
                    tool: name
                )
            }
            var routed = args
            routed["cwd"] = workflow.inVMWorkingDirectory
            // `{{run.workspace}}` binds to the host side of the share; the
            // VM sees the same directory under `/workspace`.
            if let command = args["command"] as? String {
                routed["command"] = Self.mappingShareToVM(command)
            }
            let data = (try? JSONSerialization.data(withJSONObject: routed)) ?? Data()
            return try await sandboxBridgeExec(
                workflow.bridge, argumentsJSON: String(data: data, encoding: .utf8) ?? argumentsJSON)
        }

        if FolderToolHelpers.resolveRoot(fixed: fixedRootPath) == nil,
            let bridge = ChatExecutionContext.sandboxReadBridge
        {
            return try await sandboxBridgeExec(bridge, argumentsJSON: argumentsJSON)
        }

        if coerceBool(args["background"]) == true {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "`background` is available only in VM Sandbox mode.",
                field: "background",
                expected: "omit in Trusted Folder mode",
                tool: name
            )
        }

        guard let rootPath = FolderToolHelpers.resolveRoot(fixed: fixedRootPath) else {
            return FolderToolHelpers.noActiveFolderEnvelope(tool: name)
        }

        let cmdReq = requireString(
            args,
            "command",
            expected: "shell command string (e.g. `ls -la`)",
            tool: name
        )
        guard case .value(let command) = cmdReq else {
            return cmdReq.failureEnvelope ?? ""
        }

        // Optional idle ceiling; nil = run forever (user terminates).
        // Clamped to 1...3600s — `0`/negative is treated as omitted (the
        // model almost certainly meant "no timeout", and an instant-kill
        // watchdog would terminate every command before its first byte),
        // and anything above an hour is capped. When the model passed no
        // timeout at all, a headless surface may supply a default via
        // `ChatExecutionContext.defaultShellIdleTimeout` (there is no
        // [Terminate] button on those surfaces).
        let requestedTimeout = Self.clampIdleTimeout(coerceInt(args["timeout"]))
        let idleTimeout: TimeInterval? =
            requestedTimeout ?? ChatExecutionContext.defaultShellIdleTimeout

        // `set -o pipefail` wrapping so a real upstream pipeline
        // failure surfaces as the rightmost non-zero exit instead of
        // being masked by `head` / `tee` / `cat`. zsh honours pipefail
        // identically to bash.
        let prefixedCommand = "set -o pipefail; \(command)"

        // Seatbelt confinement: writes outside the selected folder (+ temp
        // dirs) are kernel-denied and inherited by every child process.
        // Fail closed — never run the shell unconfined.
        let invocation: (executableURL: URL, arguments: [String])
        do {
            invocation = try ShellSandboxProfile.wrappedInvocation(
                executable: "/bin/zsh",
                arguments: ["-c", prefixedCommand],
                writableRoot: rootPath
            )
        } catch {
            return ToolEnvelope.failure(
                kind: .unavailable,
                message: "Cannot confine `shell_run` to the working folder: "
                    + error.localizedDescription,
                tool: name,
                retryable: false
            )
        }

        let process = Process()
        process.executableURL = invocation.executableURL
        process.arguments = invocation.arguments
        process.currentDirectoryURL = rootPath
        var childEnv = await Self.resolvedChildEnvironment(inherited: ProcessInfo.processInfo.environment)
        // Inside `ShellSandboxProfile`, macOS forbids nested `sandbox_apply`, which
        // otherwise crashes `swift-plugin-server` during Swift/SwiftUI macro
        // expansion in `xcodebuild`. Exporting `XCODE_XCCONFIG_FILE` disables the
        // nested compiler/script sandboxes while keeping the outer write confinement
        // intact. Respect any user-supplied `XCODE_XCCONFIG_FILE`.
        if childEnv["XCODE_XCCONFIG_FILE"] == nil,
            let xcconfigPath = ShellSandboxProfile.ensureXcodeSandboxConfigFile()
        {
            childEnv["XCODE_XCCONFIG_FILE"] = xcconfigPath
        }
        process.environment = childEnv

        // Reject invalid strings before allocating streaming pipes or registering
        // a live execution. The shared launch helper also validates other callers.
        try ProcessInputValidation.validate(process)

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        // Live streaming wiring: incrementally read from both pipes,
        // appending to a per-stream buffer (for the model's final
        // result) AND broadcasting to a LiveExecSink (for the chat UI).
        // `lastActivity` powers the optional idle-timeout watchdog.
        let collector = ShellRunOutputCollector()
        let sink = LiveExecSink()

        installPipeReader(
            pipe: stdoutPipe,
            collector: collector,
            isStderr: false,
            sink: sink
        )
        installPipeReader(
            pipe: stderrPipe,
            collector: collector,
            isStderr: true,
            sink: sink
        )

        // Register the live entry BEFORE starting the process so the
        // chat card can mount its viewer immediately.
        let toolCallId = ChatExecutionContext.currentToolCallId ?? UUID().uuidString
        let processBox = ShellRunProcessBox(process: process)
        let terminate: @Sendable (Int) async -> Void = { graceSeconds in
            sink.requestTerminate()
            await processBox.terminateWithGrace(graceSeconds: graceSeconds)
        }

        await LiveExecRegistry.shared.register(
            LiveExecRegistry.Entry(
                toolCallId: toolCallId,
                pid: "",
                command: command,
                startedAt: Date(),
                outputPublisher: sink.outputPublisher,
                statusPublisher: sink.statusPublisher,
                currentStatus: { sink.currentStatus },
                seed: { await sink.bufferedSnapshot() },
                terminate: terminate
            )
        )

        // Idle-timeout watchdog. Only runs when `idleTimeout` is set;
        // resets implicitly on every chunk via `collector.lastActivity`.
        // A watchdog kill is flagged on the collector so the result
        // envelope can say WHY output stopped (`killed_by: idle_timeout`)
        // instead of looking like a spontaneous non-zero exit.
        let idleWatcher: Task<Void, Never>?
        if let idleTimeout {
            idleWatcher = Task.detached { @Sendable in
                let pollNanos: UInt64 = 1_000_000_000
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: pollNanos)
                    if Task.isCancelled { return }
                    let last = collector.lastActivity
                    if Date().timeIntervalSince(last) >= idleTimeout {
                        collector.markIdleKilled()
                        await processBox.terminate()
                        return
                    }
                }
            }
        } else {
            idleWatcher = nil
        }

        defer {
            idleWatcher?.cancel()
        }

        do {
            // Stopping the chat run must stop the command too; otherwise it
            // keeps running after the card already reads "Stopped".
            try await withTaskCancellationHandler {
                try await FolderToolHelpers.runProcessAsync(process)
            } onCancel: {
                Task { await terminate(2) }
            }
        } catch {
            sink.markExited(code: -1)
            await LiveExecRegistry.shared.unregister(toolCallId: toolCallId)
            throw FolderToolError.operationFailed("Failed to execute command: \(error)")
        }

        // Drain anything buffered in the pipes after exit (the
        // readabilityHandlers stop firing once the process closes its
        // end). `availableData` returns the residual bytes.
        collector.appendDrain(
            stdoutData: stdoutPipe.fileHandleForReading.availableData,
            stderrData: stderrPipe.fileHandleForReading.availableData,
            sink: sink
        )

        // Stop the readabilityHandlers — Foundation leaves them wired
        // even after the process exits, which keeps the FileHandle
        // alive.
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil

        let exitCode = process.terminationStatus
        sink.markExited(code: exitCode)
        await LiveExecRegistry.shared.unregister(toolCallId: toolCallId)

        let (stdoutText, stderrText) = collector.snapshot()
        let trimmedStdout = stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedStderr = stderrText.trimmingCharacters(in: .whitespacesAndNewlines)

        var payload: [String: Any] = [
            "stdout": truncateOutput(trimmedStdout),
            "stderr": truncateOutput(trimmedStderr),
            "exit_code": Int(exitCode),
            "working_directory": rootPath.standardizedFileURL.path,
        ]
        if sink.terminationReason == .user {
            payload["killed_by"] = "user"
        } else if collector.wasIdleKilled, let idleTimeout {
            payload["killed_by"] = "idle_timeout"
            payload["idle_timeout_seconds"] = Int(idleTimeout)
        }
        var warnings = diagnosticWarnings(
            command: command,
            exitCode: exitCode,
            stdout: trimmedStdout,
            stderr: trimmedStderr,
            workingDirectory: rootPath.standardizedFileURL.path
        )
        if payload["killed_by"] as? String == "idle_timeout", let idleTimeout {
            warnings.append(
                "Process was killed by the idle-timeout watchdog: no output for \(Int(idleTimeout))s. "
                    + "The command did not finish on its own — the output above is incomplete."
            )
        }

        if let setId = ChatExecutionContext.currentChangeSetId {
            payload["operation_id"] = setId.uuidString
        }

        return ToolEnvelope.success(
            tool: name,
            result: payload,
            warnings: warnings.isEmpty ? nil : warnings
        )
    }

    /// Clamp the model-supplied idle timeout to 1...3600 seconds. `nil`,
    /// zero, and negative all mean "omitted" — zero/negative would
    /// otherwise arm a watchdog that kills the process before it can emit
    /// a single byte.
    static func clampIdleTimeout(_ raw: Int?) -> TimeInterval? {
        guard let raw, raw > 0 else { return nil }
        return TimeInterval(min(raw, 3600))
    }

    /// Install a `readabilityHandler` that streams every chunk into
    /// the collector AND the sink. Closes both sides cleanly on EOF
    /// so the FileHandle isn't leaked.
    ///
    /// Both sinks here are non-blocking and synchronous: `sink.write`
    /// just hits a PassthroughSubject; `collector.append` is a single
    /// lock-guarded Data append. We deliberately AVOID `Task { … }`
    /// per chunk — on a chatty pipe that fires the handler thousands
    /// of times a second the per-Task overhead dominates the actual
    /// work, swamping the cooperative thread pool and starving the
    /// process drain that actually frees the pipe.
    private func installPipeReader(
        pipe: Pipe,
        collector: ShellRunOutputCollector,
        isStderr: Bool,
        sink: LiveExecSink
    ) {
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            try? sink.write(chunk)
            collector.append(chunk, isStderr: isStderr)
        }
    }

    /// Tail-biased like `sandbox_exec`: for build/test output the failure
    /// summary the model needs lives at the end.
    private func truncateOutput(_ output: String) -> String {
        HeadTailTruncation.apply(
            output,
            cap: ToolOutputCaps.shellOutput,
            headFraction: 0.4,
            hint: "pipe through `grep`/`tail` or redirect to a file and use file_read to see the rest"
        )
    }
}

/// Per-call output collector for `ShellRunTool`. Splits the streaming
/// chunks back into stdout / stderr (the underlying `Pipe`s feed two
/// separate `readabilityHandler`s on Foundation's IO queue).
///
/// Was an `actor` originally, which serialised updates cleanly but
/// forced every `installPipeReader` callback to spawn a `Task` per
/// chunk. On a chatty pipe (think `cargo build` or `npm install`)
/// that's hundreds of Tasks per second — enough to swamp the
/// cooperative thread pool and starve the process drain. A plain
/// `NSLock` guards the same data with no scheduling overhead, and
/// every callsite is already short and non-blocking.
final class ShellRunOutputCollector: @unchecked Sendable {
    /// Per-stream retention. The model sees at most
    /// `ToolOutputCaps.shellOutput` characters (head + tail) and the live
    /// card has its own 1 MB seed, so a command that prints for hours must
    /// not grow this copy without limit.
    static let streamHeadCapBytes = 1 << 20
    static let streamTailCapBytes = 1 << 20

    private let lock = NSLock()
    private var stdoutBuf = HeadTailByteCapture(
        headCap: ShellRunOutputCollector.streamHeadCapBytes,
        tailCap: ShellRunOutputCollector.streamTailCapBytes)
    private var stderrBuf = HeadTailByteCapture(
        headCap: ShellRunOutputCollector.streamHeadCapBytes,
        tailCap: ShellRunOutputCollector.streamTailCapBytes)
    private var _lastActivity = Date()
    private var _idleKilled = false

    var lastActivity: Date {
        lock.withLock { _lastActivity }
    }

    /// True when the idle-timeout watchdog terminated the process. Set by
    /// the watchdog task BEFORE it sends the terminate, read after exit to
    /// stamp `killed_by: "idle_timeout"` on the result envelope.
    var wasIdleKilled: Bool {
        lock.withLock { _idleKilled }
    }

    func markIdleKilled() {
        lock.withLock { _idleKilled = true }
    }

    func append(_ chunk: Data, isStderr: Bool) {
        lock.withLock {
            if isStderr {
                stderrBuf.append(chunk)
            } else {
                stdoutBuf.append(chunk)
            }
            _lastActivity = Date()
        }
    }

    /// Append the residual bytes drained from the pipes after process
    /// exit, also pushing them through the live sink so the chat card
    /// sees the final flush. `availableData` may return empty data on
    /// each pipe; we no-op in that case.
    func appendDrain(stdoutData: Data, stderrData: Data, sink: LiveExecSink) {
        lock.withLock {
            if !stdoutData.isEmpty {
                stdoutBuf.append(stdoutData)
                try? sink.write(stdoutData)
            }
            if !stderrData.isEmpty {
                stderrBuf.append(stderrData)
                try? sink.write(stderrData)
            }
        }
    }

    func snapshot() -> (stdout: String, stderr: String) {
        lock.withLock { (stdoutBuf.string, stderrBuf.string) }
    }
}

/// Keeps the first `headCap` and the last `tailCap` bytes of a stream and
/// counts what fell between them.
struct HeadTailByteCapture {
    let headCap: Int
    let tailCap: Int
    private(set) var head = Data()
    private(set) var tail = Data()
    private(set) var omittedBytes = 0

    init(headCap: Int, tailCap: Int) {
        self.headCap = headCap
        self.tailCap = tailCap
    }

    mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        var rest = data[...]
        let room = headCap - head.count
        if room > 0 {
            head.append(rest.prefix(room))
            rest = rest.dropFirst(room)
        }
        guard !rest.isEmpty else { return }
        tail.append(contentsOf: rest)
        // Trim in batches so a chatty pipe doesn't memmove on every chunk.
        if tail.count > tailCap * 2 {
            omittedBytes += tail.count - tailCap
            tail = Data(tail.suffix(tailCap))
        }
    }

    var string: String {
        var excess = 0
        var tailBytes = tail
        if tailBytes.count > tailCap {
            excess = tailBytes.count - tailCap
            tailBytes = Data(tailBytes.suffix(tailCap))
        }
        let omitted = omittedBytes + excess
        guard omitted > 0 else {
            var all = head
            all.append(tailBytes)
            return String(decoding: all, as: UTF8.self)
        }
        return String(decoding: head, as: UTF8.self)
            + "\n… [\(omitted) bytes omitted] …\n"
            + String(decoding: tailBytes, as: UTF8.self)
    }
}

/// Lightweight Sendable wrapper around the host `Process` so the
/// terminate closure (which crosses task boundaries) can signal it
/// without tripping strict-concurrency on `Process` itself.
private actor ShellRunProcessBox {
    private let process: Process

    init(process: Process) {
        self.process = process
    }

    /// Send SIGTERM only — used by the idle-timeout watchdog where the
    /// "graceful then kill" escalation is overkill.
    func terminate() {
        guard process.isRunning else { return }
        process.terminate()  // SIGTERM
    }

    /// SIGTERM → grace → SIGKILL. Mirrors `ProcessHandleBox` for
    /// `sandbox_exec` so terminate-from-the-chat-card behaves the
    /// same across both tools.
    func terminateWithGrace(graceSeconds: Int) async {
        guard process.isRunning else { return }
        process.terminate()  // SIGTERM
        if graceSeconds > 0 {
            try? await Task.sleep(nanoseconds: UInt64(graceSeconds) * 1_000_000_000)
        }
        guard process.isRunning else { return }
        // Foundation has no SIGKILL helper; fall back to the POSIX
        // syscall via the process identifier.
        Darwin.kill(process.processIdentifier, SIGKILL)
    }
}

// MARK: - Git Tools

// MARK: Git Status Tool

struct GitStatusTool: OsaurusTool {
    let name = "git_status"
    let description = "Show the current git status including branch name and uncommitted changes."
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([:]),
        "required": .array([]),
    ])

    private let fixedRootPath: URL?

    init(rootPath: URL? = nil) {
        self.fixedRootPath = rootPath
    }

    func execute(argumentsJSON: String) async throws -> String {
        guard let rootPath = FolderToolHelpers.resolveRoot(fixed: fixedRootPath) else {
            return FolderToolHelpers.noActiveFolderEnvelope(tool: name)
        }
        let (output, exitCode) = try await FolderToolHelpers.runGitCommand(
            arguments: ["status"],
            in: rootPath
        )

        if exitCode != 0 {
            throw FolderToolError.operationFailed("git status failed: \(output)")
        }

        return ToolEnvelope.success(
            tool: name,
            text: output.isEmpty ? "No changes" : output
        )
    }
}

// MARK: Git Diff Tool

struct GitDiffTool: OsaurusTool {
    let name = "git_diff"
    let description =
        "Show git diff for files. Can show staged changes, unstaged changes, or diff between commits."
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "path": .object([
                "type": .string("string"),
                "description": .string("Optional file path to diff (default: all files)"),
            ]),
            "staged": .object([
                "type": .string("boolean"),
                "description": .string("Show staged changes only (default: false)"),
            ]),
            "commit": .object([
                "type": .string("string"),
                "description": .string("Optional commit hash or range to diff against"),
            ]),
        ]),
        "required": .array([]),
    ])

    private let fixedRootPath: URL?

    init(rootPath: URL? = nil) {
        self.fixedRootPath = rootPath
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        guard let rootPath = FolderToolHelpers.resolveRoot(fixed: fixedRootPath) else {
            return FolderToolHelpers.noActiveFolderEnvelope(tool: name)
        }

        // All three are optional; the preflight already drops empty-string
        // fillers (`path: ""`, `commit: ""`) so a plain `as? String` cleanly
        // yields nil when the model didn't intend to specify them.
        let filePath = args["path"] as? String
        let staged = coerceBool(args["staged"]) ?? false
        let commit = args["commit"] as? String

        // Validate `path` through the same resolver every other folder
        // tool uses. Previously the path went straight to `git diff --`,
        // which silently accepted absolute paths and `..`-style traversal.
        // The resolver throws `FolderToolError.invalidArguments` /
        // `pathOutsideRoot` so the model gets the standard message on a
        // bad path.
        if let filePath {
            _ = try FolderToolHelpers.resolvePath(filePath, rootPath: rootPath)
        }

        var arguments = ["diff"]
        if staged { arguments.append("--cached") }
        if let commit = commit { arguments.append(commit) }
        if let filePath = filePath { arguments.append(contentsOf: ["--", filePath]) }

        let (output, exitCode) = try await FolderToolHelpers.runGitCommand(
            arguments: arguments,
            in: rootPath
        )

        if exitCode != 0 {
            throw FolderToolError.operationFailed("git diff failed: \(output)")
        }

        // Head-biased: diffs are ordered by file, so the front carries
        // whole files while a prefix-only cut would silently drop the
        // trailing ones — keep both ends and say how to recover the middle.
        let truncated = HeadTailTruncation.apply(
            output,
            cap: ToolOutputCaps.gitDiff,
            headFraction: 0.6,
            hint: "re-run git_diff with `path` set to one file to see its full diff"
        )
        let text = truncated.isEmpty ? "No differences" : truncated
        return ToolEnvelope.success(tool: name, text: text)
    }
}

// MARK: Git Log Tool

struct GitLogTool: OsaurusTool {
    let name = "git_log"
    let description =
        "Show the commit history: hash, date, author, and subject of each commit, newest first. Use `since` for a time window such as \"7 days ago\" or \"2026-11-01\"."
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "since": .object([
                "type": .string("string"),
                "description": .string(
                    "Optional. Only commits after this time: \"7 days ago\", \"yesterday\", or a date like \"2026-11-01\"."
                ),
            ]),
            "limit": .object([
                "type": .string("integer"),
                "description": .string("Most commits to list (default 30, at most 200)."),
            ]),
            "stat": .object([
                "type": .string("boolean"),
                "description": .string("Also list the files each commit changed (default: false)."),
            ]),
        ]),
        "required": .array([]),
    ])

    static let defaultLimit = 30
    static let maxLimit = 200

    private let fixedRootPath: URL?

    init(rootPath: URL? = nil) {
        self.fixedRootPath = rootPath
    }

    /// The `git log` arguments for a call. `since` rides inside one
    /// `--since=` argument, so it can never become an option of its own.
    static func arguments(since: String?, limit: Int?, stat: Bool) -> [String] {
        let count = min(max(limit ?? defaultLimit, 1), maxLimit)
        var arguments = ["log", "--no-color", "--date=short", "--pretty=format:%h %ad %an%n    %s", "-n", "\(count)"]
        if let since = since?.trimmingCharacters(in: .whitespacesAndNewlines), !since.isEmpty {
            arguments.append("--since=\(since)")
        }
        if stat { arguments.append("--stat=100") }
        return arguments
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        guard let rootPath = FolderToolHelpers.resolveRoot(fixed: fixedRootPath) else {
            return FolderToolHelpers.noActiveFolderEnvelope(tool: name)
        }

        let since = args["since"] as? String
        let limit = ArgumentCoercion.int(args["limit"])
        let stat = coerceBool(args["stat"]) ?? false

        let (output, exitCode) = try await FolderToolHelpers.runGitCommand(
            arguments: Self.arguments(since: since, limit: limit, stat: stat),
            in: rootPath
        )

        if exitCode != 0 {
            if output.contains("does not have any commits yet") {
                return ToolEnvelope.success(tool: name, text: "No commits yet")
            }
            throw FolderToolError.operationFailed("git log failed: \(output)")
        }

        let truncated = HeadTailTruncation.apply(
            output,
            cap: ToolOutputCaps.gitDiff,
            headFraction: 0.8,
            hint: "re-run git_log with a smaller `limit` or a later `since`"
        )
        let empty = since.map { _ in "No commits in that time" } ?? "No commits yet"
        return ToolEnvelope.success(tool: name, text: truncated.isEmpty ? empty : truncated)
    }
}

// MARK: Git Commit Tool

struct GitCommitTool: OsaurusTool, PermissionedTool {
    let name = "git_commit"
    let description =
        "Stage and commit changes to git. This action requires approval. Optionally specify files to stage, otherwise runs `git add -A` to stage all tracked and untracked changes."
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "message": .object([
                "type": .string("string"),
                "description": .string("Commit message"),
            ]),
            "files": .object([
                "type": .string("array"),
                "items": .object([
                    "type": .string("string")
                ]),
                "description": .string(
                    "Optional array of file paths to stage (default: all changes)"
                ),
            ]),
        ]),
        "required": .array([.string("message")]),
    ])

    var requirements: [String] { ["permission:git"] }
    var defaultPermissionPolicy: ToolPermissionPolicy { .ask }

    private let fixedRootPath: URL?

    init(rootPath: URL? = nil) {
        self.fixedRootPath = rootPath
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        guard let rootPath = FolderToolHelpers.resolveRoot(fixed: fixedRootPath) else {
            return FolderToolHelpers.noActiveFolderEnvelope(tool: name)
        }

        let messageReq = requireString(
            args,
            "message",
            expected: "non-empty commit message",
            tool: name
        )
        guard case .value(let message) = messageReq else {
            return messageReq.failureEnvelope ?? ""
        }

        let files = coerceStringArray(args["files"])

        // Validate every staged path through the resolver — same security
        // boundary as the rest of the folder tools. `git add` would
        // otherwise silently accept absolutes / traversal.
        if let files {
            for file in files {
                _ = try FolderToolHelpers.resolvePath(file, rootPath: rootPath)
            }
        }

        // Stage files
        let stageArgs = (files != nil && !files!.isEmpty) ? ["add"] + files! : ["add", "-A"]
        let (stageOutput, stageExitCode) = try await FolderToolHelpers.runGitCommand(
            arguments: stageArgs,
            in: rootPath,
            confineWritesToDirectory: true
        )

        if stageExitCode != 0 {
            throw FolderToolError.operationFailed("git add failed: \(stageOutput)")
        }

        // Commit
        let (commitOutput, commitExitCode) = try await FolderToolHelpers.runGitCommand(
            arguments: ["commit", "-m", message],
            in: rootPath,
            confineWritesToDirectory: true
        )

        if commitExitCode != 0 {
            if commitOutput.contains("nothing to commit") {
                return ToolEnvelope.success(tool: name, text: "Nothing to commit")
            }
            throw FolderToolError.operationFailed("git commit failed: \(commitOutput)")
        }

        return ToolEnvelope.success(
            tool: name,
            text: "Committed successfully:\n\(commitOutput)"
        )
    }
}

// MARK: - Tool Factory

/// Factory for creating folder tool instances
enum FolderToolFactory {
    /// Build all core file tools. `share_artifact` is NOT here — it's a
    /// global built-in (registered in `ToolRegistry.registerBuiltInTools`)
    /// so it works in plain chat / folder / sandbox alike.
    ///
    /// Lean by design: filesystem mutations (`mv`, `rm`, `mkdir`)
    /// go through `shell_run` rather than discrete `file_move` /
    /// `file_delete` / `dir_create` tools so the model picks "shell
    /// command" once instead of differentiating near-identical tool
    /// names. `file_copy` is the one exception: a byte copy that is
    /// tracked in the operation log and undoable (shell `cp` is not).
    /// `shell_run` is loaded on every folder
    /// mount (not gated on a detected project type) so the prompt's
    /// "use `shell_run` for `mv`/`cp`/`rm`/`mkdir`" advice always
    /// matches the schema. Multi-step orchestration goes through
    /// `shell_run` chains or — when the chat is sandbox-mode —
    /// `sandbox_write_file` + `sandbox_exec`.
    /// `rootPath: nil` (the canonical process-wide registration) makes every
    /// tool resolve the EXECUTING chat's folder from the TaskLocal scope; a
    /// non-nil root pins the instance to that folder (tests, direct use).
    static func buildCoreTools(rootPath: URL? = nil) -> [OsaurusTool] {
        // `file_tree` is intentionally absent: `file_read` now lists a
        // directory when the path is one (the path carries the decision),
        // so a separate listing tool is just a redundant name the model
        // can mis-select. `FileTreeTool` remains as an internal lister
        // reused by `file_read`.
        return [
            FileReadTool(rootPath: rootPath),
            FileWriteTool(rootPath: rootPath),
            FileEditTool(rootPath: rootPath),
            FileOperationHistoryTool(rootPath: rootPath),
            FileUndoTool(rootPath: rootPath),
            FileSearchTool(rootPath: rootPath),
            // Unconditional by design: the KV prefix hash covers canonical
            // tool payloads, so availability of the PII model must degrade
            // in the tool RESULT, never change the tool LIST.
            DetectPIITool(rootPath: rootPath),
            RedactFileTool(rootPath: rootPath),
            ShellRunTool(rootPath: rootPath),
            // Binary-safe, undoable duplicate (host→host; host↔share when
            // a sandbox bridge is bound). Hidden in VM-only mode
            // (`ToolRegistry.hostWorkspaceOnlyToolNames`).
            FileCopyTool(rootPath: rootPath),
        ]
    }

    /// Build git tools. Visible when the executing chat's folder is a git
    /// repo (schema-filtered per request; the registration is process-wide).
    static func buildGitTools(rootPath: URL? = nil) -> [OsaurusTool] {
        return [
            GitStatusTool(rootPath: rootPath),
            GitDiffTool(rootPath: rootPath),
            GitLogTool(rootPath: rootPath),
            GitCommitTool(rootPath: rootPath),
        ]
    }
    // Note: no `allToolNames` helper — the live tool list is the source of
    // truth (via `FolderToolManager.folderToolNames`). A hand-maintained
    // mirror would silently go stale every time a tool is added, renamed,
    // or moved between Core/Git groups.
}

// MARK: - String Extension

extension String {
    func ranges(of searchString: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var start = self.startIndex
        while start < self.endIndex, let range = self.range(of: searchString, range: start ..< self.endIndex) {
            ranges.append(range)
            start = range.upperBound
        }
        return ranges
    }
}
