//
//  SyncStoreUpdateTests.swift
//  OsaurusCoreTests
//
//  The one-time update of the synced chats' format, on a store the released
//  version wrote: it goes through and the copy is kept, and when it fails the
//  chats can be read, nothing can be written, and the person can try again or
//  go back.
//

import CryptoKit
import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@MainActor
struct SyncStoreUpdateTests {
    /// The released version's store in place of this Mac's, with its keys, and the builds named.
    private func withOldStore(_ body: @MainActor @Sendable () async throws -> Void) async throws {
        try await ChatHistoryTestStorage.run {
            let fixture = try #require(
                Bundle.module.url(forResource: "store-v8", withExtension: nil, subdirectory: "SyncFixtures"))
            SyncService.shared._resetForTesting()
            SyncStoreUpdate.shared._resetForTesting()
            let directory = OsaurusPaths.sync()
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(
                at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: fixture.appendingPathComponent("data"), to: directory)
            let keys = SyncKeyStores.make(dataDirectory: directory)
            let secrets = fixture.appendingPathComponent("secrets")
            for name in try FileManager.default.contentsOfDirectory(atPath: secrets.path) {
                try keys.store(name: name, value: Data(contentsOf: secrets.appendingPathComponent(name)))
            }
            let build = SyncBuildHistory.currentBuild
            try FileManager.default.createDirectory(at: OsaurusPaths.config(), withIntermediateDirectories: true)
            SyncBuildHistory.recordOpen(build: "1.0.25.3542")
            SyncBuildHistory.currentBuild = "1.0.26.10"
            defer {
                UserDefaults.standard.removeObject(forKey: SyncService.failNextUpdateKey)
                SyncBuildHistory.currentBuild = build
                SyncService.shared._resetForTesting()
                SyncStoreUpdate.shared._resetForTesting()
            }
            try await body()
        }
    }

    /// What was posted to the main queue has arrived.
    private func settle() async { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }

    @Test
    func theUpdateKeepsACopyAndTheEarlierBuild() async throws {
        try await withOldStore {
            let core = try SyncService.shared.open()
            await settle()
            guard case .done(let keptUntil?, startOver: false) = SyncStoreUpdate.shared.state else {
                Issue.record("\(SyncStoreUpdate.shared.state)")
                return
            }
            #expect(keptUntil > Date().addingTimeInterval(13 * 86_400))
            #expect(try core.updateBackup() != nil)
            #expect(SyncBuildHistory.buildBeforeUpdate() == "1.0.25.3542")
            #expect(SyncBuildHistory.newestBuild() == "1.0.26.10")
            #expect(SyncStoreUpdate.shared.report?.result == "updated")
            #expect(!SyncStoreUpdate.shared.isWaiting)
        }
    }

    /// As when the Keychain is locked at the first open after installing. Go Back… needs the build from before it.
    @Test
    func aLockedKeychainAtTheFirstOpenKeepsTheEarlierBuild() async throws {
        try await withOldStore {
            SyncKeyStores.storeForTesting = LockedKeyStore()
            defer { SyncKeyStores.storeForTesting = nil }
            #expect(throws: (any Error).self) { try SyncService.shared.open() }
            #expect(SyncBuildHistory.newestBuild() == "1.0.25.3542")

            SyncKeyStores.storeForTesting = nil
            let core = try SyncService.shared.open()
            await settle()
            #expect(try core.updateBackup() != nil)
            #expect(SyncBuildHistory.buildBeforeUpdate() == "1.0.25.3542")
            #expect(SyncBuildHistory.newestBuild() == "1.0.26.10")
        }
    }

    @Test
    func aFailedUpdateLeavesTheChatsToReadAndCanBeTriedAgain() async throws {
        try await withOldStore {
            UserDefaults.standard.set(true, forKey: SyncService.failNextUpdateKey)
            #expect(throws: (any Error).self) { try SyncService.shared.open() }
            await settle()
            guard case .failed(let failure) = SyncStoreUpdate.shared.state else {
                Issue.record("\(SyncStoreUpdate.shared.state)")
                return
            }
            #expect(failure.restored && failure.canRead && !failure.wentBack)
            // The earlier build must not ask for an update when it runs again.
            #expect(!SyncBuildHistory.newerBuildOpened(than: "1.0.25.3542"))

            let chats = SyncOldChats.shared.sessions()
            #expect(!chats.isEmpty)
            #expect(!chats.contains { !$0.isReadOnlyArchive })
            let counts = SyncOldChats.shared.turnCounts(forAgent: nil)
            let full = try #require(chats.first { (counts[$0.id] ?? 0) > 0 })
            #expect(SyncOldChats.shared.session(id: full.id)?.turns.isEmpty == false)

            // Another open doesn't try by itself, and keeps the chats readable.
            #expect(throws: (any Error).self) { try SyncService.shared.open() }
            #expect(SyncOldChats.shared.isOpen)

            let core = try SyncService.shared.retryUpdate()
            await settle()
            #expect(!SyncStoreUpdate.shared.isWaiting)
            #expect(!SyncOldChats.shared.isOpen)
            let after = try core.conversations().filter { $0.kind == .conversation && !SyncConversationMapper.isAppInternal($0) }
            #expect(Set(after.map(SyncConversationMapper.sessionId(of:))) == Set(chats.map(\.id)))
        }
    }

    @Test
    func goingBackPutsTheOldStoreAndBuildBack() async throws {
        try await withOldStore {
            _ = try SyncService.shared.open()
            #expect(try SyncService.shared.goBackToEarlierStore(), "nobody left or was removed")
            await settle()
            guard case .failed(let failure) = SyncStoreUpdate.shared.state else {
                Issue.record("\(SyncStoreUpdate.shared.state)")
                return
            }
            #expect(failure.wentBack && failure.canRead)
            #expect(SyncService.shared.core == nil)
            #expect(!SyncBuildHistory.newerBuildOpened(than: "1.0.25.3542"))
            #expect(SyncStoreUpdate.shared.report?.result == "went_back")
        }
    }

    /// The earlier store would let it in again, so nothing changes and the chats stay open.
    @Test
    func goingBackStopsWhereADeviceWasRemovedSince() async throws {
        try await withOldStore {
            try SyncService.shared.open().revokeDevice(
                device: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined())
            do {
                try SyncService.shared.goBackToEarlierStore()
                Issue.record("it went back")
            } catch {
                #expect((error as? SyncError)?.code == SyncErrorCode.accessChangedSinceUpdate)
                #expect(error.syncUserMessage.contains("nothing changed"))
            }
            await settle()
            #expect(SyncService.shared.core != nil)
            #expect(try SyncService.shared.core?.updateBackup() != nil)
        }
    }

    @Test
    func aNewAccountHasNothingToUpdate() async throws {
        try await ChatHistoryTestStorage.run {
            SyncStoreUpdate.shared._resetForTesting()
            _ = try SyncService.shared.open()
            await settle()
            #expect(SyncStoreUpdate.shared.state == .none)
        }
    }

    @Test
    func installersAreNamedAsTheyArePublished() {
        let stable = SyncEarlierVersion.installer(forBuild: "1.0.25")
        #expect(stable?.url.absoluteString == "https://github.com/osaurus-ai/osaurus/releases/download/1.0.25/Osaurus-1.0.25.dmg")
        let nightly = SyncEarlierVersion.installer(forBuild: "1.0.25.3542")
        #expect(nightly?.version == "1.0.26-nightly.3542")
        #expect(nightly?.url.lastPathComponent == "Osaurus-1.0.26-nightly.3542.dmg")
        for other in [nil, "", "1", "1.0.x", "1.0.25.1.2"] { #expect(SyncEarlierVersion.installer(forBuild: other) == nil) }
    }

    /// The app was quit in the middle of the update, and a newer build goes on with it: the way back is still to the
    /// build from before, not to the one whose update didn't finish.
    @Test
    func aNewerBuildThatGoesOnWithTheUpdateKeepsTheEarlierOne() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sync-build-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (file, before) = (folder.appendingPathComponent("opened"), folder.appendingPathComponent("before"))
        func start(_ build: String) {
            SyncBuildHistory.keepBuildBeforeUpdate(build: build, file: file, before: before)
            SyncBuildHistory.recordOpen(build: build, file: file)
        }
        var earlier: String? { SyncBuildHistory.buildBeforeUpdate(before: before) }

        SyncBuildHistory.recordOpen(build: "1.0.25.3568", file: file)
        for build in ["1.0.25.3600", "1.0.25.3600", "1.0.25.3610", "1.0.25.3605", "1.0.25.3620"] {
            start(build)
            #expect(earlier == "1.0.25.3568", "after \(build)")
        }
        // Put back, and another build from before ran in between.
        SyncBuildHistory.putBackBuildBeforeUpdate(file: file, before: before)
        #expect(SyncBuildHistory.newestBuild(file: file) == "1.0.25.3568")
        SyncBuildHistory.recordOpen(build: "1.0.25.3570", file: file)
        start("1.0.25.3630")
        #expect(earlier == "1.0.25.3570")
        // Done. A later update of the store is another one.
        SyncBuildHistory.updateFinished(before: before)
        #expect(earlier == "1.0.25.3570")
        start("1.0.25.3900")
        #expect(earlier == "1.0.25.3630")
    }

    /// Where the build from before isn't known, the one whose update didn't finish doesn't take its place.
    @Test
    func anUnknownEarlierBuildStaysUnknown() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sync-build-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (file, before) = (folder.appendingPathComponent("opened"), folder.appendingPathComponent("before"))
        for build in ["1.0.25.3600", "1.0.25.3610"] {
            SyncBuildHistory.keepBuildBeforeUpdate(build: build, file: file, before: before)
            SyncBuildHistory.recordOpen(build: build, file: file)
            #expect(SyncBuildHistory.buildBeforeUpdate(before: before) == nil, "after \(build)")
        }
    }

    @Test
    func aNightlyThatIsGoneIsReplacedByARelease() async {
        func found(_ build: String?, missing: Int = 404, _ gone: @escaping @Sendable (String) -> Bool) async -> String? {
            await SyncEarlierVersion.available(forBuild: build) { gone($0.lastPathComponent) ? missing : 200 }?.version
        }
        let nightly: @Sendable (String) -> Bool = { $0.contains("nightly") }
        #expect(await found("1.0.25.3568") { _ in false } == "1.0.26-nightly.3568")
        #expect(await found("1.0.25.3568", nightly) == "1.0.25")
        #expect(await found("1.0.25.3568", missing: 410, nightly) == "1.0.25")
        #expect(await found("1.0.26.3800", nightly) == "1.0.26")
        // Releases up to 1.0.21 can't open what this nightly left.
        #expect(await found("1.0.21.3400", nightly) == "1.0.25")
        #expect(await found("1.0.20") { _ in false } == "1.0.20")
        // Nothing left: the page with every release.
        #expect(await found("1.0.25.3568") { _ in true } == nil)
        #expect(await found(nil) { _ in false } == nil)
        // No connection, or a server with a problem, doesn't mean it is gone.
        #expect(await SyncEarlierVersion.available(forBuild: "1.0.25.3568") { _ in nil }?.version == "1.0.26-nightly.3568")
        #expect(await found("1.0.25.3568", missing: 503, nightly) == "1.0.26-nightly.3568")
    }

    /// Sparkle compares against this key (`SUSkippedMinorVersionKey`), so the earlier version doesn't offer this build again.
    @Test
    func theBuildTheyLeftIsSkipped() throws {
        let name = "sync-skip-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        SyncEarlierVersion.skipThisBuild(in: defaults, build: "1.0.26.10")
        #expect(defaults.string(forKey: "SUSkippedVersion") == "1.0.26.10")
    }

    @Test
    func theWindowOpensWhenAnUpdateStartsOrDoesntGoThrough() {
        typealias Update = SyncStoreUpdate
        let failed = Update.State.failed(.init(step: "migrate", cause: 1, restored: true, canRead: true))
        #expect(Update.opensWindow(from: .none, to: .running(.backingUp, fraction: nil)))
        #expect(!Update.opensWindow(from: .running(.backingUp, fraction: nil), to: .running(.updating, fraction: 0.5)))
        #expect(Update.opensWindow(from: .none, to: failed))
        #expect(!Update.opensWindow(from: failed, to: failed))
        #expect(!Update.opensWindow(from: .running(.checking, fraction: 1), to: .done(keptUntil: nil)))
    }

    @Test
    func progressIsPassedOnOncePerPercent() {
        final class Seen: @unchecked Sendable { var states: [SyncStoreUpdate.State] = [] }
        let seen = Seen()
        let progress = SyncUpdateProgress { seen.states.append($0) }
        for done in 0...1000 { progress.report(.updating, UInt64(done), 1000) }
        progress.report(.checking, 0, 0)
        #expect(seen.states.count == 102)
        #expect(seen.states.last == .running(.checking, fraction: nil))
    }

    @Test
    func theReportHasNumbersOnlyAndIsShownBeforeItIsSent() throws {
        let needed = UpdateNeeded(
            from: 8, to: 14, storeBytes: 10, neededBytes: 20, freeBytes: 30, unfinished: false, lastFailure: nil)
        var report = SyncStoreUpdate.Report(needed, result: "failed")
        (report.step, report.cause, report.restored) = ("migrate", 7, true)
        var draft = SupportReportDraft(category: .bug)
        #expect(SupportReportExtras.current(for: draft) == nil)
        draft.syncUpdate = report.json
        guard case .object(let extras)? = SupportReportExtras.current(for: draft), case .object(let sent)? = extras["sync_update"]
        else {
            Issue.record("no extras")
            return
        }
        #expect(sent["step"] == .string("migrate"))
        #expect(sent["restored"] == .bool(true))
        // Another kind of report doesn't carry it.
        draft.select(category: .model)
        #expect(draft.syncUpdate == nil)
    }

    @Test
    func aFailedUpdateReachesSentryAsItsStep() {
        let event = CrashReportingService.makeSyncStoreProblemEvent(.updateFailed(step: "views", cause: 105, restored: true))
        #expect(event.fingerprint == ["sync-store-problem", "update-failed", "views", "105"])
        #expect(event.tags?["sync.update_step"] == "views")
        #expect(event.tags?["sync.update_restored"] == "yes")
    }

    @Test
    func theWindowOffersGoingBackOnlyWhereItIsPossible() {
        typealias Update = SyncStoreUpdate
        func text(_ state: Update.State) -> String { SyncUpdateView.paragraphs(state).joined(separator: " ") }
        let usual = Update.done(backupExpiresMs: 1_800_000_000_000, isVersion2: false, needsReset: false)
        #expect(text(usual).contains("Go Back…"))
        #expect(!text(usual).contains("Start Over…"))
        let earlierBeta = Update.done(backupExpiresMs: 1_800_000_000_000, isVersion2: true, needsReset: true)
        #expect(!text(earlierBeta).contains("Go Back…"))
        #expect(text(earlierBeta).contains("Start Over…"))
        let version2 = Update.done(backupExpiresMs: 1_800_000_000_000, isVersion2: true, needsReset: false)
        #expect(version2 == .done(keptUntil: nil))
        #expect(!text(version2).contains("Go Back…"))
    }

    @Test
    func theSidebarSaysTheChatsCanOnlyBeRead() {
        let failed = SyncStoreUpdate.State.failed(.init(step: "check", cause: 1, restored: true, canRead: true))
        #expect(SyncChatsUnavailableNotice.problem(openError: "x", waitingDatabases: 0, update: failed) == .notUpdated)
        #expect(
            SyncChatsUnavailableNotice.problem(
                openError: nil, waitingDatabases: 0, update: .running(.updating, fraction: nil)) == .updating)
        #expect(SyncChatsUnavailableNotice.problem(openError: nil, waitingDatabases: 0, update: .done(keptUntil: nil)) == nil)
    }

    @Test
    func afterGoingBackNothingSaysTheUpdateFailed() {
        let back = SyncStoreUpdate.State.failed(.init(step: "went_back", cause: 0, restored: true, canRead: true))
        let failed = SyncStoreUpdate.State.failed(.init(step: "check", cause: 1, restored: true, canRead: true))
        #expect(SyncChatsUnavailableNotice.problem(openError: "x", waitingDatabases: 0, update: back) == .wentBack)
        #expect(
            SyncChatsUnavailableNotice.caption(.wentBack)
                == L("You went back to an earlier version. Click to see what you can do."))
        #expect(
            SyncStoreUpdate.readOnlyNotice(back)
                == L("You went back to an earlier version. You can read your chats here, but not write."))
        #expect(SyncStoreUpdate.readOnlyNotice(failed) != SyncStoreUpdate.readOnlyNotice(back))
    }
}

private final class LockedKeyStore: KeyStore, @unchecked Sendable {
    private let locked = SyncError.KeyStore(code: SyncErrorCode.keyStore, detail: "locked")
    func load(name: String) throws -> Data? { throw locked }
    func store(name: String, value: Data) throws { throw locked }
    func delete(name: String) throws { throw locked }
}
