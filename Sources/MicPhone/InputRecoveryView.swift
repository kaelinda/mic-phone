import AppKit
import MicPhoneLink
import SwiftUI

extension InputRecovery {
    var isWarning: Bool {
        if case .restored = self { return false }
        return true
    }

    var needsSystemInput: Bool {
        if case .needsInput = self { return true }
        return false
    }

    var title: String {
        switch self {
        case .needsInput(let target): target?.failed == true ? "麦克风未能切换" : "系统麦克风没有声音"
        case .appUsingMicPhone: "有应用仍在使用 Mic Phone"
        case .restored(let name): "系统麦克风已切换到 \(name)"
        }
    }
}

/// A non-activating panel keeps the meeting or text editor in focus. Once dismissed,
/// a change in the list of available devices only updates the inline controls.
@MainActor
final class InputReminder {
    private let panel = FloatingControls.tip()
    private var timer: Task<Void, Never>?
    private var warned = false

    func update(_ recovery: InputRecovery?, remote: MacRemote, routing: InputRouting, suspended: Bool,
                shouldPresent: @escaping @MainActor () -> Bool) {
        if suspended || recovery?.isWarning != true {
            // A pending alert may be shown after wake. Never replay an alert already seen.
            if recovery?.isWarning != true { warned = false }
            hide()
            return
        }
        guard !warned, timer == nil else { return }
        timer = Task { [weak self] in
            // Skip brief interruptions, including a reconnect during wake.
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.warned = true
            guard shouldPresent() else { return }
            routing.refresh()
            guard !Task.isCancelled, routing.recovery?.isWarning == true else { return }
            let view = InputRecoveryView(remote: remote, routing: routing, dismiss: { [weak self] in
                self?.dismiss()
            })
            .frame(width: 352)
            self.panel.present(view, top: 16)
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self.dismiss()
        }
    }

    func dismiss() {
        if timer != nil { warned = true }
        hide()
    }

    private func hide() {
        timer?.cancel()
        timer = nil
        panel.hideTip()
    }
}

struct SoundSettings: View {
    var dismiss: (() -> Void)?

    var body: some View {
        Button("声音设置…") {
            let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension?input")!
            if NSWorkspace.shared.open(url) { dismiss?() }
        }
        .buttonStyle(.accentLink).fixedSize()
    }
}

/// The same action and explanation are available after the temporary reminder closes.
struct InputRecoveryView: View {
    @ObservedObject var remote: MacRemote
    @ObservedObject var routing: InputRouting
    var dismiss: (() -> Void)?

    var body: some View {
        if let recovery = routing.recovery {
            if recovery.isWarning {
                warning(recovery)
            } else {
                Label {
                    Text(recovery.title).lineLimit(1).truncationMode(.middle).help(recovery.title)
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                .font(.callout.weight(.medium))
            }
        }
    }

    private func warning(_ recovery: InputRecovery) -> some View {
        HStack(alignment: .top, spacing: 10) {
            DesktopIcon("mic.slash.fill")
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(recovery.title).font(.system(size: 14, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if let dismiss {
                        Button(action: dismiss) {
                            Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                                .frame(width: 20, height: 20).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel("关闭提醒").help("关闭提醒，稍后可从菜单栏处理")
                    }
                }
                Text(explanation(for: recovery)).font(.callout)
                    .foregroundStyle(.primary.opacity(0.75)).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                if case .needsInput(let target) = recovery {
                    HStack(spacing: 12) {
                        if let target {
                            let title = target.failed ? "重试切换到 \(target.name)" :
                                (target.isOriginal ? "切回 \(target.name)" : "使用内置麦克风")
                            Button { routing.choose(target) } label: {
                                Text(title).lineLimit(1).truncationMode(.middle)
                            }
                            .buttonStyle(.borderedProminent).tint(orange)
                            .help("将系统麦克风切换到 \(target.name)")
                        }
                        SoundSettings(dismiss: dismiss)
                    }
                    .padding(.top, 5)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(orange.opacity(dismiss == nil ? 0.065 : 0), in: RoundedRectangle(cornerRadius: 14))
    }

    private func explanation(for recovery: InputRecovery) -> String {
        let status = remote.connected ? "iPhone 未在传音" : "iPhone 未连接"
        switch recovery {
        case .appUsingMicPhone:
            return "\(status)。请在该应用的麦克风设置中选择「系统默认」。"
        case .needsInput(let target):
            if target?.failed == true {
                return "Mac 仍在使用 Mic Phone。请重试，或在声音设置中手动选择麦克风。"
            }
            if target == nil {
                return "\(status)，Mac 仍在使用 Mic Phone。请接入麦克风，或在声音设置中选择其他设备。"
            }
            if routing.restoreName != nil && !routing.canRestore {
                return "\(status)，原麦克风也已断开。Mac 仍在使用 Mic Phone。"
            }
            return "\(status)，系统输入仍是 Mic Phone。"
        case .restored:
            return ""
        }
    }
}
