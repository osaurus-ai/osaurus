//
//  SyncMacFolders.swift
//  osaurus
//
//  This Mac's folders for answering a form's file or folder field from the
//  iPhone (`mac_paths`, docs/SYNC_MOBILE_CONTRACT.md §5.12). A path typed on
//  the phone would widen what a workflow reaches here, so the phone answers
//  only with a path this Mac listed to it: `listMacFolder` (a request the
//  user's own device signed) lists one folder at a time of Desktop, Documents
//  or Downloads, never hidden items, and `WorkflowDialogAttention` takes a
//  path back only when it was listed to that same device in the last half
//  hour. Nothing else in the home folder is listed or taken.
//
//  A folder is read off the main actor, on a queue that runs two reads at
//  once, at most `maxEntries` of it, and answered a page at a time, each
//  page under the result's size cap (`mac_paths_paged`). Desktop, Documents
//  and Downloads are macOS-protected: without Full Disk Access the first read
//  of one raises the system's "Osaurus would like to access…" prompt and
//  waits on it. So a read that hasn't finished in `readWait` is answered
//  `waitingForPermission` at once, the read going on; the phone asks again and
//  gets the listing once the prompt is answered. A read refused outright is
//  `notPermitted`. What each protected place last answered is kept, so the
//  starting places can say which will ask. A Member device on a version 2
//  account can't raise that prompt by itself: the person at the Mac allows it
//  first (`needsConfirmation`, `allowPrompt`).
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
        /// The folder above, while it is still inside its starting place.
        var parent: String?
        var entries: [Entry]
        /// More come after this page (a phone that doesn't page reads it as "only these are listed").
        var truncated: Bool?
        /// The folder's entry count, every page together.
        var total: Int?
        /// Where the next page starts; nil on the last.
        var nextOffset: Int?
        /// The folder holds more than `maxEntries`: only that many of it are listed, in no chosen order before
        /// they were sorted.
        var capped: Bool?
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
        /// Reading `place` would raise the system's prompt, and the device asking may not raise it by itself: the
        /// person at the Mac allows it first (`allowPrompt`).
        case needsConfirmation(place: String)
    }

    /// How long a read may take before the phone is answered that it's waiting.
    static let readWait: Duration = .seconds(2)
    /// A page's entries as encoded: the result's cap less room for the listing around them.
    static let pageBytes = SyncDeviceFeedContract.resultDataLimit - 1_536
    /// How long a read folder's entries serve its next pages.
    static let cachedFor: TimeInterval = 60
    /// How long a path can be given back as an answer.
    static let listedFor: TimeInterval = 30 * 60
    /// The places in the home folder macOS asks about (`Files & Folders`), and the only ones listed.
    static let protectedPlaces: Set<String> = ["Desktop", "Documents", "Downloads"]
    /// The most of one folder read and listed (`Listing.capped` past it).
    static let maxEntries = 2_000
    /// Folders kept read for their next pages; the oldest goes first.
    static let maxCachedFolders = 8
    /// Reads waiting or going at once; past it a new folder answers `stillReading` without a read.
    static let maxReads = 6
    /// Paths kept listed per device; the soonest to lapse goes first.
    static let maxListedPerDevice = 10_000

    private static let lock = NSLock()
    /// By device (its key; "" for none), then path: what was listed to each, until when.
    nonisolated(unsafe) private static var listed: [String: [String: Date]] = [:]
    /// Folders read lately, by path: their entries, sorted, whether capped, and when.
    nonisolated(unsafe) private static var read: [String: (entries: [Entry], capped: Bool, at: Date)] = [:]
    /// Reads going on, by path: one at a time per folder, joined by a second ask.
    nonisolated(unsafe) private static var reading: [String: Task<ReadOutcome, Never>] = [:]
    /// Folders the phone was told are still reading, by path, since when: their read, done after that, serves the
    /// next first page (`list`).
    nonisolated(unsafe) private static var awaited: [String: Date] = [:]
    /// Each protected place's last read this run: true opened, false refused.
    nonisolated(unsafe) private static var placeOpened: [String: Bool] = [:]
    /// Places the person at the Mac allowed a device that may not raise the prompt to open anyway, this run.
    nonisolated(unsafe) private static var promptAllowed: Set<String> = []
    #if DEBUG
        nonisolated(unsafe) static var homeForTesting: URL?
        nonisolated(unsafe) static var fullDiskAccessForTesting: Bool?
    #endif
    /// Places that have opened once on this Mac, kept across launches: macOS asks about a place only until it's
    /// answered, so one that opened before doesn't raise the prompt again.
    static let openedDefaultsKey = "sync.macFolders.openedPlaces"
    /// Blocking reads (a permission prompt can hold one for minutes), off the shared pool, two at once.
    private static let readQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "ai.osaurus.sync.mac-folders"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    static var home: URL {
        #if DEBUG
            if let homeForTesting { return homeForTesting }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
    }

    // MARK: Full Disk Access

    /// Whether Osaurus has Full Disk Access: then no folder of the home asks. Told by opening a place only Full Disk
    /// Access may: the system's permissions database, or Safari's folder in the home. Refused at once otherwise,
    /// never a prompt; opened and closed, never read. Not the home's own permissions database: a Mac may have none
    /// (on 2026-12-12 one with the switch on had none, so it was never seen).
    static func hasFullDiskAccess(home: URL = home, root: URL = URL(fileURLWithPath: "/")) -> Bool {
        #if DEBUG
            if let fullDiskAccessForTesting { return fullDiskAccessForTesting }
        #endif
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

    /// The starting places, listed to `device`: Desktop, Documents and Downloads, each saying whether it will ask
    /// (`Entry.access`).
    static func places(device: String? = nil, now: Date = Date()) -> Listing {
        let home = Self.home
        let full = hasFullDiskAccess(home: home)
        let places = ["Desktop", "Documents", "Downloads"].map { home.appendingPathComponent($0) }
            .filter { isDirectory($0) }
        let opened = lock.withLock { placeOpened }
        let entries = places.map { url -> Entry in
            let name = url.lastPathComponent
            let access: String? =
                full ? nil : opened[name].map { $0 ? nil : "refused" } ?? (hasOpenedBefore(name) ? nil : "ask")
            return Entry(name: name, path: url.path, folder: true, access: access)
        }
        remember(entries.map(\.path), device: device, now: now)
        return Listing(path: nil, name: L("Your Mac"), parent: nil, entries: entries, total: entries.count)
    }

    /// `path`'s folder from `offset`, as much as fits a page, listed to `device`; the starting places for nil.
    /// The first page reads the folder afresh; later ones page through that read while it's recent. `mayPrompt`:
    /// whether the device asking may raise the system's prompt for a protected place by itself.
    static func list(
        path: String?,
        offset: Int = 0,
        device: String? = nil,
        mayPrompt: Bool = true,
        now: Date = Date()
    ) async -> Result<Listing, Failure> {
        let home = Self.home
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .success(places(device: device, now: now))
        }
        guard let folder = allowed(raw, home: home) else { return .failure(.notAllowed) }
        let key = folder.path
        let place = place(of: folder, home: home)
        // A first page reads afresh, unless a read the phone was told to wait for has finished since: thrown away,
        // a read slower than the wait but quicker than the phone's next ask never landed on one, and the folder
        // answered "still reading" until the phone gave up.
        let (cached, waitedFor) = lock.withLock { (read[key], awaited[key]) }
        let late = waitedFor.map { since in cached.map { $0.at >= since } ?? false } ?? false
        let entries: [Entry]
        let capped: Bool
        if offset > 0 || late, let cached, now.timeIntervalSince(cached.at) < cachedFor {
            if late { lock.withLock { awaited[key] = nil } }
            (entries, capped) = (cached.entries, cached.capped)
        } else {
            if !mayPrompt, wouldPrompt(place, home: home) { return .failure(.needsConfirmation(place: place)) }
            let outcome = await readWithin(folder, home: home)
            if outcome != nil { lock.withLock { awaited[key] = nil } }
            switch outcome {
            case .listed(let fresh, let over): (entries, capped) = (fresh, over)
            case .refused: return .failure(.notPermitted(place: place))
            case .missing: return .failure(.notFound)
            case nil:
                // Still reading: the next ask takes it as soon as it's done.
                lock.withLock { awaited[key] = awaited[key] ?? now }
                // On a protected place without Full Disk Access that hasn't opened, the system's prompt.
                if wouldPrompt(place, home: home) { return .failure(.waitingForPermission(place: place)) }
                return .failure(.stillReading(name: folder.lastPathComponent))
            }
        }
        let start = min(max(offset, 0), entries.count)
        let up = folder.deletingLastPathComponent()
        var listing = Listing(
            path: folder.path,
            name: folder.lastPathComponent,
            parent: allowed(up.path, home: home) != nil ? up.path : nil,
            entries: [],
            truncated: true,
            total: entries.count,
            nextOffset: entries.count,
            capped: capped ? true : nil
        )
        let page = Self.page(entries, from: start, limit: Self.room(around: listing))
        let end = start + page.count
        remember([folder.path] + page.map(\.path), device: device, now: now)
        listing.entries = page
        listing.truncated = end < entries.count ? true : nil
        listing.nextOffset = end < entries.count ? end : nil
        return .success(listing)
    }

    /// Whether reading in `place` may raise the system's prompt: a protected place, without Full Disk Access, that
    /// hasn't opened (this run, or ever on this Mac) and that the person at the Mac hasn't allowed this run.
    static func wouldPrompt(_ place: String, home: URL = home) -> Bool {
        guard protectedPlaces.contains(place) else { return false }
        let (opened, allowed) = lock.withLock { (placeOpened[place], promptAllowed.contains(place)) }
        if opened == true || allowed || hasOpenedBefore(place) { return false }
        return !hasFullDiskAccess(home: home)
    }

    /// The person at the Mac allowed opening `place` for a device that may not raise its prompt by itself: the
    /// next ask reads it, raising the prompt, for the rest of this run.
    static func allowPrompt(_ place: String) {
        guard protectedPlaces.contains(place) else { return }
        _ = lock.withLock { promptAllowed.insert(place) }
    }

    private static func hasOpenedBefore(_ place: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: openedDefaultsKey) ?? []).contains(place)
    }

    private static func rememberOpened(_ place: String) {
        var opened = UserDefaults.standard.stringArray(forKey: openedDefaultsKey) ?? []
        guard !opened.contains(place) else { return }
        opened.append(place)
        UserDefaults.standard.set(opened, forKey: openedDefaultsKey)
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
        /// The entries, sorted, and whether the folder held more than `maxEntries`.
        case listed([Entry], capped: Bool)
        case refused
        case missing
    }

    /// The folder's read, joined if one is going, or nil if it hasn't finished in `readWait` (it goes on, and
    /// the next ask finds it done or joins it). Nil at once while `maxReads` are going.
    private static func readWithin(_ folder: URL, home: URL) async -> ReadOutcome? {
        let key = folder.path
        let place = place(of: folder, home: home)
        let task: Task<ReadOutcome, Never>? = lock.withLock {
            if let going = reading[key] { return going }
            guard reading.count < maxReads else { return nil }
            let started = Task.detached(priority: .userInitiated) { () -> ReadOutcome in
                let outcome = await withCheckedContinuation { continuation in
                    readQueue.addOperation { continuation.resume(returning: readFolder(folder, home: home)) }
                }
                finished(key, outcome: outcome, place: place)
                return outcome
            }
            reading[key] = started
            return started
        }
        guard let task else { return nil }
        return await first(of: task, within: readWait)
    }

    private static func finished(_ key: String, outcome: ReadOutcome, place: String) {
        let now = Date()
        let opened: Bool = lock.withLock {
            reading[key] = nil
            if case .listed(let entries, let capped) = outcome { read[key] = (entries, capped, now) }
            read = read.filter { now.timeIntervalSince($0.value.at) < cachedFor }
            if read.count > maxCachedFolders {
                for old in read.sorted(by: { $0.value.at < $1.value.at }).prefix(read.count - maxCachedFolders) {
                    read[old.key] = nil
                }
            }
            awaited = awaited.filter { now.timeIntervalSince($0.value) < listedFor }
            guard protectedPlaces.contains(place) else { return false }
            switch outcome {
            case .listed: placeOpened[place] = true
            case .refused: placeOpened[place] = false
            case .missing: break
            }
            return placeOpened[place] == true
        }
        if opened { rememberOpened(place) }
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
    /// leads to a folder that may be listed. At most `limit` of them, read one at a time so a huge folder is never
    /// held whole; which ones then is the file system's order. Whether each is a folder comes with the listing
    /// where the file system says; only links are followed.
    static func readFolder(_ folder: URL, home: URL, limit: Int = maxEntries) -> ReadOutcome {
        guard let dir = opendir(folder.path) else {
            let code = errno
            return code == EPERM || code == EACCES ? .refused : .missing
        }
        defer { closedir(dir) }
        let atHome = folder.path == home.path
        var entries: [Entry] = []
        var capped = false
        while let item = readdir(dir) {
            var raw = item.pointee.d_name
            let capacity = MemoryLayout.size(ofValue: raw)
            let name = withUnsafePointer(to: &raw) {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
            }
            if name.hasPrefix(".") || (atHome && name == "Library") { continue }
            guard entries.count < limit else {
                capped = true
                break
            }
            let path = folder.appendingPathComponent(name).path
            let type = Int32(item.pointee.d_type)
            if type == DT_LNK || (type == DT_UNKNOWN && isSymbolicLink(path)) {
                guard let target = allowed(path, home: home) else { continue }
                entries.append(Entry(name: name, path: path, folder: isDirectory(target)))
            } else {
                let folder = type == DT_DIR || (type == DT_UNKNOWN && isDirectory(URL(fileURLWithPath: path)))
                entries.append(Entry(name: name, path: path, folder: folder))
            }
        }
        let sorted = entries.sorted {
            $0.folder != $1.folder ? $0.folder : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        return .listed(sorted, capped: capped)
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

    /// `path` in Desktop, Documents or Downloads, or one of them, after symlinks: nothing hidden. The rest of the
    /// home folder (its top level, ~/Library, any other folder) is never listed or taken.
    static func allowed(_ path: String, home: URL) -> URL? {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
            .resolvingSymlinksInPath()
        let homePath = home.path
        guard url.path.hasPrefix(homePath + "/") else { return nil }
        let inside = url.path.dropFirst(homePath.count).split(separator: "/")
        guard let first = inside.first, protectedPlaces.contains(String(first)) else { return nil }
        if inside.contains(where: { $0.hasPrefix(".") }) { return nil }
        return url
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    private static func isSymbolicLink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    static func remember(_ paths: [String], device: String?, now: Date) {
        let until = now.addingTimeInterval(listedFor)
        // Kept by the path `wasListed` looks up: after symlinks, so a linked folder or file can be picked.
        let home = home
        let resolved = paths.map { allowed($0, home: home)?.path ?? $0 }
        lock.withLock {
            listed = listed.mapValues { $0.filter { $0.value > now } }.filter { !$0.value.isEmpty }
            var mine = listed[device ?? ""] ?? [:]
            for path in resolved { mine[path] = until }
            if mine.count > maxListedPerDevice {
                for old in mine.sorted(by: { $0.value < $1.value }).prefix(mine.count - maxListedPerDevice) {
                    mine[old.key] = nil
                }
            }
            listed[device ?? ""] = mine
        }
    }

    #if DEBUG
        static func _resetForTesting() {
            lock.withLock {
                listed = [:]
                read = [:]
                placeOpened = [:]
                promptAllowed = []
                awaited = [:]
            }
            homeForTesting = nil
            fullDiskAccessForTesting = nil
            UserDefaults.standard.removeObject(forKey: openedDefaultsKey)
        }

        static func _listedCount(device: String?) -> Int {
            lock.withLock { listed[device ?? ""]?.count ?? 0 }
        }
    #endif
}
