import SwiftUI

/// The agent's cursor: a circle with a tangent point at (3, 3) of a 28 pt box, which is the hotspot.
public struct DropShape: Shape {
    public init() {}
    public func path(in rect: CGRect) -> Path {
        let k = rect.width / 28
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * k, y: rect.minY + y * k) }
        var path = Path()
        path.move(to: p(3, 3))
        path.addLine(to: p(18.43, 7.34))
        path.addArc(center: p(16, 16), radius: 9 * k, startAngle: .radians(atan2(7.34 - 16, 18.43 - 16)),
                    endAngle: .radians(atan2(18.43 - 16, 7.34 - 16)), clockwise: false)
        path.closeSubpath()
        return path
    }
}

/// Drawn only when the agent acts without moving the real pointer.
struct AgentCursor: View {
    let pose: BuddyModel.Pose
    let origin: CGPoint
    let color: OverlayColor

    var body: some View {
        let size = Theme.Buddy.size, tip = Theme.Buddy.tip
        DropShape().fill(color.color)
            .overlay(DropShape().stroke(color.edge, lineWidth: 1))
            .frame(width: size, height: size)
            .scaleEffect(pose.scale)
            .rotationEffect(.degrees(pose.tilt))
            .position(x: pose.tip.x - origin.x - tip.x + size / 2, y: pose.tip.y - origin.y - tip.y + size / 2)
            .accessibilityHidden(true)
    }
}

/// The pill's contents, with the Line along its bottom edge. The surface grows
/// to the new size with a spring; the controls are laid out at full size from
/// the first frame.
struct PillView: View {
    @ObservedObject var model: BuddyModel
    /// Turns Skydrift on or off, for VoiceOver; clicks come from the panel.
    var onToggle: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let pill = model.pill
        let size = pill.size
        content(pill)
            .frame(width: size.width, height: size.height)
            .mask { growing(size) { Color.black } }
            .background { growing(size) { surface } }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func growing(_ size: CGSize, @ViewBuilder _ shape: () -> some View) -> some View {
        shape()
            .frame(width: size.width, height: size.height)
            .animation(reduceMotion ? nil : Sky.Motion.pill, value: size)
    }

    private var surface: some View {
        let radius = PillState.height / 2
        return Color.clear
            .skySurface(radius: radius, corners: .circular)
            .voiceEdge(model, radius: radius, reach: PillState.Layout.reach)
    }

    @ViewBuilder private func content(_ pill: PillState) -> some View {
        switch pill {
        case .idle:
            voiceTab(listening: false)
        case .confirm(let prompt):
            if let confirm = model.confirm { ConfirmView(prompt: prompt, confirm: confirm, model: model) }
        case .acting(let text):
            HStack(spacing: PillState.Layout.gap) {
                workingMark
                label(text).frame(maxWidth: .infinity, alignment: .leading)
                Button { model.onStop?() } label: {
                    RoundedRectangle(cornerRadius: 1.5).fill(Sky.ink).frame(width: 8, height: 8)
                        .frame(width: PillState.Layout.stopButton, height: PillState.Layout.stopButton)
                        .background { Circle().fill(Sky.quiet) }
                        .contentShape(Circle())
                }
                .buttonStyle(Pressable())
                .accessibilityLabel("Stop")
                .help("Stop, or press Esc twice")
            }
            .padding(.leading, PillState.Layout.padding)
            .padding(.trailing, PillState.Layout.stopMargin)
        case .listening:
            voiceTab(listening: true)
        case .hearing(let text):
            HStack(spacing: PillState.Layout.gap) {
                listeningMark
                let words = text.split(whereSeparator: \.isWhitespace)
                let split = text == "Listening" ? words.count : min(model.stableWords, words.count)
                let prefix = words.prefix(split).joined(separator: " ")
                let suffix = words.dropFirst(split).joined(separator: " ")
                (Text(prefix).foregroundColor(Sky.ink) + Text((prefix.isEmpty || suffix.isEmpty ? "" : " ") + suffix).foregroundColor(Sky.ink2))
                    .font(Sky.body).lineLimit(2).truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { model.onCommitSpeech?() } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Sky.onFill)
                        .frame(width: PillState.Layout.stopButton, height: PillState.Layout.stopButton)
                        .background { Circle().fill(Sky.live) }
                        .contentShape(Circle())
                }
                .buttonStyle(Pressable())
                .accessibilityLabel("Send now")
                .help("Send now (Return) · Cancel (Esc)")
            }
            .padding(.leading, PillState.Layout.padding)
            .padding(.trailing, PillState.Layout.stopMargin)
            .asSwitch("OpenSkyDiver, listening", toggle: onToggle)  // the words change too fast to be read out
        case .heard(let text):
            HStack(spacing: PillState.Layout.gap) {
                workingMark
                label(text, cut: .head)
            }
            .padding(.horizontal, PillState.Layout.padding).asSwitch("OpenSkyDiver, heard \(text)", toggle: onToggle)
        case .reply(let text), .stopped(let text) where text != "Stopped":
            label(text)
                .padding(.horizontal, PillState.Layout.padding)
                .asSwitch("Read full message: \(text)", toggle: onToggle)
        case .preparing, .stopped, .control:
            label(pill.text).padding(.horizontal, PillState.Layout.padding).asSwitch("OpenSkyDiver, \(pill.text)", toggle: onToggle)
        }
    }

    // The panel handles clicks and drags across the whole tab without
    // taking focus from the app receiving the voice command.
    private func voiceTab(listening: Bool) -> some View {
        HStack(spacing: 6) {
            if listening {
                listeningMark
            } else {
                DotMarkView(.resting, color: Sky.live, pitch: PillState.Layout.dot)
            }
            Text(listening ? "Listening" : "Voice")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Sky.ink)
                .lineLimit(1)
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                Image(systemName: listening ? "stop.fill" : "mic.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text(listening ? "Stop" : "Start")
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(listening ? Sky.ink : Sky.onFill)
            .frame(width: 57, height: 24)
            .background(listening ? Sky.quiet : Sky.live, in: Capsule())
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .asSwitch(listening ? "OpenSkyDiver, stop listening" : "OpenSkyDiver, start listening", toggle: onToggle)
    }

    private var workingMark: some View {
        WorkingOrbView(size: 12)
            .frame(width: PillState.Layout.mark)
            .accessibilityHidden(true)
    }

    private var listeningMark: some View {
        DotMarkView(.listening, color: Sky.ink, pitch: PillState.Layout.dot, levels: { [model] in model.levels })
    }

    private func label(_ text: String, cut: Text.TruncationMode = .tail) -> some View {
        Text(text).font(Sky.body).foregroundStyle(Sky.ink).lineLimit(1).truncationMode(cut)
    }
}

extension View {
    fileprivate func asSwitch(_ label: String, toggle: @escaping () -> Void) -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, toggle)
    }
}

/// "Send to Priya?" with the time left, Cancel, and the real verb. Neither
/// button answers to Return: approval needs a click.
struct ConfirmView: View {
    let prompt: ConfirmPrompt
    let confirm: BuddyModel.Confirm
    let model: BuddyModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let left = confirm.remaining(at: BuddyModel.now)
            VStack(alignment: .leading, spacing: 2) {
                Text(prompt.question).font(Sky.strong).foregroundStyle(Sky.ink).lineLimit(1).truncationMode(.middle)
                    .help(prompt.question)
                HStack(spacing: Sky.Space.s) {
                    Text("\(Int(left.rounded(.up))) s").font(Sky.data).foregroundStyle(Sky.ink2)
                        .accessibilityLabel("Cancels in \(Int(left.rounded(.up))) seconds")
                    Spacer(minLength: 0)
                    Button("Cancel") { model.answerConfirm(false) }.buttonStyle(SkyButton(pill: true))
                    Button(prompt.verb) { model.answerConfirm(true) }
                        .buttonStyle(SkyButton(fill: prompt.destructive ? Sky.delete : Sky.live, pill: true))
                }
            }
        }
        .padding(.horizontal, Sky.Space.l)
        .onHover { model.hoverConfirm($0) }
        .accessibilityElement(children: .contain)
    }
}

/// Opacity 0.7 on mouse down, no scaling.
public struct Pressable: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? Sky.Motion.pressedOpacity : 1)
    }
}
