import Combine
import Foundation
import SkydriftCore

// MARK: - What the engine is built from (replaceable in tests)

public enum SpeechEvent: Equatable, Sendable { case started, ended }

/// Finds where speech starts and ends in a continuous stream.
public protocol SpeechDetecting: Sendable {
    /// Feed the next `VoiceAudio.chunk` samples. `pause` is the silence, in
    /// seconds, that ends an utterance.
    func process(_ chunk: [Float], pause: Double) async throws -> SpeechEvent?
    /// Forget the stream so far.
    func reset() async
}

public protocol SpeechTranscribing: Sendable {
    func transcribe(_ samples: [Float]) async throws -> String
}

/// Where samples come from: the microphone, or a test. `start` delivers 16 kHz
/// mono samples in order, on any thread.
public protocol VoiceAudioSource: AnyObject {
    func start(_ onSamples: @escaping @Sendable ([Float]) -> Void) throws
    func stop()
}

public enum VoiceAudio {
    public static let sampleRate = 16_000
    /// Samples per detector step (256 ms), fixed by the Silero model.
    public static let chunk = 4096
}

public enum VoiceModelVersion: String, CaseIterable, Sendable {
    case unified  // English, with punctuation
    case v3  // 25 European languages
    case parakeetMLX

    var modelEntry: String {
        switch self {
        case .unified: "parakeet-unified-en-0.6b"
        case .v3: "parakeet-tdt-0.6b-v3"
        case .parakeetMLX: "parakeet-mlx.json"
        }
    }
}

public struct VoiceModels: Sendable {
    public var detector: any SpeechDetecting
    public var transcriber: any SpeechTranscribing
    public init(detector: any SpeechDetecting, transcriber: any SpeechTranscribing) {
        self.detector = detector
        self.transcriber = transcriber
    }
}

/// Downloads (first run only) and loads the models in a folder, reporting 0...1.
public typealias VoiceModelLoader = @Sendable (VoiceModelVersion, URL, @escaping @Sendable (Double) -> Void) async throws -> VoiceModels

/// What the user was looking at when an utterance began.
public struct VoiceContext: Equatable, Sendable {
    public var app: BoundApp?
    public var focused: FocusedElement
    public var heard: HeardTiming?
    public var deliberate: Bool
    public var utteranceID: Int?
    public init(app: BoundApp?, focused: FocusedElement, heard: HeardTiming? = nil, deliberate: Bool = false, utteranceID: Int? = nil) {
        self.app = app
        self.focused = focused
        self.heard = heard
        self.deliberate = deliberate
        self.utteranceID = utteranceID
    }
}

/// Adjusts the end-of-speech silence window using the latest partial
/// transcript: longer after a dangling connector.
public enum AdaptivePause {
    public static let danglingPause = 0.85

    public static let danglingWords: Set<String> = [
        "for", "to", "and", "or", "but", "with", "about", "in", "on", "of",
        "at", "from", "into", "the", "a", "an", "my", "this", "that", "then",
        "open", "click", "search", "type", "uh", "um",
    ]

    public static let instantCommands: Set<String> = [
        "scroll down", "scroll up", "more", "a little more", "a bit more",
        "keep scrolling", "new tab", "close tab", "go back", "go forward",
        "undo", "copy", "reload", "refresh", "left half", "right half",
        "maximize", "zoom in", "zoom out", "stop", "cancel",
    ]

    public static func seconds(for partial: String?, base: Double = ParakeetVoiceEngine.defaultEndOfSpeechPause,
                               quickCommand: Double? = nil) -> Double {
        guard let partial else { return base }
        let words = partial
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
            .map(String.init)
        guard let last = words.last else { return base }
        let normalized = words.joined(separator: " ")
        if instantCommands.contains(normalized) {
            return quickCommand ?? base
        }
        if danglingWords.contains(last) {
            return max(base, danglingPause)
        }
        if let quickCommand {
            if WakeShortcutSpeech.candidate(partial, deliberate: true) != nil { return quickCommand }
            if words.count >= 3, let end = partial.last, ".?!".contains(end) { return min(base, 1.1) }
        }
        return base
    }
}

// MARK: - Engine

/// One-button voice. While on, the microphone feeds a speech detector on this
/// Mac; each utterance is transcribed on the Neural Engine when it ends.
/// Silence costs nothing and no audio leaves the Mac.
///
/// Starting to speak calls `onSpeechStarted` at once and records the app, the
/// focused field and (through `prefetchAX`) the app's elements, so they are
/// ready when the transcript is.
@MainActor
public final class ParakeetVoiceEngine: ObservableObject {
    public enum ModelState: Equatable, Sendable { case idle, downloading(Double), ready, failed(String) }

    public enum State: Equatable, Sendable {
        case off
        case preparing  // on, waiting for the models or the microphone
        case listening
        case hearing  // the user is speaking
        case transcribing
    }

    public enum Mode: String, CaseIterable, Sendable {
        case handsFree  // one tap on, one tap off
        case holdToTalk  // the key itself marks start and end
    }

    @Published public private(set) var modelState: ModelState = .idle
    @Published public private(set) var state: State = .off
    @Published public private(set) var isOn = false
    public var mode: Mode = .handsFree { didSet { if mode != oldValue { turnOff() } } }
    public var version: VoiceModelVersion {
        didSet {
            guard version != oldValue else { return }
            invalidateFinalDelivery()  // a final from the previous model must not become a command
            loading?.cancel()
            loading = nil
            models = nil
            modelState = .idle
            closeMicrophone()
            if isOn { authorizeMicrophone() }
        }
    }
    /// Silence that ends an utterance, seconds. The detector works in 256 ms
    /// steps, so the default closes after two silent steps.
    public var endOfSpeechPause = defaultEndOfSpeechPause
    /// Optional shorter silence for a stable, complete hands-free command.
    public var quickCommandPause: Double?

    public nonisolated static func requestWords(_ text: String, needsWake: Bool) -> String? {
        needsWake ? WakeShortcutSpeech.speechBody(text, deliberate: false) : text
    }
    nonisolated public static let defaultEndOfSpeechPause = 0.38

    /// Fires as soon as speech is detected, with the app it is about.
    public var onSpeechStarted: ((BoundApp?) -> Void)?
    public var onTranscript: ((String, VoiceContext, AXResult?) -> Void)?
    /// The words so far, while the user still speaks. For display only: they
    /// change until `onTranscript` brings the final ones.
    public var onPartial: ((String) -> Void)?
    /// A local interruption consumes the partial before it can reach a preview.
    public var onControlPartial: ((String) -> Bool)?
    /// The current final can hard-stop without waiting for focus or an AX tree.
    var onFinalControl: ((String) -> Bool)?
    /// Long utterances only check their recent audio for an explicitly addressed Stop.
    var onAddressedControlPartial: ((String) -> Void)?
    /// Sends a transcription preview only during a deliberate utterance.
    public var onSpeechPreview: ((String, BoundApp?, String, Bool, FocusedElement) -> Void)?
    public var onSpeechPreviewCancelled: (() -> Void)?
    /// A separate, strictly bounded path for stable, wake-addressed shortcuts.
    public var wakeShortcutsAvailable: () -> Bool = { false }
    public var heldShortcutsAvailable: () -> Bool = { false }
    /// Whether `onSpeechPreview` has a live consumer that will actually send previews.
    public var speechPreviewsAvailable: () -> Bool = { true }
    /// While work is active, check local partials sooner for a hard stop.
    public var interruptibleWorkActive: () -> Bool = { false }
    public var onWakeShortcutPreview: ((String, BoundApp?, FocusedElement, Int) -> Bool)?
    public var onHeldShortcutPreview: ((String, BoundApp?, FocusedElement, Int) -> Bool)?
    public var onShortcutPreviewInvalidated: ((Int, Bool, BoundApp?) -> Void)?
    public var activeUtteranceID: Int? { utterance?.id }
    /// Loudness 0...1, for the waveform.
    public var onLevel: ((Double) -> Void)?
    public var onError: ((String) -> Void)?
    /// Why an utterance came to nothing, for the log.
    public var onNote: ((String) -> Void)?
    public var boundApp: () -> BoundApp? = { Apps.lastNonSelfFrontmostApp }
    /// Runs off the main thread; may block on the app for a moment.
    public var focusedElement: @Sendable (pid_t) async -> FocusedElement = { AXSearch.focusedTextFieldSnapshot(for: $0) }
    public var prefetchAX: (@MainActor (BoundApp?) async -> AXResult?)?

    /// Longest utterance, and shortest one worth transcribing, in samples.
    static let maxSamples = 60 * VoiceAudio.sampleRate
    static let minSamples = VoiceAudio.sampleRate * 3 / 10
    /// New samples between two partial transcripts (768 ms), and the longest
    /// utterance that still gets them: each one transcribes it from the start.
    static let partialStep = 3 * VoiceAudio.chunk
    static let maxPartialSamples = 15 * VoiceAudio.sampleRate
    static let controlTailSamples = 3 * VoiceAudio.sampleRate

    private enum Input: Sendable { case samples([Float]), released, commit, resetDetector }

    private enum PreviewIntent {
        case shortcut(text: String, candidate: String, held: Bool)
        case speech(text: String, normalized: String, stablePrefix: String, plan: Bool, gate: Bool)
    }

    private struct Utterance {
        let id: Int
        let deliberate: Bool
        var app: BoundApp?
        let previewEpoch: Int
        var focused: Task<FocusedElement, Never>
        var previewFocus: FocusedElement?
        var pendingPreview: PreviewIntent?
        var previewEnded = false
        var ax: Task<AXResult?, Never>
        var samples: [Float]
        /// How many of `samples` the last partial transcript had.
        var partialSamples = 0
        var fullAudioReading: Task<String?, Never>?
        /// Most recent partial transcript for this utterance, for adaptive endpointing.
        var latestPartial: String?
        var latestPartialSamples = 0
        var confidentPreview: String?
        var sentPrediction: String?
        var sentStablePrefix: String?
        var wakeCandidate: String?
        var wakeAddressed = false
        var sentWakeShortcut: String?
        var invalidatedShortcut = false
        /// The silence that ended it, seconds; nil when a key did.
        var pause: Double?
        var ended: ContinuousClock.Instant?
    }

    private let source: any VoiceAudioSource
    private let loader: VoiceModelLoader
    private let modelsFolder: URL
    private let requestMicrophone: @Sendable () async -> Bool
    private var models: VoiceModels?
    private var loading: Task<Void, Never>?
    private var input: AsyncStream<Input>.Continuation?
    private var inputCheck: Task<Void, Never>?
    private var lastBuffer: ContinuousClock.Instant?
    private var receivedSignal = false
    @Published public private(set) var awaitingMicrophonePermission = false
    /// A system permission prompt can outlive the hold that requested it.
    /// Only the current intent can use the result; a fresh hold can join
    /// the same pending prompt without asking again.
    private var requestedMicrophoneSession: Int?
    private var permittedMicrophoneSession: Int?
    /// Identifies one microphone session; work from an older one is dropped.
    private var session = 0
    private var pending: [Float] = []
    private var pendingOffset = 0
    private var preRoll: [Float] = []
    private var utterance: Utterance?
    private var utteranceCount = 0
    /// The partial transcription in flight; there is never a second one.
    private var partial: Task<Void, Never>?
    private var partialUtterance: Int?
    private struct RecognizedSpeech: Sendable {
        let text: String
        let stt: Duration
    }
    /// Serialize model use, but keep AX out of that lane. Ordinary delivery
    /// stays ordered even if a newer local Stop can be recognized first.
    private var lastRecognition: Task<RecognizedSpeech?, Never>?
    private var lastDelivery: Task<Void, Never>?
    private var recognizing = 0
    private var transcribing = 0
    /// Bumped by `cancel`: transcripts still in the works are dropped.
    private var cancelEpoch = 0

    public init(version: VoiceModelVersion = .unified, source: any VoiceAudioSource = MicrophoneSource(),
                modelsFolder: URL = ParakeetVoiceEngine.defaultModelsFolder,
                loader: @escaping VoiceModelLoader = FluidVoice.load,
                requestMicrophone: @escaping @Sendable () async -> Bool = { await Permissions.requestMicrophoneAccess() }) {
        self.version = version
        self.source = source
        self.modelsFolder = modelsFolder
        self.loader = loader
        self.requestMicrophone = requestMicrophone
    }

    /// ~/Library/Application Support/Skydrift/models
    nonisolated public static var defaultModelsFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Skydrift/models", isDirectory: true)
    }

    // MARK: - Models

    /// True when a download of this version was at least begun.
    nonisolated public static func onDisk(_ version: VoiceModelVersion, in folder: URL = defaultModelsFolder) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(version.modelEntry).path)
    }

    /// Download and load in the background; returns at once. Calling it again
    /// after a failure retries, and resumes a partial download.
    public func prepareModels() {
        guard models == nil, loading == nil else { return }
        modelState = .downloading(0)
        refreshState()
        let version = version
        let (loader, folder) = (loader, modelsFolder)
        loading = Task { [weak self] in
            let result: Result<VoiceModels, Error>
            do {
                result = .success(try await loader(version, folder) { p in
                    Task { @MainActor in self?.downloadProgress(p, version: version) }
                })
            } catch {
                result = .failure(error)
            }
            guard let self, !Task.isCancelled, self.version == version else { return }
            self.loading = nil
            switch result {
            case .success(let m):
                self.models = m
                self.modelState = .ready
                self.openMicrophone()
            case .failure(let e):
                self.permittedMicrophoneSession = nil
                self.modelState = .failed(e.localizedDescription)
                self.isOn = false
            }
            self.refreshState()
        }
    }

    private func downloadProgress(_ p: Double, version: VoiceModelVersion) {
        guard version == self.version, case .downloading(let now) = modelState, p > now else { return }
        modelState = .downloading(min(1, p))
    }

    // MARK: - The button

    public func toggle() { isOn ? turnOff() : turnOn() }

    /// Starts listening after microphone permission and any required model preparation.
    public func turnOn() {
        guard !isOn else { return }
        isOn = true
        refreshState()
        authorizeMicrophone()
    }

    /// Microphone off. A sentence already finished is still transcribed; one
    /// cut off in the middle is dropped.
    public func turnOff() {
        isOn = false
        closeMicrophone()
    }

    /// Stop everything, including transcripts in the works (Esc twice).
    public func cancel() {
        invalidateFinalDelivery()
        turnOff()
    }

    private func invalidateFinalDelivery() {
        cancelEpoch += 1
        // A canceled request's AX result can still return, but does not own
        // the new request's delivery queue or keep the pill transcribing.
        lastDelivery = nil
        transcribing = 0
    }

    /// Discard the in-progress utterance (Esc while talking) while keeping the
    /// microphone on and ready for the next sentence.
    public func discardCurrentUtterance() {
        guard let u = utterance else { return }
        note(u, "discarded")
        utterance = nil
        if u.sentPrediction != nil || u.sentWakeShortcut != nil { onSpeechPreviewCancelled?() }
        u.ax.cancel()
        u.focused.cancel()
        partial?.cancel()
        partial = nil
        partialUtterance = nil
        clearPending()
        preRoll = []
        input?.yield(.resetDetector)
        onLevel?(0)
        refreshState()
    }

    /// Send the in-progress utterance immediately (Return or ↑ button) without
    /// waiting out the silence pause.
    public func commitCurrentUtterance() {
        guard utterance != nil else { return }
        utterance?.previewEnded = true
        utterance?.pendingPreview = nil
        // Queued behind the samples already captured, so the last word is kept.
        input?.yield(.commit)
    }

    private func clearPending() {
        pending.removeAll()
        pendingOffset = 0
    }

    private func commit() {
        guard utterance != nil else { return }
        if pendingOffset < pending.count {
            utterance?.samples.append(contentsOf: pending[pendingOffset...])
        }
        clearPending()
        preRoll = []
        finishUtterance()
    }

    /// The hotkey went down: toggles hands-free, or starts talking in hold mode.
    public func keyDown() {
        if mode == .handsFree { toggle() } else { turnOn() }
    }

    /// The hotkey went up: ends the utterance in hold mode.
    public func keyUp() {
        guard mode == .holdToTalk, isOn else { return }
        isOn = false
        utterance?.previewEnded = true
        utterance?.pendingPreview = nil
        // Queued behind the samples already captured, so the last word is kept.
        if let input { input.yield(.released) } else { closeMicrophone() }
    }

    // MARK: - Microphone

    private func authorizeMicrophone() {
        guard isOn, input == nil else { return }
        requestedMicrophoneSession = session
        guard !awaitingMicrophonePermission else { return }
        awaitingMicrophonePermission = true
        let request = requestMicrophone
        Task { [weak self] in
            let allowed = await request()
            self?.microphoneAuthorizationFinished(allowed)
        }
    }

    private func microphoneAuthorizationFinished(_ allowed: Bool) {
        awaitingMicrophonePermission = false
        let mine = requestedMicrophoneSession
        requestedMicrophoneSession = nil
        guard isOn, mine == session, input == nil else { return }
        guard allowed else { return fail("Microphone access is off. Allow it in System Settings > Privacy & Security > Microphone.") }
        permittedMicrophoneSession = session
        if models == nil { prepareModels() } else { openMicrophone() }
    }

    private func openMicrophone(retrying: Bool = false) {
        guard isOn, models != nil, input == nil, permittedMicrophoneSession == session else { return }
        permittedMicrophoneSession = nil
        let (stream, continuation) = AsyncStream<Input>.makeStream()
        do {
            try source.start { continuation.yield(.samples($0)) }
        } catch {
            return fail("Microphone unavailable: \(error.localizedDescription)")
        }
        session += 1
        input = continuation
        lastBuffer = nil
        receivedSignal = false
        let mine = session
        inputCheck = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, self.session == mine, self.isOn else { return }
                if let last = self.lastBuffer, ContinuousClock.now - last < .seconds(2), self.receivedSignal { continue }
                let reason = self.lastBuffer == nil ? "no buffers" : self.receivedSignal ? "stream stopped" : "digital silence"
                self.onNote?("microphone input lost: " + reason)
                // Never join audio across an interruption or submit a clipped command.
                let canRetry = !retrying && self.utterance == nil && self.mode == .handsFree
                self.closeMicrophone()
                if canRetry {
                    self.permittedMicrophoneSession = self.session
                    self.openMicrophone(retrying: true)
                } else {
                    self.fail("No microphone signal. Check the input device and mute setting, then try again.")
                }
                return
            }
        }
        if mode == .holdToTalk { beginUtterance() }
        refreshState()
        Task { [weak self] in
            await self?.models?.detector.reset()
            for await item in stream {
                guard let self, self.session == mine else { return }
                switch item {
                case .samples(let s): await self.ingest(s, session: mine)
                case .released: self.released()
                case .commit:
                    self.commit()
                    await self.models?.detector.reset()
                case .resetDetector: await self.models?.detector.reset()
                }
            }
        }
    }

    private func fail(_ why: String) {
        isOn = false
        refreshState()
        onError?(why)
    }

    private func closeMicrophone() {
        inputCheck?.cancel()
        inputCheck = nil
        requestedMicrophoneSession = nil
        permittedMicrophoneSession = nil
        if let input {
            source.stop()
            input.finish()
            self.input = nil
        }
        session += 1
        clearPending()
        preRoll = []
        if let utterance { note(utterance, "cancelled microphone closed") }
        utterance?.ax.cancel()
        if utterance?.sentPrediction != nil || utterance?.sentWakeShortcut != nil { onSpeechPreviewCancelled?() }
        utterance = nil
        onLevel?(0)
        refreshState()
    }

    private func refreshState() {
        let next: State
        if utterance != nil { next = .hearing }
        else if transcribing > 0 { next = .transcribing }
        else if !isOn { next = .off }
        else { next = input == nil ? .preparing : .listening }
        if next != state { state = next }
    }

    // MARK: - Speech

    private func ingest(_ samples: [Float], session mine: Int) async {
        if !samples.isEmpty {
            lastBuffer = .now
            if !receivedSignal && samples.contains(where: { $0 != 0 }) {
                receivedSignal = true
                onNote?("microphone received a signal")
            }
        }
        onLevel?(AudioLevel.level(samples))
        if mode == .holdToTalk {
            guard let count = utterance?.samples.count else { return }
            if samples.count > Self.maxSamples - count {
                // A stuck key should not retain unbounded audio or submit
                // a clipped instruction without the user's release.
                discardCurrentUtterance()
                cancel()
                onError?("Hold to Talk reached one minute. Press again for a new request.")
                return
            }
            utterance?.samples += samples
            transcribePartial()
            return
        }
        if pendingOffset == pending.count {
            pending.removeAll(keepingCapacity: true)
            pendingOffset = 0
        }
        pending.append(contentsOf: samples)
        while pending.count - pendingOffset >= VoiceAudio.chunk, let detector = models?.detector {
            let end = pendingOffset + VoiceAudio.chunk
            let chunk = Array(pending[pendingOffset..<end])
            pendingOffset = end
            if pendingOffset == pending.count {
                pending.removeAll(keepingCapacity: true)
                pendingOffset = 0
            } else if pendingOffset >= max(VoiceAudio.chunk * 4, pending.count / 2) {
                pending.removeFirst(pendingOffset)
                pendingOffset = 0
            }
            // A stale "scroll down" must not cut off a longer instruction if
            // recognition is behind or partial transcription has stopped.
            let current = utterance?.latestPartialSamples == utterance?.samples.count
            let currentPause = AdaptivePause.seconds(for: utterance?.latestPartial, base: endOfSpeechPause,
                                                     quickCommand: current ? quickCommandPause : nil)
            let event: SpeechEvent?
            do {
                event = try await detector.process(chunk, pause: currentPause)
            } catch {
                if session == mine { onError?("Speech detection failed: \(error.localizedDescription)") }
                continue
            }
            guard session == mine else { return }  // turned off meanwhile
            handle(event, chunk: chunk, pause: currentPause)
            transcribePartial()
            if let u = utterance, u.samples.count >= Self.maxSamples {
                finishUtterance()
                await detector.reset()
                guard session == mine else { return }
            }
        }
    }

    private func handle(_ event: SpeechEvent?, chunk: [Float], pause: Double) {
        if event == .started, utterance == nil {
            beginUtterance()
        }
        utterance?.samples += chunk
        if event == .ended {
            utterance?.pause = pause
            finishUtterance()
        }
        preRoll = chunk
    }

    private func beginUtterance() {
        let app = boundApp()
        let focusedElement = focusedElement
        let focused = Task.detached {
            guard let app else { return FocusedElement.none }
            return await focusedElement(app.pid)
        }
        let prefetchAX = prefetchAX
        utteranceCount += 1
        // Detection lags the first sound, so the chunk before it is kept too.
        let (id, mine, epoch) = (utteranceCount, session, cancelEpoch)
        onNote?("voice id=\(id) start mode=\(mode.rawValue)")
        utterance = Utterance(id: id, deliberate: mode == .holdToTalk, app: app, previewEpoch: epoch, focused: focused,
                              ax: Task { await prefetchAX?(app) }, samples: preRoll)
        // AX can outlast several chunks. Await it outside the recognizer's
        // sole partial slot; local Stop must never wait for AX.
        Task { [weak self] in
            let focus = await focused.value
            guard let self, self.canPreview(id: id, session: mine, epoch: epoch) else { return }
            self.utterance?.previewFocus = focus
            self.deliverPreview(id: id, session: mine, epoch: epoch)
        }
        onSpeechStarted?(app)
        refreshState()
    }

    /// Show what was said so far, unless the model is busy. Keep a small local
    /// Stop-only sample after the display/preview limit, never a planner preview.
    private func transcribePartial() {
        guard partial == nil, recognizing == 0, let models, let u = utterance else { return }
        let controlOnly = transcribing > 0  // an older final is still awaiting context
        if controlOnly && !interruptibleWorkActive() { return }
        let rollingControl = u.samples.count > Self.maxPartialSamples
        if rollingControl && (onAddressedControlPartial == nil || !interruptibleWorkActive()) { return }
        let usesMLX = version == .parakeetMLX
        let wakeEnabled = !u.deliberate && onWakeShortcutPreview != nil && wakeShortcutsAvailable()
        let heldEnabled = u.deliberate && onHeldShortcutPreview != nil && heldShortcutsAvailable()
        let checkStop = onControlPartial != nil && interruptibleWorkActive()
        let speechPreviewEnabled = u.deliberate && usesMLX && onSpeechPreview != nil && speechPreviewsAvailable()
        // Only sample the opening seconds solely for quick commands.
        let checkQuickCommand = !u.deliberate && quickCommandPause != nil && u.samples.count <= 4 * VoiceAudio.sampleRate
        guard checkQuickCommand || rollingControl || onPartial != nil || checkStop || wakeEnabled || heldEnabled ||
                speechPreviewEnabled else { return }
        // Keep the normal cadence for ambient speech. Once a wake phrase is
        // visible, sample each audio chunk to confirm the command sooner.
        let urgent = rollingControl || usesMLX || heldEnabled || checkStop || (wakeEnabled && u.wakeAddressed)
        let step = urgent ? VoiceAudio.chunk : Self.partialStep
        guard u.samples.count - u.partialSamples >= step else { return }
        utterance?.partialSamples = u.samples.count
        let (mine, epoch) = (session, cancelEpoch)
        let samples = rollingControl ? Array(u.samples.suffix(Self.controlTailSamples)) : u.samples
        partialUtterance = u.id
        let started = ContinuousClock.now
        let reading = Task { [weak self] () -> String? in
            do {
                return try await models.transcriber.transcribe(samples).trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                self?.note(u, "preview failed")
                return nil
            }
        }
        utterance?.fullAudioReading = usesMLX && !rollingControl ? reading : nil
        partial = Task { [weak self] in
            let text = await reading.value
            guard let self else { return }
            defer {
                if self.partialUtterance == u.id {
                    self.partial = nil
                    self.partialUtterance = nil
                    // A stop may have arrived while recognition held the only slot.
                    if self.utterance?.id == u.id, self.session == mine, self.cancelEpoch == epoch,
                       !Task.isCancelled, self.interruptibleWorkActive() {
                        self.transcribePartial()
                    }
                }
            }
            // The user finished, went on to another sentence or turned it off meanwhile.
            guard self.utterance?.id == u.id, self.session == mine, self.cancelEpoch == epoch, !Task.isCancelled else { return }
            // Every newer reading replaces or clears an undispatched intent,
            // even a failed/empty reading or local control.
            self.utterance?.pendingPreview = nil
            guard let text, !text.isEmpty else { return }
            if rollingControl {
                if !Task.isCancelled && self.interruptibleWorkActive() { self.onAddressedControlPartial?(text) }
                return
            }
            let previousWords = self.utterance?.confidentPreview?.split(whereSeparator: \.isWhitespace) ?? []
            if usesMLX {
                // Require two matching readings before treating a partial as stable.
                let stable = self.utterance?.confidentPreview == text
                self.utterance?.latestPartial = stable ? text : nil
                self.utterance?.confidentPreview = text
            } else {
                self.utterance?.latestPartial = text
                self.utterance?.confidentPreview = nil
            }
            self.utterance?.latestPartialSamples = samples.count
            if self.onControlPartial?(text) == true || controlOnly { return }
            if self.utterance?.previewEnded == false {
                self.note(u, "preview stt_ms=\(Self.milliseconds(.now - started)) stable=\(self.utterance?.latestPartial != nil)")
                self.onPartial?(text)
            }
            // A callback can synchronously clear this utterance.
            guard self.canPreview(id: u.id, session: mine, epoch: epoch), !Task.isCancelled else { return }
            if wakeEnabled || heldEnabled {
                let candidate = WakeShortcutSpeech.candidate(text, deliberate: heldEnabled) {
                    AppCatalog.voiceAppTarget($0, in: AppCatalog.installed())
                }
                let repeatCandidate = candidate != nil && self.utterance?.wakeCandidate == candidate
                self.utterance?.wakeAddressed = WakeShortcutSpeech.isAddressed(text)
                self.utterance?.wakeCandidate = candidate
                if let sent = self.utterance?.sentWakeShortcut {
                    if candidate != sent,
                       !WakeShortcutSpeech.extends(sent, with: text, deliberate: heldEnabled),
                       self.utterance?.invalidatedShortcut != true {
                        self.utterance?.invalidatedShortcut = true
                        self.onShortcutPreviewInvalidated?(u.id, heldEnabled, u.app)
                    }
                    // Final speech owns any follow-up. Never also start a
                    // speculative planner for an utterance with an early action.
                    return
                }
                if let candidate, repeatCandidate {
                    self.utterance?.pendingPreview = .shortcut(text: text, candidate: candidate, held: heldEnabled)
                    self.deliverPreview(id: u.id, session: mine, epoch: epoch)
                }
                if candidate != nil { return }
            }
            let sentPrediction = self.utterance?.sentPrediction
            // Start on the first usable result. Revise after two matching
            // readings, so changing words don't restart inference on every chunk.
            let eligible = usesMLX
                && (sentPrediction == nil || self.utterance?.latestPartial == text)
            let words = text.split(whereSeparator: \.isWhitespace)
            let stablePrefix = zip(previousWords, words).prefix { $0.0 == $0.1 }.map { $0.1 }.joined(separator: " ")
            let canPlan = words.count >= 2 && eligible && sentPrediction != text
            let canGate = self.utterance?.confidentPreview == text && !stablePrefix.isEmpty
                && self.utterance?.sentStablePrefix != stablePrefix
            if u.deliberate, canPlan || canGate {
                self.utterance?.pendingPreview = .speech(text: text, normalized: words.joined(separator: " "),
                                                         stablePrefix: stablePrefix, plan: canPlan, gate: canGate)
                self.deliverPreview(id: u.id, session: mine, epoch: epoch)
            }
        }
    }

    private func canPreview(id: Int, session mine: Int, epoch: Int) -> Bool {
        guard let u = utterance else { return false }
        return u.id == id && session == mine && cancelEpoch == epoch && u.previewEpoch == epoch && !u.previewEnded
    }

    private func deliverPreview(id: Int, session mine: Int, epoch: Int) {
        guard canPreview(id: id, session: mine, epoch: epoch), let u = utterance,
              let focus = u.previewFocus, let intent = u.pendingPreview else { return }
        utterance?.pendingPreview = nil
        guard focus.role != "AXSecureTextField", boundApp()?.pid == u.app?.pid else { return }
        switch intent {
        case let .shortcut(text, candidate, held):
            guard !focus.isTextField, !focus.isAddressBar, focus.selectedText?.isEmpty != false,
                  u.wakeCandidate == candidate, u.sentWakeShortcut == nil,
                  (held ? heldShortcutsAvailable() : wakeShortcutsAvailable()) else { return }
            let callback = held ? onHeldShortcutPreview : onWakeShortcutPreview
            if callback?(text, u.app, focus, id) == true, canPreview(id: id, session: mine, epoch: epoch) {
                utterance?.sentWakeShortcut = candidate
            }
        case let .speech(text, normalized, stablePrefix, plan, gate):
            guard u.sentWakeShortcut == nil, let onSpeechPreview else { return }
            if plan { utterance?.sentPrediction = text }
            if gate { utterance?.sentStablePrefix = stablePrefix }
            onSpeechPreview(normalized, u.app, stablePrefix, !plan, focus)
        }
    }

    private func released() {
        finishUtterance()
        if isOn { beginUtterance() } else { closeMicrophone() }  // pressed again already, or done
    }

    private func finishUtterance() {
        guard var u = utterance else { return }
        utterance = nil
        u.ended = .now
        note(u, "end pause_ms=\(Int(((u.pause ?? 0) * 1000).rounded()))")
        defer { refreshState() }
        guard u.samples.count >= Self.minSamples, let models else {
            onNote?("dropped a sound of \(Self.milliseconds(u.samples)) ms: too short")
            return u.ax.cancel()
        }
        let (previousRecognition, previousDelivery, partial, epoch) = (lastRecognition, lastDelivery, partial, cancelEpoch)
        recognizing += 1
        transcribing += 1
        let recognition = Task<RecognizedSpeech?, Never> { [weak self, u] in
            _ = await previousRecognition?.value
            await partial?.value  // no new partial starts while recognition is queued
            guard let self else { return nil }
            defer {
                self.recognizing -= 1
                if self.recognizing == 0 { self.lastRecognition = nil }
            }
            return await self.recognize(u, with: models, epoch: epoch)
        }
        lastRecognition = recognition
        lastDelivery = Task { [weak self, u] in
            let words = await recognition.value
            await previousDelivery?.value
            guard let self else { return }
            defer {
                if epoch == self.cancelEpoch {
                    self.transcribing -= 1
                    if self.transcribing == 0 { self.lastDelivery = nil }
                    self.refreshState()
                }
            }
            if let words { await self.deliver(words, for: u, epoch: epoch) }
        }
    }

    private func recognize(_ u: Utterance, with models: VoiceModels, epoch: Int) async -> RecognizedSpeech? {
        guard epoch == cancelEpoch else { note(u, "cancelled before it was transcribed"); return nil }
        let text: String
        let asked = ContinuousClock.now
        // Audio only appends within one utterance. Even one more sample requires a fresh decode.
        if u.partialSamples == u.samples.count, let words = await u.fullAudioReading?.value, !words.isEmpty {
            note(u, "final source=preview")
            text = words
        } else {
            note(u, "final source=decode")
            do {
                text = try await models.transcriber.transcribe(u.samples).trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                note(u, "final failed")
                if epoch == cancelEpoch { onError?("Transcription failed: \(error.localizedDescription)") }
                return nil
            }
        }
        let stt = ContinuousClock.now - asked
        guard !text.isEmpty else { note(u, "no words recognized"); return nil }
        // An older final must not terminate a newer utterance. A current Stop
        // does not need the old or new AX lookup, even without a usable partial.
        if epoch == cancelEpoch, utteranceCount == u.id, onFinalControl?(text) == true { return nil }
        return RecognizedSpeech(text: text, stt: stt)
    }

    private func deliver(_ speech: RecognizedSpeech, for u: Utterance, epoch: Int) async {
        guard epoch == cancelEpoch else { return note(u, "cancelled after it was transcribed") }
        var context = VoiceContext(app: u.app, focused: await u.focused.value, deliberate: u.deliberate, utteranceID: u.id)
        let ax = await u.ax.value
        guard epoch == cancelEpoch else { return note(u, "cancelled after it was transcribed") }
        context.heard = HeardTiming(speechMS: Self.milliseconds(u.samples), pauseMS: u.pause.map { Int(($0 * 1000).rounded()) },
                                    waitMS: Self.milliseconds(u.ended.map { .now - $0 } ?? speech.stt),
                                    sttMS: Self.milliseconds(speech.stt))
        note(u, "delivery stt_ms=\(Self.milliseconds(speech.stt)) wait_ms=\(context.heard?.wait_ms ?? 0)")
        onTranscript?(speech.text, context, ax)
    }

    private func note(_ u: Utterance, _ what: String) {
        onNote?("voice id=\(u.id) audio_ms=\(Self.milliseconds(u.samples)) \(what)")
    }

    private static func milliseconds(_ samples: [Float]) -> Int { samples.count * 1000 / VoiceAudio.sampleRate }
    private static func milliseconds(_ d: Duration) -> Int { Int((d / .milliseconds(1)).rounded()) }
}


/// Match this narrow grammar on the Mac so ordinary conversations are never
/// sent as wake previews. The brain independently rechecks the exact request.
enum WakeShortcutSpeech {
    private static let wakeRegex = compile(#"(?i)^\s*(?:hey|hi|okay|ok)[,\s]+(?:open\s*sky\s*(?:diver|drive)|skydrift)\b[,\s:—–-]*"#)
    private static let commandRegex = compile(#"(?i)^(?:(?:open|go\s+to|launch|switch\s+to)\s+(?:(?:my|the)\s+)?(?:calculator|calendar|finder|notes|textedit)|scroll\s+(?:up|down))[.!?]*$"#)
    private static let appPrefixRegex = compile(#"(?i)^(?:open|go to|launch|switch to) (?:(?:my|the) )?"#)
    private static let connectorRegex = compile(#"(?i)(?:\s+|\s*[,;.]\s*)(?:and then|then)\b"#)
    private static let trailingPunctuation = CharacterSet(charactersIn: ".!?")

    private static func compile(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    private static func firstMatchRange(_ regex: NSRegularExpression, in text: String) -> Range<String.Index>? {
        let range = NSRange(location: 0, length: text.utf16.count)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        return Range(match.range, in: text)
    }

    static func isAddressed(_ text: String) -> Bool {
        firstMatchRange(wakeRegex, in: text) != nil
    }

    fileprivate static func speechBody(_ text: String, deliberate: Bool) -> String? {
        if let wake = firstMatchRange(wakeRegex, in: text) {
            return text[wake.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return deliberate ? text.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    private static func appTarget(fromBody rest: String) -> String? {
        let body = rest.trimmingCharacters(in: trailingPunctuation)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let match = firstMatchRange(appPrefixRegex, in: body) else { return nil }
        let name = String(body[match.upperBound...])
        return AppName.isSafe(name) ? name : nil
    }

    static func appTarget(_ text: String) -> String? {
        guard let rest = speechBody(text, deliberate: true) else { return nil }
        return appTarget(fromBody: rest)
    }

    static func candidate(_ text: String, deliberate: Bool = false,
                          resolveApp: ((String) -> String?)? = nil) -> String? {
        guard let rest = speechBody(text, deliberate: deliberate) else { return nil }
        if deliberate, let resolveApp, let target = appTarget(fromBody: rest) {
            guard resolveApp(target) != nil else { return nil }
        } else {
            guard firstMatchRange(commandRegex, in: rest) != nil else { return nil }
        }
        return rest.trimmingCharacters(in: trailingPunctuation).lowercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func extends(_ command: String, with text: String, deliberate: Bool) -> Bool {
        guard let rest = speechBody(text, deliberate: deliberate),
              let prefix = rest.range(of: command, options: [.anchored, .caseInsensitive]) else { return false }
        let tail = NSRange(prefix.upperBound..., in: rest)
        return connectorRegex.firstMatch(in: rest, options: .anchored, range: tail) != nil
    }
}
