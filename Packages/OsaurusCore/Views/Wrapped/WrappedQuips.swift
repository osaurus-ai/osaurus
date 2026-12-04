//
//  WrappedQuips.swift
//  osaurus
//
//  Each Wrapped slide opens with one playful line that compares its
//  numbers to something everyday ("that's 3 copies of The Great Gatsby"),
//  typed out at center stage before the stats appear.
//

import SwiftUI

enum WrappedQuips {
    /// Words in The Great Gatsby, and the usual words-per-token for English.
    private static let gatsbyWords = 47_094.0
    private static let wordsPerToken = 0.75
    /// A sitcom episode without ads, in minutes.
    private static let sitcomMinutes = 22.0
    /// A paperback page, in words.
    private static let wordsPerPage = 300.0

    /// The line for a slide, or nil when its numbers don't support one.
    static func line(for slide: WrappedSlide, stats: WrappedStats) -> String? {
        switch slide {
        case .intro:
            return L("Grab a snack. Your AI kept receipts (on your Mac, obviously).")

        case .messages:
            let words = Double(stats.outputTokens) * wordsPerToken
            if words >= gatsbyWords {
                let copies = Int((words / gatsbyWords).rounded())
                return copies == 1
                    ? L("Your AI wrote about \(n(copies)) copy of The Great Gatsby. Fewer parties, more bullet points.")
                    : L("Your AI wrote about \(n(copies)) copies of The Great Gatsby. Fewer parties, more bullet points.")
            }
            if words >= wordsPerPage {
                return L("That's about \(n(Int(words / wordsPerPage))) pages of a novel. A page-turner, probably.")
            }
            return stats.messagesSent >= 100
                ? L("More messages than a group chat planning a birthday dinner.")
                : L("Quality over quantity. Very mysterious.")

        case .model:
            guard let top = stats.topModels.first else { return nil }
            let name = WrappedFormat.modelName(top.name)
            return stats.localShare >= 0.5
                ? L("You and \(name), inseparable. Most of your secrets never even left the house.")
                : L("You and \(name), inseparable. Your Mac and the cloud are basically roommates now.")

        case .leaderboard:
            return L("The podium. No doping tests required, just a lot of tokens.")

        case .rhythm:
            let mood: String
            switch stats.busiestHour ?? 12 {
            case 21...23, 0..<5: mood = L("The moon is basically your coworker.")
            case 5..<10: mood = L("You and the coffee machine have an understanding.")
            default: mood = L("Office hours, but make it AI.")
            }
            let episodes = Int((stats.totalWorkSeconds / 60 / sitcomMinutes).rounded())
            guard episodes >= 2 else { return mood }
            return mood + " "
                + L("Your AI worked through \(n(episodes)) sitcom episodes' worth of time. No laugh track.")

        case .streak:
            return L("\(n(stats.longestStreakDays)) days in a row. Your houseplants wish they got this kind of attention.")

        case .tools:
            let perMessage = stats.toolCallsPerMessage.formatted(.number.precision(.fractionLength(1)))
            return L(
                "\(n(stats.toolCalls)) tool calls. That's \(perMessage) for every message you sent. Your AI does not believe in doing one thing at a time."
            )

        case .agents:
            if stats.filesChanged > 0 {
                return L("\(n(stats.filesChanged)) files changed. Somewhere, a code reviewer just felt a chill.")
            }
            return L("Your agents did \(n(stats.tasksRun)) tasks lately. None of them asked for a standup.")

        case .summary:
            return nil
        }
    }

    private static func n(_ value: Int) -> String { WrappedFormat.number(value) }
}

// MARK: - Typewriter

/// Types a line out the way chat streams a reply: word-sized chunks arrive
/// at a readable pace, each fading in over `fadeDuration` (as
/// `TrailingTextFader` does). No cursor: it read as a flicker.
/// Calls `onFinished` after the reader has had time to take it in.
struct WrappedTypewriterText: View {
    let text: String
    /// Wait before the first chunk, so the dino can arrive first.
    var startDelay: TimeInterval = 0.7
    let onFinished: () -> Void

    /// Characters per second: brisk, but slow enough to read along.
    static let charactersPerSecond: Double = 50
    static let fadeDuration: Double = 0.32

    @State private var start: Date?
    @State private var finished = false

    private var chunks: [(text: String, at: Double)] {
        var result: [(String, Double)] = []
        var offset = 0
        // Split after each space, so a chunk is a word plus its space.
        var current = ""
        for character in text {
            current.append(character)
            if character == " " {
                result.append((current, Double(offset) / Self.charactersPerSecond))
                offset += current.count
                current = ""
            }
        }
        if !current.isEmpty { result.append((current, Double(offset) / Self.charactersPerSecond)) }
        return result
    }

    /// Typing time plus a reading pause that grows with the line.
    private var totalDuration: Double {
        let typing = Double(text.count) / Self.charactersPerSecond + Self.fadeDuration
        let words = Double(text.split(separator: " ").count)
        return typing + max(1.4, words * 0.12)
    }

    var body: some View {
        TimelineView(.animation(paused: start == nil || finished)) { timeline in
            let elapsed = start.map { timeline.date.timeIntervalSince($0) } ?? 0
            composed(elapsed: elapsed)
        }
        .font(.system(size: 30, weight: .heavy, design: .rounded))
        .multilineTextAlignment(.center)
        .foregroundStyle(WrappedPalette.snow)
        .task {
            try? await Task.sleep(for: .seconds(startDelay))
            guard !Task.isCancelled else { return }
            start = Date()
            try? await Task.sleep(for: .seconds(totalDuration))
            guard !Task.isCancelled else { return }
            finished = true
            onFinished()
        }
        .accessibilityLabel(Text(verbatim: text))
    }

    private func composed(elapsed: Double) -> Text {
        // `Text` supports `+` but not `+=`, so fold instead of a loop.
        chunks.reduce(Text(verbatim: "")) { line, chunk in
            let alpha = min(max((elapsed - chunk.at) / Self.fadeDuration, 0), 1)
            return line + Text(verbatim: chunk.text).foregroundColor(WrappedPalette.snow.opacity(alpha))
        }
    }
}
