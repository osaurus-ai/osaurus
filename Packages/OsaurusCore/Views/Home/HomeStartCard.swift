//
//  HomeStartCard.swift
//  osaurus
//
//  Home's Start card. A thin strip of the setup window's landscape, then
//  one question with a few answers. Picking one says what it reads, what
//  it never does and where the answer is written before macOS asks; the
//  task's own widget fills in on the card, and the agent that did it is
//  introduced after, with two more of its jobs to try.
//

import SwiftUI

struct HomeStartCard: View {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var systemReducesTransparency
    let windowState: ChatWindowState
    @ObservedObject var model: HomeFirstRunModel = .shared
    /// Nil follows the system's Reduce Transparency.
    var reducesTransparency: Bool?
    @ObservedObject private var agents = AgentManager.shared

    var body: some View {
        let flat = reducesTransparency ?? systemReducesTransparency
        VStack(alignment: .leading, spacing: theme.space.s0) {
            if !flat {
                // Inside the card's border, which it would otherwise cover.
                HomeStartStrip()
                    .clipShape(
                        UnevenRoundedRectangle(
                            topLeadingRadius: theme.radius.large - theme.stroke.default,
                            topTrailingRadius: theme.radius.large - theme.stroke.default, style: .continuous)
                    )
                    .padding([.horizontal, .top], theme.stroke.default)
            }
            content
                .id(phaseKey)
                .transition(.opacity)
                .padding(.horizontal, theme.space.s20)
                .padding(.top, flat ? theme.space.s20 : theme.space.s8)
                .padding(.bottom, theme.space.s20)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.card)
        .animation(reduceMotion ? theme.motion.quick : OnboardingMotion.gentle, value: phaseKey)
        .task(id: phaseKey) {
            model.refresh(windowAgent: windowState.agentId)
            model.noteShown()
            // A download finishing or a model being chosen changes what
            // can run; the card follows without being reopened.
            while !Task.isCancelled, model.waitsOnSomething {
                try? await Task.sleep(for: .seconds(3))
                model.refresh(windowAgent: windowState.agentId)
            }
        }
    }

    private var phaseKey: String {
        switch model.phase {
        case .choose: return "choose"
        case .access(let task): return "access-\(task.rawValue)"
        case .denied(let task): return "denied-\(task.rawValue)"
        case .running(_, let id, _): return "running-\(id)"
        case .done(_, let id, _): return "done-\(id)"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .choose:
            HomeStartChoices(windowState: windowState, model: model)
        case .access(let task):
            HomeStartAccess(task: task, agent: agent(task), windowState: windowState, model: model)
        case .denied(let task):
            HomeStartRefusal(task: task, model: model)
        case .running(let task, let id, let isNext):
            HomeStartResult(
                task: task, workflowID: id, isNext: isNext, finished: false, agent: agent(task),
                windowState: windowState, model: model)
        case .done(let task, let id, let isNext):
            HomeStartResult(
                task: task, workflowID: id, isNext: isNext, finished: true, agent: agent(task),
                windowState: windowState, model: model)
        }
    }

    private func agent(_ task: FirstTask) -> Agent? {
        agents.agents.first { $0.teammate == task.teammate }
    }
}

// MARK: - Landscape strip

/// The setup window's landscape for this time of day, low and faded into
/// the card, so setup seems to open onto Home. Left out under Reduce
/// Transparency, where the card is a plain card.
private struct HomeStartStrip: View {
    @Environment(\.theme) private var theme

    /// Where the hills meet the sky in the scene art, from its top.
    private static let horizon: CGFloat = 0.68

    @State private var image: NSImage?

    var body: some View {
        let scene = OnboardingScene.current()
        let height = theme.space.s48 + theme.space.s16
        ZStack(alignment: .top) {
            if let image, image.size.width > 0 {
                GeometryReader { proxy in
                    let imageHeight = proxy.size.width * image.size.height / image.size.width
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: proxy.size.width, height: imageHeight)
                        .offset(y: height * 0.5 - imageHeight * Self.horizon)
                        .opacity(theme.isDark ? 0.5 : 0.7)
                }
            }
            LinearGradient(
                stops: [.init(color: .clear, location: 0.45), .init(color: theme.surface.raised, location: 1)],
                startPoint: .top, endPoint: .bottom)
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: scene) {
            image = OnboardingBackdropPlates.cachedSharp(scene)
            image = await OnboardingBackdropPlates.loadSharp(scene)
        }
        .onAppear { OnboardingBackdropPlates.viewerAppeared() }
        .onDisappear { OnboardingBackdropPlates.viewerDisappeared() }
    }
}

// MARK: - Choose

private struct HomeStartChoices: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    @ObservedObject var model: HomeFirstRunModel

    var body: some View {
        let primary = FirstTask.primary.filter(model.available.contains)
        let more = FirstTask.more.filter(model.available.contains)
        VStack(alignment: .leading, spacing: theme.space.s16) {
            VStack(alignment: .leading, spacing: theme.space.s4) {
                Text("What would you like to try first?", bundle: .module)
                    .font(SettingsFont.cardTitle)
                    .foregroundStyle(theme.text.primary)
                    .accessibilityAddTraits(.isHeader)
                if model.skippedToCloudNotice == nil { HomeStartWhereItRuns(brain: model.brain) }
            }
            if let notice = modelNotice { notice }
            VStack(spacing: theme.space.s2) {
                ForEach(Array(primary.enumerated()), id: \.element) { index, task in
                    row(task).homeStartReveal(index, model: model)
                }
                HomeStartRow(
                    symbol: "bubble.left.and.bubble.right", title: L("Ask a question"),
                    detail: L("Chat with Osaurus about anything."), chip: nil
                ) { model.ask(in: windowState) }
                .homeStartReveal(primary.count, model: model)
                if model.showsMore {
                    ForEach(more, id: \.self) { task in row(task).transition(.opacity) }
                }
            }
            HStack(spacing: theme.space.s12) {
                if !more.isEmpty, !model.showsMore {
                    WorkflowTextLink(title: L("More ideas"), icon: "chevron.down") {
                        withAnimation(theme.motion.standard) { model.showsMore = true }
                    }
                }
                Spacer(minLength: theme.space.s0)
                WorkflowTextLink(title: L("Skip for now")) { model.skip() }
                    .help(L("You can bring this back from Customize Home."))
            }
        }
        .onAppear { model.markRevealed() }
    }

    private func row(_ task: FirstTask) -> some View {
        let readiness = model.readiness(of: task)
        return HomeStartRow(
            symbol: task.symbol, title: task.title, detail: task.detail, chip: chip(task, readiness),
            isEnabled: readiness != .waitsForDownload && readiness != .noModel
        ) {
            if case .needsSetup = readiness, let workflow = InstalledWorkflowStore.shared.workflow(templateID: task.templateID) {
                HomeWidgetRunner.openSetup(workflow, in: windowState)
            } else {
                model.pick(task)
            }
        }
    }

    private func chip(_ task: FirstTask, _ readiness: FirstTaskReadiness) -> String {
        switch readiness {
        case .ready: return task.uses
        case .waitsForDownload: return L("After the download")
        case .noModel: return L("Needs a model")
        case .needsSetup: return L("Needs setting up")
        }
    }

    /// The model, said in place: none chosen, the private one still
    /// downloading with what works meanwhile, or Osaurus Cloud that Skip
    /// setup chose.
    private var modelNotice: AnyView? {
        if let text = model.skippedToCloudNotice {
            return AnyView(
                HomeStartNotice(symbol: "cloud", text: text) {
                    SettingsButton(.secondary, "Use This Mac", size: .compact) {
                        AppDelegate.shared?.showManagementWindow(initialTab: .models)
                    }
                    .help(L("Download a model that runs on this Mac, in Local Models."))
                })
        }
        let states = model.readiness.values
        if !states.isEmpty, states.allSatisfy({ $0 == .noModel }) {
            return AnyView(
                HomeStartNotice(
                    symbol: "cpu",
                    text: L("Osaurus needs a model to write its answers. Choose one, and these will be ready.")
                ) {
                    SettingsButton(.secondary, "Choose a Model", size: .compact) {
                        AppDelegate.shared?.showManagementWindow(initialTab: .models)
                    }
                })
        }
        if model.brain == .bridged || model.brain == .downloadingLocked {
            return AnyView(
                HomeStartNotice(
                    symbol: "arrow.down.circle",
                    text: L(
                        "Your private model is downloading. You can look something up or ask a question now; the rest waits until it is ready."
                    )
                ) { EmptyView() })
        }
        return nil
    }
}

/// One answer on the card: what it is, what you get, and what it uses.
private struct HomeStartRow: View {
    @Environment(\.theme) private var theme
    let symbol: String
    /// Already localized.
    let title: String
    let detail: String
    let chip: String?
    var isEnabled = true
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: theme.space.s12) {
                SettingsIconTile(icon: symbol)
                SettingsRowText(compact: true) {
                    Text(verbatim: title)
                } description: {
                    Text(verbatim: detail)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let chip {
                    StatusChip(chip, tone: .neutral)
                        .fixedSize()
                }
                SettingsChevron()
            }
            .padding(.horizontal, theme.space.s8)
            .padding(.vertical, theme.space.s8)
            .contentShape(Rectangle())
            .settingsChrome(isHovering && isEnabled ? .hover : nil)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.55)
        .pointingHandCursor()
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

/// A calm line with an icon and an optional action, never a warning tone.
private struct HomeStartNotice<Action: View>: View {
    @Environment(\.theme) private var theme
    let symbol: String
    /// Already localized.
    let text: String
    @ViewBuilder let action: () -> Action

    var body: some View {
        HStack(alignment: .center, spacing: theme.space.s12) {
            Image(systemName: symbol)
                .glyphSize(.body, weight: .medium)
                .foregroundStyle(theme.text.secondary)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(SettingsFont.body)
                .foregroundStyle(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            action()
        }
        .padding(theme.space.s12)
        .settingsChrome(.inset)
        .accessibilityElement(children: .combine)
    }
}

/// "Runs on this Mac" or "Uses Osaurus Cloud", with an icon so it is not
/// read from color.
private struct HomeStartWhereItRuns: View {
    @Environment(\.theme) private var theme
    let brain: OnboardingBrainState

    var body: some View {
        if let line = HomeFirstRunBrain.line(brain, offline: RemoteProviderManager.shared.isOffline) {
            Label {
                Text(verbatim: line)
            } icon: {
                Image(systemName: brain.disclosedProvider == nil && brain != .bridged ? "desktopcomputer" : "cloud")
                    .glyphSize(.tiny, weight: .medium)
            }
            .font(SettingsFont.caption)
            .foregroundStyle(theme.text.tertiary)
        }
    }
}

// MARK: - Access

private struct HomeStartAccess: View {
    @Environment(\.theme) private var theme
    let task: FirstTask
    let agent: Agent?
    let windowState: ChatWindowState
    @ObservedObject var model: HomeFirstRunModel

    @Environment(\.settingsBackPlacement) private var backPlacement

    var body: some View {
        let granted = model.access.isGranted(task.access)
        VStack(alignment: .leading, spacing: theme.space.s16) {
            if backPlacement == .inline {
                WorkflowTextLink(title: L("Back"), icon: "chevron.left") { model.chooseAnother() }
            }
            HStack(alignment: .top, spacing: theme.space.s12) {
                HomeStartAvatar(agent: agent, teammate: task.teammate, diameter: theme.space.s32)
                VStack(alignment: .leading, spacing: theme.space.s6) {
                    Text(verbatim: task.title)
                        .font(SettingsFont.cardTitle)
                        .foregroundStyle(theme.text.primary)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: sentence(granted: granted))
                        .font(SettingsFont.body)
                        .foregroundStyle(theme.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let disclosure = HomeFirstRunBrain.disclosure(model.brain, task: task) {
                        Text(verbatim: disclosure)
                            .font(SettingsFont.body)
                            .foregroundStyle(theme.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HomeStartWhereItRuns(brain: model.brain)
                }
            }
            if task.access == .topic { topicField }
            if let problem = model.problem {
                Text(verbatim: problem)
                    .font(SettingsFont.body)
                    .foregroundStyle(theme.text.secondary)
            }
            HStack(spacing: theme.space.s8) {
                SettingsButton(
                    .primary, task.startButton(granted: granted), isLoading: model.isRequesting, size: .regular,
                    verbatim: true
                ) {
                    Task { await model.allowAndStart(task, windowAgent: windowState.agentId) }
                }
                .disabled(task.access == .topic && model.cleanedTopic.isEmpty)
                SettingsButton(.secondary, "Try Something Else") { model.chooseAnother() }
            }
        }
        .settingsTitleBarBack(
            SettingsBackDestination(title: L("Getting started"), verbatim: true) { model.chooseAnother() })
    }

    /// What it reads, what it never does, and whether macOS will ask.
    private func sentence(granted: Bool) -> String {
        let name = agent?.displayName ?? task.teammate.rawValue.capitalized
        var parts = [task.reads(agent: name), task.never]
        switch task.access {
        case .permissions(let required, let optional) where !granted:
            parts.append(required.count + optional.count > 1 ? L("macOS will ask you once for each.") : L("macOS will ask you once."))
        case .downloadsFolder:
            parts.append(L("macOS may ask you once."))
        default:
            break
        }
        return parts.joined(separator: " ")
    }

    private var topicField: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            SettingsTextField(
                placeholder: L("What should it look into?"), text: $model.topic, autofocus: true,
                onSubmit: { Task { await model.allowAndStart(task, windowAgent: windowState.agentId) } })
            HStack(spacing: theme.space.s8) {
                Text("For example:", bundle: .module)
                    .font(SettingsFont.caption)
                    .foregroundStyle(theme.text.tertiary)
                ForEach(FirstTask.topicExamples, id: \.self) { example in
                    SettingsButton(.secondary, example, size: .compact, verbatim: true) { model.topic = example }
                }
            }
        }
    }
}

// MARK: - Refusal

private struct HomeStartRefusal: View {
    @Environment(\.theme) private var theme
    let task: FirstTask
    @ObservedObject var model: HomeFirstRunModel

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s16) {
            HStack(alignment: .top, spacing: theme.space.s12) {
                Image(systemName: "hand.raised")
                    .glyphSize(.body, weight: .medium)
                    .foregroundStyle(theme.text.secondary)
                    .accessibilityHidden(true)
                Text(verbatim: task.refusal ?? "")
                    .font(SettingsFont.body)
                    .foregroundStyle(theme.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: theme.space.s8) {
                SettingsButton(.primary, "Try Something Else") { model.chooseAnother() }
                if let permission = deniedPermission {
                    SettingsButton(.secondary, "Open System Settings") {
                        SystemPermissionService.shared.openSystemSettings(for: permission)
                    }
                }
            }
        }
    }

    private var deniedPermission: SystemPermission? {
        guard case .permissions(let required, _) = task.access else {
            return task.access == .downloadsFolder ? .disk : nil
        }
        return required.first { !model.access.isPermissionGranted($0) } ?? required.first
    }
}

// MARK: - Result

private struct HomeStartResult: View {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let task: FirstTask
    let workflowID: UUID
    let isNext: Bool
    let finished: Bool
    let agent: Agent?
    let windowState: ChatWindowState
    @ObservedObject var model: HomeFirstRunModel
    @ObservedObject private var installed = InstalledWorkflowStore.shared

    @State private var scheduled = false

    var body: some View {
        let workflow = installed.workflow(id: workflowID)
        VStack(alignment: .leading, spacing: theme.space.s16) {
            header(workflow)
            if let workflow {
                WidgetFrame(
                    workflow: workflow, entry: HomeBoardStarters.firstEntry(workflow), windowState: windowState,
                    linksToWorkflow: false
                )
                .fixedSize(horizontal: false, vertical: true)
                .task(id: workflow.id) { HomeWidgetModel.shared.track([workflow.id]) }
            }
            if finished {
                HomeStartReveal(task: task, agent: agent, animates: !isNext)
                if let workflow { everyDay(workflow) }
                nextSteps
                Text("That's it. This now lives on Home, and you can ask Osaurus for anything else.", bundle: .module)
                    .font(SettingsFont.body)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: theme.space.s8) {
                    SettingsButton(.primary, "Done") { model.finish() }
                    SettingsButton(.secondary, "Try Something Else") { model.chooseAnother() }
                }
            } else {
                HStack(spacing: theme.space.s8) {
                    WorkflowTextLink(title: L("Try something else")) { model.chooseAnother() }
                    Spacer(minLength: theme.space.s0)
                }
            }
        }
    }

    @ViewBuilder
    private func header(_ workflow: InstalledWorkflow?) -> some View {
        HStack(alignment: .center, spacing: theme.space.s8) {
            if finished, model.isFirstResult {
                HomeStartCheckmark()
                StatusChip(L("Your first result"), tone: .neutral)
                    .transition(.opacity)
            } else {
                Text(verbatim: workflow?.name ?? task.title)
                    .font(SettingsFont.cardTitle)
                    .foregroundStyle(theme.text.primary)
            }
            Spacer(minLength: theme.space.s0)
            if !finished {
                Text(verbatim: L("\(agent?.displayName ?? task.teammate.rawValue.capitalized) is on it."))
                    .font(SettingsFont.caption)
                    .foregroundStyle(theme.text.tertiary)
            }
        }
    }

    /// One opt-in link for a result worth having every day. Nothing is
    /// scheduled until it is clicked.
    @ViewBuilder
    private func everyDay(_ workflow: InstalledWorkflow) -> some View {
        if !isNext, !scheduled, let preset = WorkflowsGetStartedModel.suggestedPreset(workflow),
            case .schedule = preset.kind
        {
            WorkflowTextLink(title: L("Have this ready \(WorkflowsGetStartedModel.phrase(preset.kind))"), icon: "clock") {
                WorkflowAutomationPresetAction.perform(
                    preset.kind, for: workflow, onClose: { scheduled = true },
                    onOpenPage: { intent in windowState.showWorkflowAutomation(workflowID: workflow.id, intent: intent) })
            }
        }
    }

    @ViewBuilder
    private var nextSteps: some View {
        let next = task.tryNext.filter { installed.workflow(templateID: $0.templateID) != nil }
        if !next.isEmpty {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                Text("Try next", bundle: .module)
                    .font(SettingsFont.sectionTitle)
                    .foregroundStyle(theme.text.primary)
                HStack(spacing: theme.space.s8) {
                    ForEach(next) { item in
                        SettingsButton(.secondary, item.title, icon: task.symbol, size: .compact, verbatim: true) {
                            model.tryNext(item, after: task, windowAgent: windowState.agentId)
                        }
                    }
                }
            }
        }
    }
}

/// The agent that did it: its avatar settling in with one soft overshoot,
/// and one line about what it does.
private struct HomeStartReveal: View {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let task: FirstTask
    let agent: Agent?
    let animates: Bool

    @State private var settled = false

    var body: some View {
        let name = agent?.displayName ?? task.teammate.rawValue.capitalized
        HStack(alignment: .center, spacing: theme.space.s12) {
            HomeStartAvatar(agent: agent, teammate: task.teammate, diameter: theme.space.s40)
                .scaleEffect(settled || reduceMotion ? 1 : 0.85)
                .opacity(settled ? 1 : 0)
            Text(verbatim: task.reveal(agent: name))
                .font(SettingsFont.body)
                .foregroundStyle(theme.text.primary)
                .fixedSize(horizontal: false, vertical: true)
                .opacity(settled ? 1 : 0)
        }
        .padding(theme.space.s12)
        .settingsChrome(.inset)
        .accessibilityElement(children: .combine)
        .onAppear {
            guard animates else {
                settled = true
                return
            }
            withAnimation(reduceMotion ? theme.motion.standard : OnboardingMotion.bouncy) { settled = true }
        }
    }
}

/// A still avatar: the agent's own, or its teammate's dino before the
/// agent loads.
private struct HomeStartAvatar: View {
    @Environment(\.theme) private var theme
    let agent: Agent?
    let teammate: Teammate
    let diameter: CGFloat

    var body: some View {
        AgentAvatarView(
            mascotId: agent?.avatar ?? teammate.avatar.rawValue,
            name: agent?.displayName ?? teammate.rawValue,
            tint: theme.dataInk(seed: agent?.name ?? teammate.rawValue),
            diameter: diameter,
            customImageURL: agent?.customAvatarURL,
            monogramFontSize: 13,
            borderWidth: 0)
        .accessibilityHidden(true)
    }
}

/// A checkmark that draws itself once; under Reduce Motion it is simply
/// there.
private struct HomeStartCheckmark: View {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn: CGFloat = 0

    var body: some View {
        HomeStartCheckShape()
            .trim(from: 0, to: reduceMotion ? 1 : drawn)
            .stroke(theme.text.primary, style: StrokeStyle(lineWidth: theme.stroke.focus, lineCap: .round, lineJoin: .round))
            .frame(width: theme.space.s12, height: theme.space.s12)
            .accessibilityHidden(true)
            .onAppear { withAnimation(theme.motion.slow) { drawn = 1 } }
    }
}

private struct HomeStartCheckShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY + rect.height * 0.05))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.38, y: rect.maxY - rect.height * 0.1))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * 0.1))
        return path
    }
}

// MARK: - First reveal

extension View {
    /// The card's rows arrive one after another the first time it shows,
    /// and simply appear after that.
    @ViewBuilder
    fileprivate func homeStartReveal(_ index: Int, model: HomeFirstRunModel) -> some View {
        if model.revealsRows {
            onboardingEntrance(index)
        } else {
            self
        }
    }
}
