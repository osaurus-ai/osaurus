//
//  WorkflowFlowCanvasInput.swift
//  osaurus
//
//  Mouse input the flow canvas's scroll view doesn't give on its own: a
//  mouse wheel (or Command and a trackpad) zooms, while a plain trackpad
//  still scrolls; holding Space and dragging, or dragging with the middle
//  button, moves the canvas. Sits behind the canvas and never takes clicks.
//

import AppKit
import SwiftUI

struct WorkflowFlowCanvasInput: NSViewRepresentable {
    enum Pan {
        case began
        /// How far the pointer has moved since `began`, in view points.
        case moved(CGSize)
        case ended
    }

    /// A zoom factor and the pointer, in the canvas area's points.
    var onZoom: (CGFloat, CGPoint) -> Void
    var onPan: (Pan) -> Void
    /// Parts of the area, like the waiting form, that scroll on their own.
    var excluded: [CGRect] = []

    func makeNSView(context: Context) -> InputView { InputView() }

    func updateNSView(_ view: InputView, context: Context) {
        view.onZoom = onZoom
        view.onPan = onPan
        view.excluded = excluded
    }

    static func dismantleNSView(_ view: InputView, coordinator: ()) {
        view.stopMonitoring()
    }

    final class InputView: NSView {
        var onZoom: (CGFloat, CGPoint) -> Void = { _, _ in }
        var onPan: (Pan) -> Void = { _ in }
        var excluded: [CGRect] = []

        private var monitor: Any?
        private var resignObserver: NSObjectProtocol?
        private var holdsSpace = false
        /// Where a pan started, in window points.
        private var panStart: NSPoint?

        /// One wheel line zooms by this much.
        private static let lineZoom: CGFloat = 1.12
        /// Trackpad points per wheel line when zooming with Command.
        private static let pointsPerLine: CGFloat = 12
        private static let spaceKeyCode: UInt16 = 49

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard let window else { return }
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [
                    .scrollWheel, .keyDown, .keyUp, .mouseMoved,
                    .leftMouseDown, .leftMouseDragged, .leftMouseUp,
                    .otherMouseDown, .otherMouseDragged, .otherMouseUp,
                ]
            ) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.releaseSpace() }
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
            monitor = nil
            resignObserver = nil
            releaseSpace()
        }

        // MARK: - Events

        private func handle(_ event: NSEvent) -> NSEvent? {
            switch event.type {
            case .scrollWheel:
                return wheel(event)
            case .keyDown where event.keyCode == Self.spaceKeyCode:
                guard holdsSpace || canHoldSpace(event) else { return event }
                if !holdsSpace {
                    holdsSpace = true
                    NSCursor.openHand.set()
                }
                return nil
            case .keyUp where event.keyCode == Self.spaceKeyCode:
                guard holdsSpace else { return event }
                releaseSpace()
                return nil
            case .mouseMoved:
                if holdsSpace, panStart == nil { NSCursor.openHand.set() }
                return event
            case .leftMouseDown:
                guard holdsSpace, location(of: event) != nil else { return event }
                beginPan(event)
                return nil
            case .otherMouseDown:
                guard event.buttonNumber == 2, location(of: event) != nil else { return event }
                beginPan(event)
                return nil
            case .leftMouseDragged, .otherMouseDragged:
                guard let start = panStart else { return event }
                let now = event.locationInWindow
                NSCursor.closedHand.set()
                onPan(.moved(CGSize(width: now.x - start.x, height: start.y - now.y)))
                return nil
            case .leftMouseUp, .otherMouseUp:
                guard panStart != nil else { return event }
                panStart = nil
                onPan(.ended)
                (holdsSpace ? NSCursor.openHand : NSCursor.arrow).set()
                return nil
            default:
                return event
            }
        }

        private func wheel(_ event: NSEvent) -> NSEvent? {
            if panStart != nil { return nil }
            guard let point = location(of: event) else { return event }
            let precise = event.hasPreciseScrollingDeltas
            guard !precise || event.modifierFlags.contains(.command) else { return event }
            var lines = precise ? event.scrollingDeltaY / Self.pointsPerLine : event.scrollingDeltaY
            // Away from you zooms in, whichever way scrolling is set to go.
            if event.isDirectionInvertedFromDevice { lines = -lines }
            guard lines != 0 else { return nil }
            onZoom(pow(Self.lineZoom, max(-4, min(4, lines))), point)
            return nil
        }

        /// Space pans only over the canvas, and never while typing.
        private func canHoldSpace(_ event: NSEvent) -> Bool {
            guard event.window === window, let window,
                event.modifierFlags.isDisjoint(with: [.command, .control, .option])
            else { return false }
            if let editor = window.firstResponder as? NSTextView, editor.isEditable { return false }
            return contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        }

        private func beginPan(_ event: NSEvent) {
            panStart = event.locationInWindow
            NSCursor.closedHand.set()
            onPan(.began)
        }

        private func releaseSpace() {
            guard holdsSpace else { return }
            holdsSpace = false
            if panStart == nil { NSCursor.arrow.set() }
        }

        /// The event's point in this view, when it's over the canvas.
        private func location(of event: NSEvent) -> CGPoint? {
            guard event.window === window else { return nil }
            let point = convert(event.locationInWindow, from: nil)
            return contains(point) ? point : nil
        }

        private func contains(_ point: CGPoint) -> Bool {
            bounds.contains(point) && !excluded.contains { $0.contains(point) }
        }
    }
}
