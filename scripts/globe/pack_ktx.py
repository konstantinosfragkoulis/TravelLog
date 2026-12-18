#!/usr/bin/env python3
"""Packs separately drawn mip levels into one ASTC texture file.

Each level PNG is compressed on its own by Xcode's TextureConverter (no mips),
then the levels are written largest first, the layout GlobeTextureFile reads:

- `.ktxz` (what the app ships): "TLGZ", version 1 (u32), the 64-byte KTX 1
  header (no key/value data), then per level its decoded size (u32), its
  encoded size (u32) and the level's ASTC blocks compressed with LZFSE on
  their own (macOS `compression_tool`), so a view decodes only the levels it
  uploads. The flat-fill art makes each level almost empty of information:
  about 11 MB of blocks per file compress to about 0.5 MB.
- `.ktx` (`--plain`): the same levels as a plain KTX version 1 file.

    pack_ktx.py LEVEL_DIR OUT.ktxz [--format ASTC6x6] [--plain]
    pack_ktx.py --convert IN.ktx OUT.ktxz     (re-wraps a KTX file, losslessly)
"""
import argparse
import os
import re
import struct
import subprocess
import tempfile

IDENTIFIER = bytes([0xAB, 0x4B, 0x54, 0x58, 0x20, 0x31, 0x31, 0xBB, 0x0D, 0x0A, 0x1A, 0x0A])
CONTAINER_MAGIC = b"TLGZ"
CONTAINER_VERSION = 1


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


def read_ktx(path):
    """(header words, [level payload]) of a KTX 1 file with a mip chain."""
    data = open(path, "rb").read()
    assert data[:12] == IDENTIFIER, path
    words = list(struct.unpack_from("<13I", data, 12))
    assert words[0] == 0x04030201 and words[10] == 1, (path, words)
    offset = 64 + words[12]
    payloads = []
    for _ in range(max(words[11], 1)):
        (size,) = struct.unpack_from("<I", data, offset)
        payloads.append(data[offset + 4: offset + 4 + size])
        assert len(payloads[-1]) == size
        offset += 4 + size + (-size % 4)
    assert offset == len(data), "trailing bytes"
    words[12] = 0
    return words, payloads


def lzfse(payload, tmp):
    raw, encoded = os.path.join(tmp, "level.bin"), os.path.join(tmp, "level.lzfse")
    with open(raw, "wb") as f:
        f.write(payload)
    subprocess.run(["compression_tool", "-encode", "-a", "lzfse", "-i", raw, "-o", encoded], check=True)
    with open(encoded, "rb") as f:
        data = f.read()
    # Prove the stream decodes to the level before it ships.
    subprocess.run(["compression_tool", "-decode", "-a", "lzfse", "-i", encoded, "-o", raw], check=True)
    with open(raw, "rb") as f:
        assert f.read() == payload, "LZFSE round trip"
    # The app refuses a stream that does not end with the end-of-stream block.
    assert data.endswith(b"bvx$"), "LZFSE stream ends with its end-of-stream block"
    return data


def write(out, words, payloads, plain):
    with open(out, "wb") as f:
        if plain:
            f.write(IDENTIFIER + struct.pack("<13I", *words))
            for payload in payloads:
                f.write(struct.pack("<I", len(payload)))
                f.write(payload)
                f.write(b"\0" * (-len(payload) % 4))
            return
        f.write(CONTAINER_MAGIC + struct.pack("<I", CONTAINER_VERSION))
        f.write(IDENTIFIER + struct.pack("<13I", *words))
        with tempfile.TemporaryDirectory() as tmp:
            for payload in payloads:
                encoded = lzfse(payload, tmp)
                f.write(struct.pack("<II", len(payload), len(encoded)))
                f.write(encoded)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("level_dir", nargs="?")
    ap.add_argument("out")
    ap.add_argument("--format", default="ASTC6x6")
    ap.add_argument("--plain", action="store_true", help="write a plain KTX 1 file")
    ap.add_argument("--convert", metavar="IN_KTX", help="re-wrap an existing KTX file")
    args = ap.parse_args()

    if args.convert:
        words, payloads = read_ktx(args.convert)
        write(args.out, words, payloads, args.plain)
        print(f"{args.out}: {len(payloads)} levels, {os.path.getsize(args.convert):,} -> "
              f"{os.path.getsize(args.out):,} bytes")
        return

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

    words = [0x04030201, first["gl_type"], first["type_size"], first["gl_format"],
             first["internal"], first["base_internal"], first["width"], first["height"],
             0, 0, 1, len(levels), 0]
    write(args.out, words, [level["payload"] for level in levels], args.plain)
    print(f"{args.out}: {first['width']}x{first['height']}, {len(levels)} levels, "
          f"format 0x{first['internal']:04X}, {os.path.getsize(args.out):,} bytes")


if __name__ == "__main__":
    main()
