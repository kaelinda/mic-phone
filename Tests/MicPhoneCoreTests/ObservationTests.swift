import CoreGraphics
import XCTest
import MicPhoneCore

final class ObservationTests: XCTestCase {
    private let option: CGKeyCode = 0x3D
    private let k: CGKeyCode = 0x28

    func testFiveMinuteHoldRequiresRelease() {
        var sample = KeyObservation(expected: [option])
        sample.receive(code: option, down: true, at: 11)
        XCTAssertEqual(sample.held, [option])
        XCTAssertFalse(sample.completed)
        XCTAssertFalse(sample.passed)
        XCTAssertNil(sample.duration)
        sample.receive(code: option, down: false, at: 311)
        XCTAssertTrue(sample.passed)
        XCTAssertEqual(sample.duration, 300)
    }

    func testCombinationMeasuresOnlyOverlapAndWaitsForLastRelease() {
        var sample = KeyObservation(expected: [option, k])
        sample.receive(code: option, down: true, at: 0)
        sample.receive(code: k, down: true, at: 0.25)
        sample.receive(code: k, down: false, at: 10.25)
        XCTAssertEqual(sample.duration, 10)
        XCTAssertEqual(sample.held, [option])
        XCTAssertFalse(sample.completed)
        sample.receive(code: option, down: false, at: 11)
        XCTAssertTrue(sample.passed)
        XCTAssertEqual(sample.duration, 10)
    }

    func testUnexpectedOrderFailsEvenIfAllKeysReleased() {
        for (firstDown, lastDown, firstUp, lastUp) in [(k, option, option, k), (option, k, option, k)] {
            var sample = KeyObservation(expected: [option, k])
            sample.receive(code: firstDown, down: true, at: 1)
            sample.receive(code: lastDown, down: true, at: 2)
            sample.receive(code: firstUp, down: false, at: 3)
            sample.receive(code: lastUp, down: false, at: 4)
            XCTAssertTrue(sample.completed)
            XCTAssertFalse(sample.passed)
            XCTAssertNotNil(sample.issue)
        }
    }

    func testPartialCombinationFails() {
        var sample = KeyObservation(expected: [option, k])
        sample.receive(code: option, down: true, at: 1)
        sample.receive(code: option, down: false, at: 2)
        XCTAssertNotNil(sample.issue)
        XCTAssertFalse(sample.completed)
    }

    func testExtraEventsInvalidateObservationWithoutRestartingClock() {
        for autoRepeat in [false, true] {
            var sample = KeyObservation(expected: [k])
            sample.receive(code: k, down: true, at: 1)
            sample.receive(code: k, down: true, at: 3, isRepeat: autoRepeat)
            sample.receive(code: k, down: false, at: 4)
            XCTAssertEqual(sample.duration, 3)
            XCTAssertFalse(sample.passed)
        }
        var sample = KeyObservation(expected: [k])
        sample.receive(code: k, down: true, at: 1)
        sample.receive(code: k, down: false, at: 2)
        XCTAssertTrue(sample.passed)
        sample.receive(code: k, down: false, at: 3)
        XCTAssertFalse(sample.passed)
    }

    func testDecoderUsesSideMaskBeforeGenericFlag() {
        let left: CGKeyCode = 0x3A
        let both = KeyMap.sideMask(left) | KeyMap.sideMask(option)
        let held = CGEventFlags.maskAlternate.rawValue
        func rightDown(_ mask: UInt64) -> Bool? {
            EventDecoder.isDown(type: .flagsChanged, code: option, flags: CGEventFlags(rawValue: mask))
        }
        XCTAssertEqual(rightDown(held | both), true)
        XCTAssertEqual(rightDown(held | KeyMap.sideMask(left)), false)
        XCTAssertEqual(rightDown(held), true)
        XCTAssertEqual(rightDown(0), false)
        XCTAssertNil(EventDecoder.isDown(type: .flagsChanged, code: k, flags: []))
        XCTAssertEqual(EventDecoder.isDown(type: .keyDown, code: k, flags: []), true)
        XCTAssertEqual(EventDecoder.isDown(type: .keyUp, code: k, flags: .maskAlternate), false)
    }
}
