import Foundation
import XCTest
@testable import MicPhoneNetwork

final class ExternalChecksTests: XCTestCase {
    func testHTTPRepliesPreserveProxyAndSiteFailures() {
        for (reply, code) in [("HTTP/1.1 200 OK", 200), ("HTTP/1.0 204 No Content", 204),
                              ("HTTP/1.1 302 Found", 302), ("HTTP/1.1 407 Proxy Authentication Required", 407),
                              ("HTTP/1.1 503 Unavailable", 503)] {
            XCTAssertEqual(ExternalChecks.statusCode(Data(reply.utf8)), code)
        }
        for reply in ["", "HTTP/1.1 20", "HTTP/1.1 2000", "portal 200 OK"] {
            XCTAssertNil(ExternalChecks.statusCode(Data(reply.utf8)))
        }
    }

    func testSystemProbeUsesNoStoredStateAndHonorsMeteredPreference() {
        for allowed in [false, true] {
            let config = ExternalChecks.configuration(allowMetered: allowed)
            XCTAssertEqual(config.allowsCellularAccess, allowed)
            XCTAssertEqual(config.allowsExpensiveNetworkAccess, allowed)
            XCTAssertFalse(config.allowsConstrainedNetworkAccess)
            XCTAssertFalse(config.waitsForConnectivity)
            XCTAssertNil(config.urlCredentialStorage)
            XCTAssertNil(config.httpCookieStorage)
            XCTAssertNil(config.urlCache)
            XCTAssertLessThanOrEqual(config.timeoutIntervalForResource, 2)
        }
    }

    func testSystemProbeDoesNotConflateBothTargetsOrClaimADirectTCPConnection() async {
        let config = ExternalChecks.configuration(allowMetered: false)
        config.protocolClasses = [StubProbe.self]
        let result = await ExternalChecks.system(configuration: config)
        XCTAssertEqual(result.internet, .unavailable)
        guard case .success = result.https else { return XCTFail("Expected successful HEAD") }
        XCTAssertEqual(result.alternate, .timeout)
    }
}

private final class StubProbe: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard request.httpMethod == "HEAD", let url = request.url, url.scheme == "https" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if url.host == "www.baidu.com" {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
        } else if url.host == "www.apple.com" {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
        }
    }

    override func stopLoading() {}
}
