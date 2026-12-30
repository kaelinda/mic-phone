import AVFoundation
import MicPhoneLink
import os

struct CapturedFrame: Sendable {
    let samples: Data
    let time: TimeInterval
}

/// A sink receives the actual I/O quantum. A normal engine tap can batch many
/// quanta even when asked for 10 ms, which starves a short playout buffer.
final class AudioFrames: @unchecked Sendable {
    typealias Stream = AsyncThrowingStream<CapturedFrame, Error>
    let stream: Stream
    let frames: Stream.Continuation

    private final class Slot {
        static let capacity: AVAudioFrameCount = 4096
        let pcm: AVAudioPCMBuffer
        let buffers: UnsafeMutableAudioBufferListPointer
        let bytesPerFrame: Int
        var count: AVAudioFrameCount = 0
        var time: TimeInterval = 0

        init(_ format: AVAudioFormat) throws {
            guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.capacity) else {
                throw CaptureIssue.format
            }
            self.pcm = pcm
            buffers = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
            bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        }
    }

    private let slots: [Slot]
    private let indices = OSAllocatedUnfairLock(initialState: (read: 0, write: 0, ended: false))
    private let queue = DispatchQueue(label: "MicPhone.PCM", qos: .userInitiated)
    private let work: DispatchSourceUserDataAdd
    private let converter: AVAudioConverter
    private let output: AVAudioPCMBuffer
    private static let frameBytes = 480 * MemoryLayout<Int16>.size
    private var partial = Data(capacity: frameBytes)
    private var lastSample: TimeInterval = 0

    init(format: AVAudioFormat) throws {
        // Native Int16 on iOS is little endian. Downmix before packetizing.
        guard format.sampleRate > 0, format.channelCount > 0,
              let wire = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                       channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: format, to: wire),
              let output = AVAudioPCMBuffer(pcmFormat: wire, frameCapacity: 4096) else {
            throw CaptureIssue.format
        }
        if format.channelCount > 1 { converter.downmix = true }
        self.converter = converter
        self.output = output
        (stream, frames) = Stream.makeStream(bufferingPolicy: .bufferingNewest(6))
        work = DispatchSource.makeUserDataAddSource(queue: queue)
        slots = try (0..<6).map { _ in try Slot(format) }
        work.setEventHandler { [weak self] in self?.drain() }
        work.resume()
    }

    deinit { work.cancel() }

    func sink() -> AVAudioSinkNode {
        AVAudioSinkNode { [self] _, count, input in
            receive(count, input)
            return noErr
        }
    }

    // Called on the audio I/O thread. Copy only into a free, preallocated
    // slot. Never wait for the converter, the UI or a slow network.
    func receive(_ count: AVAudioFrameCount, _ input: UnsafePointer<AudioBufferList>) {
        guard count > 0, count <= Slot.capacity else { return }
        let copied = indices.withLockIfAvailableUnchecked { index -> Bool in
            guard !index.ended, index.write - index.read < slots.count else { return false }
            let slot = slots[index.write % slots.count]
            let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard source.count == slot.buffers.count else { return false }
            let size = Int(count) * slot.bytesPerFrame
            for i in source.indices {
                guard source[i].mDataByteSize == size, let data = source[i].mData,
                      let destination = slot.buffers[i].mData else { return false }
                memcpy(destination, data, size)
            }
            slot.count = count
            slot.time = CACurrentMediaTime()
            index.write += 1
            return true
        }
        if copied == true { work.add(data: 1) }
    }

    // Close the input gate on lift. Only samples already copied into slots
    // may reach this phrase's tail. Conversion never blocks key release.
    func finishPhrase() {
        indices.withLock { $0.ended = true }
        queue.async { [self] in
            drain()
            // A sample-rate converter may still hold the last few samples.
            if lastSample > 0 { convert(nil, time: lastSample) }
            if !partial.isEmpty {
                partial.append(Data(count: Self.frameBytes - partial.count))
                frames.yield(CapturedFrame(samples: partial, time: lastSample))
            }
            frames.finish()
        }
    }

    // The serial converter queue owns a slot until it advances read.
    private func drain() {
        while let index = indices.withLock({ $0.read == $0.write ? nil : $0.read }) {
            let slot = slots[index % slots.count]
            slot.pcm.frameLength = slot.count
            if CACurrentMediaTime() - slot.time < 0.1 {
                convert(slot.pcm, time: slot.time)
                lastSample = slot.time
            } else {
                partial.removeAll(keepingCapacity: true)
                converter.reset()
                lastSample = 0
            }
            indices.withLock { $0.read += 1 }
        }
    }

    private func convert(_ input: AVAudioPCMBuffer?, time: TimeInterval) {
        var supplied = false
        var status: AVAudioConverterOutputStatus
        repeat {
            status = converter.convert(to: output, error: nil) { _, result in
                guard let input else {
                    result.pointee = .endOfStream
                    return nil
                }
                if supplied {
                    result.pointee = .noDataNow
                    return nil
                }
                supplied = true
                result.pointee = .haveData
                return input
            }
            guard status != .error, let samples = output.int16ChannelData else {
                frames.finish(throwing: CaptureIssue.format)
                return
            }
            let bytes = UnsafeRawPointer(samples[0]).assumingMemoryBound(to: UInt8.self)
            let total = Int(output.frameLength) * MemoryLayout<Int16>.size
            var offset = 0
            while offset < total {
                let count = min(Self.frameBytes - partial.count, total - offset)
                partial.append(bytes + offset, count: count)
                offset += count
                if partial.count == Self.frameBytes {
                    // Data.removeFirst retains the growing backing store.
                    frames.yield(CapturedFrame(samples: partial, time: time))
                    partial = Data(capacity: Self.frameBytes)
                }
            }
        } while status == .haveData
    }
}

// Session and engine calls can block. Keep them off the touch / key-release path.
actor AudioCapture {
    private var sessionID: UUID?
    private var engine: AVAudioEngine?
    private var observers: [NSObjectProtocol] = []
    private var active = false

    #if DEBUG && targetEnvironment(simulator)
    static let testTone = ProcessInfo.processInfo.arguments.contains("-MicPhoneTestTone")
    private var timer: DispatchSourceTimer?
    #else
    static let testTone = false
    #endif

    // Each press owns one session. A slow stop from the last press must never
    // deactivate the new one, even if the tasks reach this actor out of order.
    func start(sessionID: UUID, voice: Bool) throws -> AudioFrames {
        try Task.checkCancellation()
        if let previous = self.sessionID { stop(sessionID: previous) }
        self.sessionID = sessionID
        do {
            let frames = try startInput(voice: voice)
            try Task.checkCancellation()
            return frames
        } catch {
            stop(sessionID: sessionID)
            throw error
        }
    }

    private func startInput(voice: Bool) throws -> AudioFrames {
        #if DEBUG && targetEnvironment(simulator)
        if Self.testTone {
            let input = try AudioFrames(format: AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!)
            startTestTone(input)
            return input
        }
        #endif

        guard AVAudioApplication.shared.recordPermission == .granted else { throw CaptureIssue.permissionDenied }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default)
        // Some routes have a fixed rate or quantum. Use their actual values.
        try? session.setPreferredSampleRate(48_000)
        try? session.setPreferredIOBufferDuration(0.01)
        try Task.checkCancellation()
        try session.setActive(true)
        active = true
        try Task.checkCancellation()
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(voice)

        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)
        guard session.isInputAvailable, hardware.channelCount > 0, hardware.sampleRate > 0 else {
            throw CaptureIssue.routeChanged
        }
        let format = input.outputFormat(forBus: 0)
        let source = try AudioFrames(format: format)
        let sink = source.sink()
        engine.attach(sink)
        engine.connect(input, to: sink, format: format)
        engine.prepare()

        let center = NotificationCenter.default
        let frames = source.frames
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { note in
                if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                    frames.finish(throwing: CaptureIssue.systemInterruption)
                }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { note in
                guard let value = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: value) else { return }
                switch reason {
                case .newDeviceAvailable, .oldDeviceUnavailable, .noSuitableRouteForCategory, .routeConfigurationChange:
                    frames.finish(throwing: CaptureIssue.routeChanged)
                default: break
                }
            },
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
                frames.finish(throwing: CaptureIssue.routeChanged)
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereLostNotification, object: nil, queue: nil) { _ in
                frames.finish(throwing: CaptureIssue.mediaServicesLost)
            }
        ]
        try Task.checkCancellation()
        do { try engine.start() }
        catch { throw CaptureIssue.engineUnavailable }
        return source
    }

    func stop(sessionID: UUID) {
        guard self.sessionID == sessionID else { return }
        self.sessionID = nil
        #if DEBUG && targetEnvironment(simulator)
        timer?.cancel()
        timer = nil
        #endif
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        engine?.stop()
        engine = nil
        if active {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            active = false
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    // Exercise the same capture buffers and sample-rate conversion without
    // opening a device or granting the simulator access to the host mic.
    private func startTestTone(_ input: AudioFrames) {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let pulse = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 441)!
        pulse.frameLength = 441
        for i in 0..<441 {
            pulse.floatChannelData![0][i] = 0.2 * sin(2 * .pi * 1_000 * Float(i) / 44_100)
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "MicPhone.TestTone"))
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { input.receive(pulse.frameLength, pulse.audioBufferList) }
        timer.resume()
        self.timer = timer
    }
    #endif
}
