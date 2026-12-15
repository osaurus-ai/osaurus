//
//  ScrollBarStyleController.swift
//  osaurus
//
//  Applies the theme's Scroll Bars preference to every scroll view.
//

import AppKit

/// Applies the active theme's Scroll Bars choice to every scroll view, SwiftUI
/// and AppKit alike.
///
/// AppKit reads `AppleShowScrollBars` once per launch, and the app's own
/// domain wins over the global one, so writing it there styles every scroll
/// view from the next launch on. In this session, scroll views on screen are
/// restyled when the choice changes, and any made later are restyled on their
/// first scroll, before their scroller shows.
@MainActor
final class ScrollBarStyleController {
    static let shared = ScrollBarStyleController()

    nonisolated static let defaultsKey = "AppleShowScrollBars"
    /// The Minimal knob's opacity, the chat's workflow scroller look.
    nonisolated static let minimalAlpha: CGFloat = 0.55

    private let defaults: UserDefaults
    private var choice: ThemeScrollBars?
    private(set) var effective: ThemeScrollBars?
    private var scrollMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    /// Scroll views switched to overlay here, so Follow macOS can undo it
    /// without touching views that chose overlay themselves.
    private let restyled = NSHashTable<NSScrollView>.weakObjects()
    /// Scroll views given the Minimal knob, so another choice can undo it.
    private let thinned = NSHashTable<NSScrollView>.weakObjects()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: Policy

    /// macOS "Show scroll bars: Always", read from the global domain only, so
    /// the app's own value never masks it.
    nonisolated static func systemAlwaysShows() -> Bool {
        let value = CFPreferencesCopyValue(
            defaultsKey as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return value as? String == "Always"
    }

    /// The choice that applies: macOS Always turns every choice into Follow macOS.
    nonisolated static func effective(_ choice: ThemeScrollBars, systemAlwaysShows: Bool) -> ThemeScrollBars {
        systemAlwaysShows ? .system : choice
    }

    /// The app's own `AppleShowScrollBars`; nil leaves the decision to macOS.
    nonisolated static func launchValue(for effective: ThemeScrollBars) -> String? {
        effective == .system ? nil : "WhenScrolling"
    }

    // MARK: Applying

    func apply(_ choice: ThemeScrollBars) {
        guard choice != self.choice else { return }
        self.choice = choice
        refresh()
    }

    /// Recomputes the effective choice, for a new theme choice or a changed
    /// macOS setting, and restyles what is on screen when it moved.
    private func refresh() {
        guard let choice else { return }
        let effective = Self.effective(choice, systemAlwaysShows: Self.systemAlwaysShows())
        guard effective != self.effective else { return }
        self.effective = effective
        if let value = Self.launchValue(for: effective) {
            defaults.set(value, forKey: Self.defaultsKey)
        } else {
            defaults.removeObject(forKey: Self.defaultsKey)
        }
        installObserversIfNeeded()
        restyleAllWindows()
    }

    /// Styles one scroll view for the effective choice.
    func style(_ scrollView: NSScrollView) {
        guard let effective else { return }
        if let chat = scrollView as? CenteredMessageScrollView, chat.managesOwnScroller { return }
        if effective == .system {
            if restyled.contains(scrollView) {
                scrollView.scrollerStyle = NSScroller.preferredScrollerStyle
                restyled.remove(scrollView)
            }
        } else if scrollView.scrollerStyle != .overlay {
            scrollView.scrollerStyle = .overlay
            restyled.add(scrollView)
        }
        let thin = effective == .minimal
        guard thin || thinned.contains(scrollView) else { return }
        for scroller in [scrollView.verticalScroller, scrollView.horizontalScroller].compactMap({ $0 }) {
            scroller.controlSize = thin ? .small : .regular
            scroller.alphaValue = thin ? Self.minimalAlpha : 1
        }
        if thin { thinned.add(scrollView) } else { thinned.remove(scrollView) }
    }

    private func restyleAllWindows() {
        for window in NSApp?.windows ?? [] {
            guard let root = window.contentView else { continue }
            var stack: [NSView] = [root]
            while let view = stack.popLast() {
                if let scrollView = view as? NSScrollView { style(scrollView) }
                stack.append(contentsOf: view.subviews)
            }
        }
    }

    /// Styles the scroll views under a scroll event before AppKit shows
    /// their scroller. Wheel ticks have no phase; a gesture styles once, as
    /// it begins.
    private func styleScrollViews(under event: NSEvent) {
        guard effective != .system || restyled.anyObject != nil || thinned.anyObject != nil else { return }
        guard event.phase == .began || (event.phase.isEmpty && event.momentumPhase.isEmpty) else { return }
        guard let contentView = event.window?.contentView else { return }
        let point = contentView.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        var view = contentView.hitTest(point)
        while let current = view {
            if let scrollView = current as? NSScrollView { style(scrollView) }
            view = current.superview
        }
    }

    private func installObserversIfNeeded() {
        guard scrollMonitor == nil, NSApp != nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated { self?.styleScrollViews(under: event) }
            return event
        }
        let center = NotificationCenter.default
        // A mouse connecting or disconnecting resets every scroll view to the
        // preferred style; restyle once AppKit is done.
        observers.append(
            center.addObserver(forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    DispatchQueue.main.async { self.restyleAllWindows() }
                }
            })
        // macOS "Always" may have changed while Osaurus was in the background.
        observers.append(
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
    }
}
