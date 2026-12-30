import AVFoundation
import Combine
import MicPhoneLink
import SwiftUI

@MainActor
final class Microphone: ObservableObject {
    enum State { case idle, permission, connecting, ready, recording }
    @Published private(set) var state: State = .idle
    @Published private(set) var message: String?
    @Published private(set) var authorization: MicrophonePermission = .unknown
    var denied: Bool { authorization == .denied }
    @Published private(set) var levels = Array(repeating: CGFloat.zero, count: 48)

    private let remote: PhoneRemote
    private let capture = AudioCapture()
    private var subscriptions = Set<AnyCancellable>()
    private var scene: ScenePhase = .inactive
    private var voice = false
    private final class Phrase {
        let id = UUID()
        var input: AudioFrames?
        var liftedAt: TimeInterval?
        var tail: ((Data?) -> Void)?
    }
    private var phrase: Phrase?
    private var permission: Task<Void, Never>?
    private var recording: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var began: TimeInterval?
    private var duration: TimeInterval = 0
    private var lastFrame: TimeInterval = 0

    var elapsed: TimeInterval { began.map { CACurrentMediaTime() - $0 } ?? duration }

    init(remote: PhoneRemote) {
        self.remote = remote
        // Observe the link directly. SwiftUI may stop rendering while locked.
        remote.$connected.dropFirst().sink { [weak self] connected in
            if !connected { self?.finish("连接中断，收音已停止。") }
        }.store(in: &subscriptions)
        remote.$audioState.dropFirst().sink { [weak self] value in
            guard let self else { return }
            switch value {
            case .idle: self.finish()
            case .streaming:
                // A new or recovered voice channel is ready without opening
                // an iOS audio session. Only a new press may activate one.
                if self.remote.voiceMode && self.scene == .active {
                    self.voice = true
                    self.state = .ready
                } else if !self.remote.voiceMode && self.state == .connecting {
                    self.beginCapture()
                }
            case .connecting: break
            }
        }.store(in: &subscriptions)
        // Includes a rejected begin, a local lift before acknowledgement, and
        // a release triggered on the Mac. Auxiliary keys never start recording.
        remote.$activeID.dropFirst().sink { [weak self] id in
            guard let self, self.voice else { return }
            if id == "main", self.state == .ready {
                self.beginCapture()
            } else if id == nil, self.phrase != nil {
                self.cancelCapture()
                self.state = .ready
            }
        }.store(in: &subscriptions)
    }

    func activityChanged(_ phase: ScenePhase) {
        scene = phase
        if phase == .active {
            remote.activate()
            let wasDenied = denied
            switch AVAudioApplication.shared.recordPermission {
            case .granted: authorization = .granted
            case .denied: authorization = .denied
            default: authorization = .unknown
            }
            if AudioCapture.testTone { authorization = .granted }
            if wasDenied && !denied { message = nil }
            if state == .permission, permission == nil { open() }
        } else if phase == .inactive && state == .permission {
            // The system permission sheet temporarily covers the app.
            return
        } else {
            if voice || state != .recording { stop() }
            if phase == .inactive { remote.resignActive() }
            else { remote.deactivate() }
        }
    }

    func start(voice: Bool = false) {
        guard scene == .active, state == .idle, remote.connected, remote.audioAvailable else { return }
        self.voice = voice
        duration = 0
        state = .permission
        message = nil
        permission = Task { [weak self] in
            let granted = AudioCapture.testTone ? true : await AVAudioApplication.requestRecordPermission()
            guard let self, !Task.isCancelled else { return }
            self.permission = nil
            self.authorization = granted ? .granted : .denied
            if !granted {
                self.finish("请在设置中允许 Mic Phone 使用麦克风。")
            } else if self.scene == .active {
                self.open()
            }
        }
    }

    private func open() {
        guard remote.connected, remote.audioAvailable else { return finish() }
        state = .connecting
        if voice { remote.startVoice() }
        else { remote.startAudio() }
        if remote.audioState == .idle { finish() }
    }

    private func beginCapture() {
        let phrase = Phrase()
        self.phrase = phrase
        message = nil
        recording = Task { [weak self] in
            guard let self, self.phrase === phrase, !Task.isCancelled else { return }
            defer { phrase.tail?(nil) }
            do {
                let frames = try await self.capture.start(sessionID: phrase.id, voice: self.voice)
                guard self.phrase === phrase, !Task.isCancelled else { return }
                phrase.input = frames
                // A cold route can take longer than the no-input timeout to start.
                // The Mac already enforces the deadline for the first frame.
                self.watchForInput()
                var peak: UInt16 = 0
                var lastMeter: TimeInterval = 0
                for try await frame in frames.stream {
                    guard !Task.isCancelled else { return }
                    guard CACurrentMediaTime() - frame.time < 0.1 else { continue }
                    if let liftedAt = phrase.liftedAt {
                        if frame.time <= liftedAt { phrase.tail?(frame.samples) }
                        continue
                    }
                    self.lastFrame = frame.time
                    if self.voice && self.remote.activeID != "main" { continue }
                    if self.state != .recording {
                        self.began = frame.time
                        self.state = .recording
                    }
                    self.remote.sendAudio(frame.samples)
                    guard !Task.isCancelled, self.scene == .active else { continue }
                    peak = frame.samples.withUnsafeBytes {
                        $0.bindMemory(to: Int16.self).reduce(peak) { max($0, $1.magnitude) }
                    }
                    if frame.time - lastMeter >= 0.05 {
                        self.levels = self.levels.dropFirst() + [sqrt(CGFloat(peak) / 32768)]
                        peak = 0
                        lastMeter = frame.time
                    }
                }
            } catch {
                guard self.phrase === phrase, !Task.isCancelled else { return }
                self.captureFailed(error as? CaptureIssue ?? .activationFailed)
            }
        }
    }

    func endVoice() {
        guard voice, let phrase, remote.activeID == "main" else { return remote.cancel() }
        // The activeID observer will rearm immediately. The old reader keeps
        // only its own stream and cannot submit samples to the next press.
        phrase.liftedAt = CACurrentMediaTime()
        phrase.tail = remote.endVoice()
        if let input = phrase.input {
            input.finishPhrase()
        } else {
            // A quick lift can beat activation. Close the empty phrase now.
            phrase.tail?(nil)
            phrase.tail = nil
        }
    }

    private func captureFailed(_ issue: CaptureIssue) {
        if voice && issue != .permissionDenied {
            // End only this press. A fresh gesture starts a new capture with
            // the current route, even when iOS never sends an interruption end.
            message = issue.descriptionForUser + "，可直接再按"
            remote.cancelVoice(issue: issue)
        } else {
            if issue == .permissionDenied { authorization = .denied }
            finish(issue.descriptionForUser)
            remote.stopAudio(issue: issue)
        }
    }

    private func watchForInput() {
        lastFrame = CACurrentMediaTime()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                if CACurrentMediaTime() - self.lastFrame >= 1 {
                    self.captureFailed(.noInput)
                    return
                }
            }
        }
    }

    func stop() {
        // During retry backoff local capture is already idle. Switching out
        // of voice mode must also cancel the pending network open.
        guard state != .idle else { return remote.stopAudio() }
        if voice {
            voice = false
            remote.cancel()
        }
        finish()
        remote.stopAudio()
    }

    private func finish(_ reason: String? = nil) {
        guard state != .idle else { return }
        permission?.cancel()
        permission = nil
        voice = false
        cancelCapture()
        state = .idle
        message = reason
    }

    private func cancelCapture() {
        guard let phrase else { return }
        if phrase.liftedAt == nil || phrase.input == nil { recording?.cancel() }
        self.phrase = nil
        Task { [capture, id = phrase.id] in await capture.stop(sessionID: id) }
        recording = nil
        watchdog?.cancel()
        watchdog = nil
        duration = elapsed
        began = nil
        levels = Array(repeating: 0, count: levels.count)
    }
}

private extension CaptureIssue {
    var descriptionForUser: String {
        switch self {
        case .systemInterruption: return "系统中断了收音"
        case .mediaServicesLost: return "系统音频服务已中断"
        case .routeChanged: return "音频设备已变化"
        case .engineUnavailable: return "麦克风启动失败"
        case .noInput: return "麦克风没有返回音频"
        case .format: return "无法处理当前音频格式"
        case .activationFailed: return "暂时无法启用麦克风"
        case .permissionDenied: return "请在设置中允许使用麦克风"
        }
    }
}
