//
//  SyncBuildHistory.swift
//  osaurus
//
//  The newest Osaurus build that opened sync on this Mac. A build older than
//  it can find the database unreadable without it being damaged: the newer
//  build may have moved it to a new key or format. Such a failure asks the
//  user to update, never to reset.
//

import Foundation
import os

enum SyncBuildHistory {
    private static let log = Logger(subsystem: "ai.osaurus", category: "sync")

    /// This build's `CFBundleVersion`, which Sparkle compares: `1.0.17` for a
    /// release, `1.0.17.4312` for a nightly. Nil outside an app bundle.
    nonisolated(unsafe) static var currentBuild: String? =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String

    /// Records that `build` opened sync, unless a newer one already did.
    static func recordOpen(build: String? = currentBuild, file: URL = OsaurusPaths.syncOpenedByFile()) {
        guard let build, components(build) != nil else { return }
        if let newest = newestBuild(file: file), isNewer(newest, than: build) { return }
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(build.utf8).write(to: file, options: .atomic)
        } catch {
            log.error("couldn't record the build that opened sync: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Before an update of the store: remembers the build that ran until now, which `recordOpen` is about to
    /// replace. A later start of the same update leaves it, also one in a newer build: the build `recordOpen`
    /// noted then is the one whose update didn't finish, and it would only ask for the update again.
    static func keepBuildBeforeUpdate(
        build: String? = currentBuild, file: URL = OsaurusPaths.syncOpenedByFile(),
        before: URL = OsaurusPaths.syncBuildBeforeUpdateFile()
    ) {
        guard let build else { return }
        let previous = newestBuild(file: file)
        guard previous != build else { return }
        let last = updateRecord(before)
        let earlier = previous != nil && previous == last.updating ? last.earlier : previous
        // What `recordOpen` leaves in `file`.
        let updating = previous.map { isNewer($0, than: build) ? $0 : build } ?? build
        write(earlier: earlier, updating: updating, to: before)
    }

    /// The store is updated, so the next update of it is another one.
    static func updateFinished(before: URL = OsaurusPaths.syncBuildBeforeUpdateFile()) {
        let record = updateRecord(before)
        if record.updating != nil { write(earlier: record.earlier, updating: nil, to: before) }
    }

    static func buildBeforeUpdate(before: URL = OsaurusPaths.syncBuildBeforeUpdateFile()) -> String? {
        updateRecord(before).earlier
    }

    /// The build before the update on the first line, empty if it isn't known. On the second, until the update is
    /// done, the build that runs it.
    private static func updateRecord(_ file: URL) -> (earlier: String?, updating: String?) {
        guard let data = try? Data(contentsOf: file), let text = String(bytes: data, encoding: .utf8) else {
            return (nil, nil)
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        func build(_ index: Int) -> String? {
            lines.indices.contains(index) && components(lines[index]) != nil ? lines[index] : nil
        }
        return (build(0), build(1))
    }

    private static func write(earlier: String?, updating: String?, to file: URL) {
        let text = [earlier ?? "", updating].compactMap { $0 }.joined(separator: "\n")
        try? Data(text.utf8).write(to: file, options: .atomic)
    }

    /// The store is as that build left it again, so that build must not ask for an update.
    static func putBackBuildBeforeUpdate(
        file: URL = OsaurusPaths.syncOpenedByFile(), before: URL = OsaurusPaths.syncBuildBeforeUpdateFile()
    ) {
        guard let previous = buildBeforeUpdate(before: before) else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        try? Data(previous.utf8).write(to: file, options: .atomic)
    }

    /// Whether a build newer than `build` opened sync on this Mac.
    static func newerBuildOpened(
        than build: String? = currentBuild,
        file: URL = OsaurusPaths.syncOpenedByFile()
    ) -> Bool {
        guard let build, let newest = newestBuild(file: file) else { return false }
        return isNewer(newest, than: build)
    }

    static func newestBuild(file: URL = OsaurusPaths.syncOpenedByFile()) -> String? {
        guard let data = try? Data(contentsOf: file), let text = String(bytes: data, encoding: .utf8) else {
            return nil
        }
        let build = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return components(build) == nil ? nil : build
    }

    /// Compares dot-separated numbers, a missing one counting as 0, so
    /// `1.0.18` is newer than `1.0.17.4312`. False if either doesn't parse.
    static func isNewer(_ a: String, than b: String) -> Bool {
        guard var x = components(a), var y = components(b) else { return false }
        let count = max(x.count, y.count)
        x += Array(repeating: 0, count: count - x.count)
        y += Array(repeating: 0, count: count - y.count)
        return y.lexicographicallyPrecedes(x)
    }

    private static func components(_ build: String) -> [Int]? {
        let parts = build.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard let n = Int(part), n >= 0 else { return nil }
            numbers.append(n)
        }
        return numbers
    }
}
