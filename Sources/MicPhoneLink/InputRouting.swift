#if os(macOS)
import Combine
import Foundation

struct InputDevice: Equatable, Codable, Sendable {
    let uid: String
    let name: String
}

enum InputChange { case devices, usage }

@MainActor
protocol InputHardware: AnyObject {
    func current() -> InputDevice?
    func device(uid: String) -> InputDevice?
    func builtInInput() -> InputDevice?
    var micPhoneInUse: Bool { get }
    func select(uid: String) throws
    func observe(_ change: @escaping @MainActor (InputChange) -> Void) throws
}

public enum InputRecovery: Equatable {
    public struct Target: Equatable {
        fileprivate let device: InputDevice
        public let isOriginal: Bool
        public let failed: Bool
        public var name: String { device.name }
    }

    case needsInput(Target?)
    case appUsingMicPhone
    case restored(String)

    public var target: Target? {
        if case .needsInput(let target) = self { return target }
        return nil
    }
}

/// Only the Mac app opts in. Probes and other users of MacRemote never change
/// the default input simply by opening a virtual microphone.
@MainActor
public final class InputRouting: ObservableObject {
    static let microphone = "local.micphone.input"
    private static let preferenceKey = "automaticMicrophone.v1"
    private static let recoveryKey = "inputRecovery.v1"

    @Published public var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            defaults.set(enabled, forKey: Self.preferenceKey)
            remote?.diagnostics.record("输入", enabled ? "开启自动切换" : "关闭自动切换")
            refresh()
            if enabled { beginIfNeeded() }
            else if record == nil && !overridden && observing { notice = nil }
        }
    }
    @Published public private(set) var currentName = "未检测到输入设备"
    @Published public private(set) var currentIsMicPhone = false
    @Published public private(set) var isRetrying = false
    @Published public private(set) var notice: String? {
        didSet {
            if let notice, notice != oldValue { remote?.diagnostics.record("输入", notice, failed: !overridden) }
        }
    }
    private(set) var hasCurrentInput = false
    @Published public private(set) var restoreName: String?
    @Published public private(set) var canRestore = false
    @Published public private(set) var recovery: InputRecovery?

    private enum Phase: String, Codable {
        case switching, owned, restoring, manual
        case switchUnconfirmed, restoreUnconfirmed
    }
    private struct Record: Codable {
        let original: InputDevice
        let phase: Phase
    }

    private let hardware: InputHardware
    private let defaults: UserDefaults
    private weak var remote: MacRemote?
    private var record: Record?
    private var changes: AnyCancellable?
    private var verification: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retrySource: String?
    private var retriesLeft = 0
    private var observing = false
    private var connected = false
    private var streaming = false
    private var connecting = false
    private var overridden = false
    private var alreadySelected = false
    private var replacement: InputDevice?
    private var failedInput: String?
    private var restoredUID: String?
    private var confirmation: Task<Void, Never>?
    private var readerCheck: Task<Void, Never>?

    public var isChanging: Bool { record?.phase == .switching || record?.phase == .restoring || replacement != nil }
    private var wantsMic: Bool { connected && streaming && enabled && !overridden && observing }

    public convenience init() {
        self.init(hardware: SystemInput(), defaults: .standard)
    }

    init(hardware: InputHardware, defaults: UserDefaults) {
        self.hardware = hardware
        self.defaults = defaults
        enabled = defaults.object(forKey: Self.preferenceKey) as? Bool ?? true
        if let data = defaults.data(forKey: Self.recoveryKey),
           let saved = try? JSONDecoder().decode(Record.self, from: data) {
            // Across launches we cannot prove the user didn't select Mic Phone.
            record = Record(original: saved.original, phase: .manual)
            notice = "上次退出时未确认恢复，请检查当前输入。"
        }
        do {
            try hardware.observe { [weak self] event in
                self?.refresh()
                if event == .devices { self?.remote?.refreshAudioAvailability() }
            }
            observing = true
        } catch {
            notice = "无法监听默认输入，请在声音设置中手动选择。"
        }
        refresh()
    }

    public func follow(_ remote: MacRemote) {
        self.remote = remote
        remote.inputRouting = self
        if let notice { remote.diagnostics.record("输入", notice, failed: true) }
        changes = remote.$connected.combineLatest(remote.$audioState)
            .sink { [weak self] connected, state in
                self?.update(connected: connected, streaming: state == .streaming, connecting: state == .connecting)
            }
    }

    public func finishPendingChanges() async {
        // A late switch may start a second request to restore the old input.
        while let pending = verification ?? retry { await pending.value }
    }

    func update(connected: Bool, streaming: Bool, connecting: Bool = false) {
        let starting = connected && streaming && !self.streaming
        self.connected = connected
        self.streaming = connected && streaming
        self.connecting = connected && connecting
        if !connected {
            overridden = false
            if record == nil && observing { notice = nil }
        }
        refresh()
        if starting { beginIfNeeded() }
    }

    private func beginIfNeeded() {
        guard wantsMic, !isChanging, !isRetrying else { return }
        let source = hardware.current()?.uid
        // A new start may retry a timed-out request if its source is unchanged.
        if let record, record.phase == .switchUnconfirmed,
           source == record.original.uid { save(nil) }
        // A manual recovery record cannot provide a default input by itself.
        guard record == nil || source == nil else { return }
        retriesLeft = 4
        attemptSwitch(from: source)
    }

    private func attemptSwitch(from source: String?) {
        guard wantsMic else { return }
        notice = nil
        let current = readCurrent()
        if current?.uid == Self.microphone {
            alreadySelected = record == nil
            refresh()
            return
        }
        // HAL doesn't tell us who selected a new UID. Preserve it even if
        // there was no default when our first attempt failed.
        if let current, current.uid != source { return respectExternalChange() }
        guard hardware.device(uid: Self.microphone) != nil else {
            return retrySwitch(from: source, failure: "输入设备不可用，请在声音设置中检查。")
        }
        if let current {
            guard hardware.device(uid: current.uid) != nil else {
                return retrySwitch(from: source, failure: "无法确认原麦克风，请手动选择输入。")
            }
            request(.switching, original: current)
            return
        }

        // Continuity can leave the Mac without any default input. There is no
        // new original UID to save; keep any pre-existing recovery record.
        guard hardware.current() == nil else { return refresh() }
        do {
            try hardware.select(uid: Self.microphone)
            if hardware.current()?.uid == Self.microphone {
                alreadySelected = record == nil
                return refresh()
            }
            retrySwitch(from: source, failure: "未确认切换结果，请检查当前输入。")
        } catch {
            remote?.diagnostics.record("输入", error.localizedDescription, failed: true)
            retrySwitch(from: source, failure: "未能切换到 Mic Phone，请手动选择输入。")
        }
    }

    private func retrySwitch(from source: String?, failure: String) {
        guard !isRetrying else { return }
        guard wantsMic, retriesLeft > 0 else {
            notice = failure
            return
        }
        retriesLeft -= 1
        retrySource = source
        isRetrying = true
        notice = "正在重试切换到 Mic Phone…"
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.stopRetry()
            self.attemptSwitch(from: source)
        }
    }

    private func stopRetry() {
        retry?.cancel()
        retry = nil
        retrySource = nil
        isRetrying = false
        notice = nil
    }

    private func readCurrent() -> InputDevice? {
        let current = hardware.current()
        if currentIsMicPhone != (current?.uid == Self.microphone) || hasCurrentInput != (current != nil) {
            let name = current == nil ? "未检测到" : (current?.uid == Self.microphone ? "Mic Phone" : "其他设备")
            remote?.diagnostics.record("输入", "系统默认输入 · " + name)
        }
        hasCurrentInput = current != nil
        currentName = current?.name ?? "未检测到输入设备"
        currentIsMicPhone = current?.uid == Self.microphone
        return current
    }

    /// Read the current UID even on a device-list notification. In particular,
    /// an old callback is never evidence that our latest write succeeded.
    public func refresh() {
        let current = readCurrent()
        defer { updateRecovery() }
        if current?.uid != restoredUID { restoredUID = nil }
        if let replacement {
            // An explicit alternative is never saved as the pre-session microphone.
            if let current, !currentIsMicPhone {
                self.replacement = nil
                respectExternalChange()
                if current.uid == replacement.uid { confirmRestore(current) }
            }
            return
        }
        if isRetrying {
            if let current, !currentIsMicPhone && current.uid != retrySource {
                return respectExternalChange()
            }
            if currentIsMicPhone || !wantsMic {
                stopRetry()
                alreadySelected = currentIsMicPhone && record == nil
            } else {
                return
            }
        }
        if current == nil && wantsMic && (alreadySelected || record?.phase == .owned) {
            return retrySwitch(from: nil, failure: "无法确认当前输入，请检查声音设置。")
        }
        guard let record else {
            if failedInput != nil && current != nil && !currentIsMicPhone { notice = nil }
            if alreadySelected && current != nil && !currentIsMicPhone { respectExternalChange() }
            if currentIsMicPhone && wantsMic { notice = nil }
            if !wantsMic { alreadySelected = false }
            return
        }
        let original = record.original
        guard let current else {
            if !isChanging && record.phase != .switchUnconfirmed {
                offerRecovery(original, "无法确认当前输入，请检查声音设置。")
            }
            return
        }
        if current.uid != Self.microphone {
            if current.uid == original.uid {
                if record.phase == .switching || record.phase == .switchUnconfirmed { return }
                if record.phase == .restoring || record.phase == .restoreUnconfirmed {
                    save(nil)
                    notice = overridden ? "已保留你的选择，本次连接不再自动切换。" : nil
                    // A new stream or an explicit re-enable can arrive mid-restore.
                    if record.phase == .restoring { beginIfNeeded() }
                    confirmRestore(current)
                    return
                }
            }
            respectExternalChange()
            return
        }

        switch record.phase {
        case .switching:
            save(Record(original: original, phase: .owned))
            fallthrough
        case .owned:
            if !wantsMic { restoreOriginal(original) }
        case .restoring:
            break
        case .switchUnconfirmed:
            offerRecovery(original, "系统延迟切换了麦克风，请确认是否恢复。")
        case .manual, .restoreUnconfirmed:
            restoreName = original.name
            canRestore = hardware.device(uid: original.uid) != nil
        }
    }

    private var audioInactive: Bool { !streaming && !connecting && !isChanging }

    private func updateRecovery() {
        // Voice standby is an active audio session even between two phrases.
        // Some apps take a moment to let go of the virtual input after a switch.
        let inUse = audioInactive && hasCurrentInput && !currentIsMicPhone && hardware.micPhoneInUse
        if !inUse {
            readerCheck?.cancel()
            readerCheck = nil
        } else if readerCheck == nil && recovery != .appUsingMicPhone {
            readerCheck = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                // Re-read the default too, in case its notification is still in flight.
                self.refresh()
                guard !Task.isCancelled else { return }
                self.readerCheck = nil
                self.recovery = .appUsingMicPhone
            }
        }
        var next: InputRecovery?
        if audioInactive && currentIsMicPhone {
            let original = record.flatMap { hardware.device(uid: $0.original.uid) }
            let target = (original ?? hardware.builtInInput()).map {
                InputRecovery.Target(device: $0, isOriginal: original != nil, failed: $0.uid == failedInput)
            }
            next = .needsInput(target)
        } else if inUse && recovery == .appUsingMicPhone {
            next = .appUsingMicPhone
        } else if audioInactive && restoredUID != nil, case .restored = recovery {
            return
        }
        if next?.target?.failed != true { failedInput = nil }
        if next != recovery { recovery = next }
    }

    private func confirmRestore(_ device: InputDevice) {
        guard audioInactive else { return }
        restoredUID = device.uid
        confirmation?.cancel()
        recovery = .restored(device.name)
        confirmation = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if case .restored = self?.recovery { self?.recovery = nil }
        }
    }

    public func choose(_ target: InputRecovery.Target) {
        // The user may have changed devices or restarted capture since the banner appeared.
        refresh()
        guard recovery?.target == target, hardware.current()?.uid == Self.microphone else { return }
        if target.isOriginal { return restore() }
        replacement = target.device
        if connected { overridden = true }
        notice = nil
        updateRecovery()
        verifyChange { [weak self] in
            self?.replacementFailed()
        }
        do {
            try hardware.select(uid: target.device.uid)
            refresh()
        } catch {
            replacementFailed()
        }
    }

    private func replacementFailed() {
        verification?.cancel()
        verification = nil
        failedInput = replacement?.uid
        replacement = nil
        notice = "未能切换到内置麦克风，请在声音设置中选择。"
        refresh()
    }

    public func restore() {
        refresh()
        guard let record, canRestore, !isChanging else { return }
        if connected { overridden = true }
        restoreOriginal(record.original)
    }

    private func restoreOriginal(_ original: InputDevice) {
        guard hardware.device(uid: original.uid) != nil else {
            offerRecovery(original, "原麦克风已断开，请重新连接或手动选择。")
            return
        }
        request(.restoring, original: original)
    }

    private func respectExternalChange() {
        if isRetrying { stopRetry() }
        save(nil)
        alreadySelected = false
        overridden = connected
        notice = connected ? "已保留你的选择，本次连接不再自动切换。" : nil
    }

    private func request(_ phase: Phase, original: InputDevice) {
        let switching = phase == .switching
        let source = switching ? original.uid : Self.microphone
        let current = hardware.current()
        if switching && current == nil {
            return retrySwitch(from: source, failure: "无法确认原麦克风，请手动选择输入。")
        }
        guard current?.uid == source else { return respectExternalChange() }
        save(Record(original: original, phase: phase))
        notice = nil
        updateRecovery()
        // Arm first: the notification can arrive either side of the setter.
        // A new operation cancels this one, including its readback deadline.
        verifyChange { [weak self] in
            // An accepted write without confirmation may complete late.
            // Keep the original UID for manual recovery, never claim ownership.
            if !switching { self?.failedInput = original.uid }
            self?.save(Record(original: original, phase: switching ? .switchUnconfirmed : .restoreUnconfirmed))
            self?.notice = "未确认切换结果，请检查当前输入。"
            if let self, switching && self.wantsMic {
                self.retrySwitch(from: source, failure: "未确认切换结果，请检查当前输入。")
            }
            self?.refresh()
        }
        do {
            try hardware.select(uid: switching ? Self.microphone : original.uid)
            refresh()
        } catch {
            remote?.diagnostics.record("输入", error.localizedDescription, failed: true)
            if switching {
                save(nil)
                retrySwitch(from: source, failure: "未能切换到 Mic Phone，请手动选择输入。")
            } else {
                failedInput = original.uid
                offerRecovery(original, "未能恢复原麦克风，请重试或手动选择。")
                refresh()
            }
        }
    }

    private func verifyChange(onTimeout: @escaping @MainActor () -> Void) {
        verification?.cancel()
        verification = Task { [weak self] in
            for _ in 0..<20 {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.refresh()
            }
            if !Task.isCancelled { onTimeout() }
        }
    }

    private func offerRecovery(_ original: InputDevice, _ reason: String) {
        save(Record(original: original, phase: .manual))
        notice = reason
        restoreName = original.name
        canRestore = hardware.current()?.uid == Self.microphone && hardware.device(uid: original.uid) != nil
    }

    private func save(_ value: Record?) {
        verification?.cancel()
        verification = nil
        record = value
        restoreName = nil
        canRestore = false
        if let value, let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: Self.recoveryKey)
        } else {
            defaults.removeObject(forKey: Self.recoveryKey)
        }
    }
}
#endif
