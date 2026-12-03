//
//  WrappedChatSnowfall.swift
//  osaurus
//
//  Seasonal snow behind the new-chat greeting. It runs only while `isActive`
//  (an empty chat during the Wrapped season) and winds down gracefully when
//  the chat gets content: no new flakes spawn, the ones in the air keep
//  falling and fade out, then the view stops its timeline entirely.
//

import SwiftUI

struct WrappedChatSnowfall: View {
    /// True while the new-chat greeting is showing.
    let isActive: Bool
    /// Flake color, from the chat theme so snow reads on light and dark canvases.
    let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// When the current snowfall began (drives the fade-in).
    @State private var startedAt: Date?
    /// When the snowfall was asked to stop (drives the wind-down).
    @State private var stoppedAt: Date?

    private static let fadeIn: TimeInterval = 1.2
    private static let windDown: TimeInterval = 2.4

    var body: some View {
        ZStack {
            // Always present, so `onAppear` fires even before any snow is drawn
            // (modifiers on an empty container never run).
            Color.clear
            if let startedAt, !reduceMotion {
                TimelineView(.animation) { timeline in
                    Canvas { context, size in
                        draw(in: &context, size: size, now: timeline.date, startedAt: startedAt)
                    }
                }
                .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { if isActive { begin() } }
        .onChange(of: isActive) { _, active in
            if active { begin() } else { end() }
        }
    }

    private func begin() {
        stoppedAt = nil
        if startedAt == nil { startedAt = Date() }
    }

    /// Stops spawning, lets the flakes in the air fade, then removes the
    /// timeline so nothing keeps redrawing behind the conversation.
    private func end() {
        guard startedAt != nil, stoppedAt == nil else { return }
        let stop = Date()
        stoppedAt = stop
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(Self.windDown * 1_000_000_000))
            // A new empty chat may have restarted the snow meanwhile.
            if stoppedAt == stop { startedAt = nil; stoppedAt = nil }
        }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, now: Date, startedAt: Date) {
        let t = now.timeIntervalSinceReferenceDate
        let sinceStart = now.timeIntervalSince(startedAt)
        var fade = min(1, max(0, sinceStart / Self.fadeIn))
        var stopTime: Double?
        if let stoppedAt {
            stopTime = stoppedAt.timeIntervalSinceReferenceDate
            fade *= max(0, 1 - now.timeIntervalSince(stoppedAt) / Self.windDown)
        }
        guard fade > 0, size.width > 0, size.height > 0 else { return }

        let span = size.height + 20
        let count = min(90, max(30, Int(size.width * size.height / 14_000)))
        for i in 0..<count {
            let seed = Double(i) * 12.9898
            let speed = 18 + (sin(seed) + 1) * 14
            let travel = t * speed + seed * 40
            // A flake that wrapped back to the top after the stop is a new
            // spawn, so it stays hidden while the snow winds down.
            if let stopTime, floor(travel / span) != floor((stopTime * speed + seed * 40) / span) { continue }
            let x = (sin(seed * 3.1) + 1) / 2 * size.width + sin(t * 0.6 + seed) * 12
            let y = travel.truncatingRemainder(dividingBy: span) - 10
            let r = 2 + (cos(seed) + 1) * 1.75
            context.fill(
                Path(ellipseIn: CGRect(x: x, y: y, width: r, height: r)),
                with: .color(color.opacity(0.55 * fade))
            )
        }
    }
}
