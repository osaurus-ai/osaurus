//
//  WrappedPodium.swift
//  osaurus
//
//  The model leaderboard: the top three models on a podium
//  in the medal-ceremony order 2 · 1 · 3. The blocks rise one after the
//  other, and the dino stands on the winner's block (its anchor is set
//  from `floorInset` and `heights`).
//

import SwiftUI

struct WrappedPodium: View {
    let models: [WrappedStats.Ranked]

    /// Distance from the window's bottom edge to the podium floor.
    static let floorInset: CGFloat = 80
    /// Block heights for places 1, 2 and 3.
    static let heights: [CGFloat] = [230, 170, 125]
    static let blockWidth: CGFloat = 190
    static let spacing: CGFloat = 14

    /// Horizontal offset of the first-place block's middle from the podium's
    /// middle. With three blocks the winner is in the center. With two (2nd,
    /// 1st) the pair is centered, so the winner sits half a block right.
    static func winnerOffset(count: Int) -> CGFloat {
        count == 2 ? (blockWidth + spacing) / 2 : 0
    }

    @State private var risen = false

    var body: some View {
        HStack(alignment: .bottom, spacing: Self.spacing) {
            // Ceremony order: second, first, third.
            ForEach([1, 0, 2].filter { $0 < models.count }, id: \.self) { place in
                block(place: place, model: models[place])
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.7, dampingFraction: 0.72).delay(0.15)) { risen = true }
        }
    }

    private func block(place: Int, model: WrappedStats.Ranked) -> some View {
        let height = Self.heights[place]
        return VStack(spacing: 6) {
            Text(verbatim: String(place + 1))
                .font(.system(size: place == 0 ? 44 : 34, weight: .black, design: .rounded))
            Text(verbatim: WrappedFormat.shortModelName(model.name))
                .font(.system(size: 15, weight: .heavy, design: .rounded))
                .lineLimit(1)
                .truncationMode(.tail)
                .help(WrappedFormat.modelName(model.name))
            Text(verbatim: WrappedFormat.number(model.count) + " · " + L("Replies"))
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .opacity(0.85)
            Spacer(minLength: 0)
        }
        .foregroundStyle(WrappedPalette.snow)
        .padding(.top, 14)
        .padding(.horizontal, 12)
        .frame(width: Self.blockWidth, height: height)
        .modifier(WrappedBlurBackground(shape: UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18)))
        // Rise from the floor, second place first, then the winner, then third.
        .scaleEffect(x: 1, y: risen ? 1 : 0.02, anchor: .bottom)
        .opacity(risen ? 1 : 0)
        .animation(
            .spring(response: 0.7, dampingFraction: 0.72).delay([0.35, 0.15, 0.55][place]),
            value: risen
        )
    }
}

/// A duration shown big, with a label: "12 minutes / Spent running tools".
struct DurationStat: View {
    let seconds: Double
    let label: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: WrappedFormat.duration(seconds))
                .font(.system(size: 30, weight: .heavy, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(verbatim: label)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .opacity(0.85)
        }
    }
}
