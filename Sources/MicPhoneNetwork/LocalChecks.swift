import Darwin
import Dispatch
import dnssd

package enum LocalChecks {
    package static func gateway(_ line: NetworkLine) async -> ProbeResult {
        guard line.hasAddress, let gateway = line.gateway else { return .unavailable }
        let index = if_nametoindex(line.device)
        guard index != 0 else { return .unavailable }
        return await LocalProbe().run { probe in
            let ipv6 = gateway.contains(":")
            guard let fd = echoSocket(gateway, index: index, ipv6: ipv6) else {
                return probe.finish(.unavailable)
            }
            let request = echoRequest(ipv6: ipv6)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: probe.queue)
            source.setCancelHandler { close(fd) }
            source.setEventHandler {
                var reply = [UInt8](repeating: 0, count: 256)
                let count = recv(fd, &reply, reply.count, MSG_DONTWAIT)
                if count < 0 {
                    if errno != EAGAIN && errno != EINTR { probe.finish(.failed) }
                } else if matches(reply.prefix(count), request: request, ipv6: ipv6) {
                    probe.succeed()
                }
            }
            probe.cleanup = { source.cancel() }
            source.resume()
            if send(fd, request, request.count, MSG_DONTWAIT) != request.count {
                probe.finish(errno == EACCES || errno == EPERM ? .unavailable : .failed)
            }
        }
    }

    // Numeric router address only. Never fall back to the default interface.
    private static func echoSocket(_ gateway: String, index: UInt32, ipv6: Bool) -> Int32? {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_family = ipv6 ? AF_INET6 : AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(gateway, nil, &hints, &info) == 0, let address = info else { return nil }
        defer { freeaddrinfo(address) }

        let fd = socket(hints.ai_family, SOCK_DGRAM, ipv6 ? IPPROTO_ICMPV6 : IPPROTO_ICMP)
        guard fd >= 0 else { return nil }
        var scope = index
        guard setsockopt(fd, ipv6 ? IPPROTO_IPV6 : IPPROTO_IP, ipv6 ? IPV6_BOUND_IF : IP_BOUND_IF,
                         &scope, socklen_t(MemoryLayout.size(ofValue: scope))) == 0,
              connect(fd, address.pointee.ai_addr, address.pointee.ai_addrlen) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    static func echoRequest(ipv6: Bool) -> [UInt8] {
        // Echo header followed by a payload unique to this one probe.
        var bytes: [UInt8] = [ipv6 ? 128 : 8, 0, 0, 0]
        bytes += (0..<12).map { _ in UInt8.random(in: .min ... .max) }
        if !ipv6 { // The kernel supplies the ICMPv6 checksum including its pseudo-header.
            var sum = 0
            for i in stride(from: 0, to: bytes.count, by: 2) {
                sum += Int(bytes[i]) << 8 | Int(bytes[i + 1])
            }
            while sum > 0xffff { sum = (sum & 0xffff) + (sum >> 16) }
            bytes[2] = UInt8(truncatingIfNeeded: ~sum >> 8)
            bytes[3] = UInt8(truncatingIfNeeded: ~sum)
        }
        return bytes
    }

    static func matches(_ packet: ArraySlice<UInt8>, request: [UInt8], ipv6: Bool) -> Bool {
        // Darwin delivers the IPv4 header but strips the IPv6 header.
        guard let first = packet.first else { return false }
        let offset = ipv6 ? 0 : Int(first & 0x0f) * 4
        guard ipv6 || (first >> 4 == 4 && offset >= 20) else { return false }
        let reply = packet.dropFirst(offset)
        return reply.count == 16 && reply.first == (ipv6 ? 129 : 0) &&
            reply.dropFirst().first == 0 && reply.dropFirst(4).elementsEqual(request.dropFirst(4))
    }

    package static func dns(_ line: NetworkLine, system: Bool = false) async -> ProbeResult {
        // The system resolver can be routed through a VPN, even on Wi-Fi.
        let index = system ? 0 : if_nametoindex(line.device)
        guard line.hasAddress, system || index != 0 else { return .unavailable }
        return await LocalProbe().run { probe in
            var service: DNSServiceRef?
            let reply: DNSServiceGetAddrInfoReply = { _, flags, _, error, _, address, _, context in
                guard let context else { return }
                let probe = Unmanaged<LocalProbe>.fromOpaque(context).takeUnretainedValue()
                switch Int(error) {
                case kDNSServiceErr_NoError:
                    if address != nil && flags & UInt32(kDNSServiceFlagsAdd) != 0 { probe.succeed() }
                case kDNSServiceErr_NoSuchRecord:
                    // An empty AAAA answer can precede a valid A answer or vice versa.
                    probe.expiredResult = .failed
                case kDNSServiceErr_PolicyDenied, kDNSServiceErr_NotPermitted, kDNSServiceErr_NoAuth:
                    probe.finish(.unavailable)
                default: probe.finish(.failed)
                }
            }
            let error = DNSServiceGetAddrInfo(&service, 0, index, 0, "www.apple.com.", reply,
                                              Unmanaged.passUnretained(probe).toOpaque())
            guard error == kDNSServiceErr_NoError, let service else { return probe.finish(.unavailable) }
            probe.cleanup = { DNSServiceRefDeallocate(service) }
            if DNSServiceSetDispatchQueue(service, probe.queue) != kDNSServiceErr_NoError {
                probe.finish(.unavailable)
            }
        }
    }
}

// DNS-SD requires deallocation on its callback queue. Serialize completion,
// cancellation and timeout here for both checks, without blocking the main actor.
final class LocalProbe: @unchecked Sendable {
    let queue = DispatchQueue(label: "MicPhone.LocalProbe", qos: .utility)
    private var continuation: CheckedContinuation<ProbeResult, Never>?
    private var start = DispatchTime.now()
    private var done = false
    var expiredResult = ProbeResult.timeout
    var cleanup: (() -> Void)?

    func run(timeout: DispatchTimeInterval = .milliseconds(1500),
             _ begin: @escaping @Sendable (LocalProbe) -> Void) async -> ProbeResult {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async { [self] in
                    guard !done else { return continuation.resume(returning: .unavailable) }
                    self.continuation = continuation
                    start = .now()
                    // Keep the DNS callback context alive until the deadline.
                    queue.asyncAfter(deadline: start + timeout) { self.finish(self.expiredResult) }
                    begin(self)
                }
            }
        } onCancel: {
            queue.async { self.finish(.unavailable) }
        }
    }

    func succeed() {
        let nanos = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds
        finish(.success(Int((nanos + 500_000) / 1_000_000)))
    }

    func finish(_ result: ProbeResult) {
        guard !done else { return }
        done = true
        cleanup?()
        cleanup = nil
        continuation?.resume(returning: result)
        continuation = nil
    }
}
