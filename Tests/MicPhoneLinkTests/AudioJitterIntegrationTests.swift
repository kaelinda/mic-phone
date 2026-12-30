#if os(macOS)
import Darwin
import XCTest
@testable import MicPhoneLink

final class AudioJitterIntegrationTests: XCTestCase {
    @MainActor
    private func exerciseBriefStall(voice: Bool) async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        var received: [Data] = []
        var opens = 0
        f.mac.configureAudio(available: { true }) {
            opens += 1
            return AudioOutput(push: { received.append($0) }, healthy: { true }, stop: {})
        }
        try await f.pair()
        if voice {
            f.phone.startVoice()
            try await eventually { f.phone.voiceReady }
            f.phone.begin("main")
            try await eventually { f.phone.confirmedID == "main" }
        } else {
            f.phone.startAudio()
            try await eventually { f.phone.audioState == .streaming }
        }

        let first = Data(repeating: 1, count: AudioFrame.sampleBytes)
        let fresh = Data(repeating: 3, count: AudioFrame.sampleBytes)
        f.phone.sendAudio(first)
        try await eventually { received == [first] }
        // Deliberately block the main queue after sending. The middle frame
        // may be skipped, but the next one must arrive on the same stream.
        f.phone.sendAudio(Data(repeating: 2, count: AudioFrame.sampleBytes))
        usleep(420_000)
        f.phone.sendAudio(fresh)
        try await eventually { received.last == fresh || f.phone.audioError != nil }
        XCTAssertNil(f.phone.audioError)
        XCTAssertEqual(received.last, fresh)
        XCTAssertEqual(f.mac.audioState, .streaming)
        XCTAssertEqual(f.phone.audioState, .streaming)
        XCTAssertTrue(f.phone.connected)
        XCTAssertEqual(opens, 1)
        XCTAssertTrue(f.keys.releasedAt.isEmpty)
        guard voice else { return }

        XCTAssertTrue(f.phone.voiceReady)
        XCTAssertEqual(f.mac.activeID, "main")
        XCTAssertEqual(f.phone.confirmedID, "main")
        XCTAssertEqual(f.keys.pressed, [[63]])
        // Withhold the end marker to verify that key-up never waits for PCM.
        let finish = try XCTUnwrap(f.phone.endVoice())
        XCTAssertNil(f.phone.activeID)
        try await eventually(timeout: 0.5) { f.keys.releasedAt.count == 1 && f.phone.pendingID == nil }
        finish(nil)
        f.phone.begin("main")
        let next = Data(repeating: 4, count: AudioFrame.sampleBytes)
        f.phone.sendAudio(next)
        try await eventually { f.phone.confirmedID == "main" && received.last == next }
        XCTAssertEqual(f.keys.pressed, [[63], [63]])
        f.phone.end("main")
        try await eventually { f.keys.releasedAt.count == 2 }
        XCTAssertEqual(opens, 1)
    }

    func testVoiceSurvivesBriefStallAndHoldsKeyUntilLift() async throws {
        try await exerciseBriefStall(voice: true)
    }

    func testWirelessMicrophoneSurvivesBriefStall() async throws {
        try await exerciseBriefStall(voice: false)
    }

    @MainActor
    func testFullSenderWindowPreservesSequenceAndEndMarker() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        var received: [Data] = []
        var flushes = 0
        f.mac.configureAudio(available: { true }) {
            AudioOutput(push: { received.append($0) }, healthy: { true }, flush: { flushes += 1 }, stop: {})
        }
        try await f.pair()
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady }
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        let block = Data(repeating: 0x20, count: AudioFrame.sampleBytes)
        // One main-actor turn keeps the send completions pending.
        for _ in 0..<50 { f.phone.sendAudio(block) }
        try await eventually { received.count == 12 }
        let fresh = Data(repeating: 0x40, count: AudioFrame.sampleBytes)
        f.phone.sendAudio(fresh)
        try await eventually { received.last == fresh }
        XCTAssertTrue(f.keys.releasedAt.isEmpty)
        for _ in 0..<50 { f.phone.sendAudio(block) }
        f.phone.end("main")
        try await eventually(timeout: 1) { f.keys.releasedAt.count == 1 && flushes == 1 }
        XCTAssertTrue(f.phone.voiceReady)
        f.phone.begin("main")
        f.phone.sendAudio(fresh)
        try await eventually { f.phone.confirmedID == "main" && received.last == fresh }
        f.phone.end("main")
        try await eventually { f.keys.releasedAt.count == 2 }
    }

    @MainActor
    func testExpiredPacketsAdvanceSequenceWithoutPlayingOrRenewingDeadline() throws {
        var received: [UInt8] = []
        let output = AudioOutput(push: { received.append($0.first!) }, healthy: { true }, stop: {})
        let log = MacDiagnostics()
        output.diagnostics = log
        let stream = UUID()
        let voice = VoicePlayback(stream: stream, output: output)
        var reader = AudioFrame.Reader(stream: stream, voice: true)
        func deliver(_ n: UInt64, sent: UInt64, arrived: Double, queued: Double = 0) throws {
            let data = AudioFrame.encode(stream: stream, sequence: n, elapsed: sent,
                                         samples: Data(repeating: UInt8(n), count: 960), press: 1)
            let packet = try XCTUnwrap(reader.decode(data.dropFirst(4), at: arrived))
            _ = voice.receive(packet, highest: 1, at: arrived + queued)
        }
        _ = voice.begin(1, at: 0)
        try deliver(1, sent: 0, arrived: 0)
        try deliver(2, sent: 10_000, arrived: 0.360)
        try deliver(3, sent: 20_000, arrived: 0.402, queued: 0.010)
        XCTAssertEqual(voice.deadline, 2)
        XCTAssertEqual(received, [1])
        try deliver(4, sent: 400_000, arrived: 0.420)
        XCTAssertEqual(voice.deadline, 2.420, accuracy: 0.001)
        XCTAssertEqual(received, [1, 4])
        voice.cancel()
        XCTAssertEqual(log.entries.filter { $0.category == "音频积压" }.count, 2)
        let report = log.report(state: "test")
        XCTAssertTrue(report.contains("已恢复收音"))
        XCTAssertTrue(report.contains("最大额外积压 392 毫秒"))
        XCTAssertTrue(report.contains("过期跳过 20 毫秒"))
    }
}
#endif
