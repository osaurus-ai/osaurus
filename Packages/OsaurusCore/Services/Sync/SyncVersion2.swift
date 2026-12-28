//
//  SyncVersion2.swift
//  osaurus
//
//  Account version 2 (device grants) on this Mac: whether it offers the
//  upgrade, what the Devices page's upgrade card shows, and where the new
//  root comes from. Nightly builds offer the upgrade; release builds don't
//  until it ships. Developer Tools → Sync overrides either way. An account
//  another device already upgraded is version 2 whatever the build: the
//  screens follow `SyncCore.accountVersion()`, never this switch.
//

import CryptoKit
import Foundation
import OsaurusSync

enum SyncVersion2 {
    /// Nightly builds (`1.0.18-nightly.4312`) offer the upgrade; release and
    /// development builds don't.
    static func offeredByDefault(appVersion: String?) -> Bool {
        UpdateChannel.isNightlyBuild(appVersion)
    }

    /// Whether this Mac shows the upgrade card on a version 1 account.
    static func isOffered(_ configuration: SyncConfiguration, appVersion: String? = UpdateChannel.appVersion) -> Bool {
        configuration.offersAccountVersion2 ?? offeredByDefault(appVersion: appVersion)
    }

    /// Developer Tools → Sync's override: follow the build, or force it.
    enum Choice: String, CaseIterable, Hashable {
        case buildDefault, on, off

        init(_ override: Bool?) {
            switch override {
            case nil: self = .buildDefault
            case true?: self = .on
            case false?: self = .off
            }
        }

        var override: Bool? {
            switch self {
            case .buildDefault: nil
            case .on: true
            case .off: false
            }
        }
    }

    // MARK: - The upgrade card

    /// What the Devices page shows about the account's version.
    enum Card: Equatable {
        case hidden
        /// These devices haven't connected with a build that knows version 2 yet.
        case blocked([UpgradeBlocker])
        case ready
        /// This Mac holds the new phrase until the user says they saved it: after the upgrade,
        /// after a phrase change, or after a relaunch that interrupted either. No words until
        /// the owner asks to see them again.
        case savePhrase([String])
        /// This Mac left an account and is in none: it can join one, and start one where that's offered.
        case newAccount(canStart: Bool)
    }

    /// The phrase step outranks the switch: once this Mac holds a root, it shows it until the user
    /// confirms, on any build. Not on an account from an earlier beta: this Mac is about to leave it
    /// (`startOver`) and gets another phrase then.
    static func card(
        offered: Bool,
        isOpen: Bool,
        revoked: Bool,
        needsReset: Bool,
        accountVersion: UInt32?,
        blockers: [UpgradeBlocker],
        holdsUnsavedPhrase: Bool,
        revealed: [String],
        leftAccount: Bool = false,
        isAlone: Bool = false
    ) -> Card {
        guard isOpen, !revoked, !needsReset, let accountVersion else { return .hidden }
        if accountVersion >= 2 { return holdsUnsavedPhrase ? .savePhrase(revealed) : .hidden }
        if leftAccount, isAlone { return .newAccount(canStart: offered && blockers.isEmpty) }
        guard offered else { return .hidden }
        return blockers.isEmpty ? .ready : .blocked(blockers)
    }

    /// After this long unseen a blocking device is offered for removal (decision 5's 30 days).
    static let staleAfter: TimeInterval = 30 * 86_400

    /// A blocker never seen, or not seen for `staleAfter`: suggest removing it instead of waiting.
    static func isStale(_ blocker: UpgradeBlocker, now: Date = Date()) -> Bool {
        guard let ms = blocker.lastSeenMs else { return true }
        return now.timeIntervalSince(Date(timeIntervalSince1970: Double(ms) / 1000)) >= staleAfter
    }

    /// "I saved it" is the only way past the phrase, and only once the user ticked that they did.
    static func canConfirmPhrase(words: [String], ticked: Bool) -> Bool {
        ticked && words.count == 24
    }

    // MARK: - The root

    /// Where the upgrade's root came from.
    enum RootSource: Equatable {
        /// The wallet master key: the Osaurus recovery phrase restores sync too.
        case wallet
        /// No wallet on this Mac, or an account it left: fresh random entropy, so only the new phrase restores it.
        case random
    }

    /// The root for the account `core` is about to start. Random once this Mac left a version 2 account, whoever
    /// has a wallet: the wallet derives the same root every time, so the new account would have the old one's
    /// phrase, which may be why the user left. `masterKey` isn't asked for then.
    static func rootEntropy(
        for core: SyncCore, masterKey: @Sendable () async throws -> Data?
    ) async throws -> (entropy: Data, source: RootSource) {
        guard try core.leftAccounts().isEmpty else { return try rootEntropy(masterKey: nil) }
        var key = try await masterKey()
        defer { key?.zeroOut() }
        return try rootEntropy(masterKey: key)
    }

    /// The root entropy for `upgradeAccount(rootEntropy:)`: from the wallet master key when there
    /// is one, else random. Never from the version 1 user secret, which every version 1 device
    /// holds. `masterKey` is borrowed; the caller zeroes it.
    static func rootEntropy(masterKey: Data?) throws -> (entropy: Data, source: RootSource) {
        if let masterKey { return (SyncWalletLink.rootEntropy(masterKey: masterKey), .wallet) }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw CocoaError(.featureUnsupported)
        }
        defer { bytes.withUnsafeMutableBytes { _ = $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        return (Data(bytes), .random)
    }

    /// A chat's title for a list of them, or that it has none here.
    static func chatName(_ scope: String, core: SyncCore?) -> String {
        let title = (try? core?.conversation(scope: scope))?.title ?? ""
        return title.isEmpty ? L("An untitled chat") : title
    }

    // MARK: - After a removal

    /// Why this Mac may start over with a new identity, as the core reports it.
    enum StartOver: Equatable {
        /// The account is from an earlier beta of version 2: nothing syncs until each device starts over.
        case earlierBeta
        /// Adding this Mac to an account was cut off. Adding it again usually finishes it.
        case pairingUnfinished
    }

    /// Nil when there is nothing to start over from, and while a pairing is still under way.
    static func startOver(_ status: AccountStatus?, isPairing: Bool) -> StartOver? {
        guard let status else { return nil }
        if status.needsReset { return .earlierBeta }
        return status.pairingUnfinished && !isPairing ? .pairingUnfinished : nil
    }

    /// One of the device lists of an account in conflict, for the Devices page.
    struct ConflictList: Equatable, Identifiable {
        let id: String
        let title: String
        let detail: String
    }

    /// The lists of an account in conflict as the core reports them, in its order; empty otherwise.
    /// `name` gives a device's name, or nil when this Mac doesn't know it.
    static func conflictLists(_ status: AccountStatus?, name: (String) -> String?) -> [ConflictList] {
        guard let status, status.inConflict else { return [] }
        func known(_ key: String) -> String { name(key) ?? L("an unknown device") }
        return status.branches.enumerated().map { index, branch in
            var lines: [String] = []
            if let devices = branch.devices {
                lines.append(
                    devices.isEmpty
                        ? L("No devices")
                        : String(format: L("Devices: %@"), devices.map(known).formatted(.list(type: .and))))
            } else {
                lines.append(L("Its devices aren't known: there are too many lists."))
            }
            if let admin = branch.admin { lines.append(String(format: L("Main device: %@"), known(admin))) }
            if let writer = branch.writer { lines.append(String(format: L("Written by: %@"), known(writer))) }
            return ConflictList(
                id: branch.id, title: String(format: L("List %lld"), index + 1), detail: lines.joined(separator: "\n"))
        }
    }

    /// This device is in the account and the core names another one as the main device. False while it
    /// names none: before it's read, without an account log, and in a conflict.
    static func isMember(_ status: AccountStatus?) -> Bool {
        guard let status, status.admin != nil, status.standing == .active else { return false }
        return !status.members.contains { $0.isSelf && $0.isAdmin }
    }

    /// Devices still in the account whose grant a removed device signed. `removeDevices` re-grants,
    /// as the remover, only the devices a removed admin added that have no other chain, so these
    /// keep another chain's role, which may be lower than `devices()` shows, or miss new
    /// conversations. The core gives neither, and pairing again can't raise a role.
    static func notRegranted(_ devices: [Device]) -> [Device] {
        let removed = Set(devices.filter(\.revoked).map(\.id))
        return devices.filter { device in
            !device.isSelf && !device.revoked && device.addedBy.map(removed.contains) == true
        }
    }

    static func notRegrantedMessage(_ names: [String]) -> String {
        let list = names.formatted(.list(type: .and))
        return names.count == 1
            ? String(
                format: L("%@ was added by a device you removed. It may have lost the role that device gave it, or miss new chats. To be sure, remove it, then add it again after reinstalling Osaurus on it."),
                list)
            : String(
                format: L("%@ were added by a device you removed. They may have lost the roles that device gave them, or miss new chats. To be sure, remove them, then add them again after reinstalling Osaurus on them."),
                list)
    }

    /// The devices the user closed that notice for, comma-separated.
    static let dismissedNotRegrantedKey = "sync.notRegrantedDismissed"

    /// The core's refusal while a device blocks the upgrade names it; anything else is a sync error.
    static func upgradeFailureMessage(_ error: Error) -> String {
        if let error = error as? SyncError, error.code == SyncErrorCode.invalidInput,
            error.logDetail.contains("must update and connect")
        {
            return L("A device still needs the latest Osaurus. Update it and let it connect, or remove it, then try again.")
        }
        return error.syncUserMessage
    }
}
