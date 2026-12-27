import Foundation
import Testing
@testable import SkydriftApp
@testable import SkydriftClient
@testable import SkydriftCore

/// What the session tells the UI and the brain, the ChatGPT allowance, and the list of brains.
@MainActor @Suite struct ClientUITests {
    @Test func previousReviewsCannotEndTheCurrentTaskOrDismissConfirmation() throws {
        let session = ClientSession(config: SessionConfig(), overlay: OverlayController())
        let model = try #require(session.overlay?.model)
        var history = 0
        session.events.task = { _ in history += 1 }
        func task(_ id: String, _ state: String) throws {
            session.handle(Envelope(type: EventType.taskUpdated, ts: 0,
                                    data: try JSONValue.from(TaskUpdated(taskID: id, state: state, title: "Example"))))
        }
        try task("1", "active")
        try task("1", "done")
        try task("2", "active")
        session.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Thinking"]))
        try task("1", "done")
        #expect(model.state == .thinking)
        model.requestConfirm(id: "confirm", summary: "Send?", countdown: 30)
        for _ in 0..<100 { try task("1", "done") }
        #expect(model.confirm?.id == "confirm" && history == 104)
        model.answerConfirm(true)
        try task("2", "done")
        #expect(model.state == .done)
    }

    @Test func replyGetsAReadingIntervalAndSurvivesIgnoredSpeech() throws {
        let session = ClientSession(config: SessionConfig(), overlay: OverlayController())
        let model = try #require(session.overlay?.model)
        model.micOn = true
        session.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Thinking"]))
        session.handle(Envelope(type: EventType.say, ts: 0, data: ["text": "The meeting is tomorrow."]))
        let start = try #require(model.bubble?.start)
        model.advance(pointer: .zero, now: start + 30)
        session.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Listening"]))
        for _ in 0..<100 {
            model.speechStarted(deliberate: false)
            model.partialTranscript("Listening")
            model.transcript("Want to grab coffee?", deliberate: false)
        }
        #expect(model.pill == .reply("The meeting is tomorrow."))
        session.handle(Envelope(type: EventType.taskUpdated, ts: 0,
                                data: try JSONValue.from(TaskUpdated(taskID: "3", state: "active", title: "Next"))))
        #expect(model.bubble == nil)
        model.showError("No screen")
        model.speechStarted(deliberate: false)
        model.transcript("See you later.", deliberate: false)
        #expect(model.pill == .stopped("No screen"))
        model.speechStarted(deliberate: true)
        #expect(model.notice == nil)
    }

    // MARK: Takeover

    @Test func onlyInputOutsideOurControlsIsATakeover() {
        func takeover(_ k: ObservedInput.Kind, typing: Bool = false, over: Bool = false) -> Bool {
            ClientSession.isTakeover(k, typingInOwnWindow: typing, overOwnControls: over)
        }
        #expect(takeover(.keyDown) && takeover(.mouseDown) && takeover(.mouseMove) && takeover(.scroll))
        #expect(!takeover(.keyDown, typing: true) && !takeover(.flagsChanged, typing: true))  // a correction in the popover
        #expect(!takeover(.mouseDown, over: true) && !takeover(.mouseMove, over: true))  // reaching for Stop
        #expect(takeover(.mouseDown, typing: true) && takeover(.keyDown, over: true))
    }

    @Test func stopAndTakeoverReachTheOverlay() {
        let s = ClientSession(config: SessionConfig(), overlay: OverlayController())
        var stops = 0
        s.events.stopped = { stops += 1 }
        s.userInput(.interrupt)
        #expect(s.overlay?.model.pill == .control && stops == 0 && !s.stopped)
        s.overlay?.model.micOn = true
        s.userInput(.killAll)
        #expect(s.overlay?.model.pill == .stopped("Stopped") && stops == 1 && s.stopped)
    }

    @Test func escapeWhileIdleStopsSilently() {
        let s = ClientSession(config: SessionConfig(), overlay: OverlayController())
        s.userInput(.killAll)
        #expect(s.stopped && s.overlay?.model.pill == .idle)
    }

    @Test func customInstructionsTravelWithTheClientState() {
        let s = ClientSession(config: SessionConfig())
        let state = ClientState(held: [], frontmostApp: "Notes", pointerX: 1, pointerY: 2)
        #expect(s.statePayload(state)["custom_instructions"] == nil && s.statePayload(state)["drive_consent"] == false)
        s.lastState = state
        s.customInstructions = "Answer in German"
        #expect(s.lastState == nil)  // so the next tick sends it even when nothing moved
        #expect(s.statePayload(state)["custom_instructions"] == "Answer in German")
        #expect(s.statePayload(state)["frontmost_app"] == "Notes")
    }

    @Test func customWordsTravelWithClientStateAndAreNotTruncated() {
        let s = ClientSession(config: SessionConfig())
        let state = ClientState(held: [], frontmostApp: "Notes", pointerX: 1, pointerY: 2)
        // Omitted when never set
        #expect(s.statePayload(state)["custom_words"] == nil)

        s.lastState = state
        let full50 = Dictionary(uniqueKeysWithValues: (1...50).map { i in
            ("misheard_term_\(String(format: "%02d", i))", "CorrectedTerm_\(String(format: "%02d", i))")
        })
        s.customWords = full50
        #expect(s.lastState == nil)
        let payload = s.statePayload(state)
        #expect(payload["custom_words"]?.object?.count == 50)
        #expect(payload["custom_words"]?["misheard_term_50"]?.string == "CorrectedTerm_50")

        // Clearing previously set words resets lastState and emits {} to clear brain state
        s.lastState = state
        s.customWords = [:]
        #expect(s.lastState == nil)
        #expect(s.statePayload(state)["custom_words"] == .object([:]))

        // AppState persists customWords under UserDefaults key "customWords" (default "")
        let domain = "dev.skydrift.test.customwords.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let appState = AppState(defaults: defaults, history: nil)
        #expect(appState.customWords == "")
        appState.customWords = "Diya -> Dia\nkivi = Kivi"
        #expect(defaults.string(forKey: "customWords") == "Diya -> Dia\nkivi = Kivi")
        let reloaded = AppState(defaults: defaults, history: nil)
        #expect(reloaded.customWords == "Diya -> Dia\nkivi = Kivi")
    }

    // MARK: Callouts from the brain

    @Test func aBoxFromTheBrainLooksLikeOneFromACommand() {
        let sent = InkDraw(shape: "rect", params: ["x": 10, "y": 20, "w": 30, "h": 40], color: "#4285ff", ttlMs: 2500, text: "Here")
        let box = ClientSession.taught(sent, kind: "box")
        #expect(box.shape == "box" && box.ttl_ms == 7000 && box.color == nil && box.text == "Here" && box.params == sent.params)
        #expect(ClientSession.taught(InkDraw(shape: "label", params: [:], ttlMs: 1), kind: nil).ttl_ms == 7000)
        let circle = InkDraw(shape: "circle", params: [:], ttlMs: 900)
        #expect(ClientSession.taught(circle, kind: nil) == circle)
    }

    @Test func inkLandsOnTheScreenAndClearRemovesIt() {
        let s = ClientSession(config: SessionConfig(), overlay: OverlayController())
        let m = Mapping(shotW: 100, shotH: 100, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 200, heightPt: 200, scale: 2))
        s.ink(InkDraw(shape: "box", params: ["x": 10, "y": 10, "w": 20, "h": 10], ttlMs: 7000), mapping: m)
        s.ink(InkDraw(shape: "label", params: ["x": 10, "y": 10, "text": "Hi"], ttlMs: 7000), mapping: m)
        let ink = s.overlay!.model.ink
        #expect(ink.count == 2 && abs(ink[0].rect.width - 40) < 1 && abs(ink[0].rect.height - 20) < 1)
        #expect(ink[1].rect.size == .zero && ink[1].text == "Hi")  // a label points at one point
        s.ink(InkDraw(shape: "clear", params: [:]), mapping: m)
        #expect(s.overlay!.model.ink.isEmpty)
    }

    // MARK: ChatGPT

    private func status(_ json: String) throws -> ChatGPTAccount {
        ChatGPTAccount(status: try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))
    }

    @Test func theTightestWindowIsShown() throws {
        let a = try status("""
        {"installed": true, "signed_in": true, "plan": "plus", "models": ["m1", "m2"], "error": null,
         "rate_limits": {"primary": {"usedPercent": 36, "windowDurationMins": 300, "resetsAt": 1000},
                         "secondary": {"usedPercent": 81, "windowDurationMins": 10080, "resetsAt": 2000}, "ordinaryUsageAllowed": true}}
        """)
        #expect(a.installed && a.signedIn && a.name == "ChatGPT Plus" && a.models == ["m1", "m2"])
        #expect(a.quota?.percent == "19%" || a.quota?.percent == "18%")
        #expect(a.quota?.resets == Date(timeIntervalSince1970: 2000) && a.quota?.level == .low)
    }

    @Test func withoutDataThereIsNoQuota() throws {
        #expect(try status(#"{"installed": true, "signed_in": true, "rate_limits": null}"#).quota == nil)
        #expect(try status(#"{"installed": true, "signed_in": true, "rate_limits": {"primary": {}, "secondary": null}}"#).quota == nil)
        let none = try status("{}")
        #expect(!none.installed && !none.signedIn && none.name == "ChatGPT" && none.models.isEmpty)
    }

    @Test func quotaTicksAndLevels() {
        func quota(_ left: Double) -> ChatGPTAccount.Quota { .init(left: left, resets: nil) }
        #expect(quota(1).filled == 20 && quota(0.64).filled == 12 && quota(0.01).filled == 1 && quota(0).filled == 0 && quota(-3).filled == 0)
        #expect(quota(0.2).level == .plenty && quota(0.19).level == .low && quota(0.05).level == .low && quota(0.049).level == .critical)
    }

    @Test func theResetTimeIsLeftOutOnceItPassed() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func text(_ seconds: Double) -> String? { ChatGPTAccount.Quota(left: 0.5, resets: now.addingTimeInterval(seconds)).resetText(now: now) }
        #expect(text(-1) == nil)
        #expect(text(60 * 60 * 48)?.contains(",") == true)  // another day names the day
        #expect(text(1)?.hasPrefix("Resets ") == true)
    }

    // MARK: Brains

    @Test func brainsHaveWorkingSpecs() {
        #expect(BrainCatalog.choice(id: nil) == BrainCatalog.local)
        #expect(BrainCatalog.choice(id: "gone") == BrainCatalog.local)
        #expect(BrainCatalog.chatGPT.spec(model: "") == "codex:gpt-6.1-terra")
        #expect(BrainCatalog.choice(id: "deepseek").spec(model: " ") == "deepseek:deepseek-flash")
        #expect(BrainCatalog.choice(id: "ollama") == BrainCatalog.local)
        #expect(Set(BrainCatalog.all.map(\.id)).count == BrainCatalog.all.count)
        let gateway = BrainCatalog.choice(id: "vercel-ai-gateway")
        #expect(gateway.spec(model: "") == "vercel-ai-gateway:moonshotai/kimi-k3.1-pro")
        #expect(BrainCatalog.keyAccounts.contains("AI_GATEWAY_API_KEY"))
        #expect(!BrainCatalog.keyAccounts.contains("TYPESAFE_API_KEY") && BrainCatalog.keyAccounts.contains("SUBQ_API_KEY") && BrainCatalog.keyAccounts.contains("DEEPSEEK_API_KEY"))
        #expect(BrainCatalog.effectiveMode(.drive, brain: BrainCatalog.choice(id: "fake")) == .dryRun)
        #expect(BrainCatalog.effectiveMode(.drive, brain: BrainCatalog.chatGPT) == .drive)
    }

    // MARK: Overlay color by voice

    @Test(arguments: [("Make the overlay emerald.", OverlayColor.emerald), ("set overlay color to amber", .amber), ("Overlay color rose", .rose),
                      ("change overlay to high contrast", .highContrast), ("Overlay, cyan", .cyan), ("Overlay, sky", .cyan), ("Set my overlay colour to high-contrast, please!", .highContrast)])
    func shortRequestsSetTheOverlayColor(_ said: String, _ color: OverlayColor) {
        #expect(OverlayColor.requested(in: said) == color)
    }

    @Test(arguments: ["", "emerald", "overlay", "make the overlay purple", "make the button emerald", "search for overlay color rose gold",
                      "make the overlay emerald and open Notes", "write an email about the overlay amber", "make the overlay rosewood"])
    func otherWordsGoToTheBrain(_ said: String) {
        #expect(OverlayColor.requested(in: said) == nil)
    }

    @Test func decisionModelsHaveTheDocumentedSpecs() {
        #expect(DecisionModel.allCases.map { $0.spec(server: "http://127.0.0.1:8000") }
            == ["systemone:http://127.0.0.1:8000", "local", "openai:gpt-6-luna", "subq:subq-snap-1.3"])
        #expect(DecisionModel.standard == .server && DecisionModel.standard.name == "OpenDecider nano (local)")
        #expect(DecisionModel.server.spec(server: "nonsense") == "systemone:http://127.0.0.1:8000")
        #expect(DecisionModel.serverURL(" https://decide.example/ ") == "https://decide.example/")
        #expect(DecisionModel.serverURL("file:///etc/passwd") == nil && DecisionModel.serverURL("http://") == nil)
    }
}

@MainActor @Suite struct ApprovalTests {
    @Test func approvalsOffAnswersYesAndOtherwiseThePillAsks() {
        #expect(ClientSession.answer(policy: true, canAsk: true) == true)
        #expect(ClientSession.answer(policy: nil, canAsk: true) == nil)
        #expect(ClientSession.answer(policy: false, canAsk: true) == nil)
        #expect(ClientSession.answer(policy: nil, canAsk: false) == false)  // nobody to ask means no
        #expect(ClientSession.answer(policy: true, canAsk: false) == true)
    }

    @Test func aNewInstallAsksAndTheChoiceIsKept() {
        let name = "approval-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let state = AppState(defaults: defaults, history: nil)
        #expect(state.asksFirst)
        state.asksFirst = false
        #expect(!AppState(defaults: defaults, history: nil).asksFirst)
    }
}

@MainActor @Suite struct FirstRunTests {
    private func withState(_ body: (AppState) -> Void) {
        let name = "first-run-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(AppState(defaults: defaults, history: nil))
    }

    @Test func idleVoiceTabChangesImmediatelyAndSurvivesRelaunch() {
        withState { state in
            #expect(state.showIdleVoiceTab)
            let pill = state.overlay.pill
            pill.show(hidesWhenIdle: !state.showIdleVoiceTab)
            defer { pill.hide() }
            #expect(pill.panel.isVisible)
            state.showIdleVoiceTab = false
            #expect(!pill.panel.isVisible)
            #expect(!AppState(defaults: state.defaults, history: nil).showIdleVoiceTab)
            state.showIdleVoiceTab = true
            #expect(pill.panel.isVisible)
            #expect(AppState(defaults: state.defaults, history: nil).showIdleVoiceTab)
        }
    }

    @Test func aTypedRequestStaysInTheBoxUntilTheBrainIsConnected() {
        withState { s in
            s.status = .connecting
            s.draft = "Reply to Priya that Thursday works"
            s.sendDraft()
            #expect(s.draft == "Reply to Priya that Thursday works")
            s.draft = "  \n"
            s.sendDraft()
            #expect(s.draft.isEmpty)
        }
    }

    @Test func aFreshInstallUsesLocalModelsAndStartsAtPermissions() {
        withState { s in
            #expect(s.brainChoice == BrainCatalog.local)
            #expect(s.engineEnabled)
            #expect(s.localVoiceEnabled)
            #expect(!s.onboarded)
            #expect(s.onboardingStep == 0)
        }
    }

    @Test func managedClientRequiresPlannerPolicyBeforeAcceptingSession() {
        var config = SessionConfig()
        config.requiresAppPlannerPolicy = true
        config.captureEnabled = false
        let session = ClientSession(config: config)
        defer { session.close() }

        var rejected = false
        session.events.disconnected = { _ in rejected = true }
        session.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: [
            "session": "legacy", "model_configuration": ["workflow": "loopback"],
        ]))
        #expect(rejected)
        #expect(session.sessionID == nil)

        session.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: [
            "session": "managed", "app_planner_policy": 1, "planner_status": "setup_required",
        ]))
        #expect(session.sessionID == "managed")
    }

    @Test func cloudRequiresConsentAndProviderChangesRevokeIt() {
        withState { state in
            let gateway = BrainCatalog.choice(id: "vercel-ai-gateway")
            state.savedKeys.insert("AI_GATEWAY_API_KEY")
            state.select(brain: gateway)
            #expect(state.providerSpec == "none:")
            #expect(!state.plannerReady)
            state.defaults.set(gateway.spec(model: ""), forKey: "plannerConsentV1")
            let previousConsent = AppState(defaults: state.defaults, history: nil)
            #expect(previousConsent.providerSpec == "none:")
            state.setPlannerConsent(true)
            #expect(state.providerSpec == gateway.spec(model: ""))
            #expect(!state.plannerReady)
            let relaunched = AppState(defaults: state.defaults, history: nil)
            #expect(relaunched.hasPlannerConsent)
            relaunched.select(brain: BrainCatalog.chatGPT)
            #expect(!relaunched.hasPlannerConsent)
            #expect(relaunched.providerSpec == "none:")
        }
    }

    @Test func gatewayModelSelectionPersistsAndRequiresConsentForTheNewModel() {
        withState { state in
            let gateway = BrainCatalog.choice(id: "vercel-ai-gateway")
            state.savedKeys.insert("AI_GATEWAY_API_KEY")
            state.select(brain: gateway)
            state.setPlannerConsent(true)

            let flash = "zai/glm-5.3-flash"
            state.pick(model: flash, for: gateway)
            let relaunched = AppState(defaults: state.defaults, history: nil)
            #expect(relaunched.model(for: gateway) == flash)
            #expect(!relaunched.hasPlannerConsent)
            #expect(relaunched.providerSpec == "none:")
        }
    }

    @Test func choosingAGatewayModelCanApproveAndVerifyItInOneAction() {
        withState { state in
            let gateway = BrainCatalog.choice(id: "vercel-ai-gateway")
            state.select(brain: gateway)
            let flash = "zai/glm-5.3-flash"
            state.pick(model: flash, for: gateway, connectsPlanner: true)
            #expect(!state.hasPlannerConsent)

            state.savedKeys.insert("AI_GATEWAY_API_KEY")
            state.pick(model: flash, for: gateway, connectsPlanner: true)
            #expect(state.providerSpec == gateway.spec(model: flash))
            #expect(state.defaults.string(forKey: "automaticCloudPlannerCheck") == state.providerSpec)
            #expect(!state.plannerReady)

            let other = "moonshotai/kimi-k3.1-pro"
            state.pick(model: other, for: gateway, connectsPlanner: true)
            #expect(state.providerSpec == gateway.spec(model: other))
            #expect(state.defaults.string(forKey: "automaticCloudPlannerCheck") == state.providerSpec)
            #expect(!state.plannerReady)
        }
    }

    @Test func relaunchUsesDefaultBackupWhenNoCurrentPreferenceWasSaved() {
        withState { previous in
            let defaults = previous.defaults
            defaults.set("vercel-ai-gateway", forKey: "brain")
            defaults.set(["openai": "configured-cloud-model"], forKey: "models")
            defaults.set(true, forKey: "liveVideo")
            defaults.set("openAI", forKey: "decider")

            let relaunched = AppState(defaults: defaults, history: nil)
            #expect(relaunched.brainChoice == BrainCatalog.local)
            #expect(relaunched.model(for: BrainCatalog.choice(id: "openai")) == "configured-cloud-model")
            #expect(!relaunched.liveVideo)
            #expect(relaunched.brainEnvironment()[DecisionModel.variable] == "local")
        }
    }

    @Test func claudeStartsWithOpusAndNeedsAKey() {
        withState { s in
            s.brainID = BrainCatalog.claude.id
            #expect(s.model(for: BrainCatalog.claude) == "claude-opus-5-5")
            #expect(s.providerSpec == "none:")
            #expect(s.missingKey == "Claude needs an API key.")
        }
    }

    @Test func savedPlannerCredentialsDoNotBlockSeparateBrains() {
        withState { s in
            s.status = .connected
            s.brainID = BrainCatalog.claude.id
            #expect(s.missingKey == "Claude needs an API key.")

            s.brainURL = "wss://example.invalid/v1/session"
            #expect(s.modelPreferenceScope == .remote && s.missingKey == nil)

            s.brainURL = "ws://127.0.0.1:8766/v1/session"
            s.reusedExistingBrain = true
            #expect(s.modelPreferenceScope == .existingLocal && s.missingKey == nil)

            s.autoStartBrain = false
            #expect(s.modelPreferenceScope == .manualLocal && s.missingKey == nil)
            #expect(s.liveProblem == "Live video needs a Gemini API key.")
        }
    }

    @Test func chatGPTSetupNoticeOnlyAppliesToTheManagedPlanner() {
        withState { s in
            s.brainID = BrainCatalog.chatGPT.id
            s.status = .connected
            s.account = ChatGPTAccount(installed: true, signedIn: false)
            #expect(s.missingChatGPTSetup == "Sign in with ChatGPT to use your plan.")

            s.autoStartBrain = false
            #expect(s.missingChatGPTSetup == nil)

            s.autoStartBrain = true
            s.account = ChatGPTAccount(installed: false, signedIn: false)
            #expect(s.missingChatGPTSetup == "ChatGPT needs the Codex tool.")

            s.account = ChatGPTAccount(installed: true, signedIn: true)
            #expect(s.missingChatGPTSetup == nil)
        }
    }

    @Test func voiceModelDirectoryRecoversFromADanglingLinkAndPreservesAWorkingLink() throws {
        let files = FileManager.default
        let parent = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: parent) }
        let oldCache = parent.appendingPathComponent("old-cache")
        let models = parent.appendingPathComponent("models")
        try files.createDirectory(at: oldCache, withIntermediateDirectories: false)
        try files.createSymbolicLink(at: models, withDestinationURL: oldCache)

        try FluidVoice.prepareModelDirectory(models)
        #expect(try files.destinationOfSymbolicLink(atPath: models.path) == oldCache.path)

        try files.removeItem(at: oldCache)
        try FluidVoice.prepareModelDirectory(models)
        try files.createDirectory(at: models.appendingPathComponent("test-model"), withIntermediateDirectories: false)
        #expect(!files.fileExists(atPath: oldCache.path))
    }

    @Test func missingParakeetMLXInstallExplainsHowToRestoreItBeforePreparingModels() async {
        let models = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            _ = try await FluidVoice.load(.parakeetMLX, models) { _ in }
            Issue.record("Expected a missing ParakeetMLX installation error")
        } catch {
            #expect(error.localizedDescription.contains("scripts/setup-local-ai.sh --voice-only"))
        }
        #expect(!FileManager.default.fileExists(atPath: models.path))
    }

    @Test func theVoiceModelIsFoundWhereItIsKept() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voice-test-\(UUID().uuidString)")
        #expect(!ParakeetVoiceEngine.onDisk(.unified, in: folder))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("parakeet-unified-en-0.6b"), withIntermediateDirectories: true)
        #expect(ParakeetVoiceEngine.onDisk(.unified, in: folder) && !ParakeetVoiceEngine.onDisk(.v3, in: folder))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("parakeet-tdt-0.6b-v3"), withIntermediateDirectories: true)
        #expect(ParakeetVoiceEngine.onDisk(.v3, in: folder))
    }
}
