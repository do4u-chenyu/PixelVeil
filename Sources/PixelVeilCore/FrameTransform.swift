import Foundation

/// 一个平面视图（Y 平面 elementSize=1，CbCr 交织平面 elementSize=2）
public struct Plane {
    public let base: UnsafeMutableRawPointer
    public let stride: Int          // bytesPerRow
    public let width: Int           // 元素宽度
    public let height: Int          // 元素高度
    public let elementSize: Int

    public init(base: UnsafeMutableRawPointer, stride: Int, width: Int,
                height: Int, elementSize: Int) {
        self.base = base
        self.stride = stride
        self.width = width
        self.height = height
        self.elementSize = elementSize
    }
}

public enum FrameTransform {

    /// 姿态索引：给定"已摆好姿态"的块内坐标 (x,y)，返回原始块内坐标 (u,v)
    /// 语义：输出块 (x,y) 的像素来自源块 (u,v)
    @inline(__always)
    public static func poseIndex(_ x: Int, _ y: Int, _ w0: Int, _ h0: Int,
                                 rot: Int, mirror: Bool) -> (Int, Int) {
        let swapped = (rot & 1) == 1
        let ow = swapped ? h0 : w0
        let oh = swapped ? w0 : h0
        let mx = mirror ? ow - 1 - x : x
        let my = y
        switch rot {
        case 1:  return (my, ow - 1 - mx)
        case 2:  return (ow - 1 - mx, oh - 1 - my)
        case 3:  return (oh - 1 - my, mx)
        default: return (mx, my)
        }
    }

    /// 对单个平面做变换（scale = 1 处理 Y；scale = 2 处理半分辨率色度）
    /// inverse=false：src 为原始帧，dst 为混淆帧
    /// inverse=true ：src 为混淆帧，dst 为还原帧
    public static func transform(src: Plane, dst: Plane, scale: Int,
                                 params: FrameParams, inverse: Bool) {
        let es = src.elementSize
        precondition(dst.elementSize == es, "src/dst elementSize 必须一致")
        let sb = src.base
        let db = dst.base
        let ss = src.stride
        let ds = dst.stride

        for rt in params.groups {
            let g = rt.group
            let bw = g.w / scale
            let bh = g.h / scale
            guard bw > 0, bh > 0 else { continue }
            let n = g.blocks.count

            for k in 0..<n {
                let srcIdx = rt.perm[k]
                guard srcIdx >= 0, srcIdx < n else { continue }
                let dstBlock = g.blocks[k]       // 目标槽
                let srcBlock = g.blocks[srcIdx]  // 源块
                let pose = rt.poses[k]

                // 块坐标按 scale 缩放
                let dbx = dstBlock.x / scale
                let dby = dstBlock.y / scale
                let sbx = srcBlock.x / scale
                let sby = srcBlock.y / scale

                if !inverse {
                    // 混淆：读 srcBlock（原始位），写 dstBlock（目标位）
                    if pose.rot == 0 && !pose.mirror {
                        copyRows(src: sb, srcStride: ss, sx: sbx, sy: sby,
                                 dst: db, dstStride: ds, dx: dbx, dy: dby,
                                 w: bw, h: bh, es: es)
                        continue
                    }
                    poseBlock(read: sb, readStride: ss, rx: sbx, ry: sby,
                              write: db, writeStride: ds, wx: dbx, wy: dby,
                              w: bw, h: bh, es: es, pose: pose)
                } else {
                    // 还原：输入平面(src)是混淆帧，输出平面(dst)是还原帧
                    // 混淆内容位于 dbx/dby，还原结果写回 sbx/sby
                    if pose.rot == 0 && !pose.mirror {
                        copyRows(src: sb, srcStride: ss, sx: dbx, sy: dby,
                                 dst: db, dstStride: ds, dx: sbx, dy: sby,
                                 w: bw, h: bh, es: es)
                        continue
                    }
                    unposeBlock(read: sb, readStride: ss, rx: dbx, ry: dby,
                                write: db, writeStride: ds, wx: sbx, wy: sby,
                                w: bw, h: bh, es: es, pose: pose)
                }
            }
        }
    }

    /// 恒等姿态：逐行整块搬运
    @inline(__always)
    private static func copyRows(src: UnsafeMutableRawPointer, srcStride: Int,
                                sx: Int, sy: Int,
                                dst: UnsafeMutableRawPointer, dstStride: Int,
                                dx: Int, dy: Int,
                                w: Int, h: Int, es: Int) {
        let rowBytes = w * es
        for row in 0..<h {
            let sOff = (sy + row) * srcStride + sx * es
            let dOff = (dy + row) * dstStride + dx * es
            dst.advanced(by: dOff).copyMemory(from: src.advanced(by: sOff),
                                              byteCount: rowBytes)
        }
    }

    /// 带姿态的块搬运：输出坐标 (x,y) 取源坐标 poseIndex(x,y)
    @inline(__always)
    private static func poseBlock(read rp: UnsafeMutableRawPointer, readStride: Int,
                                 rx: Int, ry: Int,
                                 write wp: UnsafeMutableRawPointer, writeStride: Int,
                                 wx: Int, wy: Int,
                                 w: Int, h: Int, es: Int, pose: Pose) {
        for y in 0..<h {
            let wRowOff = (wy + y) * writeStride + wx * es
            for x in 0..<w {
                let (u, v) = poseIndex(x, y, w, h, rot: pose.rot, mirror: pose.mirror)
                let rOff = (ry + v) * readStride + (rx + u) * es
                let wOff = wRowOff + x * es
                if es == 1 {
                    wp.advanced(by: wOff)
                        .storeBytes(of: rp.load(fromByteOffset: rOff, as: UInt8.self),
                                    as: UInt8.self)
                } else {
                    wp.advanced(by: wOff)
                        .copyMemory(from: rp.advanced(by: rOff), byteCount: es)
                }
            }
        }
    }

    /// 逆姿态：读混淆块内"已摆好姿态"的坐标 (x,y)，写回原始坐标 poseIndex(x,y)
    @inline(__always)
    private static func unposeBlock(read rp: UnsafeMutableRawPointer, readStride: Int,
                                    rx: Int, ry: Int,
                                    write wp: UnsafeMutableRawPointer, writeStride: Int,
                                    wx: Int, wy: Int,
                                    w: Int, h: Int, es: Int, pose: Pose) {
        for y in 0..<h {
            let rRowOff = (ry + y) * readStride + rx * es
            for x in 0..<w {
                let (u, v) = poseIndex(x, y, w, h, rot: pose.rot, mirror: pose.mirror)
                let rOff = rRowOff + x * es
                let wOff = (wy + v) * writeStride + (wx + u) * es
                if es == 1 {
                    wp.advanced(by: wOff)
                        .storeBytes(of: rp.load(fromByteOffset: rOff, as: UInt8.self),
                                    as: UInt8.self)
                } else {
                    wp.advanced(by: wOff)
                        .copyMemory(from: rp.advanced(by: rOff), byteCount: es)
                }
            }
        }
    }
}
