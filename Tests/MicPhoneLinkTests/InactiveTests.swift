#if os(macOS)
import XCTest
@testable import MicPhoneLink

final class InactiveTests: XCTestCase {
    @MainActor
    func testInactiveReleasesKeyboardAndBlocksNewPressWithoutReconnecting() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        try await f.pair()
        let session = try XCTUnwrap(f.phone.connectionID)
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }

        f.phone.resignActive()
        XCTAssertNil(f.phone.activeID)
        try await eventually(timeout: 1) { f.keys.releasedAt.count == 1 && f.phone.pendingID == nil }
        f.phone.begin("main")
        f.phone.tap("enter")
        XCTAssertNil(f.phone.activeID)
        XCTAssertNil(f.phone.pendingID)

        f.phone.activate()
        XCTAssertEqual(f.phone.connectionID, session)
        f.phone.tap("enter")
        try await eventually { f.keys.releasedAt.count == 2 }
        XCTAssertEqual(f.keys.pressed, [[63], [36]])
    }

    @MainActor
    func testInactiveStopsVoiceAndAllowsSilentRearmOnSameSession() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        f.mac.configureAudio(available: { true }) {
            AudioOutput(push: { _ in }, healthy: { true }, stop: {})
        }
        try await f.pair()
        let session = try XCTUnwrap(f.phone.connectionID)
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady }
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }

        f.phone.resignActive()
        XCTAssertNil(f.phone.activeID)
        XCTAssertEqual(f.phone.audioState, .idle)
        f.phone.startVoice()
        XCTAssertEqual(f.phone.audioState, .idle)
        try await eventually(timeout: 1) {
            f.keys.releasedAt.count == 1 && f.mac.audioState == .idle && f.phone.pendingID == nil
        }
        f.phone.activate()
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady }
        XCTAssertEqual(f.phone.connectionID, session)
        XCTAssertNil(f.mac.activeID)
        XCTAssertNil(f.mac.audioStarted)
        XCTAssertEqual(f.keys.pressed, [[63]])

        f.phone.resignActive()
        f.phone.deactivate()
        try await eventually(timeout: 1) { !f.mac.connected && !f.phone.connected }
    }

    @MainActor
    func testWirelessMicrophoneKeepsStreamingThroughInactivityAndBackground() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        var received = 0
        f.mac.configureAudio(available: { true }) {
            AudioOutput(push: { _ in received += 1 }, healthy: { true }, stop: {})
        }
        try await f.pair()
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        let block = Data(count: AudioFrame.sampleBytes)
        f.phone.sendAudio(block)
        try await eventually { received == 1 }
        f.phone.resignActive()
        f.phone.sendAudio(block)
        try await eventually { received == 2 }
        f.phone.deactivate()
        f.phone.sendAudio(block)
        try await eventually { received == 3 }
        f.phone.stopAudio()
        try await eventually { !f.phone.connected && !f.mac.connected }
    }

    @MainActor
    func testRepeatedInactivityDoesNotExtendGraceOrCloseAResumedSession() async throws {
        let idle = try RemoteFixture()
        defer { idle.stop() }
        let resumed = try RemoteFixture()
        defer { resumed.stop() }
        try await idle.pair()
        try await resumed.pair()
        let session = try XCTUnwrap(resumed.phone.connectionID)
        resumed.phone.resignActive()
        idle.phone.resignActive()
        resumed.phone.activate()
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(idle.phone.connected)
        idle.phone.resignActive()
        try await eventually(timeout: 5) { !idle.phone.connected && !idle.mac.connected }
        XCTAssertNil(idle.phone.retryAt)
        XCTAssertEqual(resumed.phone.connectionID, session)
    }
}
#endif
