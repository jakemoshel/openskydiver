import Foundation

/// Line-command grammar, mirror of `skydrift/commands.py`.
///
///     move X Y            click X Y [left|right|middle] [xN]     double X Y
///     drag X1 Y1 X2 Y2    scroll X Y DX DY                        type "text"
///     press KEY[+KEY]     hold KEY | release KEY                  wait MS
///     hold mouse [left|right|middle] | release mouse
///     inspect X Y W H     say "short spoken reply"                done "summary"
///     task add "..." | task activate ID | task done ID | note "..."
///     box X Y W H ["caption"]   label X Y "text"   copy_region X Y W H
///     tile left|right|max|main  open_app "App name"
///     open_url "https://..." ["App name"]
///
/// Lenient like the Python parser: bullets, numbering, backticks, commas,
/// `click(10, 20)` and smart quotes are accepted; prose returns nil.
public enum MouseButton: String, Codable, Sendable { case left, right, middle }

public enum OutlinePreset: String, CaseIterable, Sendable {
    case square, triangle, diamond
}

public enum Command: Equatable, Sendable {
    case move(x: Int, y: Int)
    case click(x: Int, y: Int, button: MouseButton, count: Int)
    case double(x: Int, y: Int)
    case drag(x1: Int, y1: Int, x2: Int, y2: Int)
    case scroll(x: Int, y: Int, dx: Int, dy: Int)
    case type(text: String)
    case press(keys: [String])
    case hold(key: String)
    case release(key: String)  // "all" releases everything
    case holdMouse(button: MouseButton)
    case releaseMouse
    case wait(ms: Int)
    case inspect(x: Int, y: Int, w: Int, h: Int)
    case say(text: String)
    case done(text: String)
    case note(text: String)
    case taskAdd(text: String)
    case taskActivate(id: Int)
    case taskDone(id: Int)
    case box(x: Int, y: Int, w: Int, h: Int, text: String?)
    case circle(x: Int, y: Int, w: Int, h: Int)
    case outline(OutlinePreset, x: Int, y: Int, w: Int, h: Int)
    case label(x: Int, y: Int, text: String)
    case copyRegion(x: Int, y: Int, w: Int, h: Int)
    case tile(layout: String)  // a `TileLayout` raw value
    case openApp(name: String)
    case openURL(url: String, app: String?)
    /// Excalidraw clipboard text, pasted as one finished drawing. Only as a structured command.
    case pasteDrawing(text: String)
    /// Marks words of the page in front, with an optional note beside them. Only as a structured command.
    case highlight(text: String, note: String?)
    /// Opens a page beside the one in front. Only as a structured command.
    case openBeside(url: String)

    public var verb: String {
        switch self {
        case .move: return "move"
        case .click: return "click"
        case .double: return "double"
        case .drag: return "drag"
        case .scroll: return "scroll"
        case .type: return "type"
        case .press: return "press"
        case .hold, .holdMouse: return "hold"
        case .release, .releaseMouse: return "release"
        case .wait: return "wait"
        case .inspect: return "inspect"
        case .say: return "say"
        case .done: return "done"
        case .note: return "note"
        case .taskAdd, .taskActivate, .taskDone: return "task"
        case .box: return "box"
        case .circle: return "circle"
        case .outline(let preset, _, _, _, _): return preset.rawValue
        case .label: return "label"
        case .copyRegion: return "copy_region"
        case .tile: return "tile"
        case .openApp: return "open_app"
        case .openURL: return "open_url"
        case .pasteDrawing: return "paste_drawing"
        case .highlight: return "highlight"
        case .openBeside: return "open_beside"
        }
    }

    /// Commands that change the outside world.
    public var isMutating: Bool {
        ["click", "double", "drag", "type", "press", "hold", "scroll", "copy_region", "tile", "open_app", "open_url", "open_beside", "paste_drawing"].contains(verb)
    }

    /// The screenshot point a pointer command acts on (first point for drag).
    public var point: (x: Int, y: Int)? {
        switch self {
        case .move(let x, let y), .click(let x, let y, _, _), .double(let x, let y), .scroll(let x, let y, _, _):
            return (x, y)
        case .drag(let x1, let y1, _, _): return (x1, y1)
        case .inspect(let x, let y, let w, let h), .box(let x, let y, let w, let h, _), .circle(let x, let y, let w, let h), .outline(_, let x, let y, let w, let h): return (x + w / 2, y + h / 2)
        case .label(let x, let y, _): return (x, y)
        default: return nil
        }
    }
}

/// Where `tile` puts a window.
public enum TileLayout: String, CaseIterable, Sendable { case left, right, max, main }

public struct ParsedLine: Equatable, Sendable {
    public var raw: String
    public var index: Int
    public var result: Result
    public enum Result: Equatable, Sendable {
        case command(Command)
        case rejected(String)
    }
    public init(raw: String, index: Int, result: Result) {
        self.raw = raw
        self.index = index
        self.result = result
    }
    public var command: Command? { if case .command(let c) = result { return c }; return nil }
}

public enum CommandParser {
    public static let maxWaitMs = 10_000
    public static let maxTypeChars = 2_000
    public static let maxCaptionChars = 200
    static let verbs = Set([
        "move", "click", "double", "drag", "scroll", "type", "press", "hold", "release",
        "wait", "inspect", "say", "done", "task", "note",
        "box", "circle", "label", "copy_region", "tile", "open_app", "open_url",
    ] + OutlinePreset.allCases.map(\.rawValue))
    static let verbAliases: [String: String] = [
        "doubleclick": "double", "double_click": "double", "dblclick": "double",
        "rightclick": "click", "right_click": "click", "mouse_move": "move", "hover": "move",
        "key": "press", "hotkey": "press", "keypress": "press", "sleep": "wait",
        "finish": "done", "write": "type",
    ]
    static let stringVerbs: Set<String> = ["type", "say", "done", "note", "open_app"]

    static func unquote(_ text: String) -> String {
        unquote(text[...])
    }

    static func unquote(_ text: Substring) -> String {
        let s = trimSpaces(text)
        let u = s.utf8
        guard u.count >= 2, let f = u.first, f == u.last, f == 0x22 || f == 0x27 else { return String(s) }
        let inner = s[u.index(after: u.startIndex)..<u.index(before: u.endIndex)]
        if !inner.utf8.contains(0x5C) { return String(inner) } // fast path: no backslash escapes
        let chars = Array(inner)
        var out = ""
        out.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "\\", i + 1 < chars.count {
                let n = chars[i + 1]
                switch n {
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "\"", "'", "\\": out.append(n)
                default: out.append("\\"); out.append(n)
                }
                i += 2
                continue
            }
            out.append(ch)
            i += 1
        }
        return out
    }

    static func trimSpaces(_ s: Substring) -> Substring {
        var start = s.startIndex
        var end = s.endIndex
        while start < end {
            let b = s.utf8[start]
            if b == 0x20 || b == 0x09 {
                start = s.utf8.index(after: start)
            } else if b >= 0x80 {
                let ch = s[start]
                if ch.isWhitespace && !ch.isNewline {
                    start = s.index(after: start)
                } else {
                    break
                }
            } else {
                break
            }
        }
        while end > start {
            let prev = s.index(before: end)
            let b = s.utf8[prev]
            if b == 0x20 || b == 0x09 {
                end = prev
            } else if b >= 0x80 {
                let ch = s[prev]
                if ch.isWhitespace && !ch.isNewline {
                    end = prev
                } else {
                    break
                }
            } else {
                break
            }
        }
        return s[start..<end]
    }

    @inline(__always)
    private static func isASCIIWord(_ b: UInt8) -> Bool {
        (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95
    }

    @inline(__always)
    private static func isASCIIDigit(_ b: UInt8) -> Bool {
        b >= 48 && b <= 57
    }

    @inline(__always)
    private static func isDecimalDigit(_ ch: Character) -> Bool {
        ch.unicodeScalars.count == 1 && ch.unicodeScalars.first?.properties.numericType == .decimal
    }

    static func clean(_ line: String) -> String {
        var base = line
        if base.utf8.contains(where: { $0 >= 0x80 }) {
            for (a, b) in [("“", "\""), ("”", "\""), ("„", "\""), ("‘", "'"), ("’", "'")] {
                if base.contains(a) {
                    base = base.replacingOccurrences(of: a, with: b)
                }
            }
        }
        var s = trimSpaces(base[...])
        // strip one prefix: bullets, "1." / "1)", or backticks
        if let first = s.first {
            if first == "-" || first == "*" || first == "•" || first == ">" {
                var i = s.startIndex
                while i < s.endIndex {
                    let ch = s[i]
                    if ch == "-" || ch == "*" || ch == "•" || ch == ">" {
                        i = s.index(after: i)
                    } else {
                        break
                    }
                }
                while i < s.endIndex && s[i].isWhitespace { i = s.index(after: i) }
                s = s[i...]
            } else if first == "`" {
                var i = s.startIndex
                while i < s.endIndex && s[i] == "`" { i = s.index(after: i) }
                s = s[i...]
            } else if let b = s.utf8.first, isASCIIDigit(b) {
                var i = s.startIndex
                while i < s.endIndex && isASCIIDigit(s.utf8[i]) { i = s.utf8.index(after: i) }
                if i < s.endIndex && (s.utf8[i] == 0x2E || s.utf8[i] == 0x29) { // '.' or ')'
                    let afterPunct = s.utf8.index(after: i)
                    if afterPunct < s.endIndex && s[afterPunct].isWhitespace {
                        var j = afterPunct
                        while j < s.endIndex && s[j].isWhitespace { j = s.index(after: j) }
                        s = s[j...]
                    }
                }
            } else if let b = s.utf8.first, b >= 0x80, isDecimalDigit(first) {
                var i = s.startIndex
                while i < s.endIndex && isDecimalDigit(s[i]) { i = s.index(after: i) }
                if i < s.endIndex && (s[i] == "." || s[i] == ")") {
                    let afterPunct = s.index(after: i)
                    if afterPunct < s.endIndex && s[afterPunct].isWhitespace {
                        var j = afterPunct
                        while j < s.endIndex && s[j].isWhitespace { j = s.index(after: j) }
                        s = s[j...]
                    }
                }
            }
        }
        while s.utf8.last == 0x60 { s = s[..<s.utf8.index(before: s.endIndex)] }
        s = trimSpaces(s)
        // click(10, 20) -> click 10, 20
        var wordEnd = s.startIndex
        while wordEnd < s.endIndex && isASCIIWord(s.utf8[wordEnd]) {
            wordEnd = s.utf8.index(after: wordEnd)
        }
        if wordEnd > s.startIndex && wordEnd < s.endIndex && s.utf8[wordEnd] == 0x28 { // '('
            var end = s.endIndex
            if end > wordEnd && s.utf8[s.utf8.index(before: end)] == 0x3B { // ';'
                end = s.utf8.index(before: end)
            }
            while end > wordEnd && s[s.index(before: end)].isWhitespace {
                end = s.index(before: end)
            }
            let open = wordEnd
            let afterOpen = s.utf8.index(after: open)
            if end > afterOpen, s.utf8[s.utf8.index(before: end)] == 0x29 { // ')'
                let close = s.utf8.index(before: end)
                let inner = s[afterOpen..<close]
                if !inner.utf8.contains(0x0A) {
                    return String(s[..<open]) + " " + String(inner)
                }
            }
        }
        return String(s)
    }

    static func isNumber(_ t: String) -> Bool {
        isNumber(t[...])
    }

    private static func isNumber(_ t: Substring) -> Bool {
        let utf8 = t.utf8
        var i = utf8.startIndex
        let end = utf8.endIndex
        guard i < end else { return false }
        if utf8[i] == 0x2D { // '-'
            i = utf8.index(after: i)
            guard i < end else { return false }
        }
        let digitStart = i
        while i < end && isASCIIDigit(utf8[i]) { i = utf8.index(after: i) }
        guard i > digitStart else { return false }
        if i < end {
            guard utf8[i] == 0x2E else { return false } // '.'
            i = utf8.index(after: i)
            let fracStart = i
            while i < end && isASCIIDigit(utf8[i]) { i = utf8.index(after: i) }
            guard i > fracStart, i == end else { return false }
        }
        return true
    }

    private static func parseNumber(_ t: Substring) -> Int? {
        let utf8 = t.utf8
        var i = utf8.startIndex
        let end = utf8.endIndex
        guard i < end else { return nil }
        var neg = false
        if utf8[i] == 0x2D { // '-'
            neg = true
            i = utf8.index(after: i)
            guard i < end else { return nil }
        }
        let digitStart = i
        var intVal = 0
        var digits = 0
        while i < end && isASCIIDigit(utf8[i]) {
            if digits < 9 {
                intVal = intVal * 10 + Int(utf8[i] - 48)
            }
            digits += 1
            i = utf8.index(after: i)
        }
        guard i > digitStart else { return nil }
        if i == end && digits <= 9 {
            return neg ? -intVal : intVal
        }
        if i < end {
            guard utf8[i] == 0x2E else { return nil } // '.'
            i = utf8.index(after: i)
            let fracStart = i
            while i < end && isASCIIDigit(utf8[i]) { i = utf8.index(after: i) }
            guard i > fracStart, i == end else { return nil }
        }
        guard let d = Double(t), d >= Double(Int32.min), d <= Double(Int32.max) else { return nil }
        return Int(d.rounded(.toNearestOrEven))
    }

    @inline(__always)
    private static func asciiLowercased(_ s: Substring) -> String {
        let u = s.utf8
        if !u.contains(where: { $0 >= 65 && $0 <= 90 }) { return String(s) }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(u.count)
        for b in u { bytes.append((b >= 65 && b <= 90) ? b + 32 : b) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func nums(_ tokens: [String], _ n: Int) -> [Int]? {
        guard tokens.count >= n else { return nil }
        var out: [Int] = []
        out.reserveCapacity(n)
        for idx in 0..<n {
            guard let v = parseNumber(tokens[idx][...]) else { return nil }
            out.append(v)
        }
        return out
    }

    private static func numsSub(_ tokens: [Substring], _ n: Int) -> [Int]? {
        guard tokens.count >= n else { return nil }
        var out: [Int] = []
        out.reserveCapacity(n)
        for idx in 0..<n {
            guard let v = parseNumber(tokens[idx]) else { return nil }
            out.append(v)
        }
        return out
    }

    /// "10 20 some text" -> ([10, 20], "some text") for `n` = 2.
    static func numsThenText(_ rest: String, _ n: Int) -> (nums: [Int], text: String)? {
        numsThenText(rest[...], n)
    }

    private static func numsThenText(_ rest: Substring, _ n: Int) -> (nums: [Int], text: String)? {
        var out: [Int] = []
        out.reserveCapacity(n)
        let utf8 = rest.utf8
        var i = rest.startIndex
        let end = rest.endIndex
        for _ in 0..<n {
            guard i < end else { return nil }
            let start = i
            if utf8[i] == 0x2D {
                i = utf8.index(after: i)
                guard i < end else { return nil }
            }
            let dStart = i
            while i < end && isASCIIDigit(utf8[i]) { i = utf8.index(after: i) }
            guard i > dStart else { return nil }
            if i < end && utf8[i] == 0x2E {
                i = utf8.index(after: i)
                let fStart = i
                while i < end && isASCIIDigit(utf8[i]) { i = utf8.index(after: i) }
                guard i > fStart else { return nil }
            }
            let tokenEnd = i
            if i < end {
                let b = utf8[i]
                if b != 0x2C && b != 0x20 && b != 0x09 && !(b >= 0x80 && rest[i].isWhitespace) {
                    return nil
                }
            }
            guard let val = parseNumber(rest[start..<tokenEnd]) else { return nil }
            out.append(val)
            while i < end {
                let b = utf8[i]
                if b == 0x2C || b == 0x20 || b == 0x09 {
                    i = utf8.index(after: i)
                } else if b >= 0x80 && rest[i].isWhitespace {
                    i = rest.index(after: i)
                } else {
                    break
                }
            }
        }
        return (out, unquote(rest[i...]))
    }

    /// Parse one line. nil for blank lines, comments and prose.
    public static func parse(_ line: String, width: Int? = nil, height: Int? = nil, index: Int = 0) -> ParsedLine? {
        let s = clean(line)
        if s.isEmpty || s.hasPrefix("#") || s.hasPrefix("//") { return nil }
        var verbEnd = s.startIndex
        while verbEnd < s.endIndex && isASCIIWord(s.utf8[verbEnd]) {
            verbEnd = s.utf8.index(after: verbEnd)
        }
        guard verbEnd > s.startIndex else { return nil }
        let verbWord = s[..<verbEnd]
        // \b after verb: next char must not be a word char
        if verbEnd < s.endIndex {
            let nb = s.utf8[verbEnd]
            if isASCIIDigit(nb) || (nb >= 0x80 && s[verbEnd].isNumber) { return nil }
        }
        let verbRaw = asciiLowercased(verbWord)
        let verb = verbAliases[verbRaw] ?? verbRaw
        guard verbs.contains(verb) else { return nil }
        let restSub = trimSpaces(s[verbEnd...])

        func ok(_ c: Command) -> ParsedLine { ParsedLine(raw: s, index: index, result: .command(c)) }
        func bad(_ r: String) -> ParsedLine { ParsedLine(raw: s, index: index, result: .rejected(r)) }
        func inBounds(_ x: Int, _ y: Int) -> Bool {
            guard let w = width, let h = height else { return x >= 0 && y >= 0 }
            return x >= 0 && x < w && y >= 0 && y < h
        }

        if stringVerbs.contains(verb) {
            var r = restSub
            let ru = r.utf8
            let quoted = ru.count >= 2 && (ru.first == 0x22 || ru.first == 0x27) && ru.last == ru.first
            if !quoted, let fb = verbWord.utf8.first, fb >= 65 && fb <= 90 { return nil }
            if ru.first == 0x3A { r = trimSpaces(r[ru.index(after: ru.startIndex)...]) }
            let text = unquote(r)
            switch verb {
            case "type":
                if text.isEmpty { return bad("type needs text") }
                if text.count > maxTypeChars { return bad("type text longer than \(maxTypeChars) chars") }
                return ok(.type(text: text))
            case "say": return ok(.say(text: text))
            case "done": return ok(.done(text: text))
            case "open_app":
                let name = String(trimSpaces(text[...]))
                return AppName.isSafe(name) ? ok(.openApp(name: name)) : bad("open_app needs an app name, not a path or URL")
            default: return ok(.note(text: text))
            }
        }

        // Fast substring tokenizer on ASCII space / comma / tab.
        var tokens: [Substring] = []
        tokens.reserveCapacity(6)
        do {
            let ru = restSub.utf8
            var i = ru.startIndex
            let end = ru.endIndex
            while i < end {
                while i < end && (ru[i] == 0x20 || ru[i] == 0x2C || ru[i] == 0x09) { i = ru.index(after: i) }
                guard i < end else { break }
                let start = i
                while i < end && ru[i] != 0x20 && ru[i] != 0x2C && ru[i] != 0x09 { i = ru.index(after: i) }
                tokens.append(restSub[start..<i])
            }
        }
        let firstIsNum: Bool = {
            guard let first = tokens.first else { return false }
            let u = first.utf8
            guard let b0 = u.first else { return false }
            if isASCIIDigit(b0) { return true }
            if b0 == 0x2D, u.count >= 2 { return isASCIIDigit(u[u.index(after: u.startIndex)]) }
            return false
        }()

        switch verb {
        case "move", "double":
            guard let xy = numsSub(tokens, 2) else { return firstIsNum ? bad("\(verb) needs X Y") : nil }
            if !inBounds(xy[0], xy[1]) { return bad("point \(xy[0]),\(xy[1]) outside screenshot") }
            return ok(verb == "move" ? .move(x: xy[0], y: xy[1]) : .double(x: xy[0], y: xy[1]))
        case "click":
            guard let xy = numsSub(tokens, 2) else { return firstIsNum ? bad("click needs X Y") : nil }
            if !inBounds(xy[0], xy[1]) { return bad("point \(xy[0]),\(xy[1]) outside screenshot") }
            var button: MouseButton = (verbRaw == "rightclick" || verbRaw == "right_click") ? .right : .left
            var count = 1
            for t in tokens.dropFirst(2) {
                let tl = asciiLowercased(t)
                if let b = MouseButton(rawValue: tl) {
                    button = b
                } else if tl.utf8.count >= 2, tl.utf8.first == 0x78,
                          tl.utf8.dropFirst().allSatisfy(isASCIIDigit), let n = Int(tl.dropFirst()) {
                    count = n
                } else {
                    return bad("unknown click option '\(t)'")
                }
            }
            if !(1...3).contains(count) { return bad("click count must be 1-3") }
            return ok(.click(x: xy[0], y: xy[1], button: button, count: count))
        case "drag":
            guard let v = numsSub(tokens, 4) else { return bad("drag needs X1 Y1 X2 Y2") }
            if !(inBounds(v[0], v[1]) && inBounds(v[2], v[3])) { return bad("drag point outside screenshot") }
            return ok(.drag(x1: v[0], y1: v[1], x2: v[2], y2: v[3]))
        case "scroll":
            guard let v = numsSub(tokens, 4) else { return bad("scroll needs X Y DX DY") }
            if !inBounds(v[0], v[1]) { return bad("scroll point outside screenshot") }
            return ok(.scroll(x: v[0], y: v[1], dx: v[2], dy: v[3]))
        case "inspect":
            guard let v = numsSub(tokens, 4) else { return bad("inspect needs X Y W H") }
            if v[2] <= 0 || v[3] <= 0 { return bad("inspect needs positive W H") }
            return ok(.inspect(x: v[0], y: v[1], w: v[2], h: v[3]))
        case "copy_region":
            guard let v = numsSub(tokens, 4) else { return bad("copy_region needs X Y W H") }
            if v[2] <= 0 || v[3] <= 0 { return bad("copy_region needs positive W H") }
            if !inBounds(v[0], v[1]) { return bad("copy_region point outside screenshot") }
            return ok(.copyRegion(x: v[0], y: v[1], w: v[2], h: v[3]))
        case "circle", "square", "triangle", "diamond":
            guard tokens.count == 4, let v = numsSub(tokens, 4) else { return firstIsNum ? bad("\(verb) needs X Y W H") : nil }
            if v[2] <= 0 || v[3] <= 0 { return bad("\(verb) needs positive W H") }
            if !inBounds(v[0], v[1]) { return bad("\(verb) point outside screenshot") }
            if let preset = OutlinePreset(rawValue: verb) {
                return ok(.outline(preset, x: v[0], y: v[1], w: v[2], h: v[3]))
            }
            return ok(.circle(x: v[0], y: v[1], w: v[2], h: v[3]))
        case "box":
            guard let (v, text) = numsThenText(restSub, 4) else { return firstIsNum ? bad("box needs X Y W H") : nil }
            if v[2] <= 0 || v[3] <= 0 { return bad("box needs positive W H") }
            if !inBounds(v[0], v[1]) { return bad("box point outside screenshot") }
            if text.count > maxCaptionChars { return bad("box caption longer than \(maxCaptionChars) chars") }
            return ok(.box(x: v[0], y: v[1], w: v[2], h: v[3], text: text.isEmpty ? nil : text))
        case "label":
            guard let (v, text) = numsThenText(restSub, 2) else { return firstIsNum ? bad("label needs X Y \"text\"") : nil }
            if text.isEmpty { return bad("label needs text") }
            if !inBounds(v[0], v[1]) { return bad("label point outside screenshot") }
            if text.count > maxCaptionChars { return bad("label text longer than \(maxCaptionChars) chars") }
            return ok(.label(x: v[0], y: v[1], text: text))
        case "tile":
            guard tokens.count == 1, let layout = TileLayout(rawValue: asciiLowercased(tokens[0])) else {
                return verbWord.first?.isUppercase == true ? nil : bad("tile needs left|right|max|main")
            }
            return ok(.tile(layout: layout.rawValue))
        case "open_url":
            guard let (rawURL, rawApp) = parseOpenURLArgs(String(restSub)) else {
                return verbWord.first?.isUppercase == true ? nil : bad("bad_url")
            }
            guard SafeURL.validate(rawURL) != nil else { return bad("bad_url") }
            if let app = rawApp, !app.isEmpty {
                guard AppName.isSafe(app) else { return bad("bad_app_name") }
                return ok(.openURL(url: rawURL, app: app))
            }
            return ok(.openURL(url: rawURL, app: nil))
        case "press":
            guard let first = tokens.first else { return bad("press needs KEY[+KEY]") }
            let restStr = String(restSub)
            let combo = restSub.utf8.contains(0x2B) ? Keys.parseCombo(restStr.replacingOccurrences(of: " ", with: "")) : Keys.parseCombo(String(first))
            guard let keys = combo else { return bad("unknown key in '\(restStr)'") }
            return ok(.press(keys: keys))
        case "hold", "release":
            guard let first = tokens.first else { return bad("\(verb) needs KEY") }
            let firstLower = asciiLowercased(first)
            if firstLower == "mouse" {
                if verb == "release" { return ok(.releaseMouse) }
                let b = tokens.count > 1 ? asciiLowercased(tokens[1]) : "left"
                guard let button = MouseButton(rawValue: b) else { return bad("unknown mouse button '\(tokens[1])'") }
                return ok(.holdMouse(button: button))
            }
            if verb == "release", firstLower == "all" { return ok(.release(key: "all")) }
            guard let key = Keys.normalize(String(first)) else { return bad("unknown key '\(first)'") }
            return ok(verb == "hold" ? .hold(key: key) : .release(key: key))
        case "wait":
            guard let v = numsSub(tokens, 1) else { return bad("wait needs MS") }
            if !(0...maxWaitMs).contains(v[0]) { return bad("wait must be 0-\(maxWaitMs) ms") }
            return ok(.wait(ms: v[0]))
        case "task":
            let parts = restSub.split(separator: " ", maxSplits: 1)
            let sub = parts.first.map(asciiLowercased) ?? ""
            let tail = parts.count > 1 ? parts[1] : ""
            switch sub {
            case "add":
                let text = unquote(tail)
                if text.isEmpty { return bad("task add needs text") }
                return ok(.taskAdd(text: text))
            case "activate", "done":
                let tid = trimSpaces(tail).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                guard let id = Int(tid), id >= 0 else { return bad("task \(sub) needs a numeric ID") }
                return ok(sub == "activate" ? .taskActivate(id: id) : .taskDone(id: id))
            default:
                return bad("task needs add|activate|done")
            }
        default:
            return nil
        }
    }

    /// Parse `open_url` arguments: `"https://..."`, `"https://..." "App"`,
    /// `https://...`, or `url="..." app="..."`.
    static func parseOpenURLArgs(_ rest: String) -> (url: String, app: String?)? {
        var s = rest.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix(":") { s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces) }
        guard !s.isEmpty else { return nil }

        func takeArg(_ input: Substring) -> (value: String, tail: Substring)? {
            let trimmed = input.drop(while: { $0.isWhitespace || $0 == "," })
            guard let first = trimmed.first else { return nil }
            if first == "\"" || first == "'" {
                let quote = first
                var i = trimmed.index(after: trimmed.startIndex)
                var escaped = false
                while i < trimmed.endIndex {
                    let ch = trimmed[i]
                    if escaped {
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == quote {
                        let end = trimmed.index(after: i)
                        return (unquote(String(trimmed[..<end])), trimmed[end...])
                    }
                    i = trimmed.index(after: i)
                }
                return (unquote(String(trimmed)), trimmed[trimmed.endIndex...])
            }
            let end = trimmed.firstIndex(where: { $0.isWhitespace || $0 == "," }) ?? trimmed.endIndex
            return (String(trimmed[..<end]), trimmed[end...])
        }

        func stripKey(_ sub: Substring, key: String) -> Substring {
            let t = sub.drop(while: { $0.isWhitespace || $0 == "," })
            let lower = t.lowercased()
            for sep in ["=", ":"] {
                let prefix = key + sep
                if lower.hasPrefix(prefix) {
                    return t.dropFirst(prefix.count).drop(while: \.isWhitespace)
                }
            }
            return t
        }

        let afterURLKey = stripKey(s[...], key: "url")
        guard let (url, tail) = takeArg(afterURLKey), !url.isEmpty else { return nil }
        let rem = tail.drop(while: { $0.isWhitespace || $0 == "," })
        guard !rem.isEmpty else { return (url, nil) }
        let afterAppKey = stripKey(rem, key: "app")
        let appTrimmed = afterAppKey.trimmingCharacters(in: .whitespaces)
        if appTrimmed.isEmpty { return (url, nil) }
        if appTrimmed.first == "\"" || appTrimmed.first == "'" {
            guard let (app, _) = takeArg(afterAppKey) else { return (url, nil) }
            return (url, app.trimmingCharacters(in: .whitespaces))
        }
        return (url, appTrimmed)
    }
}

public extension Command {
    /// Parse a structured wire command (`verb` + `args`). Returns nil for verbs
    /// that are parsed via `CommandParser.parse(_:)` line grammar.
    static func parse(verb: String, args: [String: JSONValue]) -> ParsedLine.Result? {
        switch verb.lowercased() {
        case "open_url":
            guard let rawURL = args["url"]?.string else { return .rejected("bad_url") }
            let trimmedURL = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard SafeURL.validate(trimmedURL) != nil else { return .rejected("bad_url") }
            if let rawApp = args["app"]?.string {
                let app = rawApp.trimmingCharacters(in: .whitespacesAndNewlines)
                if !app.isEmpty {
                    guard AppName.isSafe(app) else { return .rejected("bad_app_name") }
                    return .command(.openURL(url: trimmedURL, app: app))
                }
            }
            return .command(.openURL(url: trimmedURL, app: nil))
        case "paste_drawing":
            guard let text = args["text"]?.string, Drawing.isExcalidraw(text) else { return .rejected("bad_drawing") }
            return .command(.pasteDrawing(text: text))
        case "highlight":
            guard let text = args["text"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                  text.count <= CommandParser.maxTypeChars else { return .rejected("highlight needs words from the page") }
            let note = args["note"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .command(.highlight(text: text, note: note.isEmpty ? nil : String(note.prefix(CommandParser.maxCaptionChars))))
        case "open_beside":
            guard let url = args["url"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), SafeURL.validate(url) != nil else { return .rejected("bad_url") }
            return .command(.openBeside(url: url))
        default:
            return nil
        }
    }
}

public enum Drawing {
    public static let maxChars = 200_000

    /// Only what Excalidraw itself copies; never any other text.
    public static func isExcalidraw(_ text: String) -> Bool {
        guard text.count <= maxChars, let data = text.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return o["type"] as? String == "excalidraw/clipboard" && (o["elements"] as? [Any])?.isEmpty == false
    }
}

/// Strict URL validator for `open_url`: only `http://` and `https://` with a
/// valid non-empty host. Refuses `javascript:`, `file:`, `data:`, `ssh:`, etc.
public enum SafeURL {
    public static func validate(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048 else { return nil }
        guard trimmed.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              !host.contains(where: \.isWhitespace),
              host.contains(where: { $0.isLetter || $0.isNumber }),
              let url = components.url
        else { return nil }
        return url
    }

    public static func host(of raw: String) -> String? {
        validate(raw)?.host
    }
}

/// Known macOS web browsers shared across `open_url` and address-bar detection.
public enum BrowserApps {
    public static let canonicalNames: [String] = [
        "Google Chrome",
        "Dia",
        "Safari",
        "Arc",
        "Brave Browser",
        "Firefox",
        "Microsoft Edge",
        "Orion",
        "Zen",
        "Zen Browser",
        "Opera",
        "Vivaldi",
        "Comet",
    ]

    private static let normalizedNames: Set<String> = [
        "google chrome", "chrome", "chromium",
        "dia",
        "safari", "safari technology preview",
        "arc",
        "brave browser", "brave",
        "firefox", "firefox developer edition",
        "microsoft edge", "edge",
        "orion",
        "zen", "zen browser",
        "opera",
        "vivaldi",
        "comet",
    ]

    private static let channelSuffixes = [" beta", " canary", " dev", " nightly", " browser"]

    public static func isBrowser(_ appName: String) -> Bool {
        var lower = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if normalizedNames.contains(lower) { return true }
        // Strip parenthesized channel suffix like "Dia (Beta)".
        let stripped = AppName.baseName(lower)
        if stripped != lower {
            lower = stripped
            if normalizedNames.contains(lower) { return true }
        }
        for suffix in channelSuffixes where lower.hasSuffix(suffix) {
            let stem = String(lower.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if normalizedNames.contains(stem) { return true }
        }
        return false
    }
}

/// What `open_app` accepts: a plain app name. Paths, URLs and anything a shell
/// would interpret are refused before the name is even looked up.
public enum AppName {
    static let forbidden = CharacterSet(charactersIn: "/\\:;|&$`<>*?~\"'{}[]!#%=").union(.controlCharacters).union(.newlines)

    public static func isSafe(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 80 && !name.contains("..") && !name.hasPrefix(".") && !name.hasPrefix("-")
            && name.rangeOfCharacter(from: forbidden) == nil
    }

    /// What people call an app, and the name of its bundle.
    static let aliases = [
        "chrome": "Google Chrome",
        "brave": "Brave Browser",
        "edge": "Microsoft Edge",
        "settings": "System Settings", "system preferences": "System Settings", "preferences": "System Settings",
        "vscode": "Visual Studio Code", "vs code": "Visual Studio Code", "code": "Visual Studio Code",
        "iterm": "iTerm", "iterm2": "iTerm",
        "calc": "Calculator",
        "zoom": "zoom.us",
        "imessage": "Messages", "i message": "Messages", "imessages": "Messages",
    ]

    private static let genericSuffixes = ["browser", "app", "application"]

    private static func stripGenericSuffix(_ name: String) -> String? {
        let parts = name.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count >= 2, let last = parts.last, genericSuffixes.contains(last.lowercased()) else { return nil }
        return parts.dropLast().joined(separator: " ")
    }

    static func baseName(_ name: String) -> String {
        let utf8 = name.utf8
        guard utf8.last == 0x29 else { return name } // ')'
        var i = utf8.index(before: utf8.endIndex)
        let closeIdx = i
        var openIdx: String.Index?
        while i > utf8.startIndex {
            i = utf8.index(before: i)
            let b = utf8[i]
            if b == 0x29 { return name } // nested ')'
            if b == 0x28 { // '('
                openIdx = i
                break
            }
        }
        guard let open = openIdx, utf8.index(after: open) < closeIdx else { return name }
        var stemEnd = open
        while stemEnd > name.startIndex {
            let prev = name.index(before: stemEnd)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 || (b >= 0x80 && name[prev].isWhitespace) {
                stemEnd = prev
            } else {
                break
            }
        }
        guard stemEnd > name.startIndex else { return name }
        return String(name[..<stemEnd])
    }

    private static func caseInsensitiveEqual(_ a: String, _ b: String) -> Bool {
        let au = a.utf8
        let bu = b.utf8
        var ai = au.startIndex
        var bi = bu.startIndex
        let aEnd = au.endIndex
        let bEnd = bu.endIndex
        while ai < aEnd && bi < bEnd {
            let ab = au[ai]
            let bb = bu[bi]
            if ab >= 0x80 || bb >= 0x80 {
                return a.compare(b, options: .caseInsensitive) == .orderedSame
            }
            let al = (ab >= 65 && ab <= 90) ? ab + 32 : ab
            let bl = (bb >= 65 && bb <= 90) ? bb + 32 : bb
            if al != bl { return false }
            ai = au.index(after: ai)
            bi = bu.index(after: bi)
        }
        return ai == aEnd && bi == bEnd
    }

    private static func letters(_ n: String) -> String {
        let utf8 = n.utf8
        var bytes: [UInt8] = []
        bytes.reserveCapacity(utf8.count)
        for b in utf8 {
            if b >= 0x80 {
                return String(String.UnicodeScalarView(n.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
            }
            if b >= 65 && b <= 90 {
                bytes.append(b + 32)
            } else if (b >= 97 && b <= 122) || (b >= 48 && b <= 57) {
                bytes.append(b)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The one installed app called exactly `name` (ignoring case), else the
    /// unique app whose base name (without a parenthesized channel tag like
    /// "(Beta)") matches, else an installed alias target, else the only one
    /// spelled the same but for spaces: people say "voice memos", its bundle
    /// is VoiceMemos. Trailing generic words ("browser", "app", "application")
    /// are stripped only when the full phrase does not match.
    public static func match(_ name: String, in installed: [String]) -> String? {
        guard isSafe(name) else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        var cachedLetters: [(name: String, full: String, base: String)]?

        func exactly(_ n: String) -> String? {
            installed.first { caseInsensitiveEqual($0, n) }
        }
        func byBaseName(_ n: String) -> String? {
            var match: String?
            for app in installed {
                let candidate = app.utf8.last == 0x29 ? baseName(app) : app
                if caseInsensitiveEqual(candidate, n) {
                    if let prev = match, prev != app { return nil }
                    match = app
                }
            }
            return match
        }
        func spelled(_ n: String) -> String? {
            let key = letters(n)
            guard !key.isEmpty else { return nil }
            let entries: [(name: String, full: String, base: String)]
            if let existing = cachedLetters {
                entries = existing
            } else {
                var built: [(String, String, String)] = []
                built.reserveCapacity(installed.count)
                for app in installed {
                    let full = letters(app)
                    let base = app.utf8.last == 0x29 ? letters(baseName(app)) : full
                    built.append((app, full, base))
                }
                cachedLetters = built
                entries = built
            }
            var match: String?
            for entry in entries {
                if (!entry.full.isEmpty && entry.full == key) || (!entry.base.isEmpty && entry.base == key) {
                    if let prev = match, prev != entry.name { return nil }
                    match = entry.name
                }
            }
            return match
        }
        func resolve(_ candidate: String) -> String? {
            if let hit = exactly(candidate) { return hit }
            if let hit = byBaseName(candidate) { return hit }
            if let alias = aliases[candidate.lowercased()],
               let hit = exactly(alias) ?? byBaseName(alias) ?? spelled(alias) {
                return hit
            }
            return spelled(candidate)
        }

        if let hit = resolve(trimmed) { return hit }
        let base = baseName(trimmed)
        if base != trimmed, let hit = resolve(base) { return hit }
        if let stripped = stripGenericSuffix(trimmed), !stripped.isEmpty {
            return resolve(stripped)
        }
        return nil
    }
}

/// Feed streamed text; get complete, validated lines back immediately.
public struct LineParser {
    public var width: Int?
    public var height: Int?
    public private(set) var buffer = ""
    public private(set) var count = 0
    public private(set) var prose: [String] = []
    var inFence = false

    public init(width: Int? = nil, height: Int? = nil) {
        self.width = width
        self.height = height
    }

    public mutating func feed(_ chunk: String) -> [ParsedLine] {
        guard !chunk.isEmpty else { return [] }
        buffer += chunk
        var out: [ParsedLine] = []
        var cursor = buffer.startIndex
        let utf8 = buffer.utf8
        while let nl = utf8[cursor...].firstIndex(of: 0x0A) {
            let line = String(buffer[cursor..<nl])
            cursor = utf8.index(after: nl)
            out += handle(line)
        }
        if cursor != buffer.startIndex {
            if cursor == buffer.endIndex {
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer = String(buffer[cursor...])
            }
        }
        return out
    }

    public mutating func flush() -> [ParsedLine] {
        let line = buffer
        buffer = ""
        return line.trimmingCharacters(in: .whitespaces).isEmpty ? [] : handle(line)
    }

    mutating func handle(_ rawLine: String) -> [ParsedLine] {
        var line = rawLine
        let strippedSub = CommandParser.trimSpaces(line[...])
        if strippedSub.hasPrefix("```") {
            inFence.toggle()
            let rest = CommandParser.trimSpaces(strippedSub.drop(while: { $0 == "`" }))
            let isTag = !rest.isEmpty && rest.utf8.allSatisfy { b in
                (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 95 || b == 45
            }
            if rest.isEmpty || (isTag && !CommandParser.verbs.contains(rest.lowercased())) { return [] }
            line = String(rest)
        }
        guard let p = CommandParser.parse(line, width: width, height: height, index: count) else {
            if !strippedSub.isEmpty { prose.append(String(strippedSub)) }
            return []
        }
        count += 1
        return [p]
    }
}
