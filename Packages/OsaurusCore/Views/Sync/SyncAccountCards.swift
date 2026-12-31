//
//  SyncAccountCards.swift
//  osaurus
//
//  The Devices page's account version 2 cards: the upgrade (and the devices
//  holding it up), the new phrase to write down, and the notice after an
//  admin's removal.
//

import OsaurusSync
import SwiftUI

/// Upgrade Account Security: what changes, the devices to update first, then the new phrase.
struct SyncUpgradeCard: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    @ObservedObject var status: SyncStatusModel
    /// Removes a device that blocks the upgrade, through the page's usual Remove flow.
    let onRemove: (Device) -> Void
    /// Opens Add Device, whose sheet also joins this Mac to another account.
    let onJoin: () -> Void
    @State private var savedTicked = false

    private var isEmpty: Bool {
        guard case .hidden = account.card else { return false }
        return account.upgradeError == nil
    }

    var body: some View {
        if !isEmpty { content }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            switch account.card {
            case .hidden:
                EmptyView()
            case .ready:
                ready
            case let .blocked(blockers):
                blocked(blockers)
            case let .savePhrase(words):
                savePhrase(words)
            case let .newAccount(canStart):
                newAccount(canStart: canStart)
            }
            if let error = account.upgradeError {
                SettingsCallout(
                    icon: "exclamationmark.circle.fill", title: "The Upgrade Didn't Finish", message: error,
                    verbatimMessage: true, tone: .error
                ) {
                    SettingsButton(.tertiary, "Dismiss") { account.dismissUpgradeError() }
                }
            }
        }
    }

    private var ready: some View {
        SettingsCallout(
            icon: "lock.shield.fill",
            title: "Upgrade Account Security (Beta)",
            message: OsaurusIdentity.existsCached() && account.leftAccounts.isEmpty
                ? "Each device gets its own key instead of sharing one, and this Mac becomes your account's main device, the only one that adds devices. You get a new sync recovery phrase to write down; your Osaurus recovery phrase restores sync too. Nothing is paired again and no chat moves."
                : "Each device gets its own key instead of sharing one, and this Mac becomes your account's main device, the only one that adds devices. You get a new sync recovery phrase to write down, and the old one stops working. Nothing is paired again and no chat moves.",
            tone: .info
        ) {
            SettingsButton(.primary, "Upgrade…", isLoading: account.isUpgrading) { confirmUpgrade() }
                .disabled(account.isUpgrading)
        }
    }

    private func newAccount(canStart: Bool) -> some View {
        SettingsCallout(
            icon: "person.crop.circle.badge.plus",
            title: "This Mac Is in No Account",
            message: canStart
                ? "Start a new account on this Mac, or add this Mac to one that another of your devices has. A new account has its own recovery phrase, never the old account's."
                : "This version of Osaurus can't start an account on version 2 or join one. It can only be added to an account that isn't on version 2.",
            tone: .info
        ) {
            HStack(spacing: theme.space.s8) {
                if canStart {
                    SettingsButton(.primary, "Start New Account…", isLoading: account.isUpgrading) { confirmStart() }
                        .disabled(account.isUpgrading)
                }
                SettingsButton(.secondary, "Add This Mac…") { onJoin() }
                    .disabled(account.isUpgrading)
            }
        }
    }

    private func confirmStart() {
        guard
            SyncAccountActions.confirm(
                L("Start a new account on this Mac?"),
                L("This Mac becomes its main device, the only one that adds and removes devices. You get a new recovery phrase to write down. The account is on version 2, which is in beta, so your other devices need an Osaurus that supports it."),
                action: L("Start New Account")
            )
        else { return }
        savedTicked = false
        account.upgrade()
    }

    private func confirmUpgrade() {
        guard
            SyncAccountActions.confirm(
                L("Upgrade your sync account?"),
                L("Account version 2 is in beta. Your devices move to it, which can't be undone. Devices that are offline get it when they next connect. After 30 days, versions of Osaurus from before the upgrade stop syncing."),
                action: L("Upgrade")
            )
        else { return }
        savedTicked = false
        account.upgrade()
    }

    private func blocked(_ blockers: [UpgradeBlocker]) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            SettingsCallout(
                icon: "arrow.down.circle.fill",
                title: "Update Osaurus on These Devices First",
                message: "Your sync account can get its security upgrade once every device runs the latest Osaurus and has connected since. A device you haven't used in 30 days can be removed instead.",
                tone: .info
            )
            SettingsGroup {
                ForEach(blockers, id: \.device) { blocker in
                    blockerRow(blocker)
                }
            }
        }
    }

    private func blockerRow(_ blocker: UpgradeBlocker) -> some View {
        let device = status.devices.first { $0.id == blocker.device }
        return SettingsRow(
            title: blocker.name,
            description: Self.blockerDetail(blocker),
            verbatimTitle: true,
            verbatimDescription: true,
            leading: { SettingsIconTile(icon: SyncDevicePlatform(blocker.platform).symbol) }
        ) {
            if SyncVersion2.isStale(blocker), let device {
                SettingsButton(.secondary, "Remove…", size: .compact) { onRemove(device) }
            } else {
                StatusChip(L("Needs Update"), tone: .warning)
            }
        }
    }

    static func blockerDetail(_ blocker: UpgradeBlocker, now: Date = Date()) -> String {
        let kind = SyncDevicePlatform(blocker.platform).kindLabel
        guard let ms = blocker.lastSeenMs else {
            return String(format: L("%@ · Not seen yet. Remove it if you no longer use it."), kind)
        }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let relative = RelativeDateTimeFormatter().localizedString(for: date, relativeTo: now)
        if SyncVersion2.isStale(blocker, now: now) {
            return String(format: L("%@ · Last seen %@. Remove it if you no longer use it."), kind, relative)
        }
        return String(format: L("%@ · Last seen %@. Update Osaurus on it, then open it."), kind, relative)
    }

    @ViewBuilder
    private func savePhrase(_ words: [String]) -> some View {
        SettingsCallout(
            icon: "key.horizontal.fill",
            title: "Write Down Your New Recovery Phrase",
            message: (account.rootSource.map { $0 == .wallet } ?? status.configuration.walletLinked)
                ? "Your sync account is upgraded. These 24 words restore it, and so does your Osaurus recovery phrase. Your old sync phrase no longer works. This Mac keeps the new phrase only until you say you saved it."
                : account.leftAccounts.isEmpty
                    ? "Your sync account is upgraded. These 24 words restore it, and your old sync phrase no longer works. This Mac keeps the new phrase only until you say you saved it."
                    : "Your account is on version 2. Only these 24 words restore it: the phrase of an account you left doesn't, and neither does your Osaurus recovery phrase. This Mac keeps the new phrase only until you say you saved it.",
            tone: .warning
        ) {
            if words.isEmpty {
                SettingsButton(.primary, "Show Phrase") { account.revealPhrase() }
            }
        }
        if !words.isEmpty {
            SyncPhraseGrid(words: words)
            SettingsGroup {
                SettingsToggle(
                    title: "I wrote down all 24 words",
                    description: "Keep them somewhere safe. Anyone with them can add a device to your account.",
                    isOn: $savedTicked
                )
            }
            HStack {
                Spacer()
                SettingsButton(.primary, "I Saved It") { account.confirmPhraseSaved() }
                    .disabled(!SyncVersion2.canConfirmPhrase(words: words, ticked: savedTicked))
            }
        }
    }
}

/// After removing an admin: the devices it added that the removal didn't re-grant
/// (`SyncVersion2.notRegranted`), with a way to remove each.
struct SyncNotRegrantedNotice: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    @ObservedObject var status: SyncStatusModel
    let onRemove: (Device) -> Void
    @AppStorage(SyncVersion2.dismissedNotRegrantedKey) private var dismissed = ""

    private var devices: [Device] {
        let closed = Set(dismissed.split(separator: ",").map(String.init))
        return SyncVersion2.notRegranted(status.devices).filter { !closed.contains($0.id) }
    }

    var body: some View {
        let devices = devices
        if account.isVersion2, account.isMainDevice, !devices.isEmpty {
            SettingsCallout(
                icon: "person.crop.circle.badge.exclamationmark",
                title: "Check Devices Added by a Removed Device",
                message: SyncVersion2.notRegrantedMessage(devices.map(\.name)),
                verbatimMessage: true,
                tone: .warning
            ) {
                HStack(spacing: theme.space.s8) {
                    ForEach(devices, id: \.id) { device in
                        SettingsButton(.secondary, String(format: L("Remove %@"), device.name), verbatim: true) {
                            onRemove(device)
                        }
                    }
                }
            }
            .dismissible {
                let closed = dismissed.split(separator: ",").map(String.init) + devices.map(\.id)
                dismissed = closed.joined(separator: ",")
            }
        }
    }
}

/// An account from an earlier beta, or adding this Mac to one that was cut off: what happened, and Start
/// Over, which keeps this Mac's chats. With chats a recovery phrase would unlock, the phrase comes first.
struct SyncStartOverNotice: View {
    @ObservedObject var account: SyncAccountModel
    @ObservedObject var status: SyncStatusModel
    let onError: @MainActor (String) -> Void

    var body: some View {
        switch SyncVersion2.startOver(account.accountStatus, isPairing: status.pairing == .joining) {
        case nil:
            EmptyView()
        case .earlierBeta?:
            SettingsCallout(
                icon: "arrow.counterclockwise.circle.fill",
                title: "Your Account Is From an Earlier Beta",
                message: status.recoveryAvailable
                    ? "It doesn't sync with this version of Osaurus, so each of your devices has to start over. Your chats stay on each one. Enter your recovery phrase first: starting over would lock the chats it opens."
                    : "It doesn't sync with this version of Osaurus, so each of your devices has to start over. Your chats stay on each one.",
                tone: .warning
            ) {
                if !status.recoveryAvailable { button(.earlierBeta, role: .primary) }
            }
        case .pairingUnfinished?:
            SettingsCallout(
                icon: "link.badge.plus",
                title: "Adding This Mac Didn't Finish",
                message: status.recoveryAvailable
                    ? "Add it again with the same device, which usually finishes it."
                    : "Add it again with the same device, which usually finishes it. If that keeps failing, start over on this Mac and then add it.",
                tone: .info
            ) {
                if !status.recoveryAvailable { button(.pairingUnfinished, role: .secondary) }
            }
        }
    }

    private func button(_ reason: SyncVersion2.StartOver, role: SettingsButtonRole) -> some View {
        SettingsButton(role, "Start Over…", isLoading: account.isLeaving) {
            SyncAccountActions.startOver(reason, account: account, onError: onError)
        }
        .disabled(account.isLeaving)
    }
}

/// The account is in conflict: what that means, and each device list the core reports, to keep one of them
/// (`SyncConflictEnd`). Moving to a new account is offered in every case.
struct SyncConflictNotice: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    @ObservedObject var status: SyncStatusModel
    let onMove: () -> Void
    let onPhrase: (SyncPhraseRequest) -> Void

    var body: some View {
        if account.inConflict {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                SettingsCallout(
                    icon: "exclamationmark.triangle.fill",
                    title: "Your Devices Don't Agree on Your Account",
                    message: "There is more than one list of the devices in your account. Until one is chosen, only devices on every list sync, and no device can be added or removed. Your chats are safe.",
                    tone: .warning
                ) {
                    SettingsButton(.secondary, "Move to a New Account…") { onMove() }
                }
                if account.accountStatus?.conflictCanEnd == false {
                    SettingsCallout(
                        icon: "xmark.circle",
                        title: "None of These Lists Can Be Kept",
                        message: "The way out is a new account. This Mac's chats stay.",
                        tone: .info
                    )
                }
                if !lists.isEmpty {
                    SettingsGroup {
                        ForEach(lists) { list in
                            SettingsRow(
                                title: list.title,
                                description: detail(list),
                                verbatimTitle: true,
                                verbatimDescription: true,
                                leading: { SettingsIconTile(icon: "list.bullet") }
                            ) {
                                if branch(list)?.canKeep == true {
                                    SettingsButton(.secondary, "Keep This List…") { keep(list) }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func branch(_ list: SyncVersion2.ConflictList) -> AccountBranch? {
        account.accountStatus?.branches.first { $0.id == list.id }
    }

    private func detail(_ list: SyncVersion2.ConflictList) -> String {
        guard let status = account.accountStatus, let branch = branch(list),
            let refusal = SyncConflictEnd.refusal(branch, in: status)
        else { return list.detail }
        return list.detail + "\n" + refusal
    }

    private func keep(_ list: SyncVersion2.ConflictList) {
        guard let status = account.accountStatus, let branch = branch(list) else { return }
        SyncAccountActions.keep(branch, of: status, account: account, onPhrase: onPhrase)
    }

    private var lists: [SyncVersion2.ConflictList] {
        SyncVersion2.conflictLists(account.accountStatus) { key in
            status.devices.first { $0.id == key }?.name
                ?? account.accountStatus?.members.first { $0.device == key }?.name
        }
    }
}

/// After a removal that couldn't take the device out of some chats: which ones. Normally there are none.
struct SyncChatsNotReachedNotice: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    let onRecover: () -> Void

    var body: some View {
        if !account.chatsNotReached.isEmpty {
            SettingsCallout(
                icon: "exclamationmark.triangle.fill",
                title: "The Removed Device Is Still in Some Chats",
                message: Self.message(account.chatsNotReached),
                verbatimMessage: true,
                tone: .warning
            ) {
                HStack(spacing: theme.space.s8) {
                    SettingsButton(.primary, "Use Recovery Phrase…") { onRecover() }
                    SettingsButton(.tertiary, "Dismiss") { account.dismissChatsNotReached() }
                }
            }
        }
    }

    static func message(_ names: [String]) -> String {
        String(
            format: L("It's out of your account, but it took away this Mac's say in these chats and can still read them: %@. Your recovery phrase can put that right."),
            names.formatted(.list(type: .and)))
    }
}

/// On a Mac removed from its version 2 account: what happened, that its chats are read-only, and the
/// way out that keeps them.
struct SyncRemovedNotice: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    /// Makes this Mac the main device with the phrase, for one that somebody else removed. Nil where it can't be.
    var onRecover: (() -> Void)?
    let onError: @MainActor (String) -> Void

    var body: some View {
        SettingsCallout(
            icon: "iphone.slash",
            title: account.hasLeft ? "This Mac Hasn't Finished Leaving" : "This Mac Was Removed",
            message: account.hasLeft
                ? "It told your account that it leaves, and no longer syncs. Its chats are still here to read. To write chats or pair this Mac again, finish leaving."
                : "Another of your devices removed it, so it no longer syncs. Its chats are still here to read. To write chats or pair this Mac again, leave the account first.",
            tone: .warning
        ) {
            HStack(spacing: theme.space.s8) {
                SettingsButton(.primary, "Leave and Keep Chats…", isLoading: account.isLeaving) {
                    SyncAccountActions.leaveAfterRemoval(account: account, onError: onError)
                }
                if let onRecover, account.canRecover {
                    SettingsButton(.secondary, "Use Recovery Phrase…") { onRecover() }
                }
            }
            .disabled(account.isLeaving)
        }
    }
}

/// This Mac's own recovery phrase, after it left an account.
struct SyncPhraseAfterLeaving: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel

    var body: some View {
        if !account.phraseAfterLeaving.isEmpty {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                SettingsCallout(
                    icon: "key.horizontal.fill",
                    title: "Write Down Your New Recovery Phrase",
                    message: account.leftUnheard
                        ? "This Mac left the account and has its own recovery phrase. These 24 words open its chats if its sync keys are ever lost. To see them again, go to Developer Tools → Sync. None of your other devices was in reach, so they list this Mac until one of them connects to it."
                        : "This Mac left the account and has its own recovery phrase. These 24 words open its chats if its sync keys are ever lost. To see them again, go to Developer Tools → Sync.",
                    tone: .warning
                ) {
                    SettingsButton(.secondary, "I Wrote It Down") { account.dismissPhraseAfterLeaving() }
                }
                SyncPhraseGrid(words: account.phraseAfterLeaving)
            }
        }
    }
}

extension SyncAccountActions {
    /// Says which device becomes the main one and who is out, checks the owner, then asks for the phrase.
    static func keep(
        _ branch: AccountBranch, of status: AccountStatus, account: SyncAccountModel,
        onPhrase: @escaping (SyncPhraseRequest) -> Void
    ) {
        guard
            confirm(
                SyncConflictEnd.title(keeping: branch, name: account.deviceName),
                SyncConflictEnd.message(keeping: branch, in: status, name: account.deviceName),
                action: L("Continue"))
        else { return }
        asOwner(L("enter your recovery phrase")) {
            onPhrase(
                SyncPhraseRequest(
                    title: "Keep This List",
                    note: "First open Osaurus on the devices you keep, near this Mac and online. Then enter your account's recovery phrase.",
                    action: "Keep List"
                ) { typed in
                    guard let core = SyncService.shared.core else {
                        return .failed(L("Nothing was changed. Sync isn't running."))
                    }
                    let outcome = await SyncConflictEnd.keep(branch, of: status, phrase: typed, core: core)
                    account.refresh()
                    SyncStatusModel.shared.refresh()
                    return answer(outcome)
                })
        }
    }

    private static func answer(_ outcome: SyncConflictEnd.Outcome) -> SyncPhraseRequest.Answer {
        switch outcome {
        case let .failed(message): .failed(message)
        case .listsChanged:
            .done(
                title: L("The Lists Changed"),
                message: L("Nothing was changed. Look at the lists again before you choose."), isGood: false)
        case let .done(left) where left.isEmpty:
            .done(
                title: L("The List Was Kept"),
                message: L("Your devices follow one list again. If another list turns up later, Osaurus asks again."),
                isGood: true)
        case let .done(left):
            .done(
                title: L("The List Was Kept"),
                message: String(
                    format: L("The devices you left out are still in these chats, because taking them out would cost somebody else their place, or it didn't work yet: %@."),
                    left.formatted(.list(type: .and))), isGood: false)
        }
    }
}
