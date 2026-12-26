import AppKit
import SkydriftClient
import SwiftUI

/// Lets the popover give the field the keyboard.
@MainActor
final class RequestFieldFocus {
    weak var view: NSTextView?
    func take() {
        guard let view else { return }
        view.window?.makeFirstResponder(view)
    }
}

/// Overlay-style workspace composer (`.a-comp`): input field above, compact
/// control bar below, monochrome VoiceLine along the bottom edge, circular Send button.
/// Return sends, Shift-Return adds a line.
struct CommandBar: View {
    static let radius = Sky.Radius.panelCard
    static let button: CGFloat = 32

    @ObservedObject var state: AppState
    @ObservedObject var buddy: BuddyModel
    @Binding var text: String
    var prompt = "What do you want to get done?"
    var focus: RequestFieldFocus?
    let send: () -> Void
    @State private var height = RequestEditor.height(lines: 1)
    @Environment(\.colorSchemeContrast) private var contrast

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        let buttonShape = RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                RequestEditor(text: $text, height: $height, focus: focus, label: prompt, send: send)
                    .frame(height: height)
                    .overlay(alignment: .topLeading) {
                        if text.isEmpty {
                            Text(status ?? prompt)
                                .font(Sky.hero)
                                .foregroundStyle(status == nil ? Sky.faint : Sky.ink)
                                .lineLimit(1)
                                .truncationMode(hearing ? .head : .middle)
                                .allowsHitTesting(false)
                                .accessibilityHidden(status == nil || hearing)
                        }
                    }
                if text.isEmpty, status != nil, !hearing, let ms = state.request?.milliseconds {
                    Text("\(ms) ms")
                        .font(Sky.data)
                        .foregroundStyle(Sky.ink2)
                        .fixedSize()
                        .help("From your request to the first finished action")
                }
            }

            HStack(spacing: 8) {
                Button(action: state.toggle) {
                    HStack(spacing: 5) {
                        if state.canStop {
                            WorkingOrbView(.working, size: 11, color: Sky.onFill)
                        } else {
                            Image(systemName: "mic.fill").font(.system(size: 11, weight: .medium))
                        }
                        Text(state.canStop ? "Stop" : "Speak")
                            .font(Sky.small.weight(.medium))
                    }
                    .foregroundStyle(state.canStop || empty ? Sky.onFill : Sky.ink)
                    .padding(.horizontal, 10)
                    .frame(height: Self.button)
                    .background(state.canStop ? Sky.delete : empty ? Sky.live : Sky.raised, in: buttonShape)
                    .overlay {
                        if !state.canStop && !empty {
                            buttonShape.strokeBorder(Sky.hairline(increasedContrast: contrast == .increased), lineWidth: 1)
                        }
                    }
                }
                .buttonStyle(Pressable())
                .help(state.canStop ? "Stop this task (tap Command)" : "Start listening")

                Text(state.mode == .drive ? "Drive" : (state.targetApp ?? "Background"))
                    .font(Sky.small)
                    .foregroundStyle(Sky.ink2)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(Sky.quiet, in: Capsule())

                Spacer(minLength: 0)

                if !empty {
                    RoundButton(symbol: "arrow.up", tint: Sky.onFill, fill: Sky.live, action: send)
                        .accessibilityLabel("Send")
                        .help("Send, Return")
                }
            }
        }
        .padding(12)
        .background { shape.fill(Sky.raised) }
        .overlay { shape.strokeBorder(Sky.hairline(increasedContrast: contrast == .increased), lineWidth: 1) }
        .overlay { Color.clear.voiceEdge(buddy, radius: Self.radius, reach: 10) }
    }

    /// The status is a sentence the user is still saying.
    private var hearing: Bool {
        if case .hearing = buddy.pill { return true }
        return false
    }

    /// What Skydrift heard or does, in the empty field. Nil invites a request.
    private var status: String? {
        switch buddy.pill {
        case .idle, .listening: return nil
        case .hearing(let words): return words
        case .heard(let words): return "“\(words)”"
        case .preparing, .acting, .confirm, .reply, .stopped, .control: return buddy.pill.text
        }
    }
}

/// A round icon button of the command bar (`.a-comp .send`).
struct RoundButton: View {
    let symbol: String
    let tint: Color
    let fill: Color
    let action: () -> Void
    @State private var hovers = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(tint)
                .frame(width: CommandBar.button, height: CommandBar.button)
                .background { Circle().fill(fill) }
                .overlay { if hovers && enabled { Circle().fill(Sky.quiet) } }
                .contentShape(Circle())
        }
        .buttonStyle(Pressable())
        .onHover { hovers = $0 }
    }
}

private struct RequestEditor: NSViewRepresentable {
    static let maxLines = 4
    static let font = Sky.heroMetrics

    static func height(lines: Int) -> CGFloat { (NSLayoutManager().defaultLineHeight(for: font) * CGFloat(lines)).rounded(.up) }

    @Binding var text: String
    @Binding var height: CGFloat
    let focus: RequestFieldFocus?
    let label: String
    let send: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.delegate = context.coordinator
        view.font = Self.font
        view.textColor = NSColor(Sky.ink)
        view.insertionPointColor = NSColor(Sky.ink)
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.setAccessibilityLabel(label)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView else { return }
        focus?.view = view
        if view.string != text, !view.hasMarkedText() { view.string = text }
        context.coordinator.measure(view)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: RequestEditor
        init(_ parent: RequestEditor) { self.parent = parent }

        func textDidChange(_ n: Notification) {
            guard let view = n.object as? NSTextView else { return }
            parent.text = view.string
            measure(view)
        }

        /// Not called while an input method composes, so Return confirms there.
        func textView(_ view: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.insertNewline(_:)) else { return false }
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                view.insertNewlineIgnoringFieldEditor(nil)
            } else {
                parent.send()
            }
            return true
        }

        func measure(_ view: NSTextView) {
            guard let layout = view.layoutManager, let container = view.textContainer else { return }
            layout.ensureLayout(for: container)
            let needed = layout.usedRect(for: container).height.rounded(.up)
            let next = min(RequestEditor.height(lines: RequestEditor.maxLines), max(RequestEditor.height(lines: 1), needed))
            guard abs(next - parent.height) > 0.5 else { return }
            let parent = parent
            DispatchQueue.main.async { parent.height = next }  // never during a view update
        }
    }
}
