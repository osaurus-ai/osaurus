//
//  SpacesNavigationTests.swift
//  osaurusTests
//
//  Which board Spaces shows: links to Home and to one Space, a Space that
//  is gone falling back to Home, the sidebar toggle and drawer on the
//  Spaces surface, New Space opening the Space it made, and where a
//  settings search for a Spaces row lands.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct SpacesNavigationTests {
    private func space(_ name: String) -> Space { Space(id: UUID(), name: name, entries: []) }

    @Test func aSpaceThatIsGoneFallsBackToHome() {
        let work = space("Work")
        #expect(SpacesNavigation.resolve(.home, spaces: []) == .home)
        #expect(SpacesNavigation.resolve(.space(work.id), spaces: [work]) == .space(work.id))
        #expect(SpacesNavigation.resolve(.space(work.id), spaces: []) == .home)
    }

    @Test func linksOpenHomeOrOneSpace() throws {
        let id = UUID()
        #expect(SpacesNavigation.board(from: try #require(URL(string: "osaurus://home"))) == .home)
        #expect(SpacesNavigation.board(from: try #require(URL(string: "osaurus://spaces"))) == .home)
        #expect(SpacesNavigation.board(from: try #require(URL(string: "osaurus://spaces/not-an-id"))) == .home)
        #expect(
            SpacesNavigation.board(from: try #require(URL(string: "osaurus://spaces/\(id.uuidString.lowercased())")))
                == .space(id))
        #expect(SpacesNavigation.board(from: try #require(URL(string: "osaurus://workflows"))) == nil)
        #expect(SpacesNavigation.board(from: try #require(URL(string: "https://home"))) == nil)
        #expect(SpacesNavigation.board(from: SpacesNavigation.url(for: .space(id))) == .space(id))
        #expect(SpacesNavigation.board(from: SpacesNavigation.url(for: .home)) == .home)
    }

    @Test func theSidebarToggleAndDrawerFollowTheSpacesSurface() {
        let state = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
        defer { state.cleanup() }
        state.showMainSurface(.home)
        let chatSidebar = state.showSidebar
        #expect(state.showSpacesSidebar == !SpaceBoardStore.shared.spaces.isEmpty, "closed until there is a Space")
        state.showSpacesSidebar = true
        state.updateShellBreakpoint(.wide)
        #expect(state.isSpacesSidebarVisible)
        state.toggleSidebar()
        #expect(!state.showSpacesSidebar && !state.isSpacesSidebarVisible)
        #expect(state.showSidebar == chatSidebar, "the chat sidebar's choice is its own")
        state.toggleSidebar()
        #expect(state.showSpacesSidebar)

        state.updateShellBreakpoint(.compact)
        #expect(!state.isSpacesSidebarVisible, "a compact window shows it as a drawer, closed")
        state.toggleSidebar()
        #expect(state.isSpacesDrawerPresented)
        #expect(state.dismissShellOverlay())
        #expect(!state.isSpacesDrawerPresented)
        state.toggleSidebar()
        state.selectSpace(.home)
        #expect(!state.isSpacesDrawerPresented, "picking a board closes the drawer")
    }

    @Test func newSpaceOpensTheSpaceItMadeAndDeletingItShowsHome() throws {
        let store = SpaceBoardStore.shared
        let before = Set(store.spaces.map(\.id))
        let state = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
        defer {
            for space in store.spaces where !before.contains(space.id) { store.delete(space.id) }
            state.cleanup()
        }
        state.createSpace()
        let made = try #require(store.spaces.first { !before.contains($0.id) })
        #expect(state.mainSurface == .home)
        #expect(state.spacesSelection == .space(made.id))
        #expect(state.spaceRenameRequest == made.id, "the new Space's title takes the cursor")

        state.selectSpace(.space(UUID()))
        #expect(state.spacesSelection == .home, "a link to a Space that is gone shows Home")

        state.renameSpace(made.id)
        #expect(state.spacesSelection == .space(made.id))
        state.selectSpace(.home)
        state.changeSpaceIcon(made.id)
        #expect(state.spacesSelection == .space(made.id))
        #expect(state.spaceIconRequest == made.id, "Change Icon opens the Space with its picker up")
        store.delete(made.id)
        #expect(SpacesNavigation.resolve(state.spacesSelection, spaces: store.spaces) == .home)
    }

    @Test func renameSpaceSearchLandsOnASpace() {
        let a = space("A"), b = space("B")
        #expect(SettingsLanding.spacesLandingBoard("spaces.new", spaces: [a], current: .home) == nil)
        #expect(SettingsLanding.spacesLandingBoard("spaces.rename", spaces: [a, b], current: .home) == .space(a.id))
        #expect(SettingsLanding.spacesLandingBoard("spaces.rename", spaces: [a, b], current: .space(b.id)) == nil)
        #expect(SettingsLanding.spacesLandingBoard("spaces.rename", spaces: [], current: .home) == nil)
        #expect(SettingsLanding.spacesLandingBoard("spaces.icon", spaces: [a, b], current: .home) == .space(a.id))
        #expect(SettingsLanding.spacesLandingBoard("spaces.icon", spaces: [a, b], current: .space(b.id)) == nil)
    }

    @Test func spaceRowsCountTheirWidgets() {
        #expect(SpacesSidebar.countLine(0) == "No widgets")
        #expect(SpacesSidebar.countLine(1) == "1 widget")
        #expect(SpacesSidebar.countLine(4) == "4 widgets")
    }

    @Test func spacesSearchPointsToTheMainWindow() throws {
        for (id, title) in [("spaces.new", "New Space"), ("spaces.rename", "Rename Space"), ("spaces.icon", "Change Icon")] {
            let entry = try #require(SettingsSearchIndex.entries.first { $0.id == id })
            #expect(entry.title == title && entry.tab == .home)
            #expect(entry.breadcrumb.first == "Main window › Spaces")
        }
        #expect(ManagementTab.home.label == "Spaces")
    }
}
