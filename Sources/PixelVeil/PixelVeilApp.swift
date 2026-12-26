import AVFoundation
import SwiftUI
import PixelVeilCore

@main
struct PixelVeilApp: App {
    init() {
        // 便于 build_dmg.sh / CI 直接跑：PixelVeil --selftest
        let argv = CommandLine.arguments
        if argv.count >= 2, argv[1] == "--convert" { Self.runConvert(argv) }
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

    var body: some Scene {
        WindowGroup("PixelVeil") {
            ContentView()
        }
        .defaultSize(width: 940, height: 660)
    }
}
