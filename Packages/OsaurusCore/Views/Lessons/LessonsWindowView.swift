//
//  LessonsWindowView.swift
//  osaurus
//
//  The Lessons window's pages: the overview (progress, what to do next,
//  the plan or every lesson, what you've done), a lesson one step at a time with its
//  checklist, the interview, the plan it makes, and a finished lesson.
//  Every page is a title, one short line, then its content, with at most
//  one primary button.
//

import SwiftUI

struct LessonsWindowView: View {
    @Environment(\.theme) private var theme
    @ObservedObject var runner: LessonRunner
    @ObservedObject private var coach = LessonCoach.shared
    /// Renders fix whether the step's target is on screen; live, the coach
    /// reports it.
    var targetVisible: Bool?

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: theme.space.s0) {
                LessonsHeader(runner: runner)
                    .frame(height: max(proxy.safeAreaInsets.top, LessonsHeader.minimumHeight))
                ThemeHairlineDivider(color: theme.border.subtle)
                page
                    .id(pageKey)
                    .transition(.opacity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .ignoresSafeArea(edges: .top)
        }
        .background(theme.surface.canvas)
        .animation(theme.motion.standard, value: runner.page)
        .onAppear { runner.refresh() }
    }

    private var pageKey: String {
        switch runner.page {
        case .overview: "overview"
        case .lesson(let id): "lesson.\(id)"
        case .interview(let index): "interview.\(index)"
        case .plan: "plan"
        case .finished(let id): "finished.\(id)"
        }
    }

    @ViewBuilder
    private var page: some View {
        switch runner.page {
        case .overview:
            LessonsOverviewPage(runner: runner)
        case .lesson(let id):
            if let lesson = runner.catalog.lesson(id) {
                LessonsStepPage(runner: runner, lesson: lesson, targetVisible: targetVisible ?? coach.isTargetVisible)
            } else {
                LessonsOverviewPage(runner: runner)
            }
        case .interview(let index):
            LessonsInterviewPage(runner: runner, index: index)
        case .plan:
            LessonsPlanPage(runner: runner)
        case .finished(let id):
            LessonsFinishedPage(runner: runner, lessonId: id)
        }
    }
}

// MARK: - Scaffold

/// The bar in the title bar's place: the window's name, Back on every page
/// but the overview, and the overflow menu: restart, redo the plan and
/// reset once there is something to redo, and report an issue always.
private struct LessonsHeader: View {
    @Environment(\.theme) private var theme
    @ObservedObject var runner: LessonRunner
    @State private var confirmsReset = false
    @State private var confirmsRedo = false

    /// The bar's height outside a window, where no title bar sets it.
    static let minimumHeight: CGFloat = 38
    /// Room the window's close, minimize and zoom buttons take.
    private static let windowButtonsWidth: CGFloat = 76

    var body: some View {
        ZStack {
            Text("Lessons", bundle: .module)
                .font(SettingsFont.sectionTitle)
                .foregroundStyle(theme.text.primary)
                .accessibilityAddTraits(.isHeader)
                .allowsHitTesting(false)
            HStack(spacing: theme.space.s4) {
                if runner.page != .overview {
                    SettingsIconButton("chevron.left", help: "Back to Lessons", size: .compact) {
                        withAnimation(theme.motion.quick) { runner.showOverview() }
                    }
                    .keyboardShortcut("[", modifiers: .command)
                    .transition(.opacity)
                }
                Spacer(minLength: theme.space.s0)
                SettingsOverflowMenu(help: "More actions", size: .compact) { menu }
            }
            .padding(.leading, Self.windowButtonsWidth)
            .padding(.trailing, theme.space.s12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WindowDragArea())
        .themedAlert(
            L("Reset All Lessons"),
            isPresented: $confirmsReset,
            message: L("Your lesson progress, interview answers and plan are cleared. What you've done stays."),
            primaryButton: .destructive(L("Reset"), action: { runner.resetAll() }),
            secondaryButton: .cancel(L("Cancel")))
        .themedAlert(
            L("Redo Learning Plan"),
            isPresented: $confirmsRedo,
            message: L("Start from your earlier answers, or answer the questions fresh?"),
            buttons: [
                .primary(L("Use My Answers")) { runner.openInterview(keepingAnswers: true) },
                .primary(L("Start Fresh")) { runner.openInterview(keepingAnswers: false) },
                .cancel(L("Cancel")),
            ])
    }

    private var openLessonId: String? {
        switch runner.page {
        case .lesson(let id), .finished(let id): id
        default: nil
        }
    }

    private var hasProgress: Bool {
        runner.completedCount > 0 || runner.activeLesson != nil || runner.progress.interviewCompletedAt != nil
    }

    @ViewBuilder
    private var menu: some View {
        if let id = openLessonId {
            Button {
                runner.restartLesson(id)
            } label: {
                Label { Text("Restart This Lesson", bundle: .module) } icon: { Image(systemName: "arrow.counterclockwise") }
            }
        }
        if runner.progress.interviewCompletedAt != nil {
            Button {
                confirmsRedo = true
            } label: {
                Label { Text("Redo Learning Plan…", bundle: .module) } icon: { Image(systemName: "list.bullet.clipboard") }
            }
        }
        if hasProgress {
            Button(role: .destructive) {
                confirmsReset = true
            } label: {
                Label { Text("Reset All Lessons…", bundle: .module) } icon: {
                    Image(systemName: "arrow.uturn.backward.circle")
                }
            }
        }
        if openLessonId != nil || hasProgress {
            Divider()
        }
        Button {
            runner.reportIssue()
        } label: {
            Label { Text("Report an Issue…", bundle: .module) } icon: { Image(systemName: "exclamationmark.bubble") }
        }
    }
}

/// A page: the scrolling content, then the page's buttons on a bar that
/// stays put.
private struct LessonsPage<Content: View, Footer: View>: View {
    @Environment(\.theme) private var theme
    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer

    var body: some View {
        VStack(spacing: theme.space.s0) {
            ScrollView {
                VStack(alignment: .leading, spacing: theme.space.s20) {
                    content
                }
                .padding(.horizontal, theme.settingsPageInset)
                .padding(.top, theme.space.s20)
                .padding(.bottom, theme.space.s24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if Footer.self != EmptyView.self {
                ThemeHairlineDivider(color: theme.border.subtle)
                HStack(spacing: theme.settingsControlGap) { footer }
                    .padding(.horizontal, theme.settingsPageInset)
                    .padding(.vertical, theme.space.s12)
                    .frame(maxWidth: .infinity)
            }
        }
    }
}

extension LessonsPage where Footer == EmptyView {
    init(@ViewBuilder content: () -> Content) {
        self.content = content()
        self.footer = EmptyView()
    }
}

/// A page's title and its one line. Both already localized.
private struct LessonsPageTitle: View {
    @Environment(\.theme) private var theme
    let title: String
    var line: String?

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s4) {
            Text(verbatim: title)
                .font(SettingsFont.detailTitle)
                .foregroundStyle(theme.text.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let line {
                Text(verbatim: line)
                    .font(SettingsFont.pageSubtitle)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Lesson copy with `**On-Screen Labels**` set in bold.
struct LessonRichText: View {
    let text: String

    var body: some View {
        Text(LessonText.attributed(text))
    }
}

/// Lessons finished, as a ring.
struct LessonProgressRing: View {
    @Environment(\.theme) private var theme
    let fraction: Double
    var size: CGFloat = 18
    var lineWidth: CGFloat?

    var body: some View {
        let width = lineWidth ?? theme.stroke.focus
        ZStack {
            Circle().stroke(theme.border.subtle, lineWidth: width)
            Circle()
                .trim(from: 0, to: max(0, min(1, fraction)))
                .stroke(
                    theme.action.primary.default.background,
                    style: StrokeStyle(lineWidth: width, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(width / 2)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// A lesson's or milestone's symbol, quiet.
private struct LessonGlyph: View {
    @Environment(\.theme) private var theme
    let icon: String
    var done = false

    var body: some View {
        Image(systemName: done ? "checkmark.circle.fill" : icon)
            .glyphSize(.body, weight: .medium)
            .foregroundStyle(done ? theme.status.success.foreground : theme.text.secondary)
            .frame(width: theme.space.s24, height: theme.space.s24)
            .accessibilityHidden(true)
    }
}

/// Hover wash, hand cursor and button semantics for a tappable row.
private struct LessonRowInteraction: ViewModifier {
    @Environment(\.theme) private var theme
    let action: () -> Void
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, theme.space.s16)
            .padding(.vertical, theme.space.s10)
            .background { if isHovered { theme.surface.hover } }
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .onHover { hovering in withAnimation(theme.motion.quick) { isHovered = hovering } }
            .pointingHandCursor()
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}

private struct LessonRow: View {
    @Environment(\.theme) private var theme
    @ObservedObject var runner: LessonRunner
    let lesson: Lesson
    let source: LessonOpenSource

    var body: some View {
        let done = runner.progress.isCompleted(lesson.id)
        let steps = runner.progress.doneCount(of: lesson)
        let inProgress = runner.activeLesson?.id == lesson.id
        HStack(alignment: .center, spacing: theme.space.s12) {
            LessonGlyph(icon: lesson.icon, done: done)
            SettingsRowText(compact: true) {
                Text(verbatim: lesson.title).lineLimit(1)
            } description: {
                Text(verbatim: lesson.summary).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !done, inProgress || steps > 0 {
                StatusChip(L("\(steps) of \(lesson.steps.count) steps"), tone: .neutral)
            } else if !done {
                Text(verbatim: L("\(lesson.minutes) min"))
                    .font(SettingsFont.footnote)
                    .foregroundStyle(theme.text.tertiary)
                    .fixedSize()
            }
            Image(systemName: "chevron.right")
                .font(SettingsFont.glyphSmall)
                .foregroundStyle(theme.text.tertiary)
                .accessibilityHidden(true)
        }
        .modifier(LessonRowInteraction { runner.open(lesson: lesson.id, source: source) })
        .accessibilityValue(done ? Text(L("Done")) : Text(verbatim: ""))
    }
}

// MARK: - Overview

private struct LessonsOverviewPage: View {
    @Environment(\.theme) private var theme
    @ObservedObject var runner: LessonRunner
    @State private var list: LessonList = .plan

    /// With a plan, the lessons show one list at a time: the plan, or every
    /// lesson by group.
    enum LessonList: Hashable { case plan, all }

    var body: some View {
        LessonsPage {
            Text("Short, hands-on lessons that show you around Osaurus.", bundle: .module)
                .font(SettingsFont.pageSubtitle)
                .foregroundStyle(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LessonsProgressHero(runner: runner)
            if let lesson = runner.activeLesson ?? runner.nextLesson {
                LessonsNextCard(runner: runner, lesson: lesson, isContinuing: runner.activeLesson != nil)
            }
            if runner.progress.interviewCompletedAt == nil {
                LessonsInterviewInvite(runner: runner)
            }
            let plan = runner.plan
            if plan.isEmpty {
                groups
            } else {
                VStack(alignment: .leading, spacing: theme.space.s16) {
                    InspectorSubTabBar(
                        selection: $list,
                        tabs: [
                            .init(.plan, L("Your Plan"), count: plan.count),
                            .init(.all, L("All Lessons"), count: runner.totalCount),
                        ],
                        horizontalPadding: 0)
                    switch list {
                    case .plan:
                        VStack(alignment: .leading, spacing: theme.settingsSectionHeaderGap) {
                            Text(verbatim: caption(for: plan))
                                .font(SettingsFont.caption)
                                .foregroundStyle(theme.text.secondary)
                            WorkflowRowList(items: plan) { lesson in
                                LessonRow(runner: runner, lesson: lesson, source: .plan)
                            }
                        }
                    case .all:
                        groups
                    }
                }
                .animation(theme.motion.quick, value: list)
            }
            LessonsAccomplishments(runner: runner)
        }
    }

    private var groups: some View {
        VStack(alignment: .leading, spacing: theme.space.s20) {
            ForEach(runner.catalog.index.groups) { group in
                let lessons = group.lessons.compactMap(runner.catalog.lesson)
                section(title: group.title, caption: caption(for: lessons)) {
                    WorkflowRowList(items: lessons) { lesson in
                        LessonRow(runner: runner, lesson: lesson, source: .index)
                    }
                }
            }
        }
    }

    private func caption(for lessons: [Lesson]) -> String {
        let done = lessons.filter { runner.progress.isCompleted($0.id) }.count
        return L("\(done) of \(lessons.count) done")
    }

    private func section<Content: View>(title: String, caption: String, @ViewBuilder content: () -> Content)
        -> some View
    {
        VStack(alignment: .leading, spacing: theme.settingsSectionHeaderGap) {
            SettingsSectionHeader(title: title, caption: caption, verbatimTitle: true)
            content()
        }
    }
}

/// How far along the person is, and a word about it.
private struct LessonsProgressHero: View {
    @Environment(\.theme) private var theme
    @ObservedObject var runner: LessonRunner

    var body: some View {
        HStack(spacing: theme.space.s16) {
            ZStack {
                LessonProgressRing(fraction: runner.fractionComplete, size: 52, lineWidth: theme.stroke.focus * 2)
                Text(verbatim: "\(runner.completedCount)")
                    .font(SettingsFont.cardTitle.monospacedDigit())
                    .foregroundStyle(theme.text.primary)
            }
            .animation(theme.motion.slow, value: runner.fractionComplete)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(verbatim: L("\(runner.completedCount) of \(runner.totalCount) lessons done"))
                    .font(SettingsFont.cardTitle)
                    .foregroundStyle(theme.text.primary)
                Text(verbatim: encouragement)
                    .font(SettingsFont.caption)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(theme.space.s16)
        .settingsChrome(.card)
        .accessibilityElement(children: .combine)
    }

    private var encouragement: String {
        let done = runner.completedCount, total = runner.totalCount
        if total > 0, done == total { return L("You've finished every lesson. Well done.") }
        if done * 2 >= total, done > 0 { return L("You're over halfway. Keep going.") }
        if done > 0 { return L("Good start. Each lesson takes a few minutes.") }
        if runner.activeLesson != nil { return L("You're on your way. Pick up where you left off.") }
        return L("Each one takes a few minutes. Start whenever you like.")
    }
}

/// The lesson in progress, else the next one to take, with the page's
/// one primary button.
private struct LessonsNextCard: View {
    @Environment(\.theme) private var theme
    @ObservedObject var runner: LessonRunner
    let lesson: Lesson
    let isContinuing: Bool

    var body: some View {
        let done = runner.progress.doneCount(of: lesson)
        VStack(alignment: .leading, spacing: theme.space.s12) {
            HStack(alignment: .top, spacing: theme.space.s12) {
                LessonGlyph(icon: lesson.icon)
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text(verbatim: isContinuing ? L("Continue") : L("Up Next"))
                        .font(SettingsFont.footnote)
                        .foregroundStyle(theme.text.tertiary)
                    Text(verbatim: lesson.title)
                        .font(SettingsFont.cardTitle)
                        .foregroundStyle(theme.text.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: detail(done: done))
                        .font(SettingsFont.caption)
                        .foregroundStyle(theme.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if isContinuing {
                SettingsProgressBar(value: Double(done) / Double(max(lesson.steps.count, 1)))
                    .accessibilityHidden(true)
            }
            SettingsButton(.primary, isContinuing ? "Continue Lesson" : "Start Lesson", size: .compact) {
                runner.open(lesson: lesson.id, source: runner.progress.plan.contains(lesson.id) ? .plan : .index)
            }
        }
        .padding(theme.space.s16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.card)
    }

    private func detail(done: Int) -> String {
        if isContinuing {
            let step = runner.progress.currentStep(of: lesson)?.title
            let position = L("Step \(min(done + 1, lesson.steps.count)) of \(lesson.steps.count)")
            return step.map { "\(position): \($0)" } ?? position
        }
        return lesson.summary
    }
}

private struct LessonsInterviewInvite: View {
    @Environment(\.theme) private var theme
    @ObservedObject var runner: LessonRunner

    var body: some View {
        HStack(alignment: .top, spacing: theme.space.s12) {
            LessonGlyph(icon: "list.bullet.clipboard")
            VStack(alignment: .leading, spacing: theme.space.s10) {
                SettingsRowText(compact: true) {
                    Text("Not sure where to begin?", bundle: .module)
                } description: {
                    Text("Answer four quick questions and we'll suggest lessons for you.", bundle: .module)
                }
                SettingsButton(.secondary, "Help Me Choose", size: .compact) { runner.openInterview() }
                    .fixedSize()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s12)
        .settingsChrome(.card)
    }
}

/// Milestones the person has reached, newest first.
private struct LessonsAccomplishments: View {
    @Environment(\.theme) private var theme
    @ObservedObject var runner: LessonRunner

    var body: some View {
        let reached = runner.reachedMilestones
        if !reached.isEmpty {
            VStack(alignment: .leading, spacing: theme.settingsSectionHeaderGap) {
                SettingsSectionHeader(title: "What You've Done", caption: "\(reached.count)")
                WorkflowRowList(items: reached.map(\.milestone)) { milestone in
                    HStack(spacing: theme.space.s12) {
                        LessonGlyph(icon: milestone.icon)
                        Text(verbatim: milestone.title)
                            .font(SettingsFont.compactLabel)
                            .foregroundStyle(theme.text.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "checkmark")
                            .font(SettingsFont.glyphSmall)
                            .foregroundStyle(theme.status.success.foreground)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, theme.space.s16)
                    .padding(.vertical, theme.space.s10)
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(Text(L("Done")))
                }
            }
        }
    }
}

// MARK: - Lesson

private struct LessonsStepPage: View {
    @Environment(\.theme) private var theme
    @ObservedObject var runner: LessonRunner
    let lesson: Lesson
    let targetVisible: Bool

    var body: some View {
        let done = runner.progress.doneCount(of: lesson)
        let step = runner.activeLesson?.id == lesson.id ? runner.currentStep : nil
        LessonsPage {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                LessonsPageTitle(title: lesson.title)
                HStack(spacing: theme.space.s8) {
                    Text(verbatim: L("Step \(min(done + 1, lesson.steps.count)) of \(lesson.steps.count)"))
                        .font(SettingsFont.footnote.monospacedDigit())
                        .foregroundStyle(theme.text.secondary)
                        .fixedSize()
                    SettingsProgressBar(value: Double(done) / Double(max(lesson.steps.count, 1)))
                        .animation(theme.motion.standard, value: done)
                }
                .accessibilityElement(children: .combine)
            }
            if let finished = runner.justFinishedStep {
                LessonsStepDoneLine(step: finished)
                    .id(finished.id)
                    .transition(.opacity)
            }
            if let step {
                LessonsStepCard(runner: runner, step: step, targetVisible: targetVisible)
                    .id(step.id)
                    .transition(.opacity)
            }
            LessonsStepChecklist(runner: runner, lesson: lesson, current: step?.id)
        } footer: {
            if let step {
                footer(step, isLast: done + 1 >= lesson.steps.count)
            } else {
                Spacer(minLength: theme.space.s0)
                SettingsButton(.primary, "Continue Lesson", size: .compact) {
                    runner.open(lesson: lesson.id, source: .index)
                }
            }
        }
        .animation(theme.motion.standard, value: step?.id)
    }

    @ViewBuilder
    private func footer(_ step: LessonStep, isLast: Bool) -> some View {
        let manual = !runner.checksItself(step)
        let canShow = step.go != nil || step.highlight != nil
        if runner.canGoBack {
            SettingsButton(.secondary, "Back", size: .compact) { runner.previousStep() }
                .help(L("Goes back to the step before"))
        }
        if !manual {
            SettingsButton(.tertiary, "Skip", size: .compact) { runner.skipStep() }
                .help(L("Moves on to the next step"))
        }
        Spacer(minLength: theme.space.s0)
        if canShow {
            SettingsButton(!manual && !targetVisible ? .primary : .secondary, "Show Me", size: .compact) {
                runner.showMe()
            }
        }
        if manual {
            SettingsButton(.primary, step.button ?? (isLast ? L("Done") : L("Next")), size: .compact, verbatim: true) {
                runner.completeStep()
            }
        }
    }
}

/// The current step: what to do and why, any notes, and how it finishes.
private struct LessonsStepCard: View {
    @Environment(\.theme) private var theme
    @Environment(\.openURL) private var openURL
    @ObservedObject var runner: LessonRunner
    let step: LessonStep
    let targetVisible: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            VStack(alignment: .leading, spacing: theme.space.s6) {
                Text(verbatim: step.title)
                    .font(SettingsFont.cardTitle)
                    .foregroundStyle(theme.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                LessonRichText(text: step.body)
                    .font(SettingsFont.body)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(runner.notes(for: step).enumerated()), id: \.offset) { _, note in
                LessonNoteView(runner: runner, note: note)
            }
            if case .permission(let permission)? = step.control {
                LessonPermissionControl(permission: permission)
            }
            if let link = step.learnMore {
                SettingsButton(.tertiary, link.title, icon: "arrow.up.right.square", size: .compact, verbatim: true) {
                    openURL(link.url)
                }
                .help(link.url.host ?? link.url.absoluteString)
            }
            if let hint {
                HStack(alignment: .firstTextBaseline, spacing: theme.space.s6) {
                    Image(systemName: hint.icon)
                        .font(SettingsFont.glyphSmall)
                        .foregroundStyle(theme.text.tertiary)
                        .accessibilityHidden(true)
                    LessonRichText(text: hint.text)
                        .font(SettingsFont.caption)
                        .foregroundStyle(theme.text.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(theme.space.s16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.card)
    }

    private var hint: (icon: String, text: String)? {
        if step.highlight != nil, !targetVisible {
            return ("eye", L("Click **Show Me** to find it."))
        }
        if runner.checksItself(step) {
            return ("checkmark.circle", L("This step checks itself off once you've done it."))
        }
        return nil
    }
}

/// The step just finished, checked off.
private struct LessonsStepDoneLine: View {
    @Environment(\.theme) private var theme
    let step: LessonStep

    var body: some View {
        HStack(spacing: theme.space.s8) {
            SettingsCompletionMark(size: theme.space.s20)
            Text(verbatim: L("Nice. “\(step.title)” is done."))
                .font(SettingsFont.caption)
                .foregroundStyle(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Every step of the lesson: done, current, still to come.
private struct LessonsStepChecklist: View {
    @Environment(\.theme) private var theme
    @ObservedObject var runner: LessonRunner
    let lesson: Lesson
    let current: String?

    var body: some View {
        let done = runner.progress.record(lesson.id).doneSteps
        VStack(alignment: .leading, spacing: theme.settingsSectionHeaderGap) {
            SettingsSectionHeader(title: "Steps")
            WorkflowRowList(items: lesson.steps) { step in
                let state: StepState = done.contains(step.id) ? .done : step.id == current ? .current : .upcoming
                HStack(spacing: theme.space.s10) {
                    marker(state)
                    Text(verbatim: step.title)
                        .font(state == .current ? SettingsFont.compactLabel : SettingsFont.caption)
                        .foregroundStyle(state == .upcoming ? theme.text.tertiary : state == .done ? theme.text.secondary : theme.text.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, theme.space.s16)
                .padding(.vertical, theme.space.s8)
                .accessibilityElement(children: .combine)
                .accessibilityValue(Text(state.label, bundle: .module))
            }
        }
        .animation(theme.motion.standard, value: done)
    }

    private enum StepState {
        case done, current, upcoming

        var label: LocalizedStringKey {
            switch self {
            case .done: "Done"
            case .current: "Current step"
            case .upcoming: "Not started"
            }
        }
    }

    @ViewBuilder
    private func marker(_ state: StepState) -> some View {
        ZStack {
            switch state {
            case .done:
                Circle().fill(theme.status.success.foreground)
                Image(systemName: "checkmark")
                    .glyphSize(.micro, weight: .bold)
                    .foregroundStyle(theme.surface.canvas)
            case .current:
                Circle().strokeBorder(theme.text.primary, lineWidth: theme.stroke.focus)
                Circle().fill(theme.text.primary).padding(theme.space.s4)
            case .upcoming:
                Circle().strokeBorder(theme.border.default, lineWidth: theme.stroke.focus)
            }
        }
        .frame(width: theme.space.s16, height: theme.space.s16)
        .transition(.scale(scale: 0.6).combined(with: .opacity))
        .accessibilityHidden(true)
    }
}

private struct LessonNoteView: View {
    @Environment(\.theme) private var theme
    @ObservedObject var runner: LessonRunner
    let note: LessonNote

    var body: some View {
        let kind: ThemeStatusKind = note.tone == .warning ? .warning : .info
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack(alignment: .firstTextBaseline, spacing: theme.space.s6) {
                Image(systemName: note.tone == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                    .font(SettingsFont.glyphSmall)
                    .foregroundStyle(theme.status[kind].foreground)
                    .accessibilityHidden(true)
                LessonRichText(text: note.text)
                    .font(SettingsFont.caption)
                    .foregroundStyle(theme.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let choice = note.offer, let name = runner.modelName(choice) {
                SettingsButton(.secondary, L("Switch to \(name)"), size: .compact, verbatim: true) {
                    runner.selectModel(choice)
                }
            }
        }
        .padding(theme.space.s10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.status(kind))
    }
}

/// A permission a step asks for: what it is, whether it's allowed, and
/// the button that brings up macOS's prompt.
private struct LessonPermissionControl: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var service = SystemPermissionService.shared
    let permission: SystemPermission

    var body: some View {
        let granted = service.permissionStates[permission] ?? false
        HStack(spacing: theme.space.s10) {
            Image(systemName: permission.systemIconName)
                .glyphSize(.body, weight: .medium)
                .foregroundStyle(theme.text.secondary)
                .frame(width: theme.space.s24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(verbatim: permission.displayName)
                    .font(SettingsFont.compactLabel)
                    .foregroundStyle(theme.text.primary)
                StatusChip(granted ? L("Allowed") : L("Not allowed yet"), tone: granted ? .success : .neutral)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if granted {
                SettingsButton(.tertiary, "Open System Settings", size: .compact) {
                    service.openSystemSettings(for: permission)
                }
                .fixedSize()
            } else {
                SettingsButton(.secondary, "Allow", size: .compact) {
                    service.requestPermission(permission)
                }
                .fixedSize()
            }
        }
        .padding(theme.space.s10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.inset)
    }
}

// MARK: - Interview

private struct LessonsInterviewPage: View {
    @Environment(\.theme) private var theme
    @ObservedObject var runner: LessonRunner
    let index: Int

    var body: some View {
        let questions = runner.catalog.interview.questions
        if questions.indices.contains(index) {
            let question = questions[index]
            let answered = !(runner.progress.answers[question.id] ?? []).isEmpty
            LessonsPage {
                VStack(alignment: .leading, spacing: theme.space.s12) {
                    HStack(spacing: theme.space.s8) {
                        Text(verbatim: L("Question \(index + 1) of \(questions.count)"))
                            .font(SettingsFont.footnote.monospacedDigit())
                            .foregroundStyle(theme.text.secondary)
                            .fixedSize()
                        SettingsProgressBar(value: Double(index + 1) / Double(max(questions.count, 1)))
                            .animation(theme.motion.standard, value: index)
                    }
                    .accessibilityElement(children: .combine)
                    LessonsPageTitle(title: question.title, line: question.detail ?? (question.multiple ? L("Pick as many as you like.") : nil))
                }
                WorkflowRowList(items: question.options) { option in
                    LessonsOptionRow(
                        option: option, multiple: question.multiple, chosen: runner.isChosen(option, in: question)
                    ) {
                        runner.choose(option, in: question)
                    }
                }
            } footer: {
                if index > 0 {
                    SettingsButton(.secondary, "Back", size: .compact) { runner.previousQuestion() }
                }
                Spacer(minLength: theme.space.s0)
                if !answered {
                    SettingsButton(.tertiary, "Skip", size: .compact) { runner.nextQuestion() }
                }
                SettingsButton(
                    .primary, index + 1 == questions.count ? L("See My Plan") : L("Next"), size: .compact,
                    verbatim: true
                ) {
                    runner.nextQuestion()
                }
                .disabled(!answered)
            }
        }
    }
}

private struct LessonsOptionRow: View {
    @Environment(\.theme) private var theme
    let option: LessonOption
    let multiple: Bool
    let chosen: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: theme.space.s10) {
            Image(systemName: symbol)
                .glyphSize(.body, weight: .medium)
                .foregroundStyle(chosen ? theme.text.primary : theme.text.tertiary)
                .frame(width: theme.space.s20)
                .accessibilityHidden(true)
            Text(verbatim: option.title)
                .font(SettingsFont.compactLabel)
                .foregroundStyle(theme.text.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .modifier(LessonRowInteraction(action: onToggle))
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private var symbol: String {
        switch (multiple, chosen) {
        case (true, true): "checkmark.square.fill"
        case (true, false): "square"
        case (false, true): "largecircle.fill.circle"
        case (false, false): "circle"
        }
    }
}

// MARK: - Plan

private struct LessonsPlanPage: View {
    @Environment(\.theme) private var theme
    @ObservedObject var runner: LessonRunner

    var body: some View {
        LessonsPage {
            LessonsPageTitle(
                title: L("Your Plan"),
                line: L("Picked from your answers. You'll find these lessons on Home too."))
            WorkflowRowList(items: runner.plan) { lesson in LessonRow(runner: runner, lesson: lesson, source: .plan) }
        } footer: {
            SettingsButton(.secondary, "All Lessons", size: .compact) { runner.showOverview() }
            Spacer(minLength: theme.space.s0)
            if let first = runner.nextLesson {
                SettingsButton(.primary, "Start First Lesson", size: .compact) {
                    runner.open(lesson: first.id, source: .plan)
                }
                .help(first.title)
            }
        }
    }
}

// MARK: - Finished

private struct LessonsFinishedPage: View {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var runner: LessonRunner
    let lessonId: String
    @State private var celebrates = false
    @State private var shownFraction: Double?

    var body: some View {
        let lesson = runner.catalog.lesson(lessonId)
        LessonsPage {
            VStack(spacing: theme.space.s16) {
                SettingsCompletionMark(size: 56)
                    .overlay { ArchitectCelebrationBurst(trigger: celebrates).padding(-theme.space.s48) }
                    .frame(maxWidth: .infinity)
                VStack(spacing: theme.space.s4) {
                    Text(verbatim: lesson?.accomplishment ?? L("Lesson complete"))
                        .font(SettingsFont.detailTitle)
                        .foregroundStyle(theme.text.primary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    if let lesson {
                        Text(verbatim: L("You finished “\(lesson.title)”."))
                            .font(SettingsFont.pageSubtitle)
                            .foregroundStyle(theme.text.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.top, theme.space.s8)
            .frame(maxWidth: .infinity)
            progress
            if let lesson {
                VStack(alignment: .leading, spacing: theme.settingsSectionHeaderGap) {
                    SettingsSectionHeader(title: "What You Did")
                    WorkflowRowList(items: lesson.steps) { step in
                        HStack(spacing: theme.space.s10) {
                            Image(systemName: "checkmark.circle.fill")
                                .glyphSize(.caption, weight: .semibold)
                                .foregroundStyle(theme.status.success.foreground)
                                .accessibilityHidden(true)
                            Text(verbatim: step.title)
                                .font(SettingsFont.caption)
                                .foregroundStyle(theme.text.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, theme.space.s16)
                        .padding(.vertical, theme.space.s8)
                    }
                }
            }
        } footer: {
            SettingsButton(.secondary, "Back to Lessons", size: .compact) { runner.showOverview() }
            Spacer(minLength: theme.space.s0)
            if let next = runner.nextLesson, next.id != lessonId {
                SettingsButton(.primary, "Next Lesson", size: .compact) {
                    runner.open(lesson: next.id, source: runner.progress.plan.contains(next.id) ? .plan : .index)
                }
                .help(next.title)
            }
        }
        .onAppear {
            let total = Double(max(runner.totalCount, 1))
            shownFraction = Double(max(runner.completedCount - 1, 0)) / total
            withAnimation(theme.motion.slow.delay(0.2)) { shownFraction = runner.fractionComplete }
            if !reduceMotion { celebrates = true }
        }
    }

    private var progress: some View {
        HStack(spacing: theme.space.s16) {
            LessonProgressRing(fraction: shownFraction ?? runner.fractionComplete, size: 40, lineWidth: theme.stroke.focus * 2)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(verbatim: L("\(runner.completedCount) of \(runner.totalCount) lessons done"))
                    .font(SettingsFont.compactLabel)
                    .foregroundStyle(theme.text.primary)
                Text(verbatim: momentLine)
                    .font(SettingsFont.caption)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(theme.space.s16)
        .settingsChrome(.card)
        .accessibilityElement(children: .combine)
    }

    private var momentLine: String {
        switch runner.moment {
        case .allDone?: L("That's every lesson. You know your way around Osaurus now.")
        case .halfway?: L("You're halfway through. Nice going.")
        case nil:
            runner.nextLesson.map { L("Up next: \($0.title)") } ?? L("Every lesson in your plan is done.")
        }
    }
}
