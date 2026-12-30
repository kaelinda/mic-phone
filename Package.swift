// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "MicPhone",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "MicPhoneLink", targets: ["MicPhoneLink"])],
    targets: [
        .target(name: "MicPhoneCore"),
        .target(name: "MicPhoneNetwork"),
        .target(name: "MicPhoneFeed", publicHeadersPath: "include",
                linkerSettings: [.linkedFramework("CoreAudio"), .linkedFramework("CoreFoundation")]),
        .target(name: "MicPhoneLink", dependencies: [
            .target(name: "MicPhoneFeed", condition: .when(platforms: [.macOS]))
        ]),
        .executableTarget(name: "MicPhone", dependencies: ["MicPhoneCore", "MicPhoneLink", "MicPhoneNetwork"]),
        .executableTarget(name: "MicPhoneProbe", dependencies: ["MicPhoneCore"]),
        .testTarget(name: "MicPhoneCoreTests", dependencies: ["MicPhoneCore"]),
        .testTarget(name: "MicPhoneNetworkTests", dependencies: ["MicPhoneNetwork"]),
        .testTarget(name: "MicPhoneLinkTests", dependencies: ["MicPhoneLink"]),
    ],
    cxxLanguageStandard: .cxx17
)
