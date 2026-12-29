//
//  LessonsRailButton.swift
//  osaurus
//
//  Lessons on the main window's rail, drawn like its other destinations.
//  It opens and closes the Lessons window, shows as selected while the
//  window is open, and carries a dot while a lesson is in progress.
//

import SwiftUI

struct LessonsRailButton: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var runner = LessonRunner.shared

    var body: some View {
        if runner.totalCount > 0 {
            let inProgress = runner.activeLesson != nil
            SettingsIconButton(
                "graduationcap", help: "Lessons", size: .regular, isActive: runner.isWindowOpen, role: .tertiary
            ) {
                runner.toggleWindow()
            }
            .frame(width: theme.space.s32, height: theme.space.s32)
            .settingsLandingAnchor("lessons.rail")
            .overlay(alignment: .topTrailing) {
                if inProgress {
                    Circle()
                        .fill(theme.action.primary.default.background)
                        .frame(width: theme.space.s8, height: theme.space.s8)
                        .overlay(Circle().strokeBorder(theme.surface.canvas, lineWidth: theme.stroke.knockout))
                        .padding(theme.space.s2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
            }
            .animation(theme.motion.quick, value: inProgress)
            .accessibilityAddTraits(runner.isWindowOpen ? .isSelected : [])
            .accessibilityValue(
                inProgress
                    ? Text(L("Lesson in progress"))
                    : Text(L("\(runner.completedCount) of \(runner.totalCount) done"))
            )
            .onAppear { runner.restoreWindow() }
        }
    }
}
