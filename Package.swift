// swift-tools-version:5.8
import PackageDescription

let package = Package(
    name: "PixelVeil",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        // 跨平台核心 UI + 引擎：macOS App 与 iOS App（Xcode 工程）共用
        .library(name: "PixelVeilKit", targets: ["PixelVeilKit"]),
        // macOS 可执行（SwiftUI App + 命令行模式）
        .executable(name: "PixelVeil", targets: ["PixelVeil"]),
        // 命令行自检
        .executable(name: "pixelveil-selftest", targets: ["pixelveil-selftest"]),
    ],
    targets: [
        .target(
            name: "PixelVeilCore",
            resources: [.copy("Resources")]
        ),
        .target(
            name: "PixelVeilKit",
            dependencies: ["PixelVeilCore"]
        ),
        .executableTarget(
            name: "PixelVeil",
            dependencies: ["PixelVeilKit", "PixelVeilCore"]
        ),
        .executableTarget(
            name: "pixelveil-selftest",
            dependencies: ["PixelVeilCore"]
        ),
    ]
)