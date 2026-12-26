import Testing
import SkydriftClient
@testable import SkydriftApp

@Suite struct VoiceFastPathStatusTests {
    @Test func speechReportsTheActualSelectedModelRatherThanTheOptionalOne() {
        #expect(SpeechModelReadiness(version: .unified, state: .ready, filesFound: true).model == "Parakeet Unified")
        #expect(SpeechModelReadiness(version: .v3, state: .ready, filesFound: true).model == "Parakeet v3")
        #expect(SpeechModelReadiness(version: .parakeetMLX, state: .ready, filesFound: true).model == "Parakeet v3 (8-bit)")
    }

    @Test func filesFoundDoesNotMeanLoaded() {
        #expect(SpeechModelReadiness(version: .parakeetMLX, state: .idle, filesFound: true).status == "Files found, not loaded")
        #expect(SpeechModelReadiness(version: .unified, state: .idle, filesFound: false).status == "Not installed")
        #expect(SpeechModelReadiness(version: .parakeetMLX, state: .downloading(0), filesFound: true).status == "Loading")
        #expect(SpeechModelReadiness(version: .unified, state: .downloading(0.5), filesFound: true).status == "Preparing")
        #expect(SpeechModelReadiness(version: .parakeetMLX, state: .failed("private path"), filesFound: true).status == "Couldn’t load")
        #expect(SpeechModelReadiness(version: .unified, state: .ready, filesFound: true).status == "Loaded")
    }

    @Test func shortcutNegotiationAloneIsNotRuntimeEligibility() {
        func wake(trigger: VoiceShortcutEligibility.Trigger = .wakePhrase, live: Bool = false,
                  handsFree: Bool = true, mic: Bool = true, screen: Bool = true,
                  connected: Bool = true, negotiated: Bool = true, drive: Bool = true,
                  loaded: Bool = true, listening: Bool = true) -> VoiceShortcutEligibility {
            VoiceShortcutEligibility(trigger: trigger, liveVideo: live, handsFree: handsFree, microphoneAllowed: mic,
                                     screenAllowed: screen, connected: connected, negotiated: negotiated,
                                     drive: drive, modelLoaded: loaded, listening: listening)
        }
        #expect(wake(live: true) == .liveVideo)
        #expect(wake(handsFree: false) == .needsHandsFree)
        #expect(wake(trigger: .holdToTalk) == .needsHoldToTalk)
        #expect(wake(trigger: .holdToTalk, handsFree: false) == .listeningEligible)
        #expect(wake(mic: false) == .microphoneOff)
        #expect(wake(screen: false) == .screenOff)
        #expect(wake(connected: false) == .disconnected)
        #expect(wake(negotiated: false) == .unsupported)
        #expect(wake(drive: false) == .needsDrive)
        #expect(wake(loaded: false) == .modelNotLoaded)
        #expect(wake(listening: false) == .readyWhenListening)
        #expect(wake() == .listeningEligible)
    }
}
