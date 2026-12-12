//
//  ToastStyling.swift
//  osaurus
//
//  Shared pieces of toast notifications: dismiss and action buttons and
//  status-tone icons. The card itself is the kit's overlay chrome.
//

import SwiftUI

// MARK: - Toast Dismiss Button

/// Styled dismiss button for toast notifications (secondary action roles).
struct ToastDismissButton: View {
    @Environment(\.theme) private var theme

    let isHovering: Bool
    let action: () -> Void

    var body: some View {
        SettingsIconButton("xmark", help: "Dismiss notification", size: .compact, action: action)
    }

}

// MARK: - Toast Icon

/// Status icon on the status background disc.
struct ToastIcon: View {
    let iconName: String
    let tone: ThemeStatusSet<Color>
    let size: CGFloat

    init(iconName: String, tone: ThemeStatusSet<Color>, size: CGFloat = 28) {
        self.iconName = iconName
        self.tone = tone
        self.size = size
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(tone.background)
                .frame(width: size, height: size)

            Image(systemName: iconName)
                .glyphSize(points: size * 0.5, weight: .semibold)
                .foregroundColor(tone.foreground)
        }
    }
}

// MARK: - Toast Action Button

/// Action button for toast notifications: a compact secondary kit button.
struct ToastActionButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
        }
        .assignedSettingsButtonStyle(.secondary, size: .compact)
    }
}
