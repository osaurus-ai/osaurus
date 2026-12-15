//
//  WorkspaceDirectoryFixtureTests.swift
//  OsaurusEvalsKitTests
//
//  `fixtures.workspaceDirectory` seeds a whole committed project tree into
//  the agent_loop workspace (repo-scale coding cases). Covers decoding, the
//  copy (nested paths, executable bit, skipped build caches), and a decode
//  smoke over every committed `Suites/Coding` case so a missing fixture
//  directory fails CI instead of erroring at run time.
//

import Foundation
import Testing

@testable import OsaurusEvalsKit

@MainActor
struct WorkspaceDirectoryFixtureTests {

    @Test func decodesWorkspaceDirectory() throws {
        let json = """
            {
              "id": "coding.example",
              "domain": "agent_loop",
              "query": "fix it",
              "fixtures": { "workspaceDirectory": "Coding/example" },
              "expect": { "agentLoop": {} }
            }
            """
        let testCase = try JSONDecoder().decode(EvalCase.self, from: Data(json.utf8))
        #expect(testCase.fixtures.workspaceDirectory == "Coding/example")
        #expect(testCase.fixtures.workspaceFiles == nil)
    }

    @Test func copiesTreePreservingModeAndSkippingCaches() throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("wsdir-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("src")
        let workspace = scratch.appendingPathComponent("ws")
        try fm.createDirectory(at: source.appendingPathComponent("pkg/__pycache__"), withIntermediateDirectories: true)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        try Data("print('hi')\n".utf8).write(to: source.appendingPathComponent("pkg/mod.py"))
        try Data("stale".utf8).write(to: source.appendingPathComponent("pkg/__pycache__/mod.pyc"))
        let script = source.appendingPathComponent("run.sh")
        try Data("#!/bin/sh\n".utf8).write(to: script)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        try EvalRunner.copyWorkspaceDirectoryFixture(source.path, into: workspace)

        #expect(
            try String(contentsOf: workspace.appendingPathComponent("pkg/mod.py"), encoding: .utf8)
                == "print('hi')\n")
        #expect(!fm.fileExists(atPath: workspace.appendingPathComponent("pkg/__pycache__").path))
        let mode = try fm.attributesOfItem(atPath: workspace.appendingPathComponent("run.sh").path)[.posixPermissions]
        #expect((mode as? NSNumber)?.intValue == 0o755)
    }

    @Test func missingDirectoryThrows() {
        let workspace = FileManager.default.temporaryDirectory
        #expect(throws: (any Error).self) {
            try EvalRunner.copyWorkspaceDirectoryFixture("Coding/does-not-exist-\(UUID().uuidString)", into: workspace)
        }
    }

    @Test func committedCodingCasesResolveTheirDirectories() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let suite = package.appendingPathComponent("Suites/Coding")
        guard FileManager.default.fileExists(atPath: suite.path) else { return }
        let files = try FileManager.default.contentsOfDirectory(at: suite, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        for file in files {
            let testCase = try JSONDecoder().decode(EvalCase.self, from: Data(contentsOf: file))
            guard let directory = testCase.fixtures.workspaceDirectory else {
                // Build cases start from an empty folder.
                #expect(testCase.fixtures.workspaceFiles?.isEmpty ?? true, "\(file.lastPathComponent)")
                continue
            }
            var isDirectory: ObjCBool = false
            let path = package.appendingPathComponent("Fixtures").appendingPathComponent(directory).path
            #expect(
                FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue,
                "\(file.lastPathComponent): missing \(path)")
        }
    }
}
