import Foundation

public enum AudioState: Equatable, Sendable { case idle, connecting, streaming }

/// One 10 ms block of mono PCM16LE. The sample offset is (sequence - 1) * 480.
/// The timestamp measures network backlog without synchronizing wall clocks.
enum AudioFrame {
    static let sampleBytes = 960
    static let payloadSize = 16 + 8 + 8 + sampleBytes

    // On a voice connection each utterance has its own press number and sequence.
    // A packet containing only the press number marks the end of its PCM.
    static let markerSize = MemoryLayout<UInt64>.size
    static let voiceSize = markerSize + payloadSize

    static func endMarker(press: UInt64) -> Data {
        var data = withUnsafeBytes(of: UInt32(markerSize).bigEndian) { Data($0) }
        withUnsafeBytes(of: press.bigEndian) { data.append(contentsOf: $0) }
        return data
    }

    static func encode(stream: UUID, sequence: UInt64, elapsed: UInt64, samples: Data, press: UInt64? = nil) -> Data {
        let size = press == nil ? payloadSize : voiceSize
        var data = Data(capacity: 4 + size)
        withUnsafeBytes(of: UInt32(size).bigEndian) { data.append(contentsOf: $0) }
        if let press { withUnsafeBytes(of: press.bigEndian) { data.append(contentsOf: $0) } }
        withUnsafeBytes(of: stream.uuid) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: sequence.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: elapsed.bigEndian) { data.append(contentsOf: $0) }
        data.append(samples)
        return data
    }

    static let staleAfter: TimeInterval = 0.350

    enum Failure: Error, Equatable {
        case size(Int), stream, sequence(expected: UInt64, received: UInt64), timestamp, disconnected

        var message: String {
            switch self {
            case .size(let bytes): return "音频格式异常（帧长 \(bytes) 字节），请重新开始收音"
            case .stream: return "音频格式异常（音频流不匹配），请重新开始收音"
            case .sequence(let expected, let received):
                return "音频帧序异常（应为 \(expected)，收到 \(received)），请重新开始收音"
            case .timestamp: return "音频时间戳倒退，请重新开始收音"
            case .disconnected: return "音频连接已断开，请重新开始收音"
            }
        }
    }

    struct Packet: Sendable {
        let press: UInt64?
        let received: TimeInterval
        let backlog: TimeInterval
        let samples: Data? // nil is an end marker
        let rms: Double

        func delay(at now: TimeInterval) -> TimeInterval {
            backlog + max(0, now - received)
        }
    }

    // One reader per authenticated TCP stream. Press numbers increase even
    // when a previous end marker was cancelled by a rapid new press.
    struct Reader {
        let stream: UUID
        let voice: Bool
        private var press: UInt64?
        private var marked = false
        private var next: UInt64 = 1
        private var lastTimestamp: UInt64 = 0
        private var minimumOffset: TimeInterval?

        init(stream: UUID, voice: Bool = false) {
            self.stream = stream
            self.voice = voice
        }

        func acceptsSize(_ count: Int) -> Bool {
            voice ? (count == voiceSize || count == markerSize) : count == payloadSize
        }

        mutating func decode(_ payload: Data, at now: TimeInterval) throws -> Packet? {
            guard acceptsSize(payload.count) else { throw Failure.size(payload.count) }
            if voice {
                let number = payload.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
                if let press, number < press { return nil }
                if press != number {
                    press = number
                    marked = false
                    next = 1
                    lastTimestamp = 0
                    minimumOffset = nil
                }
                guard !marked else { return nil }
                if payload.count == markerSize {
                    marked = true
                    return Packet(press: press, received: now, backlog: 0, samples: nil, rms: 0)
                }
            }
            let body = payload.suffix(payloadSize)
            let (id, number, timestamp) = body.withUnsafeBytes { bytes in
                (UUID(uuid: bytes.loadUnaligned(as: uuid_t.self)),
                 bytes.loadUnaligned(fromByteOffset: 16, as: UInt64.self).bigEndian,
                 bytes.loadUnaligned(fromByteOffset: 24, as: UInt64.self).bigEndian)
            }
            guard id == stream else { throw Failure.stream }
            guard number == next else { throw Failure.sequence(expected: next, received: number) }
            guard timestamp >= lastTimestamp else { throw Failure.timestamp }
            // Even expired PCM consumes its sequence number. Otherwise the first
            // fresh packet after a burst would look like a protocol violation.
            let offset = now - Double(timestamp) / 1_000_000
            let baseline = min(minimumOffset ?? offset, offset)
            minimumOffset = baseline
            lastTimestamp = timestamp
            next += 1
            let samples = body.suffix(sampleBytes)
            return Packet(press: press, received: now, backlog: offset - baseline,
                          samples: samples, rms: rms(samples))
        }
    }

    static func rms(_ samples: Data) -> Double {
        samples.withUnsafeBytes { bytes in
            var energy = 0.0
            for index in stride(from: 0, to: bytes.count, by: 2) {
                let value = Double(bytes.loadUnaligned(fromByteOffset: index, as: Int16.self).littleEndian)
                energy += value * value
            }
            return sqrt(energy / 480) / 32768
        }
    }
}
