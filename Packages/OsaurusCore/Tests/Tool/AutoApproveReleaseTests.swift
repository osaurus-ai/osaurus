//
//  AutoApproveReleaseTests.swift
//  osaurusTests
//
//  Skipping approval cards is for evals and tests. A release build can't turn
//  it on. The compiler decides what a release build contains, so these tests
//  ask it, with and without `DEBUG`.
//

import Foundation
import Testing

@testable import OsaurusCore

struct AutoApproveReleaseTests {
    private static let core = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let file = "Folder/ChatExecutionContext+AutoApprove.swift"

    /// What the compiler says about `use`, compiled beside the file that
    /// declares the switch and an empty type for it to extend.
    private func diagnostics(_ use: String, debug: Bool) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("auto-approve-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Use.swift")
        try "enum ChatExecutionContext {}\nfunc use() async { \(use) }\n".write(to: source, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments =
            ["swiftc", "-typecheck", "-module-cache-path", folder.path] + (debug ? ["-D", "DEBUG"] : [])
            + [Self.core.appendingPathComponent(Self.file).path, source.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    @Test
    func aReleaseBuildCannotBindTheSwitch() throws {
        let bind = "await ChatExecutionContext.$autoApproveToolPrompts.withValue(true) {}"
        let debug = try diagnostics(bind, debug: true)
        #expect(!debug.contains("error:"), "\(debug)")
        let release = try diagnostics(bind, debug: false)
        #expect(release.contains("has no member '$autoApproveToolPrompts'"), "\(release)")
    }

    @Test
    func aReleaseBuildCannotAssignTheSwitch() throws {
        let read = try diagnostics("_ = ChatExecutionContext.autoApproveToolPrompts", debug: false)
        #expect(!read.contains("error:"), "\(read)")
        let assign = try diagnostics("ChatExecutionContext.autoApproveToolPrompts = true", debug: false)
        #expect(assign.contains("get-only property"), "\(assign)")
    }

    /// Outside the declaration nothing in the app binds it directly, which
    /// would also stop a release build from compiling.
    @Test
    func onlyTheHelperBindsIt() throws {
        let files = FileManager.default.enumerator(at: Self.core, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL } ?? []
        let sources = files.filter {
            $0.pathExtension == "swift" && !$0.path.contains("/Tests/") && !$0.path.contains("/.build/")
        }
        #expect(sources.count > 100)
        for source in sources where source.lastPathComponent != "ChatExecutionContext+AutoApprove.swift" {
            let text = try String(contentsOf: source, encoding: .utf8)
            #expect(!text.contains("$autoApproveToolPrompts"), "\(source.lastPathComponent) binds the switch")
        }
    }

    /// The tests in this file run in a development build, where evals still
    /// need the switch.
    @Test
    func aDevelopmentBuildSetsItOnlyInsideTheHelper() async {
        #expect(!ChatExecutionContext.autoApproveToolPrompts)
        await ChatExecutionContext.withAutoApprovedToolPrompts {
            #expect(ChatExecutionContext.autoApproveToolPrompts)
        }
        await ChatExecutionContext.withAutoApprovedToolPrompts(false) {
            #expect(!ChatExecutionContext.autoApproveToolPrompts)
        }
        #expect(!ChatExecutionContext.autoApproveToolPrompts)
    }
}
