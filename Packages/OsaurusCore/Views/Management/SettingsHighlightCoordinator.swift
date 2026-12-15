//
//  SettingsHighlightCoordinator.swift
//  osaurus
//
//  Phase 2 of global settings search: after a search result navigates to its
//  tab, this coordinator publishes the target control's anchor id so the tab
//  can scroll to it and the control can glow. The pending id auto-clears after
//  a short window so the glow is a one-time landing cue.
//

import SwiftUI

@MainActor
final class SettingsHighlightCoordinator: ObservableObject {
    static let shared = SettingsHighlightCoordinator()

    /// Anchor id of the control to scroll to and glow. Matches `SettingsSearchEntry.id`.
    @Published var pending: String?
    /// The anchor a lesson step points at, ringed as well as glowing until
    /// the step lets it go.
    @Published private(set) var held: String?

    private var clearTask: Task<Void, Never>?

    private init() {}

    /// Request a landing highlight for `anchorId`. Re-requesting the same id
    /// re-arms the glow (so selecting the same result twice flashes again).
    func request(_ anchorId: String) {
        clearTask?.cancel()
        // Drop then re-set so an identical id still publishes a change.
        pending = nil
        pending = anchorId
        clearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_200_000_000)
            guard !Task.isCancelled else { return }
            if self?.pending == anchorId { self?.pending = nil }
        }
    }

    /// Keeps `anchorId` glowing until `release`, for a lesson step that
    /// points at a control while the person works.
    func hold(_ anchorId: String) {
        clearTask?.cancel()
        clearTask = nil
        pending = nil
        pending = anchorId
        held = anchorId
    }

    /// Lets a held glow go. A search landing that replaced it stays.
    func release(_ anchorId: String?) {
        guard let anchorId, held == anchorId else { return }
        held = nil
        if pending == anchorId, clearTask == nil { pending = nil }
    }
}

/// The coordinator's current pending anchor, propagated through the environment
/// so every tab's controls react uniformly. `ManagementView` injects this from
/// the (observed) coordinator; relying on an `@ObservedObject` inside the
/// landing modifier alone didn't re-render reliably for tabs that appear after
/// the pending id is set.
private struct SettingsLandingPendingKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

private struct LessonHeldAnchorKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var settingsLandingPending: String? {
        get { self[SettingsLandingPendingKey.self] }
        set { self[SettingsLandingPendingKey.self] = newValue }
    }

    /// `SettingsHighlightCoordinator.held`, injected beside the pending id.
    var lessonHeldAnchor: String? {
        get { self[LessonHeldAnchorKey.self] }
        set { self[LessonHeldAnchorKey.self] = newValue }
    }
}

extension View {
    /// Publishes the coordinator's pending anchor to everything inside, for
    /// a window outside Settings (the main window's Home, chat and
    /// Workflows). Observing here keeps a glow change from re-rendering the
    /// whole window.
    func settingsLandingEnvironment() -> some View {
        modifier(SettingsLandingEnvironmentModifier())
    }

    /// Marks a settings control as the scroll target + glow recipient for the
    /// landing anchor `id`. Pairs `.id(id)` (so a `ScrollViewReader` can reach
    /// it) with a glow that fires while this id is the pending landing target.
    /// A `nil` id is a no-op, so untagged controls are unaffected.
    @ViewBuilder
    func settingsLandingAnchor(_ id: String?) -> some View {
        if let id {
            modifier(SettingsLandingAnchorModifier(anchorId: id))
        } else {
            self
        }
    }
}

/// Registered by rendered controls, so a scroll container need not duplicate
/// the settings catalog to distinguish a control from a section destination.
struct SettingsLandingAnchorsKey: PreferenceKey {
    static let defaultValue: Set<String> = []
    static func reduce(value: inout Set<String>, nextValue: () -> Set<String>) {
        value.formUnion(nextValue())
    }
}

private struct SettingsLandingEnvironmentModifier: ViewModifier {
    @ObservedObject private var coordinator = SettingsHighlightCoordinator.shared

    func body(content: Content) -> some View {
        content
            .environment(\.settingsLandingPending, coordinator.pending)
            .environment(\.lessonHeldAnchor, coordinator.held)
    }
}

private struct SettingsLandingAnchorModifier: ViewModifier {
    @Environment(\.theme) private var theme
    let anchorId: String
    @Environment(\.settingsLandingPending) private var pending
    @Environment(\.lessonHeldAnchor) private var held

    func body(content: Content) -> some View {
        content
            // A held anchor gets the lesson ring and no glow: one highlight.
            .lessonCoachTarget(anchorId, isHeld: held == anchorId, radius: theme.radius.medium)
            .id(anchorId)
            // `preference(key:value:)` would hide anchors nested inside this one.
            .transformPreference(SettingsLandingAnchorsKey.self) { $0.insert(anchorId) }
            .settingsSearchHighlight(pending == anchorId && held != anchorId)
    }
}
