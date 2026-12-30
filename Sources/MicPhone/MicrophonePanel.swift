import AppKit
import MicPhoneLink
import MicPhoneNetwork
import SwiftUI

private extension MacRemote {
    var captureStatus: String {
        if !connected { return "未连接" }
        if audioState == .connecting { return "正在连接" }
        if audioStarted != nil { return "正在收音" }
        if audioState == .streaming { return "待机" }
        if !desktopMode.needsAudio { return "仅发送按键" }
        if !audioAvailable { return "等待虚拟麦克风" }
        if phoneSetup?.microphone == .denied { return "麦克风未授权" }
        return audioError == nil ? "尚未启用" : "收音中断"
    }
}

private struct RestoreInput: View {
    @ObservedObject var routing: InputRouting

    var body: some View {
        if routing.recovery == nil, let original = routing.restoreName {
            HStack {
                Text("原输入").foregroundStyle(.secondary).fixedSize()
                Text(original).lineLimit(1).truncationMode(.middle).help(original)
                Spacer(minLength: 4)
                Button("恢复原输入") { routing.restore() }
                    .disabled(!routing.canRestore)
            }
        }
    }
}

private struct InputNotice: View {
    @ObservedObject var remote: MacRemote
    @ObservedObject var routing: InputRouting

    var body: some View {
        if remote.audioAvailable, let error = remote.audioError {
            Label(error, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
        if routing.recovery == nil, let notice = routing.notice {
            Label(notice, systemImage: "info.circle")
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct MicrophonePanel: View {
    @ObservedObject var remote: MacRemote
    @ObservedObject var routing: InputRouting
    let navigate: (DesktopPage) -> Void

    private var guidance: String {
        if routing.isChanging || routing.isRetrying { return "正在切换麦克风…" }
        if !remote.connected { return "等待 iPhone 连接。" }
        if !remote.desktopMode.needsAudio && remote.audioState == .idle { return "键盘遥控只发送按键，不传输声音。" }
        if !remote.audioAvailable { return "请检查 Mac 上的 Mic Phone 虚拟麦克风。" }
        if remote.audioState == .streaming {
            if !routing.currentIsMicPhone { return "请在声音设置或输入法中选择 Mic Phone。" }
            if remote.voiceMode && remote.audioStarted == nil { return "语音输入待机时保持静音，按下手机主按钮后收音。" }
            return "正在接收 iPhone 的声音。"
        }
        if remote.audioState == .connecting { return "正在建立音频连接…" }
        if remote.phoneSetup?.microphone == .denied { return "请在 iPhone 设置中允许 Mic Phone 使用麦克风。" }
        return remote.desktopMode == .wireless ? "请在 iPhone 上点「开始收音」。" : "请在 iPhone 上启用语音输入。"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("麦克风").font(.system(size: 19, weight: .semibold))
                Spacer()
                Button("设备概览") { navigate(.overview) }
            }
            .frame(height: 64)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    DesktopHero(title: routing.currentName, subtitle: guidance, active: remote.audioStarted != nil) {
                        Label("当前系统输入", systemImage: "mic")
                    } actions: {
                        if routing.recovery?.needsSystemInput != true { SoundSettings() }
                        if remote.audioState != .idle {
                            Button(remote.voiceMode ? "退出语音输入" : "停止收音") { remote.stopAudio() }
                        }
                    }
                    .help(routing.currentName)

                    InputRecoveryView(remote: remote, routing: routing)
                    InputNotice(remote: remote, routing: routing).font(.callout)
                    RestoreInput(routing: routing)
                    Text("输入设备").font(.system(size: 15, weight: .semibold))
                    devices
                    Text("输入电平").font(.system(size: 15, weight: .semibold))
                    HStack(spacing: 12) {
                        DesktopMeter(level: remote.audioLevel)
                        Text(levelLabel).foregroundStyle(.secondary)
                        Spacer()
                        if let start = remote.audioStarted {
                            Text(start, style: .timer).monospacedDigit().fixedSize()
                        }
                        Button("查看日志") { navigate(.diagnostics) }.buttonStyle(.accentLink)
                    }
                    .padding(.horizontal, 14).frame(minHeight: 42)
                    .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
                }
                .padding(1)
            }
        }
    }

    private var levelLabel: String {
        guard remote.audioStarted != nil else { return "等待声音" }
        switch remote.trial?.reception {
        case .silent: return "已收到音频，当前为静音"
        case .signal: return "已收到声音"
        default: return "正在收音"
        }
    }

    private var devices: some View {
        VStack(spacing: 0) {
            HStack(spacing: 11) {
                DesktopIcon("arrow.triangle.2.circlepath", color: orange)
                Toggle(isOn: $routing.enabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动切换麦克风")
                        Text(routing.enabled ? "停止使用后恢复原输入，手动切换时保留你的选择。" : "请在需要收音的应用中选择 Mic Phone。")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
            }
            .padding(.vertical, 11)
            Divider()
            Button { navigate(.diagnostics) } label: {
                HStack(spacing: 11) {
                    DesktopIcon("mic", color: orange)
                    Text("虚拟麦克风")
                    Spacer()
                    Text(remote.audioAvailable ? "可用" : "不可用")
                        .foregroundStyle(remote.audioAvailable ? Color.green : orange)
                    chevron
                }
                .frame(minHeight: 52).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("查看驱动和音频设备的检测结果")
            if !remote.audioAvailable && remote.audioState == .idle {
                VStack(alignment: .leading, spacing: 8) {
                    DriverSetup(log: remote.diagnostics, recheck: remote.recheckMicrophone)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 12)
            }
            Divider()
            Button { navigate(.overview) } label: {
                HStack(spacing: 11) {
                    DesktopIcon("iphone", color: .green)
                    Text("iPhone 收音")
                    Spacer()
                    Text(remote.captureStatus).foregroundStyle(.secondary)
                    chevron
                }
                .frame(minHeight: 52).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .font(.system(size: 14))
        .desktopGroup()
    }
}

@MainActor private var chevron: some View {
    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
}

struct RemotePopover: View {
    @ObservedObject var remote: MacRemote
    @ObservedObject var routing: InputRouting
    @ObservedObject var lab: KeyboardLab
    let network: NetworkMonitor
    let navigate: (DesktopPage) -> Void
    let releaseAll: () -> Void
    let permissions: () -> Void
    @State private var showNetwork = false

    private var showAudio: Bool {
        remote.desktopMode.needsAudio || remote.audioState != .idle || routing.restoreName != nil || routing.recovery != nil
    }

    private var title: String {
        guard remote.connected else { return remote.status }
        if remote.desktopMode.needsKeys {
            if !lab.granted { return "按键未授权" }
            if remote.desktopPreset == nil { return "请设置主按钮" }
        }
        if remote.audioState == .connecting { return "正在连接麦克风" }
        if remote.audioState == .streaming {
            if !remote.voiceMode { return "无线麦克风收音中" }
            if remote.audioStarted != nil { return "语音输入中" }
            if routing.isChanging || routing.isRetrying { return "正在切换麦克风" }
            return routing.currentIsMicPhone ? "语音输入就绪" : "语音通道已连接"
        }
        if remote.desktopMode == .keyboard { return "键盘遥控就绪" }
        if !remote.audioAvailable { return "虚拟麦克风不可用" }
        return remote.captureStatus
    }

    var body: some View {
        if showNetwork {
            NetworkPanel(monitor: network, back: { showNetwork = false })
                .padding(16).frame(width: 382, height: 546)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Brand()
                    Text("Mic Phone").font(.title2.bold())
                    Spacer()
                    Button { navigate(.overview) } label: {
                        Image(systemName: "gearshape").font(.title3)
                    }
                    .buttonStyle(.plain).help("打开设备概览").accessibilityLabel("打开设备概览")
                }
                if routing.recovery?.isWarning != true || remote.connected || hasKeyStatus {
                    summary
                }
                InputRecoveryView(remote: remote, routing: routing)
                if remote.localNetworkDenied || (remote.connected && remote.desktopMode.needsKeys && !lab.granted) {
                    Button("打开权限引导", action: permissions).buttonStyle(.borderedProminent)
                }
                shortcuts
                if showAudio {
                    Toggle(isOn: $routing.enabled) {
                        Text("自动切换麦克风").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.switch).controlSize(.small)
                    .help("收音就绪后切到 Mic Phone，停止使用时恢复原输入。")
                    RestoreInput(routing: routing)
                    InputNotice(remote: remote, routing: routing).font(.callout)
                    if routing.recovery?.isWarning != true || !remote.audioAvailable || remote.audioState != .idle {
                        HStack {
                            if routing.recovery?.needsSystemInput != true { SoundSettings() }
                            Spacer()
                            if remote.audioState != .idle {
                                Button(remote.voiceMode ? "退出语音输入" : "停止收音") { remote.stopAudio() }
                            } else if !remote.audioAvailable {
                                Button("检查驱动…") { navigate(.microphone) }
                            }
                        }
                    }
                }
                Divider()
                HStack {
                    Button(remote.paired ? "设备概览" : "配对 iPhone") { navigate(.overview) }.buttonStyle(.accentLink)
                    Spacer()
                    if remote.connected {
                        Button("断开连接") { remote.disconnect() }
                    }
                    Button("退出") { NSApp.terminate(nil) }
                }
            }
            .padding(18).frame(width: 346).tint(orange)
        }
    }

    private var hasKeyStatus: Bool { lab.remoteStarted != nil || lab.holding || lab.remoteIssue != nil }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 7) {
            if remote.connected {
                HStack(spacing: 7) {
                    Circle().fill(.green).frame(width: 8, height: 8)
                    Text(remote.phoneName).lineLimit(1).truncationMode(.middle).help(remote.phoneName)
                    Text("· 已连接 · \(remote.desktopMode.title)").fixedSize()
                }
                .foregroundStyle(.secondary)
            }
            HStack {
                Text(title).font(.system(size: 20, weight: .semibold)).lineLimit(2)
                Spacer()
                if remote.audioState == .streaming { DesktopMeter(level: remote.audioLevel) }
            }
            if hasKeyStatus {
                RemoteStatus(remote: remote, lab: lab, releaseAll: releaseAll)
            }
        }
    }

    private var shortcuts: some View {
        VStack(spacing: 0) {
            if remote.desktopMode.needsKeys {
                Button { navigate(.shortcuts) } label: {
                    HStack {
                        Label(remote.desktopPreset?.title ?? "快捷键", systemImage: "keyboard").lineLimit(1)
                        Spacer()
                        if let preset = remote.desktopPreset {
                            DesktopKeyCap(label: preset.keyLabel)
                        } else {
                            Text("未设置").foregroundStyle(.secondary)
                        }
                        chevron
                    }
                    .frame(minHeight: 42).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
            }
            if showAudio {
                Button { navigate(.microphone) } label: {
                    HStack {
                        Label("系统输入", systemImage: "mic").fixedSize()
                        Spacer()
                        Text(routing.currentName).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary).help(routing.currentName)
                        chevron
                    }
                    .frame(minHeight: 42).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
            }
            NetworkShortcut(monitor: network) { showNetwork = true }.frame(minHeight: 42)
        }
        .desktopGroup()
    }
}
