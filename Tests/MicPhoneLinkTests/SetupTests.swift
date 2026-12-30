#if os(macOS)
import Network
import XCTest
import dnssd
@testable import MicPhoneLink

final class SetupTests: XCTestCase {
    func testModesOnlyRequireTheCapabilitiesTheyUse() {
        XCTAssertEqual(SetupMode.allCases.filter(\.needsKeys), [.voice, .keyboard])
        XCTAssertEqual(SetupMode.allCases.filter(\.needsAudio), [.voice, .wireless])
    }

    func testMacGuideOnlyAsksForCapabilitiesUsedByThisMode() {
        func plan(_ mode: SetupMode) -> MacPermissionPlan {
            MacPermissionPlan(mode: mode, network: false, keyboard: false, driver: false)
        }
        XCTAssertEqual(plan(.voice).steps, [.network, .keyboard, .driver])
        XCTAssertEqual(plan(.wireless).steps, [.network, .driver])
        XCTAssertEqual(plan(.keyboard).steps, [.network, .keyboard])
        XCTAssertEqual(plan(.voice).next, .network)
    }

    func testMacGuideFollowsLiveChecksIncludingRevocation() {
        let voice = MacPermissionPlan(mode: .voice, network: true, keyboard: false, driver: true)
        XCTAssertEqual(voice.next, .keyboard)
        XCTAssertTrue(voice.complete(.driver))
        XCTAssertEqual(MacPermissionPlan(mode: .voice, network: true, keyboard: true, driver: false).next, .driver)
        XCTAssertNil(MacPermissionPlan(mode: .wireless, network: true, keyboard: false, driver: true).next)
        XCTAssertNil(MacPermissionPlan(mode: .keyboard, network: true, keyboard: true, driver: false).next)
        XCTAssertNil(MacPermissionPlan(mode: .voice, network: true, keyboard: true, driver: true).next)
        XCTAssertEqual(MacPermissionPlan(mode: .voice, network: false, keyboard: true, driver: true).next, .network)
    }

    @MainActor
    func testPermissionRetryRestoresPairingButNeverRestartsAHealthyOrPausedConnection() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let first = try await f.start()
        f.mac.listenerDidChange(.waiting(.dns(Int32(kDNSServiceErr_PolicyDenied))))
        f.mac.retryLocalNetwork(pairing: true)
        try await eventually { f.mac.listening && f.mac.pairingCode != nil }
        let second = try XCTUnwrap(f.mac.pairingCode)
        XCTAssertNotEqual(first, second)
        f.mac.retryLocalNetwork(pairing: true)
        XCTAssertEqual(f.mac.pairingCode, second)
        f.mac.listenerDidChange(.failed(.dns(Int32(kDNSServiceErr_PolicyDenied))))
        f.mac.retryLocalNetwork(pairing: false)
        try await eventually { f.mac.listening }
        XCTAssertNil(f.mac.pairingCode)
        f.mac.pause()
        f.mac.retryLocalNetwork(pairing: true)
        XCTAssertFalse(f.mac.listenerActive)
        XCTAssertFalse(f.mac.qrRequested)
    }

    func testSetupIsOptionalInBothDirections() throws {
        enum Legacy: Codable { case pong(UInt64, held: UInt64?) }
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let oldData = try encoder.encode(Legacy.pong(4, held: 3))
        guard case .pong(4, 3, nil) = try decoder.decode(Message.self, from: oldData) else {
            return XCTFail("A previous phone should not need to send its setup")
        }
        let setup = PhoneSetup(mode: .voice, microphone: .granted, armed: false)
        let newData = try encoder.encode(Message.pong(4, held: 3, setup: setup))
        guard case .pong(4, 3) = try decoder.decode(Legacy.self, from: newData) else {
            return XCTFail("A previous Mac must still receive the held key")
        }
    }

    @MainActor
    func testNetworkPolicyNeverConfusedWithOfflineAndOldTicketCannotExpireReplacement() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let first = try PairingCode.parse(await f.start())
        f.mac.showPairing()
        let second = try PairingCode.parse(XCTUnwrap(f.mac.pairingCode))
        f.mac.expirePairing(first.ticket)
        XCTAssertFalse(f.mac.pairingExpired)
        XCTAssertNotNil(f.mac.pairingCode)
        f.mac.expirePairing(second.ticket)
        XCTAssertTrue(f.mac.pairingExpired)
        XCTAssertNil(f.mac.pairingCode)
        XCTAssertNil(f.mac.expiresAt)
        f.mac.showPairing()
        XCTAssertFalse(f.mac.pairingExpired)

        f.mac.listenerDidChange(.waiting(.posix(.ENETDOWN)))
        XCTAssertFalse(f.mac.localNetworkDenied)
        f.mac.listenerDidChange(.waiting(.dns(Int32(kDNSServiceErr_PolicyDenied))))
        XCTAssertTrue(f.mac.localNetworkDenied)
        f.mac.listenerDidChange(.ready)
        XCTAssertFalse(f.mac.localNetworkDenied)
        f.mac.listenerDidChange(.failed(.dns(Int32(kDNSServiceErr_PolicyDenied))))
        XCTAssertTrue(f.mac.localNetworkDenied)
        XCTAssertFalse(f.mac.listenerActive)
        f.mac.start()
        try await eventually { f.mac.listening }
        XCTAssertFalse(f.mac.localNetworkDenied)
    }

    @MainActor
    func testAuthenticatedSetupFollowsModeAndClearsOnDisconnect() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        f.phone.updateSetup(mode: .voice, microphone: .denied, armed: false)
        XCTAssertNil(f.mac.phoneSetup)
        XCTAssertNil(f.mac.connectionID)
        try await f.pair()
        let firstConnection = try XCTUnwrap(f.mac.connectionID)
        XCTAssertEqual(firstConnection, f.phone.connectionID)
        XCTAssertEqual(f.mac.phoneSetup, PhoneSetup(mode: .voice, microphone: .denied, armed: false))
        XCTAssertFalse(f.phone.isConnecting || f.phone.isPairing)
        f.phone.updateSetup(mode: .keyboard, microphone: .denied, armed: false)
        try await eventually { f.mac.phoneSetup?.mode == .keyboard }
        XCTAssertEqual(f.mac.phoneSetup?.microphone, .unknown)
        XCTAssertTrue(f.keys.pressed.isEmpty)
        XCTAssertEqual(f.mac.audioState, .idle)
        f.phone.begin("main")
        try await eventually { f.mac.trial?.mode == .keyboard }
        XCTAssertEqual(f.mac.trial?.keyLabel, "Fn")
        XCTAssertNil(f.mac.trial?.heldSeconds)
        f.mac.clearTrial()
        XCTAssertNotNil(f.mac.trial, "An active hold cannot be cleared by the setup guide")
        try await Task.sleep(for: .milliseconds(80))
        f.phone.end("main")
        try await eventually { f.mac.trial?.released == true }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(f.mac.trial?.heldSeconds), 0.08)
        XCTAssertEqual(f.mac.trial?.cancelled, false)
        f.phone.updateSetup(mode: .wireless, microphone: .granted, armed: true)
        try await eventually { f.mac.phoneSetup?.armed == true }
        XCTAssertEqual(f.mac.connectionID, firstConnection, "切换用途时保留测试输入框")
        XCTAssertNil(f.mac.trial)
        XCTAssertEqual(f.mac.audioState, .idle, "Setup is informational only")
        f.phone.disconnect()
        try await eventually { !f.mac.connected }
        XCTAssertNil(f.mac.phoneSetup)
        XCTAssertNil(f.mac.connectionID)
        f.phone.reconnect()
        try await eventually { f.phone.connected && f.mac.connected }
        XCTAssertNotEqual(try XCTUnwrap(f.mac.connectionID), firstConnection, "重连时重建测试输入框")
    }

    @MainActor
    func testReleaseVerificationBelongsToOneMainHoldAndPreset() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let other = ShortcutPreset(title: "另一组", keyLabel: "Fn", codes: [63])
        XCTAssertTrue(f.mac.savePreset(other))
        try await f.pair()
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        f.phone.end("main")
        try await eventually { f.mac.trial?.released == true }
        f.mac.recordKeyVerification("补发", failed: false)
        XCTAssertNil(f.mac.trial?.releaseCheck)
        f.mac.recordKeyVerification("模拟键仍未松开", failed: true)
        XCTAssertEqual(f.mac.trial?.releaseCheck, .warning("模拟键仍未松开"))
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" && f.mac.activeID == "main" }
        f.phone.end("main")
        try await eventually { f.mac.trial?.released == true && f.phone.pendingID == nil }
        f.mac.recordKeyVerification("已松开", failed: false, confirmed: true)
        XCTAssertEqual(f.mac.trial?.releaseCheck, .confirmed)
        f.phone.tap("enter")
        try await eventually { f.keys.releasedAt.count == 3 && f.phone.pendingID == nil }
        f.mac.recordKeyVerification("辅助按钮未松开", failed: true)
        XCTAssertEqual(f.mac.trial?.releaseCheck, .confirmed)
        f.phone.selectPreset(other.id)
        try await eventually { f.mac.selectedPresetID == other.id }
        XCTAssertNil(f.mac.trial)
    }

    @MainActor
    func testReleaseFailureDoesNotPassSelfCheckAndEmergencyRetryIsMarked() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        try await f.pair()
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        f.keys.denyRelease = true
        f.phone.end("main")
        try await eventually { !f.phone.canPost }
        XCTAssertEqual(f.mac.trial?.released, false)
        f.keys.denyRelease = false
        f.mac.releaseNow()
        XCTAssertEqual(f.mac.trial?.released, true)
        XCTAssertEqual(f.mac.trial?.cancelled, true)
        f.mac.disconnect()
        XCTAssertNil(f.mac.trial)
    }

    @MainActor
    func testVoiceTrialRequiresActualAudioAndKeepsEachPressSeparate() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        f.mac.configureAudio(available: { true }) {
            AudioOutput(push: { _ in }, healthy: { true }, checkInput: {
                InputSample(usage: .builtIn, method: nil)
            }, stop: {})
        }
        f.phone.updateSetup(mode: .voice, microphone: .granted, armed: true)
        try await f.pair()
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady }
        XCTAssertNil(f.mac.trial)
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        let first = try XCTUnwrap(f.mac.trial)
        XCTAssertEqual(first.mode, .voice)
        XCTAssertEqual(first.reception, .waiting)
        f.phone.sendAudio(Data(count: AudioFrame.sampleBytes))
        try await eventually { f.mac.trial?.reception == .silent && f.mac.trial?.usage == .builtIn }
        let tail = try XCTUnwrap(f.phone.endVoice())
        tail(Data(repeating: 0x20, count: AudioFrame.sampleBytes))
        tail(nil)
        try await eventually { f.mac.trial?.released == true && f.mac.trial?.reception == .signal }
        XCTAssertGreaterThan(try XCTUnwrap(f.mac.trial?.heldSeconds), 0)
        XCTAssertEqual(f.mac.trial?.cancelled, false)
        XCTAssertEqual(f.mac.trial?.usage, .builtIn)
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" && f.mac.trial?.id != first.id }
        XCTAssertNil(f.mac.trial?.heldSeconds, "新一轮按住时不应显示上次时长")
        XCTAssertEqual(f.mac.trial?.reception, .waiting)
        XCTAssertNil(f.mac.trial?.usage)
        f.phone.cancel()
        try await eventually { f.mac.trial?.cancelled == true }
        f.mac.clearTrial()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(f.mac.trial)
    }

    @MainActor
    func testWirelessTrialChecksDeviceWithoutLookingUpAnInputMethodOrPressingKeys() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        f.mac.configureAudio(available: { true }) {
            AudioOutput(push: { _ in }, healthy: { true }, checkInput: {
                XCTFail("Wireless mode should not inspect the input method")
                return InputSample(usage: .unknown, method: nil)
            }, checkWireless: { InputSample(usage: .active, method: nil) }, stop: {})
        }
        try await f.pair()
        f.mac.updatePermission(false)
        f.phone.startAudio()
        try await eventually { f.phone.audioState == .streaming }
        f.phone.sendAudio(Data(repeating: 0x20, count: AudioFrame.sampleBytes))
        try await eventually { f.mac.trial?.usage == .active && f.mac.trial?.reception == .signal }
        let presetID = try XCTUnwrap(f.mac.selectedPresetID)
        XCTAssertTrue(f.mac.savePreset(.init(id: presetID, title: "新按键", keyLabel: "右 Control", codes: [62])))
        XCTAssertEqual(f.mac.trial?.reception, .signal)
        f.phone.stopAudio()
        try await eventually { f.mac.trial?.released == true }
        XCTAssertEqual(f.mac.trial?.mode, .wireless)
        XCTAssertNil(f.mac.trial?.heldSeconds)
        XCTAssertEqual(f.mac.trial?.cancelled, false)
        XCTAssertTrue(f.keys.pressed.isEmpty)
    }
}
#endif
