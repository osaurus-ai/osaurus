//
//  ChatColumnWidthSetting.swift
//  osaurus
//
//  Settings ▸ Chat ▸ Transcript ▸ "Chat Width": how wide the centered
//  readable column (thread, composer, inline agent blocks) may grow.
//  Read by `ChatView` into `ChatShellLayout.maxReadableWidth`, which every
//  column consumer takes its cap from.
//

import CoreGraphics
import Foundation

public enum ChatColumnWidth: String, CaseIterable, Sendable {
    case standard
    case wide
    case full

    /// Outer cap of the readable column, side insets included. The column
    /// is always `min(contentWidth, maxWidth)`, so a huge value means
    /// "fill the content column".
    var maxWidth: CGFloat {
        switch self {
        case .standard: return 800
        case .wide: return 1100
        case .full: return .greatestFiniteMagnitude
        }
    }

    public var label: String {
        switch self {
        case .standard: return "Standard"
        case .wide: return "Wide"
        case .full: return "Full"
        }
    }
}

public enum ChatColumnWidthSetting {
    public static let defaultsKey = "chatColumnWidth"
    public static let defaultValue: ChatColumnWidth = .standard

    public static var current: ChatColumnWidth {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(ChatColumnWidth.init(rawValue:)) ?? defaultValue
    }
}
