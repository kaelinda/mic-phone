import AppKit
import MicPhoneLink
import SwiftUI

enum PrivacyPane: String {
    case keyboard = "Privacy_Accessibility"
    case network = "Privacy_LocalNetwork"

    var title: String {
        if self == .network { return "本地网络" }
        if #available(macOS 27, *) { return "设备控制和数据访问" }
        return "辅助功能"
    }

    var url: URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?" + rawValue)!
    }
}

/// Pick a margin beside Settings on its own display. On narrow screens the
/// sidebar is a better place to overlap than the switches on the right.
struct SettingsPlacement {
    let origin: CGPoint
    let settingsOnLeft: Bool

    init(settings: CGRect, screen: CGRect, size: CGSize) {
        let gap: CGFloat = 12
        let right = settings.maxX + gap
        let left = settings.minX - size.width - gap
        settingsOnLeft = right + size.width <= screen.maxX - gap
        let x = settingsOnLeft ? right : max(screen.minX + gap, left)
        let y = min(screen.maxY - gap, settings.maxY - 52) - size.height
        origin = CGPoint(x: min(x, screen.maxX - size.width - gap), y: max(screen.minY + gap, y))
    }

    // Window bounds only. No screen capture, window titles or Accessibility access.
    @MainActor static func current(size: CGSize) -> SettingsPlacement? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == "com.apple.systempreferences",
              let top = NSScreen.screens.first?.frame.maxY,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                        kCGNullWindowID) as? [[String: Any]] else { return nil }
        for window in windows {
            guard window[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier,
                  window[kCGWindowLayer as String] as? Int == 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  var frame = CGRect(dictionaryRepresentation: bounds), frame.width >= 440, frame.height >= 300 else { continue }
            frame.origin.y = top - frame.maxY
            let center = CGPoint(x: frame.midX, y: frame.midY)
            guard let display = NSScreen.screens.first(where: { $0.frame.contains(center) }) else { continue }
            return SettingsPlacement(settings: frame, screen: display.visibleFrame, size: size)
        }
        return nil
    }
}

/// One companion across the main window, editor and key tester. It outlives
/// the requesting view, which can disappear as soon as a permission changes.
@MainActor
final class PermissionAssistant: ObservableObject {
    @Published private(set) var pane: PrivacyPane?
    @Published private(set) var settingsOnLeft = true
    @Published private(set) var approved = false
    @Published private(set) var message: String?
    @Published private(set) var connectionHelp: String?
    private let lab: KeyboardLab
    private weak var remote: MacRemote?
    private var pairing = false
    private var panel: FloatingControls?
    private var placedAt: CGPoint?
    private var monitor: Task<Void, Never>?
    private var networkCheck: ContinuousClock.Instant?

    init(lab: KeyboardLab) { self.lab = lab }

    func keyboard() {
        guard !lab.suspended else { return }
        lab.requestPermission()
        if !lab.granted { present(.keyboard) }
    }

    func network(_ remote: MacRemote, pairing: Bool) {
        guard !lab.suspended, remote.localNetworkDenied else { return }
        present(.network, remote: remote, pairing: pairing)
    }

    private func present(_ pane: PrivacyPane, remote: MacRemote? = nil, pairing: Bool = false) {
        close()
        self.remote = remote
        self.pairing = pairing
        self.pane = pane
        openSettings()
        let window = FloatingControls.tip()
        window.isMovableByWindowBackground = true
        panel = window
        window.present(PermissionHint(pane: pane, assistant: self), top: 84)
        placedAt = window.topLeft
        position()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if self.ready {
                    self.approved = true
                    do { try await Task.sleep(for: .milliseconds(1300)) } catch { return }
                    self.close()
                    return
                }
                if let remote = self.remote { self.checkConnection(remote) }
                self.position()
            }
        }
    }

    func openSettings() {
        guard let pane else { return }
        message = NSWorkspace.shared.open(pane.url) ? nil : "请手动打开「系统设置 → 隐私与安全性」。"
    }

    private var ready: Bool {
        switch pane {
        case .keyboard:
            lab.checkPermission()
            return lab.granted
        case .network:
            return remote?.listening == true || remote?.connected == true
        case nil: return false
        }
    }

    private func position() {
        // Once the user moves the panel, leave it where they put it.
        guard let panel, placedAt == panel.topLeft,
              let placement = SettingsPlacement.current(size: panel.frame.size) else { return }
        if settingsOnLeft != placement.settingsOnLeft { settingsOnLeft = placement.settingsOnLeft }
        if panel.frame.origin != placement.origin { panel.setFrameOrigin(placement.origin) }
        placedAt = panel.topLeft
    }

    func check() {
        guard !ready else { approved = true; return }
        if pane == .network {
            networkCheck = .now
            remote?.retryLocalNetwork(pairing: pairing)
            message = "正在重新检查本地网络…"
        } else {
            message = "还没检测到权限。请检查开关，按系统提示确认。"
        }
    }

    // A listener can go from permission denied to waiting for a network.
    // Don't keep sending the user back to the privacy switch in that case.
    private func checkConnection(_ remote: MacRemote) {
        if remote.localNetworkDenied {
            guard networkCheck != nil || connectionHelp != nil else { return }
            networkCheck = nil
            connectionHelp = nil
            message = "仍无法访问本地网络，请确认已打开开关。"
        } else if connectionHelp == nil {
            let delayed = networkCheck.map { $0.duration(to: .now) >= .seconds(4) } ?? false
            guard !remote.listenerActive || remote.message != nil || delayed else { return }
            message = nil
            connectionHelp = remote.listenerActive
                ? "请检查 Mac 是否已接入局域网。网络恢复后会自动继续。"
                : "请返回 Mic Phone 查看连接状态，重新启动连接。"
        }
    }

    func returned() {
        guard let pane else { return }
        if pane == .network { remote?.retryLocalNetwork(pairing: pairing) }
        else { lab.checkPermission() }
        close()
    }

    func foregroundChanged() {
        guard panel != nil, let app = NSWorkspace.shared.frontmostApplication,
              app.activationPolicy == .regular, app != NSRunningApplication.current,
              app.bundleIdentifier != "com.apple.systempreferences" else { return }
        close()
    }

    func close() {
        monitor?.cancel()
        monitor = nil
        panel?.hideTip()
        panel = nil
        placedAt = nil
        networkCheck = nil
        connectionHelp = nil
        remote = nil
        pane = nil
        approved = false
        message = nil
    }
}

private extension FloatingControls {
    var topLeft: CGPoint { CGPoint(x: frame.minX, y: frame.maxY) }
}
