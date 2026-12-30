import AppKit
import IOKit.hidsystem

public enum KeyMap {
    private static let modifiers: [CGKeyCode: (name: String, flag: CGEventFlags, side: UInt64)] = [
        0x36: ("右 Command", .maskCommand, UInt64(NX_DEVICERCMDKEYMASK)),
        0x37: ("左 Command", .maskCommand, UInt64(NX_DEVICELCMDKEYMASK)),
        0x38: ("左 Shift", .maskShift, UInt64(NX_DEVICELSHIFTKEYMASK)),
        0x3A: ("左 Option", .maskAlternate, UInt64(NX_DEVICELALTKEYMASK)),
        0x3B: ("左 Control", .maskControl, UInt64(NX_DEVICELCTLKEYMASK)),
        0x3C: ("右 Shift", .maskShift, UInt64(NX_DEVICERSHIFTKEYMASK)),
        0x3D: ("右 Option", .maskAlternate, UInt64(NX_DEVICERALTKEYMASK)),
        0x3E: ("右 Control", .maskControl, UInt64(NX_DEVICERCTLKEYMASK)),
        0x3F: ("Fn", .maskSecondaryFn, 0),
    ]

    // HIToolbox/Events.h 中的物理键位。显示基础键名，不随输入法或 Shift 改变。
    private static let names: [CGKeyCode: String] = [
        0x00: "A", 0x01: "S", 0x02: "D", 0x03: "F", 0x04: "H", 0x05: "G", 0x06: "Z", 0x07: "X",
        0x08: "C", 0x09: "V", 0x0A: "§", 0x0B: "B", 0x0C: "Q", 0x0D: "W", 0x0E: "E", 0x0F: "R",
        0x10: "Y", 0x11: "T", 0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x16: "6", 0x17: "5",
        0x18: "=", 0x19: "9", 0x1A: "7", 0x1B: "-", 0x1C: "8", 0x1D: "0", 0x1E: "]", 0x1F: "O",
        0x20: "U", 0x21: "[", 0x22: "I", 0x23: "P", 0x24: "Enter", 0x25: "L", 0x26: "J", 0x27: "'",
        0x28: "K", 0x29: ";", 0x2A: "\\", 0x2B: ",", 0x2C: "/", 0x2D: "N", 0x2E: "M", 0x2F: ".",
        0x30: "Tab", 0x31: "空格", 0x32: "`", 0x33: "Delete", 0x35: "Esc",
        0x40: "F17", 0x41: "小键盘 .", 0x43: "小键盘 *", 0x45: "小键盘 +", 0x47: "Clear",
        0x4B: "小键盘 /", 0x4C: "小键盘 Enter", 0x4E: "小键盘 -", 0x4F: "F18", 0x50: "F19",
        0x51: "小键盘 =", 0x52: "小键盘 0", 0x53: "小键盘 1", 0x54: "小键盘 2", 0x55: "小键盘 3",
        0x56: "小键盘 4", 0x57: "小键盘 5", 0x58: "小键盘 6", 0x59: "小键盘 7", 0x5A: "F20",
        0x5B: "小键盘 8", 0x5C: "小键盘 9", 0x5D: "¥", 0x5E: "_", 0x5F: "小键盘 ,",
        0x60: "F5", 0x61: "F6", 0x62: "F7", 0x63: "F3", 0x64: "F8", 0x65: "F9", 0x67: "F11",
        0x69: "F13", 0x6A: "F16", 0x6B: "F14", 0x6D: "F10", 0x6F: "F12", 0x71: "F15",
        0x72: "Help", 0x73: "Home", 0x74: "Page Up", 0x75: "Forward Delete", 0x76: "F4",
        0x77: "End", 0x78: "F2", 0x79: "Page Down", 0x7A: "F1", 0x7B: "←", 0x7C: "→",
        0x7D: "↓", 0x7E: "↑",
    ]

    public static func name(_ code: CGKeyCode) -> String {
        modifiers[code]?.name ?? names[code] ?? "未知键 \(code)"
    }

    public static func title(_ codes: [CGKeyCode]) -> String {
        codes.map(name).joined(separator: " + ")
    }

    public static func isSupported(_ code: CGKeyCode) -> Bool {
        modifiers[code] != nil || names[code] != nil
    }

    public static func modifier(_ code: CGKeyCode) -> CGEventFlags? { modifiers[code]?.flag }
    public static func sideMask(_ code: CGKeyCode) -> UInt64 { modifiers[code]?.side ?? 0 }

    private static func familyMask(_ flag: CGEventFlags) -> UInt64 {
        modifiers.values.reduce(0) { bits, key in key.flag == flag ? bits | key.side : bits }
    }

    public static func isModifierDown(_ code: CGKeyCode, flags: CGEventFlags) -> Bool {
        guard let key = modifiers[code] else { return false }
        // 同类修饰键有左右标志时以该侧为准，否则回退到通用标志（含 Fn）。
        if flags.rawValue & familyMask(key.flag) != 0 {
            return flags.rawValue & key.side != 0
        }
        return flags.contains(key.flag)
    }

    public static func removingModifier(_ code: CGKeyCode, from flags: CGEventFlags) -> CGEventFlags {
        guard let key = modifiers[code] else { return flags }
        var remaining = CGEventFlags(rawValue: flags.rawValue & ~key.side)
        if remaining.rawValue & familyMask(key.flag) == 0 {
            remaining.remove(key.flag)
        }
        return remaining
    }
}

public struct ShortcutRecorder {
    public private(set) var held: [CGKeyCode] = []
    private var chord: [CGKeyCode] = []
    private var invalid = false

    public init() {}

    public mutating func consume(_ event: NSEvent) -> [CGKeyCode]? {
        let down: Bool
        switch event.type {
        case .keyDown:
            guard !event.isARepeat else { return nil }
            down = true
        case .keyUp:
            down = false
        case .flagsChanged:
            guard KeyMap.modifier(event.keyCode) != nil else {
                if !held.isEmpty { invalid = true }
                return nil
            }
            let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
            down = KeyMap.isModifierDown(event.keyCode, flags: flags)
        default:
            return nil
        }

        let code = event.keyCode
        if down {
            guard !held.contains(code) else { return nil }
            // 一组按键只接受修饰键和末尾的一个普通键，不能截取不支持的组合。
            if !KeyMap.isSupported(code) || chord.count != held.count ||
                chord.contains(where: { KeyMap.modifier($0) == nil }) {
                invalid = true
            }
            // Some event producers encode modifiers only on the ordinary key.
            // Preserve explicitly recorded sides. Generic-only flags use the left key.
            if event.type == .keyDown && KeyMap.modifier(code) == nil {
                let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
                for pair: (CGKeyCode, CGKeyCode) in [(59, 62), (58, 61), (56, 60), (55, 54)] {
                    guard let flag = KeyMap.modifier(pair.0), flags.contains(flag),
                          !held.contains(pair.0), !held.contains(pair.1) else { continue }
                    let modifier = flags.rawValue & KeyMap.sideMask(pair.1) != 0 ? pair.1 : pair.0
                    chord.append(modifier)
                }
            }
            held.append(code)
            chord.append(code)
            return nil
        }

        guard let index = held.firstIndex(of: code) else { return nil }
        held.remove(at: index)
        guard held.isEmpty else { return nil }
        defer { self = ShortcutRecorder() }
        return invalid ? nil : chord
    }
}
