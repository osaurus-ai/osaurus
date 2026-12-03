import Foundation
import Testing

@testable import OsaurusCore

@Suite("Model unload cause and reload label")
struct ModelUnloadCauseTests {
    @Test("each residency reason maps to the user's cause")
    func reasonMapping() {
        #expect(ModelUnloadCause(.idlePolicy, releasedByChatClose: false) == .idle)
        #expect(ModelUnloadCause(.idlePolicy, releasedByChatClose: true) == .windowClosed)
        #expect(ModelUnloadCause(.memoryPressure, releasedByChatClose: true) == .memoryPressure)
        #expect(ModelUnloadCause(.modelSwitch, releasedByChatClose: false) == .anotherModel)
        #expect(ModelUnloadCause(.handoff, releasedByChatClose: false) == .anotherModel)
        #expect(ModelUnloadCause(.explicit, releasedByChatClose: false) == .manual)
        #expect(ModelUnloadCause(.settingsClear, releasedByChatClose: false) == .settings)
        #expect(ModelUnloadCause(.shutdown, releasedByChatClose: false) == .quit)
    }

    @Test("only idle, memory pressure and another model explain the reload")
    func reloadLabels() {
        #expect(ModelUnloadCause.idle.reloadLabel == "Reloading model. It was unloaded after being idle.")
        #expect(
            ModelUnloadCause.memoryPressure.reloadLabel
                == "Reloading model. It was unloaded because your Mac was low on memory.")
        #expect(ModelUnloadCause.anotherModel.reloadLabel == "Reloading model. Another model needed the room.")
        for cause in [ModelUnloadCause.windowClosed, .manual, .settings, .quit] {
            #expect(cause.reloadLabel == nil, Comment(rawValue: cause.rawValue))
        }
    }

    @Test @MainActor func progressCarriesTheCauseWhileTheSessionLoads() {
        let progress = InferenceProgressManager._testMake()
        let t0 = Date(timeIntervalSince1970: 1_000)
        progress._testBeginModelLoad(at: t0, sessionID: "s", reloadCause: .idle)
        #expect(progress.loadingSessionIDs["s"] == 1)
        #expect(progress.reloadCauses["s"] == .idle)
        // A second waiter on the same session keeps the cause until the last ends.
        progress._testBeginModelLoad(at: t0, sessionID: "s")
        progress._testEndModelLoad(at: t0.addingTimeInterval(1), sessionID: "s")
        #expect(progress.reloadCauses["s"] == .idle)
        progress._testEndModelLoad(at: t0.addingTimeInterval(2), sessionID: "s")
        #expect(progress.loadingSessionIDs["s"] == nil)
        #expect(progress.reloadCauses["s"] == nil)
        // A first load has no cause.
        progress._testBeginModelLoad(at: t0, sessionID: "fresh")
        #expect(progress.reloadCauses["fresh"] == nil)
        progress._testEndModelLoad(at: t0.addingTimeInterval(1), sessionID: "fresh")
    }

    @Test("the runtime records the cause at both removal points and clears it on load")
    func runtimeWiring() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ rel: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
        }
        let runtime = try source("Services/ModelRuntime.swift")
        #expect(runtime.contains("let cause = cause ?? ModelUnloadCause(reason, releasedByChatClose: releasedByChatClose)"))
        #expect(runtime.contains("unloadCauses[name] = cause"))
        #expect(runtime.contains("cause=\\(cause.rawValue, privacy: .public)"), "every unload logs its cause")
        #expect(runtime.contains("modelCache[name] = holder\n        unloadCauses.removeValue(forKey: name)"))
        #expect(runtime.contains("reloadCause: modelCache[modelName] == nil ? unloadCauses[modelName] : nil"))
        #expect(runtime.contains("chatCloseReleases.insert(name)"))
        #expect(runtime.contains("func clearAll(quit: Bool = false, cause: ModelUnloadCause = .settings)"))
        #expect(runtime.contains("for name in clearedNames {\n            unloadCauses[name] = cause"))
        let service = try source("Services/Inference/MLXService.swift")
        #expect(service.contains("ModelRuntime.shared.clearAll(cause: .manual)"))
        let windows = try source("Managers/Chat/ChatWindowManager.swift")
        #expect(windows.contains("unloadModelsNotIn(active, cause: .windowClosed)"))
        let blocks = try source("Views/Chat/NativeBlockViews.swift")
        #expect(blocks.contains("reloadCause?.reloadLabel ?? L(\"Loading model…\")"))
        let menu = try source("Views/MenuBar/MenuBarPanelView.swift")
        #expect(menu.contains("MLXService.shared.cachedRuntimeSummaries()"))
        #expect(menu.contains("MLXService.shared.unloadRuntimeModel(named: item.name)"))
        #expect(menu.contains("MenuBarLoadedModels()"))
    }
}
