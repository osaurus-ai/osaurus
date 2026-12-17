//
//  FileChangeJournal.swift
//  osaurus
//
//  Durable, git-like file history per chat session. Every mutating tool
//  call is wrapped in a capture that yields one `FileChangeSet` with exact
//  before/after content for each touched path.
//
//  Two capture strategies:
//    - Precise: tools that name their targets (`file_write`, `file_edit`,
//      `file_copy`, `sandbox_write_file`, reverts, ...) snapshot exactly
//      those paths before the call. No tree scan, so any folder size works.
//    - Shadow: opaque tools (`shell_run`, `sandbox_exec`, background jobs)
//      diff a cheap manifest (type + size + mtime) before/after. Pre-images
//      come from a rolling shadow clone of the root that is re-synced to the
//      live tree at every capture start and advanced at every capture end,
//      so each set gets its own exact before bytes. Dependency/build
//      folders and whatever the root's `.gitignore` files exclude are left
//      out of both (see `FileHistoryIgnore.swift`).
//
//  Crash safety: a capture's pre-state is persisted to `pending/` before the
//  tool body runs; captures left behind by a crash are finalized on the next
//  launch against whatever is on disk.
//
//  No silent gaps: when neither strategy can snapshot a root (tree over
//  budget, no parseable targets), `beginCapture` reports it so the caller
//  asks the user before running, and the set is recorded as `untracked`.
//

import CryptoKit
import Foundation
import os

public actor FileChangeJournal {
    public static let shared = FileChangeJournal()

    // MARK: - Types

    struct ManifestEntry: Codable, Equatable, Sendable {
        let type: SandboxChangeEntryType
        let size: Int64
        let mtimeNs: Int64
        let linkTarget: String?
    }

    typealias Manifest = [String: ManifestEntry]

    /// One root a capture observes.
    public struct RootTarget: Sendable, Codable, Hashable {
        public let kind: SandboxWorkspaceRootKind
        /// Sandbox agent name, or the host folder's absolute path.
        public let rootId: String
        /// Root-relative paths the tool will mutate; nil = opaque (shadow).
        public let declaredPaths: [String]?
        /// Precise targets to use when a shadow can't be kept for this root.
        public let fallbackPaths: [String]?

        public init(
            kind: SandboxWorkspaceRootKind,
            rootId: String,
            declaredPaths: [String]? = nil,
            fallbackPaths: [String]? = nil
        ) {
            self.kind = kind
            self.rootId = rootId
            self.declaredPaths = declaredPaths
            self.fallbackPaths = fallbackPaths
        }
    }

    struct PreState: Codable, Sendable {
        let state: FilePathState?
    }

    enum RootMode: String, Codable, Sendable {
        case precise
        case shadow
        case untracked
    }

    struct RootCapture: Codable, Sendable {
        let kind: SandboxWorkspaceRootKind
        let rootId: String
        var mode: RootMode
        /// Precise: declared top-level targets (directories expand).
        var declared: [String]
        /// Precise: root-relative path → pre-state (includes subtrees and
        /// missing ancestors of declared paths).
        var pre: [String: PreState]
        /// Shadow: live manifest at capture start.
        var preManifest: Manifest?
        var untrackedReason: String?
        /// Shadow: the shadow's stored manifest is `preManifest` and stays so
        /// until this capture ends, so the pending record leaves it out.
        var preManifestInShadow: Bool? = nil
        /// Shadow: the ignore files the pre-scan honored, replayed by the
        /// post-scan. Nil on records written before ignore files were read.
        var ignoreFiles: FileHistoryIgnoreFiles? = nil
    }

    struct CaptureRecord: Codable, Sendable {
        let id: UUID
        let sessionId: String
        let toolName: String
        let toolCallId: String?
        let turnId: UUID?
        let origin: FileChangeOrigin
        let revertsSetId: UUID?
        let note: String?
        let createdAt: Date
        var roots: [RootCapture]
        /// Background job key (`agent|pid`) when this capture tracks a job.
        var jobKey: String?
    }

    /// Opaque handle returned by `beginCapture`.
    public struct CaptureToken: Sendable {
        public let setId: UUID
        /// Keep paths separate so the approval UI can localize the whole
        /// warning without parsing a persisted or model-facing diagnostic.
        let untrackedRoots: [String]
        /// The host folders among `untrackedRoots`.
        var untrackedHostFolders: [String] = []
        public var untrackedReasons: [String] { untrackedRoots.map(Self.snapshotReason) }
        public var isFullyTracked: Bool { untrackedRoots.isEmpty }

        fileprivate static func snapshotReason(_ path: String) -> String {
            "\(path) is too large to snapshot"
        }
    }

    // MARK: - Limits

    /// Directory names never tracked by shadow scans: dependency/build
    /// caches whose churn would flood the history, VCS internals, and the
    /// runtime's own scratch dirs. Only names no tool uses for anything
    /// else; generic ones (`build`, `dist`, `target`) are left to the
    /// folder's `.gitignore`, since outside a repo they can be real content.
    static let excludedDirectoryNames: Set<String> = [
        ".venv", "node_modules", "__pycache__", ".cache", ".npm", ".git", ".tmp",
        "Pods", ".build", "DerivedData", ".gradle", ".next", ".tox",
        ".mypy_cache", ".pytest_cache", ".ruff_cache",
    ]
    /// Roots with more entries than this can't keep a shadow.
    static let maxShadowEntries = 50_000
    /// Byte budget for a shadow on a volume that can't APFS-clone into the
    /// store (a physical copy of a huge tree would stall every tool call).
    static let maxCopiedShadowBytes: Int64 = 2 * 1024 * 1024 * 1024
    /// Byte budget for a host-folder shadow EVEN on APFS. Cloning an entire
    /// large host directory (such as `~/Downloads`) into `~/.osaurus/file-history/shadows`
    /// pins disk blocks for deleted files and retains private files in a hidden
    /// directory. Folders above this cap skip whole-folder shadowing and fall
    /// back to targeted per-file snapshotting.
    static let maxHostShadowBytes: Int64 = 256 * 1024 * 1024
    /// Directory targets of a precise capture expand to at most this many
    /// entries; beyond it the root falls back to a shadow scan.
    static let maxPreciseEntries = 5_000

    // MARK: - State

    let database: FileHistoryDatabase
    /// Pre-sync chat-history database whose file-change rows are copied once.
    private let legacyDatabase: ChatHistoryDatabase?
    /// The shared journal opens its databases on first use; tests hand in open ones.
    private let opensDatabaseOnDemand: Bool
    private var lastOpenAttempt: Date?
    let storeRoot: URL
    public nonisolated let objects: FileObjectStore
    private let hostRootProvider: @Sendable (String, SandboxWorkspaceRootKind) -> URL
    let ownershipRepairEnabled: Bool
    /// Entry cap for a shadow-tracked root (lowered in tests).
    let shadowEntryLimit: Int
    /// Byte cap for host-folder shadows even on APFS (lowered in tests).
    let hostShadowByteLimit: Int64
    /// Whether agent file-history capture is enabled.
    private let isEnabledProvider: @Sendable () -> Bool
    private let legacyBaselinesRoot: URL?

    /// sessionId → sets (oldest first). The DB is the durable mirror.
    var cache: [String: [FileChangeSet]] = [:]
    var loadedSessions: Set<String> = []
    private var sessionLastUse: [String: UInt64] = [:]
    private var sessionUseClock: UInt64 = 0
    /// Writes deferred while the file-history DB is closed.
    var pendingUpserts: [UUID: FileChangeSet] = [:]
    var pendingDeletes: Set<UUID> = []
    private var active: [UUID: CaptureRecord] = [:]
    private var jobCaptures: [String: UUID] = [:]
    private var shadowManifests: [String: Manifest] = [:]
    private var shadowKeys: [String: String] = [:]
    /// Shadow key → captures currently relying on that shadow's bytes. The
    /// tree is only re-synced to the live root when this drops to zero, so
    /// an overlapping capture (background job, parallel tool call, second
    /// chat on the same folder) can't overwrite another's pre-images.
    private var shadowUsers: [String: Int] = [:]
    /// Session → paths whose earliest sets were trimmed by retention, so a
    /// file-scope revert no longer reaches "before this chat". Loaded from
    /// `truncated.json` on first use.
    var truncatedPathsCache: [String: Set<FilePathKey>]?
    /// Shadows idle longer than this are dropped even when their root still
    /// has history (they hold full copies of the root, `.env` included).
    static let maxShadowIdleDays = 14
    /// Shadow key → path → outcome another capture recorded while this
    /// shadow was shared. A long-lived opaque capture (background job)
    /// would otherwise re-attribute those writes to itself and undo them
    /// on revert. Cleared when the shadow stops being shared.
    private var settledWhileShared: [String: [String: (at: Date, after: String?)]] = [:]
    private var recovered = false
    private var legacyImported = false

    static let log = Logger(subsystem: "ai.osaurus", category: "file-history")

    private static let sharedEnabledLock = OSAllocatedUnfairLock(initialState: true)

    /// Mirror of `ChatConfiguration.fileHistoryRetention.enabled` readable from
    /// actor-isolated capture code without hopping onto the main actor.
    public nonisolated static func setSharedEnabled(_ enabled: Bool) {
        sharedEnabledLock.withLock { $0 = enabled }
    }

    nonisolated static var isSharedEnabled: Bool {
        sharedEnabledLock.withLock { $0 }
    }

    // MARK: - Init

    public init() {
        self.database = FileHistoryDatabase.shared
        self.legacyDatabase = ChatHistoryDatabase.shared
        self.opensDatabaseOnDemand = true
        self.storeRoot = OsaurusPaths.fileHistory()
        self.objects = FileObjectStore(root: storeRoot)
        self.hostRootProvider = { rootId, kind in kind.hostURL(agentName: rootId) }
        self.ownershipRepairEnabled = true
        self.shadowEntryLimit = Self.maxShadowEntries
        self.hostShadowByteLimit = Self.maxHostShadowBytes
        self.isEnabledProvider = { Self.isSharedEnabled }
        self.legacyBaselinesRoot = OsaurusPaths.root().appendingPathComponent(
            "sandbox-baselines", isDirectory: true)
    }

    /// Test entry point: isolated DB, store, and workspace roots.
    init(
        database: FileHistoryDatabase,
        legacyDatabase: ChatHistoryDatabase? = nil,
        storeRoot: URL,
        hostRootProvider: @escaping @Sendable (String, SandboxWorkspaceRootKind) -> URL,
        legacyBaselinesRoot: URL? = nil,
        ownershipRepairEnabled: Bool = false,
        shadowEntryLimit: Int = FileChangeJournal.maxShadowEntries,
        hostShadowByteLimit: Int64 = FileChangeJournal.maxHostShadowBytes,
        isEnabledProvider: @escaping @Sendable () -> Bool = { true }
    ) {
        self.database = database
        self.legacyDatabase = legacyDatabase
        self.opensDatabaseOnDemand = false
        self.storeRoot = storeRoot
        self.objects = FileObjectStore(root: storeRoot)
        self.hostRootProvider = hostRootProvider
        self.legacyBaselinesRoot = legacyBaselinesRoot
        self.ownershipRepairEnabled = ownershipRepairEnabled
        self.shadowEntryLimit = shadowEntryLimit
        self.hostShadowByteLimit = hostShadowByteLimit
        self.isEnabledProvider = isEnabledProvider
    }

    func hostRoot(_ kind: SandboxWorkspaceRootKind, _ rootId: String) -> URL {
        hostRootProvider(rootId, kind)
    }

    func url(for key: FilePathKey) -> URL {
        hostRoot(key.rootKind, key.rootId).appendingPathComponent(key.path)
    }

    // MARK: - Capture

    /// Snapshot every target root before a mutating call runs.
    public func beginCapture(
        sessionId: String,
        toolName: String,
        toolCallId: String? = nil,
        turnId: UUID? = nil,
        origin: FileChangeOrigin = .agent,
        revertsSetId: UUID? = nil,
        note: String? = nil,
        targets: [RootTarget]
    ) -> CaptureToken {
        ensureRecovered()
        if origin == .agent, !isEnabledProvider() {
            return CaptureToken(setId: UUID(), untrackedRoots: [])
        }
        var roots: [RootCapture] = []
        var untrackedRoots: [String] = []
        var untrackedHostFolders: [String] = []
        for target in Self.dedupe(targets) {
            let capture = prepareRoot(target)
            if capture.mode == .untracked {
                untrackedRoots.append(target.kind.containerPrefix(agentName: target.rootId))
                if target.kind == .hostFolder { untrackedHostFolders.append(target.rootId) }
            }
            roots.append(capture)
        }
        let record = CaptureRecord(
            id: UUID(),
            sessionId: sessionId,
            toolName: toolName,
            toolCallId: toolCallId,
            turnId: turnId,
            origin: origin,
            revertsSetId: revertsSetId,
            note: note,
            createdAt: Date(),
            roots: roots,
            jobKey: nil
        )
        active[record.id] = record
        persistPending(record)
        // The panel pauses reverts while an agent capture is in flight.
        if origin != .userRevert { notify(sessionId) }
        return CaptureToken(
            setId: record.id, untrackedRoots: untrackedRoots, untrackedHostFolders: untrackedHostFolders)
    }

    /// Drop a capture without recording anything (the call never ran).
    public func abandonCapture(_ token: CaptureToken) {
        guard let record = active.removeValue(forKey: token.setId) else { return }
        for root in record.roots where root.mode == .shadow {
            releaseShadow(kind: root.kind, rootId: root.rootId, post: nil)
        }
        removePending(record)
        if record.origin != .userRevert { notify(record.sessionId) }
    }

    /// Diff every captured root after the call and record the set. Returns
    /// nil when the call changed nothing observable.
    @discardableResult
    public func endCapture(_ token: CaptureToken) async -> FileChangeSet? {
        guard let record = active.removeValue(forKey: token.setId) else { return nil }
        let set = finalize(record)
        // Record first, then drop the write-ahead file: a crash in between
        // leaves a pending record that recovery finalizes again, which is
        // harmless because `recordSet` upserts by id. The other order would
        // lose the set (and let GC take its blobs).
        if let set { recordSet(set) }
        // While the DB is closed the set exists only in memory; keep the
        // write-ahead file until `flushPending` lands it.
        if set == nil || pendingUpserts[record.id] == nil { removePending(record) }
        if let set, set.origin == .userRevert { await repairOwnership(for: set.entries) }
        // A no-op call still ends the "running" state the panel shows.
        if set == nil { notify(record.sessionId) }
        return set
    }

    private static func dedupe(_ targets: [RootTarget]) -> [RootTarget] {
        var merged: [String: RootTarget] = [:]
        var order: [String] = []
        for t in targets {
            let key = t.kind.rawValue + "|" + t.rootId
            if let existing = merged[key] {
                // Opaque wins over precise: one shadow covers everything.
                let declared: [String]? =
                    (existing.declaredPaths == nil || t.declaredPaths == nil)
                    ? nil : (existing.declaredPaths ?? []) + (t.declaredPaths ?? [])
                merged[key] = RootTarget(
                    kind: t.kind, rootId: t.rootId, declaredPaths: declared,
                    fallbackPaths: existing.fallbackPaths ?? t.fallbackPaths)
            } else {
                merged[key] = t
                order.append(key)
            }
        }
        return order.compactMap { merged[$0] }
    }

    private func prepareRoot(_ target: RootTarget) -> RootCapture {
        var capture = RootCapture(
            kind: target.kind, rootId: target.rootId, mode: .precise, declared: [], pre: [:],
            preManifest: nil, untrackedReason: nil)
        if let declared = target.declaredPaths,
            let pre = preciseSnapshot(kind: target.kind, rootId: target.rootId, paths: declared)
        {
            capture.declared = declared
            capture.pre = pre
            return capture
        }
        if let (manifest, ignoreFiles, stored) = prepareShadow(kind: target.kind, rootId: target.rootId) {
            capture.mode = .shadow
            capture.preManifest = manifest
            capture.preManifestInShadow = stored
            capture.ignoreFiles = ignoreFiles
            let key = shadowKey(target.kind, target.rootId)
            shadowUsers[key, default: 0] += 1
            return capture
        }
        if let fallback = target.fallbackPaths,
            let pre = preciseSnapshot(kind: target.kind, rootId: target.rootId, paths: fallback)
        {
            capture.declared = fallback
            capture.pre = pre
            return capture
        }
        capture.mode = .untracked
        capture.untrackedReason = CaptureToken.snapshotReason(target.kind.containerPrefix(agentName: target.rootId))
        return capture
    }

    // MARK: Precise snapshots

    /// Pre-state for declared paths: each path, its subtree when it is a
    /// directory, and every missing ancestor (so created parents are
    /// recorded and removed on revert). Nil when a subtree is too large.
    private func preciseSnapshot(
        kind: SandboxWorkspaceRootKind, rootId: String, paths: [String]
    ) -> [String: PreState]? {
        let root = hostRoot(kind, rootId)
        var pre: [String: PreState] = [:]
        var budget = Self.maxPreciseEntries
        for raw in paths {
            let rel = Self.normalize(raw)
            guard !rel.isEmpty else { return nil }
            // Missing ancestors.
            var ancestor = (rel as NSString).deletingLastPathComponent
            while !ancestor.isEmpty, ancestor != "/", ancestor != "." {
                if pre[ancestor] == nil {
                    let url = root.appendingPathComponent(ancestor)
                    if FileManager.default.fileExists(atPath: url.path) { break }
                    pre[ancestor] = PreState(state: nil)
                }
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
            guard
                let expanded = expandSubtree(root: root, rel: rel, budget: &budget)
            else { return nil }
            for path in expanded where pre[path] == nil {
                pre[path] = PreState(state: objects.captureState(at: root.appendingPathComponent(path)))
            }
            if pre[rel] == nil { pre[rel] = PreState(state: nil) }
        }
        return pre
    }

    /// `rel` plus every descendant when it is a real directory (never
    /// following links). Nil when the budget is exhausted.
    private func expandSubtree(root: URL, rel: String, budget: inout Int) -> [String]? {
        let fm = FileManager.default
        let url = root.appendingPathComponent(rel)
        var result = [rel]
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
            (attrs[.type] as? FileAttributeType) == .typeDirectory
        else { return result }
        guard let enumerator = fm.enumerator(atPath: url.path) else { return result }
        while let child = enumerator.nextObject() as? String {
            budget -= 1
            if budget < 0 { return nil }
            result.append(rel + "/" + child)
        }
        return result
    }

    /// Root-relative form of a declared path; empty when it could escape
    /// the root (callers treat that as "can't capture precisely").
    static func normalize(_ path: String) -> String {
        var p = path
        while p.hasPrefix("./") { p.removeFirst(2) }
        while p.hasPrefix("/") { p.removeFirst() }
        while p.hasSuffix("/") { p.removeLast() }
        if p.split(separator: "/").contains("..") { return "" }
        return p
    }

    // MARK: Finalize

    private func finalize(_ record: CaptureRecord) -> FileChangeSet? {
        var entries: [FileChangeEntry] = []
        var untracked: [String] = []
        for capture in record.roots {
            switch capture.mode {
            case .precise:
                entries += preciseEntries(capture, record: record, ordinalBase: entries.count)
            case .shadow:
                entries += shadowEntries(capture, record: record, ordinalBase: entries.count)
            case .untracked:
                if let reason = capture.untrackedReason { untracked.append(reason) }
            }
        }
        guard !entries.isEmpty || !untracked.isEmpty else { return nil }
        Self.detectRenames(&entries)
        var note = record.note
        var status: FileChangeSetStatus = .applied
        if !untracked.isEmpty {
            status = entries.isEmpty ? .untracked : .applied
            let line = "Not tracked: " + untracked.joined(separator: "; ")
            note = note.map { $0 + " · " + line } ?? line
        }
        return FileChangeSet(
            id: record.id,
            sessionId: record.sessionId,
            toolName: record.toolName,
            toolCallId: record.toolCallId,
            turnId: record.turnId,
            origin: record.origin,
            status: status,
            revertsSetId: record.revertsSetId,
            note: note,
            createdAt: record.createdAt,
            entries: entries
        )
    }

    private func preciseEntries(
        _ capture: RootCapture, record: CaptureRecord, ordinalBase: Int
    ) -> [FileChangeEntry] {
        let root = hostRoot(capture.kind, capture.rootId)
        var paths = Set(capture.pre.keys)
        // Declared directories may have gained descendants.
        var budget = Self.maxPreciseEntries * 4
        for rel in capture.declared.map(Self.normalize) {
            if let expanded = expandSubtree(root: root, rel: rel, budget: &budget) {
                paths.formUnion(expanded)
            }
        }
        var entries: [FileChangeEntry] = []
        for rel in paths.sorted() {
            let before = capture.pre[rel]?.state ?? nil
            let url = root.appendingPathComponent(rel)
            let live = objects.liveSignature(at: url)
            if Self.sameContent(before, live) { continue }
            let after = live == nil ? nil : objects.captureState(at: url)
            guard let entry = makeEntry(
                record: record, kind: capture.kind, rootId: capture.rootId, path: rel,
                before: before, after: after, ordinal: ordinalBase + entries.count)
            else { continue }
            entries.append(entry)
        }
        noteSettled(entries, kind: capture.kind, rootId: capture.rootId)
        return entries
    }

    /// Remember outcomes recorded while this root's shadow is shared with
    /// another (still running) capture, so that capture doesn't claim them.
    private func noteSettled(_ entries: [FileChangeEntry], kind: SandboxWorkspaceRootKind, rootId: String) {
        let key = shadowKey(kind, rootId)
        guard (shadowUsers[key] ?? 0) > 0, !entries.isEmpty else { return }
        let now = Date()
        for entry in entries {
            settledWhileShared[key, default: [:]][entry.path] = (now, entry.after?.signature)
        }
    }

    /// True when another capture already recorded `live` as the outcome for
    /// `rel` after this capture began: the write belongs to that set.
    private func settledByAnotherCapture(
        key: String, rel: String, live: FilePathState?, since: Date
    ) -> Bool {
        guard let settled = settledWhileShared[key]?[rel], settled.at > since else { return false }
        return settled.after == live?.signature
    }

    private func shadowEntries(
        _ capture: RootCapture, record: CaptureRecord, ordinalBase: Int
    ) -> [FileChangeEntry] {
        guard let pre = capture.preManifest else { return [] }
        let root = hostRoot(capture.kind, capture.rootId)
        let post = scan(root: root, pinned: capture.ignoreFiles ?? FileHistoryIgnoreFiles())?.manifest
        defer { releaseShadow(kind: capture.kind, rootId: capture.rootId, post: post) }
        guard let post else {
            Self.log.warning("post-scan exceeded budget for \(capture.kind.rawValue, privacy: .public)")
            return []
        }
        let touched = Self.touchedPaths(pre: pre, post: post)
        guard !touched.isEmpty else { return [] }
        let shadow = shadowTree(capture.kind, capture.rootId)
        let key = shadowKey(capture.kind, capture.rootId)
        var entries: [FileChangeEntry] = []
        for rel in touched.sorted() {
            let before = objects.captureState(at: shadow.appendingPathComponent(rel))
            let liveURL = root.appendingPathComponent(rel)
            let live = objects.liveSignature(at: liveURL)
            if settledByAnotherCapture(key: key, rel: rel, live: live, since: record.createdAt) { continue }
            if !Self.sameContent(before, live) {
                let after = live == nil ? nil : objects.captureState(at: liveURL)
                if let entry = makeEntry(
                    record: record, kind: capture.kind, rootId: capture.rootId, path: rel,
                    before: before, after: after, ordinal: ordinalBase + entries.count)
                {
                    entries.append(entry)
                }
            }
        }
        noteSettled(entries, kind: capture.kind, rootId: capture.rootId)
        return entries
    }

    /// One capture stopped using this root's shadow. When it was the last,
    /// bring the tree and its manifest in line with the live root (`post`,
    /// or a fresh scan) so the next capture starts from exact bytes.
    private func releaseShadow(kind: SandboxWorkspaceRootKind, rootId: String, post: Manifest?) {
        let key = shadowKey(kind, rootId)
        let remaining = max(0, (shadowUsers[key] ?? 0) - 1)
        shadowUsers[key] = remaining
        guard remaining == 0 else { return }
        settledWhileShared[key] = nil
        guard let live = post ?? scanManifest(root: hostRoot(kind, rootId)) else { return }
        let stored = shadowManifests[key] ?? loadShadowManifest(kind: kind, rootId: rootId)
        let drift = Self.touchedPaths(pre: stored ?? [:], post: live)
        if !drift.isEmpty { syncShadow(kind: kind, rootId: rootId, paths: drift, live: live) }
        if stored == nil || !drift.isEmpty || !touchShadowManifest(kind: kind, rootId: rootId) {
            storeShadowManifest(live, kind: kind, rootId: rootId)
        }
    }

    private func makeEntry(
        record: CaptureRecord,
        kind: SandboxWorkspaceRootKind,
        rootId: String,
        path: String,
        before: FilePathState?,
        after: FilePathState?,
        ordinal: Int
    ) -> FileChangeEntry? {
        // Directory mtime churn is not a change.
        if before?.type == .directory, after?.type == .directory { return nil }
        let entryKind: FileChangeEntryKind =
            before == nil ? .created : (after == nil ? .deleted : .modified)
        return FileChangeEntry(
            setId: record.id,
            sessionId: record.sessionId,
            rootKind: kind,
            rootId: rootId,
            path: path,
            kind: entryKind,
            before: before,
            after: after,
            ordinal: ordinal
        )
    }

    static func sameContent(_ a: FilePathState?, _ b: FilePathState?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.type == b.type && a.signature == b.signature && (a.mode ?? 0) == (b.mode ?? 0)
    }

    /// Mark a create carrying exactly the bytes a delete in the same set
    /// removed as a rename (display only; revert still handles both rows).
    static func detectRenames(_ entries: inout [FileChangeEntry]) {
        var deletedBySig: [String: String] = [:]
        for e in entries where e.kind == .deleted {
            if let sig = e.before?.signature, e.before?.type == .file { deletedBySig[sig] = e.path }
        }
        guard !deletedBySig.isEmpty else { return }
        for i in entries.indices where entries[i].kind == .created {
            if let sig = entries[i].after?.signature, let from = deletedBySig[sig] {
                entries[i].fromPath = from
            }
        }
    }

    // MARK: - Background jobs

    /// Start tracking a background job whose writes land after its
    /// launching call returned. Finalized on job exit or next launch.
    public func beginBackgroundJob(
        sessionId: String, agentName: String, pid: String, toolName: String
    ) {
        let token = beginCapture(
            sessionId: sessionId,
            toolName: toolName,
            origin: .externalJob,
            targets: SandboxWorkspaceRootKind.sandboxRoots.map {
                RootTarget(kind: $0, rootId: agentName)
            }
        )
        let key = Self.jobKey(agentName: agentName, pid: pid)
        jobCaptures[key] = token.setId
        active[token.setId]?.jobKey = key
        if let record = active[token.setId] { persistPending(record) }
        notify(sessionId)
    }

    public func finalizeBackgroundJob(agentName: String, pid: String) async {
        ensureRecovered()
        let key = Self.jobKey(agentName: agentName, pid: pid)
        guard let id = jobCaptures.removeValue(forKey: key), let record = active[id] else { return }
        _ = await endCapture(CaptureToken(setId: id, untrackedRoots: []))
        notify(record.sessionId)
    }

    /// Any capture (foreground tool call or background job) in flight for
    /// this chat.
    public func hasActiveCaptures(sessionId: String) -> Bool {
        ensureRecovered()
        return active.values.contains { $0.sessionId == sessionId }
    }

    /// Forget in-flight captures of a purged chat without recording them.
    /// Shadows they held are released (and re-synced) as usual.
    func dropActiveCaptures(sessionId: String) {
        for (id, record) in active where record.sessionId == sessionId {
            active[id] = nil
            if let key = record.jobKey { jobCaptures[key] = nil }
            for root in record.roots where root.mode == .shadow {
                releaseShadow(kind: root.kind, rootId: root.rootId, post: nil)
            }
            removePending(record)
        }
    }

    public func hasActiveBackgroundJobs(sessionId: String) -> Bool {
        ensureRecovered()
        return active.values.contains { $0.sessionId == sessionId && $0.jobKey != nil }
    }

    private static func jobKey(agentName: String, pid: String) -> String { "\(agentName)|\(pid)" }

    // MARK: - Shadow trees

    /// Bytes held by shadow clones (logical size; APFS clones share blocks
    /// with the live root until either side changes).
    func shadowBytes() -> Int64 {
        let base = storeRoot.appendingPathComponent("shadows", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(atPath: base.path) else { return 0 }
        var total: Int64 = 0
        while enumerator.nextObject() != nil {
            if enumerator.fileAttributes?[.type] as? FileAttributeType == .typeRegular,
                let size = enumerator.fileAttributes?[.size] as? NSNumber
            {
                total += size.int64Value
            }
        }
        return total
    }

    /// Drop shadow clones that no capture is using and that either belong
    /// to a root with no remaining history or have sat idle for
    /// `maxShadowIdleDays`. When `dropAllUnused` is true, drops every shadow
    /// not held by an active capture (used when file history is disabled,
    /// cleared, or over its size cap). A pruned shadow is simply re-cloned on
    /// the root's next opaque capture.
    func pruneShadows(now: Date = Date(), dropAllUnused: Bool = false) {
        let fm = FileManager.default
        let base = storeRoot.appendingPathComponent("shadows", isDirectory: true)
        guard let names = try? fm.contentsOfDirectory(atPath: base.path) else { return }
        var inUse: Set<String> = []
        for record in active.values {
            for root in record.roots { inUse.insert(shadowKey(root.kind, root.rootId)) }
        }
        for (key, users) in shadowUsers where users > 0 { inUse.insert(key) }
        if dropAllUnused {
            for name in names where !inUse.contains(name) {
                let dir = base.appendingPathComponent(name, isDirectory: true)
                try? fm.removeItem(at: dir)
                shadowManifests[name] = nil
            }
            return
        }
        var referenced: Set<String> = []
        if database.isOpen {
            do {
                for root in try database.fileChangeReferencedRoots() {
                    referenced.insert(shadowKey(root.kind, root.rootId))
                }
            } catch {
                Self.log.error("shadow prune skipped: root query failed: \(error.localizedDescription, privacy: .public)")
                return
            }
        } else {
            return
        }
        for set in pendingUpserts.values {
            for entry in set.entries { referenced.insert(shadowKey(entry.pathKey.rootKind, entry.pathKey.rootId)) }
        }
        let idleCutoff = now.addingTimeInterval(-Double(Self.maxShadowIdleDays) * 86_400)
        for name in names where !inUse.contains(name) {
            let dir = base.appendingPathComponent(name, isDirectory: true)
            let manifest = dir.appendingPathComponent("manifest.json")
            let lastUsed = (try? fm.attributesOfItem(atPath: manifest.path))?[.modificationDate] as? Date
            let idle = lastUsed.map { $0 < idleCutoff } ?? true
            guard !referenced.contains(name) || idle else { continue }
            try? fm.removeItem(at: dir)
            shadowManifests[name] = nil
        }
    }

    func shadowKey(_ kind: SandboxWorkspaceRootKind, _ rootId: String) -> String {
        let cacheKey = kind.rawValue + "\0" + rootId
        if let key = shadowKeys[cacheKey] { return key }
        let digest = SHA256.hash(data: Data(rootId.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined().prefix(16)
        let key = "\(kind.rawValue)-\(hex)"
        shadowKeys[cacheKey] = key
        return key
    }

    private func shadowBase(_ kind: SandboxWorkspaceRootKind, _ rootId: String) -> URL {
        storeRoot.appendingPathComponent("shadows", isDirectory: true)
            .appendingPathComponent(shadowKey(kind, rootId), isDirectory: true)
    }

    private func shadowTree(_ kind: SandboxWorkspaceRootKind, _ rootId: String) -> URL {
        shadowBase(kind, rootId).appendingPathComponent("tree", isDirectory: true)
    }

    private func shadowManifestURL(_ kind: SandboxWorkspaceRootKind, _ rootId: String) -> URL {
        shadowBase(kind, rootId).appendingPathComponent("manifest.json")
    }

    /// Bring the shadow in line with the live root and return the live
    /// manifest (the capture's pre-state), the ignore files it honored, and
    /// whether the shadow's stored manifest now holds it. Nil when over
    /// budget.
    private func prepareShadow(
        kind: SandboxWorkspaceRootKind, rootId: String
    ) -> (manifest: Manifest, ignoreFiles: FileHistoryIgnoreFiles, stored: Bool)? {
        let live = hostRoot(kind, rootId)
        guard let (manifest, ignoreFiles) = scan(root: live, pinned: nil) else { return nil }
        let bytes = manifest.values.reduce(Int64(0)) { $0 + $1.size }
        if kind == .hostFolder, bytes > hostShadowByteLimit {
            Self.log.warning(
                "no shadow for host folder: \(bytes) bytes exceeds \(self.hostShadowByteLimit)-byte host shadow cap"
            )
            return nil
        }
        if bytes > Self.maxCopiedShadowBytes,
            !FileObjectStore.canClone(from: live, to: storeRoot)
        {
            Self.log.warning(
                "no shadow for \(kind.rawValue, privacy: .public): \(bytes) bytes on a non-clone volume")
            return nil
        }
        let key = shadowKey(kind, rootId)
        let tree = shadowTree(kind, rootId)
        let fm = FileManager.default
        let last = shadowManifests[key] ?? loadShadowManifest(kind: kind, rootId: rootId)
        if let last, fm.fileExists(atPath: tree.path) {
            if (shadowUsers[key] ?? 0) > 0 {
                // Another capture is reading this shadow's bytes: leave the
                // tree (and its manifest) alone. Files this capture touches
                // that nobody else changed still have exact pre-images; the
                // tree catches up when the last capture ends.
                return (manifest, ignoreFiles, false)
            }
            let drift = Self.touchedPaths(pre: last, post: manifest)
            if drift.isEmpty, touchShadowManifest(kind: kind, rootId: rootId) {
                return (manifest, ignoreFiles, true)
            }
            if !drift.isEmpty { syncShadow(kind: kind, rootId: rootId, paths: drift, live: manifest) }
        } else {
            do {
                try? fm.removeItem(at: tree)
                try fm.createDirectory(
                    at: tree.deletingLastPathComponent(), withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                try Self.cloneTree(from: live, to: tree, manifest: manifest)
            } catch {
                try? fm.removeItem(at: tree)
                Self.log.error("shadow clone failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        return (manifest, ignoreFiles, storeShadowManifest(manifest, kind: kind, rootId: rootId))
    }

    /// Make the shadow match the live root for `paths`. Parents first for
    /// creation; a removed directory takes its (also-touched) children.
    /// A path missing from `live` (the scan's manifest) is dropped from the
    /// shadow even when it is still on disk: it is now excluded or ignored.
    private func syncShadow(
        kind: SandboxWorkspaceRootKind, rootId: String, paths: Set<String>, live manifest: Manifest
    ) {
        let fm = FileManager.default
        let live = hostRoot(kind, rootId)
        let tree = shadowTree(kind, rootId)
        for rel in paths.sorted(by: { Self.depth($0) < Self.depth($1) }) {
            let src = live.appendingPathComponent(rel)
            let dst = tree.appendingPathComponent(rel)
            let srcType =
                manifest[rel] == nil
                ? nil : (try? fm.attributesOfItem(atPath: src.path))?[.type] as? FileAttributeType
            let dstType = (try? fm.attributesOfItem(atPath: dst.path))?[.type] as? FileAttributeType
            if srcType == .typeDirectory {
                if dstType != nil, dstType != .typeDirectory { try? fm.removeItem(at: dst) }
                try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
                continue
            }
            if dstType != nil { try? fm.removeItem(at: dst) }
            guard srcType != nil else { continue }
            try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try FileObjectStore.cloneOrCopy(from: src, to: dst)
            } catch {
                Self.log.error("shadow sync failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    @discardableResult
    private func storeShadowManifest(_ manifest: Manifest, kind: SandboxWorkspaceRootKind, rootId: String) -> Bool {
        shadowManifests[shadowKey(kind, rootId)] = manifest
        let url = shadowManifestURL(kind, rootId)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(manifest), (try? data.write(to: url, options: .atomic)) != nil
        else {
            // A stale file must not pass for this manifest later.
            try? FileManager.default.removeItem(at: url)
            return false
        }
        return true
    }

    /// The stored manifest already matches: mark it used now instead of
    /// rewriting it (`pruneShadows` reads its date as last use). False when
    /// the stored file is gone.
    private func touchShadowManifest(kind: SandboxWorkspaceRootKind, rootId: String) -> Bool {
        (try? FileManager.default.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: shadowManifestURL(kind, rootId).path)) != nil
    }

    private func loadShadowManifest(kind: SandboxWorkspaceRootKind, rootId: String) -> Manifest? {
        guard let data = try? Data(contentsOf: shadowManifestURL(kind, rootId)),
            let manifest = try? JSONDecoder().decode(Manifest.self, from: data)
        else { return nil }
        shadowManifests[shadowKey(kind, rootId)] = manifest
        return manifest
    }

    /// Clone exactly the entries of `manifest` (the scan that decided what
    /// is excluded or ignored) from `src` into `dest`.
    static func cloneTree(from src: URL, to dest: URL, manifest: Manifest) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        // Sorted, a directory comes before everything under it.
        for rel in manifest.keys.sorted() {
            let target = dest.appendingPathComponent(rel)
            if manifest[rel]?.type == .directory {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
            } else {
                try FileObjectStore.cloneOrCopy(from: src.appendingPathComponent(rel), to: target)
            }
        }
    }

    /// Cheap full-tree manifest honoring the root's ignore files. Nil when
    /// the tree exceeds the entry cap.
    func scanManifest(root: URL) -> Manifest? {
        scan(root: root, pinned: nil)?.manifest
    }

    /// Full-tree manifest of what a shadow tracks: everything but built-in
    /// excluded names and paths the ignore files exclude (`pinned` replays
    /// an earlier scan's ignore files; nil reads them from the tree). Nil
    /// when the tree exceeds the entry cap.
    ///
    /// Walks with `fts` and reads `stat` directly: every opaque tool call
    /// scans its roots twice, and a `FileManager` enumerator builds an
    /// attribute dictionary per entry. Entries must stay identical to the
    /// `FileManager` attributes earlier launches stored in shadow manifests,
    /// or every file would look changed once.
    func scan(
        root: URL, pinned: FileHistoryIgnoreFiles?
    ) -> (manifest: Manifest, ignoreFiles: FileHistoryIgnoreFiles)? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            return ([:], pinned ?? FileHistoryIgnoreFiles())
        }
        let rootPath = root.path
        let stream: UnsafeMutablePointer<FTS>? = rootPath.withCString { path in
            guard let copy = strdup(path) else { return nil }
            defer { free(copy) }
            var argv: [UnsafeMutablePointer<CChar>?] = [copy, nil]
            return fts_open(&argv, FTS_PHYSICAL | FTS_COMFOLLOW | FTS_NOCHDIR, nil)
        }
        guard let stream else { return ([:], pinned ?? FileHistoryIgnoreFiles()) }
        defer { fts_close(stream) }
        let rootLength = rootPath.utf8.count
        var manifest: Manifest = [:]
        var ignore = FileHistoryIgnoreWalk(rootPath: rootPath, pinned: pinned)
        while let entry = fts_read(stream) {
            let info = Int32(entry.pointee.fts_info)
            let level = Int(entry.pointee.fts_level)
            guard level > 0, info != FTS_DP else { continue }
            guard let full = entry.pointee.fts_path, Int(entry.pointee.fts_pathlen) > rootLength + 1
            else { continue }
            let rel = String(cString: full + rootLength + 1)
            let isDirectory = info == FTS_D || info == FTS_DC || info == FTS_DNR
            // Descendants of an excluded or ignored directory are never
            // visited, so only the entry itself can exclude it.
            let name = rel.lastIndex(of: "/").map { rel[rel.index(after: $0)...] } ?? rel[...]
            if Self.isExcludedEntry(name: name, level: level)
                || ignore.isIgnored(rel, level: level, isDirectory: isDirectory)
            {
                if isDirectory { fts_set(stream, entry, FTS_SKIP) }
                continue
            }
            if info == FTS_SL || info == FTS_SLNONE {
                let target = (try? fm.destinationOfSymbolicLink(atPath: rootPath + "/" + rel)) ?? ""
                manifest[rel] = ManifestEntry(type: .symlink, size: 0, mtimeNs: 0, linkTarget: target)
            } else if isDirectory {
                manifest[rel] = ManifestEntry(type: .directory, size: 0, mtimeNs: 0, linkTarget: nil)
                ignore.enter(directory: rel, level: level)
            } else if info == FTS_NS || info == FTS_ERR || entry.pointee.fts_statp == nil {
                manifest[rel] = ManifestEntry(type: .file, size: 0, mtimeNs: 0, linkTarget: nil)
            } else {
                let st = entry.pointee.fts_statp.pointee
                // Same rounding as `FileAttributeKey.modificationDate`.
                let mtime = Date(
                    timeIntervalSinceReferenceDate: TimeInterval(
                        st.st_mtimespec.tv_sec - Int(Date.timeIntervalBetween1970AndReferenceDate))
                        + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000
                ).timeIntervalSince1970
                let mode = Int64(st.st_mode & 0o7777)
                // Mode is folded into the mtime field so a chmod registers.
                manifest[rel] = ManifestEntry(
                    type: .file, size: Int64(st.st_size), mtimeNs: Int64(mtime * 1_000_000_000) &+ mode,
                    linkTarget: nil)
            }
            if manifest.count > shadowEntryLimit { return nil }
        }
        return (manifest, ignore.files)
    }

    /// Whether a built-in rule excludes an entry whose ancestors were
    /// already checked.
    static func isExcludedEntry(name: Substring, level: Int) -> Bool {
        if excludedDirectoryNames.contains(String(name)) { return true }
        // Top-level background-job logs are runtime-owned, not user content.
        return level == 1 && name.hasPrefix("bg-") && name.hasSuffix(".log")
    }

    static func touchedPaths(pre: Manifest, post: Manifest) -> Set<String> {
        var touched: Set<String> = []
        for (path, entry) in post where pre[path] != entry { touched.insert(path) }
        for path in pre.keys where post[path] == nil { touched.insert(path) }
        return touched
    }

    static func depth(_ path: String) -> Int {
        path.reduce(into: 0) { if $1 == "/" { $0 += 1 } }
    }

    // MARK: - Pending persistence / recovery

    private var pendingDir: URL { storeRoot.appendingPathComponent("pending", isDirectory: true) }

    private func persistPending(_ record: CaptureRecord) {
        do {
            try FileManager.default.createDirectory(
                at: pendingDir, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            var persisted = record
            for index in persisted.roots.indices where persisted.roots[index].preManifestInShadow == true {
                persisted.roots[index].preManifest = nil
            }
            let data = try JSONEncoder().encode(persisted)
            try data.write(to: pendingDir.appendingPathComponent("\(record.id.uuidString).json"), options: .atomic)
        } catch {
            Self.log.error("pending persist failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func removePending(_ record: CaptureRecord) {
        removePending(id: record.id)
    }

    func removePending(id: UUID) {
        try? FileManager.default.removeItem(
            at: pendingDir.appendingPathComponent("\(id.uuidString).json"))
    }

    /// Captures on disk at first use belong to a previous run that died
    /// mid-call (or a job whose VM died with the app): diff them now.
    func ensureRecovered() {
        openDatabaseIfNeeded()
        importLegacyIfNeeded()
        guard !recovered else { return }
        recovered = true
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: pendingDir, includingPropertiesForKeys: nil)
        else { return }
        var records: [UUID: CaptureRecord] = [:]
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                var record = try? JSONDecoder().decode(CaptureRecord.self, from: data)
            else { continue }
            // Read every stored pre-manifest before finalizing any record:
            // finalizing re-syncs the shadow and replaces its manifest.
            for index in record.roots.indices
            where record.roots[index].preManifestInShadow == true && record.roots[index].preManifest == nil {
                let root = record.roots[index]
                record.roots[index].preManifest = loadShadowManifest(kind: root.kind, rootId: root.rootId)
            }
            records[record.id] = record
        }
        for file in files where file.pathExtension == "json" {
            if let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                let record = records[id],
                active[record.id] == nil
            {
                // Already durable (crash between persist and unlink): the
                // recorded set is exact; re-diffing now could fold in edits
                // made since. Just drop the write-ahead file.
                let alreadyRecorded =
                    database.isOpen && database.fileChangeSessionId(forSetId: record.id.uuidString) != nil
                if !alreadyRecorded, let set = finalize(record) { recordSet(set) }
            }
            try? fm.removeItem(at: file)
        }
    }

    func activeSessionIds() -> [String] { active.values.map(\.sessionId) }

    /// Pre-state signatures of in-flight captures (GC roots).
    func activeSignatures() -> Set<String> {
        var sigs: Set<String> = []
        for record in active.values {
            for root in record.roots {
                for pre in root.pre.values { if let s = pre.state?.signature { sigs.insert(s) } }
            }
        }
        return sigs
    }

    // MARK: - Database

    /// Opens the file-history database once storage is unlocked. Retried at
    /// most every few seconds so a locked key doesn't stall every capture.
    private func openDatabaseIfNeeded() {
        guard opensDatabaseOnDemand, !database.isOpen else { return }
        if let lastOpenAttempt, Date().timeIntervalSince(lastOpenAttempt) < 5 { return }
        lastOpenAttempt = Date()
        guard StorageKeyManager.shared.isStorageReadyForWrites else { return }
        do {
            try database.open()
        } catch {
            Self.log.error("file history database didn't open: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Legacy import

    /// File history used to live in the chat-history database. Copy its
    /// change sets over once, then convert the older `sandbox_changes`
    /// rows. A failed attempt is retried on the next launch.
    private func importLegacyIfNeeded() {
        guard !legacyImported, database.isOpen else { return }
        legacyImported = true
        guard !database.legacyImportDone else { return }
        guard let legacy = openLegacyDatabase() else {
            if legacyDatabase == nil || !FileManager.default.fileExists(
                atPath: OsaurusPaths.chatHistoryDatabaseFile().path)
            {
                try? database.markLegacyImportDone()
            }
            return
        }
        var failed = false
        for sessionId in legacy.legacyFileChangeSessionIds() {
            do {
                for set in try legacy.legacyFileChangeSets(sessionId: sessionId) {
                    try database.upsertFileChangeSet(set)
                }
            } catch {
                failed = true
                Self.log.error("file history copy failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        if !convertSandboxChanges(from: legacy) { failed = true }
        if !failed { try? database.markLegacyImportDone() }
    }

    /// The legacy database, opened if its file exists and storage is unlocked.
    private func openLegacyDatabase() -> ChatHistoryDatabase? {
        guard let legacy = legacyDatabase else { return nil }
        if legacy.isOpenNonBlocking { return legacy }
        guard opensDatabaseOnDemand,
            FileManager.default.fileExists(atPath: OsaurusPaths.chatHistoryDatabaseFile().path),
            StorageKeyManager.shared.isStorageReadyForWrites
        else { return nil }
        do {
            try legacy.open()
        } catch {
            Self.log.error("old chat history didn't open: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        return legacy
    }

    /// Carry `sandbox_changes` rows (net change vs a session-start
    /// baseline clone) into one "imported" set per session so everything
    /// that was undoable before the upgrade stays undoable.
    private func convertSandboxChanges(from legacy: ChatHistoryDatabase) -> Bool {
        var succeeded = true
        let sessions = legacy.sandboxChangeSessionIds()
        for sessionId in sessions {
            let rows = legacy.loadSandboxChanges(sessionId: sessionId)
            guard !rows.isEmpty else { continue }
            let setId = UUID()
            var entries: [FileChangeEntry] = []
            for row in rows {
                var before: FilePathState?
                if row.kind != .created, let baseline = legacyBaselineURL(row) {
                    before = objects.captureState(at: baseline)
                    if before == nil, let sig = row.baselineSignature {
                        before = FilePathState(type: row.entryType, signature: sig)
                    }
                    // The old tracker said this file existed before; without
                    // its bytes we keep a non-restorable placeholder rather
                    // than calling it "created" (which a revert would delete).
                    if before == nil {
                        before = FilePathState(type: row.entryType, signature: "unknown")
                    }
                }
                var after: FilePathState?
                if row.kind != .deleted {
                    let liveURL = hostRoot(row.root, row.agentName).appendingPathComponent(row.relativePath)
                    if let live = objects.liveSignature(at: liveURL),
                        live.signature == row.currentSignature
                    {
                        after = objects.captureState(at: liveURL)
                    } else if let sig = row.currentSignature {
                        after = FilePathState(type: row.entryType, signature: sig)
                    }
                }
                let kind: FileChangeEntryKind =
                    before == nil ? .created : (after == nil ? .deleted : .modified)
                entries.append(
                    FileChangeEntry(
                        setId: setId, sessionId: sessionId, rootKind: row.root, rootId: row.agentName,
                        path: row.relativePath, kind: kind, before: before, after: after,
                        ordinal: entries.count))
            }
            let createdAt = rows.map(\.firstChangedAt).min() ?? Date()
            let set = FileChangeSet(
                id: setId, sessionId: sessionId, toolName: "earlier_changes", origin: .imported,
                note: "Changes recorded before file history was upgraded", createdAt: createdAt,
                entries: entries)
            do {
                try database.upsertFileChangeSet(set)
                try legacy.deleteSandboxChanges(sessionId: sessionId)
                if let legacyBaselinesRoot {
                    try? FileManager.default.removeItem(
                        at: legacyBaselinesRoot.appendingPathComponent(sessionId, isDirectory: true))
                }
            } catch {
                succeeded = false
                Self.log.error("legacy import failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        if let legacyBaselinesRoot {
            try? FileManager.default.removeItem(
                at: legacyBaselinesRoot.appendingPathComponent("pending-jobs", isDirectory: true))
        }
        return succeeded
    }

    private func legacyBaselineURL(_ row: SandboxWorkspaceChange) -> URL? {
        guard let legacyBaselinesRoot else { return nil }
        let component: String
        if row.root == .hostFolder {
            let digest = SHA256.hash(data: Data(row.agentName.utf8))
            component = "host-" + digest.map { String(format: "%02x", $0) }.joined().prefix(16)
        } else {
            component = row.agentName
        }
        return legacyBaselinesRoot
            .appendingPathComponent(row.sessionId, isDirectory: true)
            .appendingPathComponent(component, isDirectory: true)
            .appendingPathComponent(row.root.rawValue, isDirectory: true)
            .appendingPathComponent(row.relativePath)
    }

    // MARK: - Persistence

    func loadIfNeeded(_ sessionId: String) {
        touchSession(sessionId)
        guard !loadedSessions.contains(sessionId), database.isOpen else { return }
        loadedSessions.insert(sessionId)
        let rows = database.loadFileChangeSets(sessionId: sessionId)
        let known = Set((cache[sessionId] ?? []).map(\.id))
        cache[sessionId] = (rows.filter { !known.contains($0.id) } + (cache[sessionId] ?? []))
            .sorted { $0.createdAt < $1.createdAt }
        evictIdleSessions()
    }

    /// Sessions kept decoded in `cache`. The DB is the durable copy, so an
    /// evicted session reloads on its next query; without a cap every chat
    /// that touched a file this launch stays resident.
    static let maxCachedSessions = 12

    private func touchSession(_ sessionId: String) {
        sessionUseClock &+= 1
        sessionLastUse[sessionId] = sessionUseClock
    }

    private func evictIdleSessions() {
        guard cache.count > Self.maxCachedSessions, database.isOpen else { return }
        let busy = Set(active.values.map(\.sessionId)).union(pendingUpserts.values.map(\.sessionId))
        let idle = cache.keys.filter { !busy.contains($0) }
            .sorted { (sessionLastUse[$0] ?? 0) < (sessionLastUse[$1] ?? 0) }
        for sessionId in idle.prefix(cache.count - Self.maxCachedSessions) {
            cache.removeValue(forKey: sessionId)
            loadedSessions.remove(sessionId)
            sessionLastUse.removeValue(forKey: sessionId)
        }
    }

    /// Add a new set to the cache + DB and notify.
    private func recordSet(_ set: FileChangeSet) {
        loadIfNeeded(set.sessionId)
        cache[set.sessionId, default: []].append(set)
        persist(set)
        notify(set.sessionId)
    }

    func persist(_ set: FileChangeSet) {
        openDatabaseIfNeeded()
        guard database.isOpen else {
            pendingUpserts[set.id] = set
            return
        }
        flushPending()
        do { try database.upsertFileChangeSet(set) } catch { pendingUpserts[set.id] = set }
    }

    func flushPending() {
        guard database.isOpen, !pendingUpserts.isEmpty || !pendingDeletes.isEmpty else { return }
        let upserts = pendingUpserts
        pendingUpserts.removeAll()
        for (_, set) in upserts {
            do {
                try database.upsertFileChangeSet(set)
                removePending(id: set.id)
            } catch {
                pendingUpserts[set.id] = set
            }
        }
        let deletes = Array(pendingDeletes)
        pendingDeletes.removeAll()
        do { try database.deleteFileChangeSets(ids: deletes) } catch { pendingDeletes.formUnion(deletes) }
    }

    func notify(_ sessionId: String?) {
        Task { @MainActor in
            NotificationCenter.default.post(
                name: .fileChangesDidChange,
                object: nil,
                userInfo: sessionId.map { ["sessionId": $0] }
            )
        }
    }

    // MARK: - Sandbox ownership

    /// Files written host-side can land owned by the wrong Unix user inside
    /// the container; best-effort chown as root when the sandbox runs.
    func repairOwnership(for entries: [FileChangeEntry]) async {
        guard ownershipRepairEnabled else { return }
        let restored = entries.filter { $0.after != nil && $0.rootKind != .hostFolder }.prefix(100)
        guard !restored.isEmpty else { return }
        // Each agent's files are only mounted in its own container. Skip
        // agents without a running container rather than restarting the
        // pod for a best-effort repair.
        let members = Set(await SandboxManager.shared.podMemberNames)
        let byAgent = Dictionary(grouping: restored, by: \.rootId)
        for (agentName, agentEntries) in byAgent where members.contains(agentName) {
            let commands = agentEntries.map { entry in
                let path = entry.displayPath.replacingOccurrences(of: "'", with: "'\\''")
                return "chown agent-\(agentName):agent-\(agentName) '\(path)'"
            }
            _ = try? await SandboxToolCommandRunnerRegistry.shared.execAsRoot(
                command: commands.joined(separator: "; ") + " 2>/dev/null || true",
                target: .agent(agentName),
                timeout: 10
            )
        }
    }
}
