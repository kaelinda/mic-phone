#if os(macOS)
import Combine
import Foundation

/// Local, in-memory events include configured shortcuts, never typed text,
/// pairing material or audio samples. No updates per audio frame.
@MainActor
public final class MacDiagnostics: ObservableObject {
    public enum DriverAction: String {
        case install = "安装驱动…"
        case repair = "重新安装…"
        case update = "更新驱动…"
    }

    public struct Entry: Identifiable {
        public let id = UUID()
        public let time: String
        public let category: String
        public let text: String
        public let failed: Bool
    }

    public struct Check: Equatable {
        public let title: String
        public let detail: String
        public let passed: Bool
    }

    static let capacity = 200
    @Published public private(set) var entries: [Entry] = []
    @Published private var endpoints: [Check] = []
    @Published private var files: DriverFiles?
    public var driverNeedsInstall: Bool { files?.issue != nil }
    public var installedDriverVersion: String? { files?.version }
    public let bundledDriverVersion = DriverFiles.validVersion(
        Bundle.main.object(forInfoDictionaryKey: "MicPhoneDriverVersion") as? String
    )
    public var driverAction: DriverAction? { files?.action(bundledVersion: bundledDriverVersion) }
    @Published public private(set) var inspecting = false
    private var fileTask: Task<Void, Never>?
    private let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    public var driverInstalled: Bool { files?.installed == true }

    public var checks: [Check] {
        guard let files else { return endpoints }
        return [Check(title: "驱动文件", detail: files.detail, passed: files.issue == nil)] + endpoints
    }

    public var advice: String {
        if let issue = files?.issue {
            return driverInstalled ? "\(issue)，请重新安装驱动。" : "未找到驱动，请在设备页安装。"
        }
        let failed = endpoints.filter { !$0.passed }
        if failed.count == 2 { return "系统无法使用虚拟输入和音频写入端。若刚安装驱动，请保存工作并重启 Mac 后重新检测。" }
        if let first = failed.first { return "\(first.title)异常，请在「日志」中查看检测详情。" }
        return endpoints.isEmpty ? "等待检测虚拟麦克风" : "Mic Phone 输入和写入端均可用。"
    }

    func record(_ category: String, _ text: String, failed: Bool = false) {
        let entry = Entry(time: clock.string(from: Date()), category: category,
                          text: text, failed: failed)
        if entries.count >= Self.capacity { entries.removeFirst() }
        entries.append(entry)
    }

    func updateEndpoints(input: (available: Bool, detail: String),
                         feed: (available: Bool, detail: String)) {
        let next = [
            Check(title: "虚拟输入", detail: "local.micphone.input · " + input.detail, passed: input.available),
            Check(title: "音频写入端", detail: feed.detail, passed: feed.available)
        ]
        guard next != endpoints else { return }
        for check in next where !endpoints.contains(check) {
            record(check.title, check.detail, failed: !check.passed)
        }
        endpoints = next
    }

    public func refreshDriverFiles() { inspectFiles(using: { DriverFiles.inspect() }) }

    // A local signature check can be slow. It must never block key-up, and a
    // previous read must not overwrite a newer result after installation.
    func inspectFiles(using inspect: @escaping @Sendable () -> DriverFiles) {
        fileTask?.cancel()
        inspecting = true
        fileTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility, operation: inspect).value
            guard let self, !Task.isCancelled else { return }
            if result != self.files {
                self.files = result
                self.record("驱动文件", result.detail, failed: result.issue != nil)
            }
            self.inspecting = false
        }
    }

    public func installerOpened(_ success: Bool) {
        record("安装", success ? "已请求打开驱动安装包" : "无法打开驱动安装包", failed: !success)
    }

    public func clear() { entries.removeAll() }

    public func report(state: String) -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let header = "Mic Phone \(version) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString) · App \(architecture)"
        var lines = [header, Date().formatted(), state, advice]
        lines += checks.map { "[\($0.passed ? "通过" : "异常")] \($0.title) · \($0.detail)" }
        lines += entries.map { "\($0.time) [\($0.category)] \($0.failed ? "异常 · " : "")\($0.text)" }
        return lines.joined(separator: "\n")
    }
}
#endif
