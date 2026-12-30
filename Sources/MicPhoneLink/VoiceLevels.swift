import Foundation

/// One RMS value per received 10 ms PCM frame. Levels measure sound, not speech.
struct VoiceLevels: Equatable {
    static let signalThreshold = 0.001 // -60 dBFS
    private(set) var frames = 0
    private(set) var signalFrames = 0
    private(set) var maximumRMS = 0.0

    mutating func add(rms: Double) {
        frames += 1
        if rms >= Self.signalThreshold { signalFrames += 1 }
        maximumRMS = max(maximumRMS, rms)
    }

    var summary: String {
        guard frames > 0 else { return "收到 0 毫秒音频" }
        let peak = maximumRMS > 0 ? String(format: "%.1f", 20 * log10(maximumRMS)) : "-∞"
        return "收到 \(frames * 10) 毫秒音频 · 非静音 \(signalFrames * 10) 毫秒 · 最高 10 毫秒 RMS \(peak) dBFS"
    }

    var warning: String? {
        guard frames > 0 else { return "未收到音频帧，请检查手机收音和连接" }
        guard signalFrames > 0 else { return "整段音频低于静音阈值（-60 dBFS），请检查手机麦克风" }
        // Very short utterances can be intentional, so only assess longer recordings.
        guard frames >= 100 else { return nil }
        if signalFrames <= 5 { return "只检测到极短的声音，可能是按键声或环境噪声" }
        if maximumRMS < pow(10.0, -50.0 / 20) { return "整段音量很低，请靠近手机麦克风说话" }
        return nil
    }
}
