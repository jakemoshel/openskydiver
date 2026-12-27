import AppKit
import SwiftUI

/// What the pill shows. Everything about a state (size, Line, words) is here,
/// so the pill, the popover and the menu-bar icon cannot disagree.
public enum PillState: Equatable {
    case idle
    /// On, but the voice model or the microphone is not ready yet.
    case preparing(String)
    case listening
    /// The words so far, while the user still speaks.
    case hearing(String)
    /// A request was understood and nothing has acted on it yet.
    case heard(String)
    case acting(String)
    case reply(String)
    case confirm(ConfirmPrompt)
    /// "Stopped", or why OpenSkyDiver stopped by itself.
    case stopped(String)
    /// The user took the mouse or keyboard.
    case control

    static let height: CGFloat = 32
    static let confirmSize = CGSize(width: 360, height: 64)
    static let widest: CGFloat = 360

    /// Room around the text: side padding, the mark, the gap and Stop.
    /// The Line runs along the bottom edge and takes none.
    enum Layout {
        static let padding = Sky.Space.l
        static let gap = Sky.Space.s
        /// The mark's dots are this far apart.
        static let dot: CGFloat = 2.5
        static let mark = DotMarkView.size(pitch: dot).width
        static let stopButton: CGFloat = 24
        /// Stop sits closer to the round end than text does.
        static let stopMargin = Sky.Space.xs
        /// As high as the wave can get, under the text.
        static let reach: CGFloat = 10
    }

    public var size: CGSize {
        func fit(_ text: String, extra: CGFloat = 0, in range: ClosedRange<CGFloat>) -> CGSize {
            let needed = Layout.padding * 2 + Self.width(of: text) + extra
            return CGSize(width: min(range.upperBound, max(range.lowerBound, needed.rounded(.up))), height: Self.height)
        }
        switch self {
        case .idle, .listening: return CGSize(width: 180, height: Self.height)
        case .hearing(let text):
            let width = Self.width(of: text) + Layout.padding + Layout.mark + 2 * Layout.gap + Layout.stopButton + Layout.stopMargin
            return CGSize(width: min(Self.widest, max(280, ceil(width))), height: width > Self.widest ? 48 : Self.height)
        case .preparing(let text), .reply(let text), .stopped(let text): return fit(text, in: 148...Self.widest)
        case .control: return fit(text, in: 148...Self.widest)
        case .heard(let text): return fit(text, extra: Layout.mark + Layout.gap, in: 220...Self.widest)
        case .acting(let text):
            return fit(text, extra: Layout.mark + Layout.gap * 2 + Layout.stopButton + Layout.stopMargin - Layout.padding, in: 220...Self.widest)
        case .confirm: return Self.confirmSize
        }
    }

    private static func width(of text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: Sky.bodyMetrics]).width
    }

    public var text: String {
        switch self {
        case .idle: return ""
        case .listening: return "Listening"
        case .preparing(let t), .hearing(let t), .heard(let t), .acting(let t), .reply(let t), .stopped(let t): return t
        case .confirm(let p): return p.question
        case .control: return "You have control"
        }
    }

    /// The Line; a confirmation drains it as time runs out.
    public func line(remaining: Double = 1) -> LineShape {
        switch self {
        case .idle, .preparing: return .dotted
        case .heard, .reply: return .flat
        case .listening, .hearing: return .ripple
        case .acting: return .sweep
        case .confirm: return .broken(remaining: remaining)
        case .stopped, .control: return .squareEnd
        }
    }

    public var lineColor: Color {
        switch self {
        case .idle, .preparing: return Sky.wave
        case .listening, .hearing, .heard, .acting, .reply: return Sky.live
        case .confirm: return Sky.live
        case .stopped, .control: return Sky.ink
        }
    }

    /// The menu-bar icon has four shapes.
    public enum Icon: Equatable, Sendable { case off, on, confirming, stopped }

    public var icon: Icon {
        switch self {
        case .idle: return .off
        case .preparing, .listening, .hearing, .heard, .acting, .reply: return .on
        case .confirm: return .confirming
        case .stopped, .control: return .stopped
        }
    }

    /// What VoiceOver says when the pill enters this state. Nil says nothing:
    /// words that still change would talk over the user.
    var announcement: String? {
        switch self {
        case .idle: return "Off"
        case .hearing: return nil
        case .heard(let t): return "Heard \(t)"
        default: return text
        }
    }
}
