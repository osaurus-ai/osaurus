//
//  SyncOldPhrase.swift
//  osaurus
//
//  A recovery phrase entered to get chats back on this Mac, rather than to
//  change the account: after a version 1 account signed this Mac out, which
//  an older version could do by mistake, or for chats set aside when the
//  Keychain lost their key (`SyncCore.recoverFromPhrase`,
//  `startOverFromPhrase`). Nothing here deletes anything.
//

import Foundation
import OsaurusRepository
import OsaurusSync
import os

enum SyncOldPhrase {
    enum Outcome: Equatable {
        /// This Mac has the phrase's identity, with every chat it held.
        case restored
        /// It has, but its own account removed it.
        case stillRemoved
        /// The phrase opens a version 2 account's old chats and nothing else. The user is asked first.
        case opensOldChats
    }

    private static let log = Logger(subsystem: "ai.osaurus", category: "sync")

    /// The phrase for the core. An account made with an Osaurus wallet has the phrase the wallet's own derives, and its
    /// owner may only have written down that one, so the one that is `account`'s is taken when there is one.
    static func phrase(_ typed: String, account: String?) -> [String] {
        let words = typed.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        guard let account, self.account(of: words) != account,
            var master = try? MasterKeyMnemonic.key(fromMnemonic: words)
        else { return words }
        defer { master.zeroOut() }
        var root = SyncWalletLink.rootEntropy(masterKey: master)
        defer { root.zeroOut() }
        let derived = [try? SyncWalletLink.phrase(masterKey: master), try? MasterKeyMnemonic.mnemonic(forKey: root)]
        return derived.compactMap { $0 }.first { self.account(of: $0) == account } ?? words
    }

    /// The account a phrase makes, as the core names it (`SyncCore.userKey`).
    static func account(of words: [String]) -> String? {
        guard var entropy = try? MasterKeyMnemonic.key(fromMnemonic: words) else { return nil }
        defer { entropy.zeroOut() }
        return try? SyncWalletLink.rootKey(entropy: entropy)
    }

    /// After a sign-out only this account's phrase does: any other would put this Mac in another account. `linked` is the
    /// account the wallet made, if one was linked here.
    static func recover(_ typed: String, signedOut: Bool, linked: String?, core: SyncCore) throws -> Outcome {
        let account = signedOut ? try core.userKey() : linked
        let words = phrase(typed, account: account)
        if signedOut, self.account(of: words) != account {
            throw SyncError.InvalidInput(code: SyncErrorCode.invalidInput, detail: "not this account's phrase")
        }
        do {
            try core.recoverFromPhrase(phrase: words.joined(separator: " "))
        } catch let error as SyncError where error.code == SyncErrorCode.startOverFromPhrase {
            return .opensOldChats
        }
        core.syncNow()
        let removed = try core.devices().first(where: \.isSelf)?.revoked == true
        log.notice("recovery phrase taken; still removed: \(removed, privacy: .public)")
        return removed ? .stillRemoved : .restored
    }

    /// Before `startOverFromPhrase`: what it can't do, and what it costs.
    static func warning(inAccount: Bool) -> String {
        [
            L("This phrase opens the old chats of an account on version 2. You can read them here or move them to a new account. It doesn't put this Mac back in that account: if another of its devices still works, add this Mac there instead, and the chats come from it."),
            inAccount
                ? L("This Mac also leaves the account it is in now. Its chats from there stay to read, and anything not sent yet stays unsent.")
                : nil,
        ].compactMap { $0 }.joined(separator: "\n\n")
    }
}
