//
//  WorkflowDetailParts.swift
//  osaurus
//
//  The pieces of a workflow's page that watch runs going now (the header's
//  Run or Stop, the running card) and the ones it lays out with (an At a
//  Glance line, the numbered step list).
//

import SwiftUI

/// The header's one button: Stop while a run goes, Set Up… while setup
/// blocks it, else Run Now.
struct WorkflowDetailRunButton: View {
    @ObservedObject private var live = WorkflowLiveRuns.shared
    let workflow: InstalledWorkflow
    let needsSetup: Bool
    let onRun: () -> Void
    let onSetUp: () -> Void

    var body: some View {
        if let going = live.going(of: workflow.id).first {
            SettingsButton(.secondary, "Stop", icon: "stop.fill", help: "Stop this run") {
                WorkflowRunService.shared.cancel(going.id)
            }
        } else if needsSetup {
            SettingsButton(.primary, "Set Up…", icon: "wrench.and.screwdriver", help: "Finish setup so it can run", action: onSetUp)
        } else {
            SettingsButton(.primary, "Run Now", icon: "play.fill", help: AppShortcut.runWorkflow.help(L("Run now")), action: onRun)
                .keyboardShortcut(AppShortcut.runWorkflow.keys.keyboardShortcut)
                .allowsWindowActivationEvents(false)
        }
    }
}

/// The page's one status block: a run going now, else `fallback` (what
/// needs attention, an update, a name to pick).
struct WorkflowDetailStatusBlock<Fallback: View>: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var live = WorkflowLiveRuns.shared
    let workflow: InstalledWorkflow
    let onOpenRun: (UUID) -> Void
    @ViewBuilder let fallback: () -> Fallback

    var body: some View {
        if let going = live.going(of: workflow.id).first {
            running(going)
        } else {
            fallback()
        }
    }

    private func running(_ going: WorkflowLiveRuns.Summary) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s10) {
            HStack(spacing: theme.space.s8) {
                if going.isWaitingOnYou {
                    Image(systemName: "hand.raised.fill")
                        .glyphSize(.footnote, weight: .semibold)
                        .foregroundStyle(theme.statusInk(.warning))
                        .accessibilityHidden(true)
                } else {
                    SettingsSpinner(size: .mini)
                }
                Text(verbatim: going.progress(stepName: going.stepName(in: workflow.definition)))
                    .textStyle(.body, weight: 500)
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(1)
                WorkflowStartedByLabel(caller: going.caller)
                Spacer(minLength: theme.space.s8)
                SettingsButton(.secondary, going.isWaitingOnYou ? "Answer…" : "Open", size: .compact) {
                    onOpenRun(going.id)
                }
            }
            SettingsProgressBar(
                value: Double(max(0, going.step - 1)) / Double(max(1, going.stepCount)),
                tint: WorkflowRunStyle.color(going.status, theme: theme))
                .accessibilityLabel(Text("Progress", bundle: .module))
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s12)
        .settingsChrome(.card)
        .transition(.opacity)
    }
}

/// One line of At a Glance: a setting's name over how it is set now, and a
/// chevron. Click opens the tab that changes it.
struct WorkflowGlanceRow: View {
    @Environment(\.theme) private var theme
    let title: String
    let value: String
    var isProblem = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: theme.space.s10) {
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text(verbatim: title)
                        .font(SettingsFont.caption)
                        .foregroundStyle(theme.text.tertiary)
                    Text(verbatim: value)
                        .font(SettingsFont.rowDescription)
                        .foregroundStyle(isProblem ? theme.statusInk(.warning) : theme.text.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: theme.space.s8)
                Image(systemName: "chevron.right")
                    .glyphSize(.tiny, weight: .semibold)
                    .foregroundStyle(theme.text.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, theme.space.s16)
            .padding(.vertical, theme.space.s10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHovered ? theme.surface.hover : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .combine)
    }
}

/// How it works, a row each: what starts it, each step numbered as Flow
/// View numbers it with its kind's icon and the kind in words, and what it
/// gives back.
struct WorkflowDetailStepList: View {
    @Environment(\.theme) private var theme
    let start: String
    let steps: [WorkflowSummary.Step]
    let end: String

    var body: some View {
        VStack(spacing: theme.space.s0) {
            row(number: nil, icon: "square.and.pencil", title: start, kind: nil)
            ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                ThemeHairlineDivider(color: theme.border.subtle)
                row(number: index + 1, icon: step.icon, title: step.name, kind: step.kind)
            }
            ThemeHairlineDivider(color: theme.border.subtle)
            row(number: nil, icon: "gift", title: end, kind: nil)
        }
    }

    private func row(number: Int?, icon: String, title: String, kind: String?) -> some View {
        HStack(spacing: theme.space.s12) {
            Text(verbatim: number.map(String.init) ?? "")
                .font(SettingsFont.caption.monospacedDigit())
                .foregroundStyle(theme.text.tertiary)
                .frame(width: theme.space.s20, alignment: .trailing)
                .accessibilityHidden(number == nil)
            Image(systemName: icon)
                .glyphSize(.footnote, weight: .medium)
                .foregroundStyle(theme.text.secondary)
                .frame(width: theme.space.s24, height: theme.space.s24)
                .settingsChrome(.inset, radius: theme.radius.small)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(SettingsFont.rowDescription)
                .foregroundStyle(kind == nil ? theme.text.secondary : theme.text.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: theme.space.s8)
            if let kind {
                Text(verbatim: kind)
                    .font(SettingsFont.caption)
                    .foregroundStyle(theme.text.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

