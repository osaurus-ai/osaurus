//
//  WrappedSnowCoordinator.swift
//  osaurus
//
//  Decides where seasonal snow may run, so it stays cheap:
//
//  - One window at a time. With several chat windows showing an empty chat,
//    only the owner snows. The owner is kept while it still wants snow and is
//    on screen; otherwise the key window takes over, else any visible one.
//  - Only while the owning window is actually visible (not minimized, not
//    fully covered).
//  - Never in Low Power Mode.
//
//  Snow views register here and ask `allowsSnow(in:)`; they re-check when
//  `didChange` is posted.
//

import AppKit

@MainActor
final class WrappedSnowCoordinator {
    static let shared = WrappedSnowCoordinator()

    static let didChange = Notification.Name("WrappedSnowCoordinator.didChange")

    private struct Entry {
        weak var view: NSView?
        var wantsSnow: Bool
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private weak var owner: NSWindow?
    private var isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        // Posted on an arbitrary thread.
        observers.append(
            center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    let shared = WrappedSnowCoordinator.shared
                    shared.isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
                    shared.recompute()
                }
            })
        for name in [
            NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didBecomeKeyNotification,
        ] {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { WrappedSnowCoordinator.shared.recompute() }
                })
        }
        // A closing window is still visible when this posts, so leave it out
        // explicitly; otherwise it would stay the owner and no other window
        // would pick the snow up.
        observers.append(
            center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
                let closing = (note.object as? NSWindow).map(ObjectIdentifier.init)
                MainActor.assumeIsolated { WrappedSnowCoordinator.shared.recompute(excluding: closing) }
            })
    }

    /// A snow view reports whether its chat currently wants snow, and again
    /// whenever it moves to another window.
    func update(_ view: NSView, wantsSnow: Bool) {
        entries[ObjectIdentifier(view)] = Entry(view: view, wantsSnow: wantsSnow)
        recompute()
    }

    func allowsSnow(in window: NSWindow?) -> Bool {
        guard let window, !isLowPower else { return false }
        return window === owner
    }

    private func recompute(excluding closing: ObjectIdentifier? = nil) {
        entries = entries.filter { $0.value.view != nil }
        let wanting = Set(
            entries.values.compactMap { entry -> ObjectIdentifier? in
                guard entry.wantsSnow, let window = entry.view?.window, Self.isOnScreen(window),
                    ObjectIdentifier(window) != closing
                else { return nil }
                return ObjectIdentifier(window)
            })
        let windows = entries.values.compactMap { $0.view?.window }

        var next: NSWindow?
        if let owner, wanting.contains(ObjectIdentifier(owner)) {
            next = owner
        } else if let key = NSApp.keyWindow, wanting.contains(ObjectIdentifier(key)) {
            next = key
        } else {
            next = windows.first { wanting.contains(ObjectIdentifier($0)) }
        }

        guard next !== owner || isLowPower != lastPostedLowPower else { return }
        owner = next
        lastPostedLowPower = isLowPower
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    private var lastPostedLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    private static func isOnScreen(_ window: NSWindow) -> Bool {
        window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }
}

/// Shared plumbing for the snow views: remembers what SwiftUI asked for and
/// applies it only where the coordinator allows.
@MainActor
final class WrappedSnowGate {
    private weak var view: NSView?
    private let apply: (Bool) -> Void
    private var requested = false
    // Written once in `init`, read only in `deinit`.
    nonisolated(unsafe) private var observer: NSObjectProtocol?

    init(view: NSView, apply: @escaping (Bool) -> Void) {
        self.view = view
        self.apply = apply
        observer = NotificationCenter.default.addObserver(
            forName: WrappedSnowCoordinator.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// What the chat wants (empty chat, in season, Reduce Motion off).
    func request(_ wantsSnow: Bool) {
        requested = wantsSnow
        report()
    }

    /// Call from `viewDidMoveToWindow`.
    func windowChanged() { report() }

    private func report() {
        guard let view else { return }
        WrappedSnowCoordinator.shared.update(view, wantsSnow: requested)
        refresh()
    }

    private func refresh() {
        guard let view else { return }
        apply(requested && WrappedSnowCoordinator.shared.allowsSnow(in: view.window))
    }
}
