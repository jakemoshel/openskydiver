import AppKit
import SkydriftClient
import SkydriftCore

/// The brain process, the session with it, and what the session reports.
extension AppState {
    /// Start the local brain if needed (and allowed), then open the session.
    func connect() {
        closeSession()
        syncDecider()
        let mine = connection
        status = .connecting
        guard autoStartBrain, BrainLaunch.localEndpoint(brainURL) != nil else {
            lostConnection("Open Settings → Models and choose Restore connection.")
            return
        }
        brainNote = brain.running ? nil : "Connecting to OpenSkyDiver…"
        brain.ensure(brainURL: brainURL, providerSpec: providerSpec, keys: brainEnvironment()) { [weak self] outcome in
            guard let self, self.connection == mine else { return }
            switch outcome {
            case .started:
                self.brainNote = nil
                self.openSession()
            case .alreadyRunning:
                self.lostConnection("Another app is using this connection. Open Settings → Models and choose Restore connection.")
                self.reusedExistingBrain = true
            case .failed(let why): self.lostConnection(why)
            }
        }
    }

    /// Settings of the session changed. Without a session the next one has them.
    func reconnect() {
        guard status == .connected || status == .connecting else { return }
        connect()
    }

    /// The brain reads its model, decision model and keys when it starts.
    func restartBrain() {
        closeSession()
        let mine = connection
        status = .connecting
        brainNote = "Connecting to OpenSkyDiver…"
        nonisolated(unsafe) let brain = brain  // `stop` is safe from any thread
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            brain.stop()
            DispatchQueue.main.async {
                guard let self, self.connection == mine else { return }
                self.connect()
            }
        }
    }

    private func closeSession() {
        connection = UUID()
        session?.close()
        if let id = session?.sessionID {
            tasks = tasks.closing(session: id)
            history?.save(tasks)
        }
        session = nil
        reusedExistingBrain = false
        plannerStatus = nil
        pendingText = []
        signingIn = false  // the answer would come to the closed session
        liveStatus = live ? "Connecting" : nil
        syncPill()
    }

    private func lostConnection(_ why: String) {
        AppLog.shared.write("no brain: \(why)")
        closeSession()
        brainNote = why
        status = .unreachable(why)
        if !pendingText.isEmpty { overlay.model.showError("Not sent. \(why)") }
        pendingText = []
        if live { endLive() }
    }

    private func sessionConfig() -> SessionConfig {
        var cfg = SessionConfig()
        cfg.requiresAppPlannerPolicy = true
        if let ours = brain.connection(for: brainURL) {
            cfg.brainURL = ours.url
            cfg.brainToken = ours.token
        } else if let u = URL(string: brainURL) {
            cfg.brainURL = u
        }
        let canAct = permissions.granted.contains(.accessibility)
        // Without Accessibility nothing can click, and watching for user input
        // would make macOS ask for a permission the user has not seen yet.
        cfg.mode = canAct ? BrainCatalog.effectiveMode(mode, brain: brainChoice) : .dryRun
        cfg.watchUserInput = canAct
        cfg.driveConsent = cfg.mode == .drive
        cfg.autoConfirm = asksFirst ? nil : true
        cfg.targetApp = targetApp
        cfg.captureEnabled = permissions.granted.contains(.screen)
        cfg.mouseSpeed = mouseSpeed
        // In Drive the real pointer shows where the agent acts.
        cfg.flyBeforeActing = cfg.mode != .drive
        return cfg
    }

    private func openSession() {
        let s = ClientSession(config: sessionConfig(), overlay: overlay)
        s.customInstructions = instructions
        s.customWords = CustomWords.parse(customWords)
        s.executor.onBeforeDriveKeyInput = { [weak self] in
            // Called from the input queue, which main never waits for.
            let lend = { MainActor.assumeIsolated { self?.lendKeys() ?? () } }
            if Thread.isMainThread { lend() } else { DispatchQueue.main.sync(execute: lend) }
        }
        observe(s)
        s.attach(voice)
        connectVoice()
        session = s
        s.start()
    }

    /// Callbacks of a session that was replaced report late; `current` drops them.
    private func observe(_ s: ClientSession) {
        func current<T>(_ f: @escaping (AppState, T) -> Void) -> (T) -> Void {
            { [weak self, weak s] value in
                guard let self, let s, self.session === s else { return }
                f(self, value)
            }
        }
        s.events.connected = current { me, payload in me.connected(payload) }
        s.events.disconnected = current { me, why in me.lostConnection("Disconnected: \(why)") }
        s.events.liveState = current { me, l in
            if l.on {
                me.liveStatus = l.fps.map { "\($0.formatted(.number.precision(.fractionLength(0...1)))) frame/s to Gemini" }
            } else if me.live {
                me.endLive()
            }
        }
        s.events.liveTranscript = current { me, t in
            if t.role == "user", t.final == true { me.heard(t.text, spoken: true) }
        }
        s.events.task = current { me, t in me.taskUpdated(t) }
        let done: ((WireCommand, ExecOutcome)) -> Void = current { me, r in me.commandDone(r.0, r.1) }
        s.events.commandDone = { done(($0, $1)) }
        s.events.clock = current { me, c in me.clock(c) }
        let auth: ((String, JSONValue)) -> Void = current { me, r in me.authAnswer(r.0, r.1) }
        s.events.auth = { auth(($0, $1)) }
        let stopped: (()) -> Void = current { me, _ in me.stoppedByUser() }
        s.events.stopped = { stopped(()) }
        s.events.log = {
            NSLog("Skydrift: %@", $0)
            AppLog.shared.write($0)
        }
    }

    private func connected(_ payload: SessionCreated) {
        status = .connected
        plannerStatus = payload.planner_status
        checkCloudPlannerOnConnect()
        if live { session?.startLive(provider: LiveProviders.appDefault) }
        refreshAccount()
        syncPill()
    }

    // MARK: - Requests

    /// Typed in the popover. The words stay in the box until they are sent.
    func sendDraft() {
        if ask(draft) { draft = "" }
    }

    /// False when there is no brain to send the words to yet.
    private func ask(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return true }
        heard(t, spoken: false)
        overlay.model.transcript(t)
        if let session, status == .connected {
            session.sendText(t)  // also resumes input after a stop
            return true
        }
        send(later: t)
        return false
    }

    /// Sent once the session is up (the brain may take a few seconds to start).
    func send(later text: String) {
        overlay.model.showError("Try again when OpenSkyDiver is connected.")
        if status != .connecting { connect() }
    }

    func heard(_ text: String, spoken: Bool) {
        request = Request(text: text, spoken: spoken, start: BuddyModel.now)
    }

    private func stoppedByUser() {
        pendingText = []
        if live { endLive() }
    }

    // MARK: - ChatGPT

    /// Ask for the sign-in and the allowance, when a ChatGPT surface needs them.
    func refreshAccount() {
        guard status == .connected, brainChoice == BrainCatalog.chatGPT else { return }
        session?.requestChatGPTStatus()
    }

    func signIn() {
        guard status == .connected else {
            signInError = "OpenSkyDiver is still connecting. Try again in a moment."
            if status != .connecting { connect() }
            return
        }
        signInError = nil
        signingIn = true
        session?.startChatGPTLogin()
    }

    private func authAnswer(_ type: String, _ data: JSONValue) {
        if type == "planner.verify" {
            plannerStatus = data["planner_status"]?.string
            return
        }
        guard type == EventType.authChatGPTStatus else {
            signingIn = false
            signInError = data["ok"]?.bool == true ? nil : data["error"]?.string ?? "ChatGPT sign-in did not finish."
            session?.requestChatGPTStatus()
            return
        }
        let spec = providerSpec
        account = ChatGPTAccount(status: data)
        if let readiness = data["planner_status"]?.string { plannerStatus = readiness }
        // This account does not offer the default model: start with one it has.
        if brainChoice == BrainCatalog.chatGPT, providerSpec != spec, brain.running, brain.spec != providerSpec { restartBrain() }
    }

    // MARK: - Task bookkeeping

    private func taskUpdated(_ t: TaskUpdated) {
        guard let session, let id = session.sessionID else { return }
        tasks = tasks.updating(t, session: id, mode: session.config.mode.rawValue)
        history?.save(tasks)
    }

    private func commandDone(_ c: WireCommand, _ out: ExecOutcome) {
        if var r = request, r.milliseconds == nil, out.ok, out.via != "noop" {
            r.milliseconds = Int(((BuddyModel.now - r.start) * 1000).rounded())
            request = r
        }
        if session?.busy == false { returnKeys() }
        guard let id = session?.sessionID else { return }
        tasks = tasks.adding(Step(id: c.cmd_id, line: c.line, text: Step.words(for: c.line), status: out.ok ? .done : .failed, ok: out.ok, via: out.via), session: id)
    }

    private func clock(_ c: ClockReport) {
        guard let id = session?.sessionID else { return }
        tasks = tasks.timing(c, session: id)
        history?.save(tasks)
    }

    // MARK: - Quit

    /// Release held keys, give the brain `grace` seconds to exit, then kill it.
    /// Never waits for an answer from the brain.
    func shutDown(grace: TimeInterval = 0.5) {
        turnOff()
        closeSession()
        history?.flush()
        deciderProcess.stop()
        deciderInstaller.stop()
        guard let p = brain.process, p.isRunning else { return }  // only a brain this app started
        p.terminate()
        let deadline = Date().addingTimeInterval(grace)
        while p.isRunning, Date() < deadline { usleep(10_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }
}
