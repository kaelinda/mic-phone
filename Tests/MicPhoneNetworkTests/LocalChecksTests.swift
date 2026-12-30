import XCTest
@testable import MicPhoneNetwork

final class LocalChecksTests: XCTestCase {
    func testNoFallbackToDefaultLine() async {
        for line in [
            NetworkLine(device: "missing-device", kind: .wifi, hasAddress: true, gateway: "192.0.2.1"),
            NetworkLine(device: "lo0", kind: .other, hasAddress: false, gateway: "192.0.2.1")
        ] {
            let gateway = await LocalChecks.gateway(line)
            let dns = await LocalChecks.dns(line)
            XCTAssertEqual(gateway, .unavailable)
            XCTAssertEqual(dns, .unavailable)
        }
        let noGateway = NetworkLine(device: "lo0", kind: .other, hasAddress: true)
        let result = await LocalChecks.gateway(noGateway)
        XCTAssertEqual(result, .unavailable)
    }

    func testIPv4ChecksumAndOptions() {
        let request = LocalChecks.echoRequest(ipv6: false)
        XCTAssertEqual(request.prefix(2), [8, 0])
        var sum = 0
        for i in stride(from: 0, to: request.count, by: 2) {
            sum += Int(request[i]) * 256 + Int(request[i + 1])
        }
        XCTAssertEqual(sum % 65535, 0)
        var header = [UInt8](repeating: 0, count: 24)
        header[0] = 0x46
        var reply = header + request
        XCTAssertFalse(LocalChecks.matches(reply[...], request: request, ipv6: false))
        reply[24] = 0
        XCTAssertTrue(LocalChecks.matches(reply[...], request: request, ipv6: false))
        XCTAssertFalse(LocalChecks.matches(reply.dropLast(), request: request, ipv6: false))
        reply[0] = 0x4f
        XCTAssertFalse(LocalChecks.matches(reply[...], request: request, ipv6: false))
    }

    func testIPv6ReplyMustMatchProbe() {
        let request = LocalChecks.echoRequest(ipv6: true)
        XCTAssertEqual(request.prefix(4), [128, 0, 0, 0])
        var reply = request
        reply[0] = 129
        reply[2] = 4
        XCTAssertTrue(LocalChecks.matches(reply[...], request: request, ipv6: true))
        reply[8] ^= 1
        XCTAssertFalse(LocalChecks.matches(reply[...], request: request, ipv6: true))
    }

    func testTimeoutAndCancellationReleaseResources() async {
        let timedOut = expectation(description: "timeout cleanup")
        let timeout = await LocalProbe().run(timeout: .milliseconds(10)) { probe in
            probe.cleanup = { timedOut.fulfill() }
        }
        XCTAssertEqual(timeout, .timeout)
        let ready = expectation(description: "probe ready")
        let stopped = expectation(description: "cancel cleanup")
        let task = Task {
            await LocalProbe().run { probe in
                probe.cleanup = { stopped.fulfill() }
                ready.fulfill()
            }
        }
        await fulfillment(of: [timedOut, ready], timeout: 1)
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result, .unavailable)
        await fulfillment(of: [stopped], timeout: 1)
    }
}
