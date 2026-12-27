import AVFoundation
import SwiftUI
import PixelVeilCore
import PixelVeilKit

/// macOS 入口。iOS / iPadOS 入口在 Sources/PixelVeilIOS/PixelVeilIOSApp.swift。
/// 新版 Xcode 构建 iOS 工程时也会为 iOS 编译 SwiftPM 的 PixelVeil 可执行 target，
/// 所以这里不整文件屏蔽，只按平台选择 Scene（iOS 上没有 defaultSize）。
@main
struct PixelVeilApp: App {
    init() {
        // 便于 build_dmg.sh / CI 直接跑：PixelVeil --selftest / --convert / --reveal / --audiounmask / --e2e
        PixelVeilCLI.handle()
    }

    var body: some Scene {
        #if os(macOS)
        WindowGroup("PixelVeil") {
            ContentView()
        }
        .defaultSize(width: 940, height: 660)
        #else
        WindowGroup("PixelVeil") {
            ContentView()
        }
        #endif
    }
}