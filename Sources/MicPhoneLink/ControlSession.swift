import Foundation

/// A session owns at most one held button. A heartbeat can repair a missing
/// release, but it must never create a new press or resurrect a previous one.
struct ControlSession {
    // The network may recover in place. A key may never outlive its short lease.
    static let timeout = 6
    static let keyTimeout = 2
    let id = UUID()
    private(set) var active: (id: String, number: UInt64, started: TimeInterval)?
    private(set) var highest: UInt64 = 0
    private(set) var acknowledged: UInt64 = 0
    private var challenge: UInt64 = 0
    private var sent: [UInt64: TimeInterval] = [:]
    private(set) var lastReply: TimeInterval
    private(set) var roundTripMS: Int?

    init(now: TimeInterval) { lastReply = now }

    func expired(at now: TimeInterval) -> Bool { now - lastReply >= Double(Self.timeout) }
    func keyExpired(at now: TimeInterval) -> Bool { now - lastReply >= Double(Self.keyTimeout) }
    var ready: Bool { acknowledged > 0 }

    mutating func ping(at now: TimeInterval) -> UInt64 {
        sent = sent.filter { now - $0.value < Double(Self.keyTimeout) }
        challenge += 1
        sent[challenge] = now
        return challenge
    }

    mutating func accept(_ serial: UInt64, at now: TimeInterval) -> Bool {
        guard !expired(at: now), serial > acknowledged, let start = sent[serial],
              now - start < Double(Self.keyTimeout) else { return false }
        roundTripMS = Int(((now - start) * 1_000).rounded())
        lastReply = now
        acknowledged = serial
        return true
    }

    mutating func claim(_ number: UInt64) -> Bool {
        guard number > highest else { return false }
        highest = number
        return true
    }

    mutating func begin(_ id: String, number: UInt64, at now: TimeInterval) {
        active = (id, number, now)
    }
    mutating func end() { active = nil }
}
