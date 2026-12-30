import XCTest
@testable import MicPhoneLink

final class VoiceLevelsTests: XCTestCase {
    func testNoFramesAndSilentFramesHaveDifferentWarnings() {
        var levels = VoiceLevels()
        XCTAssertEqual(levels.summary, "收到 0 毫秒音频")
        XCTAssertTrue(levels.warning?.contains("未收到音频帧") == true)

        levels.add(rms: 0)
        XCTAssertTrue(levels.summary.contains("非静音 0 毫秒"))
        XCTAssertTrue(levels.summary.contains("-∞ dBFS"))
        XCTAssertTrue(levels.warning?.contains("静音阈值") == true)
    }

    func testSingleFaintPulseDoesNotSuggestContinuousSound() {
        var levels = VoiceLevels()
        for i in 0..<378 { levels.add(rms: i == 13 ? 33.0 / 32768 : 0) }
        XCTAssertEqual(levels.summary, "收到 3780 毫秒音频 · 非静音 10 毫秒 · 最高 10 毫秒 RMS -59.9 dBFS")
        XCTAssertTrue(levels.warning?.contains("极短") == true)
    }

    func testSignalThresholdAndSustainedWeakAudio() {
        var levels = VoiceLevels()
        levels.add(rms: 0.00099)
        for _ in 0..<99 { levels.add(rms: 0.001) }
        XCTAssertEqual(levels.frames, 100)
        XCTAssertEqual(levels.signalFrames, 99)
        XCTAssertTrue(levels.summary.contains("-60.0 dBFS"))
        XCTAssertTrue(levels.warning?.contains("音量很低") == true)
    }

    func testShortPressAndBriefWordWithLongPauseAreNotFlagged() {
        var levels = VoiceLevels()
        for _ in 0..<5 { levels.add(rms: 0.1) }
        XCTAssertNil(levels.warning)
        for _ in 0..<20 { levels.add(rms: 0.02) }
        for _ in 0..<400 { levels.add(rms: 0) }
        XCTAssertNil(levels.warning)
        XCTAssertEqual(levels.maximumRMS, 0.1)
        XCTAssertTrue(levels.summary.contains("-20.0 dBFS"))
    }
}
