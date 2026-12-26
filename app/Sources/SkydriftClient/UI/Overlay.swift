import AppKit
import SwiftUI

/// Transparent panel covering one screen at screen-saver level. Clicks always
/// go through it and it never becomes key. The user's screenshots show it;
/// the planner's frames leave this app out (`Capture.filter`).
final class OverlayPanel: NSPanel {
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        setFrame(screen.frame, display: false)
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Everything drawn on one screen: callouts, the agent's cursor, the answer card.
struct OverlayRootView: View {
    @ObservedObject var model: BuddyModel
    /// This screen, Quartz global points.
    let screen: ScreenArea

    private var origin: CGPoint { screen.frame.origin }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            let ink = model.ink.filter { screen.frame.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }
            let callouts = CalloutsView(ink: ink, origin: origin, visible: screen.visible, color: model.overlayColor)
            let strokes = ink.filter { $0.shape == "circleAnnotation" || $0.strokeEnd != nil }
            let labels = callouts.captions.filter { $0.ink.shape == "label" }
            let reply = replyPlacement
            callouts
            MarksView(marks: model.marks.filter { screen.frame.contains(CGPoint(x: $0.shape.page.midX, y: $0.shape.page.midY)) }, origin: origin, color: model.overlayColor)
            // Load the local renderer when the panel opens, before the first mark.
            AnnotationView(strokes: strokes, labels: labels, reply: reply, origin: origin, color: model.overlayColor)
                .frame(width: screen.frame.width, height: screen.frame.height)
            OverlayCursorLayer(cursor: model.cursor, screenFrame: screen.frame, origin: origin, color: model.overlayColor)
        }
        .frame(width: screen.frame.width, height: screen.frame.height)
        .allowsHitTesting(false)
    }

    private var replyPlacement: AnnotationView.Reply? {
        guard let bubble = model.bubble, let pill = model.pillRect,
              screen.frame.contains(CGPoint(x: pill.midX, y: pill.midY)) else { return nil }
        let (area, below) = AnswerCard.area(pill: pill, visible: screen.visible)
        return .init(text: bubble.text, frame: area.offsetBy(dx: -origin.x, dy: -origin.y), below: below)
    }
}

/// Observes only `BuddyModel.CursorModel` so 60 Hz cursor motion never
/// invalidates callouts, marks, or the annotation renderer.
struct OverlayCursorLayer: View {
    @ObservedObject var cursor: BuddyModel.CursorModel
    let screenFrame: CGRect
    let origin: CGPoint
    let color: OverlayColor

    var body: some View {
        if cursor.showsCursor, screenFrame.contains(cursor.pose.tip) {
            AgentCursor(pose: cursor.pose, origin: origin, color: color)
        }
    }
}

/// Owns the overlay windows and the pill, and steps the model in time. The
/// timer runs only while something on screen changes with time.
public final class OverlayController {
    public let model: BuddyModel
    /// The pill; made on first use, so tests need no windows.
    public private(set) lazy var pill = PillController(model: model)
    private var panels: [OverlayPanel] = []
    private var timer: Timer?
    private var pace = BuddyModel.Pace.rest
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var shown = false
    private var surfaces: [WeakPanel] = []
    private var targets = CalloutTargets()

    private struct WeakPanel { weak var panel: ControlPanel? }

    public init(model: BuddyModel = BuddyModel()) {
        self.model = model
    }

    public func show(hidesPillWhenIdle: Bool = false) {
        guard !shown else { return }
        shown = true
        add(pill.panel)
        rebuild()
        pill.show(hidesWhenIdle: hidesPillWhenIdle)
        let screens = NotificationCenter.default, apps = NSWorkspace.shared.notificationCenter
        observers = [
            (screens, screens.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                self?.rebuild()
                self?.pill.screensChanged()
            }),
            (apps, apps.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
                guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.model.appActivated(app.processIdentifier)
            }),
        ]
        model.onWake = { [weak self] in self?.keepPace() }
        keepPace()
    }

    public func hide() {
        guard shown else { return }
        shown = false
        model.onWake = nil
        setTimer(.rest)
        observers.forEach { $0.0.removeObserver($0.1) }
        observers = []
        panels.forEach { $0.orderOut(nil) }
        pill.hide()
    }

    /// Another panel of ours that agent clicks may have to pass through.
    public func add(_ panel: ControlPanel) {
        surfaces = surfaces.filter { $0.panel != nil && $0.panel !== panel } + [WeakPanel(panel: panel)]
    }

    /// Window numbers to exclude from capture by id (belt and braces).
    public var windowNumbers: [Int] { (panels + surfaces.compactMap(\.panel)).map(\.windowNumber) }

    private func rebuild() {
        for p in panels {
            p.orderOut(nil)
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: false)  // the number may go to another window of ours
        }
        panels = zip(NSScreen.screens, ScreenArea.current()).map { screen, area in
            let p = OverlayPanel(screen: screen)
            p.contentView = NSHostingView(rootView: OverlayRootView(model: model, screen: area))
            p.orderFrontRegardless()
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: true)
            return p
        }
    }

    // MARK: - Agent clicks under our controls

    /// Until then our controls let clicks through, so an agent click under
    /// them reaches the app and never our own Stop button.
    private(set) var yieldUntil = 0.0
    private static let yieldFor = 0.5

    /// Let the agent's next drive-mode click pass through our controls.
    /// Refused while a confirmation waits: that answer must come from the user.
    public func yieldToAgentClick() -> Bool {
        onMain {
            guard model.confirm == nil else { return false }
            yieldUntil = BuddyModel.now + Self.yieldFor
            surfaces.forEach { $0.panel?.setYielding(true) }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.yieldFor) { [weak self] in self?.endYield() }
            return true
        }
    }

    private func endYield() {
        guard BuddyModel.now >= yieldUntil else { return }  // a later click extended it
        surfaces.forEach { $0.panel?.setYielding(false) }
    }

    // MARK: - Time

    private func keepPace() {
        guard shown, model.pace != pace else { return }
        setTimer(model.pace)
    }

    private func setTimer(_ p: BuddyModel.Pace) {
        timer?.invalidate()
        timer = nil
        pace = p
        guard p != .rest else { return }
        let t = Timer(timeInterval: p == .frames ? 1.0 / 60 : 0.1, repeats: true) { [weak self] _ in self?.step() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func step() {
        model.advance(pointer: Displays.pointer)
        model.removeInk(targets.lost(model.ink))
        keepPace()
    }
}

/// Finds callouts whose target window moved, resized or closed.
struct CalloutTargets {
    struct Window: Equatable {
        var number: Int
        var bounds: CGRect
    }

    private static let interval = 0.2
    private var anchors: [UUID: Window] = [:]
    private var next = 0.0

    mutating func lost(_ ink: [BuddyModel.Ink], now: Double = BuddyModel.now, windows: () -> [Window] = Self.onScreen) -> Set<UUID> {
        let callouts = ink.filter(\.isCallout)
        guard !callouts.isEmpty else {
            anchors = [:]
            next = 0
            return []
        }
        guard now >= next || callouts.contains(where: { anchors[$0.id] == nil }) else { return [] }
        next = now + Self.interval
        let windows = windows()
        var lost: Set<UUID> = []
        var kept: [UUID: Window] = [:]
        for c in callouts {
            let center = CGPoint(x: c.rect.midX, y: c.rect.midY)
            if let known = anchors[c.id] {
                kept[c.id] = known
                if !windows.contains(known) { lost.insert(c.id) }
            } else {
                // Nothing under it (the desktop): it has no window to lose.
                kept[c.id] = windows.first { $0.bounds.contains(center) } ?? Window(number: 0, bounds: .infinite)
            }
        }
        anchors = kept
        return lost.filter { kept[$0]?.number != 0 }
    }

    /// Normal windows of other apps, front to back.
    static func onScreen() -> [Window] {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let own = ProcessInfo.processInfo.processIdentifier
        return info.compactMap { w in
            guard w[kCGWindowLayer as String] as? Int == 0, w[kCGWindowOwnerPID as String] as? pid_t != own,
                  let number = w[kCGWindowNumber as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
            return Window(number: number, bounds: CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0))
        }
    }
}
