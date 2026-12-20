//
//  HomeView.swift
//  osaurus
//
//  Main window → Home: what needs the person, what their workflows did,
//  and what is new. The main page column under a header, with a wide left
//  lane and a narrow right lane that stack in a narrow window.
//

import SwiftUI

enum HomeLayout {
    /// The left lane at its widest.
    static let leftLaneWidth: CGFloat = WorkflowLibraryLayout.columnWidth
    /// The left lane never narrows past this beside the right lane.
    static let leftLaneMinimumWidth: CGFloat = 420
    static let rightLaneWidth: CGFloat = 280

    /// Whether the lanes stack in a column `width` wide (insets removed).
    static func stacksLanes(width: CGFloat, gap: CGFloat) -> Bool {
        width < leftLaneMinimumWidth + gap + rightLaneWidth
    }
}

struct HomeView: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    @ObservedObject private var preferences = HomePreferences.shared
    @ObservedObject private var announcements = AnnouncementsService.shared
    @ObservedObject private var lessons = LessonProgressStore.shared

    @State private var width: CGFloat = 0
    @State private var customizing = false
    @State private var editingBoard = false
    @State private var addingWidget = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: theme.space.s32) {
                HomeHeader(
                    windowState: windowState, welcomes: lessons.isNewcomer, lessonsLine: lessonsLine,
                    onCustomize: { customizing = true }
                )
                .homeDimmed(editingBoard)
                lanes
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .mainPageColumn(theme)
        }
        .mainPageScroll()
        .scrollIndicators(.automatic)
        .background(theme.surface.canvas)
        // Same 30-minute throttle as activation, like Help. A section that
        // is off loads nothing.
        .task(id: preferences.isShown(.fromTeam)) {
            if preferences.isShown(.fromTeam) {
                await AnnouncementsService.shared.refreshIfDue(trigger: .activation)
            }
        }
        .sheet(isPresented: $customizing) {
            CustomizeHomeSheet { customizing = false }
                .environment(\.theme, theme)
        }
        .sheet(isPresented: $addingWidget) {
            HomeAddWidgetSheet(windowState: windowState, board: .home) { addingWidget = false }
                .environment(\.theme, theme)
        }
        .onChange(of: preferences.isShown(.board)) { _, shown in if !shown { editingBoard = false } }
        .onDisappear { editingBoard = false }
        .animation(theme.motion.standard, value: editingBoard)
        .onReceive(windowState.$homeCustomizeRequested) { requested in
            guard requested else { return }
            windowState.homeCustomizeRequested = false
            customizing = true
        }
    }

    /// How far a newcomer has come, while they are partway through Lessons.
    private var lessonsLine: String? {
        guard lessons.progress.freshInstall, preferences.isShown(.lessons) else { return nil }
        return HomeHeader.lessonsLine(LessonRunner.shared)
    }

    /// The right lane's section hides while empty, so the lane shows only
    /// while it is on and has something to show.
    private var showsRightLane: Bool {
        preferences.isShown(.fromTeam)
            && !HomeAnnouncements.ordered(announcements.standingAnnouncements).isEmpty
    }

    @ViewBuilder
    private var lanes: some View {
        if !showsRightLane {
            leftLane
        } else if HomeLayout.stacksLanes(width: width, gap: theme.space.s32) {
            VStack(alignment: .leading, spacing: theme.space.s32) {
                leftLane
                rightLane
            }
        } else {
            HStack(alignment: .top, spacing: theme.space.s32) {
                leftLane
                    .frame(maxWidth: HomeLayout.leftLaneWidth, alignment: .topLeading)
                rightLane
                    .frame(width: HomeLayout.rightLaneWidth, alignment: .topLeading)
            }
        }
    }

    private var leftLane: some View {
        VStack(alignment: .leading, spacing: theme.space.s32) {
            HomeModelNotice()
                .homeDimmed(editingBoard)
            HomeNeedsYouSection(windowState: windowState, hidesWhenEmpty: lessons.isNewcomer)
                .homeDimmed(editingBoard)
            if preferences.isShown(.startHere) {
                HomeStartHereSection(windowState: windowState)
                    .settingsLandingAnchor("home.section.startHere")
                    .homeDimmed(editingBoard)
            }
            if preferences.isShown(.lessons) {
                HomeLessonsSection()
                    .settingsLandingAnchor("home.section.lessons")
                    .homeDimmed(editingBoard)
            }
            if preferences.isShown(.board) {
                HomeBoardSection(
                    windowState: windowState, board: .home, editing: $editingBoard,
                    onAddWidget: { addingWidget = true }
                )
                .settingsLandingAnchor("home.section.board")
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var rightLane: some View {
        VStack(alignment: .leading, spacing: theme.space.s32) {
            if preferences.isShown(.fromTeam) {
                HomeTeamSection(windowState: windowState)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .homeDimmed(editingBoard)
    }
}

extension View {
    /// The rest of Home while the board is being edited: faded and still.
    func homeDimmed(_ dimmed: Bool) -> some View {
        opacity(dimmed ? 0.6 : 1)
            .disabled(dimmed)
            .allowsHitTesting(!dimmed)
            .accessibilityHidden(dimmed)
    }
}

// MARK: - Header

struct HomeHeader: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    /// A newcomer who has not started a lesson: a welcome and a line
    /// pointing at Start here in place of the status line.
    var welcomes = false
    /// Already localized: how far a newcomer has come in Lessons.
    var lessonsLine: String?
    var onCustomize: () -> Void = {}
    @ObservedObject private var needsYou = HomeNeedsYouModel.shared

    var body: some View {
        HStack(alignment: .bottom, spacing: theme.space.s16) {
            TimelineView(.everyMinute) { context in
                VStack(alignment: .leading, spacing: theme.space.s4) {
                    Text(verbatim: Self.dateLine(context.date))
                        .font(SettingsFont.rowDescription)
                        .foregroundStyle(theme.text.secondary)
                    Text(verbatim: welcomes ? Self.welcome(context.date) : Self.greeting(context.date))
                        .font(SettingsFont.pageTitle)
                        .foregroundStyle(theme.text.primary)
                        .accessibilityAddTraits(.isHeader)
                    if welcomes {
                        Text(verbatim: Self.firstRunLine)
                            .font(SettingsFont.body)
                            .foregroundStyle(theme.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        HomeActivityStatusLine(needsYou: needsYou.rows.count, now: context.date)
                        if let lessonsLine {
                            Text(verbatim: lessonsLine)
                                .font(SettingsFont.body)
                                .foregroundStyle(theme.text.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .settingsLandingAnchor("home.overview")
            Spacer(minLength: theme.space.s16)
            HStack(spacing: theme.space.s8) {
                SettingsButton(.secondary, "Ask Osaurus", size: .compact) {
                    windowState.showMainSurface(.chat)
                    windowState.startNewChat(with: Agent.defaultId)
                }
                SettingsButton(.secondary, "Customize", size: .compact) { onCustomize() }
                    .settingsLandingAnchor("home.customize")
            }
        }
    }

    /// "Good morning. Welcome to Osaurus.", for a newcomer.
    static func welcome(_ date: Date, calendar: Calendar = .current) -> String {
        L("\(greeting(date, calendar: calendar)). Welcome to Osaurus.")
    }

    /// "You've finished 3 of 11 lessons. Nice going.", while partway.
    @MainActor static func lessonsLine(_ runner: LessonRunner) -> String? {
        let done = runner.completedCount, total = runner.totalCount
        guard done > 0, done < total else { return nil }
        return L("You've finished \(done) of \(total) lessons. Nice going.")
    }

    static var firstRunLine: String { L("Begin with Start here, or pick any lesson. Each takes a few minutes.") }

    /// "Wednesday, December 2", in the person's locale.
    static func dateLine(_ date: Date, locale: Locale = .current) -> String {
        date.formatted(.dateTime.weekday(.wide).month(.wide).day().locale(locale))
    }

    /// "Good morning" / "Good afternoon" / "Good evening", by the hour.
    static func greeting(_ date: Date, calendar: Calendar = .current) -> String {
        OnboardingScene.forHour(calendar.component(.hour, from: date)).salutation
    }
}

/// The status line with the count of runs automations started.
private struct HomeActivityStatusLine: View {
    @ObservedObject private var activity = HomeActivityModel.shared
    let needsYou: Int
    let now: Date

    var body: some View {
        let ran = HomeActivityModel.ranOnTheirOwn(
            activity.inputs, since: HomeLastVisitStore.windowStart(now: now), now: now)
        HomeStatusText(line: .make(needsYou: needsYou, ranOnTheirOwn: ran))
    }
}

/// What waits on the person reads stronger than what already happened.
private struct HomeStatusText: View {
    @Environment(\.theme) private var theme
    let line: HomeStatusLine

    var body: some View {
        styled
            .font(SettingsFont.body)
            .foregroundStyle(theme.text.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var styled: Text {
        guard !line.isQuiet else { return Text(verbatim: line.text) }
        var text = AttributedString(line.text)
        if let needs = line.needs, let range = text.range(of: needs) {
            text[range].inlinePresentationIntent = .stronglyEmphasized
        }
        return Text(text)
    }
}

// MARK: - Section header

/// A Home section's title, an optional count and label beside it, and a
/// trailing link.
struct HomeSectionHeader<Trailing: View>: View {
    @Environment(\.theme) private var theme
    /// Already localized.
    let title: String
    var count: Int = 0
    /// A state beside the title ("Editing"). Already localized.
    var badge: String?
    /// Already localized.
    var label: String?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: theme.space.s8) {
            Text(verbatim: title)
                .font(SettingsFont.sectionTitle)
                .foregroundStyle(theme.text.primary)
                .accessibilityAddTraits(.isHeader)
            // swiftlint:disable:next empty_count
            if count > 0 {
                CountBadge(count, prominence: .attention)
            }
            if let badge {
                StatusChip(badge, tone: .accent)
            }
            Spacer(minLength: theme.space.s8)
            if let label {
                Text(verbatim: label)
                    .font(SettingsFont.footnote)
                    .foregroundStyle(theme.text.secondary)
            }
            trailing()
        }
    }
}

extension HomeSectionHeader where Trailing == EmptyView {
    init(title: String, count: Int = 0, label: String? = nil) {
        self.init(title: title, count: count, label: label, trailing: { EmptyView() })
    }
}

/// One card that says a section has nothing to show, and why.
struct HomeEmptyCard: View {
    @Environment(\.theme) private var theme
    /// Catalog keys.
    let title: String
    let message: String

    var body: some View {
        SettingsRowText(title, description: message, compact: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, theme.space.s16)
            .padding(.vertical, theme.space.s12)
            .settingsChrome(.card)
            .accessibilityElement(children: .combine)
    }
}
