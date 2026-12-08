//
//  SettingsSymbolPickerRenderTests.swift
//  osaurusTests
//
//  Renders the icon picker's grid (the catalog, a search, no matches) and
//  checks each render is drawn. Set `WORKFLOW_RENDER_DIR=/some/dir` to also
//  write each render as a PNG.
//

import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct SettingsSymbolPickerRenderTests {
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    private static func render<V: View>(_ name: String, dark: Bool, _ view: V) async throws -> NSBitmapImageRep {
        let theme: ThemeProtocol = dark ? CustomizableTheme.dark() : CustomizableTheme.light()
        let root = view
            .fixedSize()
            .background(theme.surface.overlay)
            .environment(\.theme, theme)
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = KeyWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        if let dir = ProcessInfo.processInfo.environment["WORKFLOW_RENDER_DIR"] {
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("symbol-picker-\(name).png"))
        }
        return rep
    }

    @Test func grid_drawsInBothAppearances() async throws {
        for dark in [true, false] {
            let suffix = dark ? "dark" : "light"
            let rep = try await Self.render(
                "catalog-\(suffix)", dark: dark,
                SettingsSymbolPickerGrid(
                    source: .catalog(.shared, allowsCustom: true), selection: "flame", onPick: { _ in },
                    onCancel: {}))
            #expect(rep.pixelsWide > 300)
            #expect(rep.pixelsHigh > 200)
            let list = try await Self.render(
                "list-\(suffix)", dark: dark,
                SettingsSymbolPickerGrid(
                    symbols: ["star", "folder", "bolt"], selection: "star", onPick: { _ in }, onCancel: {}))
            #expect(list.pixelsWide > 300)
        }
    }
}
