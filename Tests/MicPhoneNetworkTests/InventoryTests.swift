import XCTest
@testable import MicPhoneNetwork

final class InventoryTests: XCTestCase {
    func testCurrentWiFiIsUniqueDespiteDuplicatePathsStaleServicesAndLocalTunnels() {
        let state: [String: [String: Any]] = [
            "State:/Network/Global/IPv4": ["PrimaryInterface": "en0", "Router": "192.0.2.1"],
            "State:/Network/Interface/en0/IPv4": ["Addresses": ["192.0.2.18"]],
            "State:/Network/Interface/utun1/IPv6": ["Addresses": ["fe80::1"]],
            "State:/Network/Interface/en7/Link": ["Active": false],
            "State:/Network/Service/inactive/IPv4": ["InterfaceName": "en8", "Router": "192.0.2.2"]
        ]
        let result = NetworkInventory.snapshot(hardware: ["en0": .wifi, "en7": .iphoneUSB, "en8": .iphoneUSB],
                                               state: state, available: ["en0", "en0"], expensive: true,
                                               proxy: ["HTTPSEnable": 1])
        XCTAssertEqual(result.primary, "en0")
        XCTAssertFalse(result.tunnelActive)
        XCTAssertTrue(result.proxyEnabled)
        XCTAssertEqual(result.lines, [NetworkLine(device: "en0", kind: .wifi, hasAddress: true,
                                                  gateway: "192.0.2.1", metered: true)])
    }

    func testUSBLinkLocalAddressesDoNotImplyTetheringAndServiceGatewaysStayScoped() {
        let state: [String: [String: Any]] = [
            "State:/Network/Global/IPv4": ["PrimaryInterface": "en0", "Router": "192.0.2.1"],
            "State:/Network/Interface/en0/IPv4": ["Addresses": ["192.0.2.5"]],
            "State:/Network/Interface/en2/IPv4": ["Addresses": ["169.254.2.4"]],
            "State:/Network/Interface/en2/IPv6": ["Addresses": ["fe80::2"]],
            "State:/Network/Interface/en3/IPv4": ["Addresses": ["198.51.100.8"]],
            "State:/Network/Service/other/IPv4": ["InterfaceName": "en3", "Router": "198.51.100.1"]
        ]
        let result = NetworkInventory.snapshot(hardware: ["en0": .wifi, "en2": .iphoneUSB, "en3": .iphoneUSB],
                                               state: state, available: ["en0", "en3"])
        XCTAssertEqual(result.lines.map(\.device), ["en0", "en2", "en3"])
        XCTAssertEqual(result.lines.first { $0.device == "en2" },
                       NetworkLine(device: "en2", kind: .iphoneUSB, hasAddress: false, metered: true))
        XCTAssertEqual(result.lines.first { $0.device == "en3" },
                       NetworkLine(device: "en3", kind: .iphoneUSB, hasAddress: true,
                                   gateway: "198.51.100.1", metered: true))
    }

    func testIPv6OnlyDefaultAndChangingPaths() {
        let state: [String: [String: Any]] = [
            "State:/Network/Global/IPv6": ["PrimaryInterface": "en1", "Router": "fe80::1"],
            "State:/Network/Interface/en1/IPv6": ["Addresses": ["fe80::2", "2001:db8::2"]]
        ]
        let line = ["en1": LineKind.ethernet]
        let result = NetworkInventory.snapshot(hardware: line, state: state, available: ["en1"])
        XCTAssertEqual(result.primary, "en1")
        XCTAssertEqual(result.lines.first?.gateway, "fe80::1")
        XCTAssertNil(NetworkInventory.snapshot(hardware: line, state: state, available: []).primary)
        XCTAssertNil(NetworkInventory.snapshot(hardware: line, state: state, available: ["en0", "en1"]).primary)
    }

    func testSplitTunnelDoesNotClaimSingleDefault() {
        let result = NetworkInventory.snapshot(hardware: ["en0": .wifi], state: [
            "State:/Network/Global/IPv4": ["PrimaryInterface": "en0"],
            "State:/Network/Global/IPv6": ["PrimaryInterface": "utun8"],
            "State:/Network/Interface/en0/IPv4": ["Addresses": ["192.0.2.5"]],
            "State:/Network/Interface/utun8/IPv6": ["Addresses": ["2001:db8::9"]]
        ], available: ["en0", "utun8"], proxy: ["HTTPEnable": 0, "HTTPProxy": "unused"])
        XCTAssertNil(result.primary)
        XCTAssertTrue(result.tunnelActive)
        XCTAssertFalse(result.proxyEnabled)
        XCTAssertEqual(result.lines.first { $0.device == "utun8" }?.kind, .tunnel)
    }

    func testActiveTunnelIsVisibleEvenWhenDefaultRouteStaysOnWiFi() {
        let result = NetworkInventory.snapshot(hardware: ["en0": .wifi], state: [
            "State:/Network/Global/IPv4": ["PrimaryInterface": "en0"],
            "State:/Network/Interface/en0/IPv4": ["Addresses": ["192.0.2.5"]],
            "State:/Network/Interface/utun1/IPv6": ["Addresses": ["fe80::1%utun1"]],
            "State:/Network/Interface/utun4/IPv4": ["Addresses": ["10.0.1.1"]],
            "State:/Network/Interface/utun4/IPv6": ["Addresses": ["fe80::4", "fd00::4"]],
            "State:/Network/Interface/ipsec0/IPv6": ["Addresses": ["fd00::1"]],
            "State:/Network/Interface/ppp0/IPv4": ["Addresses": ["10.0.2.1"]],
            "State:/Network/Interface/ppp1/IPv4": ["Addresses": ["169.254.2.1"]],
            "State:/Network/Interface/ppp2/Link": ["Active": false],
            "State:/Network/Interface/ppp2/IPv4": ["Addresses": ["10.0.3.1"]]
        ], available: ["en0"])
        XCTAssertEqual(result.primary, "en0")
        XCTAssertTrue(result.tunnelActive)
        XCTAssertEqual(result.lines.filter { $0.kind == .tunnel }.map(\.device), ["ipsec0", "ppp0", "utun4"])
    }

    func testLowDataModeDoesNotMakeWiFiMetered() {
        let result = NetworkInventory.snapshot(hardware: ["en0": .wifi], state: [
            "State:/Network/Global/IPv4": ["PrimaryInterface": "en0"],
            "State:/Network/Interface/en0/IPv4": ["Addresses": ["192.0.2.5"]]
        ], available: ["en0"], constrained: true)
        XCTAssertTrue(result.constrained)
        XCTAssertEqual(result.lines.first?.metered, false)
    }

    func testHardwareClassificationHasNoFixedBSDNames() {
        XCTAssertEqual(NetworkInventory.classify(type: "IEEE80211", label: "Wi-Fi"), .wifi)
        XCTAssertEqual(NetworkInventory.classify(type: "Ethernet", label: "iPhone USB"), .iphoneUSB)
        XCTAssertEqual(NetworkInventory.classify(type: "Ethernet", label: "USB Ethernet"), .ethernet)
        XCTAssertEqual(NetworkInventory.classify(type: "Bluetooth", label: "PAN"), .bluetooth)
        XCTAssertNil(NetworkInventory.classify(type: "Serial", label: "Modem"))
    }

    func testOnlyProxiesOnLiveInterfacesAreConsidered() {
        let hardware: [String: LineKind] = ["en0": .wifi, "en7": .ethernet]
        let state = ["State:/Network/Interface/en0/IPv4": ["Addresses": ["192.0.2.18"]]]
        func hasProxy(on name: String) -> Bool {
            NetworkInventory.snapshot(hardware: hardware, state: state, available: ["en0"],
                                      proxy: ["__SCOPED__": [name: ["ProxyAutoConfigEnable": 1]]]).proxyEnabled
        }
        XCTAssertTrue(hasProxy(on: "en0"))
        XCTAssertFalse(hasProxy(on: "en7"))
    }

    func testConflictingSecondaryRoutersDoNotPickAnArbitraryGateway() {
        let state: [String: [String: Any]] = [
            "State:/Network/Interface/en5/IPv4": ["Addresses": ["198.51.100.8"]],
            "State:/Network/Service/one/IPv4": ["InterfaceName": "en5", "Router": "198.51.100.1"],
            "State:/Network/Service/two/IPv4": ["InterfaceName": "en5", "Router": "198.51.100.2"]
        ]
        let result = NetworkInventory.snapshot(hardware: ["en5": .ethernet], state: state, available: [])
        XCTAssertEqual(result.lines, [NetworkLine(device: "en5", kind: .ethernet, hasAddress: true)])
    }
}
