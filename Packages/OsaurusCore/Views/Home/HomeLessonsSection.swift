//
//  HomeLessonsSection.swift
//  osaurus
//
//  Home ▸ Lessons: the next few lessons to take, your plan's first when
//  the interview made one, with how far along each is. A row opens the
//  lesson in the Lessons window; All Lessons opens the window's list.
//

import SwiftUI

enum HomeLessons {
    static let limit = 3

    /// Unfinished lessons, those already started first, then the plan's,
    /// then the index's.
    static func shown(catalog: LessonCatalog, progress: LessonProgress) -> [Lesson] {
        let order = progress.plan.compactMap(catalog.lesson) + catalog.orderedLessons
        var seen: Set<String> = []
        let open = order.filter { !progress.isCompleted($0.id) && seen.insert($0.id).inserted }
        let started = open.filter { progress.isStarted($0.id) }
        let rest = open.filter { !progress.isStarted($0.id) }
        return Array((started + rest).prefix(limit))
    }
}

struct HomeLessonsSection: View {
    @Environment(\.theme) private var theme
    @ObservedObject var runner = LessonRunner.shared

    var body: some View {
        let lessons = HomeLessons.shown(catalog: runner.catalog, progress: runner.progress)
        if runner.totalCount > 0 {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                HomeSectionHeader(title: L("Lessons")) {
                    HStack(spacing: theme.space.s6) {
                        LessonProgressRing(fraction: runner.fractionComplete, size: 14)
                        Text(verbatim: L("\(runner.completedCount) of \(runner.totalCount) done"))
                            .font(SettingsFont.footnote)
                            .foregroundStyle(theme.text.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    WorkflowTextLink(title: L("All Lessons")) { runner.openOverview() }
                        .padding(.leading, theme.space.s4)
                }
                if lessons.isEmpty {
                    HStack(spacing: theme.space.s12) {
                        HomeLessonGlyph(icon: "checkmark.seal")
                        Text(verbatim: L("You've finished every lesson. New ones arrive with updates."))
                            .font(SettingsFont.body)
                            .foregroundStyle(theme.text.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, theme.space.s16)
                    .padding(.vertical, theme.space.s12)
                    .settingsChrome(.card)
                } else {
                    WorkflowRowList(items: lessons) { lesson in
                        HomeLessonRow(
                            lesson: lesson, done: runner.progress.doneCount(of: lesson),
                            inPlan: runner.progress.plan.contains(lesson.id)
                        ) {
                            runner.open(lesson: lesson.id, source: .homeLessons)
                        }
                    }
                }
            }
        }
    }
}

private struct HomeLessonRow: View {
    @Environment(\.theme) private var theme
    let lesson: Lesson
    let done: Int
    let inPlan: Bool
    let onOpen: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .center, spacing: theme.space.s12) {
            HomeLessonGlyph(icon: lesson.icon)
            SettingsRowText(compact: true) {
                Text(verbatim: lesson.title)
                    .lineLimit(1)
            } description: {
                Text(verbatim: lesson.summary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if done > 0 {
                StatusChip(L("\(done) of \(lesson.steps.count) steps"), tone: .accent)
            } else if inPlan {
                StatusChip(L("In your plan"), tone: .neutral)
            } else {
                Text(verbatim: L("\(lesson.minutes) min"))
                    .font(SettingsFont.footnote)
                    .foregroundStyle(theme.text.tertiary)
            }
            Image(systemName: "chevron.right")
                .font(SettingsFont.glyphSmall)
                .foregroundStyle(isHovered ? theme.text.secondary : theme.text.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s10)
        .background { if isHovered { theme.surface.hover } }
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .onHover { hovering in withAnimation(theme.motion.quick) { isHovered = hovering } }
        .pointingHandCursor()
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onOpen() }
    }
}

/// A lesson's symbol, as quiet as a Needs you row's.
private struct HomeLessonGlyph: View {
    @Environment(\.theme) private var theme
    let icon: String

    var body: some View {
        Image(systemName: icon)
            .glyphSize(.body, weight: .medium)
            .foregroundStyle(theme.text.secondary)
            .frame(width: theme.space.s24, height: theme.space.s24)
            .accessibilityHidden(true)
    }
}
