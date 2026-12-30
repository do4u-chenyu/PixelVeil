import Foundation
import SwiftUI

/// 播放页的文件管理器：扫描、添加、删除 App 沙盒下的 mp4 文件。
@MainActor
final class VideoFileManager: ObservableObject {
    /// 已检测到的视频列表，外部通过 PropertyObserver 触发 UI 刷新。
    @Published private(set) var videos: [VideoInfo] = [] {
        didSet { objectWillChange.send() }
    }

    /// Documents 目录 URL（iOS 特有）。
    private var documentsDirectory: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    // MARK: - 初始化

    init() {
        scan()
    }

    // MARK: - 公开方法

    /// 从文档选取器选择文件添加到管理列表。
    func add(from urls: [URL]) {
        guard let dest = documentsDirectory else { return }
        for url in urls {
            let fileName = url.lastPathComponent
            let destURL = dest.appendingPathComponent(fileName)
            try? FileManager.default.copyItem(at: url, to: destURL)
        }
        scan()
    }

    /// 从文件列表移除某项。
    func remove(at offsets: IndexSet) {
        for index in offsets {
            try? FileManager.default.removeItem(at: videos[index].url)
        }
        videos.remove(atOffsets: offsets)
    }

    /// 返回所有视频的 URL 数组。
    var urls: [URL] { videos.map(\.url) }

    // MARK: - 内部

    private func scan() {
        guard let dir = documentsDirectory else {
            videos = []
            return
        }
        do {
            let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            // Pre-resolve throwing resource values before sorting
            var entries: [(url: URL, date: Date, size: Int)] = []
            for u in files where u.pathExtension.lowercased() == "mp4" {
                let date = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date.distantPast
                let size = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                entries.append((u, date, size))
            }
            let candidates = entries.sorted { $0.date > $1.date }.map(\.url)
            videos = entries.map { url, _, size in
                VideoInfo(
                    name: url.deletingPathExtension().lastPathComponent,
                    url: url,
                    fileSize: size,
                    modificationDate: (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                )
            }
        } catch {
            videos = []
        }
    }
}

/// 单个视频文件的元信息。
struct VideoInfo: Identifiable, Equatable, Hashable {
    let id: String  // url.path 作为稳定标识，避免 scan 重建导致 selection 失效
    let name: String
    let url: URL
    let fileSize: Int
    let modificationDate: Date?

    init(name: String, url: URL, fileSize: Int, modificationDate: Date?) {
        self.id = url.path
        self.name = name
        self.url = url
        self.fileSize = fileSize
        self.modificationDate = modificationDate
    }

    static func == (lhs: VideoInfo, rhs: VideoInfo) -> Bool {
        lhs.id == rhs.id
    }
}
