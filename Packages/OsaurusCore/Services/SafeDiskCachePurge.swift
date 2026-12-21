import Foundation
import SQLite3

/// Deletes indexed cache payloads only. The caller serializes against runtime
/// cache IO. Unknown files and incomplete/unindexed writes are never swept.
enum SafeDiskCachePurge {
    struct Result: Sendable {
        var reclaimedBytes = 0
        var removedFiles = 0
        var error: String?
    }

    static func clear(directory: URL) -> Result {
        let (result, staged) = stageClear(directory: directory)
        unlinkStaged(staged)
        return result
    }

    /// Performs SQLite metadata deletion and O(1) `.evict.rm` rename staging inside
    /// the caller's serialized cache-IO window, returning renamed files so the caller
    /// can unlink them after releasing `MLXCacheIOLock`.
    static func stageClear(directory: URL) -> (result: Result, stagedForUnlink: [URL]) {
        var result = Result()
        var stagedForUnlink: [URL] = []
        var db: OpaquePointer?
        defer { if let db { sqlite3_close(db) } }
        let fm = FileManager.default
        do {
            let root = directory.standardizedFileURL
            guard root.pathComponents.count > 2,
                root.resolvingSymlinksInPath().path == root.path,
                !fm.fileExists(atPath: root.appendingPathComponent("config.json").path),
                !fm.fileExists(atPath: root.appendingPathComponent("jang_config.json").path)
            else { throw failure("Refusing to clear an ambiguous cache directory or model bundle.") }
            guard fm.fileExists(atPath: root.path) else { return (result, stagedForUnlink) }
            let index = root.appendingPathComponent("cache_index.db")
            let trexPrefix = root.appendingPathComponent("trex_prefix", isDirectory: true)
            let hasIndex = fm.fileExists(atPath: index.path)
            let hasTrexPrefix = fm.fileExists(atPath: trexPrefix.path)
            if !hasIndex {
                if hasTrexPrefix {
                    let (trexResult, trexStaged) = stageClearTrexPrefixCache(in: root)
                    return (trexResult, trexStaged)
                }
                // An already-empty cache directory (for example, a second click
                // after clearing a TREX-only cache or a newly created root) has
                // nothing to clear and succeeds with 0 bytes reclaimed. Any
                // unrecognized file still fails closed.
                let remaining = try fm.contentsOfDirectory(atPath: root.path)
                    .filter { $0 != ".DS_Store" && !$0.hasSuffix(".evict.rm") }
                if remaining.isEmpty {
                    return (result, stagedForUnlink)
                }
                throw failure("No cache index found. Unrecognized files were left untouched.")
            }
            guard try index.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
            else { throw failure("Refusing a linked cache index.") }
            guard sqlite3_open_v2(index.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK
            else { throw failure("Cannot open the cache index.") }
            sqlite3_busy_timeout(db, 1000)
            guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK
            else { throw failure("Cache is busy. Try again after current work finishes.") }
            var committed = false
            defer { if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT hash FROM cache_entries", -1, &statement, nil) == SQLITE_OK
            else { throw failure("Unrecognized cache index. Nothing was cleared.") }
            var hashes = Set<String>()
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else {
                    sqlite3_finalize(statement)
                    throw failure("Cannot read cache ownership records.")
                }
                let hash = String(cString: text)
                guard hash.count == 32, hash.allSatisfy({ "0123456789abcdef".contains($0) }) else {
                    sqlite3_finalize(statement)
                    throw failure("Invalid cache ownership record. Nothing was cleared.")
                }
                hashes.insert(hash)
            }
            sqlite3_finalize(statement)
            var targets = hashes.map { root.appendingPathComponent("\($0).safetensors") }
            // Also include 4K content-addressed KV block payloads indexed in `kv_blocks`
            // so "Clear SSD Cache" actually reclaims block storage and disk quota instead
            // of leaving orphaned `blocks/*.safetensors` rows permanently pinned.
            var hasKVBlocksTable = false
            var hasKVBlockRefsTable = false
            if tableExists(db, name: "kv_blocks") {
                hasKVBlocksTable = true
                let blocksDir = root.appendingPathComponent("blocks")
                if fm.fileExists(atPath: blocksDir.path) {
                    let values = try blocksDir.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                    guard values.isSymbolicLink != true, values.isDirectory == true else {
                        throw failure("Refusing a linked or invalid KV blocks cache directory.")
                    }
                    var blockStmt: OpaquePointer?
                    guard sqlite3_prepare_v2(db, "SELECT block_hash FROM kv_blocks", -1, &blockStmt, nil) == SQLITE_OK
                    else { throw failure("Cannot read KV block ownership records.") }
                    defer { sqlite3_finalize(blockStmt) }
                    while true {
                        let code = sqlite3_step(blockStmt)
                        if code == SQLITE_DONE { break }
                        guard code == SQLITE_ROW, let text = sqlite3_column_text(blockStmt, 0) else {
                            throw failure("Cannot read KV block ownership records.")
                        }
                        let blockHash = String(cString: text)
                        guard (blockHash.count == 32 || blockHash.count == 64),
                            blockHash.allSatisfy({ "0123456789abcdef".contains($0) })
                        else {
                            throw failure("Invalid KV block ownership record. Nothing was cleared.")
                        }
                        targets.append(blocksDir.appendingPathComponent("\(blockHash).safetensors"))
                    }
                }
            }
            hasKVBlockRefsTable = tableExists(db, name: "kv_block_refs")
            // Companion ownership comes from its explicit linked KV hash, not
            // from a broad ssm-* filename glob.
            var companionRoots = [root]
            let companionRoot = root.appendingPathComponent("ssm_companion")
            if fm.fileExists(atPath: companionRoot.path) {
                let values = try companionRoot.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                guard values.isSymbolicLink != true, values.isDirectory == true else {
                    throw failure("Refusing a linked or invalid companion cache directory.")
                }
                companionRoots.append(companionRoot)
            }
            var removedCompanionKeys = Set<String>()
            let companionFiles = try companionRoots.flatMap {
                try fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.isSymbolicLinkKey])
            }
            for url in companionFiles {
                let name = url.lastPathComponent
                guard name.hasPrefix("ssm-"), name.hasSuffix(".json"),
                    name.count == 4 + 64 + 5 || name.count == 4 + 32 + 5,
                    try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
                    let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                    fileSize < 1_048_576,
                    let bytes = try? Data(contentsOf: url), bytes.count < 1_048_576,
                    let metadata = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                    let kvHash = metadata["kv_hash"] as? String, hashes.contains(kvHash),
                    metadata["num_states"] is NSNumber
                else { continue }
                let stem = String(name.dropLast(5))
                guard stem.dropFirst(4).allSatisfy({ "0123456789abcdef".contains($0) }) else { continue }
                targets.append(url)
                targets.append(url.deletingLastPathComponent().appendingPathComponent(stem + ".safetensors"))
                removedCompanionKeys.insert(String(stem.dropFirst(4)))
            }
            // Validate every target before deleting any. Never follow a link.
            for url in targets where fm.fileExists(atPath: url.path) {
                let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                guard values.isSymbolicLink != true, values.isRegularFile == true else {
                    throw failure("A cache payload is linked or not a regular file. Nothing was cleared.")
                }
            }
            // Stage files via O(1) atomic rename before committing the SQLite clear, then
            // unlink the renamed `.evict.rm` files off-lock after `COMMIT` + `sqlite3_close`
            // so neither SQLite nor `MLXCacheIOLock` waits on slow APFS extent-freeing.
            for url in targets where fm.fileExists(atPath: url.path) {
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                let rmURL = url.deletingLastPathComponent()
                    .appendingPathComponent("\(url.lastPathComponent).\(UUID().uuidString).evict.rm")
                if rename(url.path, rmURL.path) == 0 {
                    stagedForUnlink.append(rmURL)
                } else {
                    try fm.removeItem(at: url)
                }
                result.reclaimedBytes += size
                result.removedFiles += 1
            }
            guard sqlite3_exec(db, "DELETE FROM cache_entries", nil, nil, nil) == SQLITE_OK,
                (!hasKVBlockRefsTable || sqlite3_exec(db, "DELETE FROM kv_block_refs", nil, nil, nil) == SQLITE_OK),
                (!hasKVBlocksTable || sqlite3_exec(db, "DELETE FROM kv_blocks", nil, nil, nil) == SQLITE_OK),
                forgetLegacyCompanions(db, keys: removedCompanionKeys),
                sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK
            else { throw failure("Cache index update failed; some payloads may already have been removed.") }
            committed = true
            if let handle = db {
                sqlite3_close(handle)
                db = nil
            }
            if hasTrexPrefix {
                let (trexResult, trexStaged) = stageClearTrexPrefixCache(in: root)
                result.reclaimedBytes += trexResult.reclaimedBytes
                result.removedFiles += trexResult.removedFiles
                stagedForUnlink.append(contentsOf: trexStaged)
                if let trexErr = trexResult.error, result.error == nil {
                    result.error = trexErr
                }
            }
        } catch {
            result.error = error.localizedDescription
        }
        return (result, stagedForUnlink)
    }

    /// Measures regular file bytes inside `<rootDirectory>/trex_prefix` without
    /// following symlinks. Returns 0 when the directory is absent or invalid.
    static func trexPrefixCacheBytes(in rootDirectory: URL) -> Int64 {
        let fm = FileManager.default
        let trexDir = rootDirectory.standardizedFileURL
            .appendingPathComponent("trex_prefix", isDirectory: true)
        guard fm.fileExists(atPath: trexDir.path),
            let dirValues = try? trexDir.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
            dirValues.isSymbolicLink != true,
            dirValues.isDirectory == true
        else { return 0 }

        var total: Int64 = 0
        if let enumerator = fm.enumerator(
            at: trexDir,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) {
            for case let url as URL in enumerator {
                guard
                    let values = try? url.resourceValues(
                        forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
                    ),
                    values.isSymbolicLink != true,
                    values.isRegularFile == true,
                    let size = values.fileSize,
                    size > 0
                else { continue }
                let (next, overflow) = total.addingReportingOverflow(Int64(size))
                total = overflow ? .max : next
            }
        }
        return total
    }

    /// Safely stages `<rootDirectory>/trex_prefix` for off-lock unlinking.
    /// Rejects symlinks and model-bundle roots; measures regular files before
    /// performing an atomic O(1) rename to `trex_prefix.<UUID>.evict.rm`.
    static func stageClearTrexPrefixCache(
        in rootDirectory: URL
    ) -> (result: Result, stagedForUnlink: [URL]) {
        var result = Result()
        var staged: [URL] = []
        let fm = FileManager.default
        do {
            let root = rootDirectory.standardizedFileURL
            guard root.pathComponents.count > 2,
                root.resolvingSymlinksInPath().path == root.path,
                !fm.fileExists(atPath: root.appendingPathComponent("config.json").path),
                !fm.fileExists(atPath: root.appendingPathComponent("jang_config.json").path)
            else {
                throw failure("Refusing to clear an ambiguous cache directory or model bundle.")
            }
            let trexDir = root.appendingPathComponent("trex_prefix", isDirectory: true)
            guard fm.fileExists(atPath: trexDir.path) else {
                return (result, staged)
            }
            let dirValues = try trexDir.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard dirValues.isSymbolicLink != true, dirValues.isDirectory == true else {
                throw failure("Refusing a linked or invalid TREX prefix cache directory.")
            }
            guard !fm.fileExists(atPath: trexDir.appendingPathComponent("config.json").path),
                !fm.fileExists(atPath: trexDir.appendingPathComponent("jang_config.json").path)
            else {
                throw failure("Refusing to clear a TREX prefix directory that looks like a model bundle.")
            }
            if let enumerator = fm.enumerator(
                at: trexDir,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey],
                options: [.skipsPackageDescendants]
            ) {
                for case let url as URL in enumerator {
                    let values = try url.resourceValues(
                        forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
                    )
                    if values.isSymbolicLink == true {
                        throw failure("A TREX cache entry is a symbolic link. Nothing was cleared.")
                    }
                    if values.isRegularFile == true {
                        result.reclaimedBytes += values.fileSize ?? 0
                        result.removedFiles += 1
                    }
                }
            }
            let rmURL = root.appendingPathComponent("trex_prefix.\(UUID().uuidString).evict.rm")
            if rename(trexDir.path, rmURL.path) == 0 {
                staged.append(rmURL)
            } else {
                try fm.removeItem(at: trexDir)
            }
        } catch {
            result.error = error.localizedDescription
        }
        return (result, staged)
    }

    /// Clears both resident TREX prefix cache entries and on-disk
    /// `<directory>/trex_prefix` files asynchronously.
    static func clearTrexPrefixCache(directory: URL) async -> Result {
        if let trex = LocalRuntimeBackends.trexText {
            try? await trex.clearPrefixCache(modelName: nil, scope: .diskOnly)
        }
        let (result, staged) = stageClearTrexPrefixCache(in: directory)
        unlinkStaged(staged)
        return result
    }

    static func unlinkStaged(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let fm = FileManager.default
        for rmURL in urls {
            try? fm.removeItem(at: rmURL)
        }
    }

    private static func tableExists(_ db: OpaquePointer?, name: String) -> Bool {
        var statement: OpaquePointer?
        guard
            sqlite3_prepare_v2(
                db,
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
                -1,
                &statement,
                nil
            ) == SQLITE_OK
        else { return false }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, name, -1, transient)
        return sqlite3_step(statement) == SQLITE_ROW
    }

    /// A newer index also counts companions that have no KV row, in
    /// `legacy_companions`. Forget the ones whose files this purge removed: a
    /// row left behind keeps counting bytes that are gone. Rows for companions
    /// that are still on disk stay, because those bytes are still there. An
    /// older index has no such table, and there is nothing to do.
    private static func forgetLegacyCompanions(_ db: OpaquePointer?, keys: Set<String>) -> Bool {
        guard !keys.isEmpty else { return true }
        var statement: OpaquePointer?
        guard
            sqlite3_prepare_v2(
                db,
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name='legacy_companions'",
                -1,
                &statement,
                nil
            ) == SQLITE_OK
        else { return false }
        let code = sqlite3_step(statement)
        sqlite3_finalize(statement)
        if code == SQLITE_DONE { return true }
        guard code == SQLITE_ROW else { return false }
        guard sqlite3_prepare_v2(
            db, "DELETE FROM legacy_companions WHERE key = ?", -1, &statement, nil
        ) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        for key in keys.sorted() {
            sqlite3_reset(statement)
            let bound = key.withCString {
                sqlite3_bind_text(statement, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard bound == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else { return false }
        }
        return true
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "SafeDiskCachePurge", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
