import AppKit
import SkydriftClient
import SkydriftCore
import SwiftUI

/// `SkydriftApp --shot NAME`: render one surface with sample data, so the
/// design can be checked. No brain, no microphone, no prompts, and nothing is
/// saved: the settings live in a throwaway domain and history in memory.
///
/// NAME: popover, popover-idle, popover-typing, popover-notice, onboarding,
/// onboarding-chatgpt, onboarding-claude, settings,
/// settings-voice, settings-models, settings-keys, settings-overlay,
/// settings-server, settings-system, settings-logs, history, pill, callouts.
///
/// `SkydriftApp --shots [DIR]` renders all of them in both appearances.
@MainActor
enum Shots {
    private static var keep: [AnyObject] = []
    private static let names = ["popover", "popover-idle", "popover-typing", "popover-notice", "pill", "callouts",
                                "settings", "settings-voice", "settings-models", "settings-keys", "settings-overlay", "settings-server", "settings-system", "settings-logs",
                                "onboarding", "onboarding-chatgpt", "onboarding-claude", "history"]
    private static let domain = "dev.skydrift.shots"

    static func run(name: String, argv: [String]) {
        func option(_ flag: String) -> String? { argv.firstIndex(of: flag).flatMap { $0 + 1 < argv.count ? argv[$0 + 1] : nil } }
        let app = NSApplication.shared
        if let theme = option("--theme") { app.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua) }
        let w = open(name)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            // Window id for `screencapture -l` (captures only this window).
            if let path = option("--frame-file") { try? String(w.windowNumber).write(toFile: path, atomically: true, encoding: .utf8) }
            print("window \(w.windowNumber)")
            if let path = option("--png") {
                png(w, to: path)
                exit(0)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { exit(0) }
        app.run()
    }

    /// Every surface in both appearances, one PNG each.
    static func runAll(into folder: String) {
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        Task {
            for theme in ["light", "dark"] {
                NSApp.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
                for name in names {
                    let w = open(name)
                    try? await Task.sleep(for: .seconds(0.7))
                    let path = "\(folder)/\(name)-\(theme).png"
                    png(w, to: path)
                    print(path)
                    w.orderOut(nil)
                }
            }
            exit(0)
        }
        NSApp.run()
    }

    private static func open(_ name: String) -> NSWindow {
        let defaults = UserDefaults(suiteName: domain)!
        defaults.removePersistentDomain(forName: domain)
        let state = AppState(defaults: defaults, history: nil)
        fill(state)
        let w = window(name, state)
        w.level = .floating
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.center()
        // On the sharpest display: some views draw at the resolution of the one they are on.
        if let area = NSScreen.screens.max(by: { $0.backingScaleFactor < $1.backingScaleFactor })?.visibleFrame {
            w.setFrameOrigin(NSPoint(x: area.midX - w.frame.width / 2, y: area.midY - w.frame.height / 2))
        }
        w.orderFrontRegardless()
        keep = [w, state]
        return w
    }

    /// Draws the window without screen capture, so no permission is needed.
    private static func png(_ w: NSWindow, to path: String) {
        guard let view = w.contentView?.superview ?? w.contentView, let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0) else { return }
        bitmap.size = view.bounds.size  // two pixels per point on any display
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    private static func window(_ name: String, _ state: AppState) -> NSWindow {
        switch name {
        case "popover", "popover-idle", "popover-typing", "popover-notice":
            if name != "popover" { rest(state) }
            if name == "popover-typing" { state.draft = "Reply to Priya that Thursday works,\nthen move the meeting to 3 pm" }
            if name == "popover-notice" { state.status = .unreachable("The brain did not start.") }
            return bare(PopoverView(state: state, buddy: state.overlay.model, field: RequestFieldFocus()))
        case "pill": return bare(BuddySheetView())
        case "callouts":
            return bare(VStack(spacing: Sky.Space.l) { ForEach(OverlayColor.allCases) { CalloutSample(color: $0) } }
                .padding(Sky.Space.xl).background(Sky.panel))
        case "settings-voice": state.settingsPane = .voice
        case "settings-models":
            state.settingsPane = .models
            state.select(brain: BrainCatalog.chatGPT)
            state.setPlannerConsent(true)
            state.status = .connected
            state.plannerStatus = "ready"
        case "settings-keys":
            (state.settingsPane, state.brainID, state.savedKeys) = (.models, "deepseek", [])
        case "settings-overlay": state.settingsPane = .overlay
        case "settings-server": (state.settingsPane, state.decider, state.deciderHealth) = (.overlay, .server, .notRunning)
        case "settings-system": state.settingsPane = .system
        case "settings-logs": state.settingsPane = .logs
        case "onboarding-chatgpt": (state.brainID, state.onboardingStep) = (BrainCatalog.chatGPT.id, 1)
        case "onboarding-claude": (state.brainID, state.onboardingStep) = ("anthropic", 1)
        default: break
        }
        let kind = AppWindow(rawValue: name.split(separator: "-").first.map(String.init) ?? "") ?? .settings
        return kind.make(state: state, open: { _ in }, close: {})
    }

    private static func bare(_ view: some View) -> NSWindow {
        let host = NSHostingView(rootView: view)
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.contentView = host
        return w
    }

    /// Off, with nothing asked yet.
    private static func rest(_ s: AppState) {
        (s.live, s.liveVideo, s.liveStatus, s.request) = (false, false, nil, nil)
        s.overlay.model.micOn = false
    }

    private static func fill(_ s: AppState) {
        s.status = .connected
        s.account = ChatGPTAccount(installed: true, signedIn: true, plan: "plus", models: ["gpt-6.1-terra"],
                                   quota: .init(left: 0.64, resets: Date().addingTimeInterval(5400)))
        s.request = .init(text: "open the second result", spoken: true, start: 0, milliseconds: 212)
        s.savedKeys = [AppState.liveKey]
        (s.live, s.liveVideo, s.liveStatus) = (true, true, "1 frame/s to Gemini")
        s.overlay.model.micOn = true
        for i in 0..<24 { s.overlay.model.setMicLevel(0.6 + 0.3 * sin(Double(i) * 0.9)) }
        let now = Date()
        func step(_ id: String, _ line: String, _ text: String, _ c: [Double], ok: Bool = true) -> Step {
            Step(id: id, line: line, text: text, status: ok ? .done : .failed, ok: ok, see: c[0], send: c[1], think: c[2], act: c[3], app: c[4], check: c[5])
        }
        s.tasks = [
            TaskRecord(id: "2", title: "Search for Morgan", state: "done", started: now.addingTimeInterval(-600), ended: now.addingTimeInterval(-597), mode: "drive",
                       notes: ["Typed Morgan in Directory and pressed Search. One result."],
                       steps: [step("a1", "click 712 116", "Clicked", [90, 40, 610, 12, 180, 100]),
                               step("a2", "type \"Morgan\"", "Typed \"Morgan\"", [80, 40, 430, 9, 120, 80]),
                               step("a3", "click 852 116", "Clicked", [90, 40, 410, 11, 120, 100], ok: false)]),
            TaskRecord(id: "1", title: "Rename the Q4 deck in Finder", state: "stopped", started: now.addingTimeInterval(-90_000),
                       ended: now.addingTimeInterval(-89_986), mode: "background"),
        ]
    }
}
