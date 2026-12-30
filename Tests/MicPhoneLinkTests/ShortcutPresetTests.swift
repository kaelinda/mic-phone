#if os(macOS)
import XCTest
@testable import MicPhoneLink

final class ShortcutPresetTests: XCTestCase {
    private let chord = ShortcutPreset(title: "组合键", keyLabel: "右 Option + K", codes: [61, 40])
    private let control = ShortcutPreset(title: "豆包", keyLabel: "右 Control", codes: [62])

    @MainActor
    func testMigrationRelaunchRePairAndDeletingAllPresets() async throws {
        let suite = "micphone.test.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let f = try RemoteFixture(presetDefaults: defaults)
        defer { f.stop() }
        let fn = try XCTUnwrap(f.mac.presets.first)
        XCTAssertEqual(fn.codes, [63])
        XCTAssertEqual(f.mac.defaultPresetID, fn.id)
        XCTAssertTrue(f.mac.savePreset(control))
        XCTAssertTrue(f.mac.makeDefaultPreset(control.id))
        try await f.pair()
        XCTAssertEqual(f.phone.selectedPresetID, control.id)
        f.phone.selectPreset(fn.id)
        try await eventually { f.phone.selectedPresetID == fn.id }
        f.stop()

        let reopened = try RemoteFixture(presetDefaults: defaults)
        defer { reopened.stop() }
        XCTAssertEqual(reopened.mac.presets, [fn, control])
        XCTAssertEqual(reopened.mac.selectedPresetID, fn.id)
        XCTAssertEqual(reopened.mac.defaultPresetID, control.id)
        try await reopened.pair()
        XCTAssertEqual(reopened.phone.selectedPresetID, control.id)
        XCTAssertTrue(reopened.mac.deletePreset(control.id))
        XCTAssertEqual(reopened.mac.defaultPresetID, fn.id)
        XCTAssertTrue(reopened.mac.deletePreset(fn.id))
        try await eventually { reopened.phone.presets.isEmpty && reopened.phone.selectedPresetID == nil }
        XCTAssertEqual(reopened.phone.buttons.first?.codes, [])
        reopened.phone.begin("main")
        XCTAssertNil(reopened.phone.activeID)

        // A previous build's saved main button must not revive a deleted preset.
        let empty = try RemoteFixture(presetDefaults: defaults)
        defer { empty.stop() }
        XCTAssertTrue(empty.mac.presets.isEmpty)
        XCTAssertEqual(empty.mac.buttons.first?.codes, [])
        XCTAssertNil(empty.mac.defaultPresetID)
        XCTAssertTrue(empty.mac.savePreset(chord))
        XCTAssertEqual(empty.mac.buttons.first?.codes, chord.codes)
        XCTAssertEqual(empty.mac.defaultPresetID, chord.id)
        XCTAssertEqual(empty.mac.selectedPresetID, chord.id)
    }

    @MainActor
    func testConcurrentMacEditRejectsStaleSelectionAndAllowsRetry() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        XCTAssertTrue(f.mac.savePreset(control))
        try await f.pair()
        let fn = f.phone.selectedPresetID
        // Both operations occur before the phone receives the updated layout.
        XCTAssertTrue(f.mac.savePreset(chord))
        f.phone.selectPreset(control.id)
        XCTAssertFalse(f.phone.canSelectPreset)
        try await eventually { f.phone.canSelectPreset && f.phone.message != nil }
        XCTAssertEqual(f.phone.selectedPresetID, fn)
        XCTAssertEqual(f.phone.buttons.first?.codes, [63])
        XCTAssertEqual(f.phone.presets, f.mac.presets)
        f.phone.selectPreset(chord.id)
        try await eventually { f.phone.canSelectPreset && f.phone.selectedPresetID == self.chord.id }
        XCTAssertNil(f.phone.message)
        XCTAssertTrue(f.keys.pressed.isEmpty)
    }

    @MainActor
    func testMacRejectsUnknownOrHeldSelectionWithoutRelyingOnPhoneUI() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        XCTAssertTrue(f.mac.savePreset(chord))
        let code = try PairingCode.parse(await f.start())
        let client = try f.channel(code)
        defer { client.close() }
        var version: UUID?
        var rejected: [UUID] = []
        client.onReady = { client.send(.hello(secret: code.ticket, pairing: true, name: "Test")) }
        client.onPacket = { packet in
            switch packet.message {
            case let .welcome(_, _, state, _):
                client.session = packet.session
                version = state.version
            case let .ping(serial, _, _):
                client.send(.pong(serial, held: 1))
            case let .layout(state, error):
                if let reply = state.selectionReply, error != nil { rejected.append(reply) }
            default: break
            }
        }
        client.start()
        try await eventually { f.mac.connected }
        let initial = try XCTUnwrap(version)
        let unknown = UUID()
        client.send(.selectPreset(id: unknown, version: initial))
        client.send(.action(.begin, id: "main", press: 1, version: initial))
        client.send(.selectPreset(id: chord.id, version: initial))
        try await eventually { rejected.count == 2 }
        XCTAssertEqual(rejected, [unknown, chord.id])
        XCTAssertEqual(f.keys.pressed, [[63]])
        XCTAssertEqual(f.mac.activeID, "main")
        XCTAssertTrue(f.keys.releasedAt.isEmpty)
        client.send(.action(.end, id: "main", press: 1, version: initial))
        try await eventually { f.keys.releasedAt.count == 1 }
        XCTAssertNil(f.mac.activeID)
        XCTAssertEqual(f.mac.buttons.first?.codes, [63])
    }

    func testValidationReorderAndEditingAtLimit() throws {
        var library = PresetLibrary(buttons: [], defaults: nil)
        var item = chord
        item.title = "  Ctrl  "
        XCTAssertTrue(library.save(item))
        XCTAssertEqual(library.items.first?.title, "Ctrl")
        XCTAssertFalse(library.save(ShortcutPreset(title: "ctrl", keyLabel: "Fn", codes: [63])))
        XCTAssertFalse(library.save(ShortcutPreset(title: " ", keyLabel: "Fn", codes: [63])))
        XCTAssertFalse(library.save(ShortcutPreset(title: "空", keyLabel: "未设置", codes: [])))
        XCTAssertFalse(library.move(chord.id, by: -1))
        for n in 1..<ShortcutPreset.limit {
            XCTAssertTrue(library.save(ShortcutPreset(title: "快捷键\(n)", keyLabel: "Fn", codes: [63])))
        }
        XCTAssertFalse(library.save(control))
        XCTAssertTrue(library.save(chord))
        XCTAssertEqual(library.items.first, chord)
        XCTAssertFalse(library.makeDefault(UUID()))
        XCTAssertFalse(library.remove(UUID()))
    }

    func testOldLayoutsRemainUsableInBothDirections() throws {
        struct OldLayout: Codable {
            let version: UUID
            let buttons: [RemoteButton]
            let audioAvailable: Bool?
            let voiceAvailable: Bool?
        }
        let button = RemoteButton(id: "main", title: "主按钮", keyLabel: chord.keyLabel, trigger: .hold, codes: chord.codes)
        var layout = Layout([button])
        layout.presets = [control, chord]
        layout.selectedPresetID = chord.id
        layout.voiceAvailable = true
        layout.skydiveEnabled = true
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let old = try decoder.decode(OldLayout.self, from: encoder.encode(layout))
        XCTAssertEqual(old.buttons, [button])
        let roundTrip = try decoder.decode(Layout.self, from: encoder.encode(old))
        XCTAssertEqual(roundTrip.version, layout.version)
        XCTAssertEqual(roundTrip.voiceAvailable, true)
        XCTAssertNil(roundTrip.skydiveEnabled)
        XCTAssertNil(roundTrip.presets)
        XCTAssertNil(roundTrip.selectedPresetID)
    }

    @MainActor
    func testPairAndEditPresetsThenDeleteSelectionFallsBackToDefault() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        let fn = try XCTUnwrap(f.mac.presets.first)
        XCTAssertTrue(f.mac.savePreset(chord))
        try await f.pair()
        XCTAssertEqual(f.phone.presets, [fn, chord])
        XCTAssertEqual(f.phone.selectedPresetID, fn.id)

        f.phone.selectPreset(chord.id)
        try await eventually { f.phone.selectedPresetID == self.chord.id && f.phone.switchingPresetID == nil }
        var edited = chord
        edited.title = "听写"
        edited.keyLabel = "右 Command"
        edited.codes = [54]
        XCTAssertTrue(f.mac.savePreset(control))
        XCTAssertTrue(f.mac.makeDefaultPreset(control.id))
        XCTAssertTrue(f.mac.movePreset(chord.id, by: -1))
        XCTAssertTrue(f.mac.savePreset(edited))
        try await eventually { f.phone.presets == [edited, fn, self.control] }
        XCTAssertEqual(f.phone.selectedPresetID, edited.id)
        XCTAssertEqual(f.phone.buttons.first?.codes, edited.codes)

        f.phone.edit(.update(id: "enter", title: "换行", trigger: .tap))
        try await eventually { f.phone.buttons.last?.title == "换行" }
        XCTAssertEqual(f.phone.presets, [edited, fn, control])
        XCTAssertEqual(f.mac.defaultPresetID, control.id)
        XCTAssertEqual(f.mac.selectedPresetID, edited.id)
        XCTAssertTrue(f.mac.deletePreset(edited.id))
        try await eventually { f.phone.selectedPresetID == self.control.id }
        XCTAssertEqual(f.phone.presets, [fn, control])
        XCTAssertEqual(f.phone.buttons.first?.codes, control.codes)
        XCTAssertEqual(f.phone.buttons.last?.codes, [36])
        XCTAssertTrue(f.keys.pressed.isEmpty)
    }

    @MainActor
    func testKeyboardSwitchAndHoldCannotOverlapAndReconnectKeepsSelection() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        XCTAssertTrue(f.mac.savePreset(chord))
        try await f.pair()
        let fnID = try XCTUnwrap(f.phone.selectedPresetID)

        // No suspension here: the Mac hasn't confirmed the new mapping yet.
        f.phone.selectPreset(chord.id)
        XCTAssertEqual(f.phone.switchingPresetID, chord.id)
        XCTAssertFalse(f.phone.canSelectPreset)
        f.phone.begin("main")
        XCTAssertNil(f.phone.activeID)
        try await eventually { f.phone.selectedPresetID == self.chord.id && f.phone.canSelectPreset }
        XCTAssertTrue(f.keys.pressed.isEmpty)

        f.phone.begin("main")
        f.phone.selectPreset(fnID)
        XCTAssertNil(f.phone.switchingPresetID)
        try await eventually { f.phone.confirmedID == "main" }
        XCTAssertFalse(f.phone.canSelectPreset)
        XCTAssertFalse(f.mac.canEditPresets)
        XCTAssertFalse(f.mac.deletePreset(chord.id))
        f.phone.selectPreset(fnID)
        XCTAssertNil(f.phone.switchingPresetID)
        XCTAssertTrue(f.keys.releasedAt.isEmpty)
        f.phone.end("main")
        XCTAssertEqual(f.phone.pendingID, "main")
        XCTAssertFalse(f.phone.canSelectPreset)
        f.phone.selectPreset(fnID)
        XCTAssertNil(f.phone.switchingPresetID)
        try await eventually { f.keys.releasedAt.count == 1 && f.phone.canSelectPreset }
        XCTAssertEqual(f.mac.selectedPresetID, chord.id)

        f.phone.begin("main")
        try await eventually { f.phone.confirmedID == "main" }
        f.phone.disconnect()
        try await eventually { !f.mac.connected && f.keys.releasedAt.count == 2 }
        f.phone.reconnect()
        try await eventually { f.phone.connected && f.phone.canSelectPreset }
        XCTAssertEqual(f.phone.selectedPresetID, chord.id)
        XCTAssertEqual(f.keys.pressed, [chord.codes, chord.codes])
        XCTAssertNil(f.mac.activeID)
    }

    @MainActor
    func testVoiceSwitchUsesNewKeyForNextPhraseWithoutReopeningAudio() async throws {
        let f = try RemoteFixture()
        defer { f.stop() }
        var opens = 0
        var stops = 0
        var frames: [Data] = []
        f.mac.configureAudio(available: { true }) {
            opens += 1
            return AudioOutput(push: { frames.append($0) }, healthy: { true }, stop: { stops += 1 })
        }
        XCTAssertTrue(f.mac.savePreset(control))
        XCTAssertTrue(f.mac.savePreset(chord))
        try await f.pair()
        f.phone.startVoice()
        try await eventually { f.phone.voiceReady }

        let tone = Data(repeating: 0x20, count: AudioFrame.sampleBytes)
        for (index, preset) in f.phone.presets.enumerated() {
            if index > 0 {
                f.phone.selectPreset(preset.id)
                try await eventually { f.phone.selectedPresetID == preset.id && f.phone.switchingPresetID == nil }
            }
            XCTAssertTrue(f.phone.voiceReady)
            f.phone.begin("main")
            try await eventually { f.phone.confirmedID == "main" }
            f.phone.sendAudio(tone)
            try await eventually { f.phone.macReception == .signal }
            f.phone.end("main")
            try await eventually { f.keys.releasedAt.count == index + 1 && f.phone.pendingID == nil }
        }
        XCTAssertEqual(f.keys.pressed, [[63], control.codes, chord.codes])
        XCTAssertEqual(frames, [tone, tone, tone])
        XCTAssertEqual(opens, 1)
        XCTAssertEqual(stops, 0)
    }
}
#endif
