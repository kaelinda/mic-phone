import MicPhoneNetwork
import SwiftUI

private extension LineKind {
    var icon: String {
        switch self {
        case .ethernet: return "cable.connector"
        case .iphoneUSB: return "iphone"
        case .wifi: return "wifi"
        case .hotspot: return "personalhotspot"
        case .bluetooth: return "antenna.radiowaves.left.and.right"
        case .tunnel: return "lock.shield"
        case .other: return "network"
        }
    }
}

private extension LineHealth {
    var color: Color {
        switch self {
        case .healthy: return .green
        case .partial, .suspect, .slow: return .orange
        case .unreachable: return .red
        case .unknown: return .secondary
        }
    }

    var title: String {
        switch self {
        case .healthy: return "外网可达"
        case .partial: return "部分站点异常"
        case .suspect(let n): return "待确认 \(n)/3"
        case .unreachable: return "两站连续失败"
        case .slow: return "持续高延迟"
        case .unknown: return "未测得"
        }
    }
}

extension NetworkHistory {
    func menuTitle(allowMetered: Bool) -> String {
        guard let line = snapshot.primaryLine else { return snapshot.lines.isEmpty ? " 无线路" : " 待确认" }
        if !snapshot.canCheck(line, allowMetered: allowMetered) { return " 已暂停" }
        switch current?.health {
        case .partial: return " 部分异常"
        case .suspect: return " 待确认"
        case .slow: return " 高延迟"
        case .unreachable: return " 访问失败"
        default: return current?.latency.map { " \($0) ms" } ?? " —"
        }
    }
}

struct NetworkShortcut: View {
    @ObservedObject var monitor: NetworkMonitor
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack {
                Label("网络监测", systemImage: "network")
                    .foregroundStyle(hovering ? accentText : .primary)
                Spacer()
                if let line = monitor.history.snapshot.primaryLine {
                    Text(line.kind.title).foregroundStyle(.secondary)
                }
                if monitor.enabled {
                    if let current = monitor.history.current {
                        Circle().fill(current.health.color).frame(width: 7, height: 7)
                    }
                    Text(monitor.history.menuTitle(allowMetered: monitor.allowMetered))
                        .font(.caption).monospacedDigit()
                }
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
            }
            .frame(minHeight: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(monitor.history.current?.notice ?? "查看线路和最近的检测结果")
    }
}

struct NetworkPanel: View {
    @ObservedObject var monitor: NetworkMonitor
    var back: (() -> Void)?
    @State private var selected: String?
    @State private var tab = Section.details
    @State private var showOptions = false
    @State private var showMissing = false
    @State private var requestedCheck = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Section { case lines, details, events }

    private var compact: Bool { back != nil }
    private var history: NetworkHistory { monitor.history }
    private var snapshot: NetworkSnapshot { history.snapshot }
    private var lines: [NetworkLine] {
        let rest = snapshot.lines.filter { $0.id != snapshot.primary }
        return [snapshot.primaryLine].compactMap { $0 } + LineKind.allCases.flatMap { kind in
            rest.filter { $0.kind == kind }
        }
    }
    private var line: NetworkLine? {
        if let selected, let item = snapshot.lines.first(where: { $0.id == selected }) { return item }
        return snapshot.primaryLine ?? lines.first
    }
    private var plan: CheckPlan? { line.map { snapshot.plan(for: $0, allowMetered: monitor.allowMetered) } }
    private var series: LineSeries? { line.flatMap { history.measurements[$0.id] } }
    private var canCheck: Bool { snapshot.lines.contains { snapshot.canCheck($0, allowMetered: monitor.allowMetered) } }
    private var manualCheck: Bool { monitor.checking && (!monitor.enabled || requestedCheck) }
    private var motion: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.18) }

    var body: some View {
        VStack(spacing: compact ? 12 : 10) {
            toolbar.frame(height: compact ? nil : 64)
            overview
            HStack(alignment: .top, spacing: 16) {
                if !compact {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("网络线路").font(.headline).padding(.leading, 8).frame(height: 24)
                        lineList
                    }.frame(width: 213)
                    Divider()
                }
                VStack(spacing: 7) {
                    Picker("查看", selection: $tab) {
                        if compact { Text("线路").tag(Section.lines) }
                        Text("分项检测").tag(Section.details)
                        Text("事件记录").tag(Section.events)
                    }.labelsHidden().pickerStyle(.segmented)
                    switch tab {
                    case .lines: lineList
                    case .details: details
                    case .events: events
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            footer
        }
        .tint(orange)
        .onAppear { monitor.refreshInventory() }
        .onChange(of: monitor.checking) { _, checking in
            if !checking { requestedCheck = false }
        }
        .onChange(of: snapshot) { _, next in
            if let selected, next.primary == selected || !next.lines.contains(where: { $0.id == selected }) {
                self.selected = nil
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: compact ? 7 : 10) {
            if let back {
                Button(action: back) { Image(systemName: "chevron.left").frame(width: 22, height: 24) }
                    .buttonStyle(.plain).help("返回 Mic Phone").accessibilityLabel("返回 Mic Phone")
            }
            Text("网络监测").font(compact ? .headline : .system(size: 19, weight: .semibold))
            Button { showOptions.toggle() } label: { Image(systemName: "info.circle").frame(width: 21, height: 24) }
                .buttonStyle(.plain).foregroundStyle(.secondary).font(.title3)
                .help("检测说明与流量选项").accessibilityLabel("检测说明与流量选项")
                .popover(isPresented: $showOptions) { options }
            Spacer(minLength: 2)
            Toggle("持续检测", isOn: Binding(get: { monitor.enabled }, set: monitor.setEnabled))
                .toggleStyle(.switch).controlSize(.small).fixedSize()
                .help("每 3 秒检查一次可检测的线路")
            Button {
                requestedCheck = true
                monitor.checkNow()
            } label: {
                HStack(spacing: 5) {
                    if manualCheck {
                        ProgressView().controlSize(.mini).frame(width: 14)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text(manualCheck ? "检测中" : "立即检测")
                }.frame(width: compact ? 70 : 78)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(compact ? .small : .regular)
            .disabled(!monitor.available || !canCheck || manualCheck)
            .help(canCheck ? "检查所有可检测线路的网关、DNS、Apple 和百度" : "当前没有可检测的线路")
        }
    }

    private var footer: some View {
        HStack(spacing: 5) {
            Image(systemName: "shield.lefthalf.filled")
            Text(snapshot.proxyEnabled ? "检测到代理" : "未检测到代理")
            if snapshot.tunnelActive { Text("· 检测到隧道") }
            Spacer()
            Text("只读监测").help("点击线路仅查看检测结果，不会更改 Mac 的网络设置")
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.top, 8).overlay(alignment: .top) { Divider() }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("只读网络检测").font(.headline)
            Text("持续检测每 3 秒运行一次。检测会查询 DNS，并向 Apple 和百度发送 HTTPS 请求，只取响应头。")
            Text("检测到代理或隧道时，按系统策略测试默认网络的 HTTPS，其他线路仅做本地检查。")
            Text("延迟取自 Apple HTTPS。抖动为相邻延迟的平均变化。丢包只统计最近 60 秒的网关回包和超时，网关从未回应时显示 —。")
            Divider()
            Toggle("允许检测可能计费的网络", isOn: Binding(get: { monitor.allowMetered }, set: monitor.setAllowMetered))
            Text("iPhone USB、个人热点和蓝牙网络可能使用蜂窝数据。更改后会清空当前曲线。低数据模式下暂停检测。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 285, alignment: .leading).padding(16)
    }

    private func select(_ item: NetworkLine) {
        selected = item.id == snapshot.primary ? nil : item.id
        tab = .details
    }

    private func status(_ item: NetworkLine) -> String {
        switch snapshot.plan(for: item, allowMetered: monitor.allowMetered) {
        case .metered: return "已跳过计费线路"
        case .constrained: return "低数据模式"
        case .offline: return "未获得地址"
        case .localOnly: return item.gateway == nil ? "无独立网关" : "仅测网关"
        case .system, .scoped:
            if let data = history.measurements[item.id] { return data.health.title }
            return monitor.checking ? "正在检测" : "尚未检测"
        }
    }

    private var overview: some View {
        VStack(spacing: compact ? 9 : 7) {
            HStack {
                if let line {
                    lineHeading(line)
                    Spacer(minLength: 4)
                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(spacing: 5) {
                            if monitor.enabled, let series {
                                Circle().fill(series.health.color).frame(width: 7, height: 7)
                            }
                            Text(status(line)).font(.callout.weight(.medium))
                        }
                        if let time = series?.latest?.time {
                            HStack(spacing: 4) {
                                Text(monitor.enabled ? "更新于" : "上次检测")
                                Text(time, format: .dateTime.hour().minute().second()).monospacedDigit()
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Label(monitor.available ? "没有可用线路" : "正在读取线路", systemImage: "network")
                        .font(.headline)
                    Spacer()
                }
            }.frame(height: 38)
            if let series, plan != .localOnly {
                metrics
                LatencyChart(samples: series.samples, live: monitor.enabled)
                if let notice = series.notice {
                    let message = HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(notice).lineLimit(1)
                        Spacer(minLength: 0)
                        if tab != .details { Image(systemName: "chevron.right") }
                    }.font(.callout).contentShape(Rectangle())
                    if tab == .details {
                        message.help(notice)
                    } else {
                        Button { withAnimation(motion) { tab = .details } } label: { message }
                            .buttonStyle(.plain).help("查看分项检测")
                    }
                }
            } else {
                Spacer(minLength: 0)
                route.frame(maxWidth: 268)
                emptyMessage
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 12).padding(.horizontal, 16)
        .frame(height: compact ? 226 : 196)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.68), in: RoundedRectangle(cornerRadius: 16))
        .background(.linearGradient(colors: [orange.opacity(0.13), .clear], startPoint: .top, endPoint: .bottom),
                    in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.quaternary))
    }

    private func lineHeading(_ item: NetworkLine) -> some View {
        HStack(spacing: 9) {
            Image(systemName: item.kind.icon)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(orange.gradient, in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if lines.count > 1 {
                    Menu {
                        ForEach(lines) { candidate in
                            let suffix = candidate.id == snapshot.primary ? " · 系统默认" : ""
                            Button { select(candidate) } label: {
                                Label(candidate.kind.title + " · " + candidate.device + suffix,
                                      systemImage: candidate.id == item.id ? "checkmark" : candidate.kind.icon)
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(item.kind.title).font(.system(size: 17, weight: .semibold))
                            Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
                        }
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .help("选择要查看的线路，不会切换网络")
                } else {
                    Text(item.kind.title).font(.system(size: 17, weight: .semibold))
                }
                Text(item.device + " · " + (item.id == snapshot.primary ? "系统默认" : "仅查看"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var emptyMessage: some View {
        VStack(spacing: 6) {
            switch plan {
            case nil:
                Text("连接 Wi-Fi、有线网络或 iPhone 后可检测")
            case .offline:
                Text("等待分配网络地址")
            case .constrained:
                Text("低数据模式下暂停检测")
            case .metered:
                Text("为节省蜂窝流量，已跳过此线路")
                Button("查看流量选项") { showOptions = true }.buttonStyle(.accentLink)
            case .localOnly:
                if line?.gateway == nil {
                    Text("此线路没有独立网关，无法单独检测")
                    if let primary = snapshot.primaryLine {
                        Button("查看系统默认线路") { select(primary) }.buttonStyle(.accentLink)
                    }
                } else if let result = series?.latest?.gateway {
                    Text("网关响应 · " + result.descriptionText).font(.headline)
                    Text("此线路仅支持网关检测")
                } else {
                    Text("此线路仅支持网关检测")
                }
            case .system, .scoped:
                if monitor.checking {
                    Text("正在检测网关、DNS 和外部站点…")
                } else {
                    Text("点「立即检测」检查网关、DNS、Apple 和百度")
                    Text("开启持续检测，每 3 秒更新一次").font(.caption)
                }
            }
        }
        .multilineTextAlignment(.center).foregroundStyle(.secondary)
    }

    private var route: some View {
        HStack(spacing: 6) {
            Image(systemName: "laptopcomputer").font(.title2)
            segment(active: line?.hasAddress == true)
            Image(systemName: line?.kind.icon ?? "questionmark")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(orange).frame(width: 42, height: 42)
                .background(orange.opacity(0.11), in: Circle())
                .symbolEffect(.pulse, isActive: monitor.checking && !reduceMotion && series == nil)
            segment(active: series?.latency != nil || series?.latest?.alternate.milliseconds != nil)
            Image(systemName: "globe").font(.title2)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, compact ? 25 : 0)
        .accessibilityHidden(true)
    }

    private func segment(active: Bool) -> some View {
        GeometryReader { geo in
            Path { path in
                path.move(to: .zero)
                path.addLine(to: CGPoint(x: geo.size.width, y: 0))
            }
            .stroke(active ? orange : .secondary.opacity(0.4),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: active ? [] : [3, 4]))
            if active { Circle().fill(orange).frame(width: 5, height: 5).position(x: geo.size.width / 2, y: 0) }
        }
        .frame(height: 1)
    }

    private var metrics: some View {
        HStack(spacing: 0) {
            metric("HTTPS 延迟", series?.latency, "ms").help("Apple HTTPS 从请求到收到响应头的耗时")
            Divider().frame(height: 26)
            metric("抖动", series?.jitter, "ms").help("相邻两次有效延迟的平均变化，至少需要两次连续采样")
            Divider().frame(height: 26)
            metric("网关丢包", series?.lossPercent, "%").help("最近 60 秒的网关超时比例，始终没有回包时无法判断")
        }
    }

    private func metric(_ title: String, _ value: Int?, _ unit: String) -> some View {
        VStack(spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value.map(String.init) ?? "—")
                    .font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit()
                if value != nil { Text(unit).font(.callout).foregroundStyle(.secondary) }
            }
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue(value.map { "\($0) " + unit } ?? "样本不足")
    }

    private var lineList: some View {
        let missing = LineKind.allCases.filter { kind in
            kind != .other && kind != .tunnel && !lines.contains { $0.kind == kind }
        }
        return ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                if snapshot.primary == nil && monitor.available {
                    Text("系统默认线路未确认").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(lines) { item in
                    LineButton(item: item, selected: item.id == line?.id, isDefault: item.id == snapshot.primary,
                               status: status(item)) { select(item) }
                }
                if !missing.isEmpty && monitor.available {
                    DisclosureGroup(isExpanded: $showMissing) {
                        ForEach(missing, id: \.self) { kind in
                            Label(kind.title, systemImage: kind.icon)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
                        }
                    } label: {
                        Text("未发现的线路（\(missing.count)）").font(.callout)
                    }
                    .padding(.horizontal, 8).padding(.top, 3)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var details: some View {
        let data = series?.latest
        let system = plan == .system
        return ScrollView {
            VStack(spacing: 0) {
                detail("本地网关", "wifi.router", data?.gateway, skip: line?.gateway == nil && line != nil ? "无独立网关" : nil)
                if plan == .localOnly {
                    Label(snapshot.mediated
                          ? "检测到代理或隧道，DNS 和外网检测仅在系统默认线路上进行。"
                          : "此线路没有独立网关，无法单独检测 DNS 和外网。",
                          systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 8)
                } else {
                    detail(system ? "系统 DNS" : "线路 DNS", "network", data?.dns)
                    detail("公网 TCP · 443", "globe", data?.internet, skip: system ? "按系统策略跳过" : nil)
                    detail("Apple HTTPS", "lock", data?.https)
                    detail("百度 HTTPS", "lock", data?.alternate)
                }
            }
            .padding(.horizontal, 6)
        }
    }

    private func detail(_ title: String, _ symbol: String, _ result: ProbeResult?, skip: String? = nil) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18)
            Text(title)
            Spacer()
            if let skip {
                Text(skip).foregroundStyle(.secondary).font(.callout)
            } else if let result {
                Text(result.descriptionText).monospacedDigit()
                if result != .unavailable {
                    let success = result.milliseconds != nil
                    Image(systemName: success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(success ? Color.green : .orange)
                        .accessibilityLabel(success ? "通过" : "异常")
                }
            } else {
                Text("—").foregroundStyle(.secondary)
            }
        }
        .frame(height: compact ? 30 : 26)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var events: some View {
        if history.events.isEmpty {
            Text("本次运行暂无网络变化或异常").foregroundStyle(.secondary).padding(.top, 24)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(history.events) { event in
                        HStack(alignment: .firstTextBaseline) {
                            Text(event.date, format: .dateTime.hour().minute().second())
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Image(systemName: event.warning ? "exclamationmark.circle" : "circle.fill")
                                .font(event.warning ? .callout : .system(size: 7))
                                .foregroundStyle(event.warning ? Color.orange : .secondary)
                            Text(event.text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }
}

private struct LineButton: View {
    let item: NetworkLine
    let selected: Bool
    let isDefault: Bool
    let status: String
    let select: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: select) {
            HStack(spacing: 8) {
                Image(systemName: item.kind.icon).font(.title3)
                    .foregroundStyle(selected ? orange : .secondary).frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.kind.title).fontWeight(.medium)
                        if isDefault { Text("默认").font(.caption).foregroundStyle(.secondary) }
                        if item.usesMobileData { Text("可能计费").font(.caption).foregroundStyle(.orange) }
                    }
                    Text(item.device + " · " + status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 2)
                if selected {
                    Image(systemName: "checkmark").font(.callout.bold()).foregroundStyle(orange)
                } else if hover {
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8).frame(height: 37)
            .background(selected ? orange.opacity(0.12) : .secondary.opacity(hover ? 0.09 : 0),
                        in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("查看 " + item.device + " 的分项检测，不会切换网络")
    }
}

extension ProbeResult {
    var descriptionText: String {
        switch self {
        case .success(let ms): return ms == 0 ? "< 1 ms" : "\(ms) ms"
        case .timeout: return "超时"
        case .failed: return "未通过"
        case .httpStatus(let status): return "HTTP \(status)"
        case .unavailable: return "未测得"
        }
    }
}
