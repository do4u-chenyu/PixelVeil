#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
PixelVeil v1.1 —— 规范级参考实现（Python 基线）

用途
  1) 作为 Swift 实现的“逐位等价”基准，生成测试向量 vectors.json
  2) 在非 macOS 环境验证规则可逆性（max|err| == 0）

规范（与 README 的规则表逐条对应）
  key       = 1–128 位 ASCII 可打印字符（0x21–0x7E，94 字符，不含空格）
  root      = SHA256( UTF8(key) )
  seed      = SHA256( root || UTF8(purpose) || BE32(epoch) )
  keystream = SHA256( seed || BE32(counter) ) 逐块拼接，counter 从 0 递增
  bounded(n)= 拒绝采样：u = BE32；丢弃 u >= (2^32 // n) * n；返回 u % n
  perm      = Fisher-Yates 降序（i: n-1 -> 1，j = bounded(i+1)，swap a[i] a[j]）
  pose      = 每块取 1 字节 v
              方形块   rot = v & 3，mirror = (v >> 2) & 1
              长方形块 rot = (v & 1) * 2，mirror = (v >> 1) & 1
  姿态语义  = 先顺时针旋转 rot*90°，再可选水平镜像
  摆放语义  = dst[k] <-- src[ perm[k] ]   （perm：目标槽 -> 源块）
  色度      = 使用与亮度完全相同的 perm/pose，块尺寸按 s/2 缩放
  epoch     = frame_index // 100
"""
from __future__ import annotations

import hashlib
import struct
import sys

import numpy as np

EPOCH_LEN = 100
S_MIN, S_MAX = 11, 49
FALLBACK_S = 40
KEY_MIN_LEN, KEY_MAX_LEN, KEY_DEFAULT_LEN = 1, 128, 8
KEY_ALPHABET = "".join(chr(c) for c in range(0x21, 0x7F))  # 94 个可打印 ASCII，不含空格


# ---------------------------------------------------------------- 密钥

def validate_key(text: str) -> str:
    """修剪首尾空白后校验 1–128 位 ASCII 可打印字符（0x21–0x7E），原样返回。"""
    key = text.strip()
    if not key:
        raise ValueError("密钥不能为空")
    if len(key) > KEY_MAX_LEN:
        raise ValueError("密钥最长 128 位")
    for ch in key:
        if not (0x21 <= ord(ch) <= 0x7E):
            raise ValueError(f"密钥只能包含字母、数字和特殊符号（不含空格），无效字符：{ch!r}")
    return key


def generate_key(length: int = KEY_DEFAULT_LEN) -> str:
    """CSPRNG + 拒绝采样，从 94 字符集中均匀抽取。"""
    import secrets
    if not (KEY_MIN_LEN <= length <= KEY_MAX_LEN):
        raise ValueError("密钥长度需在 1–128 位之间")
    n = len(KEY_ALPHABET)
    limit = (256 // n) * n  # 188
    out = []
    while len(out) < length:
        b = secrets.token_bytes(64)
        out.extend(KEY_ALPHABET[v % n] for v in b if v < limit)
    return "".join(out[:length])


def effective_bits(key: str) -> int:
    import math
    distinct = len(set(key))
    per_char = math.log2(min(max(distinct, 2), len(KEY_ALPHABET)))
    cap = int(KEY_MAX_LEN * math.log2(len(KEY_ALPHABET)))
    return min(cap, int(len(key) * per_char))


# ---------------------------------------------------------------- PRNG

class Stream:
    __slots__ = ("seed", "counter", "buf", "idx")

    def __init__(self, root: bytes, purpose: str, epoch: int):
        self.seed = hashlib.sha256(root + purpose.encode()
                                   + struct.pack(">I", epoch & 0xFFFFFFFF)).digest()
        self.counter, self.buf, self.idx = 0, b"", 0

    def _need(self, n: int) -> None:
        while len(self.buf) - self.idx < n:
            self.buf += hashlib.sha256(self.seed
                                      + struct.pack(">I", self.counter)).digest()
            self.counter += 1

    def u8(self) -> int:
        self._need(1)
        v = self.buf[self.idx]
        self.idx += 1
        return v

    def u32(self) -> int:
        self._need(4)
        v = struct.unpack(">I", self.buf[self.idx:self.idx + 4])[0]
        self.idx += 4
        return v

    def bounded(self, n: int) -> int:
        limit = (0x100000000 // n) * n
        while True:
            u = self.u32()
            if u < limit:
                return u % n


def permutation(stream: Stream, n: int) -> list[int]:
    a = list(range(n))
    for i in range(n - 1, 0, -1):
        j = stream.bounded(i + 1)
        a[i], a[j] = a[j], a[i]
    return a


def make_poses(stream: Stream, n: int, square: bool) -> list[tuple[int, bool]]:
    out = []
    for _ in range(n):
        v = stream.u8()
        if square:
            out.append((v & 3, bool((v >> 2) & 1)))
        else:
            out.append(((v & 1) * 2, bool((v >> 1) & 1)))
    return out


# ---------------------------------------------------------------- 分块

def pick_block_size(w: int, h: int) -> int:
    best = 0
    for s in range(S_MIN, S_MAX + 1):
        if s % 2 == 0 and w % s == 0 and h % s == 0:
            best = s
    return best if best else FALLBACK_S


def build_groups(w: int, h: int, s: int):
    cols, rows = w // s, h // s
    rw, rh = w - cols * s, h - rows * s
    by_shape: dict[tuple[int, int], list[tuple[int, int, int, int]]] = {}

    def add(x, y, bw, bh):
        by_shape.setdefault((bw, bh), []).append((x, y, bw, bh))

    for r in range(rows):
        for c in range(cols):
            add(c * s, r * s, s, s)
    if rw:
        for r in range(rows):
            add(cols * s, r * s, rw, s)
    if rh:
        for c in range(cols):
            add(c * s, rows * s, s, rh)
    if rw and rh:
        add(cols * s, rows * s, rw, rh)
    return [(f"{bw}x{bh}", by_shape[(bw, bh)]) for bw, bh in sorted(by_shape)]


def group_params(root: bytes, epoch: int, key: str, blocks):
    n, bw, bh = len(blocks), blocks[0][2], blocks[0][3]
    perm = permutation(Stream(root, f"perm:{key}", epoch), n)
    pts = make_poses(Stream(root, f"pose:{key}", epoch), n, bw == bh)
    return perm, pts


# ---------------------------------------------------------------- 姿态

def apply_pose(a: np.ndarray, rot: int, mirror: bool) -> np.ndarray:
    o = np.rot90(a, -rot) if rot else a
    return np.fliplr(o) if mirror else o


def inverse_pose(a: np.ndarray, rot: int, mirror: bool) -> np.ndarray:
    o = np.fliplr(a) if mirror else a
    return np.rot90(o, rot) if rot else o


# ---------------------------------------------------------------- 平面

def _plane(plane, root, epoch, blocks, inverse):
    out = np.empty_like(plane)
    for key, blks in blocks:
        perm, pts = group_params(root, epoch, key, blks)
        for k, src_i in enumerate(perm):
            dx, dy, bw, bh = blks[k]
            sx, sy, _, _ = blks[src_i]
            if inverse:
                out[sy:sy + bh, sx:sx + bw] = inverse_pose(
                    plane[dy:dy + bh, dx:dx + bw], *pts[k])
            else:
                out[dy:dy + bh, dx:dx + bw] = apply_pose(
                    plane[sy:sy + bh, sx:sx + bw], *pts[k])
    return out


def transform_frame(yuv: np.ndarray, root: bytes, epoch: int, s: int, inverse=False):
    """yuv: (H*3/2, W) 或一维 I420，uint8。"""
    yuv = np.ascontiguousarray(yuv)
    if yuv.ndim == 2:
        H, W = yuv.shape[0] * 2 // 3, yuv.shape[1]
    else:
        raise ValueError("请传入 (H*3/2, W) 的二维 I420 数组")
    yuv = yuv.reshape(-1)
    ch, cw = H // 2, W // 2
    yl, cl = H * W, ch * cw
    Y = yuv[:yl].reshape(H, W)
    U = yuv[yl:yl + cl].reshape(ch, cw)
    V = yuv[yl + cl:yl + 2 * cl].reshape(ch, cw)

    groups = build_groups(W, H, s)
    half = [(k, [(x // 2, y // 2, bw // 2, bh // 2) for (x, y, bw, bh) in v])
            for k, v in groups]

    out = np.empty_like(yuv)
    out[:yl] = _plane(Y, root, epoch, groups, inverse).reshape(-1)
    out[yl:yl + cl] = _plane(U, root, epoch, half, inverse).reshape(-1)
    out[yl + cl:yl + 2 * cl] = _plane(V, root, epoch, half, inverse).reshape(-1)
    return out.reshape(H * 3 // 2, W)


# ---------------------------------------------------------------- 自测

def main():
    import cv2
    path = sys.argv[2] if len(sys.argv) > 2 else None
    s = int(sys.argv[3]) if len(sys.argv) > 3 else None
    if path:
        img = cv2.cvtColor(cv2.imread(path), cv2.COLOR_BGR2RGB)
    else:
        img = np.random.default_rng(7).integers(0, 256, (1080, 1920, 3), dtype=np.uint8)
    H, W = img.shape[:2]
    yuv = cv2.cvtColor(img, cv2.COLOR_RGB2YUV_I420)
    s = s or pick_block_size(W, H)
    payload = "A" * 52
    root = hashlib.sha256(payload.encode()).digest()
    enc = transform_frame(yuv, root, 0, s, False)
    dec = transform_frame(enc, root, 0, s, True)
    err = int(np.abs(dec.astype(np.int16) - yuv.astype(np.int16)).max())
    nblk = sum(len(v) for _, v in build_groups(W, H, s))
    print(f"[static] {W}x{H} s={s} groups={len(build_groups(W,H,s))} blocks={nblk} max|err|={err}")
    return 0 if err == 0 else 1




# ---------------------------------------------------------------- 向量

def make_vectors(out_path: str) -> int:
    import json
    payload = "A" * 52
    root = hashlib.sha256(payload.encode()).digest()
    cases = []
    for (w, h, epoch) in [(1920, 1080, 0), (1920, 1080, 1), (1002, 1006, 0),
                          (3840, 2160, 0), (1280, 720, 2)]:
        s = pick_block_size(w, h)
        groups = []
        for key, blks in build_groups(w, h, s):
            perm, pts = group_params(root, epoch, key, blks)
            raw = []
            for rot, mir in pts:
                raw.append(rot | (4 if mir else 0))
            groups.append({
                "name": key,
                "count": len(blks),
                "w": blks[0][2], "h": blks[0][3],
                "permHead": perm[:16],
                "poseRawHead": raw[:16],
            })
        cases.append({"width": w, "height": h, "blockSize": s,
                      "epoch": epoch, "groups": groups})
    doc = {"spec": "pixelveil-v2", "epochLen": EPOCH_LEN,
           "key": payload, "payload": payload, "cases": cases,
           "pixel": pixel_golden()}
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(doc, f, ensure_ascii=False, indent=1)
    print(f"[vectors] -> {out_path}  cases={len(cases)}")
    return 0


def video_selftest(mp4: str, s=None, limit=25):
    """对真实视频做帧级往返（I420 域），报告 max|err|。"""
    import cv2
    cap = cv2.VideoCapture(mp4)
    payload = "A" * 52
    root = hashlib.sha256(payload.encode()).digest()
    worst, n = 0, 0
    while n < limit:
        ok, bgr = cap.read()
        if not ok:
            break
        H, W = bgr.shape[:2]
        s_ = s or pick_block_size(W, H)
        yuv = cv2.cvtColor(bgr, cv2.COLOR_BGR2YUV_I420)
        epoch = n // EPOCH_LEN
        enc = transform_frame(yuv, root, epoch, s_, False)
        dec = transform_frame(enc, root, epoch, s_, True)
        worst = max(worst, int(np.abs(dec.astype(np.int16) - yuv.astype(np.int16)).max()))
        n += 1
    cap.release()
    print(f"[video] {mp4} frames={n} s={s or pick_block_size(W,H)} max|err|={worst}")
    return 0 if worst == 0 else 1




def pixel_golden():
    """生成小块金黄向量：Swift 端用同一公式重建图案并比对编码结果。"""
    import base64
    W, H, S = 100, 70, 16
    payload = "A" * 52
    root = hashlib.sha256(payload.encode()).digest()
    ys = np.zeros((H, W), np.uint8)
    for y in range(H):
        for x in range(W):
            ys[y, x] = (x * 7 + y * 3) % 256
    cw, ch = W // 2, H // 2
    cb = np.zeros((ch, cw), np.uint8)
    cr = np.zeros((ch, cw), np.uint8)
    for y in range(ch):
        for x in range(cw):
            cb[y, x] = (x * 5 + y * 11) % 256
            cr[y, x] = (x * 13 + y * 7) % 256
    groups = build_groups(W, H, S)
    half = [(k, [(x // 2, y // 2, bw // 2, bh // 2) for (x, y, bw, bh) in v])
            for k, v in groups]
    enc_y = _plane(ys, root, 0, groups, False)
    enc_cb = _plane(cb, root, 0, half, False)
    enc_cr = _plane(cr, root, 0, half, False)
    # 交织成 CbCr
    inter = np.zeros((ch, cw * 2), np.uint8)
    inter[:, 0::2] = enc_cb
    inter[:, 1::2] = enc_cr
    return {
        "width": W, "height": H, "blockSize": S, "epoch": 0,
        "yBase64": base64.b64encode(enc_y.tobytes()).decode(),
        "cBase64": base64.b64encode(inter.tobytes()).decode(),
        "groups": [(k, len(v)) for k, v in groups],
    }


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "selftest"
    if cmd == "vectors":
        sys.exit(make_vectors(sys.argv[2]))
    if cmd == "video":
        sys.exit(video_selftest(sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else None))
    sys.exit(main())
