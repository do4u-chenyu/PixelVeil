import AVFoundation
import SwiftUI
import PixelVeilCore

@main
struct PixelVeilApp: App {
    init() {
        // 便于 build_dmg.sh / CI 直接跑：PixelVeil --selftest
        let argv = CommandLine.arguments
        if argv.count >= 2, argv[1] == "--convert" { Self.runConvert(argv) }
        if argv.count >= 2, argv[1] == "--audiounmask" { Self.runAudioUnmask(argv) }
        if argv.count >= 2, argv[1] == "--reveal" { Self.runReveal(argv) }
        if CommandLine.arguments.contains("--selftest") {
            let results = SelfTest.runAll()
            var failed = 0
            for r in results {
                print((r.passed ? "[PASS] " : "[FAIL] ") + r.title + " — " + r.detail)
                if !r.passed { failed += 1 }
            }
            print(failed == 0 ? "SELFTEST OK (\(results.count)/\(results.count))"
                              : "SELFTEST FAILED (\(failed)/\(results.count))")
            exit(failed == 0 ? 0 : 1)
        }
    }

    static func runConvert(_ args: [String]) -> Never {
        guard args.count >= 5 else {
            FileHandle.standardError.write(Data("用法: PixelVeil --convert <in.mp4> <out.mp4> <PAYLOAD52>\n".utf8))
            exit(2)
        }
        let eng = ProtectEngine()
        do {
            let rep = try eng.run(input: URL(fileURLWithPath: args[2]),
                                  output: URL(fileURLWithPath: args[3]),
                                  payload: args[4],
                                  forcedBlockSize: nil) { p, m in
                FileHandle.standardError.write(Data(String(format: "\r%3.0f%% %@          ", p * 100, m).utf8))
            }
            FileHandle.standardError.write(Data("\n".utf8))
            let dict: [String: Any] = [
                "frameCount": rep.frameCount, "width": rep.width, "height": rep.height,
                "blockSize": rep.blockSize, "blockCount": rep.blockCount,
                "groups": rep.groupSummary, "outputBytes": rep.outputBytes,
            ]
            if let d = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
               let t = String(data: d, encoding: .utf8) {
                print(t)
            }
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("错误: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    /// 诊断：把混淆片视频轨还原成明文 mp4（不处理音轨）
    /// 可选第 5 参 startFrame：切片第一帧对应原片的帧号（须为 100 的倍数）
    static func runReveal(_ args: [String]) -> Never {
        guard args.count >= 5 else {
            FileHandle.standardError.write(
                Data("用法: PixelVeil --reveal <in.mp4> <out.mp4> <PAYLOAD52> [startFrame]\n".utf8))
            exit(2)
        }
        do {
            let startFrame = args.count >= 6 ? (Int(args[5]) ?? 0) : 0
            let frames = try RevealEngine.reveal(
                input: URL(fileURLWithPath: args[2]),
                output: URL(fileURLWithPath: args[3]),
                payload: args[4],
                startFrame: startFrame)
            print("{\"revealed\":true,\"frames\":\(frames),\"startFrame\":\(startFrame)}")
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("错误: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    /// 调试用：把混淆片里的音轨还原成 WAV，用来核对音轨往返
    static func runAudioUnmask(_ args: [String]) -> Never {
        guard args.count >= 5 else {
            FileHandle.standardError.write(Data("用法: PixelVeil --audiounmask <in.mp4> <out.wav> <PAYLOAD52>\n".utf8))
            exit(2)
        }
        do {
            let pcm = try AudioDecode.decodeAll(url: URL(fileURLWithPath: args[2]))
            let ch = pcm.channels
            let startBlock = args.count >= 6 ? (Int(args[5]) ?? 0) : 0
            let masker = AudioMasker(payload: args[4], channels: ch, startBlock: startBlock)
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
            let dstURL = URL(fileURLWithPath: args[3])
            try? FileManager.default.removeItem(at: dstURL)
            let file = try AVAudioFile(forWriting: dstURL, settings: fmt.settings)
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
            print("{\"unmasked\":true,\"channels\":\(ch),\"frames\":\(frames)}")
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("错误: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    var body: some Scene {
        WindowGroup("PixelVeil") {
            ContentView()
        }
        .defaultSize(width: 940, height: 660)
    }
}
