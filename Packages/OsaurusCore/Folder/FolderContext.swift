//
//  FolderContext.swift
//  osaurus
//
//  Models for work folder context integration.
//  Provides project detection, file tree options, and folder context data.
//

import Foundation

// MARK: - Folder Context

/// Context information about a selected working folder for work operations
public struct FolderContext: Sendable {
    /// The root path of the selected folder
    public let rootPath: URL

    /// Detected project type based on manifest files
    public let projectType: ProjectType

    /// File tree representation (may be summarized for large directories)
    public let tree: String
    /// The directory is open and tools can use it, but the tree and file
    /// classifications have not been collected yet. This is not an empty tree.
    public let isIndexing: Bool

    /// Contents of the project manifest file (e.g., Package.swift, package.json)
    public let manifest: String?

    /// Git status output if this is a git repository
    public let gitStatus: String?

    /// Whether this folder is a git repository
    public let isGitRepo: Bool

    /// Project-level guidance file loaded from the folder root, if present.
    /// First-found-wins across `.hermes.md` / `HERMES.md` → `AGENTS.md` →
    /// `CLAUDE.md` → `.cursorrules`. Capped at 20K chars with head + tail
    /// truncation so the middle of a long file is dropped instead of the
    /// trailing instructions. Pre-formatted with a `## <name>` header so
    /// the prompt composer can drop it in as-is.
    public let contextFiles: String?

    /// Lowercased, dot-less file extensions detected anywhere under the
    /// folder root that match `FolderPluginHints.watchedExtensions`.
    /// Feeds `FolderPluginHints.suggestedPluginIds(for:)`, which maps a
    /// detected extension (e.g. `xlsx`) to the plugin id that handles it
    /// so the UI can hint at installable/relevant plugins for the folder.
    public let detectedFileExtensions: Set<String>

    /// True when any Office or PDF document (`.docx`, `.doc`, `.rtf`, `.pdf`,
    /// `.xlsx`, `.xls`, `.pptx`, `.ppt`) was detected under the folder root.
    /// Used together with `projectType` / `hasSourceCodeFiles`
    /// to tell a code-only workspace from a document or mixed folder without
    /// an extra disk walk.
    public let hasOfficeDocuments: Bool

    /// True when any programming-language source file (`.py`, `.swift`, `.ts`,
    /// etc.) was detected under the folder root. Allows source-only folders
    /// without a top-level manifest or `.git` directory to receive the lean
    /// coding tool surface while keeping plain text/notes/data folders on the
    /// full document-capable surface.
    public let hasSourceCodeFiles: Bool

    /// True when the folder is a recognized code project or source-code
    /// directory with no Office/PDF documents detected under it. Git alone
    /// does not count: a versioned notes folder keeps the full surface.
    /// Code-only folders keep their turn-1 tool surface lean by deferring
    /// non-coding built-ins behind `capabilities` and omitting document-editing
    /// schemas until needed.
    public var isCodeOnlyWorkspace: Bool {
        (projectType != .unknown || hasSourceCodeFiles) && !hasOfficeDocuments
    }

    /// Files the rendered `tree` accounts for (listed by name or folded into
    /// an extension-group summary) versus the visible files under the root.
    /// The tree walk stops at `FileTreeOptions.maxFiles` (300), so a folder
    /// of 350 notes renders 300 and a footer — and a model that counts or
    /// summarises from the tree alone silently reports 300 (observed live,
    /// 0.24.7: Raptor 0.5 with the Folder chip). `0`/`0` means unknown
    /// (contexts built by hand); see `treeTruncated`.
    public let treeShownFiles: Int
    public let treeTotalFiles: Int

    /// True when the tree omits files the folder actually holds.
    public var treeTruncated: Bool { treeTotalFiles > treeShownFiles }

    public init(
        rootPath: URL,
        projectType: ProjectType,
        tree: String,
        manifest: String?,
        gitStatus: String?,
        isGitRepo: Bool,
        contextFiles: String? = nil,
        detectedFileExtensions: Set<String> = [],
        hasOfficeDocuments: Bool = false,
        hasSourceCodeFiles: Bool = false,
        treeShownFiles: Int = 0,
        treeTotalFiles: Int = 0,
        isIndexing: Bool = false
    ) {
        self.rootPath = rootPath
        self.projectType = projectType
        self.tree = tree
        self.isIndexing = isIndexing
        self.manifest = manifest
        self.gitStatus = gitStatus
        self.isGitRepo = isGitRepo
        self.contextFiles = contextFiles
        self.detectedFileExtensions = detectedFileExtensions
        self.hasOfficeDocuments = hasOfficeDocuments
        self.hasSourceCodeFiles = hasSourceCodeFiles
        self.treeShownFiles = treeShownFiles
        self.treeTotalFiles = treeTotalFiles
    }
}

// MARK: - Project Type

/// Detected project type for a folder
public enum ProjectType: String, Sendable, CaseIterable {
    case swift
    case node
    case python
    case rust
    case go
    case unknown

    /// Patterns to ignore when building file tree
    public var ignorePatterns: [String] {
        switch self {
        case .swift:
            return [".build", "DerivedData", "Pods", ".swiftpm", "*.xcodeproj", "*.xcworkspace", ".git"]
        case .node:
            return ["node_modules", "dist", ".next", "build", ".cache", ".git"]
        case .python:
            return ["__pycache__", ".venv", "venv", "*.pyc", ".pytest_cache", ".mypy_cache", ".git"]
        case .rust:
            return ["target", ".git"]
        case .go:
            return ["vendor", ".git"]
        case .unknown:
            return [".git"]
        }
    }

    /// Files that indicate this project type
    public var manifestFiles: [String] {
        switch self {
        case .swift:
            return ["Package.swift"]
        case .node:
            return ["package.json"]
        case .python:
            return ["pyproject.toml", "setup.py", "requirements.txt"]
        case .rust:
            return ["Cargo.toml"]
        case .go:
            return ["go.mod"]
        case .unknown:
            return []
        }
    }

    /// The primary manifest file to read for context
    public var primaryManifest: String? {
        switch self {
        case .swift:
            return "Package.swift"
        case .node:
            return "package.json"
        case .python:
            return "pyproject.toml"
        case .rust:
            return "Cargo.toml"
        case .go:
            return "go.mod"
        case .unknown:
            return nil
        }
    }

    /// Human-readable display name
    public var displayName: String {
        switch self {
        case .swift: return "Swift"
        case .node: return "Node.js"
        case .python: return "Python"
        case .rust: return "Rust"
        case .go: return "Go"
        case .unknown: return "Unknown"
        }
    }
}

// MARK: - File Tree Options

/// Options for building file tree representation
public struct FileTreeOptions {
    /// Maximum depth to traverse (default: 3)
    public var maxDepth: Int

    /// Patterns to ignore (combined with project-specific patterns)
    public var ignorePatterns: [String]

    /// Maximum number of files to list before summarizing (default: 300)
    public var maxFiles: Int

    /// Whether to summarize directories that exceed maxFiles (default: true)
    public var summarizeAboveThreshold: Bool

    public init(
        maxDepth: Int = 3,
        ignorePatterns: [String] = [],
        maxFiles: Int = 300,
        summarizeAboveThreshold: Bool = true
    ) {
        self.maxDepth = maxDepth
        self.ignorePatterns = ignorePatterns
        self.maxFiles = maxFiles
        self.summarizeAboveThreshold = summarizeAboveThreshold
    }

    /// Default options for building file tree
    public static var `default`: FileTreeOptions {
        FileTreeOptions()
    }
}
