//
//  StorageKeyManager.swift
//  osaurus
//
//  Manages the data-encryption key (DEK) used by the opt-in at-rest
//  encryption: the SQLCipher databases in `StorageDatabaseCatalog` and the
//  AES-GCM `.osec` files (attachment blobs, `sync-local/` state). In the
//  default plaintext posture nothing asks for this key.
//
//  The DEK is a 32-byte raw `SymmetricKey` stored in the macOS Keychain
//  with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. Unlike the
//  Identity master key, the DEK is **not** biometric-gated — every app
//  launch and every background task needs to open the DBs without a
//  prompt. By default the DEK is a fresh `CSPRNG` 32-byte key persisted
//  to Keychain. An opt-in mode (`deriveFromMasterKey:`) replaces it
//  with `HKDF<SHA256>(masterKeyBytes, salt, info)` so the DEK is
//  reproducible alongside iCloud-synced identity for users who want
//  cross-device portability. That opt-in path requires a one-time
//  biometric prompt from `MasterKey.getPrivateKey`.
//
//  Design notes:
//  - We never write the master key out, only the derived DEK.
//  - The HKDF salt is stored alongside in plaintext (`~/.osaurus/.storage-key.salt`);
//    by itself it leaks nothing because HKDF without the master key is
//    not invertible.
//  - Once retrieved, the DEK is cached in-process; `wipeCache()` zeroes
//    the raw bytes on app shutdown.
//

import CryptoKit
import Foundation
import LocalAuthentication
import OsaurusRepository
import Security
import os

public enum StorageKeyError: LocalizedError {
    case keychainWriteFailed(OSStatus)
    case keychainReadFailed(OSStatus)
    case derivationFailed
    case randomFailed
    case rotationFailed(String)
    /// The DEK could not be read, yet encrypted artifacts already exist on disk.
    /// Minting a fresh key here would permanently brick the user's data, so we
    /// fail closed and let the caller surface a recoverable error instead.
    case keyUnavailableForExistingData

    public var errorDescription: String? {
        switch self {
        case .keychainWriteFailed(let s): return "Failed to write storage key to Keychain (status \(s))"
        case .keychainReadFailed(let s): return "Failed to read storage key from Keychain (status \(s))"
        case .derivationFailed: return "Failed to derive storage key from master key"
        case .randomFailed: return "Failed to generate cryptographically secure random bytes"
        case .rotationFailed(let m): return "Storage key rotation failed: \(m)"
        case .keyUnavailableForExistingData:
            return
                "Storage encryption key is unavailable but encrypted data already exists. Refusing to create a replacement key to avoid data loss."
        }
    }
}

/// Manages the symmetric data-encryption key used for at-rest encryption.
///
/// Threadsafe: backed by an unfair lock; the in-memory cached key is only
/// mutated under the lock. The first `currentKey()` call performs the
/// (potentially expensive) Keychain read + HKDF derivation; subsequent
/// calls return the cached value without IO.
public final class StorageKeyManager: @unchecked Sendable {
    public static let shared = StorageKeyManager()

    static let service = "com.osaurus.storage"
    static let keyAccount = "data-encryption-key"
    static let saltAccount = "data-encryption-salt"
    /// The next key while a rotation is re-encrypting. Present only between
    /// the first rekey and the swap to the new key, so finding it at launch
    /// means a rotation was cut off (see `StorageExportService`).
    static let pendingKeyAccount = "data-encryption-key.pending"

    /// Posted the first time the DEK becomes resident in this process
    /// (nil -> non-nil cache transition). Subsystems that were gated off
    /// at launch because storage wasn't ready observe this to start once
    /// the key is unlocked. Posted from
    /// whatever thread performed the unlock; observers must hop as needed.
    public static let storageKeyDidBecomeResident = Notification.Name(
        "OsaurusStorageKeyDidBecomeResident"
    )

    /// Domain-separation tag used in HKDF for v1 of the storage key
    /// derivation. Bumping requires a key rotation.
    static let hkdfInfo = Data("osaurus-storage-v1".utf8)

    /// Filename for the persisted salt (lives next to the encrypted
    /// artifacts so it travels with `~/.osaurus/`). Without the master
    /// key in Keychain the salt is useless.
    private static let saltFilename = ".storage-key.salt"

    /// Non-secret marker written once a DEK has been provisioned for this
    /// install. Diagnostic only: whether a missing key may be replaced is
    /// decided by `encryptedArtifactsExist()`, because after a decrypt (or on
    /// an install that never encrypted) the marker outlives every file the old
    /// key protected. Cleared by `resetForWipe()`.
    private static let provisionedMarkerFilename = ".storage-key.provisioned"

    private let log = Logger(subsystem: "ai.osaurus", category: "storage.key")

    private var lock = os_unfair_lock_s()
    private var cachedKey: SymmetricKey?
    private var cachedReadFailureStatus: OSStatus?
    private var ephemeralPendingKey: SymmetricKey?
    private let keychainQueue = DispatchQueue(label: "ai.osaurus.storage-key.keychain")

    private init() {}

    // MARK: - Public API

    /// Live proof/test launches can set this to avoid reading or writing the
    /// user's login Keychain. Production launches leave it unset. Test
    /// processes are disabled whether or not they set it, unless they set
    /// `OSAURUS_TESTS_USE_REAL_KEYCHAIN=1`.
    public static var disablesKeychainForProcess: Bool {
        ProcessInfo.processInfo.environment["OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS"] == "1"
            || TestProcessIsolation.disablesKeychain
    }

    /// Keychain-disabled processes keep an in-memory key per process. A test
    /// Keychain replaces that so the real resolution path runs.
    private var usesEphemeralKey: Bool {
        #if DEBUG
            if Self.keychainForTesting != nil { return false }
        #endif
        return Self.disablesKeychainForProcess
    }

    /// Returns the current data-encryption key, generating + persisting
    /// one on first call. Throws on Keychain or derivation failure.
    public func currentKey() throws -> SymmetricKey {
        os_unfair_lock_lock(&lock)
        if let cached = cachedKey {
            os_unfair_lock_unlock(&lock)
            return cached
        }
        if let cachedFailure = cachedReadFailureStatus {
            os_unfair_lock_unlock(&lock)
            throw StorageKeyError.keychainReadFailed(cachedFailure)
        }
        os_unfair_lock_unlock(&lock)

        return try keychainQueue.sync {
            os_unfair_lock_lock(&lock)
            if let cached = cachedKey {
                os_unfair_lock_unlock(&lock)
                return cached
            }
            if let cachedFailure = cachedReadFailureStatus {
                os_unfair_lock_unlock(&lock)
                throw StorageKeyError.keychainReadFailed(cachedFailure)
            }
            os_unfair_lock_unlock(&lock)

            let key: SymmetricKey
            if usesEphemeralKey {
                key = try generateInMemoryKey()
            } else if let existing = try readKeychainKey() {
                key = SymmetricKey(data: existing)
                markProvisioned()
            } else if Self.encryptedArtifactsExist() {
                // Fail closed. The DEK is missing but files encrypted under it
                // are still on disk. Encrypting new data under a fresh key would
                // split the install across two keys and leave the old data
                // permanently unreadable even if the real key comes back.
                // Surface a recoverable error instead.
                log.error(
                    "Storage DEK is missing but encrypted storage already exists; refusing to mint a replacement key"
                )
                throw StorageKeyError.keyUnavailableForExistingData
            } else {
                if FileManager.default.fileExists(atPath: provisionedMarkerFile().path) {
                    log.notice("Storage DEK was provisioned before but no encrypted data remains; minting a new key")
                }
                key = try generateAndPersistKey()
                markProvisioned()
            }

            cacheResidentKey(key)
            return key
        }
    }

    /// Cache a freshly resolved key, posting `storageKeyDidBecomeResident`
    /// on the nil -> non-nil transition (outside the lock).
    private func cacheResidentKey(_ key: SymmetricKey) {
        os_unfair_lock_lock(&lock)
        let wasResident = cachedKey != nil
        cachedKey = key
        cachedReadFailureStatus = nil
        os_unfair_lock_unlock(&lock)
        if !wasResident {
            NotificationCenter.default.post(
                name: Self.storageKeyDidBecomeResident,
                object: nil
            )
        }
    }

    /// True only when the key is already resident in this process. This never
    /// touches Keychain, so startup/UI code can fail closed without prompting.
    public var hasCachedKey: Bool {
        os_unfair_lock_lock(&lock)
        let cached = cachedKey != nil
        os_unfair_lock_unlock(&lock)
        return cached
    }

    /// True when storage can be opened/written right now without risking a
    /// synchronous Keychain prompt. In the default plaintext posture no key
    /// is needed, so this is always true; in opt-in encrypted mode it requires
    /// the DEK to already be resident (`hasCachedKey`). Launch and UI gates use
    /// this so plaintext stores always come up while encrypted stores still
    /// fail closed until the key is unlocked.
    public var isStorageReadyForWrites: Bool {
        if StorageEncryptionPolicy.shared.isEncryptionEnabled {
            return hasCachedKey
        }
        return true
    }

    /// Populate the in-process key cache before storage database queues start
    /// opening. This keeps later `currentKey()` calls off the slow Keychain path.
    public func prewarmCurrentKey() throws {
        _ = try currentKey()
    }

    /// Prewarm from a libdispatch worker instead of pinning a Swift
    /// cooperative-executor thread inside synchronous Keychain APIs.
    public func prewarmCurrentKeyOffCooperativeExecutor() async throws {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    try self.prewarmCurrentKey()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Returns true when a persisted key exists in Keychain. Cheap; no
    /// Touch ID prompt.
    public func keyExists() -> Bool {
        if usesEphemeralKey {
            return hasCachedKey
        }
        #if DEBUG
            if let fake = Self.keychainForTesting { return fake.contains(Self.keyAccount) }
        #endif
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: InstanceKeychainScope.service(Self.service),
            kSecAttrAccount as String: Self.keyAccount,
            kSecReturnData as String: false,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip,
        ]
        return SecItemCopyMatching(base as CFDictionary, nil) == errSecSuccess
    }

    /// Generate a new key, replacing the existing one. Caller is
    /// responsible for re-keying SQLCipher databases and re-wrapping
    /// `.osec` files. The cached key is updated atomically.
    public func rotate() throws -> SymmetricKey {
        let key = try generateAndPersistKey(forceFresh: true)
        cacheResidentKey(key)
        return key
    }

    /// Atomically replace the cached + Keychain-persisted key with a
    /// caller-provided one. Used by `StorageExportService.rotateStorageKey`
    /// after it re-encrypts every artifact under the new key — we
    /// can't call `rotate()` because that would generate a *third*
    /// unrelated key.
    public func install(key: SymmetricKey) throws {
        let bytes = key.withUnsafeBytes { Data($0) }
        try persistKeychain(data: bytes)
        markProvisioned()
        cacheResidentKey(key)
    }

    // MARK: - Rotation staging

    /// The key a rotation in progress is moving to, or nil when no rotation
    /// was left unfinished.
    public func pendingRotationKey() throws -> SymmetricKey? {
        if usesEphemeralKey {
            os_unfair_lock_lock(&lock)
            defer { os_unfair_lock_unlock(&lock) }
            return ephemeralPendingKey
        }
        return try keychainQueue.sync {
            try readItem(account: Self.pendingKeyAccount).map { SymmetricKey(data: $0) }
        }
    }

    /// True when a rotation was staged and not cleared. A plain file check, so
    /// launch can skip the Keychain entirely when no rotation was in flight.
    public var rotationMayBeInterrupted: Bool {
        FileManager.default.fileExists(atPath: rotatingMarkerFile().path)
    }

    /// Persist the key a rotation is about to move to, before any file is
    /// re-encrypted under it, so a crash mid-rotation can still read them.
    public func stagePendingRotationKey(_ key: SymmetricKey) throws {
        OsaurusPaths.ensureExistsSilent(OsaurusPaths.root())
        try Data([0x01]).write(to: rotatingMarkerFile(), options: [.atomic])
        if usesEphemeralKey {
            os_unfair_lock_lock(&lock)
            ephemeralPendingKey = key
            os_unfair_lock_unlock(&lock)
            return
        }
        let bytes = key.withUnsafeBytes { Data($0) }
        try keychainQueue.sync {
            try persistItem(account: Self.pendingKeyAccount, data: bytes, label: "Osaurus Storage Encryption Key (rotating)")
        }
    }

    /// Drop the staged rotation key once every file is under one key again.
    public func clearPendingRotationKey() {
        if usesEphemeralKey {
            os_unfair_lock_lock(&lock)
            ephemeralPendingKey = nil
            os_unfair_lock_unlock(&lock)
        } else {
            keychainQueue.sync { deleteItem(account: Self.pendingKeyAccount) }
        }
        try? FileManager.default.removeItem(at: rotatingMarkerFile())
    }

    private func rotatingMarkerFile() -> URL {
        OsaurusPaths.root().appendingPathComponent(".storage-key.rotating")
    }

    /// Replace the current DEK with one deterministically derived from
    /// the Identity master key. **Triggers biometric prompt** because
    /// it must read the master key bytes. Use only as an explicit
    /// opt-in when the user wants their encrypted storage to be
    /// reproducible on another device with the same iCloud Keychain
    /// (and thus the same master key).
    public func deriveFromMasterKey(context: LAContext) throws -> SymmetricKey {
        if usesEphemeralKey {
            let key = try generateInMemoryKey()
            cacheResidentKey(key)
            return key
        }
        guard MasterKey.exists() else {
            throw StorageKeyError.derivationFailed
        }
        var masterBytes = try MasterKey.getPrivateKey(context: context)
        defer {
            masterBytes.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                memset(base, 0, ptr.count)
            }
        }

        let salt = try fetchOrCreateSalt()
        let inputKey = SymmetricKey(data: masterBytes)
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: inputKey,
            salt: salt,
            info: Self.hkdfInfo,
            outputByteCount: 32
        )
        let derivedBytes = derived.withUnsafeBytes { Data($0) }
        try persistKeychain(data: derivedBytes)

        let key = SymmetricKey(data: derivedBytes)
        cacheResidentKey(key)
        log.info("Storage key re-derived from master key (HKDF-SHA256)")
        return key
    }

    /// Best-effort destruction of the in-memory cached key.
    public func wipeCache() {
        os_unfair_lock_lock(&lock)
        cachedKey = nil
        cachedReadFailureStatus = nil
        os_unfair_lock_unlock(&lock)
    }

    /// Wipes both the in-memory cache and the Keychain entry. Intended
    /// for "Reset encrypted storage" in Settings or onboarding wipe.
    /// **Irreversible.** Caller is responsible for moving any encrypted
    /// data out first if it should be preserved.
    public func resetForWipe() {
        if usesEphemeralKey {
            try? FileManager.default.removeItem(at: saltFile())
            try? FileManager.default.removeItem(at: provisionedMarkerFile())
            clearPendingRotationKey()
            wipeCache()
            return
        }
        for account in [Self.keyAccount, Self.saltAccount, Self.pendingKeyAccount] {
            deleteItem(account: account)
        }
        try? FileManager.default.removeItem(at: saltFile())
        try? FileManager.default.removeItem(at: provisionedMarkerFile())
        try? FileManager.default.removeItem(at: rotatingMarkerFile())
        wipeCache()
    }

    // MARK: - Internal helpers

    private static func requiresUserInteraction(_ status: OSStatus) -> Bool {
        status == errSecInteractionNotAllowed
            || status == errSecAuthFailed
            || status == errSecUserCanceled
    }

    private func cacheReadFailureIfNonInteractiveBlocked(_ status: OSStatus) {
        guard Self.requiresUserInteraction(status) else { return }
        os_unfair_lock_lock(&lock)
        cachedReadFailureStatus = status
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - Fail-closed provisioning guard

    private func provisionedMarkerFile() -> URL {
        OsaurusPaths.root().appendingPathComponent(Self.provisionedMarkerFilename)
    }

    /// Record that a DEK exists for this install. Best-effort and idempotent;
    /// the marker only feeds diagnostics, see `provisionedMarkerFilename`.
    private func markProvisioned() {
        let url = provisionedMarkerFile()
        if FileManager.default.fileExists(atPath: url.path) { return }
        OsaurusPaths.ensureExistsSilent(OsaurusPaths.root())
        try? Data([0x01]).write(to: url, options: [.atomic])
    }

    /// True when any file the storage key protects is actually encrypted on
    /// disk: a catalog database whose header isn't plaintext SQLite, or an
    /// `.osec` file. A missing key may only be replaced when this is false.
    /// Plaintext databases don't count, so an install that never encrypted
    /// (every install since the plaintext default) can still opt in.
    static func encryptedArtifactsExist() -> Bool {
        // `work.db` is no longer opened, but an old encrypted copy still
        // holds data under the original key.
        let paths = StorageDatabaseCatalog.databaseTargets().map(\.path) + [OsaurusPaths.workDatabaseFile().path]
        for path in paths where StorageFileFormat.detect(path: path) == .encrypted {
            return true
        }
        let fm = FileManager.default
        for root in StorageDatabaseCatalog.encryptedFileRoots() {
            guard let files = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in files where url.pathExtension == "osec" {
                return true
            }
        }
        return false
    }

    private func generateAndPersistKey(forceFresh: Bool = false) throws -> SymmetricKey {
        if usesEphemeralKey {
            return try generateInMemoryKey()
        }
        var raw = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &raw) == errSecSuccess else {
            throw StorageKeyError.randomFailed
        }
        let keyBytes = Data(raw)
        for i in raw.indices { raw[i] = 0 }
        try persistKeychain(data: keyBytes)
        log.info("Storage key generated (\(forceFresh ? "rotated" : "first-run")) and persisted")
        return SymmetricKey(data: keyBytes)
    }

    private func generateInMemoryKey() throws -> SymmetricKey {
        var raw = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &raw) == errSecSuccess else {
            throw StorageKeyError.randomFailed
        }
        let keyBytes = Data(raw)
        for i in raw.indices { raw[i] = 0 }
        log.info("Storage key generated in-memory for OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS")
        return SymmetricKey(data: keyBytes)
    }

    /// Fetch the persisted HKDF salt or create a fresh one. We persist
    /// to **both** Keychain and a sidecar file so neither single delete
    /// breaks reproducibility.
    private func fetchOrCreateSalt() throws -> Data {
        if usesEphemeralKey {
            if let s = readSaltSidecar() {
                return s
            }
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else {
                throw StorageKeyError.randomFailed
            }
            let salt = Data(bytes)
            try? writeSaltSidecar(salt)
            return salt
        }
        if let s = try readKeychainSalt() {
            try? writeSaltSidecar(s)
            return s
        }
        if let s = readSaltSidecar() {
            try? persistKeychainSalt(s)
            return s
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else {
            throw StorageKeyError.randomFailed
        }
        let salt = Data(bytes)
        try persistKeychainSalt(salt)
        try? writeSaltSidecar(salt)
        return salt
    }

    private func saltFile() -> URL {
        OsaurusPaths.root().appendingPathComponent(Self.saltFilename)
    }

    private func writeSaltSidecar(_ data: Data) throws {
        OsaurusPaths.ensureExistsSilent(OsaurusPaths.root())
        try data.write(to: saltFile(), options: [.atomic])
    }

    private func readSaltSidecar() -> Data? {
        let url = saltFile()
        return try? Data(contentsOf: url)
    }

    // MARK: - Keychain (key)

    private func persistKeychain(data: Data) throws {
        if usesEphemeralKey { return }
        try persistItem(account: Self.keyAccount, data: data, label: "Osaurus Storage Encryption Key")
    }

    private func readKeychainKey() throws -> Data? {
        if usesEphemeralKey { return nil }
        return try readItem(account: Self.keyAccount)
    }

    // MARK: - Keychain (salt)

    private func persistKeychainSalt(_ data: Data) throws {
        if usesEphemeralKey { return }
        try persistItem(account: Self.saltAccount, data: data, label: "Osaurus Storage Key Derivation Salt")
    }

    private func readKeychainSalt() throws -> Data? {
        if usesEphemeralKey { return nil }
        return try readItem(account: Self.saltAccount)
    }

    // MARK: - Keychain item persistence (legacy file-based keychain)
    //
    // The DEK + salt live in the login keychain. Release builds keep a stable
    // Developer ID Designated Requirement, so an updated build reads back the
    // items the previous build wrote without an ACL password prompt.

    /// Write `attributes` for `account` to the keychain (update-or-add).
    private func persistItem(account: String, data: Data, label: String) throws {
        #if DEBUG
            if let fake = Self.keychainForTesting {
                try fake.write(data, account: account)
                return
            }
        #endif
        if Self.disablesKeychainForProcess { return }
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: InstanceKeychainScope.service(Self.service),
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrLabel as String: label,
        ]

        let update = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if update == errSecSuccess { return }
        if update != errSecItemNotFound {
            log.error("Storage item SecItemUpdate failed: \(update)")
        }
        var addQuery = baseQuery
        addQuery.merge(attributes) { _, new in new }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw StorageKeyError.keychainWriteFailed(addStatus)
        }
    }

    /// Read `account` from the keychain. A read blocked on user interaction is
    /// remembered only for the DEK itself, so later `currentKey()` calls fail
    /// fast instead of retrying a prompt-less read.
    private func readItem(account: String) throws -> Data? {
        let status: OSStatus
        var data: Data?
        #if DEBUG
            if let fake = Self.keychainForTesting {
                (status, data) = fake.read(account)
                return try finishRead(account: account, status: status, data: data)
            }
        #endif
        if Self.disablesKeychainForProcess { return nil }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: InstanceKeychainScope.service(Self.service),
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip,
        ]

        var result: AnyObject?
        status = SecItemCopyMatching(base as CFDictionary, &result)
        data = result as? Data
        return try finishRead(account: account, status: status, data: data)
    }

    private func finishRead(account: String, status: OSStatus, data: Data?) throws -> Data? {
        if status == errSecItemNotFound { return nil }
        if status != errSecSuccess {
            if account == Self.keyAccount {
                cacheReadFailureIfNonInteractiveBlocked(status)
            }
            throw StorageKeyError.keychainReadFailed(status)
        }
        return data
    }

    private func deleteItem(account: String) {
        #if DEBUG
            if let fake = Self.keychainForTesting {
                fake.delete(account)
                return
            }
        #endif
        if Self.disablesKeychainForProcess { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: InstanceKeychainScope.service(Self.service),
            kSecAttrAccount as String: account,
        ]
        _ = SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Test injection

#if DEBUG
    /// In-memory stand-in for the storage key's Keychain items, so tests run
    /// the real resolution path (including the fail-closed guard) without the
    /// login Keychain. `readStatus` / `writeStatus` simulate a locked or
    /// failing Keychain.
    public final class StorageKeyTestKeychain: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String: Data] = [:]
        private var _readStatus: OSStatus = errSecSuccess
        private var _writeStatus: OSStatus = errSecSuccess

        public init() {}

        public var readStatus: OSStatus {
            get { lock.withLock { _readStatus } }
            set { lock.withLock { _readStatus = newValue } }
        }

        public var writeStatus: OSStatus {
            get { lock.withLock { _writeStatus } }
            set { lock.withLock { _writeStatus = newValue } }
        }

        public func contains(_ account: String) -> Bool {
            lock.withLock { items[account] != nil }
        }

        public func value(_ account: String) -> Data? {
            lock.withLock { items[account] }
        }

        func read(_ account: String) -> (OSStatus, Data?) {
            lock.withLock {
                if _readStatus != errSecSuccess { return (_readStatus, nil) }
                guard let data = items[account] else { return (errSecItemNotFound, nil) }
                return (errSecSuccess, data)
            }
        }

        func write(_ data: Data, account: String) throws {
            try lock.withLock {
                guard _writeStatus == errSecSuccess else {
                    throw StorageKeyError.keychainWriteFailed(_writeStatus)
                }
                items[account] = data
            }
        }

        func delete(_ account: String) {
            lock.withLock { _ = items.removeValue(forKey: account) }
        }
    }

    extension StorageKeyManager {
        private static let testKeychainLock = NSLock()
        nonisolated(unsafe) private static var _keychainForTesting: StorageKeyTestKeychain?

        /// Route every storage-key Keychain read and write to an in-memory
        /// store. Set to nil to restore the real Keychain (or the ephemeral
        /// key under `OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS`).
        public static var keychainForTesting: StorageKeyTestKeychain? {
            get { testKeychainLock.withLock { _keychainForTesting } }
            set { testKeychainLock.withLock { _keychainForTesting = newValue } }
        }

        /// Inject a deterministic key for tests. Only available in DEBUG.
        /// Bypasses Keychain entirely.
        public func _setKeyForTesting(_ key: SymmetricKey) {
            os_unfair_lock_lock(&lock)
            cachedKey = key
            os_unfair_lock_unlock(&lock)
        }
    }
#endif
