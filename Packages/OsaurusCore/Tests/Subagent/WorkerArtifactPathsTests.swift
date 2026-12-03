//
//  WorkerArtifactPathsTests.swift
//  osaurusTests
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite
struct WorkerArtifactPathsTests {

    @Test("artifact_paths lists created/modified files; deleted and directories are skipped; capped")
    func artifactPathsFromNetChanges() {
        func change(
            _ path: String, kind root: SandboxWorkspaceRootKind = .hostFolder,
            rootId: String = "/Users/me/Reports", before: FilePathState? = nil,
            after: FilePathState? = FilePathState(type: .file, signature: "b")
        ) -> FileNetChange {
            FileNetChange(
                key: FilePathKey(rootKind: root, rootId: rootId, path: path),
                original: before, latest: after, setIds: [], lastChangedAt: Date(), lastTool: "file_write")
        }
        let changes = [
            change("q3.md"),
            change("notes/old.txt", before: FilePathState(type: .file, signature: "a"), after: nil),  // deleted
            change("notes", after: FilePathState(type: .directory, signature: "d")),
            change("draft.md", before: FilePathState(type: .file, signature: "a")),  // modified
            change("out/report.md", kind: .agentHome, rootId: "writer"),
        ]
        let paths = WorkerArtifactPaths.from(changes)
        #expect(paths.count == 3)
        #expect(paths.contains("/Users/me/Reports/q3.md"))
        #expect(paths.contains("/Users/me/Reports/draft.md"))
        #expect(paths.contains { $0.hasSuffix("/out/report.md") && !$0.hasPrefix("/Users/me/Reports") })

        let many = (0..<30).map { change("f\($0).md") }
        let capped = WorkerArtifactPaths.from(many)
        #expect(capped.count == WorkerArtifactPaths.limit + 1)
        #expect(capped.last == "… +10 more")
    }
}
