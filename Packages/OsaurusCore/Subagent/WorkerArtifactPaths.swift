//
//  WorkerArtifactPaths.swift
//  osaurus
//
//  The files a delegated worker session wrote, as the `artifact_paths` its
//  result carries so the launcher can `file_read` a deliverable instead of
//  asking for it in the digest.
//

import Foundation

enum WorkerArtifactPaths {
    /// Upper bound on `artifact_paths` entries handed to the model.
    static let limit = 20

    /// Host paths a worker session wrote (created or modified, not deleted).
    /// Host-folder roots resolve to the absolute path the Orchestrator can
    /// `file_read`; sandbox roots keep their in-VM display path so the model
    /// can still name the file.
    static func from(_ changes: [FileNetChange]) -> [String] {
        var paths: [String] = []
        for change in changes where change.kind != .deleted && change.entryType != .directory {
            let path: String
            switch change.key.rootKind {
            case .hostFolder: path = change.key.hostURL.path
            case .agentHome, .shared: path = change.key.displayPath
            }
            if !paths.contains(path) { paths.append(path) }
        }
        if paths.count > limit {
            let extra = paths.count - limit
            paths = Array(paths.prefix(limit)) + ["… +\(extra) more"]
        }
        return paths
    }

    /// Files the delegated worker session wrote, from the file-change journal.
    static func forSession(_ sessionId: UUID) async -> [String] {
        let changes = await FileChangeJournal.shared.netChanges(for: sessionId.uuidString)
        return from(changes)
    }
}
