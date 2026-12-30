#if os(macOS)
import Network
import XCTest
@testable import MicPhoneLink

// Two independent TLS identities on the same host also exercise duplicate display names.
@MainActor
private final class TwoMacs {
    let home: RemoteFixture
    let work: RemoteFixture
    let homeID: String
    let workID: String
    let phone: PhoneRemote

    init() async throws {
        let home = try RemoteFixture()
        let work = try RemoteFixture()
        self.home = home
        self.work = work
        let homeCode = try await home.start()
        let workCode = try await work.start()
        let homeID = try PairingCode.parse(homeCode).fingerprint
        self.homeID = homeID
        self.workID = try PairingCode.parse(workCode).fingerprint
        let phone = PhoneRemote(store: home.phoneStore.store) { id in
            (id == homeID ? home : work).mac.testEndpoint ?? .hostPort(host: "127.0.0.1", port: 1)
        }
        self.phone = phone
        phone.activate()
        try phone.pair(homeCode)
        try await eventually { phone.connected && home.mac.connected }
        try phone.pair(workCode)
        try await eventually { phone.connected && work.mac.connected && !home.mac.connected }
    }

    func stop() {
        phone.deactivate()
        home.stop()
        work.stop()
    }
}

final class KnownMacTests: XCTestCase {
    #if MICPHONE_LIVE_DISCOVERY
    // Opt in to publish two temporary Bonjour services. No system key delivery or saved credentials.
    @MainActor
    func testLiveBonjourFollowsServiceChangesWithoutSwitchingAutomatically() async throws {
        func makeMac() throws -> MacRemote {
            let identity = try ServerIdentity.ephemeral()
            return MacRemote(buttons: [], canPost: false, press: { _ in XCTFail("Unexpected key") },
                             release: {}, store: RemoteFixture.Storage().store,
                             loadIdentity: { identity }, loopback: false)
        }
        let home = try makeMac()
        let work = try makeMac()
        let phone = PhoneRemote(store: RemoteFixture.Storage().store) {
            .service(name: serviceName($0), type: serviceType, domain: "local.", interface: nil)
        }
        defer { phone.deactivate(); work.stop(); home.stop() }
        phone.activate()
        for mac in [home, work] {
            mac.showPairing()
            try await eventually(timeout: 15) { mac.pairingCode != nil }
            try phone.pair(XCTUnwrap(mac.pairingCode))
            try await eventually(timeout: 15) { phone.connected && mac.connected }
        }
        try await eventually(timeout: 15) { phone.knownMacs.filter(\.nearby).count == 2 }
        let homeID = try XCTUnwrap(phone.knownMacs.last?.id)
        home.stop()
        try await eventually(timeout: 15) { phone.knownMacs.last?.nearby == false }
        work.stop()
        try await eventually(timeout: 15) { !phone.connected }
        home.start()
        try await eventually(timeout: 15) { phone.knownMacs.filter(\.nearby).map(\.id) == [homeID] }
        XCTAssertFalse(home.connected)
        phone.connectMac(homeID)
        try await eventually(timeout: 15) { home.connected && phone.connected }
        XCTAssertTrue(work.paired)
    }
    #endif

    @MainActor
    func testNetworkChangeOffersOnlyKnownMacsAndSwitchRequiresTap() async throws {
        let f = try await TwoMacs()
        defer { f.stop() }
        let phone = f.phone
        XCTAssertEqual(phone.knownMacs.map(\.id), [f.workID, f.homeID])
        XCTAssertEqual(Set(phone.knownMacs.map(\.name)).count, 2)
        phone.updateServices([serviceName(f.workID), "MicPhone-unknown"])
        XCTAssertEqual(phone.knownMacs.filter(\.nearby).map(\.id), [f.workID])
        f.work.mac.stop()
        try await eventually { phone.retryAt != nil }
        phone.updateServices([serviceName(f.homeID)])
        phone.serviceAppeared(serviceName(f.homeID))
        XCTAssertEqual(phone.knownMacs.filter(\.nearby).map(\.id), [f.homeID])
        XCTAssertNotNil(phone.retryAt)
        XCTAssertEqual(phone.macID, f.workID)
        XCTAssertFalse(f.home.mac.connected)
        phone.updateServices([])
        phone.connectMac(f.homeID)
        XCTAssertEqual(phone.macID, f.workID, "A stale discovery row cannot switch the target")
        phone.updateServices([serviceName(f.homeID)])
        phone.connectMac(f.homeID)
        try await eventually { phone.connected && f.home.mac.connected }
        XCTAssertNil(phone.retryAt)
        XCTAssertTrue(f.work.mac.paired)
        XCTAssertTrue(f.home.keys.pressed.isEmpty)
        phone.deactivate()
        phone.updateServices([serviceName(f.homeID)])
        XCTAssertFalse(phone.knownMacs.contains(where: \.nearby))
        try await eventually { !f.home.mac.connected }

        let endpoint = try XCTUnwrap(f.home.mac.testEndpoint)
        let reopened = PhoneRemote(store: f.home.phoneStore.store) { _ in endpoint }
        defer { reopened.deactivate() }
        XCTAssertEqual(reopened.knownMacs.map(\.id), [f.homeID, f.workID])
        reopened.activate()
        try await eventually { reopened.connected }
    }

    @MainActor
    func testDiscoveryDuringManualDisconnectAndRemovalOfOtherMac() async throws {
        let f = try await TwoMacs()
        defer { f.stop() }
        let phone = f.phone
        phone.disconnect()
        try await eventually { !f.work.mac.connected }
        phone.updateServices([serviceName(f.workID), serviceName(f.homeID)])
        phone.serviceAppeared(serviceName(f.workID))
        XCTAssertEqual(phone.knownMacs.filter(\.nearby).count, 2)
        XCTAssertTrue(phone.canReconnect)
        XCTAssertNil(phone.retryAt)
        phone.connectMac(f.homeID)
        try await eventually { f.home.mac.connected && phone.connected }
        let session = phone.connectionID
        phone.forgetMac(f.workID)
        XCTAssertEqual(phone.connectionID, session)
        XCTAssertEqual(phone.knownMacs.map(\.id), [f.homeID])
        phone.forget()
        try await eventually { !f.home.mac.paired }
        XCTAssertTrue(phone.knownMacs.isEmpty)
        XCTAssertNil(f.home.phoneStore.data)
    }

    @MainActor
    func testSwitchBlockedWhileHoldingAndRevocationDoesNotTransferControl() async throws {
        let f = try await TwoMacs()
        defer { f.stop() }
        let phone = f.phone
        phone.updateServices([serviceName(f.homeID), serviceName(f.workID)])
        phone.begin("main")
        try await eventually { phone.confirmedID == "main" }
        phone.connectMac(f.homeID)
        XCTAssertEqual(phone.macID, f.workID)
        phone.end("main")
        phone.connectMac(f.homeID)
        XCTAssertEqual(phone.macID, f.workID)
        try await eventually { phone.pendingID == nil }
        phone.connectMac(f.homeID)
        try await eventually { phone.connected && f.home.mac.connected && !f.work.mac.connected }
        XCTAssertEqual(f.work.keys.releasedAt.count, 1)
        XCTAssertTrue(f.home.keys.pressed.isEmpty)
        f.home.mac.forget()
        try await eventually { !phone.connected && phone.knownMacs.count == 1 }
        XCTAssertEqual(phone.macID, f.workID)
        XCTAssertTrue(phone.canReconnect)
        phone.deactivate()
        let endpoint = try XCTUnwrap(f.work.mac.testEndpoint)
        let reopened = PhoneRemote(store: f.home.phoneStore.store) { _ in endpoint }
        defer { reopened.deactivate() }
        reopened.activate()
        XCTAssertTrue(reopened.canReconnect)
        reopened.reconnect()
        try await eventually { reopened.connected && f.work.mac.connected }
    }

    @MainActor
    func testLegacyPairingSurvivesUpgradeAndRescanningReplacesOnlyMatchingMac() async throws {
        let f = try await TwoMacs()
        defer { f.stop() }
        let phone = f.phone
        f.home.mac.showPairing()
        try phone.pair(XCTUnwrap(f.home.mac.pairingCode))
        try await eventually { phone.connected && f.home.mac.connected }
        XCTAssertEqual(phone.knownMacs.map(\.id), [f.homeID, f.workID])
        phone.disconnect()
        try await eventually { !f.home.mac.connected }
        let data = try XCTUnwrap(f.home.phoneStore.data)
        let list = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        f.home.phoneStore.data = try JSONSerialization.data(withJSONObject: list[0])
        let endpoint = try XCTUnwrap(f.home.mac.testEndpoint)
        let upgraded = PhoneRemote(store: f.home.phoneStore.store) { _ in endpoint }
        defer { upgraded.deactivate() }
        upgraded.activate()
        XCTAssertEqual(upgraded.macID, f.homeID)
        XCTAssertTrue(upgraded.canReconnect)
        upgraded.reconnect()
        try await eventually { upgraded.connected && f.home.mac.connected }
    }
}
#endif
