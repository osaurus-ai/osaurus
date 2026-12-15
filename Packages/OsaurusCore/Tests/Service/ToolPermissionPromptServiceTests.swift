// Copyright © 2026 osaurus.

import AppKit
import Foundation
import Testing

@testable import OsaurusCore

@Suite("Tool permission prompt presentation")
struct ToolPermissionPromptServiceTests {
    @Test("run-scoped approval expires outside the task-local lease")
    func runScopedApprovalExpires() {
        let first = ToolPermissionRunScope()
        ChatExecutionContext.$toolPermissionRunScope.withValue(first) {
            #expect(ChatExecutionContext.toolPermissionRunScope?.allows("shell_run") == false)
            ChatExecutionContext.toolPermissionRunScope?.allow("shell_run")
            #expect(ChatExecutionContext.toolPermissionRunScope?.allows("shell_run") == true)
        }
        #expect(ChatExecutionContext.toolPermissionRunScope == nil)
        #expect(ToolPermissionRunScope().allows("shell_run") == false)
    }

    @Test("a task cancelled before approval is denial-shaped")
    @MainActor
    func cancelledApprovalDoesNotOpenOrGrantALease() async {
        let task = Task { @MainActor in
            await ToolPermissionPromptService.requestApprovalOutcome(
                toolName: "shell_run",
                description: "Run a command",
                argumentsJSON: #"{"command":"true"}"#
            )
        }
        task.cancel()
        #expect(await task.value == .denied)
        #expect(ChatExecutionContext.toolPermissionRunScope == nil)
    }

    @Test("launching app window wins over mouse and fallback displays")
    func launchingWindowScreenHasPriority() {
        #expect(
            ToolPermissionPromptService.preferredPresentationCandidate(
                keyWindow: "key",
                mainWindow: "main",
                mouse: "mouse",
                fallback: "fallback"
            ) == "key"
        )
        #expect(
            ToolPermissionPromptService.preferredPresentationCandidate(
                keyWindow: Optional<String>.none,
                mainWindow: "main",
                mouse: "mouse",
                fallback: "fallback"
            ) == "main"
        )
        #expect(
            ToolPermissionPromptService.preferredPresentationCandidate(
                keyWindow: Optional<String>.none,
                mainWindow: Optional<String>.none,
                mouse: "mouse",
                fallback: "fallback"
            ) == "mouse"
        )
    }

    @Test("Return and Escape require the visible focused prompt in the active app")
    func keyboardShortcutRequiresFocusedPrompt() {
        let armed = ToolPermissionPromptService.keyboardArmDelay
        #expect(
            ToolPermissionPromptService.shouldAcceptKeyboardShortcut(
                isVisible: true,
                isKeyWindow: true,
                isAppActive: true,
                explicitlyFocused: true,
                shownFor: armed
            )
        )

        for state in [
            (false, true, true),
            (true, false, true),
            (true, true, false),
            (false, false, false),
        ] {
            #expect(
                !ToolPermissionPromptService.shouldAcceptKeyboardShortcut(
                    isVisible: state.0,
                    isKeyWindow: state.1,
                    isAppActive: state.2,
                    explicitlyFocused: true,
                    shownFor: armed
                )
            )
        }
        #expect(
            !ToolPermissionPromptService.shouldAcceptKeyboardShortcut(
                isVisible: true, isKeyWindow: true, isAppActive: true, explicitlyFocused: false, shownFor: 600)
        )
    }

    @Test("a Return typed just as the prompt takes focus does not allow it")
    func keyboardShortcutWaitsUntilThePromptHasBeenSeen() {
        for shownFor in [0, 0.1, ToolPermissionPromptService.keyboardArmDelay - 0.01] {
            #expect(
                !ToolPermissionPromptService.shouldAcceptKeyboardShortcut(
                    isVisible: true, isKeyWindow: true, isAppActive: true, explicitlyFocused: true, shownFor: shownFor)
            )
        }
    }

    @Test("panel never sizes past the visible screen area")
    func windowSizeClampsToVisibleFrame() {
        let visible = NSSize(width: 1440, height: 875)

        let oversized = ToolPermissionPromptService.clampedWindowSize(
            NSSize(width: 744, height: 2114),
            to: visible
        )
        #expect(oversized == NSSize(width: 744, height: 875))

        let fitting = ToolPermissionPromptService.clampedWindowSize(
            NSSize(width: 480, height: 620),
            to: visible
        )
        #expect(fitting == NSSize(width: 480, height: 620))
    }

    @Test("production prompt has one app-local keyboard monitor")
    func promptDoesNotListenToOtherApps() throws {
        let here = URL(fileURLWithPath: #filePath)
        let packageRoot = here.deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = packageRoot.appendingPathComponent(
            "Services/ToolPermissionPromptService.swift"
        )
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        #expect(!source.contains("addGlobalMonitorForEvents"))
        #expect(source.contains("styleMask: [.titled, .fullSizeContentView]"))
        #expect(source.components(separatedBy: "addLocalMonitorForEvents").count == 2)
        #expect(source.contains("event.window === self"))
        #expect(!source.contains("NSApp.activate("))
        #expect(!source.contains("makeKeyAndOrderFront("))
        #expect(!source.contains("makeFirstResponder("))
        #expect(source.contains("keyWindow: NSApp.keyWindow?.screen"))
        #expect(!source.contains("requestSpawnApproval"))
        #expect(source.contains("private static var queue: [PendingPrompt]"))
    }

}

@MainActor
@Suite(.serialized, .toolPermissionPromptQueue)
struct ApprovalPanelTests {
    private func makePanel() -> ToolPermissionPromptService.ApprovalPanel {
        _ = NSApplication.shared
        let panel = ToolPermissionPromptService.ApprovalPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 140),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        panel.alphaValue = 0
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        return panel
    }

    @Test func inactiveCardWaitsAndCancelledCardNeverAppears() {
        let panel = makePanel()
        defer { panel.finish() }
        panel.appIsActive = { false }
        let id = UUID()
        panel.install(id: id, onAllow: {}, onDeny: {})
        #expect(!panel.isVisible)
        #expect(!panel.canBecomeKey)
        panel.retire(id: id)
        panel.appIsActive = { true }
        panel.showCard()
        #expect(!panel.isVisible)
        panel.appIsActive = { false }
        panel.install(id: UUID(), onAllow: {}, onDeny: {})
        panel.appIsActive = { true }
        panel.showCard()
        #expect(panel.isVisible)
        #expect(!panel.canBecomeKey)
    }

    @Test func passiveCardPreservesFieldEditorComposition() throws {
        let panel = makePanel()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 100), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        defer {
            panel.finish()
            window.close()
        }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 250, height: 32))
        window.contentView?.addSubview(field)
        window.orderFront(nil)
        window.makeKey()
        try #require(window.makeFirstResponder(field))
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.setMarkedText("wu lun", selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(editor.hasMarkedText())
        let range = editor.markedRange()
        let key = NSApp.keyWindow
        panel.appIsActive = { true }
        panel.currentKeyWindow = { window }
        panel.makeKeyWindow = { _ in Issue.record("Passive display attempted to take key focus") }
        panel.install(id: UUID(), onAllow: {}, onDeny: {})
        #expect(panel.isVisible)
        #expect(!panel.isKeyWindow)
        #expect(NSApp.keyWindow === key)
        #expect(window.firstResponder === editor)
        #expect(editor.markedRange() == range)
        #expect(editor.string == "wu lun")
    }

    @Test func openIsScopedToOneCardAndCloseDeniesItsReplacement() {
        for openBeforeActivation in [true, false] {
            let panel = makePanel()
            defer { panel.finish() }
            let first = UUID()
            let second = UUID()
            var denied: [UUID] = []
            panel.appIsActive = { false }
            panel.install(id: first, onAllow: {}, onDeny: { denied.append(first) })
            if openBeforeActivation { panel.open(id: first) }
            #expect(!panel.isVisible)
            panel.appIsActive = { true }
            panel.showCard()
            if !openBeforeActivation { panel.open(id: first) }
            #expect(panel.canBecomeKey)
            panel.retire(id: first)
            panel.install(id: second, onAllow: {}, onDeny: { denied.append(second) })
            panel.open(id: first)
            #expect(panel.isVisible)
            #expect(!panel.canBecomeKey)
            panel.close()
            #expect(denied == [second])
        }
    }

    @Test func clickArmsOnlyTheCurrentCardAndFinishingRestoresTheWindow() throws {
        let panel = makePanel()
        let window = NSWindow(
            contentRect: panel.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        defer { window.close() }
        window.orderFront(nil)
        weak var key: NSWindow? = window
        panel.currentKeyWindow = { key }
        panel.makeKeyWindow = { key = $0 }
        let first = UUID()
        let second = UUID()
        var allowed: [UUID] = []
        panel.appIsActive = { true }
        panel.install(id: first, onAllow: { allowed.append(first) }, onDeny: {})
        let time = ProcessInfo.processInfo.systemUptime
        let click = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: NSPoint(x: 20, y: 20), modifierFlags: [],
                timestamp: time, windowNumber: panel.windowNumber, context: nil, eventNumber: 1,
                clickCount: 1, pressure: 1))
        let enter = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: time + 10,
                windowNumber: panel.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        #expect(panel.handleKeyEvent(enter) === enter)
        #expect(allowed.isEmpty)
        panel.sendEvent(click)
        #expect(key === panel)
        #expect(panel.handleKeyEvent(enter) == nil)
        #expect(allowed == [first])
        panel.retire(id: first)
        panel.install(id: second, onAllow: { allowed.append(second) }, onDeny: {})
        _ = panel.handleKeyEvent(enter)
        #expect(allowed == [first])
        panel.retire(id: second)
        panel.finish()
        #expect(key === window)
    }
}

// MARK: - Queue semantics (test presenter, no AppKit panel)

/// Records what the coordinator presents. Requests are issued inside a
/// `presentationOverrideForTests` binding, so the process never constructs a
/// panel and the headless guard is lifted for exactly these requests.
private final class PromptPresenterProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(id: UUID, toolName: String, queuedBehind: Int)] = []

    var presented: [(id: UUID, toolName: String, queuedBehind: Int)] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    var presenter: ToolPermissionPromptService.TestPresenter {
        { [self] id, name, behind in
            lock.lock()
            entries.append((id, name, behind))
            lock.unlock()
        }
    }

    /// Yield until the coordinator has presented `count` cards.
    func waitForPresented(_ count: Int) async {
        for _ in 0 ..< 400 where presented.count < count {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor WaitEvents {
    var values: [Bool] = []
    func add(_ waiting: Bool) { values.append(waiting) }
}

@Suite("Tool permission prompt queue", .serialized, .toolPermissionPromptQueue)
struct ToolPermissionPromptQueueTests {
    private typealias Outcome = ToolPermissionPromptService.PolicyApprovalOutcome

    /// One queued policy request, issued under the probe's presenter.
    @MainActor
    private func request(
        _ probe: PromptPresenterProbe,
        _ description: String,
        revalidate: (@Sendable () async -> Outcome?)? = nil
    ) -> Task<Outcome, Never> {
        ToolPermissionPromptService.$presentationOverrideForTests.withValue(probe.presenter) {
            Task { @MainActor in
                await ToolPermissionPromptService.requestPolicyApproval(
                    toolName: "spawn_agent",
                    description: description,
                    argumentsJSON: "{\"d\":\"\(description)\"}",
                    revalidate: revalidate
                )
            }
        }
    }

    @Test("two concurrent requests present one card at a time and each resolves its own request")
    @MainActor
    func concurrentRequestsAreSerialisedAndIndependentlyResolved() async {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let probe = PromptPresenterProbe()

        let first = request(probe, "A")
        let second = request(probe, "B")

        await probe.waitForPresented(1)
        // Let the second request enqueue behind the first.
        for _ in 0 ..< 100 where ToolPermissionPromptService.queuedPromptCountForTesting < 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(probe.presented.count == 1, "the second card must wait for the first")
        #expect(ToolPermissionPromptService.queuedPromptCountForTesting == 1)
        #expect(ToolPermissionPromptService.presentedPromptIDForTesting != nil)

        ToolPermissionPromptService.resolveForTesting(id: probe.presented[0].id, outcome: .alwaysAllow)
        #expect(await first.value == .alwaysAllow)

        await probe.waitForPresented(2)
        #expect(probe.presented.count == 2, "resolving the first presents the second")
        #expect(probe.presented[1].id != probe.presented[0].id)
        #expect(probe.presented[1].queuedBehind == 0)

        ToolPermissionPromptService.resolveForTesting(id: probe.presented[1].id, outcome: .denied)
        #expect(await second.value == .denied)
        #expect(ToolPermissionPromptService.presentedPromptIDForTesting == nil)
        #expect(ToolPermissionPromptService.queuedPromptCountForTesting == 0)
    }

    @Test("the presented card reports how many requests wait behind it")
    @MainActor
    func presentedCardReportsQueueDepth() async {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let probe = PromptPresenterProbe()

        // Enqueue B and C first without presenting by holding the slot with A.
        let a = request(probe, "A")
        await probe.waitForPresented(1)
        let b = request(probe, "B")
        let c = request(probe, "C")
        for _ in 0 ..< 100 where ToolPermissionPromptService.queuedPromptCountForTesting < 2 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(ToolPermissionPromptService.queuedPromptCountForTesting == 2)

        ToolPermissionPromptService.resolveForTesting(id: probe.presented[0].id, outcome: .allowOnce)
        _ = await a.value
        await probe.waitForPresented(2)
        #expect(probe.presented[1].queuedBehind == 1, "B is presented with C behind it")

        ToolPermissionPromptService.resolveForTesting(id: probe.presented[1].id, outcome: .allowOnce)
        _ = await b.value
        await probe.waitForPresented(3)
        #expect(probe.presented[2].queuedBehind == 0)
        ToolPermissionPromptService.resolveForTesting(id: probe.presented[2].id, outcome: .allowOnce)
        _ = await c.value
    }

    @Test("resolving a stale id is a no-op for the presented card")
    @MainActor
    func staleResolutionDoesNotTouchThePresentedCard() async {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let probe = PromptPresenterProbe()

        let task = request(probe, "A")
        await probe.waitForPresented(1)
        ToolPermissionPromptService.resolveForTesting(id: UUID(), outcome: .alwaysAllow)
        #expect(ToolPermissionPromptService.presentedPromptIDForTesting != nil)
        #expect(ToolPermissionPromptService.presentedPromptIDForTesting == probe.presented[0].id)

        ToolPermissionPromptService.resolveForTesting(id: probe.presented[0].id, outcome: .allowOnce)
        #expect(await task.value == .allowOnce)
    }

    @Test("cancelling a queued request resolves it denied without disturbing the presented card")
    @MainActor
    func cancellingQueuedRequestLeavesPresentedCardAlone() async {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let probe = PromptPresenterProbe()

        let presentedTask = request(probe, "A")
        await probe.waitForPresented(1)
        let queuedTask = request(probe, "B")
        for _ in 0 ..< 100 where ToolPermissionPromptService.queuedPromptCountForTesting < 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(ToolPermissionPromptService.queuedPromptCountForTesting == 1)

        queuedTask.cancel()
        #expect(await queuedTask.value == .denied)
        for _ in 0 ..< 100 where ToolPermissionPromptService.queuedPromptCountForTesting > 0 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(ToolPermissionPromptService.queuedPromptCountForTesting == 0)
        #expect(probe.presented.count == 1)
        #expect(ToolPermissionPromptService.presentedPromptIDForTesting == probe.presented[0].id)

        ToolPermissionPromptService.resolveForTesting(id: probe.presented[0].id, outcome: .allowOnce)
        #expect(await presentedTask.value == .allowOnce)
    }

    @Test("cancelling the presented request dismisses it and presents the next")
    @MainActor
    func cancellingPresentedRequestPromotesTheNext() async {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let probe = PromptPresenterProbe()

        let presentedTask = request(probe, "A")
        await probe.waitForPresented(1)
        let queuedTask = request(probe, "B")
        for _ in 0 ..< 100 where ToolPermissionPromptService.queuedPromptCountForTesting < 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }

        presentedTask.cancel()
        #expect(await presentedTask.value == .denied)
        await probe.waitForPresented(2)
        #expect(probe.presented.count == 2)
        #expect(ToolPermissionPromptService.presentedPromptIDForTesting == probe.presented[1].id)

        ToolPermissionPromptService.resolveForTesting(id: probe.presented[1].id, outcome: .allowOnce)
        #expect(await queuedTask.value == .allowOnce)
    }

    @Test("a queued request whose revalidate hook settles it never presents a card")
    @MainActor
    func revalidateSettlesQueuedRequestSilently() async {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let probe = PromptPresenterProbe()

        let first = request(probe, "A")
        await probe.waitForPresented(1)
        let second = request(probe, "B", revalidate: { .allowOnce })
        for _ in 0 ..< 100 where ToolPermissionPromptService.queuedPromptCountForTesting < 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }

        ToolPermissionPromptService.resolveForTesting(id: probe.presented[0].id, outcome: .alwaysAllow)
        #expect(await first.value == .alwaysAllow)
        #expect(await second.value == .allowOnce)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(probe.presented.count == 1, "the revalidated sibling must not show a second card")
        #expect(ToolPermissionPromptService.presentedPromptIDForTesting == nil)
    }

    @Test("a revalidate hook that returns nil still presents the card")
    @MainActor
    func revalidateNilPresentsTheCard() async {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let probe = PromptPresenterProbe()

        let task = request(probe, "A", revalidate: { nil })
        await probe.waitForPresented(1)
        #expect(probe.presented.count == 1)
        ToolPermissionPromptService.resolveForTesting(id: probe.presented[0].id, outcome: .denied)
        #expect(await task.value == .denied)
    }

    @Test("the approval wait observer brackets the wait for allow, deny, and cancel")
    @MainActor
    func approvalWaitObserverBracketsTheWait() async {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }

        for ending in ["allow", "deny", "cancel"] {
            let probe = PromptPresenterProbe()
            let events = WaitEvents()
            let observer: @Sendable (Bool) async -> Void = { await events.add($0) }
            let task = ChatExecutionContext.$approvalWait.withValue(.init(notify: observer)) {
                request(probe, ending)
            }
            await probe.waitForPresented(1)
            #expect(await events.values == [true], "\(ending): waiting is reported while the card is open")
            switch ending {
            case "allow": ToolPermissionPromptService.resolveForTesting(id: probe.presented[0].id, outcome: .allowOnce)
            case "deny": ToolPermissionPromptService.resolveForTesting(id: probe.presented[0].id, outcome: .denied)
            default: task.cancel()
            }
            _ = await task.value
            #expect(await events.values == [true, false], "\(ending)")
        }
    }

    @Test("the presented sheet quotes the workflow step's reason")
    @MainActor
    func presentedSheetCarriesTheStepReason() async {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let probe = PromptPresenterProbe()

        let task = ToolPermissionPromptService.$presentationOverrideForTests.withValue(probe.presenter) {
            ChatExecutionContext.$currentWorkflowStepReason.withValue("Turn the report into CSV") {
                Task { @MainActor in
                    await ToolPermissionPromptService.requestApprovalOutcome(
                        toolName: "shell_run", description: "Run a command in the sandbox.",
                        descriptionIsForModel: true, argumentsJSON: #"{"command":"python3 convert.py"}"#)
                }
            }
        }
        await probe.waitForPresented(1)
        let presentation = ToolPermissionPromptService.presentedPresentationForTesting
        #expect(presentation?.title == "Run a Python script")
        #expect(presentation?.reason == "Turn the report into CSV")
        #expect(presentation?.summary == nil)
        ToolPermissionPromptService.resolveForTesting(id: probe.presented[0].id, outcome: .denied)
        #expect(await task.value == .denied)
    }

    @Test("cancelling a request while its revalidate hook runs resolves it denied and releases the slot")
    @MainActor
    func cancellingDuringRevalidateReleasesTheSlot() async {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let probe = PromptPresenterProbe()

        let slow = request(
            probe, "A",
            revalidate: {
                try? await Task.sleep(for: .milliseconds(150))
                return nil
            }
        )
        try? await Task.sleep(for: .milliseconds(30))
        #expect(probe.presented.isEmpty, "still revalidating")
        slow.cancel()
        #expect(await slow.value == .denied)

        // The slot is free: the next request presents immediately.
        let next = request(probe, "B")
        await probe.waitForPresented(1)
        #expect(probe.presented.count == 1)
        #expect(probe.presented[0].toolName == "spawn_agent")
        ToolPermissionPromptService.resolveForTesting(id: probe.presented[0].id, outcome: .allowOnce)
        #expect(await next.value == .allowOnce)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(probe.presented.count == 1, "the cancelled request must never present after its hook returns")
    }
}
