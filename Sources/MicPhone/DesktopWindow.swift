import AppKit
import MicPhoneLink
import MicPhoneNetwork
import SwiftUI

enum DesktopPage: String, CaseIterable {
    case overview = "设备概览"
    case shortcuts = "快捷键"
    case microphone = "麦克风"
    case network = "网络监测"
    case diagnostics = "诊断日志"

    var icon: String {
        switch self {
        case .overview: "iphone"
        case .shortcuts: "keyboard"
        case .microphone: "mic"
        case .network: "wifi"
        case .diagnostics: "doc.text"
        }
    }
}

@MainActor final class DesktopNavigation: ObservableObject {
    @Published var page: DesktopPage = .overview
    @Published var requestPermissions = false
}

struct RemoteSettings: View {
    @ObservedObject var navigation: DesktopNavigation
    @ObservedObject var remote: MacRemote
    @ObservedObject var routing: InputRouting
    @ObservedObject var lab: KeyboardLab
    let network: NetworkMonitor
    let showTest: () -> Void
    let releaseAll: () -> Void
    let showMenu: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            content
                .frame(maxWidth: 860, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 28).padding(.bottom, 22)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .tint(orange)
        .background(Color(nsColor: .textBackgroundColor))
        .frame(minWidth: 806, minHeight: 564)
        .ignoresSafeArea(.container, edges: .top)
    }

    @ViewBuilder private var content: some View {
        switch navigation.page {
        case .overview:
            SetupGuide(remote: remote, routing: routing, lab: lab, network: network,
                       navigate: navigate, showTest: showTest, navigation: navigation, releaseAll: releaseAll)
        case .shortcuts:
            VStack(spacing: 10) {
                HStack {
                    Text("快捷键").font(.system(size: 19, weight: .semibold))
                    Spacer()
                    KeyboardPermissionControl(lab: lab)
                    Button("按键测试", action: showTest)
                }.frame(height: 64)
                ButtonMappings(remote: remote, lab: lab)
            }
        case .microphone:
            MicrophonePanel(remote: remote, routing: routing, navigate: navigate)
        case .network:
            NetworkPanel(monitor: network)
        case .diagnostics:
            DiagnosticPanel(log: remote.diagnostics, state: remote.diagnosticState,
                            recheck: remote.recheckMicrophone)
                .onAppear { remote.recheckMicrophone() }
        }
    }

    private func navigate(_ page: DesktopPage) {
        navigation.page = page
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Brand()
                Text("Mic Phone").font(.system(size: 18, weight: .bold))
            }
            .padding(.leading, 8).padding(.top, 55).padding(.bottom, 20)
            ForEach(DesktopPage.allCases, id: \.self) { page in
                if page == .network {
                    Text("工具").font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary).padding(.leading, 12)
                        .padding(.top, 18).padding(.bottom, 4)
                }
                DesktopNavigationButton(title: page.rawValue, icon: page.icon,
                                        selected: navigation.page == page) { navigate(page) }
            }
            Spacer(minLength: 4)
            // Emergency release stays accessible even outside the overview.
            if let issue = lab.remoteIssue {
                Text(issue).font(.callout).foregroundStyle(.red).padding(.horizontal, 8)
            }
            if lab.holding || (lab.remoteStarted != nil && navigation.page != .overview) {
                if let start = lab.remoteStarted {
                    HStack {
                        Text(lab.remoteTitle).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Elapsed(start: start).monospacedDigit().fixedSize()
                    }.font(.callout).padding(.horizontal, 10)
                }
                Button(action: releaseAll) {
                    Label("立即释放", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).controlSize(.large)
            }
            Divider().padding(.top, 5).padding(.bottom, 3)
            DesktopNavigationButton(title: "菜单栏", icon: "menubar.rectangle", selected: false, action: showMenu)
                .help("打开 Mic Phone 菜单栏小窗")
        }
        .padding(.horizontal, 12).padding(.bottom, 14)
        .frame(width: 188)
        .frame(maxHeight: .infinity)
        .background(Color.primary.opacity(0.035))
    }
}

private struct DesktopNavigationButton: View {
    let title: String
    let icon: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let accent = accentText
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(selected ? accent : .secondary).frame(width: 20)
                Text(title).font(.system(size: 14, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? accent : .primary)
            }
            .padding(.horizontal, 11).frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
            .background(selected ? orange.opacity(0.13) : Color.primary.opacity(hovering ? 0.06 : 0),
                        in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
