import AppKit
import Foundation
import Testing

@testable import OsaurusCore

@Suite("Model sharing menu")
@MainActor
struct ModelSharingMenuTests {
    private let raptor = "language:mlx-community/Raptor-4bit"
    private let flux = "image:flux-schnell"
    private let whisper = "speech:v3"

    private func actions(_ configuration: ModelSharingConfiguration, id: String? = nil)
        -> [LocalModelCatalogItem.Action]
    {
        LocalModelCatalogSource.sharingActions(
            shareId: id ?? raptor,
            modelName: "Raptor",
            configuration: configuration,
            shareableIds: [raptor, flux, whisper],
            setShared: { _ in },
            stopSharingAll: {}
        )
    }

    // MARK: - Configuration

    @Test func turningSharingOffKeepsChosenModels() {
        var configuration = ModelSharingConfiguration(shareOnLocalNetwork: true, sharedItemIds: [raptor, flux])
        configuration.shareOnLocalNetwork = false
        #expect(configuration.sharedItemIds == [raptor, flux])
        configuration.shareOnLocalNetwork = true
        #expect(configuration.isShared(raptor) && configuration.isShared(flux))
    }

    @Test func settingAllChoosesAndClearsOnlyTheGivenIds() {
        var configuration = ModelSharingConfiguration(sharedItemIds: ["language:gone"])
        configuration.setShared([raptor, flux, whisper], true)
        #expect(configuration.sharedItemIds == ["language:gone", raptor, flux, whisper])
        configuration.setShared([raptor, flux, whisper], false)
        #expect(configuration.sharedItemIds == ["language:gone"])
    }

    @Test func otherSharedCountIgnoresTheModelAndUnavailableIds() {
        let configuration = ModelSharingConfiguration(sharedItemIds: [raptor, flux, "language:gone"])
        #expect(configuration.otherSharedCount(excluding: raptor, among: [raptor, flux, whisper]) == 1)
        #expect(configuration.otherSharedCount(excluding: whisper, among: [raptor, flux, whisper]) == 2)
    }

    // MARK: - Menu items

    @Test func firstShareAsksBeforeTurningSharingOn() throws {
        let menu = actions(ModelSharingConfiguration())
        let share = try #require(menu.first)
        #expect(menu.count == 1)
        #expect(share.title == "Share on This Network")
        #expect(share.role != .destructive)
        #expect(share.confirmationTitle == "Share Raptor on this network?")
        #expect(share.confirmButtonTitle == "Share")
        #expect(share.confirmation?.contains("turns on network sharing") == true)
        #expect(share.confirmation?.contains("shared again") == false)
    }

    @Test func firstShareMentionsModelsChosenBefore() throws {
        let menu = actions(ModelSharingConfiguration(shareOnLocalNetwork: false, sharedItemIds: [flux, whisper]))
        let message = try #require(menu.first?.confirmation)
        #expect(message.contains("2 other models you chose before will be shared again."))
    }

    @Test func laterSharesDoNotAsk() throws {
        let menu = actions(ModelSharingConfiguration(shareOnLocalNetwork: true, sharedItemIds: [flux]))
        let share = try #require(menu.first)
        #expect(menu.count == 1)
        #expect(share.title == "Share on This Network")
        #expect(share.confirmation == nil)
    }

    @Test func sharedModelsOfferStopAndStopAll() {
        var stoppedAll = false
        var shared: Bool?
        let menu = LocalModelCatalogSource.sharingActions(
            shareId: raptor,
            modelName: "Raptor",
            configuration: ModelSharingConfiguration(shareOnLocalNetwork: true, sharedItemIds: [raptor]),
            shareableIds: [raptor],
            setShared: { shared = $0 },
            stopSharingAll: { stoppedAll = true }
        )
        #expect(menu.map(\.title) == ["Stop Sharing", "Stop Sharing All Models"])
        #expect(menu.allSatisfy { $0.confirmation == nil })
        menu[0].handler()
        #expect(shared == false)
        menu[1].handler()
        #expect(stoppedAll)
    }

    @Test func sharingItemsGoBeforeDelete() {
        var menu: [LocalModelCatalogItem.Action] = [
            .init(title: "Reveal in Finder", icon: "folder") {},
            .init(title: "Delete Model", icon: "trash", role: .destructive) {},
        ]
        LocalModelCatalogSource.insertSharingActions(
            actions(ModelSharingConfiguration(shareOnLocalNetwork: true, sharedItemIds: [raptor])),
            into: &menu
        )
        #expect(menu.map(\.title) == ["Reveal in Finder", "Stop Sharing", "Stop Sharing All Models", "Delete Model"])
    }

    // MARK: - Icons

    @Test func sharingItemsHaveSymbols() {
        let configurations = [
            ModelSharingConfiguration(),
            ModelSharingConfiguration(shareOnLocalNetwork: true),
            ModelSharingConfiguration(shareOnLocalNetwork: true, sharedItemIds: [raptor]),
        ]
        for action in configurations.flatMap({ actions($0) }) {
            #expect(NSImage(systemSymbolName: action.icon, accessibilityDescription: nil) != nil, "\(action.title)")
        }
    }

    /// Every row action a catalog source builds (`title: "…", icon: "…"`)
    /// names an SF Symbol that exists, so no menu item draws without a glyph.
    @Test func catalogRowActionsHaveSymbols() throws {
        let catalog = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Views/Model/Catalog", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: catalog, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        let pattern = try NSRegularExpression(pattern: #"title: "([^"]+)",\s*icon: "([^"]*)""#)
        var found = 0
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let range = NSRange(source.startIndex..., in: source)
            for match in pattern.matches(in: source, range: range) {
                guard let title = Range(match.range(at: 1), in: source).map({ String(source[$0]) }),
                    let icon = Range(match.range(at: 2), in: source).map({ String(source[$0]) })
                else { continue }
                found += 1
                #expect(
                    NSImage(systemSymbolName: icon, accessibilityDescription: nil) != nil,
                    "\(file.lastPathComponent): \(title) has icon “\(icon)”"
                )
            }
        }
        #expect(found > 10)
    }
}
