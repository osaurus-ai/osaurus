//
//  EvalCatalogManifestTests.swift
//  OsaurusEvalsKitTests
//
//  Pins the eval-catalog inventory against Config/catalog-manifest.json.
//
//  The per-suite decode smokes only assert FLOOR counts (>=) so that
//  adding cases never breaks them — the flip side is that a deleted,
//  renamed, or re-homed case could vanish silently. This test closes
//  that hole: it regenerates the suite → sorted-case-ids map from
//  Suites/**/*.json and requires an exact match with the committed
//  manifest, so every catalog mutation is a deliberate, reviewable
//  diff. On mismatch it writes the freshly computed manifest to a temp
//  file so the fix is a copy, not hand-editing 470+ ids.
//

import Foundation
import Testing

@testable import OsaurusEvalsKit

@Suite
struct EvalCatalogManifestTests {

    /// Package root resolved from this source file's location —
    /// stable under both `swift test --package-path …` (any cwd)
    /// and Xcode test runs.
    private static var packageRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // OsaurusEvalsKitTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // OsaurusEvals
    }

    private static var suitesRoot: URL {
        packageRoot.appendingPathComponent("Suites")
    }

    private static var manifestURL: URL {
        packageRoot.appendingPathComponent("Config/catalog-manifest.json")
    }

    /// Decode every suite directory and build the live suite → sorted
    /// ids map, collecting decode failures and duplicate ids along the
    /// way (both must be empty for the catalog to be healthy).
    private static func computeLiveManifest() throws -> (
        manifest: [String: [String]],
        decodeFailures: [String],
        duplicateIds: [String]
    ) {
        let fm = FileManager.default
        let suiteDirs = try fm.contentsOfDirectory(
            at: suitesRoot,
            includingPropertiesForKeys: [.isDirectoryKey]
        )
        .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var manifest: [String: [String]] = [:]
        var decodeFailures: [String] = []
        var idToSuite: [String: String] = [:]
        var duplicates: [String] = []

        for dir in suiteDirs {
            let suiteName = dir.lastPathComponent
            let suite = try EvalSuite.load(from: dir)
            for failure in suite.decodeFailures {
                decodeFailures.append("\(suiteName)/\(failure.filename): \(failure.error)")
            }
            for testCase in suite.cases {
                if let existing = idToSuite[testCase.id] {
                    duplicates.append("\(testCase.id) (in \(existing) and \(suiteName))")
                }
                idToSuite[testCase.id] = suiteName
            }
            manifest[suiteName] = suite.cases.map(\.id).sorted()
        }
        return (manifest, decodeFailures, duplicates)
    }

    @Test func catalogHasNoDecodeFailuresOrDuplicateIds() throws {
        let live = try Self.computeLiveManifest()
        #expect(
            live.decodeFailures.isEmpty,
            "case files failed to decode:\n\(live.decodeFailures.joined(separator: "\n"))"
        )
        #expect(
            live.duplicateIds.isEmpty,
            "duplicate case ids across the catalog:\n\(live.duplicateIds.joined(separator: "\n"))"
        )
    }

    /// `make evals-coding` filters each coding-set suite by substring, so
    /// every entry has to name cases in those suites and nothing else.
    @Test func codingSetNamesOnlyRealCasesInItsSuites() throws {
        let live = try Self.computeLiveManifest()
        let data = try Data(contentsOf: packageRootURL("Config/coding-set.json"))
        let set = try JSONDecoder().decode(CodingSetFile.self, from: data)
        let ids = set.suites.flatMap { live.manifest[$0] ?? [] }
        #expect(set.suites.allSatisfy { live.manifest[$0] != nil }, "coding set names a missing suite")
        for entry in set.cases {
            let matched = ids.filter { EvalCodingSet.contains(caseID: $0, entries: [entry]) }
            let filtered = ids.filter { $0.contains(entry) }
            #expect(!matched.isEmpty, "coding set entry \(entry) names no case")
            #expect(matched.count == filtered.count, "coding set entry \(entry) also filters in \(filtered)")
        }
    }

    private struct CodingSetFile: Decodable {
        let suites: [String]
        let cases: [String]
    }

    private func packageRootURL(_ relative: String) -> URL {
        Self.packageRoot.appendingPathComponent(relative)
    }

    @Test func catalogMatchesCommittedManifest() throws {
        let live = try Self.computeLiveManifest()

        let data = try Data(contentsOf: Self.manifestURL)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let committed =
            (root?["suites"] as? [String: [String]])?
            .mapValues { $0.sorted() } ?? [:]

        guard live.manifest != committed else { return }

        // Build a readable drift summary before failing, and write the
        // regenerated manifest so the fix is a file copy.
        var drift: [String] = []
        let allSuites = Set(live.manifest.keys).union(committed.keys).sorted()
        for suiteName in allSuites {
            let liveIds = Set(live.manifest[suiteName] ?? [])
            let committedIds = Set(committed[suiteName] ?? [])
            for added in liveIds.subtracting(committedIds).sorted() {
                drift.append("+ \(suiteName): \(added)")
            }
            for removed in committedIds.subtracting(liveIds).sorted() {
                drift.append("- \(suiteName): \(removed)")
            }
        }

        let regenerated: [String: Any] = [
            "_comment": (root?["_comment"] as? String) ?? "",
            "suites": live.manifest.mapValues { $0 },
        ]
        let regeneratedData = try JSONSerialization.data(
            withJSONObject: regenerated,
            options: [.prettyPrinted, .sortedKeys]
        )
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-manifest.regenerated.json")
        try? regeneratedData.write(to: outURL)

        Issue.record(
            Comment(
                rawValue: """
                    eval catalog drifted from Config/catalog-manifest.json \
                    (+ = on disk but not in manifest, - = in manifest but missing on disk):
                    \(drift.joined(separator: "\n"))

                    If the change is intentional, copy the regenerated manifest over the committed one:
                      cp \(outURL.path) \(Self.manifestURL.path)
                    (then restore/adjust the top-level _comment if needed)
                    """
            )
        )
    }

    @Test func sandboxFrontierPositiveContractsUsePublicWorkspaceVocabulary() throws {
        let privateAdapters: Set<String> = [
            "sandbox_read_file", "sandbox_search_files", "sandbox_write_file", "sandbox_exec",
        ]
        let root = Self.suitesRoot.appendingPathComponent("SandboxFrontier")
        let files = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }

        var violations: [String] = []
        for file in files {
            let data = try Data(contentsOf: file)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            for key in ["query", "notes"] {
                guard let text = object[key] as? String else { continue }
                for name in privateAdapters where text.contains(name) {
                    violations.append("\(file.lastPathComponent) \(key) names \(name)")
                }
            }
            guard let expect = object["expect"] as? [String: Any],
                let loop = expect["agentLoop"] as? [String: Any]
            else { continue }
            for key in ["mustCallTools", "mustCallToolsInOrder"] {
                let names = Set(loop[key] as? [String] ?? [])
                for name in names.intersection(privateAdapters) {
                    violations.append("\(file.lastPathComponent) \(key) requires \(name)")
                }
            }
            for audit in loop["toolUsageAudit"] as? [[String: Any]] ?? [] {
                guard let name = audit["tool"] as? String, privateAdapters.contains(name) else {
                    continue
                }
                violations.append("\(file.lastPathComponent) toolUsageAudit requires \(name)")
            }
        }

        #expect(
            violations.isEmpty,
            "SandboxFrontier positive contracts expose private adapters:\n\(violations.sorted().joined(separator: "\n"))"
        )
    }
}
