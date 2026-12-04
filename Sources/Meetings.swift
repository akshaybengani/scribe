import AppKit
import CoreAudio
import UserNotifications

// Meeting alerts: notice when a meeting app starts using the microphone and offer to record.
//
//   MeetingApp       the apps Scribe watches, matched by bundle ID
//   MicUsage         asks Core Audio which processes are using an input right now (macOS 14.2+, no permission)
//   MeetingWatcher   checks every 2 seconds; prompts once per meeting, and asks to stop when the meeting ends
//   MeetingNotifier  the macOS notifications and their Record / Stop buttons
//   RecordingFlow    start and stop, shared by the Record screen, the notifications and the menu bar

// MARK: - Apps

enum MeetingApp: String, CaseIterable, Identifiable, Codable {
    case teams, zoom, meet, slack

    var id: String { rawValue }

    var title: String {
        switch self {
        case .teams: return "Microsoft Teams"
        case .zoom: return "Zoom"
        case .meet: return "Google Meet"
        case .slack: return "Slack"
        }
    }

    /// What the settings page says about how the app is recognised.
    var detail: String {
        switch self {
        case .teams: return "The Teams app."
        case .zoom: return "The Zoom app."
        case .meet: return "Any call in Chrome, Safari, Edge, Arc, Brave or Firefox. macOS reports the browser, not the site, so Teams or Zoom in a browser also counts."
        case .slack: return "Huddles and calls in the Slack app."
        }
    }

    /// Bundle ID prefixes. Helpers such as com.google.Chrome.helper match their app's prefix.
    var bundlePrefixes: [String] {
        switch self {
        case .teams: return ["com.microsoft.teams"]
        case .zoom: return ["us.zoom."]
        case .meet: return ["com.google.Chrome", "com.apple.WebKit.GPU", "com.apple.Safari", "com.microsoft.edgemac",
                            "company.thebrowser.", "com.brave.Browser", "org.mozilla.firefox"]
        case .slack: return ["com.tinyspeck.slackmacgap"]
        }
    }

    static func matching(bundleID: String) -> MeetingApp? {
        allCases.first { app in app.bundlePrefixes.contains { bundleID.hasPrefix($0) } }
    }
}

// MARK: - Microphone use per app

enum MicUsage {
    private static func address(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// Bundle IDs of every process using an audio input right now. Empty before macOS 14.2.
    static func processesUsingInput() -> [String] {
        guard #available(macOS 14.2, *) else { return [] }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var a = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return [] }
        var out: [String] = []
        for id in ids {
            var running: UInt32 = 0
            var s = UInt32(MemoryLayout<UInt32>.size)
            var ra = address(kAudioProcessPropertyIsRunningInput)
            guard AudioObjectGetPropertyData(id, &ra, 0, nil, &s, &running) == noErr, running != 0 else { continue }
            var bid: Unmanaged<CFString>?
            var bs = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var ba = address(kAudioProcessPropertyBundleID)
            if AudioObjectGetPropertyData(id, &ba, 0, nil, &bs, &bid) == noErr, let b = bid?.takeRetainedValue() {
                out.append(b as String)
            }
        }
        return out
    }

    /// The watched meeting apps using the microphone now.
    static func meetingApps() -> Set<MeetingApp> {
        Set(processesUsingInput().compactMap(MeetingApp.matching(bundleID:)))
    }
}

// MARK: - Watcher

@MainActor
final class MeetingWatcher: ObservableObject {
    /// Apps using the microphone at the last check, for the settings page.
    @Published private(set) var active: Set<MeetingApp> = []

    private let settings: AppSettings
    private let recorder: Recorder
    private let notifier: MeetingNotifier
    private var timer: Timer?

    /// When each app started using the mic in its current stretch.
    private var since: [MeetingApp: Date] = [:]
    /// When each app last used the mic. A short drop (muting, switching devices) does not end a meeting.
    private var lastSeen: [MeetingApp: Date] = [:]
    /// Apps already prompted for in their current meeting.
    private var prompted: Set<MeetingApp> = []
    /// Meeting apps seen while the current recording runs, and whether the end was already asked about.
    private var seenWhileRecording: Set<MeetingApp> = []
    private var askedToStop = false
    private var wasRecording = false

    /// How long an app must hold the mic before Scribe prompts, and how long it must let go before
    /// the meeting counts as over.
    static let startAfter: TimeInterval = 3
    static let endAfter: TimeInterval = 10

    init(settings: AppSettings, recorder: Recorder, notifier: MeetingNotifier) {
        self.settings = settings
        self.recorder = recorder
        self.notifier = notifier
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    private func tick() {
        let now = Date()
        let inUse = MicUsage.meetingApps()
        active = inUse

        for app in inUse {
            if since[app] == nil { since[app] = now }
            lastSeen[app] = now
        }
        // An app that let go for long enough has left its meeting: forget it, so the next one prompts again.
        for (app, seen) in lastSeen where !inUse.contains(app) && now.timeIntervalSince(seen) >= Self.endAfter {
            lastSeen[app] = nil
            since[app] = nil
            prompted.remove(app)
            notifier.withdrawStart(app)
        }

        // Recording state changes reset the end-of-meeting tracking.
        if recorder.isRecording != wasRecording {
            wasRecording = recorder.isRecording
            seenWhileRecording = []
            askedToStop = false
            if recorder.isRecording { notifier.withdrawAllStarts() } else { notifier.withdrawEnd() }
        }

        guard settings.meetingAlerts else { return }

        if recorder.isRecording {
            seenWhileRecording.formUnion(inUse.filter(settings.watches))
            // Every meeting app seen in this recording has let go of the mic: ask, never stop on our own.
            let stillOn = seenWhileRecording.contains { lastSeen[$0] != nil }
            if !seenWhileRecording.isEmpty && !stillOn && !askedToStop {
                askedToStop = true
                notifier.postEnd(apps: seenWhileRecording)
            }
            return
        }

        for app in inUse where settings.watches(app) && !prompted.contains(app) {
            guard let s = since[app], now.timeIntervalSince(s) >= Self.startAfter else { continue }
            prompted.insert(app)
            notifier.postStart(app)
        }
    }
}

// MARK: - Notifications

final class MeetingNotifier: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let startCategory = "scribe.meeting.start"
    static let endCategory = "scribe.meeting.end"
    static let recordAction = "scribe.record"
    static let stopAction = "scribe.stop"
    static let keepAction = "scribe.keep"
    static let dismissAction = "scribe.notnow"
    static let endID = "scribe.meeting.end"

    /// Set by the app delegate.
    @MainActor var onRecord: (() -> Void)?
    @MainActor var onStop: (() -> Void)?
    @MainActor var onOpen: (() -> Void)?

    private var center: UNUserNotificationCenter { .current() }

    func setUp() {
        center.delegate = self
        let record = UNNotificationAction(identifier: Self.recordAction, title: "Record", options: [])
        let notNow = UNNotificationAction(identifier: Self.dismissAction, title: "Not now", options: [])
        let stop = UNNotificationAction(identifier: Self.stopAction, title: "Stop recording", options: [.foreground])
        let keep = UNNotificationAction(identifier: Self.keepAction, title: "Keep recording", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.startCategory, actions: [record, notNow], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.endCategory, actions: [stop, keep], intentIdentifiers: []),
        ])
    }

    /// Asks macOS once. Later calls return the saved answer.
    func requestPermission() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        await center.notificationSettings().authorizationStatus
    }

    private func startID(_ app: MeetingApp) -> String { "scribe.meeting.start.\(app.rawValue)" }

    func postStart(_ app: MeetingApp) {
        let c = UNMutableNotificationContent()
        c.title = "\(app.title) meeting started"
        c.body = "Record this meeting with Scribe?"
        c.sound = .default
        c.categoryIdentifier = Self.startCategory
        post(startID(app), c)
    }

    func postEnd(apps: Set<MeetingApp>) {
        let c = UNMutableNotificationContent()
        let names = MeetingApp.allCases.filter(apps.contains).map(\.title).joined(separator: " and ")
        c.title = "\(names) meeting ended"
        c.body = "Scribe is still recording. Stop and save the recording?"
        c.sound = .default
        c.categoryIdentifier = Self.endCategory
        post(Self.endID, c)
    }

    private func post(_ id: String, _ content: UNNotificationContent) {
        Task {
            guard await requestPermission() else { return }
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }

    func withdrawStart(_ app: MeetingApp) {
        center.removeDeliveredNotifications(withIdentifiers: [startID(app)])
    }

    func withdrawAllStarts() {
        center.removeDeliveredNotifications(withIdentifiers: MeetingApp.allCases.map(startID))
    }

    func withdrawEnd() {
        center.removeDeliveredNotifications(withIdentifiers: [Self.endID])
    }

    // Show banners even while Scribe is the front app.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions { [.banner, .sound] }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        let category = response.notification.request.content.categoryIdentifier
        await MainActor.run {
            switch action {
            case Self.recordAction: onRecord?()
            case Self.stopAction: onStop?()
            case UNNotificationDefaultActionIdentifier:
                // Clicking the banner itself: a start banner records, an end banner opens Scribe to decide there.
                if category == Self.startCategory { onRecord?() } else { onOpen?() }
            default: break
            }
        }
    }
}

/// Carries the notifier through the SwiftUI environment.
@MainActor
final class MeetingNotifierBox: ObservableObject {
    let notifier: MeetingNotifier
    init(_ n: MeetingNotifier) { notifier = n }
}

// MARK: - Start and stop

/// Starting and stopping a recording, the same way from every place that can do it.
@MainActor
enum RecordingFlow {
    /// nil when recording started, otherwise what went wrong (empty when the recorder shows its own message).
    static func start(recorder: Recorder, store: RecordingStore, settings: AppSettings, ui: UIState) async -> String? {
        guard !recorder.isRecording else { return nil }
        if !settings.captureMicrophone && !settings.captureSystemAudio {
            return "Turn on the microphone or computer audio first."
        }
        ui.justSaved = nil
        let id = UUID().uuidString
        let url = store.newAudioURL(id: id, ext: "m4a")
        ui.pending = PendingRecording(id: id, url: url)
        if await recorder.start(to: url, withMic: settings.captureMicrophone,
                                withSystemAudio: settings.captureSystemAudio,
                                echoCancel: settings.echoCancellation) == false {
            ui.pending = nil
            store.delete(id)
            if !recorder.micDenied && !recorder.screenDenied && recorder.errorMessage == nil { return "Could not start recording." }
            return recorder.errorMessage ?? ""
        }
        return nil
    }

    static func stop(recorder: Recorder, store: RecordingStore, settings: AppSettings, ui: UIState) async {
        guard recorder.isRecording else { return }
        let sources: String
        switch (recorder.hasMic, recorder.hasSystemAudio) {
        case (true, true): sources = "Microphone and computer audio"
        case (false, true): sources = "Computer audio"
        default: sources = "Microphone"
        }
        let duration = await recorder.stop()
        guard let p = ui.pending else { return }
        ui.pending = nil
        let title = "Recording " + Date().formatted(date: .abbreviated, time: .shortened)
        let rec = store.create(id: p.id, title: title, audioFile: p.url.lastPathComponent, duration: duration,
                               language: settings.callLanguage, folderID: ui.folder)
        // Do not transcribe yet: during a call people often do not know which language is being
        // used, so the next screen asks, and transcription starts only when they confirm.
        ui.justSaved = SavedRecording(id: rec.id, provider: settings.primary, sources: sources)
    }
}
