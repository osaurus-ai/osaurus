//
//  PromptLabMenu.swift
//  osaurus
//
//  Debug builds only: the File ▸ Debug menu that drives `PromptLab`.
//

#if DEBUG

    import SwiftUI

    public struct PromptLabMenu: View {
        @ObservedObject private var lab = PromptLab.shared
        @ObservedObject private var windows = ChatWindowManager.shared

        public init() {}

        public var body: some View {
            Menu {
                targetPicker
                Picker(selection: $lab.delay) {
                    ForEach(PromptLab.Delay.allCases) { Text(verbatim: $0.title).tag($0) }
                } label: {
                    Text(verbatim: "Delay")
                }
                Toggle(isOn: $lab.shortTimeouts) {
                    Text(verbatim: "Short Timeouts (15 Seconds)")
                }
                Toggle(isOn: $lab.deliversToPhoneAndDesktop) {
                    Text(verbatim: "Deliver to Phone and Desktop")
                }

                Divider()

                ForEach(PromptLab.Group.allCases) { group in
                    Menu {
                        ForEach(group.prompts) { prompt in
                            Button {
                                lab.raise(prompt)
                            } label: {
                                Text(verbatim: prompt.title)
                            }
                        }
                        Divider()
                        Button {
                            lab.raiseAll(in: group)
                        } label: {
                            Text(verbatim: "Raise All \(group.title)")
                        }
                    } label: {
                        Text(verbatim: group.title)
                    }
                }

                Divider()

                Button {
                    lab.clearAll()
                } label: {
                    Text(verbatim: "Clear All Prompts")
                }
            } label: {
                Text(verbatim: "Prompt Lab")
            }
        }

        private var targetPicker: some View {
            Picker(selection: $lab.target) {
                Text(verbatim: "Frontmost Chat").tag(PromptLab.Target.frontmost)
                Text(verbatim: "Every Open Window").tag(PromptLab.Target.everyWindow)
                Text(verbatim: "No Open Chat (Like the Paired Phone)").tag(PromptLab.Target.noOpenChat)
                ForEach(lab.tabOptions, id: \.window) { window in
                    Divider()
                    Section {
                        ForEach(window.tabs) { option in
                            Text(verbatim: option.title).tag(option.target)
                        }
                    } header: {
                        Text(verbatim: window.window)
                    }
                }
            } label: {
                Text(verbatim: "Target")
            }
        }
    }

#endif
