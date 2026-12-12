//
//  SyncMacFoldersTests.swift
//  OsaurusCoreTests
//
//  The Desktop's folders listed to the iPhone a page at a time (`mac_paths_paged`), a refused read told apart
//  from a missing one, and Full Disk Access told without a prompt.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct SyncMacFoldersTests {

    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-folders-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func entries(_ count: Int, nameLength: Int = 40) -> [SyncMacFolders.Entry] {
        (0..<count).map { index in
            let name = String(format: "%05d-", index) + String(repeating: "x", count: nameLength)
            return SyncMacFolders.Entry(name: name, path: "/Users/someone/Downloads/\(name)", folder: false)
        }
    }

    @Test("a page fits the result's cap, and the pages together list every entry once")
    func pagesFitAndCoverAll() throws {
        let all = entries(2_000)
        var seen: [SyncMacFolders.Entry] = []
        var start = 0
        while start < all.count {
            let page = SyncMacFolders.page(all, from: start)
            #expect(!page.isEmpty)
            let bytes = try JSONEncoder.osaurusCanonical().encode(page).count
            #expect(bytes <= SyncMacFolders.pageBytes)
            seen += page
            start += page.count
        }
        #expect(seen == all)
    }

    @Test("a deep folder's page and its long path and parent together still fit the cap")
    func deepFolderFits() throws {
        let deep = "/Users/someone/" + (0..<100).map { "folder-\($0)" }.joined(separator: "/")
        let all = entries(2_000).map {
            SyncMacFolders.Entry(name: $0.name, path: deep + "/" + $0.name, folder: false)
        }
        var listing = SyncMacFolders.Listing(
            path: deep, name: "folder-99", parent: (deep as NSString).deletingLastPathComponent, entries: [],
            truncated: true, total: all.count, nextOffset: all.count)
        let room = SyncMacFolders.room(around: listing)
        #expect(room < SyncMacFolders.pageBytes)
        listing.entries = SyncMacFolders.page(all, from: 0, limit: room)
        #expect(!listing.entries.isEmpty)
        let bytes = try JSONEncoder.osaurusCanonical().encode(listing).count
        #expect(bytes <= SyncDeviceFeedContract.resultDataLimit)
    }

    @Test("an entry larger than a page still goes, alone")
    func oversizedEntryAlone() {
        let all = entries(3, nameLength: SyncMacFolders.pageBytes)
        #expect(SyncMacFolders.page(all, from: 0).count == 1)
    }

    @Test("a folder reads folders first, by name, without hidden items or ~/Library")
    func readsSorted() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = FileManager.default
        try manager.createDirectory(at: home.appendingPathComponent("Library"), withIntermediateDirectories: true)
        try manager.createDirectory(at: home.appendingPathComponent("b-folder"), withIntermediateDirectories: true)
        try Data().write(to: home.appendingPathComponent("a-file.txt"))
        try Data().write(to: home.appendingPathComponent("file10.txt"))
        try Data().write(to: home.appendingPathComponent("file2.txt"))
        try Data().write(to: home.appendingPathComponent(".hidden"))
        guard case .listed(let listed) = SyncMacFolders.readFolder(home, home: home) else {
            Issue.record("not listed")
            return
        }
        #expect(listed.map(\.name) == ["b-folder", "a-file.txt", "file2.txt", "file10.txt"])
        #expect(listed.first?.folder == true)
        #expect(listed.first?.path == home.appendingPathComponent("b-folder").path)
    }

    @Test("a link is kept only when it leads inside the home folder")
    func linksStayInside() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = FileManager.default
        let inside = home.appendingPathComponent("inside")
        try manager.createDirectory(at: inside, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: home.appendingPathComponent("to-inside"), withDestinationURL: inside)
        try manager.createSymbolicLink(
            at: home.appendingPathComponent("to-etc"), withDestinationURL: URL(fileURLWithPath: "/etc"))
        guard case .listed(let listed) = SyncMacFolders.readFolder(home, home: home) else {
            Issue.record("not listed")
            return
        }
        #expect(listed.contains { $0.name == "to-inside" && $0.folder })
        #expect(!listed.contains { $0.name == "to-etc" })
    }

    @Test("a folder the Mac may not read is refused, not missing")
    func refusedIsNotMissing() throws {
        let home = try makeHome()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: home.appendingPathComponent("locked").path)
            try? FileManager.default.removeItem(at: home)
        }
        let locked = home.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        #expect(SyncMacFolders.readFolder(locked, home: home) == .refused)
        #expect(SyncMacFolders.readFolder(home.appendingPathComponent("gone"), home: home) == .missing)
    }

    @Test("the place macOS asks about is the home folder's top-level one")
    func placeOfFolder() {
        let home = URL(fileURLWithPath: "/Users/someone")
        #expect(SyncMacFolders.place(of: home.appendingPathComponent("Downloads/Invoices/2026"), home: home)
            == "Downloads")
        #expect(SyncMacFolders.place(of: home.appendingPathComponent("Desktop"), home: home) == "Desktop")
    }

    @Test("Full Disk Access is told by the system's permissions database opening")
    func fullDiskAccessBySystemDatabase() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(!SyncMacFolders.hasFullDiskAccess(home: home, root: home))
        let tcc = home.appendingPathComponent("Library/Application Support/com.apple.TCC")
        try FileManager.default.createDirectory(at: tcc, withIntermediateDirectories: true)
        try Data().write(to: tcc.appendingPathComponent("TCC.db"))
        #expect(SyncMacFolders.hasFullDiskAccess(home: home, root: home))
    }

    @Test("Full Disk Access is told by Safari's folder opening, with no permissions database at all")
    func fullDiskAccessBySafariFolder() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("Library/Safari"), withIntermediateDirectories: true)
        #expect(SyncMacFolders.hasFullDiskAccess(home: home, root: home))
    }

    @Test("the wait for a prompt is told on the Mac once in a while, not on every ask")
    func announcesOnceAWhile() {
        let now = Date()
        let place = "Downloads-\(UUID().uuidString)"
        #expect(SyncMacFolders.shouldAnnounce(place, now: now))
        #expect(!SyncMacFolders.shouldAnnounce(place, now: now.addingTimeInterval(10)))
        #expect(SyncMacFolders.shouldAnnounce(place, now: now.addingTimeInterval(180)))
    }

    @Test("the Mac says it pages its folders and takes files with a test")
    func flags() {
        #expect(SyncDeviceFeedContract.features.contains("mac_paths_paged"))
        #expect(SyncDeviceFeedContract.features.contains("workflow_test_file_inputs"))
    }
}
