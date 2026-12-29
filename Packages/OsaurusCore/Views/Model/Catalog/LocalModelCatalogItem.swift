//
//  LocalModelCatalogItem.swift
//  osaurus
//
//  One row of the Local Models table, whatever the model kind. Each kind's
//  `LocalModelCatalogSource` maps its own manager state onto this shape so
//  Language, Image, Speech, and Privacy Detection read, sort and
//  act the same way.
//

import Foundation
import SwiftUI

/// Which slice of a kind's catalog the table shows. Case order is chip order.
enum LocalModelCatalogScope: String, CaseIterable, Hashable, Sendable {
    case onThisMac
    case available
    /// Models a nearby Mac shares that aren't on this Mac. Its chip shows
    /// only while one does.
    case nearby
    case all

    var title: String {
        switch self {
        case .onThisMac: L("On This Mac")
        case .available: L("Available")
        case .nearby: L("Nearby")
        case .all: L("All")
        }
    }

    func includes(_ item: LocalModelCatalogItem) -> Bool {
        switch self {
        case .onThisMac: item.status.isOnThisMac
        case .available: !item.status.isOnThisMac
        case .nearby: !item.status.isOnThisMac && !item.nearbyHosts.isEmpty
        case .all: true
        }
    }

    /// Chips for a page, in order: Nearby only when some row is on a nearby Mac.
    static func chips(for items: [LocalModelCatalogItem]) -> [Self] {
        let showsNearby = items.contains { Self.nearby.includes($0) }
        return allCases.filter { $0 != .nearby || showsNearby }
    }
}

/// Columns a table header can sort by.
enum LocalModelSortKey: Hashable, Sendable {
    case name
    case fit
    case memory
    case size
    case released
    /// Downloads in flight, then on this Mac, then Top Picks, then the rest:
    /// the table's default order.
    case status
}

/// The shared column vocabulary, in display order. A kind lists only the
/// columns it has real values for.
enum LocalModelColumn: String, CaseIterable, Sendable {
    case model
    case fit
    case memory
    case size
    case released
    case status

    var tableColumn: SettingsDataTableColumn<LocalModelSortKey> {
        switch self {
        case .model:
            SettingsDataTableColumn(id: rawValue, title: "Model", width: .flexible(min: 180), sortKey: .name)
        case .fit:
            SettingsDataTableColumn(
                id: rawValue, title: "Fits This Mac", width: .fixed(128), sortKey: .fit, hidePriority: 1)
        case .memory:
            SettingsDataTableColumn(
                id: rawValue, title: "hardware.memory.label", width: .fixed(72), alignment: .trailing,
                sortKey: .memory, initialAscending: true, hidePriority: 3)
        case .size:
            SettingsDataTableColumn(
                id: rawValue, title: "Size", width: .fixed(72), alignment: .trailing,
                sortKey: .size, initialAscending: true, hidePriority: 2)
        case .released:
            SettingsDataTableColumn(
                id: rawValue, title: "Released", width: .fixed(76), alignment: .trailing,
                sortKey: .released, initialAscending: false, hidePriority: 4)
        case .status:
            SettingsDataTableColumn(
                id: rawValue, title: "Status", width: .fixed(156), alignment: .trailing, sortKey: .status)
        }
    }

    /// What the table shows sorted when no header is picked.
    static let defaultSort = SettingsDataTableSort<LocalModelSortKey>(key: .status, ascending: true)
}

struct LocalModelCatalogItem: Identifiable {
    enum Status: Equatable {
        case available
        /// `progress: nil` is an indeterminate phase (preparing, verifying).
        case inProgress(progress: Double?, detail: String?, isPaused: Bool)
        case installed
        case failed(String)

        /// Installed or on its way: what "On This Mac" lists.
        var isOnThisMac: Bool {
            switch self {
            case .installed, .inProgress: true
            case .available, .failed: false
            }
        }

        var isActive: Bool {
            if case .inProgress = self { return true }
            return false
        }

        var isFailed: Bool {
            if case .failed = self { return true }
            return false
        }
    }

    struct Badge {
        /// Already localized.
        let text: String
        var tone: StatusChip.Tone = .neutral
        var icon: String?
        /// Already localized.
        var help: String?
    }

    struct Action: Identifiable {
        enum Role { case normal, primary, destructive }

        /// Catalog key.
        let title: String
        let icon: String
        var role: Role = .normal
        /// Already-localized message; when set the page asks before running
        /// `handler`.
        var confirmation: String?
        /// Already localized; the alert title. Defaults to "<title>?".
        var confirmationTitle: String?
        /// Already localized; the confirm button. Defaults to the title.
        var confirmButtonTitle: String?
        let handler: () -> Void

        var id: String { title }
    }

    /// One label/value pair for the detail panel.
    struct Fact: Identifiable, Hashable {
        /// Catalog key.
        let label: String
        /// Rendered verbatim.
        let value: String

        var id: String { label }
    }

    /// One build in the detail panel's version list, for kinds whose
    /// versions are not `MLXModel`s.
    struct Version: Identifiable {
        let id: String
        /// Already localized: Best quality, Balanced, Smallest download.
        var framing: String?
        /// Verbatim: "8-bit", "FP8"; nil for an unquantized build.
        var label: String?
        /// Verbatim repo or folder name for the technical line.
        var technicalName: String
        var sizeText: String?
        var isRecommended = false
        var status: Status
        /// The build the row itself stands for.
        var isCurrent = false
        /// Download or Retry while the build is not on this Mac.
        var action: Action?
    }

    let id: String
    /// Verbatim.
    let name: String
    /// Verbatim one-liner under the name: use case, versions, capabilities.
    var subtitle: String
    /// Verbatim longer description for the detail panel.
    var description: String = ""
    var icon: String
    /// Short state chips beside the name (Default, Update available, Not MLX).
    var badges: [Badge] = []
    var isTopPick = false
    var isDefault = false
    var fit: ModelCompatibility?
    var memoryText: String?
    var memoryGB: Double?
    var sizeText: String?
    var sizeBytes: Int64?
    var releasedText: String?
    var releasedAt: Date?
    var status: Status
    /// Download / Install / Retry while not installed; Set as Default or
    /// Generate once installed. Nil leaves the installed state showing.
    var primaryAction: Action?
    var menuActions: [Action] = []
    var onPause: (() -> Void)?
    var onResume: (() -> Void)?
    var onCancel: (() -> Void)?
    var huggingFaceRepo: String?
    var facts: [Fact] = []
    /// Lowercased haystack for the shared search filter.
    var searchHaystack: String = ""
    /// The MLX build behind a Language row, which opens the
    /// full model detail view.
    var model: MLXModel?
    /// Every precision build of the row's family (Language catalog rows).
    var variants: [MLXModel] = []
    /// Every build of the row's model, best first (Image rows).
    var versions: [Version] = []
    /// Greyed: the bundle is on disk but the local engine can't load it.
    var isUnsupported = false
    /// Names of nearby Macs that share this model.
    var nearbyHosts: [String] = []
    /// While in progress: where the files come from and what the download
    /// is doing.
    var activity: DownloadActivity?
}

extension LocalModelCatalogItem {
    /// Everything a table row shows, without the closures: two rows that
    /// draw the same compare equal even when rebuilt with fresh handlers,
    /// which act on the same model.
    struct Drawn: Equatable, Sendable {
        struct BadgeLook: Equatable, Sendable {
            let text: String
            let tone: StatusChip.Tone
            let icon: String?
            let help: String?
        }

        struct ActionLook: Equatable, Sendable {
            let title: String
            let icon: String
            let role: Action.Role
            let confirmation: String?
            let confirmationTitle: String?
            let confirmButtonTitle: String?
        }

        let id: String
        let name: String
        let subtitle: String
        let icon: String
        let badges: [BadgeLook]
        let isTopPick: Bool
        let isDefault: Bool
        let fit: ModelCompatibility?
        let memoryText: String?
        let sizeText: String?
        let releasedText: String?
        let status: Status
        let primaryAction: ActionLook?
        let menuActions: [ActionLook]
        let canPause: Bool
        let canResume: Bool
        let canCancel: Bool
        let isUnsupported: Bool
        let activity: DownloadActivity?
    }

    var drawn: Drawn {
        func look(_ action: Action) -> Drawn.ActionLook {
            .init(
                title: action.title, icon: action.icon, role: action.role, confirmation: action.confirmation,
                confirmationTitle: action.confirmationTitle, confirmButtonTitle: action.confirmButtonTitle)
        }
        return Drawn(
            id: id, name: name, subtitle: subtitle, icon: icon,
            badges: badges.map { .init(text: $0.text, tone: $0.tone, icon: $0.icon, help: $0.help) },
            isTopPick: isTopPick, isDefault: isDefault, fit: fit,
            memoryText: memoryText, sizeText: sizeText, releasedText: releasedText, status: status,
            primaryAction: primaryAction.map(look), menuActions: menuActions.map(look),
            canPause: onPause != nil, canResume: onResume != nil, canCancel: onCancel != nil,
            isUnsupported: isUnsupported, activity: status.isActive ? activity : nil)
    }
}

// MARK: - Ordering

enum LocalModelCatalogOrdering {
    /// Scope, then search, then order. `items` arrive in the source's
    /// preferred order (newest first for catalogs), which the default order
    /// keeps within each group.
    static func arrange(
        _ items: [LocalModelCatalogItem],
        scope: LocalModelCatalogScope,
        query: String,
        sort: SettingsDataTableSort<LocalModelSortKey>?
    ) -> [LocalModelCatalogItem] {
        let scoped = items.filter { scope.includes($0) }
        return sorted(search(scoped, query: query), by: sort)
    }

    static func search(_ items: [LocalModelCatalogItem], query: String) -> [LocalModelCatalogItem] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return items }
        return items.filter { item in
            let haystack = item.searchHaystack.isEmpty ? item.name.lowercased() : item.searchHaystack
            return terms.allSatisfy { haystack.contains($0) }
        }
    }

    /// Default order (`nil`, or Status ascending): downloads in flight, then
    /// models on this Mac, then Top Picks, then the source's order; Status
    /// descending flips the groups and keeps the source's order inside
    /// each. Another header sort replaces it; rows with no value for that
    /// column sort last either way, then by name.
    static func sorted(
        _ items: [LocalModelCatalogItem],
        by sort: SettingsDataTableSort<LocalModelSortKey>?
    ) -> [LocalModelCatalogItem] {
        let indexed = Array(items.enumerated())
        let sort = sort ?? LocalModelColumn.defaultSort
        if sort.key == .status {
            return indexed.sorted { lhs, rhs in
                let l = defaultRank(lhs.element)
                let r = defaultRank(rhs.element)
                guard l != r else { return lhs.offset < rhs.offset }
                return sort.ascending ? l < r : l > r
            }.map(\.element)
        }
        return indexed.sorted { lhs, rhs in
            switch compare(lhs.element, rhs.element, key: sort.key) {
            case .some(let ascending):
                return sort.ascending ? ascending : !ascending
            case .none:
                let lMissing = value(lhs.element, sort.key) == nil
                let rMissing = value(rhs.element, sort.key) == nil
                if lMissing != rMissing { return rMissing }
                let byName = lhs.element.name.localizedCaseInsensitiveCompare(rhs.element.name)
                return byName == .orderedSame ? lhs.offset < rhs.offset : byName == .orderedAscending
            }
        }.map(\.element)
    }

    private static func defaultRank(_ item: LocalModelCatalogItem) -> Int {
        switch item.status {
        case .inProgress: 0
        case .installed: 1
        case .available, .failed: item.isTopPick ? 2 : 3
        }
    }

    static func fitRank(_ fit: ModelCompatibility) -> Double {
        switch fit {
        case .compatible: 0
        case .tight: 1
        case .tooLarge: 2
        case .unknown: 3
        }
    }

    private static func value(_ item: LocalModelCatalogItem, _ key: LocalModelSortKey) -> Double? {
        switch key {
        case .name: 0
        case .fit: item.fit.map(fitRank)
        case .memory: item.memoryGB
        case .size: item.sizeBytes.map(Double.init)
        case .released: item.releasedAt?.timeIntervalSinceReferenceDate
        case .status: Double(defaultRank(item))
        }
    }

    /// `true` when `lhs` sorts before `rhs` ascending; nil on a tie or a
    /// missing value, which the caller orders.
    private static func compare(
        _ lhs: LocalModelCatalogItem,
        _ rhs: LocalModelCatalogItem,
        key: LocalModelSortKey
    ) -> Bool? {
        if key == .name {
            let result = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return result == .orderedSame ? nil : result == .orderedAscending
        }
        guard let l = value(lhs, key), let r = value(rhs, key), l != r else { return nil }
        return l < r
    }
}

// MARK: - Formatting

/// Plain words for where a build sits in its family, so a version list
/// reads as quality versus download size instead of bit widths.
enum ModelVersionFraming {
    /// `index` into a best-first list of `count` versions.
    static func label(index: Int, count: Int) -> String? {
        guard count > 1 else { return nil }
        if index == 0 { return L("Best quality") }
        if index == count - 1 { return L("Smallest download") }
        return L("Balanced")
    }
}

enum LocalModelCatalogFormat {
    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func haystack(_ parts: [String?]) -> String {
        parts.compactMap { $0 }.joined(separator: " ").lowercased()
    }

    static func huggingFaceURL(_ repoId: String) -> URL? {
        URL(string: "https://huggingface.co/\(repoId)")
    }
}
