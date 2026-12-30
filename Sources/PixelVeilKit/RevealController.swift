import AVFoundation
import CoreVideo
import Foundation
import PixelVeilCore

/// 播放端：先解码到内存，逐帧在内存里还原，再交给 AVSampleBufferDisplayLayer 渲染。
/// 明文帧不落盘。
public final class RevealController: ObservableObject {
    public enum State: String {
        case idle = "待载入"
        case loading = "加载中"
        case playing = "播放中"
        case paused = "已暂停"
        case finished = "播放结束"
        case failed = "出错"
    }

    @Published public var state: State = .idle
    @Published public var message: String = "选择一个混淆视频并输入密钥"
    @Published public var progress: Double = 0
    @Published public var frames: Int = 0
    /// 当前帧号（用于进度条绑定），pump 期间实时更新。
    @Published public var currentFrame: Int = 0
    @Published public var info: String = ""

    /// 视频总帧数，首次 pump 完成后设置。
    @Published public var totalFrames: Int = 0
    /// 估算的 fps（来自 track.nominalFrameRate）。
    @Published public var estimatedFPS: Double = 30
    /// 打开的视频 URL，seek 时需要。
    private(set) var currentURL: URL?

    public let displayLayer = AVSampleBufferDisplayLayer()
    private var timebase: CMTimebase?

    // 音轨：解码后先在内存里还原，再交给 AVAudioEngine；明文音频同样不落盘
    private let audioEngine = AVAudioEngine()
    private let audioNode = AVAudioPlayerNode()
    private var audioBuffer: AVAudioPCMBuffer?
    private var audioAttached = false
    private var audioStarted = false
    /// 已还原 PCM 对应的文件与密钥，seek 时同一文件复用、不重新解码
    private var preparedAudioURL: URL?
    private var preparedAudioKey: String?
    @Published public var audioInfo: String = "无音轨"

    private let queue = DispatchQueue(label: "pixelveil.reveal", qos: .userInitiated)
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var paramsCache: [Int: FrameParams] = [:]
    private var tiling: Tiling?
    private var deriv: KeyDerivation?
    private var running = false
    private var paused = false
    private var scrubbing = false
    /// 上一次打开的密钥文本，用于 seek。
    private var keyText = ""

    // 会话标识（queue 上读写）：换片 / 换密钥时清空 seek 快速路径缓存
    private var sessionURL: URL?
    private var sessionKey: String?

    // seek 快速路径：帧号 → PTS 表（queue 上读写，只增不改）
    private var ptsTable: [CMTime] = []

    // 还原帧内存缓冲：明文帧仅存内存，按字节预算 LRU 淘汰
    private struct CachedFrame {
        let pixelBuffer: CVPixelBuffer
        let pts: CMTime
        let duration: CMTime
        let bytes: Int
    }
    private let cacheLock = NSLock()
    private var frameCache: [Int: CachedFrame] = [:]
    private var frameCacheOrder: [Int] = []
    private var frameCacheBytes = 0
    /// 预算：物理内存的 1/12，下限 192 MB、上限 768 MB（1080p ≈ 3.1 MB/帧）
    private static let frameCacheBudget: Int = {
        let phys = Int(ProcessInfo.processInfo.physicalMemory)
        return max(192 * 1024 * 1024, min(768 * 1024 * 1024, phys / 12))
    }()

    // 每帧复用：CVPixelBufferPool + 格式描述
    private let formatLock = NSLock()
    private var pool: CVPixelBufferPool?
    private var poolKey: (width: Int, height: Int, format: OSType)?
    private var cachedFormat: (width: Int, height: Int, format: OSType, desc: CMVideoFormatDescription)?

    // 取消 / 合并：每次 stop / open 递增，旧任务发现过期即退出
    private let generationLock = NSLock()
    private var generation = 0

    private var lastScrubPreview: TimeInterval = 0

    public init() {
        displayLayer.videoGravity = .resizeAspect
        var tb: CMTimebase?
        if CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault,
                                           sourceClock: CMClockGetHostTimeClock(),
                                           timebaseOut: &tb) == noErr, let t = tb {
            CMTimebaseSetRate(t, rate: 0)
            displayLayer.controlTimebase = t
            timebase = t
        }
    }

    // MARK: - 取消代际

    @discardableResult
    private func bumpGeneration() -> Int {
        generationLock.lock(); defer { generationLock.unlock() }
        generation += 1
        return generation
    }

    private var currentGeneration: Int {
        generationLock.lock(); defer { generationLock.unlock() }
        return generation
    }

    private func isCurrent(_ g: Int) -> Bool {
        generationLock.lock(); defer { generationLock.unlock() }
        return g == generation
    }

    // MARK: - 打开

    public func open(url: URL, keyText: String, position: Int = 0) {
        let rawKey: String
        do {
            rawKey = try KeyCodec.validate(keyText)
        } catch {
            stop()
            state = .failed
            message = error.localizedDescription
            return
        }
        let reuseAudio = audioBuffer != nil && preparedAudioURL == url && preparedAudioKey == rawKey
        stop(flushDisplay: !reuseAudio, keepAudio: reuseAudio)
        let gen = currentGeneration
        state = .loading
        message = "正在准备…"
        progress = 0
        frames = 0
        currentFrame = position
        totalFrames = 0
        self.currentURL = url

        deriv = KeyDerivation(key: rawKey)
        let shown = rawKey.count > 6 ? "\(rawKey.prefix(4))…" : rawKey
        info = "密钥 \(shown) · \(rawKey.count) 位 · \(KeyCodec.effectiveBits(rawKey)) bit"
        self.keyText = rawKey

        queue.async { [weak self] in
            self?.prepareAndPlay(url: url, keyText: rawKey, position: position, gen: gen)
        }
    }

    private func prepareAndPlay(url: URL, keyText: String, position: Int, gen: Int) {
        guard isCurrent(gen), let deriv = deriv else { return }
        do {
            let asset = AVURLAsset(url: url)
            guard let track = asset.tracks(withMediaType: .video).first else {
                throw ProtectError.noVideoTrack
            }
            let w = Int(track.naturalSize.width.rounded())
            let h = Int(track.naturalSize.height.rounded())
            guard w % 2 == 0, h % 2 == 0 else { throw ProtectError.oddSize(w, h) }
            let tiling = try Tiling(width: w, height: h)
            self.tiling = tiling
            // 估算总帧数（asset.duration * fps），用于进度条显示
            let duration = asset.duration.seconds
            let fps = max(Double(track.nominalFrameRate), 1)
            DispatchQueue.main.async { [weak self] in
                self?.estimatedFPS = fps
                self?.totalFrames = max(1, Int(duration * fps))
            }

            // 换片 / 换密钥：清空帧号表、帧缓存与参数缓存
            if sessionURL != url || sessionKey != keyText {
                ptsTable.removeAll(keepingCapacity: true)
                clearFrameCache()
                paramsCache.removeAll()
                sessionURL = url
                sessionKey = keyText
            }
            guard isCurrent(gen) else { return }

            let reader = try AVAssetReader(asset: asset)
            let settings: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String:
                    Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            out.alwaysCopiesSampleData = false
            guard reader.canAdd(out) else {
                throw ProtectError.readerFailed("无法添加解码输出")
            }
            reader.add(out)

            // 已有帧号 → PTS 记录时，直接从目标 PTS 开始解码，不再从头丢弃；
            // 没有记录（首次前跳）才回退到逐帧丢弃。
            var startIndex = 0
            var skipBeforePTS: CMTime?
            if position > 0, position < ptsTable.count {
                let target = ptsTable[position]
                reader.timeRange = CMTimeRange(start: target, duration: .positiveInfinity)
                startIndex = position
                skipBeforePTS = target
            }
            guard reader.startReading() else {
                throw ProtectError.readerFailed(reader.error?.localizedDescription ?? "未知")
            }
            self.reader = reader
            self.output = out

            // 音轨：同一文件 / 同一密钥只解码 + 逆置换一次，seek 复用内存 PCM
            if preparedAudioURL != url || preparedAudioKey != keyText || audioBuffer == nil {
                prepareAudio(url: url, keyText: keyText, deriv: deriv, gen: gen)
            }
            guard isCurrent(gen) else { reader.cancelReading(); return }

            // 无 PTS 记录时：从头逐帧丢弃到目标帧（保证帧号与密钥派生一致）
            var idx = startIndex
            if position > 0, skipBeforePTS == nil {
                while idx < position, isCurrent(gen), out.copyNextSampleBuffer() != nil {
                    idx += 1
                }
            }
            guard isCurrent(gen) else { reader.cancelReading(); return }

            running = true
            paused = false
            scrubbing = false
            pump(deriv: deriv, tiling: tiling, out: out, startIndex: idx,
                 skipBeforePTS: skipBeforePTS, gen: gen)
        } catch {
            if isCurrent(gen) { fail(error) }
        }
    }

    // MARK: - 拉流循环

    private func pump(deriv: KeyDerivation, tiling: Tiling, out: AVAssetReaderTrackOutput,
                      startIndex: Int, skipBeforePTS: CMTime?, gen: Int) {
        var index = startIndex
        var skipBefore = skipBeforePTS
        var firstPTS: CMTime = .invalid
        var lastReport = Date()
        while running, isCurrent(gen) {
            if paused || scrubbing {
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }
            while !displayLayer.isReadyForMoreMediaData && running && isCurrent(gen) {
                if displayLayer.status == .failed {
                    fail(NSError(domain: "PixelVeil", code: 1,
                                 userInfo: [NSLocalizedDescriptionKey:
                                            "渲染层失败：\(displayLayer.error?.localizedDescription ?? "")"]))
                    return
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
            guard running, isCurrent(gen) else { break }
            guard let sample = out.copyNextSampleBuffer() else { break }
            guard let src = CMSampleBufferGetImageBuffer(sample) else { continue }

            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if let skip = skipBefore {
                // timeRange 起点之前可能混入一帧，丢弃但不推进帧号
                if CMTimeCompare(pts, skip) < 0 { continue }
                skipBefore = nil
            }
            let duration = CMSampleBufferGetDuration(sample)

            let epoch = index / Tiling.epochLen
            let params: FrameParams
            if let cached = paramsCache[epoch] {
                params = cached
            } else {
                let p = FrameParams(tiling: tiling, derivation: deriv, epoch: epoch)
                paramsCache[epoch] = p
                params = p
            }

            guard let dstBuf = makeBuffer(width: tiling.width, height: tiling.height,
                                          format: CVPixelBufferGetPixelFormatType(src))
            else { continue }

            CVPixelBufferLockBaseAddress(src, .readOnly)
            CVPixelBufferLockBaseAddress(dstBuf, [])
            inverse(src: src, dst: dstBuf, params: params)
            CVPixelBufferUnlockBaseAddress(dstBuf, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)

            if index == ptsTable.count { ptsTable.append(pts) }
            cacheInsert(index: index, pixelBuffer: dstBuf, pts: pts, duration: duration)

            if firstPTS == .invalid {
                firstPTS = pts
                if let tb = timebase {
                    CMTimebaseSetTime(tb, time: pts)
                    CMTimebaseSetRate(tb, rate: playbackRate)
                }
                startAudio(atPTS: pts)
            }
            if let sb = makeSampleBuffer(pixelBuffer: dstBuf, pts: pts, duration: duration) {
                displayLayer.enqueue(sb)
            }
            index += 1

            if Date().timeIntervalSince(lastReport) > 0.15 {
                lastReport = Date()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isCurrent(gen) else { return }
                    self.frames = index
                    self.currentFrame = index
                    self.message = "第 \(index) 帧 · epoch \(epoch)"
                }
            }
        }

        if running, isCurrent(gen) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(gen) else { return }
                self.state = .finished
                self.message = "播放结束，共 \(index) 帧"
                self.currentFrame = index
                self.running = false
            }
        }
    }

    // MARK: - 还原帧内存缓冲

    private func cacheInsert(index: Int, pixelBuffer: CVPixelBuffer, pts: CMTime, duration: CMTime) {
        let bytes = CVPixelBufferGetWidth(pixelBuffer) * CVPixelBufferGetHeight(pixelBuffer) * 3 / 2
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard frameCache[index] == nil else { return }
        frameCache[index] = CachedFrame(pixelBuffer: pixelBuffer, pts: pts, duration: duration, bytes: bytes)
        frameCacheOrder.append(index)
        frameCacheBytes += bytes
        while frameCacheBytes > Self.frameCacheBudget, frameCacheOrder.count > 1 {
            let old = frameCacheOrder.removeFirst()
            if let f = frameCache.removeValue(forKey: old) {
                frameCacheBytes -= f.bytes
            }
        }
    }

    private func cacheLookup(_ index: Int) -> CachedFrame? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let f = frameCache[index] else { return nil }
        if let pos = frameCacheOrder.firstIndex(of: index) {
            frameCacheOrder.remove(at: pos)
            frameCacheOrder.append(index)
        }
        return f
    }

    private func clearFrameCache() {
        cacheLock.lock()
        frameCache.removeAll()
        frameCacheOrder.removeAll()
        frameCacheBytes = 0
        cacheLock.unlock()
    }

    // MARK: - 拖动预览

    /// 开始拖动进度条：暂停画面与音频推进，拖动中只展示缓存命中的帧。
    public func beginScrub() {
        scrubbing = true
        if let tb = timebase { CMTimebaseSetRate(tb, rate: 0) }
        audioNode.pause()
    }

    /// 拖动预览（节流 ≤ ~15Hz）：仅当目标帧命中内存缓冲时直接出图；未命中保持上一帧。
    public func scrubPreview(toFrame frame: Int) {
        guard currentURL != nil, frame >= 0 else { return }
        let now = Date().timeIntervalSinceReferenceDate
        guard now - lastScrubPreview >= 1.0 / 15.0 else { return }
        guard let cached = cacheLookup(frame) else { return }
        lastScrubPreview = now
        guard let sb = makeSampleBuffer(pixelBuffer: cached.pixelBuffer,
                                        pts: cached.pts, duration: cached.duration) else { return }
        if let tb = timebase { CMTimebaseSetTime(tb, time: cached.pts) }
        displayLayer.enqueue(sb)
    }

    // MARK: - 音轨

    /// 整体解码音轨 → 逐块逆置换 → 内存里的 PCM。文件里的音频仍是打散的，明文不落盘。
    private func prepareAudio(url: URL, keyText: String, deriv: KeyDerivation, gen: Int) {
        audioBuffer = nil
        audioStarted = false
        func report(_ msg: String) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(gen) else { return }
                self.audioInfo = msg
            }
        }
        report("正在还原音轨…")

        guard !AVURLAsset(url: url).tracks(withMediaType: .audio).isEmpty else {
            report("无音轨")
            return
        }

        // 解码 + 逆置换放在独立作用域，结束后尽快释放原始 Int16 数组，降低峰值内存
        var restored: [Int16] = []
        var ch = 0
        var sr = 0.0
        do {
            let pcm = try AudioDecode.decodeAll(url: url)
            guard pcm.frames > 0 else {
                report("音轨还原失败：解码结果为空")
                return
            }
            guard isCurrent(gen) else { return }
            ch = pcm.channels
            sr = pcm.sampleRate
            // 与编码端同一套推导：超块号当 epoch，超块内把 1024 帧小片的顺序摆回去
            let masker = AudioMasker(derivation: deriv, channels: ch,
                                     blockFrames: AudioMasker.defaultBlockFrames,
                                     superChunks: AudioMasker.defaultSuperChunks)
            restored = masker.process(pcm.samples, inverse: true)
            restored.append(contentsOf: masker.flush())
        } catch {
            report("音轨还原失败：\(error.localizedDescription)")
            return
        }
        let frames = restored.count / ch
        guard frames > 0,
              let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr,
                                         channels: AVAudioChannelCount(ch), interleaved: false) else {
            report("音轨还原失败：格式不可用")
            return
        }
        guard let buf = AVAudioPCMBuffer(pcmFormat: outFmt,
                                         frameCapacity: AVAudioFrameCount(frames)) else {
            report("音轨还原失败：内存不足（\(frames) 帧）")
            return
        }
        buf.frameLength = AVAudioFrameCount(frames)
        if let dst = buf.floatChannelData {
            let n = frames
            restored.withUnsafeBufferPointer { src in
                for c in 0..<ch {
                    let d = dst[c]
                    var si = c
                    for i in 0..<n {
                        d[i] = Float(src[si]) / 32767.0
                        si += ch
                    }
                }
            }
        }
        guard isCurrent(gen) else { return }
        audioBuffer = buf
        preparedAudioURL = url
        preparedAudioKey = keyText

        if audioAttached { audioEngine.disconnectNodeOutput(audioNode) }
        else { audioEngine.attach(audioNode) }
        audioEngine.connect(audioNode, to: audioEngine.mainMixerNode, format: outFmt)
        audioAttached = true
        var initError: String?
        #if os(iOS)
        // iOS 必须先把音频会话切到 .playback 并激活，AVAudioEngine 才能出声（静音键打开时也播）
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        } catch {
            initError = error.localizedDescription
        }
        #endif
        if !audioEngine.isRunning {
            do { try audioEngine.start() } catch {
                if initError == nil { initError = error.localizedDescription }
            }
        }
        if let e = initError {
            report("音轨已还原，但播放初始化失败：\(e)")
        } else {
            report("音轨已还原 · \(Int(sr.rounded())) Hz · \(ch) 声道 · \(frames) 帧")
        }
    }

    /// 从目标帧 PTS 对应的音频位置开始播放（初始播放为 0，seek 后与画面同步）。
    private func startAudio(atPTS pts: CMTime) {
        guard let buf = audioBuffer else { return }
        let sr = buf.format.sampleRate
        let startFrame = max(0, Int((pts.seconds * sr).rounded()))
        let playable: AVAudioPCMBuffer?
        if startFrame == 0 {
            playable = buf
        } else {
            playable = sliceBuffer(buf, from: startFrame)
        }
        guard let toPlay = playable else { return }
        audioNode.stop()
        audioNode.scheduleBuffer(toPlay, at: nil, options: [], completionHandler: nil)
        audioNode.play()
        audioStarted = true
    }

    private func sliceBuffer(_ buf: AVAudioPCMBuffer, from startFrame: Int) -> AVAudioPCMBuffer? {
        let total = Int(buf.frameLength)
        guard startFrame > 0, startFrame < total else { return nil }
        let count = total - startFrame
        guard let out = AVAudioPCMBuffer(pcmFormat: buf.format,
                                         frameCapacity: AVAudioFrameCount(count)) else { return nil }
        out.frameLength = AVAudioFrameCount(count)
        let channels = Int(buf.format.channelCount)
        if let src = buf.floatChannelData, let dst = out.floatChannelData {
            for c in 0..<channels {
                memcpy(dst[c], src[c].advanced(by: startFrame), count * MemoryLayout<Float>.size)
            }
        }
        return out
    }

    // MARK: - 变换

    private func inverse(src: CVPixelBuffer, dst: CVPixelBuffer, params: FrameParams) {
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

    /// 复用 CVPixelBufferPool，避免每帧分配 / 释放整块像素缓冲。
    private func makeBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        if pool == nil || poolKey?.0 != width || poolKey?.1 != height || poolKey?.2 != format {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(format),
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferBytesPerRowAlignmentKey as String: 64,
            ]
            var p: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil,
                                          attrs as CFDictionary, &p) == kCVReturnSuccess,
                  let created = p else { return nil }
            pool = created
            poolKey = (width, height, format)
        }
        var pb: CVPixelBuffer?
        guard let p = pool,
              CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, p, &pb) == kCVReturnSuccess
        else { return nil }
        return pb
    }

    private func makeSampleBuffer(pixelBuffer: CVPixelBuffer, pts: CMTime,
                                  duration: CMTime) -> CMSampleBuffer? {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)

        formatLock.lock()
        var fd: CMVideoFormatDescription?
        if let c = cachedFormat, c.width == w, c.height == h, c.format == fmt {
            fd = c.desc
        }
        formatLock.unlock()

        if fd == nil {
            var format: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                         imageBuffer: pixelBuffer,
                                                         formatDescriptionOut: &format)
            guard let created = format else { return nil }
            formatLock.lock()
            cachedFormat = (w, h, fmt, created)
            formatLock.unlock()
            fd = created
        }
        guard let formatDesc = fd else { return nil }

        var timing = CMSampleTimingInfo(
            duration: duration.isValid ? duration : CMTime(value: 1, timescale: 25),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                imageBuffer: pixelBuffer,
                                                formatDescription: formatDesc,
                                                sampleTiming: &timing,
                                                sampleBufferOut: &sb)
        return sb
    }

    // MARK: - 倍速 / Seek

    /// 播放速度（0.5 ~ 2.0）。直接作用于 timebase，实时生效。音频按原始 buffer 播。
    @Published public var playbackRate: Double = 1.0 {
        didSet { applyPlaybackRate() }
    }

    private func applyPlaybackRate() {
        guard let tb = timebase else { return }
        CMTimebaseSetRate(tb, rate: playbackRate)
    }

    /// 线性跳转到指定帧号：停当前流 → 用相同 URL/key 重新 open(position:)。
    /// 必须在主线程调用（open 会更新 @Published 状态）；重活由 open 内部派发到 queue。
    public func seek(toFrame frame: Int) {
        guard frame >= 0, frame <= totalFrames,
              let url = currentURL, !keyText.isEmpty else { return }
        let key = keyText
        open(url: url, keyText: key, position: frame)
    }

    // MARK: - 控制

    func play() {
        paused = false
        scrubbing = false
        guard let tb = timebase else { return }
        CMTimebaseSetRate(tb, rate: playbackRate)
        if audioStarted { audioNode.play() }
        if state == .paused { state = .playing }
        if state == .loading { state = .playing }
    }

    func pause() {
        paused = true
        if let tb = timebase { CMTimebaseSetRate(tb, rate: 0) }
        audioNode.pause()
        if state == .playing || state == .loading { state = .paused }
    }

    func stop(flushDisplay: Bool = true, keepAudio: Bool = false) {
        bumpGeneration()
        running = false
        paused = false
        scrubbing = false
        reader?.cancelReading()
        reader = nil
        output = nil
        if flushDisplay { displayLayer.flush() }
        audioNode.stop()
        audioStarted = false
        if !keepAudio {
            audioBuffer = nil
            preparedAudioURL = nil
            preparedAudioKey = nil
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
        state = .idle
        currentFrame = 0
        currentURL = nil
    }

    private func fail(_ error: Error) {
        DispatchQueue.main.async {
            self.running = false
            self.state = .failed
            self.message = error.localizedDescription
        }
    }
}
