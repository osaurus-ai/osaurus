//
//  ThemeDocumentCodecTests.swift
//  osaurus
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Theme document codec")
struct ThemeDocumentCodecTests {
    private func roundTrip(_ document: ThemeDocument) throws -> ThemeDocument {
        try ThemeDocumentCodec.decoder().decode(ThemeDocument.self, from: ThemeDocumentCodec.encode(document))
    }

    @Test func presetsRoundTrip() throws {
        for preset in ThemePresets.all {
            #expect(try roundTrip(preset) == preset)
        }
    }

    @Test func everythingRoundTrips() throws {
        let document = ThemeDocument(
            name: "Everything",
            author: "Tester",
            appearance: .dark,
            preferences: ThemePreferences(
                accent: .custom("#E0457B"),
                tone: .cool,
                contrast: .high,
                corners: .subtle,
                transparency: .glass,
                scrollBars: .minimal,
                chatMinimap: false,
                readability: ThemeReadability(
                    uiFont: "Atkinson Hyperlegible", codeFont: "Menlo", readingSize: .larger,
                    lineSpacing: .relaxed, strongerOutlines: true, largerControls: true
                )
            ),
            overrides: ThemeOverrides(tokens: ["color.text.link": ThemeTokenOverride(light: .string("#0B5F8A"))]),
            codeHighlightTheme: "github-dark",
            messages: ThemeMessagePreferences(showInlineAvatar: false, showAgentName: true)
        )
        let decoded = try roundTrip(document)
        #expect(decoded.preferences == document.preferences)
        #expect(decoded.overrides == document.overrides)
        #expect(decoded.codeHighlightTheme == "github-dark")
        #expect(decoded.messages == document.messages)
        #expect(decoded.lockedAppearance == .dark)
    }

    private func preferencesJSON(_ preferences: ThemePreferences) throws -> [String: Any] {
        let data = try ThemeDocumentCodec.encoder().encode(preferences)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func defaultOutlinesAndHoverAreOmitted() throws {
        var preferences = ThemePreferences()
        preferences.resolvedOutlines = .default
        preferences.resolvedActivityHover = .default
        let json = try preferencesJSON(preferences)
        #expect(json["outlines"] == nil && json["activityHover"] == nil)
        #expect((json["readability"] as? [String: Any])?["strongerOutlines"] as? Bool == false)
        #expect(!preferences.usesFormat9Keys)
    }

    @Test func legacyStrongerOutlinesReadsAsOneAndAHalfAndStaysLegacy() throws {
        let data = Data(#"{"readability":{"strongerOutlines":true}}"#.utf8)
        let preferences = try JSONDecoder().decode(ThemePreferences.self, from: data)
        #expect(preferences.resolvedOutlines == ThemeOutlines(width: 1.5))
        #expect(preferences.outlines == nil)
        let json = try preferencesJSON(preferences)
        #expect(json["outlines"] == nil)
        #expect((json["readability"] as? [String: Any])?["strongerOutlines"] as? Bool == true)

        var thin = preferences
        thin.resolvedOutlines.width = 1
        #expect(!thin.readability.strongerOutlines && thin.outlines == nil)
    }

    @Test func outlinesAndHoverRoundTripAndKeepTheLegacyFlag() throws {
        var preferences = ThemePreferences()
        preferences.resolvedOutlines = ThemeOutlines(width: 2, color: .accent, opacity: 0.456)
        preferences.resolvedActivityHover = ThemeActivityHover(color: .custom("#3A7BD5"), opacity: 0.1234)
        #expect(preferences.readability.strongerOutlines)
        #expect(preferences.resolvedOutlines.opacity == 0.46)
        #expect(preferences.resolvedActivityHover.opacity == 0.12)
        #expect(preferences.usesFormat9Keys)

        let json = try preferencesJSON(preferences)
        let outlines = try #require(json["outlines"] as? [String: Any])
        #expect(outlines["width"] as? Double == 2 && outlines["color"] as? String == "accent")
        #expect(outlines["opacity"] as? Double == 0.46)
        let hover = try #require(json["activityHover"] as? [String: Any])
        #expect(hover["color"] as? String == "#3A7BD5" && hover["opacity"] as? Double == 0.12)

        let document = ThemeDocument(name: "Lines", preferences: preferences)
        #expect(try roundTrip(document).preferences == preferences)
        let first = try ThemeDocumentCodec.encode(document)
        #expect(try ThemeDocumentCodec.encode(roundTrip(document)) == first, "re-encoding is byte-stable")
    }

    @Test func outlineValuesAreClampedToTheirSteps() throws {
        let data = Data(#"{"outlines":{"width":7.2,"color":"tone","opacity":-0.3}}"#.utf8)
        let preferences = try JSONDecoder().decode(ThemePreferences.self, from: data)
        #expect(preferences.resolvedOutlines.width == 3)
        #expect(preferences.resolvedOutlines.opacity == 0)
        #expect(ThemeOutlines(width: 1.3).width == 1.5)
    }

    @Test func malformedOutlineColorIsRejected() {
        let data = Data(#"{"outlines":{"color":"purple"}}"#.utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(ThemePreferences.self, from: data) }
    }

    @Test func accentEncodesAsATaggedObject() throws {
        let swatch = String(decoding: try JSONEncoder().encode(ThemeAccentChoice.swatch(.violet)), as: UTF8.self)
        let custom = String(decoding: try JSONEncoder().encode(ThemeAccentChoice.custom("#123456")), as: UTF8.self)
        #expect(swatch == #"{"swatch":"violet"}"#)
        #expect(custom == ##"{"custom":"#123456"}"##)
    }

    @Test func malformedCustomAccentIsRejected() {
        let data = Data(#"{"custom":"not a color"}"#.utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(ThemeAccentChoice.self, from: data) }
    }

    @Test func readabilityDecodesLeniently() throws {
        let readability = try JSONDecoder().decode(ThemeReadability.self, from: Data(#"{"readingSize":"large"}"#.utf8))
        #expect(readability.readingSize == .large)
        #expect(readability.uiFont == ThemeReadability.systemFont)
        #expect(readability.lineSpacing == .default)
        #expect(!readability.largerControls)
    }

    @Test func preferencesWithoutTransparencyAreFrosted() throws {
        let preferences = try JSONDecoder().decode(ThemePreferences.self, from: Data(#"{"tone":"cool"}"#.utf8))
        #expect(preferences.transparency == .frosted)
    }

    @Test func preferencesWithoutScrollBarsShowThemWhenScrolling() throws {
        let preferences = try JSONDecoder().decode(ThemePreferences.self, from: Data(#"{"tone":"cool"}"#.utf8))
        #expect(preferences.scrollBars == .whenScrolling)
    }

    @Test func scrollBarsIsAKnownPreferenceKey() {
        var document = ThemePresets.osaurus
        document.preferences.scrollBars = .minimal
        let text = ThemeDocumentCodec.encodeString(document)
        #expect(text.contains("\"scrollBars\""))
        let validation = ThemeTokenPolicy.validateJSON(text, base: ThemeCompiler.library)
        #expect(validation.findings.filter { $0.severity == .error }.isEmpty)
        #expect(validation.document?.preferences.scrollBars == .minimal)
    }

    @Test func preferencesWithoutChatMinimapShowIt() throws {
        let preferences = try JSONDecoder().decode(ThemePreferences.self, from: Data(#"{"tone":"cool"}"#.utf8))
        #expect(preferences.chatMinimap)
    }

    @Test func chatMinimapIsAKnownPreferenceKey() {
        var document = ThemePresets.osaurus
        document.preferences.chatMinimap = false
        let text = ThemeDocumentCodec.encodeString(document)
        #expect(text.contains("\"chatMinimap\""))
        let validation = ThemeTokenPolicy.validateJSON(text, base: ThemeCompiler.library)
        #expect(validation.findings.filter { $0.severity == .error }.isEmpty)
        #expect(validation.document?.preferences.chatMinimap == false)
    }

    @Test func newerSchemaVersionFailsToDecode() throws {
        var object = try JSONSerialization.jsonObject(with: ThemeDocumentCodec.encode(ThemePresets.osaurus)) as! [String: Any]
        object["schemaVersion"] = ThemeDocument.currentSchemaVersion + 1
        let data = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: (any Error).self) { try ThemeDocumentCodec.decoder().decode(ThemeDocument.self, from: data) }
    }

    @Test func lockedAppearanceFollowsTheDocument() {
        #expect(ThemePresets.osaurus.lockedAppearance == nil)
        #expect(ThemePresets.paper.lockedAppearance == .light)
        #expect(ThemePresets.terminal.lockedAppearance == .dark)
    }

    @Test func presetIdsAreStableAndDistinct() {
        #expect(Set(ThemePresets.all.map(\.id)).count == ThemePresets.all.count)
        #expect(ThemePresets.preset(id: ThemePresets.osaurusID) == ThemePresets.osaurus)
        #expect(ThemePresets.all.allSatisfy { ThemePresets.isPreset($0.id) })
        #expect(!ThemePresets.isPreset(UUID()))
    }
}
