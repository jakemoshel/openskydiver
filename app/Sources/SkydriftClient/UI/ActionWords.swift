import Foundation
import SkydriftCore

/// Plain words for what a command does, for the pill and the confirmation.
public enum ActionWords {
    static let quoteLimit = 40

    /// "Clicking", "Typing “Hello”", "Opening Safari". Nil for lines that do
    /// nothing to the Mac (notes, callouts, spoken answers).
    public static func doing(_ command: Command) -> String? {
        switch command {
        case .move: return "Moving the pointer"
        case .click(_, _, let button, let count): return count > 1 ? "Double-clicking" : button == .right ? "Right-clicking" : "Clicking"
        case .double: return "Double-clicking"
        case .drag: return "Dragging"
        case .scroll(_, _, let dx, let dy): return dy == 0 && dx != 0 ? "Scrolling sideways" : dy < 0 ? "Scrolling up" : "Scrolling down"
        case .type(let text): return "Typing \(quoted(text))"
        case .press(let keys): return "Pressing \(shortcut(keys))"
        case .hold(let key): return "Holding \(shortcut([key]))"
        case .holdMouse: return "Holding the mouse button"
        case .release, .releaseMouse: return "Letting go"
        case .wait: return "Waiting"
        case .inspect: return "Looking closer"
        case .copyRegion: return "Copying a region"
        case .tile: return "Moving the window"
        case .openApp(let name): return "Opening \(name)"
        case .openURL(let url, _): return "Opening \(SafeURL.host(of: url) ?? clipped(url))"
        case .openBeside(let url): return "Opening \(SafeURL.host(of: url) ?? clipped(url)) beside this"
        case .pasteDrawing: return "Drawing"
        case .highlight: return "Highlighting"
        case .say, .done, .note, .taskAdd, .taskActivate, .taskDone, .box, .circle, .outline, .label: return nil
        }
    }

    /// What was clicked, read back from the app; nil when the app did not say.
    static func clicked(_ outcome: ExecOutcome) -> String? {
        guard outcome.ok, outcome.via == "ax-press" || outcome.via == "ax-focus",
              let name = outcome.observed["title"] ?? outcome.observed["label"] else { return nil }
        return "Clicked \(clipped(name))"
    }

    static func clipped(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return line.count > quoteLimit ? line.prefix(quoteLimit - 1) + "…" : line
    }

    static func quoted(_ text: String) -> String { "“\(clipped(text))”" }

    /// ["cmd", "shift", "t"] -> "⇧⌘T", in the order macOS writes modifiers.
    static func shortcut(_ keys: [String]) -> String {
        let order = ["control", "option", "shift", "cmd"]
        let names = keys.map { $0.hasPrefix("right") && Keys.isModifier($0) ? String($0.dropFirst(5)) : $0 }
        let modifiers = order.filter(names.contains).compactMap { glyphs[$0] }.joined()
        let rest = names.filter { !order.contains($0) }.map { glyphs[$0] ?? ($0.count == 1 ? $0.uppercased() : $0.capitalized) }
        return modifiers + rest.joined(separator: " ")
    }

    private static let glyphs = ["control": "⌃", "option": "⌥", "shift": "⇧", "cmd": "⌘", "left": "←", "right": "→", "up": "↑", "down": "↓"]
}

/// The question a confirmation asks, and the real verb on its button.
public struct ConfirmPrompt: Equatable, Sendable {
    public let question: String
    public let verb: String
    /// Destroys something: the button is red.
    public let destructive: Bool

    /// `summary` is the command the brain holds back, as `click 40 80 [Send]`
    /// with an optional ` (held: shift)`, or a plain phrase.
    public init(summary: String) {
        let parts = Self.split(summary)
        let (question, verb) = Self.words(line: parts.line, label: parts.label)
        self.question = question + (parts.held.map { " While holding \($0)." } ?? "")
        self.verb = verb
        destructive = Self.destructiveVerbs.contains(verb.lowercased())
            || parts.label.map { !Self.destructiveVerbs.isDisjoint(with: Self.tokens($0)) } ?? false
    }

    static let destructiveVerbs: Set<String> = ["delete", "remove", "erase", "trash", "discard", "wipe", "uninstall", "empty", "reset", "destroy"]
    /// Button names that say what happens better than "Click" does.
    static let labelVerbs: Set<String> = destructiveVerbs.union([
        "send", "submit", "post", "publish", "share", "reply", "forward", "buy", "pay", "order", "purchase", "checkout", "subscribe",
        "unsubscribe", "book", "confirm", "accept", "approve", "sign", "install", "quit", "close", "save", "transfer", "archive", "merge", "deploy",
    ])

    /// The whole utterance says no. Approval needs a click, refusal does not.
    public static func isRefusal(_ text: String) -> Bool {
        let words = text.lowercased().replacingOccurrences(of: "’", with: "'").split { !($0.isLetter || $0 == "'") }.joined(separator: " ")
        return ["cancel", "no", "no cancel", "no thanks", "cancel it", "cancel that", "stop", "don't", "do not", "never mind", "nevermind"].contains(words)
    }

    private static func tokens(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter }.map(String.init))
    }

    private static func split(_ summary: String) -> (line: String, label: String?, held: String?) {
        var rest = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        var held: String?
        if rest.hasSuffix(")"), let r = rest.range(of: " (held: ", options: .backwards) {
            let keys = rest[r.upperBound...].dropLast().components(separatedBy: ", ")
            held = ActionWords.shortcut(keys)
            rest = String(rest[..<r.lowerBound])
        }
        // A label may contain brackets, the command in front of it never does,
        // except inside the quotes of `type`, which end with a quote.
        guard rest.hasSuffix("]"), let r = rest.range(of: " [", options: rest.hasPrefix("type") ? .backwards : []) else { return (rest, nil, held) }
        let label = ActionWords.clipped(String(rest[r.upperBound...].dropLast()))
        return (String(rest[..<r.lowerBound]), label.isEmpty ? nil : label, held)
    }

    public static let draftSendQuestion = "Should I send it?"

    public var isDraftSend: Bool { question == Self.draftSendQuestion }

    public static func isDraftApproval(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter }.joined(separator: " ")
        return ["yes", "yes send it", "send it"].contains(words)
    }

    private static func words(line: String, label: String?) -> (question: String, verb: String) {
        if line == draftSendQuestion { return (draftSendQuestion, "Send") }
        guard let command = CommandParser.parse(line)?.command else { return phrase(line) }
        switch command {
        case .click, .double:
            guard let label else { return ("Click at this point?", "Click") }
            let first = label.prefix { $0.isLetter }
            guard labelVerbs.contains(first.lowercased()) else { return ("Click \(label)?", "Click") }
            return ("\(label)?", first.prefix(1).uppercased() + first.dropFirst().lowercased())
        case .type(let text):
            let target = label.map { " in \($0)" } ?? ""
            return ("Type \(ActionWords.quoted(text))\(target)\(text.contains(where: \.isNewline) ? " and press Return" : "")?", "Type")
        case .press(let keys): return ("Press \(ActionWords.shortcut(keys))?", "Press \(ActionWords.shortcut(keys))")
        case .hold(let key): return ("Hold \(ActionWords.shortcut([key]))?", "Hold")
        case .holdMouse: return ("Hold the mouse button?", "Hold")
        case .drag: return (label.map { "Drag \($0)?" } ?? "Drag from this point?", "Drag")
        case .scroll: return ("Scroll here?", "Scroll")
        case .copyRegion: return ("Copy this part of the screen?", "Copy")
        case .tile: return ("Move the window?", "Move")
        case .openApp(let name): return ("Open \(name)?", "Open")
        case .openURL(let url, let app):
            let host = SafeURL.host(of: url) ?? ActionWords.clipped(url)
            return ("Open \(host)\(app.map { " in \($0)" } ?? "")?", "Open")
        default: return phrase(line)
        }
    }

    /// A summary that is not a command: its first word is the verb.
    private static func phrase(_ text: String) -> (question: String, verb: String) {
        let clean = ActionWords.clipped(text)
        guard let first = clean.split(separator: " ").first, first.allSatisfy(\.isLetter) else {
            return (clean.isEmpty ? "Allow this action?" : "Allow \(clean)?", "Allow")
        }
        return (clean.hasSuffix("?") ? clean : clean + "?", first.prefix(1).uppercased() + first.dropFirst())
    }
}
