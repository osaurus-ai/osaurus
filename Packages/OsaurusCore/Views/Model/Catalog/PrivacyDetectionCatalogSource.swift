//
//  PrivacyDetectionCatalogSource.swift
//  osaurus
//
//  On-device models that find personal data before it leaves the Mac:
//  Rampart and the OpenAI Privacy Filter. Writes only
//  `aiDetectionBackend` (and turns AI detection off when the last model is
//  removed).
//

import Combine
import Foundation
import SwiftUI

@MainActor
final class PrivacyDetectionCatalogSource: LocalModelCatalogSource {
    private let downloader = PrivacyFilterModelDownloader.shared
    private let rampart = RampartModelManager.shared
    private let aiguard = AIguardModelManager.shared
    private var configuration = PrivacyFilterStore.snapshot()
    private var subscriptions: Set<AnyCancellable> = []
    private var didActivate = false

    /// Rampart first (the lightweight default suggestion), then AIguard Chinese PII, then OpenAI.
    private let backends: [PrivacyAIBackend] = [.rampart, .aiguard, .openai]

    init() {
        super.init(kind: .detection)
    }

    override var landingAnchorId: String? { "privacy.models" }
    override var footnote: String? {
        "Optional. Pattern rules in Privacy & Security → Detection Rules work without any model."
    }

    override func activate() {
        guard !didActivate else { return }
        didActivate = true
        downloader.objectWillChange
            .merge(with: rampart.objectWillChange, aiguard.objectWillChange)
            .throttle(for: .milliseconds(200), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in self?.rebuild() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .privacyFilterConfigurationChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.configuration = PrivacyFilterStore.snapshot()
                self?.rebuild()
            }
            .store(in: &subscriptions)
        observeNearby { [weak self] in self?.rebuild() }
        rebuild()
    }

    private func rebuild() {
        let downloader = downloader
        let rampart = rampart
        let aiguard = aiguard
        items = mergingNearby(
            backends.map(item(for:)),
            localIds: { item in
                switch item.id {
                case PrivacyAIBackend.openai.rawValue: [PrivacyFilterModelBundle.version]
                case PrivacyAIBackend.aiguard.rawValue: [AIguardModelManager.version]
                default: [RampartModelManager.version]
                }
            },
            repoId: { _ in nil },
            addsUnlisted: false,
            download: { offer, _ in
                if offer.localId == RampartModelManager.version {
                    rampart.startDownload(fromNearby: offer)
                } else if offer.localId == AIguardModelManager.version {
                    aiguard.startDownload(fromNearby: offer)
                } else {
                    downloader.startDownload(fromNearby: offer)
                }
            }
        )
    }

    private func isInstalled(_ backend: PrivacyAIBackend) -> Bool {
        switch backend {
        case .openai:
            return downloader.state == .ready
        case .rampart:
            if rampart.state == .ready { return true }
            return RampartModelManager.bundleExists()
        case .aiguard:
            if aiguard.state == .ready { return true }
            return AIguardModelManager.bundleExists()
        }
    }

    /// The backend detection actually runs with: the user's default if
    /// installed, else the only installed one.
    private var activeBackend: PrivacyAIBackend? {
        configuration.resolvedAIBackend(isInstalled: isInstalled)
    }

    private func status(_ backend: PrivacyAIBackend) -> LocalModelCatalogItem.Status {
        switch backend {
        case .openai:
            switch downloader.state {
            case .idle: return .available
            case .enumerating: return .inProgress(progress: nil, detail: L("Preparing…"), isPaused: false)
            case let .downloading(_, _, _, done, total):
                return .inProgress(
                    progress: total > 0 ? Double(done) / Double(total) : nil, detail: nil, isPaused: false)
            case .verifying: return .inProgress(progress: nil, detail: L("Verifying…"), isPaused: false)
            case .ready: return .installed
            case .failed(let message): return .failed(message)
            }
        case .rampart:
            switch rampart.state {
            case .idle: return RampartModelManager.bundleExists() ? .installed : .available
            case .downloading(let progress): return .inProgress(progress: progress, detail: nil, isPaused: false)
            case .ready: return .installed
            case .failed(let message): return .failed(message)
            }
        case .aiguard:
            switch aiguard.state {
            case .idle: return AIguardModelManager.bundleExists() ? .installed : .available
            case .downloading(let progress): return .inProgress(progress: progress, detail: nil, isPaused: false)
            case .ready: return .installed
            case .failed(let message): return .failed(message)
            }
        }
    }

    private func repoId(for backend: PrivacyAIBackend) -> String {
        switch backend {
        case .openai: return PrivacyFilterModelDownloader.repoId
        case .rampart: return RampartModelManager.repoId
        case .aiguard: return AIguardModelManager.repoId
        }
    }

    private func item(for backend: PrivacyAIBackend) -> LocalModelCatalogItem {
        let meta = Self.meta(backend)
        let status = status(backend)
        let isActive = activeBackend == backend
        let repo = repoId(for: backend)

        var item = LocalModelCatalogItem(
            id: backend.rawValue,
            name: meta.name,
            subtitle: meta.detects,
            description: meta.summary,
            icon: "eye.slash",
            isTopPick: backend == .rampart,
            isDefault: isActive && status == .installed,
            sizeText: meta.size,
            sizeBytes: meta.bytes,
            status: status,
            huggingFaceRepo: repo,
            facts: [
                .init(label: "Detects", value: meta.detects),
                .init(label: "Size", value: meta.size),
                .init(label: "Repository", value: repo),
            ],
            searchHaystack: LocalModelCatalogFormat.haystack([meta.name, meta.summary, meta.detects])
        )

        switch status {
        case .available, .failed:
            item.primaryAction = .init(
                title: status == .available ? "Install" : "Retry",
                icon: "arrow.down.circle",
                role: .primary
            ) { [weak self] in self?.startDownload(backend) }
        case .inProgress:
            item.onCancel = { [weak self] in self?.cancel(backend) }
        case .installed:
            if !isActive {
                item.primaryAction = .init(title: "Set as Default", icon: "checkmark.circle") { [weak self] in
                    self?.setDefault(backend)
                }
            }
            if backend == .openai {
                item.menuActions.append(.init(title: "Check Files", icon: "arrow.clockwise") { [weak self] in
                    self?.downloader.reverify()
                })
            }
            item.menuActions.append(.init(
                title: "Delete Model", icon: "trash", role: .destructive,
                confirmation: L("This deletes the on-disk model. Detection for it stops until you re-download.")
            ) { [weak self] in self?.remove(backend) })
        }
        if status.isActive { item.activity = backend == .openai ? downloader.activity : rampart.activity }
        return item
    }

    private func startDownload(_ backend: PrivacyAIBackend) {
        switch backend {
        case .openai: downloader.startDownload()
        case .rampart: rampart.startDownload()
        case .aiguard: aiguard.startDownload()
        }
    }

    private func cancel(_ backend: PrivacyAIBackend) {
        switch backend {
        case .openai: downloader.cancel()
        case .rampart: rampart.cancel()
        case .aiguard: aiguard.cancel()
        }
    }

    private func setDefault(_ backend: PrivacyAIBackend) {
        configuration = PrivacyFilterStore.snapshot()
        configuration.aiDetectionBackend = backend
        PrivacyFilterStore.save(configuration)
        rebuild()
    }

    private func remove(_ backend: PrivacyAIBackend) {
        // Detection falls back to any other installed model; only turn the
        // AI layer off when this was the last one, so an AI-on + no-model
        // config can't fail-close every cloud send.
        configuration = PrivacyFilterStore.snapshot()
        let othersInstalled = backends.contains { $0 != backend && isInstalled($0) }
        if !othersInstalled && configuration.aiDetectionEnabled {
            configuration.aiDetectionEnabled = false
            PrivacyFilterStore.save(configuration)
        }
        switch backend {
        case .openai: downloader.remove()
        case .rampart: rampart.remove()
        case .aiguard: aiguard.remove()
        }
    }

    private static func meta(
        _ backend: PrivacyAIBackend
    ) -> (name: String, size: String, bytes: Int64, detects: String, summary: String) {
        switch backend {
        case .rampart:
            return (
                "Rampart", "~37 MB", 37_000_000,
                L("Names, addresses, IDs and secrets"),
                L("Tiny and fast. Catches names, addresses, and IDs/secrets. No date detection.")
            )
        case .aiguard:
            return (
                "AIguard Chinese PII", "~633 MB", 633_500_000,
                L("Chinese names, IDs, phones, addresses, cards & tracking"),
                L("Qwen3-0.6B token classifier tuned for 21 Chinese PII types with minimal over-redaction on Chinese prose.")
            )
        case .openai:
            return (
                "OpenAI Privacy Filter", "~2.8 GB", 2_800_000_000,
                L("Names, addresses, dates and free-form secrets"),
                L("Highest coverage. Adds names, addresses, dates, and free-form secrets beyond pattern rules.")
            )
        }
    }
}
