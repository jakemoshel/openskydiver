import AVFoundation
import Foundation
import Testing
@testable import SkydriftClient
@testable import SkydriftCore

/// The voice engine with a scripted detector and transcriber: no microphone,
/// no models, no Accessibility.
@MainActor @Suite struct VoiceEngineTests {
    final class FakeSource: VoiceAudioSource {
        var emit: (@Sendable ([Float]) -> Void)?
        var starts = 0
        func start(_ onSamples: @escaping @Sendable ([Float]) -> Void) throws { starts += 1; emit = onSamples }
        func stop() { emit = nil }
    }

    /// Loud chunks are speech; `pause` rounded up to whole chunks of silence ends it.
    actor FakeDetector: SpeechDetecting {
        var speaking = false, silent = 0
        func process(_ chunk: [Float], pause: Double) -> SpeechEvent? {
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

    /// Answers with the number of loud samples; can be held back.
    actor FakeTranscriber: SpeechTranscribing {
        var held = false
        /// Samples in each call, and the most calls that ever ran at once.
        private(set) var calls: [Int] = []
        private(set) var mostAtOnce = 0
        private var running = 0
        var waiting: [CheckedContinuation<Void, Never>] = []
        func hold() { held = true }
        func release() { held = false; waiting.forEach { $0.resume() }; waiting = [] }
        func transcribe(_ samples: [Float]) async -> String {
            calls.append(samples.count)
            running += 1
            mostAtOnce = max(mostAtOnce, running)
            defer { running -= 1 }
            if held { await withCheckedContinuation { waiting.append($0) } }
            return "loud=\(samples.filter { $0 > 0.5 }.count) all=\(samples.count)"
        }
    }

    actor MicrophonePermission {
        private(set) var requests = 0
        private var waiting: CheckedContinuation<Bool, Never>?

        func request() async -> Bool {
            requests += 1
            return await withCheckedContinuation { waiting = $0 }
        }

        func respond(_ allowed: Bool) {
            waiting?.resume(returning: allowed)
            waiting = nil
        }
    }

    struct Failure: LocalizedError { var errorDescription: String? { "offline" } }

    let source = FakeSource()
    let transcriber = FakeTranscriber()
    let loud = [Float](repeating: 0.9, count: VoiceAudio.chunk)
    let quiet = [Float](repeating: 0, count: VoiceAudio.chunk)

    func engine(allowed: Bool = true, loader: VoiceModelLoader? = nil) -> ParakeetVoiceEngine {
        let t = transcriber
        let e = ParakeetVoiceEngine(source: source, modelsFolder: URL(fileURLWithPath: "/nonexistent"),
                                    loader: loader ?? { _, _, progress in
                                        progress(0.5)
                                        return VoiceModels(detector: FakeDetector(), transcriber: t)
                                    }, requestMicrophone: { allowed })
        e.boundApp = { BoundApp(pid: 7, name: "Notes") }
        e.focusedElement = { pid in FocusedElement(isTextField: true, role: "AXTextArea", title: "pid \(pid)") }
        return e
    }

    func wait(_ what: String, _ ok: () -> Bool) async {
        for _ in 0..<400 where !ok() { try? await Task.sleep(nanoseconds: 5_000_000) }
        #expect(ok(), "timed out: \(what)")
    }

    func say(_ chunks: [[Float]]) { chunks.forEach { source.emit?($0) } }

    @Test func oneUtteranceGoesThroughEveryState() async {
        let e = engine()
        var log: [String] = [], texts: [String] = [], contexts: [VoiceContext] = [], snapshots: [AXResult?] = []
        var notes: [String] = []
        e.onNote = { notes.append($0) }
        e.onSpeechStarted = { log.append("start \($0?.name ?? "-")") }
        e.prefetchAX = { app in log.append("ax"); return AXResult(queryID: "q", app: app?.name, elements: []) }
        e.onTranscript = { log.append("text"); texts.append($0); contexts.append($1); snapshots.append($2) }
        #expect(e.state == .off && e.modelState == .idle)
        e.toggle()
        #expect(e.isOn && e.state == .preparing)
        await wait("listening") { e.state == .listening }
        #expect(e.modelState == .ready)

        say([quiet, loud])
        await wait("hearing") { e.state == .hearing }
        await wait("prefetch") { log == ["start Notes", "ax"] }  // before the sentence ends
        say([loud, quiet])
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(texts.isEmpty)  // 256 ms of silence is not the end yet
        say([quiet])
        await wait("transcript") { texts.count == 1 }
        // The chunk before the first loud one is kept.
        #expect(texts == ["loud=\(2 * VoiceAudio.chunk) all=\(5 * VoiceAudio.chunk)"])
        #expect(contexts.map(\.app) == [BoundApp(pid: 7, name: "Notes")])
        #expect(contexts.map(\.focused) == [.init(isTextField: true, role: "AXTextArea", title: "pid 7")])
        // The log gets the sound's length, the silence that ended it and the waits.
        let heard = contexts.first?.heard
        #expect(heard?.speech_ms == 5 * 256 && heard?.pause_ms == 380)
        #expect((heard?.stt_ms ?? -1) >= 0 && (heard?.wait_ms ?? -1) >= (heard?.stt_ms ?? 0))
        #expect(notes.contains { $0.contains("id=1 start mode=handsFree") })
        #expect(notes.contains { $0.contains("end pause_ms=380") })
        #expect(notes.contains { $0.contains("delivery stt_ms=") && $0.contains("wait_ms=") })
        #expect(!notes.contains { $0.contains("loud=") || $0.contains("Notes") })
        #expect(snapshots.first??.query_id == "q")
        #expect(log == ["start Notes", "ax", "text"])
        await wait("listening again") { e.state == .listening }
        e.toggle()
        #expect(!e.isOn && e.state == .off && source.emit == nil)
    }

    @Test func soundWithoutWordsLeavesANote() async {
        struct Mute: SpeechTranscribing { func transcribe(_ samples: [Float]) async throws -> String { " " } }
        let e = engine(loader: { _, _, _ in VoiceModels(detector: FakeDetector(), transcriber: Mute()) })
        var notes: [String] = []
        e.onNote = { notes.append($0) }
        e.turnOn()
        await wait("listening") { e.state == .listening }
        say([loud, loud, quiet, quiet])
        await wait("note") { notes.contains { $0.contains("no words") } }
    }

    @Test func samplesOfAnySizeAreRegroupedIntoChunks() async {
        let e = engine()
        var texts: [String] = []
        e.onTranscript = { t, _, _ in texts.append(t) }
        e.turnOn()
        await wait("listening") { e.state == .listening }
        let all = loud + loud + quiet + quiet
        for i in stride(from: 0, to: all.count, by: 700) { source.emit?(Array(all[i..<min(all.count, i + 700)])) }
        await wait("transcript") { texts.count == 1 }
        #expect(texts == ["loud=\(2 * VoiceAudio.chunk) all=\(4 * VoiceAudio.chunk)"])
    }

    @Test func speechDuringATranscriptionIsHeardAndOrderIsKept() async {
        let e = engine()
        var texts: [String] = [], starts = 0
        e.onSpeechStarted = { _ in starts += 1 }
        e.onTranscript = { t, _, _ in texts.append(t) }
        e.turnOn()
        await wait("listening") { e.state == .listening }
        await transcriber.hold()
        say([loud, quiet, quiet])
        await wait("transcribing") { e.state == .transcribing }
        say([loud, loud, quiet, quiet])
        await wait("second start") { starts == 2 }
        await transcriber.release()
        await wait("both") { texts.count == 2 }
        #expect(texts[0].hasPrefix("loud=\(VoiceAudio.chunk) ") && texts[1].hasPrefix("loud=\(2 * VoiceAudio.chunk) "))
    }

    @Test func turningOffKeepsAFinishedSentenceButCancelDropsIt() async {
        for cancels in [false, true] {
            let e = engine()
            var texts = 0
            e.onTranscript = { _, _, _ in texts += 1 }
            e.turnOn()
            await wait("listening") { e.state == .listening }
            await transcriber.hold()
            say([loud, quiet, quiet])
            await wait("transcribing") { e.state == .transcribing }
            if cancels { e.cancel() } else { e.turnOff() }
            #expect(!e.isOn && source.emit == nil)
            await transcriber.release()
            await wait("settled") { e.state == .off }
            #expect(texts == (cancels ? 0 : 1))
        }
    }

    @Test func turningOffMidSentenceSendsNothing() async {
        let e = engine()
        var texts = 0
        e.onTranscript = { _, _, _ in texts += 1 }
        e.turnOn()
        await wait("listening") { e.state == .listening }
        say([loud])
        await wait("hearing") { e.state == .hearing }
        e.turnOff()
        #expect(e.state == .off)
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(texts == 0)
    }

    @Test func holdToTalkUsesTheKeyInsteadOfSilence() async {
        let e = engine()
        e.mode = .holdToTalk
        var texts: [String] = [], starts = 0
        e.onSpeechStarted = { _ in starts += 1 }
        e.onTranscript = { t, _, _ in texts.append(t) }
        e.keyDown()
        await wait("hearing") { e.state == .hearing }
        #expect(starts == 1)
        say([quiet, quiet, quiet, loud])
        e.keyUp()  // right after the last word
        await wait("transcript") { texts.count == 1 }
        #expect(texts == ["loud=\(VoiceAudio.chunk) all=\(4 * VoiceAudio.chunk)"])
        #expect(!e.isOn && source.emit == nil)
        // A tap too short to hold a word sends nothing.
        e.keyDown()
        await wait("hearing again") { e.state == .hearing }
        source.emit?([Float](repeating: 0.9, count: 1000))
        e.keyUp()
        await wait("off") { e.state == .off }
        #expect(texts.count == 1)
    }

    @Test func aNewHoldRecordsWhileThePreviousFinalIsStillTranscribing() async {
        let e = engine()
        e.mode = .holdToTalk
        e.endOfSpeechPause = 2
        e.quickCommandPause = 0.65
        var finals: [String] = []
        e.onTranscript = { text, context, _ in
            #expect(context.deliberate)
            finals.append(text)
        }
        await transcriber.hold()
        e.keyDown()
        await wait("first hold") { e.state == .hearing }
        say([loud, loud])
        e.keyUp()
        await wait("first transcription") { e.state == .transcribing }
        e.keyDown()
        await wait("second hold") { e.state == .hearing }
        say([loud] + Array(repeating: quiet, count: 12) + [loud])
        await transcriber.release()
        await wait("first delivery") { finals.count == 1 }
        #expect(e.isOn && e.state == .hearing)
        e.keyUp()
        e.keyUp()
        await wait("second delivery") { e.state == .off && finals.count == 2 }
        #expect(finals.last == "loud=\(2 * VoiceAudio.chunk) all=\(14 * VoiceAudio.chunk)")
        #expect(source.emit == nil)
    }

    @Test func modelFailureIsReportedAndRetried() async {
        final class Attempts: @unchecked Sendable { var n = 0 }
        let attempts = Attempts(), t = transcriber
        let e = engine(loader: { _, _, _ in
            attempts.n += 1
            if attempts.n == 1 { throw Failure() }
            return VoiceModels(detector: FakeDetector(), transcriber: t)
        })
        e.prepareModels()
        #expect(e.modelState == .downloading(0) && e.state == .off)  // returns at once, mic untouched
        await wait("failed") { e.modelState == .failed("offline") }
        e.prepareModels()
        await wait("ready") { e.modelState == .ready }
        #expect(source.starts == 0)
    }

    @Test func progressOnlyMovesForward() async {
        let gate = AsyncStream<Void>.makeStream()
        let t = transcriber
        let e = engine(loader: { _, _, progress in
            progress(0.6)
            progress(0.2)
            for await _ in gate.stream { break }
            return VoiceModels(detector: FakeDetector(), transcriber: t)
        })
        e.prepareModels()
        await wait("progress") { e.modelState == .downloading(0.6) }
        try? await Task.sleep(nanoseconds: 20_000_000)
        #expect(e.modelState == .downloading(0.6))
        gate.continuation.yield()
        await wait("ready") { e.modelState == .ready }
    }

    @Test func stalledCaptureRetriesOnceThenReportsFailure() async throws {
        let e = engine()
        var error = ""
        e.onError = { error = $0 }
        e.turnOn()
        await wait("listening") { e.state == .listening }
        for _ in 0..<60 where error.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        #expect(source.starts == 2)
        #expect(!e.isOn && source.emit == nil && error.contains("microphone"))
    }

    @Test func silentInputRecoversAndIgnoresTheOldTap() async throws {
        let e = engine()
        var texts: [String] = []
        e.onTranscript = { text, _, _ in texts.append(text) }
        e.turnOn()
        await wait("listening") { e.state == .listening }
        let oldTap = try #require(source.emit)
        for _ in 0..<35 where source.starts == 1 {
            oldTap(quiet)
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(source.starts == 2)
        oldTap(loud)
        say([loud, loud, quiet, quiet])
        await wait("recovered transcript") { !texts.isEmpty }
        #expect(texts == ["loud=\(2 * VoiceAudio.chunk) all=\(4 * VoiceAudio.chunk)"])
        e.turnOff()
    }

    @Test func interruptedHoldCannotSubmitClippedSpeech() async throws {
        let e = engine()
        e.mode = .holdToTalk
        var error = ""
        e.onError = { error = $0 }
        e.keyDown()
        await wait("hearing") { e.state == .hearing }
        say([loud, loud])
        for _ in 0..<55 where error.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        e.keyUp()
        #expect(!error.isEmpty && source.starts == 1 && source.emit == nil)
        #expect(await transcriber.calls.isEmpty)
    }

    @Test func withoutMicrophonePermissionItTurnsItselfOff() async {
        let e = engine(allowed: false)
        var error = ""
        e.onError = { error = $0 }
        e.turnOn()
        await wait("error") { !error.isEmpty }
        #expect(!e.isOn && e.state == .off && source.starts == 0 && error.contains("Microphone"))
        #expect(e.modelState == .idle)  // no download or load before permission

        e.prepareModels()  // explicit Download remains independent of the microphone
        await wait("explicit download") { e.modelState == .ready }
        #expect(!e.isOn && source.starts == 0)
    }

    @Test func releasingHoldDuringPermissionDoesNotLoadOrStartListening() async {
        let permission = MicrophonePermission(), t = transcriber
        let e = ParakeetVoiceEngine(source: source, loader: { _, _, _ in
            VoiceModels(detector: FakeDetector(), transcriber: t)
        }, requestMicrophone: { await permission.request() })
        e.mode = .holdToTalk
        e.keyDown()
        for _ in 0..<400 {
            let count = await permission.requests
            if count > 0 { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let requests = await permission.requests
        #expect(requests == 1 && e.modelState == .idle)
        e.keyUp()
        await permission.respond(true)
        for _ in 0..<20 { await Task.yield() }
        #expect(!e.isOn && e.state == .off && e.modelState == .idle && source.starts == 0)
    }

    @Test func renewedHoldCanJoinPermissionWithoutReopeningThePrompt() async {
        let permission = MicrophonePermission(), t = transcriber
        let e = ParakeetVoiceEngine(source: source, loader: { _, _, _ in
            VoiceModels(detector: FakeDetector(), transcriber: t)
        }, requestMicrophone: { await permission.request() })
        e.mode = .holdToTalk
        e.keyDown()
        for _ in 0..<400 {
            let count = await permission.requests
            if count > 0 { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let requests = await permission.requests
        #expect(requests == 1 && e.modelState == .idle)
        e.keyUp()
        e.keyDown()
        await permission.respond(true)
        await wait("only the renewed hold starts listening") { e.state == .hearing }
        let totalRequests = await permission.requests
        #expect(totalRequests == 1 && source.starts == 1 && e.modelState == .ready)
        e.keyUp()
        await wait("hold ends") { e.state == .off }
    }

    @Test func changingTheModelReloadsAndKeepsListening() async {
        final class Seen: @unchecked Sendable { var v: [VoiceModelVersion] = [] }
        let seen = Seen(), t = transcriber
        let e = engine(loader: { v, _, _ in
            seen.v.append(v)
            return VoiceModels(detector: FakeDetector(), transcriber: t)
        })
        e.turnOn()
        await wait("listening") { e.state == .listening }
        e.version = .v3
        #expect(e.state == .preparing)
        await wait("listening again") { e.state == .listening }
        #expect(seen.v == [.unified, .v3] && source.starts == 2)
    }

    @Test func aFinalFromThePreviousVoiceModelIsDropped() async {
        let e = engine()
        var finals: [String] = []
        e.onTranscript = { text, _, _ in finals.append(text) }
        e.turnOn()
        await wait("listening") { e.state == .listening }
        await transcriber.hold()
        say([loud, quiet, quiet])
        for _ in 0..<400 {
            let calls = await transcriber.calls
            if !calls.isEmpty { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let oldCalls = await transcriber.calls
        #expect(oldCalls.count == 1 && e.state == .transcribing)

        e.version = .v3
        await wait("new model opened the microphone") { e.modelState == .ready && source.starts == 2 }
        await transcriber.release()
        await wait("the old final is no longer pending") { e.state == .listening }
        #expect(finals.isEmpty)

        say([loud, loud, quiet, quiet])
        await wait("the new model's final is delivered") { finals.count == 1 }
        #expect(finals == ["loud=\(2 * VoiceAudio.chunk) all=\(4 * VoiceAudio.chunk)"])
        e.turnOff()
    }

    // MARK: With a session

    @Test(arguments: [ParakeetVoiceEngine.Mode.handsFree, .holdToTalk]) func onlyTheTalkKeyInterruptsARunningTask(_ mode: ParakeetVoiceEngine.Mode) async {
        var config = SessionConfig()
        config.mode = .background
        let s = ClientSession(config: config)
        let e = engine()
        e.mode = mode
        s.attach(e)
        e.boundApp = { BoundApp(pid: 777, name: "Notes") }
        var spoke = 0
        let started = e.onSpeechStarted
        e.onSpeechStarted = { started?($0); spoke += 1 }
        if mode == .handsFree {
            e.turnOn()
            await wait("listening") { e.state == .listening }
        }
        // Keep the fixture command in flight without relying on a timer
        // staying pending while parallel suites run on a busy runner.
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let url = URL(fileURLWithPath: "/nonexistent/Fixture.app")
        s.executor.bind(to: 111)
        s.executor.installedApps = { [] }
        s.executor.registeredApp = { _ in .init(name: "Fixture", url: url) }
        s.executor.isRunning = { _ in false }
        s.executor.launchApp = { _ in
            release.wait()
            return .failure(.timedOut)
        }
        s.queue = [WireCommand(cmdID: "a", line: "open_app Fixture", mode: "background"),
                   WireCommand(cmdID: "b", line: "press a", mode: "background")]
        s.pump()
        #expect(s.busy)
        if mode == .handsFree { say([loud]) } else { e.turnOn() }
        await wait("speech") { spoke == 1 }
        if mode == .handsFree {  // it may be meant for someone else
            #expect(s.busy && s.queue.count == 1 && s.inFlight != nil && s.executor.targetPID(at: nil) == 111)
        } else {
            #expect(!s.busy && s.queue.isEmpty && s.inFlight == nil && s.executor.targetPID(at: nil) == 777)
        }
        s.userInput(.killAll)  // Esc twice turns the microphone off too
        #expect(!e.isOn && e.state == .off)
    }

    @Test func aSnapshotForAnotherFrameGeometryIsDropped() {
        let s = ClientSession(config: SessionConfig())
        let a = Mapping(shotW: 100, shotH: 100, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 100, heightPt: 100, scale: 1))
        let b = Mapping(shotW: 100, shotH: 100, display: DisplayGeometry(id: 1, x: 50, y: 0, widthPt: 100, heightPt: 100, scale: 1))
        let context = VoiceContext(app: BoundApp(pid: 7, name: "Notes"), focused: .init(isTextField: true, role: "AXTextArea", title: ""))
        for (now, kept) in [(a, true), (b, false)] {
            s.prefetched = ["q": a]
            s.latest = now
            let p = s.finalPayload("hi", context: context, ax: AXResult(queryID: "q", app: "Notes", elements: []))
            #expect((p.ax_snapshot != nil) == kept)
            #expect(p.app_name == "Notes" && p.app_pid == 7 && p.focused_is_text && p.focused_role == "AXTextArea")
        }
    }

    // MARK: Adapters

    @Test func pauseAccountsForTheFirstSilentChunk() {
        #expect(abs(SileroDetector.segmentation(pause: 0.38).minSilenceDuration - 0.124) < 0.001)
        #expect(abs(SileroDetector.segmentation(pause: 0.32).minSilenceDuration - 0.064) < 0.001)
        // Strictly positive floor prevents FluidAudio from ending on a single silent chunk.
        #expect(SileroDetector.segmentation(pause: 0.1).minSilenceDuration == SileroDetector.minSilenceFloor)
        #expect(SileroDetector.segmentation(pause: 0.22).minSilenceDuration == SileroDetector.minSilenceFloor)
        #expect(SileroDetector.segmentation(pause: 0.0).minSilenceDuration > 0)
    }

    @Test(arguments: [2, 3]) func microphoneBuffersBecome16kMono(channels: Int) throws {
        let fmt: AVAudioFormat
        if channels == 3 {
            let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3))
            fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        } else {
            fmt = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        }
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48_000)!
        buf.frameLength = 48_000
        for ch in 0..<channels { for i in 0..<48_000 { buf.floatChannelData![ch][i] = 0.5 * sin(Float(i) * 2 * .pi * 440 / 48_000) } }
        let out = MicrophoneSource.samples(buf, try #require(AVAudioConverter.microphone(from: fmt, to: MicrophoneSource.format)))
        #expect(out.count > 15_000 && out.count <= 16_000)
        #expect(abs((out.max() ?? 0) - 0.5) < 0.05)
    }
}
