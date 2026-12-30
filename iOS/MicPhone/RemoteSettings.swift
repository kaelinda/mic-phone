import MicPhoneLink
import SwiftUI

struct RemoteSettings: View {
    @ObservedObject var remote: PhoneRemote
    @Environment(\.dismiss) private var dismiss
    @AppStorage("haptics") private var haptics = true
    @AppStorage("stayAwake") private var stayAwake = false
    @AppStorage("toggleMain") private var toggleMain = false
    @State private var removing: KnownMac?
    @State private var scan = false

    var body: some View {
        NavigationStack {
            Form {
                Section("连接") {
                    LabeledContent(remote.macName.isEmpty ? "Mac" : remote.macName, value: remote.status)
                    if let message = remote.message {
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }
                    if remote.connected {
                        Button("断开连接") { remote.disconnect() }
                    } else if remote.canReconnect {
                        Button(remote.retryAt == nil ? "重新连接" : "立即重试") { remote.reconnect() }
                    }
                    Button(remote.paired ? "扫码添加 Mac" : "扫描配对二维码") { scan = true }
                        .disabled(!remote.canSwitchMac)
                    if let current = remote.knownMacs.first {
                        Button("解除配对", role: .destructive) { removing = current }
                            .disabled(remote.isPairing)
                    }
                }
                if remote.knownMacs.count > 1 { otherMacs }
                Section {
                    Toggle("主按钮点击开关", isOn: $toggleMain).accessibilityIdentifier("settings.toggleMain")
                    Toggle("按键震动", isOn: $haptics)
                    Toggle("连接时保持屏幕常亮", isOn: $stayAwake)
                    if let main = remote.buttons.first(where: \.isMain) {
                        LabeledContent("主按钮", value: main.keyLabel)
                    }
                } header: {
                    Text("遥控器")
                } footer: {
                    Text("打开「主按钮点击开关」后，点一下主按钮开始，再点一下结束。关闭时按住主按钮说话或触发按键，松手结束。按键保持按下时屏幕会自动常亮。锁屏或离开 App 将释放按键。")
                }
                if remote.connected {
                    Section {
                        ForEach(remote.buttons.filter { !$0.isMain }) { button in
                            NavigationLink {
                                ButtonEditor(remote: remote, button: button)
                            } label: {
                                LabeledContent(button.title, value: "\(button.keyLabel) · \(button.trigger.label)")
                            }
                        }
                        if remote.buttons.count < 13 {
                            NavigationLink {
                                ButtonEditor(remote: remote, button: nil)
                            } label: {
                                Label("添加辅助按钮", systemImage: "plus.circle")
                            }
                        }
                    } header: {
                        Text("辅助按钮")
                    } footer: {
                        Text("最多 12 个。请在 Mac 上为每个按钮录制快捷键，配置会同步到 iPhone。")
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .sheet(isPresented: $scan) { PairingView(pair: remote.pair) }
            .confirmationDialog("解除与「\(removing?.name ?? "")」的配对？", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }
            ), titleVisibility: .visible, presenting: removing) { mac in
                Button("解除配对", role: .destructive) { remote.forgetMac(mac.id) }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("下次连接这台 Mac 需要重新扫码。其他配对会保留。")
            }
        }
    }

    private var otherMacs: some View {
        Section {
            ForEach(remote.knownMacs.filter { !$0.current }) { mac in
                HStack {
                    Label(mac.name, systemImage: "laptopcomputer")
                        .lineLimit(2).truncationMode(.middle)
                    Spacer()
                    if mac.nearby {
                        Button(remote.connected ? "切换" : "连接") {
                            remote.connectMac(mac.id)
                            dismiss()
                        }
                        .buttonStyle(.borderless)
                        .disabled(!remote.canSwitchMac)
                    } else {
                        Text("未发现").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Menu {
                        Button("解除配对", role: .destructive) { removing = mac }
                    } label: {
                        Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("\(mac.name) 的更多操作")
                    .disabled(remote.isPairing)
                }
            }
        } header: {
            Text("其他已配对的 Mac")
        } footer: {
            Text("在同一局域网发现电脑后即可连接。切换电脑会断开当前连接。")
        }
    }
}

private struct ButtonEditor: View {
    @ObservedObject var remote: PhoneRemote
    @State private var button: RemoteButton?
    @State private var title: String
    @State private var trigger: Trigger
    @State private var deleting = false
    @Environment(\.dismiss) private var dismiss

    init(remote: PhoneRemote, button: RemoteButton?) {
        self.remote = remote
        _button = State(initialValue: button)
        _title = State(initialValue: button?.title ?? "")
        _trigger = State(initialValue: button?.trigger ?? .tap)
    }

    private var changedOnMac: Bool {
        guard let button else { return remote.buttons.count >= 13 }
        return remote.buttons.first { $0.id == button.id } != button
    }

    var body: some View {
        Form {
            if changedOnMac {
                Text("Mac 已更新按钮，请返回后重新编辑。").foregroundStyle(.red)
            }
            Section {
                TextField("按钮名称", text: $title)
                Picker("触发方式", selection: $trigger) {
                    ForEach(Trigger.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                LabeledContent("快捷键", value: button?.keyLabel ?? "待设置")
            } footer: {
                Text("名称为 1 至 12 个字符。保存后请在 Mac 上设置对应按键。")
            }
            if let button {
                Button("删除按钮", role: .destructive) { deleting = true }
                    .confirmationDialog("删除「\(button.title)」？", isPresented: $deleting, titleVisibility: .visible) {
                        Button("删除按钮", role: .destructive) {
                            guard remote.connected, !changedOnMac else { return }
                            remote.edit(.delete(id: button.id))
                            dismiss()
                        }
                    }
            }
        }
        .disabled(!remote.connected || changedOnMac)
        .navigationTitle(button == nil ? "添加辅助按钮" : "编辑辅助按钮")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    guard remote.connected, !changedOnMac, let value = RemoteButton.cleanTitle(title) else { return }
                    if let button {
                        remote.edit(.update(id: button.id, title: value, trigger: trigger))
                    } else {
                        remote.edit(.add(title: value, trigger: trigger))
                    }
                    dismiss()
                }.disabled(!remote.connected || changedOnMac || RemoteButton.cleanTitle(title) == nil)
            }
        }
    }
}
