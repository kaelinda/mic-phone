import CoreImage
import XCTest

final class RemoteUITests: XCTestCase {
    /// Only scripts/check-simulator.sh creates this temporary device and imports a test QR.
    @MainActor
    func testRemotePad() throws {
        let name = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? ""
        try XCTSkipUnless(name.hasPrefix("MicPhone-E2E-"), "Run scripts/check-simulator.sh")
        continueAfterFailure = false
        let app = XCUIApplication()
        let audio = name.hasPrefix("MicPhone-E2E-Audio-")
        let voice = name.hasPrefix("MicPhone-E2E-Voice-")
        if audio || voice { app.launchArguments.append("-MicPhoneTestTone") }
        app.launch()
        let main = app.buttons["remote.key.main"]
        XCTAssertTrue(app.buttons["pairMac"].waitForExistence(timeout: 10))
        app.buttons["pairMac"].tap()
        app.buttons["从照片选择二维码"].tap()
        try chooseTestPhoto(in: app)
        let enable = app.buttons["setup.enableVoice"]
        XCTAssertTrue(enable.waitForExistence(timeout: 20))
        XCTAssertEqual(app.buttons["remote.mode"].label, "语音输入")
        XCTAssertFalse(app.buttons["无线麦克风"].exists)
        XCTAssertFalse(app.buttons["键盘遥控"].exists)
        XCTAssertFalse(main.exists)
        XCTAssertFalse(app.staticTexts["mic.macInput"].exists)
        let guide = XCTAttachment(screenshot: app.screenshot())
        guide.name = "首次语音设置"
        guide.lifetime = .keepAlways
        add(guide)
        if audio {
            XCTAssertFalse(enable.isEnabled, "The audio-only Mac has no key permission")
            try verifyMicrophone(in: app)
            return
        }
        if voice {
            XCTAssertTrue(enable.isEnabled)
            enable.tap()
            verifyVoice(in: app)
            return
        }
        selectMode("键盘遥控", in: app)
        XCTAssertTrue(main.waitForExistence(timeout: 3))
        XCTAssertTrue(main.isEnabled)
        XCTAssertFalse(app.staticTexts["mic.macInput"].exists)

        let pad = XCTAttachment(screenshot: app.screenshot())
        pad.name = "键盘遥控"
        pad.lifetime = .keepAlways
        add(pad)

        let center = main.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let outside = main.coordinate(withNormalizedOffset: CGVector(dx: 1.15, dy: 0.5))
        center.press(forDuration: 0.4, thenDragTo: outside, withVelocity: .fast, thenHoldForDuration: 2.2)
        XCTAssertTrue(app.staticTexts["已释放"].waitForExistence(timeout: 3))
        main.tap()

        setToggleMain(true, in: app)
        main.tap()
        XCTAssertTrue(app.staticTexts["Fn · 已按下"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["remote.key.enter"].isEnabled)
        Thread.sleep(forTimeInterval: 0.75)
        main.tap()
        XCTAssertTrue(app.staticTexts["已释放"].waitForExistence(timeout: 3))
        app.buttons["remote.key.enter"].tap()
        app.buttons["设置"].tap()
        app.buttons["断开连接"].tap()
        XCTAssertTrue(app.buttons["重新连接"].waitForExistence(timeout: 3))
    }

    @MainActor
    private func selectMode(_ title: String, in app: XCUIApplication) {
        let menu = app.buttons["remote.mode"]
        menu.tap()
        let option = app.buttons[title]
        XCTAssertTrue(option.exists || option.waitForExistence(timeout: 3))
        option.tap()
        XCTAssertTrue(menu.label == title || menu.wait(for: \.label, toEqual: title, timeout: 3))
    }

    @MainActor
    private func setToggleMain(_ on: Bool, in app: XCUIApplication) {
        app.buttons["设置"].tap()
        let toggle = app.switches["settings.toggleMain"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 3))
        // The label half of a Form row doesn't flip the switch.
        if (toggle.value as? String == "1") != on {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        }
        XCTAssertTrue(waitForValue(toggle, on ? "1" : "0"))
        app.buttons["完成"].tap()
    }

    @MainActor
    private func selectPreset(_ index: Int, key: String, in app: XCUIApplication) {
        let preset = app.buttons["remote.preset"]
        preset.tap()
        // UIKit can expose a native menu action with only its visible title.
        let option = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ OR label ENDSWITH %@", "remote.preset.option.\(index)", " · " + key
        )).firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 3))
        option.tap()
        XCTAssertTrue(waitForValue(preset, key))
    }

    private func waitForValue(_ element: XCUIElement, _ value: String) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: 3) == .completed
    }

    @MainActor
    private func tapActionLabel(_ button: XCUIElement) {
        // The 44 pt label sits 20 pt above the bottom of the dial.
        button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1))
            .withOffset(CGVector(dx: 0, dy: -42)).tap()
    }

    @MainActor
    private func verifyVoice(in app: XCUIApplication) {
        let main = app.buttons["remote.key.main"]
        let enter = app.buttons["remote.key.enter"]
        let input = app.staticTexts["mic.macInput"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        // Only the in-memory simulator host supplies an input routing fixture.
        let mock = input.label == "Mic Phone"
        let ready = mock ? "语音就绪" : "手机已就绪"
        XCTAssertTrue(app.staticTexts[ready].waitForExistence(timeout: 10))
        XCTAssertEqual(main.value as? String, "未收音")
        let pad = XCTAttachment(screenshot: app.screenshot())
        pad.name = "语音就绪"
        pad.lifetime = .keepAlways
        add(pad)
        for id in ["cancel", "delete", "enter"] {
            let key = app.buttons["remote.key." + id]
            XCTAssertTrue(key.isHittable)
            XCTAssertGreaterThanOrEqual(key.frame.height, 44)
            XCTAssertLessThanOrEqual(key.frame.height, 56)
            XCTAssertGreaterThanOrEqual(key.frame.width, 44)
        }
        app.buttons["试说一句"].tap()
        XCTAssertTrue(app.alerts["试说一句"].waitForExistence(timeout: 3))
        app.alerts.buttons["知道了"].tap()
        XCTAssertTrue(main.isEnabled)
        verifyMacInput(in: app)
        let preset = app.buttons["remote.preset"]
        XCTAssertFalse(app.buttons["点击开关"].exists, "The trigger mode lives in Settings")
        XCTAssertFalse(app.staticTexts["00:00"].exists, "No clock before the first press")
        XCTAssertLessThanOrEqual(preset.frame.maxY, input.frame.minY)
        XCTAssertLessThanOrEqual(input.frame.maxY, main.frame.minY)
        XCTAssertLessThanOrEqual(main.frame.maxY, enter.frame.minY)
        XCTAssertEqual(preset.value as? String, "Fn")
        // Leave time for the Mac to sample silence before and between utterances.
        Thread.sleep(forTimeInterval: 2)
        let center = main.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        // The corner is outside the circular hit area but still on screen at full width.
        let outside = main.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.1))
        center.press(forDuration: 0.4, thenDragTo: outside, withVelocity: .fast, thenHoldForDuration: 4)
        XCTAssertTrue(app.staticTexts["已释放"].waitForExistence(timeout: 2))
        let receipt = app.staticTexts["mic.macReception"]
        XCTAssertTrue(receipt.wait(for: \.label, toEqual: "上句已收到声音", timeout: 2))
        let guidance = app.staticTexts["mic.inputGuidance"]
        if mock { XCTAssertEqual(guidance.label, "上句输入法使用了 Mic Phone") }
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(app.staticTexts[ready].exists)

        selectPreset(1, key: "右 Control", in: app)
        XCTAssertEqual(preset.label, "豆包")
        if !mock { selectPreset(0, key: "Fn", in: app) }
        setToggleMain(true, in: app)
        // The lower action label and the artwork share one touch surface.
        tapActionLabel(main)
        let voiceKey = mock ? "右 Control" : "Fn"
        XCTAssertTrue(app.staticTexts["\(voiceKey) · 已按下"].waitForExistence(timeout: 3))
        XCTAssertFalse(preset.isEnabled)
        XCTAssertFalse(enter.isEnabled)
        XCTAssertTrue(receipt.wait(for: \.label, toEqual: "Mac 已收到声音", timeout: 2))
        XCTAssertEqual(main.value as? String, "正在收音")
        if mock {
            XCTAssertTrue(guidance.wait(for: \.label, toEqual: "输入法使用内置麦克风，请选 Mic Phone", timeout: 2))
        }
        Thread.sleep(forTimeInterval: 3)
        let voice = XCTAttachment(screenshot: app.screenshot())
        voice.name = "语音输入"
        voice.lifetime = .keepAlways
        add(voice)
        main.tap()
        XCTAssertTrue(app.staticTexts["已释放"].waitForExistence(timeout: 2))
        XCTAssertEqual(main.value as? String, "未收音")
        XCTAssertTrue(enter.isEnabled)
        enter.tap()
        Thread.sleep(forTimeInterval: 2)
        selectMode("键盘遥控", in: app)
        XCTAssertTrue(main.isEnabled)
        XCTAssertFalse(receipt.exists)
        let keyboardHint = app.staticTexts["仅发送按键，收音请选择「语音输入」"]
        XCTAssertTrue(keyboardHint.exists)
        XCTAssertEqual(preset.value as? String, mock ? "右 Control" : "Fn")
        selectPreset(3, key: "右 Option + K", in: app)
        XCTAssertEqual(preset.label, "组合键")
        if !mock { selectPreset(0, key: "Fn", in: app) }
        let keyboardKey = mock ? "右 Option + K" : "Fn"
        // Switch while toggled on in both directions. The old press must end
        // before the next mode is usable, even with a pending release ACK.
        main.tap()
        XCTAssertTrue(app.staticTexts["\(keyboardKey) · 已按下"].waitForExistence(timeout: 3))
        selectMode("语音输入", in: app)
        XCTAssertTrue(app.staticTexts["已释放"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[ready].waitForExistence(timeout: 2))
        XCTAssertTrue(main.isEnabled)
        main.tap()
        XCTAssertTrue(app.staticTexts["\(keyboardKey) · 已按下"].waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 0.6)
        selectMode("键盘遥控", in: app)
        XCTAssertTrue(app.staticTexts["已释放"].waitForExistence(timeout: 3))
        XCTAssertTrue(keyboardHint.exists)
        if mock {
            selectMode("语音输入", in: app)
            XCTAssertTrue(app.staticTexts[ready].waitForExistence(timeout: 8))
            setToggleMain(false, in: app)
            // The mock Mac cuts only the audio link during this hold.
            center.press(forDuration: 2)
            XCTAssertTrue(app.staticTexts["语音已恢复，请重新按住"].waitForExistence(timeout: 10))
            XCTAssertTrue(main.isEnabled)
            XCTAssertEqual(receipt.label, "等待收音")
            center.press(forDuration: 1.5)
            XCTAssertTrue(receipt.wait(for: \.label, toEqual: "上句已收到声音", timeout: 3))
            XCTAssertTrue(app.staticTexts[ready].exists)
            let delete = app.buttons["remote.key.delete"]
            delete.tap()
            enter.tap()
            delete.press(forDuration: 1.6)
            enter.tap()
            let start = delete.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let away = delete.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: -2))
            start.press(forDuration: 0.05, thenDragTo: away, withVelocity: .fast, thenHoldForDuration: 0.8)
            enter.tap()
            start.press(forDuration: 1.1, thenDragTo: away, withVelocity: .fast, thenHoldForDuration: 1.6)
            enter.tap()
            XCTAssertEqual(main.value as? String, "未收音")
            selectMode("键盘遥控", in: app)
            delete.press(forDuration: 1.6)
            enter.tap()
        }
        app.buttons["设置"].tap()
        app.buttons["断开连接"].tap()
        XCTAssertTrue(app.buttons["重新连接"].waitForExistence(timeout: 3))
    }

    @MainActor
    private func verifyMicrophone(in app: XCUIApplication) throws {
        selectMode("无线麦克风", in: app)
        let button = app.buttons["mic.toggle"]
        XCTAssertTrue(button.waitForExistence(timeout: 3))
        // A cold launch always returns to voice setup, without starting capture.
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["setup.enableVoice"].waitForExistence(timeout: 15))
        XCTAssertEqual(app.buttons["remote.mode"].label, "语音输入")
        XCTAssertFalse(button.exists)
        selectMode("无线麦克风", in: app)
        XCTAssertTrue(button.waitForExistence(timeout: 3))
        XCTAssertEqual(button.label, "开始收音")
        XCTAssertEqual(button.value as? String, "未收音")
        XCTAssertTrue(button.isEnabled)
        verifyMacInput(in: app)
        let mock = app.staticTexts["mic.macInput"].label == "Mic Phone"
        let open = app.buttons["skydive.open"]
        XCTAssertEqual(open.exists, mock)
        if mock {
            XCTAssertFalse(open.isEnabled)
            XCTAssertFalse(app.buttons["skydive.stop"].isEnabled)
        }
        button.tap()
        XCTAssertTrue(app.staticTexts["正在收音"].waitForExistence(timeout: 10))
        let receipt = app.staticTexts["mic.macReception"]
        XCTAssertTrue(receipt.wait(for: \.label, toEqual: "Mac 已收到声音", timeout: 2))
        // The test Mac records two seconds from the installed virtual input.
        Thread.sleep(forTimeInterval: 5)
        if mock {
            for (id, title) in [("open", "唤起"), ("voice", "切换语音"), ("stop", "停止任务")] {
                let action = app.buttons["skydive." + id]
                XCTAssertTrue(action.wait(for: \.isEnabled, toEqual: true, timeout: 6))
                XCTAssertTrue(action.isHittable)
                XCTAssertGreaterThanOrEqual(action.frame.height, 44)
                action.tap()
                XCTAssertTrue(app.staticTexts["已发送「\(title)」快捷键"].waitForExistence(timeout: 3))
                XCTAssertEqual(receipt.label, "Mac 已收到声音")
            }
        }
        let mic = XCTAttachment(screenshot: app.screenshot())
        mic.name = "无线麦克风"
        mic.lifetime = .keepAlways
        add(mic)
        XCTAssertEqual(button.label, "停止收音")
        XCTAssertEqual(button.value as? String, "正在收音")
        tapActionLabel(button)
        XCTAssertTrue(button.wait(for: \.label, toEqual: "开始收音", timeout: 3))
        XCTAssertEqual(button.value as? String, "未收音")
        XCTAssertNotEqual(receipt.label, "Mac 已收到声音")
        if mock {
            XCTAssertFalse(open.isEnabled)
            XCTAssertFalse(app.buttons["skydive.voice"].isEnabled)
            XCTAssertTrue(app.buttons["skydive.stop"].isEnabled)
        }
        app.buttons["设置"].tap()
        app.buttons["断开连接"].tap()
        XCTAssertTrue(app.buttons["重新连接"].waitForExistence(timeout: 3))
    }

    @MainActor
    private func verifyMacInput(in app: XCUIApplication) {
        // The original simulator harness has an audio sink but no system routing.
        let input = app.staticTexts["mic.macInput"]
        XCTAssertTrue(input.exists)
        XCTAssertTrue(["Mic Phone", "未上报"].contains(input.label))
        XCTAssertEqual(app.staticTexts["mic.macReception"].label, input.label == "未上报" ? "暂无回报" : "等待收音")
    }

    @MainActor
    private func chooseTestPhoto(in app: XCUIApplication) throws {
        // The system picker on iOS 27 doesn't expose its grid as XCTest cells.
        // Locate the new QR visually, even if the privacy notice moves the grid.
        let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode,
                                                context: CIContext(options: [.useSoftwareRenderer: true]),
                                                options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        var previous: CGRect?
        var tapped = false
        for _ in 0..<18 {
            Thread.sleep(forTimeInterval: 0.6)
            let image = try XCTUnwrap(CIImage(data: XCUIScreen.main.screenshot().pngRepresentation))
            let matches = detector.features(in: image).map(\.bounds)
            guard let qr = matches.min(by: { $0.minX < $1.minX }) else {
                if tapped { return }
                continue
            }
            // The first-use privacy notice moves the photo grid after it
            // appears. Wait for a stable cell, then retry if it stays onscreen.
            defer { previous = qr }
            guard let previous, abs(previous.midY - qr.midY) < 5 else { continue }
            app.coordinate(withNormalizedOffset: CGVector(dx: qr.midX / image.extent.width,
                                                           dy: 1 - qr.midY / image.extent.height)).tap()
            tapped = true
            Thread.sleep(forTimeInterval: 1)
        }
        XCTFail("No test QR appeared in Photos")
    }
}
