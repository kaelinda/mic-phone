import XCTest
@testable import MicPhoneNetwork

final class HistoryTests: XCTestCase {
    private let wifi = NetworkLine(device: "en0", kind: .wifi, hasAddress: true, gateway: "192.0.2.1")
    private let cable = NetworkLine(device: "en1", kind: .ethernet, hasAddress: true, gateway: "192.0.2.2")
    private let start = Date(timeIntervalSinceReferenceDate: 100)
    private func sample(_ second: Int, _ main: ProbeResult, _ secondSite: ProbeResult = .success(80),
                        gateway: ProbeResult = .success(5), dns: ProbeResult = .success(4)) -> LineSample {
        LineSample(time: start.addingTimeInterval(Double(second)), gateway: gateway, dns: dns,
                   internet: .unavailable, https: main, alternate: secondSite)
    }

    func testCanCheckRequiresAnAllowedProbe() {
        let usb = NetworkLine(device: "en2", kind: .iphoneUSB, hasAddress: true, gateway: "192.0.2.3")
        let tunnel = NetworkLine(device: "utun1", kind: .tunnel, hasAddress: true)
        let offline = NetworkLine(device: "en3", kind: .ethernet, hasAddress: false)
        let all = [wifi, cable, usb, tunnel, offline]
        let state = NetworkSnapshot(lines: all, primary: wifi.id, tunnelActive: true)
        XCTAssertEqual(all.filter { state.canCheck($0, allowMetered: false) }, [wifi, cable])
        XCTAssertTrue(state.canCheck(usb, allowMetered: true))
        let limited = NetworkSnapshot(lines: all, primary: wifi.id, constrained: true)
        XCTAssertFalse(all.contains { limited.canCheck($0, allowMetered: true) })
        let viaTunnel = NetworkSnapshot(lines: all, primary: tunnel.id, tunnelActive: true)
        XCTAssertTrue(viaTunnel.canCheck(tunnel, allowMetered: false))
    }

    func testNoticeAndHistoryIdentifyTheAffectedSite() {
        var history = NetworkHistory()
        history.update(NetworkSnapshot(lines: [wifi], primary: wifi.id), at: start)
        for point in [sample(0, .timeout, dns: .failed),
                      sample(3, .timeout),
                      sample(6, .success(80), .httpStatus(403))] {
            history.record([wifi.id: point], at: point.time)
        }
        XCTAssertEqual(history.current?.notice, "百度返回 HTTP 403")
        XCTAssertTrue(history.events.first?.text.contains("百度返回 HTTP 403") == true)
        XCTAssertEqual(history.events.filter { $0.text.contains("Apple 请求超时") }.count, 1)
        history.record([wifi.id: sample(9, .timeout, .timeout)], at: start.addingTimeInterval(9))
        XCTAssertEqual(history.current?.notice, "两个站点请求均超时")
    }

    func testNoticeExplainsGatewayTimeoutsOnlyWithinTheActiveWindow() {
        var series = LineSeries()
        XCTAssertNil(series.notice)
        series.record(sample(0, .success(50), gateway: .timeout))
        XCTAssertEqual(series.notice, "网关未回应探测")
        series.record(sample(3, .success(50), gateway: .unavailable))
        series.record(sample(6, .success(50)))
        XCTAssertEqual(series.notice, "最近 2 次网关检测有 1 次超时")
        series.record(sample(9, .success(50), gateway: .timeout))
        XCTAssertEqual(series.notice, "本次网关响应超时")
        series.record(sample(12, .success(50), gateway: .timeout, dns: .timeout))
        XCTAssertEqual(series.notice, "DNS 解析超时")
        series.record(sample(75, .success(50)))
        XCTAssertNil(series.notice)
        series.record(sample(78, .unavailable, .unavailable, dns: .unavailable))
        XCTAssertNil(series.notice)
    }

    func testNoFallbackAcrossInterfacesOrPolicy() {
        let usb = NetworkLine(device: "en2", kind: .iphoneUSB, hasAddress: true, gateway: "192.0.2.3")
        let partial = NetworkLine(device: "en3", kind: .iphoneUSB, hasAddress: true)
        let metered = NetworkLine(device: "en4", kind: .wifi, hasAddress: true, gateway: "192.0.2.1", metered: true)
        let state = NetworkSnapshot(lines: [wifi, cable, usb, partial, metered], primary: wifi.device)
        XCTAssertEqual(state.plan(for: usb, allowMetered: false), .metered)
        XCTAssertEqual(state.plan(for: metered, allowMetered: false), .metered)
        XCTAssertEqual(state.plan(for: usb, allowMetered: true), .scoped)
        XCTAssertEqual(state.plan(for: partial, allowMetered: true), .localOnly)
        for protected in [NetworkSnapshot(lines: state.lines, primary: wifi.device, proxyEnabled: true),
                          NetworkSnapshot(lines: state.lines, primary: wifi.device, tunnelActive: true)] {
            XCTAssertEqual(protected.plan(for: wifi, allowMetered: false), .system)
            XCTAssertEqual(protected.plan(for: cable, allowMetered: true), .localOnly)
        }
    }

    func testOneSiteAndBlockedICMPDoNotImplyOutage() {
        var series = LineSeries()
        for i in 0...3 { series.record(sample(3*i, .timeout, .success(20), gateway: .timeout)) }
        XCTAssertEqual(series.health, .partial)
        XCTAssertNil(series.lossPercent)
        XCTAssertNil(series.latency)
        series.record(sample(12, .success(50), .success(90), gateway: .timeout))
        XCTAssertEqual(series.health, .healthy)
    }

    func testOnlyConsecutiveFailuresCountAndSuccessRecovers() {
        var series = LineSeries()
        for i in [0, 3, 21, 24] { series.record(sample(i, .failed, .timeout)) }
        XCTAssertEqual(series.health, .suspect(2))
        series.record(sample(27, .timeout, .timeout))
        XCTAssertEqual(series.health, .unreachable)
        series.record(sample(30, .success(25)))
        XCTAssertEqual(series.health, .healthy)
        series.record(sample(33, .unavailable, .unavailable))
        XCTAssertEqual(series.health, .unknown)
    }

    func testWindowJitterDurationsAndLossUseMatchingSamples() {
        var series = LineSeries()
        series.record(sample(0, .success(800), .success(900)))
        for second in stride(from: 3, through: 15, by: 3) {
            XCTAssertNotEqual(series.health, .slow)
            series.record(sample(second, .success(840), .success(930)))
        }
        XCTAssertEqual(series.health, .slow)
        series.record(sample(18, .success(900), .success(80)))
        XCTAssertEqual(series.health, .healthy)
        series.record(sample(80, .success(100)))
        series.record(sample(83, .success(160), gateway: .timeout))
        series.record(sample(86, .success(140), gateway: .unavailable))
        XCTAssertEqual(series.samples.count, 3)
        XCTAssertEqual(series.jitter, 40)
        XCTAssertEqual(series.lossPercent, 50)
        XCTAssertEqual(series.health, .healthy)
    }

    func testLowDataAndMobileDataAreIndependent() {
        let limited = NetworkSnapshot(lines: [wifi], primary: wifi.device, constrained: true)
        XCTAssertEqual(limited.plan(for: wifi, allowMetered: true), .constrained)
        XCTAssertEqual(limited.plan(for: wifi, allowMetered: false), .constrained)
        for kind in [LineKind.iphoneUSB, .bluetooth, .hotspot] {
            let line = NetworkLine(device: "en1", kind: kind, hasAddress: true)
            let state = NetworkSnapshot(lines: [line], primary: line.device)
            XCTAssertEqual(state.plan(for: line, allowMetered: false), .metered)
            XCTAssertEqual(state.plan(for: line, allowMetered: true), .scoped)
        }
    }

    func testResponsesFromBlockedTargetsCannotCountAsAnOutage() {
        var series = LineSeries()
        for i in 0..<3 { series.record(sample(i * 3, .httpStatus(403), .httpStatus(407))) }
        XCTAssertEqual(series.health, .partial)
        series.record(sample(9, .timeout, .failed))
        XCTAssertEqual(series.health, .suspect(1))
    }

    func testEventsSuppressDuplicateFailuresAndSeparatePolicyChanges() {
        var history = NetworkHistory()
        history.update(NetworkSnapshot(lines: [wifi, cable], primary: wifi.id), at: start)
        history.record([:], at: start)
        XCTAssertNil(history.checkedAt)
        for (i, result) in [ProbeResult.timeout, .success(102), .timeout, .timeout, .timeout, .timeout, .success(90)].enumerated() {
            let point = sample(i * 3, result, result)
            history.record([wifi.id: point], at: point.time)
        }
        XCTAssertEqual(history.events.map(\.warning), [false, true])
        XCTAssertEqual(history.current?.samples.count, 7)
        history.update(NetworkSnapshot(lines: [wifi, cable], primary: wifi.id, proxyEnabled: true), at: start)
        XCTAssertNil(history.current)
        XCTAssertNil(history.checkedAt)
        history.update(NetworkSnapshot(lines: [wifi, cable], primary: cable.id), at: start)
        XCTAssertTrue(history.events.first?.text.contains(cable.device) == true)
        for i in 1...80 { history.log("test \(i)", at: start) }
        XCTAssertEqual(history.events.count, 50)
        XCTAssertEqual(history.events.first?.text, "test 80")
    }

    @MainActor
    func testFreshPreferencesDoNotStartActiveChecks() async {
        let key = "micphone.monitor.tests.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: key)!
        defer { prefs.removePersistentDomain(forName: key) }
        let monitor = NetworkMonitor(preferences: prefs)
        XCTAssertFalse(monitor.enabled)
        XCTAssertFalse(monitor.allowMetered)
        monitor.setEnabled(true)
        monitor.setAllowMetered(true)
        let restored = NetworkMonitor(preferences: prefs)
        XCTAssertTrue(restored.enabled)
        XCTAssertTrue(restored.allowMetered)
        restored.suspend(true)
        restored.checkNow()
        XCTAssertFalse(restored.checking)
        XCTAssertNil(restored.history.checkedAt)
        restored.stop()
        monitor.stop()
    }
}
