#if os(macOS)
import Foundation

@MainActor
final class AudioOutput {
    private let write: (Data) -> Void
    private var stream: UUID?
    private var press: UInt64?
    private var lastFrame: TimeInterval?
    private var longestGap: TimeInterval = 0
    private var peakDelay: TimeInterval = 0
    private var expiredFrames = 0
    private var catchingUp = false
    private var lastSignal: TimeInterval?
    weak var diagnostics: MacDiagnostics?
    private var levels = VoiceLevels()
    var hasReceivedAudio: Bool { levels.frames > 0 }
    typealias Stats = (frames: UInt64, signalFrames: UInt64, bufferFrames: UInt32, trimmedFrames: UInt64)
    private let readStats: (() -> Stats)?
    private var baseline: Stats?
    private let checkInput: (@MainActor () async -> InputSample)?
    private let checkWireless: (@MainActor () async -> InputSample)?
    private var inputTask: Task<Void, Never>?
    private var usage: [(ms: Int, sample: InputSample)] = []
    private var checks = 0
    private(set) var level = 0.0
    let healthy: () -> Bool
    let clear: () -> Void
    let flush: () -> Void
    private let stop: () -> Void

    init(push: @escaping (Data) -> Void, healthy: @escaping () -> Bool,
         clear: @escaping () -> Void = {}, flush: @escaping () -> Void = {},
         readStats: (() -> Stats)? = nil, checkInput: (@MainActor () async -> InputSample)? = nil,
         checkWireless: (@MainActor () async -> InputSample)? = nil,
         stop: @escaping () -> Void) {
        self.write = push
        self.healthy = healthy
        self.clear = clear
        self.flush = flush
        self.readStats = readStats
        self.checkInput = checkInput
        self.checkWireless = checkWireless
        self.stop = stop
    }

    func beginReception(stream: UUID, press: UInt64?) {
        stopCheckingInput()
        self.stream = stream
        self.press = press
        lastFrame = nil
        longestGap = 0
        peakDelay = 0
        expiredFrames = 0
        catchingUp = false
        lastSignal = nil
        level = 0
        levels = VoiceLevels()
        baseline = readStats?()
        usage.removeAll(keepingCapacity: true)
        checks = 0
        // Wireless recording only needs the virtual device's activity flag.
        guard let sampleInput = press == nil ? checkWireless : checkInput else { return }
        let started = uptime()
        // A method can switch devices or stop reading mid-phrase. Sleep between
        // checks and keep only transitions, even for a long toggle recording.
        inputTask = Task { [weak self] in
            var delay = 450
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                delay = press == nil ? 2_000 : 900
                let sample = await sampleInput()
                guard !Task.isCancelled, let self else { return }
                self.checks += 1
                if self.usage.last?.sample != sample {
                    if self.usage.count == 12 { self.usage.removeFirst() }
                    self.usage.append((Int((uptime() - started) * 1000), sample))
                }
            }
        }
    }

    func stopCheckingInput() {
        inputTask?.cancel()
        inputTask = nil
    }

    func finishReception() {
        stopCheckingInput()
        guard let diagnostics else { return }
        let gap = levels.frames > 1 ? " · 最长收包间隔 \(Int((longestGap * 1000).rounded())) 毫秒" : ""
        let delay = " · 最大额外积压 \(Int((peakDelay * 1000).rounded())) 毫秒 · 过期跳过 \(expiredFrames * 10) 毫秒"
        diagnostics.record("收音汇总", levels.summary + gap + delay)
        if let warning = levels.warning { diagnostics.record("收音提示", warning, failed: true) }
        if let baseline, let stats = readStats?() {
            let frames = stats.frames - baseline.frames
            let signal = stats.signalFrames - baseline.signalFrames
            let trimmed = stats.trimmedFrames - baseline.trimmedFrames
            let silent = levels.signalFrames > 5 && signal == 0
            let block = frames > 0 ? " · 最近一块 \(stats.bufferFrames) 帧" : ""
            let timing = "Core Audio 回调 \(frames / 48) 毫秒 · 非静音 \(signal / 48) 毫秒"
            diagnostics.record("写入汇总", timing + " · 积压跳过 \(trimmed / 48) 毫秒" + block, failed: silent)
        }
        if let last = usage.last {
            let history = usage.map { observation in
                let source = observation.sample.method.map { "输入源 \($0) · " } ?? ""
                return "\(observation.ms) 毫秒 · \(source)\(observation.sample.usage.description)"
            }.joined(separator: " → ")
            let wrongInput = last.sample.usage != .matched && usage.contains {
                $0.sample.usage == .builtIn || $0.sample.usage == .other
            }
            let noReader = checks > 1 && usage.allSatisfy { $0.sample.usage == .idle }
            let noReaderHint = press == nil ? "，请在录音应用中选择 Mic Phone" : "，请检查输入法和快捷键"
            let hint = wrongInput ? "，请在输入法中单独选择 Mic Phone" : (noReader ? noReaderHint : "")
            diagnostics.record("麦克风使用", "抽查 \(checks) 次 · " + history + hint, failed: wrongInput || noReader)
        }
    }

    // Arrival time and delivery time are distinct: queued work on the Mac
    // also ages a packet. Dropping it must never refresh the audio watchdog.
    @discardableResult
    func accept(_ packet: AudioFrame.Packet, at now: TimeInterval) -> Bool {
        guard let samples = packet.samples else { return false }
        let delay = packet.delay(at: now)
        peakDelay = max(peakDelay, delay)
        guard delay < AudioFrame.staleAfter else {
            expiredFrames += 1
            if !catchingUp {
                catchingUp = true
                let ms = Int((delay * 1000).rounded())
                let local = Int((max(0, now - packet.received) * 1000).rounded())
                diagnostics?.record("音频积压", "额外积压 \(ms) 毫秒（含 Mac 排队 \(local) 毫秒），跳过过期音频")
            }
            return false
        }
        if catchingUp {
            catchingUp = false
            diagnostics?.record("音频积压", "已恢复收音 · 当前额外积压 \(Int((delay * 1000).rounded())) 毫秒")
        }
        push(samples, rms: packet.rms)
        return true
    }

    // Count only PCM accepted by the Mac output, including early and tail
    // samples. A ready socket, a held key and a local iOS meter prove none of this.
    func push(_ samples: Data, rms: Double? = nil) {
        write(samples)
        let now = uptime()
        if let lastFrame { longestGap = max(longestGap, now - lastFrame) }
        level = rms ?? AudioFrame.rms(samples)
        levels.add(rms: level)
        if level >= VoiceLevels.signalThreshold {
            if lastSignal == nil { diagnostics?.record("收音", "已收到声音并送入写入端") }
            lastSignal = now
        } else if lastFrame == nil {
            diagnostics?.record("收音", "已收到音频，当前为静音")
        }
        lastFrame = now
    }

    func receipt(at now: TimeInterval, live: Bool) -> AudioReceipt? {
        guard let stream else { return nil }
        // While held, expire a stalled stream. After lift, summarize this phrase.
        func recent(_ time: TimeInterval?) -> Bool {
            guard let time else { return false }
            return !live || now - time < 1
        }
        let reception: MacReception = recent(lastSignal) ? .signal : (recent(lastFrame) ? .silent : .waiting)
        // When the reader closes before lift, retain the last observed device
        // in the summary. Live feedback must still show when it goes idle.
        let lastDevice = live ? nil : usage.last {
            $0.sample.usage != .idle && $0.sample.usage != .unknown
        }
        let result = (lastDevice ?? usage.last)?.sample.usage
        // The first idle sample may simply precede a slow input method startup.
        let reported = checks < 2 && result == .idle ? nil : result
        return AudioReceipt(stream: stream, press: press, reception: reception, usage: reported)
    }

    deinit {
        inputTask?.cancel()
        stop()
    }
}

#if canImport(MicPhoneFeed)
import MicPhoneFeed

extension MacRemote {
    public func useVirtualMicrophone() {
        let hardware = SystemInput()
        diagnostics.refreshDriverFiles()
        configureAudio(available: { [diagnostics] in
            // Probe both endpoints even if the first is missing.
            let input = hardware.inspectMicrophone()
            var buffer = [CChar](repeating: 0, count: 512)
            let feed = buffer.withUnsafeMutableBufferPointer {
                MPFeedInspect($0.baseAddress, UInt32($0.count))
            }
            let detail = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            diagnostics.updateEndpoints(input: input, feed: (feed, detail))
            return input.available && feed
        }) {
            var code: Int32 = 0
            guard let feed = MPFeedStart(&code) else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(code),
                              userInfo: [NSLocalizedDescriptionKey: "无法打开 Mic Phone 虚拟麦克风（\(describeAudioStatus(code))），请检查驱动"])
            }
            return AudioOutput(push: { samples in
                samples.withUnsafeBytes { bytes in
                    MPFeedPush(feed, bytes.bindMemory(to: UInt8.self).baseAddress, UInt32(bytes.count))
                }
            }, healthy: { MPFeedHealthy(feed) }, clear: { MPFeedClear(feed) },
               flush: { MPFeedFlush(feed) }, readStats: {
                   let stats = MPFeedGetStats(feed)
                   return (stats.frames, stats.signalFrames, stats.bufferFrames, stats.trimmedFrames)
               }, checkInput: { await hardware.inputUsage() },
               checkWireless: { await hardware.inputUsage(includeMethod: false) }, stop: { MPFeedStop(feed) })
        }
    }
}
#endif
#endif
