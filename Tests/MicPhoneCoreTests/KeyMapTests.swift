import AppKit
import MicPhoneCore
import XCTest

final class KeyMapTests: XCTestCase {
    private func event(_ type: NSEvent.EventType, _ code: CGKeyCode,
                       _ flags: UInt = 0, repeating: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .init(rawValue: flags),
                         timestamp: 0, windowNumber: 0, context: nil, characters: "",
                         charactersIgnoringModifiers: "", isARepeat: repeating, keyCode: code)!
    }

    func testKeyNamesAndSupportedKeys() {
        XCTAssertEqual(KeyMap.title([0x3D, 0x28]), "右 Option + K")
        XCTAssertEqual(KeyMap.name(0x00), "A")
        XCTAssertEqual(KeyMap.name(0x24), "Enter")
        XCTAssertEqual(KeyMap.name(0x7A), "F1")
        XCTAssertEqual(KeyMap.name(0x5A), "F20")
        XCTAssertEqual(KeyMap.name(0x3F), "Fn")
        XCTAssertTrue([0x31, 0x33, 0x35, 0x7B].allSatisfy(KeyMap.isSupported))
        XCTAssertFalse([0x39, 0x48, 0x49, 0x4A, 0x7F, 0xFFFF].contains(where: KeyMap.isSupported))
        XCTAssertNil(KeyMap.modifier(0x28))
        XCTAssertEqual(KeyMap.sideMask(0x3F), 0)
    }

    func testLeftAndRightModifiersUseDistinctDeviceBits() {
        let pairs: [(CGKeyCode, CGKeyCode, CGEventFlags, UInt64, UInt64)] = [
            (0x3A, 0x3D, .maskAlternate, 0x20, 0x40),
            (0x3B, 0x3E, .maskControl, 0x01, 0x2000),
            (0x37, 0x36, .maskCommand, 0x08, 0x10),
            (0x38, 0x3C, .maskShift, 0x02, 0x04),
        ]
        for (left, right, flag, leftBit, rightBit) in pairs {
            XCTAssertEqual(KeyMap.modifier(left), flag)
            XCTAssertEqual(KeyMap.modifier(right), flag)
            XCTAssertEqual(KeyMap.sideMask(left), leftBit)
            XCTAssertEqual(KeyMap.sideMask(right), rightBit)
            XCTAssertTrue(KeyMap.isModifierDown(right, flags: flag))
            var recorder = ShortcutRecorder()
            let flags = UInt(flag.rawValue)
            XCTAssertNil(recorder.consume(event(.flagsChanged, left, flags | UInt(leftBit))))
            XCTAssertNil(recorder.consume(event(.flagsChanged, right, flags | UInt(leftBit | rightBit))))
            XCTAssertNil(recorder.consume(event(.flagsChanged, left, flags | UInt(rightBit))))
            XCTAssertEqual(recorder.held, [right])
            XCTAssertEqual(recorder.consume(event(.flagsChanged, right)), [left, right])
        }
    }

    func testSingleModifierAndFnWithoutSideBits() {
        var recorder = ShortcutRecorder()
        for (code, flag) in [(CGKeyCode(0x3D), NSEvent.ModifierFlags.option), (0x3F, .function)] {
            XCTAssertNil(recorder.consume(event(.flagsChanged, code, flag.rawValue)))
            XCTAssertEqual(recorder.held, [code])
            XCTAssertEqual(recorder.consume(event(.flagsChanged, code)), [code])
            XCTAssertTrue(recorder.held.isEmpty)
        }
    }

    func testRemovingOneSidePreservesItsPartnerAndUnrelatedModifiers() {
        let both = CGEventFlags(rawValue: 0x80060 | 0x20002)
        let left = KeyMap.removingModifier(0x3D, from: both)
        XCTAssertEqual(left.rawValue, 0x80020 | 0x20002)
        XCTAssertEqual(KeyMap.removingModifier(0x3A, from: left).rawValue, 0x20002)
        XCTAssertEqual(KeyMap.removingModifier(0x28, from: both), both)
        XCTAssertEqual(KeyMap.removingModifier(0x3F, from: [.maskSecondaryFn, .maskControl]), .maskControl)
        XCTAssertEqual(KeyMap.removingModifier(0x3D, from: .maskAlternate), [])
    }

    func testChordOnlyCommitsOnLastReleaseAndIgnoresRepeat() {
        var recorder = ShortcutRecorder()
        XCTAssertNil(recorder.consume(event(.keyUp, 0x28)))
        XCTAssertNil(recorder.consume(event(.flagsChanged, 0x3D, 0x80040)))
        XCTAssertNil(recorder.consume(event(.keyDown, 0x28, 0x80040)))
        XCTAssertNil(recorder.consume(event(.keyDown, 0x28, 0x80040, repeating: true)))
        XCTAssertNil(recorder.consume(event(.flagsChanged, 0x3D)))
        XCTAssertEqual(recorder.held, [0x28])
        XCTAssertEqual(recorder.consume(event(.keyUp, 0x28)), [0x3D, 0x28])
        XCTAssertNil(recorder.consume(event(.keyDown, 0x00)))
        XCTAssertEqual(recorder.consume(event(.keyUp, 0x00)), [0x00])
    }

    func testInvalidChordDiscardsEntireSequenceAndAllowsRetry() {
        var recorder = ShortcutRecorder()
        XCTAssertNil(recorder.consume(event(.flagsChanged, 0x3D, 0x80040)))
        XCTAssertNil(recorder.consume(event(.flagsChanged, 0x39, 0x90040)))
        XCTAssertNil(recorder.consume(event(.flagsChanged, 0x3D, 0x10000)))
        for code: CGKeyCode in [0x48, 0x00] {
            XCTAssertNil(recorder.consume(event(.keyDown, code)))
            XCTAssertNil(recorder.consume(event(.keyDown, 0x28)))
            XCTAssertNil(recorder.consume(event(.keyUp, code)))
            XCTAssertNil(recorder.consume(event(.keyUp, 0x28)))
        }
        XCTAssertTrue(recorder.held.isEmpty)
        XCTAssertNil(recorder.consume(event(.keyDown, 0x35)))
        XCTAssertEqual(recorder.consume(event(.keyUp, 0x35)), [0x35])
    }

    func testModifiersOnOrdinaryKeyWithoutFlagsChanged() {
        var recorder = ShortcutRecorder()
        for (mask, code) in [(UInt(0x20000), CGKeyCode(56)), (0x80040, 61)] {
            XCTAssertNil(recorder.consume(event(.keyDown, 40, mask)))
            XCTAssertEqual(recorder.consume(event(.keyUp, 40, mask)), [code, 40])
            XCTAssertTrue(recorder.held.isEmpty)
        }
    }
}
