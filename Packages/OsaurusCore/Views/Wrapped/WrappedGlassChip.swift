//
//  WrappedGlassChip.swift
//  osaurus
//
//  Slide headings ("Longest streak", "Your top model", …) sit on a
//  blurred chip so they lift off the background image: a
//  frosted blur capsule (`WrappedBlurBackground`).
//

import SwiftUI

struct WrappedGlassChip: View {
    let text: String

    var body: some View {
        Text(verbatim: text.uppercased())
            .font(.system(size: 20, weight: .heavy, design: .rounded))
            .tracking(1.4)
            .foregroundStyle(WrappedPalette.snow)
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .modifier(WrappedBlurBackground(shape: Capsule()))
    }
}

/// Liquid Glass in `shape` on macOS 26; a frosted fill with a rim before it.
struct WrappedGlassBackground<S: InsettableShape>: ViewModifier {
    var shape: S

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.strokeBorder(WrappedPalette.snow.opacity(0.35), lineWidth: 1)
                }
            }
        }
    }
}

/// Frosted blur in `shape` with a thin rim, for headings and arrows. Liquid
/// Glass is kept for the summary card alone, so it stays the one elevated
/// piece.
struct WrappedBlurBackground<S: InsettableShape>: ViewModifier {
    var shape: S

    func body(content: Content) -> some View {
        content.background {
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(.black.opacity(0.12))
                shape.strokeBorder(WrappedPalette.snow.opacity(0.28), lineWidth: 1)
            }
        }
    }
}
