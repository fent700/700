#!/usr/bin/env python3
"""Repack a USDZ with its embedded textures downscaled.

USDZ is an uncompressed zip whose file data must start on 64-byte
boundaries. This copies every entry in order, resizing PNG / JPEG images
whose longest side exceeds the limit (keeping the format, file name and alpha),
and pads each local header's extra field so the data stays aligned.

  python3 tools/repack_usdz.py in.usdz out.usdz --max 1024 [--rule hair=1024 --rule weapon=64]

`--rule substring=size` overrides the limit for images whose name contains
the substring (case-insensitive); the first match wins.
"""
import argparse
import io
import struct
import zipfile

from PIL import Image


def resized(name, data, limit):
    lower = name.lower()
    if not lower.endswith((".png", ".jpg", ".jpeg")):
        return data, None
    image = Image.open(io.BytesIO(data))
    w, h = image.size
    if max(w, h) <= limit:
        return data, None
    scale = limit / max(w, h)
    size = (max(1, round(w * scale)), max(1, round(h * scale)))
    image = image.resize(size, Image.LANCZOS)
    out = io.BytesIO()
    if lower.endswith(".png"):
        image.save(out, format="PNG", optimize=True)
    else:
        image.convert("RGB").save(out, format="JPEG", quality=86)
    return out.getvalue(), (w, h, size)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("source")
    parser.add_argument("destination")
    parser.add_argument("--max", type=int, default=1024)
    parser.add_argument("--rule", action="append", default=[])
    args = parser.parse_args()
    rules = []
    for rule in args.rule:
        key, value = rule.split("=")
        rules.append((key.lower(), int(value)))

    with zipfile.ZipFile(args.source) as src, open(args.destination, "wb") as raw:
        dst = zipfile.ZipFile(raw, "w", compression=zipfile.ZIP_STORED)
        for info in src.infolist():
            data = src.read(info.filename)
            limit = next((size for key, size in rules if key in info.filename.lower()), args.max)
            data, change = resized(info.filename, data, limit)
            if change:
                print(f"  {info.filename}: {change[0]}x{change[1]} -> {change[2][0]}x{change[2][1]}")
            entry = zipfile.ZipInfo(info.filename, date_time=info.date_time)
            entry.compress_type = zipfile.ZIP_STORED
            name_length = len(info.filename.encode("utf-8"))
            offset = raw.tell()
            header = 30 + name_length + 4
            padding = (64 - (offset + header) % 64) % 64
            entry.extra = struct.pack("<HH", 0x1986, padding) + b"\0" * padding
            dst.writestr(entry, data)
        dst.close()

    with zipfile.ZipFile(args.destination) as check:
        for info in check.infolist():
            start = info.header_offset + 30 + len(info.filename.encode("utf-8")) + len(info.extra)
            assert start % 64 == 0, f"{info.filename} is not 64-byte aligned"


if __name__ == "__main__":
    main()
