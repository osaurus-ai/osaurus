// Copyright © 2026 osaurus.

import Foundation
import OsaurusRepository
import Testing

@testable import OsaurusCore

@Suite("Per-Instance Keychain entries")
struct InstanceKeychainScopeTests {
    @Test("Default keeps bare service names; other Instances get a suffix")
    func serviceNames() {
        let id = InstanceRegistry.newInstanceId()
        #expect(InstanceKeychainScope.service("com.osaurus.account", instanceId: InstanceRegistry.defaultInstanceId)
            == "com.osaurus.account")
        #expect(InstanceKeychainScope.service("com.osaurus.account", instanceId: id) == "com.osaurus.account.space.\(id)")
    }

    @Test("Test processes always run in Default, so wrapper names are unchanged")
    func testProcessUsesDefault() {
        #expect(InstanceKeychainScope.service(OsaurusKeychainServices.storage) == OsaurusKeychainServices.storage)
        #expect(InstanceKeychainScope.allowsSharedAndSyncedItems)
    }

    @Test("Outside Default, identity writes are one device-only attempt")
    func deviceOnlyOutsideDefault() {
        let deviceOnly = OsaurusKeychainGroup.writeAttemptGroups(sharedGroup: "TEAM.ai.osaurus.identity", allowsSynced: false)
        #expect(deviceOnly == [[OsaurusKeychainGroup.WriteTarget(accessGroup: nil, synchronizable: false)]])

        let normal = OsaurusKeychainGroup.writeAttemptGroups(sharedGroup: "TEAM.ai.osaurus.identity")
        #expect(normal.count == 2)
        #expect(normal[0].first == OsaurusKeychainGroup.WriteTarget(accessGroup: nil, synchronizable: true))
    }

    @Test("Only update and language preferences carry into a new Instance")
    func carriedOverKeys() {
        #expect(InstanceLauncher.isCarriedOverKey("SUEnableAutomaticChecks"))
        #expect(InstanceLauncher.isCarriedOverKey("AppleLanguages"))
        #expect(!InstanceLauncher.isCarriedOverKey("hasCompletedOnboarding"))
        #expect(!InstanceLauncher.isCarriedOverKey("com.osaurus.device.deviceId"))
    }

    /// Every Security-framework query names its service through
    /// `InstanceKeychainScope`, or a new store would silently share entries
    /// across Instances.
    @Test("Every kSecAttrService query goes through InstanceKeychainScope")
    func everyServiceQueryIsScoped() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // Instances/
            .deletingLastPathComponent()  // Tests/
            .deletingLastPathComponent()  // OsaurusCore/
        let enumerator = try #require(FileManager.default.enumerator(at: packageRoot, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        var scopedQueries = 0
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = url.path.replacingOccurrences(of: packageRoot.path + "/", with: "")
            if relative.hasPrefix("Tests/") || relative.hasPrefix(".build/") { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated()
            where line.contains("kSecAttrService as String:") || line.contains("KeychainKeyStore(") {
                let isWipeOfScopedName = relative == "Services/Instances/InstanceKeychainScope.swift"
                if line.contains("InstanceKeychainScope.service(") || isWipeOfScopedName {
                    scopedQueries += 1
                } else {
                    offenders.append("\(relative):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "Unscoped Keychain service queries: \(offenders)")
        #expect(scopedQueries > 10)
    }

    /// Reset and delete wipe an Instance's Keychain entries by service name, so a
    /// store whose service is missing from the list would outlive its Instance.
    @Test("Every Keychain service constant is wiped with its Instance")
    func everyServiceConstantIsWiped() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let pattern = try NSRegularExpression(
            pattern: #"static let (?:keychainService|service)(?:: String)? = "([^"]+)""#
        )
        let enumerator = try #require(FileManager.default.enumerator(at: packageRoot, includingPropertiesForKeys: nil))
        var missing: [String] = []
        var found = 0
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = url.path.replacingOccurrences(of: packageRoot.path + "/", with: "")
            if relative.hasPrefix("Tests/") || relative.hasPrefix(".build/") { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            let range = NSRange(text.startIndex..., in: text)
            for match in pattern.matches(in: text, range: range) {
                guard let valueRange = Range(match.range(at: 1), in: text) else { continue }
                let service = String(text[valueRange])
                found += 1
                if !InstanceKeychainScope.wipedServices.contains(service) {
                    missing.append("\(relative): \(service)")
                }
            }
        }
        #expect(missing.isEmpty, "Keychain services not wiped with their Instance: \(missing)")
        #expect(found > 5)
    }
}
