// swift-tools-version: 6.2

import PackageDescription

let enableMLX = Context.environment["SAYTYPE_DISABLE_MLX"] != "1"

var appDependencies: [Target.Dependency] = ["SayTypeCore"]
var appSwiftSettings: [SwiftSetting] = []
var extraTargets: [Target] = []

if enableMLX {
    appDependencies.append("SayTypeQwenASR")
    appSwiftSettings.append(.define("SAYTYPE_MLX"))
    extraTargets.append(contentsOf: [
        .target(
            name: "SayTypeQwenASR",
            dependencies: [
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "MLXFast", package: "mlx-swift"),
                .product(name: "MLXFFT", package: "mlx-swift"),
            ]
        ),
        .executableTarget(
            name: "SayTypeQwenBench",
            dependencies: [
                "SayTypeQwenASR",
                "SayTypeCore",
            ]
        ),
    ])
}

let package = Package(
    name: "SayType",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "SayTypeCore", targets: ["SayTypeCore"]),
        .executable(name: "SayType", targets: ["SayTypeApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.33.1", traits: []),
    ],
    targets: [
        .target(name: "SayTypeCore"),
        .executableTarget(
            name: "SayTypeApp",
            dependencies: appDependencies,
            swiftSettings: appSwiftSettings,
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("Speech"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .executableTarget(
            name: "SayTypeCoreChecks",
            dependencies: ["SayTypeCore"],
            path: "Tests/SayTypeCoreChecks"
        ),
    ] + extraTargets
)
