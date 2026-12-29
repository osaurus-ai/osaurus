//
//  CatalogResolvedThemeCostTests.swift
//  osaurusTests
//
//  Scoped theme reads run inside every view body; they must stay cheap and
//  agree with a direct resolution of the installed design snapshot.
//

import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct CatalogResolvedThemeCostTests {
    @Test func scopedReadsStayCheap() {
        let root = ThemeManager.shared.currentTheme
        let scoped = root.catalogFamily(5).catalogFamily(36)
        _ = scoped.colors
        let rounds = 2_000
        let start = Date()
        var sink = 0
        for _ in 0 ..< rounds {
            sink &+= scoped.colors.text.primary.hashValue
            sink &+= Int(scoped.typography.styles.body.size)
            sink &+= Int(scoped.radius.medium)
        }
        let perRead = Date().timeIntervalSince(start) / Double(rounds) * 1_000_000
        withExtendedLifetime(sink) {}
        #expect(perRead < 150, "scoped theme reads cost \(perRead)µs")
    }

    @Test func readsFollowTheInstalledSnapshot() throws {
        let overlay = DesignThemeOverlay.shared
        let original = try #require(overlay.current())
        defer { overlay.install(original) }
        let scoped = ThemeManager.shared.currentTheme.catalogFamily(5)
        let key = CatalogElementAssignments.routed("component.library.5.foreground", mappings: original.document.mappings)
        let role = try #require(original.document.mappings[key])
        func red() -> CGFloat { NSColor(scoped.colors.text.primary).usingColorSpace(.sRGB)?.redComponent ?? -1 }
        let before = red()

        var edited = original.document
        edited.tokens[role]?.light = .string("#FF0000FF")
        edited.tokens[role]?.dark = .string("#FF0000FF")
        overlay.install(try DesignLibraryDefinition.makeSnapshot(edited, baseline: original.document))
        #expect(red() == 1, "an edited token reaches scoped reads")

        overlay.install(original)
        #expect(red() == before, "restoring the snapshot restores scoped reads")
    }

    @Test func mappedLayoutSlotsPaintAndUnmappedSlotsInherit() throws {
        // Parallel suites render through the shared overlay, so the edited
        // snapshot stays local instead of being installed.
        let original = try #require(DesignThemeOverlay.shared.current())
        let key = "component.library.6.elements.layout.standard.optionPaddingY"
        #expect(original.document.mappings[key] == nil)
        #expect(CatalogLayoutAssignments.resolve(key, snapshot: original, mode: "dark", inheriting: 4) == 4)

        var edited = original.document
        edited.mappings[key] = "space.12"
        let snapshot = try DesignLibraryDefinition.makeSnapshot(edited)
        let assigned = try #require(edited.tokens["space.12"]?["dark"].designNumber)
        #expect(CatalogLayoutAssignments.resolve(key, snapshot: snapshot, mode: "dark", inheriting: 4) == assigned)
    }

    @Test func previewThemesResolveAssignmentsFromTheirOwnSnapshot() throws {
        func preview(_ swatch: ThemeAccentSwatch) throws -> (CustomizableTheme, DesignThemeSnapshot) {
            let document = ThemeDocument(name: swatch.rawValue, preferences: ThemePreferences(accent: .swatch(swatch)))
            let snapshot = try ThemeCompiler.compile(document, highContrast: false).snapshot
            return (CustomizableTheme(resolved: snapshot.light, fontScale: 1, designSnapshot: snapshot), snapshot)
        }
        let key = "component.button.primary.default.background"
        func expected(_ snapshot: DesignThemeSnapshot) throws -> String {
            let role = try #require(snapshot.document.mappings[key])
            return try #require(snapshot.document.tokens[role]?.light.designString)
        }
        let (violet, violetSnapshot) = try preview(.violet)
        let (rose, roseSnapshot) = try preview(.rose)
        let violetHex = try expected(violetSnapshot)
        let roseHex = try expected(roseSnapshot)
        #expect(violetHex != roseHex)
        // Neither snapshot is installed; each preview still reads its own.
        #expect(DesignButtonBindings.value(key, theme: violet)?.designString == violetHex)
        #expect(DesignButtonBindings.value(key, theme: rose)?.designString == roseHex)
        #expect(DesignButtonBindings.value(key, theme: violet.catalogFamily(5))?.designString == violetHex)
    }

    @Test func onboardingKeepsItsOwnTypeRamp() {
        let root = ThemeManager.shared.currentTheme
        let onboarding = root.catalogFamily(55).typography.styles
        let styles = root.typography.styles
        #expect(onboarding.hero.size == styles.hero.size)
        #expect(onboarding.display.size == styles.display.size)
        #expect(onboarding.title.size == styles.title.size)
        #expect(onboarding.bodySmall.lineHeight == styles.bodySmall.lineHeight)
        #expect(onboarding.micro.size == styles.micro.size)
    }
}
