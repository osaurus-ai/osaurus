//
//  SyncRecoveryTests.swift
//  OsaurusCoreTests
//
//  Sync failures show up under their own store in Storage recovery, with
//  Retry and never Reset, and a database set aside for a lost key waits
//  until the user enters its phrase or says they have none.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncRecoveryTests {
    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                Issue.record("timed out waiting for \(what)")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test
    func syncErrorsMapToRecoveryKinds() {
        let newer = SyncError.NewerDatabase(code: SyncErrorCode.newerDatabase, detail: "v9")
        #expect(newer.storageIssueKind == .forwardVersion)
        #expect(StorageOpenIssueKind.classify(newer) == .forwardVersion)
        #expect(SyncError.Corrupt(code: SyncErrorCode.corrupt, detail: "").storageIssueKind == .corrupt)
        #expect(SyncError.KeyStore(code: SyncErrorCode.keyStore, detail: "").storageIssueKind == .locked)
        #expect(SyncError.Network(code: SyncErrorCode.network, detail: "").storageIssueKind == .unknown)
    }

    @Test
    func buildsCompareAsSparkleDoes() {
        #expect(SyncBuildHistory.isNewer("1.0.18", than: "1.0.17.4312"))
        #expect(SyncBuildHistory.isNewer("1.0.17.4313", than: "1.0.17.4312"))
        #expect(SyncBuildHistory.isNewer("1.0.17.1", than: "1.0.17"))
        #expect(!SyncBuildHistory.isNewer("1.0.17", than: "1.0.17.0"))
        #expect(!SyncBuildHistory.isNewer("1.0.17", than: "1.0.17"))
        #expect(!SyncBuildHistory.isNewer("1.0.17.4312", than: "1.0.18"))
        #expect(!SyncBuildHistory.isNewer("1.0.18-nightly.5", than: "1.0.17"))
    }

    @Test
    func theNewestBuildThatOpenedSyncIsKept() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("sync-opened-by-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(!SyncBuildHistory.newerBuildOpened(than: "1.0.17", file: file))
        SyncBuildHistory.recordOpen(build: "1.0.18.20", file: file)
        SyncBuildHistory.recordOpen(build: "1.0.17", file: file)
        #expect(SyncBuildHistory.newestBuild(file: file) == "1.0.18.20")
        #expect(SyncBuildHistory.newerBuildOpened(than: "1.0.17", file: file))
        #expect(!SyncBuildHistory.newerBuildOpened(than: "1.0.18.20", file: file))
        #expect(!SyncBuildHistory.newerBuildOpened(than: nil, file: file))
    }

    @Test
    func aDamagedDatabaseAfterANewerBuildAsksToUpdate() {
        let corrupt = SyncError.Corrupt(code: SyncErrorCode.corrupt, detail: "")
        let update = SyncError.NewerDatabase(code: SyncErrorCode.newerDatabase, detail: "").userMessage
        #expect(corrupt.openIssueKind(afterNewerBuild: false) == .corrupt)
        #expect(corrupt.openUserMessage(afterNewerBuild: false) == corrupt.userMessage)
        #expect(corrupt.openIssueKind(afterNewerBuild: true) == .forwardVersion)
        #expect(corrupt.openUserMessage(afterNewerBuild: true) == update)
        let locked = SyncError.KeyStore(code: SyncErrorCode.keyStore, detail: "")
        #expect(locked.openIssueKind(afterNewerBuild: true) == .locked)
    }

    @Test
    func anOpenAfterANewerBuildLeavesTheDatabaseAlone() async throws {
        try await ChatHistoryTestStorage.run {
            let previousBuild = SyncBuildHistory.currentBuild
            defer { SyncBuildHistory.currentBuild = previousBuild }
            SyncBuildHistory.currentBuild = "1.0.17.4312"
            _ = try SyncService.shared.open()
            SyncService.shared.close()
            #expect(SyncBuildHistory.newestBuild() == "1.0.17.4312")
            let database = OsaurusPaths.sync().appendingPathComponent("sync.db")
            for suffix in ["-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: database.path + suffix)
            }
            let damaged = Data(repeating: 0x5A, count: 8192)
            try damaged.write(to: database)

            SyncBuildHistory.recordOpen(build: "1.0.18")
            #expect(throws: (any Error).self) { try SyncService.shared.open() }

            let update = SyncError.NewerDatabase(code: SyncErrorCode.newerDatabase, detail: "").userMessage
            let issue = try #require(
                PersistenceHealth.shared.storeIssue(for: StorageRecoveryService.Store.sync.rawValue))
            #expect(issue.kind == .forwardVersion)
            #expect(issue.message == update)
            #expect(SyncService.shared.lastOpenErrorMessage == update)
            #expect(SyncService.shared.core == nil)
            #expect(try Data(contentsOf: database) == damaged)

            #expect(await StorageRecoveryService.shared.retryStore(.sync) == false)
            let afterRetry = try #require(
                PersistenceHealth.shared.storeIssue(for: StorageRecoveryService.Store.sync.rawValue))
            #expect(afterRetry.kind == .forwardVersion)
            #expect(afterRetry.message == update)
            #expect(try Data(contentsOf: database) == damaged)
        }
    }

    @Test
    func aBuildThatFailsToOpenSyncIsStillRecorded() async throws {
        try await ChatHistoryTestStorage.run {
            let previousBuild = SyncBuildHistory.currentBuild
            defer { SyncBuildHistory.currentBuild = previousBuild }
            SyncBuildHistory.currentBuild = "1.0.17.4312"
            _ = try SyncService.shared.open()
            SyncService.shared.close()
            let database = OsaurusPaths.sync().appendingPathComponent("sync.db")
            for suffix in ["-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: database.path + suffix)
            }
            try Data(repeating: 0x5A, count: 8192).write(to: database)

            SyncBuildHistory.currentBuild = "1.0.18"
            #expect(throws: (any Error).self) { try SyncService.shared.open() }

            #expect(SyncBuildHistory.newestBuild() == "1.0.18")
            #expect(SyncBuildHistory.newerBuildOpened(than: "1.0.17.4312"))
        }
    }

    @Test
    func syncHasItsOwnStore() {
        #expect(StorageRecoveryService.Store.sync.path == OsaurusPaths.sync().path)
        #expect(StorageRecoveryService.Store.sync != .chatHistory)
    }

    @Test
    func openErrorsNeverSuggestReset() {
        let errors: [SyncError] = [
            .KeyStore(code: SyncErrorCode.keyStore, detail: ""),
            .NewerDatabase(code: SyncErrorCode.newerDatabase, detail: ""),
            .Corrupt(code: SyncErrorCode.corrupt, detail: ""),
        ]
        for error in errors {
            #expect(!error.userMessage.contains("Reset"))
            #expect(!error.openUserMessage(afterNewerBuild: false).contains("Reset"))
        }
        #expect(!StorageRecoveryService.Store.sync.offersReset)
        #expect(StorageRecoveryService.Store.allCases.filter { !$0.offersReset } == [.sync])
    }

    @Test
    func storageRecoveryNeverResetsAnOpenCore() async throws {
        try await ChatHistoryTestStorage.run {
            let core = try SyncService.shared.open()
            let device = core.deviceKey()
            try SyncConversationStore.shared.saveSession(
                ChatSessionData(title: "Kept", turns: [ChatTurnData(role: .user, content: "hi")]))

            #expect(await StorageRecoveryService.shared.resetStore(.sync) == nil)

            let same = try #require(SyncService.shared.core)
            #expect(same.deviceKey() == device)
            #expect(try same.conversations().count == 1)
        }
    }

    @Test
    func aDamagedDatabaseIsLeftAsItIs() async throws {
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            SyncService.shared.close()
            let database = OsaurusPaths.sync().appendingPathComponent("sync.db")
            for suffix in ["-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: database.path + suffix)
            }
            let damaged = Data(repeating: 0x5A, count: 8192)
            try damaged.write(to: database)
            #expect(throws: (any Error).self) { try SyncService.shared.open() }
            let issue = try #require(
                PersistenceHealth.shared.storeIssue(for: StorageRecoveryService.Store.sync.rawValue))
            #expect(issue.kind == .corrupt)
            #expect(issue.message == SyncError.Corrupt(code: SyncErrorCode.corrupt, detail: "").userMessage)

            #expect(await StorageRecoveryService.shared.resetStore(.sync) == nil)

            #expect(SyncService.shared.core == nil)
            #expect(try Data(contentsOf: database) == damaged)
            #expect(PersistenceHealth.shared.storeIssue(for: StorageRecoveryService.Store.sync.rawValue) != nil)
        }
    }

    /// The key store loses every sync item while an older release's set-aside
    /// database waits in `locked/sync.db`: osaurus-sync 0.2.0-beta.2 and
    /// earlier deleted `sync.db` here.
    @Test
    func aLostKeySetsTheDatabaseAsideUntilDismissed() async throws {
        try await ChatHistoryTestStorage.run {
            let directory = OsaurusPaths.sync()
            let core = try SyncService.shared.open()
            try SyncConversationStore.shared.saveSession(
                ChatSessionData(title: "Waits", turns: [ChatTurnData(role: .user, content: "hi")]))
            #expect(try core.conversations().count == 1)
            SyncService.shared.close()

            let fm = FileManager.default
            let locked = directory.appendingPathComponent("locked")
            try fm.createDirectory(at: locked, withIntermediateDirectories: true)
            let older = Data(repeating: 0x33, count: 4096)
            try older.write(to: locked.appendingPathComponent("sync.db"))
            let keyStore = SyncKeyStores.make(dataDirectory: directory)
            for name in ["device-key", "user-secret", "user-secret-next", "view-key"] {
                try keyStore.delete(name: name)
            }

            let fresh = try SyncService.shared.open()

            #expect(try fresh.conversations().isEmpty)
            let waiting = try fresh.lockedDatabases()
            #expect(waiting.count == 2)
            #expect(waiting.allSatisfy { !$0.phraseTried && $0.bytes > 0 })
            #expect(waiting.filter { $0.setAsideMs != nil }.count == 1)
            let folders = try fm.contentsOfDirectory(atPath: locked.path)
                .filter { (try? fm.attributesOfItem(atPath: locked.appendingPathComponent($0).path)[.type] as? FileAttributeType) == .typeDirectory }
            #expect(folders.count == 2)
            #expect(folders.allSatisfy { fm.fileExists(atPath: locked.appendingPathComponent($0).appendingPathComponent("sync.db").path) })
            #expect(try fresh.recoveryAvailable())

            let model = SyncStatusModel.shared
            model.refresh()
            try await waitUntil("the model lists both") { model.waitingDatabases.count == 2 }
            #expect(SyncStatusModel.setAsideMessage(model.waitingDatabases)?.contains("2") == true)

            try await model.dismissWaitingDatabases()

            #expect(try !fresh.recoveryAvailable())
            #expect(try fresh.lockedDatabases().count == 2)
            #expect(try fresh.lockedDatabases().allSatisfy(\.phraseTried))
            try await waitUntil("the prompt stops") { model.waitingDatabases.isEmpty }
            #expect(folders.allSatisfy { fm.fileExists(atPath: locked.appendingPathComponent($0).appendingPathComponent("sync.db").path) })
        }
    }

    @Test
    func theNoticeSaysWhenOneWasSetAside() throws {
        let one = LockedDatabase(id: "a", setAsideMs: 1_765_000_000_000, bytes: 4096, phraseTried: false)
        let date = Date(timeIntervalSince1970: 1_765_000_000).formatted(date: .abbreviated, time: .shortened)
        #expect(try #require(SyncStatusModel.setAsideMessage([one])).contains(date))
        let older = LockedDatabase(id: "0", setAsideMs: nil, bytes: 4096, phraseTried: false)
        #expect(try #require(SyncStatusModel.setAsideMessage([older])).contains("a database"))
        #expect(SyncStatusModel.setAsideMessage([]) == nil)
    }
}
