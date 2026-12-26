import AppKit
import Combine
import SkydriftClient
import SkydriftCore
import SwiftUI

/// The shell: menu-bar icon, menus, the shortcut and the windows.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    let state = AppState()
    private lazy var popover = PopoverController(state: state, open: { [weak self] in self?.show($0) })
    private var statusItem: NSStatusItem?
    private var windows: [AppWindow: NSWindow] = [:]
    private var hotkey: Hotkey?
    private var commandMonitors: [Any] = []
    private var commandDown: TimeInterval?
    private var checkingForUpdates = false
    private var installingUpdate = false
    private var update: UpdateCheck.Release?
    private var updateTimer: Timer?
    private let canSelfUpdate = Updater.canReplace(Bundle.main.bundleURL)
    private var installedVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

    private func watchStopGesture() {
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let handle: (NSEvent) -> Void = { [weak self] event in
            guard let self else { return }
            guard event.type == .flagsChanged, [54, 55].contains(event.keyCode) else {
                commandDown = nil
                return
            }
            let flags = event.modifierFlags.intersection(Shortcut.shortcutFlags)
            if flags == .command {
                commandDown = state.canStop || popover.panel.isVisible ? event.timestamp : nil
                return
            }
            defer { commandDown = nil }
            guard flags.isEmpty, let down = commandDown, event.timestamp - down < 0.45 else { return }
            if state.canStop { state.turnOff() }
            if popover.panel.isVisible { popover.close() }
        }
        commandMonitors = [
            NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handle),
            NSEvent.addLocalMonitorForEvents(matching: mask) { event in
                handle(event)
                return event
            }
        ].compactMap { $0 }
    }
    private var changes: Set<AnyCancellable> = []
    private var icon: PillState.Icon?

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.mainMenu = mainMenu()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item

        let overlay = state.overlay
        overlay.pill.onToggle = { [weak self] in self?.state.toggle() }
        overlay.pill.menu = { [weak self] in self?.contextMenu() }
        overlay.show(hidesPillWhenIdle: true)
        overlay.add(popover.panel)
        overlay.model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.updateIcon() }.store(in: &changes)
        state.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.state.syncPill() }.store(in: &changes)
        state.changeShortcut = { [weak self] in self?.register($0) }
        register(state.shortcut)
        watchStopGesture()
        if state.voiceOnDisk { state.prepareVoice() }
        updateIcon()
        if canSelfUpdate { watchForUpdates() }

        if state.onboarded {
            state.connect()
            if !state.hasPlannerConsent {
                state.onboardingStep = 1
                show(.onboarding)
            }
        } else {
            show(.onboarding)
        }
    }

    /// Opened again from Finder or the Dock: a hidden menu-bar icon must not lock the user out.
    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { show(state.onboarded ? .settings : .onboarding) }
        return true
    }

    /// Runs for every way to quit, at once, whatever the brain is doing.
    func applicationWillTerminate(_ n: Notification) { state.shutDown() }

    // MARK: - Icon and shortcut

    private func updateIcon() {
        let pill = state.overlay.model.pill
        guard pill.icon != icon else { return }
        icon = pill.icon
        statusItem?.button?.image = StatusIcon.image(pill.icon)
        let words: [PillState.Icon: String] = [.off: "off", .on: "on", .confirming: "waiting for your answer", .stopped: "stopped"]
        statusItem?.button?.setAccessibilityLabel("OpenSkyDiver, \(words[pill.icon] ?? "")")
    }

    private func register(_ shortcut: Shortcut) {
        if hotkey != nil, shortcut.keyCode == state.shortcut.keyCode, shortcut.modifiers == state.shortcut.modifiers {
            state.shortcutTaken = false
            return
        }
        guard let replacement = Hotkey(shortcut, down: { [weak self] in self?.state.shortcutDown() },
                                       up: { [weak self] in self?.state.shortcutUp() }) else {
            state.shortcutTaken = true
            return
        }
        hotkey = replacement
        if shortcut != state.shortcut { state.shortcut = shortcut }
        state.shortcutTaken = false
        state.overlay.pill.hint = "Turn on, \(shortcut.text)"
    }

    @objc private func statusItemClicked() {
        guard let item = statusItem, let button = item.button else { return }
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true {
            popover.close()
            item.menu = contextMenu()
            button.performClick(nil)  // returns when the menu closes
            item.menu = nil
        } else {
            popover.toggle(below: button)
        }
    }

    // MARK: - Menus

    /// The same items in every state; also on a right click on the pill.
    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let toggle = menu.addItem(withTitle: state.canStop ? "Stop" : "Start listening", action: #selector(toggleOn), keyEquivalent: state.shortcut.menuKey)
        toggle.keyEquivalentModifierMask = state.shortcut.flags
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        menu.addItem(withTitle: "Model Logs…", action: #selector(openModelLogs), keyEquivalent: "")
        let permissions = menu.addItem(withTitle: "Permissions…", action: #selector(openPermissions), keyEquivalent: "")
        state.permissions.refresh()
        if state.permissions.missing { permissions.badge = NSMenuItemBadge(string: "!") }
        menu.addItem(.separator())
        if canSelfUpdate, let update {
            menu.addItem(withTitle: "Install OpenSkyDiver \(update.version) and Relaunch", action: #selector(installUpdate), keyEquivalent: "")
        } else {
            menu.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        }
        menu.addItem(withTitle: "Quit OpenSkyDiver", action: #selector(quit), keyEquivalent: "q")
        menu.items.forEach { $0.target = self }
        return menu
    }

    private func mainMenu() -> NSMenu {
        let bar = NSMenu()
        func add(_ title: String, _ build: (NSMenu) -> Void) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            build(menu)
            item.submenu = menu
            bar.addItem(item)
        }
        add("OpenSkyDiver") { m in
            m.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
            m.addItem(withTitle: "Model Logs…", action: #selector(openModelLogs), keyEquivalent: "").target = self
            m.addItem(.separator())
            m.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "").target = self
            m.addItem(withTitle: "Quit OpenSkyDiver", action: #selector(quit), keyEquivalent: "q").target = self
        }
        add("Edit") { m in
            m.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
            m.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
            m.addItem(.separator())
            m.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
            m.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
            m.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
            m.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        }
        add("Window") { m in
            m.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        }
        return bar
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(installUpdate) {
            if installingUpdate { item.title = "Installing Update…" }
            return !installingUpdate
        }
        guard item.action == #selector(checkForUpdates) else { return true }
        item.title = checkingForUpdates ? "Checking for Updates…" : "Check for Updates…"
        return !checkingForUpdates && !installingUpdate
    }

    /// Quietly, so the menu can offer a new release before anyone asks.
    private func watchForUpdates() {
        lookForUpdate()
        updateTimer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.lookForUpdate() }
        }
    }

    private func lookForUpdate() {
        Task {
            // A failed check keeps the last answer; nil means there is nothing newer.
            do { update = try await UpdateCheck.available(for: installedVersion) } catch {}
        }
    }

    @objc private func checkForUpdates() {
        guard !checkingForUpdates, !installingUpdate else { return }
        checkingForUpdates = true
        let installed = installedVersion
        Task {
            defer { checkingForUpdates = false }
            let alert = NSAlert()
            let page: URL
            var offersInstall = false
            do {
                if let release = try await UpdateCheck.available(for: installed) {
                    update = release
                    offersInstall = canSelfUpdate
                    alert.messageText = "OpenSkyDiver \(release.tag_name) is available"
                    alert.informativeText = canSelfUpdate
                        ? "You’re running \(installed). Installing replaces this app and reopens it. macOS may ask you to grant permissions again."
                        : "You’re running \(installed), built from source. Update it from its folder: switch to the new tag and run make app."
                    page = release.page
                } else {
                    update = nil
                    alert.messageText = "You’re up to date"
                    alert.informativeText = "OpenSkyDiver \(installed) is the newest version available to you."
                    page = UpdateCheck.releasesPage
                }
            } catch {
                alert.messageText = "Couldn’t check for updates"
                alert.informativeText = "Try again later or check the public release list on GitHub."
                page = UpdateCheck.releasesPage
            }
            if offersInstall { alert.addButton(withTitle: "Install and Relaunch") }
            alert.addButton(withTitle: offersInstall ? "Later" : "OK")
            alert.addButton(withTitle: "View Releases")
            NSApp.activate(ignoringOtherApps: true)
            let answer = alert.runModal()
            if offersInstall, answer == .alertFirstButtonReturn {
                installUpdate()
            } else if answer == (offersInstall ? .alertThirdButtonReturn : .alertSecondButtonReturn) {
                NSWorkspace.shared.open(page)
            }
        }
    }

    @objc private func installUpdate() {
        guard !installingUpdate, let release = update else { return }
        installingUpdate = true
        let app = Bundle.main.bundleURL
        Task {
            defer { installingUpdate = false }
            do {
                let staged = try await Updater.prepare(release, replacing: app, identifier: Bundle.main.bundleIdentifier ?? "")
                if state.canStop {
                    let alert = NSAlert()
                    alert.messageText = "Install the update now?"
                    alert.informativeText = "OpenSkyDiver is busy. Installing stops what it’s doing and relaunches."
                    alert.addButton(withTitle: "Install and Relaunch")
                    alert.addButton(withTitle: "Later")
                    NSApp.activate(ignoringOtherApps: true)
                    guard alert.runModal() == .alertFirstButtonReturn else { return staged.discard() }
                    state.turnOff()
                }
                try Updater.replace(app, with: staged)
                try Updater.relaunch(app)
                NSApp.terminate(nil)
            } catch {
                AppLog.shared.write("update failed: \(error.localizedDescription)")
                let alert = NSAlert()
                alert.messageText = "Couldn’t install the update"
                alert.informativeText = "\(error.localizedDescription) You can install it from the disk image instead."
                alert.addButton(withTitle: "OK")
                alert.addButton(withTitle: "View Releases")
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(release.page) }
            }
        }
    }

    @objc private func toggleOn() { state.toggle() }
    @objc private func openSettings() { show(.settings) }
    @objc private func openModelLogs() {
        state.settingsPane = .logs
        show(.settings)
    }
    @objc private func openPermissions() {
        state.onboardingStep = 0
        show(.onboarding)
    }
    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - Windows

    /// Only ever called from a click of the user, or the first launch.
    func show(_ name: AppWindow) {
        popover.close()
        let w = windows[name] ?? name.make(state: state, open: { [weak self] in self?.show($0) }, close: { [weak self] in self?.windows[name]?.close() })
        if windows[name] == nil {
            w.delegate = self
            w.center()
            windows[name] = w
        }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// A closed window is made again when it is needed, so its views stop polling.
    func windowWillClose(_ n: Notification) {
        guard let w = n.object as? NSWindow, let name = windows.first(where: { $0.value === w })?.key else { return }
        windows[name] = nil
        DispatchQueue.main.async { withExtendedLifetime(w) {} }  // it is still closing
    }
}

enum AppWindow: String {
    case onboarding, settings, history

    @MainActor
    func make(state: AppState, open: @escaping (AppWindow) -> Void, close: @escaping () -> Void) -> NSWindow {
        let view: AnyView
        let title: String
        switch self {
        case .onboarding: (view, title) = (AnyView(OnboardingView(state: state, finish: close)), "Welcome to OpenSkyDiver")
        case .settings: (view, title) = (AnyView(SettingsView(state: state, openHistory: { open(.history) })), "Settings")
        case .history: (view, title) = (AnyView(HistoryView(state: state)), "History")
        }
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.styleMask = [.titled, .closable]
        w.title = title
        // Match the native window chrome to the SwiftUI workspace.
        w.titlebarAppearsTransparent = true
        w.backgroundColor = NSColor(Sky.panel)
        if self == .settings {
            // Keep the rail below the native traffic lights. The pane draws its own title.
            w.styleMask.formUnion([.miniaturizable, .resizable])
            w.titleVisibility = .hidden
            w.setContentSize(SettingsView.size)
        }
        w.isReleasedWhenClosed = false
        return w
    }
}
