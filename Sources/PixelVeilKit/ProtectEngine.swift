import AVFoundation
import CoreVideo
import Foundation
import PixelVeilCore

/// 保护（混淆）任务
public struct ProtectReport {
    public var frameCount: Int
    public var width: Int
    public var height: Int
    public var blockSize: Int
    public var blockCount: Int
    public var groupSummary: String
    public var outputBytes: Int
    public var audioSummary: String
    public var notes: [String]
}

public enum ProtectError: LocalizedError {
    case noVideoTrack
    case oddSize(Int, Int)
    case readerFailed(String)
    case writerFailed(String)
    case poolUnavailable
    case audioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noVideoTrack: return "这个文件里没有视频轨"
        case .oddSize(let w, let h): return "分辨率 \(w)×\(h) 含奇数边，YUV 4:2:0 无法对齐"
        case .readerFailed(let m): return "解码失败：\(m)"
        case .writerFailed(let m): return "编码失败：\(m)"
        case .poolUnavailable: return "无法取得像素缓冲池"
        case .audioFailed(let m): return "音轨处理失败：\(m)"
        }
    }
}

public final class ProtectEngine {
    private(set) var isCancelled = false

    public init() {}

    public func cancel() { isCancelled = true }

    /// 阻塞执行，调用方放到后台队列。progress 回调在后台线程。
    public func run(input: URL, output: URL, key: String,
             forcedBlockSize: Int?,
             progress: (Double, String) -> Void) throws -> ProtectReport {

        let key = try KeyCodec.validate(key)
        let asset = AVURLAsset(url: input)
        let tracks = asset.tracks(withMediaType: .video)
        guard let track = tracks.first else { throw ProtectError.noVideoTrack }

        let natural = track.naturalSize
        let w = Int(natural.width.rounded())
        let h = Int(natural.height.rounded())
        guard w > 0, h > 0 else { throw ProtectError.oddSize(w, h) }
        guard w % 2 == 0, h % 2 == 0 else { throw ProtectError.oddSize(w, h) }

        let tiling = try Tiling(width: w, height: h, forcedBlockSize: forcedBlockSize)
        let deriv = KeyDerivation(key: key)
        let fps = max(track.nominalFrameRate, 1)
        let totalFrames = max(1, Int((asset.duration.seconds * Double(fps)).rounded()))

        var notes: [String] = []
        // 统一在 420v（8-bit 视频域）处理；若源片为 HDR/10-bit，此处会发生一次转换
        notes.append("统一在 8-bit 4:2:0 视频域处理；HDR/10-bit 源片会丢失高动态信息")

        // ---- 音轨规划：与画面同一把密钥，用 AVAudioFile 读 PCM 再写 AAC
        var audioPlan: (url: URL, sampleRate: Double, channels: Int)?
        if asset.tracks(withMediaType: .audio).first != nil {
            if let opened = try? AudioDecode.open(url: input) {
                let sr = opened.sampleRate
                let ch = opened.channels
                if sr > 0, ch > 0, opened.probe.length > 0 { audioPlan = (input, sr, ch) }
            }
            if audioPlan == nil {
                notes.append("源片有音轨，但音轨格式无法解码为 PCM，输出将不含音轨")
            }
        }
        var audioSummary = "无音轨"

        // ---- Reader
        let reader = try AVAssetReader(asset: asset)
        let outSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String:
                Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        let trackOut = AVAssetReaderTrackOutput(track: track, outputSettings: outSettings)
        trackOut.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOut) else {
            throw ProtectError.readerFailed("无法添加解码输出")
        }
        reader.add(trackOut)

        // ---- Writer（先写视频轨到临时文件，音轨单独写，最后合流）
        let videoTemp = output.deletingPathExtension().appendingPathExtension("pv-video.mp4")
        try? FileManager.default.removeItem(at: videoTemp)
        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: videoTemp, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = false

        // 混淆画面是高频接缝的马赛克，码率需求远高于原片。
        // 旧公式 w*h/1000*8 在 1080p 只有 ~17 kbps，永远落到 2 Mbps 下限：
        // 1080p 下 40×40 块边界被粗量化，还原后对齐成规则暗格（"方格线"）。
        // 改为恒定质量优先（码率随内容自适应），并按 分辨率×帧率 缩放码率，
        // 作为不支持 Quality 的编码器的回退。
        let scaledBitrate = max(2_000_000, Int(Double(w) * Double(h) * Double(fps) * 0.12))
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: scaledBitrate,
            AVVideoMaxKeyFrameIntervalKey: Tiling.epochLen,   // GOP = 100
            AVVideoAllowFrameReorderingKey: false,            // 禁 B 帧
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
        ]
        var encodeDesc = "abr-scaled"
        #if os(macOS)
        // 恒定质量优先（码率随内容自适应）。iOS 的 AVAssetWriter 对 avc1 不支持 Quality 属性
        // （传入会抛 NSInvalidArgumentException），所以 iOS 只用上面的缩放码率。
        compression[AVVideoQualityKey] = 0.75
        encodeDesc = "cq0.75"
        #endif
        // 调试钩子：PV_BITRATE 强制纯码率模式；PV_QUALITY 覆盖质量（≤0 移除，仅 macOS）
        if let b = Int(ProcessInfo.processInfo.environment["PV_BITRATE"] ?? "") {
            compression[AVVideoAverageBitRateKey] = b
            compression.removeValue(forKey: AVVideoQualityKey)
            encodeDesc = "abr\(b)"
        }
        #if os(macOS)
        if let q = Float(ProcessInfo.processInfo.environment["PV_QUALITY"] ?? "") {
            if q > 0 {
                compression[AVVideoQualityKey] = q
                encodeDesc = "cq\(q)"
            } else {
                compression.removeValue(forKey: AVVideoQualityKey)
                encodeDesc = "abr"
            }
        }
        #endif
        let writerSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: compression,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: writerSettings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: outSettings)
        guard writer.canAdd(input) else {
            throw ProtectError.writerFailed("无法添加编码输入")
        }
        writer.add(input)

        // 元数据：规则版本与参数，供播放端自检
        let meta = AVMutableMetadataItem()
        meta.keySpace = .quickTimeMetadata
        meta.key = "com.pixelveil.info" as NSString
        let metaJSON = "{\"version\":\"1.3.0\",\"blockSize\":" + String(tiling.blockSize)
            + ",\"epochLen\":" + String(Tiling.epochLen)
            + ",\"width\":" + String(w) + ",\"height\":" + String(h)
            + ",\"tilingMode\":\"square+rect\",\"pose\":\"d4/d2\""
            + ",\"gop\":" + String(Tiling.epochLen) + ",\"affectsPixels\":false"
            + ",\"videoEncode\":\"" + encodeDesc + "\""
            + ",\"audio\":"
            + (audioPlan == nil
                ? "\"none\""
                : "{\"mode\":\"chunk\""
                    + ",\"blockFrames\":" + String(AudioMasker.defaultBlockFrames)
                    + ",\"superChunks\":" + String(AudioMasker.defaultSuperChunks)
                    + ",\"channels\":" + String(audioPlan!.channels)
                    + ",\"sampleRate\":" + String(Int(audioPlan!.sampleRate)) + "}")
            + "}"
        meta.value = metaJSON as NSString
        meta.dataType = kCMMetadataBaseDataType_UTF8 as String
        writer.metadata = [meta]

        guard reader.startReading() else {
            throw ProtectError.readerFailed(reader.error?.localizedDescription ?? "未知")
        }
        guard writer.startWriting() else {
            throw ProtectError.writerFailed(writer.error?.localizedDescription ?? "未知")
        }
        writer.startSession(atSourceTime: .zero)

        var audioFramesWritten = 0
        guard let pool = adaptor.pixelBufferPool else {
            reader.cancelReading()
            throw ProtectError.poolUnavailable
        }

        var params: FrameParams?
        var paramsEpoch = -1
        var frames = 0

        // 失败兜底：任何异常路径都清掉临时文件，不留 0 字节残骸
        defer {
            try? FileManager.default.removeItem(at: videoTemp)
            try? FileManager.default.removeItem(at: output.deletingPathExtension()
                .appendingPathExtension("pv-audio.m4a"))
        }

        while let sample = trackOut.copyNextSampleBuffer() {
            if isCancelled {
                reader.cancelReading()
                writer.cancelWriting()
                throw ProtectError.writerFailed("已取消")
            }
            guard let srcBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)

            let frameIndex = frames
            let epoch = frameIndex / Tiling.epochLen
            if epoch != paramsEpoch {
                params = FrameParams(tiling: tiling, derivation: deriv, epoch: epoch)
                paramsEpoch = epoch
            }
            guard let p = params else { continue }

            var dstBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dstBuffer)
                    == kCVReturnSuccess, let pb = dstBuffer else {
                throw ProtectError.writerFailed("取像素缓冲失败")
            }

            CVPixelBufferLockBaseAddress(srcBuffer, .readOnly)
            CVPixelBufferLockBaseAddress(pb, [])
            transform(src: srcBuffer, dst: pb, params: p)
            CVPixelBufferUnlockBaseAddress(pb, [])
            CVPixelBufferUnlockBaseAddress(srcBuffer, .readOnly)

            // 背压：编码器忙就等，绝不在 readyForMoreMediaData = NO 时 append
            // （否则 AVFoundation 抛未捕获的 NSInternalInconsistencyException，进程直接 SIGABRT）
            while !input.isReadyForMoreMediaData {
                if isCancelled {
                    reader.cancelReading()
                    writer.cancelWriting()
                    throw ProtectError.writerFailed("已取消")
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
            guard writer.status == .writing else {
                throw ProtectError.writerFailed(
                    "写入器已停止：\(writer.error?.localizedDescription ?? "未知原因")")
            }
            if !adaptor.append(pb, withPresentationTime: pts) {
                throw ProtectError.writerFailed(writer.error?.localizedDescription ?? "append 失败")
            }
            frames += 1

            if frames % 10 == 0 {
                progress(min(1.0, Double(frames) / Double(totalFrames)),
                         "已处理 \(frames) 帧 · epoch \(epoch)")
            }
        }

        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()

        if writer.status != .completed {
            throw ProtectError.writerFailed(writer.error?.localizedDescription ?? "写入未完成")
        }

        // ---- 音轨：单独写一份 AAC（同一 writer 里两轨会互相等死，实测会卡住），再合流
        if let plan = audioPlan {
            let audioTemp = output.deletingPathExtension().appendingPathExtension("pv-audio.m4a")
            audioFramesWritten = try AudioWriter.write(
                url: plan.url, sampleRate: plan.sampleRate, channels: plan.channels,
                key: key, to: audioTemp,
                isCancelled: { [weak self] in self?.isCancelled ?? false })
            try mux(video: videoTemp, audio: audioTemp, output: output)
            try? FileManager.default.removeItem(at: videoTemp)
            try? FileManager.default.removeItem(at: audioTemp)
            audioSummary = "已用同一密钥混淆 · \(Int(plan.sampleRate.rounded())) Hz · "
                + "\(plan.channels) 声道 · \(AudioMasker.defaultBlockFrames) 帧/块 · \(audioFramesWritten) 帧"
        } else {
            try? FileManager.default.removeItem(at: output)
            try FileManager.default.moveItem(at: videoTemp, to: output)
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: output.path)
        let bytes = ((attrs?[.size] as? NSNumber)?.intValue) ?? 0
        let summary = tiling.groups.map { "\($0.key)×\($0.blocks.count)" }
            .joined(separator: " + ")
        return ProtectReport(frameCount: frames, width: w, height: h,
                             blockSize: tiling.blockSize, blockCount: tiling.totalBlocks,
                             groupSummary: summary, outputBytes: bytes,
                             audioSummary: audioSummary, notes: notes)
    }

    // MARK: - 音轨

    /// 音轨单独写成一个 m4a：单输入 writer 不会和视频轨互相等死。
    enum AudioWriter {
        static func write(url: URL, sampleRate: Double, channels: Int,
                          key: String, to output: URL,
                          isCancelled: () -> Bool) throws -> Int {
            let decoder = try AudioDecode.AudioReader(url: url)
            let chunk = AudioMasker.defaultBlockFrames

            var asbd = AudioStreamBasicDescription(
                mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: UInt32(2 * channels), mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(2 * channels), mChannelsPerFrame: UInt32(channels),
                mBitsPerChannel: 16, mReserved: 0)
            var fmtOut: CMAudioFormatDescription?
            guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
                                                 layoutSize: 0, layout: nil, magicCookieSize: 0,
                                                 magicCookie: nil, extensions: nil,
                                                 formatDescriptionOut: &fmtOut) == noErr,
                  let fmt = fmtOut else {
                throw ProtectError.audioFailed("无法建立 PCM 格式描述")
            }

            try? FileManager.default.removeItem(at: output)
            let writer = try AVAssetWriter(outputURL: output, fileType: .m4a)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: max(96_000, 64_000 * channels),
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else {
                throw ProtectError.audioFailed("写入器不接受 AAC 音轨")
            }
            writer.add(input)
            guard writer.startWriting() else {
                throw ProtectError.audioFailed(writer.error?.localizedDescription ?? "无法开始写音轨")
            }
            writer.startSession(atSourceTime: .zero)

            let masker = AudioMasker(key: key, channels: channels, blockFrames: chunk)
            var emitted = 0

            func append(_ samples: [Int16]) throws {
                let frames = samples.count / channels
                guard frames > 0 else { return }
                let byteCount = frames * channels * 2
                var blockOut: CMBlockBuffer?
                guard CMBlockBufferCreateWithMemoryBlock(
                    allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                    blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                    dataLength: byteCount, flags: 0, blockBufferOut: &blockOut) == noErr,
                    let block = blockOut, CMBlockBufferAssureBlockMemory(block) == noErr else {
                    throw ProtectError.audioFailed("无法分配音频数据块")
                }
                samples.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        _ = CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block,
                                                          offsetIntoDestination: 0,
                                                          dataLength: byteCount)
                    }
                }
                let timescale = CMTimeScale(sampleRate.rounded())
                var timing = CMSampleTimingInfo(
                    duration: CMTime(value: 1, timescale: timescale),
                    presentationTimeStamp: CMTime(value: CMTimeValue(emitted), timescale: timescale),
                    decodeTimeStamp: .invalid)
                var size = byteCount
                var sb: CMSampleBuffer?
                guard CMSampleBufferCreateReady(
                    allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fmt,
                    sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                    sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr,
                    let out = sb else {
                    throw ProtectError.audioFailed("无法建立音频样本缓冲")
                }
                while !input.isReadyForMoreMediaData {
                    if isCancelled() { throw ProtectError.writerFailed("已取消") }
                    Thread.sleep(forTimeInterval: 0.002)
                }
                if !input.append(out) {
                    throw ProtectError.writerFailed("音轨 append 失败")
                }
            }

            while true {
                if isCancelled() { throw ProtectError.writerFailed("已取消") }
                guard let chunkSamples = decoder.next() else { break }
                if chunkSamples.isEmpty { continue }
                let masked = masker.process(chunkSamples, inverse: false)
                try append(masked)
                emitted += masked.count / channels
            }
            let tail = masker.flush()
            try append(tail)
            emitted += tail.count / channels

            input.markAsFinished()
            let sem = DispatchSemaphore(value: 0)
            writer.finishWriting { sem.signal() }
            sem.wait()
            guard writer.status == .completed else {
                throw ProtectError.audioFailed(writer.error?.localizedDescription ?? "音轨写入未完成")
            }
            guard emitted > 0 else {
                throw ProtectError.audioFailed("没有读到可用的音频样本")
            }
            return emitted
        }
    }

    /// 视频轨 + 音轨合流（passthrough，不重编码）
    private func mux(video: URL, audio: URL, output: URL) throws {
        let vAsset = AVURLAsset(url: video)
        let aAsset = AVURLAsset(url: audio)
        guard let vTrack = vAsset.tracks(withMediaType: .video).first,
              let aTrack = aAsset.tracks(withMediaType: .audio).first else {
            throw ProtectError.audioFailed("合流时找不到轨道")
        }
        let comp = AVMutableComposition()
        guard let cv = comp.addMutableTrack(withMediaType: .video,
                                           preferredTrackID: kCMPersistentTrackID_Invalid),
              let ca = comp.addMutableTrack(withMediaType: .audio,
                                           preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ProtectError.audioFailed("无法建立合成轨道")
        }
        try cv.insertTimeRange(CMTimeRange(start: .zero, duration: vAsset.duration),
                               of: vTrack, at: .zero)
        try ca.insertTimeRange(CMTimeRange(start: .zero, duration: aAsset.duration),
                               of: aTrack, at: .zero)

        guard let exporter = AVAssetExportSession(asset: comp,
                                                 presetName: AVAssetExportPresetPassthrough) else {
            throw ProtectError.audioFailed("无法建立合流会话")
        }
        try? FileManager.default.removeItem(at: output)
        exporter.outputURL = output
        exporter.outputFileType = .mp4
        let sem = DispatchSemaphore(value: 0)
        exporter.exportAsynchronously { sem.signal() }
        sem.wait()
        guard exporter.status == .completed else {
            throw ProtectError.audioFailed(exporter.error?.localizedDescription ?? "合流失败")
        }
    }

    /// 直通拷贝（基准对照）
    private func copyPlanes(src: CVPixelBuffer, dst: CVPixelBuffer) {
        for p in 0..<CVPixelBufferGetPlaneCount(src) {
            guard let s = CVPixelBufferGetBaseAddressOfPlane(src, p),
                  let d = CVPixelBufferGetBaseAddressOfPlane(dst, p) else { continue }
            let h = CVPixelBufferGetHeightOfPlane(src, p)
            let rowSrc = CVPixelBufferGetBytesPerRowOfPlane(src, p)
            let rowDst = CVPixelBufferGetBytesPerRowOfPlane(dst, p)
            let bytes = min(rowSrc, rowDst)
            for y in 0..<h {
                d.advanced(by: y * rowDst).copyMemory(from: s.advanced(by: y * rowSrc), byteCount: bytes)
            }
        }
    }

    /// Y 平面 + CbCr 交织平面
    private func transform(src: CVPixelBuffer, dst: CVPixelBuffer, params: FrameParams) {
        // 基准对照用：PV_PLAIN=1 时跳过变换，只跑同参数编码
        if ProcessInfo.processInfo.environment["PV_PLAIN"] == "1" {
            copyPlanes(src: src, dst: dst)
            return
        }
        guard let sY = CVPixelBufferGetBaseAddressOfPlane(src, 0),
              let dY = CVPixelBufferGetBaseAddressOfPlane(dst, 0) else { return }
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        let sStride = CVPixelBufferGetBytesPerRowOfPlane(src, 0)
        let dStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 0)
        let sPlane = Plane(base: sY, stride: sStride, width: w, height: h, elementSize: 1)
        let dPlane = Plane(base: dY, stride: dStride, width: w, height: h, elementSize: 1)
        FrameTransform.transform(src: sPlane, dst: dPlane, scale: 1,
                                 params: params, inverse: false)

        if CVPixelBufferGetPlaneCount(src) > 1,
           let sC = CVPixelBufferGetBaseAddressOfPlane(src, 1),
           let dC = CVPixelBufferGetBaseAddressOfPlane(dst, 1) {
            let cw = CVPixelBufferGetWidthOfPlane(src, 1)
            let ch = CVPixelBufferGetHeightOfPlane(src, 1)
            let sCS = CVPixelBufferGetBytesPerRowOfPlane(src, 1)
            let dCS = CVPixelBufferGetBytesPerRowOfPlane(dst, 1)
            let sp = Plane(base: sC, stride: sCS, width: cw, height: ch, elementSize: 2)
            let dp = Plane(base: dC, stride: dCS, width: cw, height: ch, elementSize: 2)
            FrameTransform.transform(src: sp, dst: dp, scale: 2,
                                     params: params, inverse: false)
        }
    }
}
