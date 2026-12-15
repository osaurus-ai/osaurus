//
//  DownloadActivityPresentation.swift
//  osaurus
//
//  Words and glyphs for a download's source and phase, shared by the Local
//  Models table, its detail panel, and the language model detail view.
//

import SwiftUI

extension DownloadActivity.Route {
    var symbol: String {
        switch self {
        case .nearby: "desktopcomputer"
        case .internet: "globe"
        case .mixed: "arrow.triangle.branch"
        }
    }

    /// Short line for a detail panel.
    var sourceLine: String {
        switch self {
        case .nearby(let hosts):
            return L("From \(DownloadActivity.list(hosts)) on this network")
        case .internet:
            return L("From Hugging Face over the internet")
        case .mixed(let hosts):
            return L("From \(DownloadActivity.list(hosts)) and Hugging Face")
        }
    }

    /// Tooltip for the table's glyph.
    var help: String {
        switch self {
        case .nearby(let hosts):
            return L("Copying from \(DownloadActivity.list(hosts)) on this network. No internet bandwidth is used.")
        case .internet:
            return L("Downloading from Hugging Face over the internet.")
        case .mixed(let hosts):
            return L(
                "Copying from \(DownloadActivity.list(hosts)) on this network; some files come from Hugging Face over the internet."
            )
        }
    }
}

extension DownloadActivity {
    static func list(_ hosts: [String]) -> String {
        ListFormatter.localizedString(byJoining: hosts)
    }

    /// Replaces the percentage in the table while nothing is moving; nil
    /// while bytes are transferring.
    var phaseLabel: String? {
        switch phase {
        case .transferring: nil
        case .listingFiles: L("Listing files…")
        case .checkingFiles(let done, let total): L("Checking \(done)/\(total)")
        case .waitingForHost(let host): L("Waiting for \(host)")
        case .verifying: L("Verifying…")
        case .finalizing: L("Finishing…")
        }
    }

    /// The phase in a sentence, for the detail panel; nil while bytes are
    /// transferring.
    var phaseDetail: String? {
        switch phase {
        case .transferring:
            return nil
        case .listingFiles:
            return L("Listing the model's files…")
        case .checkingFiles(let done, let total):
            return L("Checking files already on this Mac (\(done) of \(total))…")
        case .waitingForHost(let host):
            return L(
                "Waiting for \(host), which is busy sending other files. Nothing is wrong; the copy continues when it has room."
            )
        case .verifying:
            return L("Verifying checksums of the files that just arrived…")
        case .finalizing:
            return L("Finishing up: final checks and installing…")
        }
    }

    /// Why some files come from Hugging Face; nil when none fell back.
    var fallbackNote: String? {
        let notes = fallbacks.map(\.note)
        return notes.isEmpty ? nil : notes.joined(separator: "\n")
    }
}

extension DownloadActivity.Fallback {
    var note: String {
        switch reason {
        case .hostCopyDiffers(let host):
            return L(
                "\(fileCount) file(s) are coming from Hugging Face: \(host)'s copy doesn't match the current version."
            )
        case .hostLacksFile(let host):
            return L("\(fileCount) file(s) are coming from Hugging Face: \(host)'s copy doesn't include them.")
        case .noChecksum:
            return L(
                "\(fileCount) file(s) are coming from Hugging Face: it lists no checksum to check a nearby copy against."
            )
        case .hostGone(let host):
            return L("Downloading from Hugging Face: \(host) is no longer sharing this model on this network.")
        case .transferFailed(let host, let message):
            return L("\(fileCount) file(s) switched to Hugging Face after the copy from \(host) failed: \(message)")
        case .nearbyOff:
            return L("Downloading from Hugging Face: finding models on nearby Macs is turned off.")
        }
    }
}

/// Whole percent for a progress line: never "100%" before the download
/// is actually done.
enum DownloadProgressText {
    static func percent(_ progress: Double) -> String {
        "\(DownloadActivity.percent(progress))%"
    }
}

/// Where a download comes from, what it is doing while the bar isn't
/// moving, and why any files fell back to the internet, for a detail
/// panel's progress footer.
struct DownloadActivitySummary: View {
    @Environment(\.theme) private var theme

    let activity: DownloadActivity
    var isPaused = false

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s4) {
            if let route = activity.route {
                HStack(spacing: theme.space.s6) {
                    DownloadRouteGlyph(route: route)
                        .accessibilityHidden(true)
                    Text(verbatim: route.sourceLine)
                        .font(SettingsFont.caption)
                        .foregroundColor(theme.text.secondary)
                        .lineLimit(2)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("download-source")
            }
            if !isPaused, let detail = activity.phaseDetail {
                Text(verbatim: detail)
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("download-phase")
            }
            if let note = activity.fallbackNote {
                Text(verbatim: note)
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.status.warning.foreground)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("download-fallback")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The source glyph beside a download's progress: a nearby Mac, the
/// internet, or both.
struct DownloadRouteGlyph: View {
    @Environment(\.theme) private var theme

    let route: DownloadActivity.Route

    var body: some View {
        Image(systemName: route.symbol)
            .glyphSize(.footnote)
            .foregroundColor(Self.tint(route, theme: theme) ?? theme.text.secondary)
            .help(Text(verbatim: route.help))
            .accessibilityLabel(Text(verbatim: route.sourceLine))
    }

    /// The progress bar fill for `route`: the info color for a copy that
    /// stays on this network, the default accent otherwise.
    static func tint(_ route: DownloadActivity.Route?, theme: any ThemeProtocol) -> Color? {
        guard case .nearby = route else { return nil }
        return theme.status.info.foreground
    }
}
