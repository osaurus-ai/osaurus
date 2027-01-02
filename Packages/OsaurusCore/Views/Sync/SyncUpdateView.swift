//
//  SyncUpdateView.swift
//  osaurus
//
//  The one-time update of the synced chats, in its own window: why it
//  happens, how far it is, and how it ended. At launch there may be no other
//  window to show it in. When it didn't go through, what the person can do:
//  try again, use the earlier version, or send a report.
//

import SwiftUI

@MainActor
enum SyncUpdateWindow {
    private static let size = NSSize(width: 440, height: 400)
    private static var window: NSWindow?

    static func show() {
        let target = window ?? make()
        if window == nil {
            window = target
            target.center()
        }
        if target.isMiniaturized { target.deminiaturize(nil) }
        // Over the other windows, without taking the keyboard from another app.
        target.orderFrontRegardless()
        if NSApp.isActive { target.makeKey() }
    }

    static func close() { window?.close() }

    /// As tall as what it shows, with its top edge where it was. What doesn't fit on the screen scrolls.
    static func fit(height: CGFloat) {
        guard let window, height > 0 else { return }
        let titleBar = window.frame.height - window.contentLayoutRect.height
        var frame = window.frame
        let most = window.screen?.visibleFrame.height ?? height + titleBar
        let new = min((height + titleBar).rounded(.up), most)
        guard abs(new - frame.height) > 1 else { return }
        frame.origin.y += frame.height - new
        frame.size.height = new
        let animates = window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.setFrame(frame, display: true, animate: animates)
    }

    private static func make() -> NSWindow {
        let new = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        new.title = L("Updating Your Chats")
        new.titleVisibility = .hidden
        new.titlebarAppearsTransparent = true
        new.isReleasedWhenClosed = false
        new.tabbingMode = .disallowed
        new.collectionBehavior.insert(.fullScreenAuxiliary)
        let content = NSHostingView(rootView: SyncUpdateWindowRoot())
        // The window has the size, not what it shows.
        content.sizingOptions = []
        new.contentView = content
        return new
    }
}

private struct SyncUpdateWindowRoot: View {
    @ObservedObject private var themeManager = ThemeManager.shared

    var body: some View {
        SyncUpdateView(update: .shared)
            .environment(\.theme, themeManager.currentTheme)
    }
}

struct SyncUpdateView: View {
    @Environment(\.theme) private var theme
    @ObservedObject var update: SyncStoreUpdate
    @State private var isGoingBack = false
    @State private var isRetrying = false
    @State private var error: String?

    var body: some View {
        let paragraphs = Self.paragraphs(update.state)
        ScrollView {
            VStack(spacing: theme.space.s20) {
                mark
                VStack(spacing: theme.space.s8) {
                    Text(verbatim: Self.title(update.state))
                        .font(SettingsFont.detailTitle)
                        .foregroundColor(theme.text.primary)
                        .accessibilityAddTraits(.isHeader)
                    if let lead = paragraphs.first {
                        Text(verbatim: lead)
                            .textStyle(.body)
                            .foregroundColor(theme.text.secondary)
                    }
                }
                if case let .running(step, fraction) = update.state {
                    VStack(alignment: .leading, spacing: theme.space.s16) {
                        SettingsProgressChecklist(items: Self.checklist(step), entrance: false)
                        SettingsProgressBar(value: fraction)
                    }
                    .padding(theme.space.s16)
                    .settingsChrome(.surface)
                }
                if paragraphs.count > 1 {
                    VStack(spacing: theme.space.s8) {
                        ForEach(paragraphs.dropFirst(), id: \.self) { text in
                            Text(verbatim: text)
                                .textStyle(.bodySmall)
                                .foregroundColor(theme.text.secondary)
                        }
                    }
                }
                if let error {
                    Text(verbatim: error)
                        .textStyle(.body)
                        .foregroundColor(theme.status.error.foreground)
                }
                actions
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, theme.space.s32)
            .padding(.top, theme.space.s8)
            .padding(.bottom, theme.space.s32)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { SyncUpdateWindow.fit(height: $0) }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.surface.canvas.ignoresSafeArea())
    }

    /// How it stands, at a glance.
    @ViewBuilder
    private var mark: some View {
        switch update.state {
        case .done:
            SettingsCompletionMark(size: Self.markSize)
        case .none, .running:
            symbol("arrow.triangle.2.circlepath", theme.status.info)
        case .noRoom:
            symbol("internaldrive", theme.status.warning)
        case .failed(let failure):
            if failure.wentBack {
                symbol("clock.arrow.circlepath", theme.status.info)
            } else {
                symbol("exclamationmark", theme.status.warning)
            }
        }
    }

    private static let markSize: CGFloat = 56

    private func symbol(_ name: String, _ color: ThemeStatusSet<Color>) -> some View {
        Image(systemName: name)
            .glyphSize(points: Self.markSize * 0.4, weight: .semibold)
            .foregroundColor(color.foreground)
            .frame(width: Self.markSize, height: Self.markSize)
            .background(Circle().fill(color.background))
            .accessibilityHidden(true)
    }

    // MARK: - Text

    static func title(_ state: SyncStoreUpdate.State) -> String {
        switch state {
        case .none, .running: L("Updating Your Chats")
        case .done: L("Your Chats Are Updated")
        case .noRoom: L("Not Enough Space to Update Your Chats")
        case .failed(let failure):
            failure.wentBack ? L("Your Chats Are as They Were") : L("The Update Didn't Finish")
        }
    }

    static func paragraphs(_ state: SyncStoreUpdate.State) -> [String] {
        switch state {
        case .none, .running:
            return [
                L("This version of Osaurus stores synced chats in a new format. It makes sync more reliable and more secure, and later updates build on it."),
                L("We make a copy of your chats first. If anything goes wrong, we put them back as they were."),
                L("You don't need to pair your devices again."),
            ]
        case .done(_, startOver: true):
            return [
                L("Your sync account is from an earlier beta and doesn't sync with this version of Osaurus. Your chats stay on this Mac."),
                L("To sync again, open Settings > Devices and choose Start Over…"),
            ]
        case .done(let keptUntil, _):
            guard let keptUntil else { return [L("You don't need to pair your devices again.")] }
            return [
                String(
                    format: L("A copy from before is kept on this Mac until %@."),
                    // Kept on one line.
                    keptUntil.formatted(date: .long, time: .omitted).replacingOccurrences(of: " ", with: "\u{00A0}")),
                L("If something looks wrong, open Settings > Devices and choose Go Back…"),
            ]
        case let .noRoom(needed, free, _):
            let missing = ByteCountFormatter.string(
                fromByteCount: Int64(clamping: needed > free ? needed - free : needed), countStyle: .file)
            return [
                L("There isn't enough space to make a copy of your chats first. Nothing was changed."),
                String(
                    format: L("Free up %@ and try again. Or update without a copy: then your chats can't be put back if something goes wrong."),
                    missing),
            ]
        case .failed(let failure):
            if failure.wentBack {
                return [
                    L("You can read them here. To write and sync, use the earlier version, or update your chats again."),
                    L("What you wrote after the update is kept on this Mac, and not deleted."),
                ]
            }
            guard failure.restored else {
                return [L("Your chats aren't back as they were yet. Try again: Osaurus goes on putting them back first. The copy is still there.")]
            }
            return [
                L("Your chats are back as they were."),
                failure.canRead
                    ? L("You can read them here. To write and sync again, try again or use the earlier version.")
                    : L("To read, write and sync again, try again or use the earlier version."),
            ]
        }
    }

    static func checklist(_ current: SyncStoreUpdate.Step) -> [SettingsChecklistItem] {
        SyncStoreUpdate.Step.allCases.map { step in
            let title =
                switch step {
                case .backingUp: L("Backing up")
                case .updating: L("Updating")
                case .checking: L("Checking")
                }
            let state: SettingsChecklistItem.State =
                step == current ? .working : step.rawValue < current.rawValue ? .done : .waiting
            return SettingsChecklistItem(id: "\(step.rawValue)", title: title, state: state)
        }
    }

    // MARK: - Actions

    @ViewBuilder
    private var actions: some View {
        switch update.state {
        case .none, .running:
            EmptyView()
        case .done:
            SettingsButton(.primary, "Done") { SyncUpdateWindow.close() }
        case .noRoom:
            VStack(spacing: theme.space.s8) {
                sideBySide {
                    SettingsButton(.secondary, "Update Without a Copy…") { updateWithoutCopy() }
                    SettingsButton(.primary, "Try Again", isLoading: isRetrying) { retry() }
                }
                earlierVersionButton(.tertiary)
            }
            .disabled(isRetrying || isGoingBack)
        case .failed(let failure):
            VStack(spacing: theme.space.s8) {
                sideBySide {
                    if failure.restored { earlierVersionButton(.secondary) }
                    SettingsButton(
                        .primary, failure.wentBack ? "Update Again" : "Try Again", isLoading: isRetrying
                    ) { retry() }
                }
                if !failure.wentBack { SettingsButton(.tertiary, "Send Report…") { sendReport(failure) } }
            }
            .disabled(isRetrying || isGoingBack)
        }
    }

    /// In a row, or under each other where a language needs more room.
    private func sideBySide(@ViewBuilder _ buttons: () -> some View) -> some View {
        let buttons = buttons()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: theme.space.s8) { buttons }
            VStack(spacing: theme.space.s8) { buttons }
        }
    }

    private func earlierVersionButton(_ role: SettingsButtonRole) -> some View {
        SettingsButton(role, "Use the Earlier Version…", isLoading: isGoingBack) {
            isGoingBack = true
            error = nil
            Task { @MainActor in
                defer { isGoingBack = false }
                let installer = await SyncEarlierVersion.available()
                guard
                    SyncAccountActions.confirm(
                        L("Use the earlier version?"), SyncGoBackCard.steps(installer), action: L("Use the Earlier Version"))
                else { return }
                do { try await SyncEarlierVersion.goBack(to: installer) } catch { self.error = error.syncUserMessage }
            }
        }
    }

    private func retry(withoutCopy: Bool = false) {
        error = nil
        isRetrying = true
        Task { @MainActor in
            await Task.detached(priority: .userInitiated) {
                _ = try? SyncService.shared.retryUpdate(withoutBackup: withoutCopy)
            }.value
            isRetrying = false
        }
    }

    private func updateWithoutCopy() {
        guard
            SyncAccountActions.confirm(
                L("Update without a copy?"),
                L("If something goes wrong, your chats can't be put back as they were, and you can't go back to the earlier version."),
                action: L("Update Without a Copy"))
        else { return }
        retry(withoutCopy: true)
    }

    private func sendReport(_ failure: SyncStoreUpdate.Failure) {
        SupportService.shared.prefillSyncUpdate(
            description: L("The update of my synced chats didn't finish."), report: update.report)
        ChatWindowManager.shared.showHelpSurface()
    }
}
