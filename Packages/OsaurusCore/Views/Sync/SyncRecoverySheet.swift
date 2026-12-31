//
//  SyncRecoverySheet.swift
//  osaurus
//
//  Make This the Main Device: whether the old one is lost or replaced, the
//  devices that stay, what the others did that stays with them out, then the
//  recovery phrase (`SyncRecovery`). And the alarm on every other device
//  after somebody did this, until the user says it was them.
//

import AppKit
import Combine
import OsaurusRepository
import OsaurusSync
import SwiftUI

struct SyncRecoverySheet: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    let onClose: () -> Void

    @StateObject private var recovery = SyncRecovery()
    @State private var phrase = ""
    /// The main one already, after a removal that didn't reach every chat: there is no old one to ask about.
    @State private var isAgain = false

    var body: some View {
        SettingsSheet(
            icon: "star.circle",
            title: isAgain ? "Use Your Recovery Phrase" : "Make This the Main Device",
            width: SettingsSheetWidth.regular,
            primary: primary,
            secondary: secondary,
            onClose: onClose
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: theme.space.s16) {
                    if let problem = recovery.problem {
                        SettingsCallout(
                            icon: "exclamationmark.circle.fill", title: "That Didn't Work", message: problem,
                            verbatimMessage: true, tone: .error)
                    }
                    switch recovery.step {
                    case .reason: if !isAgain { reason }
                    case .devices: devices
                    case .people: people
                    case .phrase: SyncPhraseEntry(text: $phrase, note: phraseNote)
                    case let .done(left): done(left)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 460)
        }
        .interactiveDismissDisabled(recovery.isWorking)
        .environment(\.theme, theme)
        .onAppear {
            guard account.isMainDevice, recovery.step == .reason else { return }
            isAgain = true
            recovery.choose(.replacing)
        }
        .onDisappear { phrase = "" }
    }

    // MARK: - Buttons

    private var primary: SettingsSheetFooter.Action? {
        switch recovery.step {
        case .reason: nil
        case .devices, .people:
            .init(label: "Continue", isEnabled: !recovery.isWorking, isLoading: recovery.isWorking, handler: advance)
        case .phrase:
            .init(
                label: "Make Main Device",
                isEnabled: SyncAccountPhrase.isComplete(phrase) && !recovery.isWorking,
                isLoading: recovery.isWorking, handler: finish)
        case .done: .init(label: "Done", handler: onClose)
        }
    }

    private var secondary: SettingsSheetFooter.Action? {
        switch recovery.step {
        case .reason: .init(label: "Cancel", handler: onClose)
        case .devices where isAgain: .init(label: "Cancel", isEnabled: !recovery.isWorking, handler: onClose)
        case .devices, .people, .phrase:
            .init(label: "Back", isEnabled: !recovery.isWorking) {
                phrase = ""
                recovery.back()
            }
        case .done: nil
        }
    }

    /// The phrase field sits behind the owner check, as every one on version 2.
    private func advance() {
        let asksNext = recovery.step == .people || recovery.chats.isEmpty
        guard asksNext else { return recovery.next() }
        SyncAccountActions.asOwner(L("enter your recovery phrase")) { recovery.next() }
    }

    private func finish() {
        let typed = phrase
        Task {
            await recovery.finish(phrase: typed)
            if recovery.step != .phrase { phrase = "" }
        }
    }

    // MARK: - Steps

    @ViewBuilder
    private var reason: some View {
        text("Your account has one main device, the only one that adds and removes devices. With your recovery phrase, this Mac can take its place. What happened to the old one?")
        SettingsGroup {
            choice("It's lost or stolen", "Only this Mac stays unless you say otherwise.", "exclamationmark.shield", .lost)
            choice("I'm replacing it", "Your other devices stay.", "arrow.triangle.2.circlepath", .replacing)
        }
    }

    private func choice(_ title: String, _ detail: String, _ icon: String, _ reason: SyncRecovery.Reason) -> some View {
        SettingsRow(title: title, description: detail, leading: { SettingsIconTile(icon: icon) }) {
            SettingsButton(.secondary, "Choose", isLoading: recovery.isWorking && recovery.reason == reason) {
                recovery.choose(reason)
            }
            .disabled(recovery.isWorking)
        }
    }

    @ViewBuilder
    private var devices: some View {
        text(
            recovery.reason == .lost
                ? "Tick only devices you have in front of you. Every device you leave out is out of your account and has to be added again."
                : "Every device you leave out is out of your account and has to be added again.")
        SettingsGroup {
            ForEach(recovery.options?.devices ?? [], id: \.device) { device in
                SettingsToggle(
                    title: device.isSelf ? L("This Mac") : Self.name(device, account: account),
                    description: Self.detail(device, name: account.deviceName),
                    verbatim: true,
                    isOn: Binding(
                        get: { recovery.keep.contains(device.device) }, set: { recovery.setKeeps($0, device) })
                )
                .disabled(device.isSelf || recovery.isWorking)
            }
        }
        if !recovery.leftOut.isEmpty {
            SettingsCallout(
                icon: "person.crop.circle.badge.minus", title: "Out of Your Account",
                message: String(
                    format: L("%@. They keep the chats they already have, but get nothing new."),
                    recovery.leftOut.map { Self.name($0, account: account) }.formatted(.list(type: .and))),
                verbatimMessage: true, tone: .warning)
        }
    }

    static func name(_ device: CheckpointDevice, account: SyncAccountModel) -> String {
        device.name ?? account.deviceName(device.device)
    }

    /// What the device is, when it was added and by which one, and whatever is out of the ordinary first.
    static func detail(_ device: CheckpointDevice, name: (String) -> String) -> String {
        var parts: [String] = []
        if device.isAdmin { parts.append(L("Main device until now")) }
        if device.recent { parts.append(L("May have been added in the last 30 days")) }
        switch device.standing {
        case .active: break
        case .removed:
            parts.append(device.removedBy.map { String(format: L("Removed by %@"), name($0)) } ?? L("Removed"))
        case .left: parts.append(L("Left your account"))
        case .notListed, .someBranches, .unknown: parts.append(L("Not on your account's list"))
        }
        if let ms = device.addedMs {
            let date = Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .omitted)
            parts.append(
                device.addedBy.map { String(format: L("Added on %@ by %@"), date, name($0)) }
                    ?? String(format: L("Added on %@"), date))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var people: some View {
        text("The devices you leave out did this in your chats, and it stays unless you change it here. Most of these people are probably friends, so nobody is chosen. Whoever goes takes along the people they let in and what they wrote there.")
        ForEach(recovery.leftOut, id: \.device) { device in
            let everyone = recovery.everyone(from: device.device)
            if everyone.count > 1 {
                SettingsButton(
                    .secondary,
                    String(format: L("Choose Everyone From %@"), Self.name(device, account: account)),
                    size: .compact, verbatim: true
                ) { recovery.peopleOut.formUnion(everyone) }
            }
        }
        ForEach(recovery.chats) { chat in
            SettingsSection(title: SyncVersion2.chatName(chat.scope, core: SyncService.shared.core), verbatimTitle: true) {
                ForEach(chat.people) { person in personRow(person, in: chat) }
                if let device = chat.leftBy { leftRow(chat, by: account.deviceName(device)) }
                ForEach(Array(chat.others.enumerated()), id: \.offset) { _, change in
                    SettingsRow(
                        title: Self.what(change, device: account.deviceName(change.device)),
                        description: change.recent ? L("In the last 30 days, or not known to be older") : "",
                        verbatimTitle: true, verbatimDescription: true
                    ) { EmptyView() }
                }
            }
        }
    }

    @ViewBuilder
    private func personRow(_ person: SyncRecovery.Person, in chat: SyncRecovery.Chat) -> some View {
        let device = account.deviceName(person.device)
        let title =
            person.claimsDevice
            ? String(format: L("%@, on your %@"), Self.person(person.principal), device) : Self.person(person.principal)
        let detail = [
            person.claimsDevice
                ? String(format: L("Says %@ is theirs. It stays in this chat as theirs until they are out."), device)
                : String(format: L("Let in by %@"), device),
            person.recent ? L("In the last 30 days, or not known to be older") : nil,
            person.canGo ? nil : L("Can't be taken out from this Mac"),
        ].compactMap { $0 }.joined(separator: " · ")
        if person.canGo {
            let out = PersonOut(scope: chat.scope, principal: person.principal)
            SettingsToggle(
                title: String(format: L("Take out %@"), title), description: detail, verbatim: true,
                isOn: Binding(
                    get: { recovery.peopleOut.contains(out) },
                    set: { if $0 { recovery.peopleOut.insert(out) } else { recovery.peopleOut.remove(out) } }))
        } else {
            SettingsRow(title: title, description: detail, verbatimTitle: true, verbatimDescription: true) { EmptyView() }
        }
    }

    @ViewBuilder
    private func leftRow(_ chat: SyncRecovery.Chat, by device: String) -> some View {
        if chat.canRejoin {
            SettingsToggle(
                title: L("Go back into this chat"),
                description: String(
                    format: L("%@ took your account out of it. That is also how a chat is deleted, so it may have been you."),
                    device),
                verbatim: true,
                isOn: Binding(
                    get: { recovery.rejoin.contains(chat.scope) },
                    set: { if $0 { recovery.rejoin.insert(chat.scope) } else { recovery.rejoin.remove(chat.scope) } }))
        } else {
            SettingsRow(
                title: String(format: L("%@ took your account out of this chat"), device),
                description: L("Somebody in it has to invite you again."),
                verbatimTitle: true, verbatimDescription: true
            ) { EmptyView() }
        }
    }

    /// Somebody in a chat. This Mac knows no names for other people yet.
    static func person(_ principal: String) -> String {
        String(
            format: principal.hasPrefix("a:") ? L("an agent (%@)") : L("someone else (%@)"),
            String(principal.dropFirst(2).prefix(8)))
    }

    static func what(_ change: CheckpointChange, device: String) -> String {
        switch change.what {
        case .removed: String(format: L("%@ took out %@"), device, person(change.principal))
        case .changedRole: String(format: L("%@ changed what %@ may do"), device, person(change.principal))
        case .hostsAgent: String(format: L("%@ runs %@, which won't answer any more"), device, person(change.principal))
        case .letIn: String(format: L("%@ let in %@"), device, person(change.principal))
        case .left: String(format: L("%@ took your account out of this chat"), device)
        }
    }

    private var phraseNote: LocalizedStringKey {
        "First open Osaurus on the devices you keep, near this Mac and online: a chat this Mac doesn't have yet can't be put right now. Then enter your account's recovery phrase."
    }

    @ViewBuilder
    private func done(_ left: [String]) -> some View {
        SettingsCallout(
            icon: "checkmark.circle.fill", title: "This Mac Is the Main Device",
            message: "It adds and removes your account's devices from now on. Your other devices show an alert about it: choose It Was Me there.",
            tone: .success)
        if !left.isEmpty {
            SettingsCallout(
                icon: "exclamationmark.triangle.fill", title: "Some Chats Stay as They Were",
                message: String(
                    format: L("The devices you left out are still in these chats, because taking them out would cost somebody else their place, or it didn't work yet: %@."),
                    left.formatted(.list(type: .and))),
                verbatimMessage: true, tone: .warning)
        }
        if let update = SyncUpdateNotice.afterRecovery(SyncStatusModel.shared.mismatchedNames) {
            SettingsCallout(
                icon: "arrow.down.circle.fill", title: "Osaurus Needs an Update", message: update, verbatimMessage: true,
                tone: .warning)
        }
    }

    private func text(_ key: LocalizedStringKey) -> some View {
        Text(key, bundle: .module)
            .font(SettingsFont.body)
            .foregroundColor(theme.text.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The field for the account's recovery phrase. The words live in the caller's state while it is on screen and go
/// nowhere but the core.
struct SyncPhraseEntry: View {
    @Environment(\.theme) private var theme
    @Binding var text: String
    let note: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            Text(note, bundle: .module)
                .font(SettingsFont.body)
                .foregroundColor(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SettingsTextField(
                placeholder: "Enter the 24 words, separated by spaces",
                text: $text,
                axis: .vertical,
                lineLimit: 3,
                monospaced: true
            )
            Text("If you made the account with your Osaurus wallet, its recovery phrase works too.", bundle: .module)
                .font(SettingsFont.caption)
                .foregroundColor(theme.text.tertiary)
        }
    }
}

// MARK: - The alarm

/// Somebody made another device the main one with the recovery phrase, and the user hasn't said it was them.
struct SyncAlarmNotice: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    let onMove: () -> Void

    var body: some View {
        if let checkpoint = account.alarm {
            SettingsCallout(
                icon: "exclamationmark.shield.fill",
                title: "Your Account Has a New Main Device",
                message: Self.message(checkpoint, name: account.deviceName),
                verbatimMessage: true,
                tone: .error
            ) {
                HStack(spacing: theme.space.s8) {
                    SettingsButton(.primary, "It Was Me") { account.acknowledge(checkpoint) }
                    SettingsButton(.secondary, "It Wasn't Me…") { onMove() }
                }
            }
        }
    }

    static func message(_ checkpoint: AccountCheckpoint, name: (String) -> String) -> String {
        let date = Date(timeIntervalSince1970: Double(checkpoint.firstSeenMs) / 1000)
            .formatted(date: .abbreviated, time: .shortened)
        var lines = [
            String(
                format: L("Someone used your recovery phrase to make %@ your account's main device. This Mac first saw it on %@."),
                checkpoint.writer.map(name) ?? L("an unknown device"), date)
        ]
        if !checkpoint.dropped.isEmpty {
            lines.append(
                String(
                    format: L("These devices are out of the account: %@."),
                    checkpoint.dropped.map(name).formatted(.list(type: .and))))
        }
        lines.append(L("If it wasn't you, whoever did it has your phrase. Move to a new account."))
        return lines.joined(separator: " ")
    }
}

/// The same alarm over whatever is on screen: on every start, and as it happens, until the user answers.
@MainActor
enum SyncRecoveryAlert {
    private static var watch: AnyCancellable?
    /// Shown since this launch: another start shows it again, and a newer list shows at once.
    private static var shown: Set<String> = []

    static func start() {
        guard watch == nil, !TestProcessIsolation.isTestProcess else { return }
        watch = SyncAccountModel.shared.$accountStatus
            .receive(on: DispatchQueue.main)
            .sink { _ in Task { @MainActor in show() } }
    }

    private static func show() {
        let account = SyncAccountModel.shared
        guard let checkpoint = account.alarm, shown.insert(checkpoint.id).inserted else { return }
        // From the run loop: a dialog opened inside a main actor job holds up every other one until it is answered.
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated { ask(about: checkpoint, account: account) }
        }
    }

    private static func ask(about checkpoint: AccountCheckpoint, account: SyncAccountModel) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = L("Your Account Has a New Main Device")
        alert.informativeText = SyncAlarmNotice.message(checkpoint, name: account.deviceName)
        alert.addButton(withTitle: L("It Was Me")).keyEquivalent = ""
        alert.addButton(withTitle: L("It Wasn't Me…")).keyEquivalent = ""
        alert.addButton(withTitle: L("Ask Me Later")).keyEquivalent = "\u{1b}"
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            account.acknowledge(checkpoint)
        case .alertSecondButtonReturn:
            account.asksToMove = true
            AppDelegate.shared?.showManagementWindow(initialTab: .devices)
        default:
            break
        }
    }
}
