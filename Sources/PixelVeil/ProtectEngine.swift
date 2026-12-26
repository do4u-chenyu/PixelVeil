import AVFoundation
import CoreVideo
import Foundation
import PixelVeilCore

/// 保护（混淆）任务
struct ProtectReport {
    var frameCount: Int
    var width: Int
    var height: Int
    var blockSize: Int
    var blockCount: Int
    var groupSummary: String
    var outputBytes: Int
    var notes: [String]
}

enum ProtectError: LocalizedError {
    case noVideoTrack
    case oddSize(Int, Int)
    case readerFailed(String)
    case writerFailed(String)
    case poolUnavailable

    var errorDescription: String? {
        switch self {
        case .noVideoTrack: return "这个文件里没有视频轨"
        case .oddSize(let w, let h): return "分辨率 \(w)×\(h) 含奇数边，YUV 4:2:0 无法对齐"
        case .readerFailed(let m): return "解码失败：\(m)"
        case .writerFailed(let m): return "编码失败：\(m)"
        case .poolUnavailable: return "无法取得像素缓冲池"
        }
    }
}

final class ProtectEngine {
    private(set) var isCancelled = false

    func cancel() { isCancelled = true }

    /// 阻塞执行，调用方放到后台队列。progress 回调在后台线程。
    func run(input: URL, output: URL, payload: String,
             forcedBlockSize: Int?,
             progress: (Double, String) -> Void) throws -> ProtectReport {

        let asset = AVURLAsset(url: input)
        let tracks = asset.tracks(withMediaType: .video)
        guard let track = tracks.first else { throw ProtectError.noVideoTrack }

        let natural = track.naturalSize
        let w = Int(natural.width.rounded())
        let h = Int(natural.height.rounded())
        guard w > 0, h > 0 else { throw ProtectError.oddSize(w, h) }
        guard w % 2 == 0, h % 2 == 0 else { throw ProtectError.oddSize(w, h) }

        let tiling = try Tiling(width: w, height: h, forcedBlockSize: forcedBlockSize)
        let deriv = KeyDerivation(payload: payload)
        let fps = max(track.nominalFrameRate, 1)
        let totalFrames = max(1, Int((asset.duration.seconds * Double(fps)).rounded()))

        var notes: [String] = []
        // 统一在 420v（8-bit 视频域）处理；若源片为 HDR/10-bit，此处会发生一次转换
        notes.append("统一在 8-bit 4:2:0 视频域处理；HDR/10-bit 源片会丢失高动态信息")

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

        // ---- Writer
        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = false

        let bitrate = max(2_000_000, w * h / 1000 * 8)
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoMaxKeyFrameIntervalKey: Tiling.epochLen,   // GOP = 100
            AVVideoAllowFrameReorderingKey: false,            // 禁 B 帧
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
        ]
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
        let metaJSON = "{\"version\":\"1.1\",\"blockSize\":" + String(tiling.blockSize)
            + ",\"epochLen\":" + String(Tiling.epochLen)
            + ",\"width\":" + String(w) + ",\"height\":" + String(h)
            + ",\"tilingMode\":\"square+rect\",\"pose\":\"d4/d2\""
            + ",\"gop\":" + String(Tiling.epochLen) + ",\"affectsPixels\":false}"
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

        guard let pool = adaptor.pixelBufferPool else {
            reader.cancelReading()
            throw ProtectError.poolUnavailable
        }

        var params: FrameParams?
        var paramsEpoch = -1
        var frames = 0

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

            while !input.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.004)
                if isCancelled { break }
            }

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

        let attrs = try? FileManager.default.attributesOfItem(atPath: output.path)
        let bytes = ((attrs?[.size] as? NSNumber)?.intValue) ?? 0
        let summary = tiling.groups.map { "\($0.key)×\($0.blocks.count)" }
            .joined(separator: " + ")
        return ProtectReport(frameCount: frames, width: w, height: h,
                             blockSize: tiling.blockSize, blockCount: tiling.totalBlocks,
                             groupSummary: summary, outputBytes: bytes,
                             notes: notes)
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
