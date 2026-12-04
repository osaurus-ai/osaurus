//
//  ChatWindowOpacityTests.swift
//  osaurusTests
//
//  #3620: a transparent chat window cost WindowServer about 50% GPU while
//  idle, because every cursor fade frame forced a full-window blend against
//  the desktop. The window must stay opaque; behind-window blending still
//  shows the frosted desktop from an opaque window.
//

import AppKit
import Testing

@testable import OsaurusCore

@MainActor
struct ChatWindowOpacityTests {
    @Test func chatChromeIsOpaque() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear

        ChatWindowManager.applyOpaqueChrome(to: panel)

        #expect(panel.isOpaque)
        #expect(panel.backgroundColor.alphaComponent == 1)
    }
}
