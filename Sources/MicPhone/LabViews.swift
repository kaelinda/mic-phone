import AppKit
import SwiftUI
import MicPhoneCore

let orange = Color(red: 0.98, green: 0.31, blue: 0.14)
/// Orange is too light for small text on white, so text uses a darker shade in light mode.
let accentText = Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(red: 1, green: 0.57, blue: 0.4, alpha: 1)
        : NSColor(red: 0.73, green: 0.21, blue: 0.04, alpha: 1)
})

/// `.link` always draws in the system blue, so links use this style to match the app accent.
struct AccentLinkStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(accentText)
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
    }
}

extension ButtonStyle where Self == AccentLinkStyle {
    static var accentLink: AccentLinkStyle { AccentLinkStyle() }
}

struct Brand: View {
    var body: some View {
        Image(systemName: "waveform")
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 36, height: 36)
            .background(orange.gradient, in: RoundedRectangle(cornerRadius: 10))
    }
}

extension View {
    func plate() -> some View {
        padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(.primary.opacity(0.08)))
    }
}

struct ReceiverView: View {
    @ObservedObject var lab: KeyboardLab
    let showPanel: () -> Void
    let releaseAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(spacing: 11) {
                Brand()
                Text("Mic Phone").font(.system(size: 23, weight: .bold))
                Spacer()
                KeyboardPermissionControl(lab: lab)
            }

            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    Label("本机测试键", systemImage: "keyboard").font(.headline)
                    Spacer()
                    if lab.recording {
                        Button("取消") { lab.stopRecording() }
                        Button("保存") { lab.select(lab.preview) }
                            .buttonStyle(.borderedProminent).disabled(lab.preview.isEmpty)
                    } else {
                        Button("测试 Fn") { lab.press(timed: true, testFn: true) }
                            .disabled(!lab.canPress)
                            .help("按所选时长测试 Fn，不修改已保存的快捷键")
                        Button("录制快捷键") { lab.record() }.disabled(lab.busy)
                    }
                }
                if lab.recording {
                    Text(lab.recordingHint).font(.title3).foregroundStyle(orange)
                        .frame(maxWidth: .infinity, minHeight: 32)
                } else {
                    HStack(spacing: 10) {
                        Menu {
                            ForEach(KeyboardLab.presets, id: \.self) { codes in
                                Button(KeyMap.title(codes)) { lab.select(codes) }
                            }
                        } label: {
                            Text(lab.holding ? lab.runTitle : lab.title).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        Picker("时长", selection: $lab.seconds) {
                            Text("1 秒").tag(1)
                            Text("10 秒").tag(10)
                            Text("5 分钟").tag(300)
                        }
                        .labelsHidden().frame(width: 92)
                        Button("定时测试") { lab.press(timed: true) }
                            .buttonStyle(.borderedProminent).disabled(!lab.granted)
                    }
                    .controlSize(.large).disabled(lab.busy)
                }
                Divider()
                Toggle("允许悬浮按钮控制其他前台应用", isOn: $lab.allowExternal)
                    .toggleStyle(.switch).controlSize(.small).disabled(lab.busy)
                Text(lab.allowExternal ? "请切到目标应用再操作。切换应用会释放按键。" :
                        "本窗口检查按下与松开。测试语音唤起时，请在备忘录中用手机按住。")
                    .font(.callout).foregroundStyle(.secondary)
            }.plate()

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("接收窗口", systemImage: "arrow.down.left.square").font(.headline)
                    if !lab.runTitle.isEmpty {
                        Text(lab.runTitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    reception
                }
                HStack(spacing: 18) {
                    reading("发键保持", lab.lastDuration > 0 ? lab.lastDuration : nil,
                            live: lab.holding || lab.remoteStarted != nil)
                    Divider().frame(height: 36)
                    reading("接收时长", lab.observation.duration)
                    Divider().frame(height: 36)
                    reading("时长误差", lab.observation.duration.map { abs(lab.lastDuration - $0) })
                }.frame(maxWidth: .infinity)
                Divider()
                if lab.arrivals.isEmpty {
                    Text(lab.externalRun ? "外部应用接收，本窗口不读取其他应用的按键" : "等待 Mic Phone 发来的键盘事件")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(lab.arrivals) { event in
                                HStack {
                                    Image(systemName: event.down ? "arrow.down.circle.fill" : "arrow.up.circle")
                                        .foregroundStyle(event.down ? orange : .secondary)
                                    Text(event.name)
                                    Spacer()
                                    Text(event.kind).foregroundStyle(.secondary)
                                    Text(String(format: "+%.3f s", event.offset)).monospacedDigit()
                                        .frame(width: 98, alignment: .trailing)
                                }.font(.callout)
                            }
                        }
                    }
                }
            }.frame(maxHeight: .infinity).plate()

            HStack {
                Button("显示悬浮按钮", action: showPanel)
                Spacer()
                Button("立即释放", action: releaseAll).disabled(!lab.holding && lab.remoteStarted == nil)
            }
        }
        .padding(.horizontal, 23).padding(.vertical, 20)
        .frame(width: 536, height: 560)
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(orange)
    }

    @ViewBuilder private var reception: some View {
        if let issue = lab.warning ?? lab.observation.issue {
            Text(issue).foregroundStyle(.red).font(.caption).lineLimit(2)
        } else if lab.externalRun {
            Text(lab.holding ? "已向前台投递" : "已投递释放").foregroundStyle(.secondary)
        } else if lab.remoteStarted != nil {
            Text("手机控制中").foregroundStyle(orange)
        } else if lab.holding {
            Text(lab.receivedDown ? "已收到按下" : "等待按下事件").foregroundStyle(orange)
        } else if lab.pending {
            Text("检查释放事件…").foregroundStyle(.secondary)
        } else if lab.observation.passed {
            Label("按下与释放已配对", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        } else {
            Text("就绪").foregroundStyle(.secondary)
        }
    }

    private func reading(_ label: String, _ value: TimeInterval?, live: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Group {
                if live, let started = lab.started ?? lab.remoteStarted {
                    Elapsed(start: started)
                } else if let value {
                    Text(String(format: "%.3f s", value))
                } else {
                    Text("—")
                }
            }.font(.system(size: 18, weight: .medium)).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct Elapsed: View {
    let start: TimeInterval

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.05)) { _ in
            Text(String(format: "%.2f s", max(0, ProcessInfo.processInfo.systemUptime - start)))
        }
    }
}

struct ControlView: View {
    @ObservedObject var lab: KeyboardLab
    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Image(systemName: "waveform").foregroundStyle(orange)
                Text("Mic Phone").font(.title3.bold())
                Spacer()
                Circle().fill(lab.granted ? Color.green : .secondary).frame(width: 8, height: 8)
            }
            Picker("触发方式", selection: $lab.toggleMode) {
                Text("按住测试").tag(false)
                Text("点击开关").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).disabled(lab.busy)

            Group {
                if let start = lab.started {
                    Elapsed(start: start)
                } else {
                    Text(String(format: "%.2f s", lab.lastDuration))
                }
            }.font(.system(size: 32, weight: .medium)).monospacedDigit()
            ZStack {
                Circle().fill((lab.holding ? orange : Color(white: 0.17)).gradient)
                    .shadow(color: (lab.holding ? orange : .black).opacity(0.15), radius: 6, y: 4)
                Circle().inset(by: 7).stroke(.white.opacity(0.45),
                    style: StrokeStyle(lineWidth: 5, dash: [1, 5]))
                VStack(spacing: 10) {
                    Image(systemName: "keyboard").font(.system(size: 32, weight: .medium))
                    Text(lab.holding ? (lab.toggleMode || lab.timedRun ? "点击释放" : "松开结束") :
                            (lab.toggleMode ? "点击按下" : "按住测试")).font(.headline)
                }.foregroundStyle(.white)
                HoldSurface(lab: lab)
            }
            .frame(width: 158, height: 158)
            .opacity(lab.holding || lab.canPress ? 1 : 0.42)
            Text(lab.holding ? lab.runTitle : lab.title).lineLimit(1).minimumScaleFactor(0.6)
                .font(.headline).foregroundStyle(lab.holding ? orange : .primary)
            Text(lab.warning ?? (!lab.granted ? "请先在主窗口授权" :
                    (lab.allowExternal ? "前台 · " + lab.foreground : "仅在接收窗口前台时可按下")))
                .foregroundStyle(lab.warning == nil ? Color.secondary : .red)
                .multilineTextAlignment(.center).font(.caption).frame(height: 30)
            Button("立即释放") { lab.release() }
                .disabled(!lab.holding).controlSize(.large)
        }
        .padding(20).frame(width: 262, height: 468)
        .background(.regularMaterial).tint(orange)
    }
}

private struct HoldSurface: NSViewRepresentable {
    let lab: KeyboardLab
    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.identifier = .init("MicPhoneHoldButton")
        return view
    }
    func updateNSView(_ view: Surface, context: Context) { view.lab = lab }

    final class Surface: NSView {
        weak var lab: KeyboardLab?
        private var trackingPress = false
        private var releaseCheck: Task<Void, Never>?
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            let p = convert(event.locationInWindow, from: nil)
            guard hypot(p.x - bounds.midX, p.y - bounds.midY) <= bounds.width / 2,
                  let lab else { return }
            if lab.holding && (lab.toggleMode || lab.timedRun) { lab.release(); return }
            guard lab.canPress else { return }
            lab.press()
            trackingPress = lab.holding && !lab.toggleMode
            guard trackingPress, NSEvent.pressedMouseButtons & 1 != 0 else { return }
            let tag = lab.sender.tag
            releaseCheck = Task { [weak self] in
                while let self, self.trackingPress, self.lab?.sender.tag == tag {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    // A menu or a system gesture can swallow mouseUp.
                    if NSEvent.pressedMouseButtons & 1 == 0 && self.lab?.sender.tag == tag {
                        self.finishTracking()
                    }
                }
            }
        }
        private func finishTracking() {
            releaseCheck?.cancel()
            releaseCheck = nil
            if trackingPress { lab?.release() }
            trackingPress = false
        }
        override func mouseUp(with event: NSEvent) { finishTracking() }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { finishTracking() }
        }
    }
}
