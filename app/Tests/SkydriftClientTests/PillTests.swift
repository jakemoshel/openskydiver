import AppKit
import Testing
@testable import SkydriftClient
@testable import SkydriftCore

/// What the pill says and does in every state.
@MainActor @Suite(.serialized) struct PillTests {
    let model = BuddyModel()

    private func confirm(_ summary: String = "click 10 10 [Send to Priya]") { model.requestConfirm(id: "c", summary: summary, countdown: 10) }

    // MARK: States

    @Test func voiceTabRemainsAvailableBetweenSessions() {
        _ = NSApplication.shared
        let controller = PillController(model: model)
        controller.onToggle = { [model] in model.micOn.toggle() }
        controller.show(hidesWhenIdle: false)
        defer { controller.hide() }
        let start = model.pillRect
        #expect(start != nil && controller.panel.isVisible)
        #expect(!model.micOn && !controller.panel.canBecomeKey)
        for expected in [PillState.listening, .idle] {
            controller.panel.onClick?()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            #expect(model.pill == expected)
            #expect(controller.panel.isVisible && model.pillRect == start)
        }
    }

    @Test func idlePillHidesUntilTheMicrophoneTurnsOn() {
        _ = NSApplication.shared
        let controller = PillController(model: model)
        controller.show(hidesWhenIdle: true)
        defer { controller.hide() }
        #expect(!controller.panel.isVisible)
        #expect(model.pillRect == nil)

        model.micOn = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(controller.panel.isVisible)

        model.micOn = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(!controller.panel.isVisible)
        #expect(model.pillRect == nil)
    }

    @Test func aReplyAppearsInThePillUntilTheNextRequest() {
        model.transcript("What changed?")
        model.setLabel("Thinking")
        model.say("The file was saved.")
        #expect(model.pill != .reply("The file was saved."))
        model.setLabel("Listening")
        #expect(model.pill == .reply("The file was saved."))
        #expect(model.pill.icon == .on)

        model.speechStarted()
        #expect(model.pill != .reply("The file was saved."))
    }

    @Test func everyStateHasItsSizeLineAndIcon() {
        let ask = PillState.confirm(ConfirmPrompt(summary: "click 1 1 [Send]"))
        let table: [(PillState, CGFloat?, LineShape, PillState.Icon)] = [
            (.idle, 180, .dotted, .off), (.listening, 180, .ripple, .on), (.hearing("hi"), 280, .ripple, .on),
            (.heard("hi"), 220, .flat, .on), (.acting("Clicking"), 220, .sweep, .on),
            (ask, 360, .broken(remaining: 1), .confirming), (.stopped("Stopped"), 148, .squareEnd, .stopped), (.control, nil, .squareEnd, .stopped),
        ]
        for (state, width, line, icon) in table {
            if let width { #expect(state.size.width == width) }
            #expect(state.size.height == (state == ask ? 64 : 32))
            #expect(state.line() == line && state.icon == icon)
        }
        #expect(PillState.control.text == "You have control" && PillState.listening.text == "Listening" && PillState.idle.text == "")
        #expect(ask.line(remaining: 0.4) == .broken(remaining: 0.4))
        let long = String(repeating: "long words ", count: 20)
        #expect(PillState.heard(long).size.width == 360 && PillState.acting(long).size.width == 360)
        #expect(PillState.idle.lineColor == Sky.wave && PillState.listening.lineColor == Sky.live && ask.lineColor == Sky.live)
        #expect(PillState.stopped("Stopped").lineColor == Sky.ink && PillState.control.lineColor == Sky.ink)
    }

    @Test func aRequestGoesFromListeningToActingAndBack() {
        #expect(model.pill == .idle)
        model.micOn = true
        #expect(model.pill == .listening)
        model.preparing = "Voice model 1 / 595 MB"
        #expect(model.pill == .preparing("Voice model 1 / 595 MB"))
        model.preparing = nil
        model.transcript("open the second result")
        #expect(model.pill == .heard("open the second result"))
        model.setLabel("Thinking")
        #expect(model.pill == .heard("open the second result"))  // never "Thinking…" when the request is known
        model.setLabel("Working")
        model.began(.click(x: 1, y: 1, button: .left, count: 1))
        #expect(model.pill == .acting("Clicking"))
        model.finished(.click(x: 1, y: 1, button: .left, count: 1), ExecOutcome(ok: true, via: "ax-press", observed: ["title": "Archive"]))
        #expect(model.pill == .acting("Clicked Archive"))
        model.began(.say(text: "Done"))
        #expect(model.pill == .acting("Clicked Archive"))  // speaking is not an action on the Mac
        model.setLabel("Listening")
        #expect(model.pill == .listening)
        model.micOn = false
        #expect(model.pill == .idle)
    }

    @Test func confirmedLaunchReplacesOpeningAndTheNextActionReplacesItsResult() {
        let open = Command.openApp(name: "Safari")
        model.began(open)
        #expect(model.pill == .acting("Opening Safari"))
        model.finished(open, ExecOutcome(ok: true, via: "workspace", observed: ["app": "Safari", "window_visible": "true"]))
        #expect(model.pill == .acting("Opened Safari"))
        model.setLabel("Working")
        model.began(.press(keys: ["cmd", "l"]))
        #expect(model.pill == .acting("Pressing ⌘L"))
    }

    @Test func launchWithoutAWindowIsDistinctFromAConfirmedLaunchOrFailure() {
        let open = Command.openApp(name: "Safari")
        model.began(open)
        model.finished(open, ExecOutcome(ok: true, via: "workspace", observed: ["app": "Safari", "window_visible": "false"]))
        #expect(model.pill == .acting("Waiting for Safari"))

        model.began(open)
        model.finished(open, ExecOutcome(ok: false, error: "open_failed", via: "none"))
        #expect(model.pill == .stopped("Couldn’t open Safari"))
        model.began(.press(keys: ["return"]))
        #expect(model.pill == .acting("Pressing Return"))
    }

    @Test func openingAURLConfirmsTheWindowNotThePageAndDryRunConfirmsNeither() {
        let open = Command.openURL(url: "https://example.com", app: "Safari")
        model.began(open)
        model.finished(open, ExecOutcome(ok: true, via: "workspace", observed: ["app": "Safari", "window_visible": "true"]))
        #expect(model.pill == .acting("Safari window ready"))

        model.began(open, simulated: true)
        model.finished(open, ExecOutcome(ok: true, via: "dry-run"))
        #expect(model.pill == .acting("Dry run: opening simulated"))
    }

    @Test func wordsExpandToTwoLinesWithoutTalkingOverTheUser() {
        model.micOn = true
        var sizes: [CGSize] = []
        for words in ["open", "open the second", String(repeating: "open the second result ", count: 9)] {
            model.partialTranscript(words)
            #expect(model.pill == .hearing(words) && model.pill.text == words)
            #expect(model.pill.announcement == nil && model.pill.lineColor == Sky.live)
            sizes.append(model.pill.size)
        }
        #expect(sizes.first == CGSize(width: 280, height: 32))
        #expect(sizes.last == CGSize(width: 360, height: 48))
        #expect(model.stableWords == 3)
        #expect(PillState.listening.announcement == "Listening" && PillState.heard("hi").announcement == "Heard hi")
        model.partialTranscript("")
        #expect(model.hearing != nil)  // nothing new was understood
        model.transcript("open the second result")
        #expect(model.hearing == nil && model.pill == .heard("open the second result"))
    }

    @Test func unfinishedWordsLeaveWithTheSentence() {
        let ends: [(String, (BuddyModel) -> Void, PillState)] = [
            ("new speech", { $0.speechStarted() }, .listening), ("no words", { $0.clearHearing() }, .listening),
            ("voice off", { $0.micOn = false }, .idle), ("Esc twice", { $0.stopAll() }, .stopped("Stopped")),
            ("takeover", { $0.takeOver() }, .control),
        ]
        for (name, end, after) in ends {
            let m = BuddyModel()
            m.micOn = true
            m.partialTranscript("delete the")
            #expect(m.pill == .hearing("delete the"))
            end(m)
            #expect(m.hearing == nil && m.pill == after, "\(name)")
        }
    }

    @Test func wordsNeverHideAQuestionOrStop() {
        model.micOn = true
        model.partialTranscript("and then")
        model.began(.click(x: 1, y: 1, button: .left, count: 1))
        #expect(model.pill == .acting("Clicking"))
        confirm()
        #expect(model.pill.icon == .confirming)
    }

    @Test func aDryRunSaysSo() {
        model.began(.scroll(x: 1, y: 1, dx: 0, dy: 5), simulated: true)
        #expect(model.pill == .acting("Dry run: Scrolling down"))
    }

    @Test func stopShowsBrieflyAndWinsOverEverything() {
        model.micOn = false
        model.began(.click(x: 1, y: 1, button: .left, count: 1))
        confirm()
        model.stopAll()
        #expect(model.confirm == nil && model.pill == .stopped("Stopped"))
        model.advance(pointer: .zero, now: BuddyModel.now + 1.1)
        #expect(model.pill == .stopped("Stopped"))
        model.advance(pointer: .zero, now: BuddyModel.now + 1.3)
        #expect(model.pill == .idle)
    }

    @Test func takeoverKeepsTheMicrophoneOnAndTheNextRequestResumes() {
        model.micOn = true
        model.began(.click(x: 1, y: 1, button: .left, count: 1))
        model.takeOver()
        #expect(model.pill == .control && model.micOn)
        model.transcript("now scroll")
        #expect(model.pill == .heard("now scroll"))
    }

    @Test func errorsAreShownInWordsThenLeave() {
        let message = "Microphone access is unavailable. Allow OpenSkyDiver in System Settings, then return to the top bar and try again."
        model.showError(message)
        #expect(model.pill == .stopped(message))
        model.advance(pointer: .zero, now: BuddyModel.now + 5.1)
        #expect(model.pill == .idle)
    }

    @Test func roomNoiseIsSilence() {
        model.micOn = true
        model.setMicLevel(0.1)
        #expect(model.levels == [0])
        model.setMicLevel(1)
        #expect(model.levels.last == 1)
        (0..<99).forEach { _ in model.setMicLevel(0.5) }
        #expect(model.levels.count == 24)
    }

    // MARK: Words

    @Test func aConfirmationAsksWithTheRealVerb() {
        func check(_ summary: String, _ question: String, _ verb: String, destructive: Bool = false) {
            let p = ConfirmPrompt(summary: summary)
            #expect(p.question == question && p.verb == verb && p.destructive == destructive, "\(summary) -> \(p)")
        }
        check("click 40 80 [Send to Priya]", "Send to Priya?", "Send")
        check("click 40 80 [Delete]", "Delete?", "Delete", destructive: true)
        check("click 40 80 [Archive]", "Archive?", "Archive")
        check("click 40 80 [Blue row]", "Click Blue row?", "Click")
        check("click 40 80", "Click at this point?", "Click")
        check("type \"rm [x]\" [Terminal]", "Type “rm [x]” in Terminal?", "Type")
        check("press cmd+shift+t", "Press ⇧⌘T?", "Press ⇧⌘T")
        check("click 40 80 [Send] (held: shift)", "Send? While holding ⇧.", "Send")
        check("Press Search", "Press Search?", "Press")
        check("", "Allow this action?", "Allow")
    }

    @Test func refusalsAreRecognizedApprovalsAreNot() {
        for text in ["Cancel.", "No", "no, cancel", "Don’t!", "never mind"] { #expect(ConfirmPrompt.isRefusal(text)) }
        for text in ["yes", "send it", "cancel my 3 pm meeting", "no, open Safari", ""] { #expect(!ConfirmPrompt.isRefusal(text)) }
    }

    // MARK: Placement

    @Test func thePillSitsSixPointsUnderTheMenuBarAndGrowsFromItsCenter() {
        let visible = CGRect(x: 0, y: 37, width: 1512, height: 900)
        let p = PillPlacement.standard(topInset: visible.minY)
        let small = p.frame(CGSize(width: 72, height: 32), width: 1512, visible: visible)
        #expect(small.midX == 756 && small.minY == 43)
        #expect(p.frame(CGSize(width: 360, height: 64), width: 1512, visible: visible).midX == small.midX)
        // Dropped in a corner, it grows inward.
        let corner = PillPlacement(droppedAt: CGRect(x: 1440, y: 905, width: 72, height: 32), width: 1512)
        #expect(visible.contains(corner.frame(CGSize(width: 360, height: 64), width: 1512, visible: visible)))
        // The same place on a smaller display is still on it.
        let laptop = CGRect(x: 0, y: 25, width: 1280, height: 700)
        #expect(laptop.contains(corner.frame(CGSize(width: 72, height: 32), width: 1280, visible: laptop)))
    }

    private func scratch(_ body: (UserDefaults) -> Void) {
        let name = "pill-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        body(defaults)
        defaults.removePersistentDomain(forName: name)
    }

    @Test func eachDisplayRemembersItsOwnPlace() {
        scratch { defaults in
            let store = PillPlacementStore(defaults: defaults)
            #expect(store.display == nil && store.placement(on: "A") == nil)
            let a = PillPlacement(center: 0.2, top: 50), b = PillPlacement(center: 0.8, top: 400)
            store.save(a, on: "A")
            store.save(b, on: "B")
            #expect(store.placement(on: "A") == a && store.placement(on: "B") == b && store.display == "B")
        }
    }

    // MARK: Clicks

    private final class Log { var events: [String] = [] }

    private func panel(_ log: Log, zone: PillPanel.Zone = .surface) -> (PillPanel, (CGPoint) -> Void) {
        let p = PillPanel(owner: "pill-test", level: .statusBar)
        var at = CGPoint.zero
        p.pointer = { at }
        p.zone = { _ in zone }
        p.onClick = { log.events.append("click") }
        p.onStop = { log.events.append("stop") }
        p.onMoved = { log.events.append("move \(Int($0.dx)),\(Int($0.dy))") }
        p.onDropped = { log.events.append("drop") }
        p.onMenu = { _ in log.events.append("menu") }
        return (p, { at = $0 })
    }

    private func send(_ type: NSEvent.EventType, to p: PillPanel, flags: NSEvent.ModifierFlags = []) {
        p.sendEvent(NSEvent.mouseEvent(with: type, location: CGPoint(x: 5, y: 5), modifierFlags: flags, timestamp: 0, windowNumber: p.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
    }

    @Test func aClickTogglesAndADragMoves() {
        let log = Log()
        let (p, point) = panel(log)
        send(.leftMouseDown, to: p)
        point(CGPoint(x: 3, y: 2))  // a shaky hand, under 4 pt
        send(.leftMouseDragged, to: p)
        send(.leftMouseUp, to: p)
        #expect(log.events == ["click"])
        log.events = []
        point(.zero)
        send(.leftMouseDown, to: p)
        point(CGPoint(x: 10, y: -5))
        send(.leftMouseDragged, to: p)
        point(CGPoint(x: 12, y: -5))
        send(.leftMouseDragged, to: p)
        send(.leftMouseUp, to: p)
        #expect(log.events == ["move 10,-5", "move 2,0", "drop"])
    }

    @Test func stopActsOnThePressAndQuestionsNeverToggle() {
        let log = Log()
        let (stop, _) = panel(log, zone: .stop)
        send(.leftMouseDown, to: stop)
        #expect(log.events == ["stop"])
        send(.leftMouseUp, to: stop)
        let (buttons, _) = panel(log, zone: .buttons)
        send(.leftMouseDown, to: buttons)
        send(.leftMouseUp, to: buttons)
        #expect(log.events == ["stop"])
    }

    @Test func rightAndControlClicksOpenTheMenu() {
        let log = Log()
        let (p, _) = panel(log)
        send(.rightMouseDown, to: p)
        send(.leftMouseDown, to: p, flags: .control)
        send(.leftMouseUp, to: p)
        #expect(log.events == ["menu", "menu"])
    }

    @Test func ourPanelsNeverTakeFocusAndShowUpInScreenshots() {
        let overlay = OverlayController()
        let pill = overlay.pill.panel
        #expect(!pill.canBecomeKey && !pill.canBecomeMain && pill.level == .statusBar && pill.sharingType != .none)
        #expect(pill.styleMask.contains(.nonactivatingPanel) && pill.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary]))
        if let screen = NSScreen.screens.first {
            let o = OverlayPanel(screen: screen)
            #expect(!o.canBecomeKey && o.ignoresMouseEvents && o.sharingType != .none && o.styleMask.contains(.nonactivatingPanel))
        }
    }
}
