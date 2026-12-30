import Foundation
import Network

package struct ExternalResult: Equatable, Sendable {
    package let internet: ProbeResult
    package let https: ProbeResult
    package let alternate: ProbeResult

    package init(internet: ProbeResult, https: ProbeResult, alternate: ProbeResult) {
        self.internet = internet
        self.https = https
        self.alternate = alternate
    }
}

package enum ExternalChecks {
    private static let apple = URL(string: "https://www.apple.com/library/test/success.html")!
    private static let baidu = URL(string: "https://www.baidu.com/favicon.ico")!
    private static let timeout: TimeInterval = 2
    private static let queue = DispatchQueue(label: "MicPhone.Network.Probes", qos: .utility)

    private static func success(since start: TimeInterval) -> ProbeResult {
        .success(max(1, Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())))
    }

    // The default route may use a proxy or VPN. Let URLSession apply system policy
    // and do not attribute a TCP connection to a specific physical interface.
    package static func system(allowMetered: Bool) async -> ExternalResult {
        await system(configuration: configuration(allowMetered: allowMetered))
    }

    static func configuration(allowMetered: Bool) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = allowMetered
        config.allowsExpensiveNetworkAccess = allowMetered
        config.allowsConstrainedNetworkAccess = false
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    static func system(configuration: URLSessionConfiguration) async -> ExternalResult {
        let session = URLSession(configuration: configuration, delegate: ProbeDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        async let first = head(apple, session: session)
        async let second = head(baidu, session: session)
        return await ExternalResult(internet: .unavailable, https: first, alternate: second)
    }

    private static func head(_ url: URL, session: URLSession) async -> ProbeResult {
        guard !Task.isCancelled else { return .unavailable }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        let start = ProcessInfo.processInfo.systemUptime
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed }
            guard (200..<300).contains(http.statusCode) else { return .httpStatus(http.statusCode) }
            return success(since: start)
        } catch let error as URLError {
            if error.code == .cancelled || error.networkUnavailableReason != nil { return .unavailable }
            return error.code == .timedOut ? .timeout : .failed
        } catch {
            return Task.isCancelled ? .unavailable : .failed
        }
    }

    package static func scoped(_ interface: NWInterface, allowMetered: Bool) async -> ExternalResult {
        async let internet = probe(apple, on: interface, allowMetered: allowMetered, tcpOnly: true)
        async let first = probe(apple, on: interface, allowMetered: allowMetered)
        async let second = probe(baidu, on: interface, allowMetered: allowMetered)
        return await ExternalResult(internet: internet, https: first, alternate: second)
    }

    private static func probe(_ url: URL, on interface: NWInterface, allowMetered: Bool,
                              tcpOnly: Bool = false) async -> ProbeResult {
        guard !Task.isCancelled, let host = url.host else { return .unavailable }
        let parameters: NWParameters = tcpOnly ? .tcp : .tls
        parameters.requiredInterface = interface
        parameters.prohibitExpensivePaths = !allowMetered
        parameters.prohibitConstrainedPaths = true
        let connection = NWConnection(host: .init(host), port: .https, using: parameters)
        let (results, sink) = AsyncStream<ProbeResult>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let start = ProcessInfo.processInfo.systemUptime
        let timer = Task {
            try await Task.sleep(for: .seconds(timeout))
            sink.yield(.timeout)
        }
        defer {
            timer.cancel()
            sink.finish()
            connection.cancel()
        }
        connection.stateUpdateHandler = { [weak connection] state in
            guard let connection else { return }
            switch state {
            case .ready:
                if tcpOnly {
                    sink.yield(success(since: start))
                    return
                }
                let request = "HEAD \(url.path) HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                    if error != nil { sink.yield(.failed) }
                })
                // Only the HTTP status prefix is needed. Do not receive any response body.
                connection.receive(minimumIncompleteLength: 13, maximumLength: 13) { data, _, _, _ in
                    guard let data, let status = statusCode(data) else {
                        sink.yield(.failed)
                        return
                    }
                    sink.yield((200..<300).contains(status) ? success(since: start) : .httpStatus(status))
                }
            case .waiting where connection.currentPath?.isConstrained == true ||
                (!allowMetered && connection.currentPath?.isExpensive == true):
                sink.yield(.unavailable)
            case .failed(.posix(.ETIMEDOUT)): sink.yield(.timeout)
            case .failed: sink.yield(.failed)
            case .cancelled: sink.finish()
            default: break
            }
        }
        connection.start(queue: queue)
        var iterator = results.makeAsyncIterator()
        return await iterator.next() ?? .unavailable
    }

    static func statusCode(_ data: Data) -> Int? {
        let prefix = String(decoding: data.prefix(13), as: UTF8.self)
        guard prefix.hasPrefix("HTTP/1.1 ") || prefix.hasPrefix("HTTP/1.0 "),
              prefix.count == 13, prefix.hasSuffix(" "),
              let code = Int(prefix.dropFirst(9).prefix(3)), (100...599).contains(code) else { return nil }
        return code
    }
}

private final class ProbeDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let serverTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        return (serverTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
}
