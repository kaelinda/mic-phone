import XCTest
@testable import MicPhoneCore

final class KeySenderTests: XCTestCase {
    @MainActor
    func testChordStartsOnceAndReleasesInReverse() async throws {
        var events: [CGEvent] = []
        let sender = KeySender(permitted: { true }, physicalKey: { _ in false },
                               physicalFlags: { [] }, post: { event, _ in events.append(event) })
        try sender.press([61, 40])
        let tag = sender.tag
        XCTAssertEqual(sender.held, [61, 40])
        XCTAssertThrowsError(try sender.press([58]))
        XCTAssertEqual(events.count, 2)
        try sender.release()
        try sender.release()
        XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [61, 40, 40, 61])
        XCTAssertEqual(events.map(\.type), [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
        XCTAssertEqual(events.map { KeyMap.isModifierDown(61, flags: $0.flags) }, [true, true, true, false])
        XCTAssertTrue(events.allSatisfy { $0.getIntegerValueField(.eventSourceUserData) == tag })
        XCTAssertTrue(events.allSatisfy { $0.getIntegerValueField(.keyboardEventAutorepeat) == 0 })
        XCTAssertTrue(sender.held.isEmpty)
    }

    @MainActor
    func testFnAloneKeepsTheSecondaryFnFlagUntilOneRelease() async throws {
        var events: [CGEvent] = []
        let sender = KeySender(permitted: { true }, physicalKey: { _ in false },
                               physicalFlags: { [] }, post: { event, _ in events.append(event) })
        try sender.press([63])
        XCTAssertEqual(sender.held, [63])
        XCTAssertEqual(events.count, 1)
        try sender.release()
        try sender.release()
        XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [63, 63])
        XCTAssertEqual(events.map(\.type), [.flagsChanged, .flagsChanged])
        XCTAssertEqual(events.map { $0.flags.contains(.maskSecondaryFn) }, [true, false])
        XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventAutorepeat) }, [0, 0])
        XCTAssertTrue(sender.held.isEmpty)
    }

    @MainActor
    func testInputMethodUsesHIDForStandaloneFnRightControlAndRightCommand() async throws {
        var events: [(CGEvent, CGEventTapLocation)] = []
        let sender = KeySender(permitted: { true }, physicalKey: { _ in false }, physicalFlags: { [] },
                               post: { events.append(($0, $1)) })
        for code: CGKeyCode in [63, 62, 54] {
            try sender.press([code], forInputMethod: true)
            XCTAssertEqual(events.count, 1)
            XCTAssertTrue(KeyMap.isModifierDown(code, flags: events[0].0.flags))
            if code == 62 { XCTAssertEqual(events[0].0.flags.rawValue, 0x42000) }
            if code == 54 { XCTAssertEqual(events[0].0.flags.rawValue, 0x100010) }
            try sender.release()
            try sender.release()
            XCTAssertEqual(events.map { $0.1 }, [.cghidEventTap, .cghidEventTap])
            XCTAssertEqual(events.map { $0.0.type }, [.flagsChanged, .flagsChanged])
            XCTAssertEqual(events.map { $0.0.getIntegerValueField(.keyboardEventKeycode) }, [Int64(code), Int64(code)])
            XCTAssertFalse(KeyMap.isModifierDown(code, flags: events[1].0.flags))
            events.removeAll()
        }
        for codes: [CGKeyCode] in [[59], [55], [61], [54, 40], [62, 40], [63, 40]] {
            try sender.press(codes, forInputMethod: true)
            try sender.release()
        }
        try sender.press([63]) // Local receiver must still observe its own events.
        try sender.release()
        try sender.press([54])
        try sender.release()
        XCTAssertTrue(events.allSatisfy { $0.1 == .cgSessionEventTap })
    }

    @MainActor
    func testInputMethodReleaseRetryUsesOriginalTap() async throws {
        var allowed = true
        var taps: [CGEventTapLocation] = []
        let sender = KeySender(permitted: { allowed }, physicalKey: { _ in false }, physicalFlags: { [] },
                               post: { _, tap in taps.append(tap) })
        try sender.press([62], forInputMethod: true)
        allowed = false
        XCTAssertThrowsError(try sender.release())
        XCTAssertThrowsError(try sender.press([63]))
        allowed = true
        try sender.release()
        XCTAssertEqual(taps, [.cghidEventTap, .cghidEventTap])
        XCTAssertTrue(sender.held.isEmpty)
    }

    @MainActor
    func testPhysicalModifierSurvivesSyntheticRelease() async throws {
        let left = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | KeyMap.sideMask(58))
        var events: [CGEvent] = []
        let sender = KeySender(permitted: { true }, physicalKey: { $0 == 58 },
                               physicalFlags: { left }, post: { event, _ in events.append(event) })
        XCTAssertThrowsError(try sender.press([58]))
        XCTAssertTrue(events.isEmpty)
        try sender.press([61])
        try sender.release()
        XCTAssertEqual(events.last?.flags, left)
        XCTAssertTrue(KeyMap.isModifierDown(61, flags: events[0].flags))
    }

    @MainActor
    func testInvalidShortcutsCannotStart() async {
        let sender = KeySender(permitted: { true }, physicalKey: { _ in false },
                               physicalFlags: { [] }, post: { _, _ in XCTFail("unexpected event") })
        for codes: [CGKeyCode] in [[], [61, 61], [40, 61], [1000], [57]] {
            XCTAssertThrowsError(try sender.press(codes))
            XCTAssertTrue(sender.held.isEmpty)
        }
    }

    @MainActor
    func testLostPermissionKeepsReleasePendingUntilRetried() async throws {
        var enabled = false
        var types: [CGEventType] = []
        let sender = KeySender(permitted: { enabled }, physicalKey: { _ in false },
                               physicalFlags: { [] }, post: { event, _ in types.append(event.type) })
        XCTAssertThrowsError(try sender.press([40]))
        enabled = true
        try sender.press([40])
        enabled = false
        XCTAssertThrowsError(try sender.release())
        XCTAssertEqual(sender.held, [40])
        enabled = true
        try sender.release()
        XCTAssertEqual(types, [.keyDown, .keyUp])
        XCTAssertTrue(sender.held.isEmpty)
    }
}
