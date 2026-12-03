//
//  HomeView.swift
//  osaurus
//
//  Main window → Home: what needs the person, what their workflows did,
//  and what is new. A centered column under a header, with a wide left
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

    static func columnWidth(gap: CGFloat) -> CGFloat {
        leftLaneWidth + gap + rightLaneWidth
    }
}

struct HomeView: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    @ObservedObject private var preferences = HomePreferences.shared
    @ObservedObject private var announcements = AnnouncementsService.shared
    @ObservedObject private var learn = LearnService.shared

    @State private var width: CGFloat = 0
    @State private var customizing = false
    @State private var editingBoard = false
    @State private var addingWidget = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: theme.space.s32) {
                HomeHeader(
                    windowState: windowState, showsActivity: preferences.isShown(.sinceLastHere),
                    editingBoard: editingBoard,
                    onCustomize: { customizing = true }, onAddWidget: { addingWidget = true },
                    onDoneEditing: { editingBoard = false })
                lanes
            }
            .frame(maxWidth: HomeLayout.columnWidth(gap: theme.space.s32), alignment: .topLeading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .padding(.horizontal, theme.space.s32)
            .padding(.top, theme.space.s24)
            .padding(.bottom, theme.space.s64)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.automatic)
        .background(theme.surface.canvas)
        // Same 30-minute throttle as activation, like Help. A section that
        // is off loads nothing.
        .task(id: preferences.isShown(.fromTeam)) {
            if preferences.isShown(.fromTeam) {
                await AnnouncementsService.shared.refreshIfDue(trigger: .activation)
            }
        }
        .task(id: preferences.isShown(.learn)) {
            if preferences.isShown(.learn) { await LearnService.shared.refreshIfDue() }
        }
        .sheet(isPresented: $customizing) {
            CustomizeHomeSheet { customizing = false }
                .environment(\.theme, theme)
        }
        .sheet(isPresented: $addingWidget) {
            HomeAddWidgetSheet(windowState: windowState) { addingWidget = false }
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

    /// Both right-lane sections hide while empty, so the lane needs one
    /// that is on and has something to show.
    private var showsRightLane: Bool {
        let team = preferences.isShown(.fromTeam)
            && !HomeAnnouncements.ordered(announcements.standingAnnouncements).isEmpty
        let learning = preferences.isShown(.learn) && !HomeLearn.shown(learn.items).isEmpty
        return team || learning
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
            HomeNeedsYouSection(windowState: windowState)
                .homeDimmed(editingBoard)
            if preferences.isShown(.board) {
                HomeBoardSection(
                    windowState: windowState, editing: $editingBoard, onAddWidget: { addingWidget = true }
                )
                .settingsLandingAnchor("home.section.board")
            }
            if preferences.isShown(.sinceLastHere) {
                HomeActivitySection(windowState: windowState)
                    .homeDimmed(editingBoard)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var rightLane: some View {
        VStack(alignment: .leading, spacing: theme.space.s32) {
            if preferences.isShown(.fromTeam) {
                HomeTeamSection(windowState: windowState)
            }
            if preferences.isShown(.learn) {
                HomeLearnSection(windowState: windowState)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .homeDimmed(editingBoard)
    }
}

extension View {
    /// The rest of Home while the board is being edited: faded and still.
    func homeDimmed(_ dimmed: Bool) -> some View {
        opacity(dimmed ? 0.4 : 1)
            .disabled(dimmed)
            .allowsHitTesting(!dimmed)
            .accessibilityHidden(dimmed)
    }
}

// MARK: - Header

struct HomeHeader: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    /// "Since you were last here" is on, so its count can be read.
    var showsActivity = true
    /// Your board is in its edit state: the buttons become Add widget and
    /// Done, and the rest of the header fades.
    var editingBoard = false
    var onCustomize: () -> Void = {}
    var onAddWidget: () -> Void = {}
    var onDoneEditing: () -> Void = {}
    @ObservedObject private var needsYou = HomeNeedsYouModel.shared
    @ObservedObject private var dayOne = HomeDayOneModel.shared

    var body: some View {
        let steps = dayOne.dayOne.steps.count
        HStack(alignment: .bottom, spacing: theme.space.s16) {
            TimelineView(.everyMinute) { context in
                VStack(alignment: .leading, spacing: theme.space.s4) {
                    Text(verbatim: Self.dateLine(context.date))
                        .font(SettingsFont.rowDescription)
                        .foregroundStyle(theme.text.secondary)
                    Text(verbatim: steps > 0 ? HomeDayOne.greeting : Self.greeting(context.date))
                        .font(SettingsFont.pageTitle)
                        .foregroundStyle(theme.text.primary)
                        .accessibilityAddTraits(.isHeader)
                    if steps > 0 {
                        Text(verbatim: HomeDayOne.statusLine(steps: steps))
                            .font(SettingsFont.body)
                            .foregroundStyle(theme.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if showsActivity {
                        HomeActivityStatusLine(needsYou: needsYou.rows.count, now: context.date)
                    } else {
                        HomeStatusText(line: .make(needsYou: needsYou.rows.count, ranOnTheirOwn: 0))
                    }
                }
            }
            .settingsLandingAnchor("home.overview")
            .homeDimmed(editingBoard)
            Spacer(minLength: theme.space.s16)
            HStack(spacing: theme.space.s8) {
                if editingBoard {
                    SettingsButton(.secondary, L("Add widget"), icon: "plus", size: .compact, verbatim: true) {
                        onAddWidget()
                    }
                    SettingsButton(.primary, L("Done"), size: .compact, verbatim: true) { onDoneEditing() }
                        .keyboardShortcut(.escape, modifiers: [])
                } else {
                    SettingsButton(.secondary, "Ask Osaurus", size: .compact) {
                        windowState.showMainSurface(.chat)
                        windowState.startNewChat(with: Agent.defaultId)
                    }
                    SettingsButton(.secondary, "Customize", size: .compact) { onCustomize() }
                        .settingsLandingAnchor("home.customize")
                }
            }
        }
    }

    /// "Wednesday, December 2", in the person's locale.
    static func dateLine(_ date: Date, locale: Locale = .current) -> String {
        date.formatted(.dateTime.weekday(.wide).month(.wide).day().locale(locale))
    }

    /// "Good morning" / "Good afternoon" / "Good evening", by the hour.
    static func greeting(_ date: Date, calendar: Calendar = .current) -> String {
        OnboardingScene.forHour(calendar.component(.hour, from: date)).salutation
    }
}

/// The status line with the count of runs automations started, read from
/// the activity feed's model (only built while that section is on).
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
