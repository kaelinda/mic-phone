import AppKit
import Combine
import CoreImage.CIFilterBuiltins
import Network

#if MICPHONE_TEST_MOCK
@MainActor
private final class MemoryInput: InputHardware {
    let mic = InputDevice(uid: InputRouting.microphone, name: "Mic Phone")
    func current() -> InputDevice? { mic }
    func device(uid: String) -> InputDevice? { uid == mic.uid ? mic : nil }
    func builtInInput() -> InputDevice? { nil }
    var micPhoneInUse: Bool { false }
    func select(uid: String) throws { throw LinkError.malformed }
    func observe(_ change: @escaping @MainActor (InputChange) -> Void) throws {}
}
#endif

/// A real Bonjour + TLS link with ephemeral credentials. Events stay in this process.
@main @MainActor
final class RemoteCheck: NSObject, NSApplicationDelegate {
    #if MICPHONE_TEST_MOCK
    // Exercise KeySender with in-memory delivery instead of posting to the OS.
    private lazy var sender = KeySender(permitted: { true }, physicalKey: { _ in false },
                                        physicalFlags: { [] }, post: { [weak self] event, _ in
        DispatchQueue.main.async { _ = self?.observe(event) }
    })
    private var frames = 0
    private var toneFrames = 0
    #else
    private let sender = KeySender(targetPID: getpid())
    #endif
    private var samples: [Int64: KeyObservation] = [:]
    private var receivedKeys: [UInt16] = []
    private var receivedAt: [TimeInterval] = []
    private var completed: [TimeInterval] = []
    private var releasedAt: TimeInterval?
    private let memory = SecretStore(read: { nil }, write: { _ in }, clear: {})

    static func main() {
        let app = NSApplication.shared
        let delegate = RemoteCheck()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if !MICPHONE_TEST_MOCK
        NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .keyUp]) { event in
            guard let cg = event.cgEvent, self.observe(cg) else { return event }
            return nil
        }
        #endif
        Task {
            do { try await run(); exit(0) }
            catch {
                try? sender.release()
                print("Failed:", error.localizedDescription)
                exit(1)
            }
        }
    }

    private func observe(_ event: CGEvent) -> Bool {
        let tag = event.getIntegerValueField(.eventSourceUserData)
        let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        guard var sample = samples[tag],
              let down = EventDecoder.isDown(type: event.type, code: code, flags: event.flags)
        else { return false }
        let now = uptime()
        if down {
            receivedKeys.append(code)
            receivedAt.append(now)
        }
        sample.receive(code: code, down: down, at: now,
                       isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        samples[tag] = sample
        if sample.passed, let duration = sample.duration {
            releasedAt = now
            completed.append(duration)
            print("received \(completed.count) duration=\(String(format: "%.3f", duration))s")
            fflush(stdout)
        }
        return true
    }

    func wait(_ seconds: Int, until ready: () -> Bool) async throws {
        let limit = uptime() + Double(seconds)
        while !ready() {
            guard uptime() < limit else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    #if MICPHONE_TEST_AUDIO
    private func capture(_ signal: String, seconds: Int) async throws {
        #if MICPHONE_TEST_MOCK
        let start = frames, toneStart = toneFrames
        try await Task.sleep(for: .seconds(seconds))
        let count = toneFrames - toneStart
        guard signal == "silence" ? frames == start : count >= seconds * 70 else {
            throw LinkError.malformed
        }
        print("PASS in-memory \(signal), \(count) tone frames")
        #else
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "build/driver/MicPhoneAudioProbe")
        probe.arguments = ["capture", signal, String(seconds)]
        try probe.run()
        defer { if probe.isRunning { probe.terminate() } }
        try await wait(seconds + 6) { !probe.isRunning }
        guard probe.terminationStatus == 0 else { throw LinkError.malformed }
        #endif
    }
    #endif

    #if MICPHONE_TEST_VOICE
    private func verifyVoice(_ mac: MacRemote) async throws {
        #if MICPHONE_TEST_MOCK
        let expected: [[UInt16]] = [[63], [62], [36], [61, 40], [61, 40]]
        #else
        let expected: [[UInt16]] = [[63], [63], [36], [63], [63]]
        #endif
        try await wait(30) { mac.voiceMode && mac.audioState == .streaming }
        try await capture("silence", seconds: 1)
        guard samples.isEmpty, mac.audioLevel == 0, mac.trial == nil,
              mac.phoneSetup?.mode == .voice, mac.phoneSetup?.armed == true else { throw LinkError.malformed }

        // Check both gestures against the received events and audio.
        for index in 0..<2 {
            try await wait(15) {
                mac.activeID == "main" && self.samples[self.sender.tag]?.held == expected[index] && mac.audioLevel > 0.1
            }
            try await Task.sleep(for: .milliseconds(250))
            try await capture("tone", seconds: index == 0 ? 2 : 1)
            guard mac.voiceMode, mac.activeID == "main", samples[sender.tag]?.held == expected[index],
                  completed.count == index else { throw LinkError.malformed }
            try await wait(10) { self.completed.count > index }
            guard mac.activeID == nil, sender.held.isEmpty, mac.audioState == .streaming,
                  mac.trial?.mode == .voice, mac.trial?.released == true, mac.trial?.cancelled == false,
                  mac.trial?.reception == .signal else {
                throw LinkError.malformed
            }
            #if MICPHONE_TEST_MOCK
            guard mac.trial?.usage == (index == 0 ? .matched : .builtIn) else { throw LinkError.malformed }
            #endif
            try await Task.sleep(for: .milliseconds(150))
            try await capture("silence", seconds: 1)
            guard mac.voiceMode, mac.audioLevel == 0, mac.audioError == nil else { throw LinkError.malformed }
        }
        try await wait(10) { self.completed.count >= 3 }
        guard (4...5.5).contains(completed[0]), completed[1] >= 3, completed[2] < 0.5,
              receivedKeys == expected.prefix(3).flatMap({ $0 }), samples.count == 3, samples.values.allSatisfy(\.passed)
        else { throw LinkError.malformed }
        // Time navigation through the mode and preset menus separately from release.
        try await wait(30) { mac.activeID == "main" && !mac.voiceMode }
        try await wait(10) { self.completed.count == 4 && mac.voiceMode && mac.audioState == .streaming }
        try await wait(10) { mac.activeID == "main" && mac.audioLevel > 0.1 }
        try await wait(10) { self.completed.count == 5 && !mac.voiceMode && mac.audioState == .idle }
        guard mac.audioError == nil, mac.activeID == nil, sender.held.isEmpty,
              receivedKeys == expected.flatMap({ $0 }), samples.count == 5, samples.values.allSatisfy(\.passed)
        else { throw LinkError.malformed }
        print("PASS 按住滑出、点击开关、单击 Enter、语音空闲静音、快捷键切换、持键切换模式")
        #if MICPHONE_TEST_MOCK
        try await verifyVoiceRecovery(mac)
        try await verifyDelete(mac)
        #endif
    }

    #if MICPHONE_TEST_MOCK
    private func verifyDelete(_ mac: MacRemote) async throws {
        // Enter separates gestures. Check delivered events, not just the button's appearance.
        let initialTone = toneFrames
        let gestures = [("轻点", 1, 1), ("长按", 6, 14), ("提前滑出", 0, 0), ("滑出", 3, 11), ("键盘遥控", 1, 1)]
        for (gesture, minimum, maximum) in gestures {
            let start = receivedKeys.count
            try await wait(20) { self.receivedKeys.count > start && self.receivedKeys.last == 36 }
            let end = receivedKeys.count - 1
            guard (minimum...maximum).contains(end - start),
                  receivedKeys[start..<end].allSatisfy({ $0 == 51 }),
                  samples.values.allSatisfy(\.passed), sender.held.isEmpty, initialTone == toneFrames else {
                throw LinkError.malformed
            }
            if gesture == "滑出", receivedAt[end] - receivedAt[end - 1] < 1 { throw LinkError.malformed }
            print("PASS \(gesture) 删除 \(end - start) 次，均已释放")
        }
        guard !mac.voiceMode, mac.activeID == nil else { throw LinkError.malformed }
    }

    private func verifyVoiceRecovery(_ mac: MacRemote) async throws {
        var disconnected = false
        let monitor = mac.$connected.sink { if !$0 { disconnected = true } }
        defer { monitor.cancel() }
        let before = completed.count
        let initialTone = toneFrames
        try await wait(15) { mac.activeID == "main" && self.toneFrames >= initialTone + 10 }
        mac.audioTransportLost()
        let atLoss = frames
        guard mac.activeID == nil, sender.held.isEmpty, mac.audioState == .idle else {
            throw LinkError.malformed
        }

        try await wait(10) { mac.voiceMode && mac.audioState == .streaming }
        guard mac.activeID == nil, completed.count == before + 1, samples.count == before + 1,
              frames == atLoss, mac.audioError == nil else { throw LinkError.malformed }
        // Only a new touch may deliver another key-down and more test tone.
        let recoveredTone = toneFrames
        try await wait(15) { self.completed.count == before + 2 }
        guard !disconnected, mac.activeID == nil, sender.held.isEmpty,
              samples.count == before + 2, samples.values.allSatisfy(\.passed),
              receivedKeys.suffix(4) == [61, 40, 61, 40], toneFrames >= recoveredTone + 50
        else { throw LinkError.malformed }
        print("PASS 音频中断后松键、控制保持连接、自动恢复待命、下一次按住重新收音")
    }
    #endif
    #endif

    func run() async throws {
        #if MICPHONE_TEST_AUDIO && !MICPHONE_TEST_VOICE
        let keyboard = false
        #else
        let keyboard = true
        #if !MICPHONE_TEST_MOCK
        guard CGPreflightPostEventAccess() else { throw KeyFailure.permission }
        #endif
        #endif
        let buttons = [
            RemoteButton(id: "main", title: "主按钮", keyLabel: "Fn", trigger: .hold, codes: [63]),
            RemoteButton(id: "cancel", title: "取消", keyLabel: "Esc", trigger: .tap, codes: [53]),
            RemoteButton(id: "delete", title: "删除", keyLabel: "Delete", trigger: .tap, codes: [51]),
            RemoteButton(id: "enter", title: "发送", keyLabel: "Enter", trigger: .tap, codes: [36])
        ]
        let press: ([UInt16]) throws -> Void = { codes in
            #if MICPHONE_TEST_VOICE && !MICPHONE_TEST_MOCK
            // Only the in-memory sender may exercise the additional shortcuts.
            guard codes == [63] || codes == [36] else { throw LinkError.malformed }
            #endif
            try self.sender.press(codes)
            self.samples[self.sender.tag] = KeyObservation(expected: codes)
        }
        let mac = MacRemote(buttons: buttons, canPost: keyboard, press: press,
                            release: sender.release, store: memory, loadIdentity: ServerIdentity.ephemeral, loopback: false)
        defer { mac.stop() }
        #if MICPHONE_TEST_MOCK
        #if !MICPHONE_TEST_VOICE
        mac.setSkydiveEnabled(true)
        mac.pressInSkydive = press
        #endif
        let suite = "MicPhone.Mock.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let routing = InputRouting(hardware: MemoryInput(), defaults: defaults)
        routing.follow(mac)
        defer {
            withExtendedLifetime(routing) {}
            defaults.removePersistentDomain(forName: suite)
        }
        mac.configureAudio(available: { true }) {
            AudioOutput(push: { samples in
                self.frames += 1
                #if MICPHONE_TEST_VOICE
                guard !self.sender.held.isEmpty else { return }
                #endif
                // The simulator generates a 1 kHz sine, ten periods per 10 ms block.
                guard AudioFrame.rms(samples) > 0.1 else { return }
                let crossings = samples.withUnsafeBytes { raw -> Int in
                    let pcm = raw.bindMemory(to: Int16.self)
                    return (1..<pcm.count).filter { pcm[$0 - 1] < 0 && pcm[$0] >= 0 }.count
                }
                if (9...11).contains(crossings) { self.toneFrames += 1 }
            }, healthy: { true }, checkInput: {
                // The second voice preset emulates an IME choosing the wrong input.
                InputSample(usage: self.sender.held == [62] ? .builtIn : .matched, method: "测试输入法")
            }, stop: {})
        }
        #elseif MICPHONE_TEST_AUDIO
        mac.useVirtualMicrophone()
        guard mac.audioAvailable else { throw URLError(.resourceUnavailable) }
        #endif
        mac.showPairing()
        try await wait(10) { mac.pairingCode != nil || mac.message != nil }
        guard let text = mac.pairingCode else {
            print(mac.message ?? mac.status)
            throw URLError(.cannotConnectToHost)
        }
        let args = Array(CommandLine.arguments.dropFirst())
        if args.count == 2, args.first == "--simulator-qr" {
            #if MICPHONE_TEST_VOICE
            guard mac.savePreset(.init(title: "豆包", keyLabel: "右 Control", codes: [62])),
                  mac.savePreset(.init(title: "听写", keyLabel: "右 Command", codes: [54])),
                  mac.savePreset(.init(title: "组合键", keyLabel: "右 Option + K", codes: [61, 40])),
                  mac.presets.count == 4, mac.selectedPresetID == mac.presets.first?.id
            else { throw LinkError.malformed }
            #endif
            // The caller uses a private temporary directory in a disposable simulator.
            let path = URL(fileURLWithPath: args[1])
            defer { try? FileManager.default.removeItem(at: path) }
            let qr = CIFilter.qrCodeGenerator()
            qr.message = Data(text.utf8)
            qr.correctionLevel = "M"
            guard let image = qr.outputImage else { throw LinkError.malformed }
            let padded = image.composited(over: CIImage(color: .white))
                .cropped(to: image.extent.insetBy(dx: -5, dy: -5))
                .transformed(by: .init(scaleX: 10, y: 10))
            try CIContext().writePNGRepresentation(of: padded, to: path, format: .RGBA8,
                                                    colorSpace: CGColorSpaceCreateDeviceRGB())
            try await wait(90) { mac.connected }
            try? FileManager.default.removeItem(at: path)
            print("simulator connected"); fflush(stdout)
            #if MICPHONE_TEST_VOICE
            try await verifyVoice(mac)
            #elseif MICPHONE_TEST_AUDIO
            try await wait(45) { mac.audioState == .streaming && mac.audioLevel > 0.1 }
            try await Task.sleep(for: .milliseconds(700))
            try await capture("tone", seconds: 2)
            guard mac.connected, mac.audioState == .streaming, mac.phoneSetup?.mode == .wireless,
                  mac.trial?.mode == .wireless, mac.trial?.reception == .signal else { throw LinkError.malformed }
            guard samples.isEmpty else { throw LinkError.malformed }
            #if MICPHONE_TEST_MOCK
            let trial = mac.trial?.id
            let before = toneFrames
            mac.updatePermission(true)
            try await wait(25) { self.completed.count == 4 }
            guard receivedKeys == [59, 49, 55, 2, 53, 53], samples.values.allSatisfy(\.passed),
                  receivedAt[5] - receivedAt[4] < 1, mac.audioState == .streaming,
                  mac.trial?.id == trial, toneFrames > before, sender.held.isEmpty else { throw LinkError.malformed }
            print("PASS Skydive 唤起、切换语音和双击 Esc，收音持续")
            #endif
            try await wait(15) { mac.audioState == .idle }
            guard mac.audioError == nil, mac.audioLevel == 0 else { throw LinkError.malformed }
            #if MICPHONE_TEST_MOCK
            guard samples.count == 4 else { throw LinkError.malformed }
            #else
            guard samples.isEmpty else { throw LinkError.malformed }
            #endif
            try await Task.sleep(for: .milliseconds(150))
            try await capture("silence", seconds: 1)
            #else
            try await wait(90) { self.completed.count >= 4 }
            guard completed[0] > 2, completed[1] < 1, completed[2] > 0.5,
                  completed[3] < 0.5, samples.count == 4, samples.values.allSatisfy(\.passed)
            else { throw LinkError.malformed }
            #endif
            try await wait(15) { !mac.connected }
        } else {
            let seconds = args.first.flatMap(Int.init) ?? 3
            guard (1...600).contains(seconds) else { throw LinkError.malformed }
            let phone = PhoneRemote(store: memory) {
                .service(name: serviceName($0), type: serviceType, domain: "local.", interface: nil)
            }
            defer { phone.deactivate() }
            phone.activate()
            try phone.pair(text)
            try await wait(15) { phone.connected }
            #if MICPHONE_TEST_VOICE
            phone.startVoice()
            try await wait(10) { phone.voiceReady && mac.voiceMode && mac.audioState == .streaming }
            let silence = Data(count: AudioFrame.sampleBytes)
            #endif
            let start = uptime()
            phone.begin("main")
            #if MICPHONE_TEST_VOICE
            phone.sendAudio(silence)
            #endif
            try await wait(2) { phone.confirmedID == "main" && self.samples.values.first?.held == [63] }
            print("Bonjour + TLS, Fn down, target=\(seconds)s"); fflush(stdout)
            while uptime() - start < Double(seconds) {
                guard phone.connected, phone.confirmedID == "main", mac.activeID == "main",
                      samples.count == 1, samples.values.first?.held == [63] else { throw LinkError.malformed }
                #if MICPHONE_TEST_VOICE
                phone.sendAudio(silence)
                #endif
                try await Task.sleep(for: .milliseconds(10))
            }
            let lift = uptime()
            #if MICPHONE_TEST_VOICE
            // Intentionally withhold the audio marker until AppKit observes Fn up.
            guard let finishAudio = phone.endVoice() else { throw LinkError.malformed }
            #else
            phone.end("main")
            #endif
            try await wait(2) { self.completed.count == 1 && phone.pendingID == nil }
            #if MICPHONE_TEST_VOICE
            finishAudio(nil)
            guard let releasedAt, phone.voiceReady, mac.voiceMode else { throw LinkError.malformed }
            let delay = releasedAt - lift
            print("voice Fn up before audio marker: \(String(format: "%.2f", delay * 1000)) ms")
            guard (0..<0.06).contains(delay) else { throw LinkError.malformed }
            phone.stopAudio()
            try await wait(5) { !mac.voiceMode && mac.audioState == .idle }
            #endif
            let held = lift - start
            guard abs(completed[0] - held) < 0.1, samples.values.first?.passed == true,
                  mac.activeID == nil, sender.held.isEmpty else { throw LinkError.malformed }
            print("PASS client=\(String(format: "%.3f", held))s")
        }
    }
}
