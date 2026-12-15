//
//  SharedArtifact.swift
//  osaurus
//
//  An artifact (file, directory, or inline content) handed off by the agent
//  to the user. Used by the chat-side `share_artifact` tool path.
//

import Foundation

// MARK: - Artifact Context Type

public enum ArtifactContextType: String, Codable, Sendable {
    /// Retained only so previously-encoded artifacts decode cleanly. New
    /// artifacts are always `.chat`.
    case work
    case chat
}

// MARK: - SharedArtifact

/// A shared artifact handed off by the agent to the user.
/// Supports files (images, HTML, audio, etc.), directories, and inline text content.
public struct SharedArtifact: Identifiable, Codable, Sendable, Equatable {
    /// Unique ID for this artifact
    public let id: String
    /// The owning context — a chat session ID
    public let contextId: String
    /// Whether this artifact belongs to a work task or chat session
    public let contextType: ArtifactContextType
    /// Display filename (e.g. "result.png", "my-website")
    public let filename: String
    /// MIME type (e.g. "image/png", "text/html", "inode/directory")
    public let mimeType: String
    /// Total size in bytes (sum of all files if directory)
    public let fileSize: Int
    /// Absolute path on the host filesystem (~/.osaurus/artifacts/{contextId}/{filename})
    public let hostPath: String
    /// Whether this artifact is a directory
    public let isDirectory: Bool
    /// Inline text content (stored in DB). Nil for binary files and directories.
    public let content: String?
    /// Human-readable description provided by the agent
    public let description: String?
    /// Whether this is the final result artifact from the agent's `complete` call
    public let isFinalResult: Bool
    /// When the artifact was created
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        contextId: String,
        contextType: ArtifactContextType,
        filename: String,
        mimeType: String,
        fileSize: Int,
        hostPath: String,
        isDirectory: Bool = false,
        content: String? = nil,
        description: String? = nil,
        isFinalResult: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.contextId = contextId
        self.contextType = contextType
        self.filename = filename
        self.mimeType = mimeType
        self.fileSize = fileSize
        self.hostPath = hostPath
        self.isDirectory = isDirectory
        self.content = content
        self.description = description
        self.isFinalResult = isFinalResult
        self.createdAt = createdAt
    }

    /// This artifact with `hostPath` replaced.
    func withHostPath(_ path: String) -> SharedArtifact {
        SharedArtifact(
            id: id, contextId: contextId, contextType: contextType, filename: filename, mimeType: mimeType,
            fileSize: fileSize, hostPath: path, isDirectory: isDirectory, content: content,
            description: description, isFinalResult: isFinalResult, createdAt: createdAt)
    }

    /// Where `filename` of `contextId` sits in this Mac's artifacts folder,
    /// when it is there. Both parts must be plain names, as artifacts are stored.
    static func storedPath(contextId: String, filename: String, isDirectory: Bool) -> String? {
        guard !contextId.isEmpty, sanitizeArtifactFilename(contextId) == contextId,
            sanitizeArtifactFilename(filename) == filename
        else { return nil }
        let url = OsaurusPaths.contextArtifactsDir(contextId: contextId).appendingPathComponent(filename)
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory),
            directory.boolValue == isDirectory
        else { return nil }
        return url.path
    }

    /// Detects MIME type from a filename extension.
    public static func mimeType(from filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "html", "htm": return "text/html"
        case "css": return "text/css"
        case "js": return "application/javascript"
        case "json": return "application/json"
        case "md", "markdown": return "text/markdown"
        case "txt": return "text/plain"
        case "csv": return "text/csv"
        case "tsv": return "text/tab-separated-values"
        case "pdf": return "application/pdf"
        case "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "pptx": return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case "doc": return "application/msword"
        case "xls": return "application/vnd.ms-excel"
        case "ppt": return "application/vnd.ms-powerpoint"
        case "rtf": return "application/rtf"
        case "zip": return "application/zip"
        case "tar": return "application/x-tar"
        case "gz": return "application/gzip"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "m4a": return "audio/mp4"
        case "ogg": return "audio/ogg"
        case "mp4": return "video/mp4"
        case "webm": return "video/webm"
        case "py": return "text/x-python"
        case "swift": return "text/x-swift"
        case "rs": return "text/x-rust"
        case "go": return "text/x-go"
        case "java": return "text/x-java"
        case "c", "h": return "text/x-c"
        case "cpp", "hpp", "cc": return "text/x-c++"
        case "ts": return "text/typescript"
        case "xml": return "application/xml"
        case "yaml", "yml": return "application/x-yaml"
        default: return "application/octet-stream"
        }
    }

    /// Whether this artifact's MIME type indicates an image.
    public var isImage: Bool { mimeType.hasPrefix("image/") }

    /// Whether this artifact's MIME type indicates audio.
    public var isAudio: Bool { mimeType.hasPrefix("audio/") }

    /// Whether this artifact's MIME type indicates a text-based format.
    public var isText: Bool {
        mimeType.hasPrefix("text/") || mimeType == "application/json" || mimeType == "application/xml"
            || mimeType == "application/x-yaml"
    }

    /// Whether this artifact is an HTML file or directory containing index.html.
    public var isHTML: Bool { mimeType == "text/html" }

    /// Whether this artifact's MIME type indicates video.
    public var isVideo: Bool { mimeType.hasPrefix("video/") }

    /// Whether this artifact is a PDF document.
    public var isPDF: Bool { mimeType == "application/pdf" }

    /// Office document family (OOXML or legacy binary).
    public enum OfficeDocumentKind: Sendable {
        case wordProcessing
        case spreadsheet
        case presentation

        /// Human-readable category label.
        public var label: String {
            switch self {
            case .wordProcessing: return "Word Document"
            case .spreadsheet: return "Spreadsheet"
            case .presentation: return "Presentation"
            }
        }
    }

    /// Office document family, or nil for anything else.
    public var officeDocumentKind: OfficeDocumentKind? {
        switch mimeType {
        case "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            "application/msword", "application/rtf":
            return .wordProcessing
        case "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            "application/vnd.ms-excel":
            return .spreadsheet
        case "application/vnd.openxmlformats-officedocument.presentationml.presentation",
            "application/vnd.ms-powerpoint":
            return .presentation
        default:
            return nil
        }
    }

    /// Whether this artifact is an Office document (Word/Excel/PowerPoint).
    public var isOfficeDocument: Bool { officeDocumentKind != nil }

    /// Human-readable content category label.
    public var categoryLabel: String {
        if isDirectory { return "Directory" }
        if isImage { return "Image" }
        if isPDF { return "PDF" }
        if let office = officeDocumentKind { return office.label }
        if isAudio { return "Audio" }
        if isVideo { return "Video" }
        if isHTML { return "Web Page" }
        if mimeType == "text/markdown" { return "Markdown" }
        if isText { return "Text" }
        return "File"
    }
}

// MARK: - Tool Result Processing

extension SharedArtifact {

    static let startMarker = "---SHARED_ARTIFACT_START---\n"
    static let endMarker = "\n---SHARED_ARTIFACT_END---"

    /// Raw parsed content extracted from the marker-delimited region.
    struct ParsedMarkers {
        var metadata: [String: Any]
        var filename: String
        let contentLines: [String]
        let startRange: Range<String.Index>
        let endRange: Range<String.Index>
    }

    /// Result of fully processing a share_artifact tool result.
    struct ProcessingResult: Sendable {
        let artifact: SharedArtifact
        let enrichedToolResult: String
    }

    /// Differentiated failure mode for `processToolResult`. Lets the
    /// chat-layer wrapper turn each kind into a model-readable error
    /// envelope that says exactly what went wrong — the previous nil
    /// return had no signal for "path was rejected" vs "file doesn't
    /// exist" vs "copy failed", so the model couldn't self-correct.
    /// Conforms to `Error` so it can ride a `Result<_, _>`.
    ///
    /// Mode-fire reference (which kinds fire under which `ExecutionMode`):
    ///   - `.markersMissing`, `.noContentOrPath`, `.destinationRejected`,
    ///     `.copyFailed` — mode-agnostic; surface the same way regardless
    ///     of sandbox / folder / none.
    ///   - `.pathRejected` — primarily folder-mode (e.g. `../outside.txt`
    ///     traversal). In sandbox mode the path resolver always produces
    ///     a candidate URL by anchoring at the agent home, so almost
    ///     every "wrong path" case lands in `.fileNotFound` instead.
    ///     The exception is unrelated absolute paths (`/etc/passwd`)
    ///     which still surface as `.pathRejected` in sandbox mode.
    ///   - `.fileNotFound` — primarily sandbox mode (the agent wrote the
    ///     file somewhere the resolver doesn't search, e.g. `/tmp/`).
    ///     Also fires in folder mode for typo'd relative paths.
    enum ResolutionFailure: Sendable, Error {
        case markersMissing
        case noContentOrPath
        case destinationRejected(filename: String)
        /// `path` was rejected by the security sanitizer (escapes the
        /// agent root, contains traversal, points at an unrelated
        /// absolute path, etc.).
        case pathRejected(path: String)
        /// `path` resolved to a candidate URL but no file exists there.
        /// `searchedLocations` lists every place the resolver looked so
        /// the model can either fix its path or list a real one.
        case fileNotFound(path: String, searchedLocations: [String])
        /// Source file existed but `FileManager.copyItem` threw — disk
        /// full, permission denied, etc.
        case copyFailed(source: String, reason: String)
    }

    /// The marker block a `share_artifact` result carries: the success envelope's `text`, or
    /// the whole string for a legacy raw-marker result. `nil` for anything else (the tool's
    /// own failure envelopes), which callers must pass through unchanged.
    static func shareArtifactMarkerText(fromToolResult toolResult: String) -> String? {
        if let payload = ToolEnvelope.successPayload(toolResult) as? [String: Any],
            let text = payload["text"] as? String
        {
            return text
        }
        return toolResult.contains(startMarker) ? toolResult : nil
    }

    /// Extracts marker-delimited metadata and content lines from a tool result string.
    static func parseMarkers(from toolResult: String) -> ParsedMarkers? {
        guard let startRange = toolResult.range(of: startMarker),
            let endRange = toolResult.range(of: endMarker)
        else { return nil }

        let inner = String(toolResult[startRange.upperBound ..< endRange.lowerBound])
        let lines = inner.components(separatedBy: "\n")
        guard let metadataLine = lines.first,
            let data = metadataLine.data(using: .utf8),
            let metadata = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let filename = metadata["filename"] as? String
        else { return nil }

        return ParsedMarkers(
            metadata: metadata,
            filename: filename,
            contentLines: Array(lines.dropFirst()),
            startRange: startRange,
            endRange: endRange
        )
    }

    /// Full processing pipeline: parse markers, resolve files, copy to
    /// artifacts dir, and return both the artifact and an enriched tool
    /// result string. Artifacts live on disk under
    /// `~/.osaurus/artifacts/{contextId}/` and are referenced by the
    /// enriched tool-result string carried in chat transcripts — no
    /// database persistence.
    static func processToolResult(
        _ toolResult: String,
        contextId: String,
        contextType: ArtifactContextType,
        executionMode: ExecutionMode,
        sandboxAgentName: String? = nil
    ) -> ProcessingResult? {
        try? processToolResultDetailed(
            toolResult,
            contextId: contextId,
            contextType: contextType,
            executionMode: executionMode,
            sandboxAgentName: sandboxAgentName
        ).get()
    }

    /// Differentiated variant: the chat-layer wrapper uses this so it can
    /// turn each failure mode into a model-readable error envelope. The
    /// older nil-returning `processToolResult` delegates here to keep
    /// existing callers compiling.
    static func processToolResultDetailed(
        _ toolResult: String,
        contextId: String,
        contextType: ArtifactContextType,
        executionMode: ExecutionMode,
        sandboxAgentName: String? = nil
    ) -> Result<ProcessingResult, ResolutionFailure> {
        guard var parsed = parseMarkers(from: toolResult) else {
            NSLog("[SharedArtifact] parseMarkers failed – markers not found in tool result")
            return .failure(.markersMissing)
        }

        let mimeType = parsed.metadata["mime_type"] as? String ?? "application/octet-stream"
        let description = parsed.metadata["description"] as? String
        let hasContent = parsed.metadata["has_content"] as? Bool ?? false
        let path = parsed.metadata["path"] as? String

        // Strip any path segments the agent may have smuggled into the filename
        // (e.g. `../quarterly.md`) before we resolve it against the context dir.
        let sanitizedFilename = sanitizeArtifactFilename(parsed.filename)
        if sanitizedFilename != parsed.filename {
            NSLog(
                "[SharedArtifact] Sanitized artifact filename '%@' → '%@'",
                parsed.filename,
                sanitizedFilename
            )
        }
        parsed.filename = sanitizedFilename
        parsed.metadata["filename"] = sanitizedFilename

        let contextDir = OsaurusPaths.contextArtifactsDir(contextId: contextId)
        OsaurusPaths.ensureExistsSilent(contextDir)
        guard let destPath = resolveDestinationPath(filename: parsed.filename, contextDir: contextDir) else {
            NSLog("[SharedArtifact] Refused destination path for filename '%@'", parsed.filename)
            return .failure(.destinationRejected(filename: parsed.filename))
        }

        let artifact: SharedArtifact
        let contentLines: [String]

        if hasContent {
            let textContent = parsed.contentLines.joined(separator: "\n")
            try? textContent.write(to: destPath, atomically: true, encoding: .utf8)

            artifact = SharedArtifact(
                contextId: contextId,
                contextType: contextType,
                filename: parsed.filename,
                mimeType: mimeType,
                fileSize: textContent.utf8.count,
                hostPath: destPath.path,
                content: textContent,
                description: description,
                isFinalResult: false
            )
            contentLines = parsed.contentLines

        } else if let path {
            let resolution = resolveSourcePathDetailed(
                path,
                executionMode: executionMode,
                sandboxAgentName: sandboxAgentName
            )
            switch resolution {
            case .rejected:
                NSLog("[SharedArtifact] Path rejected (security): %@", path)
                return .failure(.pathRejected(path: path))
            case .candidate(let url, let attempted):
                let fm = FileManager.default
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                    NSLog(
                        "[SharedArtifact] File not found at '%@' (tried %@)",
                        url.path,
                        attempted.joined(separator: ", ")
                    )
                    return .failure(
                        .fileNotFound(path: path, searchedLocations: attempted)
                    )
                }
                let isDirectory = isDir.boolValue

                if fm.fileExists(atPath: destPath.path) { try? fm.removeItem(at: destPath) }
                do { try fm.copyItem(at: url, to: destPath) } catch {
                    NSLog(
                        "[SharedArtifact] Copy failed %@ → %@: %@",
                        url.path,
                        destPath.path,
                        error.localizedDescription
                    )
                    return .failure(
                        .copyFailed(source: url.path, reason: error.localizedDescription)
                    )
                }

                let fileSize =
                    isDirectory
                    ? OsaurusPaths.directorySize(at: destPath)
                    : (try? fm.attributesOfItem(atPath: destPath.path)[.size] as? Int) ?? 0
                let resolvedMime = isDirectory ? "inode/directory" : mimeType

                artifact = SharedArtifact(
                    contextId: contextId,
                    contextType: contextType,
                    filename: parsed.filename,
                    mimeType: resolvedMime,
                    fileSize: fileSize,
                    hostPath: destPath.path,
                    isDirectory: isDirectory,
                    description: description,
                    isFinalResult: false
                )
                if isDirectory {
                    parsed.metadata["is_directory"] = true
                    parsed.metadata["mime_type"] = resolvedMime
                }
                contentLines = []
            }

        } else {
            NSLog("[SharedArtifact] No content and no path in metadata for '\(parsed.filename)'")
            return .failure(.noContentOrPath)
        }

        parsed.metadata["host_path"] = artifact.hostPath
        parsed.metadata["context_id"] = contextId
        parsed.metadata["context_type"] = contextType.rawValue
        parsed.metadata["file_size"] = artifact.fileSize
        let enriched = rebuildToolResult(toolResult, parsed: parsed, contentLines: contentLines)
        return .success(ProcessingResult(artifact: artifact, enrichedToolResult: enriched))
    }

    /// Process a host file that Osaurus itself produced, such as a native image
    /// generation output. This deliberately bypasses the model-controlled
    /// `path` resolver used by `share_artifact`; callers must only pass paths
    /// returned by trusted local services.
    static func processTrustedLocalFileResult(
        fileURL: URL,
        filename requestedFilename: String? = nil,
        mimeType requestedMimeType: String? = nil,
        description: String? = nil,
        contextId: String,
        contextType: ArtifactContextType
    ) -> Result<ProcessingResult, ResolutionFailure> {
        let sourceURL = canonicalizedURL(fileURL)
        let sourcePath = sourceURL.path
        let filename = sanitizeArtifactFilename(requestedFilename ?? sourceURL.lastPathComponent)
        let mimeType = requestedMimeType ?? SharedArtifact.mimeType(from: filename)

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourcePath, isDirectory: &isDir) else {
            return .failure(.fileNotFound(path: sourcePath, searchedLocations: [sourcePath]))
        }
        guard !isDir.boolValue else {
            return .failure(.copyFailed(source: sourcePath, reason: "native image result is a directory"))
        }

        let contextDir = OsaurusPaths.contextArtifactsDir(contextId: contextId)
        OsaurusPaths.ensureExistsSilent(contextDir)
        guard let destPath = resolveDestinationPath(filename: filename, contextDir: contextDir) else {
            return .failure(.destinationRejected(filename: filename))
        }

        if FileManager.default.fileExists(atPath: destPath.path) {
            try? FileManager.default.removeItem(at: destPath)
        }
        do {
            try FileManager.default.copyItem(at: sourceURL, to: destPath)
        } catch {
            return .failure(.copyFailed(source: sourcePath, reason: error.localizedDescription))
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: destPath.path)[.size] as? Int) ?? 0
        let artifact = SharedArtifact(
            contextId: contextId,
            contextType: contextType,
            filename: filename,
            mimeType: mimeType,
            fileSize: fileSize,
            hostPath: destPath.path,
            description: description,
            isFinalResult: false
        )

        var metadata: [String: Any] = [
            "filename": filename,
            "mime_type": mimeType,
            "has_content": false,
            "path": sourcePath,
            "host_path": artifact.hostPath,
            "context_id": contextId,
            "context_type": contextType.rawValue,
            "file_size": artifact.fileSize,
        ]
        if let description { metadata["description"] = description }

        let markerText = makeMarkerText(metadata: metadata)
        guard let parsed = parseMarkers(from: markerText) else {
            return .failure(.markersMissing)
        }
        let enriched = rebuildToolResult(markerText, parsed: parsed, contentLines: [])
        return .success(ProcessingResult(artifact: artifact, enrichedToolResult: enriched))
    }

    /// Re-home an artifact into another context's artifact store: copy the
    /// backing file (or re-write inline content) into the destination
    /// context's directory and return a new artifact keyed to that context.
    ///
    /// Used by the delegated-spawn pass-through: a delegated child chat
    /// session shares artifacts into ITS OWN store; after the run the parent
    /// adopts them so the cards survive the child session's deletion.
    ///
    /// Security: `sourceRootContextId` pins where the source file is allowed
    /// to live — the artifact's `hostPath` must sit inside THAT context's
    /// store directory. Transcript-carried paths never get to name an
    /// arbitrary host location. Inline-content artifacts need no source file
    /// and are re-written from `content`.
    static func adoptIntoContext(
        _ artifact: SharedArtifact,
        contextId destinationContextId: String,
        sourceRootContextId: String
    ) -> SharedArtifact? {
        let destDir = OsaurusPaths.contextArtifactsDir(contextId: destinationContextId)
        OsaurusPaths.ensureExistsSilent(destDir)
        guard
            let dest = resolveDestinationPath(
                filename: sanitizeArtifactFilename(artifact.filename),
                contextDir: destDir
            )
        else { return nil }

        let fm = FileManager.default
        let sourceRoot = canonicalizedURL(
            OsaurusPaths.contextArtifactsDir(contextId: sourceRootContextId)
        )
        let sourcePath = artifact.hostPath
        let containedSource: URL? = {
            guard !sourcePath.isEmpty else { return nil }
            let url = canonicalizedURL(URL(fileURLWithPath: sourcePath))
            guard isContained(url, in: sourceRoot), fm.fileExists(atPath: url.path) else {
                return nil
            }
            return url
        }()

        if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
        if let source = containedSource {
            do { try fm.copyItem(at: source, to: dest) } catch {
                NSLog(
                    "[SharedArtifact] adopt copy failed %@ → %@: %@",
                    source.path, dest.path, error.localizedDescription
                )
                return nil
            }
        } else if let content = artifact.content {
            do { try content.write(to: dest, atomically: true, encoding: .utf8) } catch {
                return nil
            }
        } else {
            // No in-store source file and no inline content — nothing safe
            // to adopt (an out-of-store hostPath lands here by design).
            return nil
        }

        return SharedArtifact(
            contextId: destinationContextId,
            contextType: .chat,
            filename: dest.lastPathComponent,
            mimeType: artifact.mimeType,
            fileSize: artifact.fileSize,
            hostPath: dest.path,
            isDirectory: artifact.isDirectory,
            content: artifact.content,
            description: artifact.description,
            isFinalResult: false
        )
    }

    /// Reconstructs a SharedArtifact from an enriched tool result string (for display).
    /// Only succeeds when the result has been enriched with host_path, context_id, etc.
    ///
    /// Accepts both shapes:
    ///   - the legacy raw marker-delimited string (used by mock data and any
    ///     plugin author still emitting markers directly), and
    ///   - the new `ToolEnvelope.success` envelope whose `result.text`
    ///     carries the marker block — extracted before parsing.
    static func fromEnrichedToolResult(_ result: String) -> SharedArtifact? {
        let markerSource: String
        if let payload = ToolEnvelope.successPayload(result) as? [String: Any],
            let text = payload["text"] as? String
        {
            markerSource = text
        } else {
            markerSource = result
        }
        guard let parsed = parseMarkers(from: markerSource) else { return nil }

        let filename = parsed.filename
        let mimeType = parsed.metadata["mime_type"] as? String ?? "application/octet-stream"
        let description = parsed.metadata["description"] as? String
        let contextId = parsed.metadata["context_id"] as? String ?? ""
        let contextTypeRaw = parsed.metadata["context_type"] as? String
        let contextType = contextTypeRaw.flatMap(ArtifactContextType.init(rawValue:)) ?? .chat
        let fileSize = parsed.metadata["file_size"] as? Int ?? 0
        let isDirectory = parsed.metadata["is_directory"] as? Bool ?? false
        // Synced copies leave `host_path` out; the file may still be here.
        let hostPath =
            parsed.metadata["host_path"] as? String
            ?? storedPath(contextId: contextId, filename: filename, isDirectory: isDirectory) ?? ""
        let hasContent = parsed.metadata["has_content"] as? Bool ?? false
        let textContent = hasContent ? parsed.contentLines.joined(separator: "\n") : nil

        return SharedArtifact(
            contextId: contextId,
            contextType: contextType,
            filename: filename,
            mimeType: mimeType,
            fileSize: fileSize > 0 ? fileSize : (textContent?.utf8.count ?? 0),
            hostPath: hostPath,
            isDirectory: isDirectory,
            content: textContent,
            description: description
        )
    }

    /// Best-effort artifact construction from a raw (non-enriched) tool result.
    /// Used as a fallback when `processToolResult` fails (e.g. file can't be copied
    /// from sandbox), so artifact handler plugins still receive metadata.
    static func fromToolResultFallback(
        _ toolResult: String,
        contextId: String,
        contextType: ArtifactContextType
    ) -> SharedArtifact? {
        guard let parsed = parseMarkers(from: toolResult) else { return nil }

        let mimeType = parsed.metadata["mime_type"] as? String ?? "application/octet-stream"
        let description = parsed.metadata["description"] as? String
        let hasContent = parsed.metadata["has_content"] as? Bool ?? false
        let textContent = hasContent ? parsed.contentLines.joined(separator: "\n") : nil

        return SharedArtifact(
            contextId: contextId,
            contextType: contextType,
            filename: parsed.filename,
            mimeType: mimeType,
            fileSize: textContent?.utf8.count ?? 0,
            hostPath: "",
            content: textContent,
            description: description
        )
    }

    /// Translate a `ResolutionFailure` into a `ToolEnvelope.failure` whose
    /// `message` tells the model exactly what went wrong AND what to try
    /// next. The "next" hint is keyed on `executionMode` so every mode gets
    /// a callable public file-tool hint. Shared by the direct-chat wrapper
    /// (`ChatView.processShareArtifactResult`) and the spawned-worker
    /// intercept (`SpawnArtifactCollector`) so the diagnostics can't drift.
    static func failureEnvelope(
        reason: ResolutionFailure,
        executionMode: ExecutionMode
    ) -> String {
        let toolName = "share_artifact"
        // A spawned helper can hold `share_artifact` without the file tools.
        let canList = ChatExecutionContext.toolExecutionScope.map {
            $0.permits("file_read") || $0.permits("file_search")
        } ?? true
        let listingHint: String
        switch executionMode {
        case .sandbox, .hostFolder:
            listingHint =
                canList
                ? "Verify the file with `file_read`/`file_search`, or pass `content`+`filename` for inline data."
                : "Pass `content`+`filename` for inline data."
        case .none:
            listingHint =
                "Pass `content`+`filename` for inline data, or attach a working folder/sandbox first."
        }

        // Local helper prefixes every message with `share_artifact failed: `
        // and fills in the `tool` field; `retryable` follows the kind.
        func fail(
            _ kind: ToolEnvelope.Kind,
            _ message: String,
            field: String? = nil,
            expected: String? = nil
        ) -> String {
            ToolEnvelope.failure(
                kind: kind,
                message: "share_artifact failed: \(message)",
                field: field,
                expected: expected,
                tool: toolName
            )
        }

        switch reason {
        case .markersMissing:
            return fail(
                .executionError,
                "marker block missing from tool result. This is a tool-runtime bug — "
                    + "retry once; if it persists, share the content inline."
            )
        case .noContentOrPath:
            return fail(
                .invalidArgs,
                "neither `path` nor `content` was provided. Pass an existing file path, "
                    + "or `content`+`filename` for inline text."
            )
        case .destinationRejected(let filename):
            return fail(
                .invalidArgs,
                "filename `\(filename)` was rejected (would escape the artifacts directory). "
                    + "Pass a plain basename like `report.md`.",
                field: "filename",
                expected: "single-segment filename without `..` or absolute path"
            )
        case .pathRejected(let path):
            return fail(
                .invalidArgs,
                "path `\(path)` was rejected (escapes the trusted root, is an unrelated absolute "
                    + "path, or contains traversal). \(listingHint)",
                field: "path",
                expected: "path under the agent home / working folder"
            )
        case .fileNotFound(let path, let searchedLocations):
            let searchedSummary =
                searchedLocations.isEmpty
                ? "(no candidates resolved)"
                : searchedLocations.joined(separator: ", ")
            return fail(
                .notFound,
                "file not found for `\(path)`. Searched: \(searchedSummary). \(listingHint)",
                field: "path"
            )
        case .copyFailed(let source, let detail):
            return fail(
                .executionError,
                "copy from `\(source)` to artifacts dir threw: \(detail). "
                    + "Retry once; if it persists, share the content inline."
            )
        }
    }

    // MARK: - Private Helpers

    /// Internal resolution result that distinguishes a security
    /// rejection (the path can't be resolved into the trusted root at
    /// all) from a candidate URL plus the attempted fallback locations.
    /// `attempted` is what the chat-layer wrapper surfaces to the model
    /// on `fileNotFound` so it can correct the path next turn.
    fileprivate enum SourceResolution {
        case rejected
        case candidate(URL, attempted: [String])
    }

    /// Maps an agent-provided path to the host-side URL, normalizing absolute
    /// in-container paths, `./` prefixes, and falling back to a basename search.
    /// Every returned URL is canonicalized and verified to live inside the
    /// caller's trusted root — a crafted `../` path cannot escape the sandbox
    /// agent dir, the container workspace, or the user-picked host folder.
    fileprivate static func resolveSourcePathDetailed(
        _ path: String,
        executionMode: ExecutionMode,
        sandboxAgentName: String?
    ) -> SourceResolution {
        switch executionMode {
        case .sandbox:
            let agent = sandboxAgentName ?? "default"
            let agentDir = OsaurusPaths.containerAgentDir(agent)
            let containerHome = OsaurusPaths.inContainerAgentHome(agent)

            var relativePath = path
            if relativePath.hasPrefix(containerHome + "/") {
                relativePath = String(relativePath.dropFirst(containerHome.count + 1))
            } else if relativePath.hasPrefix("/workspace/") {
                // Only the agent's own home and `/workspace/shared` are in
                // scope; another agent's home is never shareable.
                guard let (root, relative) = SandboxAgentPathScope(agentName: agent).split(sandboxPath: relativePath),
                    let resolved = resolveContainedPath(relative.isEmpty ? "." : relative, within: root)
                else { return .rejected }
                return .candidate(resolved, attempted: [resolved.path])
            }
            if relativePath.hasPrefix("./") {
                relativePath = String(relativePath.dropFirst(2))
            }
            // After the container-absolute prefixes above are stripped, any
            // remaining leading `/` means the agent handed us an unrelated
            // absolute path — refuse rather than let basename-fallback guess.
            guard !relativePath.hasPrefix("/") else { return .rejected }

            // Build the candidate list eagerly so we can hand the model
            // every place we looked even when nothing matched. The first
            // candidate that exists wins; otherwise the first candidate
            // is returned and the existence check upstream emits
            // `.fileNotFound` with the full attempted list.
            var attempted: [String] = []
            var firstCandidate: URL?

            if let primary = resolveContainedPath(relativePath, within: agentDir) {
                attempted.append(primary.path)
                if firstCandidate == nil { firstCandidate = primary }
                if FileManager.default.fileExists(atPath: primary.path) {
                    return .candidate(primary, attempted: attempted)
                }
            }

            // Basename fallback in common output subdirectories, still contained.
            if let basename = extractPathComponent(path) {
                for sub in ["output", "out", "build", "dist"] {
                    if let attempt = resolveContainedPath("\(sub)/\(basename)", within: agentDir) {
                        attempted.append(attempt.path)
                        if firstCandidate == nil { firstCandidate = attempt }
                        if FileManager.default.fileExists(atPath: attempt.path) {
                            return .candidate(attempt, attempted: attempted)
                        }
                    }
                }
            }

            if let candidate = firstCandidate {
                return .candidate(candidate, attempted: attempted)
            }
            return .rejected

        case .hostFolder(let ctx):
            let root = ctx.rootPath
            var attempted: [String] = []
            var firstCandidate: URL?

            if let primary = resolveContainedPath(path, within: root) {
                attempted.append(primary.path)
                firstCandidate = primary
                if FileManager.default.fileExists(atPath: primary.path) {
                    return .candidate(primary, attempted: attempted)
                }
            }

            // Basename fallback, matching the sandbox branch above. This method
            // has always documented "falling back to a basename search", but
            // host-folder mode only ever tried the literal path — so a model
            // that wrote `report.md` into the selected folder and then shared
            // `MyFolder/report.md` (repeating the folder's own name) or dropped
            // it in `output/` was told the file did not exist while it sat in
            // the folder the whole time.
            //
            // Deliberately limited to relative paths with no `..`: an escape
            // attempt must stay `.rejected` so the model learns the PATH was
            // refused, not that the file was missing. Recovering the basename of
            // `../secret.txt` would quietly turn one failure into the other.
            let escapes = path.hasPrefix("/") || path.split(separator: "/").contains("..")
            if !escapes, let basename = extractPathComponent(path) {
                for sub in ["", "output", "out", "build", "dist"] {
                    let relative = sub.isEmpty ? basename : "\(sub)/\(basename)"
                    guard let attempt = resolveContainedPath(relative, within: root),
                        !attempted.contains(attempt.path)
                    else { continue }
                    attempted.append(attempt.path)
                    if firstCandidate == nil { firstCandidate = attempt }
                    if FileManager.default.fileExists(atPath: attempt.path) {
                        return .candidate(attempt, attempted: attempted)
                    }
                }
            }

            if let candidate = firstCandidate {
                return .candidate(candidate, attempted: attempted)
            }
            return .rejected

        case .none:
            return .rejected
        }
    }

    /// Resolves an artifact destination under `contextDir`, refusing anything
    /// that would escape the context directory via `..`, symlinks, or an
    /// absolute path smuggled in through the filename.
    static func resolveDestinationPath(filename: String, contextDir: URL) -> URL? {
        let contextRoot = canonicalizedURL(contextDir)
        let destination = contextRoot.appendingPathComponent(filename).standardizedFileURL
        guard isContained(destination, in: contextRoot) else { return nil }
        return destination
    }

    /// Resolves a caller-supplied relative or absolute path against `root`,
    /// canonicalizes it, and returns it only if it still lives inside `root`.
    /// Does not require the target to exist — callers do their own existence check.
    private static func resolveContainedPath(_ rawPath: String, within root: URL) -> URL? {
        let trimmedPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else { return nil }

        let rootURL = canonicalizedURL(root)
        let candidate =
            trimmedPath.hasPrefix("/")
            ? URL(fileURLWithPath: trimmedPath)
            : rootURL.appendingPathComponent(trimmedPath)
        let resolved = canonicalizedURL(candidate)

        guard isContained(resolved, in: rootURL) else { return nil }
        return resolved
    }

    static func sanitizeArtifactFilename(_ rawFilename: String) -> String {
        extractPathComponent(rawFilename) ?? "artifact"
    }

    /// Returns a safe single-segment basename, or nil if nothing usable remains.
    /// Normalizes both POSIX and Windows-style separators because agents have
    /// been observed to hand us either.
    private static func extractPathComponent(_ rawPath: String) -> String? {
        let normalized = rawPath.replacingOccurrences(of: "\\", with: "/")
        let basename = (normalized as NSString).lastPathComponent
        let sanitized = basename.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let cleaned = String(String.UnicodeScalarView(sanitized)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { return nil }
        return cleaned
    }

    static func canonicalizedURL(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    static func isContained(_ candidate: URL, in root: URL) -> Bool {
        let candidatePath = candidate.path
        let rootPath = root.path
        return candidatePath == rootPath || candidatePath.hasPrefix(rootPath + "/")
    }

    private static func rebuildToolResult(
        _ original: String,
        parsed: ParsedMarkers,
        contentLines: [String]
    ) -> String {
        let prefix = String(original[..<parsed.startRange.upperBound])
        let suffix = String(original[parsed.endRange.lowerBound...])

        var inner = ""
        if let jsonData = try? JSONSerialization.data(withJSONObject: parsed.metadata, options: .osaurusCanonical),
            let jsonStr = String(data: jsonData, encoding: .utf8)
        {
            inner = jsonStr
        }
        if !contentLines.isEmpty {
            inner += "\n" + contentLines.joined(separator: "\n")
        }

        return prefix + inner + suffix
    }

    private static func makeMarkerText(metadata: [String: Any]) -> String {
        let jsonData = try? JSONSerialization.data(withJSONObject: metadata, options: .osaurusCanonical)
        let jsonLine = jsonData.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return startMarker + jsonLine + endMarker
    }
}
