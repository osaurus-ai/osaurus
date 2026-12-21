//
//  ThemeTemplateTests.swift
//  OsaurusCoreTests
//
//  The theme template envelope: format 8, a stable content hash across a
//  file round trip, strict separation from the other kinds, the policy
//  check on the carried document, import routing, and installing a store
//  theme into the library.
//

import Foundation
import Testing

@testable import OsaurusCore

private enum ThemeFixture {
    static var text: String {
        get throws {
            let url = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Workflow/RegistryFixtures/theme-template-reading-room.json")
            return try String(contentsOf: url, encoding: .utf8)
        }
    }

    static func root() throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(try text.utf8)) as? [String: Any])
    }

    static func json(_ root: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: root), as: UTF8.self)
    }

    static let document = ThemeDocument(
        id: UUID(uuidString: "3B8E2A41-6C1D-4F7A-9E25-0D4B8C6A1F37")!, name: "Ink",
        createdAt: Date(timeIntervalSince1970: 1_790_000_000), updatedAt: Date(timeIntervalSince1970: 1_790_000_600),
        appearance: .dark,
        preferences: ThemePreferences(accent: .swatch(.violet), tone: .cool, contrast: .high, corners: .subtle),
        overrides: ThemeOverrides(tokens: ["color.surface.canvas": ThemeTokenOverride(dark: .string("#101418"))]))
}

struct ThemeTemplateFormatTests {
    @Test
    func aThemeTemplateNeedsFormatEight_andRoundTripsThroughItsFile() throws {
        let template = Template.theme(from: ThemeFixture.document, version: 3, summary: "Night ink").sealed()
        #expect(template.kind == .theme)
        #expect(template.formatVersion == Template.themeFormatVersion)
        #expect(Template.themeFormatVersion == 8 && Template.currentFormatVersion >= 8)
        #expect(template.id == ThemeFixture.document.id && template.version == 3)
        #expect(!template.availableToOrchestrator)

        let text = String(decoding: try TemplateFileExport.exportData(template), as: UTF8.self)
        let reread = try Template.parse(text)
        #expect(reread.kind == .theme && reread.formatVersion == 8)
        #expect(reread.themeDocument == ThemeFixture.document)
        #expect(reread.contentHash == template.contentHash)
        #expect(reread.computedContentHash() == template.contentHash)
        #expect(TemplateExportSanitizer.sanitized(reread).contentHash == template.contentHash, "nothing to strip")
    }

    @Test
    func outlinesOrActivityHoverNeedFormatNine_andOtherThemesStayAtEight() throws {
        #expect(Template.currentFormatVersion >= Template.themeOutlinesFormatVersion)
        var document = ThemeFixture.document
        document.preferences.readability.strongerOutlines = true
        #expect(Template.theme(from: document).sealed().formatVersion == 8, "the legacy switch alone stays at 8")

        for edit in [
            { (p: inout ThemePreferences) in p.resolvedOutlines.width = 2 },
            { (p: inout ThemePreferences) in p.resolvedOutlines.color = .accent },
            { (p: inout ThemePreferences) in p.resolvedActivityHover.opacity = 0.2 },
        ] {
            var edited = ThemeFixture.document
            edit(&edited.preferences)
            let template = Template.theme(from: edited).sealed()
            #expect(template.formatVersion == Template.themeOutlinesFormatVersion)
            let reread = try Template.parse(String(decoding: try TemplateFileExport.exportData(template), as: UTF8.self))
            #expect(reread.formatVersion == 9 && reread.themeDocument == edited)
        }
    }

    @Test
    func theFormatNineFixtureKeepsItsOutlinesAndHover() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Workflow/RegistryFixtures/theme-template-harbor-lines.json")
        let template = try Template.parse(try String(contentsOf: url, encoding: .utf8))
        #expect(template.formatVersion == 9)
        let preferences = try #require(template.themeDocument?.preferences)
        #expect(preferences.resolvedOutlines == ThemeOutlines(width: 2, color: .accent, opacity: 0.6))
        #expect(preferences.resolvedActivityHover == ThemeActivityHover(color: .custom("#3A7BD5"), opacity: 0.12))
        #expect(preferences.readability.strongerOutlines)
    }

    @Test
    func theSharedFixtureParsesAsATheme() throws {
        let template = try Template.parse(try ThemeFixture.text)
        #expect(template.kind == .theme)
        #expect(template.themeDocument?.name == template.name)
        #expect(template.requirements == TemplateRequirements())
        #expect(template.bundled.isEmpty)
    }

    @Test
    func renamingAThemeTemplateRenamesItsTheme() throws {
        let renamed = Template.theme(from: ThemeFixture.document).renamed(to: "  Dusk ")
        #expect(renamed.name == "Dusk" && renamed.themeDocument?.name == "Dusk")
    }

    @Test
    func aNewerFormatThanThisBuildReadsIsRefused() throws {
        var root = try ThemeFixture.root()
        root["format_version"] = Template.currentFormatVersion + 1
        #expect(throws: TemplateError.unsupportedVersion(Template.currentFormatVersion + 1)) {
            _ = try Template.parse(try ThemeFixture.json(root))
        }
    }

    @Test(arguments: ["agent", "workflow", "workflows", "actions", "bundled"])
    func aThemeTemplateCarriesNothingFromTheOtherKinds(_ key: String) throws {
        var root = try ThemeFixture.root()
        root[key] = key == "workflows" || key == "bundled" ? [Any]() : ["name": "X"]
        #expect(throws: TemplateError.self) { _ = try Template.parse(try ThemeFixture.json(root)) }
    }

    @Test
    func anotherKindCannotCarryATheme() throws {
        let theme = try ThemeFixture.root()["theme"]
        let workflow = WF.template(WF.intake()).sealed()
        var root = try #require(
            JSONSerialization.jsonObject(with: try TemplateFileExport.exportData(workflow)) as? [String: Any])
        root["theme"] = theme
        #expect(throws: TemplateError.self) { _ = try Template.parse(try ThemeFixture.json(root)) }
    }

    @Test
    func aThemeTemplateNeedsItsTheme() throws {
        var root = try ThemeFixture.root()
        root["theme"] = nil
        #expect(throws: TemplateError.self) { _ = try Template.parse(try ThemeFixture.json(root)) }
    }

    @Test
    func aThemeTheImporterWouldRefuseIsRefusedHere() throws {
        var root = try ThemeFixture.root()
        var theme = try #require(root["theme"] as? [String: Any])
        theme["overrides"] = ["tokens": ["color.not.a.token": ["light": "#FFFFFF"]]]
        root["theme"] = theme
        do {
            _ = try Template.parse(try ThemeFixture.json(root))
            Issue.record("expected invalidTheme")
        } catch TemplateError.invalidTheme(let issues) {
            #expect(!issues.isEmpty)
        }
    }

    @Test
    func themeFilesOpenOnTheThemesPage() throws {
        #expect(TemplateImportRouter.kind(of: try ThemeFixture.text) == .theme)
        let workflow = String(
            decoding: try TemplateFileExport.exportData(WF.template(WF.intake()).sealed()), as: UTF8.self)
        #expect(TemplateImportRouter.kind(of: workflow) == .workflow)
        #expect(TemplateImportRouter.kind(of: "not json") == .workflow, "the Workflows sheet says why")
    }
}

@MainActor
@Suite("Theme store install")
struct ThemeStoreInstallTests {
    private let store: ThemeLibraryStore

    init() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("theme-install-\(UUID().uuidString)", isDirectory: true)
        store = ThemeLibraryStore(directory: directory, trashesDeletedThemes: false)
    }

    @Test func aNewThemeInstallsWithItsOwnId() throws {
        let installed = try store.installFromStore(ThemeFixture.document, replacing: false)
        #expect(installed.id == ThemeFixture.document.id)
        #expect(installed.name == "Ink")
        #expect(store.themes.map(\.id) == [ThemeFixture.document.id])
    }

    @Test func anUpdateReplacesTheInstalledTheme() throws {
        try store.installFromStore(ThemeFixture.document, replacing: false)
        var newer = ThemeFixture.document
        newer.preferences.accent = .swatch(.amber)
        let installed = try store.installFromStore(newer, replacing: true)
        #expect(installed.id == ThemeFixture.document.id && installed.name == "Ink")
        #expect(store.themes.count == 1)
        #expect(store.document(id: ThemeFixture.document.id)?.preferences.accent == .swatch(.amber))
    }

    @Test func keepingBothAddsACopyWithANewIdAndName() throws {
        try store.installFromStore(ThemeFixture.document, replacing: false)
        let copy = try store.installFromStore(ThemeFixture.document, replacing: false)
        #expect(copy.id != ThemeFixture.document.id)
        #expect(copy.name != "Ink")
        #expect(store.themes.count == 2)
    }

    @Test func aPresetIdNeverOverwritesThePreset() throws {
        var imposter = ThemeFixture.document
        imposter.id = ThemePresets.nordID
        let installed = try store.installFromStore(imposter, replacing: true)
        #expect(installed.id != ThemePresets.nordID)
        #expect(store.document(id: ThemePresets.nordID) == ThemePresets.nord)
    }
}
