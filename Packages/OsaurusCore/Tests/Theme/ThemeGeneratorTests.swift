//
//  ThemeGeneratorTests.swift
//  osaurusTests
//
//  Every preference combination the editor can produce compiles to a theme
//  that meets contrast, and custom accents are tamed.
//

import Foundation
import Testing

@testable import OsaurusCore

struct ThemeGeneratorTests {
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }
    }

    @Test
    func everySwatchToneAndContrastMeetsTargets() throws {
        for swatch in ThemeAccentSwatch.allCases {
            for tone in ThemeTone.allCases {
                for contrast in ThemeContrastLevel.allCases {
                    let document = ThemeDocument(
                        name: "probe",
                        preferences: ThemePreferences(accent: .swatch(swatch), tone: tone, contrast: contrast)
                    )
                    let compiled = try ThemeCompiler.compile(document, highContrast: false)
                    #expect(
                        compiled.contrastFindings.isEmpty,
                        "\(swatch) \(tone) \(contrast): \(compiled.contrastFindings.map(\.message))"
                    )
                }
            }
        }
    }

    @Test
    func randomCustomAccentsAreSolvedAndTamed() {
        var rng = SeededGenerator(state: 0x5EED)
        for _ in 0 ..< 200 {
            let hex = String(format: "#%06X", Int.random(in: 0 ... 0xFFFFFF, using: &rng))
            for tone in ThemeTone.allCases {
                for high in [false, true] {
                    let primitives = ThemeGenerator.accentPrimitives(.custom(hex), tone: tone, highContrast: high)
                    assertAccentContract(primitives, tone: tone, high: high, label: "\(hex) \(tone) high=\(high)")
                }
            }
        }
    }

    @Test
    func garishMagentaIsTamed() throws {
        let primitives = ThemeGenerator.accentPrimitives(.custom("#FF00FF"), tone: .warm, highContrast: false)
        for mode in ["light", "dark"] {
            let hex = try #require(primitives["accent/background"]?[mode])
            let color = try #require(ThemeColorMath.rgb(hex: hex))
            let lch = ThemeColorMath.oklch(color)
            #expect(lch.c <= ThemeGenerator.maxAccentChroma.light + 0.005)
            // Hue is kept: still a magenta.
            #expect(abs(lch.h - ThemeColorMath.oklch(ThemeColorMath.rgb(hex: "#FF00FF")!).h) < 6)
        }
    }

    private func assertAccentContract(
        _ primitives: [String: DesignPrimitiveColor], tone: ThemeTone, high: Bool, label: String
    ) {
        let ramp = tone.primitives
        let text = high ? 7.0 : 4.5
        func rgb(_ map: [String: DesignPrimitiveColor], _ key: String, _ mode: String) -> ThemeRGB? {
            map[key].flatMap { ThemeColorMath.rgb(hex: $0[mode]) }
        }
        for mode in ["light", "dark"] {
            guard let bg = rgb(primitives, "accent/background", mode), let on = rgb(primitives, "accent/foreground", mode),
                let hover = rgb(primitives, "accent/backgroundHover", mode), let link = rgb(primitives, "accent/link", mode),
                let canvas = rgb(ramp, "neutral/0", mode), let hl = rgb(primitives, "highlight/background", mode),
                let hlOn = rgb(primitives, "highlight/foreground", mode)
            else {
                Issue.record("missing primitive for \(label) \(mode)")
                continue
            }
            #expect(ThemeColorMath.contrast(on, bg) >= text, "\(label) \(mode) on-accent")
            #expect(ThemeColorMath.contrast(on, hover) >= text, "\(label) \(mode) on-accent hover")
            #expect(ThemeColorMath.contrast(bg, canvas) >= 3, "\(label) \(mode) accent vs canvas")
            #expect(ThemeColorMath.contrast(link, canvas) >= text, "\(label) \(mode) link")
            #expect(ThemeColorMath.contrast(hlOn, hl) >= text, "\(label) \(mode) highlight")
            let limit = mode == "dark" ? ThemeGenerator.maxAccentChroma.dark : ThemeGenerator.maxAccentChroma.light
            #expect(ThemeColorMath.oklch(bg).c <= limit + 0.005, "\(label) \(mode) chroma")
        }
    }

    @Test
    func osaurusPresetMatchesBundledLibrary() throws {
        let compiled = try ThemeCompiler.compile(ThemePresets.osaurus, highContrast: false)
        let bundled = try #require(DesignLibraryRuntime.bundledSnapshot())
        for (key, token) in bundled.document.tokens where key.hasPrefix("color.") {
            for mode in ["light", "dark"] {
                #expect(
                    compiled.snapshot.document.tokens[key]?[mode].designString?.uppercased()
                        == token[mode].designString?.uppercased(),
                    "\(key) \(mode)"
                )
            }
        }
        #expect(compiled.snapshot.light.colors.surface.canvas == bundled.light.colors.surface.canvas)
    }

    @Test
    func toneAndAccentReachTheResolvedTheme() throws {
        let document = ThemeDocument(
            name: "Nordish", preferences: ThemePreferences(accent: .swatch(.blue), tone: .cool)
        )
        let compiled = try ThemeCompiler.compile(document, highContrast: false)
        let cool = ThemeTone.cool.primitives
        #expect(compiled.snapshot.light.colors.surface.canvas.uppercased() == cool["neutral/0"]?.light.uppercased())
        #expect(compiled.snapshot.dark.colors.surface.canvas.uppercased() == cool["neutral/0"]?.dark.uppercased())
        let accent = ThemeGenerator.accentPrimitives(.swatch(.blue), tone: .cool, highContrast: false)
        #expect(
            compiled.snapshot.light.colors.action.primary.default.background.uppercased()
                == accent["accent/background"]?.light.uppercased()
        )
    }

    @Test
    func readabilityStacksWithFontScale() throws {
        var preferences = ThemePreferences()
        preferences.readability.readingSize = .larger
        preferences.readability.lineSpacing = .relaxed
        preferences.readability.largerControls = true
        preferences.readability.strongerOutlines = true
        let compiled = try ThemeCompiler.compile(ThemeDocument(name: "Big", preferences: preferences), highContrast: false)
        let base = try #require(DesignLibraryRuntime.bundledSnapshot()).light
        let light = compiled.snapshot.light
        #expect(light.typography.styles.chatBody.size == base.typography.styles.chatBody.size + 4)
        #expect(light.typography.styles.code.size == base.typography.styles.code.size + 4)
        #expect(light.typography.styles.heading.size == base.typography.styles.heading.size + 2)
        #expect(light.typography.styles.caption.size >= 13)
        #expect(light.typography.styles.chatBody.lineHeight > base.typography.styles.chatBody.lineHeight)
        #expect(light.controlSize.defaultHeight == 38)
        #expect(light.controlSize.rowMinimumHeight == 42)
        #expect(light.controlSize.chatAvatar == 28)
        #expect(light.stroke.default == 1.5)
        #expect(light.stroke.focus == 3)

        let theme = CustomizableTheme(resolved: light, fontScale: 1.6)
        #expect(abs(theme.scaledTextStyle(.chatBody).size - (base.typography.styles.chatBody.size + 4) * 1.6) < 0.001)
    }

    @Test
    func subtleCornersAndHighContrastScalars() throws {
        let document = ThemeDocument(
            name: "Crisp", preferences: ThemePreferences(contrast: .high, corners: .subtle)
        )
        let compiled = try ThemeCompiler.compile(document, highContrast: false)
        let light = compiled.snapshot.light
        #expect(light.radius.medium == 5)
        #expect(light.radius.bubble == 12)
        #expect(light.windowMaterial.tintOpacity == 1)
        #expect(light.stroke.focus == 3)
        #expect(compiled.contrastFindings.isEmpty)
    }

    @Test
    func transparencySetsTheWindowTint() throws {
        func tint(_ transparency: ThemeTransparency) throws -> (light: Double, dark: Double) {
            let document = ThemeDocument(name: "Pane", preferences: ThemePreferences(transparency: transparency))
            let snapshot = try ThemeCompiler.compile(document, highContrast: false).snapshot
            return (snapshot.light.windowMaterial.tintOpacity, snapshot.dark.windowMaterial.tintOpacity)
        }
        let bundled = ThemeWindowMaterial.lightDefaults.tintOpacity
        #expect(try tint(.frosted).light == bundled)
        #expect(try tint(.frosted).dark == ThemeWindowMaterial.darkDefaults.tintOpacity)
        #expect(try tint(.glass).light < bundled)
        #expect(try tint(.glass).dark < ThemeWindowMaterial.darkDefaults.tintOpacity)
        let solid = try tint(.solid)
        #expect(solid.light == 1 && solid.dark == 1)
    }

    @Test
    func systemIncreaseContrastForcesHighRecipe() throws {
        let standard = try ThemeCompiler.compile(ThemePresets.osaurus, highContrast: false)
        let forced = try ThemeCompiler.compile(ThemePresets.osaurus, highContrast: true)
        #expect(standard.snapshot.light.colors.text.secondary != forced.snapshot.light.colors.text.secondary)
        #expect(forced.snapshot.light.windowMaterial.tintOpacity == 1)
    }

    @Test
    func customFontsRetargetEveryRecipe() throws {
        var preferences = ThemePreferences()
        preferences.readability.uiFont = "Atkinson Hyperlegible"
        preferences.readability.codeFont = "Menlo"
        let compiled = try ThemeCompiler.compile(ThemeDocument(name: "Fonts", preferences: preferences), highContrast: false)
        let tokens = compiled.snapshot.document.tokens
        #expect(compiled.snapshot.light.typography.families.ui == "Atkinson Hyperlegible")
        #expect(compiled.snapshot.light.typography.families.code == "Menlo")
        #expect(tokens["type.body"]?.light.designObject?["family"]?.designString == "Atkinson Hyperlegible")
        #expect(tokens["type.code"]?.light.designObject?["family"]?.designString == "Menlo")
    }

    @Test
    func colorOverridesFollowThroughAliases() throws {
        let document = ThemeDocument(
            name: "Override",
            overrides: ThemeOverrides(tokens: [
                "color.surface.canvas": ThemeTokenOverride(light: .string("#F4F1EA"), dark: .string("#14130F")),
                "type.chatBody": .both(.object(["size": .number(18)])),
            ])
        )
        let compiled = try ThemeCompiler.compile(document, highContrast: false)
        #expect(compiled.snapshot.light.colors.surface.canvas.uppercased().hasPrefix("#F4F1EA"))
        #expect(compiled.snapshot.dark.colors.surface.canvas.uppercased().hasPrefix("#14130F"))
        #expect(compiled.snapshot.light.typography.styles.chatBody.size == 18)
        // Line height follows the new size proportionally.
        #expect(compiled.snapshot.light.typography.styles.chatBody.lineHeight > 22)
    }

    @Test
    func lowContrastOverrideIsReported() throws {
        let document = ThemeDocument(
            name: "Faint",
            overrides: ThemeOverrides(tokens: ["color.text.primary": .both(.string("#CCCCCC"))])
        )
        let compiled = try ThemeCompiler.compile(document, highContrast: false)
        #expect(compiled.contrastFindings.contains { $0.foreground == "color.text.primary" && $0.mode == "light" })
    }

    // MARK: Outlines and activity hover

    private func compile(_ edit: (inout ThemePreferences) -> Void, high: Bool = false) throws -> DesignThemeSnapshot {
        var preferences = ThemePreferences()
        edit(&preferences)
        return try ThemeCompiler.compile(ThemeDocument(name: "probe", preferences: preferences), highContrast: high).snapshot
    }

    private func token(_ snapshot: DesignThemeSnapshot, _ name: String, _ mode: String) -> String? {
        snapshot.document.tokens[name]?[mode].designString?.uppercased()
    }

    @Test
    func defaultOutlinesAndHoverMatchTheLibrary() throws {
        let plain = try compile { _ in }
        let explicit = try compile {
            $0.resolvedOutlines = .default
            $0.resolvedActivityHover = .default
        }
        for name in ["color.border.default", "color.border.subtle", "color.border.strong", "color.surface.activityHover",
                     "stroke.default", "stroke.focus"] {
            for mode in ThemeGenerator.modes {
                #expect(explicit.document.tokens[name]?[mode] == plain.document.tokens[name]?[mode], "\(name) \(mode)")
            }
        }
        // The activity hover starts as the shared hover wash.
        for mode in ThemeGenerator.modes {
            #expect(token(plain, "color.surface.activityHover", mode) == token(plain, "color.surface.hover", mode))
        }
    }

    @Test(arguments: [0.5, 1.0, 1.5, 2.0, 3.0])
    func outlineWidthSetsStrokeAndTheFocusRingFollows(width: Double) throws {
        let snapshot = try compile { $0.resolvedOutlines.width = width }
        #expect(snapshot.light.stroke.default == width)
        #expect(snapshot.light.stroke.focus == min(max(width * 2, 2), 4))
        let high = try compile({ $0.resolvedOutlines.width = width }, high: true)
        #expect(high.light.stroke.default == max(width, 1.5), "High Contrast keeps at least the old stronger width")
        #expect(snapshot.light.stroke.knockout == 1, "Badge and dot rings are cut-outs, not outlines")
    }

    @Test
    func zeroOutlineOpacityHidesDecorativeBordersOnly() throws {
        let plain = try compile { _ in }
        let hidden = try compile { $0.resolvedOutlines.opacity = 0 }
        for mode in ThemeGenerator.modes {
            for role in ["color.border.subtle", "color.border.default", "color.border.strong"] {
                let rgb = try #require(token(hidden, role, mode).flatMap(ThemeColorMath.rgb(hex:)))
                #expect(rgb.a == 0, "\(role) \(mode)")
            }
            #expect(token(hidden, "color.border.control", mode) == token(plain, "color.border.control", mode))
            #expect(token(hidden, "color.border.focus", mode) == token(plain, "color.border.focus", mode))
        }
    }

    @Test(arguments: [ThemeInkChoice.base, .accent, .custom("#C0392B")])
    func outlineColorKeepsTheLadderAndTheControlFloors(color: ThemeInkChoice) throws {
        let plain = try compile { _ in }
        let snapshot = try compile {
            $0.accent = .swatch(.rose)
            $0.resolvedOutlines = ThemeOutlines(width: 1, color: color, opacity: 0.6)
        }
        for mode in ThemeGenerator.modes {
            let canvas = try #require(token(snapshot, "color.surface.canvas", mode).flatMap(ThemeColorMath.rgb(hex:)))
            func ratio(_ role: String) throws -> Double {
                let rgb = try #require(token(snapshot, role, mode).flatMap(ThemeColorMath.rgb(hex:)))
                #expect(abs(rgb.a - 0.6) < 0.01, "\(role) \(mode) alpha")
                return ThemeColorMath.contrast(rgb, canvas, backdrop: canvas)
            }
            let subtle = try ratio("color.border.subtle"), base = try ratio("color.border.default"), strong = try ratio("color.border.strong")
            #expect(subtle <= base && base <= strong, "\(mode): \(subtle) ≤ \(base) ≤ \(strong)")
            #expect(token(snapshot, "color.border.control", mode) == token(plain, "color.border.control", mode))
            #expect(token(snapshot, "color.border.focus", mode) != nil)
        }
    }

    @Test
    func highContrastKeepsItsBordersAndJSONOverridesWin() throws {
        let high = try compile({ $0.resolvedOutlines = ThemeOutlines(color: .accent, opacity: 0.3) }, high: true)
        let plainHigh = try compile({ _ in }, high: true)
        #expect(token(high, "color.border.default", "light") == token(plainHigh, "color.border.default", "light"))

        var preferences = ThemePreferences()
        preferences.resolvedOutlines = ThemeOutlines(color: .accent, opacity: 0.3)
        preferences.resolvedActivityHover = ThemeActivityHover(color: .accent, opacity: 0.5)
        let document = ThemeDocument(
            name: "Override", preferences: preferences,
            overrides: ThemeOverrides(tokens: [
                "color.border.default": .both(.string("#123456")),
                "color.surface.activityHover": .both(.string("#65432180")),
            ]))
        let snapshot = try ThemeCompiler.compile(document, highContrast: false).snapshot
        #expect(token(snapshot, "color.border.default", "dark")?.hasPrefix("#123456") == true)
        #expect(token(snapshot, "color.surface.activityHover", "dark") == "#65432180")
    }

    @Test
    func activityHoverPaintsItsColorAtItsOpacity() throws {
        let accent = ThemeGenerator.accentPrimitives(.swatch(.green), tone: .warm, highContrast: false)
        let snapshot = try compile {
            $0.accent = .swatch(.green)
            $0.resolvedActivityHover = ThemeActivityHover(color: .accent, opacity: 0.25)
        }
        for mode in ThemeGenerator.modes {
            let hover = try #require(token(snapshot, "color.surface.activityHover", mode))
            #expect(hover.prefix(7) == (accent["accent/background"]?[mode].uppercased().prefix(7) ?? ""))
            #expect(hover.hasSuffix("40"), "25% alpha")
            // Only the activity headers change; other hovers keep the wash.
            #expect(token(snapshot, "color.surface.hover", mode) != hover)
        }
        let none = try compile { $0.resolvedActivityHover = ThemeActivityHover(opacity: 0) }
        #expect(token(none, "color.surface.activityHover", "light")?.hasSuffix("00") == true)
        let mapped = snapshot.document.mappings[AgentContentSurfaceAssignments.key(34, "activityHeader", "hover")]
        #expect(mapped == "color.surface.activityHover")
    }
}
