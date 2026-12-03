import Foundation
import Testing

@testable import OsaurusCore

@Suite("Voice-call model residency")
struct VoiceCallResidencyTests {
    @Test("Automatic keeps a call's model loaded between turns")
    func automaticKeepsCallModelLoaded() {
        #expect(ModelRuntime.voiceCallIdleResidency(.automatic, configured: .automatic) == .automatic)
        // A chat with no open window would unload at once; the call still needs it.
        #expect(ModelRuntime.voiceCallIdleResidency(.immediately, configured: .automatic) == .automatic)
    }

    @Test("Automatic keeps the Idle Limit, never shorter than a call turn")
    func automaticKeepsIdleLimit() {
        #expect(ModelRuntime.voiceCallIdleResidency(.afterSeconds(3_600), configured: .automatic) == .afterSeconds(3_600))
        #expect(ModelRuntime.voiceCallIdleResidency(.afterSeconds(60), configured: .automatic) == .afterSeconds(210))
    }

    @Test("a short timed wait stretches to 3.5 minutes")
    func callTurnStretchesTheShortWait() {
        #expect(ModelRuntime.voiceCallIdleResidency(.afterSeconds(30), configured: .afterSeconds(30)) == .afterSeconds(210))
    }

    @Test("a longer configured wait is kept")
    func longerWaitIsKept() {
        let policy = ModelRuntime.voiceCallIdleResidency(.afterSeconds(600), configured: .afterSeconds(600))
        #expect(policy == .afterSeconds(600))
    }

    @Test("a chat-owned immediate unload under a timed policy still waits for the next call turn")
    func chatOwnedImmediateIsStretched() {
        #expect(ModelRuntime.voiceCallIdleResidency(.immediately, configured: .afterSeconds(30)) == .afterSeconds(210))
    }

    @Test("the user's own unload-at-once or keep-loaded choice wins")
    func explicitChoicesWin() {
        #expect(ModelRuntime.voiceCallIdleResidency(.immediately, configured: .immediately) == .immediately)
        #expect(ModelRuntime.voiceCallIdleResidency(.never, configured: .never) == .never)
        #expect(ModelRuntime.voiceCallIdleResidency(.never, configured: .automatic) == .never)
    }
}
