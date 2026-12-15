//
//  WrappedSnowPile.swift
//  osaurus
//
//  Snow that settles on the top edge of the chat composer as one smooth
//  drift, like snow on a window ledge. Everything is Core Animation:
//
//  - Flakes fall as small layers and land on the drift's current surface.
//  - Each landing adds a soft bump to a height profile across the card. A
//    settling pass keeps every slope under snow's angle of repose, so the
//    drift spreads out instead of stacking up.
//  - The drift tapers to nothing at the card's rounded ends and has a
//    maximum depth. Snow that would rise past either limit slides off the
//    nearest end and drops away past the corner.
//  - The drift is drawn as a single filled shape whose outline morphs as it
//    grows, so the pile reads as packed snow, not as separate balls.
//
//  The main thread only does a few hundred additions per landing (about two
//  a second); every motion runs on the render server.
//

import AppKit
import QuartzCore
import SwiftUI

// MARK: - Composer geometry

/// The composer card's bounds and corner radius.
struct WrappedSnowSurface {
    let bounds: Anchor<CGRect>
    let cornerRadius: CGFloat
}

/// Published by the composer card so the chat view can sit the drift on its
/// top edge.
struct WrappedComposerBoundsKey: PreferenceKey {
    static var defaultValue: WrappedSnowSurface? { nil }
    static func reduce(value: inout WrappedSnowSurface?, nextValue: () -> WrappedSnowSurface?) {
        value = value ?? nextValue()
    }
}

extension View {
    /// Marks this view as the surface the seasonal snow piles on.
    func wrappedSnowPileSurface(cornerRadius: CGFloat) -> some View {
        anchorPreference(key: WrappedComposerBoundsKey.self, value: .bounds) {
            WrappedSnowSurface(bounds: $0, cornerRadius: cornerRadius)
        }
    }

    /// Lays the snow drift over the composer card published below this view.
    /// The overlay sits above every page the window can show, so `isShown`
    /// must be false whenever another page covers the chat; the drift is then
    /// removed at once instead of winding down on top of that page.
    /// `onShake` fires when the user shakes the window, to stop the snow.
    func wrappedSnowPile(
        isActive: Bool,
        isShown: Bool,
        isColorful: Bool,
        onShake: @escaping () -> Void = {}
    ) -> some View {
        overlayPreferenceValue(WrappedComposerBoundsKey.self) { surface in
            if WrappedWindow.isInSeason, isShown, let surface {
                GeometryReader { proxy in
                    let card = proxy[surface.bounds]
                    WrappedSnowPile(
                        isActive: isActive,
                        isColorful: isColorful,
                        cornerRadius: surface.cornerRadius,
                        onShake: onShake
                    )
                        .frame(
                            width: card.width + 2 * SnowDriftView.sideRoom,
                            height: SnowDriftView.airHeight + SnowDriftView.dropRoom
                        )
                        // The view's ledge (`airHeight` from its top) lands
                        // exactly on the card's top edge.
                        .position(
                            x: card.midX,
                            y: card.minY + (SnowDriftView.dropRoom - SnowDriftView.airHeight) / 2
                        )
                }
                .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Style

/// Seasonal snow is red, green, gold and white on light themes, where plain
/// white barely shows, and white on dark themes. (Snow in the theme's text
/// color came out black on light themes.)
enum WrappedSnowPalette {
    static func colors(isColorful: Bool) -> [CGColor] { isColorful ? festive : [white] }

    private static let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95)
    private static let festive: [CGColor] = [
        CGColor(srgbRed: 0.84, green: 0.16, blue: 0.20, alpha: 0.9),
        CGColor(srgbRed: 0.13, green: 0.55, blue: 0.29, alpha: 0.9),
        CGColor(srgbRed: 0.95, green: 0.74, blue: 0.22, alpha: 0.95),
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95),
    ]
}

// MARK: - SwiftUI bridge

struct WrappedSnowPile: NSViewRepresentable {
    let isActive: Bool
    /// Colored flakes on light themes; white on dark ones.
    let isColorful: Bool
    let cornerRadius: CGFloat
    var onShake: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> SnowDriftView { SnowDriftView() }

    func updateNSView(_ view: SnowDriftView, context: Context) {
        view.isColorful = isColorful
        view.flakeColor = NSColor.white.withAlphaComponent(0.9).cgColor
        view.driftColor = NSColor.white.withAlphaComponent(0.95).cgColor
        view.cornerRadius = cornerRadius
        view.onShake = onShake
        view.requestSnow(isActive && !reduceMotion)
    }
}

// MARK: - Drift

final class SnowDriftView: NSView {
    /// Air above the card that flakes fall through before landing.
    static let airHeight: CGFloat = 70
    /// Room below the card's top edge, so shed snow visibly drops past the
    /// card's corners before fading.
    static let dropRoom: CGFloat = 60
    /// Room beside the card for the same reason.
    static let sideRoom: CGFloat = 28

    /// Spacing of the height profile, in points.
    private static let step: CGFloat = 3
    /// Deepest the drift gets.
    private static let maxDepth: CGFloat = 11
    /// Steepest slope snow holds before it slides (rise per point).
    private static let reposeSlope: CGFloat = 0.45
    /// How fast the drift thins toward the card's ends (depth per point).
    private static let endTaper: CGFloat = 0.35
    private static let windDown: CFTimeInterval = 2.4
    private static let stopDebounce: TimeInterval = 0.25

    var flakeColor: CGColor = .white
    /// Switching themes recolors the flakes in the air and the specks in the
    /// pile, like the background snow.
    var isColorful = true {
        didSet {
            guard isColorful != oldValue else { return }
            let colors = WrappedSnowPalette.colors(isColorful: isColorful)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let flakes = (container.sublayers ?? []).filter { $0 !== drift && $0 !== sprinkles }
            for (i, layer) in (flakes + (sprinkles.sublayers ?? [])).enumerated() {
                layer.backgroundColor = colors[i % colors.count]
            }
            CATransaction.commit()
        }
    }
    /// Called when the window is shaken while it snows; the chat stops the snow.
    var onShake: () -> Void = {}
    var driftColor: CGColor = .white {
        didSet { drift.fillColor = driftColor }
    }
    var cornerRadius: CGFloat = 12 {
        didSet { if cornerRadius != oldValue { needsLayout = true } }
    }

    /// Holds the drift and every flake; its opacity carries the wind-down.
    private let container = CALayer()
    private let drift = CAShapeLayer()
    /// Landed flakes stay in the pile as colored specks, clipped to the drift.
    private let sprinkles = CALayer()
    private let sprinkleMask = CAShapeLayer()
    private static let maxSprinkles = 300
    /// Snow depth at each profile sample, left to right across the ledge.
    private var depths: [CGFloat] = []
    /// Ledge span in view coordinates.
    private var ledgeStart: CGFloat = 0
    private var ledgeEnd: CGFloat = 0
    /// Snow waiting to slide off each end, in "depth points".
    private var overflowLeft: CGFloat = 0
    private var overflowRight: CGFloat = 0

    private var isActive = false
    private var spawnTimer: Timer?
    private var pendingStop: DispatchWorkItem?

    private lazy var gate = WrappedSnowGate(view: self) { [weak self] active in self?.setActive(active) }

    /// Shake detection: the window being dragged back and forth. The observer
    /// is dropped when the view leaves its window (a nonisolated deinit cannot
    /// touch it), and holds the view weakly.
    private var moveObserver: NSObjectProtocol?
    /// macOS may report a window drag only when it ends, so while the mouse
    /// is held in this window its position is also sampled on a timer.
    private var mouseDownMonitor: Any?
    private var dragPoll: Timer?
    private var lastWindowX: CGFloat?
    private var lastMoveDirection: CGFloat = 0
    private var reversals: [TimeInterval] = []
    /// Direction changes within `shakeWindow` seconds that count as a shake.
    private static let shakeReversals = 3
    private static let shakeWindow: TimeInterval = 0.8
    /// Ignores sub-point jitter so a slow drag is never a shake.
    private static let shakeMinStep: CGFloat = 2

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        container.opacity = 0
        drift.fillColor = driftColor
        // A soft edge so the drift reads as powder, not a hard sticker.
        drift.shadowColor = .black
        drift.shadowOpacity = 0.2
        drift.shadowRadius = 1.5
        drift.shadowOffset = CGSize(width: 0, height: 0.5)
        container.addSublayer(drift)
        sprinkles.mask = sprinkleMask
        container.addSublayer(sprinkles)
        layer?.addSublayer(container)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Top-left origin: the ledge is at `airHeight` from the top.
    override var isFlipped: Bool { true }
    // Purely decorative: never steal clicks from the composer.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.frame = bounds
        drift.frame = bounds
        sprinkles.frame = bounds
        sprinkleMask.frame = bounds
        CATransaction.commit()
        let oldSpan = ledgeEnd - ledgeStart
        resampleLedge()
        redrawDrift(animated: false)
        // The spawn rate follows the card width.
        if isActive, abs((ledgeEnd - ledgeStart) - oldSpan) > 40 { startSpawning() }
    }

    // MARK: Lifecycle

    /// What the chat asks for; the coordinator decides whether this window
    /// actually snows (one window at a time, on screen, not in Low Power Mode).
    func requestSnow(_ wantsSnow: Bool) { gate.request(wantsSnow) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Leaving the window (closed window or torn-down tab): stop the spawn
        // timer now. The debounced wind-down holds only a weak reference, so
        // if the view is freed first, a still-scheduled timer would fire forever.
        if window == nil {
            spawnTimer?.invalidate()
            spawnTimer = nil
        }
        observeWindowMoves()
        gate.windowChanged()
    }

    private func setActive(_ active: Bool) {
        if active {
            pendingStop?.cancel()
            pendingStop = nil
            // Already active: restart the timer if leaving the window stopped it
            // during the stop debounce, or the snow would stay frozen.
            guard !isActive else {
                if spawnTimer == nil, window != nil { startSpawning() }
                return
            }
            isActive = true
            container.removeAnimation(forKey: "fade")
            container.opacity = 1
            startSpawning()
        } else if isActive, pendingStop == nil {
            let stop = DispatchWorkItem { [weak self] in
                self?.pendingStop = nil
                self?.windDown()
            }
            pendingStop = stop
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.stopDebounce, execute: stop)
        }
    }

    /// No new flakes; the drift and anything in the air fade, then reset.
    private func windDown() {
        isActive = false
        spawnTimer?.invalidate()
        spawnTimer = nil
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = container.presentation()?.opacity ?? 1
        fade.toValue = 0
        fade.duration = Self.windDown
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        container.opacity = 0
        container.add(fade, forKey: "fade")
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.windDown + 0.1) { [weak self] in
            guard let self, !self.isActive else { return }
            self.container.sublayers?.filter { $0 !== self.drift && $0 !== self.sprinkles }
                .forEach { $0.removeFromSuperlayer() }
            self.sprinkles.sublayers?.forEach { $0.removeFromSuperlayer() }
            self.depths = Array(repeating: 0, count: self.depths.count)
            self.overflowLeft = 0
            self.overflowRight = 0
            self.redrawDrift(animated: false)
        }
    }

    // MARK: Shake

    private func observeWindowMoves() {
        if let moveObserver { NotificationCenter.default.removeObserver(moveObserver) }
        moveObserver = nil
        if let mouseDownMonitor { NSEvent.removeMonitor(mouseDownMonitor) }
        mouseDownMonitor = nil
        dragPoll?.invalidate()
        dragPoll = nil
        lastWindowX = nil
        reversals = []
        guard let window else { return }
        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: window, queue: .main
        ) { [weak self] note in
            guard let x = (note.object as? NSWindow)?.frame.minX else { return }
            MainActor.assumeIsolated { self?.windowMoved(toX: x) }
        }
        mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            if let self, event.window === self.window { self.startDragPoll() }
            return event
        }
    }

    /// Samples the window position until the mouse button is released.
    private func startDragPoll() {
        dragPoll?.invalidate()
        // Selector-based, so no Timer crosses into a closure. The timer holds
        // the view only until mouse-up, or until the view leaves its window
        // (observeWindowMoves invalidates it).
        let poll = Timer(
            timeInterval: 1.0 / 60, target: self, selector: #selector(sampleDrag),
            userInfo: nil, repeats: true
        )
        // Common modes keep it firing during the drag's tracking loop.
        RunLoop.main.add(poll, forMode: .common)
        dragPoll = poll
    }

    @objc private func sampleDrag() {
        guard let window, NSEvent.pressedMouseButtons & 1 != 0 else {
            dragPoll?.invalidate()
            dragPoll = nil
            return
        }
        windowMoved(toX: window.frame.minX)
    }

    /// Counts quick left-right reversals of the window; enough of them in a
    /// short span shakes the drift off the composer.
    private func windowMoved(toX x: CGFloat) {
        guard let last = lastWindowX else {
            lastWindowX = x
            return
        }
        let delta = x - last
        // Small moves add up until they make a step, so frequent samples
        // of a drag count the same as sparse ones.
        guard abs(delta) >= Self.shakeMinStep else { return }
        lastWindowX = x
        let direction: CGFloat = delta > 0 ? 1 : -1
        let now = CACurrentMediaTime()
        if lastMoveDirection != 0, direction != lastMoveDirection { reversals.append(now) }
        lastMoveDirection = direction
        reversals.removeAll { now - $0 > Self.shakeWindow }
        if reversals.count >= Self.shakeReversals {
            reversals = []
            guard isActive else { return }
            shakeOff(windowDirection: direction)
            onShake()
        }
    }

    /// The drift breaks up into flakes that tumble off the card, trailing
    /// the window's motion, and the pile and its specks fade away. The chat
    /// then stops the snow (`onShake`), so the sky winds down too.
    private func shakeOff(windowDirection: CGFloat) {
        guard isActive, depths.contains(where: { $0 > 0.5 }) else { return }
        let ledge = Self.airHeight
        // Snow lags behind the window, so it flies the other way.
        let fling = -windowDirection
        CATransaction.begin()
        for i in stride(from: 0, to: depths.count, by: 2) where depths[i] > 0.5 {
            let diameter = min(5.5, max(2, depths[i] * 0.6 + CGFloat.random(in: 0...1.5)))
            let start = CGPoint(x: x(at: i), y: ledge - CGFloat.random(in: 0...depths[i]))
            let flake = makeFlake(diameter: diameter, at: start)

            // A small hop, then a fall past the card's edge, drifting with the fling.
            let path = CGMutablePath()
            path.move(to: start)
            let end = CGPoint(
                x: start.x + fling * CGFloat.random(in: 18...60),
                y: ledge + Self.dropRoom + 6
            )
            path.addQuadCurve(
                to: end,
                control: CGPoint(x: start.x + fling * CGFloat.random(in: 10...30), y: start.y - CGFloat.random(in: 6...16))
            )
            let duration = Double.random(in: 0.7...1.2)
            let delay = Double.random(in: 0...0.12)

            let move = CAKeyframeAnimation(keyPath: "position")
            move.path = path
            move.duration = duration
            move.beginTime = CACurrentMediaTime() + delay
            move.fillMode = .backwards
            move.timingFunction = CAMediaTimingFunction(name: .easeIn)
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [1, 1, 0]
            fade.keyTimes = [0, 0.5, 1]
            fade.duration = duration
            fade.beginTime = move.beginTime
            fade.fillMode = .backwards

            flake.position = end
            flake.opacity = 0
            container.addSublayer(flake)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + duration + 0.05) { [weak flake] in
                flake?.removeFromSuperlayer()
            }
            flake.add(move, forKey: "shake")
            flake.add(fade, forKey: "fade")
        }
        CATransaction.commit()

        // The specks go with the snow they were in.
        let specks = sprinkles.sublayers ?? []
        for speck in specks {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = 0.3
            speck.opacity = 0
            speck.add(fade, forKey: "fade")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            specks.forEach { $0.removeFromSuperlayer() }
        }

        depths = Array(repeating: 0, count: depths.count)
        overflowLeft = 0
        overflowRight = 0
        redrawDrift(animated: true)
    }

    private func startSpawning() {
        spawnTimer?.invalidate()
        let ledge = max(1, ledgeEnd - ledgeStart)
        // About three flakes a second on a typical composer, more on wide ones.
        let interval = min(0.7, max(0.2, 0.35 * 600 / Double(ledge)))
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.dropFlake() }
        }
        timer.tolerance = interval * 0.3
        RunLoop.main.add(timer, forMode: .common)
        spawnTimer = timer
    }

    // MARK: Profile

    /// The ledge stops short of the card's rounded corners; snow tips over
    /// where the card starts to curve away. Keeps the existing drift when the
    /// card is resized.
    private func resampleLedge() {
        let inset = Self.sideRoom + cornerRadius * 0.4
        let start = inset
        let end = bounds.width - inset
        guard end - start > Self.step * 4 else { depths = []; return }
        let count = Int((end - start) / Self.step) + 1
        if count != depths.count {
            let old = depths
            depths = (0..<count).map { i in
                guard old.count > 1 else { return 0 }
                let t = CGFloat(i) / CGFloat(count - 1) * CGFloat(old.count - 1)
                let lo = Int(t), hi = min(old.count - 1, lo + 1)
                return old[lo] + (old[hi] - old[lo]) * (t - CGFloat(lo))
            }
        }
        ledgeStart = start
        ledgeEnd = end
    }

    private func x(at index: Int) -> CGFloat { ledgeStart + CGFloat(index) * Self.step }

    private func depth(atX x: CGFloat) -> CGFloat {
        guard !depths.isEmpty else { return 0 }
        let t = min(max(0, (x - ledgeStart) / Self.step), CGFloat(depths.count - 1))
        let lo = Int(t), hi = min(depths.count - 1, lo + 1)
        return depths[lo] + (depths[hi] - depths[lo]) * (t - CGFloat(lo))
    }

    /// Deepest the snow may be at this sample: thin near the ends, capped in
    /// the middle.
    private func allowedDepth(_ index: Int) -> CGFloat {
        let fromEnd = CGFloat(min(index, depths.count - 1 - index)) * Self.step
        return min(Self.maxDepth, 0.6 + fromEnd * Self.endTaper)
    }

    /// Adds a landed flake as a soft bump, lets the drift settle, and sends
    /// anything over the limits toward the nearest end.
    private func accumulate(atX x: CGFloat, amount: CGFloat) {
        guard !depths.isEmpty else { return }
        let sigma: CGFloat = 5
        for i in depths.indices {
            let d = self.x(at: i) - x
            depths[i] += amount * exp(-(d * d) / (2 * sigma * sigma))
        }
        settle()
        redrawDrift(animated: true)
        shedOverflow()
    }

    /// Slides snow downhill until no slope is steeper than the angle of
    /// repose, then trims anything over the allowed depth. Trimmed snow is
    /// owed to the nearest end, where it will slide off.
    private func settle() {
        let maxStep = Self.reposeSlope * Self.step
        for _ in 0..<12 {
            var moved = false
            for i in 0..<(depths.count - 1) {
                let diff = depths[i] - depths[i + 1]
                if abs(diff) > maxStep {
                    let transfer = (abs(diff) - maxStep) / 2
                    if diff > 0 { depths[i] -= transfer; depths[i + 1] += transfer }
                    else { depths[i] += transfer; depths[i + 1] -= transfer }
                    moved = true
                }
            }
            if !moved { break }
        }
        let middle = depths.count / 2
        for i in depths.indices {
            let excess = depths[i] - allowedDepth(i)
            guard excess > 0 else { continue }
            depths[i] -= excess
            if i < middle { overflowLeft += excess } else { overflowRight += excess }
        }
    }

    // MARK: Drawing

    /// One closed shape: along the ledge, then back over the snow surface as
    /// smooth curves. The point count never changes, so the outline morphs.
    private func drawnPath() -> CGPath {
        let path = CGMutablePath()
        let ledge = Self.airHeight
        guard depths.count > 1 else { return path }
        path.move(to: CGPoint(x: ledgeStart, y: ledge))
        var previous = CGPoint(x: ledgeStart, y: ledge - depths[0])
        path.addLine(to: previous)
        for i in 1..<depths.count {
            let point = CGPoint(x: x(at: i), y: ledge - depths[i])
            let mid = CGPoint(x: (previous.x + point.x) / 2, y: (previous.y + point.y) / 2)
            path.addQuadCurve(to: mid, control: previous)
            previous = point
        }
        path.addLine(to: previous)
        path.addLine(to: CGPoint(x: ledgeEnd, y: ledge))
        path.closeSubpath()
        return path
    }

    private func redrawDrift(animated: Bool) {
        let path = drawnPath()
        if animated, let from = drift.presentation()?.path ?? drift.path {
            let grow = CABasicAnimation(keyPath: "path")
            grow.fromValue = from
            grow.toValue = path
            grow.duration = 0.35
            grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
            drift.add(grow, forKey: "grow")
            // The shadow follows the same outline. With an explicit shadow
            // path the render server never needs an offscreen pass per frame.
            let shadow = CABasicAnimation(keyPath: "shadowPath")
            shadow.fromValue = drift.presentation()?.shadowPath ?? from
            shadow.toValue = path
            shadow.duration = grow.duration
            shadow.timingFunction = grow.timingFunction
            drift.add(shadow, forKey: "growShadow")
            sprinkleMask.add(grow, forKey: "grow")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        drift.path = path
        drift.shadowPath = path
        sprinkleMask.path = path
        CATransaction.commit()
    }

    /// Leaves a landed flake in the pile as a speck of its color. The pile
    /// grows over it, so older specks end up deeper in the snow.
    private func keepSprinkle(color: CGColor?, diameter: CGFloat, at point: CGPoint) {
        guard let color else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let speck = CALayer()
        speck.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        speck.cornerRadius = diameter / 2
        speck.backgroundColor = color
        speck.position = CGPoint(x: point.x, y: point.y + diameter * 0.3)
        speck.contentsScale = window?.backingScaleFactor ?? 2
        sprinkles.addSublayer(speck)
        if let all = sprinkles.sublayers, all.count > Self.maxSprinkles {
            all.prefix(all.count - Self.maxSprinkles).forEach { $0.removeFromSuperlayer() }
        }
        CATransaction.commit()
    }

    // MARK: Flakes

    private func makeFlake(diameter: CGFloat, at point: CGPoint) -> CALayer {
        let flake = CALayer()
        flake.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        flake.cornerRadius = diameter / 2
        flake.backgroundColor = WrappedSnowPalette.colors(isColorful: isColorful).randomElement() ?? flakeColor
        // A faint shadow so the white flakes still read on light themes.
        flake.shadowColor = .black
        flake.shadowOpacity = 0.18
        flake.shadowRadius = 0.8
        flake.shadowOffset = CGSize(width: 0, height: -0.5)
        flake.shadowPath = CGPath(ellipseIn: flake.bounds, transform: nil)
        flake.position = point
        flake.contentsScale = window?.backingScaleFactor ?? 2
        return flake
    }

    /// A flake falls from above the strip, sways a little, and lands on the
    /// drift's surface where it is absorbed into the pile.
    private func dropFlake() {
        guard isActive, ledgeEnd > ledgeStart else { return }
        let diameter = CGFloat.random(in: 2...5.5)
        let landingX = CGFloat.random(in: ledgeStart...ledgeEnd)
        let startY: CGFloat = -6
        let landingY = Self.airHeight - depth(atX: landingX) - diameter / 2
        let speed = Double.random(in: 18...46)
        let duration = Double(landingY - startY) / speed

        let flake = makeFlake(diameter: diameter, at: CGPoint(x: landingX, y: landingY))
        let fall = CABasicAnimation(keyPath: "position.y")
        fall.fromValue = startY
        fall.toValue = landingY
        fall.duration = duration
        let sway = CAKeyframeAnimation(keyPath: "transform.translation.x")
        let drift = CGFloat.random(in: 4...9) * (Bool.random() ? 1 : -1)
        sway.values = [drift, -drift * 0.6, 0]
        sway.keyTimes = [0, 0.55, 1]
        sway.duration = duration
        sway.timingFunctions = [
            CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut),
        ]

        let color = flake.backgroundColor
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak flake] in
            flake?.removeFromSuperlayer()
            guard let self, self.isActive else { return }
            self.keepSprinkle(
                color: color, diameter: diameter, at: CGPoint(x: landingX, y: landingY))
            // Bigger flakes add more snow.
            self.accumulate(atX: landingX, amount: diameter * 0.9)
        }
        flake.add(fall, forKey: "fall")
        flake.add(sway, forKey: "sway")
        container.addSublayer(flake)
        CATransaction.commit()
    }

    /// Snow owed to an end slides off as a flake that rolls over the corner
    /// and drops away, fading as it falls.
    private func shedOverflow() {
        let unit: CGFloat = 0.9
        while overflowLeft >= unit {
            overflowLeft -= unit
            shed(fromLeft: true)
        }
        while overflowRight >= unit {
            overflowRight -= unit
            shed(fromLeft: false)
        }
    }

    private func shed(fromLeft: Bool) {
        let direction: CGFloat = fromLeft ? -1 : 1
        let edgeX = fromLeft ? ledgeStart : ledgeEnd
        let diameter = CGFloat.random(in: 2.5...4.5)
        let top = Self.airHeight - diameter / 2
        let start = CGPoint(x: edgeX - direction * 2, y: top)
        let flake = makeFlake(diameter: diameter, at: start)

        // Slide to the edge, tip over the corner, then fall away.
        let path = CGMutablePath()
        path.move(to: start)
        let lip = CGPoint(x: edgeX + direction * 4, y: top + 1)
        path.addQuadCurve(to: lip, control: CGPoint(x: edgeX + direction * 1, y: top - 0.5))
        let landing = CGPoint(
            x: edgeX + direction * CGFloat.random(in: 14...26),
            y: Self.airHeight + Self.dropRoom + 6
        )
        path.addQuadCurve(to: landing, control: CGPoint(x: landing.x, y: lip.y + 6))
        let duration = Double.random(in: 1.3...1.9)

        let move = CAKeyframeAnimation(keyPath: "position")
        move.path = path
        move.duration = duration
        move.calculationMode = .paced
        move.timingFunction = CAMediaTimingFunction(name: .easeIn)
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 1, 0]
        fade.keyTimes = [0, 0.45, 1]
        fade.duration = duration

        flake.position = landing
        flake.opacity = 0
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak flake] in flake?.removeFromSuperlayer() }
        flake.add(move, forKey: "shed")
        flake.add(fade, forKey: "fade")
        container.addSublayer(flake)
        CATransaction.commit()
    }
}
