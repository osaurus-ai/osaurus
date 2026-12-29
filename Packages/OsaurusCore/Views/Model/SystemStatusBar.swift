//
//  SystemStatusBar.swift
//  osaurus
//
//  Compact RAM + storage status bar shown above the Local Models table.
//

import SwiftUI

// MARK: - System Status Bar

/// Compact bar showing free memory and storage with mini gauges.
struct SystemStatusBar: View {
    @Environment(\.theme) private var theme
    let totalMemoryGB: Double
    let usedMemoryGB: Double
    let availableStorageGB: Double
    let totalStorageGB: Double

    /// Formats a GB value as "512 GB" or "1.5 TB" once it crosses 1000 GB.
    private func formatCapacity(_ gigabytes: Double) -> String {
        if gigabytes >= 1000 {
            return String(format: LCached("%.1f TB"), gigabytes / 1000)
        }
        return String(format: LCached("%.0f GB"), gigabytes)
    }

    var body: some View {
        HStack(spacing: theme.space.s20) {
            ResourceGauge(
                label: LCached("hardware.memory.label"),
                icon: "memorychip",
                usedFraction: totalMemoryGB > 0 ? usedMemoryGB / totalMemoryGB : 0,
                detail: String(
                    format: LCached("%@ free of %@"),
                    formatCapacity(max(0, totalMemoryGB - usedMemoryGB)),
                    formatCapacity(totalMemoryGB)
                )
            )

            ResourceGauge(
                label: LCached("Storage"),
                icon: DirectoryPickerService.shared.hasValidDirectory ? "externaldrive" : "internaldrive",
                usedFraction: totalStorageGB > 0
                    ? (totalStorageGB - availableStorageGB) / totalStorageGB : 0,
                detail: String(
                    format: LCached("%@ free of %@"),
                    formatCapacity(availableStorageGB),
                    formatCapacity(totalStorageGB)
                )
            )
        }
        .padding(.horizontal, theme.space.s24)
        .padding(.vertical, theme.space.s8)
    }
}

/// Reusable mini gauge showing a label, icon, detail text, and color-coded progress bar.
struct ResourceGauge: View {
    @Environment(\.theme) private var theme

    let label: String
    let icon: String
    let usedFraction: Double
    let detail: String

    private var clampedFraction: Double { min(1.0, max(0, usedFraction)) }

    private var barColor: Color {
        if clampedFraction < 0.7 { return theme.status.success.foreground }
        if clampedFraction < 0.9 { return theme.status.warning.foreground }
        return theme.status.error.foreground
    }

    var body: some View {
        HStack(spacing: theme.space.s8) {
            Image(systemName: icon)
                .glyphSize(.caption, weight: .medium)
                .foregroundColor(theme.text.secondary)

            VStack(alignment: .leading, spacing: theme.space.s6) {
                HStack(spacing: theme.space.s4) {
                    Text(label)
                        .font(SettingsFont.smallLabel)
                        .foregroundColor(theme.text.secondary)
                    Spacer()
                    Text(detail)
                        .font(SettingsFont.monoSmall)
                        .foregroundColor(barColor)
                }

                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: theme.radius.small)
                            .fill(theme.surface.hover)
                        RoundedRectangle(cornerRadius: theme.radius.small)
                            .fill(barColor)
                            .frame(width: geometry.size.width * clampedFraction)
                    }
                }
                .frame(height: 4)
            }
        }
        .frame(maxWidth: .infinity)
    }
}
