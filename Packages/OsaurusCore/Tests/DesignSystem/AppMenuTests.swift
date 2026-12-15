//
//  AppMenuTests.swift
//  osaurus
//
//  The menu bar: every item Osaurus adds carries an SF Symbol that exists,
//  the Help menu's web links point where they should, Report a Bug…
//  starts the Help form on the right kind, and the Developer menu's
//  conditions match docs/DEVELOPER_MENU.md.
//

import AppKit
import Foundation
import Testing

@testable import OsaurusCore

@Suite("App menu")
struct AppMenuTests {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let appFile = repoRoot.appendingPathComponent("App/osaurus/osaurusApp.swift")
    private static let symbolFile = repoRoot.appendingPathComponent(
        "Packages/OsaurusCore/Views/Common/AppMenuSymbol.swift")
    private static let developerDoc = repoRoot.appendingPathComponent("docs/DEVELOPER_MENU.md")

    private static func trimmedLines(_ url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    @Test func everySymbolExists() {
        let missing = AppMenuSymbol.all.filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil }
        #expect(missing.isEmpty, "Unknown SF Symbols: \(missing)")
    }

    /// Each `label:` in the menu bar source opens with `MenuLabel(`, apart
    /// from theme rows, which show a checkmark instead.
    @Test func everyMenuItemHasAnIcon() throws {
        let lines = try Self.trimmedLines(Self.appFile)
        var bare: [String] = []
        for (index, line) in lines.enumerated() where line.hasSuffix("label: {") {
            let next = lines[(index + 1)...].first { !$0.isEmpty } ?? ""
            if !next.hasPrefix("MenuLabel(") { bare.append("line \(index + 2): \(next)") }
        }
        #expect(bare.isEmpty, "Menu items without an icon: \(bare)")
        #expect(!lines.contains { $0.hasPrefix("Button(\"") || $0.hasPrefix("Button(L") })
        #expect(
            try Self.trimmedLines(Self.symbolFile).contains(".labelStyle(.titleAndIcon)"),
            "macOS 27 hides menu symbols without it"
        )
    }

    @Test func helpLinksAreHTTPSOnOsaurusHosts() {
        let hosts: Set<String> = ["osaurus.ai", "docs.osaurus.ai", "community.osaurus.ai"]
        for url in OsaurusWebLinks.helpMenuLinks {
            #expect(url.scheme == "https", "\(url)")
            #expect(hosts.contains(url.host() ?? ""), "\(url)")
        }
        #expect(OsaurusWebLinks.modelHelper.absoluteString == "https://osaurus.ai/which-model")
        #expect(OsaurusWebLinks.iOS.absoluteString == "https://osaurus.ai/ios")
        #expect(OsaurusWebLinks.featureRequests.absoluteString == "https://community.osaurus.ai/c/feature-requests/8")
        #expect(OsaurusWebLinks.supportForum.absoluteString == "https://community.osaurus.ai/c/support/7")
    }

    @MainActor
    @Test func reportABugStartsTheFormOnBug() throws {
        let defaults = try #require(UserDefaults(suiteName: "AppMenuTests-\(UUID().uuidString)"))
        let support = SupportService(defaults: defaults, isRouterEnabled: { false }, hasIdentity: { false })
        support.draft.description = "It froze"
        support.draft.select(category: .model)

        support.preselect(.bug)

        #expect(support.draft.category == .bug)
        #expect(support.draft.description == "It froze")
        #expect(support.pendingCategory == .bug)
    }

    @Test func everyDeveloperConditionIsDocumented() throws {
        let doc = try String(contentsOf: Self.developerDoc, encoding: .utf8)
        for condition in DeveloperCondition.allCases {
            #expect(doc.contains("`.\(condition)`"), "docs/DEVELOPER_MENU.md is missing .\(condition)")
        }
    }

    @Test func developmentBuildConditionMatchesTheTestBuild() {
        #if DEBUG
            #expect(DeveloperCondition.developmentBuild.isMet)
        #else
            #expect(!DeveloperCondition.developmentBuild.isMet)
        #endif
    }
}
