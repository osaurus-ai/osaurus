//
//  LessonAnchors.swift
//  osaurus
//
//  Every place a lesson step may point at. Settings anchors are the ids
//  settings search already lands on (`settingsLandingAnchor`); lesson
//  anchors mark the rest, like the composer and the model picker, with
//  `lessonAnchor`. While `SettingsHighlightCoordinator` holds an id,
//  `LessonCoach` rings the control carrying it.
//

import SwiftUI

enum LessonAnchors {
    /// Marked with `lessonAnchor`.
    static let lessonOnly: Set<String> = [
        "lessons.composer",
        "lessons.modelPicker",
        "lessons.encryptedChip",
        "lessons.addWidget",
        "lessons.recommendedModel",
        "lessons.agent.planner",
        "lessons.agent.courier",
        "lessons.agent.keeper",
        "lessons.agent.newest",
        "lessons.architectSave",
    ]

    /// Settings search anchors lessons point at.
    static let settings: Set<String> = [
        "home.customize",
        "home.board.edit",
        "home.section.board",
        "spaces.new",
        "workflows.new",
        "workflows.architectSteps",
        "workflows.waysToAutomate",
        "workflows.automate.schedule",
        "automations.add",
        "agents.overview",
        "agents.sandbox.workspaceFolder",
        "models.kind",
        "privacy.filter.encrypted",
        "tools.addService",
        "tools.directory",
    ]

    static var all: Set<String> { lessonOnly.union(settings) }
}

extension View {
    /// Marks a place a lesson step can point at with `id`. Unlike
    /// `settingsLandingAnchor` it leaves the view's identity alone, so it
    /// is safe on the composer and other live controls. `radius` is the
    /// control's own corner radius, so the ring follows its shape.
    func lessonAnchor(_ id: String?, radius: CGFloat? = nil) -> some View {
        modifier(LessonAnchorModifier(anchorId: id, radius: radius))
    }
}

private struct LessonAnchorModifier: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.lessonHeldAnchor) private var held
    let anchorId: String?
    let radius: CGFloat?

    func body(content: Content) -> some View {
        if let anchorId {
            content.lessonCoachTarget(anchorId, isHeld: held == anchorId, radius: radius ?? theme.radius.medium)
        } else {
            content
        }
    }
}
