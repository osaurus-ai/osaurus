//
//  MessageThreadView.swift
//  osaurus
//
//  Renders the message thread using an NSTableView-backed
//  NSViewRepresentable for true cell reuse, explicit height
//  management, and stable scroll anchoring during streaming.
//

import AppKit
import SwiftUI

private struct WorkflowThreadFullWidthKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The creation panel already supplies its own 16pt outer padding.
    var workflowThreadFullWidth: Bool {
        get { self[WorkflowThreadFullWidthKey.self] }
        set { self[WorkflowThreadFullWidthKey.self] = newValue }
    }
}

struct MessageThreadView: View {
    let blocks: [ContentBlock]
    /// Optional precomputed group header map; falls back to local computation when nil.
    var groupHeaderMap: [UUID: UUID]? = nil
    let width: CGFloat
    let agentName: String
    let agentAvatar: String?
    let agentCustomAvatarPath: String?
    let isStreaming: Bool
    let lastAssistantTurnId: UUID?
    var showResponseMetrics: Bool = false
    var autoScrollEnabled: Bool = true
    var expandedBlocksStore: ExpandedBlocksStore = ExpandedBlocksStore()
    var scrollPositionStore: ThreadScrollPositionStore = ThreadScrollPositionStore()

    // Scroll
    var scrollToBottomTrigger: Int = 0
    let onScrolledToBottom: () -> Void
    let onScrolledAwayFromBottom: () -> Void

    // Message action callbacks
    let onCopy: (UUID) -> Void
    var onRegenerate: ((UUID) -> Void)? = nil
    var onEdit: ((UUID) -> Void)? = nil
    var onDelete: ((UUID) -> Void)? = nil
    var onSpeak: ((UUID) -> Void)? = nil
    var onFollowUpTap: ((String) -> Void)? = nil
    var suggestionTarget: SuggestionDraftTarget? = nil
    var onDeleteMessage: ((UUID) -> Void)? = nil
    var topicMenu: ((String) -> NSMenu?)? = nil

    // Inline editing state (optional)
    var editingTurnId: UUID? = nil
    var editText: Binding<String>? = nil
    var onConfirmEdit: (() -> Void)? = nil
    var onCancelEdit: (() -> Void)? = nil
    var onUserImagePreview: ((String) -> Void)? = nil
    var onImagePreviewImage: ((NSImage) -> Void)? = nil
    var onDocumentPreview: ((Attachment) -> Void)? = nil

    // Minimap
    var onVisibleTopUserTurnChanged: ((UUID?) -> Void)? = nil
    var scrollToTurnId: UUID? = nil
    var scrollToTurnTrigger: Int = 0

    /// Window-local `original -> placeholder` map from the Privacy
    /// Filter. Forwarded into `MessageTableRepresentable` so each
    /// cell's renderer can inline-highlight matching spans. Default
    /// empty so callers without a chat session (preview / mock)
    /// don't have to thread it.
    var sessionRedactions: [String: String] = [:]
    /// Active in-conversation find query (Cmd+F); empty when the bar is closed.
    var searchHighlightQuery: String = ""
    /// Turn owning the find bar's current match, nil when none is current.
    var searchCurrentTurnId: UUID? = nil
    /// Occurrence index of the current match within its turn's content.
    var searchCurrentOccurrence: Int = 0
    /// Occurrence the pending `scrollToTurnId` request targets; nil for
    /// turn-level scrolls (minimap).
    var scrollToFindOccurrence: Int? = nil
    /// Per-chat filesystem context used when resolving clicked file links.
    var linkContext: ChatLinkContext = ChatLinkContext()

    @Environment(\.theme) private var theme

    private var resolvedGroupHeaderMap: [UUID: UUID] {
        if let precomputed = groupHeaderMap { return precomputed }

        var map: [UUID: UUID] = [:]
        var currentGroupHeaderId: UUID? = nil

        for block in blocks {
            if case .groupSpacer = block.kind {
                currentGroupHeaderId = nil
                continue
            }

            if case .header = block.kind {
                currentGroupHeaderId = block.turnId
            }

            if let groupId = currentGroupHeaderId {
                map[block.turnId] = groupId
            } else {
                map[block.turnId] = block.turnId
            }
        }
        return map
    }

    var body: some View {
        MessageTableRepresentable(
            blocks: blocks,
            groupHeaderMap: resolvedGroupHeaderMap,
            width: width,
            agentName: agentName,
            agentAvatar: agentAvatar,
            agentCustomAvatarPath: agentCustomAvatarPath,
            isStreaming: isStreaming,
            lastAssistantTurnId: lastAssistantTurnId,
            showResponseMetrics: showResponseMetrics,
            autoScrollEnabled: autoScrollEnabled,
            theme: theme,
            expandedBlocksStore: expandedBlocksStore,
            scrollPositionStore: scrollPositionStore,
            scrollToBottomTrigger: scrollToBottomTrigger,
            onScrolledToBottom: onScrolledToBottom,
            onScrolledAwayFromBottom: onScrolledAwayFromBottom,
            onCopy: onCopy,
            onRegenerate: onRegenerate,
            onEdit: onEdit,
            onDelete: onDelete,
            onSpeak: onSpeak,
            onFollowUpTap: onFollowUpTap,
            suggestionTarget: suggestionTarget,
            onDeleteMessage: onDeleteMessage,
            topicMenu: topicMenu,
            editingTurnId: editingTurnId,
            editText: editText,
            onConfirmEdit: onConfirmEdit,
            onCancelEdit: onCancelEdit,
            onUserImagePreview: onUserImagePreview,
            onImagePreviewImage: onImagePreviewImage,
            onDocumentPreview: onDocumentPreview,
            onVisibleTopUserTurnChanged: onVisibleTopUserTurnChanged,
            scrollToTurnId: scrollToTurnId,
            scrollToTurnTrigger: scrollToTurnTrigger,
            sessionRedactions: sessionRedactions,
            searchHighlightQuery: searchHighlightQuery,
            searchCurrentTurnId: searchCurrentTurnId,
            searchCurrentOccurrence: searchCurrentOccurrence,
            scrollToFindOccurrence: scrollToFindOccurrence,
            linkContext: linkContext
        )
    }
}

struct ScrollToBottomButton: View {
    let isPinnedToBottom: Bool
    let hasTurns: Bool
    let onTap: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        if !isPinnedToBottom && hasTurns {
            Button(action: onTap) {
                Image(systemName: "chevron.down")
                    .glyphSize(.caption, weight: .semibold)
                    .foregroundColor(theme.text.secondary)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(theme.surface.subtle))
                    .overlay(Circle().strokeBorder(theme.border.default, lineWidth: theme.stroke.default))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.bottom, theme.space.s12)
            .transition(.scale.combined(with: .opacity))
        }
    }
}
