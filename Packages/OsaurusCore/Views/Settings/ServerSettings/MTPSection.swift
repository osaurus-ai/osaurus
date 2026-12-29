//
//  MTPSection.swift
//  osaurus
//
//  Speculative Decoding controls for the Server settings pages.
//  Native MTP launch is host-resolved per request via
//  `resolvedMTPDraftStrategy(...)`; values here persist and validate.
//

@preconcurrency import MLXLMCommon
import SwiftUI

struct MTPSection: View {
    @Binding var draft: VMLXServerRuntimeSettings
    @Environment(\.theme) private var theme

    /// What the engine ACTUALLY resolved for each loaded model, captured at
    /// that model's load. Not derived from `draft` — a second, independent
    /// derivation in the UI could disagree with the one the engine ran, and
    /// the user would have no way to tell which was real.
    @State private var loadedModels: [ModelRuntime.ModelCacheSummary] = []

    /// By-WEIGHT MTP capability for models still loading, so the detector
    /// shows during warmup instead of only after it resolves. Populated
    /// off-main from `MTPBundleInspector.inspect` (weights, not config —
    /// configs lie: JANG_1L has no `mtp` field; a 27B index omitted its 31
    /// mtp.* tensors). The engine launch policy determines architecture support.
    @State private var loadingMTP: [ModelRuntime.LoadingModelMTPStatus] = []
    /// Memo so a loading bundle's headers are read once, not every 2s poll.
    @State private var mtpInspectCache: [String: ModelRuntime.LoadingModelMTPStatus] = [:]

    /// Metadata for the currently selected drafter folder, re-read
    /// whenever the path changes. `nil` when nothing is selected or the
    /// folder is not a DFlash 2 drafter.
    private var drafterInfo: VMLXDFlash2DrafterInfo? {
        guard let path = draft.mtp.dflash2DrafterPath, !path.isEmpty else { return nil }
        return VMLXDFlash2DrafterInfo.read(at: URL(fileURLWithPath: path))
    }

    /// Where the matching drafter is published. Shown only until one is
    /// selected, so the first-run path is "download, then choose folder"
    /// rather than "go find this yourself".
    static let drafterDownloadURL = URL(
        string: "https://huggingface.co/incoai/Qwen3.8-27B-DFlash2")!

    private var drafterProblem: String? {
        guard let path = draft.mtp.dflash2DrafterPath, !path.isEmpty else { return nil }
        if !FileManager.default.fileExists(atPath: path) {
            return L("That folder no longer exists.")
        }
        if drafterInfo == nil {
            return L("Not a DFlash 2 drafter — no selector in its config.json.")
        }
        return nil
    }

    var body: some View {
        ServerSettingsCard(
            section: .speculative,
            status: .engineReady,
            blurb:
                "Draft tokens with a fast helper model and verify with the main model in a single step. Engaged per request when the model supports it."
        ) {
            SettingsRow(
                title: "Mode",
                description:
                    "Default follows the model’s adaptive policy, including compatible bundled DFlash 2, DFly 2, or DSpark. Off disables speculation. On requests a compatible drafter or supported adaptive native MTP. Speed depends on the model and workload."
            ) {
                AssignedBaseSegmentedPicker(
                    selection: Binding(
                        get: {
                            switch draft.mtp.mode {
                            case .off: VMLXMTPServerMode.off
                            case .familyDefault: VMLXMTPServerMode.familyDefault
                            default: VMLXMTPServerMode.auto
                            }
                        },
                        set: { mode in
                            var selection = draft.mtp
                            selection.mode = mode
                            draft.mtp = NativeMTPSelectionDefault.adaptiveSelection(selection)
                        }
                    ),
                    options: [
                        .init(VMLXMTPServerMode.off, "Off (AR)"), .init(VMLXMTPServerMode.familyDefault, "Default"),
                        .init(VMLXMTPServerMode.auto, "On (Adaptive)"),
                    ]
                )
                .fixedSize()
                .accessibilityLabel(Text("Mode", bundle: .module))
            }

            SettingsToggle(
                title: "Keep Draft Cache Separate",
                description: "Engine invariant. Disabling produces a validation error.",
                isOn: $draft.mtp.keepDraftCacheSeparate
            )

            SettingsToggle(
                title: "Only Accepted Tokens Enter Base Cache",
                description: "Engine invariant. Disabling produces a validation error.",
                isOn: $draft.mtp.acceptedTokensOnlyEnterBaseCache
            )

            SettingsFieldRow(
                label: "DFlash 2 Drafter",
                hint:
                    "The drafter must match the target model. A compatible selected or bundled DFlash 2, DFly 2, or DSpark drafter takes priority over native MTP. Incompatible folders are ignored; the resolved model state is shown below."
            ) {
                VStack(alignment: .leading, spacing: theme.space.s8) {
                    HStack(spacing: theme.space.s8) {
                        Button(drafterInfo == nil ? L("Choose Folder…") : L("Change…")) {
                            chooseDrafterFolder()
                        }
                        .assignedSettingsButtonStyle(.secondary)

                        if drafterInfo == nil {
                            Link(
                                L("Qwen 27B drafter…"),
                                destination: Self.drafterDownloadURL
                            )
                            .textStyle(.footnote)
                        }

                        if draft.mtp.dflash2DrafterPath?.isEmpty == false {
                            Button(L("Remove")) {
                                draft.mtp.dflash2DrafterPath = nil
                                draft.mtp.dflash2BlockSize = nil
                            }
                            .assignedSettingsButtonStyle(.secondary)
                        }
                    }

                    if let path = draft.mtp.dflash2DrafterPath, !path.isEmpty {
                        Text(URL(fileURLWithPath: path).lastPathComponent)
                            .font(SettingsFont.smallLabel)
                            .foregroundColor(theme.text.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    if let problem = drafterProblem {
                        HStack(spacing: theme.space.s4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .glyphSize(.micro)
                            Text(problem).font(SettingsFont.rowDescription)
                        }
                        .foregroundColor(theme.status.error.foreground)
                    } else if let info = drafterInfo {
                        Text(info.summary)
                            .font(SettingsFont.rowDescription)
                            .foregroundColor(theme.text.tertiary)
                    } else {
                        Text(
                            L(
                                "No external folder selected. Compatible bundled drafters and the model’s native MTP policy still apply. Off (AR) disables speculation."
                            )
                        )
                        .textStyle(.footnote)
                        .foregroundColor(theme.text.tertiary)
                    }
                }
            }


            SettingsFieldRow(label: "Resolved Per Loaded Model") {
                resolvedStateRows
            }
        }
        .task {
            while !Task.isCancelled {
                loadedModels = await ModelRuntime.shared.cachedModelSummaries()
                // Early, by-WEIGHT MTP detection for in-flight loads so the
                // detector appears during warmup. File-only inspection runs
                // off-main (a heavy load never stalls the UI) and is memoized
                // per bundle. Architecture support comes from the engine policy.
                let loadingNames = await ModelRuntime.shared.loadingModelNames()
                let cache = mtpInspectCache
                let inspected: [ModelRuntime.LoadingModelMTPStatus] =
                    loadingNames.isEmpty
                    ? []
                    : await Task.detached {
                        loadingNames.compactMap { name in
                            cache[name] ?? ModelRuntime.inspectLoadingModelMTP(name: name)
                        }
                    }.value
                for status in inspected { mtpInspectCache[status.name] = status }
                // Resolved rows take over the moment the engine reports them;
                // only target-family loads surface early.
                let resolvedNames = Set(loadedModels.map(\.name))
                loadingMTP = inspected.filter {
                    $0.speculationAvailable && !resolvedNames.contains($0.name)
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: - What the engine actually resolved

    /// On is a request, not proof of activation. Show the engine's resolved
    /// strategy and reason rather than inferring activation from the picker.
    private var resolvedStateRows: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            // Models still warming: by-WEIGHT detection shown NOW, so the
            // section is never blank for the whole multi-minute load. The
            // resolved row replaces this the moment the engine reports it.
            ForEach(loadingMTP, id: \.name) { model in
                resolvedRow(
                    label: model.name,
                    value: model.speculationCapabilityDescription,
                    detail: "Warming up — \(model.statusLine)"
                )
            }
            if loadedModels.isEmpty && loadingMTP.isEmpty {
                resolvedRow(
                    label: "Resolved state",
                    value: "No model loaded",
                    detail:
                        "Speculative decoding is resolved at model load. Load a model to see what it settled on."
                )
            } else if loadedModels.isEmpty {
                EmptyView()
            } else {
                ForEach(loadedModels, id: \.name) { model in
                    resolvedRow(
                        label: model.name,
                        value: Self.resolvedValue(
                            depth: model.nativeMTPDepth,
                            strategy: model.draftStrategyDescription,
                            dflash2BlockSize: model.dflash2BlockSize),
                        detail: model.nativeMTPReason ?? model.nativeMTPStatus
                            ?? "Captured at this model's last load."
                    )
                }
            }
        }
    }

    /// "MTP depth 2" when it is live, otherwise the drafter that replaced it,
    /// otherwise a plain "Off" — never blank. A missing line is
    /// indistinguishable from a broken readout.
    static func resolvedValue(
        depth: Int?,
        strategy: String?,
        dflash2BlockSize: Int? = nil
    ) -> String {
        if let depth, depth > 0 { return "MTP depth \(depth)" }
        if let strategy, strategy != "none", !strategy.isEmpty {
            // Name the width. "dflash2" alone cannot distinguish a run at the
            // checkpoint's trained width from one pinned by Draft Tokens Per
            // Step, which is the whole point of that control.
            if let block = dflash2BlockSize, block > 0 {
                return "\(strategy) block \(block)"
            }
            return strategy
        }
        return "Off"
    }

    private func resolvedRow(label: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s2) {
            HStack(alignment: .firstTextBaseline, spacing: theme.space.s12) {
                Text(label)
                    .font(SettingsFont.smallLabel)
                    .foregroundStyle(theme.text.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(value)
                    .font(SettingsFont.monoSmall)
                    .textSelection(.enabled)
            }
            Text(detail)
                .font(SettingsFont.footnote)
                .foregroundStyle(theme.text.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(theme.space.s8)
        .settingsChrome(.inset)
    }

    /// AppKit `NSOpenPanel` rather than SwiftUI `.fileImporter`, matching
    /// the rest of Settings — the SwiftUI importer misbehaves in this
    /// window's presentation context.
    private func chooseDrafterFolder() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = L("Select a downloaded DFlash 2 drafter folder")
        panel.prompt = L("Select")
        if let existing = draft.mtp.dflash2DrafterPath, !existing.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: existing).deletingLastPathComponent()
        }

        Task { @MainActor in
            guard await panel.beginModal() == .OK, let url = panel.url else { return }
            // The path is stored even when the folder turns out not to be
            // a drafter, so the pane can explain what is wrong instead of
            // silently discarding what the user picked.
            draft.mtp.dflash2DrafterPath = url.path
            draft.mtp.dflash2BlockSize = nil
        }
    }
}
