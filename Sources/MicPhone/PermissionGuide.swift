import MicPhoneLink
import SwiftUI

private struct GuideTitle: View {
    let symbol: String
    let title: String
    let purpose: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            DesktopIcon(symbol)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 19, weight: .semibold))
                Text(purpose).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .lineSpacing(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct NetworkPermissionStep: View {
    @ObservedObject var remote: MacRemote
    @ObservedObject var lab: KeyboardLab
    let pairing: Bool
    let start: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GuideTitle(symbol: "wifi", title: "让 iPhone 找到这台 Mac",
                       purpose: "Mic Phone 通过本地网络连接两台设备。请将它们接入同一局域网。")
            if remote.localNetworkDenied {
                PermissionInstructions(pane: .network, lab: lab, network: remote, pairing: pairing)
            } else if remote.listenerActive {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在等待局域网…").foregroundStyle(.secondary)
                }
                if let message = remote.message { Text(message).foregroundStyle(accentText) }
            } else {
                if #available(macOS 15, *) {
                    Label("如果 Mac 询问是否允许访问本地网络，请选择「允许」。", systemImage: "lock.open")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let message = remote.message { Text(message).foregroundStyle(accentText) }
                Button(pairing ? "继续并显示配对码" : "启用本地网络", action: start)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

private struct KeyboardPermissionStep: View {
    @ObservedObject var lab: KeyboardLab

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GuideTitle(symbol: "keyboard", title: "让 iPhone 触发 Mac 快捷键",
                       purpose: "按下手机按钮时，Mic Phone 会向当前应用发送你设置的按键。仅用无线麦克风时可跳过。")
            PermissionInstructions(pane: .keyboard, lab: lab)
        }
    }
}

/// The shortcut editor and the local key tester also work without a paired phone.
struct KeyboardPermissionControl: View {
    @ObservedObject var lab: KeyboardLab
    @EnvironmentObject private var assistant: PermissionAssistant

    var body: some View {
        if lab.granted {
            Label("发键已授权", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.secondary, .green)
        } else {
            Button("设置按键权限", action: assistant.keyboard).buttonStyle(.borderedProminent)
            Button("重新检查", action: lab.refresh)
        }
    }
}

struct MacPermissionGuide: View {
    @ObservedObject var remote: MacRemote
    @ObservedObject var lab: KeyboardLab
    @Binding var preferredMode: SetupMode
    let resume: () -> Void
    let showPairing: () -> Void
    let editShortcut: () -> Void
    let close: () -> Void

    private var canChoose: Bool { remote.phoneSetup == nil && remote.audioState == .idle }
    private var mode: SetupMode { canChoose ? preferredMode : remote.desktopMode }
    private var plan: MacPermissionPlan {
        MacPermissionPlan(mode: mode, network: remote.connected || remote.listening,
                          keyboard: lab.granted, driver: remote.audioAvailable)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Mac 权限引导").font(.title2.bold())
                Spacer()
                if canChoose {
                    Picker("用途", selection: $preferredMode) {
                        ForEach(SetupMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
                    }
                    .fixedSize().help("选择要准备的用途。实际模式由 iPhone 决定。")
                } else {
                    Text(mode.title).foregroundStyle(.secondary)
                }
            }
            progress
            content.frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            HStack {
                if plan.next == nil {
                    if !remote.paired {
                        Button("显示配对码", action: showPairing).buttonStyle(.borderedProminent)
                    } else if mode.needsKeys && remote.desktopPreset == nil {
                        Button("设置快捷键", action: editShortcut).buttonStyle(.borderedProminent)
                    }
                }
                Spacer()
                Button(plan.next == nil ? "完成" : "稍后再说", action: close)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24).frame(width: 520).fixedSize(horizontal: false, vertical: true).tint(orange)
        .onAppear {
            lab.checkPermission()
            if mode.needsAudio { remote.recheckMicrophone() }
        }
    }

    private var progress: some View {
        HStack(spacing: 9) {
            ForEach(plan.steps, id: \.self) { step in
                if step != .network {
                    Rectangle().fill(.primary.opacity(0.15)).frame(height: 1)
                }
                let done = plan.complete(step)
                let current = step == plan.next
                HStack(spacing: 6) {
                    Image(systemName: done ? "checkmark.circle.fill" : current ? "arrow.right.circle.fill" : "circle")
                        .foregroundStyle(done ? Color.green : current ? orange : .secondary)
                        .accessibilityLabel(done ? "已通过" : current ? "当前步骤" : "待完成")
                    Text(step.rawValue).fontWeight(current ? .semibold : .regular)
                        .foregroundStyle(current ? Color.primary : .secondary)
                }
                .fixedSize().accessibilityElement(children: .combine)
            }
        }
        .padding(13).background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 13))
    }

    @ViewBuilder private var content: some View {
        switch plan.next {
        case .network:
            NetworkPermissionStep(remote: remote, lab: lab, pairing: false, start: resume)
        case .keyboard:
            KeyboardPermissionStep(lab: lab)
        case .driver:
            VStack(alignment: .leading, spacing: 14) {
                GuideTitle(symbol: "mic", title: "让 Mac 接收 iPhone 的声音",
                           purpose: "安装虚拟麦克风后，会议软件和输入法就能选择 Mic Phone。")
                DriverSetup(log: remote.diagnostics, recheck: remote.recheckMicrophone)
            }
        case nil:
            VStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 42)).foregroundStyle(.green)
                Text("Mac 权限检查通过").font(.system(size: 21, weight: .semibold))
                Text(nextAction).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 26)
        }
    }

    private var nextAction: String {
        if !remote.paired { return "打开 iPhone 上的 Mic Phone，扫描这台 Mac 的配对码。" }
        if mode.needsKeys && remote.desktopPreset == nil { return "接下来，给手机主按钮设置一个快捷键。" }
        if !remote.connected { return "打开 iPhone 上的 Mic Phone，等待连接。" }
        if mode.needsAudio && remote.phoneSetup?.microphone == .denied {
            return "请在 iPhone 的「设置 → App → Mic Phone」里打开麦克风。"
        }
        if mode == .keyboard { return "回到设备概览，用 iPhone 试按一次。" }
        if remote.audioState == .streaming { return "回到设备概览，试说一句。" }
        return mode == .voice ? "在 iPhone 上点「启用语音输入」。" : "在 iPhone 上点「开始收音」。"
    }
}
