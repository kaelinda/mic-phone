// Compile with Sources/MicPhoneCore/*.swift. The helper only posts when its own
// parent holds focus. The parent checks the OS-assigned PID of every arrival.
import AppKit

@main
@MainActor
final class CrossCheck: NSObject, NSApplicationDelegate {
    private static let suite: [CGKeyCode] = [63, 61, 40]
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 430, height: 110),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let child = Process()
    private var received: [String] = []
    private var downTime: TimeInterval?
    private var durations: [Double] = []

    static func main() {
        if CommandLine.arguments.dropFirst().first == "--child" {
            let parent = getppid()
            guard let caller = NSRunningApplication(processIdentifier: parent),
                  caller.executableURL?.standardizedFileURL == Bundle.main.executableURL?.standardizedFileURL
            else { exit(2) }
            let sender = KeySender()
            for code in suite {
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == parent,
                      CGEventSource.flagsState(.hidSystemState).intersection(
                        [.maskAlternate, .maskCommand, .maskControl, .maskShift, .maskSecondaryFn]
                      ).isEmpty else { exit(2) }
                do {
                    try sender.press([code])
                    let deadline = ProcessInfo.processInfo.systemUptime + 1
                    while ProcessInfo.processInfo.systemUptime < deadline {
                        let remaining = deadline - ProcessInfo.processInfo.systemUptime
                        Thread.sleep(forTimeInterval: max(0, min(0.05, remaining)))
                        if NSWorkspace.shared.frontmostApplication?.processIdentifier != parent {
                            try sender.release()
                            exit(2)
                        }
                    }
                    try sender.release()
                } catch { try? sender.release(); print(error); exit(2) }
                Thread.sleep(forTimeInterval: 0.15)
            }
            exit(0)
        }
        let app = NSApplication.shared
        let delegate = CrossCheck()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.title = "Mic Phone · 跨进程验证（切出可中断）"
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { e in
            guard let raw = e.cgEvent, self.child.processIdentifier > 0,
                  raw.getIntegerValueField(.eventSourceUnixProcessID) == Int64(self.child.processIdentifier),
                  let down = EventDecoder.isDown(type: raw.type, code: e.keyCode, flags: raw.flags)
            else { return e }
            let time = ProcessInfo.processInfo.systemUptime
            if down { self.downTime = time }
            else if let began = self.downTime { self.durations.append(time - began); self.downTime = nil }
            self.received.append("\(e.keyCode)\(down ? "↓" : "↑")")
            return nil
        }
        Task {
            for _ in 0..<40 {
                if NSApp.isActive && window.isKeyWindow { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard NSApp.isActive, window.isKeyWindow else { exit(2) }
            child.executableURL = Bundle.main.executableURL
            child.arguments = ["--child"]
            do { try child.run() } catch { print(error); exit(2) }
            while child.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            let expected = Self.suite.flatMap { ["\($0)↓", "\($0)↑"] }
            let ok = child.terminationStatus == 0 && received == expected && durations.count == Self.suite.count &&
                durations.allSatisfy { abs($0 - 1) <= 0.05 }
            print("child=\(child.processIdentifier) receiver=\(getpid()) events=\(received) duration=\(durations) passed=\(ok)")
            exit(ok ? 0 : 1)
        }
    }
}
