import Foundation
import Testing
@testable import SkydriftClient
@testable import SkydriftCore

@Suite struct WakeShortcutSpeechTests {
    @Test func busyRoomRequiresAnOpeningWakePhrase() {
        #expect(ParakeetVoiceEngine.requestWords("Hey Open Sky Diver, go back.", needsWake: true) == "go back.")
        #expect(ParakeetVoiceEngine.requestWords("Open Snapchat.", needsWake: false) == "Open Snapchat.")
        #expect(ParakeetVoiceEngine.requestWords("Can you open Gmail?", needsWake: true) == nil)
        #expect(ParakeetVoiceEngine.requestWords("Try saying Hey OpenSkyDiver, go back.", needsWake: true) == nil)
    }

    @Test func matchesOnlyExplicitCompleteSafeCommands() {
        #expect(WakeShortcutSpeech.candidate("Hey OpenSkyDiver, open Notes.") == "open notes")
        #expect(WakeShortcutSpeech.candidate("Hey OpenSkyDrive, open Notes.") == "open notes")
        #expect(WakeShortcutSpeech.candidate("Okay Open Sky Drive: scroll down") == "scroll down")
        #expect(WakeShortcutSpeech.candidate("Hi Skydrift, open Calendar") == "open calendar")
        #expect(WakeShortcutSpeech.candidate("open Notes", deliberate: true) == "open notes")
        let chrome = AppCatalog.Entry(name: "Google Chrome", url: URL(fileURLWithPath: "/Applications/Google Chrome.app"))
        let zoom = AppCatalog.Entry(name: "zoom.us", url: URL(fileURLWithPath: "/Applications/zoom.us.app"))
        let apps = [chrome, zoom]
        let installed: (String) -> String? = { AppCatalog.voiceAppTarget($0, in: apps) }
        #expect(WakeShortcutSpeech.candidate("Go to my Google Chrome.", deliberate: true,
                                             resolveApp: installed) == "go to my google chrome")
        #expect(WakeShortcutSpeech.candidate("Switch to Chrome.", deliberate: true,
                                             resolveApp: installed) == "switch to chrome")
        #expect(WakeShortcutSpeech.candidate("Open Zoom.", deliberate: true, resolveApp: installed) == "open zoom")
        #expect(WakeShortcutSpeech.candidate("Open my Google", deliberate: true, resolveApp: installed) == nil)
        let otherChrome = AppCatalog.Entry(name: chrome.name, url: URL(fileURLWithPath: "/Other/Google Chrome.app"))
        #expect(AppCatalog.voiceAppTarget("Chrome", in: apps + [otherChrome]) == nil)
        #expect(WakeShortcutSpeech.candidate("open Notes and then", deliberate: true) == nil)
        #expect(WakeShortcutSpeech.extends("open notes", with: "Open Notes and then show my list", deliberate: true))
        #expect(!WakeShortcutSpeech.extends("open notes", with: "Open Notes instead of Calendar", deliberate: true))
        #expect(!WakeShortcutSpeech.extends("open notes", with: "Open Notesthen Finder", deliberate: true))
        for ordinary in [
            "scroll down", "tell OpenSkyDrive to scroll down", "hey OpenSkyDriver scroll down",
            "hey OpenSkyDrive send this", "hey OpenSkyDrive open Notes and type hi",
            "hey OpenSkyDrive don't open Notes", "hey OpenSkyDrive open the only tab",
            "hey OpenSkyDrive open", "hey OpenSkyDrive scroll",
        ] {
            #expect(WakeShortcutSpeech.candidate(ordinary) == nil)
        }
    }

    @MainActor @Test(arguments: ParakeetVoiceEngine.Mode.allCases)
    func dispatchesOnlyAfterStableTextAndBeforeTheFinal(_ mode: ParakeetVoiceEngine.Mode) async {
        struct WakeTranscriber: SpeechTranscribing {
            let phrase: String
            func transcribe(_ samples: [Float]) async -> String { phrase }
        }
        let fakes = VoiceEngineTests()
        let phrase = mode == .holdToTalk ? "Open Notes" : "Hey OpenSkyDrive, open Notes"
        let engine = fakes.engine(loader: { _, _, _ in
            VoiceModels(detector: VoiceEngineTests.FakeDetector(), transcriber: WakeTranscriber(phrase: phrase))
        })
        engine.mode = mode
        engine.boundApp = { BoundApp(pid: 88, name: "Finder") }
        engine.focusedElement = { _ in .none }
        engine.wakeShortcutsAvailable = { true }
        engine.heldShortcutsAvailable = { true }
        var observationStarted = false
        engine.prefetchAX = { _ in observationStarted = true; return nil }
        var partials = 0
        var previews: [Int] = []
        var finalID: Int?
        engine.onPartial = { _ in partials += 1 }
        if mode == .handsFree {
            engine.onWakeShortcutPreview = { _, _, _, id in previews.append(id); return true }
        } else {
            engine.onHeldShortcutPreview = { _, _, _, id in previews.append(id); return true }
        }
        engine.onTranscript = { _, context, _ in finalID = context.utteranceID }
        engine.keyDown()
        await fakes.wait("speech engine") { engine.state == (mode == .handsFree ? .listening : .hearing) }
        fakes.say(Array(repeating: fakes.loud, count: mode == .handsFree ? 3 : 1))
        await fakes.wait("first partial") { partials == 1 }
        #expect(observationStarted && previews.isEmpty && finalID == nil)
        fakes.say([fakes.loud])
        await fakes.wait("stable wake") { previews.count == 1 }
        #expect(finalID == nil && engine.state == .hearing)
        if mode == .handsFree { fakes.say([fakes.quiet, fakes.quiet]) } else { engine.keyUp() }
        await fakes.wait("final") { finalID != nil }
        #expect(previews.first == finalID && previews.count == 1)
        engine.turnOff()
    }
}
