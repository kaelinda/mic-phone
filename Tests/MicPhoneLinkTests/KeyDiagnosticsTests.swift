#if os(macOS)
import XCTest
@testable import MicPhoneLink

final class KeyDiagnosticsTests: XCTestCase {
    @MainActor
    func testSelectionPressAndReleaseKeepTheSameMapping() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let preset = ShortcutPreset(title: "豆包", keyLabel: "右 Command", codes: [54])
        XCTAssertTrue(f.mac.savePreset(preset))
        try await f.pair()
        f.mac.diagnostics.clear()
        f.phone.selectPreset(preset.id)
        try await eventually { f.phone.selectedPresetID == preset.id }
        let change = try XCTUnwrap(f.mac.diagnostics.entries.last)
        XCTAssertTrue(change.text.contains("豆包") && change.text.contains("右 Command"))
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        f.phone.end("main")
        try await eventually { f.phone.pendingID == nil }
        f.phone.tap("enter")
        try await eventually { f.phone.pendingID == nil }
        let keys = f.mac.diagnostics.entries.filter {
            $0.text.contains("已按下") || $0.text.hasPrefix("已释放")
        }
        XCTAssertEqual(keys.count, 4)
        for event in keys.prefix(2) {
            XCTAssertTrue(event.text.contains("#1 · 豆包 · 右 Command"))
        }
        for event in keys.suffix(2) {
            XCTAssertTrue(event.text.contains("#2 · 发送 · Enter"))
            XCTAssertFalse(event.text.contains("豆包"))
        }
    }

    @MainActor
    func testFailedReleaseAndRetryUseOriginalPressEvenAfterRemap() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        try await f.pair()
        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        var buttons = f.mac.buttons
        buttons[0].keyLabel = "右 Control"
        buttons[0].codes = [62]
        f.mac.setButtons(buttons)
        f.mac.keyFailureDescription = { _ in "授权已失效" }
        f.keys.denyRelease = true
        f.phone.end("main")
        try await eventually { !f.phone.canPost }
        f.keys.denyRelease = false
        f.mac.updatePermission(true)
        try await eventually { f.mac.activeID == nil }
        let failed = try XCTUnwrap(f.mac.diagnostics.entries.first { $0.text.hasPrefix("释放失败") })
        XCTAssertTrue(failed.failed && failed.text.contains("授权已失效"))
        let released = try XCTUnwrap(f.mac.diagnostics.entries.last { $0.text.hasPrefix("已释放") })
        for event in [failed, released] {
            XCTAssertTrue(event.text.contains("#1 · 主按钮 · Fn"))
            XCTAssertFalse(event.text.contains("右 Control"))
        }
        f.mac.recordKeyVerification("Fn 已松开", failed: false)
        XCTAssertEqual(f.mac.diagnostics.entries.last?.category, "松键校验")
    }

    @MainActor
    func testPressFailureUsesOnlyApprovedReasonAndConfiguredMapping() async throws {
        let identity = try ServerIdentity.ephemeral()
        let button = RemoteButton(id: "main", title: "微信", keyLabel: "Fn", trigger: .hold, codes: [63])
        let mac = MacRemote(buttons: [button], canPost: true, press: { _ in
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "private data"])
        }, release: {}, store: RemoteFixture.Storage().store, loadIdentity: { identity }, loopback: true)
        mac.start()
        defer { mac.stop() }
        try await eventually { mac.listening }
        mac.showPairing()
        let endpoint = try XCTUnwrap(mac.testEndpoint)
        let phone = PhoneRemote(store: RemoteFixture.Storage().store, endpoint: { _ in endpoint })
        phone.activate()
        defer { phone.deactivate() }
        try phone.pair(XCTUnwrap(mac.pairingCode))
        try await eventually { phone.connected && phone.canPost }
        for reason in ["请检查权限或是否有按键冲突", "系统检测到 Fn 仍按下"] {
            phone.begin("main")
            try await eventually { phone.activeID == nil && phone.message != nil }
            let entry = try XCTUnwrap(mac.diagnostics.entries.last)
            XCTAssertTrue(entry.failed && entry.text.contains("按下失败"))
            XCTAssertTrue(entry.text.contains("微信 · Fn") && entry.text.contains(reason))
            XCTAssertFalse(phone.message?.contains("private data") == true)
            mac.keyFailureDescription = { _ in "系统检测到 Fn 仍按下" }
        }
        XCTAssertFalse(mac.diagnostics.report(state: mac.diagnosticState).contains("private data"))
    }
}
#endif
