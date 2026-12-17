//
//  FileHistoryIgnoreTests.swift
//  osaurusTests
//
//  osaurus#3797: shadow scans honor `.gitignore` files (root, nested,
//  negated, directory-only) and `.git/info/exclude`, so ignored build
//  output neither counts toward a shadow's budget nor is cloned; a capture
//  replays the ignore files its pre-scan read; read-only shell commands in
//  a folder still too large to snapshot never ask; and a folder the user
//  chose "Don't ask again" for runs without a card.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct FileHistoryIgnoreTests {

    private static let session = "ignore-session"
    private var agent: String { FileHistoryTestEnv.agent }

    private func write(_ url: URL, _ text: String) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func shadowTree(_ env: FileHistoryTestEnv, _ kind: SandboxWorkspaceRootKind, _ rootId: String) async
        -> URL
    {
        let key = await env.journal.shadowKey(kind, rootId)
        return env.storeRoot.appendingPathComponent("shadows/\(key)/tree", isDirectory: true)
    }

    // MARK: - Scan rules

    @Test func scanHonorsRootNestedNegatedAndDirectoryOnlyRules() async throws {
        let env = try FileHistoryTestEnv.make()
        defer { env.cleanup() }
        let home = env.agentHome
        try write(home.appendingPathComponent(".gitignore"), "*.log\n!keep.log\nbuild/\n/out\n")
        try write(home.appendingPathComponent(".git/info/exclude"), "secret.txt\n")
        for path in [
            "a.log", "keep.log", "build/x.o", "src/build/y.o", "out/z", "src/out/z", "docs/build",
            "src/gen/g.swift", "src/a.tmp", "b.tmp", "secret.txt", "Pods/Lib/lib.a", "DerivedData/x",
            "src/main.swift",
        ] {
            try write(home.appendingPathComponent(path), path)
        }
        try write(home.appendingPathComponent("src/.gitignore"), "gen/\n*.tmp\n")

        let manifest = try #require(await env.journal.scanManifest(root: home))
        let files = Set(manifest.filter { $0.value.type == .file }.keys)
        #expect(
            files == [
                ".gitignore", "keep.log", "src/out/z", "docs/build", "b.tmp", "src/.gitignore", "src/main.swift",
            ], "\(files.sorted())")
        // Pruned, not just filtered: an ignored directory has no entry either.
        #expect(manifest["build"] == nil && manifest["src/gen"] == nil && manifest["Pods"] == nil)
        #expect(manifest["src/out"] != nil)
    }

    // MARK: - Budgets and the shadow tree

    @Test func ignoredBuildOutputDoesNotCountTowardTheHostCapAndIsNotCloned() async throws {
        let env = try FileHistoryTestEnv.make(hostShadowByteLimit: 1024)
        defer { env.cleanup() }
        let folder = env.tmp.appendingPathComponent("repo", isDirectory: true)
        try write(folder.appendingPathComponent(".gitignore"), "build/\n")
        try write(folder.appendingPathComponent("build/app.bin"), String(repeating: "x", count: 8192))
        try write(folder.appendingPathComponent("note.txt"), "before")
        let rootId = folder.standardizedFileURL.path

        let token = await env.journal.beginCapture(
            sessionId: Self.session, toolName: "shell_run",
            targets: [.init(kind: .hostFolder, rootId: rootId)])
        #expect(token.isFullyTracked)
        let tree = await shadowTree(env, .hostFolder, rootId)
        #expect(exists(tree.appendingPathComponent("note.txt")))
        #expect(!exists(tree.appendingPathComponent("build")))

        try write(folder.appendingPathComponent("note.txt"), "after")
        try write(folder.appendingPathComponent("build/out.o"), "rebuilt")
        let set = try #require(await env.journal.endCapture(token))
        #expect(set.entries.map(\.path) == ["note.txt"])
        let summary = await env.journal.revert(.set(set.id), sessionId: Self.session)
        #expect(summary.isClean, "\(summary)")
        #expect((try? String(contentsOf: folder.appendingPathComponent("note.txt"), encoding: .utf8)) == "before")
    }

    @Test func ignoredEntriesDoNotCountTowardTheEntryCap() async throws {
        let env = try FileHistoryTestEnv.make(shadowEntryLimit: 5)
        defer { env.cleanup() }
        try write(env.agentHome.appendingPathComponent(".gitignore"), "cache/\n")
        for i in 0 ..< 20 { try write(env.agentHome.appendingPathComponent("cache/f\(i)"), "\(i)") }
        try write(env.agentHome.appendingPathComponent("a.txt"), "a")

        let token = await env.journal.beginCapture(
            sessionId: Self.session, toolName: "sandbox_exec",
            targets: [.init(kind: .agentHome, rootId: agent)])
        #expect(token.isFullyTracked)
        await env.journal.abandonCapture(token)
    }

    @Test func existingShadowDropsNewlyIgnoredPaths() async throws {
        let env = try FileHistoryTestEnv.make()
        defer { env.cleanup() }
        let home = env.agentHome
        try write(home.appendingPathComponent("dist/bundle.js"), "bundle")
        try write(home.appendingPathComponent("src/app.js"), "app")
        let tree = await shadowTree(env, .agentHome, agent)

        let first = await env.journal.beginCapture(
            sessionId: Self.session, toolName: "sandbox_exec", targets: [.init(kind: .agentHome, rootId: agent)])
        _ = await env.journal.endCapture(first)
        #expect(exists(tree.appendingPathComponent("dist/bundle.js")))

        try write(home.appendingPathComponent(".gitignore"), "dist/\n")
        let second = await env.journal.beginCapture(
            sessionId: Self.session, toolName: "sandbox_exec", targets: [.init(kind: .agentHome, rootId: agent)])
        #expect(!exists(tree.appendingPathComponent("dist")))
        #expect(exists(tree.appendingPathComponent("src/app.js")))
        #expect(exists(tree.appendingPathComponent(".gitignore")))
        _ = await env.journal.endCapture(second)
        #expect(!exists(tree.appendingPathComponent("dist")))
    }

    /// The post-scan replays the pre-scan's ignore files: un-ignoring a file
    /// mid-call must not record it as created (a revert would delete it),
    /// and newly ignoring one must not record it as deleted.
    @Test func captureThatEditsGitignoreRecordsNoPhantomEntries() async throws {
        let env = try FileHistoryTestEnv.make()
        defer { env.cleanup() }
        let home = env.agentHome
        let gitignore = home.appendingPathComponent(".gitignore")
        let secret = home.appendingPathComponent("secret.env")
        let notes = home.appendingPathComponent("notes.txt")
        try write(gitignore, "secret.env\n")
        try write(secret, "TOKEN=1")
        try write(notes, "notes")

        let token = await env.journal.beginCapture(
            sessionId: Self.session, toolName: "sandbox_exec", targets: [.init(kind: .agentHome, rootId: agent)])
        try write(gitignore, "notes.txt\n")
        let set = try #require(await env.journal.endCapture(token))
        #expect(set.entries.map(\.path) == [".gitignore"], "\(set.entries.map(\.path))")

        let summary = await env.journal.revert(.set(set.id), sessionId: Self.session)
        #expect(summary.isClean, "\(summary)")
        #expect((try? String(contentsOf: gitignore, encoding: .utf8)) == "secret.env\n")
        #expect(exists(secret) && exists(notes))
    }

    // MARK: - Approval gate

    /// Stands in for `shell_run` in a fixed folder: opaque, with the
    /// planner's targets as its fallback.
    private struct PlannedShell: OsaurusTool, @unchecked Sendable {
        let name = "test_planned_shell"
        let description = "test-only shell stand-in"
        let parameters: JSONValue? = nil
        var mutatesHostFolder: Bool { true }
        let folder: URL
        func fallbackMutationTargets(argumentsJSON: String) -> [String]? {
            guard let command = FileChangeCapture.declaredPaths(argumentsJSON, keys: ["command"])?.first
            else { return nil }
            return ShellMutationPlanner.targets(command: command, rootPath: folder)
        }
        func execute(argumentsJSON: String) async throws -> String { "ran" }
    }

    /// A host folder over the (lowered) 1 KB shadow cap.
    private func overCapFolder(_ env: FileHistoryTestEnv) throws -> URL {
        let folder = env.tmp.appendingPathComponent("big", isDirectory: true)
        try write(folder.appendingPathComponent("data.bin"), String(repeating: "x", count: 4096))
        try write(folder.appendingPathComponent("note.txt"), "x")
        return folder
    }

    private func command(_ text: String) -> String { FileHistoryTestEnv.json(["command": text]) }

    @Test func readOnlyCommandsInAnOverCapFolderRunWithoutAsking() async throws {
        let env = try FileHistoryTestEnv.make(hostShadowByteLimit: 1024)
        defer { env.cleanup() }
        let folder = try overCapFolder(env)
        let tool = PlannedShell(folder: folder)

        try await ChatExecutionContext.$denyUnapprovedToolPrompts.withValue(true) {
            for text in ["pwd", "grep -n x note.txt | head -5", "ls -la && wc -l note.txt"] {
                let result = try await env.run(tool, command(text), sessionId: Self.session, folder: folder)
                #expect(result == "ran", "\(text): \(result)")
            }
            let denied = try await env.run(tool, command("python3 build.py"), sessionId: Self.session, folder: folder)
            #expect(EnvelopeAssertions.failureKind(denied) == "user_denied", "\(denied)")
        }
        #expect(await env.journal.changeSets(for: Self.session).isEmpty)
    }

    @MainActor @Test func folderWithStandingConsentRunsUntrackedAndRemovalAsksAgain() async throws {
        let env = try FileHistoryTestEnv.make(hostShadowByteLimit: 1024)
        defer { env.cleanup() }
        let folder = try overCapFolder(env)
        let rootId = folder.standardizedFileURL.path
        let tool = PlannedShell(folder: folder)
        defer { UnsnapshottedFolders.remove(rootId) }

        UnsnapshottedFolders.add([rootId])
        let ran = try await ChatExecutionContext.$denyUnapprovedToolPrompts.withValue(true) {
            try await env.run(tool, command("python3 build.py"), sessionId: Self.session, folder: folder)
        }
        #expect(ran == "ran")
        let sets = await env.journal.changeSets(for: Self.session)
        #expect(sets.count == 1 && sets.first?.status == .untracked)

        UnsnapshottedFolders.remove(rootId)
        let denied = try await ChatExecutionContext.$denyUnapprovedToolPrompts.withValue(true) {
            try await env.run(tool, command("python3 build.py"), sessionId: Self.session, folder: folder)
        }
        #expect(EnvelopeAssertions.failureKind(denied) == "user_denied", "\(denied)")
    }

    /// The card offers "Don't ask again for this folder…"; choosing it
    /// stores the folder before the call runs, and the next call skips the
    /// card.
    @MainActor @Test(.toolPermissionPromptQueue) func cardStandingChoicePersistsTheFolder() async throws {
        let env = try FileHistoryTestEnv.make(hostShadowByteLimit: 1024)
        defer { env.cleanup() }
        let folder = try overCapFolder(env)
        let rootId = folder.standardizedFileURL.path
        let tool = PlannedShell(folder: folder)
        defer { UnsnapshottedFolders.remove(rootId) }

        let offered = OfferedChoices()
        let presenter: ToolPermissionPromptService.TestPresenter = { id, _, _ in
            Task { @MainActor in
                offered.append(ToolPermissionPromptService.presentedStandingChoiceForTesting)
                ToolPermissionPromptService.resolveForTesting(id: id, outcome: .alwaysAllow)
            }
        }
        let first = try await ToolPermissionPromptService.$presentationOverrideForTests.withValue(presenter) {
            try await env.run(tool, command("python3 build.py"), sessionId: Self.session, folder: folder)
        }
        #expect(first == "ran")
        #expect(offered.values.count == 1)
        #expect(offered.values.first??.buttonTitle == "Don't ask again for this folder…")
        #expect(UnsnapshottedFolders.allows([rootId]))

        // No presenter: a card would be denied headlessly, so running proves
        // the stored answer covered it.
        let second = try await env.run(tool, command("python3 build.py"), sessionId: Self.session, folder: folder)
        #expect(second == "ran")
        #expect(offered.values.count == 1)
    }

    private final class OfferedChoices: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [ToolPermissionPromptService.StandingChoice?] = []
        func append(_ choice: ToolPermissionPromptService.StandingChoice?) {
            lock.withLock { storage.append(choice) }
        }
        var values: [ToolPermissionPromptService.StandingChoice?] { lock.withLock { storage } }
    }
}
