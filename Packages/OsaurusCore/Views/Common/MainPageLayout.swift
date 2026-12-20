//
//  MainPageLayout.swift
//  osaurus
//
//  The column the main window's pages read in. Home, Spaces, every
//  Workflows page, Settings, Help and the chat thread share its width, so
//  moving between them keeps the content's edges where they were. Settings
//  pages get it from the kit (`settingsPageColumn`).
//

import SwiftUI

enum MainPageLayout {
    /// The content at its widest, insets excluded.
    static let contentWidth: CGFloat = 952

    static func horizontalInset(_ theme: any ThemeProtocol) -> CGFloat { theme.space.s32 }
    static func topInset(_ theme: any ThemeProtocol) -> CGFloat { theme.space.s24 }
    static func bottomInset(_ theme: any ThemeProtocol) -> CGFloat { theme.space.s64 }
}

extension View {
    /// A page's content in the main column, centered in the page.
    func mainPageColumn(_ theme: any ThemeProtocol) -> some View {
        modifier(MainPageColumnModifier(theme: theme))
    }

    /// Apply to the scroll view holding a `mainPageColumn`: an always-on
    /// scroll bar then doesn't pull the column off the page's center, so a
    /// page that scrolls lines up with one that fits.
    func mainPageScroll() -> some View {
        modifier(MainPageScrollModifier())
    }
}

private struct MainPageViewportWidthKey: EnvironmentKey {
    static var defaultValue: CGFloat { 0 }
}

extension EnvironmentValues {
    fileprivate var mainPageViewportWidth: CGFloat {
        get { self[MainPageViewportWidthKey.self] }
        set { self[MainPageViewportWidthKey.self] = newValue }
    }
}

private struct MainPageScrollModifier: ViewModifier {
    @State private var viewportWidth: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .environment(\.mainPageViewportWidth, viewportWidth)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
    }
}

private struct MainPageColumnModifier: ViewModifier {
    let theme: any ThemeProtocol
    @Environment(\.mainPageViewportWidth) private var viewportWidth
    @State private var contentWidth: CGFloat = 0

    func body(content: Content) -> some View {
        let gutter = SettingsScrollerGutter(viewportWidth: viewportWidth, contentWidth: contentWidth).width
        content
            .frame(maxWidth: MainPageLayout.contentWidth, alignment: .topLeading)
            .padding(.horizontal, MainPageLayout.horizontalInset(theme))
            .padding(.top, MainPageLayout.topInset(theme))
            .padding(.bottom, MainPageLayout.bottomInset(theme))
            .padding(.leading, gutter)
            .frame(maxWidth: .infinity, alignment: .top)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
    }
}
