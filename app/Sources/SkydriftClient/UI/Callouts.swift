import AppKit
import SkydriftCore
import SwiftUI

/// Where callout captions go. Pure geometry, y grows downward.
enum CalloutLayout {
    static let maxWidth: CGFloat = 260
    static let maxLines = 2
    static let padding = CGSize(width: 10, height: 6)
    /// Keep this far from the edges of the visible screen.
    static let margin: CGFloat = 8
    /// Length of the leader line.
    static let leader: CGFloat = 16
    /// Brackets sit this far outside their target.
    static let outset: CGFloat = 4

    enum Side: CaseIterable { case above, below, right, left }

    struct Caption: Equatable {
        var frame: CGRect
        var side: Side
        /// Ends of the leader line; the dot sits on `target`.
        var start: CGPoint
        var target: CGPoint
    }

    /// The first side, in order, where the caption fits inside `visible` and
    /// touches no caption placed before it. When none fits, the side with the
    /// least overlap, moved inside `visible`: a caption is never dropped.
    static func place(_ size: CGSize, at target: CGRect, visible: CGRect, others: [CGRect]) -> Caption {
        let area = visible.insetBy(dx: margin, dy: margin)
        let options = Side.allCases.map { caption(size, at: target, on: $0) }
        if let free = options.first(where: { c in area.contains(c.frame) && !others.contains { $0.intersects(c.frame) } }) { return free }
        let moved = options.map { c in
            var c = c
            c.frame = inside(area, c.frame)
            c.start = edge(of: c.frame, facing: c.side)
            return c
        }
        func overlap(_ c: Caption) -> CGFloat {
            (others + [target]).map { let r = $0.intersection(c.frame); return r.isNull ? 0 : r.width * r.height }.reduce(0, +)
        }
        return moved.enumerated().min { (overlap($0.element), $0.offset) < (overlap($1.element), $1.offset) }!.element
    }

    /// Captions in drawing order, each avoiding the ones before it and every target.
    static func captions(_ callouts: [(size: CGSize, target: CGRect)], visible: CGRect) -> [Caption] {
        guard !callouts.isEmpty else { return [] }
        var done: [Caption] = []
        done.reserveCapacity(callouts.count)
        var others: [CGRect] = []
        others.reserveCapacity(callouts.count * 2)
        for c in callouts {
            others.removeAll(keepingCapacity: true)
            for placed in done { others.append(placed.frame) }
            for other in callouts where other.target != c.target { others.append(other.target) }
            done.append(place(c.size, at: c.target, visible: visible, others: others))
        }
        return done
    }

    private static func caption(_ size: CGSize, at t: CGRect, on side: Side) -> Caption {
        let target: CGPoint, origin: CGPoint
        switch side {
        case .above:
            target = CGPoint(x: t.midX, y: t.minY)
            origin = CGPoint(x: t.midX - size.width / 2, y: t.minY - leader - size.height)
        case .below:
            target = CGPoint(x: t.midX, y: t.maxY)
            origin = CGPoint(x: t.midX - size.width / 2, y: t.maxY + leader)
        case .right:
            target = CGPoint(x: t.maxX, y: t.midY)
            origin = CGPoint(x: t.maxX + leader, y: t.midY - size.height / 2)
        case .left:
            target = CGPoint(x: t.minX, y: t.midY)
            origin = CGPoint(x: t.minX - leader - size.width, y: t.midY - size.height / 2)
        }
        let frame = CGRect(origin: origin, size: size)
        return Caption(frame: frame, side: side, start: edge(of: frame, facing: side), target: target)
    }

    /// The middle of the caption's edge that faces its target.
    private static func edge(of f: CGRect, facing side: Side) -> CGPoint {
        switch side {
        case .above: return CGPoint(x: f.midX, y: f.maxY)
        case .below: return CGPoint(x: f.midX, y: f.minY)
        case .right: return CGPoint(x: f.minX, y: f.midY)
        case .left: return CGPoint(x: f.maxX, y: f.midY)
        }
    }

    private static func inside(_ area: CGRect, _ r: CGRect) -> CGRect {
        CGRect(x: max(area.minX, min(r.minX, area.maxX - r.width)), y: max(area.minY, min(r.minY, area.maxY - r.height)),
               width: r.width, height: r.height)
    }

    private static let defaultLineHeight: CGFloat = NSLayoutManager().defaultLineHeight(for: Sky.strongMetrics)

    /// The caption's size with its padding: at most `maxWidth` wide and `maxLines` tall.
    static func size(of text: String) -> CGSize {
        let font = Sky.strongMetrics
        let limit = CGSize(width: maxWidth - padding.width * 2, height: .greatestFiniteMagnitude)
        let box = (text as NSString).boundingRect(with: limit, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        let line = defaultLineHeight
        return CGSize(width: min(limit.width, box.width.rounded(.up) + 1) + padding.width * 2,
                      height: min(box.height, line * CGFloat(maxLines)).rounded(.up) + padding.height * 2)
    }
}

/// Four corner brackets around a target. `spread` pushes them outward.
public struct CornerBrackets: Shape {
    static let arm: CGFloat = 12
    var spread: CGFloat
    public init(spread: CGFloat = 0) { self.spread = spread }
    public var animatableData: CGFloat {
        get { spread }
        set { spread = newValue }
    }

    public func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: -spread, dy: -spread)
        // Small targets get shorter arms, so the corners never meet.
        let arm = min(Self.arm, r.width / 3, r.height / 3)
        var p = Path()
        for (x, dx) in [(r.minX, arm), (r.maxX, -arm)] {
            for (y, dy) in [(r.minY, arm), (r.maxY, -arm)] {
                p.move(to: CGPoint(x: x + dx, y: y))
                p.addLine(to: CGPoint(x: x, y: y))
                p.addLine(to: CGPoint(x: x, y: y + dy))
            }
        }
        return p
    }
}

extension View {
    /// `content` stroked in the preset's color with its 1 pt outer edge.
    fileprivate func calloutStroke<S: Shape>(_ shape: S, _ color: OverlayColor, width: CGFloat) -> some View {
        overlay {
            ZStack {
                shape.stroke(color.edge, style: StrokeStyle(lineWidth: width + 2, lineCap: .square))
                shape.stroke(color.color, lineWidth: width)
            }
        }
    }
}

/// An unfilled annotation around a screen-local target.
struct BoxView: View {
    let rect: CGRect  // screen-local, already outset
    let color: OverlayColor
    var preset: OutlinePreset? = nil
    static let radius: CGFloat = 8
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let frame = outlineFrame
        Group {
            if preset == .triangle || preset == .diamond {
                Color.clear.calloutStroke(polygon(in: frame.size), color, width: color.stroke)
            } else {
                let radius = preset == .square ? 0 : min(Self.radius, frame.height / 3)
                let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
                shape.strokeBorder(color.edge, lineWidth: color.stroke + 2)
                    .overlay { shape.inset(by: 1).strokeBorder(color.color, lineWidth: color.stroke) }
            }
        }
        .frame(width: frame.width, height: frame.height)
        .opacity(shown || reduceMotion ? 1 : 0)
        .position(x: frame.midX, y: frame.midY)
        .onAppear { withAnimation(.easeOut(duration: 0.15)) { shown = true } }
    }

    private var outlineFrame: CGRect {
        switch preset {
        case .square:
            let side = max(rect.width, rect.height)
            return CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        case .diamond:
            return rect.insetBy(dx: -rect.width / 2, dy: -rect.height / 2)
        case .triangle:
            return CGRect(x: rect.minX - rect.width / 2, y: rect.minY - rect.height,
                          width: rect.width * 2, height: rect.height * 2)
        case nil:
            return rect
        }
    }

    private func polygon(in size: CGSize) -> Path {
        let width = size.width, height = size.height
        return Path { path in
            path.move(to: CGPoint(x: width / 2, y: 0))
            if preset == .diamond {
                path.addLine(to: CGPoint(x: width, y: height / 2))
                path.addLine(to: CGPoint(x: width / 2, y: height))
                path.addLine(to: CGPoint(x: 0, y: height / 2))
            } else {
                path.addLine(to: CGPoint(x: width, y: height))
                path.addLine(to: CGPoint(x: 0, y: height))
            }
            path.closeSubpath()
        }
    }
}

/// A caption with its leader line and dot.
struct CaptionView: View {
    let text: String
    let place: CalloutLayout.Caption
    let color: OverlayColor
    private static let dot: CGFloat = 5
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var scale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous)
        ZStack(alignment: .topLeading) {
            Color.clear.calloutStroke(leader, color, width: Sky.lineWidth)
            Circle().fill(color.color)
                .background(Circle().inset(by: -1).fill(color.edge))
                .frame(width: Self.dot, height: Self.dot)
                .position(place.target)
            Text(text).font(Sky.strong).foregroundStyle(Sky.captionInk)
                .tracking(-0.1)
                .lineLimit(CalloutLayout.maxLines)
                .padding(.horizontal, CalloutLayout.padding.width)
                .frame(width: place.frame.width, height: place.frame.height, alignment: .leading)
                .background(shape.fill(Sky.captionPanel))
                .overlay { shape.strokeBorder(Sky.captionBorder(increasedContrast: contrast == .increased), lineWidth: 1 / scale) }
                .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
                .position(x: place.frame.midX, y: place.frame.midY)
        }
        .opacity(shown || reduceMotion ? 1 : 0)
        .onAppear { withAnimation(.easeOut(duration: 0.15)) { shown = true } }
    }

    private var leader: Path {
        Path { p in
            p.move(to: place.start)
            p.addLine(to: place.target)
        }
    }
}

/// Every callout on one screen.
struct CalloutsView: View {
    struct PlacedCaption: Equatable {
        let ink: BuddyModel.Ink
        let place: CalloutLayout.Caption
    }

    let ink: [BuddyModel.Ink]
    /// Quartz origin of this screen, and its area free of menu bar and Dock.
    let origin: CGPoint
    let visible: CGRect
    let color: OverlayColor
    let captions: [PlacedCaption]

    init(ink: [BuddyModel.Ink], origin: CGPoint, visible: CGRect, color: OverlayColor) {
        self.ink = ink
        self.origin = origin
        self.visible = visible
        self.color = color
        let captioned = ink.filter { $0.isCallout && !($0.text ?? "").isEmpty }
        if captioned.isEmpty {
            self.captions = []
        } else {
            let localVisible = visible.offsetBy(dx: -origin.x, dy: -origin.y)
            let inputs = captioned.map { item -> (size: CGSize, target: CGRect) in
                let r = item.rect.offsetBy(dx: -origin.x, dy: -origin.y)
                let t = item.shape == "box" ? r.insetBy(dx: -CalloutLayout.outset, dy: -CalloutLayout.outset) : r
                return (CalloutLayout.size(of: item.text ?? ""), t)
            }
            let places = CalloutLayout.captions(inputs, visible: localVisible)
            self.captions = zip(captioned, places).map { PlacedCaption(ink: $0, place: $1) }
        }
    }

    private func local(_ r: CGRect) -> CGRect { r.offsetBy(dx: -origin.x, dy: -origin.y) }

    private func target(_ i: BuddyModel.Ink) -> CGRect {
        i.shape == "box" ? local(i.rect).insetBy(dx: -CalloutLayout.outset, dy: -CalloutLayout.outset) : local(i.rect)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(ink) { i in
                Group {
                    switch i.shape {
                    case "box": BoxView(rect: target(i), color: color)
                    case "label", "circleAnnotation": EmptyView()
                    case "text": Text(i.text ?? "").font(Sky.strong).foregroundStyle(color.color).position(x: local(i.rect).midX, y: local(i.rect).midY)
                    default:
                        if let preset = OutlinePreset(rawValue: i.shape) {
                            BoxView(rect: local(i.rect).insetBy(dx: -CalloutLayout.outset, dy: -CalloutLayout.outset),
                                    color: color, preset: preset)
                        } else {
                            glance(i)
                        }
                    }
                }
                .transition(.opacity)
            }
            ForEach(captions.filter { $0.ink.shape != "label" }, id: \.ink.id) { item in
                CaptionView(text: item.ink.text ?? "", place: item.place, color: color).transition(.opacity)
            }
        }
    }

    /// Where the agent looks (`circle`, `rect` and the like).
    private func glance(_ i: BuddyModel.Ink) -> some View {
        let r = local(i.rect)
        let shape = i.shape == "circle" ? AnyShape(Ellipse()) : AnyShape(RoundedRectangle(cornerRadius: Sky.Radius.control))
        return Color.clear.calloutStroke(shape, color, width: Sky.lineWidth)
            .frame(width: r.width, height: r.height)
            .position(x: r.midX, y: r.midY)
    }
}

/// One box with its caption, for Settings.
public struct CalloutSample: View {
    private static let size = CGSize(width: 400, height: 84)
    let color: OverlayColor
    public init(color: OverlayColor) { self.color = color }

    public var body: some View {
        let area = CGRect(origin: .zero, size: Self.size)
        let ink = BuddyModel.Ink(shape: "box", rect: CGRect(x: 60, y: 30, width: 80, height: 24), until: .infinity, text: "Click Save to keep your changes")
        CalloutsView(ink: [ink], origin: .zero, visible: area, color: color)
            .frame(width: Self.size.width, height: Self.size.height)
            .accessibilityHidden(true)
    }
}

/// Placement of the written reply beside the pill.
enum AnswerCard {
    static let width: CGFloat = 360

    /// Where the card hangs: under the pill, or over it in the lower half of
    /// the screen. Returns the space it may fill, in the coordinates of `visible`.
    static func area(pill: CGRect, visible: CGRect) -> (rect: CGRect, below: Bool) {
        let space = visible.insetBy(dx: CalloutLayout.margin, dy: CalloutLayout.margin)
        let x = max(space.minX, min(pill.midX - width / 2, space.maxX - width))
        let below = pill.midY < visible.midY
        let y = below ? pill.maxY + Sky.Space.s : space.minY
        let end = below ? space.maxY : pill.minY - Sky.Space.s
        return (CGRect(x: x, y: y, width: width, height: max(0, end - y)), below)
    }
}
