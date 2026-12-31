import AppKit
import CoreImage.CIFilterBuiltins
import MicPhoneCore
import MicPhoneLink
import MicPhoneNetwork
import SwiftUI

enum RemoteLayout {
    private static let defaultsKey = "remoteButtons.v1"

    static func load(primary: [CGKeyCode]) -> [RemoteButton] {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let buttons = try? JSONDecoder().decode([RemoteButton].self, from: data),
           buttons.first?.isMain == true { return buttons }

        func button(_ title: String, _ codes: [CGKeyCode], main: Bool = false) -> RemoteButton {
            RemoteButton(id: main ? "main" : UUID().uuidString, title: title,
                         keyLabel: codes.isEmpty ? "未设置" : KeyMap.title(codes),
                         trigger: main ? .hold : .tap, codes: codes)
        }
        return [button("主按钮", primary, main: true), button("取消", [53]),
                button("删除", [51]), button("发送", [36])]
    }

    static func save(_ buttons: [RemoteButton]) {
        if let data = try? JSONEncoder().encode(buttons) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}

struct DriverSetup: View {
    @ObservedObject var log: MacDiagnostics
    let recheck: () -> Void
    var audioBusy = false
    var showAdvice = true
    @State private var openFailed = false

    private var package: URL? {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return Bundle.main.url(forResource: "MicPhoneDriver", withExtension: "pkg")
    }

    private var versions: String {
        if log.inspecting { return "正在检查驱动文件…" }
        let installed = log.driverInstalled ? "已安装 \(log.installedDriverVersion ?? "版本未知")" : "未安装驱动"
        guard let bundled = log.bundledDriverVersion, package != nil else { return installed }
        return "\(installed)  ·  App 内置 \(bundled)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !log.inspecting {
                if log.driverNeedsInstall || showAdvice {
                    Text(log.driverInstalled ? log.advice : "使用 iPhone 收音需在这台 Mac 上安装驱动，按系统提示授权即可。只用键盘遥控可跳过。")
                }
                if package == nil {
                    Text("缺少内置安装包。请用 ./scripts/build-app.sh 重新构建并打开 Mic Phone.app。")
                        .textSelection(.enabled)
                } else if audioBusy && log.driverAction != nil {
                    Text("请先退出语音输入或停止收音，再安装驱动。")
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(versions).fixedSize()
                    Spacer(minLength: 8)
                    actions
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(versions)
                    actions
                }
            }
        }
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var actions: some View {
        HStack {
            if !log.inspecting, let action = log.driverAction, let package {
                Button(action.rawValue) {
                    openFailed = !NSWorkspace.shared.open(package)
                    log.installerOpened(!openFailed)
                }
                .disabled(audioBusy)
                .buttonStyle(.borderedProminent)
                .alert("无法打开驱动安装包", isPresented: $openFailed) {
                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([package]) }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("请在访达中用系统的“安装器”打开 MicPhoneDriver.pkg。")
                }
            }
            Button("重新检测", action: recheck).disabled(log.inspecting)
        }
        .foregroundStyle(.primary).fixedSize()
    }
}

struct PairingImage: View {
    let code: String

    var body: some View {
        Group {
            if let image = Self.generate(code) {
                Image(decorative: image, scale: 1).interpolation(.none).resizable().scaledToFit()
                    .accessibilityLabel("一次性配对二维码")
            } else {
                Text("生成失败，请刷新二维码").foregroundStyle(.red)
            }
        }
        .padding(14).frame(width: 200, height: 200)
        .background(.white, in: RoundedRectangle(cornerRadius: 14))
    }

    static func generate(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}

struct RemoteStatus: View {
    @ObservedObject var remote: MacRemote
    @ObservedObject var lab: KeyboardLab
    let releaseAll: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            Circle().fill(remote.connected ? .green : Color.secondary).frame(width: 8, height: 8)
            if let issue = lab.remoteIssue {
                Text(issue).foregroundStyle(.red)
            } else if let start = lab.remoteStarted {
                Text("\(lab.remoteTitle) 已按下").lineLimit(1).foregroundStyle(orange)
                Elapsed(start: start).monospacedDigit()
            } else {
                Text(remote.status).lineLimit(2)
            }
            Spacer()
            Button("立即释放", action: releaseAll)
                .disabled(lab.remoteStarted == nil && !lab.holding)
        }
    }
}
