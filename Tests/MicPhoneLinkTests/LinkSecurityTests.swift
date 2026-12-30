#if os(macOS)
import Network
import XCTest
@testable import MicPhoneLink

final class LinkSecurityTests: XCTestCase {
    func testPerMacIdentityRoundTrip() throws {
        let key = "test.\(UUID())"
        defer { try? LinkSecurity.deleteSecret(key) }
        XCTAssertNil(try LinkSecurity.loadSecret(key))
        let first = try ServerIdentity.loadOrCreate(key: key)
        let next = try ServerIdentity.loadOrCreate(key: key)
        XCTAssertEqual(first.fingerprint, next.fingerprint)
        XCTAssertEqual(first.fingerprint.count, 64)
        XCTAssertNotEqual(first.fingerprint, try ServerIdentity.ephemeral().fingerprint)
        try LinkSecurity.saveSecret(Data([1, 2]), key: key)
        XCTAssertEqual(try LinkSecurity.loadSecret(key), Data([1, 2]))
        try LinkSecurity.deleteSecret(key)
        XCTAssertNil(try LinkSecurity.loadSecret(key))
    }

    func testPinnedLeafMustAlsoBeWithinValidityPeriod() throws {
        let server = try ServerIdentity.ephemeral()
        XCTAssertTrue(LinkSecurity.accepts(server.certificate, pin: server.fingerprint))
        for days in [-2, 400] {
            let date = Date().addingTimeInterval(Double(days) * 86400)
            XCTAssertFalse(LinkSecurity.accepts(server.certificate, pin: server.fingerprint, at: date))
        }
    }

    func testTLSAcceptsOnlyPairedMac() throws {
        let server = try ServerIdentity.ephemeral()
        try handshake(server, pin: server.fingerprint, valid: true)
        try handshake(server, pin: try ServerIdentity.ephemeral().fingerprint, valid: false)
    }

    private func handshake(_ server: ServerIdentity, pin: String, valid: Bool) throws {
        let params = try server.parameters()
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        var accepted: NWConnection?
        var client: NWConnection?
        defer {
            accepted?.cancel()
            client?.cancel()
            listener.cancel()
        }

        let finished = expectation(description: valid ? "receive authenticated content" : "reject mismatched pin")
        let payload = Data("hello".utf8)
        listener.newConnectionHandler = { connection in
            accepted = connection
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: payload.count, maximumLength: payload.count) { data, _, _, _ in
                if valid {
                    XCTAssertEqual(data, payload)
                    finished.fulfill()
                } else {
                    XCTAssertNil(data)
                }
            }
        }
        listener.stateUpdateHandler = { state in
            guard case .ready = state, let port = listener.port else { return }
            let params = LinkSecurity.clientParameters(fingerprint: pin) {
                if valid { XCTFail("matching pin rejected") }
                else { finished.fulfill() }
            }
            let connection = NWConnection(host: "127.0.0.1", port: port, using: params)
            client = connection
            connection.stateUpdateHandler = { state in
                if case .ready = state, !valid { XCTFail("unknown peer accepted") }
            }
            connection.start(queue: .main)
            connection.send(content: payload, completion: .contentProcessed { error in
                if valid { XCTAssertNil(error) }
            })
        }
        listener.start(queue: .main)
        wait(for: [finished], timeout: 5)
    }
}
#endif
