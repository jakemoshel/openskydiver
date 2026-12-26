import AppKit

// Skydrift: a menu-bar app with a pill under the notch.
//
//   OpenSkyDiver.app                   normal launch
//   SkydriftApp --shot NAME [--theme light|dark] [--frame-file PATH] [--png PATH]
//                                     render one surface with sample data (see Shots.swift)
//   SkydriftApp --shots [DIR]         render every surface in both appearances

let argv = CommandLine.arguments
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.appearance = NSAppearance(named: .aqua)
if let i = argv.firstIndex(of: "--shot"), i + 1 < argv.count {
    MainActor.assumeIsolated { Shots.run(name: argv[i + 1], argv: argv) }
} else if let i = argv.firstIndex(of: "--shots") {
    MainActor.assumeIsolated { Shots.runAll(into: i + 1 < argv.count ? argv[i + 1] : "/tmp/skydrift-ui-shots") }
} else if MainActor.assumeIsolated({ SingleCopy.start() }) {
    let delegate = MainActor.assumeIsolated { AppDelegate() }
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
