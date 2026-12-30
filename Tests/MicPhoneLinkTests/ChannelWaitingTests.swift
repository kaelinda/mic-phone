#if os(macOS)
import Network
import XCTest
import dnssd
@testable import MicPhoneLink

final class ChannelWaitingTests: XCTestCase {
    @MainActor
    func testWaitingDoesNotRepeatHandshakeOrStartAnotherReader() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let code = try PairingCode.parse(await f.start())
        let client = try f.channel(code)
        defer { client.close() }
        var handshakes = 0, waits = 0, replies = 0
        client.onReady = {
            handshakes += 1
            client.send(.hello(secret: code.ticket, pairing: true, name: "Test"))
        }
        client.onWaiting = { waits += 1 }
        client.onPacket = { packet in
            switch packet.message {
            case .welcome: client.session = packet.session
            case let .ping(number, _, _):
                client.send(.pong(number, held: nil))
                replies += 1
            default: break
            }
        }
        client.connectionDidChange(.waiting(.posix(.ENETDOWN)))
        XCTAssertEqual(waits, 0)
        client.start()
        try await eventually { f.mac.connected }
        let id = try XCTUnwrap(client.session)
        let before = replies
        client.connectionDidChange(.waiting(.posix(.ENETDOWN)))
        client.connectionDidChange(.waiting(.posix(.ENETDOWN)))
        XCTAssertEqual(waits, 1)
        XCTAssertNil(client.closeReason)
        client.connectionDidChange(.ready)
        client.connectionDidChange(.ready)
        try await eventually { replies > before }
        XCTAssertEqual(handshakes, 1)
        XCTAssertEqual(client.session, id)
        XCTAssertTrue(f.mac.connected)
    }

    @MainActor
    func testTerminalFailureClosesImmediatelyAndKeepsFirstReason() {
        let client = Channel(NWConnection(host: "127.0.0.1", port: 1, using: .tcp))
        var closes = 0
        client.onClose = { closes += 1 }
        client.connectionDidChange(.failed(.posix(.ECONNRESET)))
        XCTAssertEqual(closes, 1)
        let reason = client.closeReason
        XCTAssertTrue(reason?.contains("重置") == true)
        client.connectionDidChange(.cancelled)
        XCTAssertEqual(client.closeReason, reason)
        XCTAssertEqual(closes, 1)
    }

    @MainActor
    func testLocalNetworkDenialDoesNotWaitForTimeout() {
        let client = Channel(NWConnection(host: "127.0.0.1", port: 1, using: .tcp))
        var denied = false, closed = false
        client.onLocalNetworkDenied = { denied = true }
        client.onClose = { closed = true }
        client.connectionDidChange(.waiting(.dns(Int32(kDNSServiceErr_PolicyDenied))))
        XCTAssertTrue(denied && closed)
        XCTAssertTrue(client.closeReason?.contains("本地网络") == true)
    }
}
#endif
