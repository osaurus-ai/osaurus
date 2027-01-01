//
//  UserMessageSelectionHighlightTests.swift
//  OsaurusCoreTests
//
//  Regression tests for issue #3979: mouse drag and double-click selections
//  inside user-sent chat messages must paint a visible highlight against the
//  user bubble surface in both Light and Dark themes, while preserving Cmd+C
//  copy, custom themes, and assistant message selection.
//

import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct UserMessageSelectionHighlightTests {

    private func makeContext(width: CGFloat, theme: any ThemeProtocol) -> CellRenderingContext {
        CellRenderingContext(
            width: width,
            agentName: "Osaurus",
            agentAvatar: nil,
            agentCustomAvatarPath: nil,
            isStreaming: false,
            lastAssistantTurnId: nil,
            theme: theme,
            expandedIds: [],
            onToggleExpand: { _ in }
        )
    }

    private func allSelectableTextViews(in root: NSView) -> [SelectableNSTextView] {
        var found: [SelectableNSTextView] = []
        if let tv = root as? SelectableNSTextView {
            found.append(tv)
        }
        for sub in root.subviews {
            found.append(contentsOf: allSelectableTextViews(in: sub))
        }
        return found
    }

    private func renderBitmap(of view: NSView) -> NSBitmapImageRep? {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private func differingPixelCount(
        between a: NSBitmapImageRep,
        and b: NSBitmapImageRep,
        channelTolerance: Int = 4
    ) -> Int {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh else { return -1 }
        var diff = 0
        for y in 0 ..< a.pixelsHigh {
            for x in 0 ..< a.pixelsWide {
                guard let ca = a.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                    let cb = b.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)
                else { continue }
                let dr = abs(Int((ca.redComponent * 255).rounded()) - Int((cb.redComponent * 255).rounded()))
                let dg = abs(Int((ca.greenComponent * 255).rounded()) - Int((cb.greenComponent * 255).rounded()))
                let db = abs(Int((ca.blueComponent * 255).rounded()) - Int((cb.blueComponent * 255).rounded()))
                if dr > channelTolerance || dg > channelTolerance || db > channelTolerance {
                    diff += 1
                }
            }
        }
        return diff
    }

    private func contrastRatio(of fill: NSColor, over surface: NSColor) -> Double? {
        guard let f = fill.usingColorSpace(.sRGB), let s = surface.usingColorSpace(.sRGB) else { return nil }
        let fRGB = ThemeRGB(
            r: Double(f.redComponent),
            g: Double(f.greenComponent),
            b: Double(f.blueComponent),
            a: Double(f.alphaComponent)
        )
        let sRGB = ThemeRGB(
            r: Double(s.redComponent),
            g: Double(s.greenComponent),
            b: Double(s.blueComponent),
            a: Double(s.alphaComponent)
        )
        let composited = fRGB.a < 1 ? ThemeColorMath.over(fRGB, sRGB) : fRGB
        return ThemeColorMath.contrast(composited, sRGB)
    }

    private func hostCell(
        block: ContentBlock,
        theme: any ThemeProtocol,
        width: CGFloat = 600,
        height: CGFloat = 240
    ) -> (window: NSWindow, cell: NativeMessageCellView, textView: SelectableNSTextView) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let cell = NativeMessageCellView(frame: NSRect(x: 0, y: 0, width: width, height: height - 40))
        window.contentView?.addSubview(cell)
        let context = makeContext(width: width, theme: theme)
        cell.configure(block: block, context: context)
        window.contentView?.layoutSubtreeIfNeeded()
        cell.layoutSubtreeIfNeeded()
        let tv = allSelectableTextViews(in: cell).first!
        return (window, cell, tv)
    }

    private func userBlock(text: String = "Hello world from a user message") -> ContentBlock {
        ContentBlock(
            id: "user-block-1",
            turnId: UUID(),
            kind: .userMessage(
                text: text,
                attachments: [],
                timestamp: Date(),
                responseTurnId: nil,
                envelope: nil,
                author: nil
            ),
            position: .only
        )
    }

    private func assistantBlock(text: String = "Hello world from an assistant reply") -> ContentBlock {
        ContentBlock(
            id: "assistant-block-1",
            turnId: UUID(),
            kind: .paragraph(index: 0, text: text, isStreaming: false, role: .assistant),
            position: .only
        )
    }

    private func defaultThemes() -> [(String, any ThemeProtocol)] {
        [
            ("dark", CustomizableTheme(config: .darkDefault, fontScale: 1.0)),
            ("light", CustomizableTheme(config: .lightDefault, fontScale: 1.0)),
        ]
    }

    @Test("Drag cross-selection paints visible pixels on user message in both Light and Dark themes")
    func userMessageDragSelectionHighlightIsVisible() throws {
        for (name, theme) in defaultThemes() {
            let (window, cell, tv) = hostCell(block: userBlock(), theme: theme)
            defer {
                ChatCrossSelection.shared.clear()
                window.close()
            }

            let selColor = try #require(tv.selectedTextAttributes[.backgroundColor] as? NSColor)
            let bubbleColor = NSColor(theme.chat.userBackground)
            let ratio = try #require(contrastRatio(of: selColor, over: bubbleColor))
            #expect(ratio >= 1.15, "\(name): selection background contrast over user bubble is only \(ratio)")

            let before = try #require(renderBitmap(of: cell))

            let tvFrame = tv.convert(tv.bounds, to: cell)
            let start = NSPoint(x: tvFrame.minX + 1, y: tvFrame.midY)
            let end = NSPoint(x: tvFrame.maxX - 1, y: tvFrame.midY)
            ChatCrossSelection.shared.updateSelection(in: cell, from: start, to: end)

            #expect(!ChatCrossSelection.shared.selectionString.isEmpty, "\(name): drag produced no logical selection")
            #expect((tv.crossSelectionRange?.length ?? 0) > 0, "\(name): crossSelectionRange was not set")

            let after = try #require(renderBitmap(of: cell))
            let changed = differingPixelCount(between: before, and: after)
            #expect(
                changed > 50,
                "\(name): user message drag selection changed only \(changed) pixels — highlight is invisible against user bubble"
            )
        }
    }

    @Test("Double-click native selection uses contrasting highlight on user message in Light and Dark themes")
    func userMessageDoubleClickSelectionHighlightIsVisible() throws {
        for (name, theme) in defaultThemes() {
            let (window, cell, tv) = hostCell(block: userBlock(), theme: theme)
            defer {
                ChatCrossSelection.shared.clear()
                window.close()
            }

            let selColor = try #require(tv.selectedTextAttributes[.backgroundColor] as? NSColor)
            let bubbleColor = NSColor(theme.chat.userBackground)
            let ratio = try #require(contrastRatio(of: selColor, over: bubbleColor))
            #expect(ratio >= 1.15, "\(name): native selectedTextAttributes contrast over user bubble is only \(ratio)")

            let before = try #require(renderBitmap(of: cell))

            window.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: 0, length: 5))
            tv.needsDisplay = true

            let after = try #require(renderBitmap(of: cell))
            let changed = differingPixelCount(between: before, and: after)
            #expect(
                changed > 20,
                "\(name): user message double-click selection changed only \(changed) pixels — highlight is invisible"
            )
        }
    }

    @Test("Multi-line and mixed-segment user messages propagate contrasting selection highlight to all text views")
    func mixedSegmentUserMessagePropagatesSelectionHighlight() throws {
        let markdown = "First paragraph in user bubble\n\n```swift\nlet x = 1\n```\n\nSecond paragraph in user bubble"
        for (name, theme) in defaultThemes() {
            let (window, cell, _) = hostCell(block: userBlock(text: markdown), theme: theme, height: 360)
            defer {
                ChatCrossSelection.shared.clear()
                window.close()
            }

            let textViews = allSelectableTextViews(in: cell)
            #expect(textViews.count >= 2, "\(name): expected multiple SelectableNSTextView segments")
            let bubbleColor = NSColor(theme.chat.userBackground)
            for tv in textViews {
                let selColor = try #require(tv.selectedTextAttributes[.backgroundColor] as? NSColor)
                let ratio = try #require(contrastRatio(of: selColor, over: bubbleColor))
                #expect(ratio >= 1.15, "\(name): nested user text view selection contrast is only \(ratio)")
            }
        }
    }

    @Test("resolvedSelectionBackground falls back only when selection blends into backdrop")
    func resolvedSelectionBackgroundBehavior() throws {
        for (name, theme) in defaultThemes() {
            // Without backdrop, preserves theme.selection.background.
            let noBackdrop = NativeMarkdownView.resolvedSelectionBackground(theme: theme, backdrop: nil)
            #expect(noBackdrop == NSColor(theme.selection.background), "\(name): no backdrop should keep theme selection")

            // Against user bubble where raw selection.background equals userBackground, resolves to contrasting color.
            let bubble = NSColor(theme.chat.userBackground)
            let resolved = NativeMarkdownView.resolvedSelectionBackground(theme: theme, backdrop: bubble)
            let ratio = try #require(contrastRatio(of: resolved, over: bubble))
            #expect(ratio >= 1.15, "\(name): resolved selection contrast over user bubble is only \(ratio)")

            // Against a strongly contrasting backdrop, keeps theme.selection.background.
            let opposite = NSColor(theme.text.primary)
            let kept = NativeMarkdownView.resolvedSelectionBackground(theme: theme, backdrop: opposite)
            #expect(kept == NSColor(theme.selection.background), "\(name): contrasting backdrop should keep theme selection")
        }
    }

    @Test("Assistant message drag and double-click selections paint visible pixels (control)")
    func assistantMessageSelectionHighlightIsVisible() throws {
        for (name, theme) in defaultThemes() {
            let (window, cell, tv) = hostCell(block: assistantBlock(), theme: theme)
            defer {
                ChatCrossSelection.shared.clear()
                window.close()
            }

            let before = try #require(renderBitmap(of: cell))

            let tvFrame = tv.convert(tv.bounds, to: cell)
            let start = NSPoint(x: tvFrame.minX + 1, y: tvFrame.midY)
            let end = NSPoint(x: tvFrame.maxX - 1, y: tvFrame.midY)
            ChatCrossSelection.shared.updateSelection(in: cell, from: start, to: end)

            let afterDrag = try #require(renderBitmap(of: cell))
            let dragChanged = differingPixelCount(between: before, and: afterDrag)
            #expect(dragChanged > 50, "\(name): assistant drag selection changed only \(dragChanged) pixels")

            ChatCrossSelection.shared.clear()
            window.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: 0, length: 5))
            tv.needsDisplay = true

            let afterDoubleClick = try #require(renderBitmap(of: cell))
            let dblChanged = differingPixelCount(between: before, and: afterDoubleClick)
            #expect(
                dblChanged > 20,
                "\(name): assistant double-click selection changed only \(dblChanged) pixels"
            )
        }
    }
}
