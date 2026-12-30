//
//  OrchestratorModeChip.swift
//  osaurus
//
//  Switches the Orchestrator between its two modes from the composer.
//

import Combine
import SwiftUI

/// The switch outside Settings. It is offered once the user has turned agent
/// mode on in Settings; until then the beta stays out of sight.
@MainActor
enum OrchestratorModeSwitch {
    static var current: OrchestratorMode { DefaultAgentConfigurationStore.load().orchestratorMode }

    static var isOffered: Bool { DefaultAgentConfigurationStore.load().agentModeConversations != nil }

    /// A reply under way was composed for the mode it started in.
    static var isBusy: Bool { CapabilityIndexIdleRebuilder.appIsWorking() }

    static func choose(_ mode: OrchestratorMode) {
        guard isOffered, !isBusy else { return }
        AgentManager.shared.setOrchestratorMode(mode)
    }
}

extension OrchestratorMode {
    var switchTitle: String {
        switch self {
        case .router: return L("Router")
        case .agent: return L("Agent")
        }
    }

    var switchIcon: String {
        switch self {
        case .router: return "arrow.triangle.branch"
        case .agent: return "infinity"
        }
    }

    var switchDescription: String {
        switch self {
        case .router: return L("Hands work to your agents. Each task gets its own chat.")
        case .agent: return L("Does the work itself, in one chat that files itself into topics.")
        }
    }
}

struct OrchestratorModeChip: View {
    /// Icon only, for a narrow composer.
    let compact: Bool

    @State private var mode = OrchestratorModeSwitch.current
    @State private var isOffered = OrchestratorModeSwitch.isOffered
    @State private var isOpen = false
    @State private var isBusy = false
    @State private var cardHeight: CGFloat = 0
    @Environment(\.theme) private var theme

    var body: some View {
        Group {
            if isOffered { chip }
        }
        .onReceive(NotificationCenter.default.publisher(for: .appConfigurationChanged).receive(on: DispatchQueue.main)) { _ in
            mode = OrchestratorModeSwitch.current
            isOffered = OrchestratorModeSwitch.isOffered
        }
    }

    private var chip: some View {
        SelectorChip(isActive: isOpen, quiet: true) {
            isBusy = OrchestratorModeSwitch.isBusy
            isOpen.toggle()
        } content: {
            HStack(spacing: theme.space.s4) {
                Image(systemName: mode.switchIcon)
                    .composerChipTextStyle(.caption, property: "caption")
                    .composerChipInk("secondary", fallback: theme.text.tertiary)
                if !compact {
                    Text(verbatim: mode.switchTitle)
                        .composerChipTextStyle(.caption)
                        .composerChipInk("foreground", fallback: theme.text.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                Image(systemName: "chevron.up.chevron.down")
                    .composerChipTextStyle(.caption, property: "caption")
                    .composerChipInk("secondary", fallback: theme.text.tertiary)
            }
        }
        .help(Text("Orchestrator mode", bundle: .module))
        .accessibilityLabel(Text("Orchestrator mode", bundle: .module))
        .accessibilityValue(Text(verbatim: mode.switchTitle))
        .anchoredCard(
            isPresented: $isOpen,
            size: theme.assignedPickerCardSize(CGSize(width: PickerCardMetrics.infoCardWidth, height: cardHeight)),
            constrainToWindow: true, accessibilityLabel: L("Orchestrator mode")
        ) {
            if isOpen {
                OrchestratorModeCard(mode: mode, isBusy: isBusy, onHeightChange: { cardHeight = $0 }) { choice in
                    isOpen = false
                    // Switching replaces the chat this composer belongs to.
                    DispatchQueue.main.async { OrchestratorModeSwitch.choose(choice) }
                }
                .task {
                    while !Task.isCancelled {
                        isBusy = OrchestratorModeSwitch.isBusy
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
            }
        }
    }
}

struct OrchestratorModeCard: View {
    let mode: OrchestratorMode
    let isBusy: Bool
    let onHeightChange: (CGFloat) -> Void
    let onChoose: (OrchestratorMode) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.anchoredCardMetrics) private var cardMetrics

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s4) {
            PickerCardHeading(L("Orchestrator mode"))
            ForEach(OrchestratorMode.allCases, id: \.self) { choice in
                OrchestratorModeRow(mode: choice, isSelected: choice == mode) { onChoose(choice) }
                    .disabled(isBusy && choice != mode)
            }
            PickerCardFootnote(
                text: isBusy ? L("Available once every reply has finished.") : L("Each mode keeps its own conversations.")
            )
            .padding(.top, theme.space.s6)
        }
        .padding(PickerCardMetrics.padding)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { onHeightChange($0) }
        .frame(
            width: cardMetrics?.visibleSize.width ?? PickerCardMetrics.infoCardWidth,
            height: cardMetrics?.visibleSize.height, alignment: .top
        )
        .pickerCardSurface()
    }
}

private struct OrchestratorModeRow: View {
    let mode: OrchestratorMode
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: theme.space.s10) {
                Image(systemName: mode.switchIcon)
                    .glyphSize(.footnote)
                    .foregroundStyle(isSelected ? theme.text.link : theme.text.secondary)
                    .frame(width: 18, height: 18)
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    HStack(spacing: theme.space.s6) {
                        Text(verbatim: mode.switchTitle)
                            .textStyle(.label, weight: 600)
                            .foregroundStyle(theme.text.primary)
                        if mode == .agent {
                            Text("Beta", bundle: .module)
                                .textStyle(.caption)
                                .foregroundStyle(theme.status.info.foreground)
                                .padding(.horizontal, theme.space.s6)
                                .background(Capsule().fill(theme.status.info.background))
                        }
                    }
                    Text(verbatim: mode.switchDescription)
                        .textStyle(.caption)
                        .foregroundStyle(theme.text.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "checkmark")
                    .glyphSize(.footnote, weight: .semibold)
                    .foregroundStyle(theme.text.link)
                    .frame(height: 18)
                    .opacity(isSelected ? 1 : 0)
            }
            .padding(theme.space.s10)
            .background(
                isSelected ? theme.surface.selected : isHovered ? theme.surface.hover : .clear,
                in: RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous))
            .opacity(isEnabled ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
