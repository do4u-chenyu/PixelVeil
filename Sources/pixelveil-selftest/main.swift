// pixelveil-selftest：命令行自检。全部通过退出码 0，任一失败退出码 1。
// 用途：build_dmg.sh 在打包前强制跑一遍；也可单独 `swift run pixelveil-selftest`
#if os(macOS)
import Foundation
import PixelVeilCore

setvbuf(stdout, nil, _IONBF, 0)

let results = SelfTest.runAll()
var failed = 0

print(String(repeating: "=", count: 62))
print("PixelVeil v1.3 自检")
print(String(repeating: "=", count: 62))

for r in results {
    let mark = r.passed ? "PASS" : "FAIL"
    if !r.passed { failed += 1 }
    print("[\(mark)] \(r.title)")
    print("       \(r.detail)")
}

print(String(repeating: "-", count: 62))
print(failed == 0 ? "全部通过（\(results.count)/\(results.count)）"
                  : "失败 \(failed) 项 / 共 \(results.count) 项")
exit(failed == 0 ? 0 : 1)
#endif