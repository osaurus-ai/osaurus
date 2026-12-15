//
//  MasterKey.swift
//  osaurus
//
//  Manages the secp256k1 Master Key in iCloud Keychain.
//  This is the root of the Osaurus identity — syncs across devices via iCloud.
//

import Foundation
import LocalAuthentication
import Security

public struct MasterKey: Sendable {
    static let service = "com.osaurus.account"
    static let account = "master-key"

    // MARK: - Generate

    /// Generate a new Master Key, store it in iCloud Keychain, and return the Osaurus ID
    /// alongside the raw 32-byte seed (so callers can derive a BIP39 backup before
    /// zeroing it). The seed Data **must** be wiped by the caller after use.
    ///
    /// - Parameter allowReplace: When false (the default), refuses to run if a Master
    ///   Key already exists in Keychain. The "Reset Identity" flow is the only place
    ///   that should pass `true`.
    @discardableResult
    public static func generate(allowReplace: Bool = false) throws -> (osaurusId: OsaurusID, seed: Data) {
        if !allowReplace, exists() {
            throw OsaurusIdentityError.masterAlreadyExists
        }

        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else {
            throw OsaurusIdentityError.randomFailed
        }

        let keyData = Data(bytes)
        zeroBytes(&bytes)

        let osaurusId = try install(seed: keyData, allowReplace: allowReplace, source: .created)
        return (osaurusId, keyData)
    }

    /// Install a caller-supplied 32-byte seed as the Master Key. Used by the
    /// recovery-from-mnemonic flow to restore a previous identity from a saved
    /// BIP39 phrase.
    ///
    /// - Parameter allowReplace: Mirrors `generate(allowReplace:)`. Defaults to false.
    /// - Parameter source: How the seed is recorded in `MasterKeyArchive`.
    @discardableResult
    public static func install(
        seed keyData: Data,
        allowReplace: Bool = false,
        source: ArchivedIdentity.Source = .restored
    ) throws -> OsaurusID {
        // Hermetic test/proof launches (OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS=1)
        // must not persist identity material into the user's login Keychain.
        // This is the same no-op-write contract every other Keychain wrapper
        // honors via `KeychainQueryHelpers.disablesKeychainForProcess`.
        if KeychainQueryHelpers.disablesKeychainForProcess {
            throw OsaurusIdentityError.keychainWriteFailed
        }
        if !allowReplace, exists() {
            throw OsaurusIdentityError.masterAlreadyExists
        }

        guard keyData.count == 32 else {
            throw OsaurusIdentityError.signingFailed
        }

        let osaurusId = try deriveOsaurusId(from: keyData)

        // If we are replacing, drop any existing key first so SecItemAdd doesn't
        // collide on the (service, account) pair.
        if exists() {
            delete()
        }

        guard addGenericPassword(service: service, account: account, label: label, data: keyData) else {
            throw OsaurusIdentityError.keychainWriteFailed
        }

        MasterKeyArchive.remember(seed: keyData, source: source, force: true)
        setCachedExists(true)
        return osaurusId
    }

    static let label = "Osaurus Master Key"

    // MARK: - Dual-write (shared with `MasterMnemonicStore`)

    /// Write the same bytes into every group this build can reach, per
    /// `OsaurusKeychainGroup.writeAttemptGroups`: the default group first
    /// (what every shipped build reads — a Mac still on an older build has
    /// no entitlement for the shared group and must keep seeing the master),
    /// then a copy in the shared group when it resolves. Within a group the
    /// first successful attempt wins (iCloud sync, then device-only); every
    /// attempt is tried, because an unentitled process (xctest, the CLI, dev
    /// signing) gets `errSecMissingEntitlement` for the *synchronizable* add
    /// and must still fall through to the device-only login-keychain write —
    /// that fall-through is the pre-existing contract this path replaced.
    /// A shared-group attempt that fails the same way simply leaves that copy
    /// out. Succeeds when at least one group took the item.
    ///
    /// `delete()` queries carry no group, so a Reset removes every copy.
    static func addGenericPassword(service: String, account: String, label: String, data: Data) -> Bool {
        var wroteAny = false
        let groups = OsaurusKeychainGroup.writeAttemptGroups(
            sharedGroup: OsaurusKeychainGroup.shared,
            allowsSynced: InstanceKeychainScope.allowsSharedAndSyncedItems
        )
        for attempts in groups {
            for target in attempts {
                let status = addToKeychain(
                    service: service,
                    account: account,
                    label: label,
                    data: data,
                    synchronizable: target.synchronizable,
                    accessGroup: target.accessGroup
                )
                if status == errSecSuccess {
                    wroteAny = true
                    break
                }
            }
        }
        return wroteAny
    }

    // The Master Key is a synchronizable iCloud Keychain item.
    private static func addToKeychain(
        service: String,
        account: String,
        label: String,
        data: Data,
        synchronizable: Bool,
        accessGroup: String?
    ) -> OSStatus {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: InstanceKeychainScope.service(service),
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrLabel as String: label,
        ]
        if let accessGroup {
            // Access groups only exist in the data-protection keychain on
            // macOS; a synchronizable item lands there anyway, a device-only
            // one needs to be told. Reads with `kSecAttrSynchronizableAny`
            // implicitly search that keychain, so they find either.
            query[kSecAttrAccessGroup as String] = accessGroup
            query[kSecUseDataProtectionKeychain as String] = true
        }
        if synchronizable {
            query[kSecAttrSynchronizable as String] = true
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        } else {
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        return SecItemAdd(query as CFDictionary, nil)
    }

    // MARK: - Shared-group mirror

    /// Once per process, after a successful read (so no extra prompt is
    /// ever raised): make sure a synced master exists in BOTH the default
    /// group and the shared group. This only ever adds a copy. It never
    /// deletes — an iCloud delete propagates, and a Mac still on a build
    /// without the entitlement would watch its only visible master vanish,
    /// report "no identity", and mint a second one on "Create".
    private static let migrationLock = NSLock()
    private nonisolated(unsafe) static var migrationAttempted = false

    private static func migrateToSharedGroupIfNeeded(keyData: Data) {
        guard let group = OsaurusKeychainGroup.shared else { return }
        migrationLock.lock()
        let alreadyTried = migrationAttempted
        migrationAttempted = true
        migrationLock.unlock()
        guard !alreadyTried else { return }
        Self.mirrorGenericPassword(
            service: service,
            account: account,
            label: label,
            data: keyData,
            sharedGroup: group
        )
    }

    /// Shared with `MasterMnemonicStore`. Lists every item for the
    /// `(service, account)` the process can see, asks
    /// `OsaurusKeychainGroup.mirrorPlan` which copies are missing, and adds
    /// them as **synced** items (a device-only copy would not reach another
    /// device, which is the whole point). Each added copy is read back and
    /// removed again if it does not match; the pre-existing items are never
    /// touched. A device-only master (including one in the file-based login
    /// keychain, which has no access groups) is left exactly where it is.
    static func mirrorGenericPassword(
        service: String,
        account: String,
        label: String,
        data: Data,
        sharedGroup: String
    ) {
        guard InstanceKeychainScope.allowsSharedAndSyncedItems else { return }
        let listQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: InstanceKeychainScope.service(service),
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip,
        ]
        var listResult: AnyObject?
        let listStatus = SecItemCopyMatching(listQuery as CFDictionary, &listResult)
        guard listStatus == errSecSuccess, let rows = listResult as? [[String: Any]] else { return }
        let existing = rows.map {
            OsaurusKeychainGroup.ExistingItem(
                accessGroup: $0[kSecAttrAccessGroup as String] as? String,
                synchronizable: ($0[kSecAttrSynchronizable as String] as? Bool) ?? false
            )
        }
        let plan = OsaurusKeychainGroup.mirrorPlan(existing: existing, sharedGroup: sharedGroup)

        if plan.addShared {
            addVerifiedSyncedCopy(
                service: service,
                account: account,
                label: label,
                data: data,
                accessGroup: sharedGroup
            )
        }
        if plan.addDefault {
            addVerifiedSyncedCopy(service: service, account: account, label: label, data: data, accessGroup: nil)
        }
    }

    /// Add one synced copy in `accessGroup` (nil = default group) and read
    /// it back through a group-precise query; on mismatch delete only that
    /// copy. `errSecMissingEntitlement` (dev signing) is a silent no-op.
    private static func addVerifiedSyncedCopy(
        service: String,
        account: String,
        label: String,
        data: Data,
        accessGroup: String?
    ) {
        let status = addToKeychain(
            service: service,
            account: account,
            label: label,
            data: data,
            synchronizable: true,
            accessGroup: accessGroup
        )
        guard status == errSecSuccess else { return }
        // Only a grouped copy can be verified precisely; the default-group
        // query has no distinguishing attribute, and `SecItemAdd` success is
        // the whole contract there.
        guard let accessGroup else { return }
        let verify: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: InstanceKeychainScope.service(service),
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecReturnData as String: true,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip,
        ]
        var verifyResult: AnyObject?
        if SecItemCopyMatching(verify as CFDictionary, &verifyResult) == errSecSuccess,
            let copied = verifyResult as? Data, copied == data
        {
            return
        }
        var deleteCopy = verify
        deleteCopy.removeValue(forKey: kSecReturnData as String)
        deleteCopy.removeValue(forKey: kSecUseAuthenticationUI as String)
        SecItemDelete(deleteCopy as CFDictionary)
    }

    // MARK: - Existence Check

    /// Check if a Master Key exists in Keychain (no biometric prompt).
    public static func exists() -> Bool {
        // Keychain-disabled processes report "no identity" so identity-gated
        // paths (e.g. `AgentManager.assignAddress`) short-circuit before any
        // legacy login-Keychain read can raise a "wants to use your
        // confidential information" ACL prompt in a headless/differently-signed
        // process (the eval CLI).
        if KeychainQueryHelpers.disablesKeychainForProcess { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: InstanceKeychainScope.service(service),
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnData as String: false,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    // MARK: - Cached Existence (hot UI paths)

    // `exists()` issues a synchronous `SecItemCopyMatching`, which blocks on the
    // Security daemon's keychain mutex. Calling it on every model-picker
    // recompute (the managed-router gate in `RemoteProviderManager`) has hung
    // the UI for seconds. This memo serves those hot, eventually-consistent
    // callers without a per-call keychain hit: it is updated in-process on
    // install/delete, seeded once lazily, and refreshed off the main thread to
    // pick up out-of-process iCloud Keychain syncs.
    private static let existsCacheLock = NSLock()
    private nonisolated(unsafe) static var cachedExists: Bool?
    private nonisolated(unsafe) static var lastExistsRefresh: Date?
    private static let existsRefreshInterval: TimeInterval = 10.0

    /// Non-blocking, eventually-consistent variant of `exists()` for hot UI
    /// paths (e.g. the managed-router gate hit on every model-picker recompute).
    /// Once seeded it never issues a keychain query on the calling thread.
    /// Correctness-critical callers — identity creation/recovery guards and
    /// anything about to read or sign with the key — must keep using `exists()`.
    public static func existsCached() -> Bool {
        existsCacheLock.lock()
        let known = cachedExists
        existsCacheLock.unlock()

        if let known {
            refreshExistsInBackground()
            return known
        }
        // Cold: never probe on the calling thread. Launch paths seed the memo
        // deliberately (`warmExistsCacheInBackground` /
        // `seedExistsCacheOffMainActor`), so reaching here cold means a hot UI
        // path won the race — and a synchronous `SecItemCopyMatching` there
        // has hung the main thread when securityd stalls. Report "no identity"
        // until the seed lands; identity-gated chrome appears one refresh
        // tick later, and correctness-critical callers use `exists()`.
        refreshExistsInBackground()
        return false
    }

    private static func setCachedExists(_ value: Bool) {
        existsCacheLock.lock()
        cachedExists = value
        lastExistsRefresh = Date()
        existsCacheLock.unlock()
    }

    /// Seed `existsCached()` off the main thread (and off the Swift cooperative
    /// pool, which a synchronous keychain read would otherwise pin) so the first
    /// hot-path caller — e.g. the managed-router gate reached from the periodic
    /// badge recompute — never triggers a `SecItemCopyMatching` on a
    /// latency-sensitive thread. Call once at launch; idempotent.
    public static func warmExistsCacheInBackground() {
        DispatchQueue.global(qos: .utility).async {
            setCachedExists(exists())
        }
    }

    /// Awaitable variant of `warmExistsCacheInBackground` for launch paths
    /// that are about to enter a cold `existsCached()` caller on the main
    /// actor (e.g. `RemoteProviderManager.shared`'s init). Awaiting the seed
    /// guarantees that caller finds the memo populated instead of racing the
    /// fire-and-forget warm and paying the synchronous keychain probe on the
    /// main thread.
    public static func seedExistsCacheOffMainActor() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                setCachedExists(exists())
                continuation.resume()
            }
        }
    }

    private static func refreshExistsInBackground() {
        let now = Date()
        existsCacheLock.lock()
        let recent = lastExistsRefresh.map { now.timeIntervalSince($0) < existsRefreshInterval } ?? false
        if recent {
            existsCacheLock.unlock()
            return
        }
        // Stamp now (under the lock) so concurrent callers don't each spawn a probe.
        lastExistsRefresh = now
        existsCacheLock.unlock()

        Task.detached(priority: .utility) {
            setCachedExists(exists())
        }
    }

    // MARK: - Read

    /// Retrieve the Osaurus ID (triggers biometric auth).
    public static func getOsaurusId(context: LAContext) throws -> OsaurusID {
        var key = try getPrivateKey(context: context)
        defer { key.zeroOut() }
        return try deriveOsaurusId(from: key)
    }

    /// Retrieve the raw Master Key bytes from Keychain (triggers biometric auth).
    static func getPrivateKey(context: LAContext) throws -> Data {
        // No-op read under the keychain-disable gate (hermetic test/proof runs).
        // The Master Key item lives in the legacy file-based login Keychain,
        // where `kSecUseAuthenticationUISkip` / `LAContext.interactionNotAllowed`
        // do NOT suppress the trusted-app ACL prompt — so the only safe headless
        // behavior is to not read at all.
        if KeychainQueryHelpers.disablesKeychainForProcess {
            throw OsaurusIdentityError.keychainReadFailed
        }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: InstanceKeychainScope.service(service),
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnData as String: true,
            kSecUseAuthenticationContext as String: context,
        ]
        if context.interactionNotAllowed {
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUISkip
        }

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            throw OsaurusIdentityError.keychainReadFailed
        }
        migrateToSharedGroupIfNeeded(keyData: data)
        // The synced slot can be replaced by a newer identity from another
        // Mac at any time; keep a device-only copy of whatever we read.
        MasterKeyArchive.remember(seed: data, source: .keychain)
        return data
    }

    // MARK: - Sign

    /// Sign a payload with the Master Key (triggers biometric auth).
    public static func sign(payload: Data, context: LAContext) throws -> Data {
        var key = try getPrivateKey(context: context)
        defer { key.zeroOut() }
        return try signPayload(payload, privateKey: key)
    }

    // MARK: - Delete

    /// Remove the Master Key from Keychain (irreversible).
    @discardableResult
    public static func delete() -> Bool {
        // No-op delete under the keychain-disable gate, mirroring the read/write
        // no-ops above and the documented wrapper contract.
        if KeychainQueryHelpers.disablesKeychainForProcess {
            setCachedExists(false)
            return true
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: InstanceKeychainScope.service(service),
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        let status = SecItemDelete(query as CFDictionary)
        let gone = status == errSecSuccess || status == errSecItemNotFound
        if gone {
            setCachedExists(false)
        }
        return gone
    }

    // MARK: - Memory Safety

    private static func zeroBytes(_ bytes: inout [UInt8]) {
        for i in bytes.indices { bytes[i] = 0 }
    }
}
