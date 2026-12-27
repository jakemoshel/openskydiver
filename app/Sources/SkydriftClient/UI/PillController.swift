import AppKit
import Combine
import SwiftUI

/// The pill's window. It never becomes key, so a click on it leaves the
/// keyboard where it is.
final class PillPanel: ControlPanel {
    /// What a press on the pill can hit.
    enum Zone: Equatable { case surface, stop, send, buttons }

    /// Movement past this many points is a drag.
    static let dragThreshold: CGFloat = 4

    var zone: (CGPoint) -> Zone = { _ in .surface }
    var onClick: (() -> Void)?
    var onStop: (() -> Void)?
    var onSend: (() -> Void)?
    var onMoved: ((CGVector) -> Void)?
    var onDropped: (() -> Void)?
    var onMenu: ((NSEvent) -> Void)?
    var pill: () -> CGRect = { .zero }
    /// The pointer on the screen. Events know only their place in this window, which moves.
    var pointer: () -> CGPoint = { NSEvent.mouseLocation }

    private var press: (start: CGPoint, last: CGPoint, zone: Zone, dragging: Bool)?

    override var canBecomeKey: Bool { false }
    override var controlFrame: CGRect { pill() }

    override func sendEvent(_ e: NSEvent) {
        switch e.type {
        case .rightMouseDown: onMenu?(e)
        case .leftMouseDown where e.modifierFlags.contains(.control): onMenu?(e)
        case .leftMouseDown:
            let at = pointer()
            let zone = zone(at)
            if zone == .stop {
                // At once: waiting for the button to come up would cost time.
                press = nil
                onStop?()
                return
            }
            if zone == .send {
                press = nil
                onSend?()
                return
            }
            press = (at, at, zone, false)
            super.sendEvent(e)
        case .leftMouseDragged:
            guard var p = press else { return }
            let at = pointer()
            if !p.dragging {
                guard hypot(at.x - p.start.x, at.y - p.start.y) > Self.dragThreshold else { return super.sendEvent(e) }
                p.dragging = true
                releaseButtons(e)
            }
            onMoved?(CGVector(dx: at.x - p.last.x, dy: at.y - p.last.y))
            p.last = at
            press = p
        case .leftMouseUp:
            guard let p = press else { return }
            press = nil
            if p.dragging { return onDropped?() ?? () }
            super.sendEvent(e)
            if p.zone == .surface { onClick?() }
        default:
            super.sendEvent(e)
        }
    }

    /// A drag that began on a button must not press it: let go far away from it.
    private func releaseButtons(_ e: NSEvent) {
        guard let up = NSEvent.mouseEvent(with: .leftMouseUp, location: CGPoint(x: -10_000, y: -10_000), modifierFlags: [],
                                          timestamp: e.timestamp, windowNumber: windowNumber, context: nil,
                                          eventNumber: e.eventNumber, clickCount: 1, pressure: 0) else { return }
        super.sendEvent(up)
    }
}

/// Its controls answer to the first click although the app is not active.
public final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Shows the pill, sizes its window with its state, and handles its clicks.
public final class PillController: NSObject, NSPopoverDelegate {
    /// A click on the pill: turn Skydrift on or off.
    public var onToggle: (() -> Void)?
    /// The menu for a right click, the same one the menu-bar icon has.
    public var menu: (() -> NSMenu?)?
    /// Tooltip while off.
    public var hint: String? { didSet { updateToolTip() } }

    let panel = PillPanel(owner: "pill", level: .statusBar)
    private let model: BuddyModel
    private let store: PillPlacementStore
    private var changes: AnyCancellable?
    private var refreshQueued = false
    private let message = NSPopover()
    private var shown: PillState?
    public var hidesWhenIdle = false {
        didSet { if changes != nil && oldValue != hidesWhenIdle { refresh() } }
    }
    /// The last thing VoiceOver said, so listening is not announced again after words that came to nothing.
    private var announced: String?
    /// The pill itself, AppKit coordinates.
    private var rect = CGRect.zero
    private var settle: Timer?
    private var screen: NSScreen?

    init(model: BuddyModel, defaults: UserDefaults = .standard) {
        self.model = model
        store = PillPlacementStore(defaults: defaults)
        super.init()
        message.delegate = self
        let host = FirstClickHostingView(rootView: PillView(model: model, onToggle: { [weak self] in self?.click() }))
        host.sizingOptions = []
        panel.contentView = host
        panel.pill = { [weak self] in self?.rect ?? .zero }
        panel.zone = { [weak self] in self?.zone(at: $0) ?? .surface }
        panel.onClick = { [weak self] in self?.click() }
        panel.onStop = { [weak model] in model?.onStop?() }
        panel.onSend = { [weak model] in model?.onCommitSpeech?() }
        panel.onMoved = { [weak self] in self?.move(by: $0) }
        panel.onDropped = { [weak self] in self?.dropped() }
        panel.onMenu = { [weak self] e in
            guard let self, let menu = self.menu?(), let view = self.panel.contentView else { return }
            NSMenu.popUpContextMenu(menu, with: e, for: view)
        }
    }

    private func click() {
        if message.isShown {
            message.performClose(nil)
            return
        }
        let text: String
        if case .stopped(let notice) = model.pill, notice != "Stopped" {
            text = notice
        } else if case .reply(let reply) = model.pill {
            text = reply
        } else {
            onToggle?()
            return
        }
        guard let anchor = panel.contentView else { return }
        message.behavior = .transient
        message.contentViewController = NSHostingController(rootView:
            ScrollView {
                Text(text)
                    .font(Sky.body)
                    .foregroundStyle(Sky.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Sky.Space.l)
            }
            .frame(width: 340, height: 160)
        )
        message.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    public func popoverDidClose(_ notification: Notification) { refresh() }

    func show(hidesWhenIdle: Bool) {
        self.hidesWhenIdle = hidesWhenIdle
        screen = savedScreen()
        shown = nil
        refresh()
        guard changes == nil else { return }
        // Runs before this pass of the run loop draws, so the window has its
        // new size in the same frame as its content.
        changes = model.objectWillChange.sink { [weak self] _ in
            guard let self, !self.refreshQueued else { return }
            self.refreshQueued = true
            RunLoop.main.perform(inModes: [.common]) {
                self.refreshQueued = false
                self.refresh()
            }
        }
    }

    func hide() {
        changes = nil
        message.close()
        settle?.invalidate()
        panel.orderOut(nil)
        if model.pillRect != nil { model.pillRect = nil }
    }

    /// Displays came, went or changed size.
    func screensChanged() {
        screen = savedScreen()
        if panel.isVisible { place(animated: false) }
    }

    private func refresh() {
        let pill = model.pill
        if hidesWhenIdle, pill == .idle, model.bubble == nil {
            if message.isShown { return }
            if panel.isVisible { panel.orderOut(nil) }
            if model.pillRect != nil { model.pillRect = nil }
            settle?.invalidate()
            settle = nil
            shown = nil
            announced = nil
            return
        }
        guard pill != shown else { return }
        let resized = pill.size != shown?.size, first = shown == nil
        shown = pill
        updateToolTip()
        if resized { place(animated: !first && !Sky.Motion.reduced) }
        if !panel.isVisible { panel.orderFrontRegardless() }
        guard let words = pill.announcement, words != announced else { return }
        announced = words
        if !first || hidesWhenIdle { Announcer.announce(words, high: pill.icon == .confirming) }
    }

    private func updateToolTip() { panel.contentView?.toolTip = model.pill == .idle ? hint : nil }

    // MARK: - Geometry

    private func savedScreen() -> NSScreen? {
        NSScreen.screens.first { PillPlacementStore.name(of: Displays.id(of: $0)) == store.display } ?? NSScreen.screens.first
    }

    /// The usable part of a screen, local to it, y downward.
    private static func visible(_ s: NSScreen) -> CGRect {
        let top = max(s.frame.maxY - s.visibleFrame.maxY, s.safeAreaInsets.top)
        return CGRect(x: s.visibleFrame.minX - s.frame.minX, y: top, width: s.visibleFrame.width,
                      height: s.frame.maxY - s.visibleFrame.minY - top)
    }

    private func place(animated: Bool) {
        guard let screen else { return }
        let visible = Self.visible(screen)
        let p = store.placement(on: PillPlacementStore.name(of: Displays.id(of: screen))) ?? .standard(topInset: visible.minY)
        let local = p.frame(model.pill.size, width: screen.frame.width, visible: visible)
        let next = CGRect(x: screen.frame.minX + local.minX, y: screen.frame.maxY - local.maxY, width: local.width, height: local.height)
        let old = rect
        rect = next
        let quartz = Displays.toQuartz(next)
        if model.pillRect != quartz { model.pillRect = quartz }
        settle?.invalidate()
        guard animated, old != .zero else { return finishPlacing() }
        // Room for both sizes until the spring settles; the pill hangs from
        // the middle of the top edge.
        let room: CGFloat = 2
        let size = CGSize(width: max(old.width, next.width) + room * 2, height: max(old.height, next.height) + room)
        panel.setFrame(CGRect(x: next.midX - size.width / 2, y: next.maxY - size.height, width: size.width, height: size.height), display: true)
        let end = BuddyModel.now + Sky.Motion.pillSettle
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.panel.invalidateShadow()
            if BuddyModel.now >= end { self.finishPlacing() }
        }
        RunLoop.main.add(t, forMode: .common)
        settle = t
    }

    private func finishPlacing() {
        settle?.invalidate()
        settle = nil
        panel.setFrame(rect, display: true)
        panel.invalidateShadow()
    }

    private func move(by d: CGVector) {
        rect = rect.offsetBy(dx: d.dx, dy: d.dy)
        let quartz = Displays.toQuartz(rect)
        if model.pillRect != quartz { model.pillRect = quartz }
        panel.setFrame(panel.frame.offsetBy(dx: d.dx, dy: d.dy), display: true)
    }

    private func dropped() {
        let middle = CGPoint(x: rect.midX, y: rect.midY)
        if let s = NSScreen.screens.first(where: { $0.frame.contains(middle) }) { screen = s }
        guard let screen else { return }
        let local = CGRect(x: rect.minX - screen.frame.minX, y: screen.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
        store.save(PillPlacement(droppedAt: local, width: screen.frame.width), on: PillPlacementStore.name(of: Displays.id(of: screen)))
        place(animated: false)
    }

    private func zone(at p: CGPoint) -> PillPanel.Zone {
        switch model.pill {
        case .confirm: return .buttons
        case .acting where p.x > rect.maxX - PillState.Layout.stopButton - PillState.Layout.gap: return .stop
        case .hearing where p.x > rect.maxX - PillState.Layout.stopButton - PillState.Layout.gap: return .send
        default: return .surface
        }
    }
}
