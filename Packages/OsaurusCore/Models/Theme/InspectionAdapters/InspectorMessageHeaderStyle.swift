import AppKit
import SwiftUI

/// Geometry shared by the existing native header, footer and table estimator.
enum MessageHeaderInspectionStyle {
    static let key = "component.library.30."
    static func layout(_ field: String, _ legacy: String, _ fallback: CGFloat, _ theme: any ThemeProtocol) -> CGFloat {
        theme.catalogLayoutMetric(key + "elements.layout." + field, inheriting: metric(legacy, fallback, theme))
    }
    static func metric(_ property: String, _ fallback: CGFloat, _ theme: any ThemeProtocol) -> CGFloat {
        theme.assignedMetric(key + property, fallback: fallback)
    }
    static func side(_ theme: any ThemeProtocol) -> CGFloat {
        // Message actions reuse the actual Extra small icon-button component.
        return theme.assignedMetric("component.button.size.extraSmall.height", fallback: 28)
    }
    /// How far a message action reaches past its glyph on each side. The
    /// buttons are bare glyphs at rest, so a row of them lines up by glyph:
    /// it starts on the icon column of activity rows, and ends on the edge of
    /// the user bubble.
    static func actionOutset(_ theme: any ThemeProtocol) -> CGFloat {
        max(0, (side(theme) - ActivityRowMetrics.iconColumn) / 2)
    }
    static func avatarSide(_ theme: any ThemeProtocol) -> CGFloat {
        return theme.assignedMetric("component.library.11.avatarSize", fallback: theme.controlSize.chatAvatar)
    }
    static func captionHeight(_ theme: any ThemeProtocol) -> CGFloat {
        return max(metric("height", 24, theme), theme.assignedLineHeight(key + "caption", fallback: 16))
    }
    static func text(_ value: String, property: String, color: NSColor, theme: any ThemeProtocol) -> NSAttributedString {
        let role: ThemeTextStyleRole = property == "label" ? .label : .caption
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        paragraph.minimumLineHeight = theme.assignedLineHeight(key + property, fallback: CGFloat(theme.lineHeight(role)))
        return NSAttributedString(string: value, attributes: [NSAttributedString.Key("OsaurusCatalogAssignment"): NativeCatalogAssignment.key(key + property, theme: theme), .font: theme.assignedNativeFont(key + property, fallback: theme.nsFont(role)), .foregroundColor: color, .kern: theme.assignedTracking(key + property) ?? 0, .paragraphStyle: paragraph])
    }
}
