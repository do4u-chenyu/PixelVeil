import Foundation

public struct Block: Hashable {
    public let x: Int
    public let y: Int
    public let w: Int
    public let h: Int
}

/// 同形状组：只有尺寸完全相同的块才互相置换
public struct ShapeGroup {
    public let key: String       // "40x40" / "2x40" ...
    public let w: Int
    public let h: Int
    public let blocks: [Block]
    public var isSquare: Bool { w == h }
}

public enum TilingError: Error, CustomStringConvertible {
    case oddDimension(Int, Int)
    case empty

    public var description: String {
        switch self {
        case .oddDimension(let w, let h):
            return "分辨率必须为偶数（当前 \(w)×\(h)）：YUV 4:2:0 的色度平面是半分辨率"
        case .empty:
            return "分块结果为空"
        }
    }
}

public struct Tiling {
    public static let sMin = 11
    public static let sMax = 49
    public static let fallbackS = 40
    public static let epochLen = 100

    public let width: Int
    public let height: Int
    public let blockSize: Int
    public let groups: [ShapeGroup]

    public var totalBlocks: Int { groups.reduce(0) { $0 + $1.blocks.count } }

    public init(width: Int, height: Int) throws {
        try self.init(width: width, height: height, forcedBlockSize: nil)
    }

    public init(width: Int, height: Int, forcedBlockSize: Int?) throws {
        guard width > 0, height > 0 else { throw TilingError.empty }
        guard width % 2 == 0, height % 2 == 0 else {
            throw TilingError.oddDimension(width, height)
        }
        self.width = width
        self.height = height
        let s = forcedBlockSize ?? Tiling.pickBlockSize(width: width, height: height)
        self.blockSize = s
        self.groups = Tiling.buildGroups(width: width, height: height, s: s)
    }

    /// 11..49 内同时整除 W、H 的最大偶数边长；没有则回落到 40（此时产生长方形余块）
    public static func pickBlockSize(width: Int, height: Int) -> Int {
        var best = 0
        var s = sMin
        while s <= sMax {
            if s % 2 == 0, width % s == 0, height % s == 0 { best = s }
            s += 1
        }
        return best == 0 ? fallbackS : best
    }

    static func buildGroups(width: Int, height: Int, s: Int) -> [ShapeGroup] {
        let cols = width / s
        let rows = height / s
        let rw = width - cols * s
        let rh = height - rows * s

        var order: [(Int, Int)] = []
        var byShape: [String: [Block]] = [:]

        func add(_ x: Int, _ y: Int, _ bw: Int, _ bh: Int) {
            let key = "\(bw)x\(bh)"
            if byShape[key] == nil { order.append((bw, bh)) }
            byShape[key, default: []].append(Block(x: x, y: y, w: bw, h: bh))
        }

        if rows > 0 && cols > 0 {
            for r in 0..<rows {
                for c in 0..<cols {
                    add(c * s, r * s, s, s)
                }
            }
        }
        if rw > 0 && rows > 0 {
            for r in 0..<rows { add(cols * s, r * s, rw, s) }
        }
        if rh > 0 && cols > 0 {
            for c in 0..<cols { add(c * s, rows * s, s, rh) }
        }
        if rw > 0 && rh > 0 {
            add(cols * s, rows * s, rw, rh)
        }

        order.sort { a, b in
            a.0 != b.0 ? a.0 < b.0 : a.1 < b.1
        }
        return order.map { pair -> ShapeGroup in
            let key = "\(pair.0)x\(pair.1)"
            return ShapeGroup(key: key, w: pair.0, h: pair.1,
                              blocks: byShape[key] ?? [])
        }
    }
}

/// 单个形状组在某一 epoch 下的全部参数
public struct GroupRuntime {
    public let group: ShapeGroup
    public let perm: [Int]
    public let poses: [Pose]
}

/// 一帧/一个 epoch 的完整参数集
public struct FrameParams {
    public let epoch: Int
    public let groups: [GroupRuntime]

    public init(tiling: Tiling, derivation: KeyDerivation, epoch: Int) {
        self.epoch = epoch
        var out: [GroupRuntime] = []
        out.reserveCapacity(tiling.groups.count)
        for g in tiling.groups {
            var ps = derivation.stream(purpose: "perm:" + g.key, epoch: epoch)
            let perm = permutation(&ps, g.blocks.count)
            var qs = derivation.stream(purpose: "pose:" + g.key, epoch: epoch)
            let poses = makePoses(&qs, g.blocks.count, square: g.isSquare)
            out.append(GroupRuntime(group: g, perm: perm, poses: poses))
        }
        self.groups = out
    }
}
