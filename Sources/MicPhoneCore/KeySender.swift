import CoreGraphics
import Foundation

public enum KeyFailure: LocalizedError, Equatable {
    case permission, busy, invalid, creation, releaseUnconfirmed, suspended, noTarget, recording, localTest
    case physical(CGKeyCode)
    case skydiveUnavailable

    public var errorDescription: String? {
        switch self {
        case .permission: return "请先允许 Mic Phone 模拟按键"
        case .busy: return "上次按键尚未释放，请先松开"
        case .suspended: return "Mac 已锁定或休眠，请解锁后重试"
        case .noTarget: return "未找到可接收按键的前台应用，请点一下输入框"
        case .skydiveUnavailable: return "请先唤起 Mac 上的 Skydive"
        case .recording: return "Mac 正在录制快捷键，请先停止录制"
        case .localTest: return "Mac 正在进行按键测试，请等待测试结束"
        case .invalid: return "请选择一个支持的按键或组合键"
        case .physical(let code): return "系统仍检测到 \(KeyMap.name(code)) 按下，请轻按并松开对应实体键"
        case .creation: return "无法创建键盘事件"
        case .releaseUnconfirmed: return "释放未确认。请恢复权限并重试，或按下再松开对应实体键。"
        }
    }
}

/// Only the main actor mutates the held chord. No timers or repeat events are
/// needed to sustain a press. The owner decides when to release it.
@MainActor
public final class KeySender {
    public private(set) var held: [CGKeyCode] = []
    public private(set) var tag: Int64 = 0
    public private(set) var delivery: CGEventTapLocation = .cgSessionEventTap

    private let source: CGEventSource?
    private let post: (CGEvent, CGEventTapLocation) -> Void
    private let permitted: () -> Bool
    private let physicalKey: (CGKeyCode) -> Bool
    private let physicalFlags: () -> CGEventFlags
    private var verification: Task<Void, Never>?
    private var pendingRelease: (codes: [CGKeyCode], deadline: ContinuousClock.Instant)?
    var readState: ((CGEventSourceStateID, CGKeyCode) -> Bool)?
    public enum Verification { case retried, confirmed, failed }
    public var onVerification: ((String, Verification) -> Void)?

    private static func isDown(_ state: CGEventSourceStateID, _ code: CGKeyCode) -> Bool {
        if KeyMap.modifier(code) != nil {
            return KeyMap.isModifierDown(code, flags: CGEventSource.flagsState(state))
        }
        return CGEventSource.keyState(state, key: code)
    }

    public convenience init(targetPID: pid_t? = nil) {
        self.init(
            permitted: { CGPreflightPostEventAccess() },
            physicalKey: { Self.isDown(.hidSystemState, $0) },
            physicalFlags: { CGEventSource.flagsState(.hidSystemState) },
            post: { event, tap in
                if let targetPID {
                    event.postToPid(targetPID)
                } else {
                    event.post(tap: tap)
                }
            }
        )
        // A PID-targeted test doesn't drive the system keyboard.
        if targetPID == nil { readState = Self.isDown }
    }

    init(permitted: @escaping () -> Bool,
         physicalKey: @escaping (CGKeyCode) -> Bool,
         physicalFlags: @escaping () -> CGEventFlags,
         post: @escaping (CGEvent, CGEventTapLocation) -> Void) {
        self.source = CGEventSource(stateID: .privateState)
        self.permitted = permitted
        self.physicalKey = physicalKey
        self.physicalFlags = physicalFlags
        self.post = post
    }

    public func press(_ codes: [CGKeyCode], forInputMethod: Bool = false) throws {
        guard held.isEmpty else { throw KeyFailure.busy }
        guard !codes.isEmpty, codes.allSatisfy(KeyMap.isSupported),
              Set(codes).count == codes.count,
              codes.dropLast().allSatisfy({ KeyMap.modifier($0) != nil })
        else { throw KeyFailure.invalid }
        guard permitted() else { throw KeyFailure.permission }
        if let conflict = codes.first(where: physicalKey) { throw KeyFailure.physical(conflict) }
        try finishPreviousRelease(before: codes)
        tag = Int64.random(in: 1...Int64.max)
        let baseline = physicalFlags()
        // Construct the entire down sequence before posting the first event.
        let events = try codes.indices.map { index in
            try event(codes[index], down: true, flags: flags(baseline, adding: codes[...index]))
        }
        // Some IMEs listen for standalone Fn, right Control and right Command
        // before the session tap. Keep the same route through release retries.
        let usesHID = forInputMethod && (codes == [0x3F] || codes == [0x3E] || codes == [0x36])
        delivery = usesHID ? .cghidEventTap : .cgSessionEventTap
        held = codes
        for event in events { post(event, delivery) }
    }

    public func release() throws {
        guard !held.isEmpty else { return }
        guard permitted() else { throw KeyFailure.releaseUnconfirmed }
        let released = held
        // Preserve unrelated physical modifiers, including the opposite side.
        let baseline = held.reduce(physicalFlags()) { KeyMap.removingModifier($1, from: $0) }
        while let code = held.last {
            let up = try event(code, down: false, flags: flags(baseline, adding: held.dropLast()))
            post(up, delivery)
            held.removeLast()
        }
        verifyRelease(released)
    }

    public func cancelVerification() {
        verification?.cancel()
        verification = nil
        pendingRelease = nil
    }

    private var privateState: CGEventSourceStateID? {
        guard let id = source?.sourceStateID, id != .combinedSessionState,
              id != .hidSystemState, id != .privateState else { return nil }
        return id
    }

    // A different shortcut may arrive before the deferred check. Retire only
    // old keys while the original tag and tap are still current, never after
    // posting the new down. Repeated keys transfer to the new hold.
    private func finishPreviousRelease(before codes: [CGKeyCode]) throws {
        let previous = pendingRelease
        cancelVerification()
        guard let previous, ContinuousClock.now < previous.deadline,
              let own = privateState, let readState else { return }
        let residual = previous.codes.filter {
            !codes.contains($0) && readState(own, $0) && !physicalKey($0)
        }
        if !residual.isEmpty { try retryRelease(residual) }
    }

    private func verifyRelease(_ codes: [CGKeyCode]) {
        guard let readState, let own = privateState else { return }
        let originalTag = tag
        let label = KeyMap.title(codes)
        let deadline = ContinuousClock.now + .milliseconds(500)
        pendingRelease = (codes, deadline)
        // Posting an event is asynchronous. Never delay the initial up or the
        // phone's acknowledgement while waiting for the source tables to settle.
        verification = Task { [weak self] in
            defer {
                if !Task.isCancelled, self?.tag == originalTag { self?.pendingRelease = nil }
            }
            for (step, delay) in [55, 85, 100].enumerated() {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, !Task.isCancelled, self.tag == originalTag, self.held.isEmpty else { return }
                let residual = codes.filter { readState(own, $0) }
                let hardware = codes.filter(self.physicalKey)
                let session = codes.filter { readState(.combinedSessionState, $0) }
                if residual.isEmpty && hardware.isEmpty && session.isEmpty {
                    self.onVerification?("\(label) · 系统已松开", .confirmed)
                    return
                }
                if step == 0 { continue }
                // A combined-session flag alone could belong to another app.
                // Only retry our own stuck ups, once, in the original order.
                let retry = residual.filter { !hardware.contains($0) }
                if step == 1 && !retry.isEmpty && self.permitted() {
                    guard ContinuousClock.now < deadline else {
                        self.onVerification?("\(label) · 松键校验超时，跳过补发", .failed)
                        return
                    }
                    self.pendingRelease = nil
                    do {
                        try self.retryRelease(retry)
                    } catch {
                        self.onVerification?("\(label) · 补发松键失败，请检查权限", .failed)
                        return
                    }
                    continue
                }
                let reason: String
                if !hardware.isEmpty {
                    reason = "实体键盘状态仍为按下，未强制松键"
                } else if !residual.isEmpty {
                    reason = self.permitted() ? "模拟键仍未松开" : "未获授权，无法补发松键"
                } else {
                    reason = "仅系统会话仍按下，未强制松键"
                }
                self.onVerification?("\(label) · \(reason)，请轻按并松开对应实体键", .failed)
                return
            }
        }
    }

    private func retryRelease(_ residual: [CGKeyCode]) throws {
        let baseline = residual.reduce(physicalFlags()) { KeyMap.removingModifier($1, from: $0) }
        for index in residual.indices.reversed() {
            let code = residual[index]
            let up = try event(code, down: false, flags: flags(baseline, adding: residual[..<index]))
            guard permitted(), !physicalKey(code) else { throw KeyFailure.releaseUnconfirmed }
            post(up, delivery)
        }
        onVerification?("\(KeyMap.title(residual)) · 检测到模拟键残留，已补发松键", .retried)
    }

    private func flags(_ base: CGEventFlags, adding codes: ArraySlice<CGKeyCode>) -> CGEventFlags {
        codes.reduce(base) { value, code in
            guard let flag = KeyMap.modifier(code) else { return value }
            return CGEventFlags(rawValue: value.rawValue | flag.rawValue | KeyMap.sideMask(code))
        }
    }

    private func event(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) throws -> CGEvent {
        guard let source,
              let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        else { throw KeyFailure.creation }
        if KeyMap.modifier(code) != nil { event.type = .flagsChanged }
        event.flags = flags
        event.setIntegerValueField(.eventSourceUserData, value: tag)
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        return event
    }
}
