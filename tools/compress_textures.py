#!/usr/bin/env python3
"""Compress PBR texture JPG/PNGs to ETC2 RGB8 KTX (v1) files with full mip chains.

ETC2 RGB8 is a superset of ETC1, so ETC1-mode blocks (individual + differential)
are valid ETC2 data. 4 bits/pixel: a 1024² map with mips is ~0.7 MB on the GPU
instead of ~5.6 MB as RGBA8.

- albedo  -> GL_COMPRESSED_SRGB8_ETC2 (0x9275), mips averaged in linear light
- normal  -> GL_COMPRESSED_RGB8_ETC2 (0x9274), mips renormalised
- others  -> GL_COMPRESSED_RGB8_ETC2 (0x9274)

Writes <stem>.ktx next to each source and a compressed.json per folder with the
average sRGB colour of every map (the game uses it for far-LOD vertex colours).

usage: compress_textures.py <Textures dir> [--verify]
"""
import json
import os
import struct
import sys

import numpy as np
from PIL import Image

TABLES = np.array([[2, 8], [5, 17], [9, 29], [13, 42], [18, 60], [24, 80], [33, 106], [47, 183]], dtype=np.int32)
# pixel index -> modifier: 0:+small 1:+large 2:-small 3:-large
MODS = np.stack([TABLES[:, 0], TABLES[:, 1], -TABLES[:, 0], -TABLES[:, 1]], axis=1)  # (8, 4)

GL_RGB8_ETC2 = 0x9274
GL_SRGB8_ETC2 = 0x9275
GL_RGB = 0x1907
KTX_ID = bytes([0xAB, 0x4B, 0x54, 0x58, 0x20, 0x31, 0x31, 0xBB, 0x0D, 0x0A, 0x1A, 0x0A])


def role_of(name):
    stem = os.path.splitext(name)[0].lower()
    tokens = stem.split('_')
    if tokens and tokens[-1].endswith('k') and tokens[-1][:-1].isdigit():
        tokens = tokens[:-1]
    last = tokens[-1] if tokens else stem
    prev = tokens[-2] if len(tokens) >= 2 else ''
    if (last in ('gl', 'dx') and prev.startswith('nor')) or last.startswith('nor') or 'normal' in last:
        return 'normal'
    if last.startswith('rough'):
        return 'roughness'
    if last.startswith('metal'):
        return 'metalness'
    if last == 'ao' or 'occlusion' in last:
        return 'ao'
    if last == 'arm':
        return 'arm'
    for ignored in ('disp', 'height', 'bump', 'spec', 'mask', 'opacity', 'emiss'):
        if last.startswith(ignored):
            return None
    return 'albedo'


# ---------------------------------------------------------------- mip chain

def to_linear(c):
    c = c / 255.0
    return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)


def to_srgb(l):
    l = np.clip(l, 0, 1)
    c = np.where(l <= 0.0031308, l * 12.92, 1.055 * np.power(l, 1 / 2.4) - 0.055)
    return np.clip(np.round(c * 255), 0, 255).astype(np.uint8)


def downsample(img, role):
    h, w, _ = img.shape
    nh, nw = max(h // 2, 1), max(w // 2, 1)
    f = img.astype(np.float64)
    if role == 'albedo':
        f = to_linear(f)
    if h > 1 and w > 1:
        f = f[:nh * 2, :nw * 2].reshape(nh, 2, nw, 2, 3).mean(axis=(1, 3))
    elif h > 1:
        f = f[:nh * 2].reshape(nh, 2, w, 3).mean(axis=1)
    else:
        f = f[:, :nw * 2].reshape(h, nw, 2, 3).mean(axis=2)
    if role == 'albedo':
        return to_srgb(f)
    if role == 'normal':
        n = f / 127.5 - 1.0
        n /= np.maximum(np.linalg.norm(n, axis=-1, keepdims=True), 1e-6)
        f = (n + 1.0) * 127.5
    return np.clip(np.round(f), 0, 255).astype(np.uint8)


# ---------------------------------------------------------------- ETC1 encode

def best_table(sub, base):
    """sub (N,8,3) int32, base (N,3) int32 -> err (N,), table (N,), indices (N,8)"""
    cand = np.clip(base[:, None, None, :] + MODS[None, :, :, None], 0, 255)          # (N,8,4,3)
    diff = sub[:, None, None, :, :] - cand[:, :, :, None, :]                        # (N,8,4,8,3)
    err = (diff * diff).sum(-1)                                                      # (N,8,4,8)
    idx = err.argmin(2)                                                              # (N,8,8)
    per_table = err.min(2).sum(-1)                                                   # (N,8)
    table = per_table.argmin(1)
    rows = np.arange(sub.shape[0])
    return per_table[rows, table], table, idx[rows, table]


# Pixel (x, y) positions for each sub-block pixel k, per flip.
SUB_XY = {
    0: ([(k % 2, k // 2) for k in range(8)], [(2 + k % 2, k // 2) for k in range(8)]),
    1: ([(k % 4, k // 4) for k in range(8)], [(k % 4, 2 + k // 4) for k in range(8)]),
}


def split(px, flip):
    n = px.shape[0]
    if flip == 0:
        return px[:, :, 0:2, :].reshape(n, 8, 3), px[:, :, 2:4, :].reshape(n, 8, 3)
    return px[:, 0:2, :, :].reshape(n, 8, 3), px[:, 2:4, :, :].reshape(n, 8, 3)


def encode_blocks(blocks):
    """blocks (N,4,4,3) uint8 indexed [y][x] -> (N,) uint64 ETC1 words"""
    px = blocks.astype(np.int32)
    n = px.shape[0]
    best_err = np.full(n, np.iinfo(np.int64).max, dtype=np.int64)
    words = np.zeros(n, dtype=np.uint64)
    for flip in (0, 1):
        s1, s2 = split(px, flip)
        a1, a2 = s1.mean(1), s2.mean(1)
        q1 = np.clip(np.round(a1 * 31 / 255), 0, 31).astype(np.int32)
        q2 = np.clip(np.round(a2 * 31 / 255), 0, 31).astype(np.int32)
        d = q2 - q1
        diff_ok = np.all((d >= -4) & (d <= 3), axis=1)
        i1 = np.clip(np.round(a1 * 15 / 255), 0, 15).astype(np.int32)
        i2 = np.clip(np.round(a2 * 15 / 255), 0, 15).astype(np.int32)
        base1 = np.where(diff_ok[:, None], (q1 << 3) | (q1 >> 2), i1 * 17)
        base2 = np.where(diff_ok[:, None], (q2 << 3) | (q2 >> 2), i2 * 17)
        e1, t1, idx1 = best_table(s1, base1)
        e2, t2, idx2 = best_table(s2, base2)
        err = e1.astype(np.int64) + e2

        u = lambda a: a.astype(np.uint64)
        dmask = d & 7
        head_diff = (u(q1[:, 0]) << 59) | (u(dmask[:, 0]) << 56) | (u(q1[:, 1]) << 51) | (u(dmask[:, 1]) << 48) \
            | (u(q1[:, 2]) << 43) | (u(dmask[:, 2]) << 40) | np.uint64(1 << 33)
        head_ind = (u(i1[:, 0]) << 60) | (u(i2[:, 0]) << 56) | (u(i1[:, 1]) << 52) | (u(i2[:, 1]) << 48) \
            | (u(i1[:, 2]) << 44) | (u(i2[:, 2]) << 40)
        head = np.where(diff_ok, head_diff, head_ind) | (u(t1) << 37) | (u(t2) << 34) | np.uint64(flip << 32)

        bits = np.zeros(n, dtype=np.uint64)
        for sub_idx, xy in ((idx1, SUB_XY[flip][0]), (idx2, SUB_XY[flip][1])):
            for k, (x, y) in enumerate(xy):
                p = x * 4 + y
                v = sub_idx[:, k].astype(np.uint64)
                bits |= ((v >> np.uint64(1)) << np.uint64(16 + p)) | ((v & np.uint64(1)) << np.uint64(p))
        word = head | bits
        better = err < best_err
        best_err = np.where(better, err, best_err)
        words = np.where(better, word, words)
    return words


def encode_image(img):
    h, w, _ = img.shape
    bh, bw = (h + 3) // 4, (w + 3) // 4
    padded = np.pad(img, ((0, bh * 4 - h), (0, bw * 4 - w), (0, 0)), mode='edge')
    blocks = padded.reshape(bh, 4, bw, 4, 3).transpose(0, 2, 1, 3, 4).reshape(-1, 4, 4, 3)
    out = []
    for start in range(0, blocks.shape[0], 4096):
        out.append(encode_blocks(blocks[start:start + 4096]))
    return np.concatenate(out).astype('>u8').tobytes()


# ---------------------------------------------------------------- ETC1 decode (verification)

def decode_image(data, w, h):
    bh, bw = (h + 3) // 4, (w + 3) // 4
    words = np.frombuffer(data, dtype='>u8').astype(np.uint64)
    out = np.zeros((bh * 4, bw * 4, 3), dtype=np.uint8)
    for b, word in enumerate(words):
        word = int(word)
        by, bx = divmod(b, bw)
        flip = (word >> 32) & 1
        diff = (word >> 33) & 1
        t1, t2 = (word >> 37) & 7, (word >> 34) & 7
        if diff:
            def sx(v):
                return v - 8 if v >= 4 else v
            c1 = [(word >> 59) & 31, (word >> 51) & 31, (word >> 43) & 31]
            dd = [sx((word >> 56) & 7), sx((word >> 48) & 7), sx((word >> 40) & 7)]
            c2 = [c1[i] + dd[i] for i in range(3)]
            e = lambda c: (c << 3) | (c >> 2)
            b1, b2 = [e(c) for c in c1], [e(c) for c in c2]
        else:
            b1 = [((word >> s) & 15) * 17 for s in (60, 52, 44)]
            b2 = [((word >> s) & 15) * 17 for s in (56, 48, 40)]
        for x in range(4):
            for y in range(4):
                p = x * 4 + y
                v = (((word >> (16 + p)) & 1) << 1) | ((word >> p) & 1)
                second = (y >= 2) if flip else (x >= 2)
                base, table = (b2, t2) if second else (b1, t1)
                m = MODS[table][v]
                out[by * 4 + y, bx * 4 + x] = [min(max(c + m, 0), 255) for c in base]
    return out[:h, :w]


# ---------------------------------------------------------------- KTX

def write_ktx(path, levels, internal_format):
    h0, w0 = levels[0].shape[:2]
    header = KTX_ID + struct.pack('<13I', 0x04030201, 0, 1, 0, internal_format, GL_RGB,
                                  w0, h0, 0, 0, 1, len(levels), 0)
    with open(path, 'wb') as f:
        f.write(header)
        for img in levels:
            data = encode_image(img)
            f.write(struct.pack('<I', len(data)))
            f.write(data)
    return os.path.getsize(path)


def main():
    root = sys.argv[1]
    verify = '--verify' in sys.argv
    total_raw = total_ktx = 0
    for folder in sorted(os.listdir(root)):
        fdir = os.path.join(root, folder)
        if not os.path.isdir(fdir):
            continue
        meta = {}
        for name in sorted(os.listdir(fdir)):
            if os.path.splitext(name)[1].lower() not in ('.jpg', '.jpeg', '.png'):
                continue
            role = role_of(name)
            if role is None:
                continue
            img = np.array(Image.open(os.path.join(fdir, name)).convert('RGB'))
            levels = [img]
            while levels[-1].shape[0] > 1 or levels[-1].shape[1] > 1:
                levels.append(downsample(levels[-1], role))
            fmt = GL_SRGB8_ETC2 if role == 'albedo' else GL_RGB8_ETC2
            out = os.path.join(fdir, os.path.splitext(name)[0] + '.ktx')
            size = write_ktx(out, levels, fmt)
            avg = [round(float(v) / 255, 4) for v in levels[-1][0, 0]]
            meta[os.path.basename(out)] = {'source': name, 'role': role, 'average': avg,
                                           'format': 'etc2_rgb8_srgb' if fmt == GL_SRGB8_ETC2 else 'etc2_rgb8',
                                           'width': int(img.shape[1]), 'height': int(img.shape[0]),
                                           'levels': len(levels)}
            raw = sum(l.shape[0] * l.shape[1] * 4 for l in levels)
            total_raw += raw
            total_ktx += size
            line = f'{folder}/{name}: {img.shape[1]}x{img.shape[0]} {len(levels)} mips, ' \
                   f'{raw / 1e6:.1f} MB RGBA8 -> {size / 1e6:.2f} MB ETC2'
            if verify:
                data = encode_image(img[:256, :256])
                dec = decode_image(data, 256, 256).astype(np.float64)
                mse = ((dec - img[:256, :256]) ** 2).mean()
                line += f', PSNR {10 * np.log10(255 ** 2 / max(mse, 1e-9)):.1f} dB'
            print(line, flush=True)
        if meta:
            with open(os.path.join(fdir, 'compressed.json'), 'w') as f:
                json.dump(meta, f, indent=1)
    print(f'TOTAL GPU texture memory: {total_raw / 1e6:.0f} MB RGBA8 -> {total_ktx / 1e6:.0f} MB ETC2')


if __name__ == '__main__':
    main()
