//
//  ComposerSlashMenuTests.swift
//  osaurusTests
//
//  Typing "/" opens the command menu in its own window, which stays transparent
//  until the menu has reported its height. These tests type into the real
//  composer and check that the menu becomes visible.
//

import AppKit
import SwiftUI
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct ComposerSlashMenuTests {
    private struct Harness: View {
        @State private var text = ""
        @State private var model: String? = "foundation"
        @State private var attachments: [OsaurusCore.Attachment] = []
        @State private var continuous = false
        @State private var voice: VoiceInputState = .idle
        @State private var overlay = false
        @State private var options: [String: ModelOptionValue] = [:]
        let folder: ChatFolderState

        var body: some View {
            FloatingInputCard(
                text: $text, selectedModel: $model, pendingAttachments: $attachments,
                isContinuousVoiceMode: $continuous, voiceInputState: $voice, showVoiceOverlay: $overlay,
                pickerItems: [.foundation()], activeModelOptions: $options, isStreaming: false,
                supportsImages: true, estimatedContextTokens: 2450, onSend: { _ in }, onStop: {},
                folderState: folder)
        }
    }

    private static func makeWindow() async throws -> NSWindow {
        // The card presenter asks the shared application whether it is active.
        _ = NSApplication.shared
        let theme: any ThemeProtocol = CustomizableTheme.dark()
        let host = NSHostingView(
            rootView: Harness(folder: ChatFolderState()).frame(width: 760).environment(\.theme, theme)
                .environment(\.anchoredCardPresentsWhileInactive, true))
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 260)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(700))
        return window
    }

    private static func textView(in view: NSView?) -> NSTextView? {
        guard let view else { return nil }
        if let textView = view as? NSTextView { return textView }
        for subview in view.subviews {
            if let found = textView(in: subview) { return found }
        }
        return nil
    }

    private static func replaceText(with text: String, in window: NSWindow) throws {
        let editor = try #require(textView(in: window.contentView))
        editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
    }

    private static func menu(of window: NSWindow) -> NSWindow? {
        window.childWindows?.first { $0.title == L("Commands") }
    }

    /// Waits for the menu to settle, so a height that is set and then erased
    /// again does not pass.
    private static func menuIsReadable(in window: NSWindow) async throws -> Bool {
        try await Task.sleep(for: .milliseconds(900))
        guard let menu = menu(of: window) else { return false }
        return menu.isVisible && menu.alphaValue == 1 && menu.frame.height > 100
    }

    @Test
    func theFirstSlashOpensAVisibleMenu() async throws {
        let window = try await Self.makeWindow()
        defer { window.orderOut(nil) }

        try Self.replaceText(with: "/", in: window)
        let readable = try await Self.menuIsReadable(in: window)
        #expect(readable, "the first slash left the command menu hidden")
    }

    @Test
    func clearingAFilterRestoresTheFullHeight() async throws {
        let window = try await Self.makeWindow()
        defer { window.orderOut(nil) }

        var heights: [CGFloat] = []
        for text in ["/", "/co", "/"] {
            try Self.replaceText(with: text, in: window)
            let readable = try await Self.menuIsReadable(in: window)
            try #require(readable, "the command menu was hidden for \(text)")
            heights.append(Self.menu(of: window)?.frame.height ?? 0)
        }
        #expect(heights[1] < heights[0], "the filter did not shorten the menu: \(heights)")
        #expect(abs(heights[2] - heights[0]) < 1, "the menu stayed short after clearing the filter: \(heights)")
    }

    @Test
    func theMenuIsVisibleEachTimeItReopens() async throws {
        let window = try await Self.makeWindow()
        defer { window.orderOut(nil) }

        for attempt in 1...3 {
            try Self.replaceText(with: "/", in: window)
            let readable = try await Self.menuIsReadable(in: window)
            #expect(readable, "the command menu was hidden on attempt \(attempt)")

            try Self.replaceText(with: "", in: window)
            try await Task.sleep(for: .milliseconds(300))
            let closed = Self.menu(of: window) == nil
            #expect(closed, "the command menu stayed open on attempt \(attempt)")
        }
    }
}
