public enum LineKind: String, CaseIterable, Sendable {
    case ethernet, iphoneUSB, wifi, hotspot, bluetooth, other, tunnel
}

public struct NetworkLine: Identifiable, Equatable, Sendable {
    public var id: String { device }
    public let device: String
    public let kind: LineKind
    public let hasAddress: Bool
    public let gateway: String?
    public let metered: Bool

    public init(device: String, kind: LineKind, hasAddress: Bool,
                gateway: String? = nil, metered: Bool = false) {
        self.device = device
        self.kind = kind
        self.hasAddress = hasAddress
        self.gateway = gateway
        self.metered = metered
    }
}

public struct NetworkSnapshot: Equatable, Sendable {
    public let lines: [NetworkLine]
    public let primary: String?
    public let proxyEnabled: Bool
    public let tunnelActive: Bool
    public let constrained: Bool

    public init(lines: [NetworkLine], primary: String?, proxyEnabled: Bool = false,
                tunnelActive: Bool = false, constrained: Bool = false) {
        self.lines = lines
        self.primary = primary
        self.proxyEnabled = proxyEnabled
        self.tunnelActive = tunnelActive
        self.constrained = constrained
    }
}

public enum ProbeResult: Equatable, Sendable {
    case success(Int) // milliseconds
    case httpStatus(Int)
    case timeout, failed, unavailable
}
