//
//  SpacesView.swift
//  osaurus
//
//  Main window → Spaces: the Spaces sidebar beside the board it picked,
//  Home or one of the person's Spaces. The sidebar takes the column the
//  chat sidebar uses (same width and resize handle), docked or as a compact
//  window's drawer, per `ChatShellLayout.sidebarDestination`.
//

import SwiftUI

struct SpacesMainDestination: View, Equatable {
    let windowState: ChatWindowState
    let sidebarMode: ChatShellLayout.PaneMode
    let sidebarWidth: CGFloat
    let sidebarWidthRange: ClosedRange<Double>
    @Binding var storedSidebarWidth: Double
    @Binding var liveSidebarWidth: Double?

    /// The chat view re-renders on every streamed token; Spaces only needs
    /// to when its column changes. It observes its own selection.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.windowState === rhs.windowState && lhs.sidebarMode == rhs.sidebarMode
            && lhs.sidebarWidth == rhs.sidebarWidth
    }

    var body: some View {
        SpacesView(
            windowState: windowState,
            sidebar: WorkflowsSidebarColumn(
                mode: sidebarMode, width: sidebarWidth,
                resizeHandle: AnyView(
                    ColumnResizeHandle(
                        edge: .trailing, range: sidebarWidthRange, storedWidth: $storedSidebarWidth,
                        liveWidth: $liveSidebarWidth))))
    }
}

struct SpacesView: View {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var windowState: ChatWindowState
    let sidebar: WorkflowsSidebarColumn
    @ObservedObject private var store = SpaceBoardStore.shared
    /// While Home's Start card is up there is only Home: no sidebar.
    @ObservedObject private var firstRun = HomeFirstRunStore.shared

    var body: some View {
        let selection =
            firstRun.isPending ? .home : SpacesNavigation.resolve(windowState.spacesSelection, spaces: store.spaces)
        HStack(spacing: theme.space.s0) {
            if sidebar.mode == .docked, !firstRun.isPending {
                sidebarView(selection, width: sidebar.width)
                    .overlay(alignment: .trailing) { sidebar.resizeHandle }
                    .transition(.move(edge: .leading).combined(with: .opacity))
                    .zIndex(1)
            }
            page(selection)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
        }
        .overlay { compactDrawer(selection) }
        .animation(theme.motion.quick, value: sidebar.mode)
        .animation(reduceMotion ? nil : theme.motion.quick, value: selection)
        .background(theme.surface.canvas)
        .onChange(of: store.spaces) { _, spaces in
            let resolved = SpacesNavigation.resolve(windowState.spacesSelection, spaces: spaces)
            if resolved != windowState.spacesSelection { windowState.spacesSelection = resolved }
        }
    }

    @ViewBuilder
    private func page(_ selection: SpaceBoard) -> some View {
        switch selection {
        case .home:
            HomeView(windowState: windowState)
                .transition(.opacity)
        case .space(let id):
            SpaceBoardPage(windowState: windowState, spaceID: id)
                .id(id)
                .transition(.opacity)
        }
    }

    private func sidebarView(_ selection: SpaceBoard, width: CGFloat) -> some View {
        SpacesSidebar(windowState: windowState, width: width, selection: selection)
    }

    /// A compact window's sidebar: a drawer over the page above a scrim
    /// that closes it. Esc closes it too.
    @ViewBuilder
    private func compactDrawer(_ selection: SpaceBoard) -> some View {
        ZStack(alignment: .leading) {
            if sidebar.mode == .overlay, !firstRun.isPending {
                theme.scrimSubtle
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(theme.motion.quick) { windowState.isSpacesDrawerPresented = false }
                    }
                    .transition(.opacity)
                sidebarView(selection, width: sidebar.width)
                    .themeElevation(theme.elevation.overlay)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}
