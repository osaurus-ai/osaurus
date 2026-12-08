//
//  QuickActionFields.swift
//  osaurus
//
//  The fields of one Action Bar starter: icon, label, and the prompt a tap
//  puts in the composer. Shared by the Agents page and the New Agent card.
//

import SwiftUI

struct QuickActionFields: View {
    @Environment(\.theme) private var theme
    @Binding var action: AgentQuickAction
    @State private var pickingIcon = false

    /// An empty icon shows as `star`, matching the row's tile.
    private var icon: Binding<String> {
        Binding(get: { action.icon.isEmpty ? "star" : action.icon }, set: { action.icon = $0 })
    }

    var body: some View {
        VStack(spacing: theme.space.s10) {
            HStack(spacing: theme.space.s10) {
                SettingsSymbolPicker(
                    source: .catalog(.shared, allowsCustom: true), selection: icon, isPresented: $pickingIcon,
                    help: "Choose Icon")
                SettingsTextField(placeholder: L("Display text"), text: $action.text, icon: "textformat")
            }
            SettingsTextField(
                placeholder: L("Starter prompt (e.g. 'Help me plan my meals for the next 7 days.')"),
                text: $action.prompt,
                icon: "text.cursor",
                axis: .vertical,
                lineLimit: 6,
                minLines: 2
            )
        }
    }
}
