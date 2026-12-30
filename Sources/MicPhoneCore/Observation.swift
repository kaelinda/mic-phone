import CoreGraphics
import Foundation

public enum EventDecoder {
    public static func isDown(type: CGEventType, code: CGKeyCode, flags: CGEventFlags) -> Bool? {
        switch type {
        case .keyDown: return true
        case .keyUp: return false
        case .flagsChanged where KeyMap.modifier(code) != nil:
            return KeyMap.isModifierDown(code, flags: flags)
        default: return nil
        }
    }
}

/// 只使用接收窗口的事件和时间，不依赖发键端的状态。
public struct KeyObservation {
    private let expected: [CGKeyCode]
    private var startedAt: TimeInterval?
    public private(set) var held: [CGKeyCode] = []
    public private(set) var duration: TimeInterval?
    public private(set) var issue: String?

    public var completed: Bool { duration != nil && held.isEmpty }
    public var passed: Bool { completed && issue == nil }

    public init(expected: [CGKeyCode]) {
        self.expected = expected
    }

    public mutating func receive(code: CGKeyCode, down: Bool, at time: TimeInterval, isRepeat: Bool = false) {
        if isRepeat {
            issue = issue ?? "收到自动重复事件"
            return
        }
        if down {
            guard !held.contains(code) else {
                issue = issue ?? "同一按键重复按下"
                return
            }
            held.append(code)
            if duration != nil || !expected.starts(with: held) {
                issue = issue ?? "按下顺序或键位与预期不符"
            }
            // 组合键的保持区间从最后一颗目标键按下开始，到第一颗松开结束。
            if startedAt == nil && expected.allSatisfy(held.contains) {
                startedAt = time
            }
        } else {
            guard let index = held.firstIndex(of: code) else {
                issue = issue ?? "收到未按下按键的释放事件"
                return
            }
            if index != held.count - 1 {
                issue = issue ?? "组合键未按逆序释放"
            }
            held.remove(at: index)
            guard let startedAt else {
                issue = issue ?? "组合键尚未全部按下就已释放"
                return
            }
            if duration == nil {
                duration = time - startedAt
                if time < startedAt {
                    issue = issue ?? "接收时间顺序异常"
                }
            }
        }
    }
}
