#if os(macOS)
import Foundation
import Security

/// Checks only the on-disk bundle. Core Audio reports the loaded devices separately.
struct DriverFiles: Equatable {
    let installed: Bool
    let issue: String?
    let detail: String
    var version: String?

    static func validVersion(_ value: String?) -> String? {
        guard let value, (1...32).contains(value.utf8.count) else { return nil }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "0123456789".contains($0) } })
        else { return nil }
        return value
    }

    func action(bundledVersion: String?) -> MacDiagnostics.DriverAction? {
        guard installed else { return .install }
        if let version, let bundledVersion {
            let order = version.compare(bundledVersion, options: .numeric)
            if order == .orderedDescending { return nil }
            if order == .orderedAscending && issue == nil { return .update }
        }
        return issue == nil ? nil : .repair
    }

    static func inspect(at url: URL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/MicPhone.driver")) -> Self {
        let files = FileManager.default
        var directory: ObjCBool = false
        guard files.fileExists(atPath: url.path, isDirectory: &directory) else {
            return Self(installed: false, issue: "未找到驱动", detail: "HAL 目录中未找到 MicPhone.driver")
        }
        guard directory.boolValue else {
            return Self(installed: true, issue: "驱动目录异常", detail: "MicPhone.driver 应为目录")
        }
        let plist = url.appendingPathComponent("Contents/Info.plist")
        let binary = url.appendingPathComponent("Contents/MacOS/MicPhone")
        var notes = ["已找到 MicPhone.driver"]
        var issue: String?
        var version: String?
        if let data = try? Data(contentsOf: plist),
           let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            version = validVersion(info["CFBundleShortVersionString"] as? String)
            if let version {
                notes.append("版本 \(version)")
            } else {
                notes.append("版本未知")
            }
            if info["CFBundleIdentifier"] as? String != "local.micphone.driver" ||
                info["CFBundleExecutable"] as? String != "MicPhone" {
                let mismatch = "驱动标识或可执行文件名不匹配"
                issue = mismatch
                notes.append(mismatch)
            }
        } else {
            notes.append("Info.plist 缺失或无法读取")
            if !files.fileExists(atPath: plist.path) { issue = "驱动缺少 Info.plist" }
        }
        if [url, binary].contains(where: { getxattr($0.path, "com.apple.quarantine", nil, 0, 0, 0) >= 0 }) {
            notes.append("检测到文件隔离标记")
        }
        if !files.fileExists(atPath: binary.path, isDirectory: &directory) || directory.boolValue {
            issue = "驱动缺少可执行文件"
            notes.append("Contents/MacOS/MicPhone 缺失，无法检查架构和签名")
        } else {
            let executable = files.isExecutableFile(atPath: binary.path)
            notes.append(executable ? "可执行文件存在" : "文件缺少执行权限")
            if !executable { issue = issue ?? "驱动文件缺少执行权限" }
            let types = CFBundleCopyExecutableArchitecturesForURL(binary as CFURL) as? [Int] ?? []
            let names = types.map { type in
                switch type {
                case kCFBundleExecutableArchitectureARM64: return "arm64"
                case kCFBundleExecutableArchitectureX86_64: return "x86_64"
                default: return String(type)
                }
            }
            notes.append(names.isEmpty ? "架构无法读取" : "架构 " + names.joined(separator: "/"))
            if names.isEmpty { issue = issue ?? "无法识别驱动的 Mach-O 架构" }
            let check = signature(at: url)
            notes.append(check.detail)
            if !check.valid { issue = issue ?? "驱动签名校验未通过" }
        }
        return Self(installed: true, issue: issue, detail: notes.joined(separator: "，"), version: version)
    }

    private static func signature(at url: URL) -> (valid: Bool, detail: String) {
        var code: SecStaticCode?
        let status = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard status == errSecSuccess, let code else { return (false, "签名无法读取（OSStatus \(status)）") }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures).union(.noNetworkAccess)
        let result = SecStaticCodeCheckValidity(code, flags, nil)
        return result == errSecSuccess ? (true, "本地签名校验通过") : (false, "本地签名校验失败（OSStatus \(result)）")
    }
}
#endif
