//
//  BrowserRunQueueTests.swift
//  OsaurusCore — Native Browser Use
//
//  One run drives an agent's page at a time: later runs wait their turn in
//  order, a stopped run leaves the queue, and who can answer a run's
//  questions is read from the context it started in. No WebKit needed.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct BrowserRunQueueTests {
    private final class Order: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []

        func append(_ item: String) {
            lock.lock()
            items.append(item)
            lock.unlock()
        }

        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    private final class Flag: @unchecked Sendable {
        var isOn = false
    }

    private func eventually(_ condition: () -> Bool) async {
        for _ in 0 ..< 100 where !condition() {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @Test func runsOfOneAgentTakeTheBrowserInTheOrderTheyAsked() async throws {
        let manager = BrowserSessionManager.shared
        let agent = UUID()
        let order = Order()
        let first = try #require(await manager.acquireRun(for: agent))
        order.append("first")

        let queued = Flag()
        let second = Task { @MainActor in
            let lease = await manager.acquireRun(for: agent, onQueued: { queued.isOn = true })
            order.append("second")
            return lease
        }
        await eventually { queued.isOn }
        #expect(queued.isOn, "the second run is told it waits")
        let third = Task { @MainActor in
            let lease = await manager.acquireRun(for: agent)
            order.append("third")
            return lease
        }
        await eventually { manager.queuedRunCount(for: agent) == 2 }
        #expect(manager.queuedRunCount(for: agent) == 2)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(order.all == ["first"], "nothing else runs while the first has the browser")

        manager.releaseRun(first, for: agent)
        let secondLease = try #require(await second.value)
        #expect(order.all == ["first", "second"])
        manager.releaseRun(secondLease, for: agent)
        let thirdLease = try #require(await third.value)
        #expect(order.all == ["first", "second", "third"])
        manager.releaseRun(thirdLease, for: agent)
        #expect(manager.queuedRunCount(for: agent) == 0)
    }

    @Test func anotherAgentsRunDoesNotWait() async throws {
        let manager = BrowserSessionManager.shared
        let busyAgent = UUID()
        let busy = try #require(await manager.acquireRun(for: busyAgent))
        let other = UUID()
        let lease = try #require(await manager.acquireRun(for: other))
        manager.releaseRun(lease, for: other)
        manager.releaseRun(busy, for: busyAgent)
    }

    @Test func aRunStoppedWhileQueuedLeavesTheQueue() async throws {
        let manager = BrowserSessionManager.shared
        let agent = UUID()
        let holder = try #require(await manager.acquireRun(for: agent))
        let stop = Flag()
        let stopped = Task { @MainActor in
            await manager.acquireRun(for: agent, isInterrupted: { stop.isOn })
        }
        await eventually { manager.queuedRunCount(for: agent) == 1 }
        stop.isOn = true
        #expect(await stopped.value == nil)
        #expect(manager.queuedRunCount(for: agent) == 0)

        manager.releaseRun(holder, for: agent)
        let next = try #require(await manager.acquireRun(for: agent), "the browser is free again")
        manager.releaseRun(next, for: agent)
    }

    @Test func aReleasedLeaseIsReleasedOnce() async throws {
        let manager = BrowserSessionManager.shared
        let agent = UUID()
        let lease = try #require(await manager.acquireRun(for: agent))
        manager.releaseRun(lease, for: agent)
        manager.releaseRun(lease, for: agent)
        let next = try #require(await manager.acquireRun(for: agent))
        manager.releaseRun(next, for: agent)
    }
}

struct BrowserAnswererTests {
    @Test func aChatTurnHasSomeoneAtTheMac() {
        #expect(BrowserAnswerer.current == .present)
    }

    @Test func backgroundAndUnattendedRunsAskWithoutPullingTheWindowForward() {
        ChatExecutionContext.$currentBackgroundId.withValue(UUID()) {
            #expect(BrowserAnswerer.current == .away)
        }
        ChatExecutionContext.$isUnattendedDispatch.withValue(true) {
            #expect(BrowserAnswerer.current == .away)
        }
    }

    @Test func headlessAndUnreviewedExternalRunsHaveNobody() {
        ChatExecutionContext.$denyUnapprovedToolPrompts.withValue(true) {
            #expect(BrowserAnswerer.current == .nobody)
        }
        ChatExecutionContext.$isExternalSurface.withValue(true) {
            #expect(BrowserAnswerer.current == .nobody)
        }
    }
}
