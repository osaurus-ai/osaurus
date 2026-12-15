//
//  FirstTask.swift
//  osaurus
//
//  Asks macOS for what a first task reads, for the chat walkthrough's
//  teammate cards: the Downloads folder Keeper reads and the project
//  folder Builder works in.
//

import AppKit
import Foundation

@MainActor
enum FirstTaskAccess {
    /// Asked with a permission, so a later read on the same subject does
    /// not raise a second dialog: Planner's asks read Reminders too.
    static func companionPermissions(_ permission: SystemPermission) -> [SystemPermission] {
        permission == .calendar ? [.reminders] : []
    }

    static func readDownloadsFolder() async -> Bool {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let readable = await Task.detached {
            (try? FileManager.default.contentsOfDirectory(atPath: downloads.path)) != nil
        }.value
        if readable { await TeamSeeder.bookmarkWaitingFolders(at: downloads) }
        return readable
    }

    static func runProjectPanel() async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L("Choose")
        panel.message = L("Choose the project Builder works in.")
        return await panel.beginModal() == .OK ? panel.url : nil
    }

    /// Gives Builder `url` as its working folder; false with no Builder.
    static func setBuilderFolder(_ url: URL) -> Bool {
        guard
            let builder = AgentManager.shared.agents.first(where: { $0.sourceTemplateID == Teammate.builder.templateID })
        else { return false }
        let bookmark = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        AgentManager.shared.updateWorkingFolder(for: builder.id, bookmark: bookmark, path: url.path)
        return true
    }
}
