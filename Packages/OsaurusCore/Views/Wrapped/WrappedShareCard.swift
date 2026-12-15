//
//  WrappedShareCard.swift
//  osaurus
//
//  The last Wrapped slide and the image people can share. The card holds
//  counts and model or tool names only: no chat titles, message text,
//  agent names or memory topics.
//

import AppKit
import SwiftUI

/// Portrait 4:5 card, rendered at 3× for a 1200×1500 PNG.
struct WrappedShareCardView: View {
    static let size = CGSize(width: 400, height: 500)

    let stats: WrappedStats
    let year: Int
    /// The summary step's background, passed in so the PNG renders it too.
    var backgroundImage: NSImage?

    private var cardBackground: some View {
        ZStack {
            WrappedPalette.night
            Color.clear
                .overlay {
                    if let backgroundImage {
                        Image(nsImage: backgroundImage)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .clipped()
            Color.black.opacity(0.3)
        }
    }

    var body: some View {
        ZStack {
            cardBackground
            snow

            VStack(alignment: .leading, spacing: 0) {
                // Title block.
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: L("My year in Osaurus").uppercased())
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .tracking(1.6)
                        .opacity(0.85)
                    Text(verbatim: String(year))
                        .font(.system(size: 64, weight: .black, design: .rounded))
                }

                rule.padding(.vertical, 16)

                // Stats, two columns with room between rows.
                Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 22) {
                    ForEach(Array(cells.chunked(into: 2).enumerated()), id: \.offset) { _, row in
                        GridRow {
                            ForEach(row, id: \.label) { item in
                                cell(item.value, item.label)
                            }
                        }
                    }
                }

                if let model = stats.topModels.first {
                    rule.padding(.vertical, 16)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: L("Top model").uppercased())
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .tracking(1.4)
                            .opacity(0.8)
                        Text(verbatim: WrappedFormat.modelName(model.name))
                            .font(.system(size: 19, weight: .heavy, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    }
                }

                Spacer(minLength: 16)

                HStack {
                    Text(verbatim: "Osaurus Wrapped")
                        .font(.system(size: 13, weight: .heavy, design: .rounded))
                    Spacer()
                    Text(verbatim: "osaurus.ai")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .opacity(0.8)
                }
            }
            .padding(32)
            .foregroundStyle(WrappedPalette.snow)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private struct Cell {
        let value: String
        let label: String
    }

    /// The stats on the card, in reading order; ones without data are left out.
    private var cells: [Cell] {
        var cells = [
            Cell(value: WrappedFormat.number(stats.messagesSent), label: L("Messages sent")),
            Cell(value: WrappedFormat.number(stats.activeChats), label: L("Chats")),
        ]
        if stats.totalWorkSeconds >= 60 {
            cells.append(Cell(value: WrappedFormat.duration(stats.totalWorkSeconds, style: .abbreviated), label: L("AI work time")))
        }
        if stats.localReplies > 0 {
            cells.append(Cell(value: WrappedFormat.percent(stats.localShare), label: L("Local Model Usage")))
        }
        if stats.longestStreakDays >= 2 {
            cells.append(Cell(value: WrappedFormat.number(stats.longestStreakDays), label: L("Day streak")))
        }
        if let hour = stats.busiestHour {
            cells.append(Cell(value: WrappedFormat.persona(hour: hour), label: L("Chat style")))
        }
        return cells
    }

    private var rule: some View {
        Rectangle()
            .fill(WrappedPalette.snow.opacity(0.25))
            .frame(height: 1)
    }

    private func cell(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: value)
                .font(.system(size: 26, weight: .black, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            Text(verbatim: label)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .opacity(0.85)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Static snow, so the rendered image is the same every time.
    private var snow: some View {
        Canvas { context, size in
            for i in 0..<40 {
                let seed = Double(i) * 7.31
                let x = (sin(seed * 2.3) + 1) / 2 * size.width
                let y = (cos(seed * 1.7) + 1) / 2 * size.height
                let r = 1.5 + (sin(seed) + 1) * 1.5
                context.fill(
                    Path(ellipseIn: CGRect(x: x, y: y, width: r, height: r)),
                    with: .color(.white.opacity(0.3))
                )
            }
        }
    }
}

@MainActor
enum WrappedShareCard {
    static func render(
        stats: WrappedStats,
        year: Int,
        backgroundImage: NSImage?,
        scale: CGFloat = 3
    ) -> NSImage? {
        let renderer = ImageRenderer(
            content: WrappedShareCardView(stats: stats, year: year, backgroundImage: backgroundImage)
        )
        renderer.scale = scale
        renderer.proposedSize = ProposedViewSize(WrappedShareCardView.size)
        guard let cgImage = renderer.cgImage else { return nil }
        let size = WrappedShareCardView.size
        guard
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: rep)
        else { return nil }
        context.imageInterpolation = .high
        context.cgContext.draw(cgImage, in: CGRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh))
        rep.size = size
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return image
    }
}

/// Last slide: the card, plus share, copy and save.
struct WrappedSummarySlide: View {
    let stats: WrappedStats
    let year: Int
    /// The dino's look; changing it twirls the dino into the new outfit.
    @Binding var costume: DinoCostume

    @State private var image: NSImage?
    @State private var sharing = false
    @State private var copied = false
    @ObservedObject private var backdrop = WrappedBackdropStore.shared

    /// The summary step's background image, once decoded.
    private var cardImage: NSImage? {
        backdrop.images[WrappedSlide.summary.backgroundImage]
    }

    private func renderCard() {
        image = WrappedShareCard.render(stats: stats, year: year, backgroundImage: cardImage)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 48) {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: L("That's a wrap"))
                    .font(.system(size: 44, weight: .black, design: .rounded))
                // The dino stands here; its anchor lives in the root view.
                Spacer(minLength: 200)
                dressUp
                    .padding(.bottom, 16)
                VStack(alignment: .leading, spacing: 10) {
                    pill(L("Share…"), systemImage: "square.and.arrow.up") { sharing = true }
                        .background(SharingServicePresenter(isPresented: $sharing, items: image.map { [$0] } ?? []))
                    pill(copied ? L("Copied") : L("Copy Image"), systemImage: copied ? "checkmark" : "doc.on.doc") {
                        guard let image else { return }
                        WorkflowShareCard.copy(image)
                        copied = true
                    }
                    pill(L("Save Image"), systemImage: "arrow.down.to.line") {
                        guard let image else { return }
                        _ = WorkflowShareCard.save(image, suggestedName: "Osaurus Wrapped \(year).png")
                    }
                }
                .disabled(image == nil)
            }
            .frame(maxHeight: WrappedShareCardView.size.height)

            // The one Liquid Glass surface in Wrapped: a frame that lifts the card.
            WrappedShareCardView(stats: stats, year: year, backgroundImage: cardImage)
                .padding(12)
                .modifier(WrappedGlassBackground(shape: RoundedRectangle(cornerRadius: 32, style: .continuous)))
                .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
        }
        .frame(maxWidth: .infinity)
        .foregroundStyle(WrappedPalette.snow)
        .onAppear(perform: renderCard)
        .onChange(of: cardImage) { renderCard() }
    }

    /// Pick which dino stands on the summary; its winter outfit stays.
    private var dressUp: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: L("Pick your dino").uppercased())
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .tracking(1.4)
                .opacity(0.8)
            HStack(spacing: 6) {
                ForEach(DinoSpecies.allCases, id: \.self) { species in
                    speciesChip(species)
                }
            }
        }
    }

    private func speciesChip(_ species: DinoSpecies) -> some View {
        let selected = costume.species == species
        return Button {
            costume.species = species
        } label: {
            Text(verbatim: species.displayName)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .foregroundStyle(selected ? WrappedPalette.night : WrappedPalette.snow)
                .background(
                    Capsule().fill(selected ? WrappedPalette.snow : .clear)
                )
                .overlay(Capsule().strokeBorder(WrappedPalette.snow.opacity(0.35), lineWidth: 1))
                // A plain button only hits its opaque pixels, and an unselected
                // chip is clear, so only the letters took clicks. Make the whole
                // capsule the target.
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .animation(.easeOut(duration: 0.15), value: selected)
    }

    private func pill(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label {
                Text(verbatim: title)
            } icon: {
                Image(systemName: systemImage)
            }
            .font(.system(size: 13, weight: .bold, design: .rounded))
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Capsule().fill(WrappedPalette.snow.opacity(0.18)))
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
    }
}

private extension DinoSpecies {
    /// Proper names, the same in every language.
    var displayName: String {
        switch self {
        case .rex: return "Rex"
        case .trice: return "Trice"
        case .bronto: return "Bronto"
        }
    }
}

private extension Array {
    /// Consecutive slices of `size`, the last one possibly shorter.
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
