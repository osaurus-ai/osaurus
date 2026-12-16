//
//  SyncMacFoldersTests.swift
//  OsaurusCoreTests
//
//  The Desktop's folders listed to the iPhone a page at a time (`mac_paths_paged`): only Desktop, Documents and
//  Downloads, at most `maxEntries` of a folder, a refused read told apart from a missing one, Full Disk Access
//  told without a prompt, and a Member device raising macOS's prompt only once the Mac allows it.
//

import Foundation
import Testing

@testable import OsaurusCore

/// The suites that set the folder lister's, the device roles' and the Mac confirmation's test hooks: one at a time.
@Suite(.serialized)
enum SyncMacHookTests {}

extension SyncMacHookTests {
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
            (0 ..< count).map { index in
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
            let deep = "/Users/someone/" + (0 ..< 100).map { "folder-\($0)" }.joined(separator: "/")
            let all = entries(2_000).map {
                SyncMacFolders.Entry(name: $0.name, path: deep + "/" + $0.name, folder: false)
            }
            var listing = SyncMacFolders.Listing(
                path: deep,
                name: "folder-99",
                parent: (deep as NSString).deletingLastPathComponent,
                entries: [],
                truncated: true,
                total: all.count,
                nextOffset: all.count
            )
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
            guard case .listed(let listed, let capped) = SyncMacFolders.readFolder(home, home: home) else {
                Issue.record("not listed")
                return
            }
            #expect(listed.map(\.name) == ["b-folder", "a-file.txt", "file2.txt", "file10.txt"])
            #expect(listed.first?.folder == true)
            #expect(listed.first?.path == home.appendingPathComponent("b-folder").path)
            #expect(!capped)
        }

        @Test("a link is kept only when it leads inside Desktop, Documents or Downloads")
        func linksStayInside() throws {
            let home = try makeHome()
            defer { try? FileManager.default.removeItem(at: home) }
            let manager = FileManager.default
            let downloads = home.appendingPathComponent("Downloads")
            let inside = home.appendingPathComponent("Documents/inside")
            let elsewhere = home.appendingPathComponent("Projects")
            for folder in [downloads, inside, elsewhere] {
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try manager.createSymbolicLink(
                at: downloads.appendingPathComponent("to-inside"),
                withDestinationURL: inside
            )
            try manager.createSymbolicLink(
                at: downloads.appendingPathComponent("to-projects"),
                withDestinationURL: elsewhere
            )
            try manager.createSymbolicLink(at: downloads.appendingPathComponent("to-home"), withDestinationURL: home)
            try manager.createSymbolicLink(
                at: downloads.appendingPathComponent("to-etc"),
                withDestinationURL: URL(fileURLWithPath: "/etc")
            )
            guard case .listed(let listed, _) = SyncMacFolders.readFolder(downloads, home: home) else {
                Issue.record("not listed")
                return
            }
            #expect(listed.map(\.name) == ["to-inside"])
            #expect(listed.first?.folder == true)
        }

        @Test("only Desktop, Documents and Downloads and what's in them may be listed or taken")
        func scope() throws {
            let home = try makeHome()
            defer { try? FileManager.default.removeItem(at: home) }
            for place in ["Desktop", "Documents", "Downloads"] {
                #expect(SyncMacFolders.allowed(home.appendingPathComponent(place).path, home: home) != nil)
                #expect(SyncMacFolders.allowed(home.appendingPathComponent("\(place)/a/b.txt").path, home: home) != nil)
                #expect(SyncMacFolders.allowed(home.appendingPathComponent("\(place)/.git").path, home: home) == nil)
            }
            for path in [
                home.path, home.appendingPathComponent("Projects").path, home.appendingPathComponent("Library").path,
                home.appendingPathComponent("Downloads/../Library").path, "/etc", "/Users",
            ] {
                #expect(SyncMacFolders.allowed(path, home: home) == nil, "\(path)")
            }
        }

        @Test("a folder holding more than the cap is listed only that far, and says so")
        func entryCap() throws {
            let home = try makeHome()
            defer { try? FileManager.default.removeItem(at: home) }
            let folder = home.appendingPathComponent("Downloads")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for index in 0 ..< 5 { try Data().write(to: folder.appendingPathComponent("file\(index).txt")) }
            guard case .listed(let some, let capped) = SyncMacFolders.readFolder(folder, home: home, limit: 3) else {
                Issue.record("not listed")
                return
            }
            #expect(some.count == 3)
            #expect(capped)
            guard case .listed(let all, let whole) = SyncMacFolders.readFolder(folder, home: home, limit: 5) else {
                Issue.record("not listed")
                return
            }
            #expect(all.count == 5)
            #expect(!whole)
        }

        @Test("the paths kept listed to one device are bounded")
        func listedPerDeviceIsBounded() throws {
            SyncMacFolders._resetForTesting()
            defer { SyncMacFolders._resetForTesting() }
            let home = try makeHome()
            defer { try? FileManager.default.removeItem(at: home) }
            SyncMacFolders.homeForTesting = home
            let now = Date()
            let over = SyncMacFolders.maxListedPerDevice + 5
            let paths = (0 ..< over).map { home.appendingPathComponent("Downloads/f\($0)").path }
            SyncMacFolders.remember(Array(paths.prefix(5)), device: "aa11", now: now)
            SyncMacFolders.remember(Array(paths.dropFirst(5)), device: "aa11", now: now.addingTimeInterval(1))
            #expect(SyncMacFolders._listedCount(device: "aa11") == SyncMacFolders.maxListedPerDevice)
            // The soonest to lapse went first.
            #expect(!SyncMacFolders.wasListed(paths[0], device: "aa11", now: now))
            #expect(SyncMacFolders.wasListed(paths[over - 1], device: "aa11", now: now))
        }

        /// A home with Desktop, Documents and Downloads, as this run's, with no Full Disk Access.
        private func protectedHome() throws -> URL {
            let home = try makeHome()
            for place in ["Desktop", "Documents", "Downloads"] {
                let folder = home.appendingPathComponent(place)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data().write(to: folder.appendingPathComponent("in-\(place).txt"))
            }
            SyncMacFolders.homeForTesting = home
            SyncMacFolders.fullDiskAccessForTesting = false
            return home
        }

        @Test("a device that may not raise macOS's prompt waits for the Mac to allow it; one that may reads at once")
        func memberNeedsTheMac() async throws {
            SyncMacFolders._resetForTesting()
            defer { SyncMacFolders._resetForTesting() }
            let home = try protectedHome()
            defer { try? FileManager.default.removeItem(at: home) }
            let downloads = home.appendingPathComponent("Downloads").path

            let places = SyncMacFolders.places(device: "member")
            #expect(places.entries.map(\.name) == ["Desktop", "Documents", "Downloads"])
            #expect(places.entries.allSatisfy { $0.access == "ask" })

            let asked = await SyncMacFolders.list(path: downloads, device: "member", mayPrompt: false)
            #expect(asked == .failure(.needsConfirmation(place: "Downloads")))
            SyncMacFolders.allowPrompt("Downloads")
            guard
                case .success(let listing) = await SyncMacFolders.list(
                    path: downloads,
                    device: "member",
                    mayPrompt: false
                )
            else {
                Issue.record("not listed once allowed")
                return
            }
            #expect(listing.entries.map(\.name) == ["in-Downloads.txt"])

            let documents = home.appendingPathComponent("Documents").path
            guard case .success = await SyncMacFolders.list(path: documents, device: "admin", mayPrompt: true) else {
                Issue.record("an Admin's read waited")
                return
            }
            // Once a place has opened, it no longer asks, so a Member reads it too.
            guard case .success = await SyncMacFolders.list(path: documents, device: "member", mayPrompt: false) else {
                Issue.record("a place already open asked again")
                return
            }
            #expect(SyncMacFolders.places().entries.first { $0.name == "Documents" }?.access == nil)
        }

        @Test("with Full Disk Access nothing asks, so a Member reads at once")
        func fullDiskAccessNeverAsks() async throws {
            SyncMacFolders._resetForTesting()
            defer { SyncMacFolders._resetForTesting() }
            let home = try protectedHome()
            defer { try? FileManager.default.removeItem(at: home) }
            SyncMacFolders.fullDiskAccessForTesting = true
            let desktop = home.appendingPathComponent("Desktop").path
            guard case .success = await SyncMacFolders.list(path: desktop, device: "member", mayPrompt: false) else {
                Issue.record("asked with Full Disk Access")
                return
            }
        }

        @Test("a folder the Mac may not read is refused, not missing")
        func refusedIsNotMissing() throws {
            let home = try makeHome()
            defer {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o755],
                    ofItemAtPath: home.appendingPathComponent("locked").path
                )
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
            #expect(
                SyncMacFolders.place(of: home.appendingPathComponent("Downloads/Invoices/2026"), home: home)
                    == "Downloads"
            )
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
                at: home.appendingPathComponent("Library/Safari"),
                withIntermediateDirectories: true
            )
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

        // MARK: Answers

        @Test("a form takes a path back only when this Mac listed it, and not long after")
        @MainActor
        func listedPathsOnly() throws {
            SyncMacFolders._resetForTesting()
            defer { SyncMacFolders._resetForTesting() }
            let home = try protectedHome()
            defer { try? FileManager.default.removeItem(at: home) }
            let downloads = home.appendingPathComponent("Downloads").path
            let fields = [DialogField(key: "dir", label: "Folder", type: .folder)]
            let typed = WorkflowDialogAttention.phoneValues(["dir": .string(downloads)], fields: fields, prefill: [:])
            #expect(typed["dir"] == nil)

            #expect(SyncMacFolders.places().entries.map(\.path).contains(downloads))
            let picked = WorkflowDialogAttention.phoneValues(["dir": .string(downloads)], fields: fields, prefill: [:])
            #expect(picked["dir"] == .string(downloads))
            #expect(!SyncMacFolders.wasListed(home.path))
            #expect(!SyncMacFolders.wasListed(downloads, now: Date().addingTimeInterval(SyncMacFolders.listedFor + 60)))
        }

        @Test("a path listed to one phone is an answer only that phone can give")
        @MainActor
        func listedPerDevice() throws {
            SyncMacFolders._resetForTesting()
            defer { SyncMacFolders._resetForTesting() }
            let home = try protectedHome()
            defer { try? FileManager.default.removeItem(at: home) }
            let desktop = home.appendingPathComponent("Desktop").path
            _ = SyncMacFolders.places(device: "phone-a")
            #expect(SyncMacFolders.wasListed(desktop, device: "phone-a"))
            #expect(!SyncMacFolders.wasListed(desktop, device: "phone-b"))
            #expect(!SyncMacFolders.wasListed(desktop))

            let fields = [DialogField(key: "dir", label: "Folder", type: .folder)]
            let fromB = WorkflowDialogAttention.phoneValues(
                ["dir": .string(desktop)],
                fields: fields,
                prefill: [:],
                device: "phone-b"
            )
            #expect(fromB["dir"] == nil)
            let fromA = WorkflowDialogAttention.phoneValues(
                ["dir": .string(desktop)],
                fields: fields,
                prefill: [:],
                device: "phone-a"
            )
            #expect(fromA["dir"] == .string(desktop))
        }

        @Test("asking for a folder outside Desktop, Documents and Downloads is refused")
        func listOutsideThePlaces() async throws {
            SyncMacFolders._resetForTesting()
            defer { SyncMacFolders._resetForTesting() }
            let home = try protectedHome()
            defer { try? FileManager.default.removeItem(at: home) }
            try FileManager.default.createDirectory(
                at: home.appendingPathComponent("Projects"),
                withIntermediateDirectories: true
            )
            for path in [
                "/etc", home.path, home.appendingPathComponent("Projects").path,
                home.appendingPathComponent("Library").path,
            ] {
                #expect(await SyncMacFolders.list(path: path) == .failure(.notAllowed), "\(path)")
            }
        }

        // MARK: Over the manage feed

        @MainActor
        private final class Asked {
            var requests: [SyncMacConfirmation.Request] = []
        }

        @Test(
            "a Member's first ask for a protected place asks the Mac, and Don't Allow is answered refused, not asked again"
        )
        @MainActor
        func memberAskOverTheFeed() async throws {
            SyncMacFolders._resetForTesting()
            let asked = Asked()
            SyncRequester.resolve = { _ in .member }
            SyncMacConfirmation.present = { asked.requests.append($0) }
            defer {
                SyncMacFolders._resetForTesting()
                SyncRequester.resolve = { SyncRequester.live($0) }
                SyncMacConfirmation._resetForTesting()
            }
            let home = try protectedHome()
            defer { try? FileManager.default.removeItem(at: home) }
            let device = "member-\(UUID().uuidString)"
            var request = SyncDeviceFeedContract.ManageRequest(id: "r1", op: .listMacFolder, requestedMs: 1)
            request.path = home.appendingPathComponent("Downloads").path

            #expect(await SyncManageFeed.perform(request, device: device).error == "waiting_for_permission")
            #expect(await SyncManageFeed.perform(request, device: device).error == "waiting_for_permission")
            #expect(asked.requests.count == 1)
            let first = try #require(asked.requests.first)
            #expect(first.title.contains("Downloads"))

            first.onDecline()
            #expect(await SyncManageFeed.perform(request, device: device).error == "not_permitted")
            #expect(asked.requests.count == 1)

            let other = "member-\(UUID().uuidString)"
            #expect(await SyncManageFeed.perform(request, device: other).error == "waiting_for_permission")
            try #require(asked.requests.last).onAllow()
            #expect(await SyncManageFeed.perform(request, device: other).ok)
        }

        @Test("an Admin's ask reads at once, raising macOS's prompt itself")
        @MainActor
        func adminAskOverTheFeed() async throws {
            SyncMacFolders._resetForTesting()
            let asked = Asked()
            SyncRequester.resolve = { _ in .admin }
            SyncMacConfirmation.present = { asked.requests.append($0) }
            defer {
                SyncMacFolders._resetForTesting()
                SyncRequester.resolve = { SyncRequester.live($0) }
                SyncMacConfirmation._resetForTesting()
            }
            let home = try protectedHome()
            defer { try? FileManager.default.removeItem(at: home) }
            var request = SyncDeviceFeedContract.ManageRequest(id: "r1", op: .listMacFolder, requestedMs: 1)
            request.path = home.appendingPathComponent("Documents").path
            #expect(await SyncManageFeed.perform(request, device: "admin").ok)
            #expect(asked.requests.isEmpty)
        }

        @Test("the Mac says it pages its folders and takes files with a test")
        func flags() {
            #expect(SyncDeviceFeedContract.features.contains("mac_paths_paged"))
            #expect(SyncDeviceFeedContract.features.contains("workflow_test_file_inputs"))
        }
    }
}
