import XCTest
@testable import MicPhoneLink

final class ControlTests: XCTestCase {
    func testCaptureIssueDoesNotChangeLegacyStopOrRelease() throws {
        enum Legacy: Codable {
            case voiceEnd(press: UInt64, cancelled: Bool)
            case audioStop(UUID, reason: String?, retryable: Bool?)
        }
        let id = UUID()
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let oldEnd = try encoder.encode(Legacy.voiceEnd(press: 42, cancelled: true))
        let oldStop = try encoder.encode(Legacy.audioStop(id, reason: nil, retryable: nil))
        guard case .voiceEnd(42, true, nil) = try decoder.decode(Message.self, from: oldEnd),
              case .audioStop(id, nil, nil, nil) = try decoder.decode(Message.self, from: oldStop)
        else { return XCTFail("Legacy stops must not report a capture issue") }
        let end = try encoder.encode(Message.voiceEnd(press: 42, cancelled: true, issue: .noInput))
        let stop = try encoder.encode(Message.audioStop(id, reason: nil, issue: .mediaServicesLost))
        guard case .voiceEnd(42, true) = try decoder.decode(Legacy.self, from: end),
              case .audioStop(id, nil, nil) = try decoder.decode(Legacy.self, from: stop)
        else { return XCTFail("Legacy peers must still release keys and stop audio") }
    }

    func testAudioStatusIsOptionalForOlderPeers() throws {
        enum Legacy: Codable { case ping(UInt64) }
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let old = try encoder.encode(Legacy.ping(17))
        guard case .ping(17, nil, nil) = try decoder.decode(Message.self, from: old)
        else { return XCTFail("Expected a legacy heartbeat without audio status") }
        let input = MacInputStatus(name: "Mic Phone", isMicPhone: true, isChanging: false, automatic: true)
        let receipt = AudioReceipt(stream: UUID(), press: 1, reception: .signal)
        let new = try encoder.encode(Message.ping(18, input: input, receipt: receipt))
        guard case .ping(18) = try decoder.decode(Legacy.self, from: new)
        else { return XCTFail("Older clients must still receive the heartbeat") }
    }

    func testOnlyFreshAcknowledgementsExtendTheDeadline() {
        var session = ControlSession(now: 0)
        let first = session.ping(at: 0)
        let second = session.ping(at: 0.5)
        XCTAssertFalse(session.ready)
        XCTAssertFalse(session.accept(3, at: 0.51))
        XCTAssertTrue(session.accept(second, at: 0.75))
        XCTAssertTrue(session.ready)
        XCTAssertFalse(session.accept(first, at: 1))
        XCTAssertFalse(session.accept(second, at: 2))
        let late = session.ping(at: 2.4)
        XCTAssertEqual(session.roundTripMS, 250)
        XCTAssertFalse(session.keyExpired(at: 2.749))
        XCTAssertTrue(session.keyExpired(at: 2.75))
        XCTAssertFalse(session.expired(at: 2.75))
        XCTAssertFalse(session.accept(late, at: 4.4))
        let recent = session.ping(at: 6.5)
        XCTAssertFalse(session.expired(at: 6.749))
        XCTAssertTrue(session.expired(at: 6.75))
        XCTAssertFalse(session.accept(recent, at: 6.75))
    }

    func testFreshPongRecoversWithoutRevivingAnOldPress() {
        var session = ControlSession(now: 0)
        let first = session.ping(at: 0)
        XCTAssertTrue(session.accept(first, at: 0.1))
        XCTAssertTrue(session.claim(1))
        session.begin("main", number: 1, at: 0.2)
        XCTAssertTrue(session.keyExpired(at: 2.2))
        session.end()
        let next = session.ping(at: 3)
        XCTAssertTrue(session.accept(next, at: 3.1))
        XCTAssertFalse(session.keyExpired(at: 3.1))
        XCTAssertFalse(session.claim(1))
        XCTAssertNil(session.active)
    }

    func testDisconnectReasonIsOptionalForOlderPeers() throws {
        enum Legacy: Codable { case goodbye(forget: Bool) }
        let old = try JSONEncoder().encode(Legacy.goodbye(forget: false))
        guard case .goodbye(false, nil) = try JSONDecoder().decode(Message.self, from: old)
        else { return XCTFail("Missing reason must remain valid") }
        let new = try JSONEncoder().encode(Message.goodbye(forget: false, reason: .background))
        guard case .goodbye(false) = try JSONDecoder().decode(Legacy.self, from: new)
        else { return XCTFail("Old clients must still receive goodbye") }
    }

    func testFiveMinutesDoesNotExpireOrDuplicateAPress() {
        var session = ControlSession(now: 0)
        XCTAssertTrue(session.claim(1))
        session.begin("main", number: 1, at: 0)
        for n in 1...600 {
            let time = Double(n) * 0.5
            let ping = session.ping(at: time)
            XCTAssertTrue(session.accept(ping, at: time + 0.01))
            XCTAssertFalse(session.claim(1))
            XCTAssertEqual(session.active?.number, 1)
        }
        session.end()
        XCTAssertFalse(session.claim(1))
        XCTAssertTrue(session.claim(2))
        XCTAssertNil(session.active)
    }

    func testPhoneEditsCannotSupplyKeysOrChangePrimary() throws {
        let primary = RemoteButton(id: "main", title: "主按钮", keyLabel: "Fn", trigger: .hold, codes: [63])
        var config = Layout([primary])
        XCTAssertNil(config.edited(.delete(id: "main")))
        XCTAssertNil(config.edited(.update(id: "main", title: "改名", trigger: .tap)))
        for invalid in [" ", "x\ny", String(repeating: "键", count: 13)] {
            XCTAssertNil(config.edited(.add(title: invalid, trigger: .tap)))
        }
        for i in 1...12 {
            let updated = try XCTUnwrap(config.edited(.add(title: "  辅助 \(i) ", trigger: .toggle)))
            XCTAssertNotEqual(updated.version, config.version)
            XCTAssertEqual(updated.buttons.last?.title, "辅助 \(i)")
            XCTAssertEqual(updated.buttons.last?.codes, [])
            config = updated
        }
        XCTAssertNil(config.edited(.add(title: "超额", trigger: .hold)))
        XCTAssertEqual(Set(config.buttons.map(\.id)).count, 13)
        XCTAssertEqual(config.buttons.first, primary)
    }

    func testQRFormatAndServiceResolution() throws {
        let pin = String(repeating: "a", count: 64)
        let code = PairingCode(fingerprint: pin)
        let text = try code.encoded()
        let qr = try PairingCode.parse(text)
        XCTAssertTrue(qr.ticket == code.ticket)
        XCTAssertEqual(qr.fingerprint, pin)
        XCTAssertNotEqual(PairingCode(fingerprint: pin).ticket, qr.ticket)
        XCTAssertEqual(serviceName(qr.fingerprint), "MicPhone-" + String(pin.prefix(24)))
        for invalid in ["", "https://example.com", "{\"version\":1}", text + String(repeating: " ", count: 1024),
                        try PairingCode(fingerprint: String(repeating: "z", count: 64)).encoded(),
                        try PairingCode(fingerprint: "abc").encoded()] {
            do {
                _ = try PairingCode.parse(invalid)
                XCTFail("invalid QR was accepted")
            } catch LinkError.invalidCode {}
        }
    }
}
