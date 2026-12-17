//
//  TurnWatchTests.swift
//  OsaurusCoreTests
//
//  An automation turn is stopped with a named reason when it stalls, runs
//  too long, or waits on a question nobody answers; waits and sleep are
//  not run time.
//

import Foundation
import Testing

@testable import OsaurusCore

struct TurnWatchTests {
    private static let start = Date(timeIntervalSince1970: 1_000_000)

    /// Feeds the same snapshot every poll for `seconds`.
    private static func run(
        _ watch: inout TurnWatch, _ snapshot: TurnWatch.Snapshot, from: Date, for seconds: TimeInterval
    ) -> (TurnWatch.Verdict, Date) {
        var now = from
        while now.timeIntervalSince(from) < seconds {
            now = now.addingTimeInterval(TurnWatch.pollSeconds)
            let verdict = watch.observe(snapshot, at: now)
            if verdict != .fine { return (verdict, now) }
        }
        return (.fine, now)
    }

    @Test func aRunThatNeverProducesAnythingStallsBeforeOutput() {
        var watch = TurnWatch(now: Self.start)
        let quiet = TurnWatch.Snapshot(status: .running)
        let (verdict, at) = Self.run(&watch, quiet, from: Self.start, for: TurnWatch.stallLimit + 60)
        #expect(verdict == .stalled(phase: "no_output"))
        #expect(at.timeIntervalSince(Self.start) <= TurnWatch.stallLimit + TurnWatch.pollSeconds * 2)
        #expect(verdict.reason == "turn_stalled")
        #expect(verdict.failure?.errorType == "TurnWatch.stalled.no_output")
    }

    @Test func progressARunningToolOrAModelLoadKeepTheRunAlive() {
        var watch = TurnWatch(now: Self.start)
        var now = Self.start
        var snapshot = TurnWatch.Snapshot(status: .running, hasOutput: true)
        for step in 0..<Int(TurnWatch.stallLimit * 2 / TurnWatch.pollSeconds) {
            now = now.addingTimeInterval(TurnWatch.pollSeconds)
            snapshot.progress.tokensOut = step
            #expect(watch.observe(snapshot, at: now) == .fine)
        }
        var tool = TurnWatch.Snapshot(status: .running, hasOutput: true, toolRunning: true)
        tool.progress.tokensOut = -1
        let toolRun = Self.run(&watch, tool, from: now, for: TurnWatch.stallLimit * 2)
        #expect(toolRun.0 == .fine)
        let loading = TurnWatch.Snapshot(status: .running, loadingModel: true)
        #expect(Self.run(&watch, loading, from: toolRun.1, for: TurnWatch.stallLimit * 2).0 == .fine)
    }

    @Test func aBusyRunStillEndsAtTheActiveLimit() {
        var watch = TurnWatch(now: Self.start)
        let tool = TurnWatch.Snapshot(status: .running, hasOutput: true, toolRunning: true)
        #expect(Self.run(&watch, tool, from: Self.start, for: TurnWatch.activeLimit + 60).0 == .timedOut)
    }

    @Test func waitingOnAPersonIsNotRunTimeButIsBounded() {
        var watch = TurnWatch(now: Self.start)
        let approval = TurnWatch.Snapshot(status: .waitingForInput)
        let (verdict, at) = Self.run(&watch, approval, from: Self.start, for: TurnWatch.personWaitLimit + 60)
        #expect(verdict == .unanswered(waitingOn: "approval"))
        #expect(verdict.reason == "approval_unanswered")
        #expect(at.timeIntervalSince(Self.start) >= TurnWatch.personWaitLimit)

        var answered = TurnWatch(now: Self.start)
        let shortWait = Self.run(&answered, approval, from: Self.start, for: TurnWatch.stallLimit * 2)
        #expect(shortWait.0 == .fine)
        let quiet = TurnWatch.Snapshot(status: .running, hasOutput: true)
        let (afterWait, stalledAt) = Self.run(&answered, quiet, from: shortWait.1, for: TurnWatch.stallLimit + 60)
        #expect(afterWait == .stalled(phase: "mid_run"))
        #expect(stalledAt.timeIntervalSince(shortWait.1) >= TurnWatch.stallLimit, "the wait did not count toward the stall")

        let clarify = TurnWatch.Snapshot(status: .waitingForInput, waitingOn: "clarify")
        var asked = TurnWatch(now: Self.start)
        #expect(
            Self.run(&asked, clarify, from: Self.start, for: TurnWatch.personWaitLimit + 60).0.reason
                == "input_unanswered")
    }

    @Test func aGapFromSleepCountsAsNothing() {
        var watch = TurnWatch(now: Self.start)
        let quiet = TurnWatch.Snapshot(status: .running)
        let woke = Self.start.addingTimeInterval(8 * 60 * 60)
        #expect(watch.observe(quiet, at: woke) == .fine)
        let (verdict, at) = Self.run(&watch, quiet, from: woke, for: TurnWatch.stallLimit + 60)
        #expect(verdict == .stalled(phase: "no_output"))
        #expect(at.timeIntervalSince(woke) >= TurnWatch.stallLimit)
    }

    @Test func queuedTimeIsNotAStall() {
        var watch = TurnWatch(now: Self.start)
        let queued = TurnWatch.Snapshot(status: .queued)
        #expect(Self.run(&watch, queued, from: Self.start, for: TurnWatch.stallLimit * 3).0 == .fine)
    }
}
