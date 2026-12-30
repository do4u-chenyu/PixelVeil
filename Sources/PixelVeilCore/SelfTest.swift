import CryptoKit
import Foundation

public struct SelfTestResult {
    public let title: String
    public let passed: Bool
    public let detail: String
}

public enum SelfTest {

    // MARK: - 向量文件

    static func vectorsURL() -> URL? {
        let bundle = Bundle.module
        let candidates: [URL?] = [
            bundle.url(forResource: "vectors", withExtension: "json", subdirectory: "Resources"),
            bundle.url(forResource: "vectors", withExtension: "json"),
        ]
        for c in candidates { if let u = c { return u } }
        return nil
    }

    struct VectorDoc: Decodable {
        struct Group: Decodable {
            let name: String
            let count: Int
            let w: Int
            let h: Int
            let permHead: [Int]
            let poseRawHead: [Int]
        }
        struct Pixel: Decodable {
            let width: Int
            let height: Int
            let blockSize: Int
            let epoch: Int
            let yBase64: String
            let cBase64: String
        }
        struct Case: Decodable {
            let width: Int
            let height: Int
            let blockSize: Int
            let epoch: Int
            let groups: [Group]
        }
        let spec: String
        let epochLen: Int
        let key: String
        let payload: String
        let cases: [Case]
        let pixel: Pixel?
    }

    /// 与 Python 参考实现逐位对账
    public static func runVectorCheck() -> SelfTestResult {
        guard let url = vectorsURL() else {
            return SelfTestResult(title: "向量文件", passed: false, detail: "找不到 vectors.json")
        }
        do {
            let data = try Data(contentsOf: url)
            let doc = try JSONDecoder().decode(VectorDoc.self, from: data)
            var failures: [String] = []
            var checks = 0

            for c in doc.cases {
                guard let tiling = try? Tiling(width: c.width, height: c.height,
                                              forcedBlockSize: c.blockSize) else {
                    failures.append("分块失败 \(c.width)x\(c.height)")
                    continue
                }
                if tiling.blockSize != c.blockSize {
                    failures.append("blockSize \(tiling.blockSize) != \(c.blockSize)")
                }
                let params = FrameParams(tiling: tiling,
                                         derivation: KeyDerivation(key: doc.payload),
                                         epoch: c.epoch)
                let keys = Set(params.groups.map { $0.group.key })
                for g in c.groups {
                    guard let rt = params.groups.first(where: { $0.group.key == g.name }) else {
                        failures.append("缺组 \(g.name) @\(c.width)x\(c.height)")
                        continue
                    }
                    if rt.group.blocks.count != g.count {
                        failures.append("块数 \(rt.group.blocks.count) != \(g.count) (\(g.name))")
                    }
                    let permHead = Array(rt.perm.prefix(g.permHead.count))
                    if permHead != g.permHead {
                        failures.append("perm 不一致 \(g.name) @\(c.width)x\(c.height)/e\(c.epoch)")
                    }
                    checks += 1
                    let poseHead = rt.poses.prefix(g.poseRawHead.count).map { $0.raw }
                    if Array(poseHead) != g.poseRawHead {
                        failures.append("pose 不一致 \(g.name) @\(c.width)x\(c.height)/e\(c.epoch)")
                    }
                    checks += 1
                }
                // 组集合完全一致
                let expectKeys = Set(c.groups.map { $0.name })
                if keys != expectKeys {
                    failures.append("组集合不一致 \(keys) != \(expectKeys)")
                }
                // 色度块尺寸必须为整数
                for g in c.groups where (g.w % 2 != 0 || g.h % 2 != 0) {
                    failures.append("组 \(g.name) 尺寸非偶数，色度无法对齐")
                }
            }

            let detail = failures.isEmpty
                ? "\(doc.cases.count) 个用例 / \(checks) 项逐位对齐，spec=\(doc.spec)"
                : failures.prefix(4).joined(separator: "；")
            return SelfTestResult(title: "跨语言向量对账", passed: failures.isEmpty, detail: detail)
        } catch {
            return SelfTestResult(title: "跨语言向量对账", passed: false,
                                  detail: "解析失败：\(error)")
        }
    }

    /// 金黄向量：Swift 用同一公式重建图案，逐字节比对 Python 的编码结果
    public static func runPixelGolden() -> SelfTestResult {
        guard let url = vectorsURL(), let data = try? Data(contentsOf: url),
              let doc = try? JSONDecoder().decode(VectorDoc.self, from: data),
              let pc = doc.pixel else {
            return SelfTestResult(title: "像素金黄向量", passed: false,
                                  detail: "vectors.json 缺少 pixel 段")
        }
        guard let dy = Data(base64Encoded: pc.yBase64),
              let dc = Data(base64Encoded: pc.cBase64) else {
            return SelfTestResult(title: "像素金黄向量", passed: false, detail: "base64 解码失败")
        }
        guard let tiling = try? Tiling(width: pc.width, height: pc.height,
                                      forcedBlockSize: pc.blockSize) else {
            return SelfTestResult(title: "像素金黄向量", passed: false, detail: "分块失败")
        }
        let deriv = KeyDerivation(key: doc.payload)
        let params = FrameParams(tiling: tiling, derivation: deriv, epoch: pc.epoch)

        let W = pc.width, H = pc.height
        let cw = W / 2, ch = H / 2

        var y = [UInt8](repeating: 0, count: W * H)
        for row in 0..<H {
            for col in 0..<W { y[row * W + col] = UInt8(((col * 7 + row * 3) % 256)) }
        }
        var c = [UInt8](repeating: 0, count: cw * 2 * ch)
        for row in 0..<ch {
            for col in 0..<cw {
                let o = row * cw * 2 + col * 2
                c[o] = UInt8(((col * 5 + row * 11) % 256))
                c[o + 1] = UInt8(((col * 13 + row * 7) % 256))
            }
        }

        let y0 = y, c0 = c
        var encY = [UInt8](repeating: 0, count: W * H)
        var encC = [UInt8](repeating: 0, count: cw * 2 * ch)
        var decY = [UInt8](repeating: 0, count: W * H)
        var decC = [UInt8](repeating: 0, count: cw * 2 * ch)

        y.withUnsafeMutableBytes { s in
            encY.withUnsafeMutableBytes { d in
                FrameTransform.transform(
                    src: Plane(base: s.baseAddress!, stride: W, width: W, height: H, elementSize: 1),
                    dst: Plane(base: d.baseAddress!, stride: W, width: W, height: H, elementSize: 1),
                    scale: 1, params: params, inverse: false)
            }
        }
        c.withUnsafeMutableBytes { s in
            encC.withUnsafeMutableBytes { d in
                FrameTransform.transform(
                    src: Plane(base: s.baseAddress!, stride: cw * 2, width: cw, height: ch, elementSize: 2),
                    dst: Plane(base: d.baseAddress!, stride: cw * 2, width: cw, height: ch, elementSize: 2),
                    scale: 2, params: params, inverse: false)
            }
        }
        encY.withUnsafeBytes { s in
            decY.withUnsafeMutableBytes { d in
                FrameTransform.transform(
                    src: Plane(base: UnsafeMutableRawPointer(mutating: s.baseAddress!),
                               stride: W, width: W, height: H, elementSize: 1),
                    dst: Plane(base: d.baseAddress!, stride: W, width: W, height: H, elementSize: 1),
                    scale: 1, params: params, inverse: true)
            }
        }
        encC.withUnsafeBytes { s in
            decC.withUnsafeMutableBytes { d in
                FrameTransform.transform(
                    src: Plane(base: UnsafeMutableRawPointer(mutating: s.baseAddress!),
                               stride: cw * 2, width: cw, height: ch, elementSize: 2),
                    dst: Plane(base: d.baseAddress!, stride: cw * 2, width: cw, height: ch, elementSize: 2),
                    scale: 2, params: params, inverse: true)
            }
        }

        let expectY = [UInt8](dy)
        let expectC = [UInt8](dc)
        let encDiff = max(maxDiff(expectY, encY), maxDiff(expectC, encC))
        let backDiff = max(maxDiff(y0, decY), maxDiff(c0, decC))
        let ok = encDiff == 0 && backDiff == 0
        return SelfTestResult(
            title: "像素金黄向量（与 Python 逐字节一致）",
            passed: ok,
            detail: "\(W)x\(H) s=\(pc.blockSize) · 编码差异 \(encDiff) · 往返差异 \(backDiff)")
    }

    // MARK: - 平面往返

    /// 随机噪声平面往返：验证 max|err| == 0
    public static func runRoundTrip(width: Int = 1920, height: Int = 1080,
                                    blockSize: Int? = nil,
                                    epochs: [Int] = [0, 1, 2]) -> SelfTestResult {
        var worst = 0
        var blocks = 0
        var s = 0
        do {
            let tiling = try Tiling(width: width, height: height, forcedBlockSize: blockSize)
            s = tiling.blockSize
            blocks = tiling.totalBlocks
            let deriv = KeyDerivation(key: String(repeating: "A", count: 52))
            let ySize = width * height
            let cSize = (width / 2) * (height / 2) * 2

            for epoch in epochs {
                let params = FrameParams(tiling: tiling, derivation: deriv, epoch: epoch)
                var y = randomBytes(ySize)
                var c = randomBytes(cSize)
                let y0 = y, c0 = c

                var encY = [UInt8](repeating: 0, count: ySize)
                var encC = [UInt8](repeating: 0, count: cSize)
                var decY = [UInt8](repeating: 0, count: ySize)
                var decC = [UInt8](repeating: 0, count: cSize)

                y.withUnsafeMutableBytes { srcY in
                    encY.withUnsafeMutableBytes { dstY in
                        let srcP = Plane(base: srcY.baseAddress!, stride: width,
                                         width: width, height: height, elementSize: 1)
                        let dstP = Plane(base: dstY.baseAddress!, stride: width,
                                         width: width, height: height, elementSize: 1)
                        FrameTransform.transform(src: srcP, dst: dstP, scale: 1,
                                                 params: params, inverse: false)
                    }
                }
                c.withUnsafeMutableBytes { srcC in
                    encC.withUnsafeMutableBytes { dstC in
                        let srcP = Plane(base: srcC.baseAddress!, stride: width,
                                         width: width / 2, height: height / 2, elementSize: 2)
                        let dstP = Plane(base: dstC.baseAddress!, stride: width,
                                         width: width / 2, height: height / 2, elementSize: 2)
                        FrameTransform.transform(src: srcP, dst: dstP, scale: 2,
                                                 params: params, inverse: false)
                    }
                }
                encY.withUnsafeBytes { srcY in
                    decY.withUnsafeMutableBytes { dstY in
                        let srcP = Plane(base: UnsafeMutableRawPointer(mutating: srcY.baseAddress!),
                                         stride: width, width: width, height: height,
                                         elementSize: 1)
                        let dstP = Plane(base: dstY.baseAddress!, stride: width,
                                         width: width, height: height, elementSize: 1)
                        FrameTransform.transform(src: srcP, dst: dstP, scale: 1,
                                                 params: params, inverse: true)
                    }
                }
                encC.withUnsafeBytes { srcC in
                    decC.withUnsafeMutableBytes { dstC in
                        let srcP = Plane(base: UnsafeMutableRawPointer(mutating: srcC.baseAddress!),
                                         stride: width, width: width / 2,
                                         height: height / 2, elementSize: 2)
                        let dstP = Plane(base: dstC.baseAddress!, stride: width,
                                         width: width / 2, height: height / 2, elementSize: 2)
                        FrameTransform.transform(src: srcP, dst: dstP, scale: 2,
                                                 params: params, inverse: true)
                    }
                }

                worst = max(worst, maxDiff(y0, decY))
                worst = max(worst, maxDiff(c0, decC))
            }
        } catch {
            return SelfTestResult(title: "平面往返", passed: false, detail: "\(error)")
        }
        let detail = "\(width)x\(height) s=\(s) blocks=\(blocks) epochs=\(epochs.count) max|err|=\(worst)"
        return SelfTestResult(title: "平面往返（Y + CbCr）", passed: worst == 0, detail: detail)
    }

    // MARK: - epoch 时效

    public static func runEpochCheck() -> SelfTestResult {
        guard let tiling = try? Tiling(width: 1920, height: 1080) else {
            return SelfTestResult(title: "epoch 时效", passed: false, detail: "分块失败")
        }
        let deriv = KeyDerivation(key: String(repeating: "A", count: 52))
        let p0 = FrameParams(tiling: tiling, derivation: deriv, epoch: 0)
        let p0b = FrameParams(tiling: tiling, derivation: deriv, epoch: 0)
        let p1 = FrameParams(tiling: tiling, derivation: deriv, epoch: 1)

        var ok = true
        var notes: [String] = []
        // 同一 epoch 必须完全相同
        for (a, b) in zip(p0.groups, p0b.groups) {
            let ra = a.poses.map({ $0.raw })
            let rb = b.poses.map({ $0.raw })
            if a.perm != b.perm || ra != rb {
                ok = false
                notes.append("同 epoch 复算不一致")
            }
        }
        // 跨 epoch 必须不同
        for (a, b) in zip(p0.groups, p1.groups) {
            if a.perm == b.perm {
                ok = false
                notes.append("epoch 0/1 置换表相同")
            }
        }
        // 帧 99 与帧 0 同 epoch，帧 100 进入下一 epoch
        let e0 = 0 / Tiling.epochLen
        let e99 = 99 / Tiling.epochLen
        let e100 = 100 / Tiling.epochLen
        if !(e0 == e99 && e100 == 1) { ok = false; notes.append("epoch 边界错误") }

        let detail = ok
            ? "帧0/99 → epoch0（同参数），帧100 → epoch1；epoch 内复算逐位一致"
            : notes.joined(separator: "；")
        return SelfTestResult(title: "epoch 时效（EPOCH=100）", passed: ok, detail: detail)
    }

    // MARK: - 密钥

    public static func runKeyCheck() -> SelfTestResult {
        do {
            let def = try KeyCodec.generate()
            let one = try KeyCodec.generate(length: 1)
            let long = try KeyCodec.generate(length: 128)
            let allowed = Set(KeyCodec.alphabet)
            let charsOK = def.allSatisfy { allowed.contains($0) }
                && one.allSatisfy { allowed.contains($0) }
                && long.allSatisfy { allowed.contains($0) }
            let roundTrip = (try? KeyCodec.validate(def)) == def
                && (try? KeyCodec.validate(one)) == one
                && (try? KeyCodec.validate(long)) == long
            let custom = "Ab-!@#9~|$'\"{}[]:;,.?/`^_=+()*&%<>"
            let acceptsCustom = (try? KeyCodec.validate(" \(custom)\n")) == custom
            let acceptsSingle = (try? KeyCodec.validate("A")) == "A"
            let rejectsEmpty = (try? KeyCodec.validate("  \n")) == nil
            let rejectsSpace = (try? KeyCodec.validate("a b")) == nil
            let rejectsNewline = (try? KeyCodec.validate("a\nb")) == nil
            let rejectsLong = (try? KeyCodec.validate(String(repeating: "a", count: 129))) == nil
            let rejectsNonASCII = (try? KeyCodec.validate("密钥")) == nil
            let rejectsZero = (try? KeyCodec.generate(length: 0)) == nil
            let rejectsOver = (try? KeyCodec.generate(length: 129)) == nil
            let bitsOK = KeyCodec.effectiveBits(def) > 0 && KeyCodec.effectiveBits("A") > 0
                && KeyCodec.effectiveBits(String(repeating: "!", count: 128)) > 0
            let ok = def.count == KeyCodec.defaultLength && def.count == 8
                && one.count == 1 && long.count == 128
                && charsOK && roundTrip && acceptsCustom && acceptsSingle
                && rejectsEmpty && rejectsSpace && rejectsNewline && rejectsLong
                && rejectsNonASCII && rejectsZero && rejectsOver && bitsOK
            return SelfTestResult(title: "密钥生成与校验", passed: ok,
                                  detail: "默认 \(def.count) 位 · 1/128 位生成 · 94 字符集 · 全部校验用例\(ok ? "通过" : "失败")")
        } catch {
            return SelfTestResult(title: "密钥生成与校验", passed: false, detail: "\(error)")
        }
    }

    /// 音轨：超块内小片搬移必须逐样本可逆，且两次实例化结果一致（确定性）
    public static func runAudioCheck() -> SelfTestResult {
        let channels = 2
        let chunk = 1024
        let superChunks = 4              // 自检用小超块（4 × 1024 帧）省时间
        let frames = superChunks * chunk * 2 + 777   // 2 个超块 + 一个尾巴
        let payload = String(repeating: "A", count: 52)
        var src = [Int16](repeating: 0, count: frames * channels)
        let raw = randomBytes(frames * channels * 2)
        for i in 0..<src.count { src[i] = Int16(bitPattern: UInt16(raw[i * 2]) << 8 | UInt16(raw[i * 2 + 1])) }

        let enc = AudioMasker(key: payload, channels: channels,
                              blockFrames: chunk, superChunks: superChunks)
        let dec = AudioMasker(key: payload, channels: channels,
                              blockFrames: chunk, superChunks: superChunks)
        // 分两半喂，验证跨缓冲的块边界一致
        let half = (frames / 2) * channels
        var masked: [Int16] = []
        masked += enc.process(Array(src[0..<half]), inverse: false)
        masked += enc.process(Array(src[half...]), inverse: false)
        masked += enc.flush()

        var back: [Int16] = []
        back += dec.process(Array(masked[0..<half]), inverse: true)
        back += dec.process(Array(masked[half...]), inverse: true)
        back += dec.flush()

        // 确定性：另一个实例重跑一遍，输出要一致
        let enc2 = AudioMasker(key: payload, channels: channels,
                               blockFrames: chunk, superChunks: superChunks)
        var masked2: [Int16] = []
        masked2 += enc2.process(src, inverse: false)
        masked2 += enc2.flush()

        let sameLen = back.count == src.count && masked.count == src.count
        let diff = sameLen ? maxDiffI16(src, back) : 9999
        let deterministic = masked2 == masked
        // 打散后必须和原文不同，否则等于没混淆
        let changed = sameLen ? maxDiffI16(src, masked) : 0
        let ok = sameLen && diff == 0 && deterministic && changed > 1000
        return SelfTestResult(
            title: "音轨小片搬移可逆",
            passed: ok,
            detail: "\(frames) 帧 × \(channels) 声道 · 往返 max|err|=\(diff) · 确定性 \(deterministic ? "一致" : "不一致") · 打散幅度 \(changed)")
    }

    static func maxDiffI16(_ a: [Int16], _ b: [Int16]) -> Int {
        var m = 0
        for i in 0..<min(a.count, b.count) {
            let d = abs(Int(a[i]) - Int(b[i]))
            if d > m { m = d }
        }
        return m
    }

    /// 摘要：跑全部自检
    public static func runAll() -> [SelfTestResult] {
        [runVectorCheck(), runPixelGolden(), runRoundTrip(), runEpochCheck(),
         runKeyCheck(), runAudioCheck()]
    }

    // MARK: - 工具

    static func randomBytes(_ n: Int) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: n)
        var seed = UInt64(0x9E3779B97F4A7C15)
        for i in 0..<n {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            b[i] = UInt8(truncatingIfNeeded: seed >> 33)
        }
        return b
    }

    static func maxDiff(_ a: [UInt8], _ b: [UInt8]) -> Int {
        var m = 0
        for i in 0..<min(a.count, b.count) {
            let d = abs(Int(a[i]) - Int(b[i]))
            if d > m { m = d }
        }
        return m
    }
}
