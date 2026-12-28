//
//  SyncAccountNotices.swift
//  osaurus
//
//  What the core reports about the account's devices that the user should
//  know or decide: a removal or an addition the device list never saw, a
//  device nobody in the account added, and a Mac restored from a backup.
//

import AppKit
import OsaurusSync
import SwiftUI

struct SyncAccountNotices: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    let onMove: () -> Void
    let onRecover: () -> Void
    let onError: @MainActor (String) -> Void

    var body: some View {
        if let status = account.accountStatus, account.isVersion2 {
            if let behind = status.behind { restored(behind) }
            ForEach(status.unlisted, id: \.device) { unlisted($0) }
            ForEach(status.unseenRemovals, id: \.id) { removal($0) }
            ForEach(status.unseenAdmissions, id: \.id) { admission($0) }
        }
    }

    // MARK: - Restored from a backup

    private func restored(_ behind: AccountBehind) -> some View {
        SettingsCallout(
            icon: "clock.arrow.circlepath",
            title: "This Mac Was Restored From a Backup",
            message: behind.nowhere
                ? "What it did in your account since then couldn't be brought back in seven days. Another device may still have it, for example one added after the backup, so open Osaurus on each one near this Mac first. If that doesn't help, move this Mac to a new account. Its chats stay."
                : "It syncs, but can't add or remove devices until it catches up. Open Osaurus on another of your devices near this Mac. The rest happens by itself.",
            tone: behind.nowhere ? .warning : .info
        ) {
            if behind.nowhere { SettingsButton(.secondary, "Move to a New Account…") { onMove() } }
        }
    }

    // MARK: - A device nobody in the account added

    private func unlisted(_ device: UnlistedDevice) -> some View {
        let by = account.deviceName(device.addedBy)
        return SettingsCallout(
            icon: "questionmark.circle.fill",
            title: "Do You Know This Device?",
            message: String(
                format: L("%@ isn't in your account, but %@ let it into your chats as if it were."), device.name, by),
            verbatimMessage: true,
            tone: .warning
        ) {
            HStack(spacing: theme.space.s8) {
                SettingsButton(.primary, "I Know It") { SyncAccountActions.knows(device, addedBy: by) }
                SettingsButton(.secondary, "Remove It…") {
                    SyncAccountActions.removeUnlisted(
                        device, addedBy: by, account: account, onRecover: onRecover, onError: onError)
                }
            }
        }
    }

    // MARK: - What the device list never saw

    private func removal(_ removal: UnseenRemoval) -> some View {
        SettingsCallout(
            icon: "person.crop.circle.badge.exclamationmark",
            title: "A Removed Device Is Back in Your Account",
            message: String(
                format: L("%@ was removed on %@, but the list of devices your account uses now still has it."),
                account.deviceName(removal.device), account.deviceName(removal.author)),
            verbatimMessage: true,
            tone: .warning
        ) {
            HStack(spacing: theme.space.s8) {
                if Self.offersRemoval(removal, isMainDevice: account.isMainDevice) {
                    SettingsButton(.primary, "Remove Again") {
                        SyncAccountActions.removeAgain(removal, account: account, onRecover: onRecover, onError: onError)
                    }
                }
                SettingsButton(.tertiary, "Dismiss") { account.dismiss(removal) }
            }
        }
    }

    /// One tap only for a removal the account's main device made. Anybody else's is a notice: the device may have been
    /// removed by somebody who shouldn't have.
    static func offersRemoval(_ removal: UnseenRemoval, isMainDevice: Bool) -> Bool {
        removal.authorAdmin && isMainDevice
    }

    private func admission(_ admission: UnseenAdmission) -> some View {
        SettingsCallout(
            icon: "person.crop.circle.badge.questionmark",
            title: "A Device Has to Be Added Again",
            message: String(
                format: L("%@ was added on %@ while your account's list of devices was being changed, so it isn't in your account. If it's yours, add it again on your main device."),
                admission.name ?? account.deviceName(admission.device), account.deviceName(admission.author)),
            verbatimMessage: true,
            tone: .info
        )
    }
}

extension SyncAccountActions {
    static func knows(_ device: UnlistedDevice, addedBy: String) {
        let alert = NSAlert()
        alert.messageText = String(format: L("Bring %@ Near This Mac"), addedBy)
        alert.informativeText = String(
            format: L("Open Osaurus on %@ near this Mac and leave it open for a moment. It tells this Mac that it added %@, and this notice goes away by itself."),
            addedBy, device.name)
        alert.addButton(withTitle: L("OK"))
        alert.runModal()
    }

    /// Takes out a device the account never had, then says that whoever let it in can do so again.
    static func removeUnlisted(
        _ device: UnlistedDevice, addedBy: String, account: SyncAccountModel, onRecover: @escaping () -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        guard
            confirm(
                String(format: L("Remove %@?"), device.name),
                L("It's taken out of your chats, also of ones it turns up in later. It keeps what it already has."),
                action: L("Remove"))
        else { return }
        removeByKey(device.device, account: account, onRecover: onRecover, onError: onError) {
            guard
                confirm(
                    String(format: L("Do you still have %@?"), addedBy),
                    String(
                        format: L("It let %@ in, and whoever has it can let in more. If it's lost, use your recovery phrase and leave it out. If you have it but don't trust it, remove it in your list of devices."),
                        device.name),
                    action: L("Use Recovery Phrase…"))
            else { return }
            onRecover()
        }
    }

    /// The main device removed it once already, so there is nothing to ask but who is at this Mac.
    static func removeAgain(
        _ removal: UnseenRemoval, account: SyncAccountModel, onRecover: @escaping () -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        removeByKey(removal.device, account: account, onRecover: onRecover, onError: onError) {
            account.dismiss(removal)
        }
    }

    private static func removeByKey(
        _ key: String, account: SyncAccountModel, onRecover: @escaping () -> Void,
        onError: @escaping @MainActor (String) -> Void, then: @escaping @MainActor () -> Void
    ) {
        asOwner(L("remove a device from your sync account")) {
            Task { @MainActor in
                do {
                    try await account.remove(key: key)
                    then()
                } catch {
                    onError(error.syncUserMessage)
                }
            }
        }
    }
}

// MARK: - Chats to finish after a recovery

struct SyncFinishChatsNotice: View {
    @ObservedObject private var finish = SyncFinishChats.shared
    @ObservedObject var account: SyncAccountModel
    let onPhrase: (SyncPhraseRequest) -> Void

    var body: some View {
        if account.isMainDevice, !finish.chats.isEmpty {
            SettingsCallout(
                icon: "key.horizontal.fill",
                title: "Some Chats Need Your Recovery Phrase Again",
                message: String(
                    format: L("They reached this Mac after it became the main device: a device you left out has been in them, or one you kept isn't. %@. Somebody may have to be invited again, and whoever the lost device brought in stays until you remove them."),
                    SyncFinishChats.names(finish.chats)),
                verbatimMessage: true,
                tone: .warning
            ) {
                SettingsButton(.primary, "Enter Recovery Phrase…") {
                    SyncAccountActions.finishChats(account: account, onPhrase: onPhrase)
                }
            }
        }
    }
}

extension SyncAccountActions {
    static func finishChats(account: SyncAccountModel, onPhrase: @escaping (SyncPhraseRequest) -> Void) {
        asOwner(L("enter your recovery phrase")) {
            onPhrase(
                SyncPhraseRequest(
                    title: "Finish These Chats",
                    note: "Enter your account's recovery phrase to put these chats right.",
                    action: "Finish"
                ) { typed in
                    guard let core = SyncService.shared.core else {
                        return .failed(L("Nothing was changed. Sync isn't running."))
                    }
                    let outcome = await SyncFinishChats.finish(phrase: typed, core: core)
                    account.refresh()
                    switch outcome {
                    case let .failed(message): return .failed(message)
                    case let .done(left) where left.isEmpty:
                        return .done(
                            title: L("The Chats Are Finished"),
                            message: L("They have the devices of your account, and no others of yours."), isGood: true)
                    case let .done(left):
                        return .done(
                            title: L("Some Chats Stay as They Were"),
                            message: String(
                                format: L("The devices you left out are still in these chats, because taking them out would cost somebody else their place, or it didn't work yet: %@."),
                                left.formatted(.list(type: .and))), isGood: false)
                    }
                })
        }
    }
}

// MARK: - Sync didn't open

/// Why sync isn't running, with what helps: an update when a newer version saved the chats, else another try.
struct SyncNotRunningNotice: View {
    let error: String
    let needsUpdate: Bool
    let onRetry: () -> Void

    var body: some View {
        SettingsCallout(
            icon: needsUpdate ? "arrow.down.circle.fill" : "exclamationmark.triangle.fill",
            title: needsUpdate ? "Update Osaurus to Open Your Chats" : "Sync Isn't Running",
            message: error,
            tone: needsUpdate ? .warning : .error
        ) {
            if needsUpdate {
                SettingsButton(.primary, "Check for Updates") { AppDelegate.shared?.checkForUpdates() }
            } else {
                SettingsButton(.secondary, "Try again", action: onRetry)
            }
        }
    }
}
