import SwiftUI
import PixelVeilCore
import PixelVeilKit

/// iOS / iPadOS 入口。界面与引擎全部来自 PixelVeilKit，与 macOS 版共用一套实现。
@main
struct PixelVeilIOSApp: App {
    init() {
        // 模拟器 / 调试可直接带参数：--selftest / --convert / --e2e
        PixelVeilCLI.handle()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}