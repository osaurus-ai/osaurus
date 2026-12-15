//
//  LocalizationCacheTests.swift
//  osaurus / Utils Tests
//
//  `LCached` replaces `L` for static labels rendered from SwiftUI body
//  getters (e.g. ConfigurationView.generalSection, production hang
//  APPLE-MACOS-3BN). It must resolve to exactly what `L` returns, and be
//  stable across repeated calls.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("LCached localization memo")
struct LocalizationCacheTests {

    private static let settingsLabels = [
        "General",
        "App behavior, models on this Mac, and notifications",
        "Global Hotkey",
        "Start at Login",
        "Hide Dock Icon",
        "Update Channel",
        "Use models already on this Mac",
        "Show Notifications",
    ]

    @Test("LCached matches L for settings labels", arguments: settingsLabels)
    func matchesUncachedLookup(key: String) {
        #expect(LCached(key) == L(String.LocalizationValue(key)))
    }

    @Test("LCached is stable across repeated calls", arguments: settingsLabels)
    func stableAcrossCalls(key: String) {
        let first = LCached(key)
        for _ in 0..<10 {
            #expect(LCached(key) == first)
        }
    }

    /// Composer placeholder strings rendered from
    /// `FloatingInputCard.placeholderText` (production hang APPLE-MACOS-1E7).
    private static let composerPlaceholders = [
        "Describe the image...",
        "Describe the video...",
        "Attach one image, then describe the video...",
        "Describe how the image should move...",
        "Message or attach files...",
        "Message %@...",
    ]

    @Test("LCached matches L for composer placeholders", arguments: composerPlaceholders)
    func matchesUncachedLookupForPlaceholders(key: String) {
        #expect(LCached(key) == L(String.LocalizationValue(key)))
    }

    /// Fit verdicts from `ModelCompatibility.displayName`, rendered for every
    /// row of the local models catalog (production hang APPLE-MACOS-2SZ).
    private static let compatibilityLabels = [
        "Runs well",
        "Memory may be tight",
        "Not recommended",
        "Not enough information",
    ]

    @Test("LCached matches L for compatibility labels", arguments: compatibilityLabels)
    func matchesUncachedLookupForCompatibility(key: String) {
        #expect(LCached(key) == L(String.LocalizationValue(key)))
    }

    @Test("Compatibility verdicts resolve through the memo")
    func compatibilityDisplayNamesMatchUncached() {
        let expected: [(ModelCompatibility, String)] = [
            (.compatible, "Runs well"),
            (.tight, "Memory may be tight"),
            (.tooLarge, "Not recommended"),
            (.unknown, "Not enough information"),
        ]
        for (compatibility, key) in expected {
            #expect(compatibility.displayName == L(String.LocalizationValue(key)))
        }
    }

    /// Static labels rendered from `FileChangesPanel` body getters
    /// (`viewPicker`, `titleRow`, change summary; production hang APPLE-MACOS-44G).
    private static let fileChangesLabels = [
        "Timeline",
        "Files",
        "Revert All",
        "1 file changed",
        "1 change",
    ]

    @Test("LCached matches L for file changes labels", arguments: fileChangesLabels)
    func matchesUncachedLookupForFileChanges(key: String) {
        #expect(LCached(key) == L(String.LocalizationValue(key)))
    }

    /// Hover / VoiceOver details from `FloatingInputCard.modelSelectorDetails`
    /// and `harnessChipHelp`, evaluated on every model chip render
    /// (production hang APPLE-MACOS-2Z9).
    private static let modelChipLabels = [
        "thinking.mode.label",
        "Default",
        "Thinking on",
        "Thinking off",
        "Vision",
        "Audio Input",
        "This agent's runtime was deleted. Pick another runtime or a model.",
        "This agent runs on %@, which uses its own tools. Click to switch runtimes or models.",
    ]

    @Test("LCached matches L for model chip labels", arguments: modelChipLabels)
    func matchesUncachedLookupForModelChip(key: String) {
        #expect(LCached(key) == L(String.LocalizationValue(key)))
    }

    /// Interpolated label from `AgentSidebarRow.agentContextMenu`, built for
    /// every sidebar row (production hang APPLE-MACOS-47B).
    ///
    /// `String(localized:)` may wrap interpolated arguments in Unicode
    /// directional isolates (U+2066–U+2069, see
    /// `__CFShouldUseIsolatesForAppendingValue`) while `String(format:)` does
    /// not, so compare the visible text only.
    @Test("LCachedFormat matches interpolated L", arguments: ["Osaurus", "Research Bot"])
    func cachedFormatMatchesInterpolatedLookup(name: String) {
        let cached = LCachedFormat("All chats with %@", name)
        #expect(Self.strippingIsolates(cached) == Self.strippingIsolates(L("All chats with \(name)")))
        #expect(cached.contains(name))
        #expect(!cached.contains("%@"))
        #expect(LCachedFormat("All chats with %@", name) == cached)
    }

    private static func strippingIsolates(_ string: String) -> String {
        String(string.unicodeScalars.filter { !(0x2066...0x2069).contains($0.value) }.map(Character.init))
    }

    @Test("LCached returns empty key unchanged")
    func emptyKey() {
        #expect(LCached("") == "")
    }
}
