//
//  LeanFolderContextTests.swift
//  osaurusTests
//
//  The custom-agent working-directory section: one batch-read line always,
//  and lines that name an optional tool only when that tool is callable.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct LeanFolderContextTests {

    private func folder(manifest: String? = nil) async throws -> (URL, FolderContext) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-lean-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "April total 120\n".write(
            to: root.appendingPathComponent("april.txt"), atomically: true, encoding: .utf8)
        if let manifest {
            try "".write(to: root.appendingPathComponent(manifest), atomically: true, encoding: .utf8)
        }
        return (root, await FolderContextService.shared.buildContext(from: root))
    }

    @Test func documentFolderSkipsCodeCheckAndOptionalToolLines() async throws {
        let (root, context) = try await folder()
        defer { try? FileManager.default.removeItem(at: root) }

        let section = SystemPromptTemplates.leanFolderContext(from: context, toolNames: ["file_read"])
        #expect(section.contains(SystemPromptTemplates.batchReadLine))
        #expect(section.contains("Keep file lookups inside this folder"))
        #expect(!section.contains(SystemPromptTemplates.runnableCodeCheckLine))
        #expect(!section.contains("share_artifact"))
        #expect(!section.contains("redact_file"))
        #expect(!section.contains("mode append"))
    }

    @MainActor
    @Test func codeProjectKeepsTheCheckLineAndSkipsDocumentFormatsLine() async throws {
        let (root, context) = try await folder(manifest: "Package.swift")
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(context.projectType != .unknown)
        #expect(context.isCodeOnlyWorkspace)
        let section = SystemPromptTemplates.leanFolderContext(
            from: context, toolNames: ToolRegistry.coreWorkspaceToolNames)
        #expect(section.contains(SystemPromptTemplates.runnableCodeCheckLine))
        #expect(!section.contains(SystemPromptTemplates.folderDocumentFormatsLine))
        #expect(section.contains("Writes are confined"))
    }

    @MainActor
    @Test func mixedCodeAndOfficeFolderKeepsDocumentFormatsLine() async throws {
        let (root, _) = try await folder(manifest: "Package.swift")
        defer { try? FileManager.default.removeItem(at: root) }
        try "placeholder".write(
            to: root.appendingPathComponent("spec.docx"), atomically: true, encoding: .utf8)
        let context = await FolderContextService.shared.buildContext(from: root)

        #expect(context.projectType != .unknown)
        #expect(context.hasOfficeDocuments)
        #expect(!context.isCodeOnlyWorkspace)
        let section = SystemPromptTemplates.leanFolderContext(
            from: context, toolNames: ToolRegistry.coreWorkspaceToolNames)
        #expect(section.contains(SystemPromptTemplates.runnableCodeCheckLine))
        #expect(section.contains(SystemPromptTemplates.folderDocumentFormatsLine))
    }

    @Test func manifestFreeSourceFolderDetectsCodeOnlyWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-src-only-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let pkg = root.appendingPathComponent("pkg")
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
        try "MIT\n".write(to: root.appendingPathComponent("LICENSE"), atomically: true, encoding: .utf8)
        try "def run():\n    return 1\n".write(
            to: pkg.appendingPathComponent("core.py"), atomically: true, encoding: .utf8)

        let context = await FolderContextService.shared.buildContext(from: root)
        #expect(context.projectType == .unknown)
        #expect(!context.isGitRepo)
        #expect(context.hasSourceCodeFiles)
        #expect(!context.hasOfficeDocuments)
        #expect(context.isCodeOnlyWorkspace)

        // Adding a PDF flips the same source folder back to document-capable.
        try "%PDF-1.4".write(
            to: root.appendingPathComponent("notes.pdf"), atomically: true, encoding: .utf8)
        let mixed = await FolderContextService.shared.buildContext(from: root)
        #expect(mixed.hasSourceCodeFiles)
        #expect(mixed.hasOfficeDocuments)
        #expect(!mixed.isCodeOnlyWorkspace)
    }

    @Test func plainNotesAndDataFolderIsNotCodeOnlyWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-notes-data-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "hello\n".write(to: root.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        try "a,b\n1,2\n".write(to: root.appendingPathComponent("table.csv"), atomically: true, encoding: .utf8)
        try "{}\n".write(to: root.appendingPathComponent("data.json"), atomically: true, encoding: .utf8)
        try "#!/bin/zsh\nexit 0\n".write(to: root.appendingPathComponent("verify.sh"), atomically: true, encoding: .utf8)

        let context = await FolderContextService.shared.buildContext(from: root)
        #expect(!context.hasSourceCodeFiles)
        #expect(!context.isCodeOnlyWorkspace)
    }

    /// T5: git alone does not make a notes vault a code workspace.
    @Test func notesOnlyGitRepoIsNotCodeOnlyWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-notes-git-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "# Ideas\n".write(to: root.appendingPathComponent("ideas.md"), atomically: true, encoding: .utf8)

        let context = await FolderContextService.shared.buildContext(from: root)
        #expect(context.isGitRepo)
        #expect(!context.isCodeOnlyWorkspace)
    }

    /// Linked worktrees and submodules carry a `.git` FILE, not a directory.
    @Test func gitFileCountsAsGitRepo() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-git-file-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "gitdir: /tmp/elsewhere/.git/worktrees/x\n".write(
            to: root.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try "print(1)\n".write(to: root.appendingPathComponent("main.py"), atomically: true, encoding: .utf8)

        let context = await FolderContextService.shared.buildContext(from: root)
        #expect(context.isGitRepo)
        #expect(context.isCodeOnlyWorkspace)
    }

    /// A PDF vendored under a dependency directory does not reclassify the
    /// project; a PDF the user keeps in the project does.
    @Test func dependencyDirectoryPdfIsIgnoredButProjectPdfCounts() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-venv-pdf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let vendored = root.appendingPathComponent("venv/lib/python3.12/site-packages/pkg/tests")
        try FileManager.default.createDirectory(at: vendored, withIntermediateDirectories: true)
        try "%PDF-1.4".write(
            to: vendored.appendingPathComponent("fixture.pdf"), atomically: true, encoding: .utf8)
        try "def run():\n    return 1\n".write(
            to: root.appendingPathComponent("app.py"), atomically: true, encoding: .utf8)

        let lean = await FolderContextService.shared.buildContext(from: root)
        #expect(!lean.hasOfficeDocuments)
        #expect(lean.isCodeOnlyWorkspace)

        try "%PDF-1.4".write(to: root.appendingPathComponent("spec.pdf"), atomically: true, encoding: .utf8)
        let mixed = await FolderContextService.shared.buildContext(from: root)
        #expect(mixed.hasOfficeDocuments)
        #expect(!mixed.isCodeOnlyWorkspace)
    }

    /// A read-only folder (Keeper on Downloads) keeps `file_read` and
    /// `file_search` only, so nothing may send it to write or run.
    @Test func readOnlyFolderNamesNoWriteOrRunTool() async throws {
        let (root, context) = try await folder()
        defer { try? FileManager.default.removeItem(at: root) }

        let section = SystemPromptTemplates.leanFolderContext(
            from: context, toolNames: ["file_read", "file_search"])
        #expect(section.contains(SystemPromptTemplates.folderDocumentReadFormatsLine))
        #expect(section.contains("read-only"))
        for absent in ["file_write", "file_edit", "shell_run", "Writes are confined", "run an available"] {
            #expect(!section.contains(absent), "\(absent)")
        }
    }

    @Test func optionalToolLinesFollowTheSchema() async throws {
        let (root, context) = try await folder()
        defer { try? FileManager.default.removeItem(at: root) }

        let section = SystemPromptTemplates.leanFolderContext(
            from: context,
            toolNames: ["file_read", "share_artifact", "redact_file", "detect_pii"]
        )
        #expect(section.contains(SystemPromptTemplates.folderShareArtifactLine))
        #expect(section.contains(SystemPromptTemplates.folderRedactionLine))
    }
}
