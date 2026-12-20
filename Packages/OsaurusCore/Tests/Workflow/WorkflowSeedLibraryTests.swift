//
//  WorkflowSeedLibraryTests.swift
//  OsaurusCoreTests
//
//  The debug seed library: every seeded workflow is a valid, offline definition, the
//  catalog covers what the library redesign is judged on, and the gate never seeds or
//  holds automations in the real `~/.osaurus`.
//

#if DEBUG

    import Foundation
    import Testing

    @testable import OsaurusCore

    @MainActor
    struct WorkflowSeedLibraryTests {

        @Test("every seeded workflow decodes and validates with no issues")
        func catalogValidates() throws {
            for entry in WorkflowSeedLibrary.catalog {
                let definition = try entry.definition()
                let issues = WorkflowValidator.validate(definition, allowPlaceholders: false)
                #expect(issues.isEmpty, "\(entry.name): \(issues.map(\.message))")
            }
        }

        @Test("seeded steps only wait or ask, except the request that needs setup")
        func stepsStayOffline() throws {
            for entry in WorkflowSeedLibrary.catalog {
                for node in try entry.definition().nodes {
                    switch node.kind {
                    case .wait, .dialog: continue
                    case .http: #expect(entry.setupSecret != nil, "\(entry.name) makes a request without a blocker")
                    default: Issue.record("\(entry.name) seeds a \(node.kind) step")
                    }
                }
            }
        }

        @Test("a workflow that needs setup declares the missing key as a requirement")
        func setupSecretIsARequirement() throws {
            let blocked = WorkflowSeedLibrary.catalog.filter { $0.setupSecret != nil }
            #expect(!blocked.isEmpty)
            for entry in blocked {
                let template = Template(name: entry.name, payload: .workflow(try entry.definition()))
                #expect(template.requirements.secrets.map(\.key).contains(entry.setupSecret?.key ?? ""))
            }
        }

        @Test("the catalog covers the library's states")
        func coverage() {
            let catalog = WorkflowSeedLibrary.catalog
            #expect(catalog.count + TeamSeeder.bundledDefaultWorkflows().count >= 40)
            #expect(Set(catalog.map(\.name)).count == catalog.count)
            let starters = Set(TeamSeeder.bundledDefaultWorkflows().map(\.name))
            #expect(catalog.filter { starters.contains($0.name) }.isEmpty, "install would rename these to \"… 2\"")
            #expect(catalog.contains { $0.pinned })
            #expect(catalog.contains { $0.agentsCanStart })
            #expect(catalog.contains { $0.storeListing != nil })
            #expect(catalog.contains { $0.hasUpdate })
            #expect(catalog.contains { $0.askStep != nil })
            #expect(catalog.contains { !$0.inputs.isEmpty })
            #expect(catalog.contains { if case .schedule = $0.trigger { true } else { false } })
            #expect(catalog.contains { if case .folder = $0.trigger { true } else { false } })
            #expect(catalog.contains { if case .never = $0.pattern { true } else { false } })
            #expect(catalog.contains { if case .blocked = $0.health { true } else { false } })
            #expect(catalog.contains { if case .failingRecently = $0.health { true } else { false } })
            #expect(catalog.contains { if case .flaky = $0.health { true } else { false } })
        }

        @Test("collections and from-a-file name seeded workflows, each filed once")
        func decorationNamesSeededWorkflows() {
            let seeded = Set(WorkflowSeedLibrary.catalog.map(\.name))
            let filed = WorkflowSeedLibrary.collectionPlan.flatMap(\.members)
            #expect(filed.allSatisfy(seeded.contains), "\(filed.filter { !seeded.contains($0) })")
            #expect(Set(filed).count == filed.count, "a workflow is in at most one collection")
            #expect(WorkflowSeedLibrary.collectionPlan.contains { $0.members.isEmpty }, "an empty collection to judge")
            #expect(WorkflowSeedLibrary.fromFile.allSatisfy(seeded.contains))
            let failing = WorkflowSeedLibrary.catalog.filter { entry in
                guard entry.trigger != nil else { return false }
                if case .failingRecently = entry.health { return true }
                return false
            }
            #expect(!failing.isEmpty, "an automation that failed, for Needs Attention")
        }

        @Test("random history is the same on every seed")
        func deterministic() {
            var a = SeedRandom(seed: 7)
            var b = SeedRandom(seed: 7)
            #expect((0 ..< 20).map { _ in a.int(0 ..< 1000) } == (0 ..< 20).map { _ in b.int(0 ..< 1000) })
        }

        @Test("the test root is never the real ~/.osaurus")
        func gateRefusesRealRoot() {
            let real = OsaurusPaths.defaultInstanceRoot().standardizedFileURL.resolvingSymlinksInPath().path
            if let root = WorkflowSeedLibrary.testRoot {
                #expect(root.path != real)
                #expect(!root.path.hasPrefix(real + "/"))
            }
        }
    }

#endif
