//
//  NearbyMacsSettingsView.swift
//  osaurus
//
//  Model Sources → Download From Nearby Macs, Share With Nearby Macs, and
//  Shared Models: copy models from other Osaurus Macs on this network
//  instead of the internet, and share chosen models with them.
//

import SwiftUI

struct NearbyMacsSettingsView: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var service = ModelShareService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: theme.settingsSectionGap) {
            if case .failed(let message) = service.status {
                SettingsCallout(
                    icon: "exclamationmark.triangle.fill",
                    title: "Nearby Macs Aren't Available",
                    message: message,
                    verbatimMessage: true,
                    tone: .warning
                )
            }

            SettingsSection(
                title: "Download From Nearby Macs",
                caption: findCaption,
                accessory: {
                    if service.configuration.useNearbyMacs {
                        SettingsIconButton("arrow.clockwise", help: "Look for nearby Macs again", size: .compact) {
                            service.refreshHosts()
                        }
                        .disabled(service.status != .running)
                    }
                }
            ) {
                SettingsToggle(
                    title: "Find Models on Nearby Macs",
                    description:
                        "Show models other Osaurus Macs share on this network, and copy them from there instead of downloading from the internet.",
                    anchorId: "models.sharing.nearby",
                    isOn: Binding(
                        get: { service.configuration.useNearbyMacs },
                        set: { service.setUseNearbyMacs($0) }
                    )
                )
            }

            SettingsSection(
                title: "Share With Nearby Macs",
                caption: shareCaption,
                subtitle:
                    "Let other Osaurus Macs on this network copy models from this Mac instead of downloading them again. Files are checked before use."
            ) {
                SettingsToggle(
                    title: "Share Models on This Network",
                    description:
                        "Only the models you turn on are shared. You can also share a model from its ⋯ menu in Local Models.",
                    anchorId: "models.sharing.share",
                    isOn: Binding(
                        get: { service.configuration.shareOnLocalNetwork },
                        set: { service.setShareOnLocalNetwork($0) }
                    )
                )
            }

            if service.configuration.shareOnLocalNetwork {
                sharedModels
            }
        }
    }

    // MARK: - Shared Models

    private var sharedModels: some View {
        SettingsSection(
            title: "Shared Models",
            caption: service.shareable.isEmpty
                ? nil : L("\(sharedCount) of \(service.shareable.count) shared"),
            anchorId: "models.sharing.sharedModels",
            accessory: {
                if !service.shareable.isEmpty {
                    SettingsButton(.secondary, allShared ? "Turn All Off" : "Turn All On", size: .compact) {
                        service.setAllShared(!allShared)
                    }
                }
            }
        ) {
            if service.shareable.isEmpty {
                SettingsEmptyState(
                    inline: "shippingbox",
                    title: "No Models to Share Yet",
                    hint: "Models you download to this Mac appear here."
                )
            } else {
                ForEach(service.shareable, id: \.id) { model in
                    SettingsToggle(
                        title: model.name,
                        description: detail(for: model),
                        icon: model.kind.localModelKind.icon,
                        verbatim: true,
                        isOn: Binding(
                            get: { service.isShared(model.id) },
                            set: { service.setShared(model.id, $0) }
                        )
                    )
                }
            }
        }
    }

    private var sharedCount: Int {
        service.shareable.filter { service.isShared($0.id) }.count
    }

    private var allShared: Bool {
        !service.shareable.isEmpty && sharedCount == service.shareable.count
    }

    private func detail(for model: ShareableModel) -> String {
        let size = ByteCountFormatter.string(fromByteCount: model.totalBytes, countStyle: .file)
        let kind = model.kind.localModelKind.title
        if service.preparingIds.contains(model.id) {
            return L("\(kind) · \(size) · Preparing…")
        }
        return "\(kind) · \(size)"
    }

    // MARK: - Status

    private var shareCaption: String? {
        guard service.configuration.shareOnLocalNetwork else { return nil }
        switch service.status {
        case .starting:
            return L("Starting…")
        case .running:
            let shared = service.publishedIds.count
            return shared == 1 ? L("Sharing 1 model") : L("Sharing \(shared) models")
        case .off, .failed:
            return nil
        }
    }

    private var findCaption: String? {
        guard service.configuration.useNearbyMacs else { return nil }
        switch service.status {
        case .starting:
            return L("Starting…")
        case .running:
            let macs = service.hosts.filter { !$0.models.isEmpty }.count
            return macs == 0
                ? L("No nearby Macs sharing models")
                : macs == 1 ? L("1 nearby Mac sharing models") : L("\(macs) nearby Macs sharing models")
        case .off, .failed:
            return nil
        }
    }
}
