//
//  SyncRecoveryTests.swift
//  OsaurusCoreTests
//
//  Sync failures show up under their own store in Storage recovery, and
//  Reset starts this Mac over whether or not the core could open.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncRecoveryTests {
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
    func resetStartsOverWhenTheCoreIsOpen() async throws {
        try await ChatHistoryTestStorage.run {
            let core = try SyncService.shared.open()
            let oldDevice = core.deviceKey()
            try SyncConversationStore.shared.saveSession(
                ChatSessionData(title: "Kept elsewhere", turns: [ChatTurnData(role: .user, content: "hi")]))
            #expect(!(try core.conversations()).isEmpty)

            let quarantined = await StorageRecoveryService.shared.resetStore(.sync)

            #expect(quarantined == nil)
            let fresh = try #require(SyncService.shared.core)
            #expect(fresh.deviceKey() != oldDevice)
            #expect(try fresh.conversations().isEmpty)
            #expect(PersistenceHealth.shared.storeIssue(for: StorageRecoveryService.Store.sync.rawValue) == nil)
        }
    }

    @Test
    func resetRecoversADamagedDatabase() async throws {
        try await ChatHistoryTestStorage.run {
            let oldDevice = try SyncService.shared.open().deviceKey()
            SyncService.shared.close()
            let database = OsaurusPaths.sync().appendingPathComponent("sync.db")
            for suffix in ["-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: database.path + suffix)
            }
            try Data(repeating: 0x5A, count: 8192).write(to: database)
            #expect(throws: (any Error).self) { try SyncService.shared.open() }
            let issue = try #require(
                PersistenceHealth.shared.storeIssue(for: StorageRecoveryService.Store.sync.rawValue))
            #expect(issue.path == OsaurusPaths.sync().path)

            let quarantined = try #require(await StorageRecoveryService.shared.resetStore(.sync))

            #expect(FileManager.default.fileExists(atPath: quarantined.appendingPathComponent("sync.db").path))
            let fresh = try #require(SyncService.shared.core)
            #expect(fresh.deviceKey() != oldDevice)
            #expect(PersistenceHealth.shared.storeIssue(for: StorageRecoveryService.Store.sync.rawValue) == nil)
        }
    }
}
