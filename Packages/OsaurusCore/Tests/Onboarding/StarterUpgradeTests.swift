//
//  StarterUpgradeTests.swift
//  OsaurusCoreTests
//
//  Moving an unedited default workflow to its new bundled version: the
//  fingerprints kept in code match the earlier bundled files, an unedited
//  install upgrades and keeps its slot locality, and an edited one stays.
//

import Foundation
import Testing

@testable import OsaurusCore

private enum StarterV1 {
    /// Every earlier bundled file kept as a fixture, `<name>-v<version>`.
    static let earlier = [
        "default-workflow-morning-brief-v1", "default-workflow-meeting-prep-v1", "default-workflow-mail-triage-v1",
        "default-workflow-new-download-v1", "default-workflow-morning-brief-v2", "default-workflow-meeting-prep-v2",
        "default-workflow-mail-triage-v2", "default-workflow-new-download-v2", "default-workflow-end-of-day-v1",
        "default-workflow-research-brief-v2", "default-workflow-repo-digest-v1", "default-workflow-morning-brief-v3",
        "default-workflow-meeting-prep-v3", "default-workflow-mail-triage-v3", "default-workflow-new-download-v3",
        "default-workflow-end-of-day-v2", "default-workflow-research-brief-v3", "default-workflow-repo-digest-v2",
    ]

    static func template(_ name: String, version: Int = 1) throws -> Template {
        try fixture("\(name)-v\(version)")
    }

    static func fixture(_ file: String) throws -> Template {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("StarterV1Fixtures/\(file).json")
        return try Template.parse(String(contentsOf: url, encoding: .utf8))
    }
}

@Suite("Default workflow upgrade", .serialized)
@MainActor
struct StarterUpgradeTests {
    @Test
    func keptFingerprintsMatchTheEarlierBundledFiles() throws {
        for name in StarterV1.earlier {
            let template = try StarterV1.fixture(name)
            let def = try #require(template.workflow, "\(name)")
            let print = TeamSeeder.fingerprint(def)
            #expect(TeamSeeder.earlierBundledFingerprints[template.id]?.contains(print) == true, "\(name): \(print)")
        }
    }

    @Test
    func fingerprintIgnoresSlotLocality() throws {
        let template = try StarterV1.template("default-workflow-mail-triage")
        let opened = TeamSeeder.allowingCloudWriter(template)
        #expect(opened.workflow?.modelSlots.first?.locality == .cloudAllowed)
        #expect(TeamSeeder.fingerprint(try #require(opened.workflow)) == TeamSeeder.fingerprint(try #require(template.workflow)))
    }

    /// The earlier file installed under a fresh id, with the bundled
    /// version re-keyed to the same id.
    private func pair(_ name: String) throws -> (old: Template, new: Template) {
        let id = UUID().uuidString.lowercased()
        func rekeyed(_ template: Template) throws -> Template {
            let old = template.id.uuidString
            let text = try template.jsonString()
                .replacingOccurrences(of: old, with: id)
                .replacingOccurrences(of: old.lowercased(), with: id)
            return try Template.parse(text)
        }
        let old = try rekeyed(StarterV1.template(name))
        let new = try rekeyed(try #require(TeamSeeder.loadBundled(name)))
        return (old.sealed(), new)
    }

    @Test
    func uneditedInstallUpgrades_andKeepsItsLocality() throws {
        let store = InstalledWorkflowStore.shared
        let (old, new) = try pair("default-workflow-mail-triage")
        let installed = try store.install(TeamSeeder.allowingCloudWriter(old), bindings: InstallBindings())
        defer { store.delete(id: installed.id) }
        let earlier = [old.id: Set([TeamSeeder.fingerprint(try #require(old.workflow))])]

        let upgraded = TeamSeeder.upgradeUneditedDefaultWorkflows(store: store, bundled: [new], earlier: earlier)
        #expect(upgraded == [installed.id])
        let saved = try #require(store.workflow(id: installed.id))
        #expect(saved.templateVersion == new.version)
        #expect(!saved.definition.widgets.isEmpty)
        #expect(saved.definition.modelSlots.first?.locality == .cloudAllowed, "the cloud writer stays open")
        #expect(saved.name == installed.name)

        let again = TeamSeeder.upgradeUneditedDefaultWorkflows(store: store, bundled: [new], earlier: earlier)
        #expect(again.isEmpty, "an upgraded install is not upgraded twice")
    }

    @Test
    func editedInstallKeepsItsDefinition() throws {
        let store = InstalledWorkflowStore.shared
        let (old, new) = try pair("default-workflow-morning-brief")
        let earlier = [old.id: Set([TeamSeeder.fingerprint(try #require(old.workflow))])]
        var edited = old
        guard case .workflow(var def) = edited.payload else { throw CocoaError(.featureUnsupported) }
        def.nodes[def.nodes.count - 1].name = "Write my brief"
        edited.payload = .workflow(def)
        let installed = try store.install(edited.sealed(), bindings: InstallBindings())
        defer { store.delete(id: installed.id) }

        #expect(TeamSeeder.upgradeUneditedDefaultWorkflows(store: store, bundled: [new], earlier: earlier).isEmpty)
        let saved = try #require(store.workflow(id: installed.id))
        #expect(saved.templateVersion == old.version)
        #expect(saved.definition.widgets.isEmpty)
    }
}
