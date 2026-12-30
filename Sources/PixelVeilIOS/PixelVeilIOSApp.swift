import SwiftUI
import PixelVeilCore
import PixelVeilKit

/// iOS / iPadOS 入口。界面与引擎全部来自 PixelVeilKit，与 macOS 版共用一套实现。
@main
struct PixelVeilIOSApp: App {

    @State private var showingLaunchPicker = false

    init() {
        // 模拟器 / 调试可直接带参数：--selftest / --convert / --e2e
        PixelVeilCLI.handle()
        // iOS 设置默认初始页签
        let defaultTab = AppSettings.launchMode ?? .protect
        UserDefaults.standard.set(defaultTab.rawValue, forKey: "com.pixelveil.starting.tab")
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .sheet(isPresented: $showingLaunchPicker) {
                    let picker = LaunchModePicker(selected: self.$showingLaunchPicker)
                        .presentationDetents([.large])
                        .interactiveDismissDisabled(true)
                    if #available(iOS 16.4, *) {
                        picker.presentationBackgroundInteraction(.enabled)
                    } else {
                        picker
                    }
                }
                .onAppear {
                    // 首次启动或用户清除设置时显示选择器
                    guard !AppSettings.hasChosen else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        self.showingLaunchPicker = true
                    }
                }
        }
    }
}
