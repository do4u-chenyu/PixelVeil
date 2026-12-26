# PixelVeil v1.1

macOS 原生 GUI 工具，按 **像素分块置乱规则 v1.1** 把普通 H.264 视频转换成"画面碎片化"的混淆视频，
并提供一个只能在正确密钥下、在内存里实时还原的自研播放器。

> 前提声明：这套规则**不是加密**。它不改变任何像素值，只有空间位置与朝向被打乱。
> 有动机的对手仍可能通过拼图求解 / 时间平均恢复画面，只是代价从"随手可看"升到"要花功夫"。

---

## 一、我在这个环境里能交付什么、不能交付什么

| 项目 | 状态 |
|---|---|
| 全部源码（Swift Package，含 Core / GUI / 命令行自检） | ✅ 已交付 |
| 自检（真实跑过，非模拟） | ✅ 5/5 通过，见第五节 |
| `build_dmg.sh` 一键出 `PixelVeil.dmg` | ✅ 已交付，**须在你的 Mac 上执行** |
| 已编译好的 `.app` / `.dmg` 文件 | ✅ 已在 macOS 27.3 + Swift 6.4.4（arm64）上构建完成 |

首版是在 Linux 云主机上写的（那台机器没有 Xcode / macOS SDK / `hdiutil`，无法产出 macOS 二进制），
后来在 MacBook Air（macOS 27.3、Swift 6.4.4、arm64）上完成编译、自检与 DMG 打包。

## 一·补 音轨（规则 7，2026-12-26 加入；v1.2.0）

源片的音轨不再被丢弃：用**同一把密钥**做音轨混淆，输出仍是标准 AAC，任何播放器都能播（听到的是打乱的断续音节，听不出原句）。

- 派生：`payload → SHA256 → root`，`stream(purpose:"audio", epoch:超块号)`，与画面共用同一套字节流与拒绝采样
- 变换：**波形级小片搬移**。小片 = 1024 帧（48 kHz ≈ 21.3 ms，与一个 AAC 帧对齐），32 个小片打成一个超块（≈ 0.68 s），只在超块内交换小片先后顺序
- 为什么是"搬小片"而不是"逐样本置换"：逐样本置换会把连续波形打碎成全频噪声，AAC 在 128 k 下对噪声极不友好，实测还原 SNR 只有 5.3 dB；改成整片搬移后波形连续，编码器看到的频谱与原片一致
- 声道：以"帧"（同一时刻各声道）为单位整体搬移，声道关系不破坏
- 尾巴：不足一个超块的尾部原样透传（两端对称）
- 逆变换：把超块内的顺序摆回去，逐样本无损（`SelfTest` 里 `max|err|=0`）
- 读/写路径：两端都用 `AVAssetReader` 的 16-bit 交织 LPCM（`AudioDecode`）
- 落盘流程：视频写临时文件 → 音轨单独写 m4a → `AVMutableComposition` + passthrough 合流（单 writer 同时写两轨会互相等死，实测卡死）；合流会丢掉 256 帧音频尾巴，可忽略

实测（10 s / 48 kHz 双声道源片，密钥同一把）：

| 测试信号 | 混淆版 vs 原片 | 还原 vs 原片 | 纯 AAC 128k 往返基线 |
|---|---|---|---|
| 脉冲串（每 0.5 s 一个） | — | **33.3 dB**（峰值位置逐一命中） | — |
| 粉红噪声（宽带最难） | −2.9 dB | **14.7 dB** | 14.3 dB |

```bash
PixelVeil --audiounmask in.mp4 out.wav <PAYLOAD52> [起始超块号]   # 调试：把音轨还原成 WAV
PixelVeil --convert in.mp4 out.mp4 <PAYLOAD52>                   # 转换（音轨一并处理）
PV_PLAIN=1 PixelVeil --convert ...                               # 视频不混淆的直通基准
```

## 一·补 命令行模式（同一份二进制）

```bash
PixelVeil --selftest                       # 跑 5 项自检，全部通过退出码 0
PixelVeil --convert in.mp4 out.mp4 <PAYLOAD52>   # 无 GUI 的批量转换，打印 JSON 报告
PV_PLAIN=1 PixelVeil --convert in.mp4 out.mp4 <PAYLOAD52>  # 基准对照：跳过变换，只跑同参数编码
```

实测（本机，1080p 25fps 250 帧）：转换端到端 **1.63 s**（约 153 fps）；
混淆片 3.83 MB，同参数直通 2.39 MB → **1.60×**。注意这条链路用 VideoToolbox 硬件编码器且有 ABR 上限，
和之前 x264 同参数对照的 3.4× 不是同一口径。

---

## 二、在 Mac 上出 DMG

```bash
cd PixelVeil
chmod +x build_dmg.sh
./build_dmg.sh              # 本机架构
UNIVERSAL=1 ./build_dmg.sh  # arm64 + x86_64 通用包
```

脚本按顺序做 5 件事：

1. 检查 `swift` 是否可用（缺则提示 `xcode-select --install`）
2. **先跑自检，任一失败立即中止、不打包**
3. `swift build -c release` 构建 `PixelVeil`
4. 组装 `PixelVeil.app`（写 `Info.plist`、拷贝 SwiftPM 资源包、ad-hoc 签名）
5. `hdiutil` 出 `dist/PixelVeil-1.1.0.dmg`，并打印 SHA-256

首次打开若被 Gatekeeper 拦，右键 →「打开」，或：

```bash
xattr -dr com.apple.quarantine dist/PixelVeil.app
```

只用了 ad-hoc 签名（`codesign -s -`）。要正式分发，用你的 Developer ID 重签并 notarize。

---

## 三、目录结构

```
PixelVeil/
├── Package.swift                    # 3 个 target：Core / GUI / selftest
├── build_dmg.sh                     # 一键打包
├── Sources/
│   ├── PixelVeilCore/               # 纯逻辑，无 UI，可单测
│   │   ├── Derivation.swift         # SHA-256 派生 + 拒绝采样 + Fisher-Yates + 姿态
│   │   ├── Tiling.swift             # 分块、同形状组、EPOCH 参数集
│   │   ├── FrameTransform.swift     # 平面级前向/逆向变换（Y 与 CbCr 交织）
│   │   ├── KeyCodec.swift           # 256bit 生成、Crockford Base32、校验位
│   │   ├── SelfTest.swift           # 5 项自检
│   │   └── Resources/vectors.json   # 与 Python 基线对账的向量
│   ├── PixelVeil/                   # GUI
│   │   ├── PixelVeilApp.swift       # @main，支持 `--selftest`
│   │   ├── ContentView.swift        # 保护 / 播放 / 规则与自检 三个页签
│   │   ├── ProtectEngine.swift      # AVAssetReader → 变换 → AVAssetWriter(H.264)
│   │   ├── RevealController.swift   # 解码→内存还原→AVSampleBufferDisplayLayer
│   │   └── KeychainStore.swift      # 密钥存钥匙串
│   └── pixelveil-selftest/          # 命令行自检（build_dmg.sh 会调）
└── tools/
    ├── vectors.json                 # 测试向量（Python 生成）
    └── reference/pixelveil_ref.py   # 规范级 Python 基线实现
```

---

## 四、规则 v1.1 在代码里的落点

| 规则条款 | 实现位置 | 关键常量 |
|---|---|---|
| 边长 11–49、取能整除的最大偶数，否则回落 40 | `Tiling.pickBlockSize` | `sMin=11, sMax=49, fallbackS=40` |
| 正方形块 + 余块切长方形、同形状组内置换 | `Tiling.buildGroups` | 组键 `"WxH"` |
| 置换表：密钥派生、组内 Fisher-Yates | `permutation` + `FrameParams.init` | `purpose = "perm:<WxH>"` |
| 姿态：方形 8 种、长方形 4 种（禁 90°/270°） | `makePoses` | `pose:<WxH>` |
| 姿态语义：先顺时针 rot×90°，再水平镜像 | `FrameTransform.poseIndex` | — |
| 每 100 帧轮换 | `FrameParams(epoch:)` | `Tiling.epochLen = 100` |
| GOP = 100、禁 B 帧、恒定帧率 | `ProtectEngine` 压缩参数 | `AVVideoMaxKeyFrameIntervalKey=100`、`AVVideoAllowFrameReorderingKey=false` |
| 色度随亮度同姿态、尺寸 s/2 | `FrameTransform.transform(scale: 2)` | `elementSize=2`（CbCr 交织按"像素对"旋转） |
| 不改颜色、不改像素值 | 变换只搬运字节 | 自检 `max|err| = 0` |

派生链（Swift 与 Python 逐位一致）：

```
payload52 ──SHA256──► root ──SHA256(root‖purpose‖BE32(epoch))──► seed
seed ──SHA256(seed‖BE32(counter)) 逐块拼接──► keystream
bounded(n) = 拒绝采样（丢弃 u ≥ (2^32÷n)·n），取 u mod n
```

---

## 五、自检结果（本次真实执行）

**Swift 侧**：Linux Swift 6.0.3 + 自建 CryptoKit/Security 垫片，跑的是同一份 `PixelVeilCore` 源码：

```
[PASS] 跨语言向量对账        5 个用例 / 16 项逐位对齐，spec=pixelveil-v1.1
[PASS] 像素金黄向量          100x70 s=16 · 编码差异 0 · 往返差异 0
[PASS] 平面往返（Y + CbCr）   1920x1080 s=40 blocks=1296 epochs=3 max|err|=0
[PASS] epoch 时效（EPOCH=100）帧0/99 → epoch0，帧100 → epoch1
[PASS] 密钥生成与校验        PV1-…-… 长度 69 字符，往返解析通过
```

- 「像素金黄向量」是把 Swift 的编码输出与 Python 的输出**逐字节**比对（同一密钥、同一分块、同一 epoch），
  差异 0 → 两套实现的姿态朝向、置换顺序、CbCr 交织全部一致。
- 「平面往返」用伪随机数据覆盖 3 个 epoch，编码再解码后 `max|err| = 0`。

**Python 基线**（同一规则，跑真实视频）：

```
[static] 1920x1080 s=40 blocks=1296 max|err|=0
[video]  assets/src_10s.mp4 frames=250 s=40 epochs=[0,1,2] max|err|=0
```

250 帧跨越 3 个 epoch，逐像素完全还原。

**尚未验证**的部分（因为要 macOS 运行时）：

- AVFoundation 那条链路的端到端可逆性（解码→变换→x264 编码→解码→还原）。
  算法层已 `max|err|=0`，但**x264 有损压缩会引入误差**——见下面"已知代价"。
- GUI 的实际交互、播放节奏、`AVSampleBufferDisplayLayer` 的时钟行为。

---

## 六、已知代价与限制（请先读）

1. **码率会涨，不是 1:1。** 实测拟合（1080p，仅置换）：`k ≈ 0.93 + 99/s`。
   `s=40` → 约 **3.4–3.5 倍**。想压低就调大 s（s=120 约 1.77 倍），但块越大越好破解。
   这是"安全性 ↔ 码率"的纯线性权衡，没有免费午餐。
2. **有损编码后无法逐像素还原。** 规则本身无损，但 H.264 是有损的。
   Protect 输出的混淆片再解码，会带着压缩误差；播放端还原得到的是"接近原片"而不是"等于原片"。
   要严格 `max|err|=0`，必须走无损编码（`libx264rgb qp0` 之类），代价是文件巨大。
3. **播放器不支持拖动进度条。** epoch 靠帧序号派生，跳帧会算错。目前是"从头顺放"；暂停/继续可以。
4. **HDR / 10-bit 源片**会被转成 8-bit 4:2:0（420v），HDR 信息丢失，界面会给出提示。
5. **不是加密。** 没有密码学机密性；有动机的攻击者可用拼图求解与多帧平均。
   每 100 帧轮换把时间平均窗口压到 100 帧以内，是有意的加固。
6. 分辨率必须是偶数；奇数边直接拒绝（YUV 4:2:0 色度是半分辨率，无法对齐）。

---

## 七、GUI 一览

- **保护**：选输入视频 → 自动显示分辨率/块边长/块数 → 密钥（随机生成 256 bit 或粘贴）→ 输出位置 → 开始。
  完成后显示帧数、分组构成、输出体积，并可「在 Finder 中显示」。
- **播放**：打开混淆视频 → 输入密钥 → 播放/暂停/停止。画面在内存里还原后直接送渲染层，明文帧不落盘。
  顶部会显示当前 epoch 与帧号。
- **规则与自检**：规则全文可选中复制；一键运行第五节那 5 项自检。
- 密钥保存在钥匙串（`com.pixelveil.keys`）。

---

## 八、密钥格式

```
PV1-XXXXXX-XXXXXX-XXXXXX-XXXXXX-XXXXXX-XXXXXX-XXXXXX-XXXXXX-XXXX-CCCC
└─┬─┘└──────────────────── 52 位 Crockford Base32 ───────────────────┘└┬─┘
 前缀            256 bit = 32 字节（CSPRNG 生成）                      4 位校验
```

- 字符表 `0123456789ABCDEFGHJKMNPQRSTVWXYZ`（去掉 I/L/O/U，避免手抄歧义）
- 校验位 = `SHA256(payload)` 前 4 字节各取低 5 bit 映射到字符表
- 输入时自动去掉前缀、连字符、空格，并做 I→1、L→1、O→0 纠错
- 总长 69 字符，强度恒为 256 bit
