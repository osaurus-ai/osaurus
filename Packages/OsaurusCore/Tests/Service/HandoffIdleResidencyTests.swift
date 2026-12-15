import Foundation
import Testing

@testable import OsaurusCore

@Suite("Handoff-owned model idle residency")
struct HandoffIdleResidencyTests {
    @Test("an owned helper survives between steps and during its explicit warm interval")
    func ownedHelperHasNoIdleDeadline() async {
        let manager = ModelResidencyManager()
        for configured in [ModelIdleResidencyPolicy.immediately, .automatic, .afterSeconds(30), .never] {
            let policy = ModelRuntime.resolvedIdleResidencyPolicy(
                configured: configured,
                source: .chatUI,
                referencedByChat: false,
                hasHandoffOwner: true
            )
            #expect(policy == .never)
            await manager.scheduleIdleUnload(
                modelName: "dedicated-helper",
                policy: policy,
                unload: { _ in Issue.record("Idle policy must not tear down a handoff-owned child") },
                leaseCount: { _ in 0 },
                isResident: { _ in true }
            )
            let entry = await manager.snapshots().first
            #expect(entry?.policy == .never)
            #expect(entry?.unloadAt == nil)
        }
        await manager.cancelAll()
    }

    @Test("revoked ownership restores chat close, normal idle and keep-loaded policies")
    func ordinaryResidencyStillFollowsSettings() {
        #expect(resolve(.afterSeconds(30), .chatUI, false) == .immediately)
        #expect(resolve(.afterSeconds(30), .chatUI, true) == .afterSeconds(30))
        #expect(resolve(.afterSeconds(30), nil, false) == .afterSeconds(30))
        #expect(resolve(.never, .chatUI, false) == .never)
        #expect(resolve(.immediately, .chatUI, true) == .immediately)
    }

    @Test("Automatic: closed chat unloads, open chat gets the Idle Limit, other sources have no deadline")
    func automaticResolution() {
        #expect(resolve(.automatic, .chatUI, false, idleLimit: 3_600) == .immediately)
        #expect(resolve(.automatic, .chatUI, true, idleLimit: 3_600) == .afterSeconds(3_600))
        #expect(resolve(.automatic, .chatUI, true, idleLimit: nil) == .automatic)
        for source in [RequestSource.httpAPI, .plugin, nil] {
            #expect(resolve(.automatic, source, false, idleLimit: 3_600) == .automatic)
        }
        // The Idle Limit only applies under Automatic.
        #expect(resolve(.afterSeconds(300), .chatUI, true, idleLimit: 3_600) == .afterSeconds(300))
        #expect(
            ModelRuntime.resolvedIdleResidencyPolicy(
                configured: .automatic, source: .chatUI, referencedByChat: true,
                hasHandoffOwner: true, automaticIdleLimitSeconds: 3_600) == .never)
        #expect(ModelRuntime.releasesForReasons(.automatic))
        #expect(ModelRuntime.releasesForReasons(.afterSeconds(30)))
        #expect(!ModelRuntime.releasesForReasons(.immediately))
        #expect(!ModelRuntime.releasesForReasons(.never))
    }

    private func resolve(
        _ configured: ModelIdleResidencyPolicy,
        _ source: RequestSource?,
        _ referenced: Bool,
        idleLimit: Int? = nil
    ) -> ModelIdleResidencyPolicy {
        ModelRuntime.resolvedIdleResidencyPolicy(
            configured: configured,
            source: source,
            referencedByChat: referenced,
            hasHandoffOwner: false,
            automaticIdleLimitSeconds: idleLimit
        )
    }
}
