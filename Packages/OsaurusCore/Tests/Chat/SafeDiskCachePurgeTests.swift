import Foundation
import SQLite3
import Testing
@testable import OsaurusCore

@Suite struct SafeDiskCachePurgeTests {
    private func withRoot(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("safe-cache-purge-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func index(_ root: URL, hash: String) throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(root.appendingPathComponent("cache_index.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(
            sqlite3_exec(
                db,
                "CREATE TABLE cache_entries(hash TEXT PRIMARY KEY); INSERT INTO cache_entries VALUES('\(hash)');",
                nil,
                nil,
                nil
            ) == SQLITE_OK
        )
    }

    @Test func onlyOwnedFilesAreRemoved() throws {
        try withRoot { root in
            let hash = String(repeating: "a", count: 32)
            try index(root, hash: hash)
            let owned = root.appendingPathComponent(hash + ".safetensors")
            let unrelated = root.appendingPathComponent("model.safetensors")
            try Data([1, 2, 3]).write(to: owned)
            try Data([4, 5]).write(to: unrelated)
            let result = SafeDiskCachePurge.clear(directory: root)
            #expect(result.error == nil)
            #expect(result.reclaimedBytes == 3 && result.removedFiles == 1)
            #expect(!FileManager.default.fileExists(atPath: owned.path))
            #expect(try Data(contentsOf: unrelated) == Data([4, 5]))
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("cache_index.db").path))
        }
    }

    @Test func linkedPayloadAndModelDirectoryRefuseWithoutDeletion() throws {
        try withRoot { root in
            let hash = String(repeating: "b", count: 32)
            try index(root, hash: hash)
            let target = root.appendingPathComponent("preserve.bin")
            try Data([7]).write(to: target)
            try FileManager.default.createSymbolicLink(
                at: root.appendingPathComponent(hash + ".safetensors"),
                withDestinationURL: target
            )
            #expect(SafeDiskCachePurge.clear(directory: root).error != nil)
            #expect(try Data(contentsOf: target) == Data([7]))
            try Data("{}".utf8).write(to: root.appendingPathComponent("config.json"))
            #expect(SafeDiskCachePurge.clear(directory: root).error != nil)
        }
    }

    @Test func missingIndexNeverSweepsUnknownFiles() throws {
        try withRoot { root in
            let file = root.appendingPathComponent("model.safetensors")
            try Data([9]).write(to: file)
            #expect(SafeDiskCachePurge.clear(directory: root).error != nil)
            #expect(try Data(contentsOf: file) == Data([9]))
        }
    }

    @Test func invalidIndexPathAndBusyWriterRefuse() throws {
        try withRoot { root in
            try index(root, hash: "../model")
            #expect(SafeDiskCachePurge.clear(directory: root).error != nil)
        }
        try withRoot { root in
            try index(root, hash: String(repeating: "c", count: 32))
            var db: OpaquePointer?
            #expect(sqlite3_open(root.appendingPathComponent("cache_index.db").path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            #expect(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
            #expect(SafeDiskCachePurge.clear(directory: root).error?.contains("busy") == true)
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        }
    }

    @Test func linkedCompanionSubdirectoryIsClearedWithKV() throws {
        try withRoot { root in
            let hash = String(repeating: "d", count: 32)
            try index(root, hash: hash)
            try Data([1]).write(to: root.appendingPathComponent(hash + ".safetensors"))
            let sub = root.appendingPathComponent("ssm_companion")
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            let stem = "ssm-" + String(repeating: "e", count: 64)
            let sidecar = sub.appendingPathComponent(stem + ".json")
            try JSONSerialization.data(withJSONObject: ["kv_hash": hash, "num_states": 2]).write(to: sidecar)
            let payload = sub.appendingPathComponent(stem + ".safetensors")
            try Data([2, 3]).write(to: payload)
            let result = SafeDiskCachePurge.clear(directory: root)
            #expect(result.error == nil && result.removedFiles == 3)
            #expect(!FileManager.default.fileExists(atPath: payload.path))
        }
    }

    /// A newer index counts companions without a KV row in `legacy_companions`.
    /// A row whose files were removed must go; a row whose files are still on
    /// disk must stay, or those bytes stop counting against the cap.
    @Test func legacyCompanionRowsFollowTheFilesThatWereRemoved() throws {
        try withRoot { root in
            let hash = String(repeating: "d", count: 32)
            try index(root, hash: hash)
            let removedKey = String(repeating: "e", count: 64)
            let keptKey = String(repeating: "f", count: 64)
            var db: OpaquePointer?
            #expect(sqlite3_open(root.appendingPathComponent("cache_index.db").path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            #expect(
                sqlite3_exec(
                    db,
                    """
                    CREATE TABLE legacy_companions (key TEXT PRIMARY KEY, bytes INTEGER NOT NULL, modified REAL NOT NULL);
                    INSERT INTO legacy_companions VALUES('\(removedKey)', 2, 0);
                    INSERT INTO legacy_companions VALUES('\(keptKey)', 5, 0);
                    """,
                    nil,
                    nil,
                    nil
                ) == SQLITE_OK
            )
            try Data([1]).write(to: root.appendingPathComponent(hash + ".safetensors"))
            let sub = root.appendingPathComponent("ssm_companion")
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            let unindexedHash = String(repeating: "9", count: 32)
            for (key, kvHash) in [(removedKey, hash), (keptKey, unindexedHash)] {
                try JSONSerialization.data(withJSONObject: ["kv_hash": kvHash, "num_states": 2])
                    .write(to: sub.appendingPathComponent("ssm-\(key).json"))
                try Data([2, 3]).write(to: sub.appendingPathComponent("ssm-\(key).safetensors"))
            }

            let result = SafeDiskCachePurge.clear(directory: root)
            #expect(result.error == nil && result.removedFiles == 3)
            #expect(!FileManager.default.fileExists(atPath: sub.appendingPathComponent("ssm-\(removedKey).safetensors").path))
            #expect(FileManager.default.fileExists(atPath: sub.appendingPathComponent("ssm-\(keptKey).safetensors").path))

            var remaining: [String] = []
            var statement: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "SELECT key FROM legacy_companions", -1, &statement, nil) == SQLITE_OK)
            while sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) {
                remaining.append(String(cString: text))
            }
            sqlite3_finalize(statement)
            #expect(remaining == [keptKey])
        }
    }

    @Test func kvBlocksAndRefsAreClearedWithCacheEntries() throws {
        try withRoot { root in
            let entryHash = String(repeating: "a", count: 32)
            let blockHash = String(repeating: "b", count: 64)
            try index(root, hash: entryHash)
            var db: OpaquePointer?
            #expect(sqlite3_open(root.appendingPathComponent("cache_index.db").path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            #expect(
                sqlite3_exec(
                    db,
                    """
                    CREATE TABLE kv_blocks(block_hash TEXT PRIMARY KEY, file_size INTEGER);
                    CREATE TABLE kv_block_refs(entry_hash TEXT, block_hash TEXT, block_index INTEGER);
                    INSERT INTO kv_blocks VALUES('\(blockHash)', 5);
                    INSERT INTO kv_block_refs VALUES('\(entryHash)', '\(blockHash)', 0);
                    """,
                    nil,
                    nil,
                    nil
                ) == SQLITE_OK
            )
            let entryFile = root.appendingPathComponent(entryHash + ".safetensors")
            try Data([1, 2]).write(to: entryFile)
            let blocksDir = root.appendingPathComponent("blocks")
            try FileManager.default.createDirectory(at: blocksDir, withIntermediateDirectories: true)
            let blockFile = blocksDir.appendingPathComponent(blockHash + ".safetensors")
            try Data([3, 4, 5, 6, 7]).write(to: blockFile)

            let result = SafeDiskCachePurge.clear(directory: root)
            #expect(result.error == nil)
            #expect(result.removedFiles == 2)
            #expect(result.reclaimedBytes == 7)
            #expect(!FileManager.default.fileExists(atPath: entryFile.path))
            #expect(!FileManager.default.fileExists(atPath: blockFile.path))

            func rowCount(_ table: String) -> Int {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(table)", -1, &stmt, nil) == SQLITE_OK else {
                    return -1
                }
                defer { sqlite3_finalize(stmt) }
                return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : -1
            }
            #expect(rowCount("cache_entries") == 0)
            #expect(rowCount("kv_blocks") == 0)
            #expect(rowCount("kv_block_refs") == 0)
        }
    }

    @Test func unknownDisabledAndBelowQuotaDoNotWarn() {
        #expect(!DiskCacheUsage(usedBytes: 100, maxBytes: 0).shouldWarn)
        #expect(!DiskCacheUsage(usedBytes: 100, maxBytes: 100, isDisabled: true).shouldWarn)
        #expect(!DiskCacheUsage(usedBytes: 74, maxBytes: 100).shouldWarn)
        #expect(DiskCacheUsage(usedBytes: 75, maxBytes: 100).shouldWarn)
        #expect(DiskCacheUsage(usedBytes: 100, maxBytes: 100).shouldWarn)
        #expect(!DiskCacheUsage(usedBytes: Int.max, maxBytes: 1).warningText.isEmpty)
        #expect(!DiskCacheUsage(usedBytes: 80, maxBytes: 100).warningText.contains("has been removed"))
        #expect(DiskCacheUsage(usedBytes: 80, maxBytes: 100, evictions: 1).warningText.contains("has been removed"))
    }
}
