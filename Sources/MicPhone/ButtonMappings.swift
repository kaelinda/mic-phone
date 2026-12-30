import AppKit
import MicPhoneCore
import MicPhoneLink
import SwiftUI

struct ButtonMappings: View {
    @ObservedObject var remote: MacRemote
    @ObservedObject var lab: KeyboardLab
    @State private var editing: Mapping?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                primary
                skydive
                auxiliary
            }
            .padding(1)
            .disabled(lab.busy && editing == nil)
        }
        .sheet(item: $editing) { mapping in
            ButtonEditor(remote: remote, lab: lab, original: mapping, draft: mapping.button)
        }
    }

    private var primary: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("主按钮预设").font(.system(size: 15, weight: .semibold))
                Text("\(remote.presets.count) / \(ShortcutPreset.limit)").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button {
                    editing = .preset(ShortcutPreset(title: "", keyLabel: "未设置", codes: []))
                } label: {
                    Label("添加预设", systemImage: "plus")
                }
                .buttonStyle(.accentLink)
                .disabled(remote.presets.count >= ShortcutPreset.limit)
            }
            if remote.presets.isEmpty {
                Text("添加一个单键或组合键，即可在 iPhone 上使用语音输入和键盘遥控。")
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(remote.presets) { preset in
                        if preset.id != remote.presets.first?.id { Divider() }
                        PresetRow(remote: remote, preset: preset) { editing = .preset(preset) }
                    }
                }
                .desktopGroup()
                Text("在 Mac 上配置，在 iPhone 上切换。语音输入的快捷键需与输入法的长按设置一致。")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.disabled(!remote.canEditPresets)
    }

    private var skydive: some View {
        HStack(spacing: 11) {
            DesktopIcon("waveform")
            Toggle(isOn: Binding(get: { remote.skydiveEnabled }, set: remote.setSkydiveEnabled)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Skydive 遥控").font(.system(size: 15, weight: .semibold))
                    Text("在 iPhone「无线麦克风」页显示遥控按钮。请先确认 Control + 空格能唤起 Skydive。")
                        .font(.callout).foregroundStyle(.secondary)
                    if remote.skydiveEnabled {
                        Text("「停止任务」会连发两次 Esc。编辑草稿时请在 Skydive 里点「停止」，避免清空草稿。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .accessibilityIdentifier("skydive.enabled")
        }
        .padding(.vertical, 12)
        .desktopGroup()
    }

    private var auxiliary: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("辅助按钮").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button {
                    editing = .auxiliary(RemoteButton(id: UUID().uuidString, title: "", keyLabel: "未设置",
                                                      trigger: .tap, codes: []))
                } label: {
                    Label("添加按钮", systemImage: "plus")
                }
                .buttonStyle(.accentLink)
                .disabled(remote.buttons.count >= 13)
            }
            let buttons = remote.buttons.dropFirst()
            if !buttons.isEmpty {
                VStack(spacing: 0) {
                    ForEach(buttons) { button in
                        if button.id != buttons.first?.id { Divider() }
                        MappingButton(edit: { editing = .auxiliary(button) }) {
                            Text(button.title).lineLimit(1).help(button.title).layoutPriority(1)
                            Spacer(minLength: 0)
                            Text(button.trigger.label).font(.callout).foregroundStyle(.secondary)
                            if button.codes.isEmpty {
                                Text("未设置").foregroundStyle(.secondary)
                            } else {
                                DesktopKeyCap(label: button.keyLabel)
                            }
                        }
                    }
                }
                .desktopGroup()
            } else {
                Text("添加常用快捷键，在手机上单独触发。").foregroundStyle(.secondary)
            }
        }
    }
}

private struct MappingButton<Content: View>: View {
    let edit: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var hovered = false

    var body: some View {
        Button(action: edit) {
            HStack(spacing: 10) {
                content()
                Image(systemName: "chevron.right").font(.callout.weight(.medium))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .font(.system(size: 14))
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
            .background {
                if hovered {
                    RoundedRectangle(cornerRadius: 9)
                        .fill(.primary.opacity(0.05)).padding(.horizontal, -8).padding(.vertical, 3)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityHint("编辑名称和快捷键")
    }
}

private struct PresetRow: View {
    @ObservedObject var remote: MacRemote
    let preset: ShortcutPreset
    let edit: () -> Void
    @State private var confirmRemoval = false

    private var selected: Bool { remote.selectedPresetID == preset.id }
    private var isDefault: Bool { remote.defaultPresetID == preset.id }

    var body: some View {
        HStack(spacing: 8) {
            MappingButton(edit: edit) {
                DesktopIcon("keyboard", color: selected ? orange : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(preset.title).fontWeight(selected ? .medium : .regular)
                            .lineLimit(1).help(preset.title)
                        if selected {
                            Text(remote.connected && remote.desktopMode.needsKeys ? "手机当前" : "当前")
                                .font(.caption.weight(.semibold)).fixedSize()
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    if isDefault {
                        Text("默认预设").font(.callout).foregroundStyle(.secondary)
                            .help("首次使用或删除当前预设时，自动选用默认预设。")
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                DesktopKeyCap(label: preset.keyLabel)
            }
            Menu {
                Button("设为默认") { remote.makeDefaultPreset(preset.id) }.disabled(isDefault)
                Divider()
                Button("上移") { remote.movePreset(preset.id, by: -1) }
                    .disabled(remote.presets.first?.id == preset.id)
                Button("下移") { remote.movePreset(preset.id, by: 1) }
                    .disabled(remote.presets.last?.id == preset.id)
                Divider()
                Button("删除预设…", role: .destructive) { confirmRemoval = true }
            } label: {
                Label("更多操作", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("\(preset.title) 的更多操作")
            .help("设为默认、调整顺序或删除预设")
        }
        .confirmationDialog("删除预设「\(preset.title)」？", isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button("删除", role: .destructive) { remote.deletePreset(preset.id) }
                .disabled(!remote.canEditPresets)
        } message: {
            if remote.presets.count == 1 {
                Text("删除后，需重新添加预设才能使用主按钮。")
            } else if selected {
                Text("手机将切换到默认预设。")
            }
        }
    }
}

// Keep the editor bound to the item it opened, even if the phone switches presets.
private enum Mapping: Identifiable {
    case preset(ShortcutPreset)
    case auxiliary(RemoteButton)

    var id: String {
        switch self {
        case .preset(let preset): return preset.id.uuidString
        case .auxiliary(let button): return button.id
        }
    }

    var button: RemoteButton {
        switch self {
        case .preset(let preset):
            return RemoteButton(id: "main", title: preset.title, keyLabel: preset.keyLabel,
                                trigger: .hold, codes: preset.codes)
        case .auxiliary(let button):
            return button
        }
    }
}

private struct ButtonEditor: View {
    @ObservedObject var remote: MacRemote
    @ObservedObject var lab: KeyboardLab
    let original: Mapping
    @State var draft: RemoteButton
    @Environment(\.dismiss) private var dismiss
    @State private var confirmRemoval = false
    @State private var saveFailed = false

    private var adding: Bool { original.button.title.isEmpty }
    private var changed: Bool {
        switch original {
        case .preset(let preset):
            if adding { return remote.presets.count >= ShortcutPreset.limit }
            return remote.presets.first(where: { $0.id == preset.id }) != preset
        case .auxiliary(let button):
            if adding { return remote.buttons.count >= 13 }
            return remote.buttons.first(where: { $0.id == button.id }) != button
        }
    }

    private var issue: String? {
        if changed { return "配置已更新，请取消后重新编辑。" }
        if draft.isMain && !remote.canEditPresets { return "请先松开按键，再保存预设。" }
        guard !draft.title.isEmpty else { return nil }
        guard let title = RemoteButton.cleanTitle(draft.title) else { return "名称请输入 1 至 12 个字符。" }
        if case .preset(let preset) = original, remote.presets.contains(where: {
            $0.id != preset.id && $0.title.caseInsensitiveCompare(title) == .orderedSame
        }) {
            return "已有同名预设，请换一个名称。"
        }
        return nil
    }

    private var hint: String {
        if draft.codes.isEmpty { return "设置快捷键后即可在 iPhone 上使用。" }
        if draft.isMain { return "在 iPhone 上切换预设和触发方式。" }
        switch draft.trigger {
        case .hold: return "在 iPhone 上按住多久，Mac 就保持多久。"
        case .toggle: return "轻点一次按下，再点一次松开。"
        case .tap: return "轻点一次，Mac 会按下并立即松开。"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text((adding ? "添加" : "编辑") + (draft.isMain ? "主按钮预设" : "辅助按钮"))
                    .font(.title2.bold())
                if draft.isMain {
                    Spacer()
                    Menu("快捷键模板") {
                        template("微信输入法", code: 0x3F, title: "微信 Fn")
                        template("豆包输入法", code: 0x3E, title: "豆包 右⌃")
                        template("豆包输入法", code: 0x36, title: "豆包 右⌘")
                    }
                    .fixedSize()
                    .disabled(lab.busy || changed || !remote.canEditPresets)
                    .help("填入名称和快捷键，保存后生效。")
                }
            }
            if draft.isMain {
                Text("语音输入时，快捷键需与输入法的长按设置一致。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            LabeledContent("名称") {
                TextField("1 至 12 个字符", text: $draft.title).textFieldStyle(.roundedBorder)
            }.disabled(lab.recording)
            if !draft.isMain {
                Picker("触发方式", selection: $draft.trigger) {
                    ForEach(Trigger.allCases, id: \.self) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented).disabled(lab.recording)
            }
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    if lab.recording {
                        Text(lab.recordingHint).foregroundStyle(orange)
                        Spacer()
                        Button("停止录制") { lab.stopRecording() }
                        Button("使用") { setKeys(lab.preview) }.disabled(lab.preview.isEmpty)
                    } else {
                        Text(draft.keyLabel)
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundStyle(draft.codes.isEmpty ? orange : .primary)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                        Spacer()
                        Menu("常用键") {
                            ForEach(KeyboardLab.presets + [[53], [51], [36], [49]], id: \.self) { codes in
                                Button(KeyMap.title(codes)) { setKeys(codes) }
                            }
                        }.fixedSize()
                        Button("录制快捷键") { lab.record(in: NSApp.keyWindow) }.disabled(lab.busy)
                    }
                }
                HStack {
                    Text(hint).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("试按 1 秒") { lab.testDraft(draft.codes) }
                        .disabled(!lab.canPress || draft.codes.isEmpty)
                        .help("在接收窗口检查按下与松开。测试语音唤起请先保存，切到输入框后用手机按住。")
                }
            }
            .padding(.vertical, 14)
            .desktopGroup()
            if let issue {
                Text(issue).foregroundStyle(.red)
            } else if saveFailed {
                Text("未能保存，请检查名称和快捷键后重试。").foregroundStyle(.red)
            }
            HStack {
                if !adding && !draft.isMain {
                    Button("删除按钮", role: .destructive) { confirmRemoval = true }
                        .disabled(lab.busy || changed)
                        .confirmationDialog("删除此辅助按钮？", isPresented: $confirmRemoval) {
                            Button("删除", role: .destructive) {
                                guard !lab.busy, !changed else { return }
                                remote.setButtons(remote.buttons.filter { $0.id != draft.id })
                                dismiss()
                            }
                        }
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存", action: save).keyboardShortcut(.defaultAction)
                    .disabled(lab.busy || issue != nil || draft.title.isEmpty || (draft.isMain && draft.codes.isEmpty))
            }
        }
        .padding(22).frame(width: 460).tint(orange)
        .onChange(of: draft) { saveFailed = false }
        .onDisappear { lab.stopRecording() }
    }

    private func template(_ inputMethod: String, code: CGKeyCode, title: String) -> some View {
        Button("\(inputMethod) · \(KeyMap.name(code))") {
            draft.title = title
            setKeys([code])
        }
    }

    private func setKeys(_ codes: [CGKeyCode]) {
        draft.codes = codes
        draft.keyLabel = KeyMap.title(codes)
        lab.stopRecording()
    }

    private func save() {
        guard !lab.busy, issue == nil, let title = RemoteButton.cleanTitle(draft.title) else { return }
        switch original {
        case .preset(var preset):
            preset.title = title
            preset.codes = draft.codes
            preset.keyLabel = draft.keyLabel
            guard remote.savePreset(preset) else {
                saveFailed = true
                return
            }
        case .auxiliary:
            var buttons = remote.buttons
            draft.title = title
            if adding {
                buttons.append(draft)
            } else if let index = buttons.firstIndex(where: { $0.id == draft.id }) {
                buttons[index] = draft
            }
            remote.setButtons(buttons)
        }
        dismiss()
    }
}
