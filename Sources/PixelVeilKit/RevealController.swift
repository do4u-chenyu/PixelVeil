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
    @Published public var audioInfo: String = "无音轨"

    private let queue = DispatchQueue(label: "pixelveil.reveal", qos: .userInitiated)
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var paramsCache: [Int: FrameParams] = [:]
    private var tiling: Tiling?
    private var deriv: KeyDerivation?
    private var running = false
    private var paused = false
    private var firstPTS: CMTime = .invalid
    /// 上一次打开的密钥文本，用于 seek。
    private var keyText = ""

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

    // MARK: - 打开

    public func open(url: URL, keyText: String, position: Int = 0) {
        stop()
        state = .loading
        message = "正在准备…"
        progress = 0
        frames = 0
        currentFrame = 0
        totalFrames = 0
        self.currentURL = url

        do {
            let parsed = try KeyCodec.normalize(keyText)
            deriv = KeyDerivation(payload: parsed.payload)
            info = "密钥 \(parsed.pretty.prefix(14))…  ·  \(parsed.bits) bit"
            self.keyText = keyText
        } catch {
            state = .failed
            message = error.localizedDescription
            return
        }

        queue.async { [weak self] in
            guard let self, let deriv = self.deriv else { return }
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
                self.estimatedFPS = max(Double(track.nominalFrameRate), 1)
                // 估算总帧数（asset.duration * fps），用于进度条显示
                let duration = asset.duration.seconds
                let fps = track.nominalFrameRate
                DispatchQueue.main.async { [weak self] in
                    self?.totalFrames = max(1, Int(duration * Double(fps)))
                }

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
                guard reader.startReading() else {
                    throw ProtectError.readerFailed(reader.error?.localizedDescription ?? "未知")
                }
                self.reader = reader
                self.output = out
                self.paramsCache.removeAll()
                self.firstPTS = .invalid

                // 音轨：整体解码 + 逆置换，得到可播的 PCM（文件里仍是噪声）
                self.prepareAudio(url: url, deriv: deriv)

                // 跳到指定帧（逐帧丢弃，保证帧号与密钥派生一致）
                var idx = 0
                if position > 0 {
                    while idx < position, out.copyNextSampleBuffer() != nil {
                        idx += 1
                    }
                }

                self.running = true
                self.paused = false
                self.pump(deriv: deriv, tiling: tiling, startIndex: idx)
            } catch {
                self.fail(error)
            }
        }
    }

    // MARK: - 拉流循环

    private func pump(deriv: KeyDerivation, tiling: Tiling, startIndex: Int) {
        var index = startIndex
        var lastReport = Date()
        while running, let out = output {
            if paused {
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }
            while !displayLayer.isReadyForMoreMediaData && running {
                if displayLayer.status == .failed {
                    fail(NSError(domain: "PixelVeil", code: 1,
                                 userInfo: [NSLocalizedDescriptionKey:
                                            "渲染层失败：\(displayLayer.error?.localizedDescription ?? "")"]))
                    return
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
            guard let sample = out.copyNextSampleBuffer() else { break }
            guard let src = CMSampleBufferGetImageBuffer(sample) else { continue }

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

            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if firstPTS == .invalid {
                firstPTS = pts
                if let tb = timebase {
                    CMTimebaseSetTime(tb, time: pts)
                    CMTimebaseSetRate(tb, rate: 1)
                }
                startAudio()
            }
            if let sb = makeSampleBuffer(pixelBuffer: dstBuf, pts: pts,
                                         duration: CMSampleBufferGetDuration(sample)) {
                displayLayer.enqueue(sb)
            }
            index += 1

            if Date().timeIntervalSince(lastReport) > 0.15 {
                lastReport = Date()
                DispatchQueue.main.async {
                    self.frames = index
                    self.currentFrame = index
                    self.message = "第 \(index) 帧 · epoch \(epoch)"
                }
            }
        }

        if running {
            DispatchQueue.main.async {
                self.state = .finished
                self.message = "播放结束，共 \(index) 帧"
                self.currentFrame = index
                self.running = false
            }
        }
    }

    // MARK: - 音轨

    /// 整体解码音轨 → 逐块逆置换 → 内存里的 PCM。文件里的音频仍是打散的，明文不落盘。
    private func prepareAudio(url: URL, deriv: KeyDerivation) {
        audioBuffer = nil
        audioStarted = false
        audioInfo = "无音轨"

        guard let pcm = try? AudioDecode.decodeAll(url: url), pcm.frames > 0 else { return }
        let ch = pcm.channels
        let sr = pcm.sampleRate

        // 与编码端同一套推导：超块号当 epoch，超块内把 1024 帧小片的顺序摆回去
        let masker = AudioMasker(derivation: deriv, channels: ch,
                                 blockFrames: AudioMasker.defaultBlockFrames,
                                 superChunks: AudioMasker.defaultSuperChunks)
        var restored = masker.process(pcm.samples, inverse: true)
        restored.append(contentsOf: masker.flush())
        let frames = restored.count / ch
        guard frames > 0,
              let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr,
                                         channels: AVAudioChannelCount(ch), interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: outFmt,
                                         frameCapacity: AVAudioFrameCount(frames)) else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        if let dst = buf.floatChannelData {
            for c in 0..<ch {
                for i in 0..<frames { dst[c][i] = Float(restored[i * ch + c]) / 32767.0 }
            }
        }
        audioBuffer = buf

        if audioAttached { audioEngine.disconnectNodeOutput(audioNode) }
        else { audioEngine.attach(audioNode) }
        audioEngine.connect(audioNode, to: audioEngine.mainMixerNode, format: outFmt)
        audioAttached = true
        #if os(iOS)
        // iOS 必须先把音频会话切到 .playback 并激活，AVAudioEngine 才能出声（静音键打开时也播）
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
        #endif
        if !audioEngine.isRunning { try? audioEngine.start() }
        audioInfo = "音轨已还原 · \(Int(sr.rounded())) Hz · \(ch) 声道 · \(frames) 帧"
    }

    private func startAudio() {
        guard let buf = audioBuffer else { return }
        if audioStarted {
            audioNode.play()
            return
        }
        audioNode.scheduleBuffer(buf, at: nil, options: [], completionHandler: nil)
        audioNode.play()
        audioStarted = true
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

    private func makeBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(format),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferBytesPerRowAlignmentKey as String: 64,
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, format,
                            attrs as CFDictionary, &pb)
        return pb
    }

    private func makeSampleBuffer(pixelBuffer: CVPixelBuffer, pts: CMTime,
                                  duration: CMTime) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                     imageBuffer: pixelBuffer,
                                                     formatDescriptionOut: &format)
        guard let fd = format else { return nil }
        var timing = CMSampleTimingInfo(
            duration: duration.isValid ? duration : CMTime(value: 1, timescale: 25),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                imageBuffer: pixelBuffer,
                                                formatDescription: fd,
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

    /// 线性跳转到指定帧号：停当前流 → stop → 用相同 URL/key 重新 open(position:)。
    /// 前几个 epoch 参数可能与原片不匹配，后续快速收敛。
    public func seek(toFrame frame: Int) {
        guard frame >= 0 && frame <= totalFrames,
              let url = currentURL, !keyText.isEmpty else { return }
        running = false
        queue.async { [weak self] in
            self?.stop()
            DispatchQueue.main.async { self?.state = .loading }
            self?.open(url: url, keyText: self?.keyText ?? "", position: frame)
        }
    }

    // MARK: - 控制

    func play() {
        paused = false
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

    func stop() {
        running = false
        paused = false
        reader?.cancelReading()
        reader = nil
        output = nil
        displayLayer.flush()
        audioNode.stop()
        audioStarted = false
        audioBuffer = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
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
