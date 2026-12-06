// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "YuTingCore",
    platforms: [
        .macOS(.v14),
        .iOS(.v15)
    ],
    products: [
        .library(
            name: "YuTingCore",
            targets: ["YuTingCore"]
        )
    ],
    targets: [
        .target(
            name: "YuTingCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "YuTingCoreTests",
            dependencies: ["YuTingCore"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
