#if os(macOS)
import XCTest
@testable import MicPhoneLink

@MainActor
private final class VoiceSink {
    var frames: [Data] = []
    var clears = 0
    var flushes = 0
    var healthy = true

    func open() -> AudioOutput {
        AudioOutput(push: { self.frames.append($0) }, healthy: { self.healthy },
                    clear: { self.clears += 1 }, flush: { self.flushes += 1 }, stop: {})
    }

    func connect(_ f: RemoteFixture) async throws {
        f.mac.configureAudio(available: { true }, open: open)
        try await f.pair()
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady && f.mac.voiceMode && f.mac.audioState == .streaming }
    }
}

final class VoiceTests: XCTestCase {
    private let tone = Data(repeating: 0x20, count: AudioFrame.sampleBytes)
    private let silence = Data(count: AudioFrame.sampleBytes)

    @MainActor
    func testCaptureIssueReleasesOnlyCurrentPhraseAndNextPressWorks() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = VoiceSink()
        try await sink.connect(f)
        let session = try XCTUnwrap(f.phone.connectionID)
        f.phone.begin("main")
        f.phone.sendAudio(tone)
        try await eventually { f.phone.confirmedID == "main" && sink.frames == [self.tone] }

        f.phone.cancelVoice(issue: .systemInterruption)
        XCTAssertNil(f.phone.activeID)
        f.phone.sendAudio(tone)
        f.phone.cancelVoice(issue: .routeChanged)
        try await eventually { f.phone.pendingID == nil && f.keys.releasedAt.count == 1 }
        XCTAssertTrue(f.phone.voiceReady && f.mac.voiceMode)
        XCTAssertNil(f.mac.audioStarted)
        XCTAssertNil(f.mac.audioError)
        XCTAssertFalse(f.phone.recoveringVoice)
        XCTAssertEqual(sink.flushes, 0)
        XCTAssertEqual(f.keys.pressed.count, 1)
        XCTAssertEqual(sink.frames, [tone])
        let failures = f.mac.diagnostics.entries.filter { $0.category == "手机收音" && $0.failed }
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures.first?.text.contains("系统中断") == true)

        f.phone.begin("main")
        f.phone.sendAudio(silence)
        try await eventually { f.phone.confirmedID == "main" && sink.frames.count == 2 }
        f.phone.end("main")
        try await eventually { f.keys.releasedAt.count == 2 }
        XCTAssertEqual(f.phone.connectionID, session)
        XCTAssertEqual(f.keys.pressed.count, 2)
        XCTAssertEqual(sink.frames, [tone, silence])
    }

    @MainActor
    func testReceiptRequiresAcceptedPCMAndResetsAtTheNextPress() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = VoiceSink()
        try await sink.connect(f)
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        XCTAssertEqual(f.phone.macReception, .waiting)
        f.phone.sendAudio(silence)
        try await eventually { f.phone.macReception == .silent }
        f.phone.sendAudio(tone)
        try await eventually { f.phone.macReception == .signal }
        XCTAssertEqual(sink.frames, [silence, tone])
        XCTAssertTrue(f.keys.releasedAt.isEmpty)
        f.phone.end("main")
        try await eventually { f.keys.releasedAt.count == 1 }
        XCTAssertEqual(f.phone.macReception, .signal)
        f.phone.begin("main")
        XCTAssertEqual(f.phone.macReception, .waiting)
        try await eventually { f.phone.confirmedID == "main" }
        f.phone.sendAudio(silence)
        try await eventually { f.phone.macReception == .silent }
        f.phone.stopAudio()
        XCTAssertEqual(f.phone.macReception, .waiting)
        try await eventually { f.keys.releasedAt.count == 2 && !f.mac.voiceMode }
    }

    @MainActor
    func testLateTailConfirmsShortUtteranceWithoutDelayingRelease() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = VoiceSink()
        try await sink.connect(f)
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        let tail = try XCTUnwrap(f.phone.endVoice())
        XCTAssertNil(f.phone.activeID)
        tail(tone)
        tail(nil)
        try await eventually { f.keys.releasedAt.count == 1 && sink.frames.count == 1 }
        // The auxiliary tap may reach the Mac before the next heartbeat.
        f.phone.tap("enter")
        try await eventually { f.keys.releasedAt.count == 2 && f.phone.macReception == .signal }
        XCTAssertEqual(sink.frames, [tone])
        XCTAssertNil(f.mac.activeID)
    }

    @MainActor
    func testVoiceRequiresMappingPermissionAndPreparedAudio() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        try await f.pair()
        f.phone.startVoice()
        XCTAssertEqual(f.phone.audioState, .idle)
        let sink = VoiceSink()
        f.mac.configureAudio(available: { true }, open: sink.open)
        f.mac.updatePermission(false)
        try await eventually { f.phone.audioAvailable && !f.phone.canPost }
        f.phone.startVoice()
        XCTAssertFalse(f.phone.voiceMode)
        var buttons = f.mac.buttons
        buttons[0].codes = []
        f.mac.setButtons(buttons)
        f.mac.updatePermission(true)
        try await eventually { f.phone.buttons == buttons && f.phone.canPost }
        f.phone.startVoice()
        XCTAssertFalse(f.phone.voiceMode)
        XCTAssertFalse(f.mac.voiceMode)
        XCTAssertTrue(f.keys.pressed.isEmpty)
    }

    @MainActor
    func testVoiceHoldsThroughSilenceAndReleasesBeforeAudioEnds() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = VoiceSink()
        try await sink.connect(f)
        XCTAssertNil(f.mac.audioStarted)
        f.phone.sendAudio(tone)
        f.phone.begin("main")
        f.phone.sendAudio(silence)
        try await eventually { f.phone.confirmedID == "main" && !sink.frames.isEmpty }
        XCTAssertEqual(sink.frames, [silence])
        XCTAssertNotNil(f.mac.audioStarted)
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(460))
            f.phone.sendAudio(silence)
            f.phone.tap("enter")
            XCTAssertEqual(f.mac.activeID, "main")
            XCTAssertTrue(f.keys.releasedAt.isEmpty)
        }
        let finish = try XCTUnwrap(f.phone.endVoice())
        XCTAssertNil(f.phone.activeID)
        try await eventually { f.keys.releasedAt.count == 1 && f.phone.pendingID == nil }
        XCTAssertEqual(f.keys.pressed, [[63]])
        XCTAssertNil(f.mac.audioStarted)
        XCTAssertEqual(sink.flushes, 0)
        // No marker has been sent yet. The key must already be up.
        finish(nil)
        XCTAssertTrue(f.phone.voiceReady)
        f.phone.tap("enter")
        f.phone.sendAudio(tone)
        try await eventually { f.keys.releasedAt.count == 2 && f.phone.pendingID == nil }
        XCTAssertEqual(f.keys.pressed, [[63], [36]])
        XCTAssertFalse(sink.frames.contains(tone))
        XCTAssertNil(f.mac.audioStarted)
    }

    @MainActor
    func testLiftBeforeAckThenNewPressIgnoresOldConverterAndUsesNewMapping() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = VoiceSink()
        try await sink.connect(f)
        f.phone.begin("main")
        let stale = try XCTUnwrap(f.phone.endVoice())
        f.phone.begin("main")
        stale(tone)
        stale(nil)
        f.phone.sendAudio(silence)
        try await eventually { f.phone.confirmedID == "main" && sink.frames.count == 1 }
        XCTAssertEqual(f.keys.pressed, [[63], [63]])
        XCTAssertEqual(f.keys.releasedAt.count, 1)
        XCTAssertEqual(sink.frames, [silence])
        var buttons = f.mac.buttons
        buttons[0].codes = [61, 40]
        f.mac.setButtons(buttons)
        try await eventually { f.phone.buttons == buttons }
        XCTAssertEqual(f.mac.activeID, "main")
        f.phone.end("main")
        try await eventually { f.keys.releasedAt.count == 2 && sink.flushes == 1 }
        f.phone.begin("main")
        f.phone.sendAudio(tone)
        try await eventually { f.phone.confirmedID == "main" && sink.frames.count == 2 }
        XCTAssertEqual(f.keys.pressed.last, [61, 40])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sink.clears, 2)
        f.phone.cancel()
        try await eventually { f.keys.releasedAt.count == 3 && sink.clears == 3 }
        XCTAssertEqual(sink.flushes, 1)
        XCTAssertTrue(f.phone.voiceReady)
    }

    @MainActor
    func testEmergencyReleasePermissionAndAudioFailureLeaveNoKeyDown() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = VoiceSink()
        try await sink.connect(f)
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID != nil }
        f.mac.releaseNow()
        try await eventually { f.phone.activeID == nil }
        XCTAssertTrue(f.phone.voiceReady)
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID != nil }
        f.mac.updatePermission(false)
        try await eventually { f.phone.activeID == nil && f.phone.audioState == .idle }
        XCTAssertEqual(f.keys.releasedAt.count, 2)
        f.mac.updatePermission(true)
        try await eventually { f.phone.canPost }
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady }
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID != nil }
        sink.healthy = false
        try await eventually { f.phone.audioState == .idle && f.phone.activeID == nil }
        XCTAssertEqual(f.keys.releasedAt.count, 3)
        XCTAssertFalse(f.mac.voiceMode)
        XCTAssertNotNil(f.phone.audioError)
        XCTAssertTrue(f.phone.connected)
        f.phone.tap("enter")
        try await eventually { f.keys.releasedAt.count == 4 }
    }

    @MainActor
    func testIdleDoesNotTimeoutAndStalledVoiceRecoversWithoutRepressing() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = VoiceSink()
        try await sink.connect(f)
        try await Task.sleep(for: .milliseconds(5600))
        XCTAssertTrue(f.phone.voiceReady)
        XCTAssertTrue(sink.frames.isEmpty)
        f.phone.begin("main")
        f.phone.sendAudio(silence)
        try await eventually { f.phone.confirmedID != nil && sink.frames.count == 1 }
        try await eventually(timeout: 3.5) { f.phone.audioState == .idle && f.phone.activeID == nil }
        XCTAssertTrue(f.phone.connected)
        XCTAssertTrue(f.phone.audioError?.contains("连续 2 秒没有可用音频") == true)
        XCTAssertEqual(f.keys.releasedAt.count, 1)
        XCTAssertEqual(sink.clears, 1)
        XCTAssertEqual(sink.flushes, 0)
        try await eventually(timeout: 2) { f.phone.voiceReady }
        XCTAssertNil(f.phone.audioError)
        XCTAssertNil(f.phone.activeID)
        XCTAssertEqual(f.keys.pressed.count, 1)
        f.phone.begin("main")
        f.phone.sendAudio(tone)
        try await eventually { sink.frames.last == self.tone && f.phone.confirmedID == "main" }
        f.phone.end("main")
        try await eventually { f.keys.releasedAt.count == 2 }
    }

    @MainActor
    func testAudioTransportRecoveryNeverReplaysHeldKeyOrOldPCM() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = VoiceSink()
        try await sink.connect(f)
        let session = try XCTUnwrap(f.phone.connectionID)
        f.phone.begin("main")
        f.phone.sendAudio(tone)
        try await eventually { f.phone.confirmedID == "main" && sink.frames.count == 1 }
        f.mac.audioTransportLost()
        try await eventually { f.phone.recoveringVoice && f.phone.pendingID == nil }
        XCTAssertTrue(f.mac.diagnostics.entries.contains { $0.category == "网络" && $0.text.contains("音频连接已断开") })
        XCTAssertEqual(f.keys.releasedAt.count, 1)
        XCTAssertNil(f.phone.activeID)
        f.phone.begin("main")
        f.phone.sendAudio(silence)
        try await eventually { f.phone.voiceReady && f.phone.restored }
        XCTAssertEqual(f.phone.connectionID, session)
        XCTAssertEqual(f.keys.pressed, [[63]])
        XCTAssertEqual(sink.frames, [tone])
        f.phone.begin("main")
        f.phone.sendAudio(silence)
        try await eventually { sink.frames.count == 2 && f.phone.confirmedID != nil }
        XCTAssertFalse(f.phone.restored)
        f.phone.end("main")
        try await eventually { f.keys.releasedAt.count == 2 }
        XCTAssertEqual(sink.frames, [tone, silence])
    }

    @MainActor
    func testRetriesStopAfterThreeUnstableReopensAndManualRetryWorks() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = VoiceSink()
        try await sink.connect(f)
        for _ in 0..<3 {
            f.mac.audioTransportLost()
            try await eventually { f.phone.recoveringVoice }
            try await eventually { f.phone.voiceReady }
        }
        f.mac.audioTransportLost()
        try await eventually { f.phone.audioState == .idle }
        XCTAssertFalse(f.phone.recoveringVoice)
        XCTAssertNotNil(f.phone.audioError)
        XCTAssertTrue(f.phone.connected)
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady }
        XCTAssertTrue(f.keys.pressed.isEmpty)
    }

    @MainActor
    func testStopPermissionLossAndBackgroundCancelPendingRecovery() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = VoiceSink()
        try await sink.connect(f)
        for kind in ["stop", "permission", "background"] {
            f.mac.audioTransportLost()
            try await eventually { f.phone.recoveringVoice }
            switch kind {
            case "stop": f.phone.stopAudio()
            case "permission": f.mac.updatePermission(false)
            default: f.phone.deactivate()
            }
            try await eventually { !f.phone.recoveringVoice }
            try await Task.sleep(for: .milliseconds(700))
            XCTAssertEqual(f.mac.audioState, .idle, kind)
            XCTAssertEqual(f.phone.audioState, .idle, kind)
            if kind == "background" { break }
            f.mac.updatePermission(true)
            try await eventually { f.phone.canPost }
            f.phone.startVoice()
            try await eventually { f.phone.voiceReady }
        }
        XCTAssertTrue(f.keys.pressed.isEmpty)
    }

    @MainActor
    func testNeitherMacStopNorWirelessTransportLossRestartsCapture() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = VoiceSink()
        try await sink.connect(f)
        f.mac.stopAudio()
        try await eventually { f.phone.audioState == .idle }
        XCTAssertFalse(f.phone.recoveringVoice)
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        f.mac.audioTransportLost()
        try await eventually { f.phone.audioState == .idle }
        XCTAssertFalse(f.phone.recoveringVoice)
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertTrue(f.phone.connected)
        XCTAssertEqual(f.mac.audioState, .idle)
        XCTAssertTrue(f.keys.pressed.isEmpty)
    }

    @MainActor
    func testMacStopAndFastModeSwitchReleaseWithoutResumingHeldKey() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = VoiceSink()
        try await sink.connect(f)
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID != nil }
        f.mac.stopAudio()
        XCTAssertNil(f.mac.activeID)
        try await eventually { f.phone.activeID == nil && !f.phone.voiceMode }
        XCTAssertEqual(f.keys.releasedAt.count, 1)
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady }
        f.phone.begin("main")
        f.phone.stopAudio()
        try await eventually { f.phone.pendingID == nil && !f.mac.voiceMode }
        XCTAssertEqual(f.keys.releasedAt.count, 2)
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        f.phone.sendAudio(tone)
        try await eventually { f.mac.audioState == .streaming }
        XCTAssertFalse(f.mac.voiceMode)
        XCTAssertNil(f.mac.activeID)
        XCTAssertEqual(sink.frames, [tone])
        f.phone.stopAudio()
    }

    @MainActor
    func testSecondPhraseMayArriveBeforeFirstControlMessage() throws {
        let sink = VoiceSink()
        let id = UUID()
        let voice = VoicePlayback(stream: id, output: sink.open())
        var reader = AudioFrame.Reader(stream: id, voice: true)
        func receive(_ data: Data, highest: UInt64, at time: TimeInterval) throws -> Data? {
            guard let packet = try reader.decode(data, at: time) else { return nil }
            return voice.receive(packet, highest: highest, at: time)
        }
        _ = try receive(AudioFrame.endMarker(press: 1).dropFirst(4), highest: 0, at: 0)
        let first = AudioFrame.encode(stream: id, sequence: 1, elapsed: 0, samples: tone, press: 2)
        _ = try receive(first.dropFirst(4), highest: 0, at: 0.001)
        _ = voice.begin(1, at: 0.01)
        voice.drain()
        XCTAssertTrue(sink.frames.isEmpty)
        _ = voice.begin(2, at: 0.02)
        let second = AudioFrame.encode(stream: id, sequence: 2, elapsed: 10_000, samples: silence, press: 2)
        _ = try receive(second.dropFirst(4), highest: 2, at: 0.03)
        XCTAssertEqual(sink.frames, [tone, silence])
    }

    @MainActor
    func testEarlyAudioBoundedAndLateAudioCannotPlayIntoNextPress() throws {
        let sink = VoiceSink()
        let id = UUID()
        let voice = VoicePlayback(stream: id, output: sink.open())
        var reader = AudioFrame.Reader(stream: id, voice: true)
        func receive(_ data: Data, highest: UInt64, at time: TimeInterval) throws -> Data? {
            guard let packet = try reader.decode(data, at: time) else { return nil }
            return voice.receive(packet, highest: highest, at: time)
        }
        func frame(_ press: UInt64, _ number: UInt64) -> Data {
            AudioFrame.encode(stream: id, sequence: number, elapsed: (number - 1) * 10_000,
                              samples: Data(repeating: UInt8(number), count: 960), press: press).dropFirst(4)
        }
        for number in 1...8 {
            XCTAssertNil(try receive(frame(1, UInt64(number)), highest: 0, at: Double(number) / 100))
        }
        XCTAssertTrue(sink.frames.isEmpty)
        _ = voice.begin(1, at: 0.081)
        XCTAssertEqual(sink.frames.compactMap(\.first), [3, 4, 5, 6, 7, 8])
        voice.drain()
        _ = try receive(frame(1, 9), highest: 1, at: 0.09)
        _ = try receive(AudioFrame.endMarker(press: 1).dropFirst(4), highest: 1, at: 0.091)
        XCTAssertEqual(sink.flushes, 1)
        _ = voice.begin(2, at: 0.1)
        _ = try receive(frame(1, 10), highest: 2, at: 0.11)
        _ = try receive(frame(2, 1), highest: 2, at: 0.12)
        XCTAssertEqual(sink.frames.compactMap(\.first), [3, 4, 5, 6, 7, 8, 9, 1])
        XCTAssertThrowsError(try receive(frame(2, 1), highest: 2, at: 0.13))
        voice.cancel()
        _ = try receive(frame(3, 1), highest: 2, at: 0.2)
        voice.reject(3)
        _ = try receive(frame(3, 2), highest: 3, at: 0.21)
        XCTAssertEqual(sink.frames.count, 8)
    }
}
#endif
