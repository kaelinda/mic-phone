#if os(macOS)
import Foundation

/// The control connection alone authorizes playback. TCP preserves order within
/// either connection, but the first samples can arrive before the key-down.
@MainActor
final class VoicePlayback {
    private final class Utterance {
        let press: UInt64
        var early: [AudioFrame.Packet] = []
        var marked = false
        var drainUntil: TimeInterval?

        init(press: UInt64) { self.press = press }
    }

    private let stream: UUID
    private let output: AudioOutput
    private var current: Utterance?
    private var pending: Utterance?
    private(set) var deadline = TimeInterval.infinity

    init(stream: UUID, output: AudioOutput) {
        self.stream = stream
        self.output = output
    }

    func begin(_ press: UInt64, at now: TimeInterval) -> Data? {
        cancel()
        output.beginReception(stream: stream, press: press)
        // The next phrase may already be on the audio socket when a very
        // short previous press finally reaches the control socket.
        let item: Utterance
        if let pending, pending.press == press { item = pending }
        else { item = Utterance(press: press) }
        if let pending, pending.press <= press { self.pending = nil }
        current = item
        var last: Data?
        for entry in item.early where now - entry.received <= 0.06 {
            if output.accept(entry, at: now) { last = entry.samples }
        }
        deadline = now + (last == nil ? 5 : 2)
        item.early.removeAll()
        if item.marked { output.flush() }
        return last
    }

    func reject(_ press: UInt64) {
        if pending?.press == press { pending = nil }
    }

    func receive(_ packet: AudioFrame.Packet, highest: UInt64, at now: TimeInterval) -> Data? {
        guard let press = packet.press else { return nil }
        let item: Utterance
        if let current, current.press == press {
            if let end = current.drainUntil, now >= end { return nil }
            item = current
        } else {
            // Cancelled, superseded or rejected presses cannot become pending again.
            guard press > highest else { return nil }
            if let pending, pending.press == press { item = pending }
            else {
                item = Utterance(press: press)
                pending = item
            }
        }
        guard !item.marked else { return nil }
        if packet.samples == nil {
            item.marked = true
            if item === current { output.flush() }
            return nil
        }
        guard item === current else {
            if item.early.count == 6 { item.early.removeFirst() }
            item.early.append(packet)
            return nil
        }
        guard output.accept(packet, at: now), item.drainUntil == nil else { return nil }
        deadline = now + 2
        return packet.samples
    }

    /// Called only after the actual key has been released. A late marker or
    /// callback must never extend the deadline or clear the next utterance.
    func drain() {
        guard let item = current, item.drainUntil == nil else { return }
        output.stopCheckingInput()
        deadline = .infinity
        item.drainUntil = uptime() + 0.06
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self, weak item] in
            guard let self, let item, self.current === item else { return }
            self.cancel()
        }
    }

    func cancel() {
        guard current != nil else { return }
        current = nil
        deadline = .infinity
        output.finishReception()
        output.clear()
    }
}
#endif
