import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private var window: NSWindow!
    private let store = RecordingStore()
    private let settings = AppSettings()
    private let ui = UIState()
    private lazy var jobs = JobRunner(store: store, settings: settings)
    private lazy var search = SearchModel(store: store)
    private lazy var notes = NotesRunner(store: store, settings: settings)
    private let recorder = Recorder()
    private let notifier = MeetingNotifier()
    private lazy var watcher = MeetingWatcher(settings: settings, recorder: recorder, notifier: notifier)
    private var statusItem: NSStatusItem!
    private var watch: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Inter and JetBrains Mono live in Contents/Resources/Fonts. Register them before the first view exists.
        GFont.registerBundled()
        buildMenu()
        // Light, Dark, or System (follow macOS), chosen in Settings > Appearance.
        AppTheme.current.apply()
        let root = ContentView()
            .environmentObject(store)
            .environmentObject(settings)
            .environmentObject(jobs)
            .environmentObject(ui)
            .environmentObject(search)
            .environmentObject(notes)
            .environmentObject(recorder)
            .environmentObject(watcher)
            .environmentObject(MeetingNotifierBox(notifier))

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Scribe"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentMinSize = NSSize(width: 940, height: 660)
        window.contentView = NSHostingView(rootView: root)
        window.isReleasedWhenClosed = false
        if !window.setFrameUsingName("ScribeWindow") { window.center() }
        window.setFrameAutosaveName("ScribeWindow")
        window.delegate = self
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        buildStatusItem()
        notifier.setUp()
        notifier.onRecord = { [weak self] in self?.recordFromAlert() }
        notifier.onStop = { [weak self] in self?.stopFromAlert() }
        notifier.onOpen = { [weak self] in self?.showWindow(record: true) }
        watcher.start()
        // The menu bar icon turns red while recording.
        recorder.$isRecording.receive(on: RunLoop.main).sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateStatusIcon() }
        }.store(in: &watch)
        recorder.$isPaused.receive(on: RunLoop.main).sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateStatusIcon() }
        }.store(in: &watch)
    }

    /// Closing the window keeps Scribe running in the menu bar, so it can notice meetings.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow(record: false)
        return true
    }

    func windowWillClose(_ notification: Notification) {
        // No Dock icon while only the menu bar icon is left.
        NSApp.setActivationPolicy(.accessory)
    }

    private func showWindow(record: Bool) {
        NSApp.setActivationPolicy(.regular)
        if record { ui.goRecordKeepingSaved() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: Meeting alerts

    private func recordFromAlert() {
        Task {
            if let problem = await RecordingFlow.start(recorder: recorder, store: store, settings: settings, ui: ui) {
                // Could not start (permission, no source): show why on the Record screen.
                showWindow(record: true)
                if !problem.isEmpty { ui.toast(problem) }
            }
        }
    }

    private func stopFromAlert() {
        Task {
            await RecordingFlow.stop(recorder: recorder, store: store, settings: settings, ui: ui)
            // The saved screen asks for the call language before transcribing.
            showWindow(record: true)
        }
    }

    // MARK: Menu bar

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateStatusIcon()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let recording = recorder.isRecording && !recorder.isPaused
        let image = NSImage(systemSymbolName: recording ? "record.circle.fill" : "waveform",
                            accessibilityDescription: recording ? "Scribe, recording" : "Scribe")
        if recording {
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            button.image = image?.withSymbolConfiguration(config)
            button.image?.isTemplate = false
        } else {
            image?.isTemplate = true
            button.image = image
        }
        button.toolTip = recorder.isRecording ? (recorder.isPaused ? "Scribe: paused" : "Scribe: recording") : "Scribe"
    }

    /// Rebuilt each time it opens, so it always shows the current state.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if recorder.isRecording {
            let state = NSMenuItem(title: (recorder.isPaused ? "Paused " : "Recording ") + formatTime(recorder.elapsed), action: nil, keyEquivalent: "")
            state.isEnabled = false
            menu.addItem(state)
            menu.addItem(item(recorder.isPaused ? "Resume" : "Pause", #selector(menuPause), "", []))
            menu.addItem(item("Stop Recording", #selector(menuStop), "", []))
        } else {
            menu.addItem(item("Start Recording", #selector(menuRecord), "", []))
        }
        menu.addItem(.separator())
        menu.addItem(item("Open Scribe", #selector(menuOpen), "", []))
        let alerts = item("Meeting Alerts", #selector(menuToggleAlerts), "", [])
        alerts.state = settings.meetingAlerts ? .on : .off
        menu.addItem(alerts)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Scribe", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func menuRecord() { recordFromAlert() }
    @objc private func menuStop() { stopFromAlert() }
    @objc private func menuPause() { recorder.togglePause() }
    @objc private func menuOpen() { showWindow(record: false) }
    @objc private func menuToggleAlerts() { settings.meetingAlerts.toggle() }

    // MARK: Menu actions

    @objc private func newRecording() { showWindow(record: false); ui.goRecord() }
    @objc private func newFolder() { ui.modal = .newFolder(parent: ui.folder) }
    @objc private func openSettings() { showWindow(record: false); ui.openSettings() }
    @objc private func exportTranscript() { ui.exportHandler?() }
    @objc private func openSearch() { ui.focusSearch() }
    @objc private func findInTranscript() { ui.findToken += 1 }
    @objc private func showShortcuts() { ui.modal = .shortcuts }
    @objc private func showAbout() { ui.modal = .about }

    private func item(_ title: String, _ action: Selector, _ key: String, _ mods: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        i.target = self
        return i
    }

    /// Built by hand because there is no nib: without this Cmd-Q and the text-editing shortcuts do not exist.
    private func buildMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(item("About Scribe", #selector(showAbout), "", []))
        appMenu.addItem(.separator())
        appMenu.addItem(item("Settings…", #selector(openSettings), ","))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Scribe", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit Scribe", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(item("New Recording", #selector(newRecording), "n"))
        fileMenu.addItem(item("New Folder", #selector(newFolder), "n", [.command, .shift]))
        fileMenu.addItem(.separator())
        fileMenu.addItem(item("Export Transcript…", #selector(exportTranscript), "e"))
        fileMenu.addItem(item("Search Recordings…", #selector(openSearch), "k"))
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        editMenu.addItem(item("Find in Transcript", #selector(findInTranscript), "f"))
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(item("Keyboard Shortcuts", #selector(showShortcuts), "/"))
        helpItem.submenu = helpMenu
        mainMenu.addItem(helpItem)

        NSApp.mainMenu = mainMenu
        NSApp.helpMenu = helpMenu
        NSApp.windowsMenu = windowMenu
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    objc_setAssociatedObject(app, "ScribeAppDelegate", delegate, .OBJC_ASSOCIATION_RETAIN)
    app.run()
}
