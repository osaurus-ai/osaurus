//
//  LessonCoach.swift
//  osaurus
//
//  The one highlight a lesson step draws around what to press. While a
//  step holds an anchor, the anchor puts a locator view behind itself; the
//  coach finds the locator on screen and draws a ring around it in a
//  click-through window above the one it is in, so scroll views and the
//  window edge never clip it. Nothing is drawn while the target is off
//  screen; `isTargetVisible` says so, and the Lessons window points the
//  person at Show Me instead.
//

import AppKit
import Combine
import SwiftUI

@MainActor
final class LessonCoach: ObservableObject {
    static let shared = LessonCoach()

    /// The held target has a locator mostly on screen.
    @Published private(set) var isTargetVisible = false

    private var held: String?
    private var locators: [ObjectIdentifier: Weak] = [:]
    private var heldChange: AnyCancellable?
    private var timer: Timer?
    private var updateQueued = false
    private var ring: LessonCoachRingWindow?
    /// The anchor the ring last pulsed for, so it pulses once per target.
    private var pulsed: String?
    /// Show Me was pressed: the next time the target is found scrolled out
    /// of view, scroll to it. Expires so a later scroll by the person is
    /// left alone.
    private var revealUntil: Date?

    private struct Weak { weak var view: LessonAnchorLocatorView? }

    /// Share of the target that must show before the ring draws.
    private static let minimumVisible: CGFloat = 0.5

    private init() {
        heldChange = SettingsHighlightCoordinator.shared.$held
            .removeDuplicates()
            .sink { [weak self] id in
                MainActor.assumeIsolated { self?.hold(id) }
            }
    }

    private func hold(_ id: String?) {
        held = id
        pulsed = nil
        revealUntil = nil
        timer?.invalidate()
        timer = nil
        if id != nil {
            // Layout that moves no locator (a sidebar sliding in, an
            // animation settling) is caught on the next tick.
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            }
        }
        update()
    }

    /// For Show Me: scrolls the target into view once the page showing it
    /// has laid out, and plays the ring's pulse again.
    func reveal() {
        pulsed = nil
        revealUntil = Date().addingTimeInterval(Self.revealWindow)
        update()
    }

    private static let revealWindow: TimeInterval = 2

    func register(_ view: LessonAnchorLocatorView) {
        locators[ObjectIdentifier(view)] = Weak(view: view)
        setNeedsUpdate()
    }

    func unregister(_ view: LessonAnchorLocatorView) {
        locators[ObjectIdentifier(view)] = nil
        setNeedsUpdate()
    }

    func setNeedsUpdate() {
        guard !updateQueued else { return }
        updateQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateQueued = false
            self.update()
        }
    }

    private func update() {
        locators = locators.filter { $0.value.view != nil }
        // A stand-in anchor takes over only while the held one isn't showing.
        let found = held.map { LessonAnchors.candidates(for: $0).compactMap { bestLocator(for: $0) } } ?? []
        guard let target = found.first(where: Self.isShown) ?? found.first, let window = target.window else {
            hideRing()
            return
        }
        let bounds = target.bounds
        let visible = target.shownRect
        let shown = Self.isShown(target)
        if let until = revealUntil {
            let whole = visible.width >= bounds.width - 1 && visible.height >= bounds.height - 1
            if until < Date() {
                revealUntil = nil
            } else if whole || target.scrollIntoView() {
                revealUntil = nil
            }
        }
        guard shown else {
            hideRing()
            return
        }
        let ring = self.ring ?? LessonCoachRingWindow()
        self.ring = ring
        ring.show(
            around: target.convert(bounds, to: nil),
            clip: target.clipRectInWindow(),
            radius: target.radius,
            color: NSColor(target.ringColor),
            over: window,
            pulses: pulsed != target.anchorId
        )
        pulsed = target.anchorId
        if !isTargetVisible { isTargetVisible = true }
    }

    private static func isShown(_ locator: LessonAnchorLocatorView) -> Bool {
        let bounds = locator.bounds
        let visible = locator.shownRect
        return bounds.height > 0 && bounds.width > 0
            && visible.height * visible.width >= bounds.height * bounds.width * minimumVisible
    }

    private func hideRing() {
        ring?.hide()
        if isTargetVisible { isTargetVisible = false }
    }

    /// The target's locator in the window the person is working in, else
    /// the one with the most of it showing.
    private func bestLocator(for id: String) -> LessonAnchorLocatorView? {
        let candidates = locators.values.compactMap(\.view).filter {
            $0.anchorId == id && $0.window?.isVisible == true && $0.window?.occlusionState.contains(.visible) == true
        }
        let focused = ChatWindowManager.shared.focusedNSWindow
        return candidates.max { a, b in
            let aFocused = a.window === focused, bFocused = b.window === focused
            if aFocused != bFocused { return bFocused }
            return a.shownRect.width * a.shownRect.height < b.shownRect.width * b.shownRect.height
        }
    }
}

// MARK: - Locator

/// Placed behind a held anchor. It reports where the anchor is; it draws
/// nothing and takes no clicks.
final class LessonAnchorLocatorView: NSView {
    var anchorId = ""
    var radius: CGFloat = 8
    var ringColor: Color = .accentColor
    private var observed: [NSObjectProtocol] = []

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The part of the anchor on screen. `visibleRect` alone reaches past
    /// the view's own bounds when it doesn't clip to them.
    var shownRect: NSRect { visibleRect.intersection(bounds) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopObserving()
        if window == nil {
            LessonCoach.shared.unregister(self)
        } else {
            observeScrolling()
            LessonCoach.shared.register(self)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        LessonCoach.shared.setNeedsUpdate()
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        LessonCoach.shared.setNeedsUpdate()
    }

    /// Scrolls the nearest scroll area so the anchor sits in its middle.
    /// False when nothing scrolls it.
    func scrollIntoView(animated: Bool = true) -> Bool {
        guard let scrollView = enclosingScrollView, let document = scrollView.documentView else { return false }
        let clip = scrollView.contentView
        let rect = convert(bounds, to: clip)
        let visible = clip.bounds
        let maxY = max(document.frame.height - visible.height, 0)
        let maxX = max(document.frame.width - visible.width, 0)
        let origin = NSPoint(
            x: rect.width > visible.width || (rect.minX >= visible.minX && rect.maxX <= visible.maxX)
                ? visible.minX : min(max(rect.midX - visible.width / 2, 0), maxX),
            y: min(max(rect.midY - visible.height / 2, 0), maxY)
        )
        guard origin != visible.origin else { return false }
        if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            clip.setBoundsOrigin(origin)
            scrollView.reflectScrolledClipView(clip)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = ThemeManager.shared.currentTheme.motion.durationStandard
                context.allowsImplicitAnimation = true
                clip.animator().setBoundsOrigin(origin)
            } completionHandler: {
                MainActor.assumeIsolated {
                    scrollView.reflectScrolledClipView(clip)
                    LessonCoach.shared.setNeedsUpdate()
                }
            }
        }
        return true
    }

    /// The scroll area the anchor sits in, in window coordinates, so the
    /// ring never draws over what scrolls it out of view.
    func clipRectInWindow() -> NSRect? {
        var view = superview
        while let current = view {
            if let clip = current as? NSClipView { return clip.convert(clip.bounds, to: nil) }
            view = current.superview
        }
        return nil
    }

    private func observeScrolling() {
        var view = superview
        while let current = view {
            if let clip = current as? NSClipView {
                clip.postsBoundsChangedNotifications = true
                observed.append(
                    NotificationCenter.default.addObserver(
                        forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
                    ) { _ in
                        MainActor.assumeIsolated { LessonCoach.shared.setNeedsUpdate() }
                    })
            }
            view = current.superview
        }
    }

    private func stopObserving() {
        observed.forEach(NotificationCenter.default.removeObserver)
        observed = []
    }
}

struct LessonAnchorLocator: NSViewRepresentable {
    let anchorId: String
    let radius: CGFloat
    let color: Color

    func makeNSView(context: Context) -> LessonAnchorLocatorView {
        let view = LessonAnchorLocatorView()
        view.anchorId = anchorId
        view.radius = radius
        view.ringColor = color
        return view
    }

    func updateNSView(_ view: LessonAnchorLocatorView, context: Context) {
        view.anchorId = anchorId
        view.radius = radius
        view.ringColor = color
        LessonCoach.shared.setNeedsUpdate()
    }

    static func dismantleNSView(_ view: LessonAnchorLocatorView, coordinator: ()) {
        LessonCoach.shared.unregister(view)
    }
}

// MARK: - Ring

/// A borderless, click-through window over the target's window, holding
/// the ring.
@MainActor
private final class LessonCoachRingWindow {
    private let window: NSWindow
    private let ring = CAShapeLayer()
    private let halo = CAShapeLayer()
    private let clipLayer = CALayer()
    private weak var parent: NSWindow?
    private var pulsedRect: CGRect?

    /// Room between the target and the ring.
    private static let outset: CGFloat = 4
    private static let lineWidth: CGFloat = 2

    init() {
        window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        let content = NSView()
        content.wantsLayer = true
        window.contentView = content
        clipLayer.masksToBounds = true
        for layer in [halo, ring] {
            layer.fillColor = NSColor.clear.cgColor
            layer.lineWidth = Self.lineWidth
            clipLayer.addSublayer(layer)
        }
        content.layer?.addSublayer(clipLayer)
    }

    func show(around target: NSRect, clip: NSRect?, radius: CGFloat, color: NSColor, over parent: NSWindow, pulses: Bool) {
        if self.parent !== parent {
            self.parent?.removeChildWindow(window)
            parent.addChildWindow(window, ordered: .above)
            self.parent = parent
        }
        if window.frame != parent.frame { window.setFrame(parent.frame, display: false) }
        if !window.isVisible { window.orderFront(nil) }

        let rect = target.insetBy(dx: -Self.outset, dy: -Self.outset)
        let corner = min(radius + Self.outset, rect.height / 2, rect.width / 2)
        let path = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
        let bounds = NSRect(origin: .zero, size: parent.frame.size)
        let reach = Self.outset + Self.lineWidth
        let visible = (clip ?? bounds).insetBy(dx: -reach, dy: -reach).intersection(bounds)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clipLayer.frame = visible
        let offset = CGAffineTransform(translationX: -visible.minX, y: -visible.minY)
        for layer in [ring, halo] {
            layer.frame = CGRect(origin: .zero, size: visible.size)
            var shifted = offset
            layer.path = path.copy(using: &shifted)
            layer.strokeColor = color.cgColor
        }
        ring.opacity = 1
        CATransaction.commit()

        let local = rect.offsetBy(dx: -visible.minX, dy: -visible.minY)
        // A target still settling into place moves the pulse with it.
        let moved = local != pulsedRect && halo.animation(forKey: "pulse") != nil
        if pulses || moved, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            pulse(around: local, corner: corner)
        }
    }

    func hide() {
        guard window.isVisible else { return }
        parent?.removeChildWindow(window)
        parent = nil
        window.orderOut(nil)
        halo.removeAllAnimations()
    }

    /// One soft ring that grows out from the target and fades.
    private func pulse(around rect: CGRect, corner: CGFloat) {
        halo.removeAllAnimations()
        pulsedRect = rect
        let spreadBy: CGFloat = 10
        let grown = rect.insetBy(dx: -spreadBy, dy: -spreadBy)
        let grownCorner = min(corner + spreadBy, grown.height / 2, grown.width / 2)
        let spread = CABasicAnimation(keyPath: "path")
        spread.fromValue = ring.path
        spread.toValue = CGPath(roundedRect: grown, cornerWidth: grownCorner, cornerHeight: grownCorner, transform: nil)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.6
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [spread, fade]
        // Slow enough to catch the eye once: three of the theme's slow steps.
        group.duration = ThemeManager.shared.currentTheme.motion.durationSlow * 3
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        halo.opacity = 0
        halo.add(group, forKey: "pulse")
    }
}

// MARK: - Anchors

extension View {
    /// Puts the coach's locator behind the view while `id` is held.
    func lessonCoachTarget(_ id: String, isHeld: Bool, radius: CGFloat) -> some View {
        modifier(LessonCoachTargetModifier(anchorId: id, isHeld: isHeld, radius: radius))
    }

    /// Content kept mounted but faded out under another page: AppKit
    /// still reports its views as on screen, so its anchors must say so.
    func lessonCoachCovered(_ covered: Bool) -> some View {
        environment(\.lessonCoachCovered, covered)
    }
}

extension EnvironmentValues {
    @Entry var lessonCoachCovered = false
}

private struct LessonCoachTargetModifier: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.lessonCoachCovered) private var covered
    let anchorId: String
    let isHeld: Bool
    let radius: CGFloat

    func body(content: Content) -> some View {
        content.background {
            if isHeld, !covered {
                LessonAnchorLocator(anchorId: anchorId, radius: radius, color: theme.border.focus)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}
