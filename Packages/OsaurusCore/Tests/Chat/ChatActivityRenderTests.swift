//
//  ChatActivityRenderTests.swift
//  osaurusTests
//
//  Renders the native transcript activity views (tool-call rows, the pending
//  tool row, the reasoning row and the typing indicator) offscreen in light
//  and dark and checks each draws content. Set
//  `CHAT_ACTIVITY_RENDER_DIR=/some/dir` to also write each render as a PNG.
//

import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct ChatActivityRenderTests {
    private static let width: CGFloat = 620

    private static func render(
        _ name: String, dark: Bool, height: CGFloat, _ mount: (NSView, any ThemeProtocol) -> Void
    ) async throws -> NSBitmapImageRep {
        let theme: any ThemeProtocol = dark ? CustomizableTheme.dark() : CustomizableTheme.light()
        let frame = NSRect(x: 0, y: 0, width: width + 32, height: height)
        let root = NSView(frame: frame)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(theme.surface.canvas).cgColor
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = root
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        mount(root, theme)
        root.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 600_000_000)
        root.layoutSubtreeIfNeeded()
        root.displayIfNeeded()
        var rep = try snapshot(root, name: "\(name)-\(dark ? "dark" : "light")")
        // Layers draw on the main run loop, which a busy machine can hold up.
        for _ in 0 ..< 20 where distinctColors(rep) <= 8 {
            try await Task.sleep(nanoseconds: 250_000_000)
            root.displayIfNeeded()
            rep = try snapshot(root, name: "\(name)-\(dark ? "dark" : "light")")
        }
        // Two in-flight frames show the direction of running animations.
        for frameIndex in 1...2 {
            try await Task.sleep(nanoseconds: 250_000_000)
            _ = try snapshot(root, name: "\(name)-\(dark ? "dark" : "light")-frame\(frameIndex)", presentation: true)
        }
        return rep
    }

    private static func snapshot(_ root: NSView, name: String, presentation: Bool = false) throws -> NSBitmapImageRep {
        let scale: CGFloat = 2
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(root.frame.width * scale),
                pixelsHigh: Int(root.frame.height * scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
        ctx.cgContext.scaleBy(x: scale, y: scale)
        let layer = try #require(root.layer)
        (presentation ? layer.presentation() ?? layer : layer).render(in: ctx.cgContext)
        if let dir = ProcessInfo.processInfo.environment["CHAT_ACTIVITY_RENDER_DIR"] {
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
        return rep
    }

    private static func distinctColors(_ rep: NSBitmapImageRep) -> Int {
        var seen = Set<UInt32>()
        for x in stride(from: 0, to: rep.pixelsWide, by: 3) {
            for y in stride(from: 0, to: rep.pixelsHigh, by: 3) {
                guard let c = rep.colorAt(x: x, y: y) else { continue }
                let r = UInt32(c.redComponent * 255), g = UInt32(c.greenComponent * 255)
                let b = UInt32(c.blueComponent * 255)
                seen.insert(r << 16 | g << 8 | b)
            }
        }
        return seen.count
    }

    private static func item(
        _ id: String, _ name: String, args: String = "{}", result: String? = nil, duration: TimeInterval? = nil
    ) -> ToolCallItem {
        ToolCallItem(
            call: ToolCall(id: id, type: "function", function: ToolCallFunction(name: name, arguments: args)),
            result: result, duration: duration)
    }

    private static func pin(_ view: NSView, in root: NSView, top: CGFloat) {
        view.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            view.widthAnchor.constraint(equalToConstant: width),
            view.topAnchor.constraint(equalTo: root.topAnchor, constant: top),
        ])
    }

    @Test(arguments: [true, false])
    func toolRows_draw(dark: Bool) async throws {
        let calls = [
            Self.item("a", "osaurus_config", result: "{\"ok\":true}", duration: 16.6),
            Self.item("b", "web_search", args: "{\"query\":\"maps\"}", result: "{\"ok\":false,\"message\":\"nope\"}", duration: 1.2),
            Self.item("c", "file_read", args: "{\"path\":\"README.md\"}"),
        ]
        let rep = try await Self.render("tool-rows", dark: dark, height: 260) { root, theme in
            let lone = NativeToolCallGroupView()
            Self.pin(lone, in: root, top: 16)
            lone.configure(
                calls: [Self.item("solo", "osaurus_config", result: "{\"ok\":true}", duration: 16.6)],
                expandedIds: [], width: Self.width, theme: theme, isStreaming: false,
                onToggle: { _ in }, onHeightChanged: {})
            let group = NativeToolCallGroupView()
            Self.pin(group, in: root, top: 84)
            group.configure(
                calls: calls, expandedIds: [], width: Self.width, theme: theme, isStreaming: true,
                onToggle: { _ in }, onHeightChanged: {})
        }
        #expect(Self.distinctColors(rep) > 8)
    }

    /// Chats saved while the AppleScript subagent shipped still hold
    /// `applescript` / `mac_query` calls; they draw as ordinary tool rows.
    @Test(arguments: [true, false])
    func removedAppleScriptToolRows_draw(dark: Bool) async throws {
        let calls = [
            Self.item(
                "as", "applescript", args: "{\"task\":\"Create a note\"}",
                result: "{\"ok\":true,\"result\":{\"summary\":\"Ran 1 script(s) successfully.\"}}", duration: 3.1),
            Self.item(
                "mq", "mac_query", args: "{\"question\":\"Front app?\"}",
                result: "{\"ok\":true,\"result\":{\"summary\":\"Safari\"}}", duration: 1.4),
        ]
        let rep = try await Self.render("removed-applescript-rows", dark: dark, height: 300) { root, theme in
            let group = NativeToolCallGroupView()
            Self.pin(group, in: root, top: 16)
            group.configure(
                calls: calls, expandedIds: ["as"], width: Self.width, theme: theme, isStreaming: false,
                onToggle: { _ in }, onHeightChanged: {})
        }
        #expect(Self.distinctColors(rep) > 8)
    }

    @Test(arguments: [true, false])
    func expandedToolRow_draws(dark: Bool) async throws {
        let rep = try await Self.render("tool-expanded", dark: dark, height: 300) { root, theme in
            let group = NativeToolCallGroupView()
            Self.pin(group, in: root, top: 16)
            group.configure(
                calls: [Self.item("x", "file_read", args: "{\"path\":\"README.md\"}", result: "{\"ok\":true,\"text\":\"Hello\"}", duration: 0.4)],
                expandedIds: ["x"], width: Self.width, theme: theme, isStreaming: false,
                onToggle: { _ in }, onHeightChanged: {})
        }
        #expect(Self.distinctColors(rep) > 8)
    }

    /// The theme editor's preview shows the chat's own activity row.
    @Test(arguments: [true, false])
    func themePreview_drawsTheActivityRow(dark: Bool) async throws {
        var preview: NSView?
        let rep = try await Self.render("theme-preview", dark: dark, height: 440) { root, theme in
            let host = NSHostingView(rootView: SettingsThemePreview(theme: theme))
            Self.pin(host, in: root, top: 16)
            preview = host
        }
        #expect(Self.distinctColors(rep) > 8)
        func row(in view: NSView) -> ActivityHeaderView? {
            (view as? ActivityHeaderView) ?? view.subviews.lazy.compactMap { row(in: $0) }.first
        }
        let header = try #require(preview.flatMap { row(in: $0) })
        #expect(header.frame.height == ActivityRowMetrics.group(CustomizableTheme.light()).height)
        #expect(!header.titleLabel.stringValue.isEmpty)
    }

    @Test(arguments: [true, false])
    func activityGroups_draw(dark: Bool) async throws {
        let turn = UUID()
        let children = [
            ContentBlock.thinking(turnId: turn, index: 0, text: "Plan", isStreaming: false, duration: 3, position: .first),
            ContentBlock.toolCallGroup(
                turnId: turn,
                calls: [
                    Self.item("g1", "web_search", result: "{\"ok\":true}", duration: 1.1),
                    Self.item("g2", "file_read", result: "{\"ok\":true}", duration: 0.3),
                    Self.item("g3", "shell_run", result: "{\"ok\":false,\"message\":\"exit 1\"}", duration: 2),
                ],
                position: .last),
        ]
        let rep = try await Self.render("activity-groups", dark: dark, height: 150) { root, theme in
            let done = NativeActivityGroupView()
            Self.pin(done, in: root, top: 16)
            done.configure(
                children: children, expandedIds: [], width: Self.width, theme: theme, isStreaming: false,
                blockId: "done", sessionRedactions: [:], onToggleChild: { _ in }, onToggle: {}, onHeightChanged: {})
            let live = NativeActivityGroupView()
            Self.pin(live, in: root, top: 80)
            live.configure(
                children: children + [
                    ContentBlock.toolCallGroup(turnId: UUID(), calls: [Self.item("g4", "web_fetch")], position: .only)
                ],
                expandedIds: [], width: Self.width, theme: theme, isStreaming: true,
                blockId: "live", sessionRedactions: [:], onToggleChild: { _ in }, onToggle: {}, onHeightChanged: {})
        }
        #expect(Self.distinctColors(rep) > 8)
    }

    @Test(arguments: [true, false])
    func loaders_draw(dark: Bool) async throws {
        let rep = try await Self.render("loaders", dark: dark, height: 220) { root, theme in
            let typing = NativeTypingIndicatorView()
            Self.pin(typing, in: root, top: 16)
            typing.heightAnchor.constraint(equalToConstant: 40).isActive = true
            typing.configure(theme: theme, phase: .finishing)
            let pending = NativePendingToolCallView()
            Self.pin(pending, in: root, top: 72)
            pending.heightAnchor.constraint(equalToConstant: 48).isActive = true
            pending.configure(toolName: "web_search", argSize: 0, theme: theme)
            let thinking = NativeThinkingView()
            Self.pin(thinking, in: root, top: 136)
            thinking.configure(
                thinking: "Considering the options", width: Self.width, isStreaming: true,
                isExpanded: false, duration: nil, theme: theme, blockId: "t", onToggle: {}, onHeightChanged: {})
        }
        #expect(Self.distinctColors(rep) > 8)
    }

    /// Every kind of step in one open run, with an open file change.
    @Test(arguments: [true, false])
    func openActivityGroup_draws(dark: Bool) async throws {
        let turn = UUID()
        let patch = "@@ -1,3 +1,4 @@\n <main>\n-  <h1>Hi</h1>\n+  <h1>Welcome</h1>\n+  <p>Start here.</p>\n </main>"
        let diff = FileDiff.fromUnifiedDiff(patch, path: "site/index.html", isPreview: false)
        let edit = ContentBlock.fileDiff(turnId: turn, callId: "w", diff: diff, position: .middle)
        let children = [
            ContentBlock.thinking(turnId: turn, index: 0, text: "Plan", isStreaming: false, duration: 3, position: .first),
            ContentBlock.toolCallGroup(
                turnId: turn,
                calls: [
                    Self.item("o1", "web_search", result: "{\"ok\":true}", duration: 1.1),
                    Self.item("o2", "shell_run", result: "{\"ok\":false,\"message\":\"exit 1\"}", duration: 2),
                ],
                position: .middle),
            edit,
            ContentBlock.pendingToolCall(
                turnId: turn, toolName: "file_read", argPreview: nil, argSize: 0, position: .last),
        ]
        var group: NativeActivityGroupView?
        let rep = try await Self.render("activity-open", dark: dark, height: 420) { root, theme in
            let view = NativeActivityGroupView()
            Self.pin(view, in: root, top: 16)
            view.configure(
                children: children, expandedIds: ["open", edit.id], width: Self.width, theme: theme,
                isStreaming: true, blockId: "open", sessionRedactions: [:], onToggleChild: { _ in }, onToggle: {},
                onHeightChanged: {})
            group = view
        }
        #expect(Self.distinctColors(rep) > 8)

        // One grid: steps share an icon column, a text edge and a row height,
        // and their glyphs stand on the group's own text edge.
        let view = try #require(group)
        let headers = Self.descendants(of: ActivityHeaderView.self, in: view)
        #expect(headers.count == 6)
        func edge(_ part: NSView) -> CGFloat { part.convert(part.bounds, to: view).minX }
        func title(_ header: ActivityHeaderView) -> NSView { header.isRunning ? header.shimmer : header.titleLabel }
        // Labels draw 2 pt inside their frames; alignment rects account for it.
        func textEdge(_ header: ActivityHeaderView) -> CGFloat {
            let part = title(header)
            return edge(part) + part.alignmentRectInsets.left
        }
        let steps = Array(headers.dropFirst())
        let icons = steps.map { edge($0.icon) }, titles = steps.map(textEdge)
        #expect((icons.max() ?? 0) - (icons.min() ?? 0) < 0.25, "icons start at \(icons)")
        #expect((titles.max() ?? 0) - (titles.min() ?? 0) < 0.25, "titles start at \(titles)")
        #expect(abs(icons[0] - textEdge(headers[0])) < 0.25, "steps start at \(icons[0])")
        for header in headers {
            #expect(abs(header.icon.frame.midY - title(header).frame.midY) <= 0.5)
        }
        #expect(Set(headers.map(\.frame.height)).count == 1)
        #expect(abs(view.frame.height - view.measuredHeight()) < 0.5)
    }

    /// Symbols have uneven margins, so what must line up is the ink.
    @Test(arguments: [
        "sparkles", "magnifyingglass", "folder.fill", "doc.text", "brain", "terminal.fill", "gearshape.fill", "globe",
        "square.and.pencil",
    ])
    func rowGlyphs_areCenteredByInk(symbol: String) throws {
        let side = ActivityRowMetrics.iconColumn
        let image = try #require(
            SymbolImageCache.centered(symbol, side: side, pointSize: ActivityRowMetrics.glyphSize, weight: .medium))
        #expect(image.size == NSSize(width: side, height: side))
        let scale: CGFloat = 4
        let pixels = Int(side * scale)
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        var xs: [Int] = [], ys: [Int] = []
        for x in 0 ..< pixels {
            for y in 0 ..< pixels where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.25 {
                xs.append(x)
                ys.append(y)
            }
        }
        func offset(_ values: [Int]) -> CGFloat {
            CGFloat((values.min() ?? 0) + (values.max() ?? 0) + 1) / 2 / scale - side / 2
        }
        #expect(!xs.isEmpty)
        #expect(abs(offset(xs)) <= 0.4, "\(symbol) is \(offset(xs)) pt off center")
        #expect(abs(offset(ys)) <= 0.4, "\(symbol) is \(offset(ys)) pt off center")
    }

    /// Memory use and token counts live in the tooltip; the row itself says
    /// one thing at a time.
    @Test
    func typingIndicator_showsOneStatusAndKeepsCountsInTheTooltip() {
        let typing = NativeTypingIndicatorView()
        let theme = CustomizableTheme.dark()
        typing.configure(theme: theme)
        typing.updateMemory(usedGB: 3.2, totalGB: 8)
        let label = Self.descendants(of: NSTextField.self, in: typing).first
        #expect(label?.isHidden == true)
        #expect(typing.toolTip?.contains("3.2 / 8 GB") == true)

        typing.updateMemory(usedGB: 4.6, totalGB: 8)
        #expect(typing.toolTip?.contains("4.6 / 8 GB") == true)

        typing.configure(theme: theme, phase: .finishing)
        #expect(label?.isHidden == false)
        #expect(label?.stringValue == L("Finishing up…"))
        #expect(typing.toolTip == nil)
    }

    private static func descendants<T: NSView>(of type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { sub in ((sub as? T).map { [$0] } ?? []) + descendants(of: type, in: sub) }
    }
}
