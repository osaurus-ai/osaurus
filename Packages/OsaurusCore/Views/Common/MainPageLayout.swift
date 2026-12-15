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
        frame(maxWidth: MainPageLayout.contentWidth, alignment: .topLeading)
            .padding(.horizontal, MainPageLayout.horizontalInset(theme))
            .padding(.top, MainPageLayout.topInset(theme))
            .padding(.bottom, MainPageLayout.bottomInset(theme))
            .frame(maxWidth: .infinity, alignment: .top)
    }
}
