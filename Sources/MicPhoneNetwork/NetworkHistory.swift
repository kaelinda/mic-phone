import Foundation

public enum CheckPlan: Equatable, Sendable {
    case offline, constrained, metered, localOnly, scoped, system
}

public extension NetworkLine {
    var usesMobileData: Bool { metered || kind == .iphoneUSB || kind == .hotspot || kind == .bluetooth }
}

public extension NetworkSnapshot {
    var primaryLine: NetworkLine? { lines.first { $0.device == primary } }
    var mediated: Bool { proxyEnabled || tunnelActive }

    func canCheck(_ line: NetworkLine, allowMetered: Bool) -> Bool {
        switch plan(for: line, allowMetered: allowMetered) {
        case .offline, .constrained, .metered: return false
        case .localOnly: return line.gateway != nil
        case .scoped, .system: return true
        }
    }

    func plan(for line: NetworkLine, allowMetered: Bool) -> CheckPlan {
        guard line.hasAddress else { return .offline }
        if constrained { return .constrained }
        if line.usesMobileData && !allowMetered { return .metered }
        // A configured proxy/tunnel may decide the egress per destination.
        // Do not bypass it to test a different physical link.
        if mediated || line.kind == .tunnel { return line.device == primary ? .system : .localOnly }
        guard line.gateway != nil || line.device == primary else { return .localOnly }
        return .scoped
    }
}

public extension ProbeResult {
    fileprivate var failedToConnect: Bool { self == .timeout || self == .failed }

    var milliseconds: Int? {
        if case .success(let value) = self { return value }
        return nil
    }
}

public struct LineSample: Equatable, Sendable {
    public let time: Date
    public let gateway, dns, internet, https, alternate: ProbeResult

    fileprivate var siteIssue: String? {
        func issue(_ site: String, _ result: ProbeResult) -> String? {
            switch result {
            case .success: return nil
            case .httpStatus(let code): return "\(site)返回 HTTP \(code)"
            case .timeout: return "\(site)请求超时"
            case .failed: return "\(site)请求失败"
            case .unavailable: return "\(site)未测得结果"
            }
        }
        if https == .unavailable && alternate == .unavailable {
            return internet.milliseconds == nil ? nil : "TCP 已连接，HTTPS 未测得结果"
        }
        if https == .timeout && alternate == .timeout { return "两个站点请求均超时" }
        let issues = [issue("Apple ", https), issue("百度", alternate)].compactMap { $0 }
        return issues.isEmpty ? nil : issues.joined(separator: "，")
    }
}

public enum LineHealth: Equatable, Sendable {
    case unknown, healthy, partial, suspect(Int), unreachable, slow
}

public struct LineSeries: Equatable, Sendable {
    public private(set) var samples: [LineSample] = []
    public var latest: LineSample? { samples.last }
    // Keep timings comparable. A fast second site must not mask a slow first one.
    public var latency: Int? { latest?.https.milliseconds }

    public var jitter: Int? {
        var total = 0, count = 0
        for (a, b) in zip(samples, samples.dropFirst()) where b.time.timeIntervalSince(a.time) <= 6 {
            guard let lhs = a.https.milliseconds, let rhs = b.https.milliseconds else { continue }
            total += abs(lhs - rhs)
            count += 1
        }
        return count > 0 ? Int((Double(total) / Double(count)).rounded()) : nil
    }

    // Count actual gateway echoes only. A gateway that never answers ICMP
    // gives us no basis to claim 100% packet loss.
    private var gatewayCounts: (replies: Int, missed: Int) {
        let replies = samples.filter { $0.gateway.milliseconds != nil }.count
        let missed = samples.filter { $0.gateway == .timeout }.count
        return (replies, missed)
    }

    public var lossPercent: Int? {
        let (replies, missed) = gatewayCounts
        guard replies > 0, replies + missed >= 2 else { return nil }
        return Int((Double(missed * 100) / Double(replies + missed)).rounded())
    }

    public var notice: String? {
        guard let latest else { return nil }
        if let issue = latest.siteIssue { return issue }
        if health == .slow { return "两个站点响应均已偏慢至少 15 秒" }
        if latest.dns == .timeout { return "DNS 解析超时" }
        if latest.dns == .failed { return "DNS 解析失败" }
        if let delay = latest.gateway.milliseconds, delay >= 800 { return "本次网关响应耗时 \(delay) ms" }
        if latest.gateway == .failed { return "本次网关检测失败" }
        let (replies, missed) = gatewayCounts
        if latest.gateway == .timeout { return replies == 0 ? "网关未回应探测" : "本次网关响应超时" }
        guard replies > 0 && missed > 0 else { return nil }
        return "最近 \(replies + missed) 次网关检测有 \(missed) 次超时"
    }

    public var health: LineHealth {
        guard let latest else { return .unknown }
        let replies = [latest.https, latest.alternate].compactMap(\.milliseconds)
        if replies.count == 1 { return .partial }
        if replies.isEmpty {
            if latest.internet.milliseconds != nil { return .partial }
            if case .httpStatus = latest.https { return .partial }
            if case .httpStatus = latest.alternate { return .partial }
            let count = streak { point in
                point.https.failedToConnect && point.alternate.failedToConnect &&
                point.internet.milliseconds == nil
            }.count
            if count == 0 { return .unknown }
            return count < 3 ? .suspect(count) : .unreachable
        }
        let slow = streak { ($0.https.milliseconds ?? 0) >= 800 && ($0.alternate.milliseconds ?? 0) >= 800 }
        if let first = slow.first, latest.time.timeIntervalSince(first.time) >= 15 { return .slow }
        return .healthy
    }

    private func streak(_ test: (LineSample) -> Bool) -> ArraySlice<LineSample> {
        var index = samples.endIndex
        while index > 0, test(samples[index - 1]) {
            if index < samples.endIndex && samples[index].time.timeIntervalSince(samples[index - 1].time) > 6 { break }
            index -= 1
        }
        return samples[index...]
    }

    mutating func record(_ sample: LineSample) {
        if let last = latest, sample.time < last.time { samples.removeAll() }
        samples.append(sample)
        samples.removeAll { sample.time.timeIntervalSince($0.time) > 60 }
    }
}

public extension LineKind {
    var title: String {
        switch self {
        case .ethernet: return "有线以太网"
        case .iphoneUSB: return "iPhone USB"
        case .wifi: return "Wi-Fi"
        case .hotspot: return "个人热点"
        case .bluetooth: return "蓝牙网络"
        case .other: return "其他网络"
        case .tunnel: return "隧道网络"
        }
    }
}

public struct NetworkEvent: Identifiable, Sendable {
    public let id = UUID()
    public let date: Date
    public let text: String
    public let warning: Bool
}

public struct NetworkHistory: Sendable {
    public private(set) var snapshot = NetworkSnapshot(lines: [], primary: nil)
    public private(set) var measurements: [String: LineSeries] = [:]
    public private(set) var events: [NetworkEvent] = []
    public private(set) var checkedAt: Date?
    private var initialized = false

    public var current: LineSeries? { snapshot.primary.flatMap { measurements[$0] } }

    mutating func update(_ next: NetworkSnapshot, at date: Date) {
        guard !initialized || next != snapshot else { return }
        if initialized {
            if next.primary != snapshot.primary {
                let title = next.primaryLine.map { "系统默认线路已变更为 " + $0.kind.title + " · " + $0.device }
                log(title ?? "当前无法确定系统默认线路", at: date, warning: next.primary == nil)
            } else if next.proxyEnabled != snapshot.proxyEnabled || next.tunnelActive != snapshot.tunnelActive {
                log("代理或隧道状态变化", at: date)
            } else {
                log("网络接口或网关发生变化", at: date)
            }
        }
        initialized = true
        snapshot = next
        // Do not combine two routers, or direct and proxied timings, in one chart.
        clearMeasurements()
    }

    mutating func clearMeasurements() {
        measurements.removeAll()
        checkedAt = nil
    }

    mutating func record(_ samples: [String: LineSample], at date: Date) {
        guard !samples.isEmpty else { return }
        checkedAt = date
        for line in snapshot.lines {
            guard let sample = samples[line.id] else { continue }
            var series = measurements[line.id] ?? LineSeries()
            let previous = series.health
            let last = series.latest
            series.record(sample)
            measurements[line.id] = series
            let name = line.kind.title + " · " + line.device
            if sample.dns.failedToConnect && last?.dns.failedToConnect != true {
                log(name + " DNS 未响应或解析失败", at: date, warning: true)
            }
            if let delay = sample.gateway.milliseconds, delay >= 800,
               (last?.gateway.milliseconds ?? 0) < 800 {
                log(name + " 网关响应耗时 \(delay) ms", at: date, warning: true)
            } else if sample.gateway == .timeout && last?.gateway.milliseconds != nil {
                log(name + " 网关响应超时", at: date, warning: true)
            }
            let health = series.health
            if health == .partial, let issue = sample.siteIssue, previous != health || issue != last?.siteIssue {
                log(name + " " + issue, at: date, warning: true)
            } else if previous != health {
                switch health {
                case .unreachable: log(name + " 两个站点连续 3 轮未通过", at: date, warning: true)
                case .slow: log(name + " 两个站点连续 15 秒响应较慢", at: date, warning: true)
                case .healthy where previous == .partial || previous == .unreachable || previous == .slow:
                    log(name + " 访问恢复正常", at: date)
                default: break
                }
            }
        }
    }

    mutating func log(_ text: String, at date: Date, warning: Bool = false) {
        events.insert(NetworkEvent(date: date, text: text, warning: warning), at: 0)
        if events.count > 50 { events.removeLast() }
    }
}
