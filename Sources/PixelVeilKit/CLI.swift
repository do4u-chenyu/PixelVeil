import AVFoundation
import CoreVideo
import Foundation
import PixelVeilCore

/// 命令行模式（macOS 与 iOS 模拟器都可触发）：
///   --selftest                                        跑 Core 自检（含音轨小片搬移）
///   --convert <in.mp4> <out.mp4> <KEY>               只转换（画面 + 音轨），打印 JSON 报告
///   --e2e <in.mp4> <KEY>                             端到端往返：转换 → 解码还原 → 与原片逐帧比对
///   --reveal <in.mp4> <out.mp4> <KEY> [startFrame]   诊断：把视频轨还原成明文 mp4（不处理音轨）
///   --audiounmask <in.mp4> <out.wav> <KEY> [起始超块] 诊断：把音轨还原成 WAV
///   <KEY>：1–128 位 ASCII 可打印字符（字母/数字/特殊符号，不含空格），shell 中请用单引号包裹
public enum PixelVeilCLI {

    public static func handle() {
        let argv = CommandLine.arguments
        if argv.contains("--selftest") { runSelfTest() }
        if let i = argv.firstIndex(of: "--convert"), argv.count > i + 3 {
            runConvert(Array(argv[(i + 1)...(i + 3)]))
        }
        if let i = argv.firstIndex(of: "--e2e"), argv.count > i + 2 {
            runE2E(Array(argv[(i + 1)...(i + 2)]))
        }
        if let i = argv.firstIndex(of: "--reveal") {
            let rest = Array(argv[(i + 1)...].prefix(4))
            if rest.count >= 3 { runReveal(rest) }
        }
        if let i = argv.firstIndex(of: "--audiounmask") {
            let rest = Array(argv[(i + 1)...].prefix(4))
            if rest.count >= 3 { runAudioUnmask(rest) }
        }
    }

    // MARK: - 自检

    private static func runSelfTest() -> Never {
        let results = SelfTest.runAll()
        var failed = 0
        for r in results {
            print((r.passed ? "[PASS] " : "[FAIL] ") + r.title + " — " + r.detail)
            if !r.passed { failed += 1 }
        }
        print(failed == 0 ? "SELFTEST OK (\(results.count)/\(results.count))"
                          : "SELFTEST FAILED (\(failed)/\(results.count))")
        fflush(stdout)
        exit(failed == 0 ? 0 : 1)
    }

    // MARK: - 转换

    private static func runConvert(_ args: [String]) -> Never {
        guard args.count >= 3 else {
            print("用法: PixelVeil --convert <in.mp4> <out.mp4> <KEY>")
            fflush(stdout)
            exit(2)
        }
        do {
            let rep = try ProtectEngine().run(
                input: URL(fileURLWithPath: args[0]),
                output: URL(fileURLWithPath: args[1]),
                key: args[2], forcedBlockSize: nil) { p, m in
                    FileHandle.standardError.write(Data(String(format: "\r%3.0f%% %@          ", p * 100, m).utf8))
                }
            let dict: [String: Any] = [
                "frameCount": rep.frameCount, "width": rep.width, "height": rep.height,
                "blockSize": rep.blockSize, "blockCount": rep.blockCount,
                "groups": rep.groupSummary, "outputBytes": rep.outputBytes,
                "audioSummary": rep.audioSummary,
            ]
            if let d = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
               let t = String(data: d, encoding: .utf8) {
                print(t)
            }
            fflush(stdout)
            exit(0)
        } catch {
            print("错误: \(error.localizedDescription)")
            fflush(stdout)
            exit(1)
        }
    }

    // MARK: - 端到端往返（转换 → 解码 → 逆变换 → 比对原片）

    private static func runE2E(_ args: [String]) -> Never {
        guard args.count >= 2 else {
            print("用法: PixelVeil --e2e <in.mp4> <KEY>")
            fflush(stdout)
            exit(2)
        }
        do {
            let input = URL(fileURLWithPath: args[0])
            let payload = try KeyCodec.validate(args[1])
            let out = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("pv_e2e_out.mp4")
            let started = Date()
            let rep = try ProtectEngine().run(input: input, output: out, key: payload,
                                              forcedBlockSize: nil) { _, _ in }
            let convertSeconds = Date().timeIntervalSince(started)

            // 1) 读原片与混淆片，逐帧配对
            let origAsset = AVURLAsset(url: input)
            let obfAsset = AVURLAsset(url: out)
            guard let ot = origAsset.tracks(withMediaType: .video).first,
                  let bt = obfAsset.tracks(withMediaType: .video).first else {
                throw ProtectError.noVideoTrack
            }
            let settings: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String:
                    Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
            let r1 = try AVAssetReader(asset: origAsset)
            let o1 = AVAssetReaderTrackOutput(track: ot, outputSettings: settings)
            o1.alwaysCopiesSampleData = false
            r1.add(o1)
            let r2 = try AVAssetReader(asset: obfAsset)
            let o2 = AVAssetReaderTrackOutput(track: bt, outputSettings: settings)
            o2.alwaysCopiesSampleData = false
            r2.add(o2)
            guard r1.startReading(), r2.startReading() else {
                throw ProtectError.readerFailed("e2e 读取启动失败")
            }
            guard let fdSample = o2.copyNextSampleBuffer(),
                  let firstBuf = CMSampleBufferGetImageBuffer(fdSample) else {
                throw ProtectError.readerFailed("e2e 混淆片无帧")
            }
            let w = CVPixelBufferGetWidth(firstBuf)
            let h = CVPixelBufferGetHeight(firstBuf)
            let tiling = try Tiling(width: w, height: h)
            let deriv = KeyDerivation(key: payload)

            var index = 0
            var compared = 0
            var sumOrigVsInv = 0.0
            var sumOrigVsObf = 0.0
            var worst = 0.0
            var paramsCache: [Int: FrameParams] = [:]
            var haveObf: CMSampleBuffer? = fdSample

            while true {
                guard let so = o1.copyNextSampleBuffer() else { break }
                let sb: CMSampleBuffer
                if index == 0, let f = haveObf { sb = f } else {
                    guard let next = o2.copyNextSampleBuffer() else { break }
                    sb = next
                }
                guard let po = CMSampleBufferGetImageBuffer(so),
                      let pb = CMSampleBufferGetImageBuffer(sb) else {
                    index += 1
                    continue
                }
                if index % 15 == 0 || index == rep.frameCount - 1 {
                    let epoch = index / Tiling.epochLen
                    let params: FrameParams
                    if let c = paramsCache[epoch] { params = c } else {
                        params = FrameParams(tiling: tiling, derivation: deriv, epoch: epoch)
                        paramsCache[epoch] = params
                    }
                    var dst: CVPixelBuffer?
                    let attrs: [String: Any] = [
                        kCVPixelBufferPixelFormatTypeKey as String: Int(CVPixelBufferGetPixelFormatType(pb)),
                        kCVPixelBufferWidthKey as String: w,
                        kCVPixelBufferHeightKey as String: h,
                        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                    ]
                    CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                        CVPixelBufferGetPixelFormatType(pb),
                                        attrs as CFDictionary, &dst)
                    guard let d = dst else { continue }
                    CVPixelBufferLockBaseAddress(po, .readOnly)
                    CVPixelBufferLockBaseAddress(pb, .readOnly)
                    CVPixelBufferLockBaseAddress(d, [])
                    inverse(src: pb, dst: d, params: params)
                    let madInv = meanAbsDiffY(po, d)
                    let madObf = meanAbsDiffY(po, pb)
                    CVPixelBufferUnlockBaseAddress(d, [])
                    CVPixelBufferUnlockBaseAddress(pb, .readOnly)
                    CVPixelBufferUnlockBaseAddress(po, .readOnly)
                    sumOrigVsInv += madInv
                    sumOrigVsObf += madObf
                    worst = max(worst, madInv)
                    compared += 1
                }
                index += 1
            }
            r1.cancelReading()
            r2.cancelReading()
            try? FileManager.default.removeItem(at: out)

            let dict: [String: Any] = [
                "frames": rep.frameCount, "compared": compared,
                "width": w, "height": h, "blockSize": tiling.blockSize,
                "convertSeconds": (convertSeconds * 100).rounded() / 100,
                "outputBytes": rep.outputBytes,
                "obfuscatedVsOriginalMAD": compared > 0 ? (sumOrigVsObf / Double(compared) * 100).rounded() / 100 : -1,
                "revealedVsOriginalMAD": compared > 0 ? (sumOrigVsInv / Double(compared) * 100).rounded() / 100 : -1,
                "worstFrameMAD": (worst * 100).rounded() / 100,
            ]
            if let d = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
               let t = String(data: d, encoding: .utf8) {
                print(t)
            }
            fflush(stdout)
            exit(compared > 0 && sumOrigVsInv / Double(compared) < 8.0 ? 0 : 1)
        } catch {
            print("错误: \(error.localizedDescription)")
            fflush(stdout)
            exit(1)
        }
    }

    // MARK: - 诊断：视频轨还原（明文 mp4，不处理音轨）

    private static func runReveal(_ args: [String]) -> Never {
        let startFrame = args.count >= 4 ? (Int(args[3]) ?? 0) : 0
        do {
            let frames = try RevealEngine.reveal(
                input: URL(fileURLWithPath: args[0]),
                output: URL(fileURLWithPath: args[1]),
                key: args[2], startFrame: startFrame)
            print("{\"revealed\":true,\"frames\":\(frames),\"startFrame\":\(startFrame)}")
            fflush(stdout)
            exit(0)
        } catch {
            print("错误: \(error.localizedDescription)")
            fflush(stdout)
            exit(1)
        }
    }

    // MARK: - 诊断：音轨还原成 WAV（核对音轨往返）

    private static func runAudioUnmask(_ args: [String]) -> Never {
        let startBlock = args.count >= 4 ? (Int(args[3]) ?? 0) : 0
        do {
            let key = try KeyCodec.validate(args[2])
            let pcm = try AudioDecode.decodeAll(url: URL(fileURLWithPath: args[0]))
            let ch = pcm.channels
            let masker = AudioMasker(key: key, channels: ch, startBlock: startBlock)
            var restored = masker.process(pcm.samples, inverse: true)
            restored.append(contentsOf: masker.flush())
            let frames = restored.count / ch
            guard frames > 0,
                  let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                          sampleRate: pcm.sampleRate,
                                          channels: AVAudioChannelCount(ch),
                                          interleaved: true) else {
                throw NSError(domain: "PixelVeil", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "无法建立音频格式"])
            }
            let dstURL = URL(fileURLWithPath: args[1])
            try? FileManager.default.removeItem(at: dstURL)
            // 写 WAV 放进独立函数：AVAudioFile 在析构时才回填文件头长度，必须让它先释放再 exit
            try writeWAV(restored: restored, channels: ch, sampleRate: pcm.sampleRate,
                         frames: frames, format: fmt, to: dstURL)
            print("{\"unmasked\":true,\"channels\":\(ch),\"frames\":\(frames)}")
            fflush(stdout)
            exit(0)
        } catch {
            print("错误: \(error.localizedDescription)")
            fflush(stdout)
            exit(1)
        }
    }

    /// 把还原出的 Int16 交织 PCM 写成 WAV。函数返回时 AVAudioFile 释放，文件头长度才会被回填。
    private static func writeWAV(restored: [Int16], channels ch: Int, sampleRate: Double,
                                 frames: Int, format: AVAudioFormat, to dstURL: URL) throws {
        let file = try AVAudioFile(forWriting: dstURL, settings: format.settings)
        // 写入必须用文件的 processingFormat（float32 去交织），否则 CoreAudio 报 -50
        let outFmt = file.processingFormat
        guard let buf = AVAudioPCMBuffer(pcmFormat: outFmt,
                                         frameCapacity: AVAudioFrameCount(frames)) else {
            throw NSError(domain: "PixelVeil", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "无法建立音频缓冲"])
        }
        buf.frameLength = AVAudioFrameCount(frames)
        if let dst = buf.floatChannelData {
            for c in 0..<ch {
                for i in 0..<frames { dst[c][i] = Float(restored[i * ch + c]) / 32767.0 }
            }
        }
        try file.write(from: buf)
    }

    private static func inverse(src: CVPixelBuffer, dst: CVPixelBuffer, params: FrameParams) {
        guard let sY = CVPixelBufferGetBaseAddressOfPlane(src, 0),
              let dY = CVPixelBufferGetBaseAddressOfPlane(dst, 0) else { return }
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        let sp = Plane(base: sY, stride: CVPixelBufferGetBytesPerRowOfPlane(src, 0),
                       width: w, height: h, elementSize: 1)
        let dp = Plane(base: dY, stride: CVPixelBufferGetBytesPerRowOfPlane(dst, 0),
                       width: w, height: h, elementSize: 1)
        FrameTransform.transform(src: sp, dst: dp, scale: 1, params: params, inverse: true)

        if CVPixelBufferGetPlaneCount(src) > 1,
           let sC = CVPixelBufferGetBaseAddressOfPlane(src, 1),
           let dC = CVPixelBufferGetBaseAddressOfPlane(dst, 1) {
            let cw = CVPixelBufferGetWidthOfPlane(src, 1)
            let ch = CVPixelBufferGetHeightOfPlane(src, 1)
            let sp2 = Plane(base: sC, stride: CVPixelBufferGetBytesPerRowOfPlane(src, 1),
                            width: cw, height: ch, elementSize: 2)
            let dp2 = Plane(base: dC, stride: CVPixelBufferGetBytesPerRowOfPlane(dst, 1),
                            width: cw, height: ch, elementSize: 2)
            FrameTransform.transform(src: sp2, dst: dp2, scale: 2, params: params, inverse: true)
        }
    }

    /// Y 平面平均绝对差
    private static func meanAbsDiffY(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        guard let pa = CVPixelBufferGetBaseAddressOfPlane(a, 0),
              let pb = CVPixelBufferGetBaseAddressOfPlane(b, 0) else { return -1 }
        let w = CVPixelBufferGetWidthOfPlane(a, 0)
        let h = CVPixelBufferGetHeightOfPlane(a, 0)
        let sa = CVPixelBufferGetBytesPerRowOfPlane(a, 0)
        let sb = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        var sum = 0
        let ap = pa.assumingMemoryBound(to: UInt8.self)
        let bp = pb.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            let ra = ap + y * sa
            let rb = bp + y * sb
            for x in 0..<w {
                let d = Int(ra[x]) - Int(rb[x])
                sum += d >= 0 ? d : -d
            }
        }
        return Double(sum) / Double(w * h)
    }
}