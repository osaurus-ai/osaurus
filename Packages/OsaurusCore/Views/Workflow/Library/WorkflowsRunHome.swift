//
//  WorkflowsRunHome.swift
//  osaurus
//
//  The Workflows window's home, a fixed size whatever the library holds:
//  the title with four stats that are always there (the library, what
//  runs on its own, what needs you, what is running), New Workflow and
//  ⋯; then workflows being added, drafts to continue, what needs you,
//  what is running now, pinned and recently used workflows, collections,
//  Get Started while it has steps left, and a quiet link to the Store.
//

import SwiftUI

extension WorkflowsView {
    var workflowsHome: some View {
        VStack(alignment: .leading, spacing: theme.space.s32) {
            homeHeader
            WorkflowsInstalling()
            WorkflowsHomeSections(
                windowState: windowState, overview: windowState.workflowsOverview,
                menu: { libraryMenu($0) },
                open: { openItem($0) },
                onSetUp: { setupSubject = .setup($0) },
                onOpenRun: openRun)
            WorkflowsGetStarted(windowState: windowState, overview: windowState.workflowsOverview, onRun: runOrSetUp)
            VStack(alignment: .leading, spacing: theme.space.s8) {
                WorkflowsStoreLink()
                PublishedByYouLine(kind: .workflow, anchor: "workflows.publishedByYou")
            }
        }
    }

    /// The title, its four stats, New Workflow, and ⋯ for the rest.
    private var homeHeader: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack(alignment: .center, spacing: theme.space.s12) {
                Text("Workflows", bundle: .module)
                    .textStyle(.title)
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: theme.space.s12)
                HStack(spacing: theme.space.s8) {
                    SettingsButton(.secondary, "New Workflow", icon: "plus") {
                        withAnimation(theme.motion.quick) { windowState.showNewWorkflow() }
                    }
                    .help(L("Describe a task and Osaurus builds it"))
                    .settingsLandingAnchor("workflows.architect")
                    homeMenu
                }
                .fixedSize()
            }
            WorkflowsHomeStats(windowState: windowState, overview: windowState.workflowsOverview)
        }
    }

    private var homeMenu: some View {
        SettingsOverflowMenu(help: "More") {
            Button(action: chooseFile) { Label(L("Import from File…"), systemImage: "doc.badge.plus") }
            Button { WorkflowsSidebar.openStore() } label: {
                Label(L("Browse the Store"), systemImage: "storefront")
            }
            Divider()
            Button { showingConnections = true } label: { Label(L("Connections"), systemImage: "link") }
            Button {
                managementState.selectedTab = .automations
                AppDelegate.shared?.showManagementWindow(initialTab: .automations)
            } label: {
                Label(L("All Automations"), systemImage: "bolt")
            }
        }
        .background(Color.clear.settingsLandingAnchor("workflows.importExport"))
        .background(Color.clear.settingsLandingAnchor("workflows.connections"))
        .background(Color.clear.settingsLandingAnchor("workflows.automations"))
    }
}

// MARK: - Stats

/// Home's four stats, always in this order and always there, so nothing
/// shifts as counts change. Each one opens what it counts.
struct WorkflowsHomeStats: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    @ObservedObject var overview: WorkflowsOverviewModel
    @ObservedObject private var installed = InstalledWorkflowStore.shared
    @ObservedObject private var hostedLinks = HostedWorkflowLinkStore.shared
    @ObservedObject private var live = WorkflowLiveRuns.shared

    var body: some View {
        let stats = WorkflowsHomeSections.model(overview: overview, installed: installed, hostedLinks: hostedLinks, live: live).stats
        FlowLayout(spacing: theme.space.s16) {
            WorkflowsHomeStat(label: WorkflowsHomeModel.libraryStat(stats.library), lead: .icon("square.grid.2x2")) {
                windowState.selectWorkflowsPage(.library(.all), fromSidebar: true)
            }
            WorkflowsHomeStat(label: WorkflowsHomeModel.runOnOwnStat(stats.runOnOwn), lead: .icon("repeat")) {
                windowState.selectWorkflowsPage(.library(.runsOnItsOwn), fromSidebar: true)
            }
            WorkflowsHomeStat(
                label: WorkflowsHomeModel.needYouStat(stats.needYou),
                lead: .dot(stats.needYou > 0 ? theme.statusInk(.warning) : nil, pulses: false),
                isStrong: stats.needYou > 0
            ) {
                windowState.showWorkflowsHome(scrolledTo: WorkflowsHomeSection.needsYou)
            }
            .disabled(stats.needYou == 0)
            WorkflowsHomeStat(
                label: WorkflowsHomeModel.runningStat(stats.running),
                lead: .dot(stats.running > 0 ? theme.statusInk(.info) : nil, pulses: stats.running > 0),
                isStrong: stats.running > 0
            ) {
                windowState.showWorkflowsActivity(.init(focusRunning: true))
            }
        }
        .settingsLandingAnchor("workflows.homeStats")
        .animation(theme.motion.quick, value: stats)
    }
}

/// One stat: a small mark and its words, a link that opens what it counts.
struct WorkflowsHomeStat: View {
    enum Lead {
        case icon(String)
        /// Muted when nil; pulses while something is going.
        case dot(Color?, pulses: Bool)
    }

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let label: String
    let lead: Lead
    var isStrong = false
    let action: () -> Void
    @State private var isHovered = false
    @State private var pulse = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: theme.space.s6) {
                switch lead {
                case .icon(let name):
                    Image(systemName: name)
                        .glyphSize(.footnote, weight: .medium)
                        .foregroundStyle(theme.text.tertiary)
                case .dot(let color, let pulses):
                    Circle()
                        .fill(color ?? theme.text.tertiary)
                        .frame(width: theme.space.s6, height: theme.space.s6)
                        .opacity(pulses && pulse ? 0.35 : 1)
                        .onAppear { if pulses && !reduceMotion { startPulse() } }
                        .onChange(of: pulses) { _, on in on && !reduceMotion ? startPulse() : stopPulse() }
                }
                Text(verbatim: label)
                    .font(SettingsFont.rowDescription)
                    .fontWeight(isStrong ? .medium : .regular)
                    .foregroundStyle(
                        !isEnabled ? theme.text.tertiary
                            : isHovered ? theme.text.primary : isStrong ? theme.text.primary : theme.text.secondary)
                    .underline(isHovered && isEnabled)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .pointingHandCursor()
        .accessibilityLabel(Text(verbatim: label))
    }

    private func startPulse() {
        withAnimation(theme.motion.loop(.easeInOut, duration: 0.9, autoreverses: true)) { pulse = true }
    }

    private func stopPulse() {
        withAnimation(theme.motion.quick) { pulse = false }
    }
}

// MARK: - Store

/// The foot of Home: a quiet way to the workflows other people made.
struct WorkflowsStoreLink: View {
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.space.s4) {
            Text("Looking for more?", bundle: .module)
                .font(SettingsFont.footnote)
                .foregroundStyle(theme.text.tertiary)
            WorkflowTextLink(title: L("Browse the Osaurus Store")) { WorkflowsSidebar.openStore() }
        }
        .settingsLandingAnchor("workflows.storeCard")
    }
}

// MARK: - Installing

/// Workflows being added in the background: their downloads and setup,
/// what needs the person, and what stopped. Show reopens the installer.
/// Hidden when nothing is being added; a finished one leaves for Your
/// Workflows.
struct WorkflowsInstalling: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var coordinator = WorkflowInstallCoordinator.shared
    @State private var cancelling: WorkflowInstallCoordinator.Job?

    private var shown: [WorkflowInstallCoordinator.Job] {
        coordinator.jobs.filter { if case .done = $0.phase { false } else { true } }
    }

    var body: some View {
        let shown = shown
        Group {
            if !shown.isEmpty {
                SettingsSection(title: "Installing", layout: .plain) {
                    WorkflowRowList(items: shown) { job in
                        row(job)
                    }
                    .animation(theme.motion.standard, value: shown.map(\.id))
                }
                .settingsLandingAnchor("workflows.installing")
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(theme.motion.standard, value: shown.isEmpty)
        .themedAlert(
            L("Cancel Install?"),
            isPresented: Binding(get: { cancelling != nil }, set: { if !$0 { cancelling = nil } }),
            message: cancelling.map { L("Downloads Osaurus started for \($0.name) stop, and the workflow is not added.") },
            primaryButton: .destructive(L("Cancel Install")) {
                if let job = cancelling { coordinator.cancel(job.id) }
                cancelling = nil
            },
            secondaryButton: .cancel(L("Keep Installing")))
    }

    private func row(_ job: WorkflowInstallCoordinator.Job) -> some View {
        WorkflowRunRow(
            status: Self.status(job.phase), title: job.name, line: Self.line(job),
            lineIsProblem: { if case .failed = job.phase { true } else { false } }(),
            onOpen: { WorkflowInstallCoordinator.show(job) }
        ) {
            switch job.phase {
            case .running:
                SettingsButton(.secondary, "Cancel", size: .extraSmall, help: "Stop adding this workflow") {
                    cancelling = job
                }
            case .needsYou:
                SettingsButton(.primary, "Answer", size: .extraSmall) { WorkflowInstallCoordinator.show(job) }
            case .failed:
                SettingsButton(.secondary, "Try Again", size: .extraSmall) { coordinator.retry(job.id) }
            case .done:
                EmptyView()
            }
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    static func status(_ phase: WorkflowInstallCoordinator.Phase) -> WorkflowRunStatus {
        switch phase {
        case .running: return .running
        case .needsYou: return .awaitingUser
        case .failed: return .failed
        case .done: return .completed
        }
    }

    /// "42% · Downloading the image model · About 5 minutes left".
    static func line(_ job: WorkflowInstallCoordinator.Job) -> String {
        switch job.phase {
        case .running:
            return ["\(Int((job.progress * 100).rounded(.down)))%", job.activity,
                job.remaining.map(WorkflowInstallCoordinator.remainingText)]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        case .needsYou: return L("Needs one more answer from you")
        case .failed(let message): return message
        case .done: return L("Ready")
        }
    }
}

// MARK: - Running now

/// Runs going right now, whoever started them (you, an agent, an
/// automation), plus ones that ended moments ago, newest first. A run
/// waiting on you is under Needs You on Home and in Activity's list
/// instead. Hidden when nothing is going. Home and Activity share it.
struct WorkflowsRunningNow: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var live = WorkflowLiveRuns.shared
    @ObservedObject private var installed = InstalledWorkflowStore.shared
    /// Marks the card for a moment, when a link asked for it.
    var isHighlighted = false
    /// Home's link to the whole list.
    var onAllActivity: (() -> Void)? = nil
    let onOpen: (WorkflowLiveRuns.Summary) -> Void

    @State private var now = Date()

    static func shown(_ runs: some Sequence<WorkflowLiveRuns.Summary>, now: Date) -> [WorkflowLiveRuns.Summary] {
        runs.filter { run in
            guard let finished = run.finishedAt, !run.isGoing else { return run.status == .running }
            return now.timeIntervalSince(finished) < WorkflowRunPresentation.lingerInterval
        }
        .sorted { lhs, rhs in lhs.isGoing != rhs.isGoing ? lhs.isGoing : lhs.startedAt > rhs.startedAt }
    }

    var body: some View {
        let shown = Self.shown(live.byRun.values, now: now)
        Group {
            if !shown.isEmpty {
                SettingsSection(title: "Running Now", layout: .plain) {
                    if let onAllActivity { WorkflowTextLink(title: L("Open Activity"), action: onAllActivity) }
                } content: {
                    WorkflowRowList(items: shown) { run in
                        WorkflowRunningRow(
                            run: run, workflow: installed.workflow(id: run.workflowID), onOpen: { onOpen(run) })
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: theme.radius.large, style: .continuous)
                            .strokeBorder(theme.border.focus, lineWidth: theme.stroke.focus)
                            .opacity(isHighlighted ? 1 : 0)
                    }
                    .animation(theme.motion.standard, value: shown.map(\.id))
                    .animation(theme.motion.slow, value: isHighlighted)
                }
                .settingsLandingAnchor("workflows.runningNow")
                .transition(.opacity)
            }
        }
        .animation(theme.motion.standard, value: shown.isEmpty)
        .task(id: nextExpiry(shown)) {
            guard let expiry = nextExpiry(shown) else { return }
            let wait = max(0, expiry.timeIntervalSinceNow) + 0.05
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            now = Date()
        }
        .onChange(of: live.byRun.count) { _, _ in now = Date() }
    }

    /// When the soonest-ending linger runs out, so the list drops it.
    private func nextExpiry(_ shown: [WorkflowLiveRuns.Summary]) -> Date? {
        shown.compactMap { run in
            run.isGoing ? nil : run.finishedAt?.addingTimeInterval(WorkflowRunPresentation.lingerInterval)
        }.min()
    }
}

/// A run going now: its workflow, who started it, the step it is on over
/// a plain bar, then Stop and Open. One that just ended says how.
struct WorkflowRunningRow: View {
    @Environment(\.theme) private var theme
    let run: WorkflowLiveRuns.Summary
    let workflow: InstalledWorkflow?
    let onOpen: () -> Void
    @State private var isHovered = false

    var body: some View {
        WorkflowRowFit {
            WorkflowFaceTile(
                face: workflow?.face ?? WorkflowFace.derived(name: run.workflowName, tags: [], summary: nil),
                size: (theme.space.s24 + theme.space.s4))
        } info: {
            VStack(alignment: .leading, spacing: theme.space.s4) {
                HStack(spacing: theme.space.s8) {
                    Text(verbatim: workflow?.name ?? run.workflowName)
                        .textStyle(.label, weight: 500)
                        .foregroundStyle(theme.text.primary)
                        .lineLimit(1)
                    WorkflowStartedByLabel(caller: run.caller)
                }
                Text(verbatim: line)
                    .textStyle(.caption)
                    .foregroundStyle(run.status == .failed ? theme.statusInk(.error) : theme.text.secondary)
                    .lineLimit(1)
                if run.isGoing {
                    SettingsProgressBar(
                        value: Double(max(0, run.step - 1)) / Double(max(1, run.stepCount)),
                        tint: WorkflowRunStyle.color(run.status, theme: theme))
                        .accessibilityLabel(Text("Progress", bundle: .module))
                }
            }
        } actions: {
            if run.status == .running {
                SettingsButton(.tertiary, "Stop", icon: "stop.fill", size: .compact, help: "Stop this run") {
                    WorkflowRunService.shared.cancel(run.id)
                }
            }
            SettingsButton(.secondary, "Open", size: .compact, action: onOpen)
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s12)
        .background { if isHovered { theme.surface.hover } }
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text("Open", bundle: .module), onOpen)
        .transition(.opacity)
    }

    private var line: String {
        run.isGoing
            ? run.progress(stepName: run.stepName(in: workflow?.definition))
            : WorkflowRunPresentation.shortStatus(run.status)
    }
}

/// A row's face, words, and buttons on one line; where the words would
/// get squeezed, the buttons drop under them.
struct WorkflowRowFit<Face: View, Info: View, Actions: View>: View {
    @Environment(\.theme) private var theme
    @ViewBuilder let face: () -> Face
    @ViewBuilder let info: () -> Info
    @ViewBuilder let actions: () -> Actions

    private static var minInfoWidth: CGFloat { 220 }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: theme.space.s12) {
                face()
                info().frame(minWidth: Self.minInfoWidth, maxWidth: .infinity, alignment: .leading)
                HStack(spacing: theme.space.s6) { actions() }.fixedSize()
            }
            VStack(alignment: .leading, spacing: theme.space.s8) {
                HStack(alignment: .top, spacing: theme.space.s12) {
                    face()
                    info().frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: theme.space.s6) {
                    Spacer(minLength: 0)
                    actions()
                }
            }
        }
    }
}
