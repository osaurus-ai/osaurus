//
//  WrappedChatSnowfall.swift
//  osaurus
//
//  Seasonal snow behind the new-chat greeting. Each flake is its own
//  CALayer with a looping fall and a gentle sideways sway, both run by the
//  render server, so main-thread work in the chat view can never make the
//  snow stutter. Every flake's speed, size, column and phase come from a
//  fixed seed, so the snowfall looks the same on every open.
//
//  It runs only while `isActive` (an empty chat during the Wrapped season)
//  and winds down gracefully when the chat gets content: the snow fades out
//  as it keeps falling, then the layers are removed.
//

import AppKit
import QuartzCore
import SwiftUI

struct WrappedChatSnowfall: NSViewRepresentable {
    /// True while the new-chat greeting is showing.
    let isActive: Bool
    /// Red, green, gold and white on light themes; plain white on dark ones.
    let isColorful: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> SnowfallLayerView { SnowfallLayerView() }

    func updateNSView(_ view: SnowfallLayerView, context: Context) {
        view.isColorful = isColorful
        view.requestSnow(isActive && !reduceMotion)
    }
}

final class SnowfallLayerView: NSView {
    /// Holds the flakes; its opacity carries the fade in and out.
    private let sky = CALayer()
    /// Switching themes recolors the flakes already falling.
    var isColorful = true {
        didSet {
            guard isColorful != oldValue else { return }
            let colors = WrappedSnowPalette.colors(isColorful: isColorful)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (i, flake) in (sky.sublayers ?? []).enumerated() {
                flake.backgroundColor = colors[i % colors.count]
            }
            CATransaction.commit()
        }
    }
    private var isActive = false
    /// The size the current flakes were laid out for.
    private var builtSize: CGSize = .zero
    /// Pending stop, so a state that flips off and back on within a moment
    /// never restarts the snow.
    private var pendingStop: DispatchWorkItem?

    private static let fadeIn: CFTimeInterval = 1.2
    private static let windDown: CFTimeInterval = 2.4
    private static let stopDebounce: TimeInterval = 0.25

    private lazy var gate = WrappedSnowGate(view: self) { [weak self] active in self?.setActive(active) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        sky.opacity = 0
        layer?.addSublayer(sky)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Top-left origin, the same coordinates the flake math is written in.
    override var isFlipped: Bool { true }
    // Purely decorative: never steal clicks from the greeting.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sky.frame = bounds
        CATransaction.commit()
        if isActive, bounds.size != builtSize { buildFlakes() }
    }

    /// What the chat asks for; the coordinator decides whether this window
    /// actually snows (one window at a time, on screen, not in Low Power Mode).
    func requestSnow(_ wantsSnow: Bool) { gate.request(wantsSnow) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        gate.windowChanged()
    }

    private func setActive(_ active: Bool) {
        if active {
            pendingStop?.cancel()
            pendingStop = nil
            guard !isActive else { return }
            isActive = true
            buildFlakes()
            fade(to: 1, duration: Self.fadeIn)
        } else if isActive, pendingStop == nil {
            let stop = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingStop = nil
                self.isActive = false
                self.fade(to: 0, duration: Self.windDown)
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.windDown + 0.1) { [weak self] in
                    // A new empty chat may have restarted the snow meanwhile.
                    guard let self, !self.isActive else { return }
                    self.sky.sublayers?.forEach { $0.removeFromSuperlayer() }
                    self.builtSize = .zero
                }
            }
            pendingStop = stop
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.stopDebounce, execute: stop)
        }
    }

    private func fade(to opacity: Float, duration: CFTimeInterval) {
        let from = sky.presentation()?.opacity ?? sky.opacity
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.toValue = opacity
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sky.opacity = opacity
        sky.add(animation, forKey: "fade")
    }

    /// One layer per flake. Same seeds, speeds, sizes and sway as the
    /// original Canvas snowfall:
    ///   speed = 18 + (sin(seed) + 1) * 14            points per second
    ///   x     = (sin(seed * 3.1) + 1) / 2 * width  +  sin(t * 0.6 + seed) * 12
    ///   y     = (t * speed + seed * 40) mod (height + 20)  -  10
    ///   size  = 2 + (cos(seed) + 1) * 1.75
    private func buildFlakes() {
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        builtSize = size

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sky.sublayers?.forEach { $0.removeFromSuperlayer() }

        let span = Double(size.height) + 20
        let count = min(90, max(30, Int(size.width * size.height / 14_000)))
        let now = CACurrentMediaTime()
        // Half a sway cycle: sin(t * 0.6) has a period of 2π / 0.6.
        let swayHalfPeriod = Double.pi / 0.6

        for i in 0..<count {
            let seed = Double(i) * 12.9898
            let speed = 18 + (sin(seed) + 1) * 14
            let diameter = 2 + (cos(seed) + 1) * 1.75
            let column = (sin(seed * 3.1) + 1) / 2 * Double(size.width)

            let flake = CALayer()
            flake.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
            flake.cornerRadius = diameter / 2
            let colors = WrappedSnowPalette.colors(isColorful: isColorful)
            flake.backgroundColor = colors[i % colors.count]
            // A faint shadow so the white flakes still read on light themes.
            flake.shadowColor = .black
            flake.shadowOpacity = 0.2
            flake.shadowRadius = 0.8
            flake.shadowOffset = CGSize(width: 0, height: -0.5)
            flake.shadowPath = CGPath(ellipseIn: flake.bounds, transform: nil)
            flake.position = CGPoint(x: column, y: -10)
            flake.contentsScale = window?.backingScaleFactor ?? 2

            // The fall: top to bottom at this flake's speed, forever, starting
            // part way down so the sky is already full.
            let fall = CABasicAnimation(keyPath: "position.y")
            fall.fromValue = -10
            fall.toValue = span - 10
            fall.duration = span / speed
            fall.repeatCount = .infinity
            fall.timeOffset = (seed * 40).truncatingRemainder(dividingBy: span) / speed
            fall.beginTime = now

            // The sway: ±12 points, eased like a sine wave.
            let sway = CABasicAnimation(keyPath: "transform.translation.x")
            sway.fromValue = -12
            sway.toValue = 12
            sway.duration = swayHalfPeriod
            sway.autoreverses = true
            sway.repeatCount = .infinity
            sway.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            sway.timeOffset = seed.truncatingRemainder(dividingBy: 2 * swayHalfPeriod)
            sway.beginTime = now

            flake.add(fall, forKey: "fall")
            flake.add(sway, forKey: "sway")
            sky.addSublayer(flake)
        }
        CATransaction.commit()
    }
}
