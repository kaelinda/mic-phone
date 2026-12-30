#if os(macOS)
import Foundation
import XCTest
@testable import MicPhoneLink

private let builtIn = InputDevice(uid: "test.builtin", name: "内置麦克风")
private let headset = InputDevice(uid: "test.headset", name: "耳机")
private let virtual = InputDevice(uid: "local.micphone.input", name: "Mic Phone")

@MainActor
private final class FakeInputs: InputHardware {
    enum Failure: Error { case unavailable }
    var devices = [builtIn, headset, virtual]
    var selected: InputDevice? = builtIn
    var writes: [String] = []
    var delayed = false
    var failWrite = false
    var failObserve = false
    var micPhoneInUse = false
    private var changed: (@MainActor (InputChange) -> Void)?

    func current() -> InputDevice? { selected }
    func device(uid: String) -> InputDevice? { devices.first { $0.uid == uid } }
    func builtInInput() -> InputDevice? { device(uid: builtIn.uid) }

    func select(uid: String) throws {
        writes.append(uid)
        guard !failWrite, let next = device(uid: uid) else { throw Failure.unavailable }
        if !delayed { selected = next }
    }

    func observe(_ change: @escaping @MainActor (InputChange) -> Void) throws {
        if failObserve { throw Failure.unavailable }
        changed = change
    }

    // HAL can notify after a write, repeat a notification, or report a manual change.
    func notify(_ device: InputDevice? = nil) {
        if let device { selected = device }
        changed?(.devices)
    }

    func setInUse(_ inUse: Bool) {
        micPhoneInUse = inUse
        changed?(.usage)
    }
}

final class InputRoutingTests: XCTestCase {
    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "InputRoutingTests." + UUID().uuidString
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    @MainActor
    func testOnlyStreamingSwitchesAndDisconnectRestoresOnce() async throws {
        let inputs = FakeInputs()
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        XCTAssertTrue(route.enabled)
        route.update(connected: true, streaming: false)
        inputs.notify(headset)
        XCTAssertEqual(route.currentName, headset.name)
        XCTAssertTrue(inputs.writes.isEmpty)

        route.update(connected: true, streaming: true)
        inputs.notify()
        inputs.notify()
        route.update(connected: true, streaming: true)
        XCTAssertEqual(route.currentName, virtual.name)
        route.update(connected: false, streaming: false)
        inputs.notify()
        route.update(connected: true, streaming: false)
        XCTAssertEqual(inputs.writes, [virtual.uid, headset.uid])
        XCTAssertEqual(route.currentName, headset.name)
        XCTAssertNil(route.restoreName)
        XCTAssertEqual(route.recovery, .restored(headset.name))
    }

    @MainActor
    func testOfflineWithPreselectedMicOffersBuiltInButWaitsForClick() throws {
        let inputs = FakeInputs()
        inputs.selected = virtual
        let defaults = try isolatedDefaults()
        let route = InputRouting(hardware: inputs, defaults: defaults)
        let target = try XCTUnwrap(route.recovery?.target)
        XCTAssertEqual(target.name, builtIn.name)
        XCTAssertFalse(target.isOriginal)
        route.enabled = false
        inputs.notify()
        route.update(connected: true, streaming: false)
        XCTAssertEqual(route.recovery?.target, target)
        XCTAssertTrue(inputs.writes.isEmpty)
        route.choose(target)
        XCTAssertEqual(inputs.writes, [builtIn.uid])
        XCTAssertEqual(route.recovery, .restored(builtIn.name))
        XCTAssertNil(defaults.data(forKey: "inputRecovery.v1"))
        inputs.notify(headset)
        XCTAssertNil(route.recovery)
    }

    @MainActor
    func testMissingOriginalOffersAlternativeAndRechecksTargetBeforeClick() throws {
        let inputs = FakeInputs()
        inputs.selected = headset
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        inputs.devices = [virtual]
        route.update(connected: false, streaming: false)
        XCTAssertEqual(route.recovery, .needsInput(nil))
        inputs.devices.append(builtIn)
        inputs.notify()
        let fallback = try XCTUnwrap(route.recovery?.target)
        XCTAssertFalse(fallback.isOriginal)
        inputs.devices.append(headset)
        route.choose(fallback) // The hardware changed before its notification arrived.
        let original = try XCTUnwrap(route.recovery?.target)
        XCTAssertEqual(original.name, headset.name)
        XCTAssertTrue(original.isOriginal)
        XCTAssertEqual(inputs.writes, [virtual.uid])
        route.choose(original)
        XCTAssertEqual(inputs.writes, [virtual.uid, headset.uid])
        XCTAssertEqual(route.recovery, .restored(headset.name))
    }

    @MainActor
    func testNoOfflineWarningOrStaleActionDuringHandshakeAndVoiceStandby() throws {
        let inputs = FakeInputs()
        inputs.selected = virtual
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        let stale = try XCTUnwrap(route.recovery?.target)
        route.update(connected: true, streaming: false, connecting: true)
        XCTAssertNil(route.recovery)
        route.choose(stale)
        route.update(connected: true, streaming: true)
        inputs.micPhoneInUse = true
        inputs.notify()
        XCTAssertNil(route.recovery)
        route.choose(stale)
        route.update(connected: false, streaming: false)
        XCTAssertNotNil(route.recovery?.target)
        inputs.selected = headset
        route.choose(stale)
        XCTAssertTrue(inputs.writes.isEmpty)
        XCTAssertEqual(inputs.selected, headset)
    }

    @MainActor
    func testFailedFallbackDoesNotReplaceTheSavedHeadsetOrClaimSuccess() throws {
        let inputs = FakeInputs()
        inputs.selected = headset
        let defaults = try isolatedDefaults()
        let route = InputRouting(hardware: inputs, defaults: defaults)
        route.update(connected: true, streaming: true)
        inputs.devices = [virtual, builtIn]
        route.update(connected: false, streaming: false)
        let target = try XCTUnwrap(route.recovery?.target)
        inputs.failWrite = true
        route.choose(target)
        let retry = try XCTUnwrap(route.recovery?.target)
        XCTAssertEqual(retry.name, target.name)
        XCTAssertTrue(retry.failed)
        XCTAssertEqual(route.restoreName, headset.name)
        XCTAssertNotNil(route.notice)
        inputs.devices.append(headset)
        let reopened = InputRouting(hardware: inputs, defaults: defaults)
        XCTAssertEqual(reopened.recovery?.target?.name, headset.name)
        XCTAssertEqual(inputs.writes, [virtual.uid, builtIn.uid])
    }

    @MainActor
    func testManualChangeClearsFailedFallbackWithoutASavedOriginal() throws {
        let inputs = FakeInputs()
        inputs.selected = virtual
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        inputs.failWrite = true
        route.choose(try XCTUnwrap(route.recovery?.target))
        XCTAssertTrue(route.recovery?.target?.failed == true)
        XCTAssertNotNil(route.notice)
        inputs.notify(headset)
        XCTAssertNil(route.recovery)
        XCTAssertNil(route.notice)
        XCTAssertEqual(inputs.writes, [builtIn.uid])
    }

    @MainActor
    func testActiveReaderAfterRestoreNeedsAnAppChangeOnly() async throws {
        let inputs = FakeInputs()
        inputs.selected = headset
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        inputs.setInUse(true)
        XCTAssertNil(route.recovery)
        route.update(connected: false, streaming: false)
        XCTAssertEqual(route.recovery, .restored(headset.name))
        try await eventually { route.recovery == .appUsingMicPhone }
        inputs.notify()
        XCTAssertNil(route.recovery?.target)
        inputs.setInUse(false)
        XCTAssertNil(route.recovery)
        XCTAssertEqual(inputs.writes, [virtual.uid, headset.uid])
    }

    @MainActor
    func testNoStaleReaderWarningWhenDeviceClosesOrAudioResumes() async throws {
        let inputs = FakeInputs()
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.enabled = false
        inputs.setInUse(true)
        inputs.setInUse(false)
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertNil(route.recovery)
        inputs.setInUse(true)
        try await eventually { route.recovery == .appUsingMicPhone }
        route.update(connected: true, streaming: true)
        XCTAssertNil(route.recovery)
        XCTAssertTrue(inputs.writes.isEmpty)
    }

    @MainActor
    func testSameNameDifferentDeviceClearsSuccessAndDoesNotInterfere() throws {
        let inputs = FakeInputs()
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        route.update(connected: false, streaming: false)
        XCTAssertEqual(route.recovery, .restored(builtIn.name))
        inputs.notify(InputDevice(uid: "other", name: builtIn.name))
        XCTAssertNil(route.recovery)
        XCTAssertEqual(inputs.writes, [virtual.uid, builtIn.uid])
    }

    @MainActor
    func testFallbackTimeoutKeepsOriginalAndAllowsRetry() async throws {
        let inputs = FakeInputs()
        inputs.selected = headset
        let defaults = try isolatedDefaults()
        let route = InputRouting(hardware: inputs, defaults: defaults)
        route.update(connected: true, streaming: true)
        inputs.devices = [builtIn, virtual]
        route.update(connected: false, streaming: false)
        let target = try XCTUnwrap(route.recovery?.target)
        inputs.delayed = true
        route.choose(target)
        XCTAssertNil(route.recovery)
        await route.finishPendingChanges()
        let retry = try XCTUnwrap(route.recovery?.target)
        XCTAssertTrue(retry.failed)
        XCTAssertEqual(route.restoreName, headset.name)
        inputs.delayed = false
        route.choose(retry)
        XCTAssertEqual(route.recovery, .restored(builtIn.name))
        XCTAssertNil(route.restoreName)
        XCTAssertNil(defaults.data(forKey: "inputRecovery.v1"))
        XCTAssertEqual(inputs.writes, [virtual.uid, builtIn.uid, builtIn.uid])
    }

    @MainActor
    func testRecoveryWaitsForReadbackAndDoesNotFightAnotherSelection() throws {
        let inputs = FakeInputs()
        inputs.selected = virtual
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        let target = try XCTUnwrap(route.recovery?.target)
        inputs.delayed = true
        route.choose(target)
        route.choose(target)
        XCTAssertTrue(route.isChanging)
        XCTAssertNil(route.recovery)
        inputs.notify(headset)
        XCTAssertFalse(route.isChanging)
        XCTAssertNil(route.recovery)
        XCTAssertEqual(inputs.writes, [builtIn.uid])
        XCTAssertEqual(inputs.selected, headset)
    }

    @MainActor
    func testAlreadySelectedVirtualInputIsNeverOwned() async throws {
        let inputs = FakeInputs()
        inputs.selected = virtual
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        route.update(connected: true, streaming: false)
        XCTAssertTrue(inputs.writes.isEmpty)
        XCTAssertNil(route.restoreName)
    }

    @MainActor
    func testRoutingWithOnlyVirtualInputDoesNotInventARestoreTarget() async throws {
        let inputs = FakeInputs()
        inputs.selected = nil
        inputs.devices = [virtual]
        let defaults = try isolatedDefaults()
        let route = InputRouting(hardware: inputs, defaults: defaults)
        XCTAssertFalse(route.currentIsMicPhone)
        route.update(connected: true, streaming: true)
        XCTAssertTrue(route.currentIsMicPhone)
        XCTAssertFalse(route.isRetrying)
        XCTAssertNil(route.notice)
        route.update(connected: false, streaming: false)
        XCTAssertEqual(inputs.writes, [virtual.uid])
        XCTAssertNil(route.restoreName)
        XCTAssertNil(InputRouting(hardware: inputs, defaults: defaults).restoreName)
    }

    @MainActor
    func testRoutingManualRecoveryDoesNotBlockAStartWithoutAnotherInput() async throws {
        let inputs = FakeInputs()
        let defaults = try isolatedDefaults()
        let first = InputRouting(hardware: inputs, defaults: defaults)
        first.update(connected: true, streaming: true)
        inputs.selected = nil
        inputs.devices = [virtual]
        let reopened = InputRouting(hardware: inputs, defaults: defaults)
        reopened.update(connected: true, streaming: true)
        XCTAssertTrue(reopened.currentIsMicPhone)
        inputs.devices.append(builtIn)
        inputs.notify()
        reopened.update(connected: false, streaming: false)
        XCTAssertEqual(inputs.writes, [virtual.uid, virtual.uid])
        XCTAssertTrue(reopened.canRestore)
        XCTAssertEqual(reopened.restoreName, builtIn.name)
    }

    @MainActor
    func testRoutingStatusUsesUIDAndRetriesLossOfPreselectedMicWithoutOwningIt() async throws {
        let inputs = FakeInputs()
        inputs.selected = InputDevice(uid: "different", name: virtual.name)
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        XCTAssertFalse(route.currentIsMicPhone)
        inputs.notify(virtual)
        route.update(connected: true, streaming: true)
        inputs.selected = nil
        inputs.notify()
        XCTAssertTrue(route.isRetrying)
        await route.finishPendingChanges()
        XCTAssertTrue(route.currentIsMicPhone)
        route.update(connected: false, streaming: false)
        XCTAssertEqual(inputs.writes, [virtual.uid])
        XCTAssertNil(route.restoreName)
    }

    @MainActor
    func testRoutingRetriesWhenInputDisappearsAndVirtualDeviceArrivesLate() async throws {
        let inputs = FakeInputs()
        inputs.devices = [builtIn]
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        XCTAssertTrue(route.isRetrying)
        XCTAssertTrue(inputs.writes.isEmpty)
        inputs.selected = nil
        inputs.devices = [virtual]
        inputs.notify()
        await route.finishPendingChanges()
        XCTAssertTrue(route.currentIsMicPhone)
        XCTAssertFalse(route.isRetrying)
        route.update(connected: true, streaming: false)
        XCTAssertEqual(inputs.writes, [virtual.uid])
        XCTAssertNil(route.restoreName)
    }

    @MainActor
    func testRoutingRetryAfterFailedWriteKeepsOriginal() async throws {
        let inputs = FakeInputs()
        inputs.failWrite = true
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        XCTAssertTrue(route.isRetrying)
        inputs.failWrite = false
        inputs.selected = nil
        inputs.notify()
        inputs.notify(builtIn)
        await route.finishPendingChanges()
        XCTAssertTrue(route.currentIsMicPhone)
        XCTAssertFalse(route.isRetrying)
        XCTAssertNil(route.notice)
        route.update(connected: false, streaming: false)
        XCTAssertEqual(inputs.writes, [virtual.uid, virtual.uid, builtIn.uid])
    }

    @MainActor
    func testRoutingRetryFromNoDefaultPreservesNewlySelectedDevice() async throws {
        let inputs = FakeInputs()
        inputs.selected = nil
        inputs.failWrite = true
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        XCTAssertTrue(route.isRetrying)
        inputs.failWrite = false
        inputs.notify(headset)
        await route.finishPendingChanges()
        XCTAssertFalse(route.isRetrying)
        XCTAssertEqual(route.currentName, headset.name)
        route.update(connected: true, streaming: false)
        route.update(connected: true, streaming: true)
        XCTAssertEqual(inputs.writes, [virtual.uid])
    }

    @MainActor
    func testRoutingRetryAfterUnconfirmedWriteChecksOriginalAgain() async throws {
        let inputs = FakeInputs()
        inputs.delayed = true
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        inputs.delayed = false
        await route.finishPendingChanges()
        XCTAssertTrue(route.currentIsMicPhone)
        XCTAssertFalse(route.isChanging)
        XCTAssertFalse(route.isRetrying)
        route.update(connected: false, streaming: false)
        XCTAssertEqual(inputs.writes, [virtual.uid, virtual.uid, builtIn.uid])
    }

    @MainActor
    func testRoutingRetryRecoversLostDefaultWhileStreamingAndRestoresOriginal() async throws {
        let inputs = FakeInputs()
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        inputs.selected = nil
        inputs.notify()
        XCTAssertFalse(route.currentIsMicPhone)
        XCTAssertTrue(route.isRetrying)
        await route.finishPendingChanges()
        XCTAssertTrue(route.currentIsMicPhone)
        route.update(connected: true, streaming: false)
        XCTAssertEqual(inputs.writes, [virtual.uid, virtual.uid, builtIn.uid])
    }

    @MainActor
    func testRoutingRetryRespectsManualChoiceEvenWithoutNotification() async throws {
        for notify in [true, false] {
            let inputs = FakeInputs()
            inputs.failWrite = true
            let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
            route.update(connected: true, streaming: true)
            inputs.failWrite = false
            inputs.selected = headset
            if notify { inputs.notify() }
            await route.finishPendingChanges()
            XCTAssertFalse(route.isRetrying)
            XCTAssertEqual(route.currentName, headset.name)
            route.update(connected: true, streaming: false)
            route.update(connected: true, streaming: true)
            XCTAssertEqual(inputs.writes, [virtual.uid])
            XCTAssertEqual(inputs.selected, headset)
        }
    }

    @MainActor
    func testRoutingRetryStopsOnDisableStopAndDisconnect() async throws {
        for action in ["disable", "stop", "disconnect"] {
            let inputs = FakeInputs()
            inputs.failWrite = true
            let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
            route.update(connected: true, streaming: true)
            XCTAssertTrue(route.isRetrying)
            inputs.failWrite = false
            if action == "disable" { route.enabled = false }
            else { route.update(connected: action == "stop", streaming: false) }
            XCTAssertFalse(route.isRetrying)
            await route.finishPendingChanges()
            XCTAssertEqual(inputs.writes, [virtual.uid])
            XCTAssertEqual(inputs.selected, builtIn)
        }
    }

    @MainActor
    func testRoutingRetryIsBoundedEvenWithRepeatedNotifications() async throws {
        let inputs = FakeInputs()
        inputs.failWrite = true
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        for _ in 0..<10 { inputs.notify() }
        await route.finishPendingChanges()
        inputs.notify()
        XCTAssertEqual(inputs.writes, Array(repeating: virtual.uid, count: 5))
        XCTAssertFalse(route.isRetrying)
        XCTAssertFalse(route.currentIsMicPhone)
        XCTAssertNotNil(route.notice)
    }

    @MainActor
    func testToggleDuringCaptureRestoresAndPreferenceSurvivesRelaunch() async throws {
        let defaults = try isolatedDefaults()
        let inputs = FakeInputs()
        let route = InputRouting(hardware: inputs, defaults: defaults)
        route.update(connected: true, streaming: true)
        inputs.notify()
        route.enabled = false
        inputs.notify()
        XCTAssertEqual(inputs.writes, [virtual.uid, builtIn.uid])

        let reopened = InputRouting(hardware: inputs, defaults: defaults)
        XCTAssertFalse(reopened.enabled)
        reopened.update(connected: true, streaming: true)
        XCTAssertEqual(inputs.writes.count, 2)
        reopened.enabled = true
        inputs.notify()
        reopened.update(connected: true, streaming: false)
        inputs.notify()
        XCTAssertEqual(inputs.writes, [virtual.uid, builtIn.uid, virtual.uid, builtIn.uid])
    }

    @MainActor
    func testManualChangeOverridesEvenAfterSwitchingBackUntilDisconnect() async throws {
        let inputs = FakeInputs()
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        inputs.notify()
        inputs.notify(headset)
        XCTAssertEqual(route.currentName, headset.name)
        route.update(connected: true, streaming: false)
        route.update(connected: true, streaming: true)
        XCTAssertEqual(inputs.writes, [virtual.uid])
        inputs.notify(virtual)
        route.update(connected: true, streaming: false)
        XCTAssertEqual(inputs.writes, [virtual.uid])
        XCTAssertNil(route.restoreName)

        route.update(connected: false, streaming: false)
        inputs.notify(headset)
        route.update(connected: true, streaming: true)
        inputs.notify()
        route.update(connected: false, streaming: false)
        XCTAssertEqual(inputs.writes, [virtual.uid, virtual.uid, headset.uid])
    }

    @MainActor
    func testStopChecksCurrentInputEvenBeforeManualChangeNotification() async throws {
        let inputs = FakeInputs()
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        inputs.notify()
        inputs.selected = headset
        route.update(connected: true, streaming: false)
        inputs.notify()
        XCTAssertEqual(inputs.writes, [virtual.uid])
        XCTAssertEqual(route.currentName, headset.name)
    }

    @MainActor
    func testRemovedOriginalCanOnlyBeRestoredExplicitlyByUID() async throws {
        let inputs = FakeInputs()
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        inputs.notify()
        inputs.devices = [virtual, InputDevice(uid: "lookalike", name: builtIn.name)]
        inputs.notify()
        route.update(connected: true, streaming: false)
        XCTAssertNotNil(route.notice)
        XCTAssertEqual(route.restoreName, builtIn.name)
        XCTAssertFalse(route.canRestore)
        inputs.devices.append(builtIn)
        inputs.notify()
        XCTAssertTrue(route.canRestore)
        XCTAssertEqual(inputs.writes, [virtual.uid])
        route.restore()
        inputs.notify()
        XCTAssertEqual(inputs.writes, [virtual.uid, builtIn.uid])
        XCTAssertNil(route.restoreName)
    }

    @MainActor
    func testDelayedSwitchAfterStopIsUndoneOnlyWhenConfirmed() async throws {
        let inputs = FakeInputs()
        inputs.delayed = true
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        route.update(connected: false, streaming: false)
        inputs.notify()
        XCTAssertEqual(inputs.writes, [virtual.uid])
        XCTAssertEqual(route.currentName, builtIn.name)
        inputs.notify(virtual)
        inputs.notify()
        XCTAssertEqual(inputs.writes, [virtual.uid, builtIn.uid])
        inputs.notify(builtIn)
        XCTAssertEqual(route.currentName, builtIn.name)
        XCTAssertNil(route.restoreName)
    }

    @MainActor
    func testFailedSwitchDoesNotOwnLaterManualSelection() async throws {
        let inputs = FakeInputs()
        inputs.failWrite = true
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        XCTAssertNotNil(route.notice)
        XCTAssertEqual(route.currentName, builtIn.name)
        inputs.failWrite = false
        inputs.notify(virtual)
        route.update(connected: false, streaming: false)
        XCTAssertEqual(inputs.writes, [virtual.uid])
    }

    @MainActor
    func testFailedRestoreCanBeRetriedWithoutChangingTheOriginal() async throws {
        let inputs = FakeInputs()
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        inputs.failWrite = true
        route.update(connected: true, streaming: false)
        XCTAssertNotNil(route.notice)
        XCTAssertEqual(route.currentName, virtual.name)
        XCTAssertEqual(route.restoreName, builtIn.name)
        XCTAssertTrue(route.canRestore)
        XCTAssertEqual(route.recovery?.target?.failed, true)
        inputs.failWrite = false
        route.restore()
        XCTAssertEqual(inputs.writes, [virtual.uid, builtIn.uid, builtIn.uid])
        XCTAssertNil(route.restoreName)
    }

    @MainActor
    func testNewStreamWaitsForPendingRestore() async throws {
        let inputs = FakeInputs()
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        inputs.delayed = true
        route.update(connected: true, streaming: false)
        route.update(connected: true, streaming: true)
        XCTAssertEqual(inputs.writes, [virtual.uid, builtIn.uid])
        inputs.delayed = false
        inputs.notify(builtIn)
        XCTAssertEqual(route.currentName, virtual.name)
        route.update(connected: false, streaming: false)
        XCTAssertEqual(inputs.writes, [virtual.uid, builtIn.uid, virtual.uid, builtIn.uid])
    }

    @MainActor
    func testMissingListenerPreventsAutomaticWrites() async throws {
        let inputs = FakeInputs()
        inputs.failObserve = true
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        XCTAssertTrue(inputs.writes.isEmpty)
        XCTAssertNotNil(route.notice)
    }

    @MainActor
    func testRecoveryRecordAfterCrashOffersButNeverPerformsAutomaticRestore() async throws {
        let defaults = try isolatedDefaults()
        let inputs = FakeInputs()
        let route = InputRouting(hardware: inputs, defaults: defaults)
        route.update(connected: true, streaming: true)
        inputs.notify()
        let reopened = InputRouting(hardware: inputs, defaults: defaults)
        reopened.update(connected: true, streaming: false)
        XCTAssertEqual(inputs.writes, [virtual.uid])
        XCTAssertEqual(reopened.currentName, virtual.name)
        XCTAssertEqual(reopened.restoreName, builtIn.name)
        XCTAssertTrue(reopened.canRestore)
        reopened.restore()
        inputs.notify()
        XCTAssertEqual(inputs.writes, [virtual.uid, builtIn.uid])
        let clean = InputRouting(hardware: inputs, defaults: defaults)
        XCTAssertNil(clean.restoreName)
    }

    @MainActor
    func testTimeoutPreservesManualRecoveryForUnconfirmedSwitch() async throws {
        let inputs = FakeInputs()
        inputs.delayed = true
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        route.update(connected: false, streaming: false)
        await route.finishPendingChanges()
        XCTAssertFalse(route.isChanging)
        XCTAssertNotNil(route.notice)
        route.refresh()
        inputs.notify(virtual)
        XCTAssertTrue(route.canRestore)
        XCTAssertEqual(route.restoreName, builtIn.name)
        XCTAssertEqual(inputs.writes, [virtual.uid])
        inputs.delayed = false
        route.restore()
        XCTAssertEqual(inputs.selected, builtIn)
        XCTAssertNil(route.restoreName)
    }

    @MainActor
    func testLateRestoreConfirmationDoesNotDisableNextStart() async throws {
        let inputs = FakeInputs()
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.update(connected: true, streaming: true)
        inputs.delayed = true
        route.update(connected: true, streaming: false)
        await route.finishPendingChanges()
        XCTAssertTrue(route.canRestore)
        inputs.notify(builtIn)
        XCTAssertNil(route.restoreName)
        XCTAssertNil(route.notice)
        inputs.delayed = false
        route.update(connected: true, streaming: true)
        XCTAssertEqual(inputs.selected, virtual)
    }

    @MainActor
    func testSkydiveOnlySendsSelectedTapsWithoutInterruptingWirelessAudio() async throws {
        let defaults = try isolatedDefaults()
        let f = try RemoteFixture(presetDefaults: defaults)
        defer { f.stop() }
        let inputs = FakeInputs()
        let route = InputRouting(hardware: inputs, defaults: defaults)
        route.follow(f.mac)
        var frames = 0
        f.mac.configureAudio(available: { true }) {
            AudioOutput(push: { _ in frames += 1 }, healthy: { true }, stop: {})
        }
        var targeted: [[UInt16]] = []
        f.mac.pressInSkydive = { targeted.append($0) }
        try await f.pair()
        XCTAssertFalse(f.phone.skydiveEnabled)
        let original = f.phone.buttons
        f.mac.setSkydiveEnabled(true)
        try await eventually { f.phone.skydiveEnabled }
        XCTAssertEqual(f.phone.buttons, original)
        XCTAssertFalse(f.phone.canControlSkydive(.open))
        XCTAssertFalse(f.phone.canControlSkydive(.voice))
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        f.phone.controlSkydive(.open)
        XCTAssertNil(f.phone.pendingID)
        f.phone.sendAudio(Data(count: 960))
        try await eventually { f.phone.canControlSkydive(.open) }
        let trial = try XCTUnwrap(f.mac.trial?.id)
        f.phone.begin("main")
        f.phone.tap("enter")
        f.phone.controlSkydive(.open)
        f.phone.controlSkydive(.open) // already awaiting an acknowledgement
        try await eventually { f.phone.pendingID == nil }
        XCTAssertEqual(f.keys.pressed, [[59, 49]])
        for action in [SkydiveAction.voice, .stop] {
            f.phone.controlSkydive(action)
            try await eventually { f.phone.pendingID == nil }
            XCTAssertEqual(f.phone.feedback?.kind, .released)
            XCTAssertNil(f.mac.activeID)
            XCTAssertEqual(f.mac.trial?.id, trial)
        }
        XCTAssertEqual(targeted, [[55, 2], [53], [53]])
        XCTAssertEqual(f.keys.releasedAt.count, 4)
        guard f.keys.releasedAt.count == 4 else { return }
        XCTAssertLessThan(f.keys.releasedAt[3] - f.keys.releasedAt[2], 1)
        f.phone.sendAudio(Data(count: 960))
        try await eventually { frames == 2 }
        XCTAssertEqual(f.mac.audioState, .streaming)
        XCTAssertEqual(inputs.writes, [virtual.uid])
        f.phone.stopAudio()
        try await eventually { inputs.selected == builtIn }
        XCTAssertFalse(f.phone.canControlSkydive(.voice))
        XCTAssertTrue(f.phone.canControlSkydive(.stop))
        XCTAssertEqual(targeted.count, 3)
        XCTAssertTrue(try RemoteFixture(presetDefaults: defaults).mac.skydiveEnabled)
        f.mac.setSkydiveEnabled(false)
        try await eventually { !f.phone.skydiveEnabled }
        XCTAssertFalse(f.phone.canControlSkydive(.stop))
        XCTAssertFalse(try RemoteFixture(presetDefaults: defaults).mac.skydiveEnabled)
    }

    @MainActor
    func testSkydiveRespectsInputPermissionForegroundAndTarget() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let inputs = FakeInputs()
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.enabled = false
        route.follow(f.mac)
        f.mac.setSkydiveEnabled(true)
        f.mac.configureAudio(available: { true }) {
            AudioOutput(push: { _ in }, healthy: { true }, stop: {})
        }
        try await f.pair()
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        f.phone.sendAudio(Data(count: 960))
        try await eventually { f.phone.macReception == .silent }
        XCTAssertFalse(f.phone.canControlSkydive(.open))
        f.phone.controlSkydive(.stop) // no Skydive target, never post Esc globally
        try await eventually { f.phone.feedback?.kind == .error }
        XCTAssertTrue(f.keys.pressed.isEmpty)
        f.mac.updatePermission(false)
        try await eventually { !f.phone.canPost }
        XCTAssertFalse(f.phone.canControlSkydive(.stop))
        f.mac.updatePermission(true)
        try await eventually { f.phone.canPost }
        f.phone.resignActive()
        XCTAssertFalse(f.phone.canControlSkydive(.stop))
        XCTAssertEqual(f.mac.audioState, .streaming)
        f.phone.activate()
        f.phone.stopAudio()
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady }
        XCTAssertFalse(f.phone.canControlSkydive(.stop))
        XCTAssertTrue(f.keys.pressed.isEmpty)
    }

    @MainActor
    func testRealRemoteEventsWaitForFirstPCMAndRecoverOnAudioFailure() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        var healthy = true
        f.mac.configureAudio(available: { true }) {
            AudioOutput(push: { _ in }, healthy: { healthy }, stop: {})
        }
        let inputs = FakeInputs()
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.follow(f.mac)
        try await f.pair()
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        XCTAssertTrue(inputs.writes.isEmpty)
        f.phone.sendAudio(Data(count: 960))
        try await eventually { inputs.selected == virtual }
        healthy = false
        try await eventually { f.phone.audioState == .idle && inputs.selected == builtIn }
        XCTAssertTrue(f.mac.connected)
        XCTAssertEqual(inputs.writes, [virtual.uid, builtIn.uid])
    }

    @MainActor
    private func prepareVoice(_ f: RemoteFixture, _ inputs: FakeInputs) async throws -> InputRouting {
        f.mac.configureAudio(available: { true }) {
            AudioOutput(push: { _ in }, healthy: { true }, stop: {})
        }
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.follow(f.mac)
        try await f.pair()
        XCTAssertTrue(inputs.writes.isEmpty)
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady }
        // Voice mode must select the input before the first key or audio packet.
        XCTAssertTrue(f.mac.voiceMode)
        XCTAssertEqual(f.mac.audioState, .streaming)
        XCTAssertEqual(inputs.writes, [virtual.uid])
        XCTAssertTrue(f.keys.pressed.isEmpty)
        return route
    }

    @MainActor
    func testVoiceKeepsInputAcrossPhrasesAndCancelUntilKeyboardMode() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let inputs = FakeInputs()
        inputs.selected = headset
        let route = try await prepareVoice(f, inputs)
        for phrase in 1...3 {
            f.phone.begin("main")
            try await eventually { f.phone.confirmedID == "main" }
            f.phone.sendAudio(Data(count: 960))
            if phrase == 2 { f.phone.cancel() }
            else { f.phone.end("main") }
            try await eventually { f.keys.releasedAt.count == phrase && f.phone.pendingID == nil }
            XCTAssertTrue(f.phone.voiceReady)
            XCTAssertNil(route.recovery)
            XCTAssertEqual(inputs.writes, [virtual.uid])
            XCTAssertEqual(route.currentName, virtual.name)
        }
        f.phone.stopAudio()
        try await eventually { f.mac.audioState == .idle }
        XCTAssertFalse(f.mac.voiceMode)
        XCTAssertEqual(route.currentName, headset.name)
        f.phone.tap("enter")
        try await eventually { f.keys.releasedAt.count == 4 }
        XCTAssertEqual(inputs.writes, [virtual.uid, headset.uid])
    }

    @MainActor
    func testLeavingVoiceWhileHeldReleasesKeyAndRestoresOriginalInput() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let inputs = FakeInputs()
        let route = try await prepareVoice(f, inputs)
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        f.phone.deactivate()
        try await eventually { !f.mac.connected && f.keys.releasedAt.count == 1 }
        XCTAssertEqual(inputs.writes, [virtual.uid, builtIn.uid])
        XCTAssertEqual(route.currentName, builtIn.name)
        XCTAssertEqual(route.recovery, .restored(builtIn.name))
    }

    @MainActor
    func testPhoneDeactivationWithUnpluggedHeadsetOffersRecoveryWithoutSwitching() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let inputs = FakeInputs()
        inputs.selected = headset
        let route = try await prepareVoice(f, inputs)
        inputs.devices = [builtIn, virtual]
        inputs.notify()
        f.phone.deactivate()
        try await eventually { !f.mac.connected && route.recovery?.target != nil }
        XCTAssertEqual(inputs.writes, [virtual.uid])
        let target = try XCTUnwrap(route.recovery?.target)
        XCTAssertFalse(target.isOriginal)
        route.choose(target)
        XCTAssertEqual(inputs.writes, [virtual.uid, builtIn.uid])
        XCTAssertEqual(route.recovery, .restored(builtIn.name))
    }

    @MainActor
    func testVoiceRespectsManualInputOnReentryAndMacExit() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let inputs = FakeInputs()
        let route = try await prepareVoice(f, inputs)
        inputs.notify(headset)
        f.phone.stopAudio()
        try await eventually { f.mac.audioState == .idle }
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady }
        f.mac.stop()
        XCTAssertEqual(inputs.writes, [virtual.uid])
        XCTAssertEqual(route.currentName, headset.name)
        XCTAssertNil(route.restoreName)
    }

    @MainActor
    func testDeviceArrivalAndRemovalWhileHoldingAreReportedToPhone() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let inputs = FakeInputs()
        inputs.devices = [builtIn, headset]
        let route = try InputRouting(hardware: inputs, defaults: isolatedDefaults())
        route.follow(f.mac)
        f.mac.configureAudio(available: { inputs.device(uid: virtual.uid) != nil }) {
            AudioOutput(push: { _ in }, healthy: { true }, stop: {})
        }
        try await f.pair()
        XCTAssertFalse(f.phone.audioAvailable)
        XCTAssertEqual(f.phone.macInput?.name, builtIn.name)
        inputs.devices.append(virtual)
        inputs.notify()
        try await eventually { f.phone.audioAvailable }
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady && f.phone.macInput?.isMicPhone == true }
        XCTAssertEqual(f.phone.macInput?.name, virtual.name)
        XCTAssertEqual(f.phone.macInput?.automatic, true)
        f.phone.begin("main")
        f.phone.sendAudio(Data(repeating: 0x20, count: AudioFrame.sampleBytes))
        try await eventually { f.phone.confirmedID == "main" && f.phone.macReception == .signal }
        inputs.notify(headset)
        try await eventually { f.phone.macInput?.name == headset.name }
        XCTAssertEqual(f.phone.macInput?.isMicPhone, false)
        XCTAssertTrue(f.keys.releasedAt.isEmpty)
        inputs.devices.removeAll { $0 == virtual }
        inputs.notify()
        try await eventually { !f.phone.audioAvailable && f.phone.audioState == .idle && f.phone.activeID == nil }
        XCTAssertEqual(f.keys.releasedAt.count, 1)
        XCTAssertEqual(f.phone.macReception, .waiting)
        XCTAssertEqual(inputs.selected, headset)
        XCTAssertTrue(f.phone.connected)
        f.mac.disconnect()
        try await eventually { !f.phone.connected }
        XCTAssertNil(f.phone.macInput)
    }
}
#endif
