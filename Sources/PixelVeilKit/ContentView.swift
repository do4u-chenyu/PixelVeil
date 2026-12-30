import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import PixelVeilCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 跨平台主界面：macOS（AppKit 面板）与 iOS / iPadOS（文件选择器 + 分享导出）共用同一套 SwiftUI 视图。
public struct ContentView: View {
    @State private var tab: Int

    public init() {
        // 调试 / 截图用：PV_TAB=0|1|2 指定启动时所在页签；否则跟随启动模式设置
        if let env = Int(ProcessInfo.processInfo.environment["PV_TAB"] ?? "") {
            _tab = State(initialValue: env)
        } else {
            let mode = UserDefaults.standard.string(forKey: "com.pixelveil.starting.tab")
            _tab = State(initialValue: mode == AppSettings.LaunchMode.reveal.rawValue ? 1 : 0)
        }
    }

    public var body: some View {
        #if os(macOS)
        tabs
            .padding(16)
            .frame(minWidth: 860, minHeight: 600)
        #else
        tabs
        #endif
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            ProtectView()
                .tag(0)
                .tabItem { Label("保护", systemImage: "square.grid.3x3.fill") }
            RevealView()
                .tag(1)
                .tabItem { Label("播放", systemImage: "play.rectangle.fill") }
            RuleView()
                .tag(2)
                .tabItem { Label("规则与自检", systemImage: "checklist") }
        }
    }
}

// MARK: - 平台小工具

enum Platform {
    static func copyToClipboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    /// 转换 / 播放期间不让屏幕休眠（iOS 锁屏会挂起进程）
    static func keepScreenOn(_ on: Bool) {
        #if os(iOS)
        DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = on }
        #endif
    }

    /// iOS 上 App 自己的「文稿」目录，会出现在「文件」App › 我的 iPhone/iPad › PixelVeil
    static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
}

private let keychainLabel = "PixelVeil 默认密钥"

// MARK: - 速度按钮样式

struct SpeedButton: View {
    let rate: Double
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(verbatim: "\(rate)x")
                .font(.system(.body, design: .monospaced))
                .fontWeight(active ? .bold : .regular)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(active ? Color.green.opacity(0.85) : Color.gray.opacity(0.3),
                            in: RoundedRectangle(cornerRadius: 6))
                .foregroundStyle(active ? .white : .primary)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 保护

struct ProtectView: View {
    @State private var inputURL: URL?
    @State private var outputURL: URL?
    @State private var keyText = ""
    @State private var keyLength = KeyCodec.defaultLength
    @State private var dimensionText = "未选择文件"
    @State private var blockText = "—"
    @State private var running = false
    @State private var progress: Double = 0
    @State private var statusText = "待开始"
    @State private var report: ProtectReport?
    @State private var errorText: String?
    @State private var engine: ProtectEngine?
    #if os(iOS)
    @State private var showImporter = false
    @State private var scopedInput: URL?
    #endif

    var body: some View {
        #if os(iOS)
        content
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.movie, .mpeg4Movie, .quickTimeMovie],
                          allowsMultipleSelection: false) { result in
                handleImport(result)
            }
        #else
        content
        #endif
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                inputSection
                keySection
                runSection
                if let r = report { reportSection(r) }
                if let e = errorText {
                    Text(e).foregroundStyle(.red).font(.callout)
                }
            }
            .padding(16)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: 输入 / 输出

    private var inputSection: some View {
        GroupBox("输入 / 输出") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Button("选择视频…") { pickInput() }
                    Text(inputURL?.lastPathComponent ?? "未选择")
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                #if os(macOS)
                HStack {
                    Button("输出位置…") { pickOutput() }
                    Text(outputURL?.lastPathComponent ?? "默认：同名 _veil.mp4")
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                #else
                Text(outputURL.map { "输出到「文件」App › PixelVeil › \($0.lastPathComponent)" }
                     ?? "输出到本 App 的文稿文件夹（可在「文件」App 中查看）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
                #endif
                HStack(spacing: 18) {
                    Text(dimensionText).font(.system(.caption, design: .monospaced))
                    Text("块边长 \(blockText)").font(.system(.caption, design: .monospaced))
                }
                .foregroundStyle(.secondary)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: 密钥

    @ViewBuilder
    private var keyField: some View {
        #if os(iOS)
        TextField("密钥（1–128 位字母/数字/特殊符号）", text: $keyText)
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            .submitLabel(.done)
        #else
        TextField("密钥（1–128 位字母/数字/特殊符号）", text: $keyText)
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
        #endif
    }

    private var keySection: some View {
        GroupBox("密钥（1–128 位，字母/数字/特殊符号）") {
            VStack(alignment: .leading, spacing: 8) {
                keyField
                HStack(spacing: 10) {
                    Text("生成长度 \(keyLength) 位")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 110, alignment: .leading)
                    Slider(value: Binding(
                        get: { Double(keyLength) },
                        set: { keyLength = Int($0.rounded()) }
                    ), in: Double(KeyCodec.minLength)...Double(KeyCodec.maxLength), step: 1)
                }
                HStack(spacing: 8) {
                    Button("随机生成") { generateKey() }
                    Button("复制") {
                        Platform.copyToClipboard(keyText)
                        statusText = "已复制到剪贴板"
                    }
                    .disabled(keyText.isEmpty)
                    Button("存入钥匙串") {
                        KeychainStore.save(key: keyText, label: keychainLabel)
                        statusText = "已存入钥匙串"
                    }
                    .disabled(keyText.isEmpty)
                }
                .buttonStyle(.bordered)
                Text(strengthText)
                    .font(.caption)
                    .foregroundStyle(strengthColor)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: 执行

    private var runSection: some View {
        GroupBox("执行") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Button(running ? "转换中…" : "开始转换") { start() }
                        .disabled(running || inputURL == nil
                                  || keyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("取消") { engine?.cancel() }
                        .disabled(!running)
                    Spacer()
                    Text(statusText).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.bordered)
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func reportSection(_ r: ProtectReport) -> some View {
        GroupBox("结果") {
            VStack(alignment: .leading, spacing: 6) {
                Text("\(r.width)×\(r.height) · 块边长 \(r.blockSize) · \(r.blockCount) 块")
                Text("分组：\(r.groupSummary)")
                    .font(.system(.caption, design: .monospaced))
                Text("帧数 \(r.frameCount) · 输出 \(byteString(r.outputBytes))")
                Text("音轨：\(r.audioSummary)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(r.notes, id: \.self) { n in
                    Text("注意：\(n)").font(.caption).foregroundStyle(.orange)
                }
                HStack {
                    #if os(macOS)
                    Button("在 Finder 中显示") { revealInFinder() }
                    #else
                    if let out = outputURL {
                        ShareLink(item: out) {
                            Label("分享 / 导出", systemImage: "square.and.arrow.up")
                        }
                    }
                    #endif
                    Text("去 播放 标签页载入这个文件").font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.bordered)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: 动作

    private func pickInput() {
        #if os(iOS)
        showImporter = true
        #else
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        inputURL = url
        let base = url.deletingPathExtension().lastPathComponent
        outputURL = url.deletingLastPathComponent()
            .appendingPathComponent(base + "_veil.mp4")
        loadGeometry(url)
        #endif
    }

    #if os(iOS)
    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            if let old = scopedInput { old.stopAccessingSecurityScopedResource() }
            let ok = url.startAccessingSecurityScopedResource()
            scopedInput = ok ? url : nil
            inputURL = url
            let base = url.deletingPathExtension().lastPathComponent
            outputURL = Platform.documentsDirectory
                .appendingPathComponent(base + "_veil.mp4")
            loadGeometry(url)
            if let saved = KeychainStore.load(label: keychainLabel), keyText.isEmpty,
               (try? KeyCodec.validate(saved)) != nil {
                keyText = saved
            }
        case .failure(let err):
            errorText = err.localizedDescription
        }
    }
    #endif

    #if os(macOS)
    private func pickOutput() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = (outputURL?.lastPathComponent ?? "output_veil.mp4")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        outputURL = url
    }
    #endif

    private func loadGeometry(_ url: URL) {
        let asset = AVURLAsset(url: url)
        guard let t = asset.tracks(withMediaType: .video).first else {
            dimensionText = "无视频轨"
            return
        }
        let w = Int(t.naturalSize.width.rounded())
        let h = Int(t.naturalSize.height.rounded())
        dimensionText = "\(w)×\(h) · \(String(format: "%.2f", t.nominalFrameRate)) fps"
        if let tiling = try? Tiling(width: w, height: h) {
            blockText = "\(tiling.blockSize)（共 \(tiling.totalBlocks) 块）"
        } else {
            blockText = "无法分块（分辨率需为偶数）"
        }
    }

    private func generateKey() {
        do {
            let key = try KeyCodec.generate(length: keyLength)
            keyText = key
            errorText = nil
            KeychainStore.save(key: key, label: keychainLabel)
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func start() {
        guard let input = inputURL, let output = outputURL else { return }
        let p: String
        do {
            p = try KeyCodec.validate(keyText)
            keyText = p
        } catch {
            errorText = error.localizedDescription
            return
        }
        errorText = nil
        report = nil
        running = true
        progress = 0
        statusText = "初始化…"
        Platform.keepScreenOn(true)
        #if os(iOS)
        // 让 App 在切到后台的短时间内仍能继续编码
        let bg = UIApplication.shared.beginBackgroundTask(withName: "PixelVeil.convert")
        #endif
        let eng = ProtectEngine()
        engine = eng

        DispatchQueue.global(qos: .userInitiated).async {
            func finish() {
                DispatchQueue.main.async {
                    running = false
                    Platform.keepScreenOn(false)
                    #if os(iOS)
                    UIApplication.shared.endBackgroundTask(bg)
                    #endif
                }
            }
            do {
                let rep = try eng.run(input: input, output: output, key: p,
                                     forcedBlockSize: nil) { v, msg in
                    DispatchQueue.main.async {
                        progress = v
                        statusText = msg
                    }
                }
                DispatchQueue.main.async {
                    report = rep
                    progress = 1
                    statusText = "完成 · \(rep.frameCount) 帧"
                }
                finish()
            } catch {
                DispatchQueue.main.async {
                    statusText = "失败"
                    errorText = error.localizedDescription
                }
                finish()
            }
        }
    }

    #if os(macOS)
    private func revealInFinder() {
        guard let u = outputURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([u])
    }
    #endif

    private var strengthText: String {
        let trimmed = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "未设置密钥" }
        guard let key = try? KeyCodec.validate(keyText) else { return "密钥格式无效（需 1–128 位，不能含空格或非 ASCII 字符）" }
        let bits = KeyCodec.effectiveBits(key)
        let weak = key.count < 8 ? " · 强度较弱" : ""
        return "强度约 \(bits) bit · \(key.count) 位\(weak)"
    }

    private var strengthColor: Color {
        let trimmed = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .secondary }
        guard let key = try? KeyCodec.validate(keyText) else { return .red }
        let bits = KeyCodec.effectiveBits(key)
        if bits < 40 { return .red }
        if bits < 128 { return .orange }
        return .green
    }

    private func byteString(_ n: Int) -> String {
        let f = Double(n)
        if f > 1_048_576 { return String(format: "%.1f MB", f / 1_048_576) }
        if f > 1024 { return String(format: "%.0f KB", f / 1024) }
        return "\(n) B"
    }
}

// MARK: - 播放

struct RevealView: View {
    @StateObject private var ctrl = RevealController()
    @State private var keyText = ""
    @Environment(\.horizontalSizeClass) private var sizeClass
    #if os(iOS)
    @StateObject private var fileManager = VideoFileManager()
    @State private var showImporter = false
    @State private var scopedInput: URL?
    @State private var zoomScale: CGFloat = 1.0
    @State private var _selectedIndex: Int?
    @State private var showFileList = true
    @State private var isFullscreen = false
    @State private var surfaceOwner: PlayerSurfaceOwner = .inline
    @State private var inlineSurfaceEpoch = 0
    #endif

    /// Tracks which URL is currently opened (shared between iOS picker & file list).
    @State private var openedURL: URL?

    // MARK: - Shared helper properties (no platform-specific state refs)

    private let playbackRatesConstant: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    private var isPlaybackDisabled: Bool {
        #if os(iOS)
        return (openedURL == nil && _selectedIndex == nil) || keyText.isEmpty
        #else
        return openedURL == nil || keyText.isEmpty
        #endif
    }

    // MARK: - Platform-dispatched body

    var body: some View {
        #if os(iOS)
        iosBody
        #else
        macBody
        #endif
    }

    // ════════════════════════════════════════════════════════════════
    //  iOS body
    // ════════════════════════════════════════════════════════════════

#if os(iOS)
    @ViewBuilder
    private var iosBody: some View {
        ScrollView {
            VStack(spacing: 20) {
                iosTitleRow
                iosSelectorRow
                iosKeyField
                iosTransportButtons
                iosSpeedButtons
                iosSeekBar
                iosPlayer
                iosInfo
                Group {
                    if showFileList { fileListContent } else { EmptyView() }
                }
            }
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.movie, .mpeg4Movie, .quickTimeMovie],
                      allowsMultipleSelection: false) { result in
            handleImport(result)
        }
        .fullScreenCover(isPresented: $isFullscreen, onDismiss: { fullscreenDismissed() }) {
            FullscreenPlayerView(ctrl: ctrl, isActive: surfaceOwner == .fullscreen) {
                isFullscreen = false
            }
            .interactiveDismissDisabled(true)
        }
        .onAppear { autoPlayIfRequested() }
    }

    @ViewBuilder
    private var ipadLayout: some View {
        GeometryReader { geo in
            let isWide = (geo.size.width > geo.size.height && sizeClass == .regular) || geo.size.width > 700
            if isWide {
                HStack(spacing: 0) {
                    ScrollView {
                        VStack(spacing: 20) {
                            iosTitleRow
                            iosSelectorRow
                            iosKeyField
                            iosTransportButtons
                            iosSpeedButtons
                            iosSeekBar
                            iosPlayer
                            iosInfo
                        }
                    }
                    fileListContent
                }
            } else {
                ScrollView {
                    VStack(spacing: 20) {
                        iosTitleRow
                        iosSelectorRow
                        iosKeyField
                        iosTransportButtons
                        iosSpeedButtons
                        iosSeekBar
                        iosPlayer
                        iosInfo
                        Group {
                            if showFileList { fileListContent } else { EmptyView() }
                        }
                    }
                }
            }
        }
    }

    // MARK: - iOS sub-components (extracted from body for reuse)

    private var iosTitleRow: some View {
        HStack {
            Text("播放").font(.title2.bold())
            Spacer()
            Button(action: { showFileList.toggle() }) {
                Image(systemName: "list.bullet")
                    .foregroundStyle(showFileList ? .green : .secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal)
    }

    private var iosSelectorRow: some View {
        HStack {
            Button("选择文件\u{2026}") { showImporter = true }
            if let idx = _selectedIndex, idx < fileManager.videos.count {
                Text(fileManager.videos[idx].name)
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            } else if let url = openedURL {
                Text(url.lastPathComponent)
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            } else {
                Text("未选择").foregroundStyle(.secondary)
            }
            Spacer()
            Text(ctrl.state.rawValue).font(.caption).foregroundStyle(.secondary)
        }
        .buttonStyle(.bordered)
        .padding(.horizontal)
    }

    private var iosKeyField: some View {
        TextField("密钥（1–128 位字母/数字/特殊符号）", text: $keyText)
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            .submitLabel(.done)
            .padding(.horizontal)
    }

    private var iosTransportButtons: some View {
        HStack(spacing: 8) {
            Button("播放") { startPlayback() }
                .disabled(isPlaybackDisabled)
            Button("暂停") { ctrl.pause() }
                .disabled(ctrl.state != .playing && ctrl.state != .loading)
            Button("停止") { stopPlayback() }
                .disabled(ctrl.state == .idle)
        }
        .buttonStyle(.bordered)
    }

    private var iosSpeedButtons: some View {
        HStack(spacing: 6) {
            ForEach(playbackRatesConstant, id: \.self) { rate in
                SpeedButton(rate: rate, active: rate == ctrl.playbackRate) {
                    ctrl.playbackRate = rate
                }
            }
        }
        .padding(.horizontal)
    }

    private var iosSeekBar: some View {
        SeekControl(ctrl: ctrl)
            .padding(.horizontal)
    }

    private var iosPlayer: some View {
        ZoomablePlayer(scale: $zoomScale,
                       layer: ctrl.displayLayer,
                       isActive: surfaceOwner == .inline)
            .id(inlineSurfaceEpoch)
            .onTapGesture { zoomScale = 1.0 }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .topTrailing) {
                Button { enterFullscreen() } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(8)
                        .background(.black.opacity(0.55), in: Circle())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .padding(8)
                .disabled(ctrl.currentURL == nil)
                .opacity(ctrl.currentURL == nil ? 0.35 : 1)
                .accessibilityLabel("全屏")
            }
            .padding(.horizontal)
    }

    private func enterFullscreen() {
        guard ctrl.currentURL != nil else { return }
        zoomScale = 1.0
        surfaceOwner = .fullscreen
        isFullscreen = true
    }

    private func fullscreenDismissed() {
        zoomScale = 1.0
        surfaceOwner = .inline
        inlineSurfaceEpoch += 1
        PlayerOrientation.request(.portrait)
    }

    private var iosInfo: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(ctrl.message).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(ctrl.info).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            }
            Text(ctrl.audioInfo).font(.caption).foregroundStyle(.secondary)
            if zoomScale > 1 {
                Text("缩放 \(zoomScale, specifier: "%.1f")x，点击画面重置 · 双指捏合缩放")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            Text("解码在内存中完成，明文帧不写入磁盘。混淆视频本身是标准 H.264，任何播放器都能打开（看到的是碎片画面）。")
                .font(.caption2).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private var fileListContent: some View {
        List {
            Section("MP4 文件") {
                if fileManager.videos.isEmpty {
                    Text("文件夹中没有 mp4 文件")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(fileManager.videos) { video in
                    HStack {
                        Text(video.name)
                        Spacer()
                        Text(formatSize(video.fileSize))
                            .font(.system(.caption2, design: .monospaced)).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { selectVideo(video.url) }
                    .contextMenu {
                        Button(role: .destructive, action: { deleteVideo(video.url) }) {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }
#endif

    // MARK: - macOS body
    // ════════════════════════════════════════════════════════════════

#if os(macOS)
    @ViewBuilder
    private var macBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("打开混淆视频…") { pickFile() }
                    Text(openedURL?.lastPathComponent ?? "未选择")
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(ctrl.state.rawValue)
                        .font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Color.secondary.opacity(0.15)))
                }

                TextField("密钥（1–128 位字母/数字/特殊符号）", text: $keyText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))

                HStack(spacing: 8) {
                    Button("播放") { startPlayback() }
                        .disabled(isPlaybackDisabled)
                    Button("暂停") { ctrl.pause() }
                        .disabled(ctrl.state != .playing && ctrl.state != .loading)
                    Button("停止") { stopPlayback() }
                        .disabled(ctrl.state == .idle)
                }
                .buttonStyle(.bordered)

                HStack(spacing: 6) {
                    ForEach(playbackRatesConstant, id: \.self) { rate in
                        SpeedButton(rate: rate, active: rate == ctrl.playbackRate) {
                            ctrl.playbackRate = rate
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Slider(value: Binding(
                        get: { Double(ctrl.currentFrame) },
                        set: { ctrl.seek(toFrame: Int($0.rounded())) }
                    ), in: 0...Double(max(ctrl.totalFrames, 1)), step: 1)
                    HStack {
                        Text(formatTime(frame: ctrl.currentFrame))
                            .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                        Spacer()
                        Text(formatTime(frame: ctrl.totalFrames))
                            .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    }
                }

                PlayerSurface(layer: ctrl.displayLayer)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                HStack(spacing: 14) {
                    Text(ctrl.message).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text(ctrl.info).font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Text(ctrl.audioInfo).font(.caption).foregroundStyle(.secondary)
                Text("解码在内存中完成，明文帧不写入磁盘。混淆视频本身是标准 H.264，任何播放器都能打开（看到的是碎片画面）。")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(16)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { autoPlayIfRequested() }
    }
#endif

    // ════════════════════════════════════════════════════════════════
    //  Actions
    // ════════════════════════════════════════════════════════════════

    /// 联调 / 截图用：PV_AUTOPLAY="<混淆片路径>|<密钥>" 时启动即打开并播放
    private func autoPlayIfRequested() {
        guard openedURL == nil,
              let cfg = ProcessInfo.processInfo.environment["PV_AUTOPLAY"] else { return }
        let parts = cfg.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        openedURL = URL(fileURLWithPath: parts[0])
        keyText = parts[1]
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { startPlayback() }
    }

    #if os(macOS)
    private func pickFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openedURL = url
        if let saved = KeychainStore.load(label: keychainLabel),
           (try? KeyCodec.validate(saved)) != nil { keyText = saved }
    }
    #endif

    #if os(iOS)
    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            ctrl.stop()
            zoomScale = 1.0
            if let old = scopedInput { old.stopAccessingSecurityScopedResource() }
            let ok = url.startAccessingSecurityScopedResource()
            scopedInput = ok ? url : nil
            _selectedIndex = nil
            selectVideo(url)
        case .failure(let err):
            ctrl.message = err.localizedDescription
        }
    }
    #endif

    private func selectVideo(_ url: URL) {
        openedURL = url
        if let saved = KeychainStore.load(label: keychainLabel),
           (try? KeyCodec.validate(saved)) != nil {
            keyText = saved
        }
    }

    private func startPlayback() {
        guard let url = openedURL else { return }
        do {
            let key = try KeyCodec.validate(keyText)
            keyText = key
            Platform.keepScreenOn(true)
            ctrl.open(url: url, keyText: key)
            ctrl.play()
            #if os(iOS)
            zoomScale = 1.0
            #endif
        } catch {
            ctrl.message = error.localizedDescription
        }
    }

    private func stopPlayback() {
        ctrl.stop()
        Platform.keepScreenOn(false)
        #if os(iOS)
        zoomScale = 1.0
        #endif
    }

    #if os(iOS)
    private func deleteVideo(_ url: URL) {
        guard let idx = fileManager.videos.firstIndex(where: { $0.url == url }) else { return }
        fileManager.remove(at: IndexSet(integer: idx))
    }
    #endif

    private func formatTime(frame: Int) -> String {
        guard ctrl.totalFrames > 0 else { return "\(frame)" }
        let fps = ctrl.estimatedFPS > 0 ? ctrl.estimatedFPS : 30
        let sec = Double(frame) / fps
        let min = Int(sec) / 60
        let s = Int(sec) % 60
        return String(format: "%d:%02d", min, s)
    }

    private func formatSize(_ bytes: Int) -> String {
        let f = Double(bytes)
        if f > 1_048_576 { return String(format: "%.1f MB", f / 1_048_576) }
        if f > 1024 { return String(format: "%.0f KB", f / 1024) }
        return "\(bytes) B"
    }
}



// MARK: - 辅助

private let playbackRates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

/// 进度条：拖动期间不反复 seek（只做节流预览），松手时提交一次 seek。
struct SeekControl: View {
    @ObservedObject var ctrl: RevealController
    @State private var isScrubbing = false
    @State private var scrubFrame: Double = 0

    private var shownFrame: Int {
        Int((isScrubbing ? scrubFrame : Double(ctrl.currentFrame)).rounded())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Slider(value: Binding(
                get: { isScrubbing ? scrubFrame : Double(ctrl.currentFrame) },
                set: { newValue in
                    scrubFrame = newValue
                    if isScrubbing { ctrl.scrubPreview(toFrame: Int(newValue.rounded())) }
                }
            ), in: 0...Double(max(ctrl.totalFrames, 1)), step: 1, onEditingChanged: { editing in
                if editing {
                    scrubFrame = Double(ctrl.currentFrame)
                    isScrubbing = true
                    ctrl.beginScrub()
                } else {
                    isScrubbing = false
                    ctrl.seek(toFrame: Int(scrubFrame.rounded()))
                }
            })
            HStack {
                Text(Self.time(frame: shownFrame, fps: ctrl.estimatedFPS))
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                Spacer()
                Text(Self.time(frame: ctrl.totalFrames, fps: ctrl.estimatedFPS))
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            }
        }
    }

    private static func time(frame: Int, fps: Double) -> String {
        guard fps > 0 else { return "\(frame)" }
        let sec = Double(frame) / fps
        let min = Int(sec) / 60
        let s = Int(sec) % 60
        return String(format: "%d:%02d", min, s)
    }
}

#if os(macOS)
struct PlayerSurface: NSViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        layer.backgroundColor = NSColor.black.cgColor
        v.layer = layer
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        layer.frame = nsView.bounds
    }
}
#else
struct PlayerSurface: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    func makeUIView(context: Context) -> PlayerLayerView {
        let v = PlayerLayerView()
        v.backgroundColor = .black
        v.attach(layer)
        return v
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        uiView.attachIfNeeded(layer)
    }
}

/// 宿主视图：自己管理 AVSampleBufferDisplayLayer 的 frame，旋转 / 分屏时跟随 bounds。
final class PlayerLayerView: UIView {
    private weak var displayLayer: AVSampleBufferDisplayLayer?

    func attach(_ l: AVSampleBufferDisplayLayer) {
        guard displayLayer !== l else { return }
        displayLayer?.removeFromSuperlayer()
        displayLayer = l
        l.backgroundColor = UIColor.black.cgColor
        layer.addSublayer(l)
        setNeedsLayout()
    }

    func attachIfNeeded(_ l: AVSampleBufferDisplayLayer) {
        if displayLayer !== l { attach(l) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer?.frame = bounds
        CATransaction.commit()
    }
}
#endif

#if os(iOS)
// MARK: - 可缩放播放器

/// 宿主视图：管理 AVSampleBufferDisplayLayer 的展示与捏合缩放。
/// 注意：inner 必须真正加入视图树（addSubview），否则 displayLayer 不在窗口层级中 → 有声音无图像。
final class ZoomablePlayerView: UIView {
    private let inner = UIView()
    private weak var displayLayer: AVSampleBufferDisplayLayer?

    var scale: CGFloat = 1.0 {
        didSet { applyScale() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        clipsToBounds = true
        inner.isUserInteractionEnabled = false
        addSubview(inner)
    }

    private func applyScale() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        inner.layer.transform = CATransform3DMakeScale(scale, scale, 1)
        CATransaction.commit()
    }

    func attach(_ l: AVSampleBufferDisplayLayer) {
        if displayLayer !== l {
            displayLayer = l
            l.backgroundColor = UIColor.black.cgColor
        }
        if l.superlayer !== inner.layer {
            l.removeFromSuperlayer()
            inner.layer.addSublayer(l)
        }
        setNeedsLayout()
    }

    func attachIfNeeded(_ l: AVSampleBufferDisplayLayer) {
        if l.superlayer !== inner.layer { attach(l) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        inner.bounds = CGRect(origin: .zero, size: bounds.size)
        inner.center = CGPoint(x: bounds.midX, y: bounds.midY)
        // 只在 displayLayer 仍归本宿主所有时调整其 frame（全屏时内联宿主仍在布局）
        if let l = displayLayer, l.superlayer === inner.layer {
            l.frame = inner.bounds
        }
        CATransaction.commit()
    }
}

struct ZoomablePlayer: UIViewRepresentable {
    @Binding var scale: CGFloat
    let layer: AVSampleBufferDisplayLayer
    /// 是否允许本宿主接管 displayLayer。全屏弹出期间内联宿主保持 false，避免把 layer 抢回去。
    var isActive: Bool = true

    func makeUIView(context: Context) -> ZoomablePlayerView {
        let v = ZoomablePlayerView()
        v.backgroundColor = .black
        v.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(context.coordinator.tap)))
        let mg = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(context.coordinator.magnify(_:)))
        v.addGestureRecognizer(mg)
        if isActive { v.attach(layer) }
        v.scale = scale
        return v
    }

    func updateUIView(_ uiView: ZoomablePlayerView, context: Context) {
        uiView.scale = scale
        if isActive { uiView.attachIfNeeded(layer) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parentScale: $scale) }

    final class Coordinator {
        @Binding var parentScale: CGFloat
        private var baseScale: CGFloat = 1.0
        init(parentScale: Binding<CGFloat>) { _parentScale = parentScale }
        @objc func tap() { parentScale = 1.0 }
        @objc func magnify(_ g: UIPinchGestureRecognizer) {
            switch g.state {
            case .began:
                baseScale = parentScale
            case .changed:
                parentScale = max(1.0, min(baseScale * g.scale, 4.0))
            case .ended, .cancelled, .failed:
                if parentScale < 1.0 { parentScale = 1.0 }
            default: break
            }
        }
    }
}

// MARK: - 全屏播放

/// 内联播放器与全屏页共享同一个 displayLayer，用 owner 标明当前允许接管 layer 的宿主。
enum PlayerSurfaceOwner { case inline, fullscreen }

/// iPhone 上进入全屏时尽力转横屏、退出回竖屏（iPad 不干预）。纯 SwiftUI app 且 Info.plist 已声明全部朝向。
enum PlayerOrientation {
    static func request(_ mask: UIInterfaceOrientationMask) {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        DispatchQueue.main.async {
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else { return }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        }
    }
}

struct FullscreenPlayerView: View {
    @ObservedObject var ctrl: RevealController
    let isActive: Bool
    let exit: () -> Void

    @State private var zoomScale: CGFloat = 1.0

    private var isPlaying: Bool {
        ctrl.state == .playing || ctrl.state == .loading
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            ZoomablePlayer(scale: $zoomScale, layer: ctrl.displayLayer, isActive: isActive)
                .onTapGesture { zoomScale = 1.0 }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                Spacer()
                bottomBar
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            zoomScale = 1.0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                PlayerOrientation.request(.landscape)
            }
        }
    }

    private var topBar: some View {
        HStack {
            Button(action: exit) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .padding(10)
                    .background(.black.opacity(0.55), in: Circle())
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("退出全屏")
            Spacer()
            Text(ctrl.message)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            SeekControl(ctrl: ctrl)
                .tint(.white)
            HStack(spacing: 18) {
                Button(action: togglePlay) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 18))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isPlaying ? "暂停" : "播放")

                Menu {
                    ForEach(playbackRates, id: \.self) { rate in
                        Button("\(rate)x") { ctrl.playbackRate = rate }
                    }
                } label: {
                    Text("\(ctrl.playbackRate, specifier: "%g")x")
                        .font(.system(.body, design: .monospaced))
                        .frame(minWidth: 44)
                }
                .accessibilityLabel("倍速")

                Spacer()
                Text(ctrl.audioInfo)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color.black.opacity(0.45))
    }

    private func togglePlay() {
        if isPlaying {
            ctrl.pause()
        } else if ctrl.state == .finished {
            ctrl.seek(toFrame: 0)
        } else {
            ctrl.play()
        }
    }
}
#endif

// MARK: - 规则与自检

struct RuleView: View {
    @State private var lines: [String] = []
    @State private var running = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                GroupBox("规则 v1.1") {
                    ScrollView {
                        Text(ruleText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 320)
                }
                HStack {
                    Button(running ? "自检中…" : "运行自检") { run() }
                        .disabled(running)
                    Spacer()
                }
                .buttonStyle(.bordered)
#if os(iOS)
                HStack {
                    Button("重置启动页签") { AppSettings.clear() }
                        .disabled(!AppSettings.hasChosen)
                    Spacer()
                    Text("清除后下次启动将重新选择默认模式").font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.bordered)
#endif
                GroupBox("自检结果") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(lines, id: \.self) { l in
                                Text(l).font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(l.hasPrefix("[FAIL]") ? Color.red : Color.primary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 150)
                }
            }
            .padding(16)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func run() {
        running = true
        lines = ["运行中…"]
        DispatchQueue.global(qos: .userInitiated).async {
            let results = SelfTest.runAll()
            let out = results.map { r in
                (r.passed ? "[PASS] " : "[FAIL] ") + r.title + "\n        " + r.detail
            }
            DispatchQueue.main.async {
                lines = out
                running = false
            }
        }
    }

    private var ruleText: String {
        """
        0. 全局前提
           ├─ 无损、严格可逆：只改像素位置与朝向，不改任何像素值
           └─ 确定性：同一密钥 → 同一结果（跨机器、跨次数一致）

        1. 分块
           ├─ 正方形；不可整除的余块切成长方形（同形状组内置换，不留空、不填黑）
           ├─ 边长 s：11…49 内能整除 W、H 的最大偶数；没有则回落 40
           ├─ 1080p → s=40，48×27 = 1296 块，零余块
           └─ 色度按 s/2 对齐，随亮度块同姿态

        2. 位置置换
           ├─ 只在同形状组内部互换
           └─ 每 100 帧轮换一次

        3. 姿态
           ├─ 正方形 8 种（4 旋转 × 无镜像/水平镜像 = D4）
           ├─ 长方形 4 种（0°/180° × 无镜像/水平镜像），禁 90°/270°
           └─ 每 100 帧轮换一次

        4. 时效
           ├─ EPOCH = 100 帧；epoch(i) = ⌊i/100⌋
           ├─ 同 epoch 内全部帧共用一套参数（帧间可预测）
           └─ GOP = 100，轮换突变落在 I 帧

        5. 密钥
           ├─ 1–128 位 ASCII 可打印字符（字母/数字/特殊符号，不含空格）；随机生成默认 8 位、长度可调
           └─ 派生：SHA-256(root‖purpose‖BE32(epoch))，keystream = SHA-256(seed‖BE32(counter))

        6. 不做
           └─ 无颜色变换、无色度平面置换、无块内位移、不缩放、不重采样

        7. 音轨（规则 7，与画面同一把密钥）
           ├─ 小片 = 1024 帧，超块 = 32 个小片（≈ 0.68 s），只在超块内交换小片顺序
           ├─ 派生：stream(purpose: "audio", epoch: 超块号)
           ├─ 整片搬移保持波形连续，AAC 几乎无额外损失；尾巴不足一个超块原样透传
           └─ 逆变换：把超块内顺序摆回，逐样本无损（max|err| = 0）
        """
    }
}