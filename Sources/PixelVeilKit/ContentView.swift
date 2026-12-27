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
        // 调试 / 截图用：PV_TAB=0|1|2 指定启动时所在页签
        _tab = State(initialValue: Int(ProcessInfo.processInfo.environment["PV_TAB"] ?? "") ?? 0)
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

// MARK: - 保护

struct ProtectView: View {
    @State private var inputURL: URL?
    @State private var outputURL: URL?
    @State private var keyText = ""
    @State private var payload = ""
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
        TextField("PV1-……", text: $keyText)
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.characters)
            .submitLabel(.done)
        #else
        TextField("PV1-……", text: $keyText)
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
        #endif
    }

    private var keySection: some View {
        GroupBox("密钥（256 bit）") {
            VStack(alignment: .leading, spacing: 8) {
                keyField
                HStack(spacing: 8) {
                    Button("随机生成") { generateKey() }
                    Button("复制") {
                        Platform.copyToClipboard(keyText)
                        statusText = "已复制到剪贴板"
                    }
                    Button("存入钥匙串") {
                        KeychainStore.save(key: keyText, label: keychainLabel)
                        statusText = "已存入钥匙串"
                    }
                }
                .disabled(keyText.isEmpty)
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
                        .disabled(running || inputURL == nil || payload.isEmpty)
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
                    Text("去“播放”标签页载入这个文件").font(.caption)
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
            if let saved = KeychainStore.load(label: keychainLabel), keyText.isEmpty {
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
            let g = try KeyCodec.generate()
            keyText = g.pretty
            payload = g.payload
            KeychainStore.save(key: g.pretty, label: keychainLabel)
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func start() {
        guard let input = inputURL, let output = outputURL else { return }
        var p = payload
        do {
            let parsed = try KeyCodec.normalize(keyText)
            p = parsed.payload
            payload = p
            keyText = parsed.pretty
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
                let rep = try eng.run(input: input, output: output, payload: p,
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
        if payload.isEmpty { return "未设置密钥" }
        let bits = KeyCodec.effectiveBits(payload)
        return "强度 \(bits) bit"
    }

    private var strengthColor: Color {
        if payload.isEmpty { return .secondary }
        let bits = KeyCodec.effectiveBits(payload)
        if bits < 80 { return .red }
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
    @State private var opened: URL?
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
            .onAppear { autoPlayIfRequested() }
        #else
        content
            .onAppear { autoPlayIfRequested() }
        #endif
    }

    /// 联调 / 截图用：PV_AUTOPLAY="<混淆片路径>|<密钥>" 时启动即打开并播放
    private func autoPlayIfRequested() {
        guard opened == nil,
              let cfg = ProcessInfo.processInfo.environment["PV_AUTOPLAY"] else { return }
        let parts = cfg.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        opened = URL(fileURLWithPath: parts[0])
        keyText = parts[1]
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { startPlayback() }
    }

    @ViewBuilder
    private var keyField: some View {
        #if os(iOS)
        TextField("PV1-……（密钥）", text: $keyText)
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.characters)
            .submitLabel(.done)
        #else
        TextField("PV1-……（密钥）", text: $keyText)
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
        #endif
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("打开混淆视频…") { pick() }
                    Text(opened?.lastPathComponent ?? "未选择")
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(ctrl.state.rawValue)
                        .font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Color.secondary.opacity(0.15)))
                }

                keyField

                HStack(spacing: 8) {
                    Button("播放") { startPlayback() }
                        .disabled(opened == nil || keyText.isEmpty)
                    Button("暂停") { ctrl.pause() }
                        .disabled(ctrl.state != .playing && ctrl.state != .loading)
                    Button("停止") {
                        ctrl.stop()
                        Platform.keepScreenOn(false)
                    }
                    .disabled(ctrl.state == .idle)
                }
                .buttonStyle(.bordered)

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
    }

    private func pick() {
        #if os(iOS)
        showImporter = true
        #else
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        opened = url
        if let saved = KeychainStore.load(label: keychainLabel) { keyText = saved }
        #endif
    }

    #if os(iOS)
    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            ctrl.stop()
            if let old = scopedInput { old.stopAccessingSecurityScopedResource() }
            let ok = url.startAccessingSecurityScopedResource()
            scopedInput = ok ? url : nil
            opened = url
            if let saved = KeychainStore.load(label: keychainLabel) { keyText = saved }
        case .failure(let err):
            ctrl.message = err.localizedDescription
        }
    }
    #endif

    private func startPlayback() {
        guard let url = opened else { return }
        Platform.keepScreenOn(true)
        ctrl.open(url: url, keyText: keyText)
        ctrl.play()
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
           ├─ 256 bit → Crockford Base32 52 位 + 4 位校验（PV1- 前缀）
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