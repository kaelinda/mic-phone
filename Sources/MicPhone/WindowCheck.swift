#if DEBUG
import AppKit
import MicPhoneCore

extension AppDelegate {
    /// Exercise the native views, post only while our receiver has focus and
    /// never overwrite the user's saved shortcut or capture other windows.
    func runCheck() {
        Task {
            do {
                for _ in 0..<40 {
                    if lab.localFocus { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                lab.refresh()
                guard lab.localFocus && lab.granted && !lab.allowExternal else {
                    print("No focused receiver or no PostEvent permission")
                    exit(2)
                }
                lab.select([61], persist: false)
                try await Task.sleep(for: .milliseconds(300))
                lab.press(timed: true, testFn: true)
                try await Task.sleep(for: .milliseconds(450))
                try snapshot(panel, "panel")
                try await Task.sleep(for: .milliseconds(950))
                try snapshot(receiver, "receiver")
                check("定时 Fn", duration: 1, keys: [63])

                // Send mouse events through our own panel, with the release outside the button.
                mouse(.leftMouseDown)
                try await Task.sleep(for: .milliseconds(400))
                mouse(.leftMouseUp, outside: true)
                try await Task.sleep(for: .milliseconds(300))
                check("按住滑出", duration: 0.4, keys: [61])

                lab.toggleMode = true
                mouse(.leftMouseDown)
                mouse(.leftMouseUp)
                try await Task.sleep(for: .milliseconds(400))
                mouse(.leftMouseDown)
                mouse(.leftMouseUp)
                try await Task.sleep(for: .milliseconds(300))
                check("点击开关", duration: 0.4, keys: [61])

                lab.press(timed: true)
                try await Task.sleep(for: .milliseconds(300))
                lab.cancel()
                lab.cancel()
                try await Task.sleep(for: .milliseconds(850))
                check("提前释放与重复取消", duration: 0.3, keys: [61])
                exit(0)
            } catch {
                cancel()
                print(error)
                exit(1)
            }
        }
    }

    private func check(_ name: String, duration: Double, keys: [CGKeyCode]) {
        let elapsed = lab.observation.duration ?? -1
        let success = lab.observation.passed && !lab.busy && lab.sender.held.isEmpty
            && abs(elapsed - duration) < 0.05 && lab.runTitle == KeyMap.title(keys)
            && lab.sender.tag != 0 && lab.arrivals.count == keys.count * 2 && lab.localFocus
        print("\(name) pass=\(success) received=\(lab.runTitle) elapsed=\(elapsed)")
        if !success { cancel(); exit(1) }
    }

    private func mouse(_ type: NSEvent.EventType, outside: Bool = false) {
        func button(_ view: NSView) -> NSView? {
            if view.identifier?.rawValue == "MicPhoneHoldButton" { return view }
            return view.subviews.compactMap(button).first
        }
        guard let parent = panel.contentView, let surface = button(parent) else { cancel(); exit(1) }
        let p = surface.convert(NSPoint(x: outside ? -10 : surface.bounds.midX, y: surface.bounds.midY), to: nil)
        let event = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
                                     timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                                     clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
        panel.sendEvent(event)
    }

    private func snapshot(_ window: NSWindow, _ name: String) throws {
        guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let dir = URL(fileURLWithPath: "build/checks", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try bitmap.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
    }
}
#endif
