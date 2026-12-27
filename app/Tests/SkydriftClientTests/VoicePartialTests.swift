import Dispatch
import Foundation
import Testing
@testable import SkydriftClient
@testable import SkydriftCore

/// The words shown while the user still speaks, with the fakes of `VoiceEngineTests`.
@MainActor @Suite struct VoicePartialTests {
    let fakes = VoiceEngineTests()
    private final class Log { var partials: [String] = [], finals: [String] = [], order: [String] = [], starts = 0 }
    private let log = Log()

    /// Simulate an AX reply that hasn't arrived without occupying a Swift
    /// cooperative executor thread. Other native suites run beside this one.
    private actor FocusGate {
        private(set) var entered = false
        private var released = false
        private var continuation: CheckedContinuation<Void, Never>?

        func read() async -> FocusedElement {
            entered = true
            if !released { await withCheckedContinuation { continuation = $0 } }
            return FocusedElement(isTextField: false, role: "AXWindow", title: "Notes")
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private var loud: [Float] { fakes.loud }
    private var quiet: [Float] { fakes.quiet }
    private var transcriber: VoiceEngineTests.FakeTranscriber { fakes.transcriber }

    private func text(loud: Int, all: Int) -> String { "loud=\(loud * VoiceAudio.chunk) all=\(all * VoiceAudio.chunk)" }

    /// On and listening, or hearing in hold mode.
    private func engine(_ mode: ParakeetVoiceEngine.Mode = .handsFree, partials: Bool = true) async -> ParakeetVoiceEngine {
        let e = fakes.engine(), log = log
        e.mode = mode
        e.onSpeechStarted = { _ in log.starts += 1 }
        e.onTranscript = { text, _, _ in log.finals.append(text); log.order.append("final") }
        if partials { e.onPartial = { log.partials.append($0); log.order.append("partial") } }
        e.keyDown()
        await fakes.wait("microphone") { e.state == (mode == .handsFree ? .listening : .hearing) }
        return e
    }

    /// Like `wait`, for what only the transcriber knows.
    private func waitForCalls(_ count: Int) async {
        for _ in 0..<400 where await transcriber.calls.count < count { try? await Task.sleep(nanoseconds: 5_000_000) }
        #expect(await transcriber.calls.count == count)
    }

    /// Time for anything that should not happen.
    private func settle() async { try? await Task.sleep(nanoseconds: 40_000_000) }

    @Test(arguments: ParakeetVoiceEngine.Mode.allCases)
    func wordsArriveWhileTheUserStillSpeaks(_ mode: ParakeetVoiceEngine.Mode) async {
        let e = await engine(mode)
        for chunks in [3, 6] {  // every 768 ms, from the start of the utterance each time
            fakes.say([loud, loud])
            await settle()
            #expect(log.partials.count == chunks / 3 - 1)
            fakes.say([loud])
            await fakes.wait("partial \(chunks / 3)") { log.partials.count == chunks / 3 }
            #expect(log.partials.last == text(loud: chunks, all: chunks))
        }
        #expect(log.finals.isEmpty && e.state == .hearing)
        if mode == .handsFree { fakes.say([quiet, quiet]) } else { e.keyUp() }
        await fakes.wait("final") { log.finals.count == 1 }
        #expect(log.finals == [text(loud: 6, all: mode == .handsFree ? 8 : 6)])
        #expect(log.order == ["partial", "partial", "final"])
    }

    @Test(arguments: [false, true])
    func aPriorFinalWaitingForFocusCannotBlockCurrentStop(_ usePartial: Bool) async {
        let e = fakes.engine(), oldFocus = FocusGate()
        var pid: Int32 = 7
        var firstRecognized = false, controlReads = 0, stopped = false, delivered = 0
        e.boundApp = { BoundApp(pid: pid, name: "Notes") }
        e.focusedElement = { pid in
            if pid == 7 { return await oldFocus.read() }
            return FocusedElement(isTextField: false, role: "AXWindow", title: "Current")
        }
        e.interruptibleWorkActive = { usePartial && firstRecognized }
        let isStop = "loud=\(2 * VoiceAudio.chunk) "
        e.onControlPartial = { [weak e] text in
            controlReads += 1
            guard usePartial, text.hasPrefix(isStop) else { return false }
            stopped = true
            e?.cancel()
            return true
        }
        e.onFinalControl = { [weak e] text in
            if !firstRecognized {
                firstRecognized = true
                return false
            }
            guard !usePartial, text.hasPrefix(isStop) else { return false }
            stopped = true
            e?.cancel()
            return true
        }
        e.onTranscript = { _, _, _ in delivered += 1 }
        e.turnOn()
        await fakes.wait("started listening") { e.state == .listening }
        fakes.say([loud, quiet, quiet])
        await fakes.wait("older final recognized") { firstRecognized }
        #expect(e.state == .transcribing && delivered == 0)

        pid = 8
        // No trailing silence or finished transcript in the partial case.
        if usePartial {
            fakes.say([loud])
            await fakes.wait("new control-only partial ran") { controlReads == 1 }
            fakes.say([loud])
        } else {
            fakes.say([loud, loud, quiet, quiet])
        }
        await fakes.wait("new Stop consumed while older focus is still pending") { stopped }
        #expect(!e.isOn && e.state == .off && delivered == 0)

        // The next request must not inherit the stopped request's AX wait.
        e.turnOn()
        await fakes.wait("listening for a fresh request") { e.state == .listening }
        fakes.say([loud, quiet, quiet])
        await fakes.wait("fresh request delivered before old focus") { delivered == 1 }
        await oldFocus.release()
        await settle()
        #expect(delivered == 1)
        #expect(await transcriber.mostAtOnce == 1)
        e.turnOff()
    }

    @Test func mlxStartsPlanningOnTheFirstPartialBeforeKeyRelease() async {
        let e = fakes.engine()
        e.version = .parakeetMLX
        e.mode = .holdToTalk
        e.onPartial = { _ in }
        var previews: [String] = []
        var finals: [String] = []
        e.onSpeechPreview = { text, _, _, gateOnly, _ in
            if !gateOnly { previews.append(text) }
        }
        e.onTranscript = { text, _, _ in finals.append(text) }
        e.keyDown()
        await fakes.wait("holding to talk") { e.state == .hearing }
        fakes.say([loud + loud])
        await fakes.wait("first preview") { previews.count == 1 }
        #expect(finals.isEmpty && e.state == .hearing)
        e.keyUp()
        await fakes.wait("final") { finals.count == 1 }
        #expect(previews == finals)
        #expect(await transcriber.calls == [2 * VoiceAudio.chunk])
    }

    @Test func mlxIncludesEvenOneMoreSampleAfterPreview() async {
        let e = fakes.engine()
        e.version = .parakeetMLX
        e.mode = .holdToTalk
        e.onPartial = { log.partials.append($0) }
        e.onTranscript = { text, _, _ in log.finals.append(text) }
        e.keyDown()
        await fakes.wait("holding") { e.state == .hearing }
        fakes.say([loud + loud])
        await fakes.wait("preview") { !log.partials.isEmpty }
        fakes.say([[0.9]])
        e.keyUp()
        await fakes.wait("final") { !log.finals.isEmpty }
        let count = 2 * VoiceAudio.chunk + 1
        #expect(log.finals == ["loud=\(count) all=\(count)"])
    }

    @Test func mlxSendsTheStableClauseWhileTheRemainderChanges() async {
        struct ClauseTranscriber: SpeechTranscribing {
            func transcribe(_ samples: [Float]) async -> String {
                samples.count <= 2 * VoiceAudio.chunk ? "Open Notes and then" : "Open Notes and then find my note"
            }
        }
        let e = fakes.engine(loader: { _, _, _ in
            VoiceModels(detector: VoiceEngineTests.FakeDetector(), transcriber: ClauseTranscriber())
        })
        e.version = .parakeetMLX
        e.mode = .holdToTalk
        e.onPartial = { _ in }
        var sent: [(String, String, Bool)] = []
        var final: String?
        e.onSpeechPreview = { text, _, stable, gateOnly, _ in sent.append((text, stable, gateOnly)) }
        e.onTranscript = { text, _, _ in final = text }
        e.keyDown()
        await fakes.wait("holding to talk") { e.state == .hearing }
        fakes.say([loud + loud])
        await fakes.wait("first preview") { sent.count == 1 }
        #expect(sent[0].1.isEmpty)
        fakes.say([loud])
        await fakes.wait("stable prefix") { sent.count == 2 }
        #expect(sent[1].1 == "Open Notes and then")
        #expect(sent[1].2)
        #expect(final == nil && e.state == .hearing)
        e.keyUp()
        await fakes.wait("final") { final != nil }
        #expect(final == "Open Notes and then find my note")
    }

    @Test(arguments: ["resolve", "release", "cancel", "stop"])
    func slowFocusDoesNotBlockPartialsOrEmitStalePreviews(_ ending: String) async {
        struct Scripted: SpeechTranscribing {
            func transcribe(_ samples: [Float]) async -> String {
                switch samples.count / VoiceAudio.chunk {
                case 1: return "Find old note"
                case 2: return "Find latest note"
                default: return "Stop"
                }
            }
        }
        let focus = FocusGate()
        defer { Task { await focus.release() } }
        let e = fakes.engine(loader: { _, _, _ in
            VoiceModels(detector: VoiceEngineTests.FakeDetector(), transcriber: Scripted())
        })
        defer { e.turnOff() }
        e.version = .parakeetMLX
        e.mode = .holdToTalk
        e.focusedElement = { _ in await focus.read() }
        var partials: [String] = [], previews: [String] = [], finals: [String] = [], stopped = false
        e.onPartial = { partials.append($0) }
        e.onSpeechPreview = { text, _, _, _, _ in previews.append(text) }
        e.onTranscript = { text, _, _ in finals.append(text) }
        e.interruptibleWorkActive = { true }
        e.onControlPartial = { [weak e] text in
            guard text == "Stop" else { return false }
            stopped = true
            e?.cancel()
            return true
        }
        e.keyDown()
        await fakes.wait("hold ready") { e.state == .hearing }
        for _ in 0..<400 {
            if await focus.entered { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let focusEntered = await focus.entered
        #expect(focusEntered)

        fakes.say([loud])
        await fakes.wait("first partial with focus blocked") { partials.count == 1 }
        fakes.say([loud])
        await fakes.wait("second partial with focus blocked") { partials.count == 2 }
        #expect(previews.isEmpty)

        switch ending {
        case "resolve":
            await focus.release()
            // Focus completion alone flushes the newest eligible intent.
            await fakes.wait("latest preview without more audio") { previews == ["Find latest note"] }
        case "release":
            e.keyUp()
            #expect(!e.isOn)
            await focus.release()
            await fakes.wait("released final still obtains focus") { finals == ["Find latest note"] }
            #expect(previews.isEmpty)
        case "cancel":
            e.cancel()
            await focus.release()
            await settle()
            #expect(previews.isEmpty && finals.isEmpty)
        default:
            fakes.say([loud])
            await fakes.wait("third partial reaches local Stop while focus is still blocked") { stopped }
            #expect(!e.isOn && previews.isEmpty)
            await focus.release()
            await settle()
            #expect(previews.isEmpty && finals.isEmpty)
        }
    }

    @Test func localControlIsAvailableWithoutDisplayAndConsumesThePartial() async {
        let e = await engine(.holdToTalk, partials: false)
        var controls: [String] = []
        var previews: [String] = []
        e.interruptibleWorkActive = { true }
        e.onControlPartial = { controls.append($0); return true }
        e.onSpeechPreview = { text, _, _, _, _ in previews.append(text) }
        fakes.say([loud])
        await fakes.wait("local control") { controls.count == 1 }
        #expect(log.finals.isEmpty && log.partials.isEmpty && previews.isEmpty)
        e.turnOff()
    }

    @Test func aShortFinalStopDoesNotNeedFocusOrAXPrefetch() async {
        struct StopTranscriber: SpeechTranscribing {
            func transcribe(_ samples: [Float]) async -> String { "Stop" }
        }
        let e = fakes.engine(loader: { _, _, _ in
            VoiceModels(detector: VoiceEngineTests.FakeDetector(), transcriber: StopTranscriber())
        })
        let focus = FocusGate()
        defer {
            e.turnOff()
            Task { await focus.release() }
        }
        e.mode = .holdToTalk
        e.focusedElement = { _ in await focus.read() }
        var stopped = false
        e.onFinalControl = { [weak e] words in
            guard words == "Stop" else { return false }
            stopped = true
            e?.cancel()
            return true
        }
        e.onTranscript = { text, _, _ in log.finals.append(text) }
        e.keyDown()
        await fakes.wait("hold ready") { e.state == .hearing }
        fakes.say([loud, loud])
        e.keyUp()
        await fakes.wait("final Stop before AX returns") { stopped }
        #expect(log.finals.isEmpty && !e.isOn)
    }

    @Test func withoutAListenerNothingExtraIsTranscribed() async {
        let e = await engine(partials: false)
        fakes.say(Array(repeating: loud, count: 12) + [quiet, quiet])
        await fakes.wait("final") { log.finals.count == 1 }
        #expect(await transcriber.calls == [14 * VoiceAudio.chunk])
        e.turnOff()
    }

    @Test func stopAudioQueuedDuringRecognitionNeedsNoFurtherMicrophoneInput() async {
        let e = await engine(.holdToTalk)
        e.interruptibleWorkActive = { true }
        var stopped = false, drained = false
        let stop = text(loud: 2, all: 2)
        e.onControlPartial = { [weak e] words in
            guard words == stop else { return false }
            stopped = true
            e?.cancel()
            return true
        }
        await transcriber.hold()
        fakes.say([loud])
        await waitForCalls(1)
        e.onLevel = { if $0 == 0 { drained = true } }
        fakes.say([loud, []])
        await fakes.wait("second chunk queued") { drained }
        await transcriber.release()
        await fakes.wait("stop from queued audio") { stopped }
        #expect(await transcriber.mostAtOnce == 1)
        #expect(!log.partials.contains(stop) && log.finals.isEmpty)
        e.turnOff()
    }

    @Test func onlyOnePartialRunsAtATime() async {
        let e = await engine()
        await transcriber.hold()
        fakes.say([loud, loud, loud])
        await waitForCalls(1)
        // An empty buffer marks the end of the queued audio without adding samples.
        var drained = false
        e.onLevel = { if $0 == 0 { drained = true } }
        fakes.say(Array(repeating: loud, count: 7) + [[]])
        await fakes.wait("queued audio consumed") { drained }
        #expect(await transcriber.calls == [3 * VoiceAudio.chunk])  // two more were due
        await transcriber.release()
        await fakes.wait("first") { log.partials.count == 1 }
        fakes.say([loud])  // the next one has everything said meanwhile
        await fakes.wait("second") { log.partials.count == 2 }
        #expect(log.partials == [text(loud: 3, all: 3), text(loud: 11, all: 11)])
        #expect(await transcriber.mostAtOnce == 1)
        e.turnOff()
    }

    @Test(arguments: ParakeetVoiceEngine.Mode.allCases)
    func theFinalTranscriptWaitsForAPartialAndWins(_ mode: ParakeetVoiceEngine.Mode) async {
        let e = await engine(mode)
        await transcriber.hold()
        fakes.say([loud, loud, loud])
        await waitForCalls(1)
        if mode == .handsFree { fakes.say([quiet, quiet]) } else { e.keyUp() }
        await fakes.wait("transcribing") { e.state == .transcribing }
        await settle()
        #expect(await transcriber.calls.count == 1)  // still waiting
        await transcriber.release()
        await fakes.wait("final") { log.finals.count == 1 }
        await settle()
        #expect(log.partials.isEmpty && log.finals == [text(loud: 3, all: mode == .handsFree ? 5 : 3)])
        #expect(await transcriber.mostAtOnce == 1)
        e.turnOff()
    }

    @Test func wordsOfTheLastSentenceNeverShowInTheNextOne() async {
        let e = await engine()
        await transcriber.hold()
        fakes.say([loud, loud, loud])
        await waitForCalls(1)
        fakes.say([quiet, quiet, loud])
        await fakes.wait("second sentence") { log.starts == 2 && e.state == .hearing }
        await transcriber.release()
        await fakes.wait("final") { log.finals.count == 1 }
        #expect(log.partials.isEmpty)
        fakes.say([loud])  // the second sentence, with the silent chunk before it
        await fakes.wait("its own words") { log.partials.count == 1 }
        #expect(log.partials == [text(loud: 2, all: 3)])
        e.turnOff()
    }

    @Test func noPartialStartsWhileAFinalIsInTheWorks() async {
        let e = await engine()
        fakes.say([loud])
        await fakes.wait("hearing") { e.state == .hearing }
        await transcriber.hold()
        fakes.say([quiet, quiet])
        await waitForCalls(1)
        fakes.say(Array(repeating: loud, count: 4))
        await fakes.wait("second sentence") { log.starts == 2 }
        await settle()
        #expect(await transcriber.calls.count == 1)
        await transcriber.release()
        await fakes.wait("final") { log.finals.count == 1 }
        fakes.say([loud])
        await fakes.wait("partial") { log.partials.count == 1 }
        #expect(await transcriber.mostAtOnce == 1)
        e.turnOff()
    }

    /// Off, or Esc twice, then on again at once: the old words belong to an old session.
    @Test(arguments: [false, true])
    func turningOffDropsThePartial(_ cancels: Bool) async {
        let e = await engine()
        await transcriber.hold()
        fakes.say([loud, loud, loud])
        await waitForCalls(1)
        if cancels { e.cancel() } else { e.turnOff() }
        #expect(e.state == .off)
        e.turnOn()
        await fakes.wait("listening again") { e.state == .listening }
        fakes.say([loud])
        await fakes.wait("hearing again") { e.state == .hearing }
        await transcriber.release()
        await settle()
        #expect(log.partials.isEmpty && log.finals.isEmpty)
        fakes.say([loud, loud])  // the new session works as before
        await fakes.wait("partial") { log.partials.count == 1 }
        #expect(log.partials == [text(loud: 3, all: 3)])
        e.turnOff()
    }

    @Test func discardDropsUtteranceWithoutStoppingMic() async {
        let e = await engine()
        fakes.say([loud, loud, loud])
        await fakes.wait("partial") { log.partials.count == 1 }
        #expect(e.state == .hearing)
        e.discardCurrentUtterance()
        #expect(e.state == .listening && e.isOn)
        await settle()
        #expect(log.finals.isEmpty)
        // Next sentence works normally without toggling mic.
        fakes.say([loud, loud, quiet, quiet])
        await fakes.wait("next final") { log.finals.count == 1 }
        #expect(log.finals.count == 1)
        e.turnOff()
    }

    @Test func commitSendsUtteranceImmediatelyWithoutWaitingForSilence() async {
        let e = await engine()
        fakes.say([loud, loud])
        await fakes.wait("hearing") { e.state == .hearing }
        #expect(log.finals.isEmpty)
        e.commitCurrentUtterance()
        await fakes.wait("committed final") { log.finals.count == 1 }
        #expect(log.finals == [text(loud: 2, all: 2)])
        #expect(e.isOn)
        e.turnOff()
    }

    /// Words captured just before Return are still in the queue: they belong to this sentence.
    @Test func commitKeepsTheLastWords() async {
        let e = await engine()
        fakes.say([loud])
        await fakes.wait("hearing") { e.state == .hearing }
        fakes.say([loud, loud])
        e.commitCurrentUtterance()
        await fakes.wait("committed final") { log.finals.count == 1 }
        await settle()
        #expect(log.finals == [text(loud: 3, all: 3)])
        e.turnOff()
    }

    @Test func longSentencesStopUpdatingButAreKeptWhole() async {
        let e = await engine(.holdToTalk)
        let whole = ParakeetVoiceEngine.maxPartialSamples
        fakes.source.emit?([Float](repeating: 0.9, count: whole))
        await fakes.wait("partial at 15 s") { log.partials.count == 1 }
        fakes.source.emit?([Float](repeating: 0.9, count: 2 * ParakeetVoiceEngine.partialStep))
        await settle()
        #expect(log.partials.count == 1)
        e.keyUp()
        await fakes.wait("final") { log.finals.count == 1 }
        #expect(await transcriber.calls == [whole, whole + 2 * ParakeetVoiceEngine.partialStep])
    }

    @Test func longSpeechKeepsABoundedStopOnlyWindowWithoutVisuallyReplayingIt() async {
        let e = await engine(.holdToTalk)
        e.interruptibleWorkActive = { true }
        var controls: [String] = []
        e.onAddressedControlPartial = { controls.append($0) }
        let whole = ParakeetVoiceEngine.maxPartialSamples
        fakes.source.emit?([Float](repeating: 0.9, count: whole))
        await fakes.wait("regular partial") { log.partials.count == 1 }
        fakes.source.emit?([Float](repeating: 0.9, count: VoiceAudio.chunk))
        await fakes.wait("rolling control partial") { controls.count == 1 }
        #expect(log.partials.count == 1 && log.finals.isEmpty)
        #expect(await transcriber.calls == [whole, ParakeetVoiceEngine.controlTailSamples])
        e.turnOff()
    }

    @Test func anOversizedHoldNeverSubmitsTruncatedSpeech() async {
        let e = await engine(.holdToTalk)
        var errors: [String] = []
        e.onError = { errors.append($0) }
        fakes.source.emit?([Float](repeating: 0.9, count: ParakeetVoiceEngine.maxSamples + 1))
        await fakes.wait("hold capped") { !errors.isEmpty }
        e.keyUp()
        #expect(!e.isOn && e.state == .off && log.finals.isEmpty)
        #expect(await transcriber.calls.isEmpty)
    }

    /// No words yet, or a failure, shows nothing and raises no error; the final transcript still comes.
    @Test func emptyAndFailedPartialsAreSilent() async {
        struct Moody: SpeechTranscribing {
            func transcribe(_ samples: [Float]) async throws -> String {
                switch samples.count / VoiceAudio.chunk {
                case 3: return " \n"
                case 6: throw VoiceEngineTests.Failure()
                default: return " done "
                }
            }
        }
        let e = fakes.engine(loader: { _, _, _ in VoiceModels(detector: VoiceEngineTests.FakeDetector(), transcriber: Moody()) })
        var partials: [String] = [], finals: [String] = [], errors = 0
        e.onPartial = { partials.append($0) }
        e.onTranscript = { text, _, _ in finals.append(text) }
        e.onError = { _ in errors += 1 }
        e.turnOn()
        await fakes.wait("listening") { e.state == .listening }
        for _ in 0..<2 {
            fakes.say([loud, loud, loud])
            await settle()
        }
        #expect(partials.isEmpty && errors == 0)
        fakes.say([quiet, quiet])
        await fakes.wait("final") { finals == ["done"] }
        #expect(errors == 0)
        e.turnOff()
    }

    @Test func adaptivePauseExtendsDanglingAndKeepsBaseForShortCommands() {
        let base = ParakeetVoiceEngine.defaultEndOfSpeechPause
        #expect(AdaptivePause.seconds(for: nil, base: base) == base)
        #expect(AdaptivePause.seconds(for: "", base: base) == base)
        #expect(AdaptivePause.seconds(for: "Can you open Notes", base: base) == base)
        // Dangling connectors/prepositions/fillers extend pause to 0.85 s
        for dangling in ["Can you open youtube.com and search for...", "search for", "open", "click", "go to,", "with", "open the uh", "type"] {
            #expect(AdaptivePause.seconds(for: dangling, base: base) == 0.85, "\(dangling)")
        }
        for instant in ["scroll down", "Scroll down.", "a little more", "new tab", "left half", "zoom in", "stop!", "cancel"] {
            #expect(AdaptivePause.seconds(for: instant, base: base) == base)
        }
        #expect(AdaptivePause.seconds(for: "scroll down", base: 0.65) == 0.65)
        // Respects custom base bounds
        #expect(AdaptivePause.seconds(for: "search for", base: 1.1) == 1.1)
        #expect(AdaptivePause.seconds(for: "scroll down", base: 0.15) == 0.15)
    }

    @Test func conversationalPausesKeepOneThoughtTogether() async {
        let e = fakes.engine()
        e.version = .parakeetMLX
        e.endOfSpeechPause = 2
        e.quickCommandPause = 0.65
        var finals: [String] = []
        e.onTranscript = { text, _, _ in finals.append(text) }
        e.turnOn()
        defer { e.turnOff() }
        await fakes.wait("listening") { e.state == .listening }
        // Two breaks of 1.28 and 1.536 seconds, then a full two-second pause.
        for gap in [5, 6, 8] {
            fakes.say([loud, loud, loud] + Array(repeating: quiet, count: gap))
        }
        await fakes.wait("whole thought") { e.state == .listening && !finals.isEmpty }
        #expect(finals == [text(loud: 9, all: 28)])
    }

    @Test func quickPauseRequiresAnExactCommand() {
        #expect(AdaptivePause.seconds(for: "Find my calendar.", base: 2, quickCommand: 0.65) == 1.1)
        #expect(AdaptivePause.seconds(for: "Find it for...", base: 2, quickCommand: 0.65) == 2)
        for partial: String? in [nil, "", "Can you text", "it will", "this one is extremely", "scroll down and"] {
            #expect(AdaptivePause.seconds(for: partial, base: 2, quickCommand: 0.65) == 2)
        }
        for command in ["Scroll down.", "Go back", "Stop!", "cancel", "Open Notes", "Hey OpenSkyDiver, open Finder"] {
            #expect(AdaptivePause.seconds(for: command, base: 2, quickCommand: 0.65) == 0.65)
        }
    }

    @Test func voiceEnginePassesAdaptivePauseToDetector() async {
        actor RecordingDetector: SpeechDetecting {
            var speaking = false, silent = 0
            private(set) var pauses: [Double] = []
            func process(_ chunk: [Float], pause: Double) -> SpeechEvent? {
                pauses.append(pause)
                if chunk.contains(where: { $0 > 0.5 }) {
                    silent = 0
                    defer { speaking = true }
                    return speaking ? nil : .started
                }
                guard speaking else { return nil }
                silent += 1
                guard Double(silent * VoiceAudio.chunk) / Double(VoiceAudio.sampleRate) >= pause else { return nil }
                speaking = false
                silent = 0
                return .ended
            }
            func reset() { speaking = false; silent = 0 }
        }
        actor SequentialTranscriber: SpeechTranscribing {
            private let replies: [String]
            private var index = 0
            init(_ replies: [String]) { self.replies = replies }
            func transcribe(_ samples: [Float]) async -> String {
                let text = replies[min(index, replies.count - 1)]
                index += 1
                return text
            }
        }
        struct ScriptedTranscriber: SpeechTranscribing {
            let reply: String
            func transcribe(_ samples: [Float]) async -> String { reply }
        }

        // 1) "scroll down" partial followed by a single 256 ms breath does NOT cut off
        //    "scroll down to the bottom of the page".
        let detCont = RecordingDetector()
        let eCont = fakes.engine(loader: { _, _, _ in
            VoiceModels(detector: detCont, transcriber: SequentialTranscriber([
                "scroll down",
                "scroll down to the bottom of the page",
            ]))
        })
        var contPartials: [String] = [], contFinals: [String] = []
        eCont.onPartial = { contPartials.append($0) }
        eCont.onTranscript = { t, _, _ in contFinals.append(t) }
        eCont.turnOn()
        await fakes.wait("cont listening") { eCont.state == .listening }
        fakes.say([loud, loud, loud])
        await fakes.wait("cont partial") { contPartials == ["scroll down"] }
        fakes.say([quiet])  // 1 silent chunk (256 ms < 0.38 s): MUST NOT cut off!
        await settle()
        #expect(contFinals.isEmpty && eCont.state == .hearing)
        #expect(await detCont.pauses.last == ParakeetVoiceEngine.defaultEndOfSpeechPause)
        // User resumes speaking the rest of the sentence, then stops for 2 silent chunks.
        fakes.say([loud, loud, quiet, quiet])
        await fakes.wait("cont final") { contFinals == ["scroll down to the bottom of the page"] }
        eCont.turnOff()

        // 2) A short command still waits for the configured pause.
        let detFast = RecordingDetector()
        let eFast = fakes.engine(loader: { _, _, _ in VoiceModels(detector: detFast, transcriber: ScriptedTranscriber(reply: "scroll down")) })
        eFast.endOfSpeechPause = 0.65
        var fastPartials: [String] = [], fastFinals: [String] = []
        eFast.onPartial = { fastPartials.append($0) }
        eFast.onTranscript = { t, _, _ in fastFinals.append(t) }
        eFast.turnOn()
        await fakes.wait("fast listening") { eFast.state == .listening }
        fakes.say([loud, loud, loud])
        await fakes.wait("fast partial") { fastPartials == ["scroll down"] }
        fakes.say([quiet, quiet])
        await settle()
        #expect(fastFinals.isEmpty)
        fakes.say([quiet])
        await fakes.wait("fast final") { fastFinals == ["scroll down"] }
        #expect(await detFast.pauses.last == 0.65)
        eFast.turnOff()

        // 3) Dangling partial ("search for") waits past 2 silent chunks (0.512 s < 0.85 s) until 4 silent chunks (1.024 s >= 0.85 s)
        let detSlow = RecordingDetector()
        let eSlow = fakes.engine(loader: { _, _, _ in VoiceModels(detector: detSlow, transcriber: ScriptedTranscriber(reply: "search for")) })
        var slowPartials: [String] = [], slowFinals: [String] = []
        eSlow.onPartial = { slowPartials.append($0) }
        eSlow.onTranscript = { t, _, _ in slowFinals.append(t) }
        eSlow.turnOn()
        await fakes.wait("slow listening") { eSlow.state == .listening }
        fakes.say([loud, loud, loud])
        await fakes.wait("slow partial") { slowPartials == ["search for"] }
        fakes.say([quiet, quiet, quiet])  // 3 silent chunks = 0.768 s < 0.85 s: still hearing!
        await settle()
        #expect(slowFinals.isEmpty && eSlow.state == .hearing)
        fakes.say([quiet])  // 4th silent chunk = 1.024 s >= 0.85 s: ends!
        await fakes.wait("slow final") { slowFinals == ["search for"] }
        #expect(await detSlow.pauses.last == 0.85)
        eSlow.turnOff()
    }

    @Test func holdToTalkWithUnifiedSkipsPartialsWhenOnlySpeechPreviewIsWired() async {
        let e = await engine(.holdToTalk, partials: false)
        e.version = .unified
        e.onSpeechPreview = { _, _, _, _, _ in }
        for _ in 0..<60 {
            fakes.say([loud])
        }
        await settle()
        #expect(await transcriber.calls.isEmpty)
        e.keyUp()
        await fakes.wait("final") { log.finals.count == 1 }
        #expect(await transcriber.calls == [60 * VoiceAudio.chunk])
        e.turnOff()
    }

    @Test func parakeetMLXSkipsPartialsWhenSpeechPreviewsAreUnavailable() async {
        let e = fakes.engine()
        e.version = .parakeetMLX
        e.mode = .holdToTalk
        e.onSpeechPreview = { _, _, _, _, _ in }
        e.speechPreviewsAvailable = { false }
        var finals: [String] = []
        e.onTranscript = { text, _, _ in finals.append(text) }
        e.keyDown()
        await fakes.wait("holding to talk") { e.state == .hearing }
        for _ in 0..<60 {
            fakes.say([loud])
        }
        await settle()
        #expect(await transcriber.calls.isEmpty)
        e.keyUp()
        await fakes.wait("final") { finals.count == 1 }
        #expect(await transcriber.calls == [60 * VoiceAudio.chunk])
        e.turnOff()
    }

    @Test func handsFreeBurstIngestProcessesAllChunksWithReadCursor() async {
        let e = await engine(.handsFree, partials: false)
        // Emit 60 chunks (15.36 s) + 2 quiet chunks in a single burst
        let burst = [Float](repeating: 0.9, count: 60 * VoiceAudio.chunk) + [Float](repeating: 0.0, count: 2 * VoiceAudio.chunk)
        fakes.source.emit?(burst)
        await fakes.wait("burst final") { log.finals.count == 1 }
        #expect(await transcriber.calls == [62 * VoiceAudio.chunk])
        e.turnOff()
    }
}
