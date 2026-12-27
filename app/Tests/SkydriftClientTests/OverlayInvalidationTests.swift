import AppKit
import Combine
import SwiftUI
import Testing
import WebKit
@testable import SkydriftClient
@testable import SkydriftCore

@Suite struct OverlayInvalidationTests {
    private func makeInk(count: Int, origin: CGPoint = .zero, until: Double = BuddyModel.now + 600) -> [BuddyModel.Ink] {
        (0..<count).map { i in
            let x = origin.x + CGFloat((i % 10) * 125 + 20)
            let y = origin.y + CGFloat((i / 10) * 80 + 60)
            let shape = i % 3 == 0 ? "circleAnnotation" : (i % 3 == 1 ? "label" : "box")
            return BuddyModel.Ink(
                shape: shape,
                rect: CGRect(x: x, y: y, width: 100, height: 30),
                until: until,
                text: "Callout item \(i) description"
            )
        }
    }

    private func makeMark(at origin: CGPoint, index: Int, until: Double) -> BuddyModel.Mark {
        let rect = CGRect(x: origin.x + CGFloat((index % 10) * 140 + 20),
                          y: origin.y + CGFloat((index / 10) * 40 + 80),
                          width: 100, height: 18)
        let page = CGRect(x: origin.x, y: origin.y + 25, width: 1200, height: 800)
        let column = CGRect(x: origin.x + 20, y: origin.y + 25, width: 900, height: 800)
        return BuddyModel.Mark(
            id: UUID(),
            note: "Mark \(index)",
            shape: TextMark.Shape(all: [rect], column: column, page: page),
            until: until
        )
    }

    @Test func removeInkNoOpNeverInvalidatesBuddyModel() {
        let model = BuddyModel()
        for item in makeInk(count: 100) { model.draw(item) }

        var emissions = 0
        let sub = model.objectWillChange.sink { _ in emissions += 1 }
        _ = sub

        // 600 ticks of empty removals and stale UUID removals must emit zero changes.
        let staleID = UUID()
        for _ in 0..<600 {
            model.removeInk([])
            model.removeInk([staleID])
        }
        #expect(emissions == 0)
        #expect(model.ink.count == 100)

        // Removing an actual ID emits once and removes only that item.
        let targetID = model.ink[0].id
        model.removeInk([targetID, staleID])
        #expect(emissions == 1)
        #expect(model.ink.count == 99)
    }

    @Test func sixtyHzCursorFlightNeverInvalidatesBuddyModelWithHeavyOverlays() {
        for n in [50, 100] {
            let model = BuddyModel()
            model.followPointer = false
            model.set(state: .working, text: "Working")
            let until = BuddyModel.now + 600
            for item in makeInk(count: n, until: until) { model.draw(item) }
            for i in 0..<n { model.mark(makeMark(at: .zero, index: i, until: until)) }

            var buddyEmissions = 0
            var cursorEmissions = 0
            let buddySub = model.objectWillChange.sink { _ in buddyEmissions += 1 }
            let cursorSub = model.cursor.objectWillChange.sink { _ in cursorEmissions += 1 }
            _ = (buddySub, cursorSub)

            let t0 = BuddyModel.now
            model.fly(to: CGPoint(x: 1400, y: 750))
            for tick in 1...600 {
                let t = t0 + Double(tick) / 60.0
                if model.flight == nil {
                    model.fly(to: CGPoint(x: CGFloat((tick * 37) % 1800), y: CGFloat((tick * 23) % 900)))
                }
                model.advance(pointer: .zero, now: t)
                model.removeInk([])
            }

            #expect(buddyEmissions == 0)
            #expect(cursorEmissions > 0)
            #expect(model.showsCursor == true)
            #expect(model.pose == model.cursor.pose)
            #expect(model.ink.count == n)
            #expect(model.marks.count == n)
        }
    }

    @Test func noOpBuddyModelSettersDoNotEmitObjectWillChange() {
        let model = BuddyModel()
        model.set(state: .working, text: "Clicking Save")
        model.partialTranscript("open safari")
        model.partialTranscript("open safari")  // The second matching reading stabilizes the words.
        model.requestConfirm(id: "c1", summary: "click 10 20 [Delete]", countdown: 10)
        model.hoverConfirm(true)

        var emissions = 0
        let sub = model.objectWillChange.sink { _ in emissions += 1 }
        _ = sub

        // Repeating identical state/values should not emit.
        model.set(state: .waiting)
        model.partialTranscript("open safari")
        model.hoverConfirm(true)
        model.clearCallouts()
        model.dropMarks()
        model.appActivated(999, own: 1)
        model.setMicLevel(0.05)
        model.setMicLevel(0.08)

        #expect(emissions == 0)

        // Ending hover emits once; repeating false does not.
        model.hoverConfirm(false)
        #expect(emissions == 1)
        model.hoverConfirm(false)
        #expect(emissions == 1)

        // Moving a mark to its identical shape does not emit.
        let m = makeMark(at: .zero, index: 0, until: BuddyModel.now + 60)
        model.mark(m)
        emissions = 0
        model.moveMark(m.id, to: m.shape)
        #expect(emissions == 0)
    }

    @Test func rapidAddRemoveInkBurstAndExpiryStayConsistent() {
        let model = BuddyModel()
        var emissions = 0
        let sub = model.objectWillChange.sink { _ in emissions += 1 }
        _ = sub

        let t0 = BuddyModel.now
        var addedIDs: [UUID] = []
        for i in 0..<100 {
            let item = BuddyModel.Ink(
                shape: i % 2 == 0 ? "box" : "label",
                rect: CGRect(x: CGFloat(i * 10), y: 100, width: 60, height: 24),
                until: t0 + (i < 50 ? 1.0 : 10.0),
                text: "Burst \(i)"
            )
            addedIDs.append(item.id)
            model.draw(item)
        }
        #expect(model.ink.count == 100)
        #expect(emissions == 100)

        // Remove 25 items in one batch, then repeat the same batch (no-op).
        let batch = Set(addedIDs.prefix(25))
        emissions = 0
        model.removeInk(batch)
        #expect(model.ink.count == 75)
        #expect(emissions == 1)

        model.removeInk(batch)
        #expect(emissions == 1)

        // Advance past t0 + 1.5s: remaining 25 short-lived items expire in one removal.
        model.advance(pointer: .zero, now: t0 + 1.5)
        #expect(model.ink.count == 50)

        // Further ticks before t0 + 10s with no-op removeInk emit nothing.
        emissions = 0
        for tick in 1...60 {
            model.advance(pointer: .zero, now: t0 + 1.5 + Double(tick) / 60.0)
            model.removeInk([])
        }
        #expect(emissions == 0)
        #expect(model.ink.count == 50)
    }

    @Test func multiDisplayOverlaysKeepCursorIsolatedAndPlaceCaptionsPerScreen() {
        let primary = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let primaryVisible = CGRect(x: 0, y: 25, width: 1920, height: 1055)
        let secondary = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        let secondaryVisible = CGRect(x: -1440, y: 25, width: 1440, height: 875)

        let model = BuddyModel()
        model.followPointer = false
        model.set(state: .working, text: "Multi-display")
        let until = BuddyModel.now + 600
        for item in makeInk(count: 50, origin: primary.origin, until: until) { model.draw(item) }
        for item in makeInk(count: 50, origin: secondary.origin, until: until) { model.draw(item) }

        let primaryInk = model.ink.filter { primary.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }
        let secondaryInk = model.ink.filter { secondary.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }
        #expect(primaryInk.count == 50)
        #expect(secondaryInk.count == 50)

        let primaryCallouts = CalloutsView(ink: primaryInk, origin: primary.origin, visible: primaryVisible, color: .cyan)
        let secondaryCallouts = CalloutsView(ink: secondaryInk, origin: secondary.origin, visible: secondaryVisible, color: .cyan)
        #expect(primaryCallouts.captions.count == 50)
        #expect(secondaryCallouts.captions.count == 50)
        // Stored captions are identical on repeated access (computed once).
        #expect(primaryCallouts.captions == primaryCallouts.captions)

        // Fly cursor across both displays for 600 ticks without invalidating BuddyModel.
        var buddyEmissions = 0
        let sub = model.objectWillChange.sink { _ in buddyEmissions += 1 }
        _ = sub

        let t0 = BuddyModel.now
        model.fly(to: CGPoint(x: -700, y: 400))
        for tick in 1...600 {
            let t = t0 + Double(tick) / 60.0
            if model.flight == nil {
                let targetX: CGFloat = tick % 2 == 0 ? 900 : -700
                model.fly(to: CGPoint(x: targetX, y: 400))
            }
            model.advance(pointer: .zero, now: t)
            model.removeInk([])
        }
        #expect(buddyEmissions == 0)
    }

    @MainActor @Test func annotationViewEquatableDiffSkipsUnchangedSpecBuilds() {
        let visible = CGRect(x: 0, y: 25, width: 1920, height: 1055)
        let ink = makeInk(count: 100)
        let cv = CalloutsView(ink: ink, origin: .zero, visible: visible, color: .cyan)
        let circles = ink.filter { $0.shape == "circleAnnotation" }
        let labels = cv.captions.filter { $0.ink.shape == "label" }
        let reply = AnnotationView.Reply(text: "Done.", frame: CGRect(x: 400, y: 70, width: 360, height: 80), below: true)

        let view = WKWebView(frame: .zero)
        let coordinator = AnnotationView.Coordinator()
        let key = AnnotationView.SpecKey(strokes: circles, labels: labels, reply: reply, origin: .zero, color: .cyan)

        // First update builds spec.
        #expect(coordinator.update(key, in: view) == true)
        #expect(coordinator.specBuildCount == 1)

        // 600 unchanged updates skip spec construction completely.
        for _ in 0..<600 {
            #expect(coordinator.update(key, in: view) == false)
        }
        #expect(coordinator.specBuildCount == 1)

        // Changing color, reply, or circles triggers a rebuild.
        let newColorKey = AnnotationView.SpecKey(strokes: circles, labels: labels, reply: reply, origin: .zero, color: .amber)
        #expect(coordinator.update(newColorKey, in: view) == true)
        #expect(coordinator.specBuildCount == 2)

        let noReplyKey = AnnotationView.SpecKey(strokes: circles, labels: labels, reply: nil, origin: .zero, color: .amber)
        #expect(coordinator.update(noReplyKey, in: view) == true)
        #expect(coordinator.specBuildCount == 3)

        // Verify spec payload structure and empty-rect filtering.
        let emptyCircle = BuddyModel.Ink(shape: "circleAnnotation", rect: .zero, until: .infinity)
        let spec = AnnotationView.SpecKey(strokes: [circles[0], emptyCircle], labels: [labels[0]], reply: reply, origin: CGPoint(x: 10, y: 20), color: .cyan).buildSpec()
        #expect(spec["root"] as? String == "overlay")
        let elements = spec["elements"] as? [String: [String: Any]]
        let overlayChildren = elements?["overlay"]?["children"] as? [String]
        #expect(overlayChildren == [circles[0].id.uuidString, labels[0].ink.id.uuidString, "reply"])
        let circleProps = elements?[circles[0].id.uuidString]?["props"] as? [String: Any]
        #expect(circleProps?["x"] as? CGFloat == circles[0].rect.minX - 10)
        #expect(circleProps?["y"] as? CGFloat == circles[0].rect.minY - 20)
    }

    @Test func connectorPreservesDirectionAndUsesScreenLocalCoordinates() {
        var arrow = BuddyModel.Ink(shape: "arrow", rect: CGRect(x: 190, y: 160, width: 0, height: 0), until: .infinity)
        arrow.strokeEnd = CGPoint(x: 130, y: 150)
        let spec = AnnotationView.SpecKey(strokes: [arrow], labels: [], reply: nil,
                                          origin: CGPoint(x: 100, y: 120), color: .cyan).buildSpec()
        let elements = spec["elements"] as? [String: [String: Any]]
        let connector = elements?[arrow.id.uuidString]
        let props = connector?["props"] as? [String: Any]

        #expect(arrow.isCallout)
        #expect(connector?["type"] as? String == "Connector")
        #expect(props?["arrow"] as? Bool == true)
        #expect(props?["fromX"] as? CGFloat == 90)
        #expect(props?["fromY"] as? CGFloat == 40)
        #expect(props?["targetX"] as? CGFloat == 30)
        #expect(props?["targetY"] as? CGFloat == 30)
    }
}
