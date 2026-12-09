//
//  FakeLessonHost.swift
//  osaurusTests
//
//  A `LessonHost` over plain values: what the app reads is `current`, and
//  every navigation, filled field, model switch, highlight, opened picker
//  and support report is recorded.
//

import Foundation

@testable import OsaurusCore

@MainActor
final class FakeLessonHost: LessonHost {
    var current = LessonSnapshot()
    var visited: [LessonDestination] = []
    var offered: [LessonField: String] = [:]
    var held: [String?] = []
    var models: [LessonModelChoice: String] = [:]
    var selected: [LessonModelChoice] = []

    var heldAnchor: String? { held.last ?? nil }

    func snapshot() -> LessonSnapshot { current }

    func go(_ destination: LessonDestination) { visited.append(destination) }

    @discardableResult
    func offerText(_ text: String, in field: LessonField) -> Bool {
        guard (current.fields[field] ?? "").isEmpty else { return false }
        current.fields[field] = text
        offered[field] = text
        return true
    }

    func modelName(_ choice: LessonModelChoice) -> String? { models[choice] }

    @discardableResult
    func selectModel(_ choice: LessonModelChoice) -> Bool {
        selected.append(choice)
        return models[choice] != nil
    }

    func highlight(_ anchor: String?) { held.append(anchor) }

    var revealed = 0
    func revealHighlight() { revealed += 1 }

    /// Each time the window was shown, and whether it took focus.
    var presented: [Bool] = []
    var closed = 0
    var isWindowInFront = false
    var focusedMain = 0

    func presentWindow(activate: Bool) {
        presented.append(activate)
        isWindowInFront = true
    }

    func closeWindow() {
        closed += 1
        isWindowInFront = false
    }

    func focusMainWindow() { focusedMain += 1 }

    var openedPicker = 0
    func openModelPicker() { openedPicker += 1 }

    var supportContexts: [String] = []
    func openSupport(context: String) { supportContexts.append(context) }
}
