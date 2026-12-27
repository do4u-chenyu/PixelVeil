import CryptoKit
import Foundation

/// 确定性派生：payload(52 位 Crockford Base32) -> root -> (purpose, epoch) -> 字节流
public struct KeyDerivation {
    public let root: Data

    public init(payload: String) {
        self.root = Data(SHA256.hash(data: Data(payload.utf8)))
    }

    public init(root: Data) {
        self.root = root
    }

    /// seed = SHA256(root || UTF8(purpose) || BE32(epoch))
    public func stream(purpose: String, epoch: Int) -> ByteStream {
        var msg = root
        msg.append(contentsOf: Array(purpose.utf8))
        msg.append(contentsOf: BE.u32(UInt32(truncatingIfNeeded: epoch)))
        return ByteStream(seed: Data(SHA256.hash(data: msg)))
    }
}

enum BE {
    static func u32(_ v: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: v >> 24), UInt8(truncatingIfNeeded: v >> 16),
         UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)]
    }
}

/// keystream = SHA256(seed || BE32(counter)) 逐块拼接
public struct ByteStream {
    private let seed: Data
    private var counter: UInt32 = 0
    private var buf: [UInt8] = []
    private var pos = 0

    init(seed: Data) { self.seed = seed }

    private mutating func ensure(_ n: Int) {
        while buf.count - pos < n {
            var msg = seed
            msg.append(contentsOf: BE.u32(counter))
            counter &+= 1
            buf.append(contentsOf: SHA256.hash(data: msg))
        }
    }

    public mutating func u8() -> UInt8 {
        ensure(1)
        let v = buf[pos]
        pos += 1
        return v
    }

    public mutating func u32() -> UInt32 {
        ensure(4)
        var v: UInt32 = 0
        for _ in 0..<4 {
            v = (v << 8) | UInt32(buf[pos])
            pos += 1
        }
        return v
    }

    /// 拒绝采样，保证无偏
    public mutating func bounded(_ n: Int) -> Int {
        precondition(n > 0, "bounded(n) 需要 n > 0")
        let un = UInt64(n)
        let limit = ((UInt64(1) << 32) / un) * un
        while true {
            let u = UInt64(u32())
            if u < limit { return Int(u % un) }
        }
    }
}

/// Fisher-Yates 降序：i 从 n-1 到 1，j = bounded(i+1)
public func permutation(_ s: inout ByteStream, _ n: Int) -> [Int] {
    var a = Array(0..<n)
    guard n > 1 else { return a }
    var i = n - 1
    while i >= 1 {
        let j = s.bounded(i + 1)
        a.swapAt(i, j)
        i -= 1
    }
    return a
}

/// 姿态：先顺时针 rot*90°，再可选水平镜像
public struct Pose {
    public let rot: Int      // 0..3，方形块；长方形块只允许 0 / 2
    public let mirror: Bool

    public init(rot: Int, mirror: Bool) {
        self.rot = rot
        self.mirror = mirror
    }

    /// 测试向量里的原始字节形态：rot | (mirror ? 4 : 0)
    public var raw: Int { rot | (mirror ? 4 : 0) }
}

public func makePoses(_ s: inout ByteStream, _ n: Int, square: Bool) -> [Pose] {
    var out: [Pose] = []
    out.reserveCapacity(n)
    for _ in 0..<n {
        let v = s.u8()
        if square {
            out.append(Pose(rot: Int(v & 3), mirror: ((v >> 2) & 1) == 1))
        } else {
            out.append(Pose(rot: Int(v & 1) * 2, mirror: ((v >> 1) & 1) == 1))
        }
    }
    return out
}
