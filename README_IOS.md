# PixelVeil iOS / iPadOS 适配说明（v1.3.0：合并音轨混淆）

在 macOS 版（v1.2.2，含规则 7 音轨混淆）基础上，把 PixelVeil 适配为 **iPhone + iPad 通用 App**（iOS 16.0+）。
视频变换规则、音轨混淆规则、密钥派生、密钥格式（1–128 位 ASCII 可打印字符）在 macOS / iOS 两端完全一致：同一密钥在一端转出的混淆片，可在另一端输入同一密钥播放还原（画面 + 声音）。

## 一、代码结构（一份跨平台引擎，两端共用）

```
Sources/
├─ PixelVeilCore/     跨平台纯算法：分块、置换、姿态、roll、密钥派生、AudioMask（音轨小片搬移）、自检向量
├─ PixelVeilKit/      跨平台核心（library）：ProtectEngine（视频+音轨转换）、AudioDecode、RevealController（内存还原播放，含音轨还原）、
│                     RevealEngine（诊断性视频轨还原）、KeychainStore、ContentView（#if os(macOS)/#else）、CLI
├─ PixelVeil/         macOS 可执行入口（PixelVeilApp.swift，命令行走 PixelVeilCLI）
├─ PixelVeilIOS/      iOS App 入口 + Info.plist + AppIcon / AccentColor
└─ pixelveil-selftest macOS 自检命令行（Core 6 项）
PixelVeilIOS.xcodeproj  由 project.yml 经 xcodegen 生成（重新生成：xcodegen generate）
```

- `Package.swift`：swift-tools-version 5.8，platforms `[.iOS(.v16), .macOS(.v13)]`，product `PixelVeilKit` library + `PixelVeil` / `pixelveil-selftest` 可执行。
- iOS 界面三个页签：**保护**（选片 / 生成密钥 / 转换，转换结果含第 7 条音轨摘要）、**播放**（选混淆片 / 输入密钥 / 内存还原播放 + 音轨还原播放 / 分享导出）、**规则与自检**（含规则 7）。

## 二、iOS 适配要点

| 项目 | macOS | iOS / iPadOS |
|---|---|---|
| 选片 | NSOpenPanel | `.fileImporter`（movie / mpeg4 / quicktime），`startAccessingSecurityScopedResource` |
| 输出位置 | NSSavePanel | App 文稿目录（`Documents/`），Info.plist 开启 `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`，可在「文件」App › PixelVeil 中查看并导出 |
| 画面播放 | AVSampleBufferDisplayLayer（NSView 宿主） | 自研 `AVSampleBufferDisplayLayer` 宿主（UIView，layoutSubviews 跟随 bounds） |
| 音轨还原播放 | AVAudioEngine + AVAudioPlayerNode | 同一套 AVAudioEngine；iOS 额外把 `AVAudioSession` 切到 `.playback` 并 `setActive(true)`（静音键打开也出声），停止时释放会话 |
| 音轨转换 | 读 PCM → AudioMasker → 写 m4a AAC → AVMutableComposition passthrough 合流 | 同一套实现；iOS 上 `AudioDecode` / `AVAssetReader` LPCM / `AVAssetWriter` AAC / `AVAssetExportSession` passthrough 均可用 |
| 密钥粘贴 / 复制 | NSPasteboard | UIPasteboard |
| 导出分享 | NSWorkspace | `ShareLink` |
| 转换时息屏 | 无 | `isIdleTimerDisabled` + `beginBackgroundTask` 保活 |
| 视频编码参数 | 码率 + `AVVideoQualityKey 0.75`（CQ 优先） | 只用缩放码率 `max(2 Mbps, W×H×fps×0.12)`（1080p30≈7.5 Mbps）；iOS 的 avc1 不支持 Quality 键，传了会抛异常崩溃 |
| 元数据 | version 1.3.0 + videoEncode + audio 描述 | 相同 |

## 三、构建

```bash
# 1) 生成 Xcode 工程（需要 xcodegen；仓库已带生成好的 PixelVeilIOS.xcodeproj）
xcodegen generate

# 2) 模拟器包
xcodebuild -project PixelVeilIOS.xcodeproj -scheme PixelVeil -configuration Debug \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build/dd CODE_SIGNING_ALLOWED=NO build

# 3) 真机未签名 IPA（输出 build/PixelVeil-<VERSION>-unsigned.ipa，arm64；版本号取自根目录 VERSION 文件）
./build_ipa.sh

# 4) macOS 端（SwiftPM，GUI + 命令行）
swift build && swift run pixelveil-selftest
swift run PixelVeil --selftest
swift run PixelVeil --convert in.mp4 out.mp4 <KEY>      # 画面 + 音轨一起混淆
swift run PixelVeil --audiounmask out.mp4 out.wav <KEY> # 诊断：音轨还原成 WAV
```

### 安装到真机（本机无 Apple 开发者证书，IPA 为未签名）

- 用 **Sideloadly / AltStore / Xcode** 任意一种，以你自己的 Apple ID（免费个人账号亦可，7 天有效）对 `PixelVeil-<VERSION>-unsigned.ipa` 重签后安装；
- 或在 Xcode 打开 `PixelVeilIOS.xcodeproj`，在 Signing & Capabilities 填入自己的 Team 后直接 Run 到手机 / iPad；
- 免费账号重签后首次打开如弹“未受信任的开发者”，到 设置 › 通用 › VPN与设备管理 中信任。

## 四、自测清单

1. `pixelveil-selftest` / `--selftest`：6/6（向量对账、金黄向量、Y+CbCr 平面往返 max|err|=0、epoch=100、密钥生成、音轨小片搬移可逆 `max|err|=0` 且确定性一致）。
2. 带音轨测试片转换（模拟器 / macOS）：输出含 AAC 音轨；`--audiounmask` 还原 WAV 与原始 PCM 比对（见交付说明实测数字）。
3. iOS 模拟器 `--convert` / `--e2e`：画面还原 MAD 与仅视频版本一致。
4. 界面截图：iPhone 14 保护页（结果里显示“音轨：已用同一密钥混淆…”）/ 播放页（显示“音轨已还原 · 48000 Hz · 2 声道…”）/ iPad Air 播放页。

## 五、已知差异与边界

- 合流（passthrough）会丢掉约 256 帧音频尾巴（≈ 5 ms），与 macOS 版一致。
- iOS 无 CQ 质量参数，视频码率用经验公式，体积/画质口径与 macOS 版略有差异；音轨参数两端一致（AAC，`max(96k, 64k×声道)`）。
- 规则本身不是加密（像素值未改，音轨只是块内搬移），与 macOS 版声明一致。
- 真机未实测（开发机无设备/证书），真机行为以模拟器结果和 arm64 Release 构建通过为依据。