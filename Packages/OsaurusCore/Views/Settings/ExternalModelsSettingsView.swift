//
//  ExternalModelsSettingsView.swift
//  osaurus
//
//  Settings controls for discovering and running models that already live
//  on this Mac via other tools: the Hugging Face Hub cache, LM Studio, and
//  user-selected model folders. Toggling a source on/off triggers a
//  background rescan; discovered models appear in the catalog and run in
//  place (never copied or modified).
//

import SwiftUI

struct ExternalModelsSettingsView: View {
    @Environment(\.theme) private var theme

    @AppStorage(ExternalModelLocator.importHFCacheDefaultsKey)
    private var importHFCache: Bool = true

    @AppStorage(ExternalModelLocator.importLMStudioDefaultsKey)
    private var importLMStudio: Bool = true

    @AppStorage(ExternalModelLocator.customHFCachePathDefaultsKey)
    private var customHFCachePath: String = ""

    @State private var hfCount: Int = 0
    @State private var lmStudioCount: Int = 0
    @State private var customFolderCount: Int = 0
    @State private var scanReport: ExternalModelLocator.ScanReport?
    @State private var isScanning: Bool = false
    @State private var needsRescanAfterCurrent: Bool = false
    @State private var pathRescanTask: Task<Void, Never>?
    @State private var showHFCachePicker: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: theme.settingsSectionGap) {
            SettingsSection(
                title: "Use Models Already on This Mac",
                caption: foundCaption,
                subtitle:
                    "Choose which other apps' models appear in your catalog. Files are referenced in place and never copied, modified, or deleted.",
                anchorId: "storage.externalModels",
                accessory: {
                    SettingsIconButton(
                        "arrow.clockwise",
                        isLoading: isScanning,
                        help: "Rescan for models",
                        size: .compact
                    ) {
                        rescan()
                    }
                    .disabled(isScanning)
                }
            ) {
                SettingsToggle(
                    title: "Hugging Face Downloads and Model Folders",
                    description:
                        "Use models you already downloaded with Hugging Face tools, or from a folder you choose (~/.cache/huggingface, HF_HOME / HF_HUB_CACHE).",
                    badge:
                        importHFCache && hfCount + customFolderCount > 0
                        ? "\(hfCount + customFolderCount)" : nil,
                    isOn: $importHFCache
                )

                if importHFCache {
                    hfCachePathControl
                }

                SettingsToggle(
                    title: "LM Studio",
                    description: "Use models you already downloaded in LM Studio.",
                    badge: importLMStudio && lmStudioCount > 0 ? "\(lmStudioCount)" : nil,
                    isOn: $importLMStudio
                )
            }

            if let scanReport, !scanReport.skipped.isEmpty {
                let count = scanReport.skipped.count
                SettingsCallout(
                    icon: "exclamationmark.triangle.fill",
                    title: count == 1
                        ? L("1 model skipped because Osaurus can't run it")
                        : L("\(count) models skipped because Osaurus can't run them"),
                    message: scanReport.skipped.prefix(3).map(skippedSummary).joined(separator: "\n"),
                    verbatimMessage: true,
                    tone: .warning
                )
            }
        }
        .onAppear { refreshCounts() }
        .onChange(of: importHFCache) { _, _ in rescan() }
        .onChange(of: importLMStudio) { _, _ in rescan() }
        .onChange(of: customHFCachePath) { _, _ in schedulePathRescan() }
        .onReceive(NotificationCenter.default.publisher(for: .localModelsChanged)) { _ in
            refreshCounts()
        }
        .fileImporter(
            isPresented: $showHFCachePicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                customHFCachePath = url.path
            }
        }
    }

    private var foundCaption: String {
        if isScanning { return L("Scanning…") }
        let count = hfCount + lmStudioCount + customFolderCount
        return count == 1 ? L("1 model found on this Mac") : L("\(count) models found on this Mac")
    }

    private var hfCachePathControl: some View {
        SettingsFieldRow(
            label: "Folder to Use",
            hint:
                "Leave empty to look in the usual places: ~/models, HF_HUB_CACHE, HF_HOME/hub and ~/.cache/huggingface/hub."
        ) {
            HStack(spacing: theme.space.s8) {
                SettingsTextField(
                    placeholder: defaultHFCacheDisplayPath,
                    text: $customHFCachePath,
                    monospaced: true,
                    onSubmit: rescan
                )

                SettingsIconButton(
                    "folder.badge.gearshape",
                    help: "Choose a folder",
                    size: .compact
                ) {
                    showHFCachePicker = true
                }

                if !customHFCachePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    SettingsIconButton(
                        "arrow.counterclockwise",
                        help: "Use the usual Hugging Face locations",
                        size: .compact
                    ) {
                        customHFCachePath = ""
                    }
                }
            }
        }
    }

    private func refreshCounts() {
        Task.detached(priority: .utility) {
            let models = ExternalModelLocator.models()
            let report = ExternalModelLocator.lastScanReport()
            let hf = models.filter {
                $0.externalSource == ExternalModelLocator.Source.huggingFaceCache.rawValue
            }.count
            let lmStudio = models.filter {
                $0.externalSource == ExternalModelLocator.Source.lmStudio.rawValue
            }.count
            let custom = models.filter {
                $0.externalSource == ExternalModelLocator.Source.customModelFolder.rawValue
            }.count
            await MainActor.run {
                self.scanReport = report
                self.hfCount = hf
                self.lmStudioCount = lmStudio
                self.customFolderCount = custom
            }
        }
    }

    private func rescan() {
        pathRescanTask?.cancel()
        guard !isScanning else {
            needsRescanAfterCurrent = true
            return
        }

        isScanning = true
        Task.detached(priority: .utility) {
            ExternalModelLocator.rescan()
            await MainActor.run {
                self.isScanning = false
                self.refreshCounts()
                if self.needsRescanAfterCurrent {
                    self.needsRescanAfterCurrent = false
                    self.rescan()
                }
            }
        }
    }

    private func schedulePathRescan() {
        pathRescanTask?.cancel()
        pathRescanTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            rescan()
        }
    }

    private func skippedSummary(_ item: ExternalModelLocator.Skipped) -> String {
        let name = item.repoId ?? URL(fileURLWithPath: item.path).lastPathComponent
        return "\(name): \(item.reason.title)"
    }

    private var defaultHFCacheDisplayPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
            .path
            .replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }
}
