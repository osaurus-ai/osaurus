//
//  SyncConflictEnd.swift
//  osaurus
//
//  Ending an account's conflict by keeping one of its device lists
//  (`SyncCore.keepList`): what each choice means, said before the phrase is
//  asked for, and the call. The core says which lists this Mac can keep.
//

import Foundation
import OsaurusSync
import os

enum SyncConflictEnd {
    enum Outcome: Equatable {
        /// The conflict is over. The chats in which nothing changed yet, by name; normally none.
        case done(leftAsTheyWere: [String])
        /// Another list arrived, or the conflict ended: the user looks at the lists again.
        case listsChanged
        case failed(String)
    }

    private static let log = Logger(subsystem: "ai.osaurus", category: "sync")

    /// Why this Mac can't keep `branch`; nil when it can.
    static func refusal(_ branch: AccountBranch, in status: AccountStatus) -> String? {
        guard !branch.canKeep, status.conflictCanEnd else { return nil }
        return L("This Mac isn't on this list. To keep it, open Osaurus on a device that is.")
    }

    /// The devices that are only on the other lists: out of the account once `branch` is kept.
    static func out(keeping branch: AccountBranch, in status: AccountStatus) -> [String] {
        var seen = Set(branch.devices ?? [])
        return status.branches.filter { $0.id != branch.id }
            .flatMap { ($0.devices ?? []) + [$0.admin].compactMap { $0 } }
            .filter { seen.insert($0).inserted }
    }

    static func title(keeping branch: AccountBranch, name: (String) -> String) -> String {
        branch.admin.map { String(format: L("Make %@ the Main Device?"), name($0)) } ?? L("Keep This List?")
    }

    static func message(keeping branch: AccountBranch, in status: AccountStatus, name: (String) -> String) -> String {
        var parts: [String] = []
        if let admin = branch.admin {
            parts.append(
                String(
                    format: L("%@ becomes your account's main device, the only one that adds and removes devices. Keep this list only if you have it yourself: a stolen device can have written one."),
                    name(admin)))
        }
        let out = out(keeping: branch, in: status)
        if !out.isEmpty {
            parts.append(
                String(
                    format: L("Only on the other lists, so out of your account: %@. So is any device they added that this Mac hasn't heard of."),
                    out.map(name).formatted(.list(type: .and))))
        }
        if status.branches.contains(where: { $0.id != branch.id && $0.devices == nil }) {
            parts.append(L("Not every device on the other lists is known. Those are out too."))
        }
        return parts.joined(separator: "\n\n")
    }

    /// Keeps `branch` of the lists that were shown. Nothing is tried again by itself.
    static func keep(_ branch: AccountBranch, of status: AccountStatus, phrase: String, core: SyncCore) async -> Outcome {
        guard let conflict = status.conflict else { return .listsChanged }
        do {
            let left = try await Task.detached(priority: .userInitiated) { () -> [String] in
                let left = try SyncAccountPhrase.use(phrase) {
                    try core.keepList(phrase: $0, conflict: conflict, branch: branch.id)
                }
                core.syncNow()
                return left.map { SyncVersion2.chatName($0, core: core) }
            }.value
            log.notice("kept a device list, \(left.count, privacy: .public) chats left as they were")
            return .done(leftAsTheyWere: left)
        } catch {
            log.error("keeping a device list: \(error.syncLogDetail, privacy: .public)")
            switch (error as? SyncError)?.code {
            case SyncErrorCode.optionsChanged: return .listsChanged
            case SyncErrorCode.invalidInput: return .failed(SyncAccountPhrase.wrong)
            default: return .failed(error.syncUserMessage)
            }
        }
    }
}
