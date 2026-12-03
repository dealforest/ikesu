// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "IkesuClient",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "IkesuClientCore",
            targets: ["IkesuClientCore"]
        ),
        .library(
            name: "IkesuClientUI",
            targets: ["IkesuClientUI"]
        ),
        .executable(
            name: "IkesuClient",
            targets: ["IkesuClient"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.19.0")
    ],
    targets: [
        .binaryTarget(
            name: "GhosttyKit",
            path: "Vendor/GhosttyKit.xcframework"
        ),
        .target(
            name: "IkesuClientCore",
            path: "Sources/IkesuClientCore"
        ),
        .target(
            name: "IkesuClientUI",
            dependencies: [
                "IkesuClientCore",
                "GhosttyKit",
                .product(name: "SwiftTerm", package: "SwiftTerm")
            ],
            path: "Sources/IkesuClientUI",
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedFramework("Carbon"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("IOSurface"),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("WebKit"),
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "IkesuClient",
            dependencies: ["IkesuClientUI"],
            path: "Sources/IkesuClient"
        ),
        .testTarget(
            name: "IkesuClientTests",
            dependencies: ["IkesuClientCore", "IkesuClientUI"],
            path: "Tests/IkesuClientTests"
        )
    ]
)
