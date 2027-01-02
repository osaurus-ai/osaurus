//
//  ChatInspectorPanel.swift
//  osaurus
//
//  The chat surface's context panel. It holds the chat's File Changes and
//  only exists once the chat has changed a file
//  (`ChatWindowState.contextPane`); the toolbar's context button shows and
//  hides it. A wide window docks it as a full-height, resizable pane beside
//  the conversation, on the same canvas (`ChatView` draws it). Narrower windows
//  float it as a card over the top trailing corner of the chat that hugs
//  its content up to `maxHeight`. The Workflows and Draft panes are still
//  drawn here for hosts that pass them, but the chat surface does not
//  route to them.
//

import SwiftUI

struct ChatInspectorPanel: View {
    @ObservedObject var windowState: ChatWindowState
    let pane: ChatInspectorPane
    let width: CGFloat
    /// Tallest the card may grow; its list scrolls past that. Ignored
    /// while docked, where the pane fills the column.
    let maxHeight: CGFloat
    let sessionId: UUID?
    @Binding var focusSetId: UUID?
    /// First line of the user's request that produced a turn, for the File
    /// Changes timeline headers.
    var userPrompt: (UUID) -> String? = { _ in nil }
    var isDocked = false

    @Environment(\.theme) private var theme

    /// Header row above the list, for the list's height cap.
    private static let chromeHeight: CGFloat = 48

    var body: some View {
        if isDocked {
            paneBody
                .frame(width: width)
                .frame(maxHeight: .infinity, alignment: .top)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text("Inspector", bundle: .module))
        } else {
            let shape = RoundedRectangle(cornerRadius: theme.radius.large, style: .continuous)
            paneBody
                .frame(width: width)
                .background(theme.surface.raised)
                .clipShape(shape)
                .overlay { shape.strokeBorder(theme.border.subtle, lineWidth: theme.stroke.default) }
                .themeElevation(theme.elevation.overlay)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text("Inspector", bundle: .module))
        }
    }

    // MARK: - Panes

    @ViewBuilder
    private var paneBody: some View {
        switch pane {
        case .fileChanges:
            if isDocked {
                FileChangesPanel(
                    sessionId: sessionId,
                    focusSetId: $focusSetId,
                    userPrompt: userPrompt,
                    isDocked: true
                )
            } else {
                FileChangesPanel(
                    sessionId: sessionId,
                    focusSetId: $focusSetId,
                    userPrompt: userPrompt,
                    maxListHeight: max(0, maxHeight - Self.chromeHeight),
                    onClose: {
                        withAnimation(theme.motion.quick) { windowState.closeInspector() }
                    }
                )
                .fixedSize(horizontal: false, vertical: true)
            }
        case .workflows:
            WorkflowsPaneView(windowState: windowState)
        case .draft:
            ArchitectSidebarPanel(
                sessionId: sessionId,
                isGenerating: windowState.session.isStreaming,
                onAsk: { windowState.session.input = $0 },
                onSend: { windowState.session.send($0) },
                onBrowse: { windowState.showInspector(.workflows) },
                onDelete: { ArchitectLauncher.delete($0, stopping: windowState.session) })
        }
    }
}
