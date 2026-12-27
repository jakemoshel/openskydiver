import SkydriftClient
import SkydriftCore
import SwiftUI

/// OpenSkyDiver preferences and model activity. Every control here changes something real, at once.
struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case general = "General", voice = "Voice", models = "Models", logs = "Model Logs", overlay = "Safety", system = "System"

        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .general: return "slider.horizontal.3"
            case .voice: return "mic"
            case .models: return "cpu"
            case .logs: return "list.bullet.rectangle"
            case .overlay: return "viewfinder"
            case .system: return "gearshape"
            }
        }
    }

    static let size = CGSize(width: 720, height: 510)

    @ObservedObject var state: AppState
    var openHistory: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            SkySegments("Settings", selection: $state.settingsPane, options: Pane.allCases.map {
                ($0, $0 == .logs ? "Activity" : $0.rawValue)
            })
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Sky.Space.xl)
            .padding(.vertical, Sky.Space.m)
            Hairline()
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(state.settingsPane == .logs ? "Task activity" : state.settingsPane.rawValue)
                        .font(.system(size: 23, weight: .semibold))
                        .foregroundStyle(Sky.ink).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button(state.updateTitle) { state.checkForUpdates() }
                        .disabled(state.updateProgress != nil)
                }
                .padding(.horizontal, Sky.Space.xl).padding(.top, Sky.Space.l)
                ScrollView {
                    VStack(spacing: Sky.Space.m) {
                        switch state.settingsPane {
                        case .general: GeneralPane(state: state, openHistory: openHistory)
                        case .voice: VoicePane(state: state)
                        case .models: ModelsPane(state: state)
                        case .logs: LogsPane(isSample: state.isSample)
                        case .overlay: OverlayPane(state: state)
                        case .system: SystemPane(state: state)
                        }
                    }
                    .padding(.horizontal, Sky.Space.xl)
                    .padding(.vertical, Sky.Space.l)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(Sky.panel)
        .font(Sky.body)
        .tint(Sky.live)
        .buttonStyle(SkyButton())
        .frame(minWidth: 640, idealWidth: Self.size.width, minHeight: 440, idealHeight: Self.size.height)
        .onAppear {
            state.permissions.watch()
            state.refreshAccount()
        }
        .onDisappear { state.permissions.unwatch() }
    }
}

// MARK: - Parts

/// A setting's name with one line about what it does now.
struct RowLabel: View {
    let title: String
    var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(Sky.body).foregroundStyle(Sky.ink)
            if let note { Text(note).font(Sky.small).foregroundStyle(Sky.ink2).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

/// A setting on one row, its control centered on the right.
struct SettingRow<Control: View>: View {
    let title: String
    var note: String?
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: Sky.Space.l) {
            RowLabel(title: title, note: note).layoutPriority(1)
            Spacer(minLength: 0)
            control
        }
        .frame(minHeight: 32)
    }
}

/// Settings that belong together.
private struct Card<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.m) { content }
            .padding(Sky.Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlayPanel()
    }
}

// MARK: - Panes

private struct GeneralPane: View {
    @ObservedObject var state: AppState
    let openHistory: () -> Void
    @State private var confirmsReset = false

    var body: some View {
        Card {
            SettingRow(title: "Mouse speed", note: state.mouseSpeed == .fast ? "In Drive, the pointer jumps straight to its target."
                       : "In Drive, the pointer glides, so you can follow it.") {
                SkySegments("Mouse speed", selection: $state.mouseSpeed, options: [(.fast, "Fast"), (.slow, "Slow")])
            }
        }
        Card {
            SettingRow(title: "Drawing color") {
                DrawingColorControl(color: $state.overlayColor)
            }
        }
        Card {
            HStack(alignment: .lastTextBaseline) {
                RowLabel(title: "Custom instructions", note: "Sent with each request, for example “Answer in German”.")
                Spacer()
                Text("\(state.instructions.count) / \(AppState.instructionLimit)").font(Sky.data).foregroundStyle(Sky.ink2)
            }
            TextEditor(text: $state.instructions)
                .font(Sky.body)
                .scrollContentBackground(.hidden)
                .scrollIndicators(.never)
                .padding(.vertical, 6)
                .padding(.horizontal, 3)
                .frame(height: 112)
                .background { RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous).fill(Sky.composer) }
                .accessibilityLabel("Custom instructions")
        }
        Card {
            SettingRow(title: "Memory", note: "Your past tasks, kept on this Mac.") {
                HStack(spacing: Sky.Space.s) {
                    Button("History…", action: openHistory)
                    Button("Reset Memory…") { confirmsReset = true }
                }
            }
        }
        .confirmationDialog("Reset memory?", isPresented: $confirmsReset) {
            Button("Reset Memory", role: .destructive) { state.resetMemory() }
        } message: {
            Text("This deletes your task history and starts a fresh session. You cannot undo it.")
        }
    }
}

private struct DrawingColorControl: View {
    @Binding var color: OverlayColor
    @State private var hex = ""
    @FocusState private var editingHex: Bool

    private var pickerColor: Binding<Color> {
        Binding(get: { color.color }, set: { selection in
            guard let rgb = NSColor(selection).usingColorSpace(.sRGB) else { return }
            let red = UInt32((rgb.redComponent * 255).rounded())
            let green = UInt32((rgb.greenComponent * 255).rounded())
            let blue = UInt32((rgb.blueComponent * 255).rounded())
            color = .custom(red << 16 | green << 8 | blue)
        })
    }

    var body: some View {
        HStack(spacing: Sky.Space.s) {
            ColorPicker("Drawing color", selection: pickerColor, supportsOpacity: false)
                .labelsHidden()
            TextField("#38BDF8", text: $hex)
                .font(Sky.data)
                .frame(width: 86)
                .accessibilityLabel("Drawing color hex")
                .focused($editingHex)
                .onChange(of: hex) { _, value in
                    guard editingHex, let parsed = OverlayColor(rawValue: value),
                          case .custom = parsed, parsed.hex != color.hex else { return }
                    color = parsed
                }
                .onSubmit {
                    hex = color.hexString
                    editingHex = false
                }
        }
        .onAppear { hex = color.hexString }
        .onChange(of: color.rawValue) { _, _ in
            if !editingHex { hex = color.hexString }
        }
        .onChange(of: editingHex) { _, editing in
            if !editing { hex = color.hexString }
        }
    }
}

private struct VoicePane: View {
    @ObservedObject var state: AppState

    private var speech: SpeechModelReadiness {
        SpeechModelReadiness(version: state.voice.version, state: state.voice.modelState, filesFound: state.voiceOnDisk)
    }

    private var canDownloadSpeech: Bool { state.voice.modelState == .idle && !state.voiceOnDisk }

    var body: some View {
        Card {
            SettingRow(title: "Activation", note: state.activation == .handsFree ? "Tap once to talk, again to turn it off."
                       : "Hold to speak, release to send. Hold again to redirect a running task.") {
                SkySegments("Activation", selection: $state.activation, options: [(.handsFree, "Hands-free"), (.holdToTalk, "Hold to talk")])
            }
            Hairline()
            SettingRow(title: "Show Voice tab when idle", note: "Keep Start on screen when the microphone is off.") {
                Toggle("Show Voice tab when idle", isOn: $state.showIdleVoiceTab)
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
            Hairline()
            if state.activation == .handsFree && !state.liveVideo {
                SettingRow(title: "Require wake phrase", note: "In busy rooms, start each request with “Hey OpenSkyDiver”.") {
                    Toggle("Require wake phrase", isOn: $state.requireWakePhrase)
                        .toggleStyle(.switch).controlSize(.small).labelsHidden()
                }
                Hairline()
            }
            SettingRow(title: "Shortcut", note: "Works in every app.") { ShortcutRecorder(shortcut: state.shortcut) { state.changeShortcut?($0) } }
            if state.shortcutTaken { Warning("Another app uses this shortcut. Choose a different one.") }
        }
        Card {
            SettingRow(title: "Speech model", note: "Runs locally in English.") {
                if state.voice.modelState == .idle, !state.voiceOnDisk {
                    Button("Download") { state.prepareVoice() }
                } else {
                    Text("Parakeet v3 (8-bit)")
                }
            }
            VoiceModelView(voice: state.voice)
        }
        Card {
            HStack(alignment: .lastTextBaseline) {
                RowLabel(title: "Custom words", note: "Fix names or jargon your speech model mishears, one per line.")
                Spacer()
                Text("\(CustomWords.parse(state.customWords).count) / \(CustomWords.maxEntries)")
                    .font(Sky.data).foregroundStyle(Sky.ink2)
            }
            ZStack(alignment: .topLeading) {
                if state.customWords.isEmpty {
                    Text("linear = Linear\nfigma = Figma")
                        .font(Sky.body)
                        .foregroundStyle(Sky.ink2.opacity(0.6))
                        .padding(.vertical, 6)
                        .padding(.horizontal, 8)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $state.customWords)
                    .font(Sky.body)
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(.never)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 3)
            }
            .frame(height: 92)
            .background { RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous).fill(Sky.composer) }
            .accessibilityLabel("Custom words")
        }
    }
}

private struct ModelsPane: View {
    @ObservedObject var state: AppState
    @State private var install: BrainLaunch.Install?


    private var brainScopeNote: String? {
        switch state.modelPreferenceScope {
        case .managed: return nil
        case .existingLocal: return "The running brain uses its own model settings. These choices apply when OpenSkyDiver starts the brain."
        case .manualLocal: return "Automatic brain startup is off."
        case .remote: return "The brain address points outside this Mac."
        }
    }

    var body: some View {
        if let brainScopeNote {
            Text(brainScopeNote).font(Sky.small).foregroundStyle(Sky.ink2)
        }
        Card { PlannerSetup(state: state, canDisconnect: true) }
        Card {
            SettingRow(title: "Engine", note: "Checks whether a spoken request is ready using the local timing server on port 8001.") {
                Toggle("Engine", isOn: $state.engineEnabled)
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
                    .disabled(!state.modelPreferenceScope.appliesNow)
            }
            Hairline()
            SettingRow(title: "Parakeet v3 (8-bit)", note: "Turns your speech into text on this Mac. Turn it off to disable local voice input.") {
                Toggle("Parakeet v3 (8-bit)", isOn: $state.localVoiceEnabled)
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
            Hairline()
            SettingRow(title: "Local speech", note: speech.model) {
                HStack(spacing: Sky.Space.s) {
                    if case .downloading = state.voice.modelState {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                    }
                    Text(speech.status).foregroundStyle(Sky.ink2)
                }
            }
        }
        if state.brainID != "gemini" {
            Card {
                RowLabel(title: "Live video key", note: "Live video uses Gemini separately from your planner choice.")
                KeyField(state: state, account: AppState.liveKey, hint: "Gemini has a free tier: aistudio.google.com/apikey")
            }
        }
        Card {
            SettingRow(title: "Use it from your own agent", note: "Copy a command, paste it in Terminal, then ask that agent to use OpenSkyDiver. It runs on the plan you already have.") {
                HStack(spacing: Sky.Space.s) {
                    ForEach(BrainLaunch.Agent.allCases, id: \.self) { agent in
                        let command = BrainLaunch.mcpCommand(for: agent, install: install)
                        CopyButton(text: command, title: agent.name).help(command)
                    }
                }
            }
        }
    }

    private var speech: SpeechModelReadiness {
        SpeechModelReadiness(version: state.voice.version, state: state.voice.modelState, filesFound: state.voiceOnDisk)
    }

}

private struct OverlayPane: View {
    @ObservedObject var state: AppState
    @State private var server = ""
    @State private var showsAdvanced = false

    private static let decisionDocs = URL(string: "https://github.com/jakemoshel/openskydiver/blob/main/docs/decision-models.md")!

    var body: some View {
        Card {
            SettingRow(title: "Ask before risky steps",
                       note: state.asksFirst ? "Waits for your click before it sends, posts, buys, or deletes."
                           : "Off: it sends, posts, buys, and deletes without asking. Press Esc twice to stop it.") {
                Toggle("Ask before risky steps", isOn: $state.asksFirst)
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
        }
        Card {
            DisclosureGroup("Advanced model settings", isExpanded: $showsAdvanced) {
                VStack(alignment: .leading, spacing: Sky.Space.m) {
                    SettingRow(title: "Decision model", note: "Checks that each step is safe, helps choose what to click, and filters out speech that is not for OpenSkyDiver.") {
                        SkyMenu("Decision model", selection: Binding(get: { state.decider }, set: {
                            state.decider = $0
                            state.restartBrain()
                        }), options: DecisionModel.allCases.map { ($0, $0.name) })
                    }
                    if state.decider == .server {
                        SettingRow(title: "Address") {
                            TextField("Address", text: $server, prompt: Text(DecisionModel.defaultServer)).onSubmit {
                                guard let url = DecisionModel.serverURL(server) else { return }
                                state.deciderServer = url
                                state.restartBrain()
                            }
                            .skyField()
                            .frame(width: 240)
                        }
                        if DecisionModel.serverURL(server) == nil { Warning("Enter an address such as \(DecisionModel.defaultServer)") }
                        DecisionServerRow(state: state)
                        DecisionModelDownload(state: state, installer: state.deciderInstaller)
                    }
                    if let account = state.decider.keyAccount {
                        KeyField(state: state, account: account, hint: "Screenshots go to this service. Without a key, the built-in rules decide.")
                    }
                    Hairline()
                    Link("Compare the models", destination: Self.decisionDocs)
                        .buttonStyle(Pressable()).font(Sky.body).foregroundStyle(Sky.live)
                }
                .padding(.top, Sky.Space.m)
            }
        }
        .onAppear { server = state.deciderServer }
    }
}

/// Whether the local decision server runs, and how to install it. Once it is
/// installed, Skydrift starts it by itself.
private struct DecisionServerRow: View {
    /// What to ask, and how often the user asked again.
    private struct Probe: Equatable {
        var server: String
        var attempt: Int
    }

    @ObservedObject var state: AppState
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.s) {
            HStack(spacing: Sky.Space.s) {
                HStack(spacing: Sky.Space.s) {
                    Circle().fill(running ? Sky.running : Sky.ink2.opacity(0.5)).frame(width: 8, height: 8)
                    Text(words).font(Sky.body).foregroundStyle(running ? Sky.ink : Sky.ink2).lineLimit(1).truncationMode(.middle).help(words)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                Button("Refresh") { attempt += 1 }
            }
            if state.deciderHealth == .notRunning, DecisionModel.startsWithCommand(state.deciderServer) {
                CommandRow(command: DecisionModel.serverCommand)
                Text("Run this in Terminal, in the OpenSkyDiver folder. Until it runs, the built-in rules decide.").font(Sky.small).foregroundStyle(Sky.ink2)
            }
        }
        .task(id: Probe(server: state.deciderServer, attempt: attempt)) { await state.checkDecider() }
    }

    private var running: Bool {
        if case .running = state.deciderHealth { return true }
        return false
    }

    private var words: String {
        switch state.deciderHealth {
        case .running(let model?): return "Running: \(model)"
        case .running(nil): return "Running"
        case .notRunning where DecisionModel.startsWithCommand(state.deciderServer) && !state.deciderProcess.installed:
            return "Not installed. Run: \(DecisionModel.serverCommand)"
        case .notRunning: return "Not running"
        case .starting: return "Loading model"
        case .unknown: return "Cannot check this address without https"
        case nil: return "Checking"
        }
    }
}

private struct DecisionModelDownload: View {
    @ObservedObject var state: AppState
    @ObservedObject var installer: DeciderInstaller

    var body: some View {
        if DecisionModel.startsWithCommand(state.deciderServer) {
            switch installer.state {
            case .missing:
                if !state.deciderProcess.installed {
                    Button("Download local decision model") { installer.install() }
                }
            case .installingTools, .downloadingModel:
                HStack(spacing: Sky.Space.s) {
                    ProgressView().controlSize(.small)
                    Text("Preparing local decision model").font(Sky.small).foregroundStyle(Sky.ink2)
                }
            case .failed(let reason):
                Warning(reason)
                Button("Retry download") { installer.install() }
            case .ready:
                EmptyView()
            }
        }
    }
}

private struct SystemPane: View {
    @ObservedObject var state: AppState
    @State private var brainURL = ""

    var body: some View {
        Card {
            ForEach(PermissionsModel.Kind.allCases) { kind in
                PermissionRow(kind: kind, permissions: state.permissions)
                if kind != PermissionsModel.Kind.allCases.last { Hairline() }
            }
            if !state.permissions.granted.contains(.accessibility) || !state.permissions.granted.contains(.screen) {
                Hairline()
                PermissionRescueRow()
            }
        }
        Card {
            SettingRow(title: "Brain address") {
                TextField("Brain address", text: $brainURL, prompt: Text(Skydrift.defaultBrainURL)).onSubmit {
                    let url = brainURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    state.brainURL = url.isEmpty ? Skydrift.defaultBrainURL : url
                    brainURL = state.brainURL
                    state.restartBrain()
                }
                .skyField()
                .frame(width: 240)
            }
            Hairline()
            SettingRow(title: "Start the brain with OpenSkyDiver") {
                Toggle("Start the brain with OpenSkyDiver", isOn: $state.autoStartBrain)
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
            if let note = state.brainNote { Text(note).font(Sky.small).foregroundStyle(Sky.ink2) }
        }
        .onAppear { brainURL = state.brainURL }
        VoiceFastPathsCard(state: state)
        Card {
            SettingRow(title: "Version") { Text(Skydrift.version).font(Sky.data).foregroundStyle(Sky.ink2).textSelection(.enabled) }
        }
    }
}

private struct VoiceFastPathsCard: View {
    @ObservedObject var state: AppState

    private var speech: SpeechModelReadiness {
        SpeechModelReadiness(version: state.voice.version, state: state.voice.modelState, filesFound: state.voiceOnDisk)
    }

    private var connected: Bool { state.status == .connected }

    private func shortcutRow(_ title: String, trigger: VoiceShortcutEligibility.Trigger, supported: Bool) -> some View {
        let config = state.session?.config
        let eligibility = VoiceShortcutEligibility(
            trigger: trigger, liveVideo: state.liveVideo, handsFree: state.activation == .handsFree,
            microphoneAllowed: state.permissions.granted.contains(.microphone),
            screenAllowed: state.permissions.granted.contains(.screen),
            connected: connected, negotiated: connected && supported,
            drive: config?.mode == .drive && config?.driveConsent == true && config?.targetApp == nil,
            modelLoaded: state.voice.modelState == .ready,
            listening: state.voice.state == .listening || state.voice.state == .hearing
        )
        let support = connected ? (supported ? "Supported by the connected brain" : "The connected brain did not advertise support")
            : "Brain support not checked"
        return SettingRow(title: title, note: support) {
            Text(eligibility.rawValue).foregroundStyle(Sky.ink2)
                .multilineTextAlignment(.trailing)
        }
    }

    private func modelRow(_ title: String, note: String, status: ModelRoutingConfiguration.Status) -> some View {
        SettingRow(title: title, note: note) {
            Text(Self.modelStatus(status))
                .foregroundStyle(Sky.ink2)
                .multilineTextAlignment(.trailing)
        }
    }

    private static func modelStatus(_ status: ModelRoutingConfiguration.Status) -> String {
        switch status {
        case .loopback: return "Loopback configured"
        case .nonLoopback: return "Network endpoint configured"
        case .notConfigured: return "Not configured"
        case .nonLoopbackUnsupported: return "Requires a loopback endpoint"
        case .imagesDisabled: return "Image input not enabled"
        case .unsupported: return "Unsupported configuration"
        case .builtIn: return "Built-in rules"
        case .scripted: return "Scripted"
        case .unknown: return "Not reported"
        }
    }

    var body: some View {
        Card {
            Text("Voice fast paths").font(Sky.strong).foregroundStyle(Sky.ink)
                .accessibilityAddTraits(.isHeader)
            SettingRow(title: "Local speech", note: speech.model) {
                Text(speech.status).foregroundStyle(Sky.ink2)
            }
            Hairline()
            shortcutRow("Wake shortcuts", trigger: .wakePhrase, supported: state.session?.supportsWakeShortcutPreview == true)
            Hairline()
            shortcutRow("Hold to Talk shortcuts", trigger: .holdToTalk, supported: state.session?.supportsHeldShortcutPreview == true)
            Hairline()
            if connected, let models = state.modelConfiguration {
                modelRow("OpenDive speech timing", note: "Optional readiness check for Hold to Talk.", status: models.timing)
                Hairline()
                modelRow("Vision decision", note: "Optional screenshot questions for a loopback server.", status: models.vision)
                Hairline()
                modelRow("Text decisions", note: "Small routing and risk questions.", status: models.textDecider)
                Hairline()
                modelRow("Cloud planner", note: "Configured cloud planning provider.", status: models.planner)
                Hairline()
                Text("Configuration only. Loopback means on the brain’s host, not proof of offline inference. See Model Logs for actual calls. Exact shortcuts can run without a planner.")
                    .font(Sky.small).foregroundStyle(Sky.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                RowLabel(title: "Model configuration",
                         note: connected ? "The connected brain didn’t report configuration details. See Model Logs for actual calls."
                                         : "Connect to a brain to see its configuration.")
            }
        }
    }
}
