import Foundation
import Testing

@testable import OsaurusCore

struct MemoryPressureUnloadGraceTests {
    @Test("recently used models are kept under memory pressure")
    func recentUseIsDeferred() {
        #expect(ModelRuntime.shouldDeferMemoryPressureUnload(secondsSinceLastActivity: 0))
        #expect(ModelRuntime.shouldDeferMemoryPressureUnload(secondsSinceLastActivity: 30, grace: 120))
    }

    @Test("idle or never-leased models are still unloaded under memory pressure")
    func idleModelsAreUnloaded() {
        #expect(!ModelRuntime.shouldDeferMemoryPressureUnload(secondsSinceLastActivity: nil))
        #expect(!ModelRuntime.shouldDeferMemoryPressureUnload(secondsSinceLastActivity: 120, grace: 120))
        #expect(!ModelRuntime.shouldDeferMemoryPressureUnload(secondsSinceLastActivity: 600, grace: 120))
    }

    @Test("lease acquire and release stamp model activity")
    func leaseStampsActivity() async {
        let name = "grace-test-\(UUID().uuidString)"
        #expect(await ModelLease.shared.secondsSinceLastActivity(for: name) == nil)
        await ModelLease.shared.acquire(name)
        await ModelLease.shared.release(name)
        let later = Date().addingTimeInterval(10)
        let idle = await ModelLease.shared.secondsSinceLastActivity(for: name, now: later)
        #expect(idle != nil)
        #expect((idle ?? 0) >= 9 && (idle ?? 0) <= 11)
    }
}
