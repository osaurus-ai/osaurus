//
//  WorkflowAccessView.swift
//  osaurus
//
//  The card a run shows before it starts when it needs macOS access it does
//  not have: what it reads and for which steps, then macOS asks for each,
//  one at a time, and the run starts. Access only System Settings can turn
//  on gets a button there, and the card checks again when Osaurus is in
//  front again. A widget shows it beside Run, the Workflows window as a
//  sheet, and a run from chat as a panel.
//

import AppKit
import SwiftUI

/// One pass through the card, from the explanation to the run starting.
@MainActor
final class WorkflowAccessRequest: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case explain
        case asking
        /// A permission the run cannot do without is off; only System
        /// Settings turns it on.
        case settings
    }

    let id = UUID()
    let workflowID: UUID
    /// What the person pressed Run on: a widget's title or the workflow's name.
    let title: String
    let needs: [WorkflowRunAccess.Need]
    @Published private(set) var statuses: [SystemPermission: WorkflowRunAccess.Status] = [:]
    @Published private(set) var phase: Phase = .explain
    @Published private(set) var asking: SystemPermission?
    @Published private(set) var isChecking = false
    /// Check Again found something still off.
    @Published private(set) var stillOff = false
    /// A popover closed while System Settings was open: shown again once
    /// Osaurus is in front and the access is still off.
    @Published private(set) var reopen = false

    private let onFinish: (_ start: Bool) -> Void
    private var finished = false
    private var closedInSettings = false
    private var activationObserver: NSObjectProtocol?

    /// `onFinish` takes the card down, once: `start` is true when access is
    /// settled and the run should start, false for Not Now.
    init(
        workflowID: UUID, title: String, needs: [WorkflowRunAccess.Need],
        onFinish: @escaping (_ start: Bool) -> Void
    ) {
        self.workflowID = workflowID
        self.title = title
        self.needs = needs
        self.onFinish = onFinish
    }

    /// The card for `workflow`, or nil when the run needs nothing it lacks.
    static func make(
        _ workflow: InstalledWorkflow, title: String? = nil, onFinish: @escaping (_ start: Bool) -> Void
    ) -> WorkflowAccessRequest? {
        let needs = WorkflowRunAccess.missing(workflow)
        guard !needs.isEmpty else { return nil }
        return WorkflowAccessRequest(
            workflowID: workflow.id, title: title ?? workflow.name, needs: needs, onFinish: onFinish)
    }

    var opensApps: [String] {
        needs.filter { $0.permission.isAutomationBased && status($0.permission) == .askable }
            .map { WorkflowRunAccess.name($0.permission) }
    }

    func status(_ permission: SystemPermission) -> WorkflowRunAccess.Status? { statuses[permission] }

    /// Reads where each permission stands. Something granted meanwhile
    /// (System Settings, another run) no longer needs asking.
    func load() async {
        for need in needs { statuses[need.permission] = await WorkflowRunAccess.status(of: need.permission) }
        if !finished, needs.allSatisfy({ statuses[$0.permission] == .granted }) { settle() }
    }

    /// Continue: macOS asks for each, one at a time, in step order.
    func allow() async {
        guard phase == .explain else { return }
        phase = .asking
        for need in needs {
            if statuses[need.permission] == nil {
                statuses[need.permission] = await WorkflowRunAccess.status(of: need.permission)
            }
            guard statuses[need.permission] == .askable, !finished else { continue }
            asking = need.permission
            _ = await SystemPermissionGate.requestFromMacOS(need.permission)
            statuses[need.permission] = await WorkflowRunAccess.status(of: need.permission)
        }
        asking = nil
        settle()
    }

    /// Check Again, and coming back to Osaurus from System Settings.
    func checkAgain(quietly: Bool = false) async {
        guard phase == .settings, !isChecking else { return }
        isChecking = true
        for need in needs where statuses[need.permission] != .granted {
            if await WorkflowRunAccess.recheck(need.permission) { statuses[need.permission] = .granted }
        }
        isChecking = false
        if blockingOff.isEmpty {
            settle()
        } else if !quietly {
            stillOff = true
        } else if closedInSettings {
            reopen = true
        }
    }

    /// The popover is up again.
    func reopened() {
        reopen = false
    }

    func openSettings(_ permission: SystemPermission) {
        SystemPermissionService.shared.openSystemSettings(for: permission)
    }

    func notNow() {
        guard !finished else { return }
        finish()
        onFinish(false)
    }

    /// The card went away without an answer (a popover closed by a click
    /// outside, or by macOS's dialog taking focus). Asks already under way
    /// finish and start the run; a popover closed for System Settings
    /// comes back once.
    func dismissed() {
        switch phase {
        case .asking:
            return
        case .settings where !closedInSettings:
            closedInSettings = true
        default:
            notNow()
        }
    }

    /// Permissions the run cannot do without that are still off. One whose
    /// probe could not decide (the app did not answer) is left to the step.
    var blockingOff: [WorkflowRunAccess.Need] {
        needs.filter { !$0.optional && statuses[$0.permission] == .inSettings }
    }

    private func settle() {
        guard !finished else { return }
        guard blockingOff.isEmpty else {
            phase = .settings
            observeActivation()
            return
        }
        let without = needs.filter { $0.optional && statuses[$0.permission] != .granted }.map(\.permission)
        if !without.isEmpty {
            WorkflowRunAccess.setSkipped(
                WorkflowRunAccess.skipped(for: workflowID).union(without), for: workflowID)
        }
        finish()
        onFinish(true)
    }

    private func observeActivation() {
        guard activationObserver == nil else { return }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.checkAgain(quietly: true) }
        }
    }

    private func finish() {
        finished = true
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = nil
    }

    // MARK: - Copy

    var heading: String { L("\(title) needs access") }

    var intro: String {
        L("\(title) uses \(WorkflowRunAccess.list(needs)). macOS asks for each, one at a time, then it runs.")
    }

    var footnote: String? {
        switch phase {
        case .explain, .asking:
            let apps = opensApps
            guard !apps.isEmpty else { return nil }
            return apps.count == 1
                ? L("\(apps[0]) opens so macOS can ask.") : L("\(WorkflowRunAccess.list(apps)) open so macOS can ask.")
        case .settings:
            return stillOff
                ? L("It is still off. Turn on Osaurus in System Settings, then check again.")
                : L("Turn on Osaurus in System Settings → Privacy & Security, then come back. It runs once access is on.")
        }
    }
}

struct WorkflowAccessView: View {
    enum Chrome {
        /// Beside a widget's Run.
        case popover
        /// A sheet in the Workflows window.
        case sheet
        /// A panel over the app, for a run started from chat.
        case panel
    }

    @Environment(\.theme) private var theme
    @ObservedObject var request: WorkflowAccessRequest
    var chrome: Chrome = .popover

    static let popoverWidth: CGFloat = 360

    var body: some View {
        switch chrome {
        case .popover:
            VStack(alignment: .leading, spacing: theme.space.s12) {
                Text(verbatim: request.heading)
                    .textStyle(.heading)
                    .foregroundStyle(theme.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
                details
                HStack(spacing: theme.space.s8) {
                    Spacer(minLength: theme.space.s8)
                    buttons(size: .compact)
                }
            }
            .padding(theme.space.s16)
            .frame(width: Self.popoverWidth, alignment: .leading)
            .task { await request.load() }
        case .sheet:
            SettingsSheet(
                icon: "lock.shield", title: "Allow access", width: SettingsSheetWidth.compact,
                primary: primaryAction, secondary: .init(label: "Not Now", handler: request.notNow),
                onClose: request.notNow
            ) {
                Text(verbatim: request.heading)
                    .textStyle(.body, weight: 600)
                    .foregroundStyle(theme.text.primary)
                details
            }
            .task { await request.load() }
        case .panel:
            VStack(alignment: .leading, spacing: theme.space.s0) {
                VStack(alignment: .leading, spacing: theme.space.s16) {
                    Text(verbatim: request.heading)
                        .textStyle(.heading)
                        .foregroundStyle(theme.text.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    details
                }
                .padding(theme.settingsSheetInset)
                ThemeHairlineDivider(color: theme.border.default)
                HStack(spacing: theme.settingsControlGap) {
                    Spacer(minLength: theme.space.s8)
                    buttons(size: .regular)
                }
                .padding(.horizontal, theme.settingsSheetInset)
                .padding(.vertical, theme.space.s16)
                .background(theme.surface.subtle)
            }
            .frame(width: SettingsSheetWidth.compact)
            .fixedSize(horizontal: true, vertical: true)
            .clipShape(RoundedRectangle(cornerRadius: theme.radius.xlarge, style: .continuous))
            .settingsChrome(.overlay)
            .task { await request.load() }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            Text(verbatim: request.intro)
                .textStyle(.body)
                .foregroundStyle(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: theme.space.s8) {
                ForEach(request.needs) { need in row(need) }
            }
            if let footnote = request.footnote {
                Text(verbatim: footnote)
                    .textStyle(.caption)
                    .foregroundStyle(request.stillOff ? theme.statusInk(.warning) : theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row(_ need: WorkflowRunAccess.Need) -> some View {
        HStack(alignment: .center, spacing: theme.space.s8) {
            Image(systemName: need.permission.systemIconName)
                .foregroundStyle(theme.text.secondary)
                .frame(width: theme.space.s20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(verbatim: need.permission.displayName)
                    .textStyle(.body, weight: 600)
                    .foregroundStyle(theme.text.primary)
                if let caption = Self.caption(need, title: request.title) {
                    Text(verbatim: caption)
                        .textStyle(.caption)
                        .foregroundStyle(theme.text.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing(need)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func trailing(_ need: WorkflowRunAccess.Need) -> some View {
        if request.asking == need.permission {
            SettingsSpinner(size: .mini)
                .accessibilityLabel(Text(verbatim: L("Asking")))
        } else {
            switch request.status(need.permission) {
            case .granted?:
                Label(L("Allowed"), systemImage: "checkmark.circle.fill")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(theme.statusInk(.success))
                    .help(L("Allowed"))
            case .inSettings? where request.phase == .settings:
                SettingsButton(.secondary, L("Open System Settings"), size: .compact, verbatim: true) {
                    request.openSettings(need.permission)
                }
                .fixedSize()
            default:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func buttons(size: SettingsButtonSize) -> some View {
        SettingsButton(.tertiary, L("Not Now"), size: size, verbatim: true, action: request.notNow)
            .fixedSize()
        switch request.phase {
        case .explain, .asking:
            SettingsButton(
                .primary, L("Continue"), isLoading: request.phase == .asking, size: size, verbatim: true
            ) { Task { await request.allow() } }
            .disabled(request.phase == .asking)
            .keyboardShortcut(.defaultAction)
            .fixedSize()
        case .settings:
            SettingsButton(
                .secondary, request.isChecking ? L("Checking…") : L("Check Again"), size: size, verbatim: true
            ) { Task { await request.checkAgain() } }
            .disabled(request.isChecking)
            .fixedSize()
        }
    }

    private var primaryAction: SettingsSheetFooter.Action {
        switch request.phase {
        case .explain, .asking:
            return .init(label: "Continue", isLoading: request.phase == .asking) { Task { await request.allow() } }
        case .settings:
            return .init(label: "Check Again", isLoading: request.isChecking) { Task { await request.checkAgain() } }
        }
    }

    /// "For Read what is due", with whether the run goes on without it.
    static func caption(_ need: WorkflowRunAccess.Need, title: String) -> String? {
        guard !need.steps.isEmpty else { return nil }
        let steps = need.steps.map { "“\($0)”" }.joined(separator: ", ")
        return need.optional ? L("For \(steps). \(title) still runs without it.") : L("For \(steps)")
    }
}

/// The access card as a panel over the app, for starts that have no
/// popover or sheet of their own (a run from chat, a form's Run).
@MainActor
enum WorkflowAccessPrompt {
    /// Stands in for the panel in tests: answers with whether to start.
    typealias TestPresenter = @Sendable (_ needs: [WorkflowRunAccess.Need]) -> Bool

    @TaskLocal static var presentationOverrideForTests: TestPresenter?

    /// Whether a panel can be shown to the person at this Mac.
    static var canPresent: Bool {
        if presentationOverrideForTests != nil { return true }
        if RuntimeEnvironment.isUnderTests || ChatExecutionContext.autoApproveToolPrompts { return false }
        return ToolPermissionPromptService.Requester.current == .thisMac
    }

    /// Shows the card for `workflow` when its run needs access, then calls
    /// `start` once access is settled. Not Now starts nothing.
    static func runWhenReady(_ workflow: InstalledWorkflow, title: String? = nil, start: @escaping () -> Void) {
        guard canPresent, !WorkflowRunAccess.missing(workflow).isEmpty else {
            start()
            return
        }
        Task { @MainActor in
            if await ask(workflow, title: title) { start() }
        }
    }

    /// True when the run may start: nothing was missing, or the person
    /// settled every permission it cannot do without.
    static func ask(_ workflow: InstalledWorkflow, title: String? = nil) async -> Bool {
        let needs = WorkflowRunAccess.missing(workflow)
        guard !needs.isEmpty else { return true }
        if let presenter = presentationOverrideForTests { return presenter(needs) }
        guard canPresent else { return true }
        let id = UUID()
        let answer = Answer()
        let request = WorkflowAccessRequest(
            workflowID: workflow.id, title: title ?? workflow.name, needs: needs
        ) { start in
            ToolPermissionPromptService.dismissAheadCard(id: id)
            answer.give(start)
        }
        let observer = ChatExecutionContext.approvalWaitObserver
        await observer?(true)
        let start = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer.continuation = continuation
                let view = WorkflowAccessView(request: request, chrome: .panel)
                    .environment(\.theme, ThemeManager.shared.currentTheme)
                ToolPermissionPromptService.presentAheadOfQueue(
                    .init(
                        id: id, view: AnyView(view),
                        onReturn: { Task { @MainActor in await request.allow() } },
                        onEscape: { request.notNow() }))
            }
        } onCancel: {
            Task { @MainActor in request.notNow() }
        }
        await observer?(false)
        return start
    }

    @MainActor
    private final class Answer {
        var continuation: CheckedContinuation<Bool, Never>?

        func give(_ start: Bool) {
            continuation?.resume(returning: start)
            continuation = nil
        }
    }
}

/// The access card as a popover from what it is placed behind (a widget's
/// Run). Shown again when the card needs the person after closing: access
/// only System Settings turns on, or a return from there with it still off.
struct WorkflowAccessPopoverAnchor: View {
    @ObservedObject var request: WorkflowAccessRequest
    @State private var isPresented = false

    var body: some View {
        Color.clear
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                WorkflowAccessView(request: request, chrome: .popover)
            }
            .onAppear { isPresented = true }
            .onChange(of: isPresented) { _, shown in if !shown { request.dismissed() } }
            .onChange(of: request.phase) { _, phase in if phase == .settings { isPresented = true } }
            .onChange(of: request.reopen) { _, reopen in
                guard reopen else { return }
                request.reopened()
                isPresented = true
            }
            .accessibilityHidden(true)
    }
}

private struct WorkflowAccessSheet: ViewModifier {
    @Environment(\.theme) private var theme
    @Binding var request: WorkflowAccessRequest?

    func body(content: Content) -> some View {
        content.sheet(item: $request) { request in
            WorkflowAccessView(request: request, chrome: .sheet)
                .environment(\.theme, theme)
                .onDisappear { request.dismissed() }
        }
    }
}

extension View {
    /// The access card as a sheet while `request` is set.
    func workflowAccessSheet(_ request: Binding<WorkflowAccessRequest?>) -> some View {
        modifier(WorkflowAccessSheet(request: request))
    }
}
