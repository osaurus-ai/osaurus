//
//  PromptHostRoutingTests.swift
//  osaurus
//

import Foundation
import Testing

@testable import OsaurusCore

struct PromptHostRoutingTests {
    private let owner = UUID()
    private let other = UUID()
    private let ownerWindow = UUID()
    private let otherWindow = UUID()

    private func windows(ownerActive: Bool) -> [PromptHostRouting.Window] {
        [
            .init(id: otherWindow, activeSessionId: other, heldSessionIds: [other]),
            .init(
                id: ownerWindow,
                activeSessionId: ownerActive ? owner : other,
                heldSessionIds: [owner, other]
            ),
        ]
    }

    @Test
    func ownerWindowShowsPromptWhenItsChatIsActive() {
        let host = PromptHostRouting.hostWindowId(
            owner: owner, windows: windows(ownerActive: true), lastFocusedWindowId: otherWindow)
        #expect(host == ownerWindow)
    }

    @Test
    func backgroundTabWaitsAndNoOtherWindowShowsIt() {
        let host = PromptHostRouting.hostWindowId(
            owner: owner, windows: windows(ownerActive: false), lastFocusedWindowId: otherWindow)
        #expect(host == nil)
    }

    @Test
    func unownedPromptGoesToLastFocusedWindow() {
        let host = PromptHostRouting.hostWindowId(
            owner: nil, windows: windows(ownerActive: true), lastFocusedWindowId: otherWindow)
        #expect(host == otherWindow)
    }

    @Test
    func ownerNotOpenAnywhereFallsBackToLastFocusedWindow() {
        let host = PromptHostRouting.hostWindowId(
            owner: UUID(), windows: windows(ownerActive: true), lastFocusedWindowId: ownerWindow)
        #expect(host == ownerWindow)
    }

    @Test
    func noFocusedWindowStillPicksExactlyOne() {
        let all = windows(ownerActive: true)
        let host = PromptHostRouting.hostWindowId(owner: nil, windows: all, lastFocusedWindowId: UUID())
        #expect(host != nil)
        #expect(host == PromptHostRouting.hostWindowId(owner: nil, windows: all.reversed(), lastFocusedWindowId: nil))
    }

    @Test
    func noWindowsMeansNoHost() {
        #expect(PromptHostRouting.hostWindowId(owner: owner, windows: [], lastFocusedWindowId: nil) == nil)
    }
}
