// Copyright © 2026 osaurus.

import Foundation
import OsaurusRepository
import Testing

@testable import OsaurusCore

/// `InstanceRegistry.overrideDirectory` is process-global, so these tests must
/// not interleave. Every document uses a throwaway bundle id, never the test
/// runner's own, so a parallel suite resolving the active Instance still gets
/// Default.
@Suite("Instances registry and launch preparation", .serialized)
struct InstanceRegistryTests {
    private let instanceA = InstanceRegistry.newInstanceId()
    private let instanceB = InstanceRegistry.newInstanceId()

    // MARK: - Document

    @Test("Decoding tolerates a registry with missing fields")
    func decodesSparseDocument() throws {
        let json = #"{"spaces":[{"id":"\#(instanceA)","name":"Test","createdAt":"2026-11-05T00:00:00Z"}]}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let doc = try decoder.decode(OsaurusInstanceRegistryDocument.self, from: Data(json.utf8))
        #expect(doc.version == 1)
        #expect(doc.instances.map(\.id) == [instanceA])
        #expect(doc.active.isEmpty && doc.pending.isEmpty && doc.swapInProgress.isEmpty)
    }

    @Test("The registry keeps the key names it was first written with")
    func encodesStoredKeyNames() throws {
        var doc = OsaurusInstanceRegistryDocument()
        doc.instances = [OsaurusInstance(id: instanceA, name: "Test")]
        doc.pending["bundle"] = [OsaurusInstancePendingOperation(kind: .delete, instanceId: instanceA)]
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(doc)) as? [String: Any]
        #expect(object?["spaces"] != nil && object?["instances"] == nil)
        let pending = (object?["pending"] as? [String: [[String: Any]]])?["bundle"]?.first
        #expect(pending?["spaceId"] as? String == instanceA && pending?["instanceId"] == nil)
    }

    @Test("A Mac with ~/.osaurus-spaces keeps it; others use ~/.osaurus-instances")
    func directoryKeepsLegacyFolder() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(InstanceRegistry.directory(home: home).lastPathComponent == ".osaurus-instances")
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".osaurus-spaces"),
            withIntermediateDirectories: true
        )
        #expect(InstanceRegistry.directory(home: home).lastPathComponent == ".osaurus-spaces")
    }

    @Test("Children read the new environment key, then the one older builds set")
    func inheritedIdReadsBothKeys() {
        let new = InstanceRegistry.activeInstanceEnvironmentKey
        let legacy = InstanceRegistry.legacyActiveInstanceEnvironmentKey
        #expect(InstanceRegistry.inheritedInstanceId(in: [:]) == nil)
        #expect(InstanceRegistry.inheritedInstanceId(in: [legacy: instanceB]) == instanceB)
        #expect(InstanceRegistry.inheritedInstanceId(in: [new: instanceA, legacy: instanceB]) == instanceA)
    }

    @Test("An active id that names no Instance falls back to Default")
    func unknownActiveFallsBack() {
        var doc = OsaurusInstanceRegistryDocument(instances: [OsaurusInstance(id: instanceA, name: "A")])
        doc.active["b1"] = instanceB
        doc.active["b2"] = instanceA
        #expect(doc.activeInstanceId(bundleId: "b1") == InstanceRegistry.defaultInstanceId)
        #expect(doc.activeInstanceId(bundleId: "b2") == instanceA)
        #expect(doc.activeInstanceId(bundleId: "never-set") == InstanceRegistry.defaultInstanceId)
    }

    @Test("Resolution: inherited id, then this bundle's entry, then Default")
    func resolutionOrder() {
        var doc = OsaurusInstanceRegistryDocument(instances: [OsaurusInstance(id: instanceA, name: "A")])
        doc.active["app"] = instanceA
        #expect(InstanceRegistry.resolveActiveInstanceId(inheritedInstanceId: nil, document: doc, bundleId: "app") == instanceA)
        #expect(
            InstanceRegistry.resolveActiveInstanceId(inheritedInstanceId: instanceB, document: doc, bundleId: "app") == instanceB)
        #expect(
            InstanceRegistry.resolveActiveInstanceId(inheritedInstanceId: "default", document: doc, bundleId: "app")
                == InstanceRegistry.defaultInstanceId)
        #expect(
            InstanceRegistry.resolveActiveInstanceId(inheritedInstanceId: "../etc", document: doc, bundleId: "app") == instanceA)
        #expect(
            InstanceRegistry.resolveActiveInstanceId(inheritedInstanceId: nil, document: nil, bundleId: "app")
                == InstanceRegistry.defaultInstanceId)
    }

    @Test("Only lowercase UUID ids map to a data root")
    func dataRootValidation() {
        #expect(InstanceRegistry.dataRoot(for: InstanceRegistry.defaultInstanceId) == nil)
        #expect(InstanceRegistry.dataRoot(for: "../../tmp") == nil)
        #expect(InstanceRegistry.dataRoot(for: instanceA.uppercased()) == nil)
        let root = InstanceRegistry.dataRoot(for: instanceA)
        #expect(root?.lastPathComponent == "data")
        #expect(root?.deletingLastPathComponent().lastPathComponent == instanceA)
    }

    @Test("The app root is the active Instance root unless a test root is set")
    func testRootWinsOverInstances() {
        // This suite runs under OSAURUS_TEST_ROOT or an XCTest marker, so
        // Instances must stay out of the way for every other suite.
        #expect(!InstanceRegistry.isEnabled || InstanceRegistry.overrideDirectory != nil)
        #expect(InstanceRegistry.activeInstanceId() == InstanceRegistry.defaultInstanceId)
    }

    // MARK: - Edits

    @Test("Names are trimmed, required, and unique (including Default)")
    func nameValidation() throws {
        var doc = OsaurusInstanceRegistryDocument()
        let id = try doc.createInstance(named: "  Onboarding  ", bundleId: "app")
        #expect(doc.instance(id: id)?.name == "Onboarding")
        #expect(doc.active["app"] == id)
        #expect(throws: InstanceEditError.emptyName) { try doc.createInstance(named: "   ", bundleId: "app") }
        #expect(throws: InstanceEditError.duplicateName) { try doc.createInstance(named: "onboarding", bundleId: "app") }
        #expect(throws: InstanceEditError.duplicateName) {
            try doc.createInstance(named: InstanceActions.defaultInstanceName, bundleId: "app")
        }
        try doc.renameInstance(id, to: "Onboarding")
        #expect(throws: InstanceEditError.defaultInstance) { try doc.renameInstance(InstanceRegistry.defaultInstanceId, to: "x") }
    }

    @Test("Deleting the current Instance defers to the next launch; others go now")
    func deleteModes() throws {
        var doc = OsaurusInstanceRegistryDocument(instances: [
            OsaurusInstance(id: instanceA, name: "A"), OsaurusInstance(id: instanceB, name: "B"),
        ])
        doc.active["app"] = instanceA
        #expect(try doc.requestDelete(of: instanceB, bundleId: "app", currentInstanceId: instanceA) == .immediate)
        #expect(doc.pending["app"] == nil)

        #expect(try doc.requestDelete(of: instanceA, bundleId: "app", currentInstanceId: instanceA) == .afterRelaunch)
        #expect(doc.active["app"] == InstanceRegistry.defaultInstanceId)
        #expect(doc.pending["app"] == [OsaurusInstancePendingOperation(kind: .delete, instanceId: instanceA)])

        #expect(throws: InstanceEditError.defaultInstance) {
            try doc.requestDelete(of: InstanceRegistry.defaultInstanceId, bundleId: "app", currentInstanceId: instanceA)
        }
    }

    @Test("An Instance open in another bundle can't be reset or deleted")
    func inUseElsewhere() {
        var doc = OsaurusInstanceRegistryDocument(instances: [OsaurusInstance(id: instanceA, name: "A")])
        doc.active["beta"] = instanceA
        #expect(throws: InstanceEditError.inUseElsewhere(bundleIds: ["beta"])) {
            try doc.requestReset(of: instanceA, bundleId: "app")
        }
        #expect(throws: InstanceEditError.inUseElsewhere(bundleIds: ["beta"])) {
            _ = try doc.requestDelete(of: instanceA, bundleId: "app", currentInstanceId: InstanceRegistry.defaultInstanceId)
        }
    }

    // MARK: - Launch preparation

    private struct Fixture {
        let directory: URL
        let bundleId: String
        let defaults: UserDefaults

        init() {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("osaurus-instances-\(UUID().uuidString)", isDirectory: true)
            bundleId = "ai.osaurus.tests.instances.\(UUID().uuidString.lowercased())"
            defaults = UserDefaults(suiteName: bundleId)!
            InstanceRegistry.overrideDirectory = directory
        }

        var live: [String: Any] { defaults.persistentDomain(forName: bundleId) ?? [:] }

        func setLive(_ domain: [String: Any]) {
            defaults.setPersistentDomain(domain, forName: bundleId)
        }

        func parked(_ instanceId: String) -> [String: Any]? {
            let url = InstanceRegistry.preferencesFile(instanceId: instanceId, bundleId: bundleId)
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: bundleId)
            try? FileManager.default.removeItem(at: directory)
            InstanceRegistry.overrideDirectory = nil
            InstanceRegistry._resetCacheForTesting()
        }
    }

    @Test("Switching parks the live preferences and back restores them exactly")
    func swapRoundTrip() throws {
        let fx = Fixture()
        defer { fx.cleanUp() }
        fx.setLive(["hasCompletedOnboarding": true, "SUEnableAutomaticChecks": true, "AppleLanguages": ["de"]])

        var doc = OsaurusInstanceRegistryDocument(instances: [OsaurusInstance(id: instanceA, name: "A")])
        doc.active[fx.bundleId] = instanceA
        #expect(InstanceLauncher.prepare(&doc, bundleId: fx.bundleId, defaults: fx.defaults) == instanceA)

        // The new Instance starts fresh except for carried-over keys.
        #expect(fx.live["hasCompletedOnboarding"] == nil)
        #expect(fx.live["SUEnableAutomaticChecks"] as? Bool == true)
        #expect(fx.live["AppleLanguages"] as? [String] == ["de"])
        #expect(fx.parked(InstanceRegistry.defaultInstanceId)?["hasCompletedOnboarding"] as? Bool == true)
        #expect(doc.defaultsOwner[fx.bundleId] == instanceA)
        #expect(doc.swapInProgress[fx.bundleId] == nil)

        var live = fx.live
        live["hasCompletedOnboarding"] = true
        live["onboardingVersion"] = 3
        fx.setLive(live)

        doc.active[fx.bundleId] = InstanceRegistry.defaultInstanceId
        #expect(InstanceLauncher.prepare(&doc, bundleId: fx.bundleId, defaults: fx.defaults) == "default")
        #expect(fx.live["hasCompletedOnboarding"] as? Bool == true)
        #expect(fx.live["onboardingVersion"] == nil)
        #expect(fx.parked(instanceA)?["onboardingVersion"] as? Int == 3)

        // The registry on disk matches what the launcher returned.
        let saved = try #require(try InstanceRegistry.load())
        #expect(saved.defaultsOwner[fx.bundleId] == InstanceRegistry.defaultInstanceId)
    }

    @Test("A crash mid-swap finishes loading the target without re-parking")
    func crashRecovery() throws {
        let fx = Fixture()
        defer { fx.cleanUp() }
        var doc = OsaurusInstanceRegistryDocument(instances: [OsaurusInstance(id: instanceA, name: "A")])
        doc.active[fx.bundleId] = instanceA
        doc.defaultsOwner[fx.bundleId] = InstanceRegistry.defaultInstanceId
        doc.swapInProgress[fx.bundleId] = OsaurusInstanceSwap(from: InstanceRegistry.defaultInstanceId, to: instanceA)

        let defaultURL = InstanceRegistry.preferencesFile(instanceId: "default", bundleId: fx.bundleId)
        try FileManager.default.createDirectory(
            at: defaultURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["personal": true], format: .binary, options: 0)
            .write(to: defaultURL)
        // Whatever is live now may already be partly the target's.
        fx.setLive(["half-swapped": true])

        #expect(InstanceLauncher.prepare(&doc, bundleId: fx.bundleId, defaults: fx.defaults) == instanceA)
        #expect(fx.parked(InstanceRegistry.defaultInstanceId)?["personal"] as? Bool == true)
        #expect(fx.parked(InstanceRegistry.defaultInstanceId)?["half-swapped"] == nil)
        #expect(doc.defaultsOwner[fx.bundleId] == instanceA)
        #expect(doc.swapInProgress[fx.bundleId] == nil)
    }

    @Test("Pending reset wipes the Instance's data and preferences but keeps it")
    func pendingReset() throws {
        let fx = Fixture()
        defer { fx.cleanUp() }
        let data = try #require(InstanceRegistry.dataRoot(for: instanceA))
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data("chat".utf8).write(to: data.appendingPathComponent("chat.db"))
        fx.setLive(["hasCompletedOnboarding": true, "SUFeedURL": "x"])

        var doc = OsaurusInstanceRegistryDocument(instances: [OsaurusInstance(id: instanceA, name: "A")])
        doc.active[fx.bundleId] = instanceA
        doc.defaultsOwner[fx.bundleId] = instanceA
        try doc.requestReset(of: instanceA, bundleId: fx.bundleId)

        #expect(InstanceLauncher.prepare(&doc, bundleId: fx.bundleId, defaults: fx.defaults) == instanceA)
        #expect(!FileManager.default.fileExists(atPath: data.path))
        #expect(fx.live["hasCompletedOnboarding"] == nil)
        #expect(fx.live["SUFeedURL"] as? String == "x")
        #expect(doc.instance(id: instanceA) != nil)
        #expect(doc.pending[fx.bundleId] == nil)
    }

    @Test("Pending delete of the current Instance restores Default without parking")
    func pendingDeleteOfCurrent() throws {
        let fx = Fixture()
        defer { fx.cleanUp() }
        let defaultURL = InstanceRegistry.preferencesFile(instanceId: "default", bundleId: fx.bundleId)
        try FileManager.default.createDirectory(
            at: defaultURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["personal": true], format: .binary, options: 0)
            .write(to: defaultURL)
        let folder = InstanceRegistry.instanceDirectory(for: instanceA)
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("data"), withIntermediateDirectories: true)
        fx.setLive(["test-instance-only": true])

        var doc = OsaurusInstanceRegistryDocument(instances: [OsaurusInstance(id: instanceA, name: "A")])
        doc.active[fx.bundleId] = instanceA
        doc.defaultsOwner[fx.bundleId] = instanceA
        _ = try doc.requestDelete(of: instanceA, bundleId: fx.bundleId, currentInstanceId: instanceA)

        #expect(InstanceLauncher.prepare(&doc, bundleId: fx.bundleId, defaults: fx.defaults) == "default")
        #expect(doc.instances.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(fx.live["personal"] as? Bool == true)
        #expect(fx.live["test-instance-only"] == nil)
        #expect(fx.parked(InstanceRegistry.defaultInstanceId)?["test-instance-only"] == nil)
    }

    @Test("A launch with nothing to do leaves preferences untouched")
    func noOpLaunch() {
        let fx = Fixture()
        defer { fx.cleanUp() }
        fx.setLive(["keep": 1])
        var doc = OsaurusInstanceRegistryDocument()
        #expect(InstanceLauncher.prepare(&doc, bundleId: fx.bundleId, defaults: fx.defaults) == "default")
        #expect(fx.live["keep"] as? Int == 1)
        #expect(!FileManager.default.fileExists(atPath: InstanceRegistry.registryFile().path))
    }
}
