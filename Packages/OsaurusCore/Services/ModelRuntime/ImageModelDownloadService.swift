//
//  ImageModelDownloadService.swift
//  osaurus
//
//  Stages full mflux image-model bundles (HuggingFace diffusers repos with
//  nested transformer/ text_encoder/ vae/ tokenizer/ subdirs) into the image
//  models root so the engine — which never downloads silently — can load them.
//
//  Reuses the existing download machinery (`HuggingFaceService` for the file
//  manifest, `DirectDownloader` for per-file fetch with subdir-preserving
//  destinations) but keeps image concerns separate from the LLM `MLXModel`
//  catalog (whose `isDownloaded`/manifest logic assumes a flat LLM layout).
//

import Foundation
import OSLog
import OsaurusSync

private let imageDownloadLog = Logger(subsystem: "com.dinoki.osaurus", category: "ImageModelDownload")

/// A downloadable image model. `id` is the local bundle directory name (and the
/// request id used everywhere else); it's derived from the repo's last path
/// component so the store's fuzzy resolver maps it to a canonical family.
public struct ImageModelDownload: Identifiable, Sendable, Hashable {
    public let id: String
    public let repoId: String
    public let displayName: String
    /// Published as an image-to-image pipeline: edits a source image rather
    /// than creating one from text.
    public let isEditOnly: Bool

    public init(repoId: String, displayName: String, isEditOnly: Bool = false) {
        self.id = ImageModelDownload.directoryName(forRepoId: repoId)
        self.repoId = repoId
        self.displayName = displayName
        self.isEditOnly = isEditOnly
    }

    /// Local directory name for a repo id: its last path component.
    public static func directoryName(forRepoId repoId: String) -> String {
        repoId.split(separator: "/").last.map(String.init) ?? repoId
    }
}

@MainActor
final class ImageModelDownloadService: ObservableObject {
    static let shared = ImageModelDownloadService()

    @Published private(set) var states: [String: DownloadState] = [:]
    @Published private(set) var metrics: [String: ModelDownloadService.DownloadMetrics] = [:]
    /// Where each in-flight bundle's files come from and what it is doing.
    @Published private(set) var activity: [String: DownloadActivity] = [:]
    private var activityTrackers: [String: DownloadActivityTracker] = [:]
    /// Image bundles shown in the Available list: the curated set (see
    /// `curatedCatalog`) merged with the OsaurusAI HF org listing fetched at
    /// runtime. Seeded with `curatedCatalog` so those entries render
    /// immediately and survive a failed/empty org fetch (which leaves the
    /// previously-loaded listing intact). Users can still stage any other mflux
    /// bundle by pasting its repo id via the UI's Import field.
    @Published private(set) var fetchedCatalog: [ImageModelDownload] =
        ImageModelDownloadService.curatedCatalog
    /// True while the OsaurusAI org listing fetch is in flight.
    @Published private(set) var isLoadingCatalog = false

    /// HF org whose published image bundles populate the Available list.
    static let osaurusOrgAuthor = "OsaurusAI"
    /// HF `pipeline_tag` values that denote a runnable on-device image bundle
    /// (excludes `image-text-to-text` VLMs/LLMs published in the same org).
    private static let imagePipelineTags: Set<String> = ["text-to-image", "image-to-image"]

    /// Curated image bundles that aren't published under the OsaurusAI org, so
    /// they'd otherwise never appear in Available. These are mflux mirrors the
    /// engine's family registry recognizes; users can still Import any other
    /// repo. The port also supports the official Ideogram fp8 layout; those
    /// gated repositories require the user's existing Hub access and are not
    /// added to this public curated mirror list.
    static let curatedCatalog: [ImageModelDownload] = [
        ImageModelDownload(
            repoId: "OsaurusAI/Ideogram-4.6-dev-mflux-8bit",
            displayName: "Ideogram 4.6 Dev (8-bit)"
        ),
        ImageModelDownload(
            repoId: "OsaurusAI/Ideogram-4.6-dev-mflux-6bit",
            displayName: "Ideogram 4.6 Dev (6-bit)"
        ),
        ImageModelDownload(
            repoId: "OsaurusAI/Ideogram-4.6-dev-mflux-4bit",
            displayName: "Ideogram 4.6 Dev (4-bit)"
        ),
        ImageModelDownload(
            repoId: "cocktailpeanut/ideogram-4-fp8",
            displayName: "Ideogram 4 (fp8)"
        ),
        ImageModelDownload(
            repoId: "cocktailpeanut/ideogram-4-nf4",
            displayName: "Ideogram 4 (NF4)"
        ),
    ]

    /// File patterns to stage. Matched against each file's name across all
    /// subdirectories, so nested `transformer/*.safetensors` etc. are included.
    private static let patterns = [
        "*.safetensors", "*.json", "*.txt", "*.model", "*.jinja", "*.bin", "*.merges",
        "LICENSE", "LICENSE.md", "NOTICE", "NOTICE.md",
    ]
    private static let excluded: Set<String> = ["README.md", ".gitattributes"]

    /// Hidden marker written into each staged bundle recording the source HF
    /// repo id, so a later re-download knows where to fetch from (installed
    /// bundles otherwise only carry the local directory name).
    private nonisolated static let sourceMarkerName = ".osaurus-source"

    /// Max files staged in parallel. A single HTTPS connection to the HF CDN is
    /// throttled well below a fast link, so serial per-file fetches leave most
    /// of the pipe idle; mflux bundles are several large files, so fetching a
    /// handful at once keeps the connection saturated.
    private static let maxConcurrentFiles = 4

    private var tasks: [String: Task<Void, Never>] = [:]
    private var linkedCatalog: [ImageModelDownload] = []
    /// All in-flight downloaders for a bundle, so `cancel` can stop every lane.
    private var downloaders: [String: [DirectDownloader]] = [:]
    /// Live absolute bytes received per file, keyed `[dirName][remotePath]`. The
    /// sum across a bundle's files drives its aggregate progress while several
    /// download concurrently.
    private var liveBytes: [String: [String: Int64]] = [:]
    /// Trailing throughput samples per bundle for a stable speed/ETA readout.
    private var speedSamples: [String: [(t: TimeInterval, bytes: Int64)]] = [:]
    /// The nearby Mac the user picked a bundle from, keyed by bundle id.
    private var nearbyPicks: [String: NearbySource] = [:]

    /// True when a bundle directory for `id` already exists on disk.
    func isInstalled(_ id: String) -> Bool {
        let dir = ImageGenerationService.imageModelsRoot().appendingPathComponent(id, isDirectory: true)
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Source HF repo a staged bundle was downloaded from: the hidden marker's
    /// value (`markedSourceRepoId`), else a fetched- or curated-catalog entry
    /// with the same id. `nil` when neither is known (e.g. an old imported
    /// bundle), in which case re-download is unavailable and only delete is
    /// offered.
    func sourceRepoId(for id: String, marked: String?) -> String? {
        marked ?? (fetchedCatalog + Self.curatedCatalog).first { $0.id == id }?.repoId
    }

    /// The repo id recorded in a bundle's `.osaurus-source` marker. Disk
    /// read, so callers on the main actor run it detached.
    nonisolated static func markedSourceRepoId(for id: String) -> String? {
        markedSourceRepoId(in: ImageGenerationService.imageModelsRoot().appendingPathComponent(id, isDirectory: true))
    }

    nonisolated static func markedSourceRepoId(in bundle: URL) -> String? {
        let marker = bundle.appendingPathComponent(sourceMarkerName)
        guard let raw = try? String(contentsOf: marker, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Best-effort total download size for a catalog repo, mirroring
    /// `ModelDownloadService.estimateSize`: read-through `ModelSizeCache` first
    /// (honoring its TTL for revision-less entries) so re-opening the tab
    /// doesn't re-hit the network, then sum the staged files' sizes via the HF
    /// tree API and persist the result. Uses the same `patterns`/`excluded`
    /// set the downloader stages, so the figure matches what actually lands on
    /// disk. Returns `nil` on any listing failure.
    func estimateDownloadSize(repoId: String) async -> Int64? {
        let trimmed = repoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let cached = ModelSizeCache.bytes(forId: trimmed) {
            return cached
        }
        let fetched = await HuggingFaceService.shared.estimateTotalSize(
            repoId: trimmed,
            patterns: Self.patterns,
            excludedFiles: Self.excluded
        )
        if let fetched {
            ModelSizeCache.record(id: trimmed, bytes: fetched, revision: nil)
        }
        return fetched
    }

    /// Delete a staged bundle from disk, cancel any in-flight download, and
    /// refresh listeners + the picker cache so it disappears everywhere.
    func delete(_ id: String) {
        cancel(id)
        let dir = ImageGenerationService.imageModelsRoot()
            .appendingPathComponent(id, isDirectory: true)
        states[id] = nil
        metrics[id] = nil
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: dir)
            await MainActor.run {
                NotificationCenter.default.post(name: .localModelsChanged, object: nil)
            }
            await ModelPickerItemCache.shared.buildModelPickerItems()
            await ModelPickerItemCache.shared.refreshLocalMediaModelItems()
        }
    }

    /// Record the source repo for a bundle so it can be re-downloaded later.
    /// Runs off the main actor to keep file I/O off the UI thread.
    private func writeSourceMarker(repoId: String, root: URL) {
        let sourceMarkerName = Self.sourceMarkerName
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(
                at: root,
                withIntermediateDirectories: true
            )
            try? repoId.write(
                to: root.appendingPathComponent(sourceMarkerName),
                atomically: true,
                encoding: .utf8
            )
        }
    }

    /// Heuristic: does this HF repo look like a diffusers/mflux image bundle?
    /// Used by the global Import flow to route image repos here instead of the
    /// LLM path (which rejects them and would stage to the wrong directory).
    /// Returns `false` on any listing failure so the caller falls back to the
    /// existing LLM compatibility check.
    static func isImageRepo(_ repoId: String) async -> Bool {
        guard
            let files = await HuggingFaceService.shared.fetchMatchingFiles(
                repoId: repoId,
                patterns: patterns,
                excludedFiles: excluded
            )
        else { return false }
        return isImageBundle(paths: files.map(\.path))
    }

    /// The diffusers layout mflux mirrors preserve (a top-level
    /// `model_index.json`, or a `vae/` alongside a `transformer/`/`unet/`
    /// subdir), or a single-file `vae.safetensors` beside a
    /// `transformer.safetensors` (SeedVR2).
    nonisolated static func isImageBundle(paths: [String]) -> Bool {
        let paths = paths.map { $0.lowercased() }
        let hasModelIndex = paths.contains { $0 == "model_index.json" }
        let hasVAE = paths.contains { $0.hasPrefix("vae/") || $0.contains("/vae/") }
        let hasTransformer = paths.contains { path in
            path.hasPrefix("transformer/") || path.contains("/transformer/")
                || path.hasPrefix("unet/") || path.contains("/unet/")
        }
        let hasSingleFilePair = paths.contains("vae.safetensors") && paths.contains("transformer.safetensors")
        return hasModelIndex || (hasVAE && hasTransformer) || hasSingleFilePair
    }

    /// Offer a linked bundle in Images without starting a download. Keep it
    /// through catalog refreshes, including repos outside the curated org.
    func offer(repoId: String) {
        let entry = ImageModelDownload(
            repoId: repoId,
            displayName: ImageModelDownload.directoryName(forRepoId: repoId)
        )
        linkedCatalog = Self.dedupedByID(linkedCatalog + [entry])
        fetchedCatalog = Self.dedupedByID([entry] + fetchedCatalog)
    }

    func download(_ entry: ImageModelDownload) {
        download(repoId: entry.repoId, displayName: entry.displayName)
    }

    /// Fetch the OsaurusAI org listing from Hugging Face and refresh
    /// `fetchedCatalog` with the curated set merged with the org's image
    /// bundles (text-to-image / image-to-image pipelines). Best-effort: a
    /// failed or empty fetch leaves the existing (curated + previously-loaded)
    /// listing intact rather than blanking the list.
    func refreshCatalog() async {
        isLoadingCatalog = true
        defer { isLoadingCatalog = false }
        let rows = await HuggingFaceService.shared.fetchModels(author: Self.osaurusOrgAuthor)
        guard !rows.isEmpty else { return }
        let orgEntries =
            rows
            .filter { Self.imagePipelineTags.contains(($0.pipelineTag ?? "").lowercased()) }
            .map(Self.makeCatalogEntry(from:))
        // Curated entries first, then the OsaurusAI org listing (already sorted
        // by downloads, most popular first), deduped by id.
        fetchedCatalog = Self.dedupedByID(linkedCatalog + Self.curatedCatalog + orgEntries)
    }

    /// Map an HF org listing row to a downloadable catalog entry. The display
    /// name is the repo's last path component (the quant pill in the row is
    /// derived from the repo id separately).
    private static func makeCatalogEntry(
        from row: HuggingFaceService.OrgModelListing
    ) -> ImageModelDownload {
        let canonical = ImageModelRequestPolicy.catalogCanonical(row.id)
        let isDual = ImageModelRequestPolicy(canonical: canonical).isDual
        let isEdit = (row.pipelineTag ?? "").lowercased() == "image-to-image" && !isDual
        let tail = row.id.split(separator: "/").last.map(String.init) ?? row.id
        return ImageModelDownload(
            repoId: row.id,
            displayName: tail,
            isEditOnly: isEdit
        )
    }

    /// Dedupe catalog entries by `id`, keeping the first occurrence (so curated
    /// entries win over org rows sharing a directory name) and preserving order.
    private static func dedupedByID(_ entries: [ImageModelDownload]) -> [ImageModelDownload] {
        var seen = Set<String>()
        return entries.filter { seen.insert($0.id).inserted }
    }

    /// Copies a bundle a nearby Mac shares. Files still come from the Hub's
    /// list, checked against its digests, when the bundle names a repo the
    /// Hub can answer for.
    /// `repoId` is the catalog row's repo, for bundles the host can't name.
    func download(nearby offer: NearbyOffer, repoId: String? = nil) {
        start(repoId: offer.model.repoId ?? repoId ?? "", dirName: offer.localId, nearby: offer.source)
    }

    /// Start downloading any HuggingFace mflux repo into the image models root.
    func download(repoId: String, displayName: String) {
        let trimmed = repoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        start(repoId: trimmed, dirName: ImageModelDownload.directoryName(forRepoId: trimmed), nearby: nil)
    }

    private func start(repoId trimmed: String, dirName: String, nearby: NearbySource?) {
        guard HuggingFaceService.normalizedRemoteFilePath(dirName) == dirName, !dirName.contains("/") else { return }
        if case .downloading = states[dirName, default: .notStarted] { return }
        nearbyPicks[dirName] = nearby
        states[dirName] = .downloading(progress: 0)
        metrics[dirName] = nil
        liveBytes[dirName] = [:]
        speedSamples[dirName] = []
        activityTrackers[dirName] = DownloadActivityTracker()
        activity[dirName] = activityTrackers[dirName]?.activity
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(repoId: trimmed, dirName: dirName)
        }
        tasks[dirName] = task
    }

    func cancel(_ id: String) {
        nearbyPicks[id] = nil
        tasks[id]?.cancel()
        tasks[id] = nil
        downloaders[id]?.forEach { $0.pause() }
        downloaders[id] = nil
        liveBytes[id] = nil
        speedSamples[id] = nil
        states[id] = .notStarted
        metrics[id] = nil
        clearActivity(id)
    }

    private func updateActivity(_ id: String, _ change: (inout DownloadActivityTracker) -> Void) {
        guard var tracker = activityTrackers[id] else { return }
        change(&tracker)
        activityTrackers[id] = tracker
        let value = tracker.activity
        if activity[id] != value { activity[id] = value }
    }

    private func clearActivity(_ id: String) {
        activityTrackers[id] = nil
        if activity[id] != nil { activity[id] = nil }
    }

    private func run(repoId: String, dirName: String) async {
        let root = ImageGenerationService.imageModelsRoot()
            .appendingPathComponent(dirName, isDirectory: true)

        let listed =
            repoId.isEmpty
            ? nil
            : try? await HuggingFaceService.shared.fetchDownloadFiles(
                repoId: repoId,
                patterns: Self.patterns,
                excludedFiles: Self.excluded
            )
        // The picked Mac's own list stands in only when the Hub can't answer.
        let nearbyOnly = listed?.isEmpty == false ? nil : nearbyOffer(for: dirName)
        let files = listed?.isEmpty == false ? listed! : nearbyOnly.map(Self.matchedFiles(from:)) ?? []
        guard !files.isEmpty else {
            states[dirName] = .failed(error: "Could not list files for \(repoId.isEmpty ? dirName : repoId)")
            tasks[dirName] = nil
            clearActivity(dirName)
            return
        }

        let totalBytes = files.reduce(Int64(0)) { $0 + $1.size }
        liveBytes[dirName] = [:]
        downloaders[dirName] = []
        if !repoId.isEmpty { writeSourceMarker(repoId: repoId, root: root) }
        let nearby = nearbyPlan(dirName: dirName, repoId: repoId, files: files, nearbyOnly: nearbyOnly)
        let plan = nearby.sources
        updateActivity(dirName) { $0.plan(nearby.routes(for: files.map(\.path)), fallbacks: nearby.fallbacks) }
        let node = ModelShareService.shared.node

        do {
            // Fetch up to `maxConcurrentFiles` at once, refilling a lane as each
            // file completes so the connection stays saturated end to end.
            try await withThrowingTaskGroup(of: Void.self) { group in
                var iterator = files.makeIterator()
                func addNext() -> Bool {
                    guard let file = iterator.next() else { return false }
                    let nearby = plan[file.path].flatMap { source in node.map { (source, $0) } }
                    group.addTask { [weak self] in
                        try await self?.downloadFile(
                            file,
                            repoId: repoId,
                            root: root,
                            dirName: dirName,
                            total: totalBytes,
                            nearby: nearby,
                            nearbyOnly: nearbyOnly != nil
                        )
                    }
                    return true
                }
                for _ in 0 ..< Self.maxConcurrentFiles where addNext() {}
                while try await group.next() != nil { _ = addNext() }
            }
            states[dirName] = .completed
            metrics[dirName] = nil
            nearbyPicks[dirName] = nil
            clearActivity(dirName)
            // Refresh the picker catalog + any listeners so the freshly staged
            // bundle becomes selectable without a relaunch.
            NotificationCenter.default.post(name: .localModelsChanged, object: nil)
            await ModelPickerItemCache.shared.buildModelPickerItems()
            await ModelPickerItemCache.shared.refreshLocalMediaModelItems()
        } catch is CancellationError {
            states[dirName] = .notStarted
            metrics[dirName] = nil
        } catch is DirectDownloader.PauseInfo {
            // A lane was paused by `cancel` while others were still in flight.
            states[dirName] = .notStarted
            metrics[dirName] = nil
        } catch {
            states[dirName] = .failed(error: String(describing: error))
            metrics[dirName] = nil
        }
        clearActivity(dirName)
        downloaders[dirName] = nil
        liveBytes[dirName] = nil
        speedSamples[dirName] = nil
        tasks[dirName] = nil
    }

    /// Stage a single file. Runs on the main actor for bookkeeping, but the
    /// network transfer awaits inside `DirectDownloader`, releasing the actor so
    /// sibling lanes transfer concurrently.
    private func downloadFile(
        _ file: HuggingFaceService.MatchedFile,
        repoId: String,
        root: URL,
        dirName: String,
        total: Int64,
        nearby: (source: NearbySource, node: ModelShareNode)? = nil,
        nearbyOnly: Bool = false
    ) async throws {
        try Task.checkCancellation()
        // Containment validation stats every existing path component (plus
        // symlink probes) and the resume check stats the destination — once
        // per file, against whatever disk holds the models directory. This
        // method runs on the main actor for bookkeeping, so hop the disk
        // probes off it; they have stalled main on slow disks.
        let filePath = file.path
        let expectedSize = file.size
        let legacyRoot = MLXModel(id: repoId, name: "", description: "", downloadURL: "").localDirectory
        let staging = Task.detached(priority: .userInitiated) {
            () throws -> (destination: URL, alreadyComplete: Bool)? in
            guard
                let destination = HuggingFaceService.destinationURL(
                    forRemotePath: filePath,
                    under: root
                )
            else { return nil }
            let complete =
                (try? ModelFileIntegrity.matches(
                    destination,
                    size: expectedSize,
                    digest: file.digest
                )) == true
            if complete { return (destination, true) }
            let recovered = try Self.recoverMisroutedFile(file, from: legacyRoot, to: destination)
            if recovered {
                imageDownloadLog.info(
                    "Recovered verified image-model file from the managed model folder: \(expectedSize) bytes"
                )
            }
            return (destination, recovered)
        }
        let staged = try await withTaskCancellationHandler {
            try await staging.value
        } onCancel: {
            staging.cancel()
        }
        try Task.checkCancellation()
        guard let (destination, alreadyComplete) = staged else { throw URLError(.badURL) }

        // Skip verified files already present or recovered from the old route.
        if alreadyComplete {
            liveBytes[dirName, default: [:]][file.path] = file.size
            updateProgress(dirName, total: total)
            updateActivity(dirName) { $0.skipFile(file.path) }
            return
        }

        if let nearby, let digest = file.digest {
            let hostName = nearby.source.hostName
            do {
                try await NearbyFileDownloader.download(
                    node: nearby.node,
                    source: nearby.source,
                    path: file.path,
                    size: file.size,
                    digest: digest,
                    to: destination,
                    onState: { [weak self] state in
                        Task { @MainActor [weak self] in
                            self?.updateActivity(dirName) {
                                $0.setFileStage(file.path, DownloadActivityTracker.FileStage(state, host: hostName))
                            }
                        }
                    },
                    onProgress: { [weak self] received in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.liveBytes[dirName, default: [:]][file.path] = received
                            self.updateProgress(dirName, total: total)
                        }
                    }
                )
                liveBytes[dirName, default: [:]][file.path] = file.size
                updateProgress(dirName, total: total)
                updateActivity(dirName) { $0.finishFile(file.path) }
                return
            } catch {
                if nearbyOnly || error is CancellationError || Task.isCancelled { throw error }
                updateActivity(dirName) { tracker in
                    tracker.setRoute(file.path, .internet)
                    tracker.addFallback(.transferFailed(host: hostName, message: error.localizedDescription))
                }
                imageDownloadLog.notice(
                    "Nearby copy of \(file.path, privacy: .public) from \(hostName, privacy: .public) failed, using Hugging Face: \(error.localizedDescription, privacy: .public)"
                )
            }
        } else if nearbyOnly {
            throw NearbyTransferError.notRunning
        }

        guard
            let url = ModelDownloadService.resolveURL(
                repoId: repoId,
                path: file.path,
                revision: file.revision ?? "main"
            )
        else { throw URLError(.badURL) }

        let downloader = DirectDownloader()
        downloaders[dirName, default: []].append(downloader)
        updateActivity(dirName) { $0.setFileStage(file.path, .transferring) }
        try await downloader.download(
            from: url,
            to: destination,
            expectedSize: file.size,
            expectedDigest: file.digest,
            onVerifying: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.updateActivity(dirName) { $0.setFileStage(file.path, .verifying) }
                }
            },
            onProgress: { [weak self] received, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.liveBytes[dirName, default: [:]][file.path] = received
                    self.updateProgress(dirName, total: total)
                }
            }
        )
        liveBytes[dirName, default: [:]][file.path] = file.size
        updateProgress(dirName, total: total)
        updateActivity(dirName) { $0.finishFile(file.path) }
    }

    // MARK: - Nearby Macs

    private func nearbyOffer(for dirName: String) -> NearbyOffer? {
        guard let pick = nearbyPicks[dirName] else { return nil }
        return ModelShareService.shared.offers(kind: .image)
            .first { $0.hostId == pick.hostId && $0.model.id == pick.itemId }
    }

    nonisolated static func matchedFiles(from offer: NearbyOffer) -> [HuggingFaceService.MatchedFile] {
        offer.model.files.compactMap { file in
            guard HuggingFaceService.normalizedRemoteFilePath(file.path) != nil else { return nil }
            return HuggingFaceService.MatchedFile(
                path: file.path,
                size: Int64(file.size),
                digest: .sha256(file.sha256),
                revision: offer.model.revision
            )
        }
    }

    private func nearbyPlan(
        dirName: String,
        repoId: String,
        files: [HuggingFaceService.MatchedFile],
        nearbyOnly: NearbyOffer?
    ) -> NearbyPlan {
        ModelDownloadService.nearbyPlan(
            files: files,
            nearbyOnly: nearbyOnly,
            pick: nearbyPicks[dirName],
            offers: {
                ModelShareService.shared.offers(kind: .image, localId: dirName, repoId: repoId.isEmpty ? nil : repoId)
            }
        )
    }

    /// Repair the old language-model download route without re-downloading
    /// weights or deleting the user's original bundle. Size alone cannot
    /// establish that a file belongs to the current published revision.
    nonisolated static func recoverMisroutedFile(
        _ file: HuggingFaceService.MatchedFile,
        from legacyRoot: URL,
        to destination: URL
    ) throws -> Bool {
        guard let digest = file.digest,
            let source = HuggingFaceService.destinationURL(forRemotePath: file.path, under: legacyRoot),
            source.standardizedFileURL != destination.standardizedFileURL,
            (try? ModelFileIntegrity.matches(source, size: file.size, digest: digest)) == true
        else { return false }
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staged = destination.deletingLastPathComponent().appendingPathComponent(
            ".image-recovery-\(UUID().uuidString)"
        )
        defer { try? fm.removeItem(at: staged) }
        try fm.copyItem(at: source, to: staged)
        // Validate the copy too: the source may have changed during copying.
        try ModelFileIntegrity.validate(staged, size: file.size, digest: digest)
        try Task.checkCancellation()
        try ModelFileIntegrity.commit(staged: staged, to: destination)
        return true
    }

    /// Recompute aggregate progress + throughput from the live per-file byte
    /// counts and a short trailing sample window.
    private func updateProgress(_ id: String, total: Int64) {
        let received = liveBytes[id]?.values.reduce(0, +) ?? 0

        let now = CFAbsoluteTimeGetCurrent()
        var window = speedSamples[id] ?? []
        window.append((now, received))
        window.removeAll { now - $0.t > 3 }  // ~3s trailing window
        speedSamples[id] = window

        var speed: Double?
        var eta: Double?
        if let first = window.first, window.count > 1, now - first.t > 0.001 {
            let bps = Double(received - first.bytes) / (now - first.t)
            if bps > 0 {
                speed = bps
                if total > received { eta = Double(total - received) / bps }
            }
        }

        let fraction = total > 0 ? min(1.0, Double(received) / Double(total)) : 0
        states[id] = .downloading(progress: fraction)
        metrics[id] = ModelDownloadService.DownloadMetrics(
            bytesReceived: received,
            totalBytes: total,
            bytesPerSecond: speed,
            etaSeconds: eta
        )
    }
}
