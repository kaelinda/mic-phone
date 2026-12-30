import AppKit
import MicPhoneCore

struct Plan {
    static let smoke: [[CGKeyCode]] = [[61], [40], [61, 40], [58], [56], [60], [59], [62], [55], [54]]
    let tests: [[CGKeyCode]]
    let seconds: TimeInterval
    let targeted: Bool

    init?(_ arguments: [String]) {
        var args = arguments
        targeted = args.contains("--targeted")
        if let index = args.firstIndex(of: "--targeted") { args.remove(at: index) }
        if args == ["--smoke"] || args == ["--fn"] {
            tests = args == ["--fn"] ? [[63]] : Self.smoke
            seconds = 1
        } else {
            guard (args.count == 2 || args.count == 4), args[0] == "--hold",
                  let duration = TimeInterval(args[1]), (0.2...3600).contains(duration) else { return nil }
            var keys: [CGKeyCode] = [61]
            if args.count == 4 {
                guard args[2] == "--codes",
                      let match = (Self.smoke + [[63]]).first(where: { $0.map(String.init).joined(separator: ",") == args[3] })
                else { return nil }
                keys = match
            }
            tests = [keys]
            seconds = duration
        }
    }
}

@MainActor
private final class Probe: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let plan: Plan
    let sender: KeySender
    let label = NSTextField(labelWithString: "正在等待接收窗口获得焦点…")
    var window: NSWindow?
    var signals: [DispatchSourceSignal] = []
    var observation = KeyObservation(expected: [])
    var trace: [String] = []
    var running = false

    init(plan: Plan) {
        self.plan = plan
        sender = KeySender(targetPID: plan.targeted ? getpid() : nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        for number in [SIGINT, SIGTERM, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { self.abort("收到中止信号") }
            source.resume()
            signals.append(source)
        }
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
            guard self.sender.tag != 0, let raw = event.cgEvent,
                  raw.getIntegerValueField(.eventSourceUserData) == self.sender.tag
            else {
                if self.running && !self.plan.targeted { self.abort("检测到其他键盘操作") }
                return event
            }
            let key = event.keyCode
            if let down = EventDecoder.isDown(type: raw.type, code: key, flags: raw.flags) {
                let repeatKey = raw.getIntegerValueField(.keyboardEventAutorepeat) != 0
                self.observation.receive(code: key, down: down, at: self.now, isRepeat: repeatKey)
                self.trace.append("\(key)\(down ? "↓" : "↑")\(repeatKey ? "*" : "")")
            } else {
                self.trace.append("\(key)?")
            }
            return nil
        }

        if !plan.targeted {
            let receiver = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 100),
                                    styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window = receiver
            receiver.delegate = self
            receiver.title = "Mic Phone · 按键接收测试（关闭或切出即停止）"
            label.font = .systemFont(ofSize: 18, weight: .medium)
            label.alignment = .center
            label.frame = NSRect(x: 0, y: 35, width: 440, height: 30)
            receiver.contentView?.addSubview(label)
            receiver.center()
            receiver.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        Task { await run() }
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var focused: Bool {
        NSApp.isActive && window?.isKeyWindow == true &&
            NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
    }

    func windowDidResignKey(_ notification: Notification) {
        if running { abort("接收窗口失去焦点") }
    }

    func windowWillClose(_ notification: Notification) { abort("接收窗口已关闭") }
    func applicationWillTerminate(_ notification: Notification) { abort("测试中止") }

    private func abort(_ reason: String) -> Never {
        do { try sender.release() } catch { print("释放失败：\(error)") }
        print("ABORT \(reason)")
        exit(2)
    }

    private static func isHeld(_ code: CGKeyCode, flags: CGEventFlags) -> Bool {
        if KeyMap.modifier(code) != nil {
            return KeyMap.isModifierDown(code, flags: flags)
        }
        return CGEventSource.keyState(.combinedSessionState, key: code)
    }

    private func run() async {
        print("mode=\(plan.targeted ? "postToPid" : "cgSessionEventTap") hold=\(plan.seconds)s")
        if !plan.targeted {
            let deadline = now + 4
            while !focused && now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            guard focused else { abort("未能获得前台焦点，未发键") }
        }
        running = true
        var successes = 0
        for keys in plan.tests {
            if !plan.targeted {
                let physical = CGEventSource.flagsState(.hidSystemState)
                guard focused, physical.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]).isEmpty,
                      !keys.contains(where: { CGEventSource.keyState(.hidSystemState, key: $0) })
                else { abort("未独占焦点或检测到实体按键") }
            }
            label.stringValue = "\(KeyMap.title(keys))  ·  保持 \(plan.seconds) 秒"
            observation = KeyObservation(expected: keys)
            trace = []
            do {
                try sender.press(keys)
                let deadline = now + plan.seconds
                var samples = 0, observed = 0, system = 0, rawKeys = 0
                while now < deadline {
                    try await Task.sleep(for: .seconds(max(0, min(0.1, deadline - now))))
                    if !plan.targeted && !focused { abort("接收窗口失去焦点") }
                    samples += 1
                    if observation.held == keys { observed += 1 }
                    let flags = CGEventSource.flagsState(.combinedSessionState)
                    if samples == 1 { print("sessionFlags=0x" + String(flags.rawValue, radix: 16)) }
                    if keys.allSatisfy({ Self.isHeld($0, flags: flags) }) { system += 1 }
                    if keys.allSatisfy({ CGEventSource.keyState(.combinedSessionState, key: $0) }) { rawKeys += 1 }
                }
                try sender.release()
                try await Task.sleep(for: .milliseconds(150))
                let elapsed = observation.duration ?? -1
                let after = CGEventSource.flagsState(.combinedSessionState)
                let released = keys.allSatisfy { !Self.isHeld($0, flags: after) }
                let ok = observation.passed && observed == samples && samples > 0 &&
                    (plan.targeted || (system == samples && released)) &&
                    abs(elapsed - plan.seconds) <= 0.05 && trace.count == 2 * keys.count
                if ok { successes += 1 }
                print("\(ok ? "PASS" : "FAIL") \(KeyMap.title(keys)) events=\(trace.joined(separator: ",")) " +
                      "duration=\(String(format: "%.3f", elapsed))s receivedHeld=\(observed)/\(samples) " +
                      "sessionHeld=\(system)/\(samples) rawKeyState=\(rawKeys) sessionReleased=\(released) \(observation.issue ?? "")")
                fflush(stdout)
                if !plan.targeted && !released { abort("会话仍报告按键按下，已停止后续测试") }
            } catch {
                abort(error.localizedDescription)
            }
        }
        print("RESULT \(successes)/\(plan.tests.count)")
        exit(successes == plan.tests.count ? 0 : 1)
    }
}

guard let plan = Plan(Array(CommandLine.arguments.dropFirst())) else {
    print("MicPhoneProbe [--targeted] (--smoke | --fn | --hold SECONDS [--codes 63|61|61,40])")
    exit(CommandLine.arguments.count == 1 ? 0 : 2)
}
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let probe = Probe(plan: plan)
    app.setActivationPolicy(plan.targeted ? .accessory : .regular)
    app.delegate = probe
    withExtendedLifetime(probe) { app.run() }
}
