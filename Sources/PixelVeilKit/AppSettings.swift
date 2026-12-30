import Foundation

/// App 启动模式偏好设置（UserDefaults）。
enum AppSettings {

    /// 入口模式：保护或播放
    enum LaunchMode: String, Codable, CaseIterable {
        case protect = "protect"
        case reveal = "reveal"
    }

    private static let launchModeKey = "com.pixelveil.launch.mode"

    /// 上次选择的启动模式；首次使用返回 nil。
    static var launchMode: LaunchMode? {
        get {
            guard let raw = UserDefaults.standard.string(forKey: launchModeKey),
                  let mode = LaunchMode(rawValue: raw) else { return nil }
            return mode
        }
        set {
            UserDefaults.standard.set(newValue?.rawValue, forKey: launchModeKey)
        }
    }

    /// 用户是否已经做过选择（非首次启动）。
    static var hasChosen: Bool {
        UserDefaults.standard.object(forKey: launchModeKey) != nil
    }

    /// 将启动模式持久化到 UserDefaults。
    static func save(_ mode: LaunchMode) {
        launchMode = mode
    }

    /// 清除存储的选择（恢复到"未选"状态），让用户重新选择。
    static func clear() {
        launchMode = nil
    }
}
