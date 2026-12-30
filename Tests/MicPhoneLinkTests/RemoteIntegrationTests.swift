#if os(macOS)
import Network
import XCTest
@testable import MicPhoneLink

// Exercise the live TLS listener and both state machines, replacing only
// keychain storage, Bonjour resolution and actual operating-system key events.
@MainActor
final class RemoteFixture {
    final class Storage {
        var data: Data?
        var store: SecretStore {
            SecretStore(read: { self.data }, write: { self.data = $0 }, clear: { self.data = nil })
        }
    }

    final class Keys {
        enum Fault: Error { case releaseDenied }
        var denyRelease = false
        var pressed: [[UInt16]] = []
        var releasedAt: [TimeInterval] = []

        func release() throws {
            if denyRelease { throw Fault.releaseDenied }
            releasedAt.append(uptime())
        }
    }

    let keys = Keys()
    let phoneStore = Storage()
    let macStore = Storage()
    let mac: MacRemote
    let phone: PhoneRemote

    init(presetDefaults: UserDefaults? = nil) throws {
        let identity = try ServerIdentity.ephemeral()
        let main = RemoteButton(id: "main", title: "主按钮", keyLabel: "Fn", trigger: .hold, codes: [63])
        let other = RemoteButton(id: "enter", title: "发送", keyLabel: "Enter", trigger: .tap, codes: [36])
        let mac = MacRemote(buttons: [main, other], canPost: true,
                            press: { [keys] in keys.pressed.append($0) },
                            release: keys.release,
                            store: macStore.store, loadIdentity: { identity }, loopback: true,
                            presetDefaults: presetDefaults)
        self.mac = mac
        phone = PhoneRemote(store: phoneStore.store, endpoint: { _ in
            mac.testEndpoint ?? .hostPort(host: "127.0.0.1", port: 1)
        })
    }

    func start() async throws -> String {
        mac.start()
        try await eventually { self.mac.testEndpoint != nil && self.mac.listening }
        mac.showPairing()
        return try XCTUnwrap(mac.pairingCode)
    }

    @discardableResult
    func pair() async throws -> String {
        let qr = try await start()
        phone.activate()
        try phone.pair(qr)
        try await eventually { self.phone.connected && self.mac.connected && self.phone.canPost }
        XCTAssertTrue(phone.paired)
        XCTAssertTrue(mac.paired)
        XCTAssertNil(mac.pairingCode)
        XCTAssertNotNil(phoneStore.data)
        XCTAssertNotNil(macStore.data)
        return qr
    }

    func channel(_ qr: PairingCode) throws -> Channel {
        let params = LinkSecurity.clientParameters(fingerprint: qr.fingerprint) {
            XCTFail("Loopback certificate mismatch")
        }
        return Channel(NWConnection(to: try XCTUnwrap(mac.testEndpoint), using: params))
    }

    func stop() {
        phone.deactivate()
        mac.stop()
    }
}

@MainActor
func eventually(timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
                        _ condition: () -> Bool) async throws {
    let deadline = uptime() + timeout
    while !condition() {
        if uptime() >= deadline {
            XCTFail("Timed out waiting for remote state", file: file, line: line)
            throw LinkError.malformed
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

final class RemoteIntegrationTests: XCTestCase {
    @MainActor
    func testRegeneratedQRRejectsPreviousTicketWithoutConsumingNewOne() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let old = try await f.start()
        f.mac.showPairing()
        let replacement = try XCTUnwrap(f.mac.pairingCode)
        f.phone.activate()
        try f.phone.pair(old)
        try await eventually { f.phone.message != nil }
        XCTAssertNil(f.macStore.data)
        XCTAssertFalse(f.mac.connected)
        XCTAssertTrue(f.mac.pairingCode == replacement)
        try f.phone.pair(replacement)
        try await eventually { f.mac.connected && f.phone.connected }
        XCTAssertTrue(f.keys.pressed.isEmpty)
    }

    @MainActor
    func testHeartbeatCanReleaseButNeverStartOrResurrectAKey() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let code = try PairingCode.parse(await f.start())
        let client = try f.channel(code)
        defer { client.close() }
        var config: Layout?
        var count = 0
        client.onReady = { client.send(.hello(secret: code.ticket, pairing: true, name: "Test")) }
        client.onPacket = { packet in
            switch packet.message {
            case let .welcome(_, _, layout, _):
                client.session = packet.session
                config = layout
            case let .ping(serial, _, _):
                guard let config else { return }
                count += 1
                client.send(.pong(serial, held: count == 2 ? nil : 1))
                // First press, duplicate, then an obsolete press after a missed lift.
                if count == 1 || count == 3 {
                    client.send(.action(.begin, id: "main", press: 1, version: config.version))
                    client.send(.action(.begin, id: "main", press: 1, version: config.version))
                }
            default: break
            }
        }
        client.start()
        try await eventually { count >= 4 }
        XCTAssertTrue(f.mac.connected)
        XCTAssertNil(f.mac.activeID)
        XCTAssertEqual(f.keys.pressed, [[63]])
        XCTAssertEqual(f.keys.releasedAt.count, 1)
    }

    @MainActor
    func testManualDisconnectSurvivesPhoneRelaunch() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        try await f.pair()
        f.mac.disconnect()
        try await eventually { !f.phone.connected && f.phone.message != nil }
        let endpoint = try XCTUnwrap(f.mac.testEndpoint)
        let reopened = PhoneRemote(store: f.phoneStore.store, endpoint: { _ in endpoint })
        defer { reopened.deactivate() }
        reopened.activate()
        XCTAssertTrue(reopened.paired)
        XCTAssertEqual(reopened.status, "未连接")
        reopened.reconnect()
        try await eventually { reopened.connected }
        reopened.disconnect()
        try await eventually { !f.mac.connected }
        let again = PhoneRemote(store: f.phoneStore.store, endpoint: { _ in endpoint })
        defer { again.deactivate() }
        again.activate()
        XCTAssertEqual(again.status, "未连接")
        again.reconnect()
        try await eventually { again.connected }
        again.deactivate()
        let automatic = PhoneRemote(store: f.phoneStore.store, endpoint: { _ in endpoint })
        defer { automatic.deactivate() }
        automatic.activate()
        try await eventually { automatic.connected }
    }

    @MainActor
    func testPhoneKeychainFailureRollsBackMacTrust() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let code = try await f.start()
        let endpoint = try XCTUnwrap(f.mac.testEndpoint)
        let locked = SecretStore(read: { nil }, write: { _ in throw LinkError.noAccess }, clear: {})
        let phone = PhoneRemote(store: locked, endpoint: { _ in endpoint })
        defer { phone.deactivate() }
        phone.activate()
        try phone.pair(code)
        try await eventually {
            phone.message != nil && f.mac.pairingCode == nil && !f.mac.paired && f.macStore.data == nil
        }
        XCTAssertFalse(phone.paired)
        XCTAssertFalse(phone.connected)
    }

    @MainActor
    func testQuickLiftCannotMaskRejectedPress() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        try await f.pair()
        // The phone still sees the previous configuration in this run loop turn.
        f.mac.setButtons([f.mac.buttons[0]])
        f.phone.begin("main")
        f.phone.end("main")
        try await eventually { f.phone.pendingID == nil && f.phone.buttons.count == 1 }
        // A config round trip fences off the reply to the end packet.
        f.phone.edit(.add(title: "测试", trigger: .tap))
        try await eventually { f.phone.buttons.last?.title == "测试" }
        XCTAssertEqual(f.phone.feedback?.kind, .error)
        XCTAssertTrue(f.keys.pressed.isEmpty)
        XCTAssertTrue(f.keys.releasedAt.isEmpty)
    }

    @MainActor
    func testHeartbeatKeepsKeyDownUntilLiftOrDeactivation() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        try await f.pair()
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }

        // The two-second safety deadline applies to lost heartbeats, not to a hold.
        try await Task.sleep(for: .milliseconds(2200))
        XCTAssertTrue(f.keys.releasedAt.isEmpty)
        XCTAssertEqual(f.mac.activeID, "main")
        f.phone.end("main")
        try await eventually { f.keys.releasedAt.count == 1 && f.phone.pendingID == nil }

        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        f.phone.deactivate()
        try await eventually(timeout: 1) { f.keys.releasedAt.count == 2 && f.mac.activeID == nil }
        XCTAssertEqual(f.keys.pressed, [[63], [63]])
    }

    @MainActor
    func testQuickReleaseTapPermissionAndMacRelease() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        try await f.pair()

        // A touch can end before the round-trip acknowledging begin.
        f.phone.begin("main")
        f.phone.end("main")
        XCTAssertEqual(f.phone.pendingID, "main")
        try await eventually { f.keys.releasedAt.count == 1 && f.phone.pendingID == nil }
        XCTAssertNil(f.mac.activeID)
        XCTAssertNil(f.phone.activeID)
        XCTAssertNil(f.phone.confirmedID)

        f.phone.tap("enter")
        XCTAssertEqual(f.phone.pendingID, "enter")
        try await eventually { f.keys.releasedAt.count == 2 && f.phone.pendingID == nil }
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" && f.mac.activeID == "main" }
        // The next touch can arrive before the previous release is acknowledged.
        f.phone.end("main")
        f.phone.begin("main")
        try await eventually { f.keys.pressed.count == 4 && f.phone.confirmedID == "main" }
        f.mac.releaseNow()
        try await eventually { f.phone.activeID == nil && f.phone.confirmedID == nil }
        XCTAssertEqual(f.keys.releasedAt.count, 4)

        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        f.mac.updatePermission(false)
        try await eventually { !f.phone.canPost && f.phone.activeID == nil }
        XCTAssertEqual(f.keys.releasedAt.count, 5)
        f.phone.begin("main")
        XCTAssertNil(f.phone.activeID)
        f.mac.updatePermission(true)
        try await eventually { f.phone.canPost }
        XCTAssertEqual(f.keys.pressed, [[63], [36], [63], [63], [63]])
    }

    @MainActor
    func testAutoReconnectAfterMacRestartDoesNotRepeatPress() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        try await f.pair()
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        f.mac.stop()
        try await eventually { !f.phone.connected && f.keys.releasedAt.count == 1 }
        XCTAssertTrue(f.phone.paired)
        f.mac.start()
        try await eventually { f.mac.connected && f.phone.connected && f.phone.canPost }
        XCTAssertNil(f.mac.activeID)
        XCTAssertNil(f.phone.activeID)
        XCTAssertNil(f.phone.confirmedID)
        f.phone.tap("enter")
        try await eventually { f.keys.releasedAt.count == 2 && f.phone.pendingID == nil }
        XCTAssertEqual(f.keys.pressed, [[63], [36]])
    }

    @MainActor
    func testRemappingWhileHeldOnlyChangesNextPress() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        try await f.pair()
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        var layout = f.mac.buttons
        layout[0].codes = [61]
        layout[0].keyLabel = "右 Option"
        f.mac.setButtons(layout)
        XCTAssertEqual(f.mac.activeID, "main")
        XCTAssertTrue(f.keys.releasedAt.isEmpty)
        // Lift with the old layout version before the replacement reaches the phone.
        f.phone.end("main")
        try await eventually {
            f.keys.releasedAt.count == 1 && f.phone.pendingID == nil && f.phone.buttons.first?.keyLabel == "右 Option"
        }
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        f.phone.end("main")
        try await eventually { f.keys.releasedAt.count == 2 && f.phone.pendingID == nil }
        XCTAssertEqual(f.keys.pressed, [[63], [61]])
    }

    @MainActor
    func testFailedReleaseBlocksNewPressUntilMacCanRelease() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        try await f.pair()
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        f.keys.denyRelease = true
        f.phone.end("main")
        try await eventually { !f.phone.canPost && f.phone.message != nil }
        XCTAssertEqual(f.mac.activeID, "main")
        XCTAssertTrue(f.keys.releasedAt.isEmpty)
        f.phone.begin("main")
        XCTAssertNil(f.phone.activeID)
        f.phone.tap("enter")
        XCTAssertNil(f.phone.pendingID)

        f.keys.denyRelease = false
        f.mac.updatePermission(true)
        try await eventually { f.phone.canPost && f.mac.activeID == nil && f.keys.releasedAt.count == 1 }
        f.phone.tap("enter")
        try await eventually { f.keys.releasedAt.count == 2 && f.phone.pendingID == nil }
        XCTAssertEqual(f.keys.pressed, [[63], [36]])
    }

    @MainActor
    func testMacOwnsMappingsAndAuxiliaryEditsSync() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        try await f.pair()

        f.phone.edit(.add(title: "新键", trigger: .toggle))
        try await eventually { f.phone.buttons.count == 3 }
        let extra = try XCTUnwrap(f.mac.buttons.last)
        XCTAssertTrue(extra.codes.isEmpty)
        XCTAssertEqual(extra.trigger, .toggle)
        var layout = f.mac.buttons
        layout[0].codes = [61]
        layout[0].keyLabel = "右 Option"
        layout[2].codes = [61, 40]
        layout[2].keyLabel = "右 Option + K"
        f.mac.setButtons(layout)
        try await eventually { f.phone.buttons.first?.keyLabel == "右 Option" &&
            f.phone.buttons.last?.keyLabel == "右 Option + K" }
        f.phone.edit(.update(id: extra.id, title: "组合", trigger: .tap))
        try await eventually { f.phone.buttons.last?.title == "组合" && f.phone.buttons.last?.trigger == .tap }
        XCTAssertEqual(f.mac.buttons.last?.codes, [61, 40])

        f.phone.tap(extra.id)
        try await eventually { f.keys.releasedAt.count == 1 && f.phone.activeID == nil }
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        f.phone.end("main")
        try await eventually { f.keys.releasedAt.count == 2 && f.phone.activeID == nil }
        XCTAssertEqual(f.keys.pressed, [[61, 40], [61]])
        f.phone.edit(.delete(id: extra.id))
        try await eventually { f.phone.buttons.count == 2 && f.mac.buttons.count == 2 }
    }

    @MainActor
    func testConsumedPairingCodeCannotReplaceDeviceAndRevocationClearsTrust() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let original = try await f.pair()
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        f.phone.disconnect()
        try await eventually { !f.phone.connected && !f.mac.connected && f.keys.releasedAt.count == 1 }

        let qr = try PairingCode.parse(original)
        let intruder = try f.channel(qr)
        defer { intruder.close() }
        var refused = false
        intruder.onReady = { intruder.send(.hello(secret: qr.ticket, pairing: true, name: "Replay")) }
        intruder.onPacket = { packet in
            if case .failed(.auth) = packet.message { refused = true }
            if case .welcome = packet.message { XCTFail("A previously redeemed ticket was accepted") }
        }
        intruder.start()
        try await eventually { refused }
        XCTAssertFalse(f.mac.connected)

        f.phone.reconnect()
        try await eventually { f.phone.connected && f.mac.connected }
        XCTAssertNil(f.mac.activeID)
        XCTAssertNil(f.phone.activeID)
        XCTAssertEqual(f.keys.pressed, [[63]])
        let backup = RemoteFixture.Storage()
        backup.data = try XCTUnwrap(f.phoneStore.data)
        f.mac.forget()
        try await eventually { !f.phone.connected && !f.phone.paired && !f.mac.paired }
        XCTAssertNil(f.macStore.data)
        XCTAssertNil(f.phoneStore.data)

        let endpoint = try XCTUnwrap(f.mac.testEndpoint)
        let revoked = PhoneRemote(store: backup.store, endpoint: { _ in endpoint })
        defer { revoked.deactivate() }
        XCTAssertTrue(revoked.paired)
        revoked.activate()
        try await eventually { !revoked.paired && revoked.message != nil }
        XCTAssertFalse(f.mac.connected)
        XCTAssertFalse(revoked.connected)
        XCTAssertNil(backup.data)
    }

    @MainActor
    func testUnresponsivePhoneReleasesHeldKeyAtHeartbeatDeadline() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let qr = try PairingCode.parse(await f.start())
        let silent = try f.channel(qr)
        defer { silent.close() }
        var layout: Layout?
        var firstReply: TimeInterval?
        silent.onReady = { silent.send(.hello(secret: qr.ticket, pairing: true, name: "Silent")) }
        silent.onPacket = { packet in
            switch packet.message {
            case let .welcome(_, _, buttons, _):
                silent.session = packet.session
                layout = buttons
            case let .ping(serial, _, _):
                guard firstReply == nil, let layout else { return }
                firstReply = uptime()
                silent.send(.pong(serial, held: nil))
                silent.send(.action(.begin, id: "main", press: 1, version: layout.version))
                // Keep TLS alive but deliberately withhold further heartbeats.
            default: break
            }
        }
        silent.start()
        try await eventually { f.mac.activeID == "main" }
        try await eventually(timeout: 3) { f.keys.releasedAt.count == 1 }
        XCTAssertTrue(f.mac.connected)
        let version = try XCTUnwrap(layout?.version)
        silent.send(.action(.tap, id: "enter", press: 2, version: version))
        let elapsed = try XCTUnwrap(f.keys.releasedAt.first) - XCTUnwrap(firstReply)
        XCTAssertGreaterThanOrEqual(elapsed, 1.99)
        XCTAssertLessThan(elapsed, 3)
        XCTAssertNil(f.mac.activeID)
        try await eventually { !f.mac.connected }
        XCTAssertGreaterThanOrEqual(uptime() - (firstReply ?? 0), 5.99)
        XCTAssertTrue(f.mac.diagnostics.entries.contains { $0.text.contains("控制心跳超时") })
        XCTAssertEqual(f.keys.pressed, [[63]])
    }
}
#endif
