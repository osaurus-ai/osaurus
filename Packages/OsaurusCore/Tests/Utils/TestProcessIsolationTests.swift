//
//  TestProcessIsolationTests.swift
//  OsaurusCoreTests
//
//  A test process never reaches the developer's real `~/.osaurus` or login
//  Keychain, even when it sets neither OSAURUS_TEST_ROOT nor
//  OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS.
//
//  Nothing here points a root at `~/.osaurus` or sets an opt-in variable:
//  the guards are exercised against a temporary folder registered as real
//  data, so a regression opens a scratch directory and not the user's.
//

import Foundation
import OsaurusRepository
import Testing

@testable import OsaurusCore

@Suite("Test processes stay off real data and the Keychain", .serialized)
struct TestProcessIsolationTests {

    @Test("This run is detected as a test process with nothing opted in")
    func detectsTestProcess() {
        #expect(TestProcessIsolation.isTestProcess)
        #expect(TestProcessIsolation.isolatesRealRoot)
        #expect(TestProcessIsolation.disablesKeychain)
    }

    @Test("With no override and no OSAURUS_TEST_ROOT, the root is a temporary directory")
    func rootDefaultsToTemporaryDirectory() throws {
        try #require(TestProcessIsolation.isolatesRealRoot)
        let root = OsaurusPaths.resolveRoot(override: nil, testRoot: nil)
        #expect(root == TestProcessIsolation.temporaryRoot)
        #expect(!TestProcessIsolation.isRealData(root))
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        #expect(root.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(temporary + "/"))
        #expect(root.path.contains("osaurus-tests-\(getpid())-"))
        #expect(OsaurusPaths.resolveRoot(override: nil, testRoot: "  ") == TestProcessIsolation.temporaryRoot)
    }

    @Test("An explicit override and OSAURUS_TEST_ROOT still win, in that order")
    func explicitRootsWin() {
        let override = URL(fileURLWithPath: "/tmp/osaurus-isolation-override", isDirectory: true)
        let env = "/tmp/osaurus-isolation-env"
        #expect(OsaurusPaths.resolveRoot(override: override, testRoot: env) == override)
        #expect(OsaurusPaths.resolveRoot(override: nil, testRoot: env).path == env)
    }

    @Test("Instances and the plugin root resolve away from the real data")
    func instancesAndPluginRootAreTemporary() {
        #expect(!TestProcessIsolation.isRealData(TestProcessIsolation.temporaryInstancesDirectory))
        #expect(!TestProcessIsolation.isRealData(OsaurusPaths.root()))
        if ToolsPaths.overrideRoot == nil {
            #expect(!TestProcessIsolation.isRealData(ToolsPaths.root()))
        }
        if InstanceRegistry.overrideDirectory == nil {
            #expect(InstanceRegistry.directory() == TestProcessIsolation.temporaryInstancesDirectory)
        }
    }

    @Test("~/.osaurus, its children and the Instances folders count as real data")
    func realDataCoversHomeFolders() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let root = home.appendingPathComponent(".osaurus", isDirectory: true)
        #expect(TestProcessIsolation.isRealData(root))
        #expect(TestProcessIsolation.isRealData(root.appendingPathComponent("sync/sync.db")))
        #expect(TestProcessIsolation.isRealData(home.appendingPathComponent(".Osaurus/config/tools.json")))
        #expect(TestProcessIsolation.isRealData(home.appendingPathComponent(".osaurus-instances/x/data")))
        #expect(!TestProcessIsolation.isRealData(home.appendingPathComponent(".osaurus-other")))
        #expect(!TestProcessIsolation.isRealData(home))
        #expect(throws: RealDataAccessRefused.self) {
            try TestProcessIsolation.refuseRealData(root.appendingPathComponent("sync", isDirectory: true))
        }
    }

    @Test("Keychain access is off by default in a test process")
    func keychainDisabledByDefault() {
        #expect(TestProcessIsolation.disablesKeychain)
        #expect(StorageKeyManager.disablesKeychainForProcess)
        #expect(KeychainQueryHelpers.disablesKeychainForProcess)
        #expect(KeychainQueryHelpers.disablesKeychain(for: OsaurusKeychainServices.storage))
    }

    // MARK: - Store guards

    @Test("SyncService refuses to open a sync directory in the real data")
    func syncOpenRefusesRealRoot() async throws {
        try await withFakeRealRoot { root in
            let sync = root.appendingPathComponent("sync", isDirectory: true)
            #expect(OsaurusPaths.sync().standardizedFileURL == sync.standardizedFileURL)
            #expect(throws: RealDataAccessRefused.self) { try SyncService.shared.open() }
            #expect(!FileManager.default.fileExists(atPath: sync.path))
        }
    }

    @Test("The SQLite opener refuses a database in the real data")
    func sqliteOpenRefusesRealRoot() async throws {
        try await withFakeRealRoot { root in
            let file = root.appendingPathComponent("memory.sqlite")
            #expect(throws: EncryptedSQLiteError.self) {
                _ = try EncryptedSQLiteOpener.open(path: file.path, key: nil)
            }
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test("Config writes into the real data are dropped and reported")
    func configWriteRefusesRealRoot() async throws {
        try await withFakeRealRoot { root in
            let file = root.appendingPathComponent("tools.json")
            let refused = RefusalFlag()
            ConfigDiskWriter.write(Data("{}".utf8), to: file, synchronous: true) { error in
                if error is RealDataAccessRefused { refused.set() }
            }
            #expect(refused.isSet)
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    /// Points `OsaurusPaths.overrideRoot` at a fresh temporary folder that the
    /// guards treat as real data.
    private func withFakeRealRoot(_ body: @Sendable (URL) async throws -> Void) async throws {
        try await StoragePathsTestLock.shared.run {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("osaurus-fake-real-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let previousRoot = OsaurusPaths.overrideRoot
            let previousExtra = TestProcessIsolation.additionalRealDataDirectoriesForTesting
            TestProcessIsolation.additionalRealDataDirectoriesForTesting = previousExtra + [root]
            OsaurusPaths.overrideRoot = root
            defer {
                OsaurusPaths.overrideRoot = previousRoot
                TestProcessIsolation.additionalRealDataDirectoriesForTesting = previousExtra
                try? FileManager.default.removeItem(at: root)
            }
            try await body(root)
        }
    }
}

private final class RefusalFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}
