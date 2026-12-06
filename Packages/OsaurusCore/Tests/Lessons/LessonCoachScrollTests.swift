//
//  LessonCoachScrollTests.swift
//  osaurusTests
//
//  A target below the fold of a SwiftUI scroll view reads as hidden, so the
//  Lessons window points at Show Me, and Show Me scrolls it into sight.
//

import AppKit
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct LessonCoachScrollTests {
    @Test func aTargetBelowTheFold_readsAsHidden_untilItIsScrolledIntoView() throws {
        let content = ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: 1200)
                Color.gray.frame(width: 120, height: 60)
                    .lessonCoachTarget("test.target", isHeld: true, radius: 8)
                Color.clear.frame(height: 600)
            }
            .frame(maxWidth: .infinity)
        }
        .frame(width: 300, height: 400)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        settle(host)

        let locator = try #require(Self.locator(in: host))
        #expect(locator.shownRect.isEmpty, "starts below the fold")

        #expect(locator.scrollIntoView(animated: false))
        settle(host)
        #expect(locator.shownRect.height >= locator.bounds.height - 1, "now in full view")
        #expect(!locator.scrollIntoView(animated: false), "already in view: nothing to scroll")
    }

    private func settle(_ host: NSView) {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private static func locator(in view: NSView) -> LessonAnchorLocatorView? {
        if let found = view as? LessonAnchorLocatorView { return found }
        for subview in view.subviews {
            if let found = locator(in: subview) { return found }
        }
        return nil
    }
}
