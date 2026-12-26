// swift-tools-version: 6.0
import PackageDescription
let s: [SwiftSetting] = [.swiftLanguageMode(.v6)]
let package = Package(
    name: "IkesuKit",
    platforms: [.iOS("26.0"), .macOS(.v14)],
    products: [.library(name: "IkesuKit", targets: ["IkesuProtocol", "IkesuCore", "IkesuLink", "IkesuFeatures"])],
    targets: [
        .target(name: "IkesuProtocol", swiftSettings: s),
        .target(name: "IkesuCore", dependencies: ["IkesuProtocol"], swiftSettings: s),
        .target(name: "IkesuLink", dependencies: ["IkesuCore", "IkesuProtocol"], swiftSettings: s),
        .target(name: "IkesuFeatures", dependencies: ["IkesuLink", "IkesuCore", "IkesuProtocol"], swiftSettings: s),
        .testTarget(name: "IkesuProtocolTests", dependencies: ["IkesuProtocol"], swiftSettings: s),
        .testTarget(name: "IkesuCoreTests", dependencies: ["IkesuCore"], swiftSettings: s),
        .testTarget(name: "IkesuLinkTests", dependencies: ["IkesuLink"], exclude: ["Fixtures"], swiftSettings: s),   // Fixtures は、試験が場所を指定して直接読む
        .testTarget(name: "IkesuLinkProbeTests", dependencies: ["IkesuLink"], swiftSettings: s),
        .testTarget(name: "IkesuFeaturesTests", dependencies: ["IkesuFeatures"], swiftSettings: s),
    ]
)
