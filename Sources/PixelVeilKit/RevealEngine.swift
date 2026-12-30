import AVFoundation
import CoreVideo
import Foundation
import PixelVeilCore

/// 离线还原诊断：读混淆片 → 内存逆变换 → 写一份明文 mp4（不处理音轨）。
/// 仅用于定位方格线/往返质量问题，GUI 播放走 RevealController。
enum RevealEngine {
    /// startFrame：输入片第一帧对应原片的帧号（用于 GOP 对齐切片后的 epoch 对位）
    static func reveal(input: URL, output: URL, key: String,
                       startFrame: Int = 0) throws -> Int {
        let key = try KeyCodec.validate(key)
        let asset = AVURLAsset(url: input)
        guard let track = asset.tracks(withMediaType: .video).first else {
            throw ProtectError.noVideoTrack
        }
        let w = Int(track.naturalSize.width.rounded())
        let h = Int(track.naturalSize.height.rounded())
        guard w > 0, h > 0, w % 2 == 0, h % 2 == 0 else {
            throw ProtectError.oddSize(w, h)
        }
        let tiling = try Tiling(width: w, height: h)
        let deriv = KeyDerivation(key: key)

        let reader = try AVAssetReader(asset: asset)
        let outSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String:
                Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        let trackOut = AVAssetReaderTrackOutput(track: track, outputSettings: outSettings)
        trackOut.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOut) else { throw ProtectError.readerFailed("无法添加解码输出") }
        reader.add(trackOut)

        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = false
        let fps = max(track.nominalFrameRate, 1)
        // 诊断工具：高质量重编码，避免还原侧再叠一层压缩损伤干扰测量
        let scaledBitrate = max(2_000_000, Int(Double(w) * Double(h) * Double(fps) * 0.12))
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: scaledBitrate,
            AVVideoMaxKeyFrameIntervalKey: Tiling.epochLen,
            AVVideoAllowFrameReorderingKey: false,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
        ]
        #if os(macOS)
        // iOS 的 avc1 编码器不支持 AVVideoQualityKey（会抛异常崩溃），只在 macOS 上加
        compression[AVVideoQualityKey] = 0.85
        #endif
        let writerSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: compression,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: writerSettings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input, sourcePixelBufferAttributes: outSettings)
        guard writer.canAdd(input) else { throw ProtectError.writerFailed("无法添加编码输入") }
        writer.add(input)

        guard reader.startReading() else {
            throw ProtectError.readerFailed(reader.error?.localizedDescription ?? "未知")
        }
        guard writer.startWriting() else {
            throw ProtectError.writerFailed(writer.error?.localizedDescription ?? "未知")
        }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { throw ProtectError.poolUnavailable }

        var params: FrameParams?
        var paramsEpoch = -1
        var frames = 0

        while let sample = trackOut.copyNextSampleBuffer() {
            guard let srcBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let epoch = (startFrame + frames) / Tiling.epochLen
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
            Self.inverse(src: srcBuffer, dst: pb, params: p)
            CVPixelBufferUnlockBaseAddress(pb, [])
            CVPixelBufferUnlockBaseAddress(srcBuffer, .readOnly)

            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
            guard writer.status == .writing else {
                throw ProtectError.writerFailed("写入器已停止")
            }
            if !adaptor.append(pb, withPresentationTime: pts) {
                throw ProtectError.writerFailed(writer.error?.localizedDescription ?? "append 失败")
            }
            frames += 1
        }

        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        guard writer.status == .completed else {
            throw ProtectError.writerFailed(writer.error?.localizedDescription ?? "写入未完成")
        }
        return frames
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
            FrameTransform.transform(src: sp2, dst: dp2, scale: 2,
                                     params: params, inverse: true)
        }
    }
}
