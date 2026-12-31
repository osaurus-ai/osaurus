//
//  TurningRing.swift
//  osaurus
//
//  A ring whose gradient turns, animated by Core Animation.
//

import AppKit
import QuartzCore
import SwiftUI

/// A stroked rounded square with a gradient that turns around it, for marks
/// that stay on screen while a run works. The gradient turns, not the shape:
/// a rotating rounded square would wobble at its corners.
///
/// Core Animation turns it. A `TimelineView(.animation)` here updates the
/// window's whole SwiftUI layout on every frame, even with the sidebar hidden,
/// which cost about 30% CPU for as long as a reply took.
struct TurningRing: NSViewRepresentable {
    /// Clockwise from the head, 0 to 1. The last stop meets the head.
    let stops: [Gradient.Stop]
    let outline: RoundedRectangle
    let lineWidth: CGFloat
    /// Seconds for one turn.
    let period: TimeInterval

    func makeNSView(context: Context) -> TurningRingView {
        let view = TurningRingView()
        update(view)
        return view
    }

    func updateNSView(_ view: TurningRingView, context: Context) { update(view) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TurningRingView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    private func update(_ view: TurningRingView) {
        view.apply(stops: stops, outline: outline, lineWidth: lineWidth, period: period)
    }
}

final class TurningRingView: NSView {
    static let turnKey = "ring.turn"

    private let ring = CALayer()
    private let stroke = CAShapeLayer()
    let gradient = CAGradientLayer()
    private var outline: RoundedRectangle?
    private var period: TimeInterval = 1

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = false
        gradient.type = .conic
        gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        stroke.fillColor = nil
        stroke.strokeColor = .black
        ring.addSublayer(gradient)
        ring.mask = stroke
        layer?.addSublayer(ring)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Angles run clockwise from the right, as they do in SwiftUI.
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func apply(stops: [Gradient.Stop], outline: RoundedRectangle, lineWidth: CGFloat, period: TimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            gradient.colors = stops.map { NSColor($0.color).cgColor }
        }
        gradient.locations = stops.map { NSNumber(value: Double($0.location)) }
        stroke.lineWidth = lineWidth
        CATransaction.commit()
        self.outline = outline
        if period != self.period {
            self.period = period
            gradient.removeAnimation(forKey: Self.turnKey)
        }
        needsLayout = true
        turn()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.frame = bounds
        stroke.frame = ring.bounds
        stroke.path = outline?.path(in: ring.bounds).cgPath
        // Wide enough to cover the stroke at every angle.
        let side = hypot(bounds.width, bounds.height) + 2 * stroke.lineWidth
        gradient.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        gradient.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        turn()
    }

    /// Starts at the wall clock's place in the turn, so rings with one period
    /// turn together and a rebuilt one doesn't start over.
    private func turn() {
        guard window != nil, gradient.animation(forKey: Self.turnKey) == nil else { return }
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = 2 * Double.pi
        turn.duration = period
        turn.timeOffset = Date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period)
        turn.repeatCount = .infinity
        turn.isRemovedOnCompletion = false
        gradient.add(turn, forKey: Self.turnKey)
    }
}
