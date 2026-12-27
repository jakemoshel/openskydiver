import SkydriftClient
import SkydriftCore
import SwiftUI

/// First-run setup for macOS permissions and the model connection.
struct OnboardingView: View {
    static let size = CGSize(width: 600, height: 556)
    private static let steps = 2

    @ObservedObject var state: AppState
    let finish: () -> Void

    private var step: Int { min(max(0, state.onboardingStep), Self.steps - 1) }

    private var checking: Bool { state.plannerStatus == "checking" || state.status == .connecting }

    private var canStart: Bool {
        state.selectedPlanner != nil && state.missingKey == nil &&
        state.missingChatGPTSetup == nil && state.modelPreferenceScope.appliesNow && !checking
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.m) {
            HStack {
                Text(step == 0 ? "Set up access" : "Set up models")
                    .font(Sky.title).foregroundStyle(Sky.ink).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("\(step + 1) / \(Self.steps)").font(Sky.data).foregroundStyle(Sky.ink2)
            }
            .padding(.horizontal, Sky.Space.xl)
            ProgressView(value: Double(step + 1), total: Double(Self.steps))
                .tint(Sky.live)
                .padding(.horizontal, Sky.Space.xl)
            ScrollView {
                Group {
                    switch step {
                    case 0: PermissionsStep(state: state)
                    default: BrainStep(state: state)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.horizontal, Sky.Space.xl)
            }
            Hairline()
            if step > 0, canStart, !state.hasPlannerConsent {
                Text(PlannerSetup.disclosure(for: state.brainChoice))
                    .font(Sky.body)
                    .foregroundStyle(Sky.ink2)
                    .padding(.horizontal, Sky.Space.xl)
            }
            buttons
                .padding(.horizontal, Sky.Space.xl)
        }
        .padding(.vertical, Sky.Space.l)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Sky.panel)
        .buttonStyle(SkyButton())
        .onAppear(perform: entered)
        .onChange(of: step) { _, _ in entered() }
        .onChange(of: state.plannerReady) { _, ready in
            if ready && step > 0 { finishSetup() }
        }
    }

    private var buttons: some View {
        HStack(spacing: Sky.Space.s) {
            if step > 0 { Button("Back") { state.onboardingStep = step - 1 }}
            if step == 0 {
                let count = state.permissions.granted.count
                Label("\(count) of \(PermissionsModel.Kind.allCases.count) allowed",
                      systemImage: state.permissions.missing ? "lock.shield" : "checkmark.circle.fill")
                    .font(Sky.body).foregroundStyle(Sky.live)
            }
            Spacer()
            if step == 0 {
                main("Continue") { state.onboardingStep = 1 }
            } else {
                main(checking ? "Connecting…" : "Get started") {
                    if state.plannerReady {
                        finishSetup()
                    } else {
                        state.connectCloudPlanner()
                    }
                }
                .disabled(!state.plannerReady && !canStart)
            }
        }
    }

    private func finishSetup() {
        guard state.plannerReady else { return }
        state.onboarded = true
        state.onboardingStep = 0
        finish()
    }

    private func main(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Sky.Space.s) {
                Text(title)
                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(SkyButton(fill: Sky.live))
        .keyboardShortcut(.defaultAction)
    }

    /// The brain answers the ChatGPT sign-in check, so it runs before that screen shows.
    private func entered() {
        guard step > 0 else { return }
        if state.status == .connected { state.refreshAccount() } else if state.status == .off { state.connect() }
    }
}

// MARK: - Permissions

private struct PermissionsStep: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.m) {
            Text(state.permissions.missing
                 ? "Choose Allow to ask macOS for access. If a row says Open Settings, turn on OpenSkyDiver there."
                 : "All permissions are on. You can change them in System Settings under Privacy & Security.")
                .font(Sky.body).foregroundStyle(Sky.ink2).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: Sky.Space.s) {
                ForEach(PermissionsModel.Kind.allCases) { kind in
                    PermissionRow(kind: kind, permissions: state.permissions)
                    if kind != PermissionsModel.Kind.allCases.last { Hairline() }
                }
                if PermissionsModel.canRelaunch && (!state.permissions.granted.contains(.accessibility) || !state.permissions.granted.contains(.screen)) {
                    Hairline()
                    DisclosureGroup("Add the app or recheck permissions") {
                        PermissionRescueRow().padding(.top, Sky.Space.s)
                    }
                    .font(Sky.body)
                }
            }
            .padding(Sky.Space.m)
            .skyCard()
            if state.voice.modelState == .idle, !state.voiceOnDisk {
                SettingRow(title: "Voice input", note: "Optional. Download speech recognition to speak instead of typing.") {
                    Button("Download") { state.prepareVoice() }
                }
                .padding(Sky.Space.m)
                .skyCard()
            }
            VoiceModelView(voice: state.voice)
        }
        .onAppear { state.permissions.watch() }
        .onDisappear { state.permissions.unwatch() }
    }
}

// MARK: - Brain

private struct BrainStep: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.m) {
            PlannerSetup(state: state, connectsOnboarding: true)
        }
    }
}

struct PlannerSetup: View {
    @ObservedObject var state: AppState
    var canDisconnect = false
    var connectsOnboarding = false
    @State private var model = ""
    private var gateway: Bool { state.brainChoice.id == "vercel-ai-gateway" }
    private var connectsFromPicker: Bool {
        !connectsOnboarding && gateway && state.missingKey == nil && state.modelPreferenceScope.appliesNow
    }

    static func disclosure(for brain: BrainChoice) -> String {
        let screen = "Planning and final review send full screenshots of the active display to \(brain.name). Planning may include accessibility labels, selected text and recent related requests and replies."
        if brain == BrainCatalog.chatGPT { return screen }
        return screen + " The app checks the connection with a synthetic image. Your provider may charge for these checks."
    }

    var body: some View {
        SettingRow(title: "Cloud planner", note: "General requests and requests with multiple steps require cloud setup.") {
            SkyMenu("Cloud planner", selection: Binding(get: { state.brainID }, set: { id in
                guard let choice = BrainCatalog.planners.first(where: { $0.id == id }) else { return }
                state.select(brain: choice)
            }), options: [("", "Choose a provider")] + BrainCatalog.planners.map { ($0.id, $0.name) })
        }
        if state.selectedPlanner != nil {
            if state.brainChoice == BrainCatalog.chatGPT {
                Hairline()
                ChatGPTSetup(state: state)
                if let models = state.account?.models, !models.isEmpty {
                    SettingRow(title: "Model") {
                        SkyMenu("Model", selection: Binding(get: { state.model(for: state.brainChoice) },
                            set: { state.pick(model: $0, for: state.brainChoice) }), options: models.map { ($0, $0) })
                    }
                }
            } else {
                Hairline()
                if let account = state.brainChoice.keyAccount {
                    KeyField(state: state, account: account,
                             hint: connectsOnboarding || state.savedKeys.contains(account)
                                ? state.brainChoice.hint : Self.disclosure(for: state.brainChoice),
                             connectsPlanner: !connectsOnboarding)
                }
                if gateway {
                    SettingRow(title: "Model") {
                        GatewayModelPicker(selection: Binding(
                            get: { state.model(for: state.brainChoice) },
                            set: { state.pick(model: $0, for: state.brainChoice, connectsPlanner: connectsFromPicker) }
                        ), connectDisclosure: connectsFromPicker
                            ? "Choosing a model connects it to Vercel AI Gateway. Planning and review send full screenshots. Planning may include accessibility labels, selected text and recent related requests and replies. The synthetic-image connection check may incur a charge."
                            : nil)
                    }
                } else {
                    DisclosureGroup("Model") {
                        TextField("Model", text: $model, prompt: Text(state.model(for: state.brainChoice)))
                            .onSubmit { state.pick(model: model, for: state.brainChoice) }
                            .skyField()
                            .frame(width: 220)
                    }
                }
            }
        }
        if connectsOnboarding {
            if state.hasPlannerConsent || !state.modelPreferenceScope.appliesNow {
                Hairline()
                SettingRow(title: state.plannerStatusText) { EmptyView() }
            }
        } else if !connectsFromPicker || state.hasPlannerConsent {
            connectionStatus
        }
        if canDisconnect && state.hasPlannerConsent {
            SettingRow(title: "Cloud access") {
                Button("Turn off planner") { state.setPlannerConsent(false) }
            }
        }
    }

    @ViewBuilder private var connectionStatus: some View {
        Hairline()
        let canConnect = state.selectedPlanner != nil && state.missingKey == nil &&
            state.modelPreferenceScope.appliesNow && !state.plannerReady &&
            state.plannerStatus != "checking" && state.status != .connecting
        SettingRow(title: state.plannerStatusText, note: canConnect && !connectsFromPicker && !state.hasPlannerConsent ? Self.disclosure(for: state.brainChoice) : nil) {
            if canConnect {
                Button(state.hasPlannerConsent ? "Retry connection" : "Connect") {
                    state.connectCloudPlanner()
                }
                .buttonStyle(SkyButton(fill: Sky.live, pill: true))
            }
        }
    }
}
