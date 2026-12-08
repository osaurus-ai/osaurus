//
//  SymbolCatalogTests.swift
//  osaurusTests
//

import AppKit
import Foundation
import Testing

@testable import OsaurusCore

struct SymbolCatalogTests {
    private let catalog = SymbolCatalog.shared

    @Test func loadsTheBundledCatalog() {
        #expect(catalog.categories.count > 10)
        #expect(catalog.all.count > 400)
        for category in catalog.categories {
            #expect(Set(category.symbols).count == category.symbols.count, "duplicate in \(category.id)")
        }
    }

    @Test func everySymbolDrawsOnThisMac() {
        let missing = catalog.all.filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil }
        #expect(missing.isEmpty, "not drawable: \(missing)")
    }

    /// Osaurus supports macOS 15, so no symbol may be newer.
    @Test func noSymbolIsNewerThanMacOS15() throws {
        let path = "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/name_availability.plist"
        guard let plist = NSDictionary(contentsOfFile: path),
            let symbols = plist["symbols"] as? [String: String],
            let releases = plist["year_to_release"] as? [String: [String: String]]
        else { return }
        let newer = catalog.all.filter { name in
            guard let year = symbols[name], let macOS = releases[year]?["macOS"] else { return false }
            return macOS.compare("15.0", options: .numeric) == .orderedDescending
        }
        #expect(newer.isEmpty, "needs a newer macOS: \(newer)")
    }

    @Test func coversEveryWidgetIcon() {
        let missing = WidgetCatalog.iconsInOrder.filter { !catalog.contains($0) }
        #expect(missing.isEmpty, "missing widget icons: \(missing)")
    }

    @Test func searchesByKeyword() {
        #expect(catalog.search("gym").prefix(5).contains("dumbbell"))
        #expect(catalog.search("meal").prefix(5).contains("fork.knife"))
        #expect(catalog.search("").count == catalog.all.count)
        #expect(catalog.search("zzqx").isEmpty)
    }

    @Test func ranksNameWordsBeforePartialMatches() throws {
        let first = try #require(catalog.search("book").first)
        #expect(SymbolCatalog.words(first).contains("book"))
    }

    @Test func findsTheNearestSymbol() {
        #expect(catalog.nearest(to: "dumbbell") == "dumbbell")
        #expect(catalog.nearest(to: "barbell") == "dumbbell")
        #expect(catalog.nearest(to: "zzqx.qqq") == nil)
        #expect(catalog.nearest(to: "") == nil)
    }
}
