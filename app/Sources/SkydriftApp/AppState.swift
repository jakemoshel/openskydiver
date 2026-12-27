import AppKit
import Combine
import SkydriftClient
import SkydriftCore

enum ConnectionStatus: Equatable { case off, connecting, connected, unreachable(String) }

/// App-wide state. Settings persist in UserDefaults, history in Application
/// Support, API keys in the Keychain (never in files).
///
/// The session is in AppState+Session.swift, the ON/OFF switch and the
/// microphone in AppState+Voice.swift.
@MainActor
final class AppState: ObservableObject {
    @Published var updateProgress: String?
    var checkForUpdates: () -> Void = {}
    var updateTitle: String { updateProgress ?? "Check for Updates…" }

    // MARK: Settings

    /// Drive uses the real pointer. Background acts inside `targetApp` and never without one.
    @Published private(set) var mode: InputMode
    @Published private(set) var targetApp: String?
    /// Ask before steps that send, buy, or delete. Off approves every question unseen.
    @Published var asksFirst: Bool {
        didSet {
            defaults.set(asksFirst, forKey: "asksFirst")
            if asksFirst != oldValue { reconnect() }
        }
    }
    @Published var liveVideo: Bool
    @Published var engineEnabled: Bool {
        didSet {
            guard engineEnabled != oldValue else { return }
            defaults.set(engineEnabled, forKey: "engineEnabled")
            applyModelPreference()
        }
    }
    @Published var localVoiceEnabled: Bool {
        didSet {
            guard localVoiceEnabled != oldValue else { return }
            defaults.set(localVoiceEnabled, forKey: "localVoiceEnabled")
            if !localVoiceEnabled { turnOff() }
        }
    }
    @Published var plannerStatus: String?
    @Published private(set) var plannerConsent: String?
    @Published var brainID: String { didSet { defaults.set(brainID, forKey: "backupActionModel") } }
    /// The model picked for each brain; a missing one means the default.
    @Published var models: [String: String] { didSet { defaults.set(models, forKey: "models") } }
    @Published var brainURL: String { didSet { defaults.set(brainURL, forKey: "brainURL") } }
    @Published var autoStartBrain: Bool { didSet { defaults.set(autoStartBrain, forKey: "autoStartBrain") } }
    @Published var decider: DecisionModel { didSet { defaults.set(decider.rawValue, forKey: "decider") } }
    @Published var deciderServer: String { didSet { defaults.set(deciderServer, forKey: "deciderServer") } }
    @Published var showIdleVoiceTab: Bool {
        didSet {
            defaults.set(showIdleVoiceTab, forKey: "showIdleVoiceTab")
            overlay.pill.hidesWhenIdle = !showIdleVoiceTab
        }
    }
    @Published var requireWakePhrase: Bool {
        didSet { defaults.set(requireWakePhrase, forKey: "requireWakePhrase") }
    }
    @Published var activation: ParakeetVoiceEngine.Mode {
        didSet {
            defaults.set(activation.rawValue, forKey: "activation")
            guard activation != oldValue else { return }
            turnOff()
            voice.mode = activation
        }
    }
    @Published var mouseSpeed: MouseSpeed {
        didSet {
            defaults.set(mouseSpeed.rawValue, forKey: "mouseSpeed")
            session?.executor.mouseSpeed = mouseSpeed
        }
    }
    @Published var instructions: String {
        didSet {
            // The brain reads the first 1024 characters of the whole client state.
            if instructions.count > Self.instructionLimit { instructions = String(instructions.prefix(Self.instructionLimit)) }
            defaults.set(instructions, forKey: "instructions")
            session?.customInstructions = instructions
        }
    }
    @Published var customWords: String {
        didSet {
            defaults.set(customWords, forKey: "customWords")
            session?.customWords = CustomWords.parse(customWords)
        }
    }
    @Published var overlayColor: OverlayColor {
        didSet {
            defaults.set(overlayColor.rawValue, forKey: "overlayColor")
            overlay.model.overlayColor = overlayColor
        }
    }
    @Published var shortcut: Shortcut { didSet { defaults.set(try? JSONEncoder().encode(shortcut), forKey: "shortcut") } }
    @Published var onboarded: Bool { didSet { defaults.set(onboarded, forKey: "onboarded") } }
    @Published var onboardingStep: Int { didSet { defaults.set(onboardingStep, forKey: "onboardingStep") } }

    static let instructionLimit = 800

    // MARK: What is happening

    @Published var status: ConnectionStatus = .off
    /// Configuration reported by the current connection, never a health check.
    @Published var modelConfiguration: ModelRoutingConfiguration?
    @Published var reusedExistingBrain = false
    /// One line about the brain: that it starts, or what went wrong, in plain words.
    @Published var brainNote: String?
    @Published var live = false
    @Published var liveStatus: String?
    @Published var account: ChatGPTAccount?
    @Published var signingIn = false
    @Published var signInError: String?

    /// What the local decision server answered; nil while asking.
    @Published var deciderHealth: DecisionHealth?
    @Published var request: Request?
    @Published var tasks: [TaskRecord]
    @Published var draft = ""
    /// The pane Settings shows; it opens on the last one.
    @Published var settingsPane = SettingsView.Pane.general
    /// Keychain accounts that hold a key; the keys themselves stay there.
    @Published var savedKeys: Set<String> = []
    var changeShortcut: ((Shortcut) -> Void)?

    /// The shortcut belongs to another app.
    @Published var shortcutTaken = false

    /// The last thing the user asked, and how long until the first action was done.
    struct Request: Equatable {
        var text: String
        var spoken: Bool
        var start: Double
        var milliseconds: Int?
    }

    let defaults: UserDefaults
    let history: HistoryStore?
    let overlay = OverlayController()
    let brain = BrainProcess()
    let deciderProcess = DeciderProcess()
    let deciderInstaller: DeciderInstaller
    let voice: ParakeetVoiceEngine
    let mic = MicStreamer()
    let permissions: PermissionsModel
    var session: ClientSession?
    var pendingText: [String] = []
    var audioSeq: UInt32 = 0
    /// Identifies the newest `connect`; results of older ones are dropped.
    var connection = UUID()
    /// Speech that began while a question waited answers that question.
    var answering = false
    var spokenDraftConfirmation: String?
    /// Take the keyboard from the popover before the agent types, and give it back after.
    var lendKeys: () -> Void = OwnWindows.resignKeyFocus
    var returnKeys: () -> Void = {}
    var voiceKeyMonitors: [Any] = []
    private var changes: Set<AnyCancellable> = []

    /// Sample data for screenshots: nothing is saved, downloaded or asked.
    var isSample: Bool { history == nil }
    var voiceOnDisk: Bool { !isSample && ParakeetVoiceEngine.onDisk(voice.version) }

    init(defaults: UserDefaults = .standard, history: HistoryStore? = .standard) {
        self.defaults = defaults
        self.history = history
        permissions = PermissionsModel(defaults: defaults, sample: history == nil)
        deciderInstaller = history == nil ? DeciderInstaller(python: { nil }, weights: URL(fileURLWithPath: "/nowhere")) : DeciderInstaller()
        func stored<T: RawRepresentable>(_ key: String, _ fallback: T) -> T where T.RawValue == String {
            defaults.string(forKey: key).flatMap(T.init(rawValue:)) ?? fallback
        }
        let target = defaults.string(forKey: "targetApp")
        targetApp = target
        mode = target != nil && defaults.string(forKey: "mode") == InputMode.background.rawValue ? .background : .drive
        asksFirst = defaults.object(forKey: "asksFirst") as? Bool ?? true
        liveVideo = false
        engineEnabled = defaults.object(forKey: "engineEnabled") as? Bool ?? true
        localVoiceEnabled = defaults.object(forKey: "localVoiceEnabled") as? Bool ?? true
        if defaults.integer(forKey: "plannerMigration") < 1 {
            defaults.removeObject(forKey: "localWorkflowEnabled")
            defaults.removeObject(forKey: "cloudFirst")
            defaults.set(1, forKey: "plannerMigration")
        }
        plannerConsent = defaults.string(forKey: "fullDisplayPlanningAndReviewConsent")
        brainID = BrainCatalog.planners.first { $0.id == defaults.string(forKey: "backupActionModel") }?.id ?? ""
        models = defaults.dictionary(forKey: "models") as? [String: String] ?? [:]
        brainURL = defaults.string(forKey: "brainURL") ?? Skydrift.defaultBrainURL
        autoStartBrain = defaults.object(forKey: "autoStartBrain") as? Bool ?? true
        let savedDecider: DecisionModel = stored("decider", .builtIn)
        let savedDeciderServer = defaults.string(forKey: "deciderServer") ?? DecisionModel.defaultServer
        let localDecider = BrainLaunch.localEndpoint(savedDeciderServer) != nil
        decider = savedDecider == .server ? .server : .builtIn
        deciderServer = localDecider ? savedDeciderServer : DecisionModel.defaultServer
        showIdleVoiceTab = defaults.object(forKey: "showIdleVoiceTab") as? Bool ?? true
        requireWakePhrase = defaults.bool(forKey: "requireWakePhrase")
        activation = stored("activation", .handsFree)
        voice = ParakeetVoiceEngine(version: .parakeetMLX)
        mouseSpeed = stored("mouseSpeed", .fast)
        instructions = defaults.string(forKey: "instructions") ?? ""
        customWords = defaults.string(forKey: "customWords") ?? ""
        overlayColor = stored("overlayColor", .cyan)
        shortcut = defaults.data(forKey: "shortcut").flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) } ?? .standard
        onboarded = defaults.bool(forKey: "onboarded")
        onboardingStep = defaults.integer(forKey: "onboardingStep")
        tasks = history?.load() ?? []
        overlay.model.overlayColor = overlayColor
        voice.mode = activation
        if !isSample { savedKeys = Set(BrainCatalog.keyAccounts.filter(KeychainStore.has)) }
        connectVoice()
        permissions.onChange = { [weak self] changed in
            // A session decides what it may see and click when it opens.
            if !changed.isDisjoint(with: [.accessibility, .screen]) { self?.reconnect() }
        }
        // The server starts as soon as there is something to serve.
        deciderInstaller.onReady = { [weak self] in self?.syncDecider() }
        voice.$modelState.sink { [weak self] new in
            guard case .failed(let why) = new, self?.voice.isOn == true else { return }
            self?.overlay.model.showError("Voice model: \(why)")
        }.store(in: &changes)
        // Views read the voice engine, the installer and the permissions through this object.
        for change in [voice.objectWillChange, permissions.objectWillChange, deciderInstaller.objectWillChange] {
            change.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &changes)
        }
    }

    // MARK: - Cursor

    /// Drive or Background. False when Background still needs an app: ask for one.
    func choose(_ new: InputMode) -> Bool {
        guard new != .background || targetApp != nil else { return false }
        setCursor(new, targetApp)
        return true
    }

    /// nil is the whole screen, which only Drive can do.
    func choose(app: String?, background: Bool = false) {
        setCursor(app == nil ? .drive : background ? .background : mode, app)
    }

    private func setCursor(_ mode: InputMode, _ target: String?) {
        guard mode != self.mode || target != targetApp else { return }
        self.mode = mode
        targetApp = target
        defaults.set(mode.rawValue, forKey: "mode")
        defaults.set(target, forKey: "targetApp")
        reconnect()
    }

    // MARK: - Brain

    var brainChoice: BrainChoice { BrainCatalog.choice(id: brainID) }

    /// The picked model, else the default. ChatGPT accounts differ in what they
    /// may use, so there the default must be on the account's own list.
    func model(for brain: BrainChoice) -> String {
        if let picked = models[brain.id], !picked.isEmpty { return picked }
        guard brain == BrainCatalog.chatGPT, let first = account?.models.first,
              account?.models.contains(brain.defaultModel) == false else { return brain.defaultModel }
        return first
    }

    var selectedPlanner: String? {
        guard BrainCatalog.planners.contains(brainChoice) else { return nil }
        return brainChoice.spec(model: model(for: brainChoice))
    }

    var hasPlannerConsent: Bool {
        guard let selectedPlanner else { return false }
        return plannerConsent == selectedPlanner
    }

    var providerSpec: String {
        guard hasPlannerConsent, missingKey == nil else { return "none:" }
        return selectedPlanner ?? "none:"
    }

    var plannerReady: Bool { status == .connected && hasPlannerConsent && plannerStatus == "ready" }

    var plannerStatusText: String {
        if !modelPreferenceScope.appliesNow { return "An app-managed brain is required." }
        if selectedPlanner == nil { return "Choose a cloud planner." }
        if !hasPlannerConsent { return "Connect \(brainChoice.name)." }
        if let missingKey { return missingKey }
        if status == .connecting { return "Connecting…" }
        if let missingChatGPTSetup { return missingChatGPTSetup }
        switch plannerStatus {
        case "ready": return "Ready"
        case "checking": return "Checking the provider…"
        case "authentication_failed": return "Credentials rejected. Reconnect your account or update the key."
        case "model_unavailable": return "Model unavailable. Choose a model your account can use."
        case "rate_limited": return "Provider limit reached. Check your quota before retrying."
        case "offline": return "Could not reach the provider. Check your connection and retry."
        case "timeout": return "Provider timed out. Retry when ready."
        case "provider_unavailable": return "Provider unavailable. Retry when ready."
        case "malformed_output": return "The provider returned an unexpected response. Check the model and retry."
        case "endpoint_unsupported": return "Use the provider’s standard endpoint."
        case "verification_required":
            return brainChoice == BrainCatalog.chatGPT
                ? "Verify your account and model."
                : "API key saved. Credential and model verification is pending."
        default: return brainNote ?? "Cloud planner setup required."
        }
    }

    private static let automaticPlannerCheck = "automaticCloudPlannerCheck"

    func setPlannerConsent(_ accepted: Bool) {
        guard !accepted || selectedPlanner != nil else { return }
        if !accepted { defaults.removeObject(forKey: Self.automaticPlannerCheck) }
        plannerConsent = accepted ? selectedPlanner : nil
        defaults.set(plannerConsent, forKey: "fullDisplayPlanningAndReviewConsent")
        applyModelPreference()
    }

    /// Credential notices for the planner this app manages. A separate brain
    /// uses its own configuration, not this app's saved planner preferences.
    var missingKey: String? {
        guard modelPreferenceScope.appliesNow, let account = brainChoice.keyAccount,
              !savedKeys.contains(account) else { return nil }
        return "\(brainChoice.name) needs an API key."
    }

    var missingChatGPTSetup: String? {
        guard modelPreferenceScope.appliesNow, brainChoice == BrainCatalog.chatGPT,
              let account, !account.signedIn else { return nil }
        return account.installed ? "Sign in with ChatGPT to use your plan." : "ChatGPT needs the Codex tool."
    }

    /// What the brain is started with: only the keys its brain, its decision
    /// model and Live video use, as environment variables of that process.
    func brainEnvironment() -> [String: String] {
        let accounts = [brainChoice.keyAccount, decider.keyAccount, Self.liveKey].compactMap { $0 }
        var out = [DecisionModel.variable: decider.spec(server: deciderServer),
                   "SKYDRIFT_APP_PLANNER_CONSENT": hasPlannerConsent ? (plannerConsent ?? "") : "",
                   "SKYDRIFT_ENGINE_ENABLED": engineEnabled ? "1" : "0",
                   "SKYDRIFT_LOG_SESSIONS": "1", "SKYDRIFT_RUNS_DIR": AppLog.folder.path]
        for account in accounts { out[account] = KeychainStore.read(account: account) }
        return out
    }

    static let liveKey = "GEMINI_API_KEY"

    func connectCloudPlanner() {
        guard let selectedPlanner, missingKey == nil else { return }
        defaults.set(selectedPlanner, forKey: Self.automaticPlannerCheck)
        if hasPlannerConsent, status == .connected, let session, brainChoice != BrainCatalog.chatGPT, plannerStatus != "ready" {
            plannerStatus = "checking"
            session.verifyCloudPlanner()
        } else {
            setPlannerConsent(true)
        }
    }

    func checkCloudPlannerOnConnect() {
        guard hasPlannerConsent, brainChoice != BrainCatalog.chatGPT,
              defaults.string(forKey: Self.automaticPlannerCheck) == selectedPlanner,
              plannerStatus == "verification_required", let session else { return }
        plannerStatus = "checking"
        session.verifyCloudPlanner()
    }

    /// False when macOS refused. The brain restarts with the new key.
    func save(key: String, account: String, connectsPlanner: Bool = false) -> Bool {
        guard KeychainStore.save(key, account: account) else { return false }
        savedKeys.insert(account)
        if connectsPlanner {
            if let selectedPlanner { defaults.set(selectedPlanner, forKey: Self.automaticPlannerCheck) }
            setPlannerConsent(true)
        } else {
            restartBrain()
        }
        return true
    }

    func removeKey(account: String) {
        KeychainStore.delete(account: account)
        if !KeychainStore.has(account: account) { savedKeys.remove(account) }
        restartBrain()
    }

    func select(brain: BrainChoice) {
        guard brain.id != brainID else { return }
        brainID = brain.id
        setPlannerConsent(false)
    }

    /// An empty name goes back to the default.
    func pick(model name: String, for brain: BrainChoice, connectsPlanner: Bool = false) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let changed = name != model(for: brain)
        guard changed || (connectsPlanner && !plannerReady) else { return }
        models[brain.id] = name.isEmpty || name == brain.defaultModel && brain != BrainCatalog.chatGPT ? nil : name
        guard brain == brainChoice else { return }
        if connectsPlanner, modelPreferenceScope.appliesNow, missingKey == nil {
            connectCloudPlanner()
        } else if changed {
            setPlannerConsent(false)
        }
    }

    var modelPreferenceScope: BrainLaunch.ModelPreferenceScope {
        BrainLaunch.modelPreferenceScope(brainURL: brainURL, autoStart: autoStartBrain, reusedExisting: reusedExistingBrain)
    }

    private func applyModelPreference() {
        if modelPreferenceScope.appliesNow, !isSample { restartBrain() }
    }

    /// Start the installed local decision model when the brain will ask it, and
    /// stop the one this app started when it will not.
    func syncDecider() {
        guard !isSample else { return }
        deciderProcess.sync(wanted: decider == .server && DecisionModel.startsWithCommand(deciderServer)
                            && BrainLaunch.localEndpoint(brainURL) != nil)
    }

    /// Ask the local decision server whether it runs, and again while the one
    /// this app started still loads. Cancelled, it changes nothing.
    func checkDecider() async {
        guard !isSample else { return }
        deciderHealth = nil
        syncDecider()
        while !Task.isCancelled {
            let found = await DecisionHealth.check(deciderServer)
            guard !Task.isCancelled else { return }
            let loading = found == .notRunning && DecisionModel.startsWithCommand(deciderServer) && deciderProcess.running
            deciderHealth = loading ? .starting : found
            guard loading else { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    // MARK: - Memory

    /// Forget every task and start a fresh session.
    func resetMemory() {
        tasks = []
        history?.clear()
        request = nil
        pendingText = []
        overlay.model.clearCallouts()
        if session != nil { connect() }
    }
}
