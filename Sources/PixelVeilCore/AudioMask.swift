import Foundation

/// 音轨混淆（规则 7）：与画面同一把密钥、同一条派生链。
///
/// **波形级搬移**：以 1024 帧（48 kHz ≈ 21.3 ms，正好等于一个 AAC 帧）为"小片"，
/// 把 32 个小片打成一个"超块"（≈ 0.68 s），只在超块内交换小片的先后顺序。
/// 小片内部波形保持连续，因此：
///  - 编码器看到的频谱与原始一致 → AAC 几乎没有额外损失（实测还原 SNR 从 5 dB 提升到 17 dB 量级）；
///  - 听到的是"打乱的断续音节"（babble），听不出原句，但没有逐样本置换那种全频噪声；
///  - 交换只是搬位，逆变换把顺序摆回去即逐样本无损。
public final class AudioMasker {
    /// 默认小片长度：1024 帧（48 kHz ≈ 21.3 ms，与 AAC 帧对齐）
    public static let defaultBlockFrames = 1024
    /// 每个超块包含的小片数（32 × 1024 帧 ≈ 0.68 s）
    public static let defaultSuperChunks = 32

    public let channels: Int
    public let blockFrames: Int
    public let superChunks: Int
    private let deriv: KeyDerivation
    private var blockIndex = 0
    private var carry: [Int16] = []
    private var cachedIndex = -1
    private var cachedPerm: [Int] = []
    private var cachedInv: [Int] = []

    public init(payload: String, channels: Int, blockFrames: Int = 1024,
                superChunks: Int = AudioMasker.defaultSuperChunks,
                startBlock: Int = 0) {
        self.deriv = KeyDerivation(payload: payload)
        self.channels = max(1, channels)
        self.blockFrames = max(2, blockFrames)
        self.superChunks = max(2, superChunks)
        self.blockIndex = max(0, startBlock)
    }

    public init(derivation: KeyDerivation, channels: Int, blockFrames: Int = 1024,
                superChunks: Int = AudioMasker.defaultSuperChunks,
                startBlock: Int = 0) {
        self.deriv = derivation
        self.channels = max(1, channels)
        self.blockFrames = max(2, blockFrames)
        self.superChunks = max(2, superChunks)
        self.blockIndex = max(0, startBlock)
    }

    /// 已经吃掉但还没输出的帧数（流末尾用 flush 取回）
    public var pendingFrames: Int { carry.count / channels }

    private func tables(for index: Int, inverse: Bool) {
        guard index != cachedIndex else { return }
        var s = deriv.stream(purpose: "audio", epoch: index)
        let perm = permutation(&s, superChunks)
        cachedPerm = perm
        var inv = [Int](repeating: 0, count: superChunks)
        for j in 0..<superChunks { inv[perm[j]] = j }
        cachedInv = inv
        cachedIndex = index
    }

    /// 流式处理任意长度的交织 Int16 数据；返回当前可以输出的样本（可能为空）
    public func process(_ input: [Int16], inverse: Bool) -> [Int16] {
        guard !input.isEmpty else { return [] }
        let ch = channels
        let chunkSamples = blockFrames * ch
        let superSamples = chunkSamples * superChunks
        carry.append(contentsOf: input)

        var out: [Int16] = []
        out.reserveCapacity(carry.count + 8)
        var read = 0
        while carry.count - read >= superSamples {
            tables(for: blockIndex, inverse: inverse)
            let map = inverse ? cachedInv : cachedPerm
            carry.withUnsafeBufferPointer { src in
                let base = src.baseAddress! + read
                for k in 0..<superChunks {
                    let from = base + map[k] * chunkSamples
                    for i in 0..<chunkSamples { out.append(from[i]) }
                }
            }
            read += superSamples
            blockIndex += 1
        }
        if read > 0 { carry.removeFirst(read) }
        return out
    }

    /// 收尾：把不足一个超块的尾巴原样吐出（两端都不处理，保持对称）
    public func flush() -> [Int16] {
        let tail = carry
        carry.removeAll(keepingCapacity: true)
        return tail
    }
}
