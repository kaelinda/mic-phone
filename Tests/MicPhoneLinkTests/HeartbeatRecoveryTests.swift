#if os(macOS)
import Network
import XCTest
@testable import MicPhoneLink

final class HeartbeatRecoveryTests: XCTestCase {
    // Relay opaque TLS bytes on a private queue. Pausing it stalls both directions
    // without blocking either endpoint's timers or closing the underlying TCP flow.
    private static func forward(_ source: NWConnection, to target: NWConnection, via queue: DispatchQueue) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, done, error in
            guard let data, error == nil else {
                source.cancel()
                target.cancel()
                return
            }
            queue.async {
                target.send(content: data, completion: .contentProcessed { error in
                    if done || error != nil {
                        source.cancel()
                        target.cancel()
                    } else {
                        forward(source, to: target, via: queue)
                    }
                })
            }
        }
    }

    @MainActor
    func testStalledLinkReleasesKeyBeforeItDisconnectsAndNeverReplays() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        var frames = 0
        let tone = Data(repeating: 0x20, count: AudioFrame.sampleBytes)
        f.mac.configureAudio(available: { true }) {
            AudioOutput(push: { _ in frames += 1 }, healthy: { true }, stop: {})
        }
        let qr = try await f.start()
        let mac = try XCTUnwrap(f.mac.testEndpoint)
        let wire = DispatchQueue(label: "MicPhoneTests.HeartbeatRelay")
        let upstream = DispatchQueue(label: "MicPhoneTests.PhoneToMac")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let relay = try NWListener(using: parameters)
        defer { relay.cancel() }
        relay.newConnectionHandler = { incoming in
            let outgoing = NWConnection(to: mac, using: .tcp)
            incoming.start(queue: wire)
            outgoing.start(queue: wire)
            Self.forward(incoming, to: outgoing, via: upstream)
            Self.forward(outgoing, to: incoming, via: wire)
        }
        relay.start(queue: wire)
        try await eventually { (relay.port?.rawValue ?? 0) != 0 }
        let port = try XCTUnwrap(relay.port)
        let phone = PhoneRemote(store: f.phoneStore.store, endpoint: { _ in
            .hostPort(host: "127.0.0.1", port: port)
        })
        defer { phone.deactivate() }
        phone.activate()
        try phone.pair(qr)
        try await eventually { phone.connected && f.mac.connected && phone.canPost }
        let session = try XCTUnwrap(phone.connectionID)
        phone.startVoice()
        try await eventually { phone.voiceReady }
        phone.begin("main")
        try await eventually { phone.confirmedID == "main" }
        phone.sendAudio(tone)
        try await eventually { frames == 1 }
        do {
            wire.suspend()
            defer { wire.resume() }
            let stalled = uptime()
            try await Task.sleep(for: .seconds(3))
            XCTAssertTrue(f.mac.connected)
            XCTAssertEqual(phone.connectionID, session)
            XCTAssertTrue(phone.waitingForHeartbeat)
            XCTAssertNil(f.mac.activeID)
            let elapsed = try XCTUnwrap(f.keys.releasedAt.first) - stalled
            // The last heartbeat can predate the stall by up to one ping interval.
            XCTAssertGreaterThan(elapsed, 1.2)
            XCTAssertLessThan(elapsed, 2.8)
            phone.tap("enter")
        }

        try await eventually { phone.voiceReady && !phone.waitingForHeartbeat && phone.pendingID == nil && phone.confirmedID == nil }
        XCTAssertEqual(phone.connectionID, session)
        XCTAssertNil(phone.activeID)
        XCTAssertNil(f.mac.audioStarted)
        XCTAssertEqual(frames, 1)
        XCTAssertEqual(f.keys.pressed, [[63]])
        phone.begin("main")
        try await eventually { phone.confirmedID == "main" }
        phone.sendAudio(tone)
        try await eventually { frames == 2 }
        phone.end("main")
        try await eventually { f.keys.releasedAt.count == 2 && phone.pendingID == nil }
        phone.stopAudio()
        try await eventually { !f.mac.voiceMode }
        XCTAssertEqual(f.keys.pressed, [[63], [63]])
        XCTAssertEqual(phone.connectionID, session)

        // Block only the uplink. The phone can still hear every ping. Queue a tap
        // behind a pong that will be under two seconds old on delivery.
        do {
            upstream.suspend()
            defer { upstream.resume() }
            try await Task.sleep(for: .milliseconds(1350))
            phone.tap("enter")
            XCTAssertEqual(phone.pendingID, "enter")
            try await Task.sleep(for: .milliseconds(1300))
            XCTAssertTrue(phone.waitingForHeartbeat)
        }
        try await eventually { phone.pendingID == nil && !phone.waitingForHeartbeat }
        XCTAssertEqual(f.keys.pressed, [[63], [63]])
        XCTAssertEqual(phone.connectionID, session)
        XCTAssertTrue(f.mac.diagnostics.entries.contains { $0.text.contains("原连接已恢复") })

        // The same link must still expire if traffic never resumes.
        do {
            wire.suspend()
            defer { wire.resume() }
            let silent = uptime()
            try await eventually(timeout: 7.5) { !phone.connected && !f.mac.connected }
            XCTAssertGreaterThan(uptime() - silent, 5.2)
            XCTAssertNil(phone.connectionID)
        }
        try await eventually { phone.connected && f.mac.connected }
        XCTAssertNotEqual(phone.connectionID, session)
        XCTAssertTrue(f.mac.diagnostics.entries.contains {
            $0.category == "重连" && $0.text.contains("耗时") && $0.text.contains("心跳往返")
        })
        XCTAssertEqual(f.keys.releasedAt.count, 2)
        XCTAssertEqual(f.keys.pressed.count, 2)
    }
}
#endif
