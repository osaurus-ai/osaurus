//
//  SymbolImageCache.swift
//  osaurus
//
//  Shared memo for SF Symbol images used in the native chat cell views.
//

import AppKit

/// `NSImage(systemSymbolName:)` resolves a vector glyph through CUICatalog, a
/// lookup that runs on the main thread during table-cell construction (e.g.
/// `NativeThinkingView.buildViews`, the assistant-actions header) and has shown
/// up as app hangs while scrolling or streaming a conversation. The base symbol
/// image for a given name is immutable — callers tint via the hosting view and
/// derive sized copies with `withSymbolConfiguration` — so it is safe to resolve
/// once and serve the memo thereafter.
enum SymbolImageCache {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var cache: [String: NSImage] = [:]

    /// `pointSize`/`weight` bake a symbol configuration into the memoized
    /// image, so glyphs that swap between symbols with different aspect
    /// ratios (chevron.right ↔ chevron.down) share font metrics instead of
    /// being force-fit into the image view's frame.
    static func image(
        _ name: String,
        accessibilityDescription: String? = nil,
        pointSize: CGFloat? = nil,
        weight: NSFont.Weight = .regular
    ) -> NSImage? {
        let key = "\(name)\u{1}\(accessibilityDescription ?? "")\u{1}\(pointSize ?? -1)\u{1}\(weight.rawValue)"
        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard
            var image = NSImage(
                systemSymbolName: name,
                accessibilityDescription: accessibilityDescription
            )
        else {
            return nil
        }
        if let pointSize,
            let configured = image.withSymbolConfiguration(.init(pointSize: pointSize, weight: weight))
        {
            image = configured
        }
        lock.lock()
        // The distinct-symbol working set is small; the cap is a safety net
        // (reset-on-overflow, not LRU — entries are cheap to re-resolve).
        if cache.count >= 512 { cache.removeAll() }
        cache[key] = image
        lock.unlock()
        return image
    }

    /// A 90°-clockwise-rotated copy of `image(name, ...)`, memoized. Used for
    /// the expand chevron: chevron.right and chevron.down are distinct glyphs
    /// with different proportions (9×11 vs 11×8 at 10pt), so swapping symbols
    /// visibly changes size — rotating the right chevron keeps the exact same
    /// glyph mass. Baked into the bitmap (unlike a layer transform) so
    /// table-cell relayout can't reset it.
    static func rotatedDownChevron(pointSize: CGFloat, weight: NSFont.Weight) -> NSImage? {
        let key = "chevron.right\u{1}rot90\u{1}\(pointSize)\u{1}\(weight.rawValue)"
        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let base = image("chevron.right", pointSize: pointSize, weight: weight) else {
            return nil
        }
        let size = NSSize(width: base.size.height, height: base.size.width)
        // Drawing-handler image: re-renders at the destination context's
        // scale, so the rotated glyph stays crisp on retina displays.
        let rotated = NSImage(size: size, flipped: false) { _ in
            let transform = NSAffineTransform()
            transform.translateX(by: size.width / 2, yBy: size.height / 2)
            transform.rotate(byDegrees: -90)
            transform.concat()
            base.draw(
                at: NSPoint(x: -base.size.width / 2, y: -base.size.height / 2),
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
            return true
        }
        rotated.isTemplate = base.isTemplate

        lock.lock()
        if cache.count >= 512 { cache.removeAll() }
        cache[key] = rotated
        lock.unlock()
        return rotated
    }

    /// `name` drawn on a `side`-square canvas with its visible ink in the
    /// exact middle, memoized. SF Symbols carry uneven margins (the magnifier's
    /// handle, the folder's tab), so centering their frames leaves a column of
    /// different symbols visibly ragged and sitting above the text beside it.
    static func centered(
        _ name: String, side: CGFloat, pointSize: CGFloat, weight: NSFont.Weight = .regular
    ) -> NSImage? {
        let key = "\(name)\u{1}centered\u{1}\(side)\u{1}\(pointSize)\u{1}\(weight.rawValue)"
        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let base = image(name, pointSize: pointSize, weight: weight), let ink = inkBounds(of: base) else {
            return nil
        }
        // Only a symbol too big for the canvas shrinks.
        let scale = min(1, side / max(ink.width, ink.height))
        // Whole pixels on a 2x display keep the strokes crisp.
        func origin(_ mid: CGFloat) -> CGFloat { ((side / 2 - mid * scale) * 2).rounded() / 2 }
        let rect = NSRect(
            x: origin(ink.midX), y: origin(ink.midY),
            width: base.size.width * scale, height: base.size.height * scale)
        let centered = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            base.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        centered.isTemplate = base.isTemplate

        lock.lock()
        if cache.count >= 512 { cache.removeAll() }
        cache[key] = centered
        lock.unlock()
        return centered
    }

    /// The rectangle `image` actually paints, in its own points.
    private static func inkBounds(of image: NSImage) -> NSRect? {
        let scale: CGFloat = 4
        let width = Int(ceil(image.size.width * scale)), height = Int(ceil(image.size.height * scale))
        guard width > 0, height > 0,
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var minX = width, maxX = -1, minRow = height, maxRow = -1
        for row in 0 ..< height {
            for x in 0 ..< width where data[(row * width + x) * 4 + 3] > 64 {
                minX = min(minX, x)
                maxX = max(maxX, x)
                minRow = min(minRow, row)
                maxRow = max(maxRow, row)
            }
        }
        guard maxX >= minX else { return nil }
        // Bitmap rows run top down, the image's points bottom up.
        return NSRect(
            x: CGFloat(minX) / scale, y: CGFloat(height - 1 - maxRow) / scale,
            width: CGFloat(maxX - minX + 1) / scale, height: CGFloat(maxRow - minRow + 1) / scale)
    }

    /// Gap between a `slot`-wide disclosure frame's trailing edge and the
    /// right chevron centered in it. Headers pull the frame out by this so
    /// the glyph, not its empty frame, sits on the card's trailing padding
    /// and mirrors the leading node.
    static func chevronTrailingSlack(slot: CGFloat, pointSize: CGFloat, weight: NSFont.Weight) -> CGFloat {
        guard let chevron = image("chevron.right", pointSize: pointSize, weight: weight) else { return 0 }
        return max(0, (slot - chevron.size.width) / 2)
    }

    /// Drop all memoized symbols (memory-pressure response). Entries are
    /// re-resolved lazily on next use.
    static func clear() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }
}
