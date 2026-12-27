#if os(macOS)
import AVFoundation
import SwiftUI
import PixelVeilCore
import PixelVeilKit

/// macOS 入口。iOS / iPadOS 入口在 Sources/PixelVeilIOS/PixelVeilIOSApp.swift。
/// （整个文件用 #if os(macOS) 包住：新版 Xcode 构建 iOS 时也会为 iOS 编译 SwiftPM 的可执行 target。）
@main
struct PixelVeilApp: App {
    init() {
        // 便于 build_dmg.sh / CI 直接跑：PixelVeil --selftest / --convert / --reveal / --audiounmask / --e2e
        PixelVeilCLI.handle()
    }

    var body: some Scene {
        WindowGroup("PixelVeil") {
            ContentView()
        }
        .defaultSize(width: 940, height: 660)
    }
}
#endif