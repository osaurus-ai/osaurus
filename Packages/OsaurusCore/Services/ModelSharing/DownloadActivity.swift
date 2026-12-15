//
//  DownloadActivity.swift
//  osaurus
//
//  Where a model download's bytes come from (a nearby Mac, Hugging Face, or
//  both) and what it is doing while the progress bar isn't moving, so the
//  catalog can say so instead of looking stuck.
//

import Foundation

struct DownloadActivity: Equatable, Sendable {
    enum Route: Equatable, Sendable {
        /// Every file comes from these nearby Macs.
        case nearby([String])
        /// Every file comes from Hugging Face.
        case internet
        /// Some files come from these nearby Macs, the rest from Hugging Face.
        case mixed([String])

        var hosts: [String] {
            switch self {
            case .nearby(let hosts), .mixed(let hosts): hosts
            case .internet: []
            }
        }

        var usesInternet: Bool {
            switch self {
            case .nearby: false
            case .internet, .mixed: true
            }
        }
    }

    enum Phase: Equatable, Sendable {
        /// Asking Hugging Face (or the nearby Mac) which files the model has.
        case listingFiles
        /// Checksumming files already on disk before fetching the rest.
        case checkingFiles(done: Int, total: Int)
        case transferring
        /// Every in-flight file is queued behind other copies from this Mac.
        case waitingForHost(String)
        /// Every in-flight file has arrived and is being checksummed.
        case verifying
        /// Bytes are in; the last checks and installation are running.
        case finalizing
    }

    /// Why some files come from Hugging Face although a nearby Mac shares
    /// the model.
    enum Reason: Equatable, Sendable {
        /// The host's file differs from the Hub's current one, usually an
        /// older revision.
        case hostCopyDiffers(host: String)
        /// The host's copy doesn't include the file.
        case hostLacksFile(host: String)
        /// The Hub gives no checksum to check the host's file against.
        case noChecksum
        /// The host stopped sharing the model or left the network.
        case hostGone(host: String)
        /// The copy from the host failed partway.
        case transferFailed(host: String, message: String)
        /// Finding models on nearby Macs is turned off.
        case nearbyOff
    }

    struct Fallback: Equatable, Sendable {
        var fileCount: Int
        let reason: Reason
    }

    var route: Route?
    var phase: Phase
    var fallbacks: [Fallback] = []

    /// Whole percent for an in-progress bar: rounded down and held at 99
    /// until the download is actually complete, so a download that is still
    /// verifying or finishing never reads "100%".
    static func percent(_ progress: Double) -> Int {
        guard progress.isFinite else { return 0 }
        return min(99, max(0, Int((progress * 100).rounded(.down))))
    }
}

/// Per-file route and stage for one model's download, folded into one
/// `DownloadActivity`. Owned by each downloader on the main actor.
struct DownloadActivityTracker: Equatable, Sendable {
    enum Stage: Equatable, Sendable {
        case listingFiles
        case checkingFiles(done: Int, total: Int)
        case transferring
        case finalizing
    }

    enum FileRoute: Equatable, Sendable {
        case nearby(host: String)
        case internet
    }

    enum FileStage: Equatable, Sendable {
        case waiting(host: String)
        case transferring
        case verifying

        init(_ state: NearbyFileState, host: String) {
            switch state {
            case .waitingForSlot, .hostBusy: self = .waiting(host: host)
            case .receiving: self = .transferring
            case .verifying: self = .verifying
            }
        }
    }

    private(set) var stage: Stage
    private var routes: [String: FileRoute] = [:]
    private var fileStages: [String: FileStage] = [:]
    /// Files already in place. Stage reports hop to the main actor on their
    /// own, so one can land after its file finished; it is ignored.
    private var finished: Set<String> = []
    private var fallbacks: [DownloadActivity.Fallback] = []

    init(stage: Stage = .listingFiles) {
        self.stage = stage
    }

    mutating func setStage(_ stage: Stage) {
        self.stage = stage
        if stage != .transferring { fileStages = [:] }
    }

    /// Starts a transfer stage with each file's planned route, replacing any
    /// earlier plan.
    mutating func plan(_ routes: [String: FileRoute], fallbacks: [DownloadActivity.Fallback]) {
        self.routes = routes
        self.fallbacks = []
        for fallback in fallbacks { addFallback(fallback.reason, files: fallback.fileCount) }
        fileStages = [:]
        finished = []
        stage = .transferring
    }

    mutating func setRoute(_ path: String, _ route: FileRoute) {
        routes[path] = route
    }

    mutating func addFallback(_ reason: DownloadActivity.Reason, files: Int = 1) {
        guard files > 0 else { return }
        if let index = fallbacks.firstIndex(where: { $0.reason == reason }) {
            fallbacks[index].fileCount += files
        } else {
            fallbacks.append(.init(fileCount: files, reason: reason))
        }
    }

    mutating func setFileStage(_ path: String, _ stage: FileStage) {
        guard !finished.contains(path) else { return }
        fileStages[path] = stage
    }

    mutating func finishFile(_ path: String) {
        fileStages[path] = nil
        finished.insert(path)
    }

    /// A planned file turned out to be on disk already: it moves no bytes,
    /// so it no longer counts toward the route.
    mutating func skipFile(_ path: String) {
        routes[path] = nil
        finishFile(path)
    }

    var activity: DownloadActivity {
        DownloadActivity(route: route, phase: phase, fallbacks: fallbacks)
    }

    private var route: DownloadActivity.Route? {
        guard !routes.isEmpty else { return nil }
        var hosts = Set<String>()
        var usesInternet = false
        for route in routes.values {
            switch route {
            case .nearby(let host): hosts.insert(host)
            case .internet: usesInternet = true
            }
        }
        let sorted = hosts.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        if sorted.isEmpty { return .internet }
        return usesInternet ? .mixed(sorted) : .nearby(sorted)
    }

    private var phase: DownloadActivity.Phase {
        switch stage {
        case .listingFiles: return .listingFiles
        case .checkingFiles(let done, let total): return .checkingFiles(done: done, total: total)
        case .finalizing: return .finalizing
        case .transferring:
            let stages = fileStages.values
            if stages.contains(.transferring) { return .transferring }
            if stages.contains(.verifying) { return .verifying }
            let waitingHosts = stages.compactMap { stage -> String? in
                if case .waiting(let host) = stage { return host }
                return nil
            }.sorted()
            if let host = waitingHosts.first { return .waitingForHost(host) }
            return .transferring
        }
    }
}
