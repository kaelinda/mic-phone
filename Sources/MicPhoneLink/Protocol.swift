import CryptoKit
import Foundation

public enum Trigger: String, Codable, CaseIterable, Sendable {
    case hold, toggle, tap
    public var label: String {
        switch self {
        case .hold: return "跟随手指"
        case .toggle: return "点击开关"
        case .tap: return "单击"
        }
    }
}

public struct RemoteButton: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var keyLabel: String
    public var trigger: Trigger
    public var codes: [UInt16]
    public var isMain: Bool { id == "main" }

    public static func cleanTitle(_ title: String) -> String? {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...12).contains(text.count), text.utf8.count <= 128,
              text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return text
    }

    public init(id: String, title: String, keyLabel: String, trigger: Trigger, codes: [UInt16]) {
        self.id = id
        self.title = title
        self.keyLabel = keyLabel
        self.trigger = trigger
        self.codes = codes
    }
}

public enum AuxiliaryEdit: Codable, Equatable, Sendable {
    case add(title: String, trigger: Trigger)
    case update(id: String, title: String, trigger: Trigger)
    case delete(id: String)
}

/// The phone chooses an operation. Only the Mac decides which keys to send.
public enum SkydiveAction: String, Codable, CaseIterable, Sendable {
    case open, voice, stop

    public var title: String {
        switch self {
        case .open: "唤起"
        case .voice: "切换语音"
        case .stop: "停止任务"
        }
    }

    var id: String { "skydive." + rawValue }

    #if os(macOS)
    var button: RemoteButton {
        let keys: ([UInt16], String) = switch self {
        case .open: ([59, 49], "Control + 空格")
        case .voice: ([55, 2], "Command + D")
        case .stop: ([53], "Esc × 2")
        }
        return RemoteButton(id: id, title: "Skydive " + title, keyLabel: keys.1, trigger: .tap, codes: keys.0)
    }
    #endif
}

struct Layout: Codable, Equatable {
    let version: UUID
    let buttons: [RemoteButton]
    // Older remotes ignore this field and continue to use the keyboard channel.
    var audioAvailable: Bool?
    var voiceAvailable: Bool?
    var skydiveEnabled: Bool?
    // The downlink can still work while the phone's replies are stalled.
    var waitingForHeartbeat: Bool?
    // Only Macs advertising presets accept selection requests. An unsolicited
    // layout change must never count as the reply to an in-flight selection.
    var presets: [ShortcutPreset]?
    var selectedPresetID: UUID?
    var selectionReply: UUID?

    init(_ buttons: [RemoteButton]) {
        self.buttons = buttons
        version = UUID()
    }

    func edited(_ edit: AuxiliaryEdit) -> Layout? {
        var updated = buttons
        switch edit {
        case let .add(title, trigger):
            guard updated.count < 13, let title = RemoteButton.cleanTitle(title) else { return nil }
            updated.append(RemoteButton(id: UUID().uuidString, title: title, keyLabel: "未设置", trigger: trigger, codes: []))
        case let .update(id, title, trigger):
            guard let index = updated.firstIndex(where: { $0.id == id && !$0.isMain }),
                  let title = RemoteButton.cleanTitle(title) else { return nil }
            updated[index].title = title
            updated[index].trigger = trigger
        case let .delete(id):
            guard let index = updated.firstIndex(where: { $0.id == id && !$0.isMain }) else { return nil }
            updated.remove(at: index)
        }
        return Layout(updated)
    }
}

let serviceType = "_micphone._tcp"
let wireVersion = 1

func newSecret() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

struct PairingCode: Codable {
    let version: Int
    let fingerprint: String
    let ticket: Data

    init(fingerprint: String) {
        self.version = wireVersion
        self.fingerprint = fingerprint
        ticket = newSecret()
    }

    func encoded() throws -> String { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) }

    static func parse(_ text: String) throws -> Self {
        guard text.utf8.count <= 1024,
              let qr = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
              qr.version == wireVersion, qr.ticket.count == 32,
              qr.fingerprint.utf8.count == 64, qr.fingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw LinkError.invalidCode }
        return qr
    }
}

enum LinkError: LocalizedError {
    case invalidCode, malformed, noAccess
    var errorDescription: String? {
        switch self {
        case .invalidCode: return "请扫描 Mac 上的 Mic Phone 配对二维码"
        case .malformed: return "连接数据异常，请重新连接"
        case .noAccess: return "设备无法安全保存配对信息"
        }
    }
}

enum Action: String, Codable { case begin, end, tap }
enum ResultKind: String, Codable { case pressed, released, rejected }
enum Failure: String, Codable { case auth, busy, disconnected, paused, protocolMismatch }

/// The system default, which a dictation app can override independently.
public struct MacInputStatus: Codable, Equatable, Sendable {
    public let name: String
    public let isMicPhone: Bool
    public let isChanging: Bool
    public let automatic: Bool
}

public enum MacReception: String, Codable, Sendable { case waiting, silent, signal }

/// Capturing a sound on the Mac and the input method reading that sound are
/// separate observations. Only the category travels to the paired phone.
public enum InputUsage: String, Codable, Sendable {
    case matched, builtIn, other, active, idle, unknown
}

struct AudioReceipt: Codable {
    let stream: UUID
    let press: UInt64?
    let reception: MacReception
    var usage: InputUsage?
}

enum GoodbyeReason: String, Codable {
    case manual, pairing, inactive, background, heartbeat
}

/// Only report the capture failure category, never device names or OS error text.
public enum CaptureIssue: String, Error, Codable, Sendable {
    case systemInterruption, mediaServicesLost, routeChanged, engineUnavailable
    case noInput, format, activationFailed, permissionDenied
}

enum Message: Codable {
    case hello(secret: Data, pairing: Bool, name: String)
    case welcome(name: String, token: Data?, layout: Layout, permission: Bool)
    case failed(Failure)
    // Optional heartbeat fields: older peers still exchange the same serial.
    case ping(UInt64, input: MacInputStatus? = nil, receipt: AudioReceipt? = nil)
    case pong(UInt64, held: UInt64?, setup: PhoneSetup? = nil)
    case action(Action, id: String, press: UInt64, version: UUID)
    case skydive(SkydiveAction, stream: UUID?, press: UInt64, version: UUID)
    case ack(UInt64, ResultKind, reason: String?)
    case edit(AuxiliaryEdit, version: UUID)
    case selectPreset(id: UUID, version: UUID)
    case layout(Layout, error: String?)
    case permission(Bool)
    case audioOpen(UUID)
    case voiceOpen(UUID)
    case voiceBegin(UUID, press: UInt64, version: UUID)
    case voiceEnd(press: UInt64, cancelled: Bool, issue: CaptureIssue? = nil)
    case audioTicket(UUID, Data)
    case audioBind(UUID, Data)
    case audioReady(UUID)
    // Absent on older peers and on deliberate stops. Never infer retry from localized text.
    case audioStop(UUID, reason: String?, retryable: Bool? = nil, issue: CaptureIssue? = nil)
    case goodbye(forget: Bool, reason: GoodbyeReason? = nil)
}

struct Packet: Codable {
    let version: Int
    let session: UUID?
    let sequence: UInt64
    let message: Message
}

struct SecretStore {
    let read: () throws -> Data?
    let write: (Data) throws -> Void
    let clear: () throws -> Void

    static func keychain(_ key: String) -> SecretStore {
        SecretStore(read: { try LinkSecurity.loadSecret(key) },
                    write: { try LinkSecurity.saveSecret($0, key: key) },
                    clear: { try LinkSecurity.deleteSecret(key) })
    }
}
