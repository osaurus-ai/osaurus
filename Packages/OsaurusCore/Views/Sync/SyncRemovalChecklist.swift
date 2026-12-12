//
//  SyncRemovalChecklist.swift
//  osaurus
//
//  Removing an admin device on account version 2: the devices it added,
//  newest first with the date each was added, to tick for removal in the
//  same action. Nothing is ticked until the person ticks it.
//

import AppKit
import OsaurusSync
import SwiftUI

@MainActor
final class SyncRemovalChecklist: ObservableObject {
    /// As `devicesAddedBy` returns them: newest first.
    let devices: [Device]
    @Published private(set) var ticked: Set<String> = []

    init(devices: [Device]) {
        self.devices = devices
    }

    func isTicked(_ device: Device) -> Bool {
        ticked.contains(device.id)
    }

    func setTicked(_ isTicked: Bool, _ device: Device) {
        if isTicked { ticked.insert(device.id) } else { ticked.remove(device.id) }
    }

    /// What one Remove takes: `device`, then the ticked devices in the list's order.
    func removing(_ device: Device) -> [Device] {
        [device] + devices.filter { ticked.contains($0.id) }
    }

    /// The device's kind and the day it was added.
    static func detail(for device: Device) -> String {
        let kind = device.devicePlatform.kindLabel
        guard let ms = device.addedMs else { return kind }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .omitted)
        return String(format: L("%@ · Added %@"), kind, date)
    }
}

/// The checklist under the Remove Device alert's message.
struct SyncRemovalChecklistView: View {
    @ObservedObject var checklist: SyncRemovalChecklist
    let width: CGFloat
    let scrolls: Bool

    /// NSAlert lays its accessory view out by frame, so it gets a fixed size.
    static let width: CGFloat = 320
    static let maxHeight: CGFloat = 240

    static func hosted(_ checklist: SyncRemovalChecklist) -> NSView {
        let measured = NSHostingView(rootView: SyncRemovalChecklistView(checklist: checklist, width: width, scrolls: false))
        let height = measured.fittingSize.height
        let view = NSHostingView(
            rootView: SyncRemovalChecklistView(checklist: checklist, width: width, scrolls: height > maxHeight))
        view.frame = NSRect(x: 0, y: 0, width: width, height: min(height, maxHeight))
        return view
    }

    var body: some View {
        Group {
            if scrolls {
                ScrollView { rows }
            } else {
                rows
            }
        }
        .frame(width: width)
        .environment(\.theme, ThemeManager.shared.currentTheme)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(checklist.devices, id: \.id) { device in
                SettingsToggle(
                    title: device.name,
                    description: SyncRemovalChecklist.detail(for: device),
                    style: .checkbox,
                    verbatim: true,
                    isOn: Binding(
                        get: { checklist.isTicked(device) },
                        set: { checklist.setTicked($0, device) }
                    )
                )
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
