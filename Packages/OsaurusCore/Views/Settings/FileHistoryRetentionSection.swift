//
//  FileHistoryRetentionSection.swift
//  osaurus
//
//  Settings card for how long per-chat file change history (the snapshots
//  behind Revert / `file_undo`) is kept. Lives on Privacy → Storage.
//

import SwiftUI

struct FileHistoryRetentionSection: View {

    @State private var retention: FileHistoryRetention = ChatConfigurationStore.load().fileHistoryRetention
    @State private var storedBytes: Int64?
    @State private var isClearing = false

    static let ageChoices: [Int?] = [nil, 90, 30]
    /// Decimal gigabytes so the menu reads "20 GB", matching how the size
    /// formatter (and Finder) label bytes — `20 << 30` renders as "21.47 GB".
    static let gigabyte: Int64 = 1_000_000_000
    static let sizeChoices: [Int64?] = [nil, 20 * gigabyte, 5 * gigabyte, 1 * gigabyte]

    var body: some View {
        SettingsSection(
            title: "File History",
            subtitle:
                "Every file an agent creates, edits, or deletes is snapshotted so it can be reverted from the chat's File Changes panel. Shell commands skip what the folder's .gitignore excludes and dependency or build folders such as node_modules, Pods and DerivedData. Folders still over 256 MB are never mirrored whole; only targeted files are snapshotted."
        ) {
            if let storedBytes, storedBytes > 0 {
                SettingsButton(.secondary, isClearing ? "Clearing..." : "Clear History", icon: "trash", size: .compact) {
                    clearHistory()
                }
                .disabled(isClearing)
            }
        } content: {
            SettingsToggle(
                title: "Save File History",
                description:
                    "Turn off to stop snapshotting agent file changes and remove cached folder shadows.",
                anchorId: "storage.fileHistory.enabled",
                isOn: enabledBinding
            )

            if retention.enabled {
                SettingsRow(
                    title: "Keep File History",
                    description: "Deleting a chat always deletes its file history.",
                    anchorId: "storage.fileHistory.retention"
                ) {
                    SettingsMenuPicker(selection: ageBinding) {
                        ForEach(Self.ageChoices, id: \.self) { days in
                            Text(Self.ageLabel(days)).tag(days)
                        }
                    }
                }

                SettingsRow(
                    title: "File History Size Limit",
                    description: usageHint,
                    anchorId: "storage.fileHistory.sizeLimit",
                    verbatimDescription: true
                ) {
                    SettingsMenuPicker(selection: sizeBinding) {
                        ForEach(Self.sizeChoices, id: \.self) { bytes in
                            Text(Self.sizeLabel(bytes)).tag(bytes)
                        }
                    }
                }

                unsnapshottedFolderRows
            }
        }
        .task { await refreshUsage() }
        .onReceive(NotificationCenter.default.publisher(for: .fileChangesDidChange)) { _ in
            Task { await refreshUsage() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .appConfigurationChanged)) { _ in
            retention.unsnapshottedFolders = UnsnapshottedFolders.all
        }
    }

    @ViewBuilder
    private var unsnapshottedFolderRows: some View {
        let description =
            "Shell commands in these folders run without asking when the folder is too large to snapshot, and their changes can't be reverted. Add a folder with Don't ask again for this folder on the approval card."
        if retention.unsnapshottedFolders.isEmpty {
            SettingsValueRow(
                title: "Folders Without Snapshots",
                value: L("None"),
                description: description,
                anchorId: "storage.fileHistory.unsnapshottedFolders"
            )
        } else {
            SettingsRow(
                title: "Folders Without Snapshots",
                description: description,
                anchorId: "storage.fileHistory.unsnapshottedFolders"
            ) {
                EmptyView()
            }
            ForEach(retention.unsnapshottedFolders, id: \.self) { folder in
                SettingsRow(title: folder, description: "", verbatimTitle: true) {
                    SettingsIconButton("xmark", help: "Remove", size: .compact, isDestructive: true) {
                        UnsnapshottedFolders.remove(folder)
                        retention.unsnapshottedFolders = UnsnapshottedFolders.all
                    }
                }
            }
        }
    }

    private var usageHint: String {
        let base = L("Past the limit, the oldest changes are cleared first; the most recent change is always kept.")
        guard let storedBytes else { return base }
        guard storedBytes > 0 else { return base + " " + L("Nothing is stored yet.") }
        let used = ByteCountFormatter.string(fromByteCount: storedBytes, countStyle: .file)
        return base + " " + L("Currently using \(used).")
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { retention.enabled },
            set: { retention.enabled = $0; save() }
        )
    }

    private func clearHistory() {
        guard !isClearing else { return }
        isClearing = true
        Task {
            _ = await FileChangeJournal.shared.clearAllHistory()
            await refreshUsage()
            isClearing = false
        }
    }

    private var ageBinding: Binding<Int?> {
        Binding(
            get: { retention.maxAgeDays },
            set: { retention.maxAgeDays = $0; save() }
        )
    }

    private var sizeBinding: Binding<Int64?> {
        Binding(
            get: { retention.maxBytes },
            set: { retention.maxBytes = $0; save() }
        )
    }

    private func save() {
        var config = ChatConfigurationStore.load()
        // The folder list changes from approval cards while this page is open.
        retention.unsnapshottedFolders = config.fileHistoryRetention.unsnapshottedFolders
        config.fileHistoryRetention = retention
        ChatConfigurationStore.save(config)
        let policy = retention
        Task {
            await FileChangeJournal.shared.performMaintenance(policy)
            await refreshUsage()
        }
    }

    private func refreshUsage() async {
        storedBytes = await FileChangeJournal.shared.storedBytes()
    }

    static func ageLabel(_ days: Int?) -> String {
        guard let days else { return L("Until the chat is deleted") }
        return L("For \(days) days")
    }

    static func sizeLabel(_ bytes: Int64?) -> String {
        guard let bytes else { return L("No limit") }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
