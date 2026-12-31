//
//  SlackPongTests.swift
//  osaurusTests
//
//  URLSession may call a ping's pong handler more than once.
//

import Foundation
import Testing

@testable import OsaurusCore

struct SlackPongTests {
    private struct Dropped: Error {}

    /// APPLE-MACOS-51X: the second call trapped in `CheckedContinuation`.
    @Test func aPongFollowedByADroppedConnection_countsAsAnswered() async throws {
        try await URLSessionSlackSocketModeWebSocket.awaitPong { handler in
            handler(nil)
            handler(Dropped())
        }
    }

    @Test func aRepeatedFailure_throwsOnce() async {
        await #expect(throws: Dropped.self) {
            try await URLSessionSlackSocketModeWebSocket.awaitPong { handler in
                handler(Dropped())
                handler(Dropped())
            }
        }
    }
}
