//
//  ComputerUseLoopRunTests.swift
//  OsaurusCoreTests — Computer Use
//
//  End-to-end `ComputerUseLoop.run` coverage WITHOUT a live model, using the
//  injectable `AgentStepProvider` seam + `MockMacDriver`. These pin the loop's
//  control flow — the termination + recovery policy the production run depends
//  on — deterministically:
//   • terminal verbs (done / give_up),
//   • the max-steps cap,
//   • the consecutive-invalid re-ask budget (malformed shape AND no tool call),
//   • reobserve → dead-end,
//   • cancellation via `InterruptToken`,
//   • gate confirm-decline (action is NOT executed), and
//   • a provider recovering from a rejection using the transcript feedback.
//

import Foundation
import XCTest

@testable import OsaurusCore

/// Trips Stop as soon as the first action has been posted.
private struct InterruptingPresenter: ComputerUsePresenting {
    let token: InterruptToken
    func begin(goal: String) async {}
    func targetChanged(_ target: ComputerUsePresenceTarget?) async {}
    func willAct(_ act: ComputerUsePresenceAct) async {}
    func didAct() async { token.interrupt() }
    func confirmPending(_ pending: Bool) async {}
    func heartbeat() async {}
    func end(_ outcome: RunOutcome) async {}
}

/// The latest tool result each model step was shown, by step index.
private actor ToolResultRecorder {
    var results: [Int: String] = [:]
    func record(step: Int, result: String?) { results[step] = result }
}

final class ComputerUseLoopRunTests: XCTestCase {

    // MARK: - Fixtures

    private func el(_ id: String, _ role: String, _ label: String?, value: String? = nil) -> CUElement {
        CUElement(id: id, role: role, label: label, value: value)
    }

    /// A driver with one focused app (so `currentPid` is non-nil from the
    /// start) serving a single steady-state snapshot.
    private func driver(_ elements: [CUElement], pid: Int32 = 4242) -> MockMacDriver {
        driver(sequence: [elements], pid: pid)
    }

    /// A driver serving the given element sets in capture order (the last one
    /// repeats), so a test can make the verify capture after an act differ
    /// from the initial perceive — i.e. a "view changed" signal.
    private func driver(sequence: [[CUElement]], pid: Int32 = 4242) -> MockMacDriver {
        let snaps = sequence.enumerated().map { index, elements in
            CUSnapshot(
                snapshotId: index + 1,
                pid: pid,
                app: "Demo",
                focusedWindow: "Main",
                tier: .ax,
                truncated: false,
                windows: [CUWindowSummary(id: 1, title: "Main", focused: true, x: 0, y: 0, w: 800, h: 600)],
                elements: elements,
                image: nil
            )
        }
        return MockMacDriver(
            activeWindow: CUActiveWindow(pid: pid, app: "Demo", title: "Main", x: 0, y: 0, w: 800, h: 600),
            snapshots: [pid: snaps]
        )
    }

    private func run(
        _ driver: MockMacDriver,
        provider: @escaping AgentStepProvider,
        gate: ComputerUseGating = HardwiredGate(),
        confirm: @escaping @Sendable (ActionPreview) async -> Bool = { _ in true },
        interrupt: InterruptToken = InterruptToken(),
        limits: RunLimits = RunLimits(wallClockSeconds: 30)
    ) async -> ComputerUseRunResult {
        await ComputerUseLoop.run(
            goal: "test goal",
            modelId: "test-model",
            driver: driver,
            gate: gate,
            feed: SubagentFeed(toolCallId: "t", kindId: "computer_use", title: "test goal"),
            interrupt: interrupt,
            confirm: confirm,
            limits: limits,
            sessionId: "cu-test",
            nextAction: provider
        )
    }

    // MARK: - Terminal verbs

    func testClickThenDoneSucceeds() async {
        // The verify capture after the click shows a changed view (a sheet
        // appeared), so `done` has evidence behind it.
        let d = driver(sequence: [
            [el("go", "button", "Go")],
            [el("go", "button", "Go"), el("ok", "button", "OK")],
        ])
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .click, target: AgentTarget(mark: 1), note: "click go"),
                AgentAction(verb: .done, reason: "all done"),
            ])
        )
        XCTAssertTrue(result.outcome.isSuccess, "Expected done; got \(result.outcome)")
        let clicks = await d.elementActions
        XCTAssertEqual(clicks.count, 1, "The click should have been executed exactly once")
        XCTAssertGreaterThanOrEqual(result.metrics.actsAttempted, 1)
        XCTAssertEqual(result.metrics.verifyChanged, 1)
        XCTAssertEqual(result.metrics.unverifiedActs, 0)
    }

    // MARK: - Done needs evidence

    /// Synthesized input is fire-and-forget: a click whose verify capture
    /// shows no change is unproven. The loop tells the model so, gives it one
    /// challenge to look again, and a second unproven `done` ends as gaveUp —
    /// never as success.
    func testDoneWithoutVerifiedChangeIsChallengedThenGivesUp() async {
        let d = driver([el("go", "button", "Go")])  // static view: nothing ever changes
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .click, target: AgentTarget(mark: 1), note: "click go"),
                AgentAction(verb: .done, reason: "clicked it"),
                AgentAction(verb: .done, reason: "really, clicked it"),
            ])
        )
        guard case .gaveUp(let reason) = result.outcome else {
            return XCTFail("An unverified done must not be reported as success; got \(result.outcome)")
        }
        XCTAssertTrue(reason.contains("could not be verified"), "got: \(reason)")
        XCTAssertEqual(result.metrics.actsAttempted, 1)
        XCTAssertEqual(result.metrics.verifyChanged, 0)
        XCTAssertEqual(result.metrics.unverifiedActs, 1, "The posted-but-unchanged click is counted")
    }

    /// A late-rendering app: the verify capture right after the click is
    /// unchanged, but the `observe` the challenge prompts shows the change.
    /// That late evidence is enough for the second `done`.
    func testDoneAfterLateObservedChangeSucceeds() async {
        let d = driver(sequence: [
            [el("go", "button", "Go")],  // initial perceive
            [el("go", "button", "Go")],  // verify after click: unchanged yet
            [el("go", "button", "Go"), el("ok", "button", "OK")],  // observe: rendered
        ])
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .click, target: AgentTarget(mark: 1), note: "click go"),
                AgentAction(verb: .done, reason: "clicked it"),
                AgentAction(verb: .observe, note: "check"),
                AgentAction(verb: .done, reason: "the sheet is up"),
            ])
        )
        XCTAssertTrue(result.outcome.isSuccess, "Late-observed change should satisfy done; got \(result.outcome)")
        XCTAssertEqual(result.metrics.unverifiedActs, 1)
    }

    /// A run that never acted (pure read task) is not subject to the gate.
    func testObserveOnlyDoneIsNotChallenged() async {
        let d = driver([el("title", "statictext", "Report")])
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .observe, note: "read it"),
                AgentAction(verb: .done, reason: "The report title is Report."),
            ])
        )
        XCTAssertTrue(result.outcome.isSuccess, "got \(result.outcome)")
    }

    /// Eval seam: scripted scenarios that only exercise gate/parse contracts
    /// can switch the completion-evidence gate off.
    func testRequireVerifiedChangeKnobOffAcceptsUnverifiedDone() async {
        let d = driver([el("go", "button", "Go")])
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .click, target: AgentTarget(mark: 1), note: "click go"),
                AgentAction(verb: .done, reason: "clicked"),
            ]),
            limits: RunLimits(wallClockSeconds: 30, requireVerifiedChangeForDone: false)
        )
        XCTAssertTrue(result.outcome.isSuccess, "got \(result.outcome)")
    }

    /// The verify tool-result must not call a posted-but-unobserved input a
    /// success; the model reads that wording as "it worked".
    func testUnverifiedActIsReportedHonestlyToTheModel() async {
        let d = driver([el("go", "button", "Go")])
        let recorder = ModelStepInputRecorder()
        let result = await run(
            d,
            provider: { input in
                let calls = await recorder.record(input)
                if calls == 1 {
                    return ModelActionCall(
                        id: "c1",
                        arguments: AgentAction(verb: .click, target: AgentTarget(mark: 1)).argumentsJSON()
                    )
                }
                return ModelActionCall(
                    id: "c\(calls)",
                    arguments: AgentAction(verb: .giveUp, reason: "stop").argumentsJSON()
                )
            }
        )
        guard case .gaveUp = result.outcome else { return XCTFail("got \(result.outcome)") }
        let inputs = await recorder.inputs
        let toolResults = inputs.flatMap { $0.transcript.filter { $0.role == "tool" }.map(\.text) }
        XCTAssertTrue(
            toolResults.contains { $0.contains("Input was posted") },
            "Expected the honest posted-but-unverified wording; got \(toolResults)"
        )
        XCTAssertFalse(toolResults.contains { $0.contains("Action succeeded") })
    }

    /// App hints join the leading system message; Qwen3.5-family templates
    /// raise "System message must be at the beginning" on any other.
    func testAppGuidanceStaysInTheLeadingSystemMessage() async {
        let d = driver([el("go", "button", "Go")])
        let recorder = ModelStepInputRecorder()
        _ = await run(
            d,
            provider: { input in
                let calls = await recorder.record(input)
                return ModelActionCall(
                    id: "c\(calls)",
                    arguments: AgentAction(verb: .giveUp, reason: "stop").argumentsJSON()
                )
            }
        )
        let inputs = await recorder.inputs
        XCTAssertFalse(inputs.isEmpty)
        for input in inputs {
            let roles = input.transcript.map(\.role)
            XCTAssertEqual(roles.first, "system")
            XCTAssertEqual(roles.filter { $0 == "system" }.count, 1, "roles: \(roles)")
        }
        XCTAssertTrue(inputs.first?.transcript.first?.text.contains("Hints for Demo:") == true)
    }

    /// No surface can render the confirm card: the gated action fails fast
    /// with the typed reason and the run ends as gaveUp instead of parking on
    /// the card until the wall clock.
    func testConfirmUnavailableFailsFastWithReason() async {
        let d = driver([el("send", "button", "Send")])
        let result = await ComputerUseLoop.run(
            goal: "test goal",
            modelId: "test-model",
            driver: d,
            gate: AlwaysConfirmGate(),
            feed: SubagentFeed(toolCallId: "t", kindId: "computer_use", title: "test goal"),
            interrupt: InterruptToken(),
            confirm: { _ in
                XCTFail("confirm must not be awaited when no presenter exists")
                return true
            },
            confirmUnavailable: { "no chat window is open to show the approval card" },
            targetApp: "Mail",
            limits: RunLimits(wallClockSeconds: 30),
            sessionId: "cu-test",
            nextAction: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .click, target: AgentTarget(mark: 1), note: "send"),
                AgentAction(verb: .done, reason: "sent"),
            ])
        )
        guard case .gaveUp(let reason) = result.outcome else {
            return XCTFail("Expected fail-fast gaveUp; got \(result.outcome)")
        }
        XCTAssertTrue(reason.contains("no chat window is open"), "got: \(reason)")
        XCTAssertEqual(result.metrics.confirmsUnpresentable, 1)
        XCTAssertEqual(result.metrics.confirmsRequested, 0)
        let clicks = await d.elementActions
        XCTAssertTrue(clicks.isEmpty, "The gated action must not run")
        let opens = await d.openCalls
        XCTAssertTrue(opens.isEmpty, "The gated open must not run")
    }

    // MARK: - Target app

    /// A named app is opened in the background before the first perceive,
    /// and the run works in it rather than in whatever is in front.
    func testNamedAppIsOpenedBehindAndTargeted() async {
        let pid: Int32 = 5150
        func calculator(_ id: Int, display: String) -> CUSnapshot {
            CUSnapshot(
                snapshotId: id, pid: pid, app: "Calculator", focusedWindow: "Calculator", tier: .ax,
                truncated: false,
                windows: [CUWindowSummary(id: 1, title: "Calculator", focused: true, x: 0, y: 0, w: 300, h: 400)],
                elements: [el("seven", "button", "7"), el("display", "statictext", "Display", value: display)],
                image: nil
            )
        }
        let before = calculator(1, display: "0")
        let after = calculator(2, display: "7")
        let d = MockMacDriver(
            availability: MacDriverAvailability(accessibility: true, screenRecording: true, skyLight: true),
            apps: [CUAppListing(pid: pid, bundleId: "com.apple.calculator", name: "Calculator", active: false, hidden: false)],
            activeWindow: CUActiveWindow(pid: 999, app: "Google Chrome", title: "Inbox", x: 0, y: 0, w: 800, h: 600),
            snapshots: [pid: [before, before, after]]
        )
        let takeoverAsked = TakeoverAskCounter()
        let result = await ComputerUseLoop.run(
            goal: "Press 7",
            modelId: "test-model",
            driver: d,
            gate: ComputerUseGate(policy: AutonomyPolicy(globalPreset: .autonomous, allowlist: ["Calculator"])),
            feed: SubagentFeed(toolCallId: "t", kindId: "computer_use", title: "Press 7"),
            interrupt: InterruptToken(),
            confirm: { _ in true },
            targetApp: "Calculator",
            confirmTakeover: { _ in
                await takeoverAsked.increment()
                return true
            },
            limits: RunLimits(wallClockSeconds: 30),
            sessionId: "cu-test",
            nextAction: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .click, target: AgentTarget(mark: 1), note: "7"),
                AgentAction(verb: .done, reason: "pressed"),
            ])
        )
        XCTAssertTrue(result.outcome.isSuccess, "got \(result.outcome)")
        let opens = await d.openCalls
        XCTAssertEqual(opens.map(\.identifier), ["Calculator"])
        XCTAssertEqual(opens.first?.background, true, "The target must open behind the user's work")
        let clicks = await d.elementActions
        guard case .click(let id, _, _)? = clicks.first, clicks.count == 1 else {
            return XCTFail("Expected one click; got \(clicks)")
        }
        XCTAssertEqual(id, "seven", "The click must land in the named app's view, not the frontmost app")
        let asked = await takeoverAsked.value
        XCTAssertEqual(asked, 0, "A named app needs no takeover question")
    }

    /// Without a named app, the user is asked before the frontmost app is
    /// taken over; saying no ends the run with nothing done.
    func testDeclinedTakeoverEndsTheRunWithNoActions() async {
        let d = driver([el("send", "button", "Send")])
        let result = await ComputerUseLoop.run(
            goal: "Send it",
            modelId: "test-model",
            driver: d,
            gate: HardwiredGate(),
            feed: SubagentFeed(toolCallId: "t", kindId: "computer_use", title: "Send it"),
            interrupt: InterruptToken(),
            confirm: { _ in true },
            confirmTakeover: { app in app != "Demo" },
            limits: RunLimits(wallClockSeconds: 30),
            sessionId: "cu-test",
            nextAction: { _ in
                XCTFail("The model must not be asked for a step after a declined takeover")
                return nil
            }
        )
        guard case .declined(let app) = result.outcome else {
            return XCTFail("Expected declined; got \(result.outcome)")
        }
        XCTAssertEqual(app, "Demo", "The question names the frontmost app")
        XCTAssertEqual(result.metrics.takeoverApproved, false)
        XCTAssertEqual(result.metrics.confirmsDeclined, 0, "The takeover answer is not an action confirm")
        let clicks = await d.elementActions
        XCTAssertTrue(clicks.isEmpty)
        let captures = await d.captureCount
        XCTAssertEqual(captures, 0, "Nothing is perceived before the user agrees")
    }

    // MARK: - Action audit

    /// The model addresses marks; the feed records what they resolved to —
    /// role, label and app — and typed text only as a length.
    func testFeedNamesResolvedElementsAndKeepsTypedTextOut() async {
        let d = driver(sequence: [
            [el("to", "textfield", "To", value: ""), el("send", "button", "Send")],
            [el("to", "textfield", "To", value: "sam@example.com"), el("send", "button", "Send")],
            [el("to", "textfield", "To", value: "sam@example.com"), el("status", "statictext", "Sent")],
        ])
        let feed = SubagentFeed(toolCallId: "t", kindId: "computer_use", title: "Send it")
        let result = await ComputerUseLoop.run(
            goal: "Send it",
            modelId: "test-model",
            driver: d,
            gate: AlwaysConfirmGate(),
            feed: feed,
            interrupt: InterruptToken(),
            confirm: { _ in true },
            limits: RunLimits(wallClockSeconds: 30),
            sessionId: "cu-test",
            nextAction: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .type, target: AgentTarget(mark: 1), text: "sam@example.com"),
                AgentAction(verb: .click, target: AgentTarget(mark: 2)),
                AgentAction(verb: .done, reason: "sent"),
            ])
        )
        XCTAssertTrue(result.outcome.isSuccess, "got \(result.outcome)")
        let titles = feed.currentEvents().map(\.title)
        func has(_ kind: SubagentActivityEvent.Kind, _ title: String) -> Bool {
            feed.currentEvents().contains { $0.kind == kind && $0.title == title }
        }
        XCTAssertTrue(has(.propose, #"Type 15 characters into textfield "To" in Demo"#), "\(titles)")
        XCTAssertTrue(has(.act, #"Type 15 characters into textfield "To" in Demo"#), "\(titles)")
        XCTAssertTrue(has(.propose, #"Click button "Send" in Demo"#), "\(titles)")
        XCTAssertTrue(has(.act, #"Click button "Send" in Demo"#), "\(titles)")
        XCTAssertTrue(has(.confirmRequested, #"Confirm: Click button "Send" in Demo"#), "\(titles)")
        XCTAssertTrue(has(.confirmed, #"Approved: Click button "Send" in Demo"#), "\(titles)")
        XCTAssertFalse(titles.contains { $0.contains("sam@example.com") }, "Typed text leaked: \(titles)")
        XCTAssertFalse(titles.contains { $0.contains("mark ") }, "A resolved target is named, not numbered")
    }

    /// Nothing in front and no named app: the run refuses instead of guessing.
    func testNoTargetAppGivesUpWithoutActing() async {
        let d = MockMacDriver(
            availability: MacDriverAvailability(accessibility: true, screenRecording: true, skyLight: true),
            apps: [],
            snapshots: [:]
        )
        let result = await ComputerUseLoop.run(
            goal: "Do something",
            modelId: "test-model",
            driver: d,
            gate: HardwiredGate(),
            feed: SubagentFeed(toolCallId: "t", kindId: "computer_use", title: "Do something"),
            interrupt: InterruptToken(),
            confirm: { _ in true },
            limits: RunLimits(wallClockSeconds: 30),
            sessionId: "cu-test",
            nextAction: ComputerUseLoop.scriptedProvider([AgentAction(verb: .done, reason: "x")])
        )
        guard case .gaveUp(let reason) = result.outcome else {
            return XCTFail("Expected gaveUp; got \(result.outcome)")
        }
        XCTAssertTrue(reason.contains("`app`"), "The refusal must name the fix; got: \(reason)")
    }

    /// The takeover question can't be shown: refuse with the reason instead
    /// of taking the frontmost app unasked.
    func testTakeoverConfirmUnavailableGivesUp() async {
        let d = driver([el("send", "button", "Send")])
        let result = await ComputerUseLoop.run(
            goal: "Send it",
            modelId: "test-model",
            driver: d,
            gate: HardwiredGate(),
            feed: SubagentFeed(toolCallId: "t", kindId: "computer_use", title: "Send it"),
            interrupt: InterruptToken(),
            confirm: { _ in true },
            confirmUnavailable: { "no chat window is open to show the approval card" },
            confirmTakeover: { _ in
                XCTFail("The takeover card must not be awaited when it can't be shown")
                return true
            },
            limits: RunLimits(wallClockSeconds: 30),
            sessionId: "cu-test",
            nextAction: ComputerUseLoop.scriptedProvider([AgentAction(verb: .done, reason: "x")])
        )
        guard case .gaveUp(let reason) = result.outcome else {
            return XCTFail("Expected gaveUp; got \(result.outcome)")
        }
        XCTAssertTrue(reason.contains("no chat window is open"), "got: \(reason)")
        XCTAssertEqual(result.metrics.confirmsUnpresentable, 1)
        let clicks = await d.elementActions
        XCTAssertTrue(clicks.isEmpty)
    }

    /// Time the user spends on a confirm card is credited back to the wall
    /// clock: a slow approval does not turn into "Reached the time limit".
    func testConfirmWaitDoesNotConsumeWallClock() async {
        let d = driver(sequence: [
            [el("send", "button", "Send")],
            [el("send", "button", "Send"), el("sent", "statictext", "Sent")],
        ])
        let result = await ComputerUseLoop.run(
            goal: "test goal",
            modelId: "test-model",
            driver: d,
            gate: AlwaysConfirmGate(),
            feed: SubagentFeed(toolCallId: "t", kindId: "computer_use", title: "test goal"),
            interrupt: InterruptToken(),
            confirm: { _ in
                // The user takes longer than the whole run budget to approve.
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                return true
            },
            limits: RunLimits(wallClockSeconds: 1),
            sessionId: "cu-test",
            nextAction: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .click, target: AgentTarget(mark: 1), note: "send"),
                AgentAction(verb: .done, reason: "sent"),
            ])
        )
        XCTAssertTrue(
            result.outcome.isSuccess,
            "The confirm wait must not count against the run; got \(result.outcome)"
        )
        XCTAssertEqual(result.metrics.confirmsApproved, 1)
    }

    func testGiveUpTerminatesWithReason() async {
        let d = driver([el("go", "button", "Go")])
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([AgentAction(verb: .giveUp, reason: "cannot")])
        )
        guard case .gaveUp(let reason) = result.outcome else {
            return XCTFail("Expected gaveUp; got \(result.outcome)")
        }
        XCTAssertEqual(reason, "cannot")
    }

    // MARK: - Step cap

    func testMaxStepsCapReached() async {
        let d = driver([el("go", "button", "Go")])
        // `observe` never terminates; the scripted cursor repeats it.
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([AgentAction(verb: .observe)]),
            limits: RunLimits(maxSteps: 3, wallClockSeconds: 30)
        )
        guard case .stepCapReached = result.outcome else {
            return XCTFail("Expected stepCapReached; got \(result.outcome)")
        }
        XCTAssertEqual(result.metrics.steps, 3)
    }

    func testStepBudgetNoticeStartsThreeStepsBeforeTheCap() async {
        let d = driver([el("go", "button", "Go")])
        let seen = ToolResultRecorder()
        let observe = ComputerUseLoop.scriptedProvider([AgentAction(verb: .observe)])
        let result = await run(
            d,
            provider: { input in
                await seen.record(step: input.step, result: input.lastToolResult)
                return try await observe(input)
            },
            limits: RunLimits(maxSteps: 5, wallClockSeconds: 30)
        )
        guard case .stepCapReached = result.outcome else {
            return XCTFail("Expected stepCapReached; got \(result.outcome)")
        }
        let results = await seen.results
        XCTAssertFalse(results[1]?.contains("Step budget") ?? true, "4 steps left is not yet near the cap")
        XCTAssertTrue(results[2]?.contains("Step budget: 3 of 5 remaining") ?? false)
        XCTAssertTrue(results[4]?.contains("Step budget: 1 of 5 remaining") ?? false)
        XCTAssertTrue(results[4]?.contains("give_up") ?? false)
    }

    func testCappedRunCarriesItsProgress() async {
        let d = driver(sequence: [
            [el("go", "button", "Go")],
            [el("go", "button", "Go"), el("ok", "button", "OK")],
        ])
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .click, target: AgentTarget(mark: 1), note: "click go"),
                AgentAction(verb: .observe),
            ]),
            limits: RunLimits(maxSteps: 3, wallClockSeconds: 30)
        )
        XCTAssertEqual(result.outcome, .stepCapReached)
        XCTAssertTrue(result.outcome.isBudgetExhausted)
        XCTAssertEqual(result.progress.entries.count, 1, "Only the click acts; observes are not progress")
        XCTAssertEqual(result.progress.entries.first?.check, .changed)
        XCTAssertEqual(result.progress.lines(), ["Step 1: Click button \"Go\" in Demo"])
        XCTAssertEqual(result.progress.location, "Demo — Main")
        XCTAssertEqual(
            result.progress.report,
            "Actions taken:\n- Step 1: Click button \"Go\" in Demo\nEnded in: Demo — Main"
        )
    }

    func testSystemPromptStatesTheStepLimit() {
        XCTAssertTrue(ComputerUseLoop.systemPrompt(maxSteps: 120).contains("the run stops after 120 steps."))
        XCTAssertTrue(ComputerUseLoop.systemPrompt().contains("the run has a step limit."))
    }

    // MARK: - Re-ask budget

    func testConsecutiveInvalidShapesGiveUp() async {
        let d = driver([el("go", "button", "Go")])
        let bad: AgentStepProvider = { _ in ModelActionCall(id: "x", arguments: "{not valid json") }
        let result = await run(
            d,
            provider: bad,
            limits: RunLimits(maxConsecutiveInvalid: 2, wallClockSeconds: 30)
        )
        guard case .gaveUp(let reason) = result.outcome else {
            return XCTFail("Expected gaveUp; got \(result.outcome)")
        }
        XCTAssertTrue(reason.localizedCaseInsensitiveContains("valid action"))
    }

    func testNoToolCallGivesUp() async {
        let d = driver([el("go", "button", "Go")])
        let none: AgentStepProvider = { _ in nil }
        let result = await run(
            d,
            provider: none,
            limits: RunLimits(maxConsecutiveInvalid: 2, wallClockSeconds: 30)
        )
        guard case .gaveUp = result.outcome else {
            return XCTFail("Expected gaveUp; got \(result.outcome)")
        }
    }

    // MARK: - Reobserve → dead-end

    func testUnresolvableTargetDeadEnds() async {
        let d = driver([el("go", "button", "Go")])  // mark 1 exists; mark 99 doesn't
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .click, target: AgentTarget(mark: 99), note: "miss")
            ]),
            limits: RunLimits(
                maxSteps: 10,
                maxConsecutiveReobserve: 1,
                maxConsecutiveDeadEnd: 1,
                wallClockSeconds: 30
            )
        )
        guard case .deadEnd = result.outcome else {
            return XCTFail("Expected deadEnd; got \(result.outcome)")
        }
        let clicks = await d.elementActions
        XCTAssertTrue(clicks.isEmpty, "An unresolved target must never reach the driver")
    }

    // MARK: - Cancellation

    func testInterruptTerminatesAsInterrupted() async {
        let d = driver([el("go", "button", "Go")])
        let token = InterruptToken()
        token.interrupt()
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([AgentAction(verb: .observe)]),
            interrupt: token
        )
        guard case .interrupted = result.outcome else {
            return XCTFail("Expected interrupted; got \(result.outcome)")
        }
    }

    /// Stop lands while the model is deciding; the click it then returns must
    /// not be posted.
    func testStopDuringModelStepPostsNoAction() async {
        let d = driver([el("go", "button", "Go")])
        let token = InterruptToken()
        let scripted = ComputerUseLoop.scriptedProvider([
            AgentAction(verb: .click, target: AgentTarget(mark: 1), note: "click go")
        ])
        let result = await run(
            d,
            provider: { input in
                token.interrupt()
                return try await scripted(input)
            },
            interrupt: token
        )
        guard case .interrupted = result.outcome else {
            return XCTFail("Expected interrupted; got \(result.outcome)")
        }
        let elementActions = await d.elementActions
        let coordinateActions = await d.coordinateActions
        XCTAssertTrue(elementActions.isEmpty)
        XCTAssertTrue(coordinateActions.isEmpty)
        XCTAssertEqual(result.metrics.actsAttempted, 0)
    }

    /// Stop pressed while the approval card is up wins over a late Approve.
    func testStopDuringApprovalPostsNoAction() async {
        let d = driver([el("field", "textfield", "Note", value: "")])
        let token = InterruptToken()
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .type, text: "hello", note: "fill note")
            ]),
            confirm: { _ in
                token.interrupt()
                return true
            },
            interrupt: token
        )
        guard case .interrupted = result.outcome else {
            return XCTFail("Expected interrupted; got \(result.outcome)")
        }
        XCTAssertEqual(result.metrics.confirmsRequested, 1)
        let elementActions = await d.elementActions
        let coordinateActions = await d.coordinateActions
        XCTAssertTrue(elementActions.isEmpty)
        XCTAssertTrue(coordinateActions.isEmpty)
    }

    /// Stop withdraws a card nobody answered: the run ends as stopped, not as
    /// the user declining the action.
    func testStopWithdrawingTheCardEndsAsStoppedNotDeclined() async {
        let d = driver([el("field", "textfield", "Note", value: "")])
        let token = InterruptToken()
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .type, text: "hello", note: "fill note")
            ]),
            confirm: { _ in
                token.interrupt()
                return false
            },
            interrupt: token
        )
        guard case .interrupted = result.outcome else {
            return XCTFail("Expected interrupted; got \(result.outcome)")
        }
        XCTAssertEqual(result.metrics.confirmsRequested, 1)
        XCTAssertEqual(result.metrics.confirmsDeclined, 0)
        let elementActions = await d.elementActions
        XCTAssertTrue(elementActions.isEmpty)
    }

    /// The target quit after it was perceived: the click is not posted into the
    /// dead pid, and the model is told to reopen the app.
    func testTargetThatQuitReceivesNoInput() async {
        let d = driver([el("go", "button", "Go")])
        await d.markExited(pid: 4242)
        let results = ToolResultLog()
        let script = ComputerUseLoop.scriptedProvider([
            AgentAction(verb: .click, target: AgentTarget(mark: 1)),
            AgentAction(verb: .giveUp, reason: "app is gone"),
        ])
        let result = await run(
            d,
            provider: { input in
                await results.record(input.lastToolResult)
                return try await script(input)
            }
        )
        guard case .gaveUp = result.outcome else {
            return XCTFail("Expected gaveUp; got \(result.outcome)")
        }
        let elementActions = await d.elementActions
        let coordinateActions = await d.coordinateActions
        XCTAssertTrue(elementActions.isEmpty)
        XCTAssertTrue(coordinateActions.isEmpty)
        let seen = await results.results.compactMap { $0 }
        XCTAssertTrue(
            seen.contains { $0.contains("no longer running") && $0.contains("Use `open`") },
            "The model should be told the app quit: \(seen)"
        )
    }

    /// Live finding: Calculator quit while its approval card was up; after
    /// Approve the click must not be posted, nor retried at the old frame.
    func testTargetThatQuitDuringApprovalReceivesNoInput() async {
        let d = driver([el("field", "textfield", "Note", value: "")])
        let results = ToolResultLog()
        let script = ComputerUseLoop.scriptedProvider([
            AgentAction(verb: .type, text: "hello", note: "fill note"),
            AgentAction(verb: .giveUp, reason: "app is gone"),
        ])
        let result = await run(
            d,
            provider: { input in
                await results.record(input.lastToolResult)
                return try await script(input)
            },
            confirm: { _ in
                await d.markExited(pid: 4242)
                return true
            }
        )
        XCTAssertEqual(result.metrics.confirmsRequested, 1)
        XCTAssertEqual(result.metrics.coordinateFallbacks, 0)
        let elementActions = await d.elementActions
        let coordinateActions = await d.coordinateActions
        XCTAssertTrue(elementActions.isEmpty)
        XCTAssertTrue(coordinateActions.isEmpty)
        let seen = await results.results.compactMap { $0 }
        XCTAssertTrue(seen.contains { $0.contains("no longer running") }, "\(seen)")
    }

    /// Stop between two batched steps: the first ran, the second is not posted.
    func testStopInsideBatchHaltsRemainingSteps() async {
        let d = driver([el("a", "button", "A"), el("b", "button", "B")])
        let token = InterruptToken()
        let presenter = InterruptingPresenter(token: token)
        let result = await ComputerUseLoop.run(
            goal: "test goal",
            modelId: "test-model",
            driver: d,
            gate: HardwiredGate(),
            feed: SubagentFeed(toolCallId: "t", kindId: "computer_use", title: "test goal"),
            interrupt: token,
            confirm: { _ in true },
            limits: RunLimits(wallClockSeconds: 30),
            sessionId: "cu-test",
            nextAction: ComputerUseLoop.scriptedProvider([
                AgentAction(
                    verb: .batch,
                    actions: [
                        AgentAction(verb: .click, target: AgentTarget(mark: 1)),
                        AgentAction(verb: .click, target: AgentTarget(mark: 2)),
                    ]
                )
            ]),
            presenter: presenter
        )
        guard case .interrupted = result.outcome else {
            return XCTFail("Expected interrupted; got \(result.outcome)")
        }
        let elementActions = await d.elementActions
        let coordinateActions = await d.coordinateActions
        XCTAssertEqual(elementActions.count + coordinateActions.count, 1)
    }

    /// A model step that never yields is cancelled by Stop instead of being
    /// waited out.
    func testStopCancelsInFlightModelStep() async {
        let token = InterruptToken()
        let started = Date()
        Task {
            try? await Task.sleep(nanoseconds: 50_000_000)
            token.interrupt()
        }
        do {
            _ = try await ComputerUseLoop.runModelStep(
                { () async throws -> Int in
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                    return 0
                },
                timeout: 0,
                maxRetries: 2,
                interrupt: token,
                feed: SubagentFeed(toolCallId: "t", kindId: "computer_use", title: "test goal"),
                step: 1
            )
            XCTFail("An interrupted model step must throw")
        } catch {
            XCTAssertTrue(error is CancellationError, "got \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    // MARK: - Gate decline

    func testDeclinedActionIsNotExecuted() async {
        let d = driver([el("field", "textfield", "Note", value: "")])
        // `type` is an edit → HardwiredGate confirms it → confirm returns false.
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .type, text: "hello", note: "fill note"),
                AgentAction(verb: .giveUp, reason: "declined"),
            ]),
            confirm: { _ in false }
        )
        guard case .gaveUp = result.outcome else {
            return XCTFail("Expected gaveUp; got \(result.outcome)")
        }
        XCTAssertEqual(result.metrics.confirmsRequested, 1)
        XCTAssertEqual(result.metrics.confirmsDeclined, 1)
        let edits = await d.elementActions
        XCTAssertTrue(edits.isEmpty, "A declined action must not be sent to the driver")
    }

    // MARK: - Recovery via transcript feedback

    func testProviderRecoversFromRejectionUsingToolResult() async {
        let d = driver([el("go", "button", "Go")])
        // First step: an invalid click (no target). Second step: the provider
        // sees the "rejected" tool result and recovers with `done`.
        let provider: AgentStepProvider = { input in
            if input.lastToolResult?.localizedCaseInsensitiveContains("rejected") ?? false {
                return ModelActionCall(
                    id: "recover",
                    arguments: AgentAction(verb: .done, reason: "recovered").argumentsJSON()
                )
            }
            return ModelActionCall(id: "bad", arguments: AgentAction(verb: .click).argumentsJSON())
        }
        let result = await run(
            d,
            provider: provider,
            limits: RunLimits(maxConsecutiveInvalid: 3, wallClockSeconds: 30)
        )
        XCTAssertTrue(result.outcome.isSuccess, "Provider should recover to done; got \(result.outcome)")
    }

    // MARK: - New verbs (Phase 2)

    func testWaitReperceivesThenContinues() async {
        let d = driver([el("go", "button", "Go")])
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                // seconds:0 keeps the test instant; the verb still re-perceives.
                AgentAction(verb: .wait, seconds: 0, note: "let it settle"),
                AgentAction(verb: .done, reason: "ok"),
            ])
        )
        XCTAssertTrue(result.outcome.isSuccess, "wait then done should succeed; got \(result.outcome)")
        let captures = await d.captureCount
        XCTAssertGreaterThanOrEqual(captures, 2, "wait must re-perceive the app after pausing")
    }

    func testDragResolvesBothEndpointsAndDrives() async {
        // marks 1 (card) and 2 (trash); after the drag the card is gone.
        let d = driver(sequence: [
            [el("card", "cell", "Card"), el("trash", "button", "Trash")],
            [el("trash", "button", "Trash")],
        ])
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(
                    verb: .drag,
                    target: AgentTarget(mark: 1),
                    to: AgentTarget(mark: 2),
                    note: "card to trash"
                ),
                AgentAction(verb: .done, reason: "moved"),
            ])
        )
        XCTAssertTrue(result.outcome.isSuccess, "drag then done should succeed; got \(result.outcome)")
        let coords = await d.coordinateActions
        XCTAssertEqual(coords.count, 1, "drag should issue exactly one coordinate drag")
        guard case .drag = coords.first else {
            return XCTFail("Expected a coordinate drag; got \(coords)")
        }
    }

    func testFindRoutesToDriverAndNarrowsToActionableMatches() async {
        // Three elements; find "Send" should narrow to the one Send button via
        // the driver's server-side query, and that match must stay clickable.
        let d = driver([
            el("go", "button", "Go"),
            el("send", "button", "Send"),
            el("note", "textfield", "Note", value: ""),
        ])
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .find, query: "Send", note: "locate send"),
                AgentAction(verb: .click, target: AgentTarget(mark: 1), note: "click the only match"),
                AgentAction(verb: .done, reason: "sent"),
            ])
        )
        XCTAssertTrue(result.outcome.isSuccess, "find→click→done should succeed; got \(result.outcome)")
        let clicks = await d.elementActions
        XCTAssertEqual(clicks.count, 1, "Exactly the matched element should be clicked")
        guard case let .click(id, _, _) = clicks.first else {
            return XCTFail("Expected an element click; got \(clicks)")
        }
        XCTAssertEqual(id, "send", "The narrowed mark 1 must resolve to the Send button from the find result")
    }

    func testFindWithNoMatchesFallsBackToFullView() async {
        let d = driver([el("go", "button", "Go")])
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .find, query: "Nonexistent", note: "miss"),
                AgentAction(verb: .done, reason: "gave up finding"),
            ])
        )
        XCTAssertTrue(result.outcome.isSuccess)
    }

    func testDragWithUnresolvableDestinationDoesNotDrive() async {
        let d = driver([el("card", "cell", "Card")])  // only mark 1; destination mark 9 is missing
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .drag, target: AgentTarget(mark: 1), to: AgentTarget(mark: 9), note: "miss"),
                AgentAction(verb: .giveUp, reason: "no destination"),
            ]),
            limits: RunLimits(maxSteps: 10, wallClockSeconds: 30)
        )
        guard case .gaveUp = result.outcome else {
            return XCTFail("Expected gaveUp; got \(result.outcome)")
        }
        let coords = await d.coordinateActions
        XCTAssertTrue(coords.isEmpty, "An unresolved drag destination must never reach the driver")
    }

    // MARK: - Loop robustness (Phase 3)

    func testModelStepTimeoutFailsWhenInferenceHangs() async {
        let d = driver([el("go", "button", "Go")])
        // A provider that never returns within the per-step budget.
        let hang: AgentStepProvider = { _ in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return ModelActionCall(id: "late", arguments: AgentAction(verb: .observe).argumentsJSON())
        }
        let result = await run(
            d,
            provider: hang,
            limits: RunLimits(
                wallClockSeconds: 30,
                modelStepTimeoutSeconds: 0.1,
                maxInferenceRetries: 0
            )
        )
        guard case .failed(let reason) = result.outcome else {
            return XCTFail("Expected failed on timeout; got \(result.outcome)")
        }
        XCTAssertTrue(
            reason.localizedCaseInsensitiveContains("timed out"),
            "Expected a timeout reason; got: \(reason)"
        )
    }

    func testInferenceRetrySucceedsAfterTransientThrows() async {
        let d = driver([el("go", "button", "Go")])
        let counter = AttemptCounter()
        // Throw on the first two attempts, then return `done`.
        let flaky: AgentStepProvider = { _ in
            let n = await counter.bump()
            if n < 3 { throw TestInferenceError() }
            return ModelActionCall(id: "ok", arguments: AgentAction(verb: .done, reason: "recovered").argumentsJSON())
        }
        let result = await run(
            d,
            provider: flaky,
            limits: RunLimits(wallClockSeconds: 30, modelStepTimeoutSeconds: 0, maxInferenceRetries: 2)
        )
        XCTAssertTrue(result.outcome.isSuccess, "Retries should recover; got \(result.outcome)")
        let attempts = await counter.value
        XCTAssertEqual(attempts, 3, "Two retries after the initial attempt = three tries total")
    }

    func testMissingRequiredAgentActionUsesProtocolReaskInsteadOfBlindInferenceRetry() async {
        let d = driver([el("go", "button", "Go")])
        let recorder = ModelStepInputRecorder()
        let provider: AgentStepProvider = { input in
            let attempt = await recorder.record(input)
            if attempt == 1 {
                throw NSError(
                    domain: "OsaurusToolChoice",
                    code: 422,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "The model did not produce a valid required tool call."
                    ]
                )
            }
            return ModelActionCall(
                id: "done",
                arguments: AgentAction(verb: .done, reason: "recovered").argumentsJSON()
            )
        }

        let result = await run(
            d,
            provider: provider,
            limits: RunLimits(
                wallClockSeconds: 30,
                modelStepTimeoutSeconds: 0,
                maxInferenceRetries: 2
            )
        )

        XCTAssertTrue(result.outcome.isSuccess, "The bounded protocol re-ask should recover; got \(result.outcome)")
        let inputs = await recorder.inputs
        XCTAssertEqual(inputs.count, 2, "The protocol error must bypass same-prompt inference retries")
        XCTAssertTrue(
            inputs[1].transcript.last?.text.contains("You must respond by calling the agent_action tool") == true,
            "The second model step must include the Computer Use loop's corrective protocol nudge"
        )
    }

    func testInferenceFailsAfterExhaustingRetries() async {
        let d = driver([el("go", "button", "Go")])
        let counter = AttemptCounter()
        let always: AgentStepProvider = { _ in
            _ = await counter.bump()
            throw TestInferenceError()
        }
        let result = await run(
            d,
            provider: always,
            limits: RunLimits(wallClockSeconds: 30, modelStepTimeoutSeconds: 0, maxInferenceRetries: 2)
        )
        guard case .failed = result.outcome else {
            return XCTFail("Expected failed after exhausting retries; got \(result.outcome)")
        }
        let attempts = await counter.value
        XCTAssertEqual(attempts, 3, "Initial try + two retries before failing")
    }

    func testRepeatedActionStallDeadEnds() async {
        let d = driver([el("go", "button", "Go")])
        // The model keeps clicking the same (resolvable) button forever.
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .click, target: AgentTarget(mark: 1), note: "click go")
            ]),
            limits: RunLimits(maxSteps: 20, wallClockSeconds: 30, maxRepeatedActions: 3)
        )
        guard case .deadEnd(let reason) = result.outcome else {
            return XCTFail("Expected a stall dead-end; got \(result.outcome)")
        }
        XCTAssertTrue(reason.localizedCaseInsensitiveContains("repeated"), "got: \(reason)")
        let clicks = await d.elementActions
        XCTAssertEqual(clicks.count, 2, "Two clicks land before the third identical proposal stalls")
    }

    func testRepeatedScrollDoesNotStall() async {
        let d = driver([el("go", "button", "Go")])
        // Scroll is exempt (paging a list is real progress), so a repeated
        // scroll should ride out to the step cap rather than stall-dead-end.
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([
                AgentAction(verb: .scroll, direction: .down, note: "page down")
            ]),
            limits: RunLimits(maxSteps: 5, wallClockSeconds: 30, maxRepeatedActions: 3)
        )
        guard case .stepCapReached = result.outcome else {
            return XCTFail("Repeated scroll should not stall; got \(result.outcome)")
        }
    }

    // MARK: - Empty-AX escalation

    /// A driver that serves an empty AX snapshot first, then a populated one —
    /// the Electron / custom-drawn-UI shape the empty-AX escalation targets.
    private func emptyThenPopulated(screenRecording: Bool, pid: Int32 = 4242) -> MockMacDriver {
        let window = CUWindowSummary(id: 1, title: "Main", focused: true, x: 0, y: 0, w: 800, h: 600)
        let empty = CUSnapshot(
            snapshotId: 1,
            pid: pid,
            app: "Electron",
            focusedWindow: "Main",
            tier: .ax,
            truncated: false,
            windows: [window],
            elements: [],
            image: nil
        )
        let populated = CUSnapshot(
            snapshotId: 2,
            pid: pid,
            app: "Electron",
            focusedWindow: "Main",
            tier: .som,
            truncated: false,
            windows: [window],
            elements: [el("send", "button", "Send")],
            image: CUImage(base64: "", mimeType: "image/png", width: 1, height: 1)
        )
        return MockMacDriver(
            availability: MacDriverAvailability(
                accessibility: true,
                screenRecording: screenRecording,
                skyLight: true
            ),
            activeWindow: CUActiveWindow(pid: pid, app: "Electron", title: "Main", x: 0, y: 0, w: 800, h: 600),
            snapshots: [pid: [empty, populated]]
        )
    }

    func testEmptyAXEscalatesToSomWhenPixelsAvailable() async {
        let d = emptyThenPopulated(screenRecording: true)
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([AgentAction(verb: .done, reason: "ok")])
        )
        XCTAssertTrue(result.outcome.isSuccess)
        XCTAssertEqual(
            result.metrics.maxTier,
            .som,
            "An empty AX view with Screen Recording should escalate ax→som"
        )
    }

    func testEmptyAXStaysAtAxWithoutScreenRecording() async {
        let d = emptyThenPopulated(screenRecording: false)
        let result = await run(
            d,
            provider: ComputerUseLoop.scriptedProvider([AgentAction(verb: .done, reason: "ok")])
        )
        XCTAssertEqual(
            result.metrics.maxTier,
            .ax,
            "No Screen Recording means there is no tier to escalate an empty view to"
        )
    }
}

// MARK: - Robustness test support

/// Thread-safe attempt counter for the inference-retry tests (the provider is
/// `@Sendable` and may be invoked across hops).
private actor AttemptCounter {
    private(set) var value = 0
    func bump() -> Int {
        value += 1
        return value
    }
}

private actor ModelStepInputRecorder {
    private(set) var inputs: [AgentStepInput] = []

    func record(_ input: AgentStepInput) -> Int {
        inputs.append(input)
        return inputs.count
    }
}

private struct TestInferenceError: Error {}

private actor TakeoverAskCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

/// Confirms every action, so tests can exercise the confirm seam with a
/// read-effect click that `HardwiredGate` would otherwise auto-run.
private struct AlwaysConfirmGate: ComputerUseGating {
    func evaluate(
        action: AgentAction,
        effect: EffectClass,
        appName: String?,
        targetLabel: String?
    ) async -> GateDecision {
        .confirm(
            ActionPreview(
                appName: appName,
                actionLabel: action.feedLabel,
                targetLabel: targetLabel,
                effect: effect,
                note: action.note
            )
        )
    }
}
