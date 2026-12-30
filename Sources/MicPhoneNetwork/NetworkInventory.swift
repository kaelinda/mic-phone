import Foundation
import Network
import SystemConfiguration

/// Read the live network state, not the list of previously configured services.
/// The latter can contain one iPhone USB entry for every phone ever connected.
public enum NetworkInventory {
    public static func read(path: NWPath) -> NetworkSnapshot {
        let patterns = [
            "State:/Network/Global/IPv[46]",
            "State:/Network/Interface/[^/]+/(Link|IPv[46])",
            "State:/Network/Service/[^/]+/IPv[46]"
        ]
        let state = SCDynamicStoreCopyMultiple(nil, nil, patterns as CFArray) as? [String: [String: Any]] ?? [:]
        let proxy = SCDynamicStoreCopyProxies(nil) as? [String: Any] ?? [:]
        var hardware: [String: LineKind] = [:]
        for interface in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
            guard let name = SCNetworkInterfaceGetBSDName(interface) as String?,
                  let type = SCNetworkInterfaceGetInterfaceType(interface) as String? else { continue }
            // Tethering is also exposed as Ethernet. Use the hardware label,
            // never a user-edited network service name or the Wi-Fi SSID.
            let label = SCNetworkInterfaceGetLocalizedDisplayName(interface) as String? ?? ""
            hardware[name] = classify(type: type, label: label)
        }
        for interface in path.availableInterfaces where hardware[interface.name] == nil {
            switch interface.type {
            case .wifi: hardware[interface.name] = .wifi
            case .wiredEthernet: hardware[interface.name] = .ethernet
            case .cellular: hardware[interface.name] = .hotspot
            default: break
            }
        }
        let available = path.status == .satisfied ? path.availableInterfaces.map(\.name) : []
        return snapshot(hardware: hardware, state: state, available: available,
                        expensive: path.isExpensive, constrained: path.isConstrained, proxy: proxy)
    }

    static func classify(type: String, label: String) -> LineKind? {
        if type == kSCNetworkInterfaceTypeIEEE80211 as String { return .wifi }
        if type == kSCNetworkInterfaceTypeBluetooth as String { return .bluetooth }
        if type == kSCNetworkInterfaceTypeWWAN as String { return .hotspot }
        guard type == kSCNetworkInterfaceTypeEthernet as String else { return nil }
        let name = label.lowercased()
        if name.contains("iphone") || name.contains("ipad") { return .iphoneUSB }
        if name.contains("bluetooth") || name.contains("蓝牙") { return .bluetooth }
        return .ethernet
    }

    static func snapshot(hardware: [String: LineKind], state: [String: [String: Any]],
                         available: [String], expensive: Bool = false, constrained: Bool = false,
                         proxy: [String: Any] = [:]) -> NetworkSnapshot {
        let families = ["IPv4", "IPv6"]
        let globals = families.compactMap { state["State:/Network/Global/" + $0] }
        let defaults = Set(globals.compactMap { $0["PrimaryInterface"] as? String })
        // availableInterfaces lists eligible interfaces and can contain duplicates.
        // A split v4/v6 default, or a path change in progress, has no single exit.
        let primary = defaults.count == 1 && defaults.first == available.first ? defaults.first : nil
        let routing = defaults.union(available.prefix(1))
        var devices = hardware
        for name in routing { devices[name] = devices[name] ?? .other }

        // A split tunnel can serve DNS or specific destinations without becoming
        // the default path. Ignore idle tunnels that only have link-local addresses.
        let interfacePrefix = "State:/Network/Interface/"
        let interfaces = state.keys.lazy.filter { $0.hasPrefix(interfacePrefix) }.map {
            String($0.dropFirst(interfacePrefix.count).prefix { $0 != "/" })
        }
        for name in routing.union(interfaces) where isTunnel(name) { devices[name] = .tunnel }

        let services = state.filter { $0.key.hasPrefix("State:/Network/Service/") }
        var lines: [NetworkLine] = []
        for (name, kind) in devices.sorted(by: { $0.key < $1.key }) {
            let prefix = "State:/Network/Interface/\(name)/"
            let live = state[prefix + "Link"]?["Active"] as? Bool
            guard live != false else { continue }
            let network = families.compactMap { state[prefix + $0] }
            guard live == true || !network.isEmpty || available.contains(name) else { continue }
            let hasAddress = network.contains { item in
                (item["Addresses"] as? [String] ?? []).contains(where: usable)
            }
            if kind == .tunnel && !hasAddress && !routing.contains(name) { continue }
            let gateway = families.lazy.compactMap { family -> String? in
                let global = state["State:/Network/Global/" + family]
                if global?["PrimaryInterface"] as? String == name, let router = global?["Router"] as? String {
                    return router
                }
                let routers = Set(services.compactMap { key, value -> String? in
                    guard key.hasSuffix("/" + family), value["InterfaceName"] as? String == name else { return nil }
                    return value["Router"] as? String
                })
                return routers.count == 1 ? routers.first : nil
            }.first
            let metered = kind == .iphoneUSB || kind == .hotspot || kind == .bluetooth ||
                (expensive && routing.contains(name))
            lines.append(NetworkLine(device: name, kind: kind, hasAddress: hasAddress,
                                     gateway: gateway, metered: metered))
        }
        let flags = ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"]
        // A secondary link can have its own proxy even if the default is direct.
        let scoped = proxy["__SCOPED__"] as? [String: [String: Any]] ?? [:]
        let configurations = [proxy] + lines.compactMap { scoped[$0.device] }
        let enabled = configurations.contains { config in
            flags.contains { (config[$0] as? NSNumber)?.boolValue == true }
        }
        let tunnelActive = routing.contains(where: isTunnel) || lines.contains { $0.kind == .tunnel }
        return NetworkSnapshot(lines: lines, primary: lines.contains { $0.device == primary && $0.hasAddress } ? primary : nil,
                               proxyEnabled: enabled, tunnelActive: tunnelActive, constrained: constrained)
    }

    private static func isTunnel(_ name: String) -> Bool {
        name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp")
    }

    private static func usable(_ address: String) -> Bool {
        if let ip = IPv4Address(address) {
            return !ip.isLinkLocal && !ip.isLoopback && !ip.isMulticast && ip != .any && ip != .broadcast
        }
        guard let ip = IPv6Address(address) else { return false }
        return !ip.isLinkLocal && !ip.isLoopback && !ip.isMulticast && ip != .any
    }
}
