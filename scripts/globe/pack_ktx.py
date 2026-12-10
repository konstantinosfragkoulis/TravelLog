#!/usr/bin/env python3
"""Packs separately drawn mip levels into one KTX1 ASTC texture.

Each level PNG is compressed on its own by Xcode's TextureConverter (no mips),
then the levels are written largest first into a single KTX version 1 file,
the layout GlobeTextureFile reads.

    pack_ktx.py LEVEL_DIR OUT.ktx [--format ASTC6x6]
"""
import argparse
import os
import re
import struct
import subprocess
import tempfile

IDENTIFIER = bytes([0xAB, 0x4B, 0x54, 0x58, 0x20, 0x31, 0x31, 0xBB, 0x0D, 0x0A, 0x1A, 0x0A])


def converter():
    dev = subprocess.check_output(["xcode-select", "-p"], text=True).strip()
    return os.path.join(dev, "usr", "bin", "TextureConverter")


def level_files(level_dir):
    """(width, path) largest first: L8192.png ... L512.png, L256x128.png ... L1x1.png."""
    found = []
    for name in os.listdir(level_dir):
        m = re.fullmatch(r"L(\d+)(?:x(\d+))?\.png", name)
        if m:
            found.append((int(m.group(1)), os.path.join(level_dir, name)))
    return sorted(found, reverse=True)


def read_single(path):
    data = open(path, "rb").read()
    assert data[:12] == IDENTIFIER, path
    words = struct.unpack_from("<13I", data, 12)
    (endian, gl_type, type_size, gl_format, internal, base_internal,
     width, height, depth, arrays, faces, levels, kv) = words
    assert endian == 0x04030201 and levels in (0, 1) and faces == 1, (path, words)
    offset = 64 + kv
    (size,) = struct.unpack_from("<I", data, offset)
    payload = data[offset + 4: offset + 4 + size]
    assert len(payload) == size
    return dict(gl_type=gl_type, type_size=type_size, gl_format=gl_format, internal=internal,
                base_internal=base_internal, width=width, height=height, payload=payload)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("level_dir")
    ap.add_argument("out")
    ap.add_argument("--format", default="ASTC6x6")
    args = ap.parse_args()

    levels = []
    with tempfile.TemporaryDirectory() as tmp:
        for width, path in level_files(args.level_dir):
            out = os.path.join(tmp, f"{width}.ktx")
            subprocess.run([converter(), f"--compression_format={args.format}",
                            "--compression_quality=Production", "--max_mipmaps=1",
                            "--file_format=KTX", "--disable_annotation",
                            f"--output={out}", path], check=True, stdout=subprocess.DEVNULL)
            levels.append(read_single(out))

    first = levels[0]
    for previous, level in zip(levels, levels[1:]):
        assert level["internal"] == first["internal"]
        assert level["width"] == max(previous["width"] // 2, 1) and level["height"] == max(previous["height"] // 2, 1), \
            (previous["width"], previous["height"], level["width"], level["height"])

    with open(args.out, "wb") as f:
        f.write(IDENTIFIER)
        f.write(struct.pack("<13I", 0x04030201, first["gl_type"], first["type_size"], first["gl_format"],
                            first["internal"], first["base_internal"], first["width"], first["height"],
                            0, 0, 1, len(levels), 0))
        for level in levels:
            payload = level["payload"]
            f.write(struct.pack("<I", len(payload)))
            f.write(payload)
            f.write(b"\0" * (-len(payload) % 4))
    print(f"{args.out}: {first['width']}x{first['height']}, {len(levels)} levels, "
          f"format 0x{first['internal']:04X}, {os.path.getsize(args.out):,} bytes")


if __name__ == "__main__":
    main()
