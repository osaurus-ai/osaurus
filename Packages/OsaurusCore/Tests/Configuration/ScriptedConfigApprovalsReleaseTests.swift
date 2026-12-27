//
//  ScriptedConfigApprovalsReleaseTests.swift
//  osaurusTests
//
//  The script that answers approval cards for an eval is left out of release
//  builds. The compiler decides what a release build contains, so these tests
//  ask it, with and without `DEBUG`.
//

import Foundation
import Testing

struct ScriptedConfigApprovalsReleaseTests {
    private static let core = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// What the compiler says about a file that uses `name`, compiled beside
    /// `file` alone. Other names in `file` are expected to be unresolved.
    private func diagnostics(using name: String, beside file: String, debug: Bool) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("approvals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let use = folder.appendingPathComponent("Use.swift")
        try "func use() { _ = \(name).self }\n".write(to: use, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments =
            ["swiftc", "-typecheck", "-module-cache-path", folder.path] + (debug ? ["-D", "DEBUG"] : [])
            + [Self.core.appendingPathComponent(file).path, use.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    @Test
    func aReleaseBuildHasNoScriptThatAnswersACard() throws {
        let file = "Services/Context/ScriptedConfigApprovals.swift"
        let name = "ScriptedConfigApprovals"
        let missing = "cannot find '\(name)' in scope"
        let debug = try diagnostics(using: name, beside: file, debug: true)
        #expect(!debug.contains(missing), "\(debug)")
        #expect(debug.contains("ConfigApprovalQueue"), "the debug form was compiled: \(debug)")
        // Only the missing name: nothing else in the file is compiled.
        let release = try diagnostics(using: name, beside: file, debug: false)
        #expect(release.contains(missing), "\(release)")
        #expect(release.matches(of: /\.swift:\d+:\d+: error:/).count == 1, "\(release)")
    }

    /// Outside the script, a card is answered only by the card itself, the
    /// owner's paired phone, or the queue when it times out or is torn down.
    @Test
    func nothingElseAnswersACard() throws {
        let answering: Set = [
            "ConfigApprovalQueue.swift", "ConfigApprovalModal.swift", "HTTPHandler.swift", "ScriptedConfigApprovals.swift",
        ]
        let files = FileManager.default.enumerator(at: Self.core, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL } ?? []
        let sources = files.filter {
            $0.pathExtension == "swift" && !$0.path.contains("/Tests/") && !$0.path.contains("/.build/")
        }
        #expect(sources.count > 100)
        for source in sources where !answering.contains(source.lastPathComponent) {
            let text = try String(contentsOf: source, encoding: .utf8)
            #expect(
                !text.contains("ConfigApprovalQueue.shared.resolve"), "\(source.lastPathComponent) answers approval cards")
        }
    }
}
