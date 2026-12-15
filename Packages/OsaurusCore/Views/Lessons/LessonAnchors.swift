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
        "lessons.modelPicker.provider",
        "lessons.modelPicker.model",
        "lessons.modelPicker.effort",
        "lessons.encryptedChip",
        "lessons.addWidget",
        "lessons.recommendedModel",
        "lessons.agent.planner",
        "lessons.agent.courier",
        "lessons.agent.keeper",
        "lessons.agent.newest",
        "lessons.architectSave",
        "lessons.agentCreate",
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

    /// Anchors that only exist while something is open, and what to ring
    /// until then, best first: the model picker's column headings show only
    /// while the picker is open, so the model picker button stands in for
    /// them. A model without an Effort column rings the Model heading,
    /// where another model is chosen.
    static let fallback: [String: [String]] = [
        "lessons.modelPicker.provider": ["lessons.modelPicker"],
        "lessons.modelPicker.model": ["lessons.modelPicker"],
        "lessons.modelPicker.effort": ["lessons.modelPicker.model", "lessons.modelPicker"],
    ]

    /// The anchors to look for while `held` is held, best first.
    static func candidates(for held: String) -> [String] {
        [held] + (fallback[held] ?? [])
    }

    /// Whether the control marked `anchorId` is ringed, or may be, while
    /// `held` is held.
    static func isTarget(_ anchorId: String, whileHolding held: String?) -> Bool {
        guard let held else { return false }
        return candidates(for: held).contains(anchorId)
    }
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
            content.lessonCoachTarget(
                anchorId, isHeld: LessonAnchors.isTarget(anchorId, whileHolding: held),
                radius: radius ?? theme.radius.medium)
        } else {
            content
        }
    }
}
