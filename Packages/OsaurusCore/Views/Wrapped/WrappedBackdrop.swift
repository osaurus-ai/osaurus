//
//  WrappedBackdrop.swift
//  osaurus
//
//  Each Wrapped step has its own Osaurus background image. The images are
//  window-sized JPEGs in `Resources/Wrapped`, cut from the Osaurus
//  backgrounds set, and are decoded once, off the main thread.
//

import AppKit
import ImageIO
import SwiftUI

extension WrappedSlide {
    /// This step's background, a `Resources/Wrapped/wrapped-<name>.jpg`.
    var backgroundImage: String {
        switch self {
        case .intro: return "wrapped-intro"
        case .messages: return "wrapped-messages"
        case .model: return "wrapped-model"
        case .leaderboard: return "wrapped-leaderboard"
        case .rhythm: return "wrapped-rhythm"
        case .streak: return "wrapped-streak"
        case .tools: return "wrapped-tools"
        case .agents: return "wrapped-agents"
        case .summary: return "wrapped-summary"
        }
    }
}

enum WrappedMessageBackdrop {
    /// Loading and too-little-history screens.
    static let backgroundImage = "wrapped-loading"
}

@MainActor
final class WrappedBackdropStore: ObservableObject {
    static let shared = WrappedBackdropStore()

    @Published private(set) var images: [String: NSImage] = [:]
    private var loading: Set<String> = []

    private init() {}

    /// Decodes every step's image once, off the main thread.
    func preloadImages() {
        let names = [WrappedMessageBackdrop.backgroundImage] + WrappedSlide.allSlides.map(\.backgroundImage)
        for name in names where images[name] == nil && !loading.contains(name) {
            guard let url = Bundle.module.url(forResource: name, withExtension: "jpg") else { continue }
            loading.insert(name)
            Task { [weak self] in
                let decoded = await Task.detached(priority: .userInitiated) { Self.decode(url) }.value
                guard let self else { return }
                self.loading.remove(name)
                if let decoded { self.images[name] = decoded }
            }
        }
    }

    nonisolated private static func decode(_ url: URL) -> NSImage? {
        guard
            let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let cgImage = CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}
