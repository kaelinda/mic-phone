#if os(macOS)
import Network
import XCTest
@testable import MicPhoneLink

final class ListenerRecoveryTests: XCTestCase {
    @MainActor
    func testPauseNotifiesPhoneReleasesOnlyOnceAndPreservesPairing() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let qr = try PairingCode.parse(await f.pair())
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        f.mac.pause()
        try await eventually { f.phone.macPaused && !f.phone.connected }
        XCTAssertNil(f.phone.retryAt)
        XCTAssertTrue(f.phone.paired && f.mac.paired)
        XCTAssertFalse(f.mac.listenerActive)
        XCTAssertNil(f.mac.activeID)
        XCTAssertEqual(f.keys.releasedAt.count, 1)

        f.mac.start()
        try await eventually { f.mac.listening }
        f.phone.serviceAppeared(serviceName(qr.fingerprint))
        try await eventually { f.phone.connected && f.mac.connected }
        XCTAssertFalse(f.phone.macPaused)
        XCTAssertEqual(f.keys.pressed, [[63]])
        XCTAssertNil(f.phone.activeID)
    }

    @MainActor
    func testResumeAnnouncementBeforeServerIsReadyStillRetries() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let qr = try PairingCode.parse(await f.pair())
        f.mac.pause()
        try await eventually { f.phone.macPaused }
        f.phone.serviceAppeared("MicPhone-unrelated")
        XCTAssertTrue(f.phone.macPaused)
        f.phone.serviceAppeared(serviceName(qr.fingerprint))
        try await eventually(timeout: 10) { f.phone.retryAt != nil }
        XCTAssertFalse(f.phone.macPaused)
        f.mac.start()
        try await eventually { f.phone.connected }
        XCTAssertTrue(f.phone.restored)
        XCTAssertNil(f.phone.retryAt)
    }

    @MainActor
    func testDiscoverySkipsBackoffButCannotOverrideUserDisconnectOrBackground() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let qr = try PairingCode.parse(await f.pair())
        let name = serviceName(qr.fingerprint)
        let session = try XCTUnwrap(f.phone.connectionID)
        f.mac.stop()
        try await eventually { f.phone.retryAt != nil }
        f.mac.start()
        try await eventually { f.mac.listening }
        f.phone.serviceAppeared("MicPhone-other")
        XCTAssertNotNil(f.phone.retryAt)
        f.phone.serviceAppeared(name)
        XCTAssertNil(f.phone.retryAt)
        try await eventually { f.phone.connected }
        XCTAssertNotEqual(session, f.phone.connectionID)
        XCTAssertTrue(f.phone.restored)
        f.phone.deactivate()
        f.phone.serviceAppeared(name)
        try await eventually { !f.mac.connected }
        XCTAssertNil(f.phone.retryAt)
        XCTAssertTrue(f.phone.canReconnect)
        f.phone.activate()
        try await eventually { f.phone.connected }
        f.phone.disconnect()
        f.phone.serviceAppeared(name)
        try await eventually { !f.mac.connected }
        try await Task.sleep(for: .milliseconds(1150))
        XCTAssertTrue(f.phone.canReconnect)
        XCTAssertFalse(f.phone.connected)
        XCTAssertNil(f.phone.retryAt)
    }

    @MainActor
    func testWaitingKeepsListenerAndIssuesRequestedCodeWhenReady() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        f.mac.start()
        XCTAssertTrue(f.mac.listenerActive)
        try await eventually { f.mac.listening }
        let endpoint = try XCTUnwrap(f.mac.testEndpoint)
        f.mac.listenerDidChange(.waiting(.posix(.ENETDOWN)))
        XCTAssertFalse(f.mac.listening)
        XCTAssertTrue(f.mac.listenerActive)
        f.mac.showPairing()
        XCTAssertTrue(f.mac.qrRequested)
        XCTAssertNil(f.mac.pairingCode)
        f.mac.listenerDidChange(.ready)
        XCTAssertEqual(f.mac.testEndpoint, endpoint)
        XCTAssertTrue(f.mac.listening)
        XCTAssertNotNil(f.mac.pairingCode)
        XCTAssertNil(f.mac.message)

        f.mac.listenerDidChange(.waiting(.posix(.ENETDOWN)))
        f.mac.showPairing()
        f.mac.pause()
        f.mac.listenerDidChange(.ready)
        XCTAssertFalse(f.mac.listenerActive)
        XCTAssertFalse(f.mac.listening)
        XCTAssertFalse(f.mac.qrRequested)
        XCTAssertNil(f.mac.pairingCode)
        XCTAssertNil(f.mac.message)
    }

    @MainActor
    func testListenerFailureCanRetryAndDoesNotReportManualPause() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        try await f.pair()
        f.mac.listenerDidChange(.failed(.posix(.ENETDOWN)))
        XCTAssertFalse(f.mac.listenerActive)
        XCTAssertEqual(f.mac.status, "启动失败")
        XCTAssertNotNil(f.mac.message)
        try await eventually { !f.phone.connected }
        XCTAssertFalse(f.phone.macPaused)
        f.mac.start()
        try await eventually { f.mac.connected && f.phone.connected }
        XCTAssertNil(f.mac.message)
        XCTAssertNil(f.mac.pairingCode)
    }
}
#endif
