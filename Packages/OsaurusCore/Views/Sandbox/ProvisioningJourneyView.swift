//
//  ProvisioningJourneyView.swift
//  osaurus
//
//  The first-time "Setting up the sandbox" page, driven by
//  `SandboxManager.State.journey`. Reads top to bottom:
//
//    what the sandbox is · overall progress (with Cancel) · a failure, if
//    any · the two phases (Download, then Start Up) with their steps ·
//    what the sandbox does for you
//
//  Falls back to the scalar `provisioningPhase` / `provisioningProgress`
//  when the journey is `nil`, so a start that bypasses `beginJourney`
//  still shows progress.
//

import SwiftUI

#if os(macOS)

    struct ProvisioningJourneyView: View {
        @ObservedObject private var sandboxState = SandboxManager.State.shared
        @Environment(\.theme) private var theme

        /// External error surface from `SandboxView.performProvision`.
        let provisionError: String?
        let onRetry: () -> Void
        /// Nil once nothing is running to cancel.
        var onCancel: (() -> Void)? = nil
        var onCopyDetails: (() -> Void)? = nil
        var onOpenTroubleshooting: (() -> Void)? = nil

        private var isSeatbelt: Bool { SandboxBackend.current == .seatbelt }

        var body: some View {
            ScrollView {
                SettingsPageContent {
                    intro
                    progressCard
                    if let provisionError {
                        errorCallout(provisionError)
                    }
                    if let journey = sandboxState.journey {
                        phases(journey)
                    }
                    benefitsSection
                }
            }
        }

        // MARK: - Intro

        private var intro: some View {
            HStack(alignment: .top, spacing: theme.space.s16) {
                SettingsIconTile(icon: "shippingbox", size: 40, tint: theme.action.primary.default.background)
                VStack(alignment: .leading, spacing: theme.space.s6) {
                    Text("Setting up the sandbox", bundle: .module)
                        .font(SettingsFont.sectionTitle)
                        .foregroundColor(theme.text.primary)
                        .accessibilityAddTraits(.isHeader)
                    Text(LocalizedStringKey(introMessage), bundle: .module)
                        .font(SettingsFont.body)
                        .foregroundColor(theme.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(
                        "The first setup downloads everything once and takes a few minutes. After that, the sandbox starts in seconds.",
                        bundle: .module
                    )
                    .font(SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        private var introMessage: String {
            isSeatbelt
                ? "The sandbox is where agents run commands and code. On this Mac it confines them to one workspace folder, so they can't change anything else."
                : "The sandbox is a small Linux computer that runs inside your Mac. Agents run their commands and code there, each in its own container, so they can install tools and change files without touching the rest of your Mac."
        }

        // MARK: - Overall progress

        private var progressCard: some View {
            let journey = sandboxState.journey
            let fraction = journey?.overallFraction ?? sandboxState.provisioningProgress
            let failed = provisionError != nil || journey?.failed == true
            return VStack(alignment: .leading, spacing: theme.space.s12) {
                HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
                    Text(verbatim: headline(journey: journey, failed: failed))
                        .font(SettingsFont.rowTitle)
                        .foregroundColor(theme.text.primary)
                    if !failed, let fraction {
                        Text(verbatim: "\(Int((fraction * 100).rounded()))%")
                            .font(SettingsFont.rowDescription)
                            .foregroundColor(theme.text.secondary)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                    }
                    Spacer(minLength: theme.space.s8)
                    if !failed, let remaining = journey?.remainingTotalSeconds {
                        Text("≈ \(Self.formatEta(remaining)) remaining", bundle: .module)
                            .font(SettingsFont.rowDescription)
                            .foregroundColor(theme.text.tertiary)
                            .monospacedDigit()
                    }
                }

                SettingsProgressBar(
                    value: fraction,
                    tint: failed ? theme.status.error.foreground : theme.action.primary.default.background,
                    height: 6
                )

                HStack(alignment: .center, spacing: theme.space.s12) {
                    elapsedLabel(journey: journey)
                    if !failed, let activity = sandboxState.currentActivity, !activity.isEmpty {
                        Text(verbatim: activity)
                            .font(SettingsFont.monoSmall)
                            .foregroundColor(theme.text.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: theme.space.s8)
                    if provisionError == nil, let onCancel {
                        SettingsButton(
                            .secondary,
                            "Cancel",
                            size: .compact,
                            help: "Stops setup. Downloads pick up where they left off next time.",
                            action: onCancel
                        )
                    }
                }

                if !failed {
                    Text(
                        "You can leave this page. Setup keeps going, and an agent waiting on the sandbox carries on once it's ready.",
                        bundle: .module
                    )
                    .font(SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(theme.space.s16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .settingsChrome(.card)
        }

        private func headline(journey: ProvisioningJourney?, failed: Bool) -> String {
            if failed { return L("Setup didn't finish") }
            guard let journey else {
                return sandboxState.provisioningPhase ?? L("Getting ready…")
            }
            let statuses = SetupPhase.allCases.map { $0.status(in: journey) }
            if let active = SetupPhase.allCases.first(where: { $0.status(in: journey) == .active }) {
                return active == .download ? L("Downloading the sandbox…") : L("Starting the sandbox…")
            }
            if statuses.allSatisfy({ $0 == .done || $0 == .cached || $0 == .absent }) {
                return L("Almost ready…")
            }
            return L("Getting ready…")
        }

        @ViewBuilder
        private func elapsedLabel(journey: ProvisioningJourney?) -> some View {
            if let startedAt = journey?.startedAt, journey?.finishedAt == nil {
                HStack(spacing: theme.space.s4) {
                    Image(systemName: "clock")
                        .glyphSize(.footnote)
                    // Counts up MM:SS; the default `countsDown: true` would
                    // count down to `.distantFuture`.
                    Text(timerInterval: startedAt ... .distantFuture, countsDown: false, showsHours: false)
                        .font(SettingsFont.rowDescription)
                        .monospacedDigit()
                }
                .foregroundColor(theme.text.tertiary)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text("Time elapsed", bundle: .module))
            }
        }

        // MARK: - Failure

        private func errorCallout(_ message: String) -> some View {
            SettingsCallout(
                icon: "xmark.octagon.fill",
                title: "The sandbox couldn't be set up",
                message: message,
                verbatimMessage: true,
                tone: .error
            ) {
                SettingsButton(.primary, "Retry", icon: "arrow.clockwise", size: .compact, action: onRetry)
                if let onCopyDetails {
                    SettingsButton(.secondary, "Copy Details", icon: "doc.on.doc", size: .compact, action: onCopyDetails)
                }
                if let onOpenTroubleshooting {
                    SettingsButton(.tertiary, "Open Troubleshooting", size: .compact, action: onOpenTroubleshooting)
                }
            }
        }

        // MARK: - Phases

        /// Download, then Start Up, side by side so the order reads left to
        /// right. Asset steps run concurrently, so each running row carries
        /// its own progress.
        private func phases(_ journey: ProvisioningJourney) -> some View {
            HStack(alignment: .top, spacing: theme.settingsSectionGap) {
                ForEach(SetupPhase.allCases) { phase in
                    let steps = phase.steps(in: journey)
                    if !steps.isEmpty {
                        SettingsSection(
                            title: phase.title,
                            subtitle: phase.subtitle,
                            icon: phase.icon,
                            accessory: { phaseChip(phase.status(in: journey)) }
                        ) {
                            ForEach(steps) { step in
                                StepRow(step: step, isActive: step.status == .inProgress)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .top)
                    }
                }
            }
        }

        private func phaseChip(_ status: SetupPhase.Status) -> some View {
            Group {
                switch status {
                case .active: StatusChip(L("In progress"), tone: .info, showsDot: true, pulses: true)
                case .done: StatusChip(L("Done"), tone: .success, showsDot: true)
                case .cached: StatusChip(L("Already on this Mac"), tone: .neutral, icon: "checkmark")
                case .failed: StatusChip(L("Failed"), tone: .error, showsDot: true)
                case .waiting, .absent: StatusChip(L("Waiting"), tone: .neutral, showsDot: true)
                }
            }
        }

        // MARK: - What the sandbox does

        private var benefitsSection: some View {
            SettingsSection(title: "What the sandbox does") {
                benefitRow(
                    icon: "lock.shield",
                    title: isSeatbelt ? "Confined to its workspace" : "Kept apart from your Mac",
                    description: isSeatbelt
                        ? "Agent commands can only write to the sandbox workspace folder."
                        : "Commands, installs and file changes stay inside the sandbox. Agents only see their own home folder and the shared folder."
                )
                if !isSeatbelt {
                    benefitRow(
                        icon: "person.2",
                        title: "A container for each agent",
                        description: "Each agent gets its own Linux user, packages and home folder, so one agent's setup never breaks another's."
                    )
                }
                benefitRow(
                    icon: "network",
                    title: "Network you decide",
                    description: "Each agent's Sandbox settings choose whether its commands can reach the internet, only certain domains, or nothing."
                )
            }
        }

        private func benefitRow(icon: String, title: String, description: String) -> some View {
            SettingsRow(title: title, description: description) {
                SettingsIconTile(icon: icon)
            } trailing: {
                EmptyView()
            }
        }

        // MARK: - Helpers

        /// "<1m" if seconds ≤ 60, else "Xm Ys" with seconds dropped past 5 min.
        /// `nonisolated` so non-SwiftUI callers (tests, the post-start tasks
        /// card) can use it without an implicit MainActor hop.
        nonisolated static func formatEta(_ seconds: Double) -> String {
            ProvisioningJourney.formatEta(seconds)
        }
    }

    // MARK: - Phases

    /// The two parts of setup a person can tell apart: getting the files,
    /// then bringing the sandbox up.
    private enum SetupPhase: CaseIterable, Identifiable {
        case download
        case startUp

        enum Status: Equatable { case absent, waiting, active, done, cached, failed }

        var id: Self { self }

        var stepIDs: [ProvisioningStepID] {
            switch self {
            case .download: return [.downloadKernel, .downloadInitFS, .extractKernel, .createContainer]
            case .startUp: return [.startBridge, .startContainer, .configureSandbox, .verifyPlugins]
            }
        }

        var title: String {
            switch self {
            case .download: return "Download"
            case .startUp: return "Start Up"
            }
        }

        var subtitle: String {
            switch self {
            case .download:
                return "The Linux kernel and system the sandbox runs. Downloaded once and kept on this Mac."
            case .startUp:
                return "Boots the sandbox and connects it to Osaurus so agents can use it."
            }
        }

        var icon: String {
            switch self {
            case .download: return "arrow.down.circle"
            case .startUp: return "power"
            }
        }

        func steps(in journey: ProvisioningJourney) -> [ProvisioningStepState] {
            journey.steps.filter { stepIDs.contains($0.id) }
        }

        func status(in journey: ProvisioningJourney) -> Status {
            let steps = steps(in: journey)
            if steps.isEmpty { return .absent }
            if steps.contains(where: { $0.status == .failed }) { return .failed }
            if steps.allSatisfy({ $0.status == .skipped }) { return .cached }
            if steps.allSatisfy({ $0.status == .completed || $0.status == .skipped }) { return .done }
            if steps.contains(where: { $0.status == .inProgress || $0.status == .completed }) { return .active }
            return .waiting
        }
    }

    // MARK: - Step Row

    private struct StepRow: View {
        let step: ProvisioningStepState
        let isActive: Bool

        @Environment(\.theme) private var theme

        var body: some View {
            VStack(alignment: .leading, spacing: theme.space.s6) {
                HStack(spacing: theme.space.s8) {
                    statusIcon
                        .frame(width: 16)
                    Text(step.label)
                        .componentInspectionText(49, role: .label, fallback: .label, weight: isActive ? 600 : 400, theme: theme)
                        .foregroundColor(labelColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: theme.space.s8)
                    trailingText
                }

                if isActive {
                    activeProgress
                        .padding(.leading, theme.space.s24)
                }
            }
            .accessibilityElement(children: .combine)
        }

        @ViewBuilder
        private var trailingText: some View {
            if isActive {
                if let eta = step.etaSeconds, eta > 0 {
                    Text("≈ \(ProvisioningJourneyView.formatEta(eta))", bundle: .module)
                        .font(SettingsFont.rowDescription)
                        .foregroundColor(theme.text.tertiary)
                        .monospacedDigit()
                }
            } else if step.status == .skipped {
                Text("Cached", bundle: .module)
                    .font(SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
            } else if step.status == .completed, let elapsed = stepElapsed {
                Text(ProvisioningJourneyView.formatEta(elapsed))
                    .font(SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
                    .monospacedDigit()
            }
        }

        @ViewBuilder
        private var activeProgress: some View {
            VStack(alignment: .leading, spacing: theme.space.s4) {
                SettingsProgressBar(value: step.progress, tint: theme.action.primary.default.background)

                if let total = step.bytesTotal, total > 0 {
                    Text(
                        SandboxManager.formatByteActivity(
                            bytes: step.bytesProcessed ?? 0,
                            total: total,
                            bytesPerSecond: step.bytesPerSecond
                        )
                    )
                    .font(SettingsFont.monoSmall)
                    .foregroundColor(theme.text.tertiary)
                    .lineLimit(1)
                } else if let detail = step.detail, !detail.isEmpty, detail != step.label {
                    Text(detail)
                        .font(SettingsFont.rowDescription)
                        .foregroundColor(theme.text.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }

        @ViewBuilder
        private var statusIcon: some View {
            switch step.status {
            case .completed:
                Image(systemName: "checkmark.circle.fill")
                    .glyphSize(.body)
                    .foregroundColor(theme.status.success.foreground)
            case .skipped:
                Image(systemName: "checkmark.circle")
                    .glyphSize(.body)
                    .foregroundColor(theme.text.tertiary)
            case .inProgress:
                SettingsSpinner(size: .mini)
            case .pending:
                Image(systemName: "circle")
                    .glyphSize(.body)
                    .foregroundColor(theme.text.tertiary)
            case .failed:
                Image(systemName: "xmark.octagon.fill")
                    .glyphSize(.body)
                    .foregroundColor(theme.status.error.foreground)
            }
        }

        private var labelColor: Color {
            switch step.status {
            case .completed, .skipped, .inProgress: return theme.text.primary
            case .pending: return theme.text.tertiary
            case .failed: return theme.status.error.foreground
            }
        }

        private var stepElapsed: Double? {
            guard let start = step.startedAt, let end = step.finishedAt else { return nil }
            let seconds = end.timeIntervalSince(start)
            return seconds > 0 ? seconds : nil
        }
    }

    extension ProvisioningJourneyView {
        @MainActor static func inspectionRows() -> some View {
            let theme = ThemeManager.shared.currentTheme
            return VStack(alignment: .leading, spacing: theme.space.s12) {
                StepRow(step: .init(id: .downloadKernel, label: "Local download display", status: .inProgress, progress: 0.5, bytesProcessed: 32_000_000, bytesTotal: 64_000_000, bytesPerSecond: 8_000_000, etaSeconds: 4), isActive: true)
                StepRow(step: .init(id: .downloadInitFS, label: "Cached local display", status: .skipped), isActive: false)
                StepRow(step: .init(id: .createContainer, label: "Failed local display", status: .failed), isActive: false)
            }
        }
    }
#endif
