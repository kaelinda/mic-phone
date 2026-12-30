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
    @State private var openFailed = false

    private var package: URL? {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return Bundle.main.url(forResource: "MicPhoneDriver", withExtension: "pkg")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if log.inspecting {
                Text("正在检查驱动文件…")
            } else if log.driverInstalled {
                Text(log.advice)
            } else {
                Text("使用 iPhone 收音需在这台 Mac 上安装驱动，按系统提示授权即可。只用键盘遥控可跳过。")
            }
            if !log.inspecting && log.driverNeedsInstall && package == nil {
                Text("缺少内置安装包。请用 ./scripts/build-app.sh 重新构建并打开 Mic Phone.app。")
                    .textSelection(.enabled)
            }
        }
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        HStack {
            if !log.inspecting, log.driverNeedsInstall, let package {
                Button(log.driverInstalled ? "重新安装…" : "安装驱动…") {
                    openFailed = !NSWorkspace.shared.open(package)
                    log.installerOpened(!openFailed)
                }
                .buttonStyle(.borderedProminent)
                .alert("无法打开驱动安装包", isPresented: $openFailed) {
                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([package]) }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("请在访达中用系统的“安装器”打开 MicPhoneDriver.pkg。")
                }
            }
            if log.driverNeedsInstall {
                Button("重新检测", action: recheck).disabled(log.inspecting)
            } else {
                Button("重新检测", action: recheck).buttonStyle(.borderedProminent).disabled(log.inspecting)
            }
        }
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
