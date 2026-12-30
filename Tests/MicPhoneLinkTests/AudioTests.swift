#if os(macOS)
import Network
import XCTest
@testable import MicPhoneLink

@MainActor
private final class TestMicrophone {
    var available = true
    var healthy = true
    var failStart = false
    var received: [Data] = []
    var opened = 0
    var stopped = 0

    init(_ f: RemoteFixture) {
        f.mac.configureAudio(available: { self.available }) {
            if self.failStart { throw LinkError.noAccess }
            self.opened += 1
            return AudioOutput(push: { self.received.append($0) }, healthy: { self.healthy },
                               stop: { self.stopped += 1 })
        }
    }
}

final class AudioTests: XCTestCase {
    private let block = Data(repeating: 0x40, count: 960)

    @MainActor
    func testWirelessCaptureIssueIsDistinctFromDeliberateStop() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = TestMicrophone(f)
        try await f.pair()
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        f.phone.stopAudio(issue: .routeChanged)
        try await eventually { sink.stopped == 1 }
        XCTAssertTrue(f.mac.audioError?.contains("音频设备") == true)
        XCTAssertTrue(f.phone.connected)
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        f.phone.stopAudio()
        try await eventually { sink.stopped == 2 }
        XCTAssertNil(f.mac.audioError)
        XCTAssertTrue(f.mac.diagnostics.entries.contains { !$0.failed && $0.text == "已停止收音" })
    }

    @MainActor
    func testWirelessReceiptExpiresWhenPCMStopsAndClearsOnDisconnect() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = TestMicrophone(f)
        try await f.pair()
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        f.phone.sendAudio(block)
        try await eventually { f.phone.macReception == .signal }
        try await eventually { f.phone.macReception == .waiting }
        XCTAssertEqual(f.phone.audioState, .streaming)
        XCTAssertEqual(sink.received, [block])
        f.phone.sendAudio(Data(count: AudioFrame.sampleBytes))
        try await eventually { f.phone.macReception == .silent }
        f.mac.disconnect()
        try await eventually { !f.phone.connected }
        XCTAssertEqual(f.phone.macReception, .waiting)
        XCTAssertNil(f.phone.macInput)
    }

    func testBinaryFrameBoundariesOrderingAndBacklog() throws {
        let id = UUID()
        func frame(_ number: UInt64, elapsed: UInt64 = 0) -> Data {
            AudioFrame.encode(stream: id, sequence: number, elapsed: elapsed, samples: block)
        }
        let bytes = frame(1)
        XCTAssertEqual(bytes.prefix(4), Data([0, 0, 3, 224]))
        XCTAssertEqual(bytes.count, 996)
        var reader = AudioFrame.Reader(stream: id)
        var other = AudioFrame.Reader(stream: UUID())
        let first = bytes.dropFirst(4)
        XCTAssertThrowsError(try other.decode(first, at: 1)) {
            XCTAssertEqual($0 as? AudioFrame.Failure, .stream)
        }
        XCTAssertThrowsError(try reader.decode(first.dropLast(), at: 1)) {
            XCTAssertEqual($0 as? AudioFrame.Failure, .size(991))
        }
        XCTAssertThrowsError(try reader.decode(frame(2).dropFirst(4), at: 1)) {
            XCTAssertEqual($0 as? AudioFrame.Failure, .sequence(expected: 1, received: 2))
        }
        XCTAssertEqual(try reader.decode(first, at: 1)?.samples, block)
        XCTAssertThrowsError(try reader.decode(first, at: 1.01))
        XCTAssertEqual(try reader.decode(frame(2, elapsed: 10_000).dropFirst(4), at: 1.011)?.samples, block)
        XCTAssertThrowsError(try reader.decode(frame(3).dropFirst(4), at: 1.02)) {
            XCTAssertEqual($0 as? AudioFrame.Failure, .timestamp)
        }
        let late = try XCTUnwrap(reader.decode(frame(3, elapsed: 20_000).dropFirst(4), at: 1.6))
        XCTAssertEqual(late.backlog, 0.58, accuracy: 0.00001)
        XCTAssertEqual(try reader.decode(frame(4, elapsed: 600_000).dropFirst(4), at: 1.61)?.samples, block)
        XCTAssertEqual(AudioFrame.rms(block), Double(0x4040) / 32768, accuracy: 0.00001)
        XCTAssertEqual(AudioFrame.rms(Data(count: 960)), 0)
    }

    @MainActor
    func testAudioAndKeyAreExclusiveAndStopIsImmediate() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = TestMicrophone(f)
        try await f.pair()
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID != nil }
        f.phone.startAudio()
        XCTAssertEqual(f.phone.audioState, .idle)
        f.phone.end("main")
        try await eventually { f.phone.pendingID == nil }
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        XCTAssertEqual(f.mac.audioState, .connecting)
        f.phone.begin("main")
        f.phone.tap("enter")
        f.phone.sendAudio(block)
        try await eventually { sink.received.count == 1 }
        XCTAssertEqual(sink.received, [block])
        XCTAssertNotNil(f.mac.audioStarted)
        XCTAssertEqual(f.mac.audioLevel, AudioFrame.rms(block))
        XCTAssertEqual(f.keys.pressed, [[63]])
        f.phone.stopAudio()
        f.phone.sendAudio(block)
        try await eventually { f.mac.audioState == .idle }
        XCTAssertEqual(sink.received.count, 1)
        let summaries = f.mac.diagnostics.entries.filter { $0.category == "收音汇总" }
        XCTAssertEqual(summaries.count, 1)
        XCTAssertTrue(summaries.first?.text.contains("收到 10 毫秒音频") == true)
        XCTAssertFalse(f.mac.diagnostics.entries.contains { $0.category == "麦克风使用" })
        XCTAssertEqual(sink.stopped, 1)
        XCTAssertEqual(f.mac.audioLevel, 0)
        XCTAssertNil(f.mac.audioStarted)
        XCTAssertNil(f.mac.audioError)
        f.phone.tap("enter")
        try await eventually { f.keys.pressed.count == 2 }
    }

    @MainActor
    func testBackgroundAudioWithNoKeyboardPermissionAndMacStop() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = TestMicrophone(f)
        try await f.pair()
        f.mac.updatePermission(false)
        try await eventually { !f.phone.canPost }
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        f.phone.sendAudio(block)
        try await eventually { f.mac.audioState == .streaming }
        f.phone.deactivate()
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(460))
            f.phone.sendAudio(block)
        }
        try await eventually { sink.received.count == 6 }
        XCTAssertTrue(f.mac.connected)
        f.mac.stopAudio()
        try await eventually { !f.phone.connected && !f.mac.connected }
        XCTAssertEqual(f.phone.audioState, .idle)
        XCTAssertNil(f.phone.audioError)
        XCTAssertEqual(sink.stopped, 1)
        f.phone.activate()
        try await eventually { f.phone.connected }
        XCTAssertEqual(f.mac.audioState, .idle)
        XCTAssertEqual(sink.opened, 1)
        XCTAssertTrue(f.keys.pressed.isEmpty)
    }

    @MainActor
    func testMacDisconnectDuringBackgroundAudioStaysPaused() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = TestMicrophone(f)
        try await f.pair()
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        f.phone.sendAudio(block)
        try await eventually { f.mac.audioState == .streaming }
        f.phone.deactivate()
        f.mac.disconnect()
        try await eventually { !f.phone.connected && f.phone.message != nil }
        f.phone.activate()
        XCTAssertEqual(f.phone.status, "未连接")
        XCTAssertEqual(f.phone.audioState, .idle)
        XCTAssertEqual(sink.stopped, 1)
    }

    @MainActor
    func testDeviceAndNetworkFailuresLeaveKeyboardUsable() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        try await f.pair()
        f.phone.startAudio()
        XCTAssertFalse(f.phone.audioAvailable)
        XCTAssertEqual(f.phone.audioState, .idle)
        let sink = TestMicrophone(f)
        try await eventually { f.phone.audioAvailable }
        sink.failStart = true
        f.phone.startAudio()
        try await eventually { f.phone.audioError != nil && f.phone.audioState == .idle }
        XCTAssertEqual(sink.opened, 0)
        sink.failStart = false
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        f.phone.sendAudio(block)
        try await eventually { f.mac.audioState == .streaming }
        sink.healthy = false
        sink.available = false
        try await eventually { f.phone.audioState == .idle && !f.phone.audioAvailable }
        XCTAssertNotNil(f.phone.audioError)
        XCTAssertEqual(sink.stopped, 1)
        f.phone.tap("enter")
        try await eventually { f.keys.releasedAt.count == 1 && f.phone.pendingID == nil }
        sink.healthy = true
        sink.available = true
        f.mac.refreshAudioAvailability()
        try await eventually { f.phone.audioAvailable }
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        f.phone.sendAudio(block)
        try await eventually { f.mac.audioState == .streaming }
        f.mac.stop()
        try await eventually { !f.phone.connected && f.phone.audioState == .idle }
        f.mac.start()
        try await eventually { f.phone.connected }
        XCTAssertEqual(f.mac.audioState, .idle)
        XCTAssertEqual(sink.opened, 2)
        XCTAssertEqual(sink.stopped, 2)
    }

    @MainActor
    func testCancelledOpenAndFastRestartCannotResurrectStaleAudio() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = TestMicrophone(f)
        try await f.pair()
        f.phone.startAudio()
        f.phone.stopAudio()
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        f.phone.sendAudio(block)
        try await eventually { f.mac.audioState == .streaming }
        f.phone.stopAudio()
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        try await Task.sleep(for: .milliseconds(400))
        f.phone.sendAudio(Data(count: 960))
        try await eventually { sink.received.count == 2 }
        XCTAssertEqual(sink.received, [block, Data(count: 960)])
        XCTAssertEqual(f.mac.audioLevel, 0)
        XCTAssertEqual(sink.opened, 2)
        XCTAssertEqual(sink.stopped, 1)
        f.phone.sendAudio(Data(count: 959))
        try await eventually { f.mac.audioState == .idle }
        XCTAssertNotNil(f.phone.audioError)
        XCTAssertTrue(f.mac.connected)
        XCTAssertEqual(sink.stopped, 2)
    }

    @MainActor
    func testSkydiveRejectsDisabledStaleOrMismatchedRequestsAndDeduplicatesStop() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        var targeted: [[UInt16]] = []
        f.mac.pressInSkydive = { targeted.append($0) }
        let qr = try PairingCode.parse(await f.start())
        let control = try f.channel(qr)
        defer { control.close() }
        var current: Layout?
        var results: [ResultKind] = []
        control.onReady = { control.send(.hello(secret: qr.ticket, pairing: true, name: "Test")) }
        control.onPacket = { packet in
            switch packet.message {
            case let .welcome(_, _, layout, _):
                control.session = packet.session
                current = layout
            case let .layout(layout, _): current = layout
            case let .ping(number, _, _): control.send(.pong(number, held: nil))
            case let .ack(_, kind, _): results.append(kind)
            default: break
            }
        }
        control.start()
        try await eventually { f.mac.connected && current != nil }
        let original = try XCTUnwrap(current?.version)
        control.send(.skydive(.stop, stream: nil, press: 1, version: original))
        try await eventually { results.count == 1 }
        f.mac.setSkydiveEnabled(true)
        try await eventually { current?.skydiveEnabled == true }
        let enabled = try XCTUnwrap(current?.version)
        XCTAssertNotEqual(original, enabled)
        control.send(.skydive(.stop, stream: nil, press: 2, version: original))
        control.send(.skydive(.stop, stream: UUID(), press: 3, version: enabled))
        control.send(.action(.tap, id: SkydiveAction.stop.id, press: 4, version: enabled))
        control.send(.skydive(.open, stream: nil, press: 5, version: enabled))
        try await eventually { results.count == 5 }
        XCTAssertEqual(results, Array(repeating: .rejected, count: 5))
        XCTAssertTrue(targeted.isEmpty && f.keys.pressed.isEmpty)
        for _ in 1...2 { control.send(.skydive(.stop, stream: nil, press: 6, version: enabled)) }
        try await eventually { results.count == 7 }
        XCTAssertEqual(results.suffix(2), [.released, .released])
        XCTAssertEqual(targeted, [[53], [53]])
        XCTAssertEqual(f.keys.releasedAt.count, 2)
        XCTAssertNil(f.mac.activeID)
    }

    @MainActor
    func testSkydiveStopDoesNotSendSecondEscapeOnFailedRelease() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        var targeted: [[UInt16]] = []
        f.mac.pressInSkydive = { targeted.append($0) }
        f.mac.setSkydiveEnabled(true)
        try await f.pair()
        f.keys.denyRelease = true
        f.phone.controlSkydive(.stop)
        try await eventually { !f.phone.canPost && f.phone.feedback?.kind == .error }
        XCTAssertFalse(f.phone.canControlSkydive(.stop))
        f.keys.denyRelease = false
        try await eventually { f.phone.canPost && f.keys.releasedAt.count == 1 }
        XCTAssertEqual(targeted, [[53]])
        f.phone.deactivate()
        XCTAssertFalse(f.phone.skydiveEnabled)
        XCTAssertFalse(f.phone.canControlSkydive(.stop))
    }

    @MainActor
    func testAudioRequiresCurrentSessionAndSingleUseTicket() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = TestMicrophone(f)
        let qr = try PairingCode.parse(await f.start())
        let control = try f.channel(qr)
        defer { control.close() }
        let id = UUID()
        var version: UUID?
        var ticket: Data?
        var rejected = false
        control.onReady = { control.send(.hello(secret: qr.ticket, pairing: true, name: "Test")) }
        control.onPacket = { packet in
            switch packet.message {
            case let .welcome(_, _, layout, _):
                control.session = packet.session
                version = layout.version
            case let .ping(number, _, _): control.send(.pong(number, held: nil))
            case .permission: control.send(.audioOpen(id))
            case let .audioTicket(stream, value):
                XCTAssertEqual(stream, id)
                ticket = value
            case .ack(_, .rejected, _): rejected = true
            default: break
            }
        }
        control.start()
        try await eventually { ticket != nil }
        let secret = try XCTUnwrap(ticket)
        let session = try XCTUnwrap(control.session)

        func bind(_ session: UUID, _ secret: Data) throws -> Channel {
            let link = try f.channel(qr)
            link.session = session
            link.onReady = { [weak link] in link?.send(.audioBind(id, secret)) }
            return link
        }

        func expectRefusal(_ session: UUID, _ secret: Data) async throws {
            let link = try bind(session, secret)
            defer { link.close() }
            var closed = false
            link.onClose = { closed = true }
            link.onPacket = { _ in XCTFail("Unexpected audio authorization") }
            link.start()
            try await eventually { closed }
        }

        try await expectRefusal(UUID(), secret)
        try await expectRefusal(session, newSecret())
        XCTAssertEqual(sink.opened, 0)
        let audio = try bind(session, secret)
        defer { audio.close() }
        var ready = false
        audio.onPacket = { packet in
            if case let .audioReady(stream) = packet.message { ready = stream == id }
        }
        audio.start()
        try await eventually { ready }
        try await expectRefusal(session, secret)
        XCTAssertEqual(sink.opened, 1)
        control.send(.action(.begin, id: "main", press: 1, version: try XCTUnwrap(version)))
        try await eventually { rejected }
        XCTAssertTrue(f.keys.pressed.isEmpty)
        audio.sendAudio(AudioFrame.encode(stream: id, sequence: 1, elapsed: 0, samples: block))
        try await eventually { sink.received.count == 1 }
        // Simulate packets queued in transit: their send times are still
        // 10 ms apart, but the Mac waits 420 ms before it gets the second.
        try await Task.sleep(for: .milliseconds(420))
        audio.sendAudio(AudioFrame.encode(stream: id, sequence: 2, elapsed: 10_000, samples: block))
        let fresh = Data(repeating: 0x20, count: AudioFrame.sampleBytes)
        let third = AudioFrame.encode(stream: id, sequence: 3, elapsed: 420_000, samples: fresh)
        audio.sendAudio(third)
        try await eventually { sink.received.last == fresh }
        XCTAssertEqual(sink.received, [block, fresh])
        XCTAssertTrue(f.mac.diagnostics.entries.contains { $0.text.contains("已恢复收音") })
        XCTAssertEqual(f.mac.audioState, .streaming)
        audio.sendAudio(third) // a real duplicate must still stop the stream
        try await eventually { f.mac.audioState == .idle }
        XCTAssertTrue(f.mac.connected)
        XCTAssertTrue(f.mac.audioError?.contains("音频帧序异常") == true)
        XCTAssertEqual(sink.stopped, 1)
        XCTAssertEqual(sink.received.count, 2)
    }

    @MainActor
    func testMissingAudioPacketsTimeOutEvenWithValidHeartbeats() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let sink = TestMicrophone(f)
        try await f.pair()
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        f.phone.sendAudio(Data(count: 960))
        try await eventually { f.mac.audioState == .streaming }
        try await eventually(timeout: 3.5) { f.phone.audioState == .idle }
        XCTAssertNotNil(f.phone.audioError)
        XCTAssertTrue(f.phone.connected)
        XCTAssertTrue(f.mac.connected)
        XCTAssertEqual(sink.stopped, 1)
    }
}
#endif
