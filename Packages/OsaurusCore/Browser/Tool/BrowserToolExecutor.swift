//
//  BrowserToolExecutor.swift
//  OsaurusCore — Native Browser Use
//
//  Executes the private `browser_*` tools inside a `browser_use` run. These
//  tools are never registered in `ToolRegistry` and never appear in the
//  parent schema; the nested runner's toolset dispatches straight here.
//
//  Results are plain text written for small models: one outcome line
//  (`[ok] click [9] button "Send" -> page changed` or
//  `click [9] button "Send" failed: disabled. <what to do>`), followed by the
//  page view when the page changed.
//
//  Every action goes through the shared autonomy gate before it touches the
//  page: reads run freely, navigation and clicks follow the Computer Use
//  policy, typing is `edit`, and submits, consequential-looking clicks and
//  page `confirm()` dialogs are `consequential`. Confirms reuse
//  `ComputerUsePromptQueue`, so one approval card serves both features.
//

import Foundation

/// Policy-backed gate for browser actions. Same `AutonomyPolicy` +
/// per-agent ceiling as Computer Use, minus the macOS app allowlist (that
/// list names desktop apps, not web hosts). Pure — unit-testable.
public struct BrowserGate: Sendable {
    public let policy: AutonomyPolicy
    public let ceiling: AutonomyCeiling?

    public init(policy: AutonomyPolicy, ceiling: AutonomyCeiling? = nil) {
        self.policy = policy
        self.ceiling = ceiling
    }

    /// Decide one browser action. `host` renders on the confirm card (and
    /// keys "approve remaining"); it is NOT allowlist-checked.
    public func evaluate(
        effect: EffectClass,
        actionLabel: String,
        host: String?,
        targetLabel: String?,
        typedText: String? = nil
    ) -> GateDecision {
        switch policy.disposition(for: effect, app: nil, ceiling: ceiling) {
        case .allow:
            return .run
        case .confirm:
            return .confirm(
                ActionPreview(
                    appName: host,
                    actionLabel: actionLabel,
                    targetLabel: targetLabel,
                    effect: effect,
                    note: nil,
                    typedText: typedText
                )
            )
        case .deny:
            return .reject(
                reason:
                    "the autonomy policy blocks \(effect.displayLabel.lowercased()) actions in the browser"
            )
        }
    }
}

/// How a `browser_ask_user` handoff ended.
enum BrowserUserHandoffResult: Sendable, Equatable {
    case completed
    case declined
    case timedOut
}

/// Who can answer a run's approval cards and questions, read once from the
/// context the run started in. The same rules as a tool's Ask card: a
/// headless run and an external caller with no reviewer have nobody.
enum BrowserAnswerer: Sendable, Equatable {
    /// A person at this Mac, in the chat that started the run.
    case present
    /// Someone can answer, but the run is in the background (a task, a
    /// schedule, a channel): questions wait without pulling the window in
    /// front of them, and the attention item is how they find it.
    case away
    /// Nobody can answer, so asking would only wait out the timeout.
    case nobody

    static var current: BrowserAnswerer {
        if ChatExecutionContext.denyUnapprovedToolPrompts { return .nobody }
        if ChatExecutionContext.isExternalSurface {
            return ChatExecutionContext.hasInteractiveToolReviewer ? .away : .nobody
        }
        if ChatExecutionContext.isUnattendedDispatch || ChatExecutionContext.currentBackgroundId != nil {
            return .away
        }
        return .present
    }
}

/// One `browser_use` run's private tool dispatcher. MainActor because every
/// call ends in WebKit.
@MainActor
final class BrowserToolExecutor {
    private let agentId: UUID
    private let toolCallId: String
    private let gate: BrowserGate
    private let pageBudget: Int
    /// Confirm seam — production wires `ComputerUsePromptQueue`; tests inject.
    private let confirm: @MainActor (ActionPreview) async -> Bool
    /// Hands the live browser to the user; production shows the preview window.
    private let askUser: @MainActor (_ reason: String) async -> BrowserUserHandoffResult
    /// The run's Stop. Waits on the user end early when it trips.
    private let isInterrupted: @Sendable () -> Bool

    /// The last full page view the model saw, with new-control markers
    /// removed, to tell "page changed" from "no visible change".
    private var lastViewSignature: String?
    private var lastNoChange: (action: String, count: Int)?
    /// Pages the run landed on, in order, without repeats.
    private(set) var visited: [String] = []
    /// What the chat card and preview window show for this run.
    let presence: BrowserRunPresence?
    let answerer: BrowserAnswerer

    init(
        agentId: UUID,
        toolCallId: String,
        gate: BrowserGate,
        pageBudget: Int = BrowserStateFormatter.budget(forContextWindow: 32_768),
        presence: BrowserRunPresence? = nil,
        answerer: BrowserAnswerer = .present,
        isInterrupted: @escaping @Sendable () -> Bool = { false },
        confirm: (@MainActor (ActionPreview) async -> Bool)? = nil,
        askUser: (@MainActor (String) async -> BrowserUserHandoffResult)? = nil
    ) {
        self.agentId = agentId
        self.toolCallId = toolCallId
        self.gate = gate
        self.pageBudget = pageBudget
        self.presence = presence
        self.answerer = answerer
        self.isInterrupted = isInterrupted
        let capturedToolCallId = toolCallId
        self.confirm =
            confirm
            ?? { preview in
                await ComputerUsePromptQueue.shared.requestConfirmation(
                    preview,
                    toolCallId: capturedToolCallId
                )
            }
        let capturedAgentId = agentId
        self.askUser =
            askUser
            ?? { reason in
                await BrowserSessionManager.shared.handToUser(
                    agentId: capturedAgentId,
                    reason: reason,
                    bringsWindowForward: answerer == .present,
                    isInterrupted: isInterrupted
                )
            }
    }

    private var session: BrowserSession {
        BrowserSessionManager.shared.session(for: agentId)
    }

    private var currentHost: String? {
        session.currentURL.flatMap { URL(string: $0)?.host }
    }

    // MARK: - Entry point

    /// Names the step about to run in plain words, from the control it
    /// targets, and shows it as the run's current step.
    func stepLabel(name: String, argumentsJSON: String) async -> String {
        let args = Self.parseArgs(argumentsJSON)
        var target: BrowserStepLabel.Target?
        if let id = Self.controlId(args["id"]), let element = await describe(id) {
            target = .init(role: element.role, name: element.name)
        }
        let label = BrowserStepLabel.describe(tool: name, args: args, target: target)
        presence?.beginStep(label)
        return label
    }

    func execute(name: String, argumentsJSON: String) async -> String {
        let args = Self.parseArgs(argumentsJSON)
        installDialogApprover()
        let paused = name != BrowserChildTools.doneToolName ? await pauseWhileUserHasControl() : false
        if isInterrupted() {
            return BrowserStateFormatter.failure(
                action: String(name.dropFirst("browser_".count)),
                target: nil,
                reason: "the user stopped the run"
            )
        }
        if paused {
            let start = before()
            lastViewSignature = nil
            return await outcome(
                "pause",
                target: nil,
                after: start,
                note: "The user took over the browser and has handed it back. Your \(name) was not run; "
                    + "the page may have changed, so continue from the page below.",
                alwaysShowPage: true
            )
        }
        switch name {
        case "browser_navigate": return await navigate(args)
        case "browser_look": return await look(args)
        case "browser_click": return await click(args)
        case "browser_type": return await type(args)
        case "browser_select": return await select(args)
        case "browser_press_key": return await pressKey(args)
        case "browser_scroll": return await scroll(args)
        case "browser_back": return await back()
        case "browser_wait": return await wait(args)
        case BrowserChildTools.askUserToolName: return await handToUser(args)
        case BrowserChildTools.doneToolName: return done(args)
        default:
            return "\(name) failed: there is no such tool. Use one of: "
                + BrowserChildTools.names.joined(separator: ", ") + "."
        }
    }

    /// The pause point before each action. True when the user had the
    /// browser, so the page may have changed since the model last saw it.
    private func pauseWhileUserHasControl() async -> Bool {
        let manager = BrowserSessionManager.shared
        guard manager.isHeldByUser(agentId) else { return false }
        let observer = ChatExecutionContext.approvalWaitObserver
        await observer?(true)
        presence?.setState(.userInControl)
        let waited = await manager.waitWhileHeldByUser(agentId: agentId, isInterrupted: isInterrupted)
        presence?.setState(.running)
        await observer?(false)
        return waited && !Task.isCancelled
    }

    /// Ends the run's hold on the session: page dialogs fall back to the
    /// default policy and any highlight is cleared.
    func finish() async {
        session.dialogApprover = nil
        session.downloadApprover = nil
        session.canHandOff = false
        await session.highlight(id: nil)
    }

    /// Where the files this run saved went, in order.
    var downloads: [String] {
        guard let first = firstDownload else { return [] }
        return session.downloads.dropFirst(first).compactMap { $0.state == .saved ? $0.path?.path : nil }
    }

    private var firstDownload: Int?

    nonisolated static func parseArgs(_ json: String) -> [String: Any] {
        guard let data = json.data(using: .utf8),
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return [:] }
        return obj
    }

    nonisolated static func controlId(_ raw: Any?) -> Int? {
        BrowserStateFormatter.controlId(raw)
    }

    nonisolated private static func flag(_ raw: Any?) -> Bool {
        switch raw {
        case let b as Bool: return b
        case let n as NSNumber: return n.boolValue
        case let s as String: return ["true", "yes", "1"].contains(s.lowercased())
        default: return false
        }
    }

    private static func idRequired(_ action: String) -> String {
        BrowserStateFormatter.idRequired(action: action)
    }

    // MARK: - Gating

    /// Gate one action; nil means go ahead, otherwise the outcome line to return.
    private func gateAction(
        _ action: String,
        label: String,
        target: String?,
        targetName: String? = nil,
        host: String? = nil,
        typedText: String? = nil,
        submit: Bool = false,
        highlight id: Int? = nil
    ) async -> String? {
        let effect = BrowserEffectClassifier.classify(action: action, target: targetName, submit: submit)
        switch gate.evaluate(
            effect: effect,
            actionLabel: label,
            host: host ?? currentHost,
            targetLabel: target,
            typedText: typedText
        )
        {
        case .run:
            return nil
        case .confirm(let preview):
            guard answerer != .nobody else {
                return "[denied] nobody is here to approve: \(preview.summary). This run has no one to ask, "
                    + "so do not try it again. Finish with browser_done and say what needs approval."
            }
            if let id {
                await session.highlight(id: id, milliseconds: 0)
                await showCurrentPage()
            }
            let approved = await confirmWaitingForPerson(preview)
            if id != nil { await session.highlight(id: nil) }
            if approved { return nil }
            return "[denied] the user declined: \(preview.summary). Do not try it again; "
                + "do something else or finish with browser_done."
        case .reject(let reason):
            return "[blocked] \(action) \(target ?? ""): \(reason). Do something else or finish with browser_done."
        }
    }

    /// The run's wall clock stands still while a person decides.
    private func confirmWaitingForPerson(_ preview: ActionPreview) async -> Bool {
        let observer = ChatExecutionContext.approvalWaitObserver
        await observer?(true)
        presence?.setState(.waitingForApproval)
        let approved = await confirm(preview)
        presence?.setState(.running)
        await observer?(false)
        return approved
    }

    /// Page `confirm()` dialogs are consequential ("Delete this file?"), so
    /// they go through the gate instead of being auto-accepted.
    /// A download the agent started saves a file on the user's Mac, so it
    /// goes through the gate too.
    private func installDialogApprover() {
        let observer = ChatExecutionContext.approvalWaitObserver
        if firstDownload == nil { firstDownload = session.downloads.count }
        session.canHandOff = answerer != .nobody
        session.dialogApprover = { [weak self] message in
            guard let self else { return false }
            return await ChatExecutionContext.$approvalWait.withValue(observer.map { .init(notify: $0) }) {
                await self.approveDialog(message)
            }
        }
        session.downloadApprover = { [weak self] filename, host in
            guard let self else { return false }
            return await ChatExecutionContext.$approvalWait.withValue(observer.map { .init(notify: $0) }) {
                await self.approveDownload(filename, host: host)
            }
        }
    }

    private func approveDownload(_ filename: String, host: String?) async -> Bool {
        let manager = BrowserSessionManager.shared
        if manager.isHeldByUser(agentId) || manager.pendingHandoff(for: agentId) != nil { return true }
        switch gate.evaluate(
            effect: BrowserEffectClassifier.classify(action: "download", target: filename, submit: false),
            actionLabel: "Download a file",
            host: host ?? currentHost,
            targetLabel: filename
        )
        {
        case .run: return true
        case .confirm(let preview): return answerer == .nobody ? false : await confirmWaitingForPerson(preview)
        case .reject: return false
        }
    }

    private func approveDialog(_ message: String) async -> Bool {
        switch gate.evaluate(
            effect: BrowserEffectClassifier.classify(action: "dialog_confirm", target: message, submit: false),
            actionLabel: "Confirm page dialog",
            host: currentHost,
            targetLabel: message
        )
        {
        case .run: return true
        case .confirm(let preview): return answerer == .nobody ? false : await confirmWaitingForPerson(preview)
        case .reject: return false
        }
    }

    // MARK: - Outcomes

    private struct Before {
        let generation: Int
    }

    private func before() -> Before {
        Before(generation: session.documentGeneration)
    }

    private static func signature(_ view: String) -> String {
        view.replacingOccurrences(of: "\n*[", with: "\n[")
    }

    /// Settles the page, then writes the outcome line and, when the page
    /// changed, the page view.
    private func outcome(
        _ action: String,
        target: String?,
        after start: Before,
        note: String? = nil,
        alwaysShowPage: Bool = false
    ) async -> String {
        await session.settle()
        await session.waitForDownloads()
        let observed = await session.observe()
        recordCurrentPage()
        await showCurrentPage()
        let notes = session.drainDialogNotes() + (note.map { [$0] } ?? [])
        guard let state = observed.state else {
            return BrowserStateFormatter.failure(
                action: action,
                target: target,
                reason: "the page could not be read (\(observed.error ?? "unknown"))",
                hint: "Try browser_look, or browser_navigate to the page again."
            )
        }
        let view = BrowserStateFormatter.render(state, budget: pageBudget)
        let signature = Self.signature(view)
        let navigated = session.documentGeneration != start.generation
        let changed = navigated || signature != lastViewSignature
        lastViewSignature = signature
        let result: String
        if navigated {
            result = "navigated to \(state.url)"
        } else if changed {
            result = "page changed"
        } else {
            result = "no visible change"
        }
        var lines = [BrowserStateFormatter.success(action: action, target: target, result: result)]
        lines += notes
        if changed, let host = BrowserHumanCheckDetector.host(of: state) {
            lines.append(BrowserStateFormatter.humanCheckNote(host: host))
        }
        if !changed {
            let count = lastNoChange?.action == action ? (lastNoChange?.count ?? 0) + 1 : 1
            lastNoChange = (action, count)
            if count >= 2 {
                lines.append(BrowserStateFormatter.repeatedNoChangeHint)
            }
        } else {
            lastNoChange = nil
        }
        if changed || alwaysShowPage { lines.append(view) }
        return lines.joined(separator: "\n")
    }

    private func recordCurrentPage() {
        if let url = session.currentURL, url.hasPrefix("http"), !visited.contains(url) {
            visited.append(url)
        }
        BrowserSessionManager.shared.recordNavigation(
            agentId: agentId,
            url: session.currentURL,
            title: session.currentTitle
        )
    }

    private func showCurrentPage() async {
        guard let presence else { return }
        presence.showPage(
            url: session.currentURL,
            title: session.currentTitle,
            thumbnail: await session.thumbnail()
        )
    }

    /// The outcome line for an engine refusal, with what to do about it.
    private func failure(
        _ action: String,
        target: String?,
        report: BrowserSession.ActionReport
    ) async -> String {
        let reason = report.error ?? "unknown error"
        if reason == "gone" {
            let view = await currentView()
            return BrowserStateFormatter.failure(
                action: action,
                target: target,
                reason: "that control is no longer on the page",
                hint: "Use a number from the current page:"
            ) + "\n" + view
        }
        let hint = BrowserStateFormatter.refusalHint(
            reason,
            role: report.role,
            coveredBy: report.coveredBy,
            options: report.options
        )
        return BrowserStateFormatter.failure(action: action, target: target, reason: reason, hint: hint)
    }

    private func currentView() async -> String {
        let observed = await session.observe()
        guard let state = observed.state else { return "(the page could not be read)" }
        let view = BrowserStateFormatter.render(state, budget: pageBudget)
        lastViewSignature = Self.signature(view)
        return view
    }

    private func describe(_ id: Int) async -> BrowserSession.ElementDescription? {
        await session.describe(id: id).element
    }

    private static func target(_ element: BrowserSession.ElementDescription, value: String? = nil) -> String {
        let reference = BrowserStateFormatter.reference(id: element.id, role: element.role, name: element.name)
        guard let value else { return reference }
        return reference + " = \"\(value)\""
    }

    private func missingControl(_ action: String, id: Int) async -> String {
        let view = await currentView()
        return BrowserStateFormatter.missingControl(action: action, id: id) + "\n" + view
    }

    // MARK: - Tools

    private func navigate(_ args: [String: Any]) async -> String {
        guard var url = (args["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty
        else {
            return BrowserStateFormatter.failure(
                action: "navigate",
                target: nil,
                reason: "`url` is required",
                hint: "Pass a full URL."
            )
        }
        if !url.contains("://"), !url.hasPrefix("about:") { url = "https://" + url }
        if let refusal = BrowserSession.navigationRefusalReason(for: URL(string: url)) {
            return BrowserStateFormatter.failure(action: "navigate", target: url, reason: refusal)
        }
        let host = URL(string: url)?.host
        if let denial = await gateAction("navigate", label: "Navigate", target: url, host: host) {
            return denial
        }
        let start = before()
        let result = await session.navigate(to: url, timeout: 30)
        if result.error == BrowserSession.downloadStartedReason {
            if session.isPageLoaded {
                return await outcome("navigate", target: url, after: start, alwaysShowPage: true)
            }
            await session.waitForDownloads()
            let line = BrowserStateFormatter.success(action: "navigate", target: url, result: "a file download")
            return ([line] + session.drainDialogNotes()).joined(separator: "\n")
        }
        guard result.success else {
            return BrowserStateFormatter.failure(
                action: "navigate",
                target: url,
                reason: result.error ?? "the page did not load",
                hint: "Check the URL, or go to the site's home page and follow its links."
            )
        }
        var note: String?
        if let loginHost = BrowserLoginDetector.loginHost(
            finalURL: session.currentURL ?? url,
            title: session.currentTitle ?? ""
        ) {
            note = BrowserStateFormatter.signInNote(host: loginHost)
        }
        return await outcome("navigate", target: nil, after: start, note: note, alwaysShowPage: true)
    }

    private func look(_ args: [String: Any]) async -> String {
        guard session.isPageLoaded else {
            return BrowserStateFormatter.failure(
                action: "look",
                target: nil,
                reason: "no page is open",
                hint: "Use browser_navigate first."
            )
        }
        await session.settle(maxWait: 1.5)
        let observed = await session.observe()
        guard let state = observed.state else {
            return BrowserStateFormatter.failure(
                action: "look",
                target: nil,
                reason: observed.error ?? "the page could not be read"
            )
        }
        let offset = max(0, (args["offset"] as? NSNumber)?.intValue ?? Int(args["offset"] as? String ?? "") ?? 0)
        let find = (args["find"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let view = BrowserStateFormatter.render(state, budget: pageBudget, offset: offset, find: find)
        if offset == 0, find == nil { lastViewSignature = Self.signature(view) }
        let notes = session.drainDialogNotes()
        return (notes + [view]).joined(separator: "\n")
    }

    private func click(_ args: [String: Any]) async -> String {
        guard let id = Self.controlId(args["id"]) else { return Self.idRequired("click") }
        guard var element = await describe(id) else { return await missingControl("click", id: id) }
        for _ in 0 ..< 3 {
            let target = Self.target(element)
            if let denial = await gateAction(
                "click",
                label: "Click",
                target: target,
                targetName: element.name,
                highlight: id
            ) {
                return denial
            }
            let start = before()
            let report = await session.click(id: id, expect: element.name)
            if report.changed {
                element.name = report.name ?? ""
                element.role = report.role ?? element.role
                continue
            }
            guard report.ok else { return await failure("click", target: target, report: report) }
            return await outcome("click", target: target, after: start)
        }
        return BrowserStateFormatter.failure(
            action: "click",
            target: Self.target(element),
            reason: "its label keeps changing",
            hint: "Call browser_look and try again."
        )
    }

    private func type(_ args: [String: Any]) async -> String {
        guard let id = Self.controlId(args["id"]) else { return Self.idRequired("type") }
        guard let text = args["text"] as? String else {
            return BrowserStateFormatter.failure(action: "type", target: "[\(id)]", reason: "`text` is required")
        }
        let submit = Self.flag(args["submit"])
        guard let element = await describe(id) else { return await missingControl("type", id: id) }
        if element.role == "password" {
            return await failure(
                "type",
                target: Self.target(element),
                report: .init(["error": "password"], scriptError: nil)
            )
        }
        if let denial = await gateAction(
            "type",
            label: submit ? "Type and submit" : "Type",
            target: Self.target(element),
            targetName: element.name,
            typedText: text,
            submit: submit,
            highlight: id
        ) {
            return denial
        }
        let start = before()
        let report = await session.type(id: id, text: text, submit: submit)
        guard report.ok else { return await failure("type", target: Self.target(element), report: report) }
        return await outcome(
            submit ? "type and submit" : "type",
            target: Self.target(element, value: report.value ?? text),
            after: start
        )
    }

    private func select(_ args: [String: Any]) async -> String {
        guard let id = Self.controlId(args["id"]) else { return Self.idRequired("select") }
        guard let option = (args["option"] as? String) ?? (args["value"] as? String), !option.isEmpty else {
            return BrowserStateFormatter.failure(action: "select", target: "[\(id)]", reason: "`option` is required")
        }
        guard let element = await describe(id) else { return await missingControl("select", id: id) }
        if let denial = await gateAction(
            "select",
            label: "Select",
            target: Self.target(element) + " option \"\(option)\"",
            targetName: element.name,
            highlight: id
        ) {
            return denial
        }
        let start = before()
        let report = await session.select(id: id, option: option)
        guard report.ok else { return await failure("select", target: Self.target(element), report: report) }
        return await outcome("select", target: Self.target(element, value: report.value ?? option), after: start)
    }

    private func pressKey(_ args: [String: Any]) async -> String {
        guard let key = (args["key"] as? String)?.trimmingCharacters(in: .whitespaces), !key.isEmpty else {
            return BrowserStateFormatter.failure(
                action: "press_key",
                target: nil,
                reason: "`key` is required",
                hint: "For example Enter or Escape."
            )
        }
        let submit = key.lowercased() == "enter" || key.lowercased() == "return"
        if let denial = await gateAction("press_key", label: "Press \(key)", target: key, submit: submit) {
            return denial
        }
        let start = before()
        let report = await session.press(key: key)
        guard report.ok else { return await failure("press \(key)", target: nil, report: report) }
        return await outcome("press \(key)", target: nil, after: start)
    }

    private func scroll(_ args: [String: Any]) async -> String {
        let direction = ((args["direction"] as? String) ?? "down").lowercased()
        guard ["down", "up", "top", "bottom", "left", "right"].contains(direction) else {
            return BrowserStateFormatter.failure(
                action: "scroll",
                target: direction,
                reason: "unknown direction",
                hint: "Use down, up, top, bottom, left or right."
            )
        }
        let id = Self.controlId(args["id"])
        let start = before()
        let report = await session.scrollPage(direction: direction, id: id)
        guard report.ok else { return await failure("scroll \(direction)", target: nil, report: report) }
        if report.moved == false {
            return BrowserStateFormatter.success(
                action: "scroll \(direction)",
                target: id.map { "[\($0)]" },
                result:
                    "could not scroll further; this is the \(direction == "up" || direction == "top" ? "top" : "end")"
            )
        }
        return await outcome("scroll \(direction)", target: id.map { "[\($0)]" }, after: start)
    }

    private func back() async -> String {
        if let denial = await gateAction("back", label: "Go back", target: "the previous page") { return denial }
        let start = before()
        let result = await session.goBack()
        guard result.success else {
            return BrowserStateFormatter.failure(
                action: "back",
                target: nil,
                reason: result.error ?? "could not go back"
            )
        }
        return await outcome("back", target: nil, after: start, alwaysShowPage: true)
    }

    private func wait(_ args: [String: Any]) async -> String {
        let text = (args["text"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let requested = (args["seconds"] as? NSNumber)?.doubleValue ?? Double(args["seconds"] as? String ?? "")
        let seconds = min(30, max(1, requested ?? (text == nil ? 3 : 10)))
        let start = before()
        guard let text else {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return await outcome("wait \(Int(seconds))s", target: nil, after: start)
        }
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !Task.isCancelled {
            if await session.pageContains(text) {
                return await outcome("wait", target: "\"\(text)\"", after: start, note: "\"\(text)\" is on the page")
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return BrowserStateFormatter.failure(
            action: "wait",
            target: "\"\(text)\"",
            reason: "it did not appear within \(Int(seconds)) seconds",
            hint: "Look at the page and decide what to do next:"
        ) + "\n" + (await currentView())
    }

    private func handToUser(_ args: [String: Any]) async -> String {
        let reason = ((args["reason"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty else {
            return BrowserStateFormatter.failure(
                action: "ask_user",
                target: nil,
                reason: "`reason` is required",
                hint: "Say what the user should do, like \"Sign in to github.com\"."
            )
        }
        guard answerer != .nobody else {
            return BrowserStateFormatter.failure(
                action: "ask_user",
                target: nil,
                reason: "nobody is here to take the browser in this run",
                hint: "Do not ask again. Finish with browser_done and say what the user needs to do "
                    + "(\(reason)) before this can be retried."
            )
        }
        let start = before()
        let observer = ChatExecutionContext.approvalWaitObserver
        await observer?(true)
        presence?.setState(.waitingForUser(reason: reason))
        let result = await askUser(reason)
        presence?.setState(.running)
        await observer?(false)
        switch result {
        case .completed:
            return await outcome("ask_user", target: nil, after: start, note: "The user is done.", alwaysShowPage: true)
        case .declined:
            return BrowserStateFormatter.failure(
                action: "ask_user",
                target: nil,
                reason: "the user declined",
                hint: "Do not ask again. Finish with browser_done and say what is blocked."
            )
        case .timedOut:
            return BrowserStateFormatter.failure(
                action: "ask_user",
                target: nil,
                reason: "the user did not respond in time",
                hint: "Finish with browser_done and say what is blocked."
            )
        }
    }

    private func done(_ args: [String: Any]) -> String {
        let summary = ((args["summary"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if summary.isEmpty {
            return BrowserStateFormatter.failure(
                action: "done",
                target: nil,
                reason: "`summary` is required",
                hint: "Write what you did and found."
            )
        }
        return "[ok] done"
    }
}
