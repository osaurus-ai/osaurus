//
//  InstanceKeychainScope.swift
//  osaurus
//
//  Gives every non-Default Instance its own Keychain entries. Default keeps the
//  bare service names it has always used, so existing installs see no change.
//  Other Instances keep the `.space.<id>` suffix they were first stored with.
//

import Foundation
import OsaurusRepository
import Security

enum InstanceKeychainScope {
    /// The service name every Security-framework query must use for `base`
    /// in the active Instance.
    static func service(_ base: String) -> String {
        service(base, instanceId: InstanceRegistry.activeInstanceId())
    }

    static func service(_ base: String, instanceId: String) -> String {
        instanceId == InstanceRegistry.defaultInstanceId ? base : "\(base).space.\(instanceId)"
    }

    /// Only Default may write synchronizable or shared-group items: a test
    /// Instance's identity must never reach iCloud Keychain or other devices.
    static var allowsSharedAndSyncedItems: Bool {
        InstanceRegistry.isDefaultActive
    }

    static let wipedServices: [String] =
        OsaurusKeychainServices.all + [RegistryReviewWatchTokens.keychainService]

    /// Delete every Osaurus Keychain item belonging to a non-Default Instance.
    /// Never touches Default's bare service names.
    static func wipe(instanceId: String) {
        guard instanceId != InstanceRegistry.defaultInstanceId, InstanceRegistry.isValidInstanceId(instanceId) else { return }
        guard !KeychainQueryHelpers.disablesKeychainForProcess else { return }
        for base in wipedServices {
            let scoped = service(base, instanceId: instanceId)
            for useDataProtection in [false, true] {
                var query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: scoped,
                    kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
                ]
                if useDataProtection {
                    query[kSecUseDataProtectionKeychain as String] = true
                }
                let status = deleteAllItems(matching: query)
                if status != errSecSuccess && status != errSecItemNotFound {
                    print("[Instances] Failed to wipe Keychain service \(scoped): \(status)")
                }
            }
        }
    }

    /// `SecItemDelete` removes only the first match from the file-based
    /// Keychain, so repeat until nothing matches. Returns `errSecSuccess`
    /// when at least one item was deleted and the last call ran out of
    /// matches, otherwise the failing status.
    @discardableResult
    static func deleteAllItems(matching query: [String: Any], limit: Int = 1024) -> OSStatus {
        var deletedAny = false
        for _ in 0..<limit {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess else {
                return status == errSecItemNotFound && deletedAny ? errSecSuccess : status
            }
            deletedAny = true
        }
        return errSecSuccess
    }
}
