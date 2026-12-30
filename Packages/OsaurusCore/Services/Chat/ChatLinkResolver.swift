//
//  ChatLinkResolver.swift
//  osaurus
//
//  Classifies and resolves links clicked in chat text views (body markdown,
//  table cells, code blocks). Prevents scheme-less or unresolvable file links
//  from reaching NSWorkspace.open and triggering macOS Launch Services error -50.
//

import AppKit
import Foundation

// MARK: - Link Resolution Context

/// Per-chat filesystem context used when resolving file links clicked in chat.
public struct ChatLinkContext: Equatable, Sendable {
    /// Mapping between an agent's in-sandbox paths and their host directories.
    public struct SandboxMount: Equatable, Sendable {
        /// In-guest agent home path, e.g. `/workspace/agents/<linuxName>`.
        public var guestHome: String
        /// Host directory backing `guestHome`.
        public var hostHome: URL
        /// In-guest shared path, e.g. `/workspace/shared`.
        public var guestShared: String
        /// Host directory backing `guestShared`.
        public var hostShared: URL

        public init(
            guestHome: String,
            hostHome: URL,
            guestShared: String = "/workspace/shared",
            hostShared: URL = OsaurusPaths.containerSharedDir()
        ) {
            self.guestHome = guestHome
            self.hostHome = hostHome
            self.guestShared = guestShared
            self.hostShared = hostShared
        }

        public init(agentName: String) {
            self.guestHome = OsaurusPaths.inContainerAgentHome(agentName)
            self.hostHome = OsaurusPaths.containerAgentDir(agentName)
            self.guestShared = SandboxAgentPathScope.sharedMountPath
            self.hostShared = OsaurusPaths.containerSharedDir()
        }
    }

    /// Active working folder for the chat session, if any.
    public var workingFolder: URL?
    /// Active sandbox mount for the chat session, if any.
    public var sandboxMount: SandboxMount?
    /// Artifacts root directory (defaults to `OsaurusPaths.artifactsDir()`).
    public var artifactsRoot: URL
    /// Optional active session identifier so the current session's artifacts
    /// directory is checked before other sessions' artifact directories.
    public var sessionId: String?

    public init(
        workingFolder: URL? = nil,
        sandboxMount: SandboxMount? = nil,
        artifactsRoot: URL = OsaurusPaths.artifactsDir(),
        sessionId: String? = nil
    ) {
        self.workingFolder = workingFolder
        self.sandboxMount = sandboxMount
        self.artifactsRoot = artifactsRoot
        self.sessionId = sessionId
    }
}

// MARK: - Classification & Resolution Types

public enum ChatLinkClassification: Equatable, Sendable {
    /// Known web or app URL scheme (`http`, `https`, `mailto`, etc.).
    case externalURL(URL)
    /// `artifact:` / `artifact://` link naming an artifact file.
    case artifact(filename: String)
    /// `osaurus-knowledge://` link.
    case knowledge(URL)
    /// `file:` / `sandbox:` URL or scheme-less path/filename target (percent-decoded).
    case fileReference(path: String)
    /// Unknown or disallowed URL scheme (never passed to NSWorkspace).
    case unsupported(scheme: String, raw: String)
}

public enum ChatLinkResolution: Equatable, Sendable {
    case openExternal(URL)
    case openFile(URL)
    case revealArtifact(URL)
    case openKnowledge(URL)
    case fileNotFound(displayPath: String)
    case knowledgeNotFound
    case unsupportedLink(displayTarget: String)
}

// MARK: - ChatLinkResolver

public enum ChatLinkResolver {
    /// Web and app URL schemes safe to pass directly to `NSWorkspace.open`.
    public static let allowedExternalSchemes: Set<String> = [
        "http",
        "https",
        "mailto",
        "tel",
        "sms",
        "facetime",
        "facetime-audio",
        "maps",
        "webcal",
        "calshow",
        // Mail, Calendar, Reminders and Contacts deep links; the Apple app
        // tools return the last three as an item's `openURL`.
        "message",
        "ical",
        "x-apple-reminderkit",
        "addressbook",
        "x-apple.systempreferences",
        "osaurus",
        "huggingface",
    ]

    /// Schemes that name a local file. Some models write `sandbox:/path` for a
    /// file they made, whether the path is on this Mac or inside the sandbox;
    /// both resolve like `file:` and never reach `NSWorkspace` as written.
    private static let fileSchemes: Set<String> = ["file", "sandbox"]

    /// Classify a raw `.link` attribute value (`URL` or `String`) from an `NSTextView`.
    public static func classify(rawLink: Any) -> ChatLinkClassification {
        if let url = rawLink as? URL {
            return classify(url: url)
        }
        if let str = rawLink as? String {
            return classify(rawString: str)
        }
        return .unsupported(scheme: "", raw: String(describing: rawLink))
    }

    /// Classify a raw string link target (handles strings with unencoded spaces
    /// or non-ASCII characters that `URL(string:)` may reject).
    public static func classify(rawString: String) -> ChatLinkClassification {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .unsupported(scheme: "", raw: rawString)
        }
        if let url = URL(string: trimmed) {
            return classify(url: url)
        }
        // Raw string failed URL(string:) — check if it starts with a scheme prefix
        // before any path separator.
        if let scheme = leadingScheme(in: trimmed) {
            if fileSchemes.contains(scheme) {
                let afterScheme = String(trimmed.dropFirst(scheme.count + 1))
                let path = extractRawFilePath(from: afterScheme)
                return .fileReference(path: path)
            }
            if scheme == "artifact" {
                let afterScheme = String(trimmed.dropFirst("artifact:".count))
                let trimmedName = afterScheme.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let decoded = trimmedName.removingPercentEncoding ?? trimmedName
                return .artifact(filename: decoded)
            }
            return .unsupported(scheme: scheme, raw: trimmed)
        }
        let decoded = trimmed.removingPercentEncoding ?? trimmed
        return .fileReference(path: decoded)
    }

    /// Classify a `URL` link target.
    public static func classify(url: URL) -> ChatLinkClassification {
        guard let rawScheme = url.scheme, !rawScheme.isEmpty else {
            let decodedPath = extractSchemeLessPath(from: url)
            guard !decodedPath.isEmpty else {
                return .unsupported(scheme: "", raw: url.absoluteString)
            }
            return .fileReference(path: decodedPath)
        }

        let scheme = rawScheme.lowercased()
        if scheme == "artifact" {
            return .artifact(filename: extractArtifactFilename(from: url))
        }
        if scheme == KnowledgeLinkResolver.scheme {
            return .knowledge(url)
        }
        if fileSchemes.contains(scheme) {
            let decodedPath = extractFileURLPath(from: url)
            return .fileReference(path: decodedPath)
        }
        if allowedExternalSchemes.contains(scheme) {
            if (scheme == "http" || scheme == "https"), (url.host ?? "").isEmpty {
                return .unsupported(scheme: scheme, raw: url.absoluteString)
            }
            return .externalURL(url)
        }
        return .unsupported(scheme: scheme, raw: url.absoluteString)
    }

    /// Full classification + filesystem resolution for a clicked link.
    @MainActor
    public static func resolve(
        rawLink: Any,
        context: ChatLinkContext,
        knowledgeLookup: @MainActor (URL) -> URL? = KnowledgeLinkResolver.fileURL(from:)
    ) -> ChatLinkResolution {
        switch classify(rawLink: rawLink) {
        case .externalURL(let url):
            return .openExternal(url)

        case .artifact(let filename):
            guard !filename.isEmpty else {
                return .fileNotFound(displayPath: "artifact:")
            }
            if let found = resolveArtifactFile(
                named: filename,
                in: context.artifactsRoot,
                preferredContextId: context.sessionId,
                alreadyDecoded: true
            ) {
                return .revealArtifact(found)
            }
            return .fileNotFound(displayPath: filename)

        case .knowledge(let url):
            if let found = knowledgeLookup(url) {
                return .openKnowledge(found)
            }
            return .knowledgeNotFound

        case .fileReference(let path):
            guard !path.isEmpty else {
                return .fileNotFound(displayPath: String(describing: rawLink))
            }
            if let found = resolveFileReference(path, context: context, alreadyDecoded: true) {
                return .openFile(found)
            }
            return .fileNotFound(displayPath: path)

        case .unsupported(_, let raw):
            return .unsupportedLink(displayTarget: raw)
        }
    }

    /// Resolve a file reference against the ordered search locations:
    /// a. absolute host path as given
    /// b. relative to the chat's working folder
    /// c. sandbox path mapped to its host location (if the session has a sandbox mount)
    /// d. the artifacts directory
    ///
    /// First existing file wins. Percent-decodes before resolving (unless
    /// `alreadyDecoded` is true) and refuses `..` escapes out of the working
    /// folder, sandbox mount, or artifacts directory.
    public static func resolveFileReference(
        _ rawPath: String,
        context: ChatLinkContext,
        alreadyDecoded: Bool = false
    ) -> URL? {
        let decoded = alreadyDecoded ? rawPath : (rawPath.removingPercentEncoding ?? rawPath)
        guard !decoded.isEmpty, !decoded.contains("\0") else { return nil }

        // (a) Absolute host path as given.
        if decoded.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: decoded).standardizedFileURL
            if isExistingFile(candidate) {
                return candidate
            }
        }

        // (b) Relative to the chat's working folder.
        if let workingFolder = context.workingFolder,
            !decoded.hasPrefix("/"),
            !decoded.hasPrefix("~/")
        {
            if let found = resolveContainedRelativePath(decoded, within: workingFolder) {
                return found
            }
        }

        // (c) Sandbox path mapped to its host location, if the session has a sandbox mount.
        if let sandbox = context.sandboxMount {
            if let found = resolveSandboxPath(decoded, sandbox: sandbox) {
                return found
            }
        }

        // (d) The artifacts directory (same lookup as handleArtifactLink).
        if !decoded.hasPrefix("/"), !decoded.hasPrefix("~/") {
            if let found = resolveArtifactFile(
                named: decoded,
                in: context.artifactsRoot,
                preferredContextId: context.sessionId,
                alreadyDecoded: true
            ) {
                return found
            }
        }

        return nil
    }

    /// Look up an artifact file inside `artifactsRoot` (searching the active
    /// session's subdirectory first when known, then remaining context subdirs,
    /// then directly inside `artifactsRoot`). Refuses `..` and symlink escapes.
    public static func resolveArtifactFile(
        named rawName: String,
        in artifactsRoot: URL = OsaurusPaths.artifactsDir(),
        preferredContextId: String? = nil,
        alreadyDecoded: Bool = false
    ) -> URL? {
        let name = alreadyDecoded ? rawName : (rawName.removingPercentEncoding ?? rawName)
        guard !name.isEmpty, !name.contains("\0"), !name.hasPrefix("/"), !name.hasPrefix("~/") else {
            return nil
        }
        let components = name.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty, !components.contains("..") else { return nil }

        let standardizedRoot = artifactsRoot.standardizedFileURL
        let fm = FileManager.default

        if let preferredContextId, !preferredContextId.isEmpty, !preferredContextId.contains("/"),
            preferredContextId != ".", preferredContextId != ".."
        {
            let preferredDir = standardizedRoot.appendingPathComponent(preferredContextId, isDirectory: true)
            if let found = resolveContainedRelativePath(name, within: preferredDir),
                isContained(found, within: standardizedRoot)
            {
                return found
            }
        }

        if let entries = try? fm.contentsOfDirectory(
            at: standardizedRoot,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) {
            let sortedEntries = entries.sorted { $0.path < $1.path }
            for entry in sortedEntries {
                if let preferredContextId, entry.lastPathComponent == preferredContextId {
                    continue
                }
                guard isContained(entry, within: standardizedRoot) else { continue }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue else {
                    continue
                }
                if let found = resolveContainedRelativePath(name, within: entry),
                    isContained(found, within: standardizedRoot)
                {
                    return found
                }
            }
        }

        if let direct = resolveContainedRelativePath(name, within: standardizedRoot) {
            return direct
        }

        return nil
    }

    // MARK: - Private Resolution Helpers

    private static func resolveSandboxPath(_ decoded: String, sandbox: ChatLinkContext.SandboxMount) -> URL? {
        let components = decoded.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty, !components.contains("..") else { return nil }

        if decoded.hasPrefix("/") {
            let normalized = "/" + components.filter { $0 != "." }.joined(separator: "/")
            let roots: [(guest: String, host: URL)] = [
                (trimTrailingSlashes(sandbox.guestHome), sandbox.hostHome),
                (trimTrailingSlashes(sandbox.guestShared), sandbox.hostShared),
            ]
            for (guestRoot, hostRoot) in roots {
                guard !guestRoot.isEmpty else { continue }
                if normalized.hasPrefix(guestRoot + "/") {
                    let rel = String(normalized.dropFirst(guestRoot.count + 1))
                    if let found = resolveContainedRelativePath(rel, within: hostRoot) {
                        return found
                    }
                }
            }
            return nil
        }

        if decoded.hasPrefix("~/") {
            let rel = String(decoded.dropFirst(2))
            return resolveContainedRelativePath(rel, within: sandbox.hostHome)
        }

        return resolveContainedRelativePath(decoded, within: sandbox.hostHome)
    }

    /// Resolve a relative path strictly inside `root`, rejecting `..` components
    /// and symlinks pointing outside `root`. Returns the candidate only if it
    /// exists as a file (or macOS file package).
    static func resolveContainedRelativePath(_ relativePath: String, within root: URL) -> URL? {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"), !relativePath.contains("\0") else {
            return nil
        }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty, !components.contains("..") else { return nil }
        let cleaned = components.filter { $0 != "." }.joined(separator: "/")
        guard !cleaned.isEmpty else { return nil }

        let standardizedRoot = root.standardizedFileURL
        let candidate = standardizedRoot.appendingPathComponent(cleaned).standardizedFileURL
        guard hasDirectoryPrefix(candidate.path, rootPath: standardizedRoot.path) else {
            return nil
        }
        guard isExistingFile(candidate) else { return nil }
        guard isContained(candidate, within: standardizedRoot) else { return nil }
        return candidate
    }

    private static func isContained(_ url: URL, within root: URL) -> Bool {
        let realRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let realTarget = url.standardizedFileURL.resolvingSymlinksInPath()
        return hasDirectoryPrefix(realTarget.path, rootPath: realRoot.path)
    }

    private static func hasDirectoryPrefix(_ path: String, rootPath: String) -> Bool {
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return path.hasPrefix(prefix)
    }

    private static func isExistingFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        if !isDirectory.boolValue {
            return true
        }
        return NSWorkspace.shared.isFilePackage(atPath: url.path)
    }

    private static func trimTrailingSlashes(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    // MARK: - Private Extraction Helpers

    private static func leadingScheme(in raw: String) -> String? {
        guard let colonIndex = raw.firstIndex(of: ":") else { return nil }
        let prefix = raw[..<colonIndex]
        guard let first = prefix.first, first.isASCII, first.isLetter else { return nil }
        let valid = prefix.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".")
        }
        guard valid else { return nil }
        return String(prefix).lowercased()
    }

    private static func extractRawFilePath(from afterScheme: String) -> String {
        var rest = afterScheme
        if rest.hasPrefix("//") {
            rest = String(rest.dropFirst(2))
            if rest.lowercased().hasPrefix("localhost/") {
                rest = String(rest.dropFirst("localhost".count))
            }
        }
        if let hash = rest.firstIndex(of: "#") { rest = String(rest[..<hash]) }
        if let query = rest.firstIndex(of: "?") { rest = String(rest[..<query]) }
        return rest.removingPercentEncoding ?? rest
    }

    private static func extractSchemeLessPath(from url: URL) -> String {
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            return comps.path
        }
        return url.path(percentEncoded: false)
    }

    private static func extractFileURLPath(from url: URL) -> String {
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let host = comps?.host ?? url.host(percentEncoded: false)
        let path = comps?.path ?? url.path(percentEncoded: false)
        if let host, !host.isEmpty, host.lowercased() != "localhost" {
            // Model-written `file://report.html` or `file://sub/report.html`
            // (missing third slash): treat host + path as a relative file reference.
            if path.isEmpty { return host }
            return path.hasPrefix("/") ? host + path : host + "/" + path
        }
        return path
    }

    private static func extractArtifactFilename(from url: URL) -> String {
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let hostPart = comps?.host ?? url.host(percentEncoded: false) ?? ""
        let rawPath: String
        if let compsPath = comps?.path, !compsPath.isEmpty {
            rawPath = compsPath
        } else {
            rawPath = url.path(percentEncoded: false)
        }
        let trimmedPath = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !hostPart.isEmpty && !trimmedPath.isEmpty {
            return hostPart + "/" + trimmedPath
        }
        if !hostPart.isEmpty {
            return hostPart
        }
        return trimmedPath
    }
}

// MARK: - ChatLinkHandler

/// Executes resolved chat link actions safely: never passes a scheme-less URL
/// to `NSWorkspace.open`, suppresses raw Launch Services error dialogs, and
/// surfaces failures as in-app toasts (with Finder reveal fallback for files).
@MainActor
public enum ChatLinkHandler {
    public struct Actions: Sendable {
        public var openURL: @MainActor @Sendable (URL, @escaping @MainActor @Sendable () -> Void) -> Void
        public var revealInFinder: @MainActor @Sendable (URL) -> Void
        public var showToast: @MainActor @Sendable (_ title: String, _ message: String) -> Void
        public var knowledgeLookup: @MainActor @Sendable (URL) -> URL?

        public init(
            openURL: @escaping @MainActor @Sendable (URL, @escaping @MainActor @Sendable () -> Void) -> Void,
            revealInFinder: @escaping @MainActor @Sendable (URL) -> Void,
            showToast: @escaping @MainActor @Sendable (_ title: String, _ message: String) -> Void,
            knowledgeLookup: @escaping @MainActor @Sendable (URL) -> URL? = KnowledgeLinkResolver.fileURL(from:)
        ) {
            self.openURL = openURL
            self.revealInFinder = revealInFinder
            self.showToast = showToast
            self.knowledgeLookup = knowledgeLookup
        }

        public static var live: Actions {
            Actions(
                openURL: { url, onFailure in
                    ChatLinkHandler.openAsync(url, onFailure: onFailure)
                },
                revealInFinder: { fileURL in
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                },
                showToast: { title, message in
                    _ = ToastManager.shared.warning(title, message: message)
                },
                knowledgeLookup: KnowledgeLinkResolver.fileURL(from:)
            )
        }
    }

    @discardableResult
    public static func handle(
        rawLink: Any,
        context: ChatLinkContext,
        actions: Actions = .live
    ) -> ChatLinkResolution {
        let resolution = ChatLinkResolver.resolve(
            rawLink: rawLink,
            context: context,
            knowledgeLookup: actions.knowledgeLookup
        )
        switch resolution {
        case .openExternal(let url):
            actions.openURL(url) {
                actions.showToast(L("Could Not Open Link"), url.absoluteString)
            }

        case .openFile(let fileURL):
            openFile(fileURL, actions: actions)

        case .revealArtifact(let fileURL):
            actions.revealInFinder(fileURL)

        case .openKnowledge(let fileURL):
            openFile(fileURL, actions: actions)

        case .fileNotFound(let displayPath):
            actions.showToast(L("File Not Found"), displayPath)

        case .knowledgeNotFound:
            actions.showToast(
                L("Document Not Found"),
                L("This knowledge document no longer exists in its collection.")
            )

        case .unsupportedLink(let displayTarget):
            actions.showToast(L("Unsupported Link"), displayTarget)
        }
        return resolution
    }

    /// Open a resolved local file; on open failure reveal it in Finder and show a toast.
    public static func openFile(_ fileURL: URL, actions: Actions = .live) {
        actions.openURL(fileURL) {
            actions.revealInFinder(fileURL)
            actions.showToast(L("Could Not Open File"), fileURL.lastPathComponent)
        }
    }

    /// Open a URL without blocking the main thread or showing Launch Services
    /// modal error dialogs. Refuses scheme-less URLs so Launch Services can
    /// never surface error -50. Always invokes `onFailure` on the main actor
    /// if the URL is invalid or opening fails.
    public static func openAsync(
        _ url: URL,
        openWithWorkspace: (
            URL,
            NSWorkspace.OpenConfiguration,
            @escaping @Sendable (NSRunningApplication?, (any Error)?) -> Void
        ) -> Void = { url, configuration, completion in
            NSWorkspace.shared.open(url, configuration: configuration, completionHandler: completion)
        },
        onFailure: @escaping @MainActor @Sendable () -> Void
    ) {
        guard let scheme = url.scheme, !scheme.isEmpty else {
            onFailure()
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.promptsUserIfNeeded = false
        openWithWorkspace(url, configuration) { _, error in
            guard error != nil else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { onFailure() }
            }
        }
    }
}
