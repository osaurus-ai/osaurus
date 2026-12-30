//
//  AppMenuSymbol.swift
//  osaurus
//
//  SF Symbols for the menu bar's and Dock menu's own items. macOS 26 and
//  later draws them beside the titles; macOS 15 shows the titles alone.
//  Items the system provides (Undo, Close, Minimize, Hide, Quit…) bring
//  their own icons.
//

import SwiftUI

public enum AppMenuSymbol {
    // App menu
    public static let about = "info.circle"
    public static let checkForUpdates = "arrow.down.circle"
    public static let settings = "gearshape"
    public static let agents = "person.2"
    public static let workflows = "point.3.connected.trianglepath.dotted"

    // App menu ▸ Instance
    public static let instance = "square.stack"
    public static let newInstance = "plus"
    public static let renameInstance = "pencil"
    public static let resetInstance = "arrow.counterclockwise"
    public static let deleteInstance = "trash"
    public static let showInFinder = "folder"

    // App menu ▸ Developer
    public static let developer = "hammer"
    public static let resetOnboarding = "arrow.counterclockwise"
    public static let replayOnboarding = "play.circle"
    public static let onboardingPace = "speedometer"
    public static let onboardingScene = "sun.horizon"
    public static let announcements = "megaphone"
    public static let importHistory = "square.and.arrow.down"

    // File
    public static let newChat = "square.and.pencil"
    public static let newTab = "plus.square.on.square"
    public static let newWindow = "macwindow.badge.plus"
    public static let newWindowWithAgent = "person.crop.circle.badge.plus"
    public static let agent = "person.crop.circle"
    public static let reopenClosedTab = "arrow.uturn.backward"
    public static let automations = "bolt"
    public static let manage = "slider.horizontal.3"
    public static let debug = "ant"

    // Edit ▸ Find
    public static let find = "magnifyingglass"
    public static let findNext = "chevron.down"
    public static let findPrevious = "chevron.up"
    public static let searchChats = "text.magnifyingglass"

    // View
    public static let commandPalette = "command"
    public static let toggleSidebar = "sidebar.left"
    public static let toggleContextPanel = "sidebar.right"
    public static let back = "chevron.backward"
    public static let appearance = "circle.lefthalf.filled"
    public static let appearanceSystem = "desktopcomputer"
    public static let appearanceLight = "sun.max"
    public static let appearanceDark = "moon"
    public static let theme = "paintpalette"
    public static let themes = "swatchpalette"
    public static let zoomIn = "plus.magnifyingglass"
    public static let zoomOut = "minus.magnifyingglass"
    public static let actualSize = "1.magnifyingglass"
    public static let designInspector = "ruler"

    // Chat
    public static let stopGenerating = "stop.circle"
    public static let focusMessageField = "character.cursor.ibeam"
    public static let nextAgent = "arrow.right.circle"
    public static let previousAgent = "arrow.left.circle"
    public static let voiceDetectionOff = "waveform"
    public static let voiceDetectionOn = "waveform.slash"

    // Window
    public static let nextTab = "chevron.right"
    public static let previousTab = "chevron.left"
    public static let models = "cube"
    public static let tools = "wrench.and.screwdriver"
    public static let server = "server.rack"

    // Help
    public static let help = "questionmark.circle"
    public static let website = "globe"
    public static let documentation = "book"
    public static let community = "bubble.left.and.bubble.right"
    public static let changelog = "list.bullet.rectangle"
    public static let modelLibrary = "square.stack.3d.up"
    public static let modelHelper = "laptopcomputer"
    public static let iOS = "iphone"
    public static let reportBug = "ladybug"
    public static let requestFeature = "lightbulb"
    public static let sendFeedback = "paperplane"
    public static let keyboardShortcuts = "keyboard"
    public static let acknowledgements = "heart.text.square"

    /// Every symbol above, for the test that checks each one exists.
    public static let all: [String] = [
        about, checkForUpdates, settings, agents, workflows,
        instance, newInstance, renameInstance, resetInstance, deleteInstance, showInFinder,
        developer, resetOnboarding, replayOnboarding, onboardingPace, onboardingScene, announcements, importHistory,
        newChat, newTab, newWindow, newWindowWithAgent, agent, reopenClosedTab, automations, manage, debug,
        find, findNext, findPrevious, searchChats,
        commandPalette, toggleSidebar, toggleContextPanel, back, appearance, appearanceSystem, appearanceLight, appearanceDark,
        theme, themes, zoomIn, zoomOut, actualSize, designInspector,
        stopGenerating, focusMessageField, nextAgent, previousAgent, voiceDetectionOff, voiceDetectionOn,
        nextTab, previousTab, models, tools, server,
        help, website, documentation, community, changelog, modelLibrary, modelHelper, iOS,
        reportBug, requestFeature, sendFeedback, keyboardShortcuts, acknowledgements,
    ]
}

/// A menu item's title with its SF Symbol. macOS 26 and later draws the
/// symbol; earlier versions show the title alone. macOS 27 hides menu
/// symbols unless the label style asks for the icon.
public struct MenuLabel: View {
    let title: String
    let symbol: String

    public init(_ title: String, _ symbol: String) {
        self.title = title
        self.symbol = symbol
    }

    public var body: some View {
        Label {
            Text(verbatim: title)
        } icon: {
            Image(systemName: symbol)
        }
        .labelStyle(.titleAndIcon)
    }
}
