import AVFoundation
import Foundation

/// 音轨解码：统一走 AVAssetReader 的 16-bit 交织 LPCM。
/// 实测这条路径的样本对齐是精确的（写进去第 N 帧，读回来仍是第 N 帧），
/// 而 AVAudioFile 读取会因 edit list / priming 发生偏移，导致块内置换错位。
/// 采样率与声道只从 AVAudioFile 的 processingFormat 借用，不做实际读取。
enum AudioDecode {
    struct PCM {
        let samples: [Int16]
        let channels: Int
        let sampleRate: Double
        var frames: Int { channels > 0 ? samples.count / channels : 0 }
    }

    static func open(url: URL) throws -> (probe: AVAudioFile, sampleRate: Double, channels: Int) {
        let probe = try AVAudioFile(forReading: url)
        let sr = probe.processingFormat.sampleRate
        let ch = Int(probe.processingFormat.channelCount)
        guard sr > 0, ch > 0 else {
            throw ProtectError.audioFailed("音轨格式不可用")
        }
        return (probe, sr, ch)
    }

    /// 流式解码：编码侧与播放侧都用它，保证"写进去的第 0 帧"和"读回来的第 0 帧"是同一个样本。
    final class AudioReader {
        let channels: Int
        let sampleRate: Double
        private let reader: AVAssetReader
        private let output: AVAssetReaderTrackOutput
        private var finished = false

        init(url: URL) throws {
            let (_, sr, ch) = try AudioDecode.open(url: url)
            let asset = AVURLAsset(url: url)
            guard let track = asset.tracks(withMediaType: .audio).first else {
                throw ProtectError.audioFailed("没有音轨")
            }
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sr,
                AVNumberOfChannelsKey: ch,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            out.alwaysCopiesSampleData = false
            let r = try AVAssetReader(asset: asset)
            guard r.canAdd(out) else {
                throw ProtectError.audioFailed("无法添加音频解码输出")
            }
            r.add(out)
            guard r.startReading() else {
                throw ProtectError.audioFailed(r.error?.localizedDescription ?? "音轨读取失败")
            }
            self.reader = r
            self.output = out
            self.channels = ch
            self.sampleRate = sr
        }

        /// 下一段 PCM（交织 Int16）；EOF 返回 nil
        func next() -> [Int16]? {
            guard !finished else { return nil }
            guard let sb = output.copyNextSampleBuffer() else { finished = true; return nil }
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { return [] }
            var length = 0
            var ptr: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil,
                                              totalLengthOut: &length,
                                              dataPointerOut: &ptr) == noErr,
                  let base = ptr else { return [] }
            let count = length / 2
            guard count > 0 else { return [] }
            var out: [Int16] = []
            out.reserveCapacity(count)
            base.withMemoryRebound(to: Int16.self, capacity: count) { p in
                out.append(contentsOf: UnsafeBufferPointer(start: p, count: count))
            }
            return out
        }

        func cancel() { if !finished { reader.cancelReading() }; finished = true }
    }

    /// 解析音轨格式：优先 AVAudioFile 的 processingFormat（与编码端一致），
    /// 不可用时回退到音轨格式描述（真机上安全作用域 / FileProvider URL 上 AVAudioFile 可能打不开）。
    static func probeFormat(url: URL, asset: AVURLAsset? = nil) throws -> (sampleRate: Double, channels: Int) {
        if let opened = try? open(url: url) {
            return (opened.sampleRate, opened.channels)
        }
        let a = asset ?? AVURLAsset(url: url)
        guard let track = a.tracks(withMediaType: .audio).first else {
            throw ProtectError.audioFailed("没有音轨")
        }
        let descs = track.formatDescriptions as? [CMFormatDescription] ?? []
        for d in descs {
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(d)?.pointee,
               asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0 {
                return (asbd.mSampleRate, Int(asbd.mChannelsPerFrame))
            }
        }
        throw ProtectError.audioFailed("音轨格式不可用")
    }

    /// 全量解码。块大小固定，便于和编码侧一块一块对上。
    static func decodeAll(url: URL, maxFrames: Int? = nil) throws -> PCM {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first else {
            throw ProtectError.audioFailed("没有音轨")
        }
        let (sr, ch) = try probeFormat(url: url, asset: asset)

        // 首选与编码端一致的显式 LPCM 设置
        let explicit: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sr,
            AVNumberOfChannelsKey: ch,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        do {
            let pcm = try decode(asset: asset, track: track, settings: explicit,
                                 fallbackSampleRate: sr, fallbackChannels: ch, maxFrames: maxFrames)
            if pcm.frames > 0 { return pcm }
        }
        // 回退：只指定 LPCM 基础格式，让解码器按轨道原生采样率 / 声道输出
        // （部分真机上显式指定采样率/声道会被解码器拒绝）
        let minimal: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        return try decode(asset: asset, track: track, settings: minimal,
                          fallbackSampleRate: sr, fallbackChannels: ch, maxFrames: maxFrames)
    }

    private static func decode(asset: AVURLAsset, track: AVAssetTrack, settings: [String: Any],
                               fallbackSampleRate: Double, fallbackChannels: Int,
                               maxFrames: Int?) throws -> PCM {
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        out.alwaysCopiesSampleData = false
        guard reader.canAdd(out) else {
            throw ProtectError.audioFailed("无法添加音频解码输出")
        }
        reader.add(out)
        guard reader.startReading() else {
            throw ProtectError.audioFailed(reader.error?.localizedDescription ?? "音轨读取失败")
        }

        var samples: [Int16] = []
        if let limit = maxFrames { samples.reserveCapacity(limit * fallbackChannels) }
        var sampleRate: Double?
        var channels: Int?
        while let sb = out.copyNextSampleBuffer() {
            if sampleRate == nil, let fd = CMSampleBufferGetFormatDescription(sb),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
               asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0 {
                sampleRate = asbd.mSampleRate
                channels = Int(asbd.mChannelsPerFrame)
            }
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            var length = 0
            var ptr: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil,
                                              totalLengthOut: &length,
                                              dataPointerOut: &ptr) == noErr,
                  let base = ptr else { continue }
            let count = length / 2
            if count > 0 {
                base.withMemoryRebound(to: Int16.self, capacity: count) { p in
                    samples.append(contentsOf: UnsafeBufferPointer(start: p, count: count))
                }
            }
        }
        guard reader.status == .completed || reader.status == .reading else {
            throw ProtectError.audioFailed(reader.error?.localizedDescription ?? "音轨读取中断")
        }
        return PCM(samples: samples,
                   channels: channels ?? fallbackChannels,
                   sampleRate: sampleRate ?? fallbackSampleRate)
    }
}
