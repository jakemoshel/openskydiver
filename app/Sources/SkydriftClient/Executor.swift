import AppKit
import ApplicationServices
import Foundation
import SkydriftCore

/// What happened when one command ran.
public struct ExecOutcome: Sendable {
    public var ok: Bool
    public var error: String?
    /// How it was done: "ax-press", "ax-focus", "ax-insert", "ax-value", "ax-confirm", "pid-events",
    /// "hid-events", "ax-window", "clipboard", "workspace", "dry-run", "virtual", "noop".
    public var via: String
    /// Session-clock time when the OS event (or AX call) was issued.
    public var postedAt: Double?
    /// AX read-back and other facts for `computer.command.results.observed`.
    public var observed: [String: String]
    /// The OS events this command maps to (always filled, also in dry-run).
    public var planned: [OSEvent]
    /// Global point the companion should fly to, if any.
    public var cursor: CGPoint?
    /// For the user only (client log, pill), never sent to the brain: may
    /// name other apps, e.g. "Blocked by Slack".
    public var localNote: String?

    public init(ok: Bool, error: String? = nil, via: String, postedAt: Double? = nil, observed: [String: String] = [:],
                planned: [OSEvent] = [], cursor: CGPoint? = nil)
    {
        self.ok = ok
        self.error = error
        self.via = via
        self.postedAt = postedAt
        self.observed = observed
        self.planned = planned
        self.cursor = cursor
    }

    public var observedJSON: JSONValue {
        var o: [String: JSONValue] = ["via": .string(via)]
        for (k, v) in observed { o[k] = .string(v) }
        return .object(o)
    }
}

/// Runs parsed commands in one of three modes.
///
/// * dry-run: plans OS events, posts nothing.
/// * background: AX first (press, focus, insert text, confirm), else
///   `CGEventPostToPid` to the target app; the real pointer never moves.
/// * drive: real `CGEventPost` to the HID stream (moves the pointer).
///
/// Tracks held keys and buttons and releases them on stop, NACK or crash.
/// Every posted event carries `Skydrift.eventTag`.
///
/// `execute` runs on one queue at a time. `cancel`, `releaseAll` and `held`
/// are safe from any thread and never wait for another app.
public final class Executor {
    public var mode: InputMode
    /// App name or bundle id to aim background input at; nil = the app under the point.
    public var targetApp: String?
    public let poster: EventPoster
    public let clock: SessionClock
    public var held: HeldState { stateLock.withLock { heldState } }
    private var heldState = HeldState()
    /// Guards `heldState`, `lastPID`, the epoch and posting. Never held during
    /// an Accessibility call or a sleep, so Stop cannot be stalled by a hung app.
    let stateLock = NSRecursiveLock()
    private var currentEpoch = 0
    /// Epoch of the command being executed; touched only by `execute`.
    private var activeEpoch = 0
    private struct Draft {
        let id: String
        let pid: pid_t
        let element: AXUIElement
        let value: String
        let expires: Double
    }
    private var draft: Draft?
    var draftField: (pid_t) -> (AXUIElement, String)? = { pid in
        guard let field = AXNode.application(pid: pid).focused, field.pid == pid,
              field.isText, field.role != "AXSecureTextField", field.subrole != "AXSecureTextField",
              let value = field.value
        else { return nil }
        return (field.element, value)
    }
    public var mouseSpeed = MouseSpeed.fast
    /// App the current utterance was spoken at; used when a command has no
    /// point and nothing was clicked since.
    private var boundPID: pid_t?
    /// Parts of our own windows that take clicks (Stop, Confirm).
    var ownControls: () -> [CGRect] = { OwnWindows.snapshot().takingClicks }
    /// Asked to get our own controls out of the way of a drive-mode click;
    /// false (or nil) refuses the click. Runs on the executing thread.
    public var yieldOwnControls: (() -> Bool)?
    /// Runs before drive mode types, so the keys cannot land in our own text field.
    public var onBeforeDriveKeyInput: () -> Void = OwnWindows.resignKeyFocus
    /// Newest captured frame, for `copy_region`.
    public let latestFrame = LatestFrame()
    var pasteboard = NSPasteboard.general
    var screens: () -> [ScreenArea] = ScreenArea.current
    var installedApps: () -> [AppCatalog.Entry] = { AppCatalog.installed() }
    var registeredApp: (String) -> AppCatalog.Entry? = { AppCatalog.registered($0) }
    // Optional overrides keep fixtures independent of AppKit's launch callback.
    var launchApp: ((URL) -> Result<pid_t, AppCatalog.LaunchError>)?
    var openURLInApp: ((URL, URL) -> Result<pid_t, AppCatalog.LaunchError>)?
    var defaultBrowserURL: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) }
    var openURLFallback: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    var appNameForPID: (pid_t) -> String? = { NSRunningApplication(processIdentifier: $0)?.localizedName }
    var isRunning: (URL) -> Bool = AppCatalog.isRunning
    var displays: () -> [DisplayGeometry] = Displays.all
    var frontWindow: (pid_t) -> CGRect? = Displays.frontWindow(of:)
    var foregroundPID: () -> pid_t? = { Apps.frontmost?.processIdentifier }
    /// The app whose window is on top at a point, Skydrift left out.
    lazy var windowOwner: (CGPoint) -> pid_t? = { [ownPID] in Apps.pidAt($0, excluding: [ownPID]) }
    /// Override for tests that do not query a real app's windows.
    var unminimize: ((pid_t) -> Void)?
    /// The clock `open_app` waits with.
    var uptime: () -> Double = { ProcessInfo.processInfo.systemUptime }
    var pause: (Double) -> Void = { usleep(useconds_t($0 * 1_000_000)) }
    /// Our own pid, never targeted.
    let ownPID = ProcessInfo.processInfo.processIdentifier
    /// Where the last pid-targeted command went (keyboard follows the last click).
    public private(set) var lastPID: pid_t?
    /// Background mode tries AX before events. Off = always CGEventPostToPid.
    public var preferAX = true
    /// OS events actually posted (not planned), for proofs and tests.
    public private(set) var postedCount = 0
    private let split = SplitView()
    lazy var splitOpen: (pid_t) -> Bool? = { [split] in split.open(pid: $0) }
    lazy var splitReady: (pid_t) -> Bool = { [split] in split.ready(pid: $0) }
    var canvasFrame: (pid_t) -> CGRect? = AXSearch.canvasFrame(pid:)
    /// Told where the words of a `highlight` stand. Runs on the executing thread.
    var onHighlight: ((TextMark, TextMark.Shape) -> Void)?
    var pages: (pid: pid_t, read: Double, pages: [(page: AXNode, words: PageWords<AXNode>)])?
    var lastMark = -Double.infinity
    /// Element focused by the last background click, used by `type`.
    var lastFocused: AXNode?
    /// Drive mode with a target app: every on-screen window that can take the
    /// click now, front to back, marked when the target owns it; nil when the
    /// target is not running. Replaceable in tests.
    public lazy var windowStack: () -> [StackedWindow]? = { [unowned self] in
        guard let name = self.targetApp, let pid = Apps.find(name)?.processIdentifier else { return nil }
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let own = OwnWindows.snapshot()
        return Self.clickStack(info, target: pid, own: self.ownPID, ownClickThrough: own.clickThrough, ownTakingClicks: own.takingClicks)
    }

    /// The windows a HID click can land on, front to back, from
    /// CGWindowListCopyWindowInfo rows (already front to back, all layers):
    /// floating panels, banners, the Dock, menus and popovers count like any
    /// window, so another app's on top of the target blocks the point. Rows
    /// with alpha 0 are dropped. Skydrift's own windows are dropped only when
    /// they ignore mouse events (`ownClickThrough`, by window number), and
    /// the parts of those that still take clicks (`ownTakingClicks`, Quartz
    /// global points) go on top as blocking.
    static func clickStack(_ info: [[String: Any]], target pid: pid_t, own: pid_t,
                           ownClickThrough: Set<Int>, ownTakingClicks: [CGRect]) -> [StackedWindow] {
        var out = ownTakingClicks.map {
            StackedWindow(x: Double($0.minX), y: Double($0.minY), w: Double($0.width), h: Double($0.height), isTarget: false, owner: "Skydrift")
        }
        for w in info {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            if let a = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, a <= 0 { continue }
            let owner = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            if owner == own, let n = (w[kCGWindowNumber as String] as? NSNumber)?.intValue, ownClickThrough.contains(n) { continue }
            out.append(StackedWindow(x: Double(b["X"] ?? 0), y: Double(b["Y"] ?? 0), w: Double(b["Width"] ?? 0), h: Double(b["Height"] ?? 0),
                                     isTarget: owner == pid && owner != own, owner: w[kCGWindowOwnerName as String] as? String))
        }
        return out
    }
    /// The `off_target_window` error line for the brain, plus a note for the
    /// user only. Another app's name never goes to the brain or a model: the
    /// error says just "blocked by another app's window", and the owner's name
    /// (kCGWindowOwnerName; "Window Server" for the menu bar) goes into the
    /// local note for the client log and the pill.
    static func offTarget(app: String, blocker: StackedWindow?) -> (error: String, localNote: String?) {
        guard let blocker else {
            return ("off_target_window: that point is not on a visible part of \(app)'s windows (a gap or the border "
                + "around them); aim inside a visible part of the app", nil)
        }
        let name = blocker.owner.flatMap { $0.isEmpty ? nil : $0 }
        return ("off_target_window: blocked by another app's window", name.map { "Blocked by \($0)" } ?? "Blocked by another window")
    }

    /// The real pointer (Quartz points), where a press without a point lands.
    public var pointerLocation: () -> (x: Double, y: Double) = {
        let p = CGEvent(source: nil)?.location ?? .zero
        return (Double(p.x), Double(p.y))
    }

    public init(mode: InputMode, targetApp: String? = nil, poster: EventPoster? = nil, clock: SessionClock = SessionClock()) {
        self.mode = mode
        self.targetApp = targetApp
        self.poster = poster ?? (mode == .dryRun ? RecordingPoster() : CGEventPoster())
        self.clock = clock
    }

    public var inputBackend: String {
        switch mode {
        case .dryRun: return "none"
        case .background: return "ax+pid"
        case .drive: return "cgevent"
        }
    }

    // MARK: - Target resolution

    public func targetPID(at point: CGPoint?) -> pid_t? {
        if let name = targetApp {
            return Apps.find(name)?.processIdentifier
        }
        if let p = point, let pid = Apps.pidAt(p, excluding: [ownPID]) { return pid }
        let (last, bound) = stateLock.withLock { (lastPID, boundPID) }
        return last ?? bound ?? Apps.lastNonSelfFrontmostApp?.pid
    }

    /// A new utterance was spoken at `pid`: commands without a point go there.
    public func bind(to pid: pid_t?) {
        stateLock.withLock {
            if lastPID != pid {
                releaseAll()
                lastPID = nil
            }
            boundPID = pid
        }
    }

    // MARK: - Cancel

    /// Pass to `execute` the epoch read when the command was queued; a
    /// `cancel()` in between makes it do nothing.
    public var epoch: Int { stateLock.withLock { currentEpoch } }

    /// The running command posts nothing further.
    public func cancel() {
        stateLock.withLock {
            currentEpoch += 1
            draft = nil
        }
    }

    func discardDraft(id: String) {
        stateLock.withLock {
            if draft?.id == id { draft = nil }
        }
    }

    var cancelled: Bool { epoch != activeEpoch }

    // MARK: - Execute

    public func execute(_ cmd: Command, mapping: Mapping?, epoch: Int? = nil,
                        requiredForegroundPID: pid_t? = nil, draftID: String? = nil) -> ExecOutcome {
        activeEpoch = epoch ?? self.epoch
        if cancelled { return ExecOutcome(ok: false, error: "\(PostError.cancelled)", via: "none") }
        if let requiredForegroundPID,
           (mode != .drive || requiredForegroundPID <= 0 || foregroundPID() != requiredForegroundPID) {
            return ExecOutcome(ok: false, error: "\(PostError.foregroundChanged)", via: "none")
        }
        if let draftID {
            guard let pid = requiredForegroundPID else {
                return ExecOutcome(ok: false, error: "draft_changed", via: "none")
            }
            return executeDraft(cmd, id: draftID, pid: pid, mapping: mapping)
        }
        stateLock.withLock { draft = nil }
        if case .openURL(let url, _) = cmd, SafeURL.validate(url) == nil {
            return ExecOutcome(ok: false, error: "bad_url", via: "none")
        }
        if case .highlight = cmd {} else { pages = nil }  // anything else can change the page
        if mode != .dryRun, let out = native(cmd, mapping: mapping) { return out }
        var planHeld = held
        let planned: [OSEvent]
        do {
            planned = try EventPlanner.plan(cmd, mapping: mapping, held: &planHeld)
        } catch {
            return ExecOutcome(ok: false, error: "no_frame_mapping", via: "none")
        }
        let cursor: CGPoint? = cmd.point.flatMap { p in
            mapping.map { m in let g = m.toGlobal(Double(p.x), Double(p.y)); return CGPoint(x: g.x, y: g.y) }
        }
        switch mode {
        case .dryRun:
            stateLock.withLock { heldState = planHeld }
            for e in planned { try? poster.post(e, to: .system) }
            return ExecOutcome(ok: true, via: cmd.isMutating || cursor != nil ? "dry-run" : "noop", postedAt: clock.now(),
                               planned: planned, cursor: cursor)
        case .drive:
            if hitsOwnControls(planned), yieldOwnControls?() != true {
                return ExecOutcome(ok: false, error: "own_control: OpenSkyDiver's Stop or Confirm button covers that point",
                                   via: "none", planned: planned, cursor: cursor)
            }
            // A release without a point (`release_mouse`) always goes through.
            if targetApp != nil, planned.contains(where: { $0.kind == .mouseDown || $0.kind == .scroll || ($0.kind == .mouseUp && $0.x != nil) }) {
                // HID events land on the frontmost window under the point:
                // refuse any where that is not the target app's.
                guard let stack = windowStack() else {
                    return ExecOutcome(ok: false, error: "no_target_app", via: "none", planned: planned, cursor: cursor)
                }
                if let off = CaptureSource.offTarget(planned, stack: stack, pointer: pointerLocation()) {
                    let msg = Self.offTarget(app: targetApp ?? "the target app", blocker: off.blocker)
                    var out = ExecOutcome(ok: false, error: msg.error, via: "none", planned: planned, cursor: cursor)
                    out.localNote = msg.localNote
                    return out
                }
            }
            if planned.contains(where: { $0.kind == .keyDown || $0.kind == .unicode }) { onBeforeDriveKeyInput() }
            var clipboardBefore: Int?
            if requiredForegroundPID != nil, case .press(let keys) = cmd, Set(keys) == ["cmd", "c"] {
                clipboardBefore = pasteboard.changeCount
            }
            let t = clock.now()
            do {
                try postAll(EventPlanner.paced(planned, speed: mouseSpeed, from: pointerLocation()), to: .system,
                            requiredForegroundPID: requiredForegroundPID)
            } catch {
                return ExecOutcome(ok: false, error: "\(error)", via: "hid-events", planned: planned, cursor: cursor)
            }
            if let clipboardBefore {
                let deadline = ProcessInfo.processInfo.systemUptime + 0.5
                while pasteboard.changeCount == clipboardBefore && ProcessInfo.processInfo.systemUptime < deadline && !cancelled {
                    usleep(10_000)
                }
                if cancelled || foregroundPID() != requiredForegroundPID ||
                    pasteboard.changeCount == clipboardBefore || pasteboard.types?.isEmpty != false {
                    return ExecOutcome(ok: false, error: "copy_not_observed", via: "hid-events", planned: planned)
                }
            }
            return ExecOutcome(ok: true, via: planned.isEmpty ? "noop" : "hid-events", postedAt: t, planned: planned, cursor: cursor)
        case .background:
            return background(cmd, planned: planned, planHeld: planHeld, cursor: cursor)
        }
    }

    private func executeDraft(_ command: Command, id: String, pid: pid_t, mapping: Mapping?) -> ExecOutcome {
        let previous = stateLock.withLock {
            let previous = draft
            draft = nil
            return previous
        }
        let failure = ExecOutcome(ok: false, error: "draft_changed", via: "none")
        if case .type(let text) = command {
            let original = draftField(pid)?.0
            let out = execute(command, mapping: mapping, epoch: activeEpoch, requiredForegroundPID: pid)
            guard out.ok, let original else { return out }
            // The target app may apply the posted text on its next event-loop turn.
            for _ in 0..<5 {
                guard !cancelled, foregroundPID() == pid, let (element, value) = draftField(pid),
                      CFEqual(original, element)
                else { break }
                if value == text {
                    stateLock.withLock {
                        if !cancelled {
                            draft = Draft(id: id, pid: pid, element: element, value: text, expires: uptime() + 15)
                        }
                    }
                    break
                }
                pause(0.02)
            }
            return out
        }
        guard case .press(let keys) = command, keys == ["return"], let previous,
              previous.id == id, previous.pid == pid, uptime() <= previous.expires,
              held.isEmpty, foregroundPID() == pid, !cancelled
        else { return failure }
        var heldState = HeldState()
        guard let planned = try? EventPlanner.plan(command, mapping: mapping, held: &heldState),
              let (element, value) = draftField(pid), CFEqual(previous.element, element),
              value == previous.value
        else { return failure }
        do {
            try postAll(planned, to: .process(pid), requiredForegroundPID: pid)
        } catch { return failure }
        return ExecOutcome(ok: true, via: "pid-events", postedAt: clock.now(), planned: planned)
    }

    func hitsOwnControls(_ planned: [OSEvent]) -> Bool {
        let own = ownControls()
        guard !own.isEmpty else { return false }
        return CaptureSource.pressPoints(planned, pointer: pointerLocation()).contains { p in
            own.contains { $0.contains(CGPoint(x: p.x, y: p.y)) }
        }
    }

    /// Runs on the exec queue and takes `stateLock`, which main takes too: never call `DispatchQueue.main.sync` under that lock.
    func postAll(_ evs: [OSEvent], to target: PostTarget, requiredForegroundPID: pid_t? = nil) throws {
        do {
            try poster.withWindowCache {
                for e in evs {
                    // Observe outside the executor lock, including after any
                    // pacing delay, before posting subsequent protected input.
                    if let requiredForegroundPID {
                        guard foregroundPID() == requiredForegroundPID else { throw PostError.foregroundChanged }
                        if e.kind == .scroll {
                            guard let x = e.x, let y = e.y,
                                  windowOwner(CGPoint(x: x, y: y)) == requiredForegroundPID
                            else { throw PostError.foregroundChanged }
                        }
                    }
                    if e.kind == .sleep {
                        if cancelled { throw PostError.cancelled }
                        try poster.post(e, to: target)
                        continue
                    }
                    try stateLock.withLock {
                        if cancelled { throw PostError.cancelled }
                        try poster.post(e, to: target)
                        postedCount += 1
                        // Track only events actually posted, including partial chords and drags.
                        switch e.kind {
                        case .keyDown:
                            if let key = e.key, !heldState.keys.contains(key) { heldState.keys.append(key) }
                        case .keyUp: heldState.keys.removeAll { $0 == e.key }
                        case .mouseDown: heldState.button = e.button
                        case .mouseUp: heldState.button = nil
                        default: break
                        }
                    }
                }
            }
        } catch {
            releaseAll()
            throw error
        }
    }

    func background(_ cmd: Command, planned: [OSEvent], planHeld: HeldState, cursor: CGPoint?) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none", planned: planned, cursor: cursor) }

        switch cmd {
        case .say, .done, .note, .taskAdd, .taskActivate, .taskDone, .box, .circle, .outline, .label:
            return ExecOutcome(ok: true, via: "noop", postedAt: clock.now(), planned: planned)
        case .wait(let ms):
            usleep(useconds_t(max(0, ms)) * 1000)
            return ExecOutcome(ok: true, via: "noop", postedAt: clock.now(), planned: planned)
        case .inspect:
            guard let p = cursor, let pid = targetPID(at: p) else { return fail("no_target_app") }
            let node = AXNode.application(pid: pid).element(at: p)
            return ExecOutcome(ok: true, via: "ax-read", postedAt: clock.now(), observed: node?.summary ?? [:], planned: planned, cursor: cursor)
        default:
            break
        }

        guard let pid = targetPID(at: cursor) else { return fail("no_target_app") }
        let changed = stateLock.withLock { () -> Bool in
            if !heldState.isEmpty && lastPID != pid {
                releaseAll()
                return true
            }
            lastPID = pid
            return false
        }
        if changed { return fail("target_changed") }
        var axTimedOut = !AXSearch.wakeAccessibility(pid: pid)
        let app = AXNode.application(pid: pid)

        // AX first (skip immediately if wakeAccessibility already timed out).
        if !axTimedOut {
            switch preferAX ? cmd : .wait(ms: 0) {
            case .click(_, _, let button, let count) where button == .left && count == 1:
                if let p = cursor {
                    let (hit, timedOut) = app.elementOrDeepestWithTimeout(at: p)
                    if timedOut { axTimedOut = true }
                    if let hit, let out = axClick(hit, planned: planned, cursor: p) { return out }
                }
            case .type(let text):
                if let out = axType(text, app: app, planned: planned) { return out }
            case .press(let keys) where keys.count == 1:
                if let out = axPress(keys[0], app: app, planned: planned) { return out }
            default:
                break
            }
        }

        // Fallback: events to the process; the real pointer stays put.
        let t = clock.now()
        do {
            try postAll(planned, to: .process(pid))
        } catch {
            return fail("\(error)")
        }
        var observed: [String: String] = ["pid": String(pid)]
        if !axTimedOut, let f = app.focused { observed.merge(f.summary.mapValues { $0 }, uniquingKeysWith: { a, _ in a }) }
        return ExecOutcome(ok: true, via: planned.isEmpty ? "noop" : "pid-events", postedAt: t, observed: observed, planned: planned, cursor: cursor)
    }

    /// What to report when an AX action did not succeed. `.cannotComplete`
    /// (a timeout) means the app may already have acted, for example a button
    /// that opened a modal dialog. Falling back to events could then click or
    /// type twice, so the outcome is final. Nil: nothing happened, fall back.
    static func uncertain(_ err: AXError, via: String, planned: [OSEvent], cursor: CGPoint? = nil) -> ExecOutcome? {
        err == .cannotComplete ? ExecOutcome(ok: false, error: "ax_uncertain", via: via, planned: planned, cursor: cursor) : nil
    }

    func cancelledOutcome(_ planned: [OSEvent]) -> ExecOutcome {
        ExecOutcome(ok: false, error: "\(PostError.cancelled)", via: "none", planned: planned)
    }

    /// Press a button-like element, or focus a text element.
    func axClick(_ hit: AXNode, planned: [OSEvent], cursor: CGPoint) -> ExecOutcome? {
        var node: AXNode? = hit
        for _ in 0..<4 {
            guard let n = node else { break }
            if n.isText {
                if cancelled { return cancelledOutcome(planned) }
                let t = clock.now()
                let err = n.set(kAXFocusedAttribute, kCFBooleanTrue)
                guard err == .success else { return Self.uncertain(err, via: "ax-focus", planned: planned, cursor: cursor) }
                lastFocused = n
                var obs = n.summary
                obs["focused"] = String(AXNode.application(pid: n.pid).focused.map { CFEqual($0.element, n.element) } ?? false)
                return ExecOutcome(ok: true, via: "ax-focus", postedAt: t, observed: obs, planned: planned, cursor: cursor)
            }
            if AXNode.pressRoles.contains(n.role), n.actions.contains(kAXPressAction) {
                if cancelled { return cancelledOutcome(planned) }
                let t = clock.now()
                let err = n.perform(kAXPressAction)
                guard err == .success else { return Self.uncertain(err, via: "ax-press", planned: planned, cursor: cursor) }
                return ExecOutcome(ok: true, via: "ax-press", postedAt: t, observed: n.summary, planned: planned, cursor: cursor)
            }
            node = n.parent
        }
        return nil
    }

    /// AX operations needed by `axType`, isolated for unit tests.
    struct AXTextFieldOps {
        var isSecure: Bool
        var value: () -> String?
        var selectedText: () -> String?
        var isSettable: (String) -> Bool
        var set: (String, CFTypeRef) -> AXError
        var summary: () -> [String: String]
    }

    /// Combine an existing `AXValue` with inserted text for the `AXValue`
    /// fallback. An empty rich-text area (e.g. Apple Notes / NSTextView) often
    /// reports a lone newline as its value; strip newline-only `before` so we
    /// never prepend a stray leading newline.
    static func appendedValue(before: String, inserting text: String) -> String {
        if !before.isEmpty, before.allSatisfy(\.isNewline) { return text }
        return before + text
    }

    /// Insert text into the focused text element of the app.
    func axType(_ text: String, app: AXNode, planned: [OSEvent]) -> ExecOutcome? {
        let candidates = [app.focused, lastFocused].compactMap { $0 }.filter { $0.isText && $0.pid == app.pid }
        guard let field = candidates.first else { return nil }
        let ops = AXTextFieldOps(
            isSecure: field.isSecure,
            value: { field.value },
            selectedText: { field.string(kAXSelectedTextAttribute) },
            isSettable: { field.isSettable($0) },
            set: { field.set($0, $1) },
            summary: { field.summary }
        )
        return axType(text, field: ops, planned: planned)
    }

    func axType(_ text: String, field: AXTextFieldOps, planned: [OSEvent]) -> ExecOutcome? {
        let before = field.isSecure ? "" : (field.value() ?? "")
        let selectedBefore = field.isSecure ? nil : field.selectedText()
        let t = clock.now()
        // 1) Replace the selection (inserts at the caret, like typing).
        if field.isSettable(kAXSelectedTextAttribute) {
            if cancelled { return cancelledOutcome(planned) }
            let err = field.set(kAXSelectedTextAttribute, text as CFString)
            if let out = Self.uncertain(err, via: "ax-insert", planned: planned) { return out }
            if err == .success {
                let after = field.isSecure ? "" : (field.value() ?? "")
                // Accept any actual mutation (including normalized text like smart
                // quotes or trailing newlines), secure fields (where AXValue is
                // hidden), empty inserts, or replacing an identical selection, so we
                // never fall through to AXValue / pid-events and duplicate the text.
                if field.isSecure || text.isEmpty || after != before || selectedBefore == text {
                    var obs = field.summary()
                    if !field.isSecure { obs["value"] = after }
                    return ExecOutcome(ok: true, via: "ax-insert", postedAt: t, observed: obs, planned: planned)
                }
            }
        }
        // 2) Set the whole value.
        if field.isSettable(kAXValueAttribute) {
            if cancelled { return cancelledOutcome(planned) }
            let target = Self.appendedValue(before: before, inserting: text)
            let err = field.set(kAXValueAttribute, target as CFString)
            if let out = Self.uncertain(err, via: "ax-value", planned: planned) { return out }
            if err == .success {
                let after = field.isSecure ? "" : (field.value() ?? "")
                if field.isSecure || after == target || after != before {
                    var obs = field.summary()
                    if !field.isSecure { obs["value"] = after }
                    return ExecOutcome(ok: true, via: "ax-value", postedAt: clock.now(), observed: obs, planned: planned)
                }
            }
        }
        return nil
    }

    /// Return confirms and Escape cancels the focused element when it supports it.
    func axPress(_ key: String, app: AXNode, planned: [OSEvent]) -> ExecOutcome? {
        guard let f = app.focused else { return nil }
        let action: String
        switch key {
        case "return": action = kAXConfirmAction
        case "escape": action = kAXCancelAction
        default: return nil
        }
        guard f.actions.contains(action) else { return nil }
        if cancelled { return cancelledOutcome(planned) }
        let t = clock.now()
        let err = f.perform(action)
        guard err == .success else { return Self.uncertain(err, via: "ax-confirm", planned: planned) }
        return ExecOutcome(ok: true, via: "ax-confirm", postedAt: t, observed: f.summary, planned: planned)
    }

    // MARK: - Stop

    /// Release every held key and button. Returns the names released
    /// (for `computer.input.nack.released`). Waits at most for one event
    /// being posted, never for an app.
    @discardableResult
    public func releaseAll() -> [String] {
        stateLock.lock()
        defer { stateLock.unlock() }
        let names = heldState.names
        guard !names.isEmpty else { return [] }
        let evs = EventPlanner.releaseAll(&heldState)
        switch mode {
        case .dryRun: break
        case .drive: for e in evs { try? poster.post(e, to: .system) }
        case .background:
            if let pid = lastPID { for e in evs { try? poster.post(e, to: .process(pid)) } }
        }
        return names
    }
}
