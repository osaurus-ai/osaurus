//
//  SyncWayBack.swift
//  osaurus
//
//  What a Mac that was signed out of its version 1 account says, and what a
//  recovery phrase or a pairing does there. The phrase of its own account, or
//  pairing with one of its devices, brings it back with its chats, unless one
//  of its own devices removed it: then neither does. The core tells the two
//  apart only once the phrase is tried. Nothing here deletes anything.
//

import Foundation
import OsaurusSync

enum SyncWayBack {
    enum Stage: Equatable {
        /// Signed out, and the phrase wasn't tried yet.
        case untried
        /// The account's phrase was taken and this Mac is still out: its own account removed it.
        case stillRemoved
    }

    /// What a phrase did on this Mac.
    enum PhraseResult: Equatable {
        case restored
        case stillRemoved
    }

    enum PhraseError: LocalizedError {
        /// A signed-out Mac takes only the phrase of the account it was in.
        case otherAccount

        var errorDescription: String? {
            L(
                "That isn't the recovery phrase of the account this Mac was in, so nothing changed. If the phrase was changed when this Mac was removed, it can't bring this Mac back."
            )
        }
    }

    // MARK: - Words

    static func message(_ stage: Stage) -> String {
        switch stage {
        case .untried:
            return L(
                "It was taken out of your account and no longer syncs. Its chats are still here to read. If you didn't remove it, restore it from your recovery phrase or pair it again, and it keeps its chats. A Mac that has never synced with this account needs pairing even after the phrase. If one of your own devices did remove it, neither brings it back."
            )
        case .stillRemoved:
            return L(
                "One of your own devices removed this Mac, so neither the phrase nor pairing can bring it back. Its chats are still here to read. To sync this Mac again, you would have to start over with Sign Out and Remove Chats in Developer Tools → Sync. That deletes every chat on this Mac, and chats that are only here are lost."
            )
        }
    }

    /// After the phrase worked. Devices that never synced with this Mac don't find it by the phrase alone.
    static func backMessage(knowsOtherDevices: Bool) -> String {
        knowsOtherDevices
            ? L(
                "It syncs with your account again. If it doesn't with one of your devices, update Osaurus there or pair this Mac again."
            )
            : L("To sync with your other devices, pair this Mac with one of them.")
    }

    /// The core refuses to sign a removed Mac out with its chats.
    static func keepChatsDescription(removed: Bool) -> String {
        removed
            ? L("A Mac that was removed from your devices can't sign out and keep its chats. They stay here to read.")
            : L("This Mac stops syncing. Its chats stay here, on this Mac only, and you can pair it again later.")
    }

    static func removeChatsDescription(removed: Bool) -> String {
        removed
            ? L(
                "Only if nothing else brought this Mac back. Deletes every chat on this Mac. Chats that are only on this Mac are lost for good."
            )
            : L("Deletes this Mac's copy of every chat and its sync keys. Your other devices keep theirs.")
    }

    static func removeChatsConfirmation(removed: Bool) -> String {
        let deletes = L(
            "Every chat on this Mac and its sync keys are deleted, and so are chats set aside to wait for a recovery phrase. Chats that weren't synced to another device are lost."
        )
        guard removed else { return deletes }
        return deletes + "\n\n" + L("To keep them, try your recovery phrase or pairing this Mac again first.")
    }

    // MARK: - Pairing

    /// The core of a Mac its own account removed never answers, which looks the same as a device out of reach.
    static var pairingUnanswered: String {
        L(
            "The other device didn't answer. Check that Osaurus is open there and still shows the link, then try again. If that doesn't help, one of your own devices may have removed this Mac, and then pairing can't bring it back."
        )
    }

    static var pairingOtherAccount: String {
        L(
            "That device is in another account, so pairing with it can't bring this Mac back. Use a device of the account this Mac was in."
        )
    }

    // MARK: - The phrase

    /// The typed phrase for the core. The account may have been made from an Osaurus wallet, and its owner may have
    /// written down only the wallet's phrase: where that one makes `account`, the phrase it derives is taken.
    static func phrase(_ typed: String, account: String) -> String {
        let words = typed.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        let plain = words.joined(separator: " ")
        guard var key = try? MasterKeyMnemonic.key(fromMnemonic: words) else { return plain }
        defer { key.zeroOut() }
        guard let derived = try? SyncWalletLink.phrase(masterKey: key),
            var entropy = try? MasterKeyMnemonic.key(fromMnemonic: derived)
        else { return plain }
        defer { entropy.zeroOut() }
        return (try? SyncWalletLink.rootKey(entropy: entropy)) == account ? derived.joined(separator: " ") : plain
    }

    /// Tries `typed` on a signed-out Mac. The core takes the phrase of a Mac its own account removed too, without
    /// letting it back in, so the answer is read from its list of devices.
    static func recover(_ typed: String, core: SyncCore) throws -> PhraseResult {
        do {
            try core.recoverFromPhrase(phrase: phrase(typed, account: core.userKey()))
        } catch let error as SyncError where error.code == SyncErrorCode.deviceRevoked {
            throw PhraseError.otherAccount
        }
        guard try !isRemoved(core) else { return .stillRemoved }
        core.syncNow()
        return .restored
    }

    static func isRemoved(_ core: SyncCore) throws -> Bool {
        try core.devices().contains { $0.isSelf && $0.revoked }
    }
}
