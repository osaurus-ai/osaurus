import SwiftUI
import AppKit

enum ThinkingInspectionStyle {
    static let key = "component.library.33."
    static func layout(_ field: String, _ legacy: String, _ fallback: CGFloat, _ theme: any ThemeProtocol) -> CGFloat {
        theme.catalogLayoutMetric(key + "elements.layout." + field, inheriting: metric(legacy, fallback, theme))
    }
    static func metric(_ property: String, _ fallback: CGFloat, _ theme: any ThemeProtocol) -> CGFloat {
        theme.assignedMetric(key + property, fallback: fallback)
    }
    static func statusHeight(_ theme: any ThemeProtocol) -> CGFloat {
        return max(metric("height", 22, theme), max(theme.assignedLineHeight(key + "label", fallback: 18), theme.assignedLineHeight(key + "caption", fallback: 16)) + 2 * layout("statusPaddingY", "padding", theme.space.s0, theme))
    }
}
