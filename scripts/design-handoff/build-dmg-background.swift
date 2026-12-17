#!/usr/bin/env swift
//
// Renders the DMG window background (assets/dmg-bg.tiff): the brand teal
// night, a lime light shaft onto the app icon, and chevrons down to
// Applications. Output is deterministic, so re-running with unchanged
// constants reproduces the committed TIFF byte for byte.
//
//   swift scripts/design-handoff/build-dmg-background.swift [--preview out.png]
//
// The TIFF carries a 1x and a 2x (144 dpi) representation, so Finder draws it
// sharp on Retina displays.

import AppKit
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Layout (points, y down from the top of the window's content area)

// Window, icon size and icon centres must match scripts/build/create_dmgs.sh.
let windowWidth: CGFloat = 520
/// Content height Finder shows under a 640 pt window with a standard title bar.
let visibleHeight: CGFloat = 612
/// Painted past the right and bottom edges so a taller title bar or a
/// slightly wider window never shows Finder's white canvas.
let canvas = CGSize(width: 600, height: 720)

let iconSize: CGFloat = 128
let appCenter = CGPoint(x: 260, y: 182)
let applicationsCenter = CGPoint(x: 260, y: 432)
/// Finder draws each icon's name this far below the icon centre.
let labelOffset: CGFloat = 82
let labelPill = CGSize(width: 132, height: 24)

let wordmarkHeight: CGFloat = 15
let wordmarkCenterY: CGFloat = 578

// MARK: - Palette (scripts/design-handoff/build-theme-tones.py)

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

let deepTeal: UInt32 = 0x013334
let ink: UInt32 = 0x0B0C0B
let lime: UInt32 = 0xC0EC51
let paleLime: UInt32 = 0xCFF07A
let cream: UInt32 = 0xFDFCFA
let brightTeal: UInt32 = 0x0DB1B5
/// Mid-tone glass: Finder's label text is black or white depending on the
/// system appearance, and both keep about 4.5:1 contrast on this.
let pillFill: UInt32 = 0x5C8A92

// MARK: - Paths

let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let nightPlateURL = repoRoot.appendingPathComponent(
    "Packages/OsaurusCore/Resources/Onboarding/onboarding-scene-night.heic")
let wordmarkURL = repoRoot.appendingPathComponent(
    "App/osaurus/Assets.xcassets/osaurus-logo-wordmark.imageset/osaurus-logo-wordmark.svg")
let outputURL = repoRoot.appendingPathComponent("assets/dmg-bg.tiff")

var previewURL: URL?
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    switch argument {
    case "--preview":
        guard let path = arguments.next() else { fatalError("--preview needs a path") }
        previewURL = URL(fileURLWithPath: path)
    default:
        fatalError("Unknown argument \(argument)")
    }
}

// MARK: - Deterministic randomness

struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> CGFloat { CGFloat(next() >> 11) / CGFloat(1 << 53) }
    mutating func range(_ lower: CGFloat, _ upper: CGFloat) -> CGFloat { lower + (upper - lower) * unit() }
}

// MARK: - Rendering helpers

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let ciContext = CIContext(options: [.workingColorSpace: colorSpace, .outputColorSpace: colorSpace])

func loadImage(_ url: URL) -> CGImage {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { fatalError("Cannot read \(url.path)") }
    return image
}

struct Renderer {
    let scale: CGFloat
    var pixelWidth: Int { Int(canvas.width * scale) }
    var pixelHeight: Int { Int(canvas.height * scale) }

    /// A transparent layer in points with y pointing down.
    func layer(_ draw: (CGContext) -> Void) -> CGImage {
        let context = CGContext(
            data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.translateBy(x: 0, y: CGFloat(pixelHeight))
        context.scaleBy(x: scale, y: -scale)
        context.interpolationQuality = .high
        draw(context)
        return context.makeImage()!
    }

    func blurred(_ image: CGImage, radius: CGFloat) -> CGImage {
        let input = CIImage(cgImage: image)
        let output = input.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius * scale])
            .cropped(to: input.extent)
        return ciContext.createCGImage(output, from: input.extent)!
    }

    /// Grayscale film grain centred on mid gray, for an overlay blend.
    func grain(seed: UInt64) -> CGImage {
        var random = SplitMix64(state: seed)
        var pixels = [UInt8](repeating: 0, count: pixelWidth * pixelHeight)
        for index in pixels.indices {
            let a = random.unit(), b = random.unit()
            pixels[index] = UInt8(clamping: Int(128 + (a + b - 1) * 90))
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(
            width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bitsPerPixel: 8,
            bytesPerRow: pixelWidth, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }
}

extension CGContext {
    /// Draws a full-canvas layer made by `Renderer.layer`.
    func composite(_ image: CGImage, alpha: CGFloat = 1, blend: CGBlendMode = .normal) {
        saveGState()
        setAlpha(alpha)
        setBlendMode(blend)
        concatenate(ctm.inverted())
        draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        restoreGState()
    }

    /// Draws an image upright into a y-down rect.
    func drawUpright(_ image: CGImage, in rect: CGRect) {
        saveGState()
        translateBy(x: rect.minX, y: rect.maxY)
        scaleBy(x: 1, y: -1)
        draw(image, in: CGRect(origin: .zero, size: rect.size))
        restoreGState()
    }

    func fillRadial(center: CGPoint, radius: CGFloat, colors: [CGColor], locations: [CGFloat], scaleY: CGFloat = 1) {
        let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: locations)!
        saveGState()
        translateBy(x: center.x, y: center.y)
        scaleBy(x: 1, y: scaleY)
        drawRadialGradient(
            gradient, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: radius,
            options: [.drawsAfterEndLocation])
        restoreGState()
    }
}

// MARK: - Scene

func renderWordmark(_ renderer: Renderer) -> CGImage {
    guard let svg = NSImage(contentsOf: wordmarkURL) else { fatalError("Cannot read \(wordmarkURL.path)") }
    let height = wordmarkHeight
    let width = height * svg.size.width / svg.size.height
    let rect = CGRect(x: windowWidth / 2 - width / 2, y: wordmarkCenterY - height / 2, width: width, height: height)
    return renderer.layer { context in
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        svg.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        context.setBlendMode(.sourceIn)
        context.setFillColor(rgb(cream))
        context.fill(CGRect(origin: .zero, size: canvas))
    }
}

func render(scale: CGFloat) -> CGImage {
    let renderer = Renderer(scale: scale)
    let full = CGRect(origin: .zero, size: canvas)
    let mid = windowWidth / 2

    return renderer.layer { context in
        // Ground: deep brand teal falling to ink.
        let ground = CGGradient(
            colorsSpace: colorSpace,
            colors: [rgb(0x02292A), rgb(deepTeal), rgb(0x0A1A1A), rgb(ink)] as CFArray,
            locations: [0, 0.3, 0.68, 1])!
        context.drawLinearGradient(
            ground, start: .zero, end: CGPoint(x: 0, y: visibleHeight), options: [.drawsAfterEndLocation])

        // The onboarding night landscape as a low, soft horizon.
        let plate = loadImage(nightPlateURL)
        let plateWidth = canvas.width + 80
        let plateHeight = plateWidth * CGFloat(plate.height) / CGFloat(plate.width)
        let plateRect = CGRect(
            x: mid - plateWidth / 2, y: visibleHeight - plateHeight * 0.78, width: plateWidth, height: plateHeight)
        let horizon = renderer.layer { layer in
            layer.drawUpright(plate, in: plateRect)
            // Keep the plate's light and shape, but in brand teal: its cream
            // clouds read as brown on the dark ground.
            layer.setBlendMode(.color)
            layer.setFillColor(rgb(brightTeal, 0.85))
            layer.fill(plateRect)
            layer.setBlendMode(.destinationIn)
            let fade = CGGradient(
                colorsSpace: colorSpace,
                colors: [rgb(0, 0), rgb(0, 0.85), rgb(0, 1)] as CFArray, locations: [0, 0.55, 1])!
            layer.drawLinearGradient(
                fade, start: CGPoint(x: 0, y: visibleHeight - 280), end: CGPoint(x: 0, y: visibleHeight),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        context.composite(renderer.blurred(horizon, radius: 6), alpha: 0.38)

        // Teal haze along the horizon.
        context.fillRadial(
            center: CGPoint(x: mid, y: visibleHeight + 40), radius: 340,
            colors: [rgb(brightTeal, 0.2), rgb(brightTeal, 0)], locations: [0, 1], scaleY: 0.5)

        // Dot grid, as on the onboarding plates.
        let grid = renderer.layer { layer in
            layer.setFillColor(rgb(cream))
            let step: CGFloat = 9
            var y = step / 2
            while y < canvas.height {
                var x = step / 2
                while x < canvas.width {
                    layer.fillEllipse(in: CGRect(x: x - 0.55, y: y - 0.55, width: 1.1, height: 1.1))
                    x += step
                }
                y += step
            }
        }
        context.composite(grid, alpha: 0.045)

        // Light shaft: rays fanning from above the top edge onto the app icon.
        let source = CGPoint(x: mid, y: -150)
        var rayRandom = SplitMix64(state: 7)
        let rays = renderer.layer { layer in
            let spread = CGGradient(
                colorsSpace: colorSpace,
                colors: [rgb(paleLime, 1), rgb(paleLime, 0.35), rgb(paleLime, 0)] as CFArray,
                locations: [0, 0.55, 1])!
            for index in 0..<13 {
                let t = CGFloat(index) / 12 - 0.5
                let angle = t * 0.62 + rayRandom.range(-0.03, 0.03)
                let width = rayRandom.range(0.012, 0.04)
                let length: CGFloat = 520
                layer.saveGState()
                layer.beginPath()
                layer.move(to: source)
                layer.addLine(to: CGPoint(x: source.x + sin(angle - width) * length, y: source.y + cos(angle - width) * length))
                layer.addLine(to: CGPoint(x: source.x + sin(angle + width) * length, y: source.y + cos(angle + width) * length))
                layer.closePath()
                layer.clip()
                layer.setAlpha(rayRandom.range(0.25, 0.75) * (1 - abs(t) * 0.9))
                layer.drawRadialGradient(
                    spread, startCenter: source, startRadius: 120, endCenter: source, endRadius: length,
                    options: [])
                layer.restoreGState()
            }
        }
        context.composite(renderer.blurred(rays, radius: 7), alpha: 0.68, blend: .screen)
        context.composite(renderer.blurred(rays, radius: 2), alpha: 0.18, blend: .screen)

        // Bloom at the top edge and a pool of light the icon sits in.
        context.fillRadial(
            center: CGPoint(x: mid, y: -20), radius: 250,
            colors: [rgb(paleLime, 0.62), rgb(lime, 0.18), rgb(lime, 0)], locations: [0, 0.45, 1], scaleY: 0.8)
        context.fillRadial(
            center: CGPoint(x: mid, y: appCenter.y + 8), radius: 150,
            colors: [rgb(lime, 0.26), rgb(lime, 0.08), rgb(lime, 0)], locations: [0, 0.5, 1], scaleY: 0.82)

        // Dust caught in the light, densest in the shaft.
        var dust = SplitMix64(state: 42)
        let motes = renderer.layer { layer in
            for _ in 0..<420 {
                let depth = pow(dust.unit(), 1.5)
                let y = depth * (visibleHeight * 0.92) - 10
                let shaftWidth = 70 + depth * 280
                let inShaft = dust.unit() < 0.7
                let x = inShaft
                    ? mid + (dust.unit() + dust.unit() - 1) * shaftWidth
                    : dust.range(-10, windowWidth + 10)
                let radius = pow(dust.unit(), 3) * 1.5 + 0.35
                let brightness = (1 - depth * 0.75) * dust.range(0.25, 1)
                let color = dust.unit() < 0.75 ? paleLime : cream
                layer.setFillColor(rgb(color, brightness))
                layer.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
            }
        }
        context.composite(renderer.blurred(motes, radius: 2.5), alpha: 0.9, blend: .screen)
        context.composite(motes, alpha: 0.85, blend: .screen)

        // Chevrons from the app down to Applications, brightening as they go.
        let gapTop = appCenter.y + labelOffset + labelPill.height / 2
        let gapBottom = applicationsCenter.y - iconSize / 2
        let chevronStep: CGFloat = 18
        let chevronTop = (gapTop + gapBottom) / 2 - chevronStep - 6
        let chevrons = renderer.layer { layer in
            layer.setLineWidth(4)
            layer.setLineCap(.round)
            layer.setLineJoin(.round)
            for (index, alpha) in [0.2, 0.5, 1.0].enumerated() {
                let y = chevronTop + CGFloat(index) * chevronStep
                layer.setStrokeColor(rgb(lime, alpha))
                layer.beginPath()
                layer.move(to: CGPoint(x: mid - 16, y: y))
                layer.addLine(to: CGPoint(x: mid, y: y + 12))
                layer.addLine(to: CGPoint(x: mid + 16, y: y))
                layer.strokePath()
            }
        }
        context.composite(renderer.blurred(chevrons, radius: 6), alpha: 0.9, blend: .screen)
        context.composite(chevrons)

        // A soft floor for the Applications folder.
        context.fillRadial(
            center: CGPoint(x: mid, y: applicationsCenter.y + 10), radius: 120,
            colors: [rgb(brightTeal, 0.16), rgb(brightTeal, 0)], locations: [0, 1], scaleY: 0.8)

        // Glass pills behind Finder's icon labels.
        for center in [appCenter, applicationsCenter] {
            let rect = CGRect(
                x: center.x - labelPill.width / 2, y: center.y + labelOffset - labelPill.height / 2,
                width: labelPill.width, height: labelPill.height)
            let pill = CGPath(roundedRect: rect, cornerWidth: rect.height / 2, cornerHeight: rect.height / 2, transform: nil)
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -2), blur: 10, color: rgb(0x000000, 0.35))
            context.addPath(pill)
            context.setFillColor(rgb(pillFill, 0.94))
            context.fillPath()
            context.restoreGState()
            context.saveGState()
            context.addPath(pill)
            context.clip()
            let sheen = CGGradient(
                colorsSpace: colorSpace, colors: [rgb(cream, 0.14), rgb(cream, 0)] as CFArray, locations: [0, 1])!
            context.drawLinearGradient(
                sheen, start: CGPoint(x: 0, y: rect.minY), end: CGPoint(x: 0, y: rect.midY), options: [])
            context.restoreGState()
            context.addPath(pill)
            context.setStrokeColor(rgb(cream, 0.16))
            context.setLineWidth(1)
            context.strokePath()
        }

        context.composite(renderWordmark(renderer), alpha: 0.38)

        // Vignette over the visible window, then grain.
        context.saveGState()
        context.clip(to: full)
        context.fillRadial(
            center: CGPoint(x: mid, y: visibleHeight * 0.45), radius: 470,
            colors: [rgb(0, 0), rgb(0, 0), rgb(0, 0.55)], locations: [0, 0.5, 1], scaleY: 1.05)
        context.restoreGState()
        context.composite(renderer.grain(seed: 1), alpha: 0.07, blend: .overlay)
    }
}

// MARK: - Output

func opaque(_ image: CGImage) -> CGImage {
    let context = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return context.makeImage()!
}

let standard = opaque(render(scale: 1))
let retina = opaque(render(scale: 2))

guard let destination = CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.tiff.identifier as CFString, 2, nil)
else { fatalError("Cannot write \(outputURL.path)") }
for (image, dpi) in [(standard, 72), (retina, 144)] {
    let properties: [CFString: Any] = [
        kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi,
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5],
    ]
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
}
guard CGImageDestinationFinalize(destination) else { fatalError("Cannot finalize \(outputURL.path)") }
print("Wrote \(outputURL.path) (\(standard.width)x\(standard.height) + \(retina.width)x\(retina.height))")

if let previewURL {
    let preview = CGImageDestinationCreateWithURL(previewURL as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(preview, retina, nil)
    CGImageDestinationFinalize(preview)
    print("Wrote \(previewURL.path)")
}
