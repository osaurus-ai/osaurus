//
//  SyncHostPathsTests.swift
//  OsaurusCoreTests
//
//  Synced chats carry no Mac file paths: shared artifacts, `/screenshot`
//  captures, share and image tool results, and generated image links name
//  their files without the Mac's folders. This Mac keeps the paths locally
//  and reads its own turns back as it wrote them.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

private struct GrantedScreenRecording: ScreenshotPermissionChecking {
    func hasScreenRecordingPermission() -> Bool { true }
}

private struct FixedScreenshot: ScreenshotImageCapturing {
    func capture(includeCursor: Bool) async throws -> ScreenshotImage {
        ScreenshotImage(
            pngData: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
            width: 2,
            height: 2,
            displayID: 1
        )
    }
}

@Suite(.serialized)
@MainActor
struct SyncHostPathsTests {
    /// A file the agent shared from outside the data folder, the way a
    /// user's own folder looks.
    private struct Source {
        let folder: URL
        let file: URL
    }

    private func makeSource() throws -> Source {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-host-paths-\(UUID().uuidString)/someone/Desktop", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Quarterly Report.pdf")
        try Data("%PDF-1.7".utf8).write(to: file)
        return Source(folder: folder, file: file)
    }

    /// Strings no synced byte may contain.
    private func needles(_ source: Source) -> [String] {
        var needles = SyncHostPaths.dataFolderSpellings()
        for url in [source.folder, source.folder.resolvingSymlinksInPath()] {
            needles.append(url.path)
            needles.append(url.absoluteString)
        }
        needles.append(NSHomeDirectory())
        return needles
    }

    private func generatedImage(named name: String) throws -> URL {
        let folder = OsaurusPaths.generatedImages()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: url)
        return url
    }

    private func processed(_ file: URL, contextId: String) throws -> SharedArtifact.ProcessingResult {
        switch SharedArtifact.processTrustedLocalFileResult(fileURL: file, contextId: contextId, contextType: .chat) {
        case .success(let processed): return processed
        case .failure(let reason): throw ProcessingFailed(reason: reason)
        }
    }

    private struct ProcessingFailed: Error {
        let reason: SharedArtifact.ResolutionFailure
    }

    /// A chat that shares a file from the user's folder, generates an image,
    /// and captures a screenshot with `/screenshot`.
    private func sessionWithFiles(_ source: Source) async throws -> ChatSessionData {
        let id = UUID()
        let contextId = id.uuidString
        let shared = try processed(source.file, contextId: contextId)
        let image = try processed(try generatedImage(named: "tool-fox.png"), contextId: contextId)
        let shareResult = ToolEnvelope.success(tool: "share_artifact", text: shared.enrichedToolResult)
        let imageResult = ToolEnvelope.success(tool: "image", text: image.enrichedToolResult)
        let fox = try generatedImage(named: "fox.png")
        let screenshot = try await ScreenshotCaptureService(
            permissionChecker: GrantedScreenRecording(),
            capturer: FixedScreenshot()
        ).capture(options: ScreenshotCaptureOptions(contextId: contextId, description: "Screenshot captured from chat"))
        let calls = [
            ToolCall(
                id: "call_share",
                type: "function",
                function: ToolCallFunction(name: "share_artifact", arguments: "{}")
            ),
            ToolCall(id: "call_image", type: "function", function: ToolCallFunction(name: "image", arguments: "{}")),
        ]
        let at = { (seconds: Double) in Date(timeIntervalSince1970: 1_767_225_600 + seconds) }
        return ChatSessionData(
            id: id,
            title: "Files",
            createdAt: at(0),
            updatedAt: at(6),
            turns: [
                ChatTurnData(role: .user, content: "Share the report and draw a fox.", createdAt: at(0)),
                ChatTurnData(
                    role: .assistant,
                    content: "",
                    toolCalls: calls,
                    toolResults: ["call_share": shareResult, "call_image": imageResult],
                    createdAt: at(1)
                ),
                ChatTurnData(role: .tool, content: shareResult, toolCallId: "call_share", createdAt: at(2)),
                ChatTurnData(role: .tool, content: imageResult, toolCallId: "call_image", createdAt: at(3)),
                ChatTurnData(
                    role: .assistant,
                    content: "Here it is.\n\n![a fox](\(fox.absoluteString))",
                    sharedArtifacts: [shared.artifact],
                    // Reasoning names the files it read, as the text does.
                    thinking: "I will show \(fox.path) as the answer.",
                    createdAt: at(4)
                ),
                ChatTurnData(role: .assistant, content: "", sharedArtifacts: [screenshot.artifact], createdAt: at(5)),
            ],
            source: .chat
        )
    }

    /// Every string a message carries to other devices.
    private func syncedStrings(_ messages: [SyncMessage]) -> [String] {
        messages.flatMap { message in
            [message.content] + message.blobs.map(\.name)
                + message.appData.flatMap { data in
                    [data.namespace, String(decoding: data.bytes, as: UTF8.self)] + data.blobs.map(\.name)
                }
        }
    }

    private func messages(_ core: SyncCore, _ scope: String) throws -> [SyncMessage] {
        try core.messages(scope: scope, before: nil, limit: 500).messages
    }

    private func turnObject(_ message: SyncMessage) -> JSONObject {
        SyncConversationMapper.parseObject(message.appData(SyncConversationMapper.turnNamespace)?.bytes) ?? [:]
    }

    private func markerMetadata(_ result: String) throws -> [String: Any] {
        let text = try #require(SharedArtifact.shareArtifactMarkerText(fromToolResult: result))
        return try #require(SharedArtifact.parseMarkers(from: text)).metadata
    }

    private func samePath(_ a: String, _ b: String) -> Bool {
        URL(fileURLWithPath: a).resolvingSymlinksInPath().path == URL(fileURLWithPath: b).resolvingSymlinksInPath().path
    }

    // MARK: - Synced events

    @Test
    func savedTurnsCarryNoHostPaths() async throws {
        try await ChatHistoryTestStorage.run {
            let core = try SyncService.shared.open()
            let source = try makeSource()
            defer {
                try? FileManager.default.removeItem(
                    at: source.folder.deletingLastPathComponent().deletingLastPathComponent()
                )
            }
            let session = try await sessionWithFiles(source)
            try SyncConversationStore.shared.saveSession(session)
            let scope = try #require(SyncConversationStore.shared.scope(forSession: session.id))
            let synced = try messages(core, scope)
            #expect(synced.count == session.turns.count)

            for text in syncedStrings(synced) {
                for needle in needles(source) where text.contains(needle) {
                    Issue.record("synced text names a Mac path (\(needle)): \(text.prefix(300))")
                }
            }

            // Shared files and the screenshot keep what other devices show.
            for (index, turn) in [(4, session.turns[4]), (5, session.turns[5])] {
                let artifacts = try #require(turnObject(synced[index])["sharedArtifacts"] as? [JSONObject])
                let original = try #require(turn.sharedArtifacts.first)
                #expect(artifacts.count == 1)
                #expect(artifacts[0]["hostPath"] as? String == "")
                #expect(artifacts[0]["id"] as? String == original.id)
                #expect(artifacts[0]["filename"] as? String == original.filename)
                #expect(artifacts[0]["mimeType"] as? String == original.mimeType)
                #expect((artifacts[0]["fileSize"] as? NSNumber)?.intValue == original.fileSize)
                #expect(artifacts[0]["contextId"] as? String == original.contextId)
            }
            #expect(session.turns[5].sharedArtifacts[0].mimeType == "image/png")

            // Share and image results still name the file by context and filename.
            for (index, key) in [(1, "call_share"), (1, "call_image")] {
                let results = try #require(turnObject(synced[index])["toolResults"] as? [String: String])
                let metadata = try markerMetadata(try #require(results[key]))
                #expect(metadata["host_path"] == nil && metadata["path"] == nil)
                #expect(metadata["context_id"] as? String == session.id.uuidString)
                #expect(metadata["filename"] != nil && metadata["file_size"] != nil)
            }
            for index in [2, 3] {
                let metadata = try markerMetadata(synced[index].content)
                #expect(metadata["host_path"] == nil && metadata["path"] == nil)
                #expect(metadata["context_id"] as? String == session.id.uuidString)
            }

            // The generated image's link names it the same way in the text and the detail.
            let link = "file:///generated-images/fox.png"
            #expect(synced[4].content == "Here it is.\n\n![a fox](\(link))")
            let thought = turnObject(synced[4])["thinking"] as? String
            #expect(thought == "I will show /generated-images/fox.png as the answer.")
            let detail = try #require(
                SyncConversationMapper.parseObject(synced[4].appData(SyncConversationMapper.turnDetailNamespace)?.bytes)
            )
            let files = try #require(detail["files"] as? [JSONObject])
            let image = try #require(files.first { $0["kind"] as? String == "generatedImage" })
            #expect(image["link"] as? String == link)
            #expect(image["blob"] != nil)
            let screenshotDetail = try #require(
                SyncConversationMapper.parseObject(synced[5].appData(SyncConversationMapper.turnDetailNamespace)?.bytes)
            )
            let screenshotFiles = try #require(screenshotDetail["files"] as? [JSONObject])
            #expect(screenshotFiles.first?["blob"] != nil)
            #expect(screenshotFiles.first?["filename"] as? String == session.turns[5].sharedArtifacts[0].filename)
        }
    }

    // MARK: - This Mac

    @Test
    func thisMacReadsItsTurnsBackWithTheirPaths() async throws {
        try await ChatHistoryTestStorage.run {
            let core = try SyncService.shared.open()
            let source = try makeSource()
            defer {
                try? FileManager.default.removeItem(
                    at: source.folder.deletingLastPathComponent().deletingLastPathComponent()
                )
            }
            let session = try await sessionWithFiles(source)
            let store = SyncConversationStore.shared
            try store.saveSession(session)
            let scope = try #require(store.scope(forSession: session.id))
            let before = try messages(core, scope)

            let loaded = try #require(store.loadSession(id: session.id))
            #expect(loaded.turns.map(\.content) == session.turns.map(\.content))
            #expect(loaded.turns.map(\.thinking) == session.turns.map(\.thinking))
            #expect(loaded.turns.map(\.toolResults) == session.turns.map(\.toolResults))
            #expect(
                loaded.turns.map { $0.sharedArtifacts.map(\.id) } == session.turns.map { $0.sharedArtifacts.map(\.id) }
            )
            #expect(
                loaded.turns.map { $0.sharedArtifacts.map(\.hostPath) }
                    == session.turns.map { $0.sharedArtifacts.map(\.hostPath) }
            )
            #expect(session.turns[5].sharedArtifacts.allSatisfy { !$0.hostPath.isEmpty })

            // Saving it again writes nothing.
            try store.saveSession(loaded)
            let after = try messages(core, scope)
            #expect(after.map(\.content) == before.map(\.content))
            #expect(after.map { $0.appData.map(\.bytes) } == before.map { $0.appData.map(\.bytes) })
        }
    }

    @Test
    func withoutLocalStateArtifactsStillOpenFromThisMacsFolder() async throws {
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            let source = try makeSource()
            defer {
                try? FileManager.default.removeItem(
                    at: source.folder.deletingLastPathComponent().deletingLastPathComponent()
                )
            }
            let session = try await sessionWithFiles(source)
            let store = SyncConversationStore.shared
            try store.saveSession(session)
            SyncLocalSessionStore.delete(session.id)

            let loaded = try #require(store.loadSession(id: session.id))
            for index in [4, 5] {
                let artifact = try #require(loaded.turns[index].sharedArtifacts.first)
                #expect(samePath(artifact.hostPath, session.turns[index].sharedArtifacts[0].hostPath))
            }
            let shared = try #require(SharedArtifact.fromEnrichedToolResult(loaded.turns[2].content))
            #expect(samePath(shared.hostPath, session.turns[4].sharedArtifacts[0].hostPath))
        }
    }

    // MARK: - Old data

    @Test
    func anOldTurnsPathsLeaveTheViewOnTheNextSave() async throws {
        try await ChatHistoryTestStorage.run {
            let core = try SyncService.shared.open()
            let source = try makeSource()
            defer {
                try? FileManager.default.removeItem(
                    at: source.folder.deletingLastPathComponent().deletingLastPathComponent()
                )
            }
            var session = try await sessionWithFiles(source)
            let old = session.turns[4]
            session.turns = [session.turns[0]]
            let store = SyncConversationStore.shared
            try store.saveSession(session)
            let scope = try #require(store.scope(forSession: session.id))

            // An assistant turn as builds before this one wrote it.
            var object = try SyncConversationMapper.jsonObject(old)
            for key in ["content", "toolCallId", "toolCallLogs", "attachments"] { object.removeValue(forKey: key) }
            object["id"] = old.id.uuidString.lowercased()
            object["v"] = 1
            _ = try core.sendMessage(
                scope: scope,
                message: OutgoingMessage(
                    role: .assistant,
                    content: old.content,
                    attachments: [],
                    replyTo: nil,
                    asAgent: nil,
                    toolCallId: nil,
                    toolName: nil,
                    appData: [
                        AppDataWrite(
                            namespace: SyncConversationMapper.turnNamespace,
                            bytes: try SyncConversationMapper.serialize(object)
                        )
                    ]
                )
            )
            let written = try #require(try messages(core, scope).last)
            let oldAppData = String(
                decoding: written.appData(SyncConversationMapper.turnNamespace)?.bytes ?? Data(),
                as: UTF8.self
            )
            #expect(needles(source).contains { oldAppData.contains($0) })
            #expect(needles(source).contains { written.content.contains($0) })

            var loaded = try #require(store.loadSession(id: session.id))
            loaded.turns.append(ChatTurnData(role: .user, content: "Thanks.", createdAt: Date()))
            try store.saveSession(loaded)

            let rewritten = try #require(try messages(core, scope).first { $0.id == written.id })
            for text in syncedStrings([rewritten]) {
                for needle in needles(source) where text.contains(needle) {
                    Issue.record("re-saved turn still names a Mac path (\(needle)): \(text.prefix(300))")
                }
            }
            #expect(rewritten.edited)
        }
    }

    // MARK: - Text

    @Test
    func plainAndEnvelopeMarkersLoseTheirPaths() {
        let metadata =
            #"{"context_id":"C1","file_size":3,"filename":"a.png","host_path":"/Users/me/.osaurus/artifacts/C1/a.png","mime_type":"image/png","path":"/Users/me/Desktop/a.png"}"#
        let plain = "Shared.\n" + SharedArtifact.startMarker + metadata + SharedArtifact.endMarker
        let stripped = SyncHostPaths.withoutMarkerPaths(plain)
        #expect(
            stripped == "Shared.\n" + SharedArtifact.startMarker
                + #"{"context_id":"C1","file_size":3,"filename":"a.png","mime_type":"image/png"}"#
                + SharedArtifact.endMarker
        )
        #expect(SyncHostPaths.withoutMarkerPaths(stripped) == stripped)

        let envelope = ToolEnvelope.success(tool: "share_artifact", text: plain)
        let fromEnvelope = SyncHostPaths.withoutMarkerPaths(envelope)
        #expect(!fromEnvelope.contains("/Users/me"))
        #expect(fromEnvelope.hasPrefix(#"{"ok":true,"#))
        #expect(
            ToolEnvelope.successPayload(fromEnvelope).flatMap { ($0 as? [String: Any])?["text"] as? String } == stripped
        )
        #expect(SyncHostPaths.withoutMarkerPaths(fromEnvelope) == fromEnvelope)

        let unrelated = ToolEnvelope.success(tool: "file_read", text: "path: /Users/me/notes.txt")
        #expect(SyncHostPaths.toolResult(unrelated) == unrelated)
    }

    @Test
    func dataFolderPathsGoRelativeAndStreamsHoldBackPartialOnes() async throws {
        try await ChatHistoryTestStorage.run {
            let root = OsaurusPaths.root().path
            let text = "Saved to \(root)/artifacts/C1/a.md and ![x](file://\(root)/generated-images/x.png)"
            let synced = SyncHostPaths.replyText(text)
            #expect(synced == "Saved to /artifacts/C1/a.md and ![x](file:///generated-images/x.png)")
            #expect(SyncHostPaths.replyText(synced) == synced)
            let escaped = root.replacingOccurrences(of: "/", with: "\\/")
            #expect(SyncHostPaths.toolResult(#"{"p":"\#(escaped)\/x.png"}"#) == #"{"p":"\/x.png"}"#)

            let partial = "Saved to " + String(root.prefix(root.count - 2))
            #expect(SyncHostPaths.streamableReply(partial) == "Saved to ")
            #expect(SyncHostPaths.streamableReply(text) == synced)
            #expect(SyncHostPaths.syncedContent(text, role: .user) == text)
        }
    }
}
