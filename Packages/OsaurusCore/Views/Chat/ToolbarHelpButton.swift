//
//  ToolbarHelpButton.swift
//  osaurus
//
//  Help in the top-trailing corner of the main window, on every page.
//  Opens Help in the window (report a problem, read the team's replies)
//  with the way back to the page it was clicked on, and carries a dot
//  while a reply is waiting to be read.
//

import SwiftUI

struct ToolbarHelpButton: View {
    @ObservedObject var windowState: ChatWindowState
    @ObservedObject private var support = SupportService.shared

    private var hasUnread: Bool { support.unreadCount > 0 }
    private var isSelected: Bool { windowState.mainSurface == .help }

    var body: some View {
        HeaderActionButton(
            icon: "questionmark.circle",
            help: "Help",
            isActive: isSelected,
            showsDot: hasUnread,
            glyph: .large,
            flushTrailing: true
        ) {
            withAnimation(windowState.theme.motion.quick) { windowState.toggleHelp() }
        }
        .accessibilityLabel(Text("Help", bundle: .module))
        .accessibilityValue(hasUnread ? Text("New reply", bundle: .module) : Text(verbatim: ""))
    }
}
