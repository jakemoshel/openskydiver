import AppKit
import SwiftUI

extension Color {
    /// One color per appearance, from two hex values.
    public init(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(hex: dark, alpha: darkAlpha) : NSColor(hex: light, alpha: lightAlpha)
        })
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

/// Shared native tokens for the light workspace and overlay.
public enum Sky {
    public static let panel = Color(light: 0xFAFAFA, dark: 0x0C0C0E)
    public static let raised = Color(light: 0xFFFFFF, dark: 0x121214)
    public static let ink = Color(light: 0x09090B, dark: 0xF5F5F5)
    public static let ink2 = Color(light: 0x52525B, dark: 0xA1A1AA)
    public static let faint = Color(light: 0x686871, dark: 0x71717A)
    public static let live = Color(light: 0x18181B, dark: 0xF4F4F5)
    public static let delete = Color(light: 0xB91C1C, dark: 0xF87171)
    public static let running = Color(light: 0x15803D, dark: 0x4ADE80)
    public static let warning = Color(light: 0xA16207, dark: 0xFBBF24)
    public static let onFill = Color(light: 0xFFFFFF, dark: 0x0A0A0A)
    public static let wave = ink2
    public static let crest = ink

    public static func hairline(increasedContrast: Bool) -> Color {
        Color(light: increasedContrast ? 0x71717A : 0xE4E4E7, dark: 0xF8FAFC,
              darkAlpha: increasedContrast ? 0.45 : 0.12)
    }

    public static let quiet = Color(light: 0xF4F4F5, dark: 0xF4F4F5, darkAlpha: 0.085)
    public static let segActive = Color(light: 0xFFFFFF, dark: 0x2A2A2F)
    public static let selected = Color(light: 0xEDEDF0, dark: 0xF4F4F5, darkAlpha: 0.10)
    public static let composer = panel

    /// Opaque callouts preserve contrast over whatever is underneath.
    public static let captionPanel = Color(nsColor: NSColor(hex: 0xFFFFFF))
    public static let captionInk = Color(nsColor: NSColor(hex: 0x09090B))
    public static let notePanel = captionPanel
    public static let noteInk = captionInk

    public static func captionBorder(increasedContrast: Bool = false) -> Color {
        Color(nsColor: NSColor(hex: increasedContrast ? 0x71717A : 0xD4D4D8))
    }

    public static let body = Font.system(size: 13)
    public static let strong = Font.system(size: 13, weight: .medium)
    /// The command bar.
    public static let hero = Font.system(size: 14)
    public static let small = Font.system(size: 11.5)
    public static let title = Font.system(size: 20, weight: .semibold)
    /// Editorial serif accent matching Overlay's Libre Baskerville / Lusitana headers.
    public static let editorial = Font.system(size: 22, weight: .regular, design: .serif)
    /// Measured values only: `212 ms`, `64%`, `381 / 465 MB`.
    public static let data = Font.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit()

    /// `body` and `strong` for measuring text before it is drawn.
    static let bodyMetrics = NSFont.systemFont(ofSize: 13)
    public static let heroMetrics = NSFont.systemFont(ofSize: 14)
    static let strongMetrics = NSFont.systemFont(ofSize: 13, weight: .semibold)

    /// The Line's stroke.
    public static let lineWidth: CGFloat = 1.5

    public enum Radius {
        public static let panel: CGFloat = 16
        public static let panelCard: CGFloat = 12
        public static let control: CGFloat = 8
    }

    public enum Space {
        public static let xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12, l: CGFloat = 16, xl: CGFloat = 24
    }

    public enum Motion {
        /// The pill changes width.
        public static let pill = Animation.spring(response: 0.28, dampingFraction: 0.86)
        /// Switches and selection.
        public static let control = Animation.spring(response: 0.18, dampingFraction: 0.9)
        /// Brackets close in on a target.
        public static let callout = Animation.easeOut(duration: 0.14)
        /// One pass of the acting sweep, seconds.
        public static let sweep = 1.6
        /// The pill's spring has settled after this many seconds.
        static let pillSettle = 0.4
        public static let waveformInterval = 1.0 / 30
        public static let reducedWaveformInterval = 0.25
        public static let pressedOpacity = 0.7

        public static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        /// Callouts and answer cards leave with this.
        static func fade(reduced: Bool) -> Animation { .easeOut(duration: reduced ? 0.1 : 0.2) }
    }
}

/// Color presets for teaching callouts. Captions keep their own colors.
/// `cyan` is stored in settings, so it keeps its id.
public enum OverlayColor: RawRepresentable, Equatable, CaseIterable, Identifiable, Sendable {
    case cyan, emerald, amber, rose, highContrast
    case custom(UInt32)

    public static let allCases: [Self] = [.cyan, .emerald, .amber, .rose, .highContrast]

    public init?(rawValue: String) {
        if let preset = Self.allCases.first(where: { $0.rawValue == rawValue }) {
            self = preset
            return
        }
        let hex = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = hex.hasPrefix("#") ? hex.dropFirst() : Substring(hex)
        guard digits.utf8.count == 6,
              digits.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
              let value = UInt32(digits, radix: 16) else { return nil }
        self = .custom(value)
    }

    public var rawValue: String {
        switch self {
        case .cyan: return "cyan"
        case .emerald: return "emerald"
        case .amber: return "amber"
        case .rose: return "rose"
        case .highContrast: return "highContrast"
        case .custom: return hexString
        }
    }

    public var hexString: String { String(format: "#%06X", hex) }

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .cyan: return "Sky"
        case .emerald: return "Emerald"
        case .amber: return "Amber"
        case .rose: return "Rose"
        case .highContrast: return "High contrast"
        case .custom: return hexString
        }
    }

    public var hex: UInt32 {
        switch self {
        case .cyan: return 0x38BDF8
        case .emerald: return 0x3FCF8E
        case .amber: return 0xF0B83A
        case .rose: return 0xFF7C93
        case .highContrast: return 0xFFFFFF
        case .custom(let value): return value & 0xFFFFFF
        }
    }

    public var color: Color { Color(nsColor: NSColor(hex: hex)) }
    /// Stroke of a box, points.
    public var stroke: CGFloat { self == .highContrast ? 3 : 2 }
    /// The 1 pt outline around every stroke, so it reads on any app.
    var edge: Color { self == .highContrast ? .black : Color(nsColor: NSColor(hex: 0x15171D)).opacity(0.6) }
}

/// The opaque surface keeps floating panels legible over other apps.
struct SkySurface: ViewModifier {
    let radius: CGFloat
    let corners: RoundedCornerStyle
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var scale

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: corners)
        content
            .background { shape.fill(Sky.raised) }
            .overlay { shape.strokeBorder(Sky.hairline(increasedContrast: contrast == .increased), lineWidth: max(1, 1 / scale)) }
    }
}

extension View {
    /// The surface of the pill and the popover.
    /// Circular corners make a capsule.
    public func skySurface(radius: CGFloat = Sky.Radius.panel, corners: RoundedCornerStyle = .continuous) -> some View {
        modifier(SkySurface(radius: radius, corners: corners))
    }
}

/// A 1 px divider.
public struct Hairline: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var scale
    public init() {}
    public var body: some View {
        Rectangle().fill(Sky.hairline(increasedContrast: contrast == .increased))
            .frame(height: 1 / scale)
            .accessibilityHidden(true)
    }
}

/// Overlay button: solid high-contrast ink pill/button for primary actions, crisp bordered card button for secondary.
public struct SkyButton: ButtonStyle {
    var fill: Color?
    var pill: Bool = false
    public init(fill: Color? = nil, pill: Bool = false) {
        self.fill = fill
        self.pill = pill
    }
    public func makeBody(configuration: Configuration) -> some View {
        SkyButtonBody(configuration: configuration, fill: fill, pill: pill)
    }
}

private struct SkyButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let fill: Color?
    let pill: Bool
    @State private var hovers = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var scale
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let radius: CGFloat = pill ? 999 : Sky.Radius.control
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        configuration.label
            .font(fill == nil ? Sky.body : Sky.strong)
            .lineLimit(1)
            .foregroundStyle(fill == nil ? Sky.ink : Sky.onFill)
            .padding(.horizontal, pill ? Sky.Space.l : Sky.Space.m)
            .frame(height: pill ? 32 : 28)
            .fixedSize()
            .background {
                if let fill {
                    shape.fill(fill)
                } else {
                    shape.fill(hovers && enabled ? Sky.quiet : Sky.raised)
                }
            }
            .overlay {
                if fill == nil {
                    shape.strokeBorder(Sky.hairline(increasedContrast: contrast == .increased), lineWidth: 1)
                }
            }
            .contentShape(shape)
            .opacity(!enabled ? 0.5 : configuration.isPressed ? Sky.Motion.pressedOpacity : 1)
            .onHover { hovers = $0 }
    }
}

/// Overlay segmented switch (`.a-seg`): muted track with an elevated white/slate active pill.
public struct SkySegments<Value: Hashable>: View {
    let label: String
    let options: [(value: Value, name: String)]
    let compact: Bool
    @Binding var selection: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    public init(_ label: String, selection: Binding<Value>, options: [(Value, String)], compact: Bool = false) {
        self.label = label
        self.options = options.map { (value: $0.0, name: $0.1) }
        self.compact = compact
        _selection = selection
    }

    public var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let on = option.value == selection
                Button { selection = option.value } label: {
                    Text(option.name)
                        .font(compact ? Sky.small.weight(on ? .medium : .regular) : Sky.body.weight(on ? .medium : .regular))
                        .foregroundStyle(on ? Sky.ink : Sky.ink2)
                        .lineLimit(1).fixedSize()
                        .padding(.horizontal, compact ? 10 : Sky.Space.m)
                        .frame(height: compact ? 22 : 26)
                        .background {
                            if on {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Sky.segActive)
                                    .shadow(color: .black.opacity(scheme == .dark ? 0.25 : 0.06), radius: 1.5, y: 1)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(Pressable())
            }
        }
        .padding(2)
        .background { RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous).fill(Sky.quiet) }
        .animation(reduceMotion ? nil : Sky.Motion.control, value: selection)
        .accessibilityRepresentation {
            Picker(label, selection: $selection) {
                ForEach(options, id: \.value) { Text($0.name).tag($0.value) }
            }
        }
    }
}

/// One choice of many, behind the same Overlay card button as everything else.
public struct SkyMenu<Value: Hashable>: View {
    let label: String
    let options: [(value: Value, name: String)]
    @Binding var selection: Value

    public init(_ label: String, selection: Binding<Value>, options: [(Value, String)]) {
        self.label = label
        self.options = options.map { (value: $0.0, name: $0.1) }
        _selection = selection
    }

    private var current: String { options.first { $0.value == selection }?.name ?? "\(selection)" }

    public var body: some View {
        Menu {
            Picker(label, selection: $selection) {
                ForEach(options, id: \.value) { Text($0.name).tag($0.value) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 6) {
                Text(current)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(Sky.ink2)
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(SkyButton())
        .fixedSize()
        .accessibilityLabel(label)
        .accessibilityValue(current)
    }
}

private struct SkyField: ViewModifier {
    @FocusState private var focused: Bool
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous)
        content
            .textFieldStyle(.plain)
            .font(Sky.body)
            .focused($focused)
            .padding(.horizontal, Sky.Space.s + 2)
            .frame(height: 30)
            .background { shape.fill(Sky.raised) }
            .overlay {
                shape.strokeBorder(focused ? Sky.ink : Sky.hairline(increasedContrast: contrast == .increased),
                                   lineWidth: focused ? 1.5 : 1)
            }
    }
}

extension View {
    /// A one-line text field: Overlay input fill and crisp border.
    public func skyField() -> some View { modifier(SkyField()) }

    /// A card on `panel` (`.a-panel`).
    public func skyCard() -> some View { modifier(SkyCard()) }
}

private struct SkyCard: ViewModifier {
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Sky.Radius.panelCard, style: .continuous)
        content
            .background { shape.fill(Sky.raised) }
            .clipShape(shape)
            .overlay { shape.strokeBorder(Sky.hairline(increasedContrast: contrast == .increased), lineWidth: 1) }
    }
}
