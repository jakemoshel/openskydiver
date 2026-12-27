import SkydriftClient
import SkydriftCore
import SwiftUI

/// The Overlay-styled menu-bar workspace popover: crisp header with live status,
/// floating composer card, problem notice if blocked, and expandable routing strip.
struct PopoverView: View {
    static let width: CGFloat = 480

    @ObservedObject var state: AppState
    @ObservedObject var buddy: BuddyModel
    let field: RequestFieldFocus
    let open: (AppWindow) -> Void
    /// The app menu is open because Background needs an app.
    @State private var expanded = false
    @State private var pickingApp = false
    @State private var showsControls: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var backgroundWaits = false

    init(state: AppState, buddy: BuddyModel, field: RequestFieldFocus, showsControls: Bool = false,
         open: @escaping (AppWindow) -> Void = { _ in }) {
        self.state = state
        self.buddy = buddy
        self.field = field
        self.open = open
        _showsControls = State(initialValue: showsControls)
    }

    var body: some View {
        VStack(spacing: Sky.Space.m) {
            header
            CommandBar(state: state, buddy: buddy, text: $state.draft, focus: field, send: send)
            if let problem { notice(problem) }
            footer
            if expanded {
                strip
                    .padding(10)
                    .overlayPanel(radius: Sky.Radius.panelCard)
            }
        }
        .padding(Sky.Space.l)
        .skySurface(radius: Sky.Radius.panel)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(nsImage: StatusIcon.image(.on))
                .accessibilityHidden(true)
            Text("OpenSkyDiver")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Sky.ink)
            Spacer(minLength: 0)
            statusBadge
            Button { open(.history) } label: {
                Image(systemName: "clock.arrow.circlepath").frame(width: 26, height: 26)
            }
            .buttonStyle(.plain).accessibilityLabel("Task history").help("Task history")
        }
        .padding(.horizontal, 4)
        .frame(height: 26)
    }

    @ViewBuilder
    private var statusBadge: some View {
        if case .unreachable = state.status {
            OverlayStatusBadge("Disconnected", tone: .danger)
        } else if state.session?.working == true || state.voice.state == .transcribing {
            OverlayStatusBadge("Working", tone: .active)
        } else if state.isOn {
            OverlayStatusBadge("Listening", tone: .active)
        } else if state.status == .connected {
            if problem?.action.isEmpty == false {
                OverlayStatusBadge("Setup needed", tone: .warning)
            } else {
                OverlayStatusBadge("Ready", tone: .active)
            }
        } else {
            OverlayStatusBadge("Connecting", tone: .neutral)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: expanded ? "chevron.up" : "slider.horizontal.3")
                        .font(.system(size: 11, weight: .medium))
                    Text(expanded ? "Hide controls" : (state.mode == .drive ? "Controls" : "Background"))
                }
                .font(Sky.small.weight(.medium))
                .foregroundStyle(Sky.ink2)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(expanded ? Sky.selected : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(Pressable())

            Spacer(minLength: 0)

            Button(state.updateTitle) { state.checkForUpdates() }
                .buttonStyle(FooterLinkButton())
                .disabled(state.updateProgress != nil)
            Button("Tasks") { open(.history) }
                .buttonStyle(FooterLinkButton())
            Button("Activity") { openSettings(.logs) }
                .buttonStyle(FooterLinkButton())
            Button("Settings") { open(.settings) }
                .buttonStyle(FooterLinkButton())
        }
        .padding(.horizontal, 4)
        .frame(height: 24)
    }

    private func send() { state.sendDraft() }

    private func openSettings(_ pane: SettingsView.Pane) {
        state.settingsPane = pane
        open(.settings)
    }

    // MARK: - What is in the way

    private struct Problem { var text: String; var action: String; var run: () -> Void }

    /// The first thing that keeps Skydrift from working, with its fix.
    private var problem: Problem? {
        if case .unreachable(let why) = state.status { return Problem(text: why, action: "Try again") { state.connect() } }
        if let missing = state.missingKey { return Problem(text: missing, action: "Add key") { openSettings(.models) } }
        if let setup = state.missingChatGPTSetup {
            return Problem(text: setup, action: "Set up") { openSettings(.models) }
        }
        if !state.permissions.granted.contains(.accessibility) {
            return Problem(text: "Without Accessibility, OpenSkyDiver clicks nothing.", action: "Allow") { state.permissions.allow(.accessibility) }
        }
        if !state.permissions.granted.contains(.screen) {
            return Problem(text: "Without Screen Recording, OpenSkyDiver sees nothing.", action: "Allow") { state.permissions.allow(.screen) }
        }
        if case .failed(let why) = state.voice.modelState {
            return Problem(text: "Voice model: \(why)", action: "Retry") { state.voice.prepareModels() }
        }
        if let note = state.brainNote { return Problem(text: note, action: "") {} }
        return nil
    }

    private func notice(_ p: Problem) -> some View {
        HStack(spacing: Sky.Space.m) {
            Circle().fill(Sky.warning).frame(width: 6, height: 6)
            Text(p.text).font(Sky.small).foregroundStyle(Sky.ink).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if !p.action.isEmpty {
                Button(p.action, action: p.run)
                    .buttonStyle(SkyButton(fill: Sky.live, pill: true))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .overlayPanel(radius: Sky.Radius.panelCard)
        .onAppear { state.permissions.watch() }
        .onDisappear { state.permissions.unwatch() }
    }

    // MARK: - Where it acts, and with what

    private var strip: some View {
        HStack(spacing: Sky.Space.s) {
            SkySegments("Cursor", selection: Binding(get: { backgroundWaits ? .background : state.mode }, set: choose),
                        options: [(.drive, "Drive"), (.background, "Background")], compact: true)
                .help(state.mode == .drive ? "Drive uses your pointer. Background works in one app and leaves your pointer to you."
                      : "Background works in one app. Your pointer stays yours.")
            TargetAppPicker(selected: state.targetApp, opening: $pickingApp, choose: { app in
                state.choose(app: app, background: backgroundWaits)
                backgroundWaits = false
            }, dismissed: { backgroundWaits = false })
                .frame(width: 112)
                .help(backgroundWaits ? "Choose an app to work in" : "Where OpenSkyDiver acts")
            Spacer(minLength: 0)
            liveVideo
            brain
        }
        .frame(height: 28)
    }

    private func choose(_ mode: InputMode) {
        guard !state.choose(mode) else { return }
        backgroundWaits = true
        pickingApp = true
    }

    /// Without a key or permission it opens the pane that fixes that.
    private var liveVideo: some View {
        let blocked = state.liveProblem != nil && !state.liveVideo
        return StripButton(symbol: state.liveVideo ? "video.fill" : "video", on: state.liveVideo) {
            blocked ? openSettings(state.savedKeys.contains(AppState.liveKey) ? .system : .models) : state.setLiveVideo(!state.liveVideo)
        }
        .accessibilityLabel("Live video")
        .accessibilityValue(state.liveVideo ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
        .help("Live video: \(state.liveProblem ?? state.liveStatus ?? "1 frame/s to Gemini")")
    }

    private var brain: some View {
        let quota = state.brainChoice == BrainCatalog.chatGPT ? state.account?.quota : nil
        let cloud = state.brainChoice
        let cloudName = cloud == BrainCatalog.chatGPT ? state.account?.name ?? cloud.name : cloud.name
        let name = state.plannerReady ? cloudName : state.plannerStatusText
        let cloudHelp = state.plannerStatusText
        return Button { openSettings(.models) } label: {
            HStack(spacing: 5) {
                Text(name).font(Sky.small).foregroundStyle(Sky.ink2).lineLimit(1)
                if let quota { Text(quota.percent).font(Sky.data).foregroundStyle(Sky.ink).fixedSize() }
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(Sky.quiet, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(Pressable())
        .help([cloudHelp, quota.map { "\($0.percent) of your allowance left" }, quota?.resetText()]
            .compactMap { $0 }.joined(separator: ". "))
    }
}

private struct FooterLinkButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Sky.small.weight(.medium))
            .foregroundStyle(Sky.ink2)
            .padding(.horizontal, 6)
            .frame(height: 22)
            .opacity(configuration.isPressed ? Sky.Motion.pressedOpacity : 1)
    }
}

/// A small icon button of the strip.
private struct StripButton: View {
    let symbol: String
    var on = false
    let action: () -> Void
    @State private var hovers = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(on ? Sky.onFill : Sky.ink2)
                .frame(width: 28, height: 24)
                .background {
                    if on {
                        Capsule().fill(Sky.live)
                    } else if hovers {
                        Capsule().fill(Sky.quiet)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(Pressable())
        .onHover { hovers = $0 }
    }
}
