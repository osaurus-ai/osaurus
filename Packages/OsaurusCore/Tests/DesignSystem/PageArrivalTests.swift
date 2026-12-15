//
//  PageArrivalTests.swift
//  osaurusTests
//
//  `pageArrival()` lands a page fully drawn: entrance fades a page starts
//  on appear, implicit or explicit, finish at once. The unguarded control
//  proves the harness sees an entrance still in flight.
//

import AppKit
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct PageArrivalTests {
    private struct ImplicitEntrance: View {
        @State private var shown = false
        var body: some View {
            Color.black.frame(width: 40, height: 40)
                .opacity(shown ? 1 : 0)
                .animation(.linear(duration: 3).delay(0.05), value: shown)
                .onAppear { shown = true }
        }
    }

    private struct ExplicitEntrance: View {
        @State private var shown = false
        var body: some View {
            Color.black.frame(width: 40, height: 40)
                .opacity(shown ? 1 : 0)
                .onAppear { withAnimation(.linear(duration: 3)) { shown = true } }
        }
    }

    private struct Page: View {
        let guarded: Bool
        var body: some View {
            let squares = HStack(spacing: 20) {
                ImplicitEntrance()
                ExplicitEntrance()
            }
            .padding(20)
            .background(Color.white)
            if guarded { squares.pageArrival() } else { squares }
        }
    }

    /// Brightness at the centers of the implicit and explicit squares,
    /// 0.3s after the page mounts.
    private func brightness(guarded: Bool) async throws -> (implicit: CGFloat, explicit: CGFloat) {
        let host = NSHostingView(rootView: Page(guarded: guarded))
        host.frame = NSRect(x: 0, y: 0, width: 140, height: 80)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(300))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / host.bounds.width
        func sample(_ x: CGFloat) -> CGFloat {
            rep.colorAt(x: Int(x * scale), y: Int(40 * scale))?.usingColorSpace(.deviceRGB)?.brightnessComponent ?? -1
        }
        return (sample(40), sample(100))
    }

    @Test func unguardedEntranceIsStillFadingIn() async throws {
        let b = try await brightness(guarded: false)
        #expect(b.implicit > 0.5)
        #expect(b.explicit > 0.5)
    }

    @Test func pageArrivalDrawsEntranceAtOnce() async throws {
        let b = try await brightness(guarded: true)
        #expect(b.implicit < 0.1)
        #expect(b.explicit < 0.1)
    }
}
