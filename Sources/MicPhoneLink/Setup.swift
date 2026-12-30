import Foundation

public enum SetupMode: String, CaseIterable, Codable, Sendable {
    case voice, wireless, keyboard

    public var title: String {
        switch self {
        case .voice: "语音输入"
        case .wireless: "无线麦克风"
        case .keyboard: "键盘遥控"
        }
    }

    public var needsKeys: Bool { self != .wireless }
    public var needsAudio: Bool { self != .keyboard }
}

public enum MicrophonePermission: String, Codable, Sendable {
    case unknown, granted, denied
}

#if os(macOS)
/// Recomputed from the live capabilities. An opened settings page is never proof
/// of consent, and an installed driver still needs a usable audio endpoint.
public struct MacPermissionPlan {
    public enum Step: String {
        case network = "本地网络"
        case keyboard = "模拟按键"
        case driver = "虚拟麦克风"
    }

    public let steps: [Step]
    private let ready: Set<Step>
    public var next: Step? { steps.first { !complete($0) } }
    public func complete(_ step: Step) -> Bool { ready.contains(step) }

    public init(mode: SetupMode, network: Bool, keyboard: Bool, driver: Bool) {
        var required: [Step] = [.network]
        if mode.needsKeys { required.append(.keyboard) }
        if mode.needsAudio { required.append(.driver) }
        steps = required
        ready = Set(required.filter {
            switch $0 {
            case .network: network
            case .keyboard: keyboard
            case .driver: driver
            }
        })
    }
}
#endif

/// Advisory information from the paired phone. It never authorizes a key or opens audio.
public struct PhoneSetup: Codable, Equatable, Sendable {
    public let mode: SetupMode
    public let microphone: MicrophonePermission
    public let armed: Bool
}

/// A single main-button hold or wireless recording, scoped to the current connection.
public struct DeviceTrial: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let mode: SetupMode
    public let keyLabel: String
    let stream: UUID?
    let press: UInt64?
    public internal(set) var reception: MacReception = .waiting
    public internal(set) var usage: InputUsage?
    public internal(set) var released = false
    public internal(set) var heldSeconds: TimeInterval?
    public enum ReleaseCheck: Equatable, Sendable {
        case confirmed
        case warning(String)
    }
    public internal(set) var releaseCheck: ReleaseCheck?
    public internal(set) var cancelled = false
}
