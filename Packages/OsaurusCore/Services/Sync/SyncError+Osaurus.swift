//
//  SyncError+Osaurus.swift
//  osaurus
//
//  User-facing copy for sync errors. `detail` is for logs only.
//

import Foundation
import OsaurusSync

extension SyncError {
    var userMessage: String {
        switch code {
        case SyncErrorCode.storage:
            return String(localized: "Osaurus couldn't write your conversations to disk. Check that the disk has free space.", bundle: .module)
        case SyncErrorCode.invalidInput:
            return String(localized: "That value isn't valid. Check it and try again.", bundle: .module)
        case SyncErrorCode.notFound:
            return String(localized: "That conversation or device no longer exists.", bundle: .module)
        case SyncErrorCode.permissionDenied:
            return String(localized: "You don't have permission to change that.", bundle: .module)
        case SyncErrorCode.crypto, SyncErrorCode.malformed:
            return String(localized: "Some sync data couldn't be verified and was ignored.", bundle: .module)
        case SyncErrorCode.alreadyOpen:
            return String(localized: "Another copy of Osaurus is using your conversations. Quit it and reopen Osaurus.", bundle: .module)
        case SyncErrorCode.deviceRevoked:
            return String(localized: "This Mac was removed from your devices, so sync has stopped.", bundle: .module)
        case SyncErrorCode.noKey:
            return String(localized: "This conversation can't be read on this Mac yet. It will open once another of your devices shares its key.", bundle: .module)
        case SyncErrorCode.network:
            return String(localized: "Osaurus couldn't reach your other devices. Check the network connection.", bundle: .module)
        case SyncErrorCode.incompatibleVersion, SyncErrorCode.newerDatabase:
            return String(localized: "Your conversations were saved by a newer version of Osaurus. Update Osaurus to open them.", bundle: .module)
        case SyncErrorCode.pairing:
            return String(localized: "Pairing didn't finish. Check the code and try again.", bundle: .module)
        case SyncErrorCode.closed:
            return String(localized: "Sync is shutting down.", bundle: .module)
        case SyncErrorCode.keyStore:
            return String(localized: "Osaurus couldn't read its sync keys from the Keychain, so it left your conversations as they are. Unlock or restore the Keychain, then try again.", bundle: .module)
        case SyncErrorCode.corrupt:
            return String(localized: "Osaurus can't open your synced conversations, so it left them as they are. If a newer version of Osaurus ran on this Mac, update Osaurus. Otherwise contact Osaurus support. Your other devices still have what they synced.", bundle: .module)
        case SyncErrorCode.noAccountLog:
            return String(localized: "This sync account is from an earlier beta of account version 2, so Osaurus can't do that with it.", bundle: .module)
        case SyncErrorCode.mainDeviceCantLeave:
            return String(localized: "This Mac is your account's main device, so it can't leave while other devices are in the account.", bundle: .module)
        case SyncErrorCode.optionsChanged:
            return String(localized: "Something changed in your account while this was open. Check it again before you go on.", bundle: .module)
        case SyncErrorCode.deviceBehind:
            return String(localized: "This Mac was restored from an older copy. It can change your account's devices again once another of your devices has connected to it.", bundle: .module)
        case SyncErrorCode.startOverFromPhrase:
            return String(localized: "This phrase belongs to an account on version 2. It can open that account's old chats on this Mac, but it can't put this Mac back in the account.", bundle: .module)
        case SyncErrorCode.version2Off:
            return String(localized: "That needs an account with the security upgrade, which this version of Osaurus doesn't offer yet. Nothing changed.", bundle: .module)
        case SyncErrorCode.updateNeedsSpace:
            return String(localized: "There isn't enough space to make a copy of your chats before they are updated. Nothing changed. Free up space and try again.", bundle: .module)
        case SyncErrorCode.updateFailed:
            return String(localized: "The update didn't finish, and your chats are back as they were.", bundle: .module)
        case SyncErrorCode.accessChangedSinceUpdate:
            return String(localized: "You removed someone or a device since the update, or changed what someone may do. Going back would undo that, so nothing changed. Stay on this version, and contact us if something looks wrong.", bundle: .module)
        default:
            return String(localized: "Something went wrong with sync. Save a support report from Developer Tools → Sync → Support and send it to us.", bundle: .module)
        }
    }

    var logDetail: String {
        switch self {
        case let .Storage(_, detail), let .InvalidInput(_, detail), let .NotFound(_, detail),
            let .PermissionDenied(_, detail), let .Crypto(_, detail), let .Malformed(_, detail),
            let .AlreadyOpen(_, detail), let .DeviceRevoked(_, detail), let .NoKey(_, detail),
            let .Network(_, detail), let .IncompatibleVersion(_, detail), let .Pairing(_, detail),
            let .Closed(_, detail), let .KeyStore(_, detail), let .Internal(_, detail),
            let .Corrupt(_, detail), let .NewerDatabase(_, detail), let .NoAccountLog(_, detail),
            let .MainDeviceCantLeave(_, detail), let .OptionsChanged(_, detail), let .DeviceBehind(_, detail),
            let .StartOverFromPhrase(_, detail), let .Version2Off(_, detail),
            let .UpdateNeedsSpace(_, detail, _, _), let .UpdateFailed(_, detail, _, _, _),
            let .AccessChangedSinceUpdate(_, detail):
            return "sync error \(code): \(detail)"
        }
    }
}

extension SyncError {
    /// An open that failed for a reason that can clear by itself: a locked
    /// Keychain before first unlock, a quitting copy still holding the
    /// database, a full or busy disk, or no network yet.
    var isTransientOpenFailure: Bool {
        [SyncErrorCode.keyStore, SyncErrorCode.alreadyOpen, SyncErrorCode.storage, SyncErrorCode.network].contains(code)
    }
}

extension SyncError: ForwardVersionStoreError {
    public var isForwardVersion: Bool {
        code == SyncErrorCode.newerDatabase || code == SyncErrorCode.incompatibleVersion
    }

    /// How Storage → Stores Needing Attention presents a failed open.
    var storageIssueKind: StorageOpenIssueKind {
        switch code {
        case SyncErrorCode.newerDatabase, SyncErrorCode.incompatibleVersion: return .forwardVersion
        case SyncErrorCode.corrupt: return .corrupt
        case SyncErrorCode.keyStore: return .locked
        default: return .unknown
        }
    }

    /// `storageIssueKind` for a failed open. After a newer build opened sync
    /// on this Mac (`SyncBuildHistory`), `corrupt` most likely means that
    /// build's database, intact, so it reads as a newer version: update, and
    /// no Reset.
    func openIssueKind(afterNewerBuild: Bool) -> StorageOpenIssueKind {
        afterNewerBuild && code == SyncErrorCode.corrupt ? .forwardVersion : storageIssueKind
    }

    /// `userMessage` for a failed open, with the same rule as `openIssueKind`.
    func openUserMessage(afterNewerBuild: Bool) -> String {
        guard openIssueKind(afterNewerBuild: afterNewerBuild) == .forwardVersion else { return userMessage }
        return SyncError.NewerDatabase(code: SyncErrorCode.newerDatabase, detail: "").userMessage
    }
}

extension Error {
    /// Copy for an error thrown by a sync call, or the error's own description.
    var syncUserMessage: String {
        (self as? SyncError)?.userMessage ?? localizedDescription
    }

    /// Copy for a failed open (`SyncError.openUserMessage`).
    func syncOpenUserMessage(afterNewerBuild: Bool) -> String {
        (self as? SyncError)?.openUserMessage(afterNewerBuild: afterNewerBuild) ?? localizedDescription
    }

    /// Kind for a failed open (`SyncError.openIssueKind`).
    func syncOpenIssueKind(afterNewerBuild: Bool) -> StorageOpenIssueKind {
        (self as? SyncError)?.openIssueKind(afterNewerBuild: afterNewerBuild) ?? StorageOpenIssueKind.classify(self)
    }

    /// Code and detail for logs.
    var syncLogDetail: String {
        (self as? SyncError)?.logDetail ?? String(describing: self)
    }
}
