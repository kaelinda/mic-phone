#if os(macOS)
import XCTest
@testable import MicPhoneLink

final class DriverFilesTests: XCTestCase {
    func testAvailableDriverCanUpdateWithoutFailingHealthCheck() {
        var files = DriverFiles(installed: true, issue: nil, detail: "", version: "0.3.0")
        XCTAssertEqual(files.action(bundledVersion: "0.3.1"), .update)
        XCTAssertNil(files.issue)
        XCTAssertNil(files.action(bundledVersion: nil))
        files.version = "0.3.1"
        XCTAssertNil(files.action(bundledVersion: "0.3.1"))
        files.version = "0.3.9"
        XCTAssertEqual(files.action(bundledVersion: "0.3.10"), .update)
        files.version = "0.3.10"
        XCTAssertNil(files.action(bundledVersion: "0.3.9"))
        files.version = nil
        XCTAssertNil(files.action(bundledVersion: "0.3.1"))
        for invalid in ["", "0..1", ".3.1", "0.3.", "0.3.1-beta", "0.3.1.2"] {
            XCTAssertNil(DriverFiles.validVersion(invalid))
        }
    }

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("MicPhone.driver")
    }

    func testMissingBundleAndPartialInstallAreDistinct() throws {
        let url = try fixture()
        let missing = DriverFiles.inspect(at: url)
        XCTAssertFalse(missing.installed)
        XCTAssertEqual(missing.action(bundledVersion: "0.3.1"), .install)
        XCTAssertNotNil(missing.issue)

        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let partial = DriverFiles.inspect(at: url)
        XCTAssertTrue(partial.installed)
        XCTAssertEqual(partial.issue, "驱动缺少可执行文件")
        XCTAssertTrue(partial.detail.contains("Info.plist"))
        XCTAssertFalse(partial.detail.contains(url.path))
    }

    func testBrokenExecutableReportsDiagnosticsWithoutLeakingMetadata() throws {
        let url = try fixture()
        let folder = url.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: folder.appendingPathComponent("MicPhone"))
        let plist = url.appendingPathComponent("Contents/Info.plist")
        var info = ["CFBundleIdentifier": "local.micphone.driver", "CFBundleExecutable": "MicPhone",
                    "CFBundleShortVersionString": "0.3.0"]
        try PropertyListEncoder().encode(info).write(to: plist)
        let result = DriverFiles.inspect(at: url)
        XCTAssertEqual(result.issue, "驱动文件缺少执行权限")
        XCTAssertEqual(result.version, "0.3.0")
        XCTAssertEqual(result.action(bundledVersion: "0.3.1"), .repair)
        XCTAssertTrue(result.detail.contains("0.3.0"))
        XCTAssertTrue(result.detail.contains("架构无法读取"))
        XCTAssertTrue(result.detail.contains("OSStatus"))
        XCTAssertFalse(result.detail.contains(url.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent("MicPhone").path)
        XCTAssertEqual(DriverFiles.inspect(at: url).issue, "无法识别驱动的 Mach-O 架构")

        info["CFBundleShortVersionString"] = "Private Name"
        info["CFBundleExecutable"] = "Private Name"
        try PropertyListEncoder().encode(info).write(to: plist)
        let invalid = DriverFiles.inspect(at: url)
        XCTAssertNotNil(invalid.issue)
        XCTAssertNil(invalid.version)
        XCTAssertFalse(invalid.detail.contains("Private Name"))
    }
}
#endif
