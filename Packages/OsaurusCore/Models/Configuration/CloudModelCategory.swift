//
//  CloudModelCategory.swift
//  osaurus
//
//  Catalog-backed tasks for the Cloud browser. A model can support more than
//  one task, so vision chat models belong to both text and image input groups.
//

import Foundation

enum CloudModelCategory: CaseIterable, Identifiable, Hashable {
    case all
    case textToText
    case imageToText
    case image
    case textToVideo
    case imageToVideo

    var id: Self { self }

    var label: String {
        switch self {
        case .all: return "All"
        case .textToText: return "Text-to-text"
        case .imageToText: return "Image-to-text"
        case .image: return "Image"
        case .textToVideo: return "Text-to-video"
        case .imageToVideo: return "Image-to-video"
        }
    }

    func includes(_ model: ModelPickerItem) -> Bool {
        switch self {
        case .all:
            return true
        case .textToText:
            return model.isLikelyChatCapable
        case .imageToText:
            return model.isLikelyChatCapable && model.isVLM
        case .image:
            // Cloud image metadata does not distinguish generation from
            // editing. Keep its broad category instead of guessing by name.
            return model.mediaModel?.kind == .image
        case .textToVideo:
            return model.mediaModel?.kind == .textToVideo
        case .imageToVideo:
            return model.mediaModel?.kind == .imageToVideo
        }
    }

    /// The row shows the most specific task; multimodal chat remains available
    /// through both input categories when filtering.
    static func displayCategory(for model: ModelPickerItem) -> Self? {
        if let kind = model.mediaModel?.kind {
            switch kind {
            case .image: return .image
            case .textToVideo: return .textToVideo
            case .imageToVideo: return .imageToVideo
            }
        }
        guard model.isLikelyChatCapable else { return nil }
        return model.isVLM ? .imageToText : .textToText
    }

    static func available(in models: [ModelPickerItem]) -> [Self] {
        allCases.filter { category in
            category == .all || models.contains(where: category.includes)
        }
    }
}

/// The Cloud browser's tabs: what a model produces. Each tab has its own
/// columns (token prices for chat, a price per run for media).
enum CloudModelKind: String, CaseIterable, Hashable, AnimatedTabItem {
    case chat
    case image
    case video

    var title: String {
        switch self {
        case .chat: return L("Chat")
        case .image: return L("Image")
        case .video: return L("Video")
        }
    }

    static func of(_ model: ModelPickerItem) -> Self {
        switch model.mediaModel?.kind {
        case .image: return .image
        case .textToVideo, .imageToVideo: return .video
        case nil: return .chat
        }
    }
}

/// The filter chips under a Cloud browser tab. Single-select, with "All".
enum CloudModelFilter: Hashable {
    case encrypted
    case imageInput
    case textToVideo
    case imageToVideo
    case favorites

    static func available(for kind: CloudModelKind) -> [Self] {
        switch kind {
        case .chat: return [.encrypted, .imageInput, .favorites]
        case .image: return [.favorites]
        case .video: return [.textToVideo, .imageToVideo, .favorites]
        }
    }

    var title: String {
        switch self {
        case .encrypted: return L("Encrypted")
        case .imageInput: return L("Image input")
        case .textToVideo: return L("Text-to-video")
        case .imageToVideo: return L("Image-to-video")
        case .favorites: return L("Favorites")
        }
    }

    var icon: String? {
        switch self {
        case .encrypted: return "lock.fill"
        case .favorites: return "star.fill"
        case .imageInput, .textToVideo, .imageToVideo: return nil
        }
    }

    func includes(_ model: ModelPickerItem, encryptedChatEnabled: Bool, isFavorite: (ModelPickerItem) -> Bool) -> Bool {
        switch self {
        case .encrypted: return model.goesEncrypted(enabled: encryptedChatEnabled)
        case .imageInput: return model.isVLM
        case .textToVideo: return model.mediaModel?.kind == .textToVideo
        case .imageToVideo: return model.mediaModel?.kind == .imageToVideo
        case .favorites: return isFavorite(model)
        }
    }
}
