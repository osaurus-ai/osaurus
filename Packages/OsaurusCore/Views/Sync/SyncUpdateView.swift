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
    private static let size = NSSize(width: 460, height: 440)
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
        ScrollView {
            VStack(alignment: .leading, spacing: theme.space.s16) {
                Text(verbatim: Self.title(update.state))
                    .textStyle(.title, weight: 600)
                    .foregroundColor(theme.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                ForEach(Self.paragraphs(update.state), id: \.self) { text in
                    Text(verbatim: text)
                        .textStyle(.body)
                        .foregroundColor(theme.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if case let .running(step, fraction) = update.state {
                    SettingsProgressChecklist(items: Self.checklist(step), entrance: false)
                    SettingsProgressBar(value: fraction)
                }
                if let error {
                    Text(verbatim: error)
                        .textStyle(.body)
                        .foregroundColor(theme.status.error.foreground)
                        .fixedSize(horizontal: false, vertical: true)
                }
                actions
            }
            .padding(theme.space.s24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.surface.canvas)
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
        case .done(let keptUntil):
            guard let keptUntil else { return [L("You don't need to pair your devices again.")] }
            return [
                String(
                    format: L("A copy from before is kept on this Mac until %@."),
                    keptUntil.formatted(date: .long, time: .omitted)),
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
            VStack(alignment: .leading, spacing: theme.space.s8) {
                SettingsButton(.primary, "Try Again", isLoading: isRetrying) { retry() }
                SettingsButton(.secondary, "Update Without a Copy…") { updateWithoutCopy() }
                earlierVersionButton
            }
            .disabled(isRetrying || isGoingBack)
        case .failed(let failure):
            VStack(alignment: .leading, spacing: theme.space.s8) {
                SettingsButton(
                    .primary, failure.wentBack ? "Update Again" : "Try Again", isLoading: isRetrying
                ) { retry() }
                if failure.restored { earlierVersionButton }
                if !failure.wentBack { SettingsButton(.tertiary, "Send Report…") { sendReport(failure) } }
            }
            .disabled(isRetrying || isGoingBack)
        }
    }

    private var earlierVersionButton: some View {
        SettingsButton(.secondary, "Use the Earlier Version…", isLoading: isGoingBack) {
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
