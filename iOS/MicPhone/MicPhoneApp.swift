import MicPhoneLink
import SwiftUI

private let vermilion = Color(red: 1, green: 0.31, blue: 0.115)

private extension View {
    @ViewBuilder func toolSurface() -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular, in: .capsule)
        } else {
            background(Color(uiColor: .secondarySystemBackground), in: Capsule())
        }
    }
}

@main
struct MicPhoneApp: App {
    @Environment(\.scenePhase) private var phase
    @StateObject private var remote = PhoneRemote()
    @AppStorage("haptics") private var haptics = true
    @AppStorage("stayAwake") private var stayAwake = false

    var body: some Scene {
        WindowGroup {
            RemotePad(remote: remote)
                .tint(vermilion)
                .onChange(of: phase, initial: true) { updateScreen() }
                .onChange(of: remote.connected) { updateScreen() }
                .onChange(of: remote.activeID) { updateScreen() }
                .onChange(of: stayAwake) { updateScreen() }
                .onReceive(remote.$feedback.dropFirst()) { feedback in
                    guard haptics, phase == .active, let feedback else { return }
                    switch feedback.kind {
                    case .pressed, .released: UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    case .error: UINotificationFeedbackGenerator().notificationOccurred(.error)
                    }
                }
        }
    }

    private func updateScreen() {
        UIApplication.shared.isIdleTimerDisabled = phase == .active && remote.connected &&
            (stayAwake || remote.activeID != nil)
    }
}

private struct RemotePad: View {
    @ObservedObject var remote: PhoneRemote
    @StateObject private var mic: Microphone
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    // Always open on voice setup. Only an explicit opt-in can arm the microphone.
    @State private var selection = SetupMode.voice
    @State private var choosingMode = false
    @State private var voiceMacID: String?
    @State private var trial = false
    @State private var showRelease = false
    @State private var lastSkydiveAction: SkydiveAction?
    @State private var waitingToEnterVoice = false
    @AppStorage("toggleMain") private var toggleMain = false
    @State private var settings = false
    @State private var pairing = false
    @State private var page = 0
    @State private var frozen: [RemoteButton]?
    @State private var operation: UUID?
    @State private var started: TimeInterval?
    @State private var duration: TimeInterval = 0

    private let voiceButtonColor = Color(red: 0.8, green: 0.2, blue: 0.06)
    private let detailInk = Color.primary.opacity(0.65)
    private var accentInk: Color { colorScheme == .dark ? Color(uiColor: .systemOrange) : voiceButtonColor }
    private var buttons: [RemoteButton] { waiting ? (frozen ?? remote.buttons) : remote.buttons }
    private var busyID: String? { remote.activeID ?? remote.confirmedID }
    private var clock: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var waiting: Bool { busyID != nil }
    private var switching: Bool { remote.switchingPresetID != nil }
    private var voice: Bool { selection == .voice }
    private var voiceEnabled: Bool { voiceMacID != nil && voiceMacID == remote.macID }
    private var armed: Bool { selection.needsAudio && (mic.state != .idle || remote.recoveringVoice) }
    private var voiceKey: RemoteButton? {
        remote.buttons.first { $0.isMain && !$0.codes.isEmpty && $0.trigger != .tap }
    }
    private var macReady: Bool {
        remote.canPost && remote.audioAvailable && remote.voiceAvailable && voiceKey != nil
    }
    private var canPrepare: Bool {
        phase == .active && voice && voiceEnabled && !waitingToEnterVoice && remote.connected && macReady && !mic.denied
    }
    private var canTrigger: Bool {
        !switching && !remote.waitingForHeartbeat && remote.canPost &&
            (voice ? canPrepare && remote.voiceReady && mic.state == .ready : selection == .keyboard)
    }

    init(remote: PhoneRemote) {
        self.remote = remote
        _mic = StateObject(wrappedValue: Microphone(remote: remote))
    }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                header
                if remote.connected {
                    if selection == .wireless {
                        microphone(size: geo.size)
                    } else if voice && (!voiceEnabled || mic.denied || !macReady) && !waiting {
                        voiceSetup
                    } else if let main = buttons.first(where: \.isMain) {
                        controls(main, size: geo.size)
                    } else {
                        Text("请在 Mac 的「快捷键」中设置主按钮。").padding(.top)
                    }
                } else {
                    connection
                }
            }
            .padding(.horizontal, geo.size.width < 380 ? 16 : 24)
            .padding(.vertical, 8)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .sheet(isPresented: $settings) { RemoteSettings(remote: remote) }
        .sheet(isPresented: $pairing) { PairingView(pair: remote.pair) }
        .alert("试说一句", isPresented: $trial) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("在 Mac 点一下空白输入框，确认输入法的长按键是 \(voiceKey?.keyLabel ?? "当前快捷键")。\n\n\(toggleMain ? "轻点麦克风按钮，说一句话，再点一次结束" : "按住麦克风按钮说「今天的天气很好」，说完松手")。\n\n看输入框里有没有文字。若没有，请在 Mac 的 Mic Phone 中点「设备自检」查看这次的结果。")
        }
        .onChange(of: phase, initial: true) {
            mic.activityChanged(phase)
            // A brief interruption can end before the Mac acknowledges the release.
            if phase == .inactive && voice && remote.pendingID != nil { waitingToEnterVoice = true }
        }
        .onChange(of: selection, initial: true) { syncSetup() }
        .onChange(of: armed) { syncSetup() }
        .onChange(of: mic.authorization) {
            if mic.denied { voiceMacID = nil }
            syncSetup()
        }
        .onChange(of: remote.isPairing) {
            if remote.isPairing { voiceMacID = nil }
        }
        .onChange(of: remote.macID) { voiceMacID = nil }
        .onChange(of: remote.skydiveEnabled) { lastSkydiveAction = nil }
        .task(id: remote.feedback) {
            showRelease = remote.feedback?.kind == .released
            guard showRelease else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { showRelease = false }
        }
        .onReceive(remote.$pendingID.dropFirst()) { id in
            if id == nil { waitingToEnterVoice = false }
        }
        .onChange(of: canPrepare ? remote.connectionID : nil) {
            if canPrepare { mic.start(voice: true) }
        }
        // A very short press may begin and end within one SwiftUI render pass.
        .onReceive(remote.$activeID.dropFirst()) { id in
            if id == nil {
                if let started { duration = clock - started }
                started = nil
                operation = nil
            }
        }
        .onChange(of: remote.connectionID) {
            lastSkydiveAction = nil
            choosingMode = false
            page = 0
            operation = nil
            frozen = nil
            started = nil
            duration = 0
        }
        .onChange(of: buttons.count) { page = min(page, max(0, (buttons.count - 2) / 3)) }
    }

    private func syncSetup() {
        remote.updateSetup(mode: selection, microphone: mic.authorization, armed: armed)
    }

    private func switchMode(to next: SetupMode) {
        guard next != selection else { return }
        lastSkydiveAction = nil
        remote.cancel()
        mic.stop()
        // A latched key must be released before we open the voice channel.
        waitingToEnterVoice = next == .voice && remote.pendingID != nil
        duration = 0
        selection = next
    }

    private var modeMenu: some View {
        Button { choosingMode = true } label: {
            HStack(spacing: 8) {
                Text(selection.title).font(.title.bold())
                Image(systemName: "chevron.down").font(.caption.bold())
                    .frame(width: 22, height: 22)
                    .background(Color(uiColor: .secondarySystemFill), in: Circle())
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("remote.mode")
        .accessibilityLabel(selection.title)
        .accessibilityHint("切换工作模式")
        .disabled(switching)
        .confirmationDialog("切换工作模式", isPresented: $choosingMode, titleVisibility: .visible) {
            ForEach(SetupMode.allCases.filter { $0 != selection }, id: \.self) { mode in
                Button(mode.title) { switchMode(to: mode) }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if remote.connected {
                    modeMenu
                } else {
                    Image(systemName: "waveform").font(.title3.weight(.semibold))
                        .foregroundStyle(.white).frame(width: 35, height: 35)
                        .background(vermilion.gradient, in: RoundedRectangle(cornerRadius: 10))
                    Text("Mic Phone").font(.title.bold())
                }
                Spacer(minLength: 0)
                if voice && remote.connected && voiceEnabled && macReady {
                    Button { trial = true } label: {
                        Image(systemName: "questionmark").font(.headline)
                            .frame(width: 44, height: 44)
                            .toolSurface()
                    }
                    .accessibilityLabel("试说一句").disabled(waiting || !canTrigger)
                }
                Button { settings = true } label: {
                    Image(systemName: "gearshape").font(.title3)
                        .frame(width: 44, height: 44)
                        .toolSurface()
                }
                .accessibilityLabel("设置").disabled(waiting)
            }
            if remote.paired || remote.connected {
                Button { settings = true } label: {
                    HStack(spacing: 6) {
                        Circle().fill(remote.waitingForHeartbeat || remote.recoveringVoice ? Color.orange : remote.connected ? .green : .secondary)
                            .frame(width: 8, height: 8)
                        if !remote.isPairing && !remote.macName.isEmpty { Text(remote.macName).truncationMode(.middle) }
                        Text(remote.waitingForHeartbeat ? "等待网络恢复" : remote.recoveringVoice ? "按键已连接" : remote.status).layoutPriority(1)
                        if remote.connected && !otherMacs.isEmpty && remote.canSwitchMac {
                            Text("另有 \(otherMacs.count) 台可切换").foregroundStyle(accentInk).layoutPriority(1)
                        }
                        Image(systemName: "chevron.right").font(.caption2.bold())
                    }
                    .lineLimit(1).font(.subheadline).foregroundStyle(detailInk)
                    .frame(minHeight: 44).contentShape(Rectangle())
                }.disabled(waiting)
            }
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    private var otherMacs: [KnownMac] {
        remote.knownMacs.filter { !$0.current && $0.nearby }
    }

    private var discoveredMacs: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("发现已配对的 Mac", systemImage: "wifi")
                .font(.subheadline.weight(.medium)).foregroundStyle(detailInk)
            ForEach(otherMacs) { mac in
                Button {
                    remote.connectMac(mac.id)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "laptopcomputer").font(.title2)
                        Text(mac.name).lineLimit(2).truncationMode(.middle)
                            .foregroundStyle(Color.primary)
                        Spacer()
                        Text("连接").fontWeight(.semibold).fixedSize()
                    }
                    .foregroundStyle(accentInk)
                    .padding(.horizontal, 16).frame(minHeight: 60)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                }
                .accessibilityIdentifier("mac.connect.\(mac.id.prefix(6))")
            }
        }
    }

    private var connectionTitle: String {
        if remote.localNetworkDenied || remote.isPairing || remote.macPaused { return remote.status }
        guard let current = remote.knownMacs.first else { return "连接你的 Mac" }
        if current.nearby { return "已发现 \(current.name)" }
        if !otherMacs.isEmpty { return "上次连接 · \(current.name)" }
        return remote.status
    }

    private var connection: some View {
        ScrollView {
            VStack(spacing: 18) {
                if !otherMacs.isEmpty && !remote.localNetworkDenied {
                    discoveredMacs
                    Divider()
                }
                if remote.localNetworkDenied {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 54, weight: .light)).foregroundStyle(vermilion)
                } else if remote.isConnecting {
                    ProgressView().controlSize(.large)
                } else {
                    Image(systemName: remote.macPaused ? "pause.circle" : "laptopcomputer")
                        .font(.system(size: 54, weight: .light)).foregroundStyle(vermilion)
                }
                Text(connectionTitle).font(.title2.bold()).multilineTextAlignment(.center)
                if let message = remote.message {
                    Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                if remote.localNetworkDenied {
                    Link("打开 iPhone 设置", destination: URL(string: UIApplication.openSettingsURLString)!)
                        .buttonStyle(.borderedProminent)
                } else if !remote.paired && !remote.isPairing && !remote.isConnecting {
                    VStack(alignment: .leading, spacing: 18) {
                        Label("让 iPhone 和 Mac 连接同一局域网。", systemImage: "wifi")
                        Label("打开 Mac 上的 Mic Phone，选择「配对 iPhone」。", systemImage: "laptopcomputer")
                        Label("用相机扫码或从照片导入二维码，允许「本地网络」以连接 Mac。", systemImage: "qrcode")
                    }.labelStyle(.titleAndIcon).foregroundStyle(.secondary)
                } else if !remote.isConnecting && remote.message == nil && remote.knownMacs.first?.nearby != true {
                    Text("请打开 Mac 上的 Mic Phone，确认两台设备在同一局域网内。").foregroundStyle(.secondary)
                }
                if let date = remote.retryAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let remaining = max(0, Int(ceil(date.timeIntervalSince(context.date))))
                        Text("\(remaining) 秒后自动重试").monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                if remote.canReconnect {
                    Button(remote.retryAt == nil ? "重新连接" : "立即重试") { remote.reconnect() }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                }
                if !remote.isPairing || remote.localNetworkDenied {
                    Button { pairing = true } label: {
                        Label(remote.paired ? "扫码添加 Mac" : "扫码或导入二维码", systemImage: "qrcode.viewfinder")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 52)
                            .foregroundStyle(remote.paired ? Color.primary : Color.white)
                            .background(remote.paired ? Color(uiColor: .secondarySystemBackground) : vermilion,
                                        in: RoundedRectangle(cornerRadius: 16))
                    }.accessibilityIdentifier("pairMac")
                }
                if remote.message != nil && !remote.localNetworkDenied && !remote.macPaused {
                    DisclosureGroup("找不到 Mac？") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("让 Mac 保持唤醒，打开 Mic Phone 的「设备」页，确认连接未暂停。")
                            Text("检查两端的本地网络权限。访客 Wi-Fi 可能禁止设备互访，请改用普通 Wi-Fi。")
                            Link("打开 iPhone 设置", destination: URL(string: UIApplication.openSettingsURLString)!)
                        }.padding(.top, 8)
                    }.font(.subheadline)
                }
            }.padding(.vertical, 28)
        }
    }

    private var voiceSetup: some View {
        GeometryReader { area in
            ScrollView {
                VStack(spacing: 24) {
                    Spacer(minLength: 0)
                    VStack(spacing: 12) {
                        Image(systemName: "waveform")
                            .font(.system(size: 34, weight: .medium))
                            .foregroundStyle(accentInk).frame(width: 80, height: 80)
                            .background(vermilion.opacity(0.10), in: Circle())
                            .accessibilityHidden(true)
                        Text(toggleMain ? "点一下，开始说话" : "按住说话，在 Mac 输入")
                            .font(.title2.bold())
                        Text("在 Mac 选好输入法，点一下输入框。")
                            .font(.subheadline).foregroundStyle(detailInk)
                    }.multilineTextAlignment(.center)
                    VStack(alignment: .leading, spacing: 16) {
                        check(remote.canPost, remote.canPost ? "Mac 已允许模拟按键" : "在 Mac 的 Mic Phone「设备」页点「授权模拟按键」")
                        check(voiceKey != nil, voiceKey.map { "Mac 主按键 · \($0.keyLabel)" } ?? "在 Mac 的「快捷键」中设置长按键")
                        check(remote.audioAvailable, remote.audioAvailable ? "Mac 虚拟麦克风可用" : "在 Mac 的 Mic Phone 中检查虚拟麦克风驱动")
                        if !remote.voiceAvailable { check(false, "请更新 Mac 上的 Mic Phone 以使用语音输入") }
                        check(mic.authorization == .granted, mic.authorization == .granted ? "iPhone 已允许使用麦克风" :
                                (mic.denied ? "在 iPhone 设置中允许 Mic Phone 使用麦克风" : "启用时允许使用 iPhone 麦克风"))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(20)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
                    Spacer(minLength: 0)
                    VStack(spacing: 12) {
                        Text("启用后，Mac 可自动切换到 Mic Phone。只有触发语音主按钮时才会收音。")
                            .font(.footnote).foregroundStyle(detailInk).multilineTextAlignment(.center)
                        if mic.denied {
                            Link("打开 iPhone 设置", destination: URL(string: UIApplication.openSettingsURLString)!)
                        } else {
                            Button { voiceMacID = remote.macID } label: {
                                Text(macReady ? "启用语音输入" : "等待 Mac 完成设置").frame(maxWidth: .infinity)
                            }
                            .disabled(!macReady).accessibilityIdentifier("setup.enableVoice")
                        }
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .tint(voiceButtonColor)
                }
                .padding(.bottom, 12)
                .frame(minHeight: area.size.height)
            }.scrollBounceBehavior(.basedOnSize)
        }
    }

    private func check(_ ready: Bool, _ text: String) -> some View {
        Label {
            Text(text).font(.subheadline)
        } icon: {
            Image(systemName: ready ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(ready ? Color.green : .secondary)
        }
    }

    private func controls(_ main: RemoteButton, size: CGSize) -> some View {
        let compact = size.height < 700
        let paged = buttons.count > 4
        let side = min(size.width * 0.52, max(128, size.height * (compact ? 0.24 : 0.27) - (paged ? 44 : 0)), 224)
        let active = busyID == main.id
        let holdTitle = voice ? "按住说话" : "按住触发"
        // Before the first press the clock would only read 00:00, so the status takes its place.
        let clocking = started != nil || duration > 0
        return VStack(spacing: 0) {
            Group {
                if remote.presets.count > 1 {
                    presetSwitcher
                } else {
                    Label(main.keyLabel, systemImage: "keyboard")
                        .font(.subheadline.weight(.medium)).foregroundStyle(detailInk)
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
            }
            .padding(.top, compact ? 0 : 8)
            Spacer(minLength: 8)
                .frame(maxHeight: voice ? (compact ? 8 : 16) : nil)
            VStack(spacing: compact ? 2 : 6) {
                HStack(spacing: 16) {
                    if clocking {
                        if voice { meterWing(leading: true) }
                        timer(short: compact, running: started != nil) { started.map { clock - $0 } ?? duration }
                            .fixedSize()
                        if voice { meterWing(leading: false) }
                    } else {
                        status(prominent: true)
                    }
                }
                .frame(height: compact ? 52 : 62)
                if clocking { status(prominent: false) } else { Color.clear.frame(height: 28) }
                if voice { macAudioStatus }
            }
            let title = active ? (toggleMain ? "点击释放" : "松开结束") :
                                 (toggleMain ? (voice ? "点击说话" : "点击按下") : holdTitle)
            if voice {
                audioControl(title: title, symbol: active ? "stop.fill" : "mic.fill", ready: canTrigger && !waiting) { dial in
                    key(main) { dial }
                }
            } else {
                Spacer(minLength: 0)
                key(main) {
                    dial(side: side, active: active, symbol: "keyboard", title: title)
                }
                .padding(.vertical, side * 0.14)
                Spacer(minLength: 8)
            }
            auxiliaries
                .disabled(switching)
        }
        .padding(.bottom, compact ? 4 : 12)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    private func meterWing(leading: Bool) -> some View {
        let half = mic.levels.count / 2
        let range = leading ? 0..<half : half..<mic.levels.count
        return waveform(range, height: 40)
            .frame(maxWidth: 100)
            .mask(LinearGradient(colors: [.black.opacity(0.15), .black],
                                 startPoint: leading ? .leading : .trailing, endPoint: leading ? .trailing : .leading))
    }

    private var presetSwitcher: some View {
        let presets = remote.presets
        let current = presets.first { $0.id == remote.selectedPresetID }
        return Menu {
            ForEach(Array(presets.enumerated()), id: \.element.id) { index, preset in
                Button { remote.selectPreset(preset.id) } label: {
                    Text("\(preset.title) · \(preset.keyLabel)")
                    if preset.id == remote.selectedPresetID { Image(systemName: "checkmark") }
                }
                .accessibilityIdentifier("remote.preset.option.\(index)")
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "keyboard").foregroundStyle(detailInk)
                Text(current?.title ?? "选择快捷键").fontWeight(.semibold).foregroundStyle(Color.primary)
                if let current { Text(current.keyLabel).foregroundStyle(detailInk) }
                Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(detailInk)
            }
            .font(.subheadline).lineLimit(1).minimumScaleFactor(0.75).truncationMode(.middle)
            .padding(.horizontal, 18).frame(minHeight: 44)
            .toolSurface()
            .contentShape(Capsule())
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .accessibilityIdentifier("remote.preset")
        .accessibilityLabel(current?.title ?? "选择快捷键")
        .accessibilityValue(current?.keyLabel ?? "共 \(presets.count) 组")
        .disabled(!remote.canSelectPreset)
    }

    private func timer(short: Bool, running: Bool, elapsed: @escaping () -> TimeInterval) -> some View {
        TimelineView(.animation(minimumInterval: 0.2, paused: !running)) { _ in
            let seconds = Int(elapsed())
            Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
                .font(.system(size: short ? 44 : 52, weight: .medium, design: .rounded)).monospacedDigit()
        }
    }

    private func dial(side: CGFloat, active: Bool, symbol: String, title: String) -> some View {
        let ring = side * 0.065
        let color = active ? Color(red: 0.77, green: 0.12, blue: 0.09) : voiceButtonColor
        return ZStack {
            Circle()
                .fill(LinearGradient(colors: [active ? .red : vermilion, color], startPoint: .top, endPoint: .bottom))
                .shadow(color: color.opacity(active ? 0.36 : 0.21), radius: 16, y: 8)
                .background {
                    Circle().fill(vermilion.opacity(active ? 0.18 : 0.09))
                        .padding(-ring)
                    Circle().stroke(vermilion.opacity(active ? 0.4 : 0.15), lineWidth: 1)
                        .padding(-ring * 2)
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: active)
            VStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: side * 0.26, weight: .medium))
                Text(title).font(.title3.bold()).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(.white).padding(.horizontal, 10)
        }
        .frame(width: side, height: side)
        .contentShape(Circle())
    }

    private func audioControl<Control: View>(title: String, symbol: String, ready: Bool,
                                            @ViewBuilder control: @escaping (VoiceDial) -> Control) -> some View {
        // A key can be down before capture starts. Only actual frames drive the ripple.
        let recording = mic.state == .recording
        let state: VoiceDial.State = recording ? .recording : (ready ? .idle : .pending)
        let level = recording ? mic.levels.last ?? 0 : 0
        return GeometryReader { area in
            let side = min(area.size.width, area.size.height, 350)
            control(VoiceDial(side: side, title: title, symbol: symbol, state: state, level: level))
                .accessibilityValue(recording ? "正在收音" : "未收音")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func microphone(size: CGSize) -> some View {
        let short = size.height < 740
        let recording = mic.state == .recording
        let idle = mic.state == .idle
        let title = recording ? "停止收音" : (idle ? "开始收音" : "取消")
        let unavailable = idle && (!remote.audioAvailable || mic.denied)
        return VStack(spacing: short ? 6 : 10) {
            timer(short: short, running: recording) { mic.elapsed }
            waveform(mic.levels.indices, height: short ? 50 : 66)
            micStatus.font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
                .lineLimit(2).minimumScaleFactor(0.8).frame(height: 36)
            macAudioStatus
            audioControl(title: title, symbol: recording ? "stop.fill" : "mic.fill", ready: idle && !unavailable) { dial in
                Button {
                    lastSkydiveAction = nil
                    if mic.state == .idle { mic.start() } else { mic.stop() }
                } label: { dial }
                .accessibilityLabel(title).accessibilityIdentifier("mic.toggle")
                .buttonStyle(.plain).disabled(unavailable).opacity(unavailable ? 0.45 : 1)
            }
            Group {
                if mic.denied {
                    Link("前往设置", destination: URL(string: UIApplication.openSettingsURLString)!)
                } else if AudioCapture.testTone {
                    Label("模拟器测试音", systemImage: "waveform").foregroundStyle(detailInk)
                } else {
                    Label("锁屏或切换 App 后继续收音", systemImage: "lock").foregroundStyle(detailInk)
                }
            }.font(.footnote).frame(minHeight: 44)
            if remote.skydiveEnabled { skydiveControls }
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    private var skydiveControls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("Skydive").font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Group {
                    if remote.waitingForHeartbeat {
                        Text("等待网络恢复")
                    } else if !remote.canPost {
                        Text("请在 Mac 授权模拟按键")
                    } else if lastSkydiveAction != nil, let message = remote.message {
                        Text(message).foregroundStyle(.red)
                    } else if let lastSkydiveAction, remote.pendingID != nil {
                        Text("正在发送「\(lastSkydiveAction.title)」")
                    } else if let lastSkydiveAction, showRelease {
                        Text("已发送「\(lastSkydiveAction.title)」快捷键")
                    } else if mic.state == .idle {
                        Text("先开始收音，再唤起")
                    } else if remote.macReception == .waiting || remote.macInput?.isChanging == true {
                        Text("等待 Mac 准备好收音")
                    } else if remote.macInput?.isMicPhone != true {
                        Text("请将 Mac 系统输入切到 Mic Phone")
                    } else {
                        Text("停止任务后，手机仍会收音")
                    }
                }
                .font(.caption).foregroundStyle(detailInk).lineLimit(2).minimumScaleFactor(0.85)
            }
            .padding(.horizontal, 10)
            HStack(spacing: 0) {
                ForEach(SkydiveAction.allCases, id: \.self) { action in
                    if action != .open { Divider().frame(height: 18) }
                    Button {
                        lastSkydiveAction = action
                        remote.controlSkydive(action)
                    } label: {
                        Label(action.title, systemImage: action == .open ? "arrow.up.forward.app" :
                              (action == .voice ? "mic" : "stop.fill"))
                            .font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.78)
                            .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                    }
                    .tint(action == .stop ? Color.red : accentInk)
                    .accessibilityIdentifier("skydive." + action.rawValue)
                    .accessibilityHint(action == .stop ? "发送两次 Esc，手机收音状态不变" : "")
                    .disabled(!remote.canControlSkydive(action))
                }
            }
            .padding(4).toolSurface()
        }
        .padding(.bottom, 4)
    }

    private func waveform(_ range: Range<Int>, height: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(range, id: \.self) { index in
                Capsule().fill(mic.state == .recording ? vermilion : Color.secondary.opacity(0.55))
                    .frame(width: voice ? 2 : 3, height: 3 + mic.levels[index] * (height - 4))
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: 336).frame(height: height)
        .accessibilityHidden(true)
    }

    // Local levels show capture only. The receipt comes from the Mac, independently
    // of which microphone the system or an individual app has selected.
    private var macAudioStatus: some View {
        let receipt = macReceipt
        let reading = readerStatus
        let needsAttention = reading?.warning ?? (!remote.audioAvailable || (remote.audioState == .streaming &&
            remote.macInput?.isChanging == false && remote.macInput?.isMicPhone == false))
        return VStack(spacing: 4) {
            HStack(spacing: 6) {
                Text("Mac 系统输入").foregroundStyle(detailInk).fixedSize()
                Text(remote.macInput?.name ?? "未上报")
                    .truncationMode(.middle)
                    .accessibilityIdentifier("mic.macInput")
                if remote.audioAvailable {
                    Divider().frame(height: 12).padding(.horizontal, 4)
                    HStack(spacing: 4) {
                        Image(systemName: receipt.icon).foregroundStyle(receipt.color)
                        Text(receipt.text).accessibilityIdentifier("mic.macReception")
                    }.foregroundStyle(detailInk).layoutPriority(1)
                }
            }.font(.footnote.weight(.medium))
            if reading != nil || remote.macInput?.isMicPhone != true ||
                remote.macInput?.isChanging == true || !remote.audioAvailable {
                HStack(spacing: 4) {
                    if needsAttention {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    Text(reading?.text ?? inputGuidance)
                        .foregroundStyle(needsAttention ? Color.primary : detailInk)
                        .accessibilityIdentifier("mic.inputGuidance")
                }.font(.footnote)
            }
        }
        .lineLimit(1).minimumScaleFactor(0.75)
        .frame(height: 44, alignment: .top)
    }

    private var readerStatus: (text: String, warning: Bool)? {
        guard voice, !switching, remote.audioAvailable, remote.voiceMode,
              let usage = remote.macInputUsage else { return nil }
        let previous = remote.activeID != "main"
        switch usage {
        case .matched:
            return (previous ? "上句输入法使用了 Mic Phone" : "输入法正在使用 Mic Phone", false)
        case .builtIn, .other:
            let mic = usage == .builtIn ? "内置麦克风" : "其他麦克风"
            return ("\(previous ? "上句" : "")输入法使用\(mic)，请选 Mic Phone", true)
        case .idle:
            return ("\(previous ? "上句" : "暂")未检测到应用使用 Mic Phone，请核对快捷键", true)
        case .active:
            return (previous ? "上句有应用使用 Mic Phone，输入法未确认" : "有应用使用 Mic Phone，输入法未确认", false)
        case .unknown:
            return ("无法确认输入法使用的麦克风", false)
        }
    }

    private var macReceipt: (text: String, icon: String, color: Color) {
        let previous = voice && remote.activeID != "main"
        switch remote.macReception {
        case .signal:
            return (previous ? "上句已收到声音" : "Mac 已收到声音", "waveform", .green)
        case .silent:
            return (previous ? "上句收到静音" : "Mac 收到静音", "speaker.slash.fill", .orange)
        case .waiting:
            if remote.macInput == nil { return ("暂无回报", "ellipsis", .secondary) }
            if mic.state == .recording { return ("等待 Mac 确认", "clock", .secondary) }
            return ("等待收音", "clock", .secondary)
        }
    }

    private var inputGuidance: String {
        guard remote.audioAvailable else { return "请在 Mac 的「设备」页检查虚拟麦克风" }
        let app = voice ? "输入法" : "录音应用"
        guard let input = remote.macInput else { return "请在 Mac 上确认系统或\(app)已选 Mic Phone" }
        if input.isChanging { return "正在切换 Mac 系统输入…" }
        if input.isMicPhone { return "\(app)可跟随系统，或单独选择 Mic Phone" }
        if input.automatic && remote.audioState != .streaming {
            return voice ? "语音就绪时将尝试切到 Mic Phone" : "开始收音时将尝试切到 Mic Phone"
        }
        let reason = input.automatic ? "系统未切换" : "自动切换已关"
        return "\(reason)，请在系统或\(app)中选 Mic Phone"
    }

    @ViewBuilder private var micStatus: some View {
        switch mic.state {
        case .ready: Text("语音就绪").foregroundStyle(detailInk)
        case .recording: Text("正在收音").foregroundStyle(accentInk)
        case .permission: Text("等待麦克风授权").foregroundStyle(detailInk)
        case .connecting: Text("正在连接麦克风").foregroundStyle(detailInk)
        case .idle:
            if let message = mic.message ?? remote.audioError {
                Text(message).foregroundStyle(.red)
            } else if !remote.audioAvailable {
                Text("Mac 虚拟麦克风不可用").foregroundStyle(detailInk)
            } else {
                Text(mic.denied ? "请在 iPhone 设置中允许使用麦克风" :
                     "开始后持续使用 iPhone 麦克风，将声音发送到 Mac").foregroundStyle(detailInk)
            }
        }
    }

    private func status(prominent: Bool) -> some View {
        Group {
            if remote.waitingForHeartbeat {
                Text("网络波动，恢复后请重新按下").foregroundStyle(.orange)
            } else if switching {
                Text("正在切换快捷键…").foregroundStyle(accentInk)
                    .accessibilityIdentifier("remote.preset.switching")
            } else if let id = busyID ?? remote.pendingID {
                let key = (frozen ?? buttons).first { $0.id == id }
                let pending = key?.trigger == .tap ? "正在单击" : "正在释放"
                let state = remote.activeID == nil ? pending : (remote.confirmedID == id ? "已按下" : "正在按下")
                Text((key?.keyLabel ?? "") + " · " + state).foregroundStyle(accentInk)
            } else if !remote.canPost {
                Text("请在 Mac 授权模拟按键").foregroundStyle(detailInk)
            } else if buttons.first?.codes.isEmpty == true {
                Text("请在 Mac 上设置主按钮").foregroundStyle(detailInk)
            } else if voice && !remote.voiceAvailable {
                Text("请更新 Mac 上的 Mic Phone 以使用语音输入").foregroundStyle(detailInk)
            } else if voice && !remote.audioAvailable {
                Text("Mac 虚拟麦克风不可用").foregroundStyle(detailInk)
            } else if voice && remote.recoveringVoice {
                Text("正在恢复语音，请先松手").foregroundStyle(.orange)
            } else if voice && mic.state == .idle {
                HStack {
                    Text(mic.message ?? remote.audioError ?? "麦克风待准备").foregroundStyle(.red)
                    if mic.denied {
                        Link("前往设置", destination: URL(string: UIApplication.openSettingsURLString)!)
                    } else {
                        Button { mic.start(voice: true) } label: {
                            Text("重试").frame(minWidth: 44, minHeight: 44)
                        }
                    }
                }
            } else if voice && !canTrigger {
                Text(mic.state == .permission ? "等待麦克风授权" : "正在准备麦克风").foregroundStyle(detailInk)
            } else if voice, let message = mic.message {
                Text(message).foregroundStyle(.orange)
            } else if let error = remote.message {
                Text(error).foregroundStyle(.red)
            } else if remote.restored && (!voice || remote.macInput?.isMicPhone == true) {
                if voice {
                    Text(toggleMain ? "语音已恢复，请再次点击" : "语音已恢复，请重新按住")
                } else {
                    Text("按键已恢复，仅发送按键")
                }
            } else {
                // A release acknowledgement can arrive after switching modes.
                HStack(spacing: 8) {
                    if showRelease && remote.feedback?.kind == .released {
                        Text("已释放").fixedSize()
                    }
                    if voice {
                        Text(remote.macInput?.isMicPhone == true ? "语音就绪" : "手机已就绪")
                    } else {
                        Text("仅发送按键，收音请选择「语音输入」")
                    }
                }.foregroundStyle(detailInk)
            }
        }
        .font(prominent ? .title3.weight(.semibold) : .subheadline.weight(.medium))
        .multilineTextAlignment(.center)
        .lineLimit(2).minimumScaleFactor(0.78).frame(minHeight: 28)
    }

    @ViewBuilder private var auxiliaries: some View {
        let keys = buttons.filter { !$0.isMain }
        let pages = (keys.count + 2) / 3
        if keys.isEmpty {
            Button("设置辅助按钮") { settings = true }.frame(minHeight: 44).disabled(waiting)
        } else {
            if pages > 1 {
                HStack {
                    Button { page -= 1 } label: { Text("上一组").frame(minWidth: 44, minHeight: 44) }
                        .disabled(page == 0)
                    Spacer()
                    Text("\(page + 1) / \(pages)").monospacedDigit().foregroundStyle(detailInk)
                    Spacer()
                    Button { page += 1 } label: { Text("下一组").frame(minWidth: 44, minHeight: 44) }
                        .disabled(page >= pages - 1)
                }.font(.subheadline).disabled(waiting)
            }
            HStack(spacing: 4) {
                ForEach(Array(keys.dropFirst(page * 3).prefix(3).enumerated()), id: \.element.id) { index, button in
                    if index > 0 {
                        Divider().frame(height: 18).accessibilityHidden(true)
                    }
                    let active = busyID == button.id
                    key(button) {
                        HStack(spacing: 6) {
                            Image(systemName: icon(button)).font(.body.weight(.medium))
                            VStack(spacing: 0) {
                                Text(button.title).font(.subheadline.weight(.medium)).lineLimit(2)
                                    .minimumScaleFactor(0.8)
                                if button.codes.isEmpty {
                                    Text("Mac 待设置").font(.caption)
                                } else if repeatsDelete(button) {
                                    Text("长按连删").font(.caption).foregroundStyle(detailInk)
                                } else if button.trigger != .tap {
                                    Text(button.trigger == .hold ? "按住" : "开关").font(.caption)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(active ? accentInk : Color.primary)
                        .background(active ? vermilion.opacity(0.15) : Color.clear, in: Capsule())
                        .contentShape(Rectangle())
                    }
                }
            }
            .padding(4)
            .toolSurface()
        }
    }

    private func repeatsDelete(_ key: RemoteButton) -> Bool {
        voice && !key.isMain && key.trigger == .tap && key.codes == [51]
    }

    private func icon(_ key: RemoteButton) -> String {
        switch key.codes {
        case [53]: return "xmark.circle"
        case [51]: return "delete.left"
        case [36]: return "return"
        case []: return "keyboard.badge.ellipsis"
        default: return "keyboard"
        }
    }

    private func key<L: View>(_ button: RemoteButton, @ViewBuilder label: @escaping () -> L) -> some View {
        let id = button.id
        let trigger = button.isMain ? (toggleMain ? Trigger.toggle : .hold) : button.trigger
        let enabled = remote.activeID == id || (busyID == nil && canTrigger && !button.codes.isEmpty)
        let repeatDelete = repeatsDelete(button)
        return KeyControl(key: button, trigger: trigger, enabled: enabled, repeatsTap: repeatDelete) {
            guard enabled, let token = begin(id) else { return nil }
            return { cancelled in
                guard token == operation else { return }
                if cancelled { remote.cancel() }
                else { end(id) }
            }
        } onClick: {
            if remote.activeID == id { end(id) }
            else if trigger == .tap, busyID == nil, canTrigger {
                // A repeat must never queue behind a slow Mac or follow a remapped key.
                if repeatDelete {
                    guard voice, remote.pendingID == nil, remote.buttons.contains(button) else { return }
                }
                frozen = remote.buttons
                remote.tap(id)
            }
            else { _ = begin(id) }
        } label: { label() }
    }

    private func begin(_ id: String) -> UUID? {
        guard remote.connected, canTrigger, busyID == nil else { return nil }
        let token = UUID()
        frozen = remote.buttons
        remote.begin(id)
        guard remote.activeID == id else { frozen = nil; return nil }
        operation = token
        started = clock
        return token
    }

    private func end(_ id: String) {
        if voice && id == "main" { mic.endVoice() }
        else { remote.end(id) }
    }
}
