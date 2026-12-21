//
//  RampartModelManager.swift
//  osaurus / PrivacyFilter
//
//  Downloads, caches, and loads the Rampart PII model — an ~37MB MLX
//  BERT token classifier — as a lightweight alternative to the
//  multi-gigabyte OpenAI privacy filter bundle. Mirrors the aux-models
//  layout and HuggingFace `resolve` download convention used by
//  `PrivacyFilterModelDownloader`, but kept small since the whole model
//  is a handful of files.
//
//  Download + disk I/O run off the main thread; `@Published` state is
//  published back on the main actor (app-hang guidance).
//

import Combine
import Foundation
import os

private let rampartLog = Logger(subsystem: "com.dinoki.osaurus", category: "RampartDownload")

public enum RampartDownloadState: Equatable, Sendable {
    case idle
    case downloading(progress: Double)
    case ready
    case failed(String)
}

@MainActor
public final class RampartModelManager: ObservableObject {
    public static let shared = RampartModelManager()

    /// Source repo on HuggingFace. Public so it can be retargeted in tests.
    nonisolated(unsafe) public static var repoId: String = "OsaurusAI/rampart-mlx"
    nonisolated(unsafe) public static var revision: String = "main"
    nonisolated static let version = "rampart-mlx-v1"

    /// Files the runtime needs. `RampartPII` reads the first three; the
    /// tokenizer files are carried for completeness/parity tooling.
    nonisolated static let requiredFiles = [
        "model.safetensors",
        "config.json",
        "vocab.txt",
        "tokenizer.json",
        "tokenizer_config.json",
        "special_tokens_map.json",
    ]

    @Published public private(set) var state: RampartDownloadState = .idle {
        didSet {
            if case .downloading = state { return }
            setActivity(nil)
        }
    }
    /// Where the bundle in flight comes from and what it is doing.
    @Published private(set) var activity: DownloadActivity?
    private var activityTracker: DownloadActivityTracker?

    private var detector = RampartPrivacyDetector()
    private var downloadTask: Task<Void, Never>?
    private var backendObserver: NSObjectProtocol?

    private init() {
        if Self.bundleExists() { state = .ready }
        backendObserver = NotificationCenter.default.addObserver(
            forName: LocalRuntimeBackendStore.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleLocalRuntimeBackendSettingsChanged()
            }
        }
    }

    /// Unloads resident Rampart weights on whichever engine became inactive
    /// after `.privacyNER` backend settings changed.
    func handleLocalRuntimeBackendSettingsChanged() async {
        if activeTrexBackend() != nil {
            await unloadVMLXDetectorIfLoaded()
        } else {
            await unloadTrexDetector()
        }
    }

    private func unloadVMLXDetectorIfLoaded() async {
        guard await detector.isLoaded else { return }
        await MetalGate.shared.enterModelTeardown(model: "rampart-vmlx-unload")
        detector = RampartPrivacyDetector()
        await MetalGate.shared.exitModelTeardown(model: "rampart-vmlx-unload")
    }

    private func unloadTrexDetector() async {
        await LocalRuntimeBackends.trexPrivacyNER?.unload(kind: .rampart)
        #if canImport(TrexLM)
            await TrexPrivacyNERBackend.shared.unload(kind: .rampart)
        #endif
    }

    // MARK: - Locations

    nonisolated public static func directoryURL() -> URL {
        OsaurusPaths.root()
            .appendingPathComponent("aux-models", isDirectory: true)
            .appendingPathComponent(version, isDirectory: true)
    }

    nonisolated public static func bundleExists(at directory: URL = directoryURL()) -> Bool {
        let fm = FileManager.default
        return requiredFiles.allSatisfy {
            fm.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    nonisolated private static func resolveURL(file: String) -> URL? {
        URL(string: "https://huggingface.co/\(repoId)/resolve/\(revision)/\(file)")
    }

    // MARK: - Download

    public func startDownload() {
        if case .downloading = state { return }
        downloadTask?.cancel()
        state = .downloading(progress: 0)
        setActivity([Self.activityPath: .internet])
        downloadTask = Task { [weak self] in
            await self?.downloadFromHub()
            self?.downloadTask = nil
        }
    }

    /// Copies the bundle from a nearby Mac, then loads it as a download
    /// would. When the Hub answers, the copy is refused unless every file it
    /// gives a SHA-256 for matches; on any failure the bundle is downloaded
    /// from the Hub instead.
    func startDownload(fromNearby offer: NearbyOffer) {
        if case .downloading = state { return }
        downloadTask?.cancel()
        state = .downloading(progress: 0)
        let host = offer.hostName
        setActivity(Dictionary(Self.requiredFiles.map { ($0, .nearby(host: host)) }, uniquingKeysWith: { a, _ in a }))
        downloadTask = Task { [weak self] in
            guard let self else { return }
            var refusal: DownloadActivity.Reason?
            do {
                try await self.copy(from: offer, refusal: &refusal)
                try await self.finishInstall()
            } catch {
                if Task.isCancelled {
                    self.state = .idle
                    self.downloadTask = nil
                    return
                }
                rampartLog.notice(
                    "Nearby copy from \(host, privacy: .public) failed, downloading from Hugging Face: \(error.localizedDescription, privacy: .public)"
                )
                self.state = .downloading(progress: 0)
                self.setActivity(
                    [Self.activityPath: .internet],
                    fallbacks: [
                        .init(
                            fileCount: Self.requiredFiles.count,
                            reason: refusal ?? SpeechModelManager.fallbackReason(error, host: host)
                        )
                    ]
                )
                await self.downloadFromHub()
            }
            self.downloadTask = nil
        }
    }

    private func downloadFromHub() async {
        do {
            try await Self.downloadBundle(files: Self.requiredFiles, into: Self.directoryURL()) { [weak self] progress in
                Task { @MainActor in
                    if case .downloading = self?.state {
                        self?.state = .downloading(progress: progress)
                    }
                }
            }
            try await finishInstall()
        } catch is CancellationError {
            state = .idle
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// `refusal` is set when the host's copy can't be used as listed.
    private func copy(from offer: NearbyOffer, refusal: inout DownloadActivity.Reason?) async throws {
        guard let node = ModelShareService.shared.node else { throw NearbyTransferError.notRunning }
        let host = offer.hostName
        let files = offer.model.files.filter { Self.requiredFiles.contains($0.path) }
        guard Set(files.map(\.path)) == Set(Self.requiredFiles) else {
            refusal = .hostLacksFile(host: host)
            throw RampartModelError.bundleMissing
        }
        if let hub = try? await HuggingFaceService.shared.fetchDownloadFiles(
            repoId: Self.repoId,
            patterns: Self.requiredFiles
        ) {
            for file in hub {
                guard case .sha256(let expected) = file.digest else { continue }
                let offered = files.first { $0.path == file.path }
                guard offered?.sha256.caseInsensitiveCompare(expected) == .orderedSame else {
                    refusal = .hostCopyDiffers(host: host)
                    throw NearbyTransferError.contentMismatch(path: file.path)
                }
            }
        }
        try await NearbyBundleTransfer.fetch(
            node: node,
            source: offer.source,
            files: files,
            into: Self.directoryURL(),
            onFileState: { path, state in
                Task { @MainActor [weak self] in
                    self?.updateActivity { tracker in
                        if let state {
                            tracker.setFileStage(path, DownloadActivityTracker.FileStage(state, host: host))
                        } else {
                            tracker.finishFile(path)
                        }
                    }
                }
            },
            onProgress: { [weak self] received, total in
                Task { @MainActor in
                    guard total > 0, case .downloading = self?.state else { return }
                    self?.state = .downloading(progress: Double(received) / Double(total))
                }
            }
        )
    }

    private func finishInstall() async throws {
        updateActivity { $0.setStage(.finalizing) }
        try await loadIfNeeded()
        state = .ready
        PrivacyFilterStore.enableAIDetectionAfterInstall()
    }

    // MARK: - Download activity

    /// The bundle's Hugging Face files, tracked as one transfer.
    private static let activityPath = "bundle"

    private func setActivity(
        _ routes: [String: DownloadActivityTracker.FileRoute]?,
        fallbacks: [DownloadActivity.Fallback] = []
    ) {
        guard let routes else {
            activityTracker = nil
            if activity != nil { activity = nil }
            return
        }
        var tracker = DownloadActivityTracker()
        tracker.plan(routes, fallbacks: fallbacks)
        activityTracker = tracker
        activity = tracker.activity
    }

    private func updateActivity(_ change: (inout DownloadActivityTracker) -> Void) {
        guard var tracker = activityTracker else { return }
        change(&tracker)
        activityTracker = tracker
        if activity != tracker.activity { activity = tracker.activity }
    }

    public func cancel() {
        downloadTask?.cancel()
        downloadTask = nil
        if case .downloading = state { state = .idle }
    }

    /// Delete the cached bundle and reset to idle.
    public func remove() {
        cancel()
        try? FileManager.default.removeItem(at: Self.directoryURL())
        state = .idle
        Task { @MainActor in
            await self.unloadVMLXDetectorIfLoaded()
            await self.unloadTrexDetector()
        }
    }

    /// Exposed separately from `downloadBundle` so tests can inspect the
    /// session's proxy configuration directly without needing access to the
    /// private `HFRedirectAuthStripper` type -- matches the sibling
    /// `PrivacyFilterModelDownloader.makeDownloadSession`, which this file
    /// was inconsistent with before (this downloader built a plain
    /// `URLSession(configuration: .default)`, bypassing the global proxy).
    nonisolated static func makeDownloadSession(delegate: URLSessionTaskDelegate) -> URLSession {
        GlobalProxySettings.makeSession(base: .default, delegate: delegate, delegateQueue: nil)
    }

    /// Fetch each file from HuggingFace into a temp dir, then atomically
    /// move the completed set into place. Runs off the main thread.
    nonisolated private static func downloadBundle(
        files: [String],
        into directory: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let fm = FileManager.default
        let staging = directory.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let session = makeDownloadSession(delegate: HFRedirectAuthStripper.shared)
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            guard let url = resolveURL(file: file) else {
                throw RampartModelError.badURL(file)
            }
            // Send the user's Hugging Face token for higher rate limits; the
            // per-task delegate strips it before the 302 to the CDN so it
            // never reaches a third-party host.
            var request = URLRequest(url: url)
            HuggingFaceAuth.authorize(&request)
            let (tempURL, response) = try await session.download(
                for: request,
                delegate: HFRedirectAuthStripper.shared
            )
            if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
                throw RampartModelError.httpStatus(file, http.statusCode)
            }
            let dest = staging.appendingPathComponent(file)
            try fm.moveItem(at: tempURL, to: dest)
            progress(Double(index + 1) / Double(files.count))
        }

        // Swap staged files into the final directory.
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        for file in files {
            let dest = directory.appendingPathComponent(file)
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: staging.appendingPathComponent(file), to: dest)
        }
    }

    // MARK: - Load + detect

    private func activeTrexBackend() -> (any LocalPrivacyNERBackend)? {
        guard LocalRuntimeBackendStore.shared.resolvedEngine(
            for: .privacyNER,
            modelId: Self.repoId,
            modelName: PrivacyAIBackend.rampart.rawValue
        ) == .trex,
            let trex = LocalRuntimeBackends.trexPrivacyNER
        else { return nil }
        return trex
    }

    /// Load the model into the active detector (TREX or vMLX) if the bundle is present.
    public func loadIfNeeded() async throws {
        let dir = Self.directoryURL()
        guard Self.bundleExists(at: dir) else { throw RampartModelError.bundleMissing }
        if let trex = activeTrexBackend() {
            await unloadVMLXDetectorIfLoaded()
            try await trex.loadIfNeeded(kind: .rampart, directory: dir)
            return
        }
        await unloadTrexDetector()
        try await detector.loadIfNeeded(bundle: dir)
    }

    /// Model NER spans for `text`, mapped to the pipeline's categories.
    /// Best-effort warms the bundle once; returns `[]` if unavailable.
    public func modelSpans(in text: String) async -> [(category: EntityCategory, range: Range<String.Index>)] {
        if let trex = activeTrexBackend() {
            guard Self.bundleExists() else { return [] }
            let spans = (try? await trex.detectEntities(
                kind: .rampart,
                directory: Self.directoryURL(),
                text: text
            )) ?? []
            return spans.compactMap { span in
                guard let category = span.category,
                    span.characterRange.lowerBound >= 0,
                    span.characterRange.lowerBound < span.characterRange.upperBound,
                    let lo = text.index(
                        text.startIndex,
                        offsetBy: span.characterRange.lowerBound,
                        limitedBy: text.endIndex
                    ),
                    let hi = text.index(
                        text.startIndex,
                        offsetBy: span.characterRange.upperBound,
                        limitedBy: text.endIndex
                    ),
                    lo < hi
                else { return nil }
                return (category, lo ..< hi)
            }
        }
        if !(await detector.isLoaded) {
            guard Self.bundleExists() else { return [] }
            try? await loadIfNeeded()
        }
        return await detector.modelSpans(in: text)
    }
}

/// Strips the `Authorization` header when a `resolve/...` download redirects
/// off `huggingface.co` (to the CDN), so the user's token never reaches a
/// third-party host. Mirrors the model-catalog and privacy-filter
/// downloaders; used as a per-task delegate on the async download convenience.
private final class HFRedirectAuthStripper: NSObject, URLSessionTaskDelegate {
    static let shared = HFRedirectAuthStripper()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        var redirected = request
        if redirected.url?.host != task.originalRequest?.url?.host {
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return redirected
    }
}

public enum RampartModelError: LocalizedError {
    case badURL(String)
    case httpStatus(String, Int)
    case bundleMissing

    public var errorDescription: String? {
        switch self {
        case .badURL(let f): return "Invalid download URL for \(f)"
        case .httpStatus(let f, let code): return "Download of \(f) failed (HTTP \(code))"
        case .bundleMissing: return "Rampart model bundle is not present on disk"
        }
    }
}
