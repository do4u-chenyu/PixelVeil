import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import PixelVeilCore

struct ContentView: View {
    var body: some View {
        TabView {
            ProtectView()
                .tabItem { Label("保护", systemImage: "square.grid.3x3.fill") }
            RevealView()
                .tabItem { Label("播放", systemImage: "play.rectangle.fill") }
            RuleView()
                .tabItem { Label("规则与自检", systemImage: "checklist") }
        }
        .padding(16)
        .frame(minWidth: 860, minHeight: 600)
    }
}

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

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("输入 / 输出") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Button("选择 H.264 视频…") { pickInput() }
                        Text(inputURL?.lastPathComponent ?? "未选择")
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("输出位置…") { pickOutput() }
                        Text(outputURL?.lastPathComponent ?? "默认：同名 _veil.mp4")
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 18) {
                        Text(dimensionText).font(.system(.caption, design: .monospaced))
                        Text("块边长 \(blockText)").font(.system(.caption, design: .monospaced))
                    }
                    .foregroundStyle(.secondary)
                }
                .padding(6)
            }

            GroupBox("密钥（256 bit）") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        TextField("PV1-……", text: $keyText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                        Button("随机生成") { generateKey() }
                        Button("复制") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(keyText, forType: .string)
                        }
                        Button("存入钥匙串") {
                            KeychainStore.save(key: keyText, label: "PixelVeil 默认密钥")
                            statusText = "已存入钥匙串"
                        }
                    }
                    Text(strengthText)
                        .font(.caption)
                        .foregroundStyle(strengthColor)
                }
                .padding(6)
            }

            GroupBox("执行") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Button(running ? "转换中…" : "开始转换") { start() }
                            .disabled(running || inputURL == nil || payload.isEmpty)
                        Button("取消") { engine?.cancel() }
                            .disabled(!running)
                        Spacer()
                        Text(statusText).font(.caption).foregroundStyle(.secondary)
                    }
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                }
                .padding(6)
            }

            if let r = report {
                GroupBox("结果") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(r.width)×\(r.height) · 块边长 \(r.blockSize) · \(r.blockCount) 块")
                        Text("分组：\(r.groupSummary)")
                            .font(.system(.caption, design: .monospaced))
                        Text("帧数 \(r.frameCount) · 输出 \(byteString(r.outputBytes))")
                        Text("音轨：\(r.audioSummary)")
                        ForEach(r.notes, id: \.self) { n in
                            Text("注意：\(n)").font(.caption).foregroundStyle(.orange)
                        }
                        HStack {
                            Button("在 Finder 中显示") { revealInFinder() }
                            Text("去“播放”标签页载入这个文件").font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(6)
                }
            }

            if let e = errorText {
                Text(e).foregroundStyle(.red).font(.callout)
            }
            Spacer()
        }
    }

    // MARK: 动作

    private func pickInput() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        inputURL = url
        let base = url.deletingPathExtension().lastPathComponent
        outputURL = url.deletingLastPathComponent()
            .appendingPathComponent(base + "_veil.mp4")
        loadGeometry(url)
    }

    private func pickOutput() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = (outputURL?.lastPathComponent ?? "output_veil.mp4")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        outputURL = url
    }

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
            KeychainStore.save(key: g.pretty, label: "PixelVeil 默认密钥")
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
        let eng = ProtectEngine()
        engine = eng

        DispatchQueue.global(qos: .userInitiated).async {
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
                    running = false
                    progress = 1
                    statusText = "完成 · \(rep.frameCount) 帧"
                }
            } catch {
                DispatchQueue.main.async {
                    running = false
                    statusText = "失败"
                    errorText = error.localizedDescription
                }
            }
        }
    }

    private func revealInFinder() {
        guard let u = outputURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([u])
    }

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

    var body: some View {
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

            HStack {
                TextField("PV1-……（密钥）", text: $keyText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                Button("播放") { startPlayback() }
                    .disabled(opened == nil || keyText.isEmpty)
                Button("暂停") { ctrl.pause() }
                Button("停止") { ctrl.stop() }
            }

            PlayerSurface(layer: ctrl.displayLayer)
                .frame(minHeight: 380)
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
            Spacer(minLength: 0)
        }
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        opened = url
        if let saved = KeychainStore.load(label: "PixelVeil 默认密钥") { keyText = saved }
    }

    private func startPlayback() {
        guard let url = opened else { return }
        ctrl.open(url: url, keyText: keyText)
        ctrl.play()
    }
}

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

// MARK: - 规则与自检

struct RuleView: View {
    @State private var lines: [String] = []
    @State private var running = false

    var body: some View {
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
            Spacer()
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
        """
    }
}
