import AppKit
import Foundation
import SkydriftCore

public struct SessionConfig {
    public var brainURL = URL(string: Skydrift.defaultBrainURL)!
    /// Bearer token of a brain this app started (`BrainProcess.connection`).
    public var brainToken: String?
    public var mode: InputMode = .dryRun
    public var driveConsent = false
    public var targetApp: String?
    public var capture = CaptureOptions()
    public var captureEnabled = true
    public var requiresAppPlannerPolicy = false
    /// true approves every question unseen: the user turned approvals off.
    /// Otherwise the overlay asks, and without one (skydrift-client) this answers.
    public var autoConfirm: Bool? = nil
    public var staleMs: Double = 1500
    /// Fly the companion to each target. The command never waits for it.
    public var flyBeforeActing = true
    /// How the real pointer travels in drive mode.
    public var mouseSpeed = MouseSpeed.fast
    /// Stop a running command when the user touches the mouse or keyboard.
    /// nil = by mode: on for drive and dry-run, off for background (the user
    /// keeps working while Skydrift acts inside another app; Esc twice still
    /// stops everything).
    public var interruptOnUserInput: Bool? = nil
    public var interruptsOnInput: Bool { interruptOnUserInput ?? (mode != .background) }
    /// Live mode: play the agent's voice (brain -> client PCM). Off for skydrift-client.
    public var speakLive = false
    /// Watch for the user touching the mouse or keyboard. The app turns this
    /// off until Accessibility is granted, because macOS would prompt for it.
    public var watchUserInput = true
    public init() {}
}

/// What the UI (or skydrift-client) hears about. All callbacks run on the main queue.
public struct SessionEvents {
    public var log: (String) -> Void = { _ in }
    public var connected: (SessionCreated) -> Void = { _ in }
    public var disconnected: (String) -> Void = { _ in }
    public var label: (LabelUpdated) -> Void = { _ in }
    public var task: (TaskUpdated) -> Void = { _ in }
    public var clock: (ClockReport) -> Void = { _ in }
    public var say: (String) -> Void = { _ in }
    public var error: (ErrorEvent) -> Void = { _ in }
    public var commandDone: (WireCommand, ExecOutcome) -> Void = { _, _ in }
    public var safety: (SafetyEvent, Bool) -> Void = { _, _ in }  // (event, finished)
    public var frame: (CapturedFrame) -> Void = { _ in }
    public var liveState: (LiveState) -> Void = { _ in }
    public var liveTranscript: (LiveTranscript) -> Void = { _ in }
    public var liveActivity: (LiveActivity) -> Void = { _ in }
    public var axQuery: (AXQuery, Int, Double) -> Void = { _, _, _ in }  // (query, elements, ms)
    /// `auth.chatgpt.status` and `auth.chatgpt.login` answers: (event type, data).
    public var auth: (String, JSONValue) -> Void = { _, _ in }
    /// Esc twice or Stop: everything stopped, the microphone included.
    public var stopped: () -> Void = {}
    public init() {}
}

/// The client half of PROTOCOL.md: streams frames up, runs commands down,
/// acknowledges every line, NACKs on user input, releases held input on stop.
public final class ClientSession {
    public let config: SessionConfig
    public var events = SessionEvents()
    public let clock = SessionClock()
    public let executor: Executor
    public let connection: BrainConnection
    public let overlay: OverlayController?
    public private(set) var sessionID: String?
    var supportsSpeechPreviews = false
    var supportsSpeechGate = false
    public private(set) var supportsWakeShortcutPreview = false
    public private(set) var supportsHeldShortcutPreview = false
    var supportsStopBarrier = false
    var supportsVoiceCorrectionShortcut = false
    var stopBarrier = StopBarrier()
    private var queuedAfterStop: DeferredAfterStop?
    private var queuedAfterStopID: UUID?
    private enum DeferredAfterStop {
        case text(String, BoundApp?)
        case voice(String, VoiceContext)
        case correction(UUID)
    }
    public private(set) var busy = false
    public private(set) var stopped = false
    var capturer: ScreenCapturer?
    var tap: UserInputTap?
    var history: FrameHistory
    var frames: [UInt32: Mapping] = [:]
    var latest: Mapping?
    /// Number of the last frame sent. One counter for the whole session: a new
    /// capturer must not start over, or the brain drops its frames as old.
    private var frameSeq: UInt32 = 0
    /// The label the brain set last: whether a task runs.
    private var label: String?
    // A delayed completion review republishes a prior task as done. Only the
    // matching active -> done transition may change the current overlay.
    private var activeTaskID: String?
    /// The app of words said while a task ran, until the brain judged them.
    var nextApp: (app: BoundApp, until: Double)?
    /// The brain answers well within this; a later "Paused" has another cause.
    static let judgingTime = 4.0
    /// A task or a command runs, or waits for an answer.
    public var working: Bool { !stopped && (busy || !Self.isIdle(label)) }
    /// A deliberate interruption can pause the brain before a partial says "stop".
    var voiceInterruptedRun = false
    var deliberateSpeech: (id: Int, app: BoundApp)?
    var spokenCorrection: ProtectedSpokenCorrection?
    var voicePreviewDispatched = false
    public var hasVoiceInterruptibleWork: Bool {
        !stopped && (working || voiceInterruptedRun || voicePreviewDispatched || overlay?.model.confirm != nil)
    }
    private static func isIdle(_ label: String?) -> Bool {
        label == nil || label == AgentLabel.listening.rawValue || label == AgentLabel.paused.rawValue
    }
    private let simulation = Executor(mode: .dryRun)
    private var generation = UUID()

    func backend(for command: WireCommand) -> Executor? {
        guard !stopped else { return nil }
        if command.mode == InputMode.dryRun.rawValue { return simulation }
        guard command.mode == config.mode.rawValue,
              config.mode != .drive || config.driveConsent else { return nil }
        return executor
    }

    var queue: [WireCommand] = []
    var inFlight: WireCommand?
    let work = DispatchQueue(label: "skydrift.exec")
    let axWork = DispatchQueue(label: "skydrift.ax")
    public private(set) var live: LiveState?
    lazy var voice = VoicePlayer()
    var lastState: ClientState?
    /// The user's standing wishes, sent with `client.state`.
    public var customInstructions = "" { didSet { if customInstructions != oldValue { lastState = nil } } }
    private var _customWords: [String: String] = [:]
    private var clearedCustomWords = false
    /// Word replacements for speech corrections, sent with `client.state`.
    public var customWords: [String: String] {
        get { _customWords }
        set {
            let sanitized = CustomWords.sanitize(newValue)
            guard sanitized != _customWords else { return }
            let hadWords = !_customWords.isEmpty
            _customWords = sanitized
            if hadWords && sanitized.isEmpty { clearedCustomWords = true }
            if !sanitized.isEmpty { clearedCustomWords = false }
            lastState = nil
        }
    }
    private var lastCaptureWasSnapshot = false
    private var captureSends = LatestCaptureQueue<CapturedFrame>()
    private var captureSendEpoch = UUID()

    var stateTimer: Timer?

    public init(config: SessionConfig, overlay: OverlayController? = nil) {
        self.config = config
        self.overlay = overlay
        executor = Executor(mode: config.mode, targetApp: config.targetApp, clock: clock)
        connection = BrainConnection(url: config.brainURL, token: config.brainToken)
        history = FrameHistory(staleMs: config.staleMs)
        executor.mouseSpeed = config.mouseSpeed
        executor.onHighlight = { [weak self] mark, shape in DispatchQueue.main.async { self?.show(mark, shape) } }
        overlay?.model.dropMarks()  // those of an earlier session: nothing moves them now
        overlay?.model.onMarks = { [weak follower] in follower?.keep($0) }
        follower.onMove = { [weak overlay] in overlay?.model.moveMark($0, to: $1) }
        if let overlay { executor.yieldOwnControls = { [weak overlay] in overlay?.yieldToAgentClick() ?? false } }
    }

    // MARK: - Lifecycle

    public func start() {
        KeyboardLayout.shared.startObserving()  // before any command needs a key code
        connection.onOpen = { [weak self] in self?.opened() }
        connection.onIncoming = { [weak self] in self?.handle($0) }
        connection.onMedia = { [weak self] m in
            guard let self, m.kind == .voice, self.config.speakLive, !self.stopped else { return }
            self.voice.play(m.payload)
        }
        connection.onClose = { [weak self] why in
            self?.events.disconnected(why)
            self?.close()
        }
        // Connect only after the takeover tap is installed in drive mode.
        let t = UserInputTap(clock: clock)
        let interrupts = config.interruptsOnInput
        t.agentBusy = { [weak self] in
            guard let self, interrupts else { return false }
            return self.busy || !self.executor.held.isEmpty
        }
        t.planning = { [weak self] in interrupts && self?.working == true }
        t.onDecision = { [weak self] d, input in
            guard d == .killAll || self?.isTakeover(input) == true else { return }
            DispatchQueue.main.async { self?.userInput(d) }
        }
        if !config.watchUserInput {
            events.log("input tap off; user takeover detection is off")
        } else if !t.start() {
            if config.mode == .drive {
                events.disconnected("Drive requires Input Monitoring")
                return
            }
            events.log("input tap unavailable; user takeover detection is off")
        }
        tap = t
        connection.connect()
        overlay?.model.onStop = { [weak self] in self?.userStop() }
        overlay?.model.onConfirm = { [weak self] id, ok in
            guard let self else { return }
            let approved = self.canApproveConfirmation(ok)
            if !approved { self.executor.discardDraft(id: id) }
            self.send(EventType.confirmReply, ConfirmReply(confirmID: id, approved: approved))
        }
        installCrashRelease()
    }

    func canApproveConfirmation(_ approved: Bool) -> Bool {
        approved && !stopped && stopBarrier.pendingID == nil
    }

    public func close() {
        let droppedCorrection = spokenCorrection != nil
        spokenCorrection = nil
        deliberateSpeech = nil
        if droppedCorrection { stopVoice?() }
        stopped = true
        queuedAfterStop = nil
        queuedAfterStopID = nil
        captureSends.reset()
        captureSendEpoch = UUID()
        connection.onIncoming = nil
        connection.onEvent = nil
        connection.onOpen = nil
        connection.onClose = nil
        halt(nack: nil)
        appObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        appObservers.removeAll()
        stopWatchingDisplays()
        capturing = true  // no more retries
        capturer?.stop()
        executor.latestFrame.clear()
        tap?.stop()
        stateTimer?.invalidate()
        connection.close()
        overlay?.model.endActivity()
        if droppedCorrection { overlay?.model.showError("Stopped. Repeat the new request.") }
    }

    /// Our own controls are how the user talks to the agent: typing in the
    /// popover, or pointing at the pill, is no takeover.
    private func isTakeover(_ input: ObservedInput) -> Bool {
        // A question waits for the user, who has to reach its buttons.
        guard overlay?.model.confirm == nil else { return false }
        let pointer = Displays.pointer
        return Self.isTakeover(input.kind, typingInOwnWindow: NSApp?.keyWindow != nil,
                               overOwnControls: OwnWindows.snapshot().takingClicks.contains { $0.contains(pointer) })
    }

    static func isTakeover(_ kind: ObservedInput.Kind, typingInOwnWindow: Bool, overOwnControls: Bool) -> Bool {
        switch kind {
        case .keyDown, .keyUp, .flagsChanged: return !typingInOwnWindow
        case .mouseDown, .mouseUp, .mouseMove, .mouseDrag, .scroll: return !overOwnControls
        }
    }

    // Only this native sender promises the ordered image and metadata pair.
    // Keep the generic SessionCreate contract compatible with other clients.
    static let sessionCapabilities = Skydrift.capabilities + ["paired_frame_meta", "guarded_draft", "review_snapshot"]

    func opened() {
        spokenCorrection = nil
        deliberateSpeech = nil
        // The action-generation namespace belongs to one brain connection.
        stopBarrier = StopBarrier()
        queuedAfterStop = nil
        queuedAfterStopID = nil
        supportsStopBarrier = false
        supportsVoiceCorrectionShortcut = false
        captureSends.reset()
        captureSendEpoch = UUID()
        let displays = Displays.all().map(Displays.info)
        let create = SessionCreate(displays: displays, mode: config.mode, inputBackend: executor.inputBackend,
                                   targetApp: config.targetApp, capabilities: Self.sessionCapabilities)
        var data = (try? JSONValue.from(create)) ?? [:]
        if case .object(var o) = data {
            o["drive_consent"] = .bool(config.driveConsent)
            o["auto_confirm"] = .bool(config.autoConfirm == true)
            data = .object(o)
        }
        connection.send(Envelope(type: EventType.sessionCreate, ts: clock.now(), data: data))
        events.log("connected to brain, mode \(config.mode.rawValue)")
        if config.requiresAppPlannerPolicy { return }
        startSessionMedia()
    }

    private func startSessionMedia() {
        if config.captureEnabled { startCapture() }
        stateTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.publishState() }
    }

    func startCapture() {
        let c = ScreenCapturer(options: configCapture(), clock: clock) { [weak self] f in
            DispatchQueue.main.async { self?.sendFrame(f) }
        }
        c.onLog = { [weak self] m in DispatchQueue.main.async { self?.events.log(m) } }
        c.onError = { [weak self] e in
            DispatchQueue.main.async {
                self?.events.log(e)
                if e.contains("target app exited") { self?.capturing = false }
            }
        }
        capturer = c
        capturing = true
        Task {
            do { try await c.start() } catch {
                await MainActor.run {
                    self.capturing = false
                    self.events.log("capture failed: \(error.localizedDescription)")
                }
            }
        }
        watchTargetApp()
        watchDisplays()
    }

    // MARK: - Which display to capture

    private var displayObservers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var activation: DispatchWorkItem?
    /// Switching through apps with Cmd-Tab must not start a stream for each.
    static let activationDelay = 0.3

    /// Capture the display `pid` has its front window on (main thread). With a
    /// target app only that app's window counts, whatever `pid` is.
    @discardableResult
    func followDisplay(of pid: pid_t?) -> CGDirectDisplayID {
        // No window to follow: what is captured now stays.
        guard let home = homeDisplay(of: pid) else { return capturer?.captured?.id ?? Displays.main.id }
        capturer?.follow(home)
        return home
    }

    /// The display `followDisplay` would capture; nil when it changes nothing.
    func homeDisplay(of pid: pid_t?) -> CGDirectDisplayID? {
        guard config.targetApp != nil else {
            return Displays.target(window: pid.flatMap(executor.frontWindow), displays: executor.displays()).id
        }
        return capturer?.bound.flatMap { executor.frontWindow($0.pid) }
            .flatMap { DisplayPicker.owner(of: $0, displays: executor.displays()) }?.id
    }

    /// The display the brain should expect frames of; nil without capture.
    var captureDisplay: UInt32? { capturing ? capturer?.captured?.id : nil }

    /// What new screen coordinates belong to: the display capture is moving to, else the newest frame.
    var expectedMapping: Mapping? { capturer?.expectedMapping ?? latest }

    /// `open_app`, `open_url` and `tile` report where their window is now.
    func followResult(_ command: Command, _ out: ExecOutcome) {
        guard out.ok else { return }
        switch command {
        case .openApp, .openURL, .tile:
            if config.targetApp != nil {
                followDisplay(of: nil)
            } else if let id = out.observed["display"].flatMap(UInt32.init) {
                capturer?.follow(id)
                if Self.prefersFreshCapture(command, out) { capturer?.requestFreshFrame(on: id) }
            }
        default: break
        }
    }

    static func prefersFreshCapture(_ command: Command, _ outcome: ExecOutcome) -> Bool {
        guard outcome.ok, outcome.via == "workspace", outcome.observed["window_visible"] == "true" else {
            return false
        }
        switch command {
        case .openApp, .openURL: return true
        default: return false
        }
    }

    /// While a task runs in Background the user works elsewhere, and the
    /// planner keeps its display.
    static func followsActivation(mode: InputMode, label: String?) -> Bool {
        mode == .drive || isIdle(label)
    }

    private func watchDisplays() {
        guard displayObservers.isEmpty else { return }
        func watch(_ center: NotificationCenter, _ name: Notification.Name, _ body: @escaping (Notification) -> Void) {
            displayObservers.append((center, center.addObserver(forName: name, object: nil, queue: .main, using: body)))
        }
        watch(.default, NSApplication.didChangeScreenParametersNotification) { [weak self] _ in self?.screensChanged() }
        guard config.targetApp == nil else { return }
        watch(NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification) { [weak self] _ in
            guard let self, self.capturer?.needsDisplayRecovery == true else { return }
            self.screensChanged()
        }
        watch(NSWorkspace.shared.notificationCenter, NSWorkspace.didActivateApplicationNotification) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.activated(app.processIdentifier)
        }
    }

    private func stopWatchingDisplays() {
        displayObservers.forEach { $0.center.removeObserver($0.token) }
        displayObservers.removeAll()
        activation?.cancel()
    }

    func activated(_ pid: pid_t) {
        if let correction = spokenCorrection, correction.app.pid != pid {
            rejectSpokenCorrection()
        }
        guard pid != executor.ownPID else { return }
        publishState()
        activation?.cancel()
        let follow = DispatchWorkItem { [weak self] in
            guard let self, Self.followsActivation(mode: self.config.mode, label: self.label) else { return }
            self.followDisplay(of: pid)
        }
        activation = follow
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.activationDelay, execute: follow)
    }

    /// The captured display was unplugged, mirrored, moved or resized.
    func screensChanged() {
        guard let capturer else { return }
        let displays = executor.displays()
        guard !displays.isEmpty else { return }
        if !capturing, capturer.stopped, connection.isOpen {
            capturer.stop()
            startCapture()
            return
        }
        guard !capturer.stopped,
              capturer.needsDisplayRecovery || capturer.captured.map({ !displays.contains($0) }) == true
        else { return }
        let pid = config.targetApp != nil ? capturer.bound?.pid : utteranceApp()?.pid
        let id = Displays.target(window: pid.flatMap(executor.frontWindow), displays: displays).id
        events.log("displays changed, capturing display \(id)")
        capturer.follow(id, force: true)
    }

    /// False when target-app capture refused (app not on screen yet) or the
    /// bound process exited.
    var capturing = false
    var appObservers: [NSObjectProtocol] = []

    /// With a target app: when it launches (or relaunches) after the session
    /// started, or the user switches Space, try capture again. Each start()
    /// binds to the new process instance (pid + start time) from scratch.
    func watchTargetApp() {
        guard config.targetApp != nil, appObservers.isEmpty else { return }
        let ws = NSWorkspace.shared.notificationCenter
        let retry: (Notification) -> Void = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let self, self.connection.isOpen, !self.capturing else { return }
                self.capturer?.stop()
                self.events.log("capture: retrying target app")
                self.startCapture()
            }
        }
        appObservers = [
            ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main, using: retry),
            ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: retry),
        ]
    }

    func configCapture() -> CaptureOptions {
        var o = config.capture
        if o.targetApp == nil { o.targetApp = config.targetApp }
        return o
    }

    // MARK: - Outgoing

    func send<T: Encodable>(_ type: String, _ payload: T) {
        guard !config.requiresAppPlannerPolicy || sessionID != nil else { return }
        connection.send(TypedEnvelope(type: type, session: sessionID, ts: clock.now(), data: payload))
    }

    public func resumeInput() {
        guard stopBarrier.pendingID == nil, spokenCorrection == nil else { return }
        stopped = false
        tap?.resetKillSwitch()
    }

    /// Send a typed request. Like a spoken one, it is about the app the user works in.
    public func sendText(_ text: String) { sendText(text, app: utteranceApp()) }

    func sendText(_ text: String, app: BoundApp?) {
        if spokenCorrection != nil {
            rejectSpokenCorrection()
            return
        }
        if let stopID = stopBarrier.pendingID {
            holdAfterStop(.text(text, app), stopID: stopID)
            return
        }
        // What is left of the last request must not land in `app`.
        if busy {
            bargeIn(app: app)
        } else {
            nextApp = nil
            executor.bind(to: app?.pid)
            followDisplay(of: app?.pid)
        }
        resumeInput()
        send(EventType.inputTextAppend, Self.textPayload(text, app: app, display: captureDisplay))
    }

    static func textPayload(_ text: String, app: BoundApp?, display: UInt32? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["text": .string(text)]
        if let app {
            o["app_name"] = .string(app.name)
            o["app_pid"] = .number(Double(app.pid))
        }
        if let display { o["display"] = .number(Double(display)) }
        return .object(o)
    }

    public func sendAudio(_ chunk: Data, seq: UInt32) {
        guard !config.requiresAppPlannerPolicy || (sessionID != nil && live != nil) else { return }
        connection.send(media: MediaFrame(kind: .pcm16, ts: clock.now(), seq: seq, payload: chunk))
    }

    public func endAudio() { connection.send(Envelope(type: EventType.inputAudioEnd, session: sessionID, ts: clock.now(), data: [:])) }

    public func taskAction(_ type: String, id: String) {
        if spokenCorrection != nil { return rejectSpokenCorrection() }
        send(type, ["task_id": id])
    }

    /// Start the always-on live session (voice + screen). Audio then goes to
    /// the live model continuously via `sendAudio`; no `endAudio` needed.
    public func startLive(provider: String? = nil) {
        if spokenCorrection != nil { return rejectSpokenCorrection() }
        stopped = false
        tap?.resetKillSwitch()
        send(EventType.liveStart, LiveStart(provider: provider))
    }

    public func stopLive() {
        send(EventType.liveStop, [String: String]())
        voice.flush()
    }

    func answerAX(_ q: AXQuery) {
        guard !stopped else { return }
        let ticket = generation
        // A session with a target app answers about that target only (the
        // process the capture is bound to); the query's own `app` is ignored.
        let target = config.targetApp ?? q.app
        let bound = config.targetApp != nil ? capturer?.bound : nil
        let mapping = expectedMapping
        let t0 = Date()
        axWork.async { [weak self] in
            let app = AXSearch.app(target: target, bound: bound)
            if let want = q.want {
                let result = AXResult(queryID: q.query_id, app: app?.localizedName, elements: [],
                                      focused: want == "focus" ? app.flatMap { AXSearch.focusedField(pid: $0.processIdentifier) } : nil,
                                      text: want.hasPrefix("text") ? app.flatMap { AXSearch.pageText(pid: $0.processIdentifier, beside: want == "text_beside") } : nil)
                DispatchQueue.main.async {
                    guard let self, !self.stopped, self.generation == ticket else { return }
                    self.send(EventType.axResult, result)
                }
                return
            }
            let snap = AXSearch.snapshot(of: app, mapping: mapping)
            let wins = AXSearch.windowRects(of: app, mapping: mapping)
            DispatchQueue.main.async {
                guard let self, !self.stopped, self.generation == ticket else { return }
                self.send(EventType.axResult, AXResult(queryID: q.query_id, app: snap.app, elements: snap.elements, windows: wins,
                                                          frame: mapping.map { [$0.shotW, $0.shotH] }, truncated: snap.truncated,
                                                          display: mapping?.display.id))
                self.events.axQuery(q, snap.elements.count, Date().timeIntervalSince(t0) * 1000)
            }
        }
    }

    func prepareReviewSnapshot(reviewID: String, reviewDisplay: UInt32) {
        guard config.requiresAppPlannerPolicy, connection.isOpen, let capturer,
              let sessionID, let display = captureDisplay, !stopped,
              reviewDisplay == display else { return }
        let epoch = captureSendEpoch
        Task { @MainActor [weak self] in
            guard var frame = await capturer.snapshot(on: display), let self,
                  self.sessionID == sessionID, self.captureSendEpoch == epoch,
                  self.connection.isOpen, !self.stopped, self.capturer === capturer,
                  self.captureDisplay == display, self.expectedMapping == frame.mapping,
                  self.clock.now() - frame.ts < 1.5 else { return }
            frame.reviewID = reviewID
            self.sendFrame(frame)
        }
    }

    func sendFrame(_ captured: CapturedFrame) {
        guard connection.isOpen, let ready = captureSends.offer(captured) else { return }
        sendCapturePair(ready)
    }

    private func sendCapturePair(_ ready: LatestCaptureQueue<CapturedFrame>.Ready) {
        let epoch = captureSendEpoch
        var f = numbered(ready.frame)
        // changedRect refers to the immediately preceding capture, not
        // necessarily the preceding delivery. Never claim it is a heartbeat
        // or that only a small region moved when an intermediate image was dropped.
        if ready.coalesced || lastCaptureWasSnapshot { f.changedRect = nil }
        let frame = MediaFrame(kind: .jpeg, ts: f.ts, seq: f.seq, payload: f.jpeg)
        let meta = TypedEnvelope(type: EventType.mediaFrameMeta, session: sessionID, ts: clock.now(), data: f.meta)
        let accepted = connection.sendCapture(frame, metadata: meta) { [weak self] sent in
            guard let self, self.captureSendEpoch == epoch else { return }
            guard sent, self.connection.isOpen else {
                self.captureSends.reset()
                return
            }
            if let next = self.captureSends.completed() { self.sendCapturePair(next) }
        }
        guard accepted else { captureSends.reset(); return }
        lastCaptureWasSnapshot = ready.frame.isSnapshot
        remember(f)
        events.frame(f)
    }

    func numbered(_ captured: CapturedFrame) -> CapturedFrame {
        frameSeq &+= 1
        var f = captured
        f.seq = frameSeq
        return f
    }

    func remember(_ f: CapturedFrame) {
        history.record(seq: f.seq, ts: f.ts, changedRect: f.changedRect)
        frames[f.seq] = f.mapping
        if frames.count > 64, let oldest = frames.keys.min() { frames[oldest] = nil }
        latest = f.mapping
        if let image = f.image { executor.latestFrame.set(image, mapping: f.mapping) }
    }

    /// The frontmost app name the brain may see (it goes into the planner's
    /// context): with a target app, only the target's own name, never
    /// another app's.
    static func reportedFrontmost(name: String?, pid: pid_t?, hasTarget: Bool, targetPID: pid_t?) -> String? {
        guard hasTarget else { return name }
        guard let pid, let targetPID, pid == targetPID else { return nil }
        return name
    }

    func publishState(force: Bool = false) {
        guard !config.requiresAppPlannerPolicy || sessionID != nil else { return }
        let front = Apps.frontmost
        let p = Displays.pointer
        guard force || !busy else { return }
        let targetPID = config.targetApp.flatMap { t in capturer?.bound?.pid ?? ScreenCapturer.targetProcess(t)?.processIdentifier }
        let frontName = Self.reportedFrontmost(name: front?.localizedName, pid: front?.processIdentifier,
                                               hasTarget: config.targetApp != nil, targetPID: targetPID)
        let words: [String: String]? = !_customWords.isEmpty ? _customWords : (clearedCustomWords ? [:] : nil)
        let frontPID = supportsVoiceCorrectionShortcut && frontName != nil
            ? front.map { Int($0.processIdentifier) } : nil
        let s = ClientState(held: executor.held.names, frontmostApp: frontName, pointerX: p.x.rounded(), pointerY: p.y.rounded(),
                            customWords: words, frontmostPID: frontPID)
        // Only on change, and the pointer only coarsely, to keep traffic low.
        var coarse = s
        coarse.pointer = .init(x: (p.x / 50).rounded() * 50, y: (p.y / 50).rounded() * 50)
        guard force || coarse != lastState else { return }
        lastState = coarse
        connection.send(Envelope(type: EventType.clientState, session: sessionID, ts: clock.now(), data: statePayload(s)))
    }

    func statePayload(_ s: ClientState) -> JSONValue {
        guard case .object(var o)? = try? JSONValue.from(s) else { return [:] }
        o["drive_consent"] = .bool(config.driveConsent)
        if supportsVoiceCorrectionShortcut && s.frontmost_pid == nil { o["frontmost_pid"] = .null }
        if !customInstructions.isEmpty { o["custom_instructions"] = .string(customInstructions) }
        if s.custom_words == nil {
            if !_customWords.isEmpty {
                o["custom_words"] = .object(_customWords.mapValues(JSONValue.string))
            } else if clearedCustomWords {
                o["custom_words"] = .object([:])
            }
        }
        return .object(o)
    }

    // MARK: - Incoming

    private enum EventSource {
        case envelope(Envelope)
        case incoming(IncomingEnvelope)

        var type: String {
            switch self {
            case .envelope(let e): return e.type
            case .incoming(let i): return i.type
            }
        }

        func payload<T: Decodable>(_ type: T.Type) throws -> T {
            switch self {
            case .envelope(let e): return try e.payload(type)
            case .incoming(let i): return try i.payload(type)
            }
        }

        func jsonValueData() -> JSONValue {
            switch self {
            case .envelope(let e): return e.data
            case .incoming(let i): return (try? i.envelope().data) ?? [:]
            }
        }
    }

    private struct ActionGenerationPayload<T: Decodable>: Decodable {
        let value: T
        let actionGeneration: JSONValue?

        private enum CodingKeys: String, CodingKey { case action_generation }

        init(from decoder: Decoder) throws {
            value = try T(from: decoder)
            let c = try decoder.container(keyedBy: CodingKeys.self)
            actionGeneration = try c.decodeIfPresent(JSONValue.self, forKey: .action_generation)
        }
    }

    private struct InkDrawWithKind: Decodable {
        let draw: InkDraw
        let kind: String?

        private enum CodingKeys: String, CodingKey { case kind }

        init(from decoder: Decoder) throws {
            draw = try InkDraw(from: decoder)
            let c = try decoder.container(keyedBy: CodingKeys.self)
            kind = try c.decodeIfPresent(String.self, forKey: .kind)
        }
    }

    func handle(_ env: Envelope) {
        handleEvent(.envelope(env))
    }

    func handle(_ incoming: IncomingEnvelope) {
        handleEvent(.incoming(incoming))
    }

    private func handleEvent(_ env: EventSource) {
        guard !config.requiresAppPlannerPolicy || sessionID != nil || env.type == EventType.sessionCreated else { return }
        switch env.type {
        case EventType.sessionCreated:
            if let c = try? env.payload(SessionCreated.self) {
                if config.requiresAppPlannerPolicy {
                    guard c.app_planner_policy == 1 else {
                        events.disconnected("This brain cannot enforce required cloud planning. Update the app-managed brain.")
                        return
                    }
                    guard sessionID == nil else { return }
                }
                sessionID = c.session
                if config.requiresAppPlannerPolicy { startSessionMedia() }
                supportsSpeechPreviews = c.speech_previews == true
                supportsSpeechGate = c.speech_gate == true
                supportsWakeShortcutPreview = c.wake_shortcut_preview == true
                supportsHeldShortcutPreview = c.held_shortcut_preview == true
                supportsStopBarrier = c.stop_barrier == true
                supportsVoiceCorrectionShortcut = supportsStopBarrier && c.voice_correction_shortcut == true
                events.connected(c)
            }
        case EventType.stopAck:
            if let ack = try? env.payload(StopAck.self) { acknowledgeStop(ack) }
        case EventType.labelUpdated:
            guard !stopped, stopBarrier.pendingID == nil else { return }
            if let l = try? env.payload(LabelUpdated.self) {
                if l.label == "Paused" || l.label == "Listening" {
                    let next = l.label == "Paused" ? nextApp : nil
                    halt(nack: nil)
                    if let next, clock.now() < next.until {
                        executor.bind(to: next.app.pid)
                        followDisplay(of: next.app.pid)
                    }
                }
                label = l.label
                overlay?.model.setLabel(l.label, detail: l.detail)
                events.label(l)
            }
        case EventType.commands:
            if let decoded = try? env.payload(ActionGenerationPayload<CommandsEvent>.self) {
                let c = decoded.value
                if stopped || !stopBarrier.acceptsAction(decoded.actionGeneration) {
                    let error = stopped ? "stopped" : "stale_action"
                    send(EventType.commandResults, CommandResults(results: c.cmds.map {
                        CommandResult(cmdID: $0.cmd_id, ok: false, at: clock.now(), error: error)
                    }))
                    return
                }
                events.log("brain commands count=\(c.cmds.count) launch=\(c.cmds.contains(where: Self.canRefreshLaunchContext))")
                queue += c.cmds.map { var w = $0; if w.frame_seq == nil { w.frame_seq = c.frame_seq }; return w }
                pump()
            }
        case EventType.safetyStarted, EventType.safetyFinished:
            guard !stopped, stopBarrier.pendingID == nil else { return }
            if let s = try? env.payload(SafetyEvent.self) {
                events.safety(s, env.type == EventType.safetyFinished)
                if s.outcome == "block" { overlay?.model.showError(s.reason.map { String($0.prefix(40)) } ?? "Blocked for safety") }
            }
        case EventType.confirmRequest:
            if let decoded = try? env.payload(ActionGenerationPayload<ConfirmRequest>.self) {
                let r = decoded.value
                if stopped || !stopBarrier.acceptsAction(decoded.actionGeneration) {
                    send(EventType.confirmReply, ConfirmReply(confirmID: r.confirm_id, approved: false))
                } else {
                    confirm(r)
                }
            }
        case EventType.inkDraw:
            guard !stopped, stopBarrier.pendingID == nil else { return }
            if let decoded = try? env.payload(InkDrawWithKind.self) {
                ink(Self.taught(decoded.draw, kind: decoded.kind))
            }
        case EventType.say:
            guard !stopped, stopBarrier.pendingID == nil else { return }
            if let s = try? env.payload(SayEvent.self) {
                overlay?.model.say(s.text)
                events.say(s.text)
            }
        case EventType.taskUpdated:
            if let t = try? env.payload(TaskUpdated.self) {
                if !stopped, stopBarrier.pendingID == nil {
                    if t.state == "active", activeTaskID != t.task_id {
                        activeTaskID = t.task_id
                        overlay?.model.acceptedRequest()
                    } else if activeTaskID == t.task_id, t.state != "active" {
                        activeTaskID = nil
                        if t.state == "done", overlay?.model.state != .error {
                            overlay?.model.set(state: .done)
                        }
                    }
                }
                events.task(t)
            }
        case "capture.review":
            if let request = try? env.payload([String: String].self), let id = request["review_id"], let display = request["display"].flatMap(UInt32.init) {
                prepareReviewSnapshot(reviewID: id, reviewDisplay: display)
            }
        case EventType.axQuery:
            if let q = try? env.payload(AXQuery.self) { answerAX(q) }
        case EventType.liveState:
            if let l = try? env.payload(LiveState.self) {
                if stopped && l.on { return }
                live = l.on ? l : nil
                if !l.on { voice.flush() }
                if !stopped { overlay?.model.set(state: l.on ? .listening : .idle) }
                if let e = l.error { overlay?.model.showError(e) }
                events.liveState(l)
            }
        case EventType.liveTranscript:
            guard !stopped else { return }
            if let t = try? env.payload(LiveTranscript.self) {
                if t.role == "user" { overlay?.model.transcript(t.text) } else { overlay?.model.say(t.text) }
                events.liveTranscript(t)
            }
        case EventType.liveActivity:
            guard !stopped else { return }
            if let a = try? env.payload(LiveActivity.self) {
                if a.interrupted == true { voice.flush() }
                if a.who == "user", a.active, !busy { overlay?.model.set(state: .listening) }
                events.liveActivity(a)
            }
        case EventType.authChatGPTStatus, EventType.authChatGPTLogin, "planner.verify":
            events.auth(env.type, env.jsonValueData())
        case EventType.clockReport:
            if let c = try? env.payload(ClockReport.self) { events.clock(c) }
        case EventType.error:
            if let e = try? env.payload(ErrorEvent.self) {
                if e.code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) {
                    events.log("brain error: \(e.code)")
                }
                overlay?.model.showError(e.message)
                events.error(e)
            }
        default:
            events.log("unhandled event \(env.type)")
        }
    }

    func confirm(_ r: ConfirmRequest) {
        if let ok = Self.answer(policy: r.manual_required == true ? false : config.autoConfirm, canAsk: overlay != nil) {
            events.log("confirmation \(ok ? "approved" : "denied") without asking")
            send(EventType.confirmReply, ConfirmReply(confirmID: r.confirm_id, approved: ok))
        } else {
            overlay?.model.requestConfirm(id: r.confirm_id, summary: r.summary, countdown: min(r.countdown_s, 10))
        }
    }

    /// What to reply to a question right away; nil asks the user.
    static func answer(policy: Bool?, canAsk: Bool) -> Bool? {
        policy == true ? true : canAsk ? nil : false
    }

    /// How long `box` and `label` callouts stay up.
    static let calloutMs = 7000
    /// How long marked words stay marked, seconds.
    static let markFor = 300.0

    private func show(_ mark: TextMark, _ shape: TextMark.Shape) {
        guard let overlay else { return }
        overlay.model.mark(.init(id: mark.id, note: mark.note, shape: shape, until: BuddyModel.now + Self.markFor))
        follower.follow(mark, from: shape)
    }

    /// `box` and `label` as ink; nil for other commands.
    static func callout(_ c: Command) -> InkDraw? {
        switch c {
        case .circle(let x, let y, let w, let h):
            return InkDraw(shape: "circleAnnotation", params: [
                "x": .number(Double(x)), "y": .number(Double(y)),
                "w": .number(Double(w)), "h": .number(Double(h)),
            ], ttlMs: calloutMs)
        case .box(let x, let y, let w, let h, let text):
            var params: [String: JSONValue] = ["x": .number(Double(x)), "y": .number(Double(y)), "w": .number(Double(w)), "h": .number(Double(h))]
            if let text { params["text"] = .string(text) }
            return InkDraw(shape: "box", params: .object(params), ttlMs: calloutMs)
        case .label(let x, let y, let text):
            return InkDraw(shape: "label", params: ["x": .number(Double(x)), "y": .number(Double(y)), "text": .string(text)], ttlMs: calloutMs)
        default:
            return nil
        }
    }

    /// The brain sends a teaching box as `kind: "box"` with a rectangle shape
    /// and its own color and time. Callouts look and last the same wherever
    /// they come from.
    static func taught(_ i: InkDraw, kind: String?) -> InkDraw {
        let shape = kind == "box" || kind == "label" ? kind! : i.shape
        guard ["box", "label", "circleAnnotation", "arrow", "line"].contains(shape) else { return i }
        return InkDraw(shape: shape, params: i.params, ttlMs: calloutMs, text: i.text, frameSeq: i.frame_seq)
    }

    func ink(_ i: InkDraw, mapping: Mapping? = nil) {
        if i.shape == "clear" { overlay?.model.clearCallouts() }
        // Pixels of the frame the model saw, which may show another display than the newest one.
        guard i.shape != "clear", let o = overlay, let m = mapping ?? i.frame_seq.flatMap({ frames[$0] }) ?? latest else { return }
        let x = i.params["x"]?.double ?? 0, y = i.params["y"]?.double ?? 0
        if i.shape == "arrow" || i.shape == "line" {
            guard let x1 = i.params["x"]?.double, let y1 = i.params["y"]?.double,
                  let x2 = i.params["x2"]?.double, let y2 = i.params["y2"]?.double else { return }
            let start = m.toGlobal(x1, y1), end = m.toGlobal(x2, y2)
            var stroke = BuddyModel.Ink(shape: i.shape, rect: CGRect(x: start.x, y: start.y, width: 0, height: 0),
                                        until: BuddyModel.now + Double(i.ttl_ms ?? Self.calloutMs) / 1000)
            stroke.strokeEnd = CGPoint(x: end.x, y: end.y)
            o.model.draw(stroke)
            return
        }
        let w = i.shape == "label" ? 0 : i.params["w"]?.double ?? i.params["r"].map { ($0.double ?? 10) * 2 } ?? 40
        let h = i.shape == "label" ? 0 : i.params["h"]?.double ?? w
        let a = m.toGlobal(x, y), b = m.toGlobal(x + w, y + h)
        o.model.draw(.init(shape: i.shape, rect: CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y),
                           until: BuddyModel.now + Double(i.ttl_ms ?? 1200) / 1000, text: i.text ?? i.params["text"]?.string))
    }

    // MARK: - Commands

    /// Run queued commands one at a time; acknowledge each.
    func pump() {
        guard inFlight == nil, !queue.isEmpty else { return }
        let cmd = queue.removeFirst()
        inFlight = cmd
        busy = true
        guard let backend = backend(for: cmd) else {
            finish(cmd, ExecOutcome(ok: false, error: "mode_unavailable", via: "none"))
            return
        }
        let ticket = generation
        let requiredPID = cmd.required_foreground_pid
        var mapping = cmd.frame_seq.flatMap { frames[$0] } ?? latest
        let parsed: ParsedLine?
        if let verb = cmd.verb, let structured = Command.parse(verb: verb, args: cmd.args ?? [:]) {
            parsed = ParsedLine(raw: cmd.line.isEmpty ? verb : cmd.line, index: 0, result: structured)
        } else {
            parsed = CommandParser.parse(cmd.line, width: mapping?.shotW, height: mapping?.shotH)
        }
        guard let p = parsed, var command = p.command else {
            var reason = "unparsed"
            if case .rejected(let r)? = parsed?.result { reason = r }
            let error = reason == "bad_url" ? "bad_url" : "bad_command: \(reason)"
            finish(cmd, ExecOutcome(ok: false, error: error, via: "none"))
            return
        }
        let callout = Self.callout(command)
        if cmd.anchor == "window", case .scroll(_, _, let dx, let dy) = command {
            // Aimed now, at the window itself: the frame the line was written
            // for may show another display, and a playing video makes every
            // frame look stale. Without a window the line's own point stands.
            if let at = executor.scrollTarget(maxEdge: config.capture.maxEdge, requiredPID: requiredPID),
               requiredPID == nil || at.mapping.display.id == captureDisplay {
                command = .scroll(x: at.x, y: at.y, dx: dx, dy: dy)
                mapping = at.mapping
            } else if requiredPID != nil {
                finish(cmd, ExecOutcome(ok: false, error: "stale_target", via: "none"))
                return
            }
        } else if let pt = command.point {
            // A callout is drawn on the display it was meant for; anything
            // else must not act on a display that is no longer watched.
            let pending = captureSends.pending
            let watching = pending?.frame.mapping ?? latest
            let elsewhere = callout == nil && mapping?.display.id != watching?.display.id
            let unobserved = pending.map {
                FrameHistory.Entry(seq: frameSeq &+ 1, ts: $0.frame.ts,
                                   changedRect: $0.coalesced ? nil : $0.frame.changedRect)
            }
            if elsewhere || history.isStale(seq: cmd.frame_seq, now: clock.now(), point: pt, pending: unobserved) {
                finish(cmd, ExecOutcome(ok: false, error: "stale_target", via: "none"))
                return
            }
        }
        // Never block the serial input queue (and therefore Stop) on a wait.
        if case .wait(let ms) = command {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in
                guard let self, self.generation == ticket else { return }
                self.finish(cmd, ExecOutcome(ok: true, via: "noop", postedAt: self.clock.now()))
            }
            return
        }
        if let callout {
            ink(callout, mapping: mapping)
            finish(cmd, ExecOutcome(ok: true, via: overlay == nil ? "noop" : "overlay", postedAt: clock.now()))
            return
        }
        // A halt() from here on bumps the epoch, and the command does nothing.
        let epoch = backend.epoch
        work.async { [weak self, command, mapping] in
            let out = backend.execute(command, mapping: mapping, epoch: epoch, requiredForegroundPID: requiredPID,
                                      draftID: cmd.draft_id)
            DispatchQueue.main.async {
                guard let self, self.generation == ticket else { return }
                self.overlay?.model.finished(command, out)
                self.followResult(command, out)  // before the brain hears about it and waits for that display
                self.finish(cmd, out)
            }
        }
        // The command is already on its way; only now say what it is.
        overlay?.model.began(command, simulated: backend === simulation || config.mode == .dryRun)
        // The companion follows; the command is already on its way.
        if config.flyBeforeActing, let o = overlay, let pt = command.point, let m = mapping {
            let g = m.toGlobal(Double(pt.x), Double(pt.y))
            o.model.fly(to: CGPoint(x: g.x, y: g.y))
        }
    }

    /// What the brain gets for one command: `error` and `observed` only,
    /// never `localNote`.
    func commandResult(_ cmd: WireCommand, _ out: ExecOutcome) -> CommandResult {
        var obs = out.observedJSON
        if case .object(var o) = obs, !out.planned.isEmpty, config.mode == .dryRun {
            o["planned"] = .array(out.planned.prefix(12).map { .string($0.describe) })
            obs = .object(o)
        }
        return CommandResult(cmdID: cmd.cmd_id, ok: out.ok, at: out.postedAt ?? clock.now(), error: out.error, observed: obs)
    }

    func finish(_ cmd: WireCommand, _ out: ExecOutcome) {
        guard inFlight?.cmd_id == cmd.cmd_id else { return }  // NACKed meanwhile
        inFlight = nil
        busy = !queue.isEmpty
        // The brain can release a verified launch handoff from this event
        // instead of waiting for the next half-second state tick.
        if config.mode != .dryRun, out.ok, Self.canRefreshLaunchContext(cmd) {
            publishState(force: true)
        }
        events.log("command finished launch=\(Self.canRefreshLaunchContext(cmd)) ok=\(out.ok)")
        send(EventType.commandResults, CommandResults(results: [commandResult(cmd, out)]))
        // The local note may name another app: log and show it, never send it.
        if let note = out.localNote {
            events.log("cmd \(cmd.cmd_id): \(note)")
            overlay?.model.showError(note)
        }
        events.commandDone(cmd, out)
        if !queue.isEmpty {
            DispatchQueue.main.async { [weak self] in self?.pump() }
        }
    }

    static func canRefreshLaunchContext(_ cmd: WireCommand) -> Bool {
        let verb = cmd.verb ?? cmd.line.split(whereSeparator: \.isWhitespace).first.map(String.init)
        return verb == "open_app" || verb == "open_url" || verb == "open_beside"
    }

    // MARK: - Stop paths

    func userInput(_ d: InputArbiter.Decision) {
        switch d {
        case .ignore: return
        case .interrupt:
            label = nil
            halt(nack: .userInput)
            overlay?.model.takeOver()
        case .killAll:
            let wasActive = hasVoiceInterruptibleWork || spokenCorrection != nil ||
                !executor.held.isEmpty || overlay?.model.micOn == true || overlay?.model.hearing != nil
            userStop(showNotice: wasActive)
        }
    }

    /// Esc twice or Stop: nothing runs, nothing is held, the microphone is
    /// off and every callout is gone.
    public func userStop() { userStop(showNotice: true) }

    private func userStop(showNotice: Bool) {
        spokenCorrection = nil
        deliberateSpeech = nil
        hardStop(keepMicrophone: false, showNotice: showNotice)
    }

    func hardStop(keepMicrophone: Bool, showNotice: Bool = true) {
        queuedAfterStop = nil
        queuedAfterStopID = nil
        if supportsStopBarrier && connection.isOpen { stopBarrier.begin() }
        stopped = true
        activeTaskID = nil
        label = nil
        voiceInterruptedRun = false
        voicePreviewDispatched = false
        halt(nack: .escape)
        if !keepMicrophone { stopVoice?() }
        overlay?.model.stopAll(showNotice: showNotice)
        events.stopped()
    }

    /// A held key is an explicit redirect. Freeze old brain actions now,
    /// but keep the microphone open to capture the replacement.
    func beginSteeringBarrier() -> String? {
        // A newer deliberate request supersedes a buffered replacement.
        queuedAfterStop = nil
        queuedAfterStopID = nil
        guard supportsStopBarrier, connection.isOpen, !stopped,
              working || stopBarrier.pendingID != nil else { return nil }
        stopBarrier.begin()
        label = nil
        overlay?.model.setLabel("Paused")
        return stopBarrier.pendingID
    }

    /// Preserve only the newest explicit request briefly. If the brain never
    /// acknowledges the stop, fail closed instead of replaying it later.
    private func holdAfterStop(_ request: DeferredAfterStop, stopID: String) {
        let requestID = UUID()
        queuedAfterStop = request
        queuedAfterStopID = requestID
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            guard let self, self.stopBarrier.pendingID == stopID, self.queuedAfterStopID == requestID else { return }
            if case .correction? = self.queuedAfterStop {
                self.rejectSpokenCorrection()
            } else {
                self.queuedAfterStop = nil
                self.queuedAfterStopID = nil
                self.overlay?.model.showError("Stopped. Wait before retrying.")
            }
        }
    }

    func holdSpokenCorrection(_ id: UUID, stopID: String) {
        holdAfterStop(.correction(id), stopID: stopID)
    }

    func clearHeldSpokenCorrection() {
        guard case .correction? = queuedAfterStop else { return }
        queuedAfterStop = nil
        queuedAfterStopID = nil
    }

    @discardableResult func holdTranscriptIfStopping(_ text: String, _ context: VoiceContext) -> Bool {
        guard let stopID = stopBarrier.pendingID else { return false }
        // A general hands-free utterance near a stop must not become a queued
        // request. Typed text and a deliberate hold are explicitly addressed.
        if context.deliberate { holdAfterStop(.voice(text, context), stopID: stopID) }
        return true
    }

    private func acknowledgeStop(_ ack: StopAck) {
        guard supportsStopBarrier, stopBarrier.acknowledge(ack) else { return }
        if spokenCorrection?.stopID == ack.stop_id {
            spokenCorrection?.acknowledged = true
        }
        let next = queuedAfterStop
        queuedAfterStop = nil
        queuedAfterStopID = nil
        switch next {
        case .text(let text, let app):
            guard let app, app.pid == utteranceApp()?.pid else {
                overlay?.model.showError("App changed. Try the request again.")
                return
            }
            sendText(text, app: app)
        case .voice(let text, let context):
            guard let app = context.app, app.pid == utteranceApp()?.pid else {
                overlay?.model.showError("App changed. Try the request again.")
                return
            }
            executor.bind(to: app.pid)
            followDisplay(of: app.pid)
            _ = sendTranscript(text, context: context, ax: nil)
        case .correction(let id):
            resolveSpokenCorrection(id)
        case nil:
            break
        }
    }

    private let follower = MarkFollower()
    /// Turns the attached microphone off and drops an unfinished utterance.
    var stopVoice: (() -> Void)?
    /// Frame geometry each prefetched AX snapshot was mapped with, by query id.
    var prefetched: [String: Mapping] = [:]

    /// Cancel pending work, release held input, tell the brain. Returns
    /// without waiting for the running command: that one may be stuck in an
    /// app that stopped answering, and posts nothing once cancelled.
    func halt(nack scope: NackScope?) {
        let ids = ([inFlight] + queue.map { Optional($0) }).compactMap { $0?.cmd_id }
        queue.removeAll()
        nextApp = nil
        if scope == .escape { voice.flush() }
        inFlight = nil
        busy = false
        generation = UUID()
        simulation.cancel()
        simulation.releaseAll()
        executor.cancel()
        let released = executor.releaseAll()
        guard let scope else { return }
        if !ids.isEmpty || scope == .escape || scope == .userInput || !released.isEmpty {
            send(EventType.inputNack, InputNack(scope: scope, cmdIDs: ids, released: released,
                                                stopID: scope == .escape ? stopBarrier.pendingID : nil))
            events.log("nack \(scope.rawValue) cmds=\(ids) released=\(released)")
        }
    }

    /// Release held keys and buttons if the process dies with them down.
    func installCrashRelease() {
        ClientSession.current = self
        atexit { ClientSession.current?.executor.releaseAll() }
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig) { s in
                ClientSession.current?.executor.releaseAll()
                signal(s, SIG_DFL)
                raise(s)
            }
        }
    }

    nonisolated(unsafe) static weak var current: ClientSession?
}
