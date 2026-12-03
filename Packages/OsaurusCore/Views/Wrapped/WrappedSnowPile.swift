//
//  WrappedSnowPile.swift
//  osaurus
//
//  Snow that settles on the top edge of the chat composer. A small
//  transparent SpriteKit strip sits just above the composer card; flakes fall
//  into it as physics bodies and pile up on an edge along the card's top.
//  Once the pile holds too many flakes, the outermost ones are nudged over
//  the card's ends and tumble off.
//
//  Only this strip runs physics. The background snowfall stays on the Core
//  Animation emitter (`WrappedChatSnowfall`), so a main-thread hitch can at
//  most pause the resting pile for a moment.
//

import AppKit
import SpriteKit
import SwiftUI

// MARK: - Composer geometry

/// The composer card's bounds, published so the chat view can sit the pile
/// on its top edge.
struct WrappedSnowSurface {
    let bounds: Anchor<CGRect>
    let cornerRadius: CGFloat
}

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

    /// Lays the snow pile over the composer card published below this view.
    func wrappedSnowPile(isActive: Bool, color: Color) -> some View {
        overlayPreferenceValue(WrappedComposerBoundsKey.self) { surface in
            if WrappedWindow.isInSeason, let surface {
                GeometryReader { proxy in
                    let card = proxy[surface.bounds]
                    WrappedSnowPile(isActive: isActive, color: color, cornerRadius: surface.cornerRadius)
                        .frame(
                            width: card.width + 2 * SnowPileScene.sideRoom,
                            height: SnowPileScene.airHeight + SnowPileScene.dropRoom
                        )
                        // The scene's ledge (at `dropRoom` from its bottom)
                        // lands exactly on the card's top edge.
                        .position(
                            x: card.midX,
                            y: card.minY + (SnowPileScene.dropRoom - SnowPileScene.airHeight) / 2
                        )
                }
                .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - SwiftUI bridge

struct WrappedSnowPile: NSViewRepresentable {
    let isActive: Bool
    let color: Color
    let cornerRadius: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> SnowPileView {
        let view = SnowPileView()
        view.allowsTransparency = true
        view.ignoresSiblingOrder = true
        let scene = SnowPileScene(size: CGSize(width: 1, height: 1))
        scene.scaleMode = .resizeFill
        view.presentScene(scene)
        view.isPaused = true
        return view
    }

    func updateNSView(_ view: SnowPileView, context: Context) {
        guard let scene = view.scene as? SnowPileScene else { return }
        scene.flakeColor = NSColor(color).withAlphaComponent(0.85)
        scene.cornerRadius = cornerRadius
        scene.setActive(isActive && !reduceMotion)
    }
}

/// Decorative only: clicks go straight through to the composer and chat.
final class SnowPileView: SKView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
}

// MARK: - Scene

final class SnowPileScene: SKScene {
    /// Air above the card that flakes fall through before landing.
    static let airHeight: CGFloat = 70
    /// Room below the card's top edge, so spilled flakes visibly fall past the
    /// card's corners before fading.
    static let dropRoom: CGFloat = 60
    /// Room beside the card for the same reason.
    static let sideRoom: CGFloat = 28

    var flakeColor: NSColor = .white {
        didSet { for flake in flakes { flake.color = flakeColor } }
    }
    var cornerRadius: CGFloat = 12 {
        didSet { if cornerRadius != oldValue { rebuildLedge() } }
    }

    private var flakes: [SKSpriteNode] = []
    private var isActive = false
    private var lastSpawn: TimeInterval = 0
    private var lastSpill: TimeInterval = 0
    private var pendingStop: DispatchWorkItem?
    private lazy var texture = SKTexture(cgImage: Self.flakeImage)

    private static let spilling = "spilling"
    private static let windDown: TimeInterval = 2.4
    private static let stopDebounce: TimeInterval = 0.25
    /// Most flakes kept on the ledge, per 100 points of card width.
    private static let pilePer100pt: CGFloat = 9
    /// Hard ceiling on live physics bodies.
    private static let maxFlakes = 220

    override func didMove(to view: SKView) {
        backgroundColor = .clear
        // Snow drifts: weak gravity plus heavy air drag (`linearDamping`).
        physicsWorld.gravity = CGVector(dx: 0, dy: -0.25)
        rebuildLedge()
    }

    override func didChangeSize(_ oldSize: CGSize) {
        rebuildLedge()
    }

    /// The card's top edge, stopping short of its rounded corners so flakes
    /// tip over where the card starts to curve away.
    private func rebuildLedge() {
        guard size.width > 2 * Self.sideRoom else { return }
        let inset = Self.sideRoom + cornerRadius * 0.4
        let ledge = SKPhysicsBody(
            edgeFrom: CGPoint(x: inset, y: Self.dropRoom),
            to: CGPoint(x: size.width - inset, y: Self.dropRoom)
        )
        ledge.friction = 0.9
        ledge.restitution = 0
        physicsBody = ledge
    }

    // MARK: Lifecycle

    func setActive(_ active: Bool) {
        if active {
            pendingStop?.cancel()
            pendingStop = nil
            guard !isActive else { return }
            isActive = true
            view?.isPaused = false
        } else if isActive, pendingStop == nil {
            let stop = DispatchWorkItem { [weak self] in
                self?.pendingStop = nil
                self?.windDown()
            }
            pendingStop = stop
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.stopDebounce, execute: stop)
        }
    }

    /// No new flakes; the pile fades away, then the scene stops ticking.
    private func windDown() {
        isActive = false
        for flake in flakes {
            flake.run(.sequence([.fadeOut(withDuration: Self.windDown), .removeFromParent()]))
        }
        run(.wait(forDuration: Self.windDown + 0.1)) { [weak self] in
            guard let self, !self.isActive else { return }
            self.flakes.forEach { $0.removeFromParent() }
            self.flakes.removeAll()
            self.view?.isPaused = true
        }
    }

    // MARK: Frame loop

    override func update(_ currentTime: TimeInterval) {
        let cardWidth = size.width - 2 * Self.sideRoom
        guard cardWidth > 0 else { return }

        if isActive, currentTime - lastSpawn > spawnInterval(cardWidth), flakes.count < Self.maxFlakes {
            lastSpawn = currentTime
            spawnFlake(cardWidth: cardWidth)
        }

        // Spilled flakes that fell out of view are done.
        flakes.removeAll { flake in
            guard flake.position.y < -6 || flake.parent == nil else { return false }
            flake.removeFromParent()
            return true
        }

        if isActive { spillIfCrowded(cardWidth: cardWidth, now: currentTime) }
    }

    /// About two flakes a second on a typical composer, more on wide ones.
    private func spawnInterval(_ cardWidth: CGFloat) -> TimeInterval {
        min(0.9, max(0.25, 0.5 * 600 / Double(cardWidth)))
    }

    private func spawnFlake(cardWidth: CGFloat) {
        let radius = CGFloat.random(in: 1.4...3.2)
        let flake = SKSpriteNode(texture: texture, size: CGSize(width: radius * 2.4, height: radius * 2.4))
        flake.color = flakeColor
        flake.colorBlendFactor = 1
        flake.alpha = 0
        flake.position = CGPoint(
            x: Self.sideRoom + CGFloat.random(in: 0...cardWidth),
            y: size.height + radius
        )
        let body = SKPhysicsBody(circleOfRadius: radius)
        body.mass = 0.002
        body.friction = 0.95
        body.restitution = 0
        body.linearDamping = 1.0
        body.angularDamping = 3
        body.velocity = CGVector(dx: CGFloat.random(in: -8...8), dy: -CGFloat.random(in: 18...46))
        flake.physicsBody = body
        flake.run(.fadeIn(withDuration: 0.4))
        addChild(flake)
        flakes.append(flake)
    }

    /// Too much snow on the card: nudge the outermost settled flake over the
    /// nearest end, one at a time, so the overflow trickles off naturally.
    private func spillIfCrowded(cardWidth: CGFloat, now: TimeInterval) {
        let capacity = Int(cardWidth / 100 * Self.pilePer100pt)
        let settled = flakes.filter { flake in
            guard flake.name != Self.spilling, let body = flake.physicsBody else { return false }
            return flake.position.y >= Self.dropRoom - 1
                && abs(body.velocity.dy) < 3 && abs(body.velocity.dx) < 3
        }
        guard settled.count > capacity, now - lastSpill > 0.12 else { return }
        lastSpill = now

        let mid = size.width / 2
        // The flake closest to either end of the card.
        guard let edgeFlake = settled.max(by: { abs($0.position.x - mid) < abs($1.position.x - mid) }) else { return }
        let direction: CGFloat = edgeFlake.position.x < mid ? -1 : 1
        edgeFlake.name = Self.spilling
        // A small hop outward; physics carries it over the end of the ledge.
        edgeFlake.physicsBody?.velocity = CGVector(
            dx: direction * CGFloat.random(in: 28...46), dy: CGFloat.random(in: 6...14))
        // Once past the end it is just falling: fade it as it drops.
        edgeFlake.run(.sequence([.wait(forDuration: 0.6), .fadeOut(withDuration: 1.2), .removeFromParent()]))
    }

    /// A soft round flake, drawn once.
    private static let flakeImage: CGImage = {
        let size = 16
        let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let center = CGPoint(x: CGFloat(size) / 2, y: CGFloat(size) / 2)
        let colors = [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0)] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: colors, locations: [0.5, 1]) {
            context.drawRadialGradient(
                gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: CGFloat(size) / 2,
                options: [])
        }
        return context.makeImage()!
    }()
}
