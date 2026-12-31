//
//  SyncWalletLink.swift
//  osaurus
//
//  One recovery phrase for both: the sync user secret is derived from the
//  Osaurus wallet's master key, so restoring the wallet restores sync. The
//  link is recorded in `config/sync.json`, which survives Keychain loss, and
//  cleared when anything other than the link replaces the sync identity.
//

import CryptoKit
import Foundation
import OsaurusSync
import os

@MainActor
enum SyncWalletLink {
    nonisolated static let derivationInfo = "osaurus-sync/user-secret/v1"
    /// Account version 2: the account root comes from the wallet under this info, never from
    /// the version 1 user secret, which every version 1 device holds.
    nonisolated static let rootDerivationInfo = "osaurus-sync/root/v2"

    private static let log = Logger(subsystem: "ai.osaurus", category: "sync.wallet")
    private static var observer: NSObjectProtocol?

    /// The sync recovery phrase `masterKey` derives:
    /// HKDF-SHA256(master, info: `derivationInfo`) as 24 BIP39 words.
    nonisolated static func phrase(masterKey: Data) throws -> [String] {
        var entropy = derive(masterKey: masterKey, info: derivationInfo)
        defer { entropy.zeroOut() }
        return try MasterKeyMnemonic.mnemonic(forKey: entropy)
    }

    /// The version 2 root entropy `masterKey` derives, for `upgradeAccount(rootEntropy:)`:
    /// HKDF-SHA256(master, info: `rootDerivationInfo`). Its 24 words are the account's phrase.
    nonisolated static func rootEntropy(masterKey: Data) -> Data {
        derive(masterKey: masterKey, info: rootDerivationInfo)
    }

    /// The account key (`SyncCore.userKey()`) the root `entropy` makes, as the core derives it.
    nonisolated static func rootKey(entropy: Data) throws -> String {
        let seed = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: entropy),
            salt: Data("osaurus-sync".utf8),
            info: Data("osaurus-sync/user-key/v1".utf8),
            outputByteCount: 32
        )
        let key = try seed.withUnsafeBytes { try Curve25519.Signing.PrivateKey(rawRepresentation: $0) }
        return key.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func derive(masterKey: Data, info: String) -> Data {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: masterKey),
            info: Data(info.utf8),
            outputByteCount: 32
        ).withUnsafeBytes { Data($0) }
    }

    enum LinkError: LocalizedError {
        /// Version 2: this account's root isn't the one the wallet derives.
        case differentRoot

        var errorDescription: String? {
            L("This sync account's recovery phrase isn't the one your Osaurus recovery phrase makes, so it can't be linked. Keep the sync phrase you saved.")
        }
    }

    /// Adopts the sync identity `masterKey` derives, keeping this Mac's
    /// chats, and records the link. On version 2 the link holds only for the
    /// root the wallet derives: a backup waiting for its phrase recovers with
    /// it, and any other root is left alone.
    static func link(masterKey: Data, core: SyncCore) throws {
        if try core.accountVersion() >= 2 {
            var entropy = rootEntropy(masterKey: masterKey)
            defer { entropy.zeroOut() }
            if try core.recoveryAvailable() {
                try core.recoverFromPhrase(phrase: try MasterKeyMnemonic.mnemonic(forKey: entropy).joined(separator: " "))
            }
            guard try core.userKey() == rootKey(entropy: entropy) else { throw LinkError.differentRoot }
            record(userKey: try core.userKey())
            return
        }
        // The wallet made a version 2 account here, and this Mac lost its keys since: its phrase opens the old chats, but
        // can't put this Mac back in. The user is asked first.
        if try core.recoveryAvailable(), let linked = SyncConfigurationStore.load().walletUserKey {
            var root = rootEntropy(masterKey: masterKey)
            defer { root.zeroOut() }
            if try rootKey(entropy: root) == linked {
                throw SyncError.StartOverFromPhrase(
                    code: SyncErrorCode.startOverFromPhrase, detail: "the wallet's version 2 account")
            }
        }
        let words = try phrase(masterKey: masterKey)
        if try core.recoveryPhrase() != words {
            try core.recoverFromPhrase(phrase: words.joined(separator: " "))
        }
        record(userKey: try core.userKey())
    }

    /// Links a wallet just created or restored on this Mac. Skipped while the
    /// sync account has other devices: changing identity here alone would
    /// split this Mac from them, so that case waits for the Settings action
    /// (and an earlier link, to another wallet, no longer holds).
    static func linkNewWallet(masterKey: Data) async {
        if SyncService.shared.core == nil {
            _ = await Task.detached(priority: .userInitiated) { try? SyncService.shared.open() }.value
        }
        guard let core = SyncService.shared.core else { return }
        do {
            guard try !core.devices().contains(where: { !$0.isSelf && !$0.revoked }) else {
                clear()
                return
            }
            try link(masterKey: masterKey, core: core)
            SyncStatusModel.shared.refresh()
        } catch {
            log.error("wallet link failed: \(error.syncLogDetail, privacy: .public)")
        }
    }

    /// Settings → Sync: link with the wallet on this Mac, or unlock chats
    /// after the sync keys were lost. One biometric read of the master key.
    static func useWalletPhrase() throws {
        guard let core = SyncService.shared.core else { throw SyncConversationStoreError.notOpen }
        var masterKey = try MasterKey.getPrivateKey(context: OsaurusIdentityContext.biometric())
        defer { masterKey.zeroOut() }
        try link(masterKey: masterKey, core: core)
    }

    /// The phrase of the version 2 account the wallet makes, to open its old chats with. For the core only.
    static func rootPhrase() throws -> String {
        var masterKey = try MasterKey.getPrivateKey(context: OsaurusIdentityContext.biometric())
        defer { masterKey.zeroOut() }
        var root = rootEntropy(masterKey: masterKey)
        defer { root.zeroOut() }
        return try MasterKeyMnemonic.mnemonic(forKey: root).joined(separator: " ")
    }

    static var isLinked: Bool { SyncConfigurationStore.load().walletLinked }

    static func clear() {
        var configuration = SyncConfigurationStore.load()
        guard configuration.walletLinked || configuration.walletUserKey != nil else { return }
        configuration.walletLinked = false
        configuration.walletUserKey = nil
        SyncConfigurationStore.save(configuration)
        SyncStatusModel.shared.refresh()
    }

    /// Clears the link when the identity changes to one the wallet didn't
    /// derive. A store waiting for its recovery phrase keeps it, so the
    /// wallet can still unlock it.
    static func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: SyncService.didReplaceIdentityNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { SyncWalletLink.identityReplaced() }
        }
    }

    static func identityReplaced() {
        let configuration = SyncConfigurationStore.load()
        guard configuration.walletLinked else { return }
        guard let core = SyncService.shared.core else {
            clear()
            return
        }
        if (try? core.recoveryAvailable()) == true { return }
        if (try? core.userKey()) != configuration.walletUserKey { clear() }
    }

    static func record(userKey: String) {
        var configuration = SyncConfigurationStore.load()
        configuration.walletLinked = true
        configuration.walletUserKey = userKey
        SyncConfigurationStore.save(configuration)
    }

    #if DEBUG
        static func _resetForTesting() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
        }
    #endif
}
