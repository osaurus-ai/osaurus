//
//  SyncMacFolders.swift
//  osaurus
//
//  This Mac's folders for answering a form's file or folder field from the
//  iPhone (`mac_paths`, docs/SYNC_MOBILE_CONTRACT.md §5.12). A path typed on
//  the phone would widen what a workflow reaches here, so the phone answers
//  only with a path this Mac listed to it: `listMacFolder` (a request the
//  user's own device signed) lists one folder of the home folder at a time,
//  never hidden items or ~/Library, and `WorkflowDialogAttention` takes a
//  path back only when it was listed to that same device in the last half
//  hour.
//

import Foundation

enum SyncMacFolders {
    struct Entry: Codable, Equatable, Sendable {
        var name: String
        var path: String
        var folder: Bool
    }

    struct Listing: Codable, Equatable, Sendable {
        /// Nil for the starting places.
        var path: String?
        var name: String
        /// The folder above, while it is still inside the home folder.
        var parent: String?
        var entries: [Entry]
        /// More than `entryLimit` were there.
        var truncated: Bool?
    }

    enum Failure: Error, Equatable {
        case notAllowed
        case notFound
    }

    static let entryLimit = 500
    /// How long a listed path can be given back as an answer.
    static let listedFor: TimeInterval = 30 * 60

    private static let lock = NSLock()
    /// By device (its key; "" for none), then path: what was listed to each, until when.
    nonisolated(unsafe) private static var listed: [String: [String: Date]] = [:]

    static var home: URL { FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath() }

    /// `path`'s folder, or the starting places for nil, listed to `device`.
    static func list(path: String?, device: String? = nil, now: Date = Date()) -> Result<Listing, Failure> {
        let home = Self.home
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            let places = ["Desktop", "Documents", "Downloads"].map { home.appendingPathComponent($0) }
                .filter { isDirectory($0) }
            let entries = [Entry(name: L("Home"), path: home.path, folder: true)]
                + places.map { Entry(name: $0.lastPathComponent, path: $0.path, folder: true) }
            remember(entries.map(\.path), device: device, now: now)
            return .success(Listing(path: nil, name: L("Your Mac"), parent: nil, entries: entries))
        }
        guard let folder = allowed(raw, home: home) else { return .failure(.notAllowed) }
        guard isDirectory(folder) else { return .failure(.notFound) }
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        } catch {
            return .failure(.notFound)
        }
        var entries = urls.compactMap { url -> Entry? in
            guard allowed(url.path, home: home) != nil else { return nil }
            return Entry(name: url.lastPathComponent, path: url.path, folder: isDirectory(url))
        }
        .sorted {
            $0.folder != $1.folder ? $0.folder : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        let truncated = entries.count > entryLimit
        entries = Array(entries.prefix(entryLimit))
        remember([folder.path] + entries.map(\.path), device: device, now: now)
        let up = folder.deletingLastPathComponent()
        return .success(
            Listing(
                path: folder.path,
                name: folder.path == home.path ? L("Home") : folder.lastPathComponent,
                parent: folder.path != home.path && allowed(up.path, home: home) != nil ? up.path : nil,
                entries: entries,
                truncated: truncated ? true : nil))
    }

    /// Whether `device` may answer with `path`: listed to that device lately, and still allowed. A path listed to
    /// one phone is not an answer another can give.
    static func wasListed(_ path: String, device: String? = nil, now: Date = Date()) -> Bool {
        guard let folder = allowed(path, home: home) else { return false }
        return lock.withLock {
            guard let until = listed[device ?? ""]?[folder.path] else { return false }
            return until > now
        }
    }

    /// `path` inside the home folder, after symlinks: nothing hidden, nothing in ~/Library.
    static func allowed(_ path: String, home: URL) -> URL? {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
            .resolvingSymlinksInPath()
        let homePath = home.path
        guard url.path == homePath || url.path.hasPrefix(homePath + "/") else { return nil }
        let inside = url.path.dropFirst(homePath.count).split(separator: "/")
        if inside.contains(where: { $0.hasPrefix(".") }) { return nil }
        if inside.first == "Library" { return nil }
        return url
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    private static func remember(_ paths: [String], device: String?, now: Date) {
        let until = now.addingTimeInterval(listedFor)
        // Kept by the path `wasListed` looks up: after symlinks, so a linked folder or file can be picked.
        let home = home
        let resolved = paths.map { allowed($0, home: home)?.path ?? $0 }
        lock.withLock {
            listed = listed.mapValues { $0.filter { $0.value > now } }.filter { !$0.value.isEmpty }
            for path in resolved { listed[device ?? "", default: [:]][path] = until }
        }
    }

    #if DEBUG
        static func _resetForTesting() { lock.withLock { listed = [:] } }
    #endif
}
