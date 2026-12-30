#if os(macOS) && MICPHONE_LIVE_ROUTING
import CoreAudio
import XCTest
@testable import MicPhoneLink

/// Explicitly opt in on an idle Mac with the driver installed. The receiver and
/// both TLS channels are real. Only the source is synthetic, and sends silence.
final class LiveInputRoutingTests: XCTestCase {
    private func number(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var bytes = UInt32(MemoryLayout.size(ofValue: value))
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, &value)
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return value
    }

    @MainActor
    func testDefaultInputAcrossTLSStream() async throws {
        let reader = SystemInput()
        let original = try XCTUnwrap(reader.current())
        let target = try XCTUnwrap(reader.device(uid: InputRouting.microphone))
        try XCTSkipIf(original.uid == target.uid, "Mic Phone is already selected")
        let system = AudioObjectID(kAudioObjectSystemObject)
        let input = try number(system, kAudioHardwarePropertyDefaultInputDevice)
        let output = try number(system, kAudioHardwarePropertyDefaultOutputDevice)
        let effects = try number(system, kAudioHardwarePropertyDefaultSystemOutputDevice)
        let suite = "MicPhoneRoutingCheck." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }

        let f = try RemoteFixture()
        defer { f.stop() }
        f.mac.useVirtualMicrophone()
        let route = InputRouting(hardware: SystemInput(), defaults: preferences)
        route.follow(f.mac)
        try await f.pair()
        try XCTSkipUnless(try number(input, kAudioDevicePropertyDeviceIsRunningSomewhere) == 0,
                          "The original input is in use")
        guard reader.current()?.uid == original.uid else { return XCTFail("Input changed during setup") }

        do {
            f.phone.startAudio()
            try await eventually { f.phone.audioState == .streaming }
            XCTAssertEqual(f.mac.audioState, .connecting)
            XCTAssertEqual(reader.current()?.uid, original.uid)
            print("PASS pairing and ready handshake kept input=\(input)")
            let source = Task { @MainActor in
                while !Task.isCancelled {
                    f.phone.sendAudio(Data(count: 960))
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            defer { source.cancel() }
            try await eventually { !route.isChanging && reader.current()?.uid == target.uid }
            XCTAssertEqual(route.currentName, target.name)
            XCTAssertEqual(try number(system, kAudioHardwarePropertyDefaultOutputDevice), output)
            XCTAssertEqual(try number(system, kAudioHardwarePropertyDefaultSystemOutputDevice), effects)
            print("PASS received PCM, default input=Mic Phone, outputs unchanged")

            route.enabled = false
            try await eventually { !route.isChanging && reader.current()?.uid == original.uid }
            XCTAssertEqual(f.mac.audioState, .streaming)
            route.enabled = true
            try await eventually { !route.isChanging && reader.current()?.uid == target.uid }
            print("PASS disabling restored input, enabling reselected Mic Phone")

            f.phone.stopAudio()
            try await eventually { f.mac.audioState == .idle && !route.isChanging }
            XCTAssertEqual(reader.current()?.uid, original.uid)
            print("PASS phone stop restored original input")

            f.phone.startAudio()
            try await eventually { !route.isChanging && reader.current()?.uid == target.uid }
            f.mac.disconnect()
            try await eventually { !route.isChanging && reader.current()?.uid == original.uid }
            XCTAssertNil(route.restoreName)
            XCTAssertEqual(try number(system, kAudioHardwarePropertyDefaultOutputDevice), output)
            XCTAssertEqual(try number(system, kAudioHardwarePropertyDefaultSystemOutputDevice), effects)
            print("PASS disconnect restored input=\(input), output=\(output), effects=\(effects)")
        } catch {
            f.stop()
            await route.finishPendingChanges()
            // Only undo our test if Mic Phone remains selected.
            if reader.current()?.uid == target.uid { try reader.select(uid: original.uid) }
            throw error
        }
    }
}
#endif
