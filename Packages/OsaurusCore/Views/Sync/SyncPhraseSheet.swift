//
//  SyncPhraseSheet.swift
//  osaurus
//
//  The recovery phrase, asked for one action on the account, then what came
//  of it. The caller checks the owner first.
//

import OsaurusSync
import SwiftUI

/// What the sheet asks for and does. `run` gets the words and gives them to nothing but the core.
struct SyncPhraseRequest: Identifiable {
    enum Answer: Equatable {
        /// The words stay on screen to be corrected.
        case failed(String)
        case done(title: String, message: String, isGood: Bool)
    }

    let id = UUID()
    let title: LocalizedStringKey
    let note: LocalizedStringKey
    let action: LocalizedStringKey
    let run: @MainActor (String) async -> Answer
}

struct SyncPhraseSheet: View {
    @Environment(\.theme) private var theme
    let request: SyncPhraseRequest
    let onClose: () -> Void

    @State private var phrase = ""
    @State private var isWorking = false
    @State private var answer: SyncPhraseRequest.Answer?

    var body: some View {
        SettingsSheet(
            icon: "key", title: request.title, width: SettingsSheetWidth.regular, primary: primary,
            secondary: isDone ? nil : .init(label: "Cancel", isEnabled: !isWorking, handler: onClose),
            onClose: onClose
        ) {
            VStack(alignment: .leading, spacing: theme.space.s16) {
                switch answer {
                case let .done(title, message, isGood):
                    SettingsCallout(
                        icon: isGood ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                        title: title, message: message, verbatimMessage: true,
                        tone: isGood ? .success : .warning)
                case let .failed(problem):
                    SettingsCallout(
                        icon: "exclamationmark.circle.fill", title: "That Didn't Work", message: problem,
                        verbatimMessage: true, tone: .error)
                    SyncPhraseEntry(text: $phrase, note: request.note)
                case nil:
                    SyncPhraseEntry(text: $phrase, note: request.note)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .interactiveDismissDisabled(isWorking)
        .environment(\.theme, theme)
        .onDisappear { phrase = "" }
    }

    private var isDone: Bool { if case .done = answer { true } else { false } }

    private var primary: SettingsSheetFooter.Action {
        if isDone { return .init(label: "Done", handler: onClose) }
        return .init(
            label: request.action, isEnabled: SyncAccountPhrase.isComplete(phrase) && !isWorking, isLoading: isWorking
        ) {
            let typed = phrase
            isWorking = true
            Task {
                answer = await request.run(typed)
                isWorking = false
                if isDone { phrase = "" }
            }
        }
    }
}
