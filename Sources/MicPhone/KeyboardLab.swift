import AppKit
import MicPhoneCore
import SwiftUI

@MainActor
final class KeyboardLab: ObservableObject {
    static let presets: [[CGKeyCode]] = [
        [61], [63], [58], [60], [56], [62], [59], [54], [55], [40], [61, 40],
    ]

    struct Arrival: Identifiable {
        let id = UUID()
        let name: String
        let kind: String
        let down: Bool
        let offset: TimeInterval
    }

    let sender = KeySender()
    private let remoteSender = KeySender()
    private var targetedSender: KeySender?
    var onRemoteVerification: ((String, KeySender.Verification) -> Void)? {
        didSet { remoteSender.onVerification = onRemoteVerification }
    }
    var remoteUsesHID: Bool { remoteSender.delivery == .cghidEventTap }
    weak var window: NSWindow?
    @Published private(set) var codes: [CGKeyCode] = [61]
    @Published private(set) var recording = false
    @Published private(set) var preview: [CGKeyCode] = []
    @Published private(set) var recordingHint = ""
    @Published private(set) var granted = CGPreflightPostEventAccess()
    @Published private(set) var started: TimeInterval?
    @Published private(set) var lastDuration: TimeInterval = 0
    @Published private(set) var observation = KeyObservation(expected: [])
    @Published private(set) var arrivals: [Arrival] = []
    @Published private(set) var warning: String?
    @Published private(set) var pending = false
    @Published private(set) var timedRun = false
    @Published private(set) var externalRun = false
    @Published private(set) var remoteStarted: TimeInterval?
    @Published private(set) var remoteIssue: String?
    private(set) var remoteTarget: pid_t?
    private var observedTag: Int64 = 0
    @Published var suspended = false
    var remoteTitle: String { KeyMap.title((targetedSender ?? remoteSender).held) }
    @Published var allowExternal = false
    @Published var toggleMode = false
    @Published var seconds = 1
    @Published var foreground = ""
    private var recorder = ShortcutRecorder()
    private var timer: Task<Void, Never>?
    private var receivingSince: TimeInterval?
    private var recorderMonitor: Any?
    private var recorderFocus: Any?
    private var target: pid_t?
    private var releasePending = false
    private var runKeys: [CGKeyCode] = []
    var runTitle: String { KeyMap.title(runKeys) }
    var receivedDown: Bool { observation.held == runKeys && !runKeys.isEmpty }
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    var holding: Bool { started != nil }
    var busy: Bool { holding || pending || recording || remoteStarted != nil || suspended }
    var title: String { KeyMap.title(codes) }
    var localFocus: Bool { NSApp.isActive && window?.isKeyWindow == true }
    var canPress: Bool { granted && !busy }

    static var savedShortcut: [CGKeyCode]? {
        guard let saved = UserDefaults.standard.array(forKey: "shortcut") as? [CGKeyCode],
              !saved.isEmpty, saved.allSatisfy(KeyMap.isSupported) else { return nil }
        return saved
    }

    init() { if let saved = Self.savedShortcut { codes = saved } }

    func refresh() {
        checkPermission()
        let app = NSWorkspace.shared.frontmostApplication
        foreground = app?.localizedName ?? "未选择应用"
        if holding && (app?.processIdentifier != target || !granted || releasePending) { release() }
    }

    func checkPermission() {
        let permitted = CGPreflightPostEventAccess()
        if granted != permitted { granted = permitted }
    }

    func requestPermission() {
        if !CGPreflightPostEventAccess() { _ = CGRequestPostEventAccess() }
        refresh()
    }

    func select(_ newCodes: [CGKeyCode], persist: Bool = true) {
        guard !holding && !pending else { return }
        codes = newCodes
        if persist { UserDefaults.standard.set(newCodes.map(Int.init), forKey: "shortcut") }
        stopRecording()
        resetResults()
    }

    func record(in host: NSWindow? = nil) {
        guard !busy, let host = host ?? window, NSApp.isActive, host.isKeyWindow else { return }
        recorder = ShortcutRecorder()
        recording = true
        preview = []
        recordingHint = "请按下快捷键，再全部松开"
        recorderFocus = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                                                               object: host, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopRecording() }
        }
        recorderMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self, weak host] e in
            guard let self, self.recording, NSApp.isActive, host?.isKeyWindow == true else { return e }
            let previouslyHeld = self.recorder.held
            if let result = self.recorder.consume(e) {
                self.preview = result
                self.recordingHint = KeyMap.title(result)
            } else if !self.recorder.held.isEmpty {
                self.preview = []
                self.recordingHint = KeyMap.title(self.recorder.held) + " · 松开后确认"
            } else if !previouslyHeld.isEmpty {
                self.preview = []
                self.recordingHint = "请重试，组合键只支持一个普通键"
            }
            return nil
        }
    }

    func stopRecording() {
        if let recorderMonitor { NSEvent.removeMonitor(recorderMonitor) }
        if let recorderFocus { NotificationCenter.default.removeObserver(recorderFocus) }
        recorderMonitor = nil
        recorderFocus = nil
        recording = false
        preview = []
        recorder = ShortcutRecorder()
    }

    func cancel() {
        stopRecording()
        release()
    }

    func cancelReleaseChecks() {
        sender.cancelVerification()
        remoteSender.cancelVerification()
    }

    private func resetResults() {
        arrivals = []
        receivingSince = nil
        runKeys = []
        observation = KeyObservation(expected: [])
        lastDuration = 0
        warning = nil
        externalRun = false
        observedTag = 0
    }

    func press(timed: Bool = false, testFn: Bool = false) {
        press(testFn ? [63] : codes, duration: timed ? seconds : nil)
    }

    func testDraft(_ keys: [CGKeyCode]) {
        window?.makeKeyAndOrderFront(nil)
        press(keys, duration: 1)
    }

    private func press(_ keys: [CGKeyCode], duration: Int?) {
        guard !busy else { return }
        refresh()
        resetResults()
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let isLocal = localFocus && pid == getpid()
        guard let pid, isLocal || (allowExternal && duration == nil && pid != getpid()) else {
            warning = "请先点一下接收窗口，然后再按住测试"
            return
        }
        externalRun = !isLocal
        runKeys = keys
        observation = KeyObservation(expected: runKeys)
        do {
            try sender.press(runKeys, forInputMethod: externalRun)
            remoteSender.cancelVerification()
            observedTag = sender.tag
            target = pid
            started = now
            timedRun = duration != nil
            if let duration {
                let deadline = ContinuousClock.now + .seconds(duration)
                timer = Task { [weak self] in
                    do { try await Task.sleep(until: deadline, tolerance: .milliseconds(1), clock: .continuous) } catch { return }
                    self?.release()
                }
            }
        } catch {
            warning = error.localizedDescription
        }
    }

    func release() {
        guard let started else { return }
        timer?.cancel()
        timer = nil
        do {
            try sender.release()
            releasePending = false
            warning = nil
        } catch {
            releasePending = true
            granted = CGPreflightPostEventAccess()
            warning = error.localizedDescription
            return
        }
        lastDuration = now - started
        self.started = nil
        timedRun = false
        target = nil
        guard !externalRun else { return }
        pending = true
        // Wait for the separately delivered AppKit events, never infer receipt from post().
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard let self else { return }
            self.pending = false
            if !self.observation.completed {
                self.warning = "未收到完整按键，检查系统快捷键占用或权限"
            }
        }
    }

    /// Remote and local tests never share a sender or release each other's keys.
    func pressRemote(_ codes: [CGKeyCode]) throws {
        try pressRemote(codes, target: nil)
    }

    func pressInSkydive(_ codes: [CGKeyCode]) throws {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive")
            .first(where: { $0.isFinishedLaunching && !$0.isTerminated }) else { throw KeyFailure.skydiveUnavailable }
        try pressRemote(codes, target: app.processIdentifier)
    }

    private func pressRemote(_ codes: [CGKeyCode], target: pid_t?) throws {
        if suspended { throw KeyFailure.suspended }
        if recording { throw KeyFailure.recording }
        if holding || pending { throw KeyFailure.localTest }
        guard remoteStarted == nil else { throw KeyFailure.busy }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != "com.apple.loginwindow" else { throw KeyFailure.noTarget }
        do {
            // Keep both edges of Command-D / Esc in Skydive even if another app has focus.
            let targeted = target.map { KeySender(targetPID: $0) }
            try (targeted ?? remoteSender).press(codes, forInputMethod: !localFocus)
            targetedSender = targeted
            sender.cancelVerification()
        } catch {
            granted = CGPreflightPostEventAccess()
            throw error
        }
        remoteStarted = now
        remoteTarget = target ?? app.processIdentifier
        if target == nil && localFocus {
            resetResults()
            runKeys = codes
            observation = KeyObservation(expected: codes)
            observedTag = remoteSender.tag
        }
    }

    func releaseRemote() throws {
        guard let start = remoteStarted else { return }
        let activeSender = targetedSender ?? remoteSender
        do {
            try activeSender.release()
            targetedSender = nil
            remoteIssue = nil
        } catch {
            remoteIssue = error.localizedDescription
            granted = CGPreflightPostEventAccess()
            throw error
        }
        if observedTag == activeSender.tag { lastDuration = now - start }
        remoteTarget = nil
        remoteStarted = nil
    }

    /// Called only by the receiver window's local event monitor.
    func receive(_ event: NSEvent) -> NSEvent? {
        guard observedTag != 0, !externalRun, let raw = event.cgEvent,
              raw.getIntegerValueField(.eventSourceUserData) == observedTag,
              let down = EventDecoder.isDown(type: raw.type, code: event.keyCode, flags: raw.flags)
        else { return event }
        let t = now
        if receivingSince == nil { receivingSince = t }
        let repeated = raw.getIntegerValueField(.keyboardEventAutorepeat) != 0
        observation.receive(code: event.keyCode, down: down, at: t, isRepeat: repeated)
        let kind = raw.type == .flagsChanged ? "flagsChanged" : (down ? "keyDown" : "keyUp")
        arrivals.append(Arrival(name: KeyMap.name(event.keyCode), kind: kind, down: down,
                                offset: t - (receivingSince ?? t)))
        return nil
    }
}
