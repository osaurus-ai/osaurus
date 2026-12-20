//
//  WorkflowDetailParts.swift
//  osaurus
//
//  The pieces of a workflow's page that watch runs going now (the header's
//  Run or Stop, the running card) and the ones it lays out with (a
//  settings row that opens in place, the step line).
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

/// One setting of a workflow, a line until opened: its name, what it is
/// set to now, and a chevron. Click opens it in place.
struct WorkflowSettingRow<Content: View>: View {
    @Environment(\.theme) private var theme
    let title: String
    let value: String
    var isProblem = false
    let isOpen: Bool
    let onToggle: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s0) {
            Button(action: onToggle) {
                HStack(spacing: theme.space.s10) {
                    Text(verbatim: title)
                        .font(SettingsFont.compactLabel)
                        .foregroundStyle(theme.text.primary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: theme.space.s8)
                    Text(verbatim: value)
                        .font(SettingsFont.caption)
                        .foregroundStyle(isProblem ? theme.statusInk(.warning) : theme.text.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.right")
                        .glyphSize(.tiny, weight: .semibold)
                        .foregroundStyle(theme.text.tertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, theme.space.s16)
                .padding(.vertical, theme.space.s10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(isHovered && !isOpen ? theme.surface.hover : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .accessibilityValue(Text(verbatim: value))
            .accessibilityAddTraits(isOpen ? .isSelected : [])
            if isOpen {
                content()
                    .padding(.horizontal, theme.space.s16)
                    .padding(.top, theme.space.s4)
                    .padding(.bottom, theme.space.s16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            }
        }
    }
}

/// How it works at a glance: what starts it, each step with its kind's
/// icon (the kind in words on hover), and what it gives back, on one line
/// top to bottom.
struct WorkflowDetailStepLine: View {
    @Environment(\.theme) private var theme
    let start: String
    let steps: [WorkflowSummary.Step]
    let end: String

    private static var node: CGFloat { 11 }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            row(start, step: nil)
            ForEach(steps) { step in
                row(step.name, step: step)
            }
            row(end, step: nil)
        }
        .background(alignment: .leading) {
            Rectangle()
                .fill(theme.border.strong)
                .frame(width: 1.5)
                .padding(.leading, Self.node / 2 - 0.75)
                .padding(.vertical, theme.space.s8)
        }
        .accessibilityElement(children: .combine)
    }

    private func row(_ title: String, step: WorkflowSummary.Step?) -> some View {
        let isEdge = step == nil
        return HStack(spacing: theme.space.s12) {
            Group {
                if isEdge {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(theme.text.tertiary)
                } else {
                    Circle()
                        .fill(theme.surface.canvas)
                        .overlay(Circle().strokeBorder(theme.text.tertiary, lineWidth: 1.5))
                }
            }
            .frame(width: Self.node, height: Self.node)
            .accessibilityHidden(true)
            Text(verbatim: title)
                .font(SettingsFont.rowDescription)
                .foregroundStyle(isEdge ? theme.text.secondary : theme.text.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: theme.space.s8)
            if let step {
                Image(systemName: step.icon)
                    .glyphSize(.footnote, weight: .medium)
                    .foregroundStyle(theme.text.tertiary)
                    .frame(width: theme.space.s16)
                    .help(Text(verbatim: step.kind))
                    .accessibilityLabel(Text(verbatim: step.kind))
            }
        }
    }
}
