//
//  WrappedChatSnowfall.swift
//  osaurus
//
//  Seasonal snow behind the new-chat greeting, drawn by a Core Animation
//  particle emitter. The render server animates the flakes, so main-thread
//  work in the chat view can never make them stutter.
//
//  It runs only while `isActive` (an empty chat during the Wrapped season) and
//  winds down gracefully when the chat gets content: the emitter stops giving
//  birth, the flakes in the air keep falling while the layer fades out.
//

import AppKit
import QuartzCore
import SwiftUI

struct WrappedChatSnowfall: NSViewRepresentable {
    /// True while the new-chat greeting is showing.
    let isActive: Bool
    /// Flake color, from the chat theme so snow reads on light and dark canvases.
    let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> SnowEmitterView { SnowEmitterView() }

    func updateNSView(_ view: SnowEmitterView, context: Context) {
        view.flakeColor = NSColor(color).withAlphaComponent(0.6).cgColor
        view.setActive(isActive && !reduceMotion)
    }
}

final class SnowEmitterView: NSView {
    private let emitter = CAEmitterLayer()
    private let cell = CAEmitterCell()
    private var isActive = false
    /// Set on start; the sky is pre-filled once the view has its real size.
    private var needsPrefill = false
    /// Pending stop, so a state that flips off and back on within a moment
    /// (a re-render, a brief hydration) never restarts the snow.
    private var pendingStop: DispatchWorkItem?

    private static let fadeIn: CFTimeInterval = 1.2
    private static let windDown: CFTimeInterval = 2.4
    private static let stopDebounce: TimeInterval = 0.25
    /// Flakes born per second for every 100 points of width.
    private static let birthsPer100pt: Float = 3.5

    var flakeColor: CGColor = .white {
        didSet { if flakeColor != oldValue { cell.color = flakeColor; refreshCell() } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        configure()
        layer?.addSublayer(emitter)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Purely decorative: never steal clicks from the greeting.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    private func configure() {
        cell.name = "flake"
        cell.contents = Self.flakeImage
        cell.color = flakeColor
        cell.alphaRange = 0.35
        cell.scale = 0.4
        cell.scaleRange = 0.25
        cell.velocity = 70
        cell.velocityRange = 30
        // Straight down (layer coordinates are not flipped), with a little spread.
        cell.emissionLongitude = -.pi / 2
        cell.emissionRange = .pi / 14
        cell.xAcceleration = 2
        cell.spin = 0.3
        cell.spinRange = 0.6
        cell.birthRate = 0

        emitter.emitterShape = .line
        emitter.emitterMode = .outline
        emitter.renderMode = .unordered
        emitter.emitterCells = [cell]
        emitter.opacity = 0
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        emitter.frame = bounds
        // A line just above the top edge, a bit wider than the view so the
        // drift never leaves a bare strip at the sides.
        emitter.emitterPosition = CGPoint(x: bounds.midX, y: bounds.maxY + 8)
        emitter.emitterSize = CGSize(width: bounds.width * 1.1, height: 1)
        CATransaction.commit()
        refreshCell()
    }

    func setActive(_ active: Bool) {
        if active {
            pendingStop?.cancel()
            pendingStop = nil
            guard !isActive else { return }
            isActive = true
            start()
        } else if isActive, pendingStop == nil {
            let stop = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingStop = nil
                self.isActive = false
                self.windDown()
            }
            pendingStop = stop
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.stopDebounce, execute: stop)
        }
    }

    private func start() {
        // Pre-fill the sky so the snow is already falling when it fades in,
        // instead of trickling in from the top edge.
        needsPrefill = true
        refreshCell()
        fade(to: 1, duration: Self.fadeIn)
    }

    /// No new flakes; the ones in the air keep falling as the layer fades.
    private func windDown() {
        emitter.setValue(0, forKeyPath: "emitterCells.flake.birthRate")
        fade(to: 0, duration: Self.windDown)
    }

    private func fade(to opacity: Float, duration: CFTimeInterval) {
        let from = emitter.presentation()?.opacity ?? emitter.opacity
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.toValue = opacity
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        emitter.opacity = opacity
        emitter.add(animation, forKey: "fade")
    }

    /// Long enough for the slowest flake to cross the whole view.
    private var lifetime: CFTimeInterval {
        Double(bounds.height + 40) / Double(max(1, cell.velocity - cell.velocityRange))
    }

    private func refreshCell() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let birthRate = isActive ? Float(bounds.width / 100) * Self.birthsPer100pt : 0
        // Cells are copied into the emitter, so live changes go through key paths.
        emitter.setValue(birthRate, forKeyPath: "emitterCells.flake.birthRate")
        emitter.setValue(Float(lifetime), forKeyPath: "emitterCells.flake.lifetime")
        emitter.setValue(flakeColor, forKeyPath: "emitterCells.flake.color")
        cell.birthRate = birthRate
        cell.lifetime = Float(lifetime)
        if needsPrefill, isActive {
            needsPrefill = false
            emitter.beginTime = CACurrentMediaTime() - lifetime
        }
    }

    /// A soft round flake, drawn once.
    private static let flakeImage: CGImage? = {
        let size = 16
        guard
            let context = CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let center = CGPoint(x: CGFloat(size) / 2, y: CGFloat(size) / 2)
        let colors = [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0)] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: colors, locations: [0.45, 1]) {
            context.drawRadialGradient(
                gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: CGFloat(size) / 2,
                options: [])
        }
        return context.makeImage()
    }()
}
