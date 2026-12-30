import Foundation
import Network
import os
import dnssd

extension NWError {
    var localNetworkDenied: Bool {
        if case .dns(let code) = self { return code == kDNSServiceErr_PolicyDenied }
        return false
    }

    // Keep endpoint names, addresses and connection metadata out of shared logs.
    fileprivate var linkFailure: String {
        switch self {
        case .posix(.ECONNRESET): return "连接被重置"
        case .posix(.ETIMEDOUT): return "网络超时"
        case .posix(.ENETDOWN), .posix(.ENETUNREACH): return "网络不可用"
        case .posix(let code): return "网络错误（POSIX \(code.rawValue)）"
        case .dns(let code): return "域名解析失败（DNS \(code)）"
        case .tls(let code): return "加密连接错误（TLS \(code)）"
        default: return "网络连接异常"
        }
    }
}

/// Control, authentication and UI state stay on the main actor. Each connection
/// has a serial network queue so an audio burst never blocks the control socket.
@MainActor
final class Channel {
    static let limit = 64 * 1024
    private let transport: NWConnection
    private let io = DispatchQueue(label: "MicPhone.channel", qos: .userInitiated)
    private var sent: UInt64 = 0
    private var received: UInt64 = 0
    private enum Phase { case opening, ready, waiting, closed }
    private var phase = Phase.opening
    private var closed: Bool { phase == .closed }
    private(set) var closeReason: String?
    private var pendingAudio = 0
    var session: UUID?
    var onReady: (() -> Void)?
    var onWaiting: (() -> Void)?
    var onLocalNetworkDenied: (() -> Void)?
    var onPacket: ((Packet) -> Void)?
    // Only a successfully bound audio connection switches to binary input.
    private var audioTask: Task<Void, Never>?
    private var sendsAudio = false
    private var audioWait: Task<Void, Never>?
    var onClose: (() -> Void)?

    init(_ transport: NWConnection) { self.transport = transport }

    func start() {
        transport.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async { self?.connectionDidChange(state) }
        }
        transport.start(queue: io)
    }

    func connectionDidChange(_ state: NWConnection.State) {
        guard !closed else { return }
        switch state {
        case .ready:
            let first = phase == .opening
            phase = .ready
            audioWait?.cancel()
            audioWait = nil
            // A restored path still has the original handshake and pending read.
            guard first else { return }
            onReady?()
            readHeader()
        case .waiting(let error), .failed(let error):
            if error.localNetworkDenied || transport.currentPath?.unsatisfiedReason == .localNetworkDenied {
                onLocalNetworkDenied?()
                return close(reason: "本地网络访问受限")
            }
            if case .failed = state { return close(reason: error.linkFailure) }
            guard phase == .ready, session != nil else { return }
            phase = .waiting
            onWaiting?()
            // Handshakes and control sessions have their own deadlines. Between
            // utterances a bound audio socket has no traffic to detect a stall.
            guard !closed, sendsAudio || audioTask != nil else { return }
            audioWait = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(ControlSession.timeout)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.close(reason: "音频网络等待超时")
            }
        case .cancelled: close(reason: "网络连接已取消")
        default: break
        }
    }

    private func frame(_ message: Message) throws -> Data {
        sent += 1
        let packet = Packet(version: wireVersion, session: session, sequence: sent, message: message)
        let payload = try JSONEncoder().encode(packet)
        guard payload.count <= Self.limit else { throw LinkError.malformed }
        var size = UInt32(payload.count).bigEndian
        return withUnsafeBytes(of: &size) { Data($0) } + payload
    }

    func send(_ message: Message) {
        guard !closed else { return }
        do {
            transport.send(content: try frame(message), completion: .contentProcessed { [weak self] error in
                if let error { DispatchQueue.main.async { self?.close(reason: "发送失败 · " + error.linkFailure) } }
            })
        } catch { close(reason: "消息编码失败") }
    }

    @discardableResult
    func sendAudio(_ frame: Data) -> Bool {
        // Keep one extra slot for the 8-byte end marker when PCM is backed up.
        // The sender only commits a sequence on success.
        let limit = frame.count == 4 + AudioFrame.markerSize ? 13 : 12
        guard !closed, pendingAudio < limit else { return false }
        pendingAudio += 1
        transport.send(content: frame, completion: .contentProcessed { [weak self] error in
            DispatchQueue.main.async {
                self?.pendingAudio -= 1
                if let error { self?.close(reason: "音频发送失败 · " + error.linkFailure) }
            }
        })
        return true
    }

    func receiveAudio(stream: UUID, voice: Bool,
                      handle: @escaping @MainActor (Result<AudioFrame.Packet, AudioFrame.Failure>, Int) -> Void) {
        // Validate in TCP order before buffering. A busy UI can lose old PCM,
        // never the sequence state needed to accept the next fresh packet.
        let (packets, sink) = AsyncStream<AudioInput.Event>.makeStream(bufferingPolicy: .bufferingNewest(32))
        // Coalesce evictions while the main actor is busy into one log entry.
        let dropped = OSAllocatedUnfairLock(initialState: 0)
        audioTask = Task { @MainActor in
            for await event in packets {
                guard !Task.isCancelled else { return }
                let skipped = dropped.withLock { count in
                    defer { count = 0 }
                    return count
                }
                handle(event, skipped)
            }
        }
        io.async { [transport] in
            AudioInput(connection: transport, reader: .init(stream: stream, voice: voice),
                       sink: sink, dropped: dropped).start()
        }
    }

    // Stop processing samples immediately. Let the stop reason on the control
    // channel arrive before a graceful shutdown can look like a network error.
    func endAudio(notified: Bool) {
        guard notified, !closed else { return close() }
        onClose = nil
        onReady = nil
        onWaiting = nil
        onPacket = nil
        audioWait?.cancel()
        audioTask?.cancel()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.close() }
    }

    func close(sending last: Message? = nil, reason: String? = nil) {
        guard !closed else { return }
        phase = .closed
        closeReason = reason
        audioWait?.cancel()
        audioWait = nil
        transport.stateUpdateHandler = nil
        if let last, let bytes = try? frame(last) {
            transport.send(content: bytes, contentContext: .finalMessage, isComplete: true,
                           completion: .contentProcessed { [transport] _ in transport.cancel() })
            // Do not leave a stalled peer with an open connection indefinitely.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [transport] in transport.cancel() }
        } else {
            transport.cancel()
        }
        onClose?()
        onReady = nil
        onWaiting = nil
        onLocalNetworkDenied = nil
        onPacket = nil
        audioTask?.cancel()
        audioTask = nil
        onClose = nil
    }

    private func readHeader() {
        read(4) { [weak self] header in
            guard let self else { return }
            let count = header.reduce(0) { ($0 << 8) | Int($1) }
            guard (1...Self.limit).contains(count) else { return self.close(reason: "消息长度异常") }
            self.read(count) { [weak self] data in
                guard let self else { return }
                guard let packet = try? JSONDecoder().decode(Packet.self, from: data)
                else { return self.close(reason: "消息格式错误") }
                guard packet.version == wireVersion else { return self.close(reason: "协议版本不匹配") }
                guard packet.sequence == self.received + 1 else { return self.close(reason: "消息序号异常") }
                if let session = self.session, packet.session != session { return self.close(reason: "会话不匹配") }
                self.received = packet.sequence
                if case .audioReady = packet.message { self.sendsAudio = true }
                self.onPacket?(packet)
                if !self.closed && self.audioTask == nil { self.readHeader() }
            }
        }
    }

    private func read(_ length: Int, completion: @escaping (Data) -> Void) {
        guard !closed else { return }
        transport.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, _, error in
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                if let error { return self.close(reason: "接收失败 · " + error.linkFailure) }
                guard let data, !data.isEmpty else { return self.close(reason: "对端已关闭连接") }
                guard data.count == length else { return self.close(reason: "消息接收不完整") }
                completion(data)
            }
        }
    }
}

/// Confined to NWConnection's serial callback queue, with exactly one read
/// outstanding. Only decoded, time-stamped packets cross to the main actor.
private final class AudioInput {
    typealias Event = Result<AudioFrame.Packet, AudioFrame.Failure>
    private let connection: NWConnection
    private var reader: AudioFrame.Reader
    private let sink: AsyncStream<Event>.Continuation
    private let dropped: OSAllocatedUnfairLock<Int>

    init(connection: NWConnection, reader: AudioFrame.Reader, sink: AsyncStream<Event>.Continuation,
         dropped: OSAllocatedUnfairLock<Int>) {
        self.connection = connection
        self.reader = reader
        self.sink = sink
        self.dropped = dropped
    }

    func start() {
        read(4) { [self] header in
            let count = header.reduce(0) { ($0 << 8) | Int($1) }
            guard reader.acceptsSize(count) else { return fail(.size(count)) }
            read(count) { [self] data in
                do {
                    if let packet = try reader.decode(data, at: uptime()) {
                        switch sink.yield(.success(packet)) {
                        case .terminated: return
                        case .dropped(.success(let old)) where old.samples != nil:
                            dropped.withLock { $0 += 1 }
                        default: break
                        }
                    }
                    start()
                } catch let error as AudioFrame.Failure {
                    fail(error)
                } catch {
                    fail(.size(count))
                }
            }
        }
    }

    private func read(_ count: Int, completion: @escaping (Data) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [self] data, _, _, error in
            guard error == nil, let data, data.count == count else { return fail(.disconnected) }
            completion(data)
        }
    }

    private func fail(_ reason: AudioFrame.Failure) {
        sink.yield(.failure(reason))
        sink.finish()
    }
}

func serviceName(_ fingerprint: String) -> String { "MicPhone-" + fingerprint.prefix(24) }

func restrictToLAN(_ parameters: NWParameters) {
    parameters.prohibitedInterfaceTypes = [.cellular]
    parameters.includePeerToPeer = false
}

func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
