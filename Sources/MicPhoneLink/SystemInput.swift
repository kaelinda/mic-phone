#if os(macOS)
import AppKit
import Carbon.HIToolbox
import CoreAudio
import Foundation

private let systemID = AudioObjectID(kAudioObjectSystemObject)

private func property(_ selector: AudioObjectPropertySelector,
                      scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func describeAudioStatus(_ status: OSStatus) -> String {
    let value = "OSStatus \(status)"
    return withUnsafeBytes(of: status.bigEndian) { bytes in
        guard bytes.allSatisfy({ (32...126).contains($0) }) else { return value }
        return "\(value) '\(String(decoding: bytes, as: UTF8.self))'"
    }
}

struct InputSample: Equatable, Sendable {
    let usage: InputUsage
    let method: String?
}

extension InputUsage {
    var description: String {
        switch self {
        case .matched: return "检测到当前输入法正在使用 Mic Phone"
        case .builtIn: return "当前输入法正在使用 Mac 内置麦克风"
        case .other: return "当前输入法正在使用其他麦克风"
        case .active: return "有应用正在使用 Mic Phone，未能确认是当前输入法"
        case .idle: return "未检测到应用使用 Mic Phone"
        case .unknown: return "无法确认 Mic Phone 的使用状态"
        }
    }
}

private enum InputError: LocalizedError {
    case unavailable
    case invalid(String)
    case read(String, OSStatus)
    case observe(OSStatus)
    case select(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unavailable: return "所选麦克风已不可用"
        case .invalid(let reason): return reason
        case .read(let step, let status): return "\(step)失败（\(describeAudioStatus(status))）"
        case .observe(let status): return "无法监听默认麦克风变化（\(describeAudioStatus(status))）"
        case .select(let status): return "无法切换默认麦克风（\(describeAudioStatus(status))）"
        }
    }
}

// Use a stable C function and context for both registration and removal.
// The callback only queues a notification. The owner reads the current device.
@MainActor
private final class InputListener {
    // Keep the C callback's target alive throughout listener removal.
    @MainActor private final class Target {
        let change: @MainActor () -> Void
        init(_ change: @escaping @MainActor () -> Void) { self.change = change }
    }

    private let target: Target
    let object: AudioObjectID
    private var watched: [AudioObjectPropertyAddress] = []

    init(_ object: AudioObjectID, _ selectors: [AudioObjectPropertySelector],
         change: @escaping @MainActor () -> Void) throws {
        self.object = object
        target = Target(change)
        for selector in selectors {
            var address = property(selector)
            let status = AudioObjectAddPropertyListener(object, &address, Self.notify,
                                                        Unmanaged.passUnretained(target).toOpaque())
            guard status == noErr else { throw InputError.observe(status) }
            watched.append(address)
        }
    }

    deinit {
        for var address in watched {
            AudioObjectRemovePropertyListener(object, &address, Self.notify,
                                              Unmanaged.passUnretained(target).toOpaque())
        }
    }

    nonisolated static let notify: AudioObjectPropertyListenerProc = { _, _, _, context in
        guard let context else { return noErr }
        let target = Unmanaged<Target>.fromOpaque(context).takeUnretainedValue()
        DispatchQueue.main.async { [weak target] in target?.change() }
        return noErr
    }
}

@MainActor
final class SystemInput: InputHardware {
    private var listener: InputListener?
    private var usageListener: InputListener?

    func observe(_ change: @escaping @MainActor (InputChange) -> Void) throws {
        listener = try InputListener(systemID, [kAudioHardwarePropertyDefaultInputDevice,
                                                kAudioHardwarePropertyDevices]) { [weak self] in
            self?.observeUsage(change)
            change(.devices)
        }
        observeUsage(change)
    }

    // A meeting app can keep the virtual input open even after a successful restore.
    // Its device ID may change after installing the driver or restarting Core Audio.
    private func observeUsage(_ change: @escaping @MainActor (InputChange) -> Void) {
        guard let id = try? deviceID(InputRouting.microphone), id != kAudioObjectUnknown else {
            usageListener = nil
            return
        }
        if usageListener?.object != id {
            usageListener = try? InputListener(id, [kAudioDevicePropertyDeviceIsRunningSomewhere]) { change(.usage) }
        }
    }

    var micPhoneInUse: Bool {
        guard let id = try? deviceID(InputRouting.microphone), id != kAudioObjectUnknown else { return false }
        return (try? number(id, kAudioDevicePropertyDeviceIsRunningSomewhere, "读取麦克风状态")) == 1
    }

    func current() -> InputDevice? {
        guard let id = try? number(systemID, kAudioHardwarePropertyDefaultInputDevice, "读取默认输入") else { return nil }
        return try? input(id).device
    }

    func device(uid: String) -> InputDevice? { try? resolve(uid).device }

    func builtInInput() -> InputDevice? {
        var address = property(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemID, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        let stride = MemoryLayout<AudioDeviceID>.stride
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / stride)
        guard AudioObjectGetPropertyData(systemID, &address, 0, nil, &size, &devices) == noErr else { return nil }
        for id in devices.prefix(Int(size) / stride) where (try? number(id, kAudioDevicePropertyTransportType, "读取输入设备类型"))
            == kAudioDeviceTransportTypeBuiltIn {
            if let device = try? input(id).device { return device }
        }
        return nil
    }

    func inspectMicrophone() -> (available: Bool, detail: String) {
        do {
            let result = try resolve(InputRouting.microphone)
            return (true, "设备 ID \(result.id)，\(result.streamCount) 条输入流，可设为默认输入")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    func select(uid: String) throws {
        guard var id = try? resolve(uid).id else { throw InputError.unavailable }
        var address = property(kAudioHardwarePropertyDefaultInputDevice)
        let status = AudioObjectSetPropertyData(systemID, &address, 0, nil,
                                                UInt32(MemoryLayout<AudioDeviceID>.size), &id)
        guard status == noErr else { throw InputError.select(status) }
    }

    // A device ID can change when reconnecting hardware or restarting Core Audio.
    private func resolve(_ uid: String) throws -> (id: AudioDeviceID, device: InputDevice, streamCount: Int) {
        let id = try deviceID(uid)
        let result = try input(id)
        guard result.device.uid == uid else { throw InputError.invalid("输入设备 UID 与请求不符") }
        return (id, result.device, result.streamCount)
    }

    nonisolated private func deviceID(_ uid: String) throws -> AudioDeviceID {
        var address = property(kAudioHardwarePropertyTranslateUIDToDevice)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: id))
        var key = uid as CFString
        let status = withUnsafePointer(to: &key) {
            AudioObjectGetPropertyData(systemID, &address, UInt32(MemoryLayout<CFString>.size),
                                       $0, &size, &id)
        }
        guard status == noErr else { throw InputError.read("按 UID 查找输入设备", status) }
        return id
    }

    // Query only the selected input method. Global shortcuts and helper processes
    // can use a different reader, so keep device activity as a separate fallback.
    func inputUsage(includeMethod: Bool = true) async -> InputSample {
        var pids: [pid_t] = []
        var method: String?
        if includeMethod, let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() {
            if let raw = TISGetInputSourceProperty(source, kTISPropertyLocalizedName) {
                let name = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
                method = RemoteButton.cleanTitle(String(name.prefix(12)))
            }
            if #available(macOS 14.2, *), let raw = TISGetInputSourceProperty(source, kTISPropertyBundleID) {
                let bundle = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
                pids = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).map(\.processIdentifier)
            }
        }
        let uid = InputRouting.microphone
        let usage: InputUsage = await Task.detached(priority: .utility) { [self, pids] in
            guard let id = try? deviceID(uid), id != kAudioObjectUnknown else { return .unknown }
            if #available(macOS 14.2, *) {
                let inputs = pids.flatMap { activeInputs(of: $0) }
                if inputs.contains(id) { return .matched }
                if let device = inputs.first,
                   (try? number(device, kAudioDevicePropertyTransportType, "读取输入设备类型")) == kAudioDeviceTransportTypeBuiltIn {
                    return .builtIn
                }
                if !inputs.isEmpty { return .other }
            }
            guard let running = try? number(id, kAudioDevicePropertyDeviceIsRunningSomewhere, "读取麦克风状态")
            else { return .unknown }
            return running == 0 ? .idle : .active
        }.value
        return InputSample(usage: usage, method: method)
    }

    @available(macOS 14.2, *)
    nonisolated private func activeInputs(of pid: pid_t) -> [AudioDeviceID] {
        var process = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: process))
        var address = property(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var qualifier = pid
        guard AudioObjectGetPropertyData(systemID, &address, UInt32(MemoryLayout<pid_t>.size),
                                         &qualifier, &size, &process) == noErr, process != kAudioObjectUnknown,
              (try? number(process, kAudioProcessPropertyIsRunningInput, "读取录音状态")) == 1 else { return [] }
        address = property(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
        guard AudioObjectGetPropertyDataSize(process, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let stride = MemoryLayout<AudioDeviceID>.stride
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / stride)
        guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &devices) == noErr else { return [] }
        return Array(devices.prefix(Int(size) / stride))
    }

    private func input(_ id: AudioDeviceID) throws -> (device: InputDevice, streamCount: Int) {
        guard id != kAudioObjectUnknown else { throw InputError.invalid("Core Audio 未注册此输入设备 UID") }
        let alive = try number(id, kAudioDevicePropertyDeviceIsAlive, "读取输入设备在线状态")
        guard alive == 1 else { throw InputError.invalid("输入设备离线（Alive=\(alive)）") }
        let canDefault = try number(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, "读取默认输入支持状态",
                                    scope: kAudioDevicePropertyScopeInput)
        guard canDefault == 1 else {
            throw InputError.invalid("设备不能设为默认输入（CanBeDefault=\(canDefault)）")
        }
        var streams = property(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &size)
        guard status == noErr else { throw InputError.read("读取输入流列表大小", status) }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        guard count > 0 else { throw InputError.invalid("没有可用输入流（列表大小 \(size) 字节）") }
        let uid = try string(id, kAudioDevicePropertyDeviceUID, "读取输入设备 UID")
        let name = (try? string(id, kAudioObjectPropertyName, "读取输入设备名称")) ?? "未命名麦克风"
        return (InputDevice(uid: uid, name: name), count)
    }

    nonisolated private func number(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ step: String,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> UInt32 {
        var address = property(selector, scope: scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        guard status == noErr else { throw InputError.read(step, status) }
        return value
    }

    private func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ step: String) throws -> String {
        var address = property(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        guard status == noErr else { throw InputError.read(step, status) }
        guard let name = value?.takeRetainedValue() as String?, !name.isEmpty else {
            throw InputError.invalid("\(step)时返回空值")
        }
        return name
    }
}
#endif
