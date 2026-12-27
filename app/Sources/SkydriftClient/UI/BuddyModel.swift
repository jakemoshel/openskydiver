import AppKit
import Combine
import SkydriftCore
import QuartzCore
import SwiftUI

/// Everything the pill and the overlay show: what the agent is doing, the
/// pending confirmation, callouts and the answer card. Positions are Quartz
/// global points. The session and the app write here; `OverlayController`
/// steps time with `advance`. Main thread only.
public final class BuddyModel: ObservableObject {
    /// The agent's own cursor, drawn when it acts without the real pointer.
    public struct Pose: Equatable {
        public var tip: CGPoint = .zero
        public var tilt: Double = 0
        public var scale: Double = 1
    }

    /// High-frequency agent cursor state, separated from `BuddyModel` so 60 Hz
    /// cursor flight invalidates only the cursor layer.
    public final class CursorModel: ObservableObject {
        @Published public internal(set) var pose = Pose()
        @Published public internal(set) var showsCursor = false

        public init() {}

        func setPose(_ next: Pose) {
            if pose != next { pose = next }
        }

        func setShowsCursor(_ next: Bool) {
            if showsCursor != next { showsCursor = next }
        }
    }

    /// The answer card.
    public struct Bubble: Equatable {
        public enum Style: Equatable { case transcript, say }
        /// Baseline hold time for short answers, seconds.
        public static let lifetime = 7.0
        /// Upper bound for long multi-sentence answers, seconds.
        public static let maxLifetime = 14.0
        static let fade = 0.2
        public var text: String
        public var style: Style
        public var start: Double

        public init(text: String, style: Style, start: Double) {
            self.text = text
            self.style = style
            self.start = start
        }

        /// Hold time in seconds: 7 s for short replies, scaling with word count up to 14 s.
        public static func duration(for text: String) -> Double {
            let words = text.split(whereSeparator: \.isWhitespace).count
            return min(maxLifetime, max(lifetime, 4.0 + Double(words) * 0.25))
        }

        public var duration: Double { Self.duration(for: text) }

        /// Characters of a type-on at `time` (22 ms each, 0.9 s at most). The
        /// answer card shows its whole text at once.
        public func visible(at time: Double) -> Int {
            guard style == .say else { return text.count }
            let per = min(0.022, 0.9 / Double(max(1, text.count)))
            return min(text.count, Int((time - start) / per))
        }
        public func expired(at time: Double) -> Bool { style == .say && time >= start + duration }
        public func opacity(at time: Double) -> Double {
            guard style == .say, time > start + duration else { return 1 }
            return max(0, 1 - (time - start - duration) / Self.fade)
        }
    }

    public struct Confirm: Equatable {
        public var id: String
        public var prompt: ConfirmPrompt
        public var total: Double
        public var start: Double
        public var pausedFor: Double = 0
        public var hoverStart: Double?
        public func remaining(at time: Double) -> Double {
            let paused = pausedFor + (hoverStart.map { time - $0 } ?? 0)
            return max(0, total - (time - start - paused))
        }
    }

    public struct Ink: Identifiable, Equatable {
        public var id = UUID()
        public var shape: String
        public var rect: CGRect  // global points
        public var until: Double
        public var text: String?
        var strokeEnd: CGPoint?

        public init(shape: String, rect: CGRect, until: Double, text: String? = nil) {
            self.shape = shape
            self.rect = rect
            self.until = until
            self.text = text
        }

        /// Teaching callouts follow the target app. Glance marks only flash briefly.
        var isCallout: Bool { shape == "box" || shape == "label" || shape == "circleAnnotation" || strokeEnd != nil }
    }

    /// Words of a page the agent marked.
    struct Mark: Identifiable, Equatable {
        var id: UUID
        var note: String?
        var shape: TextMark.Shape
        var until: Double
    }

    /// A short-lived message that replaces the pill's state.
    struct Notice: Equatable {
        var state: PillState
        var until: Double
    }

    struct Heard: Equatable {
        var text: String
        var until: Double
    }

    static let stoppedFor = 1.2
    static let controlFor = 3.0
    static let errorFor = 5.0
    static let heardFor = 6.0

    @Published public private(set) var state: BuddyState = .idle
    @Published public private(set) var labelText = ""
    public let cursor = CursorModel()
    public var pose: Pose { cursor.pose }
    public var showsCursor: Bool { cursor.showsCursor }
    @Published public private(set) var bubble: Bubble?
    @Published public private(set) var confirm: Confirm?
    @Published public private(set) var ink: [Ink] = []
    @Published private(set) var marks: [Mark] = [] {
        didSet { if marks.map(\.id) != oldValue.map(\.id) { onMarks?(Set(marks.map(\.id))) } }
    }
    @Published private(set) var notice: Notice?
    @Published private(set) var heard: Heard?
    /// The words so far of a sentence the user has not finished.
    @Published private(set) var stableWords = 0
    @Published public private(set) var hearing: String?
    /// Plain words for the running command.
    @Published private(set) var acting: String?

    /// The microphone is on (hands-free, held, or Live).
    @Published public var micOn = false {
        didSet {
            guard micOn != oldValue else { return }
            levels = []
            if !micOn { clearHearing() }
        }
    }
    /// Why listening has not started although the microphone is switched on.
    @Published public var preparing: String?
    @Published public var overlayColor = OverlayColor.cyan
    /// The pill's frame, Quartz global points; the answer card hangs from it.
    @Published public internal(set) var pillRect: CGRect?

    /// Start each flight at the real pointer. Off: where the last one ended.
    public var followPointer = true
    public var onStop: (() -> Void)?
    public var onCommitSpeech: (() -> Void)?
    public var onConfirm: ((String, Bool) -> Void)?
    /// Something needs time to pass; `OverlayController` starts its timer.
    var onWake: (() -> Void)?
    /// The marks still on screen, after one came or went.
    var onMarks: ((Set<UUID>) -> Void)?
    /// The app the user looks at, remembered with each callout.
    var frontApp: () -> pid_t? = { Apps.lastNonSelfFrontmostApp?.pid }

    /// Recent loudness 0...1, oldest first. Not published: the Line reads it per frame.
    public private(set) var levels: [Double] = []
    var flight: Flight?
    private var stateReset: Double?
    private var calloutApp: pid_t?

    public init() {}

    public static var now: Double { CACurrentMediaTime() }

    // MARK: - What the pill shows

    public var pill: PillState {
        if let confirm { return .confirm(confirm.prompt) }
        if let notice { return notice.state }
        if state == .working { return .acting(acting ?? labelText) }
        if let hearing { return .hearing(hearing) }
        if state == .thinking { return .heard(heard?.text ?? labelText) }
        if let bubble { return .reply(bubble.text) }
        if let heard { return .heard(heard.text) }
        if micOn, let preparing { return .preparing(preparing) }
        // skydrift-client has no switch: sound arriving means its microphone is on.
        if micOn || (state == .listening && (levels.last ?? 0) > 0) { return .listening }
        return .idle
    }

    // MARK: - From the session

    public func setLabel(_ label: String, detail: String? = nil) {
        let s = BuddyState(label: label)
        set(state: s, text: s == .working ? detail ?? label : s == .idle ? "" : label)
    }

    public func set(state s: BuddyState, text: String? = nil) {
        if s == .listening || s == .idle, state == .working || state == .thinking || state == .done, heard != nil { heard = nil }
        // While thinking or acting, the pill displays the task, not the reply.
        // Start the reading interval once that reply can actually be seen.
        if (state == .thinking || state == .working), s != .thinking, s != .working, bubble != nil {
            bubble?.start = Self.now
        }
        if state != s { state = s }
        let nextLabel = text ?? s.word
        if labelText != nextLabel { labelText = nextLabel }
        if s != .working, acting != nil { acting = nil }
        if s != .waiting, confirm != nil { confirm = nil }
        if s != .working && s != .waiting && flight == nil { cursor.setShowsCursor(false) }
        stateReset = s == .done ? Self.now + 0.35 : (s == .error ? Self.now + 4 : nil)
        onWake?()
    }

    /// The command runs already; this only says so.
    func began(_ command: Command, simulated: Bool = false) {
        guard let doing = ActionWords.doing(command) else { return }
        let words = simulated ? "Dry run: " + doing : doing
        if heard != nil { heard = nil }
        if notice != nil { notice = nil }
        if state != .working && state != .thinking && bubble != nil { bubble = nil }
        if acting != words { acting = words }
        if state != .working { set(state: .working, text: words) }
    }

    /// The app reported what the command did.
    func finished(_ command: Command, _ outcome: ExecOutcome) {
        guard state == .working else { return }
        let app = ActionWords.clipped(outcome.observed["app"] ?? "")
        let destination: String
        let confirmed: String
        let waiting: String
        switch command {
        case .openApp(let name):
            destination = app.isEmpty ? ActionWords.clipped(name) : app
            confirmed = "Opened \(destination)"
            waiting = "Waiting for \(destination)"
        case .openURL(let url, _):
            destination = SafeURL.host(of: url) ?? "the page"
            confirmed = app.isEmpty ? "Browser window ready" : "\(app) window ready"
            waiting = app.isEmpty ? "Waiting for the browser" : "Waiting for \(app)"
        case .openBeside(let url):
            destination = SafeURL.host(of: url) ?? "the page"
            confirmed = "Browser window ready"
            waiting = "Waiting for the page"
        default:
            if let words = ActionWords.clicked(outcome), acting != words { acting = words } // a dry run clicks nothing
            return
        }
        if outcome.via == "dry-run" || outcome.via == "virtual" {
            let next = "Dry run: opening simulated"
            if acting != next { acting = next }
        } else if !outcome.ok {
            if outcome.error == "cancelled" {
                let next = "Opening canceled"
                if acting != next { acting = next }
            } else {
                showError("Couldn’t open \(destination)")
            }
        } else {
            // A Workspace ACK can mean only that the process started. A URL
            // ACK does not prove the page loaded, even with a visible window.
            let next = outcome.observed["window_visible"] == "true" ? confirmed : waiting
            if acting != next { acting = next }
        }
    }

    public func showError(_ text: String) {
        set(state: .error, text: text)
        show(.stopped(text), for: Self.errorFor)
    }

    private func show(_ s: PillState, for seconds: Double) {
        notice = Notice(state: s, until: Self.now + seconds)
        onWake?()
    }

    /// An answer to read. A new answer replaces the one on screen.
    public func say(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        bubble = Bubble(text: trimmed, style: .say, start: Self.now)
        onWake?()
    }

    func acceptedRequest() {
        if notice != nil { notice = nil }
        if bubble != nil { bubble = nil }
    }

    /// An ordinary hands-free transcript is still waiting for the speech gate.
    /// Background conversation must not dismiss a result or replace a live task.
    public func transcript(_ text: String, deliberate: Bool = true) {
        guard !text.isEmpty else { return }
        clearHearing()
        if deliberate { acceptedRequest() }
        else if bubble != nil || notice != nil || state == .working || state == .thinking { return }
        heard = Heard(text: text, until: Self.now + Self.heardFor)
        onWake?()
    }

    public func speechStarted(deliberate: Bool = true) {
        clearHearing()
        guard deliberate else { return }
        if heard != nil { heard = nil }
        acceptedRequest()
    }

    /// What the user said so far. Only the pill and the command bar show it.
    public func partialTranscript(_ text: String) {
        guard !text.isEmpty else { return }
        let previous = (hearing ?? "").split(whereSeparator: \.isWhitespace)
        let words = text.split(whereSeparator: \.isWhitespace)
        let stable = zip(previous, words).prefix { $0.0 == $0.1 }.count
        if stableWords != stable { stableWords = stable }
        if hearing != text { hearing = text }
    }

    /// The sentence came to nothing, or the microphone is off.
    public func clearHearing() {
        if hearing != nil { hearing = nil }
    }

    public func requestConfirm(id: String, summary: String, countdown: Double) {
        if notice != nil { notice = nil }
        set(state: .waiting)
        confirm = Confirm(id: id, prompt: ConfirmPrompt(summary: summary), total: max(1, countdown), start: Self.now)
        onWake?()
    }

    public func answerConfirm(_ approved: Bool) {
        guard let c = confirm else { return }
        confirm = nil
        onConfirm?(c.id, approved)
        set(state: approved ? .working : .idle)
    }

    /// Time stands still while the pointer rests on the question.
    public func hoverConfirm(_ inside: Bool) {
        guard var c = confirm else { return }
        let t = Self.now
        if inside, c.hoverStart == nil { c.hoverStart = t }
        else if !inside, let h = c.hoverStart { c.pausedFor += t - h; c.hoverStart = nil }
        else { return }
        confirm = c
    }

    /// Loudness 0...1. Room noise at the bottom of the scale counts as silence.
    public func setMicLevel(_ level: Double) {
        let floor = 0.12
        let wasAudible = (levels.last ?? 0) > 0
        let sample = min(1, max(0, (level - floor) / (1 - floor)))
        levels = (levels + [sample]).suffix(LineGeometry.points)
        if !micOn, state == .listening, (sample > 0) != wasAudible { objectWillChange.send() }  // `pill` depends on it only then
    }

    public func draw(_ i: Ink) {
        ink.append(i)
        if i.isCallout { calloutApp = frontApp() }
        onWake?()
    }

    func mark(_ m: Mark) {
        marks.append(m)
        calloutApp = frontApp()
        onWake?()
    }

    func moveMark(_ id: UUID, to shape: TextMark.Shape?) {
        guard let i = marks.firstIndex(where: { $0.id == id }) else { return }
        if let shape {
            if marks[i].shape != shape { marks[i].shape = shape }
        } else {
            marks.remove(at: i)
        }
    }

    /// Move the agent's cursor to a global point. Nothing waits for it.
    public func fly(to target: CGPoint) {
        let start = followPointer && !cursor.showsCursor ? Displays.pointer : cursor.pose.tip
        cursor.setShowsCursor(true)
        if Sky.Motion.reduced {
            flight = nil
            cursor.setPose(Pose(tip: target))
        } else {
            flight = Flight.plan(from: start, to: target, at: Self.now)
        }
        onWake?()
    }

    // MARK: - Stop paths

    /// Esc twice or Stop: everything is gone in the next frame.
    public func stopAll(showNotice: Bool = true) {
        clearCallouts()
        endActivity()
        if showNotice { show(.stopped("Stopped"), for: Self.stoppedFor) }
    }

    /// The user touched the mouse or keyboard while the agent acted.
    public func takeOver() {
        endActivity()
        show(.control, for: Self.controlFor)
    }

    /// The session closed: nothing it asked or started is still true.
    func endActivity() {
        if hearing != nil { hearing = nil }
        if heard != nil { heard = nil }
        flight = nil
        set(state: .idle)
        cursor.setShowsCursor(false)
    }

    public func clearCallouts() {
        if !ink.isEmpty { ink = [] }
        if !marks.isEmpty { marks = [] }
        if bubble != nil { bubble = nil }
    }

    func dropMarks() {
        if !marks.isEmpty { marks = [] }
    }

    func removeInk(_ ids: Set<UUID>) {
        guard !ids.isEmpty, ink.contains(where: { ids.contains($0.id) }) else { return }
        ink.removeAll { ids.contains($0.id) }
    }

    /// Screen callouts point at one app; another one in front makes them wrong.
    /// The answer card hangs from the pill and stays visible for its own timer.
    func appActivated(_ pid: pid_t, own: pid_t = ProcessInfo.processInfo.processIdentifier) {
        if pid != own, pid != calloutApp {
            if !ink.isEmpty { ink = [] }
            if !marks.isEmpty { marks = [] }
        }
    }

    // MARK: - Time

    enum Pace { case frames, ticks, rest }

    /// How often `advance` is needed.
    var pace: Pace {
        if flight != nil { return .frames }
        return confirm != nil || notice != nil || heard != nil || bubble != nil || !ink.isEmpty || !marks.isEmpty || stateReset != nil ? .ticks : .rest
    }

    public func advance(pointer: CGPoint, now t: Double = BuddyModel.now) {
        if let f = flight {
            if f.finished(at: t) {
                flight = nil
                cursor.setPose(Pose(tip: f.end))
                if state != .working && state != .waiting { cursor.setShowsCursor(false) }
            } else {
                let p = f.pose(at: t)
                cursor.setPose(Pose(tip: p.point, tilt: p.tilt, scale: p.scale))
            }
        }
        if let r = stateReset, t > r { set(state: .idle) }
        if let n = notice, t > n.until { notice = nil }
        // Keep the request on the pill for as long as the model thinks about it.
        if let h = heard, t > h.until, state != .thinking { heard = nil }
        if let c = confirm, c.remaining(at: t) <= 0 { answerConfirm(false) }  // time-out means no
        let fade = Sky.Motion.fade(reduced: Sky.Motion.reduced)
        if let b = bubble, state != .working, state != .thinking, b.expired(at: t) { withAnimation(fade) { bubble = nil } }
        if marks.contains(where: { $0.until < t }) { withAnimation(fade) { marks.removeAll { $0.until < t } } }
        if ink.contains(where: { $0.until < t }) { withAnimation(fade) { ink.removeAll { $0.until < t } } }
    }
}

/// VoiceOver announcements.
enum Announcer {
    static func announce(_ text: String, high: Bool = false) {
        guard let app = NSApp else { return }
        let priority: NSAccessibilityPriorityLevel = high ? .high : .medium
        NSAccessibility.post(element: app, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: priority.rawValue])
    }
}
