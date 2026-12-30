//
//  ComposerFolderControlTests.swift
//  osaurusTests
//
//  The working folder's control sits in the composer's own bar, so choosing a
//  folder must not add a row above the composer. Set
//  `CHAT_ACTIVITY_RENDER_DIR=/some/dir` to also write each render as a PNG.
//

import AppKit
import SwiftUI
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct ComposerFolderControlTests {
    private static func makeFolder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("composer-folder-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private struct Harness: View {
        let folder: ChatFolderState
        @State private var text = ""
        @State private var model: String? = "foundation"
        @State private var attachments: [OsaurusCore.Attachment] = []
        @State private var continuous = false
        @State private var voice: VoiceInputState = .idle
        @State private var overlay = false
        @State private var options: [String: ModelOptionValue] = [:]

        var body: some View {
            FloatingInputCard(
                text: $text, selectedModel: $model, pendingAttachments: $attachments,
                isContinuousVoiceMode: $continuous, voiceInputState: $voice, showVoiceOverlay: $overlay,
                pickerItems: [.foundation()], activeModelOptions: $options, isStreaming: false,
                supportsImages: true, estimatedContextTokens: 2450, onSend: { _ in }, onStop: {},
                folderState: folder)
        }
    }

    /// Height of the composer at `width`, also written out as an image.
    private static func render(_ name: String, folder: ChatFolderState, width: CGFloat, dark: Bool) async throws -> CGFloat {
        let theme: any ThemeProtocol = dark ? CustomizableTheme.dark() : CustomizableTheme.light()
        let host = NSHostingView(
            rootView: Harness(folder: folder).frame(width: width).padding(.vertical, theme.space.s12)
                .background(theme.surface.canvas).environment(\.theme, theme))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 260)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(700))
        host.layoutSubtreeIfNeeded()
        let height = host.fittingSize.height
        if let dir = ProcessInfo.processInfo.environment["CHAT_ACTIVITY_RENDER_DIR"] {
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("composer-\(name)-\(dark ? "dark" : "light").png"))
        }
        return height
    }

    @Test(arguments: [true, false])
    func choosingAFolderAddsNoRow(dark: Bool) async throws {
        let url = try Self.makeFolder("demo")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let folder = ChatFolderState()
        _ = await folder.setFolder(url, reason: .sessionLoad)
        #expect(folder.hasSelection)

        for width in [CGFloat(760), 420] {
            let without = try await Self.render("no-folder-\(Int(width))", folder: ChatFolderState(), width: width, dark: dark)
            let with = try await Self.render("folder-\(Int(width))", folder: folder, width: width, dark: dark)
            #expect(abs(with - without) < 0.5, "\(without) grew to \(with) at \(width)")
        }
    }

    @Test
    func longFolderNamesRender() async throws {
        let url = try Self.makeFolder("a-really-long-project-folder-name-that-keeps-going")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let folder = ChatFolderState()
        _ = await folder.setFolder(url, reason: .sessionLoad)
        let height = try await Self.render("long-name", folder: folder, width: 760, dark: true)
        #expect(height > 0)

        let short = FloatingInputCard.menuFolderName(url.lastPathComponent)
        #expect(short.count == 36)
        #expect(short.hasPrefix("a-really-long"))
        #expect(short.hasSuffix("keeps-going"))
        #expect(FloatingInputCard.menuFolderName("demo") == "demo")
    }
}
