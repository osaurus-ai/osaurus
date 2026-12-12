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
//  A folder is read off the main actor and answered a page at a time, each
//  page under the result's size cap (`mac_paths_paged`). Desktop, Documents
//  and Downloads are macOS-protected: without Full Disk Access the first read
//  of one raises the system's "Osaurus would like to access…" prompt and
//  waits on it. So a read that hasn't finished in `readWait` is answered
//  `waitingForPermission` at once, the read going on; the phone asks again and
//  gets the listing once the prompt is answered. A read refused outright is
//  `notPermitted`. What each protected place last answered is kept, so the
//  starting places can say which will ask.
//

import Darwin
import Foundation

enum SyncMacFolders {
    struct Entry: Codable, Equatable, Sendable {
        var name: String
        var path: String
        var folder: Bool
        /// A starting place macOS protects, without Full Disk Access: `ask` (it may raise the system prompt),
        /// `refused` (turned down; System Settings › Privacy & Security › Files & Folders). Nil when it opens.
        var access: String?
    }

    struct Listing: Codable, Equatable, Sendable {
        /// Nil for the starting places.
        var path: String?
        var name: String
        /// The folder above, while it is still inside the home folder.
        var parent: String?
        var entries: [Entry]
        /// More come after this page (a phone that doesn't page reads it as "only these are listed").
        var truncated: Bool?
        /// The folder's entry count, every page together.
        var total: Int?
        /// Where the next page starts; nil on the last.
        var nextOffset: Int?
    }

    enum Failure: Error, Equatable {
        case notAllowed
        case notFound
        /// macOS refused the read: `place` (Downloads, say) isn't open to Osaurus.
        case notPermitted(place: String)
        /// The read is waiting on the system's permission prompt for `place`, on this Mac.
        case waitingForPermission(place: String)
        /// The read is still going without a prompt to wait on (a network or external folder, a huge one).
        case stillReading(name: String)
    }

    /// How long a read may take before the phone is answered that it's waiting.
    static let readWait: Duration = .seconds(2)
    /// A page's entries as encoded: the result's cap less room for the listing around them.
    static let pageBytes = SyncDeviceFeedContract.resultDataLimit - 1_536
    /// How long a read folder's entries serve its next pages.
    static let cachedFor: TimeInterval = 60
    /// How long a path can be given back as an answer.
    static let listedFor: TimeInterval = 30 * 60
    /// The places in the home folder macOS asks about (`Files & Folders`).
    static let protectedPlaces: Set<String> = ["Desktop", "Documents", "Downloads"]

    private static let lock = NSLock()
    /// By device (its key; "" for none), then path: what was listed to each, until when.
    nonisolated(unsafe) private static var listed: [String: [String: Date]] = [:]
    /// Folders read lately, by path: their entries, sorted, and when.
    nonisolated(unsafe) private static var read: [String: (entries: [Entry], at: Date)] = [:]
    /// Reads going on, by path: one at a time per folder, joined by a second ask.
    nonisolated(unsafe) private static var reading: [String: Task<ReadOutcome, Never>] = [:]
    /// Folders the phone was told are still reading, by path, since when: their read, done after that, serves the
    /// next first page (`list`).
    nonisolated(unsafe) private static var awaited: [String: Date] = [:]
    /// Each protected place's last read: true opened, false refused.
    nonisolated(unsafe) private static var placeOpened: [String: Bool] = [:]
    /// Blocking reads (a permission prompt can hold one for minutes), off the shared pool.
    private static let readQueue = DispatchQueue(
        label: "ai.osaurus.sync.mac-folders", qos: .userInitiated, attributes: .concurrent)

    static var home: URL { FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath() }

    // MARK: Full Disk Access

    /// Whether Osaurus has Full Disk Access: then no folder of the home asks. Told by opening a place only Full Disk
    /// Access may: the system's permissions database, or Safari's folder in the home. Refused at once otherwise,
    /// never a prompt; opened and closed, never read. Not the home's own permissions database: a Mac may have none
    /// (on 2026-12-12 one with the switch on had none, so it was never seen).
    static func hasFullDiskAccess(home: URL = home, root: URL = URL(fileURLWithPath: "/")) -> Bool {
        let probes = [
            root.appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db"),
            home.appendingPathComponent("Library/Safari"),
        ]
        return probes.contains { url in
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { return false }
            close(fd)
            return true
        }
    }

    // MARK: Listing

    /// The starting places, listed to `device`: Home, then Desktop, Documents and Downloads, each saying whether
    /// it will ask (`Entry.access`).
    static func places(device: String? = nil, now: Date = Date()) -> Listing {
        let home = Self.home
        let full = hasFullDiskAccess(home: home)
        let places = ["Desktop", "Documents", "Downloads"].map { home.appendingPathComponent($0) }
            .filter { isDirectory($0) }
        let opened = lock.withLock { placeOpened }
        let entries = [Entry(name: L("Home"), path: home.path, folder: true)]
            + places.map { url -> Entry in
                let access: String? =
                    full ? nil : opened[url.lastPathComponent].map { $0 ? nil : "refused" } ?? "ask"
                return Entry(name: url.lastPathComponent, path: url.path, folder: true, access: access)
            }
        remember(entries.map(\.path), device: device, now: now)
        return Listing(path: nil, name: L("Your Mac"), parent: nil, entries: entries, total: entries.count)
    }

    /// `path`'s folder from `offset`, as much as fits a page, listed to `device`; the starting places for nil.
    /// The first page reads the folder afresh; later ones page through that read while it's recent.
    static func list(
        path: String?, offset: Int = 0, device: String? = nil, now: Date = Date()
    ) async -> Result<Listing, Failure> {
        let home = Self.home
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .success(places(device: device, now: now))
        }
        guard let folder = allowed(raw, home: home) else { return .failure(.notAllowed) }
        let key = folder.path
        // A first page reads afresh, unless a read the phone was told to wait for has finished since: thrown away,
        // a read slower than the wait but quicker than the phone's next ask never landed on one, and the folder
        // answered "still reading" until the phone gave up.
        let (cached, waitedFor) = lock.withLock { (read[key], awaited[key]) }
        let late = waitedFor.map { since in cached.map { $0.at >= since } ?? false } ?? false
        let entries: [Entry]
        if offset > 0 || late, let cached, now.timeIntervalSince(cached.at) < cachedFor {
            if late { lock.withLock { awaited[key] = nil } }
            entries = cached.entries
        } else {
            let outcome = await readWithin(folder, home: home)
            if outcome != nil { lock.withLock { awaited[key] = nil } }
            switch outcome {
            case .listed(let fresh): entries = fresh
            case .refused: return .failure(.notPermitted(place: place(of: folder, home: home)))
            case .missing: return .failure(.notFound)
            case nil:
                // Still reading: the next ask takes it as soon as it's done.
                lock.withLock { awaited[key] = awaited[key] ?? now }
                // On a protected place without Full Disk Access that hasn't opened this run, the system's prompt.
                let place = place(of: folder, home: home)
                let opened = lock.withLock { placeOpened[place] } == true
                if protectedPlaces.contains(place), !opened, !hasFullDiskAccess(home: home) {
                    return .failure(.waitingForPermission(place: place))
                }
                return .failure(.stillReading(name: folder.lastPathComponent))
            }
        }
        let start = min(max(offset, 0), entries.count)
        let up = folder.deletingLastPathComponent()
        var listing = Listing(
            path: folder.path,
            name: folder.path == home.path ? L("Home") : folder.lastPathComponent,
            parent: folder.path != home.path && allowed(up.path, home: home) != nil ? up.path : nil,
            entries: [],
            truncated: true,
            total: entries.count,
            nextOffset: entries.count)
        let page = Self.page(entries, from: start, limit: Self.room(around: listing))
        let end = start + page.count
        remember([folder.path] + page.map(\.path), device: device, now: now)
        listing.entries = page
        listing.truncated = end < entries.count ? true : nil
        listing.nextOffset = end < entries.count ? end : nil
        return .success(listing)
    }

    /// What's left of a page for its entries around `envelope` (the listing with none, its path, parent and name
    /// as sent): a deep folder's long path and parent take room the entries can't then have, or the answer went
    /// over the cap and the phone got "too large" on every page.
    static func room(around envelope: Listing) -> Int {
        let bytes = (try? JSONEncoder.osaurusCanonical().encode(envelope).count) ?? pageBytes
        // The empty list's brackets are counted in the envelope and again by `page`.
        return min(pageBytes, SyncDeviceFeedContract.resultDataLimit - bytes)
    }

    /// As many of `entries` from `start` as fit `pageBytes` encoded, at least one.
    static func page(_ entries: [Entry], from start: Int, limit: Int = pageBytes) -> [Entry] {
        let encoder = JSONEncoder.osaurusCanonical()
        var size = 2
        var end = start
        while end < entries.count {
            let bytes = (try? encoder.encode(entries[end]).count) ?? limit
            // The comma between entries.
            guard end == start || size + bytes + 1 <= limit else { break }
            size += bytes + 1
            end += 1
        }
        return Array(entries[start..<end])
    }

    // MARK: Reading

    enum ReadOutcome: Sendable, Equatable {
        case listed([Entry])
        case refused
        case missing
    }

    /// The folder's read, joined if one is going, or nil if it hasn't finished in `readWait` (it goes on, and
    /// the next ask finds it done or joins it).
    private static func readWithin(_ folder: URL, home: URL) async -> ReadOutcome? {
        let key = folder.path
        let task: Task<ReadOutcome, Never> = lock.withLock {
            if let going = reading[key] { return going }
            let started = Task.detached(priority: .userInitiated) { () -> ReadOutcome in
                let outcome = await withCheckedContinuation { continuation in
                    readQueue.async { continuation.resume(returning: readFolder(folder, home: home)) }
                }
                finished(key, outcome: outcome, place: place(of: folder, home: home))
                return outcome
            }
            reading[key] = started
            return started
        }
        return await first(of: task, within: readWait)
    }

    private static func finished(_ key: String, outcome: ReadOutcome, place: String) {
        lock.withLock {
            reading[key] = nil
            if case .listed(let entries) = outcome { read[key] = (entries, Date()) }
            read = read.filter { Date().timeIntervalSince($0.value.at) < cachedFor }
            guard protectedPlaces.contains(place) else { return }
            switch outcome {
            case .listed: placeOpened[place] = true
            case .refused: placeOpened[place] = false
            case .missing: break
            }
        }
    }

    /// `task`'s value, or nil once `wait` has passed first; the task goes on either way.
    private static func first(of task: Task<ReadOutcome, Never>, within wait: Duration) async -> ReadOutcome? {
        let once = OnceFlag()
        return await withCheckedContinuation { continuation in
            Task {
                let value = await task.value
                if once.claim() { continuation.resume(returning: value) }
            }
            Task {
                try? await Task.sleep(for: wait)
                if once.claim() { continuation.resume(returning: nil) }
            }
        }
    }

    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        /// True for the first caller only.
        func claim() -> Bool {
            lock.withLock {
                guard !claimed else { return false }
                claimed = true
                return true
            }
        }
    }

    /// The folder's entries, folders first then by name: nothing hidden, no ~/Library, a link kept only if it
    /// leads inside the home folder. Whether each is a folder comes with the listing; only links are followed.
    static func readFolder(_ folder: URL, home: URL) -> ReadOutcome {
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles])
        } catch let error as NSError {
            return isRefusal(error) ? .refused : .missing
        }
        let atHome = folder.path == home.path
        let entries = urls.compactMap { url -> Entry? in
            let name = url.lastPathComponent
            if atHome, name == "Library" { return nil }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let path = folder.appendingPathComponent(name).path
            guard values?.isSymbolicLink == true else {
                return Entry(name: name, path: path, folder: values?.isDirectory == true)
            }
            guard let target = allowed(path, home: home) else { return nil }
            return Entry(name: name, path: path, folder: isDirectory(target))
        }
        return .listed(
            entries.sorted {
                $0.folder != $1.folder ? $0.folder : $0.name.localizedStandardCompare($1.name) == .orderedAscending
            })
    }

    /// A read macOS turned down (privacy, or the folder's own permissions), as against one that isn't there.
    static func isRefusal(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoPermissionError { return true }
        let posix = (error.userInfo[NSUnderlyingErrorKey] as? NSError) ?? error
        return posix.domain == NSPOSIXErrorDomain && (posix.code == Int(EPERM) || posix.code == Int(EACCES))
    }

    /// The home folder's top-level place `folder` is in (Downloads for ~/Downloads/Invoices): the name macOS
    /// asks about. The folder's own name outside those.
    static func place(of folder: URL, home: URL) -> String {
        let inside = folder.path.dropFirst(home.path.count).split(separator: "/")
        return inside.first.map(String.init) ?? folder.lastPathComponent
    }

    /// When each place's wait was last told on this Mac (`shouldAnnounce`).
    nonisolated(unsafe) private static var announced: [String: Date] = [:]

    /// Whether to tell the person at this Mac that the phone waits on `place`'s prompt: once in two minutes, as
    /// the phone asks again every few seconds while it waits.
    static func shouldAnnounce(_ place: String, now: Date = Date()) -> Bool {
        lock.withLock {
            if let last = announced[place], now.timeIntervalSince(last) < 120 { return false }
            announced[place] = now
            return true
        }
    }

    // MARK: Answers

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
        static func _resetForTesting() {
            lock.withLock {
                listed = [:]
                read = [:]
                placeOpened = [:]
            }
        }
    #endif
}
