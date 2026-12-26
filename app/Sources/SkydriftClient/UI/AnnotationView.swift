import SwiftUI
import WebKit

/// Hosts a local JSON Render catalog inside the existing click-through panel.
struct AnnotationView: NSViewRepresentable {
    struct Reply: Equatable {
        let text: String
        let frame: CGRect
        let below: Bool
    }

    struct SpecKey: Equatable {
        let strokes: [BuddyModel.Ink]
        let labels: [CalloutsView.PlacedCaption]
        let reply: Reply?
        let origin: CGPoint
        let color: OverlayColor

        func buildSpec() -> [String: Any] {
            var elements: [String: [String: Any]] = [:]
            elements.reserveCapacity(strokes.count + labels.count + (reply == nil ? 1 : 2))
            var children: [String] = []
            children.reserveCapacity(strokes.count + labels.count + (reply == nil ? 0 : 1))
            func append(_ type: String, key: String, props: [String: Any]) {
                children.append(key)
                elements[key] = ["type": type, "props": props, "children": [] as [String]]
            }
            let tint = String(format: "#%06X", color.hex)
            for item in strokes {
                let rect = item.rect
                let seed = UInt32(item.id.uuidString.prefix(8), radix: 16) ?? 0
                let variation = Double(seed) / Double(UInt32.max)
                if let end = item.strokeEnd {
                    append("Connector", key: item.id.uuidString, props: [
                        "fromX": rect.minX - origin.x, "fromY": rect.minY - origin.y,
                        "targetX": end.x - origin.x, "targetY": end.y - origin.y,
                        "arrow": item.shape == "arrow", "color": tint, "stroke": color.stroke, "variation": variation,
                    ])
                    continue
                }
                guard !rect.isEmpty, !rect.isInfinite else { continue }
                let props: [String: Any] = [
                    "x": rect.minX - origin.x, "y": rect.minY - origin.y,
                    "width": rect.width, "height": rect.height,
                    "color": tint, "stroke": color.stroke, "variation": variation,
                ]
                append("Circle", key: item.id.uuidString, props: props)
            }
            for item in labels {
                let ink = item.ink
                let place = item.place
                append("Label", key: ink.id.uuidString, props: [
                    "text": ink.text ?? "", "x": place.frame.minX, "y": place.frame.minY,
                    "width": place.frame.width, "fromX": place.start.x, "fromY": place.start.y,
                    "targetX": place.target.x, "targetY": place.target.y, "color": tint,
                ])
            }
            if let reply {
                append("Reply", key: "reply", props: [
                    "text": reply.text, "x": reply.frame.minX, "y": reply.frame.minY,
                    "width": reply.frame.width, "height": reply.frame.height, "below": reply.below,
                ])
            }
            elements["overlay"] = ["type": "Overlay", "props": [:] as [String: Any], "children": children]
            return ["root": "overlay", "elements": elements]
        }
    }

    let strokes: [BuddyModel.Ink]
    let labels: [CalloutsView.PlacedCaption]
    let reply: Reply?
    let origin: CGPoint
    let color: OverlayColor

    static var page: URL? {
        let packaged = Bundle.main.url(forResource: "Skydrift_SkydriftClient", withExtension: "bundle")
            .flatMap { Bundle(url: $0) }
        return (packaged ?? Bundle.module).url(forResource: "index", withExtension: "html", subdirectory: "Annotations")
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.setValue(false, forKey: "drawsBackground")
        view.underPageBackgroundColor = .clear
        view.navigationDelegate = context.coordinator
        context.coordinator.load(view)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        let key = SpecKey(strokes: strokes, labels: labels, reply: reply, origin: origin, color: color)
        context.coordinator.update(key, in: view)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private var ready = false
        private var lastKey: SpecKey?
        private var spec = NSDictionary()
        private(set) var specBuildCount = 0

        func load(_ view: WKWebView) {
            ready = false
            guard let page = AnnotationView.page else { return }
            view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        }

        @discardableResult
        func update(_ next: SpecKey, in view: WKWebView) -> Bool {
            guard lastKey != next else { return false }
            lastKey = next
            specBuildCount += 1
            spec = next.buildSpec() as NSDictionary
            if ready { render(in: view) }
            return true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            render(in: webView)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            load(webView)
        }

        private func render(in view: WKWebView) {
            Task { @MainActor [weak self, weak view] in
                guard let self, self.ready, let view else { return }
                do {
                    _ = try await view.callAsyncJavaScript("window.renderAnnotations(spec); return true;",
                                                           arguments: ["spec": self.spec], contentWorld: .page)
                } catch {
                    AppLog.shared.write("Could not render screen annotations: \(error.localizedDescription)")
                }
            }
        }
    }
}
