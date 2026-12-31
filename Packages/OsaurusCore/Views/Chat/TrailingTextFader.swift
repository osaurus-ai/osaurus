//
//  TrailingTextFader.swift
//  osaurus
//
//  Fades streamed text in word by word. The text is already in the view and
//  laid out when its fade starts: only its color changes, through temporary
//  layout-manager attributes, so a frame of the fade costs no layout.
//
//  Text arrives in batches a few times a second. Each batch's words start at
//  even intervals across the time until the next batch is due, so the reveal
//  runs continuously instead of pulsing once per batch.
//

import AppKit
import QuartzCore

@MainActor
final class TrailingTextFader {

    /// Time for one word to go from clear to its full color.
    static let fadeDuration: CFTimeInterval = 0.22
    /// Most separately timed pieces in one batch. A fast model's batch holds
    /// dozens of words; past this, neighbors share a start time.
    static let maxPiecesPerBatch = 12
    /// Bounds on the gap a batch is spread across. The upper one keeps text
    /// after a stall from trickling out.
    static let gapRange: ClosedRange<CFTimeInterval> = 0.03 ... 0.16

    /// The fade is part of Smooth Streaming, and motion the system setting
    /// turns off.
    static var isEnabled: Bool {
        StreamingDeltaProcessor.readSmoothStreamingEnabled() && !ChatFrameAnimator.reduceMotion
    }

    /// Whether a fade can run for a view. Off screen nothing ticks, so text
    /// there is shown outright. Replaced in tests, which have no screen.
    var canAnimate: (NSTextView) -> Bool = { isEnabled && $0.window?.isVisible == true }

    private struct Piece {
        var range: NSRange
        let start: CFTimeInterval
        /// The clear color is already applied and waits for `start`.
        var isHidden = false
    }

    private weak var textView: NSTextView?
    /// Fades still to finish, oldest first, in textStorage offsets.
    private var pieces: [Piece] = []
    private let ticker = ChatDisplayTicker()
    /// Last observed textStorage length for the bound textView.
    private var lastLength = 0
    private var lastBatchAt: CFTimeInterval?
    /// Smoothed time between batches.
    private var expectedGap: CFTimeInterval = StreamingDeltaProcessor.deliveryInterval

    var isAnimating: Bool { !pieces.isEmpty }
    /// Ranges still fading, for tests.
    var activeRanges: [NSRange] { pieces.map(\.range) }

    // MARK: - Public API

    /// Take the view's current text as already shown. For full rebuilds
    /// (width change, theme change, first paint), where nothing arrived.
    func resync(textView: NSTextView) {
        settle()
        self.textView = textView
        lastLength = textView.textStorage?.length ?? 0
        lastBatchAt = nil
    }

    /// Longest text `begin` treats as having just arrived.
    private static let maxOpeningLength = 160

    /// First text in a streaming view. A short opening just arrived and fades
    /// in; anything longer is a reply already under way, shown as it stands.
    func begin(textView: NSTextView, now: CFTimeInterval = CACurrentMediaTime()) {
        resync(textView: textView)
        guard lastLength <= Self.maxOpeningLength else { return }
        lastLength = 0
        recordAppend(textView: textView, now: now)
    }

    /// Fade in whatever the last edit added to the end of the text. Call
    /// after each streaming textStorage edit.
    func recordAppend(textView: NSTextView, now: CFTimeInterval = CACurrentMediaTime()) {
        let length = textView.textStorage?.length ?? 0
        guard self.textView === textView else {
            // First sight of this view: its text was not streamed just now.
            resync(textView: textView)
            return
        }
        let previous = lastLength
        lastLength = length
        if length < previous {
            // Markdown closing up (a link collapsing to its title) shortens
            // the text. Fades before the new end carry on.
            trimPieces(to: length, now: now)
            return
        }
        guard length > previous else {
            reapply(now: now)
            return
        }
        guard canAnimate(textView) else {
            settle()
            return
        }

        if let lastBatchAt {
            let gap = min(max(now - lastBatchAt, Self.gapRange.lowerBound), Self.gapRange.upperBound)
            expectedGap += (gap - expectedGap) * 0.3
        }
        lastBatchAt = now

        let added = NSRange(location: previous, length: length - previous)
        let words = Self.wordRanges(in: textView.string as NSString, range: added, limit: Self.maxPiecesPerBatch)
        for (index, range) in words.enumerated() {
            let start = now + expectedGap * Double(index) / Double(words.count)
            pieces.append(Piece(range: range, start: start))
        }
        ChatPerfTrace.shared.count("fader.batches")
        reapply(now: now)
        ticker.start(on: textView) { [weak self] now in self?.step(now: now) }
    }

    /// Show everything at once and stop.
    func snap() {
        settle()
        if let textView { lastLength = textView.textStorage?.length ?? 0 }
        lastBatchAt = nil
    }

    /// Clear all state: the bound textView is going away.
    func reset() {
        settle()
        textView = nil
        lastLength = 0
        lastBatchAt = nil
    }

    // MARK: - Words

    /// Splits `range` into words, each keeping the whitespace after it, and
    /// merges neighbors evenly down to `limit` pieces. Text without spaces
    /// (Chinese, Japanese, a long URL) comes back as one piece per run of
    /// characters so it still arrives gradually.
    static func wordRanges(in string: NSString, range: NSRange, limit: Int) -> [NSRange] {
        guard range.length > 0, limit > 0 else { return [] }
        let whitespace = CharacterSet.whitespacesAndNewlines
        var words: [NSRange] = []
        var start = range.location
        var sawSpace = false
        for index in range.location ..< range.upperBound {
            let isSpace = Unicode.Scalar(string.character(at: index)).map(whitespace.contains) ?? false
            if sawSpace, !isSpace {
                words.append(NSRange(location: start, length: index - start))
                start = index
            }
            sawSpace = isSpace
        }
        words.append(NSRange(location: start, length: range.upperBound - start))

        if words.count == 1, range.length > 8 {
            let size = max(4, (range.length + limit - 1) / limit)
            words = []
            var location = range.location
            while location < range.upperBound {
                let end = min(location + size, range.upperBound)
                // Never split a composed character between two fades.
                var next = end
                if end < string.length {
                    let character = string.rangeOfComposedCharacterSequence(at: end)
                    next = character.location > location ? character.location : character.upperBound
                }
                next = min(next, range.upperBound)
                words.append(NSRange(location: location, length: next - location))
                location = next
            }
        }
        guard words.count > limit else { return words }
        return (0 ..< limit).map { slot in
            let first = words[slot * words.count / limit]
            let last = words[(slot + 1) * words.count / limit - 1]
            return NSRange(location: first.location, length: last.upperBound - first.location)
        }
    }

    // MARK: - Private

    /// One frame: retire finished pieces, tint the ones in progress.
    func step(now: CFTimeInterval) {
        guard let textView, let layoutManager = textView.layoutManager, let storage = textView.textStorage else {
            pieces.removeAll()
            ticker.stop()
            return
        }
        ChatPerfTrace.shared.time("fader.step") {
            var remaining: [Piece] = []
            remaining.reserveCapacity(pieces.count)
            for var piece in pieces {
                let range = NSIntersectionRange(piece.range, NSRange(location: 0, length: storage.length))
                guard range.length > 0 else { continue }
                let progress = (now - piece.start) / Self.fadeDuration
                if progress >= 1 {
                    layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
                    continue
                }
                if progress > 0 {
                    // Ease out: most of the color arrives early, so text is
                    // readable well before the fade ends.
                    let left = 1 - CGFloat(progress)
                    tint(range, alpha: 1 - left * left, layoutManager: layoutManager, storage: storage)
                } else if !piece.isHidden {
                    tint(range, alpha: 0, layoutManager: layoutManager, storage: storage)
                    piece.isHidden = true
                }
                remaining.append(piece)
            }
            pieces = remaining
        }
        if pieces.isEmpty { ticker.stop() }
    }

    /// An edit can replace characters that are still fading, which drops
    /// their temporary color. Put it back before the next draw.
    private func reapply(now: CFTimeInterval) {
        guard !pieces.isEmpty else { return }
        for index in pieces.indices { pieces[index].isHidden = false }
        step(now: now)
    }

    /// Scales each span's own color, so links and code keep theirs.
    private func tint(
        _ range: NSRange, alpha: CGFloat, layoutManager: NSLayoutManager, storage: NSTextStorage
    ) {
        storage.enumerateAttribute(.foregroundColor, in: range, options: []) { value, span, _ in
            let base = (value as? NSColor) ?? .labelColor
            layoutManager.addTemporaryAttribute(
                .foregroundColor, value: base.withAlphaComponent(base.alphaComponent * alpha),
                forCharacterRange: span)
        }
    }

    private func trimPieces(to length: Int, now: CFTimeInterval) {
        let whole = NSRange(location: 0, length: length)
        pieces = pieces.compactMap { piece in
            var piece = piece
            piece.range = NSIntersectionRange(piece.range, whole)
            return piece.range.length > 0 ? piece : nil
        }
        reapply(now: now)
        if pieces.isEmpty { ticker.stop() }
    }

    private func settle() {
        ticker.stop()
        guard !pieces.isEmpty else { return }
        if let textView, let layoutManager = textView.layoutManager, let storage = textView.textStorage {
            let whole = NSRange(location: 0, length: storage.length)
            for piece in pieces {
                let range = NSIntersectionRange(piece.range, whole)
                guard range.length > 0 else { continue }
                layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
            }
        }
        pieces.removeAll()
    }
}
