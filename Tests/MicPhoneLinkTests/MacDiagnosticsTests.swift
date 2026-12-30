#if os(macOS)
import XCTest
@testable import MicPhoneLink

final class MacDiagnosticsTests: XCTestCase {
    @MainActor
    func testChecksDistinguishFileAndEndpointFailures() async throws {
        let log = MacDiagnostics()
        let input = (false, "Core Audio 未注册此输入设备 UID")
        let feed = (false, "读取设备 UID 失败，" + describeAudioStatus(0x21646576))
        log.updateEndpoints(input: input, feed: feed)
        log.inspectFiles { DriverFiles(installed: false, issue: "未找到驱动", detail: "目录中未找到驱动") }
        try await eventually { !log.inspecting }
        XCTAssertTrue(log.advice.contains("未找到驱动"))
        XCTAssertTrue(log.driverNeedsInstall)
        XCTAssertEqual(log.checks.map(\.passed), [false, false, false])
        XCTAssertEqual(log.entries.count, 3)
        log.updateEndpoints(input: input, feed: feed)
        XCTAssertEqual(log.entries.count, 3, "重复检查不应刷屏")
        log.inspectFiles { DriverFiles(installed: true, issue: nil, detail: "签名校验通过") }
        try await eventually { !log.inspecting }
        XCTAssertTrue(log.driverInstalled)
        XCTAssertTrue(log.advice.contains("重启 Mac"))
        XCTAssertFalse(log.driverNeedsInstall)
        log.updateEndpoints(input: (true, "可用"), feed: feed)
        XCTAssertEqual(log.checks.map(\.passed), [true, true, false])
        XCTAssertTrue(log.advice.contains("音频写入端异常"))
        XCTAssertTrue(log.report(state: "已连接").contains("'!dev'"))
        XCTAssertEqual(describeAudioStatus(-50), "OSStatus -50")
        log.updateEndpoints(input: input, feed: (true, "可用"))
        XCTAssertTrue(log.advice.contains("虚拟输入异常"))
        log.updateEndpoints(input: (true, "可用"), feed: (true, "可用"))
        XCTAssertTrue(log.checks.allSatisfy(\.passed))
    }

    @MainActor
    func testHistoryIsBoundedAndClearKeepsLiveChecks() async {
        let log = MacDiagnostics()
        log.updateEndpoints(input: (true, "存在"), feed: (false, "缺少输出流"))
        let checks = log.checks
        for i in 0...MacDiagnostics.capacity { log.record("事件", "测试消息-\(i)") }
        XCTAssertEqual(log.entries.count, MacDiagnostics.capacity)
        XCTAssertEqual(log.entries.first?.text, "测试消息-1")
        log.clear()
        XCTAssertTrue(log.entries.isEmpty)
        XCTAssertEqual(log.checks, checks)
        let report = log.report(state: "已连接")
        XCTAssertTrue(report.contains("[异常] 音频写入端"))
        XCTAssertFalse(report.contains("测试消息"))
    }

    @MainActor
    func testVoiceTraceShowsReceiptAndReleaseWithoutSecretsOrPerFrameLogs() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        f.mac.lastPressUsedHID = { true }
        var received = 0
        f.mac.configureAudio(available: { true }) {
            AudioOutput(push: { _ in received += 1 }, healthy: { true }, stop: {})
        }
        let qr = try PairingCode.parse(await f.pair())
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady }
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        f.phone.sendAudio(Data(count: AudioFrame.sampleBytes))
        try await eventually { f.phone.macReception == .silent }
        let tone = Data(repeating: 0x20, count: AudioFrame.sampleBytes)
        for _ in 0..<3 { f.phone.sendAudio(tone) }
        try await eventually { received == 4 }
        f.phone.end("main")
        try await eventually { f.keys.releasedAt.count == 1 }
        let log = f.mac.diagnostics
        try await eventually { log.entries.contains { $0.category == "收音汇总" } }
        let report = log.report(state: f.mac.diagnosticState)
        for event in ["已连接", "写入端已打开", "主按钮已按下 · 语音输入 · HID", "当前为静音", "已收到声音", "已释放 · 保持"] {
            XCTAssertTrue(report.contains(event), event)
        }
        XCTAssertEqual(log.entries.filter { $0.text.contains("已收到声音") }.count, 1)
        XCTAssertTrue(report.contains("收到 40 毫秒音频 · 非静音 30 毫秒"))
        XCTAssertTrue(report.contains("最长收包间隔"))
        XCTAssertFalse(report.contains("写入汇总"), "无硬件统计时不能宣称已写出声音")
        XCTAssertTrue(report.contains("Fn"))
        for secret in [qr.fingerprint, qr.ticket.base64EncodedString(), "Enter", tone.base64EncodedString()] {
            XCTAssertFalse(report.contains(secret))
        }
    }

    @MainActor
    func testOutputSummaryCountsOnlyThisPhraseAndPreservesReceipt() async throws {
        let log = MacDiagnostics()
        var counts: AudioOutput.Stats = (48_000, 24_000, 480, 960)
        let output = AudioOutput(push: { _ in }, healthy: { true }, readStats: { counts }, stop: {})
        output.diagnostics = log
        let stream = UUID()
        let voice = VoicePlayback(stream: stream, output: output)
        let tone = Data(repeating: 0x20, count: AudioFrame.sampleBytes)
        _ = voice.begin(1, at: 0)
        output.push(tone)
        voice.drain()
        output.push(tone)
        counts = (49_440, 24_960, 480, 960)
        _ = voice.begin(2, at: 0.04)
        for _ in 0..<10 { output.push(tone) }
        counts = (54_240, 24_960, 480, 1_440)
        voice.drain()
        try await eventually { log.entries.filter { $0.category == "写入汇总" }.count == 2 }
        let writes = log.entries.filter { $0.category == "写入汇总" }
        XCTAssertTrue(writes[0].text.contains("回调 30 毫秒 · 非静音 20 毫秒"))
        XCTAssertTrue(writes[0].text.contains("积压跳过 0 毫秒"))
        XCTAssertFalse(writes[0].failed)
        XCTAssertTrue(writes[1].text.contains("回调 100 毫秒 · 非静音 0 毫秒"))
        XCTAssertTrue(writes[1].text.contains("积压跳过 10 毫秒"))
        XCTAssertTrue(writes[1].failed)
        XCTAssertEqual(output.receipt(at: uptime(), live: false)?.reception, .signal)
        XCTAssertEqual(output.receipt(at: uptime(), live: false)?.press, 2)
        XCTAssertEqual(log.entries.filter { $0.category == "收音汇总" }.count, 2)
        _ = voice.begin(3, at: uptime())
        voice.cancel()
        let lastWrite = log.entries.last { $0.category == "写入汇总" }
        XCTAssertEqual(lastWrite?.text, "Core Audio 回调 0 毫秒 · 非静音 0 毫秒 · 积压跳过 0 毫秒")
    }

    @MainActor
    func testReaderCheckDoesNotCarryAcrossPresses() async throws {
        let log = MacDiagnostics()
        var first: CheckedContinuation<InputSample, Never>?
        var checked = 0
        let output = AudioOutput(push: { _ in }, healthy: { true }, checkInput: {
            checked += 1
            if checked == 1 { return await withCheckedContinuation { first = $0 } }
            return InputSample(usage: .matched, method: "测试输入法")
        }, stop: {})
        output.diagnostics = log
        let voice = VoicePlayback(stream: UUID(), output: output)
        _ = voice.begin(1, at: uptime())
        try await eventually { first != nil }
        voice.drain()
        _ = voice.begin(2, at: uptime())
        first?.resume(returning: InputSample(usage: .other, method: "旧输入法"))
        try await eventually { checked == 2 }
        XCTAssertEqual(output.receipt(at: uptime(), live: true)?.usage, .matched)
        voice.cancel()
        _ = voice.begin(3, at: uptime())
        XCTAssertNil(output.receipt(at: uptime(), live: true)?.usage)
        voice.cancel()
        let entries = log.entries.filter { $0.category == "麦克风使用" }
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(entries.first?.text.hasSuffix(InputUsage.matched.description) == true)
        XCTAssertTrue(entries.first?.text.contains("测试输入法") == true)
        XCTAssertFalse(entries.contains { $0.text.contains("旧输入法") })
        XCTAssertFalse(entries.contains { $0.text.contains(InputUsage.other.description) })
        XCTAssertFalse(entries.contains(where: \.failed))
    }

    @MainActor
    func testReaderChecksContinueAfterFirstMatchAndColdStart() async throws {
        let log = MacDiagnostics()
        var samples = 0
        let output = AudioOutput(push: { _ in }, healthy: { true }, checkInput: {
            samples += 1
            let status: InputUsage = samples == 1 ? .matched : samples == 2 ? .idle : .other
            return InputSample(usage: status, method: nil)
        }, stop: {})
        output.diagnostics = log
        let voice = VoicePlayback(stream: UUID(), output: output)
        _ = voice.begin(1, at: uptime())
        try await eventually { samples >= 3 }
        voice.cancel()
        let entry = try XCTUnwrap(log.entries.first { $0.category == "麦克风使用" })
        XCTAssertTrue(entry.text.contains(InputUsage.matched.description))
        XCTAssertTrue(entry.text.contains(InputUsage.idle.description))
        XCTAssertTrue(entry.text.contains(InputUsage.other.description))
        XCTAssertTrue(entry.failed)
    }

    @MainActor
    func testRetryKeepsEvidenceOfWrongMicrophoneAfterReaderStops() async throws {
        let log = MacDiagnostics()
        var checked = 0
        let output = AudioOutput(push: { _ in }, healthy: { true }, checkInput: {
            checked += 1
            return InputSample(usage: checked == 1 ? .other : .idle, method: nil)
        }, stop: {})
        output.diagnostics = log
        let voice = VoicePlayback(stream: UUID(), output: output)
        _ = voice.begin(1, at: uptime())
        try await eventually { checked == 2 }
        XCTAssertEqual(output.receipt(at: uptime(), live: true)?.usage, .idle)
        XCTAssertEqual(output.receipt(at: uptime(), live: false)?.usage, .other)
        voice.cancel()
        let entry = try XCTUnwrap(log.entries.first { $0.category == "麦克风使用" })
        XCTAssertTrue(entry.failed)
        XCTAssertTrue(entry.text.contains(InputUsage.other.description + " → "))
        XCTAssertTrue(entry.text.contains(InputUsage.idle.description))
    }

    @MainActor
    func testColdStartWaitsForSecondCheckBeforeWarningAndCanRecover() async throws {
        var samples = 0
        let output = AudioOutput(push: { _ in }, healthy: { true }, checkInput: {
            samples += 1
            return InputSample(usage: samples < 3 ? .idle : .matched, method: nil)
        }, stop: {})
        let voice = VoicePlayback(stream: UUID(), output: output)
        _ = voice.begin(1, at: uptime())
        try await eventually { samples == 1 }
        XCTAssertNil(output.receipt(at: uptime(), live: true)?.usage)
        try await eventually { output.receipt(at: uptime(), live: true)?.usage == .idle }
        try await eventually { output.receipt(at: uptime(), live: true)?.usage == .matched }
        voice.drain()
        XCTAssertEqual(output.receipt(at: uptime(), live: false)?.usage, .matched)
        output.beginReception(stream: UUID(), press: nil)
        XCTAssertNil(output.receipt(at: uptime(), live: true)?.usage)
    }

    @MainActor
    func testUsageAndAudioTravelIndependentlyAndResetOnPresetChange() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let alternate = ShortcutPreset(title: "测试", keyLabel: "右 Command", codes: [54])
        XCTAssertTrue(f.mac.savePreset(alternate))
        f.mac.configureAudio(available: { true }) {
            AudioOutput(push: { _ in }, healthy: { true }, checkInput: {
                InputSample(usage: .builtIn, method: "测试输入法")
            }, stop: {})
        }
        try await f.pair()
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady }
        f.phone.begin("main")
        try await eventually { f.phone.macInputUsage == .builtIn }
        XCTAssertEqual(f.phone.macReception, .waiting)
        f.phone.end("main")
        try await eventually { f.phone.canSelectPreset }
        XCTAssertEqual(f.phone.macInputUsage, .builtIn)
        f.phone.selectPreset(alternate.id)
        try await eventually { f.phone.selectedPresetID == alternate.id }
        try await Task.sleep(for: .milliseconds(650)) // A late heartbeat for the previous preset.
        XCTAssertNil(f.phone.macInputUsage)
        f.phone.begin("main")
        XCTAssertNil(f.phone.macInputUsage)
        try await eventually { f.phone.macInputUsage == .builtIn }
        f.phone.disconnect()
        XCTAssertNil(f.phone.macInputUsage)
    }

    func testUsageIsOptionalForLegacyReceipts() throws {
        struct Old: Codable {
            let stream: UUID
            let press: UInt64?
            let reception: MacReception
        }
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let legacy = Old(stream: UUID(), press: 33, reception: .signal)
        var receipt = try decoder.decode(AudioReceipt.self, from: encoder.encode(legacy))
        XCTAssertNil(receipt.usage)
        receipt.usage = .builtIn
        let roundTrip = try decoder.decode(Old.self, from: encoder.encode(receipt))
        XCTAssertEqual(roundTrip.reception, .signal)
        XCTAssertEqual(roundTrip.press, legacy.press)
    }
}
#endif
