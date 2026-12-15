//
//  AgentAbilitiesOverviewView.swift
//  osaurus
//
//  The Abilities → Overview tab: one place to see and flip everything a
//  custom agent can do. A hero card shows how many abilities are on and a
//  live "estimated startup context" figure that responds to every toggle,
//  priced by `AgentAbilityContextPreview` through the same composer gates
//  the next real send will use. Capability cards below carry the on/off
//  state; deep configuration stays in the specialist tabs (Tools,
//  Subagents, Sandbox, Memory, Database) that the cards link into.
//
//  Motion: state changes animate with a soft spring and the estimate
//  animates numerically, but every animation collapses to a plain update
//  when Reduce Motion is on.
//

import SwiftUI

// MARK: - Overview Container

/// Ability cards for the Overview tab. Context usage lives in the shared
/// fixed card above every Abilities tab, including this one.
struct AgentAbilitiesOverviewView<Cards: View>: View {
    @ViewBuilder let cards: () -> Cards

    var body: some View {
        cards()
    }
}

// MARK: - Shared Context Card

/// Compact Abilities-navigation status. Details live in a popover instead of
/// expanding inline, preserving the destination's vertical workspace.
struct AgentAbilityContextPreviewBar: View {
    let preview: AgentAbilityContextPreview?
    let delta: Int?
    let enabledCount: Int
    let totalCount: Int

    @Environment(\.theme) private var theme
    @State private var showsDetails = false

    private static let popoverWidth: CGFloat = 360

    var body: some View {
        Button {
            showsDetails.toggle()
        } label: {
            HStack(spacing: theme.space.s6) {
                Image(systemName: "brain.head.profile")
                    .glyphSize(.footnote, weight: .semibold)
                    .foregroundColor(statusColor)
                Text("Context", bundle: .module)
                    .font(SettingsFont.chip)
                    .foregroundColor(theme.text.secondary)

                if let delta {
                    deltaChip(delta)
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }

                Text(compactEstimateText)
                    .font(SettingsFont.monoSmall)
                    .foregroundColor(theme.text.primary)
                    .contentTransition(.numericText())

                StatusChip(compactImpactLabel, tint: statusColor)

                Image(systemName: "chevron.down")
                    .glyphSize(.tiny, weight: .semibold)
                    .foregroundColor(theme.text.tertiary)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, theme.space.s8)
        .padding(.vertical, theme.space.s6)
        .settingsChrome(controlChrome)
        .localizedHelp("Show how much model context this agent uses")
        .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
            contextPopover
        }
    }

    private var contextPopover: some View {
        VStack(alignment: .leading, spacing: theme.space.s16) {
            popoverHeader
            if let preview {
                AgentAbilityContextDetailsView(
                    preview: preview,
                    estimateText: compactEstimateText,
                    summaryText: summaryText
                )
            } else {
                VStack(alignment: .leading, spacing: theme.space.s8) {
                    SettingsSkeletonBar(width: 140, height: 20)
                    SettingsSkeletonBar(height: 6)
                }
                .settingsShimmer()
            }
        }
        .padding(theme.settingsCardPadding)
        .frame(width: Self.popoverWidth)
    }

    private var popoverHeader: some View {
        HStack(spacing: theme.space.s10) {
            SettingsIconTile(icon: "brain.head.profile", tint: statusColor)
            VStack(alignment: .leading, spacing: theme.settingsTitleToDescription) {
                Text("Context impact", bundle: .module)
                    .font(SettingsFont.sectionTitle)
                    .foregroundColor(theme.text.primary)
                Text(verbatim: countsText)
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.text.tertiary)
            }
            Spacer(minLength: theme.space.s8)
            StatusChip(impactLabel, tint: statusColor)
        }
    }

    private var compactEstimateText: String {
        guard let preview else { return "…" }
        let low = AgentAbilityContextPreview.format(tokens: preview.lowTokens)
        if preview.isRange {
            let high = AgentAbilityContextPreview.format(tokens: preview.highTokens)
            return "~\(low)–\(high)"
        }
        return "~\(low)"
    }

    /// "7 of 16 abilities on · 2 workflows".
    private var countsText: String {
        let abilities =
            totalCount == 1
            ? L("\(enabledCount) of 1 ability on")
            : L("\(enabledCount) of \(totalCount) abilities on")
        guard let workflows = preview?.workflowCount, workflows > 0 else { return abilities }
        let workflowText = workflows == 1 ? L("1 workflow") : L("\(workflows) workflows")
        return "\(abilities) · \(workflowText)"
    }

    private var summaryText: String {
        guard let preview else {
            return L("Estimating how much of the model's working space this agent uses.")
        }
        if let fraction = preview.usableWindowFraction {
            return L(
                "This agent uses \(windowPercent(fraction)) of the model's working space before you start chatting."
            )
        }
        return L("This setup is loaded into the model before you start chatting.")
    }

    private var statusColor: Color {
        guard let preview else { return theme.action.primary.default.background }
        switch preview.severity {
        case .normal: return theme.action.primary.default.background
        case .warning: return theme.status.warning.foreground
        case .critical: return theme.status.error.foreground
        }
    }

    /// The compact control takes the status surface once the estimate is a
    /// concern, so the warning reads without opening the popover.
    private var controlChrome: SettingsChrome {
        switch preview?.severity {
        case .warning: return .status(.warning)
        case .critical: return .status(.error)
        case .normal, nil: return .control
        }
    }

    private var impactLabel: String {
        guard let preview else { return L("Estimating") }
        switch preview.severity {
        case .warning:
            return L("High impact")
        case .critical:
            return L("At the limit")
        case .normal:
            guard let fraction = preview.usableWindowFraction else {
                return L("Estimated")
            }
            return fraction < 0.10 ? L("Low impact") : L("Moderate impact")
        }
    }

    private var compactImpactLabel: String {
        guard let preview else { return "…" }
        switch preview.severity {
        case .warning: return L("High")
        case .critical: return L("Limit")
        case .normal:
            guard let fraction = preview.usableWindowFraction else { return L("Estimate") }
            return fraction < 0.10 ? L("Low") : L("Moderate")
        }
    }

    private func deltaChip(_ delta: Int) -> some View {
        let magnitude = AgentAbilityContextPreview.format(tokens: abs(delta))
        let text = delta > 0 ? "+\(magnitude)" : "−\(magnitude)"
        let color = delta > 0 ? theme.status.warning.foreground : theme.action.primary.default.background
        return StatusChip(text, tint: color)
    }

    private func windowPercent(_ fraction: Double) -> String {
        let pct = fraction * 100
        return pct < 1 ? "<1%" : "\(Int(pct.rounded()))%"
    }
}

/// The estimate, what it is made of (a composition bar over a color-keyed
/// legend), then plain-language notes on what context is and how the tool
/// mode affects it.
private struct AgentAbilityContextDetailsView: View {
    let preview: AgentAbilityContextPreview
    let estimateText: String
    let summaryText: String

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s16) {
            hero
            legend
            ThemeHairlineDivider(color: theme.rowRule)
            notes
        }
    }

    // MARK: Hero

    private var hero: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack(alignment: .firstTextBaseline, spacing: theme.space.s4) {
                Text(verbatim: estimateText)
                    .font(SettingsFont.detailTitle.monospacedDigit())
                    .foregroundColor(theme.text.primary)
                    .contentTransition(.numericText())
                Text("tokens", bundle: .module)
                    .font(SettingsFont.body)
                    .foregroundColor(theme.text.secondary)
            }
            SettingsCompositionBar(segments: segments)
            Text(verbatim: summaryText)
                .font(SettingsFont.rowDescription)
                .foregroundColor(theme.text.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var segments: [SettingsCompositionBar.Segment] {
        preview.categories.map {
            .init(id: $0.id, value: $0.tokens, tint: tint(for: $0.kind), projected: $0.isPerMessage)
        }
    }

    // MARK: Legend

    private var legend: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            ForEach(preview.categories) { category in
                HStack(spacing: theme.space.s8) {
                    SettingsLegendSwatch(tint: tint(for: category.kind), projected: category.isPerMessage)
                    Text(label(for: category.kind), bundle: .module)
                        .font(SettingsFont.caption)
                        .foregroundColor(theme.text.secondary)
                    if category.kind == .workflows, preview.workflowCount > 0 {
                        CountBadge(preview.workflowCount)
                    }
                    Spacer(minLength: theme.space.s8)
                    Text(verbatim: "~\(AgentAbilityContextPreview.format(tokens: category.tokens))")
                        .font(SettingsFont.monoSmall.monospacedDigit())
                        .foregroundColor(theme.text.primary)
                        .contentTransition(.numericText())
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func label(for kind: AgentAbilityContextPreview.Category.Kind) -> LocalizedStringKey {
        switch kind {
        case .instructions: return "Agent instructions"
        case .abilities: return "Enabled abilities"
        case .tools: return "Tool descriptions"
        case .workflows: return "Workflows"
        case .memory: return "Memory added per message (up to)"
        }
    }

    /// The same inks the chat's context budget uses where the categories
    /// overlap (instructions, tools, memory), so the two read alike.
    private func tint(for kind: AgentAbilityContextPreview.Category.Kind) -> Color {
        switch kind {
        case .instructions: return theme.dataInk(.indigo)
        case .abilities: return theme.dataInk(.teal)
        case .tools: return theme.dataInk(.orange)
        case .workflows: return theme.dataInk(.green)
        case .memory: return theme.dataInk(.blue)
        }
    }

    // MARK: Notes

    private var notes: some View {
        VStack(alignment: .leading, spacing: theme.space.s10) {
            if let notice = autoDisableNotice {
                note(icon: "exclamationmark.triangle.fill", tint: theme.status.warning.foreground) {
                    Text(verbatim: notice)
                }
            }
            note(icon: "info.circle", tint: theme.text.tertiary) {
                Text(
                    "Context is the model's working space. Agent instructions and tool descriptions use some of it before your first message; memory can add more on each turn. A larger setup can slow the first reply and leave less room for a very long conversation.",
                    bundle: .module
                )
            }
            note(icon: preview.toolMode == .auto ? "wand.and.stars" : "square.stack.3d.up", tint: theme.text.tertiary) {
                Text(toolModeExplanation, bundle: .module)
            }
        }
    }

    private func note<Content: View>(
        icon: String,
        tint: Color,
        @ViewBuilder text: () -> Content
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
            Image(systemName: icon)
                .glyphSize(.tiny, weight: .semibold)
                .foregroundColor(tint)
            text()
                .font(SettingsFont.footnote)
                .foregroundColor(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var toolModeExplanation: LocalizedStringKey {
        switch preview.toolMode {
        case .auto:
            return "Auto-discover keeps this smaller by loading other assigned tools only when they are needed."
        case .manual:
            return "Manual mode includes every assigned tool, so assigning more tools increases context use."
        }
    }

    private var autoDisableNotice: String? {
        guard let info = preview.disable, info.disabledTools || info.disabledMemory else {
            return nil
        }
        let what: String
        switch (info.disabledTools, info.disabledMemory) {
        case (true, true): what = L("Tools and Memory were")
        case (true, false): what = L("Tools were")
        default: what = L("Memory was")
        }
        let model = info.modelId ?? L("this model")
        return String(
            format: L("%@ turned off for %@ because its working space is too small."),
            what,
            model
        )
    }
}
