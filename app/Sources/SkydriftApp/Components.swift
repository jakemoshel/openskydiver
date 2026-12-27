import AppKit
import SkydriftClient
import SkydriftCore
import SwiftUI

/// An icon-only destination on the 48-point workspace rail.
struct WorkspaceRailItem: View {
    let symbol: String
    let title: String
    let selected: Bool
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? Sky.ink : Sky.ink2)
                .frame(width: 34, height: 34)
                .background { shape.fill(selected ? Sky.selected : hovering ? Sky.quiet : .clear) }
                .overlay {
                    if selected {
                        shape.strokeBorder(Sky.hairline(increasedContrast: contrast == .increased), lineWidth: 1 / displayScale)
                    }
                }
                .contentShape(shape)
        }
        .buttonStyle(Pressable())
        .onHover { hovering = $0 }
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The fixed 48-point header at the top of an elevated workspace panel.
struct WorkspaceBreadcrumb: View {
    let section: String
    let title: String
    let symbol: String

    var body: some View {
        HStack(spacing: Sky.Space.s) {
            Image(systemName: symbol).foregroundStyle(Sky.ink2)
            Text(section).foregroundStyle(Sky.ink2).fixedSize()
            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Sky.ink2)
            Text(title).font(Sky.strong).foregroundStyle(Sky.ink).lineLimit(1)
        }
        .font(Sky.small)
        .padding(.horizontal, Sky.Space.l)
        .frame(maxWidth: .infinity, minHeight: 48, maxHeight: 48, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(section), \(title)")
        .accessibilityAddTraits(.isHeader)
    }
}

/// Twenty ticks on the Line, filled up to what is left of the allowance.
struct QuotaGauge: View {
    /// Nil draws empty ticks.
    let quota: ChatGPTAccount.Quota?

    var body: some View {
        Canvas { context, size in
            let ticks = ChatGPTAccount.Quota.ticks, filled = quota?.filled ?? 0
            let middle = size.height / 2
            func line(_ from: CGPoint, _ to: CGPoint, _ color: Color) {
                context.stroke(Path { $0.move(to: from); $0.addLine(to: to) }, with: .color(color), lineWidth: Sky.lineWidth)
            }
            let step = (size.width - Sky.lineWidth) / CGFloat(ticks - 1)
            func x(_ i: Int) -> CGFloat { CGFloat(i) * step + Sky.lineWidth / 2 }
            line(CGPoint(x: 0, y: middle), CGPoint(x: size.width, y: middle), Sky.ink2.opacity(0.28))
            if filled > 0 { line(CGPoint(x: 0, y: middle), CGPoint(x: x(filled - 1), y: middle), Sky.running) }
            for i in 0..<ticks {
                let reach: CGFloat = i.isMultiple(of: 5) || i == ticks - 1 ? 5 : 3
                line(CGPoint(x: x(i), y: middle - reach), CGPoint(x: x(i), y: middle + reach), i < filled ? Sky.running : Sky.ink2.opacity(0.4))
            }
        }
        .frame(height: 12)
        .accessibilityElement()
        .accessibilityLabel(quota.map { "\($0.percent) of your allowance left" } ?? "Quota unavailable")
    }
}

/// The ChatGPT allowance with its reset time, or "Quota unavailable".
struct QuotaView: View {
    let account: ChatGPTAccount?
    var name = true

    var body: some View {
        let quota = account?.quota
        VStack(alignment: .leading, spacing: Sky.Space.xs) {
            HStack(spacing: Sky.Space.m) {
                if name { Text(account?.name ?? BrainCatalog.chatGPT.name).font(Sky.strong).foregroundStyle(Sky.ink).fixedSize() }
                QuotaGauge(quota: quota)
                if let quota { Text(quota.percent).font(Sky.data).foregroundStyle(Sky.ink) }
            }
            if quota == nil {
                Text("Quota unavailable").font(Sky.small).foregroundStyle(Sky.ink2)
            } else if let reset = quota?.resetText() {
                Text(reset).font(Sky.data).foregroundStyle(Sky.ink2)
            }
        }
    }
}

/// Nothing left to do here.
struct Done: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Sky.running)
            Text(text).font(Sky.body).foregroundStyle(Sky.ink2)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A warning is conveyed by its symbol and text, not color alone.
struct Warning: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Label { Text(text).foregroundStyle(Sky.ink) } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(Sky.warning) }
            .font(Sky.small).fixedSize(horizontal: false, vertical: true)
    }
}

/// A key for the Keychain. A saved key is never shown again.
struct KeyField: View {
    @ObservedObject var state: AppState
    let account: String
    let hint: String
    var connectsPlanner = false
    @State private var value = ""
    @State private var failed = false

    private var key: String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.xs) {
            HStack(spacing: Sky.Space.s) {
                if state.savedKeys.contains(account) {
                    Done("Saved in Keychain")
                    Spacer(minLength: 0)
                    Button("Remove", role: .destructive) { state.removeKey(account: account) }
                } else {
                    SecureField("API key", text: $value, prompt: Text("API key")).labelsHidden().onSubmit(save).skyField()
                    Button(connectsPlanner ? "Connect" : "Save", action: save)
                        .buttonStyle(SkyButton(fill: Sky.live, pill: true))
                        .disabled(key.isEmpty || (connectsPlanner && !state.modelPreferenceScope.appliesNow))
                }
            }
            Text(failed ? "macOS did not save the key. Unlock your login keychain and try again." : hint)
                .font(Sky.small).foregroundStyle(failed ? Sky.ink : Sky.ink2)
        }
        .padding(Sky.Space.s)
        .background { RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous).fill(Sky.composer) }
        .onChange(of: account) { _, _ in
            value = ""
            failed = false
        }
    }

    private func save() {
        guard !key.isEmpty else { return }
        failed = !state.save(key: key, account: account, connectsPlanner: connectsPlanner)
        if !failed { value = "" }
    }
}

/// Copies `text`, and says so for a moment.
struct CopyButton: View {
    let text: String
    var title = "Copy"
    @State private var copied = false

    var body: some View {
        Button(copied ? "Copied" : title) {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(text, forType: .string)
        }
        .task(id: copied) {
            guard copied, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            copied = false
        }
    }
}

/// A command to run in Terminal, with a copy button.
struct CommandRow: View {
    let command: String
    var body: some View {
        HStack(spacing: Sky.Space.s) {
            Image(systemName: "terminal").font(Sky.small).foregroundStyle(Sky.ink2).accessibilityHidden(true)
            Text(command)
                .font(Sky.small.monospaced()).foregroundStyle(Sky.ink).textSelection(.enabled)
                .lineLimit(1).truncationMode(.middle).help(command)
            Spacer(minLength: 0)
            CopyButton(text: command).buttonStyle(SkyButton(pill: true))
        }
        .padding(Sky.Space.s)
        .background { RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous).fill(Sky.composer) }
    }
}

/// The voice model's download, or why it stopped. Empty once it is ready.
struct VoiceModelView: View {
    @ObservedObject var voice: ParakeetVoiceEngine

    var body: some View {
        switch voice.modelState {
        case .idle, .ready: EmptyView()
        case .downloading(let p):
            HStack(spacing: Sky.Space.m) {
                Text("Voice model").font(Sky.small).foregroundStyle(Sky.ink2)
                SkyLine(.progress(p), color: Sky.live).frame(height: 3)
                Text(AppState.downloadText(p, version: voice.version) ?? "Preparing").font(Sky.data).foregroundStyle(Sky.ink2)
            }
            .accessibilityElement(children: .combine)
        case .failed(let why):
            HStack(spacing: Sky.Space.m) {
                Warning("Voice model: \(why)").lineLimit(1).help(why)
                Spacer(minLength: 0)
                Button("Retry") { voice.prepareModels() }
            }
        }
    }
}

/// The ChatGPT account: install, sign in, or what is left of the plan.
struct ChatGPTSetup: View {
    @ObservedObject var state: AppState
    static let install = "npm i -g @openai/codex"

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.s) {
            if let account = state.account {
                if !account.installed {
                    Text("ChatGPT sign-in uses OpenAI's Codex tool. Run this in Terminal, then check again.")
                        .font(Sky.small).foregroundStyle(Sky.ink2).fixedSize(horizontal: false, vertical: true)
                    CommandRow(command: Self.install)
                    Button("Check again") { state.refreshAccount() }
                } else if account.signedIn {
                    QuotaView(account: account)
                } else {
                    HStack(spacing: Sky.Space.s) {
                        Button(state.signingIn ? "Waiting for your browser" : "Sign in with ChatGPT") { state.signIn() }
                            .disabled(state.signingIn)
                        if state.signingIn { Button("Open again") { state.signIn() } }
                    }
                }
                if let problem = state.signInError ?? (account.installed ? account.error : nil) {
                    Warning(problem)
                }
            } else if case .unreachable(let why) = state.status {
                Warning(why)
                Button("Try again") { state.connect() }
            } else {
                Text(state.status == .connected ? "Checking your ChatGPT sign-in" : "Connecting to OpenSkyDiver…").font(Sky.small).foregroundStyle(Sky.ink2)
            }
        }
    }
}

/// Claude: an API key, or Claude Code with Skydrift as its tool.
struct ClaudeSetup: View {
    @ObservedObject var state: AppState
    @State private var command = BrainLaunch.mcpCommand(install: nil)
    private static let keys = URL(string: "https://platform.claude.com/settings/keys")!
    private static let credits = URL(string: "https://platform.claude.com/docs/en/about-claude/api-credits-for-subscribers")!

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.m) {
            KeyField(state: state, account: BrainCatalog.claude.keyAccount!, hint: "Claim your monthly credits in Claude's billing settings, then create a key and paste it here.")
            HStack(spacing: Sky.Space.l) {
                Link("Create a key", destination: Self.keys)
                Link("How the credits work", destination: Self.credits)
            }
            .buttonStyle(Pressable()).font(Sky.body).foregroundStyle(Sky.live)
            Hairline()
            SettingRow(title: "On Claude Pro?", note: "Run this in Terminal, then ask Claude Code to use OpenSkyDiver.") {
                CopyButton(text: command, title: "Copy command").help(command)
            }
        }
        .onAppear { command = BrainLaunch.mcpCommand(install: BrainProcess.readInstall()) }
    }
}
