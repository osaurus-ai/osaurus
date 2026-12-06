//
//  WrappedDino.swift
//  osaurus
//
//  The Rive dino that hosts Wrapped. Same `dino.riv` as onboarding,
//  dressed for winter, with a costume and move picked per slide so each
//  slide gets its own character beat.
//

import SwiftUI

enum WrappedDino {
    struct Pose: Equatable {
        var costume: DinoCostume
        var action: DinoAction
        var facingLeft = false
    }

    /// Winter outfit: beanie and scarf.
    private static func winter(_ species: DinoSpecies, _ expression: DinoExpression = .neutral) -> DinoCostume {
        DinoCostume(species: species, headwear: .beanie, bodywear: .scarf, expression: expression)
    }

    static let loading = Pose(costume: winter(.rex, .curious), action: .search)
    static let notEligible = Pose(costume: winter(.bronto, .tired), action: .walkingSad)

    static func pose(for slide: WrappedSlide, stats: WrappedStats) -> Pose {
        switch slide {
        case .intro:
            return Pose(costume: winter(.rex), action: .wave)
        case .messages:
            return Pose(
                costume: DinoCostume(species: .trice, headwear: .starGlasses, bodywear: .scarf),
                action: .jawDrop
            )
        case .model:
            // Mostly local: the dino loves it. Mostly cloud: it thinks it over.
            return Pose(
                costume: DinoCostume(species: .rex, headwear: .mecha, expression: .curious),
                action: stats.localShare >= 0.5 ? .love : .thinking
            )
        case .leaderboard:
            // On top of the winner's block, celebrating.
            return Pose(costume: DinoCostume(species: .rex, headwear: .heartGlasses, bodywear: .scarf), action: .celebrate)
        case .rhythm:
            switch stats.busiestHour ?? 12 {
            case 21...23, 0..<5:
                return Pose(costume: winter(.bronto, .sleepy), action: .sleeping)
            case 5..<10:
                return Pose(costume: winter(.trice, .determined), action: .jumpQuick)
            default:
                return Pose(costume: DinoCostume(species: .trice, headwear: .cowboy), action: .walkingHappy)
            }
        case .streak:
            return Pose(
                costume: DinoCostume(species: .rex, headwear: .fighterDark, expression: .determined),
                action: .running
            )
        case .tools:
            return Pose(
                costume: DinoCostume(species: .trice, headwear: .brainBolt, bodywear: .tie, expression: .determined),
                action: .code
            )
        case .agents:
            return Pose(costume: DinoCostume(species: .bronto, headwear: .mecha, bodywear: .backpack), action: .sweep)
        case .summary:
            return Pose(costume: winter(.rex), action: .dancing)
        }
    }
}

extension DinoDirector {
    /// Dresses the dino and starts its move for a slide.
    func strike(_ pose: WrappedDino.Pose) {
        wear(pose.costume)
        face(left: pose.facingLeft)
        play(pose.action)
    }
}

extension WrappedDino {
    /// Where the dino stands: a unit point in the window and a size.
    struct Anchor: Equatable {
        var x: CGFloat
        var y: CGFloat
        var size: CGFloat

        /// Above the centered text on the loading and too-little-history screens.
        static let message = Anchor(x: 0.5, y: 0.32, size: 180)

        /// Center stage under a slide's opening line while the dino tells it.
        static let quip = Anchor(x: 0.5, y: 0.78, size: 150)
    }

    /// A different spot per slide on the stage to the right of the text, so
    /// every step moves the dino somewhere new. On the summary it stands
    /// between the title and the share buttons, left of the card.
    /// Distance from the dino's center to the top of the block it stands on.
    /// A little under half its size, since the art has padding below the feet.
    private static let podiumStandHeight: CGFloat = 55

    static func anchor(for slide: WrappedSlide, podiumCount: Int = 3) -> Anchor {
        switch slide {
        case .intro: return Anchor(x: 0.75, y: 0.60, size: 230)
        case .messages: return Anchor(x: 0.79, y: 0.76, size: 170)
        case .model: return Anchor(x: 0.74, y: 0.42, size: 200)
        // Standing on the first-place block. Worked out from the podium,
        // which sits a fixed distance from the bottom, so it holds at any
        // window height.
        case .leaderboard:
            let blockTop = WrappedView.size.height - WrappedPodium.floorInset - WrappedPodium.heights[0]
            let x = 0.5 + WrappedPodium.winnerOffset(count: podiumCount) / WrappedView.size.width
            return Anchor(x: x, y: (blockTop - podiumStandHeight) / WrappedView.size.height, size: 130)
        case .rhythm: return Anchor(x: 0.79, y: 0.30, size: 160)
        case .streak: return Anchor(x: 0.70, y: 0.72, size: 210)
        case .tools: return Anchor(x: 0.78, y: 0.56, size: 180)
        case .agents: return Anchor(x: 0.72, y: 0.66, size: 200)
        case .summary: return Anchor(x: 0.27, y: 0.50, size: 150)
        }
    }
}
