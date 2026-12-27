// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PixelVeil",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "PixelVeil", targets: ["PixelVeil"]),
        .executable(name: "pixelveil-selftest", targets: ["pixelveil-selftest"]),
    ],
    targets: [
        .target(
            name: "PixelVeilCore",
            resources: [.copy("Resources")]
        ),
        .executableTarget(
            name: "PixelVeil",
            dependencies: ["PixelVeilCore"]
        ),
        .executableTarget(
            name: "pixelveil-selftest",
            dependencies: ["PixelVeilCore"]
        ),
    ]
)
