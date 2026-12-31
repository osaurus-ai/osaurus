//
//  TurningRingTests.swift
//  osaurusTests
//

import AppKit
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite("Turning ring")
struct TurningRingTests {
    private static let side: CGFloat = 40
    private static let stops: [Gradient.Stop] = [
        .init(color: Color(.sRGB, red: 1, green: 0, blue: 0), location: 0),
        .init(color: Color(.sRGB, red: 0, green: 0, blue: 1), location: 1),
    ]

    private func ring(period: TimeInterval = 1.1) -> TurningRingView {
        let view = TurningRingView(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        view.apply(stops: Self.stops, outline: RoundedRectangle(cornerRadius: 12), lineWidth: 6, period: period)
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func window(_ view: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 80, height: 80), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        return window
    }

    /// Red and blue at the middle of each side's stroke: right, bottom, left, top.
    private func samples(_ draw: (CGContext) -> Void) throws -> [(Int, Int)] {
        let n = Int(Self.side) * 2
        let context = try #require(
            CGContext(
                data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        // Top left origin, two pixels a point.
        context.translateBy(x: 0, y: CGFloat(n))
        context.scaleBy(x: 2, y: -2)
        draw(context)
        let data = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        // A little past each middle, off the seam where the last color meets the first.
        return [(n - 3, n / 2 + 8), (n / 2 - 8, n - 3), (2, n / 2 - 8), (n / 2 + 8, 2)].map { x, y in
            (Int(data[(y * n + x) * 4]), Int(data[(y * n + x) * 4 + 2]))
        }
    }

    @Test func startsAtTheRightAndRunsClockwiseLikeTheSwiftUIGradient() throws {
        let view = ring()
        let layer = try #require(view.layer)
        let ours = try samples { layer.render(in: $0) }
        let old = RoundedRectangle(cornerRadius: 12)
            .stroke(
                AngularGradient(stops: Self.stops, center: .center, startAngle: .zero, endAngle: .degrees(360)),
                lineWidth: 6)
            .frame(width: Self.side, height: Self.side)
        let renderer = ImageRenderer(content: old)
        let theirs = try samples { context in renderer.render { _, draw in
            // SwiftUI draws with the origin at the bottom left.
            context.translateBy(x: 0, y: Self.side)
            context.scaleBy(x: 1, y: -1)
            draw(context)
        } }
        for (a, b) in zip(ours, theirs) {
            #expect(abs(a.0 - b.0) < 24 && abs(a.1 - b.1) < 24, "ours \(ours), SwiftUI \(theirs)")
        }
    }

    @Test func coreAnimationTurnsItOnceItIsInAWindowAndAnUpdateKeepsTheTurn() throws {
        let view = ring()
        #expect(view.gradient.animation(forKey: TurningRingView.turnKey) == nil)
        let window = window(view)
        defer { window.close() }
        let turn = try #require(view.gradient.animation(forKey: TurningRingView.turnKey) as? CABasicAnimation)
        #expect(turn.repeatCount == .infinity)
        #expect(turn.duration == 1.1)
        view.apply(stops: Self.stops, outline: RoundedRectangle(cornerRadius: 12), lineWidth: 6, period: 1.1)
        let kept = try #require(view.gradient.animation(forKey: TurningRingView.turnKey))
        #expect(kept.timeOffset == turn.timeOffset)
    }
}
