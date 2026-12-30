import XCTest
@testable import MicPhoneCore

final class ReleaseVerificationTests: XCTestCase {
    @MainActor
    private final class Keyboard {
        var hardware: Set<CGKeyCode> = []
        var own: Set<CGKeyCode> = []
        var sessionOnly: Set<CGKeyCode> = []
        var dropUps = 0
        var permitted = true
        var events: [(code: CGKeyCode, down: Bool, tag: Int64, tap: CGEventTapLocation, flags: CGEventFlags)] = []
        var reports: [(text: String, failed: Bool)] = []

        func makeSender() -> KeySender {
            let sender = KeySender(permitted: { self.permitted }, physicalKey: { self.hardware.contains($0) },
                                   physicalFlags: {
                self.hardware.reduce(into: CGEventFlags()) { flags, code in
                    flags.insert(KeyMap.modifier(code) ?? [])
                    flags.insert(CGEventFlags(rawValue: KeyMap.sideMask(code)))
                }
            }, post: { event, tap in
                let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
                let down = EventDecoder.isDown(type: event.type, code: code, flags: event.flags)!
                self.events.append((code, down, event.getIntegerValueField(.eventSourceUserData), tap, event.flags))
                if down { self.own.insert(code) }
                else if self.dropUps > 0 { self.dropUps -= 1 }
                else { self.own.remove(code) }
            })
            sender.readState = { state, code in
                if state == .combinedSessionState {
                    return self.own.contains(code) || self.hardware.contains(code) || self.sessionOnly.contains(code)
                }
                return self.own.contains(code)
            }
            sender.onVerification = { self.reports.append(($0, $1 == .failed)) }
            return sender
        }
    }

    @MainActor
    func testLostModifierUpIsRepairedOnceOnOriginalRoute() async throws {
        for code: CGKeyCode in [54, 62, 63] {
            let keyboard = Keyboard()
            let sender = keyboard.makeSender()
            try sender.press([code], forInputMethod: true)
            keyboard.dropUps = 1
            try sender.release()
            XCTAssertEqual(keyboard.events.count, 2, "松手立即发送")
            XCTAssertTrue(keyboard.own.contains(code))
            try await Task.sleep(for: .milliseconds(380))
            XCTAssertTrue(keyboard.own.isEmpty, "模拟的松键事件丢失后仍为按住")
            XCTAssertEqual(keyboard.events.map(\.down), [true, false, false])
            XCTAssertTrue(keyboard.events.allSatisfy { $0.tap == .cghidEventTap && $0.tag == sender.tag })
            XCTAssertEqual(keyboard.reports.last?.failed, false)
            XCTAssertTrue(keyboard.reports.contains { $0.text.contains("补发") })
        }
    }

    @MainActor
    func testSwitchToAnotherKeyDoesNotLeaveTheFirstOneHeld() async throws {
        let keyboard = Keyboard()
        let sender = keyboard.makeSender()
        try sender.press([63], forInputMethod: true)
        let first = sender.tag
        keyboard.dropUps = 1
        try sender.release()
        try sender.press([36])
        XCTAssertEqual(keyboard.own, [36])
        XCTAssertEqual(keyboard.events.map(\.code), [63, 63, 63, 36])
        XCTAssertEqual(keyboard.events[2].tag, first)
        XCTAssertEqual(keyboard.events[2].tap, .cghidEventTap)
        try sender.release()
        try await Task.sleep(for: .milliseconds(310))
        XCTAssertTrue(keyboard.own.isEmpty)
        XCTAssertEqual(keyboard.events.count, 5)
    }

    @MainActor
    func testNewHoldCannotBeEndedByAnOldCheck() async throws {
        let keyboard = Keyboard()
        let sender = keyboard.makeSender()
        try sender.press([63], forInputMethod: true)
        keyboard.dropUps = 1
        try sender.release()
        try sender.press([63], forInputMethod: true)
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertEqual(keyboard.events.map(\.down), [true, false, true])
        XCTAssertEqual(sender.held, [63])
        XCTAssertEqual(keyboard.own, [63])
        try sender.release()
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertTrue(keyboard.own.isEmpty)
        XCTAssertEqual(keyboard.events.count, 4)
        XCTAssertEqual(keyboard.reports.last?.failed, false)
    }

    @MainActor
    func testOtherSourcesAndLostPermissionCannotCauseForcedRelease() async throws {
        let keyboards = (0..<4).map { _ in Keyboard() }
        let senders = keyboards.map { $0.makeSender() }
        for (i, sender) in senders.enumerated() {
            try sender.press([54], forInputMethod: true)
            if i != 1 { keyboards[i].dropUps = 1 }
            try sender.release()
        }
        keyboards[0].hardware.insert(54)
        keyboards[1].sessionOnly.insert(54)
        keyboards[2].permitted = false
        senders[3].cancelVerification()
        try await Task.sleep(for: .milliseconds(380))
        for (i, keyboard) in keyboards.enumerated() {
            XCTAssertEqual(keyboard.events.map(\.down), [true, false])
            if i < 3 { XCTAssertEqual(keyboard.reports.last?.failed, true) }
        }
        XCTAssertTrue(keyboards[0].reports.last?.text.contains("实体") == true)
        XCTAssertTrue(keyboards[1].reports.last?.text.contains("会话") == true)
        XCTAssertTrue(keyboards[2].reports.last?.text.contains("授权") == true)
        XCTAssertTrue(keyboards[3].reports.isEmpty)
        XCTAssertThrowsError(try senders[0].press([54])) { XCTAssertEqual($0 as? KeyFailure, .physical(54)) }
    }

    @MainActor
    func testOnlyStuckChordMemberIsRetriedAndOtherSideIsPreserved() async throws {
        let keyboard = Keyboard()
        let sender = keyboard.makeSender()
        keyboard.hardware.insert(58)
        keyboard.dropUps = 1
        try sender.press([61, 40], forInputMethod: true)
        try sender.release()
        try await Task.sleep(for: .milliseconds(380))
        XCTAssertEqual(keyboard.events.map(\.code), [61, 40, 40, 61, 40])
        XCTAssertTrue(keyboard.events.allSatisfy { $0.tap == .cgSessionEventTap })
        let flags = try XCTUnwrap(keyboard.events.last?.flags)
        XCTAssertTrue(KeyMap.isModifierDown(58, flags: flags))
        XCTAssertFalse(KeyMap.isModifierDown(61, flags: flags))
        XCTAssertTrue(keyboard.own.isEmpty)
    }

    @MainActor
    func testRetryIsBoundedAndReportsFailureWhenUpIsLostTwice() async throws {
        let keyboard = Keyboard()
        let sender = keyboard.makeSender()
        keyboard.dropUps = 2
        try sender.press([62], forInputMethod: true)
        try sender.release()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(keyboard.events.map(\.down), [true, false, false])
        XCTAssertTrue(keyboard.own.contains(62))
        XCTAssertEqual(keyboard.reports.last?.failed, true)
    }
}
