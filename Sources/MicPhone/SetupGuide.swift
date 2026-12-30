import AppKit
import MicPhoneLink
import MicPhoneNetwork
import SwiftUI

struct SetupGuide: View {
    @ObservedObject var remote: MacRemote
    @ObservedObject var routing: InputRouting
    @ObservedObject var lab: KeyboardLab
    @ObservedObject var network: NetworkMonitor
    let navigate: (DesktopPage) -> Void
    let showTest: () -> Void
    @ObservedObject var navigation: DesktopNavigation
    @EnvironmentObject private var assistant: PermissionAssistant

    @AppStorage("pausedByUser") private var paused = false
    @State private var preferredMode = SetupMode.voice
    let releaseAll: () -> Void
    @State private var text = ""
    @State private var wirelessEditor = false
    @FocusState private var focused: Bool
    private enum AfterDismiss { case testInput, pair }
    @State private var afterDismiss: AfterDismiss?
    @State private var sheet: Panel?
    private enum Panel: String, Identifiable {
        case pairing = "配对 iPhone", help = "连接帮助", checks = "设备自检", permissions = "权限引导"
        var id: String { rawValue }
    }
    @State private var confirmRemoval = false

    private enum Step: String {
        case connect = "连接 iPhone"
        case permission = "允许模拟按键"
        case shortcut = "设置主按钮"
        case driver = "Mac 虚拟麦克风"
        case microphone = "允许 iPhone 收音"
        case stream = "连接音频通道"
    }

    private var mode: SetupMode {
        remote.phoneSetup == nil && remote.audioState == .idle ? preferredMode : remote.desktopMode
    }

    private var steps: [Step] {
        var result: [Step] = [.connect]
        if mode.needsKeys { result += [.permission, .shortcut] }
        if mode.needsAudio {
            result.append(.driver)
            if remote.phoneSetup != nil { result.append(.microphone) }
            result.append(.stream)
        }
        return result
    }

    private var mainButton: RemoteButton? { remote.buttons.first { $0.isMain } }

    private var audioAction: String { mode == .voice ? "启用语音输入" : "开始收音" }

    private func complete(_ step: Step) -> Bool {
        switch step {
        case .connect: return remote.connected
        case .permission: return lab.granted
        case .shortcut:
            guard let button = mainButton, !button.codes.isEmpty else { return false }
            return mode != .voice || button.trigger != .tap
        case .driver: return remote.audioAvailable
        case .microphone: return remote.phoneSetup?.microphone == .granted
        case .stream: return remote.audioState == .streaming && remote.voiceMode == (mode == .voice)
        }
    }

    private var next: Step? { steps.first { !complete($0) } }

    private var holding: Bool { lab.remoteStarted != nil }
    private var live: Bool { remote.audioStarted != nil && remote.audioState == .streaming }

    private var headline: (title: String, hint: String) {
        if holding {
            if !remote.voiceMode || remote.activeID != "main" {
                return ("按键已按下", "\(lab.remoteTitle) 正在保持，在手机上结束操作即可松开。")
            }
            return ("正在收音", "结束后，输入法会把识别结果填入当前输入框。")
        }
        switch next {
        case .connect:
            if remote.localNetworkDenied { return ("需要本地网络权限", "允许 Mic Phone 在局域网内连接你的 iPhone。") }
            if !remote.paired { return ("配对你的 iPhone", "让两台设备接入同一局域网，用手机上的 Mic Phone 扫码。") }
            if !remote.listenerActive {
                return (paused ? "连接已暂停" : "连接已停止", "已保留配对信息，无需重新扫码。")
            }
            return (remote.status, remote.listening ? "打开手机上的 Mic Phone，或在手机上点「重新连接」。" : "请确认 Mac 和 iPhone 在同一局域网内。")
        case .permission: return ("需要按键权限", "允许 Mic Phone 模拟键盘，才能在 Mac 上触发快捷键。")
        case .shortcut: return ("设置主按钮", "在 Mac 上配置快捷键，在 iPhone 上切换预设。")
        case .driver: return ("虚拟麦克风不可用", "请检查驱动和音频设备。键盘遥控仍可独立使用。")
        case .microphone: return ("需要手机麦克风权限", "请在 iPhone 上允许 Mic Phone 使用麦克风。")
        case .stream:
            if remote.audioState == .connecting || remote.phoneSetup?.armed == true {
                return ("正在连接音频", "请保持 iPhone 上的 Mic Phone 在前台。")
            }
            return (remote.audioError == nil ? "等待手机启用" : "收音已中断",
                    mode == .voice ? "在 iPhone 上启用语音输入，或按手机提示重试。" : "在 iPhone 上点「开始收音」。")
        case nil:
            if mode == .keyboard { return ("键盘遥控就绪", "当前只发送按键。需要收音时，在 iPhone 切到「语音输入」。") }
            if routing.isChanging || routing.isRetrying { return ("正在切换麦克风", "正在将 Mac 系统输入切到 Mic Phone。") }
            if !routing.currentIsMicPhone { return ("音频通道已连接", "默认输入是其他麦克风，请在目标应用中选择 Mic Phone。") }
            if mode == .wireless { return ("无线麦克风收音中", "对着 iPhone 说话，在下方查看输入电平。") }
            return ("语音输入就绪", "在 iPhone 上按住说话，松手结束。")
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            header.frame(height: 64)
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    let status = headline
                    DesktopHero(title: status.title, subtitle: status.hint, active: live) {
                        HStack(spacing: 8) {
                            Circle().fill(live ? orange : remote.connected ? Color.green : Color.secondary)
                                .frame(width: 8, height: 8)
                            Text(remote.phoneName.isEmpty ? "iPhone" : remote.phoneName)
                            Text(remote.connected ? "· 已连接" : remote.paired ? "· 未连接" : "· 未配对")
                                .fixedSize()
                        }
                    } actions: {
                        primaryAction.buttonStyle(.borderedProminent)
                    }
                    InputRecoveryView(remote: remote, routing: routing)
                    if let message = remote.message, !remote.localNetworkDenied {
                        Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    }
                    rows
                    if let connection = remote.connectionID {
                        // Keep the editor mounted during a press, release and delayed IME commit.
                        testArea.id(connection)
                    } else {
                        Text("配对和语音传输都在局域网内完成。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if routing.recovery == nil && (routing.restoreName != nil || routing.notice != nil) {
                        Button { navigate(.microphone) } label: {
                            Label(routing.notice ?? "查看原输入设备并恢复麦克风", systemImage: "mic.badge.plus")
                        }.buttonStyle(.accentLink)
                    }
                }
                .padding(1)
            }
        }
        .onAppear { network.refreshInventory() }
        .onChange(of: navigation.requestPermissions, initial: true) { _, requested in
            if requested {
                navigation.requestPermissions = false
                sheet = .permissions
            }
        }
        .onDisappear { remote.hidePairing() }
        .onChange(of: remote.connectionID) { _, _ in
            text = ""
            wirelessEditor = false
        }
        .onChange(of: wirelessEditor) { _, shown in
            if shown { focused = true }
        }
        .onChange(of: remote.connected) { _, connected in
            if connected && (sheet == .pairing || sheet == .help) { sheet = nil }
            if !connected { focused = false }
        }
        .sheet(item: $sheet, onDismiss: {
            remote.hidePairing()
            switch afterDismiss {
            case .testInput: focused = remote.connected
            case .pair: if !remote.paired { pair() }
            case nil: break
            }
            afterDismiss = nil
        }) { panel in
            if panel == .permissions {
                MacPermissionGuide(remote: remote, lab: lab, preferredMode: $preferredMode,
                                   resume: resume, showPairing: { afterDismiss = .pair; sheet = nil },
                                   editShortcut: editShortcut, close: { sheet = nil })
            } else {
                sheetContent(panel)
            }
        }
        .confirmationDialog("解除配对后，需重新扫码才能使用", isPresented: $confirmRemoval) {
            Button("解除配对", role: .destructive) { remote.forget() }
            Button("取消", role: .cancel) {}
        }
    }

    @ViewBuilder private var primaryAction: some View {
        if holding {
            Button("立即释放", action: releaseAll)
        } else {
            switch next {
            case .connect:
                if remote.localNetworkDenied {
                    Button("开启本地网络") {
                        if remote.paired { assistant.network(remote, pairing: false) }
                        else { sheet = .pairing }
                    }
                } else if !remote.paired {
                    Button(remote.listenerActive ? "显示配对码" : "开始配对", action: pair)
                } else if !remote.listenerActive {
                    Button(paused ? "恢复连接" : "重试连接", action: resume)
                } else {
                    Button("连接帮助") { sheet = .help }
                }
            case .permission: Button("设置按键权限", action: assistant.keyboard)
            case .microphone: Button("查看 iPhone 授权步骤", action: check)
            case .shortcut: Button("设置快捷键", action: editShortcut)
            case .driver: Button("设置虚拟麦克风") { sheet = .permissions }
            case .stream: Button("查看连接状态", action: check)
            case nil:
                if mode == .wireless {
                    Button("停止收音") { remote.stopAudio() }
                } else {
                    Button {
                        focused = true
                    } label: {
                        Label(mode == .voice ? "试说一句" : "试按一下", systemImage: "text.cursor")
                    }
                    .help(instructions)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("设备概览").font(.system(size: 19, weight: .semibold))
            Spacer()
            Button { sheet = .permissions } label: {
                Label("权限引导", systemImage: "lock.open")
            }.controlSize(.large)
            Button(action: check) {
                Label("设备自检", systemImage: "stethoscope")
            }.controlSize(.large)
            Menu {
                if remote.connected {
                    if remote.audioState != .idle {
                        Button(remote.voiceMode ? "退出语音输入" : "停止收音") { remote.stopAudio() }
                    }
                    Button("断开连接") { remote.disconnect() }
                } else if remote.paired {
                    Button("重新配对", action: pair)
                } else {
                    Button("配对 iPhone", action: pair)
                }
                if remote.listenerActive {
                    Button("暂停连接") {
                        paused = true
                        remote.pause()
                    }
                } else if remote.paired {
                    Button(paused ? "恢复连接" : "重试连接", action: resume)
                }
                Divider()
                Button("设置快捷键", action: editShortcut)
                Button("按键测试", action: showTest)
                Button("诊断日志") { navigate(.diagnostics) }
                if remote.paired {
                    Divider()
                    Button("解除配对…", role: .destructive) { confirmRemoval = true }
                }
            } label: {
                Image(systemName: "ellipsis").font(.headline).frame(width: 30, height: 30)
                    .background(.primary.opacity(0.055), in: Circle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("设备管理").help("设备管理")
        }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            if remote.connected {
                if mode.needsKeys {
                    row("当前快捷键", icon: "keyboard", color: orange, action: editShortcut) {
                        if let preset = remote.desktopPreset {
                            Text(preset.title).lineLimit(1).help(preset.title)
                        }
                        DesktopKeyCap(label: mainButton?.keyLabel ?? "未设置")
                    }
                }
                if mode.needsKeys && mode.needsAudio { Divider() }
                if mode.needsAudio {
                    row("系统输入", icon: "mic", color: orange, action: { navigate(.microphone) }) {
                        Text(routing.currentName).lineLimit(1).truncationMode(.middle).help(routing.currentName)
                    }
                }
            } else {
                row("局域网", icon: "wifi", color: orange, action: { navigate(.network) }) {
                    Text(network.history.snapshot.primaryLine?.kind.title ?? "查看网络")
                }
                Divider()
                if remote.paired && remote.listenerActive && !remote.localNetworkDenied {
                    row("已配对设备", icon: "iphone", color: orange, action: pair) {
                        Text("重新配对")
                    }
                } else {
                    row("连接帮助", icon: "stethoscope", color: orange, action: { sheet = .help }) {
                        Text("查看步骤")
                    }
                }
            }
        }
        .desktopGroup()
    }

    private func row<Detail: View>(_ title: String, icon: String, color: Color, action: @escaping () -> Void,
                                   @ViewBuilder detail: () -> Detail) -> some View {
        Button(action: action) {
            HStack(spacing: 11) {
                DesktopIcon(icon, color: color)
                Text(title).font(.system(size: 14, weight: .medium)).fixedSize()
                Spacer()
                detail().foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            }
            .frame(minHeight: 53).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var testArea: some View {
        let showEditor = mode.needsKeys || wirelessEditor
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(showEditor ? "测试输入" : "输入电平").font(.system(size: 15, weight: .semibold))
                Spacer()
                if let trial = remote.trial, trial.released, trial.mode == mode {
                    Button("查看本次结果", action: check).buttonStyle(.accentLink)
                }
                if showEditor {
                    Button("清空") {
                        text = ""
                        focused = true
                    }.buttonStyle(.accentLink).disabled(text.isEmpty)
                } else {
                    Button("测试输入") { wirelessEditor = true }.buttonStyle(.accentLink)
                }
            }
            .frame(height: 28)
            VStack(spacing: 0) {
                if showEditor {
                    testEditor
                    Divider()
                }
                feedback
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .padding(.horizontal, 15).frame(height: 38)
                    .background(.primary.opacity(0.035))
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(focused ? orange.opacity(0.6) : Color.primary.opacity(0.12), lineWidth: focused ? 2 : 1)
                    .allowsHitTesting(false)
            }
            if mode == .wireless {
                Text("在无线麦克风模式下，请用 Mac 键盘触发输入法。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var testEditor: some View {
        TextEditor(text: $text)
            .font(.system(size: 15)).focused($focused)
            .accessibilityLabel("测试输入").accessibilityIdentifier("device.testInput")
            .help(instructions)
            .scrollContentBackground(.hidden).frame(height: 44).padding(10)
            .overlay(alignment: .topLeading) {
                if text.isEmpty && !focused {
                    Text("点击这里，查看输入法输出的文字")
                        .foregroundStyle(.secondary).padding(.horizontal, 15).padding(.vertical, 11)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }

    private var feedback: some View {
        HStack(spacing: 16) {
            if mode.needsKeys {
                if let start = lab.remoteStarted {
                    Label("\(lab.remoteTitle) 已按下", systemImage: "keyboard").foregroundStyle(orange)
                        .lineLimit(1).truncationMode(.middle)
                    Elapsed(start: start).monospacedDigit().fixedSize()
                } else {
                    Label(releaseStatus, systemImage: "keyboard")
                }
            }
            if mode.needsAudio {
                Label(receptionStatus, systemImage: "waveform")
                Spacer(minLength: 0)
                DesktopMeter(level: remote.audioLevel)
            } else {
                Text("仅发送按键")
                Spacer()
            }
        }
    }

    private var releaseStatus: String {
        if lab.remoteIssue != nil { return "释放失败" }
        guard let trial = remote.trial, trial.mode == mode, trial.released else { return "等待按键" }
        if case .warning = trial.releaseCheck { return "请检查松键" }
        if let seconds = trial.heldSeconds { return String(format: "已松开 · %.1f 秒", seconds) }
        return "已松开"
    }

    private var receptionStatus: String {
        guard let trial = remote.trial, trial.mode == mode else { return "等待收音" }
        if trial.cancelled { return "已中断" }
        switch trial.reception {
        case .signal: return "已收到声音"
        case .silent: return "收到静音"
        case .waiting: return trial.released ? "未收到音频" : "等待收音"
        }
    }

    private func check() {
        if mode.needsKeys { lab.refresh() }
        if mode.needsAudio { remote.recheckMicrophone() }
        sheet = .checks
    }

    private func editShortcut() {
        sheet = nil
        navigate(.shortcuts)
    }

    private func sheetContent(_ panel: Panel) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(panel.rawValue).font(.title2.bold())
                Spacer()
                if panel == .checks && remote.phoneSetup == nil && remote.audioState == .idle {
                    Picker("设置指引", selection: $preferredMode) {
                        ForEach(SetupMode.allCases, id: \.self) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }.fixedSize().help("选择要查看的设置步骤。在 iPhone 上切换实际用途。")
                }
                Button("完成") { sheet = nil }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if panel == .checks {
                        checklist
                        Divider()
                        trialView
                    } else {
                        action(.connect)
                    }
                    if let message = remote.message, !remote.localNetworkDenied, remote.listenerActive || remote.paired {
                        Text(message).foregroundStyle(.red)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(2)
            }
            if panel == .checks {
                HStack {
                    Button("诊断日志") { sheet = nil; navigate(.diagnostics) }
                    Spacer()
                    if next == nil && mode.needsKeys {
                        Button(mode == .keyboard ? "试按一下" : "试说一句") {
                            afterDismiss = .testInput
                            sheet = nil
                        }.buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .padding(22).frame(width: 510, height: panel == .checks ? 465 : 375)
    }


    private var checklist: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(steps, id: \.self) { step in
                stepView(step)
            }
        }
    }

    private func stepView(_ step: Step) -> some View {
        let done = complete(step)
        let active = step == next
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 9) {
                Image(systemName: done ? "checkmark.circle.fill" : active ? "arrow.right.circle.fill" : "circle")
                    .foregroundStyle(done ? Color.green : active ? orange : Color.secondary)
                    .accessibilityLabel(done ? "已完成" : active ? "下一步" : "待完成")
                Text(step.rawValue).fontWeight(active ? .semibold : .regular)
                Spacer()
                if done {
                    if step == .shortcut, let button = mainButton {
                        Button(button.keyLabel, action: editShortcut).buttonStyle(.accentLink)
                    } else if step == .permission {
                        Button("按键测试") { sheet = nil; showTest() }.buttonStyle(.accentLink)
                    } else {
                        Text("已通过").foregroundStyle(.secondary).font(.callout)
                    }
                }
            }
            .foregroundStyle(active ? Color.primary : Color.secondary)
            if active {
                action(step).padding(.leading, 23)
            }
        }
    }

    @ViewBuilder private func action(_ step: Step) -> some View {
        switch step {
        case .connect:
            connection
            if !remote.localNetworkDenied && remote.listenerActive {
                DisclosureGroup("找不到设备？") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("确认两端都允许 Mic Phone 访问本地网络。若使用访客 Wi-Fi，请换到允许设备互访的网络。")
                        Text("在 Mac 的防火墙设置中确认允许 Mic Phone 接收连接。")
                        networkSettings
                    }.font(.callout)
                }
            }
        case .permission:
            Text("让 iPhone 用你设置的快捷键控制 Mac。")
            Button("设置按键权限", action: assistant.keyboard).buttonStyle(.borderedProminent)
        case .shortcut:
            Text(mode == .voice ? "为主按钮设置与输入法长按说话相同的快捷键。" : "为主按钮选择或录制一个快捷键。")
            Button("设置快捷键", action: editShortcut).buttonStyle(.borderedProminent)
        case .driver:
            DriverSetup(log: remote.diagnostics, recheck: remote.recheckMicrophone)
        case .microphone:
            if remote.phoneSetup?.microphone == .denied {
                Text("请在 iPhone「设置 → App → Mic Phone」中打开麦克风，然后回到手机 App。")
            } else {
                Text("在 iPhone 上点「\(audioAction)」，允许 Mic Phone 使用麦克风。")
            }
        case .stream:
            if remote.audioState == .connecting || remote.phoneSetup?.armed == true {
                Text("正在等待手机传输音频，请保持 iPhone 上的 Mic Phone 在前台。")
            } else if mode == .voice {
                Text("在 iPhone 上点「启用语音输入」。如果语音已停止，请点「重试」。")
            } else {
                Text("在 iPhone 上选择「\(mode.title)」，点「\(audioAction)」。")
            }
        }
    }

    private func pair() {
        if !remote.paired && !remote.listenerActive {
            sheet = .pairing
            return
        }
        showCode()
    }

    private func showCode() {
        paused = false
        remote.showPairing()
        if sheet == nil { sheet = .pairing }
    }

    private func resume() {
        paused = false
        remote.start()
    }

    private var networkSettings: some View {
        Link("打开本地网络设置", destination: PrivacyPane.network.url)
    }

    @ViewBuilder private var connection: some View {
        if remote.localNetworkDenied || (sheet == .pairing && !remote.listenerActive && !remote.paired) {
            NetworkPermissionStep(remote: remote, lab: lab,
                                  pairing: sheet == .pairing || !remote.paired || remote.qrRequested,
                                  start: showCode)
        } else if let code = remote.pairingCode {
            HStack(spacing: 16) {
                PairingImage(code: code)
                VStack(alignment: .leading, spacing: 10) {
                    Text("将 iPhone 和 Mac 接入同一局域网，用手机上的 Mic Phone 扫码。")
                    if remote.paired { Text("新手机配对后将替换原手机。").foregroundStyle(.secondary) }
                    if let date = remote.expiresAt {
                        TimelineView(.periodic(from: .now, by: 1)) { time in
                            let left = max(0, Int(ceil(date.timeIntervalSince(time.date))))
                            Text("\(left) 秒后失效").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Button("刷新二维码", action: pair)
                        Button("取消") { remote.hidePairing(); sheet = nil }
                    }
                }
            }
        } else if remote.pairingExpired {
            Text("二维码已失效。换一个二维码，在手机上重新扫描。")
            HStack {
                Button("换新二维码", action: pair).buttonStyle(.borderedProminent)
                Button("取消") { remote.hidePairing(); sheet = nil }
            }
        } else if remote.qrRequested {
            Text("正在准备二维码，请确认 Mac 已接入局域网。")
            Button("取消") { remote.hidePairing(); sheet = nil }
        } else if !remote.paired {
            Text("将 iPhone 和 Mac 接入同一局域网。打开手机上的 Mic Phone，点「扫码或导入二维码」。")
            Button("配对 iPhone", action: pair).buttonStyle(.borderedProminent)
        } else if !remote.listenerActive {
            Text("已保留配对信息，无需重新扫码。")
            Button(paused ? "恢复连接" : "重试连接", action: resume).buttonStyle(.borderedProminent)
        } else {
            Text(remote.listening ? "请让两台设备接入同一局域网，打开 iPhone 上的 Mic Phone。手动断开后，请在手机点「重新连接」。" :
                    "正在等待局域网恢复。请检查 Mac 的网络连接。")
        }
    }

    private var instructions: String {
        switch mode {
        case .voice: return "请按住手机主按钮说话，松手查看文字。使用「点击开关」时，再点一次结束。"
        case .keyboard: return "请在手机上试按快捷键。当前只发送按键，收音请切到「语音输入」。"
        case .wireless: return "对着 iPhone 说话，观察下方电平。要测试听写，请点一下输入框，用实体键盘触发输入法。"
        }
    }

    @ViewBuilder private var trialView: some View {
        Text(mode == .keyboard ? "试按一次" : "试说一句").font(.headline)
        if let trial = remote.trial, trial.mode == mode {
            TrialReport(trial: trial) {
                remote.clearTrial()
                if mode.needsKeys && next == nil {
                    afterDismiss = .testInput
                    sheet = nil
                }
            }.id(trial.id)
            if mode == .wireless && !trial.released {
                DesktopMeter(level: remote.audioLevel)
            }
        } else if mode == .voice && remote.trial?.mode == .keyboard {
            Text("最近一次主按钮只发送了按键。请在 iPhone 切到「语音输入」，等就绪后再按住说话。")
        } else if let next {
            Text("请先完成「\(next.rawValue)」。设备就绪后，在这里查看实际测试结果。")
                .foregroundStyle(.secondary)
        } else {
            switch mode {
            case .voice: Text("点下方「试说一句」回到测试输入框，再按住手机主按钮说话。松手后查看文字。")
            case .keyboard: Text("点下方「试按一下」回到测试输入框，再用手机触发快捷键。")
            case .wireless: Text("点「完成」回到设备概览，对着 iPhone 说话，查看输入电平。")
            }
        }
    }
}

private struct TrialReport: View {
    let trial: DeviceTrial
    let retry: () -> Void
    @State private var appeared: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(trial.mode.needsKeys ? "最近一次主按钮记录" : "最近一次收音记录")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                if trial.released {
                    Button(retryTitle, action: retry)
                }
            }
            if trial.mode.needsKeys {
                result("\(trial.keyLabel) 已按下", passed: true)
            }
            if trial.mode.needsAudio {
                result(reception, passed: trial.reception == .signal)
                if trial.mode == .wireless {
                    let active = trial.usage == .active || trial.usage == .matched
                    result(active ? "有应用使用了 Mic Phone" : "暂未确认有应用使用 Mic Phone", passed: active)
                    if !trial.released { Text("对着 iPhone 说话，观察下方输入电平。").foregroundStyle(.secondary) }
                } else {
                    result(usage, passed: trial.usage == .matched)
                }
            }
            if trial.mode.needsKeys {
                switch trial.releaseCheck {
                case .confirmed: result("系统已确认松键", passed: true)
                case .warning(let detail): result(detail, passed: false)
                case nil:
                    Label(trial.released ? "已发送松键，系统状态未确认" : "快捷键保持中，等待释放",
                          systemImage: "circle").foregroundStyle(.secondary)
                }
            }
            if trial.cancelled {
                Text("本次操作已中断，请重新测试。").foregroundStyle(.secondary)
            } else if trial.released && trial.mode == .voice {
                Divider()
                HStack {
                    Text("输入框里出现文字了吗？")
                    Button("有文字") { appeared = true }
                    Button("没有文字") { appeared = false }
                }
                if let appeared {
                    if appeared {
                        Label("已确认出字", systemImage: "checkmark.circle.fill").foregroundStyle(.primary, .green)
                    } else {
                        Text(suggestion).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var retryTitle: String {
        switch trial.mode {
        case .keyboard: return "重新试按"
        case .voice: return "重新试说"
        case .wireless: return "清除记录"
        }
    }

    private func result(_ text: String, passed: Bool) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: passed ? "checkmark.circle.fill" : trial.released ? "exclamationmark.circle" : "circle")
                .foregroundStyle(passed ? Color.green : trial.released ? orange : Color.secondary)
        }
    }

    private var reception: String {
        switch trial.reception {
        case .signal: return "Mac 收到了非静音音频"
        case .silent: return "仅收到静音音频"
        case .waiting: return trial.released ? "未收到音频" : "等待手机传输音频"
        }
    }

    private var usage: String {
        switch trial.usage {
        case .matched: return "当前输入法使用了 Mic Phone"
        case .builtIn: return "当前输入法使用了内置麦克风"
        case .other: return "当前输入法使用了其他麦克风"
        case .active: return "有应用使用了 Mic Phone，无法确认是当前输入法"
        case .idle: return "未检测到应用使用 Mic Phone"
        case .unknown, nil: return trial.released ? "无法确认输入法使用的麦克风" : "等待检测输入法使用的麦克风"
        }
    }

    private var suggestion: String {
        if trial.reception != .signal {
            return "请靠近 iPhone，说话时确认手机电平有变化，等说完再松手。"
        }
        if trial.usage == .builtIn || trial.usage == .other {
            return "请在输入法的麦克风设置里选择「Mic Phone」，然后再试。"
        }
        if trial.usage != .matched {
            return "请确认主按钮与输入法的长按键相同，麦克风已选「Mic Phone」，回到测试输入框再试。"
        }
        return "声音已到达 Mac，输入法也使用了 Mic Phone。请检查输入法的识别提示，再用实体键盘长按同一快捷键对比。"
    }
}
