import AppKit
import MicPhoneLink
import SwiftUI

/// An example, not a substitute for the system switch.
private struct SwitchExample: View {
    private enum Phase: CaseIterable { case start, hover, press, enabled }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 30, height: 30)
            Text("Mic Phone").font(.system(size: 14, weight: .medium))
            Spacer()
            Text("示意").font(.caption).foregroundStyle(.secondary)
            if reduceMotion {
                toggle(.enabled)
            } else {
                PhaseAnimator(Phase.allCases) { phase in
                    toggle(phase)
                } animation: { phase in
                    switch phase {
                    case .start: .linear(duration: 0.1).delay(1.8)
                    case .hover: .easeInOut(duration: 0.58).delay(0.35)
                    case .press: .easeInOut(duration: 0.15)
                    case .enabled: .smooth(duration: 0.3)
                    }
                }
            }
        }
        .padding(.horizontal, 11).frame(height: 52)
        .background(.background.opacity(0.9), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.1)))
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func toggle(_ phase: Phase) -> some View {
        let on = phase == .enabled
        return ZStack {
            Capsule().fill(on ? Color.blue : Color.secondary.opacity(0.38))
                .frame(width: 34, height: 20)
                .overlay {
                    Circle().fill(.white).shadow(color: .black.opacity(0.18), radius: 1, y: 1)
                        .frame(width: 16, height: 16).offset(x: on ? 7 : -7)
                }
            Circle().stroke(orange, lineWidth: 2).frame(width: 27, height: 27)
                .scaleEffect(on ? 1.55 : 0.75).opacity(phase == .press ? 1 : 0)
            Image(systemName: "cursorarrow").font(.system(size: 17, weight: .bold))
                .foregroundStyle(.black).shadow(color: .white, radius: 1)
                .scaleEffect(phase == .press ? 0.77 : 1)
                .offset(x: phase == .start ? -36 : 6, y: phase == .start ? 16 : 10)
                .opacity(on || reduceMotion ? 0 : 1)
        }
        .frame(width: 42)
    }
}

/// Native file-URL dragging works on the first press, even while Settings is
/// frontmost. The rest of the borderless panel is still movable.
private struct AppDragSource: NSViewRepresentable {
    let dropped: () -> Void

    func makeNSView(context: Context) -> SourceView { SourceView() }
    func updateNSView(_ view: SourceView, context: Context) { view.dropped = dropped }

    final class SourceView: NSView, NSDraggingSource {
        var dropped: (() -> Void)?
        private var start: CGPoint?
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func mouseDown(with event: NSEvent) { start = event.locationInWindow }
        override func mouseUp(with event: NSEvent) { start = nil }

        override func mouseDragged(with event: NSEvent) {
            let point = event.locationInWindow
            guard let start, hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
            self.start = nil
            let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
            let cursor = convert(point, from: nil)
            item.setDraggingFrame(CGRect(x: cursor.x - 24, y: cursor.y - 24, width: 48, height: 48),
                                  contents: NSApp.applicationIconImage)
            let session = beginDraggingSession(with: [item], event: event, source: self)
            session.animatesToStartingPositionsOnCancelOrFail = true
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? [.copy, .link, .generic] : []
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            if !operation.isEmpty { dropped?() }
        }
    }
}

struct PermissionHint: View {
    let pane: PrivacyPane
    @ObservedObject var assistant: PermissionAssistant
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dropped = false

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 6) {
                Image(systemName: "lock.open").foregroundStyle(orange)
                Text(pane == .keyboard ? "允许模拟按键" : "允许本地网络").font(.headline)
                Spacer()
                Button(action: assistant.close) {
                    Image(systemName: "xmark").frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("关闭引导")
            }

            if let help = assistant.connectionHelp {
                Label(assistant.approved ? "本地网络已就绪" : "连接尚未就绪",
                      systemImage: assistant.approved ? "wifi" : "wifi.exclamationmark")
                    .font(.system(size: 16, weight: .semibold))
                if !assistant.approved {
                    Text(help).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                switchInstructions
            }
            if let message = assistant.message, !assistant.approved {
                Text(message).font(.callout).foregroundStyle(accentText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("返回 Mic Phone") {
                    assistant.returned()
                    NSApp.activate()
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                if assistant.approved {
                    Label("已开启", systemImage: "checkmark.circle.fill").foregroundStyle(.primary, .green)
                } else if assistant.connectionHelp == nil {
                    Button("我已开启", action: assistant.check).buttonStyle(.borderedProminent)
                }
            }
            .frame(height: 24)
        }
        .padding(16).frame(width: 304).fixedSize(horizontal: false, vertical: true).tint(orange)
    }

    @ViewBuilder private var switchInstructions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: assistant.openSettings) {
                HStack(spacing: 4) {
                    Text("隐私与安全性  ›  \(pane.title)")
                    Image(systemName: "arrow.up.right").font(.caption2)
                }
            }
            .font(.callout).buttonStyle(.accentLink).help("重新打开系统设置")
            Text("打开 Mic Phone 右侧的开关").font(.system(size: 16, weight: .semibold))
        }
        SwitchExample()
        if pane == .keyboard && Bundle.main.bundleURL.pathExtension == "app" {
            dragTarget
        }
    }

    private var dragTarget: some View {
        HStack(spacing: 8) {
            if assistant.settingsOnLeft { arrow }
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(dropped ? "检查开关" : "列表里找不到？").fontWeight(.medium)
                Text(dropped ? "按系统提示确认添加" : "把这个图标拖进设置列表")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if !assistant.settingsOnLeft { arrow }
        }
        .padding(.horizontal, 10).frame(height: 72)
        .background(orange.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(orange.opacity(0.55),
                                                                style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .overlay { AppDragSource { dropped = true } }
        .help("将 \(Bundle.main.bundlePath) 拖入系统设置中的应用列表")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("将 Mic Phone 拖入设置列表。也可以用列表下的加号选择当前 App。")
    }

    @ViewBuilder private var arrow: some View {
        let icon = Image(systemName: assistant.settingsOnLeft ? "arrow.left" : "arrow.right")
            .font(.system(size: 16, weight: .bold)).foregroundStyle(orange)
        if reduceMotion { icon } else {
            PhaseAnimator([false, true]) { move in
                icon.offset(x: move ? (assistant.settingsOnLeft ? -4 : 4) : 0)
            } animation: { _ in .easeInOut(duration: 0.7).delay(0.25) }
        }
    }
}

struct PermissionInstructions: View {
    let pane: PrivacyPane
    @ObservedObject var lab: KeyboardLab
    var network: MacRemote?
    var pairing = false
    @EnvironmentObject private var assistant: PermissionAssistant
    @State private var checked = false
    @State private var troubleshooting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("打开系统设置后，跟着浮窗开启「\(pane.title)」中的 Mic Phone。")
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("打开系统设置") {
                    checked = false
                    if let network { assistant.network(network, pairing: pairing) }
                    else { assistant.keyboard() }
                }.buttonStyle(.borderedProminent)
                Button("重新检查") {
                    if let network { network.retryLocalNetwork(pairing: pairing) }
                    else { lab.checkPermission() }
                    checked = true
                }
            }
            if checked && pane == .keyboard {
                Text("尚未检测到按键权限，请确认开启的是当前这份 App。")
                    .foregroundStyle(accentText).fixedSize(horizontal: false, vertical: true)
            }
            if pane == .keyboard {
                Button("找不到 Mic Phone，或已开启仍未生效？") { troubleshooting = true }
                    .buttonStyle(.accentLink)
                    .popover(isPresented: $troubleshooting) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("拖动浮窗里的 App 图标，或点击系统设置列表下方的「＋」添加。若有多个同名版本，请核对路径。")
                                .fixedSize(horizontal: false, vertical: true)
                            Text(Bundle.main.bundlePath).textSelection(.enabled).foregroundStyle(.secondary)
                            Button("在访达中显示当前 App") {
                                troubleshooting = false
                                NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                            }
                        }
                        .font(.callout).padding(16).frame(width: 340)
                    }
            }
        }
    }
}
