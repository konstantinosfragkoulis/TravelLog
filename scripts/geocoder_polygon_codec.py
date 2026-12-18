#!/usr/bin/env python3
"""
Lossless compact encoding for the geocoder's polygon blobs. Stdlib only.

The shipped `Geocoder.sqlite` stores country, admin-1, FUA, urban-centre and
island shapes. As little-endian WKB every vertex costs 16 bytes, and the
polygons are most of the file. Most coordinates lie exactly on a 1e-7 degree
grid (their source rounded them), so a vertex is two small integers as
deltas from the previous one. The app decodes both forms
(`WKBPolygon.init?(data:)`): this changes only how the file stores a shape,
never a coordinate, bit for bit.

# Format (version 1)

    byte 0      0xC7 (never a WKB byte-order mark, which is 0x00 or 0x01)
    byte 1      0x01 (version)
    byte 2      WKB geometry type of the original: 3 Polygon, 6 MultiPolygon
    varint      polygon count (1 for a Polygon)
    per polygon:
      varint    ring count
      per ring:
        varint  vertex count n
        byte    mode
                0  grid: 2n zigzag varints, the deltas of k = round(v * 1e7)
                   (lon, lat interleaved; the first from 0); v = k / 1e7
                1  raw: 2n little-endian float64
                2  grid with exceptions: varint e, then e pairs (varint index
                   into the 2n values, ascending; float64 raw value), then
                   the mode-0 stream; each listed value replaces its decoded one

Varints are unsigned LEB128; zigzag maps a signed delta to an unsigned one.
A value is on the grid when k / 1e7 has the same bit pattern as the
original (so -0.0 and NaN never are). More than a quarter of a ring off the
grid stores the ring raw.

# Guarantees

`encode` returns None for a blob it cannot encode exactly (not canonical
little-endian Polygon/MultiPolygon WKB); the caller keeps that blob as WKB.
Otherwise `to_wkb(encode(b)) == b`, byte for byte, which `encode` itself
checks before returning.

# Usage

    python3 scripts/geocoder_polygon_codec.py --input Geocoder.sqlite --output Geocoder.packed.sqlite

packs every polygon table of an existing (already trimmed) file, checks every
blob round-trips, and VACUUMs. `ship-trim-geocoder.py` packs the same way as
its last step and compares the app's statements with polygon blobs decoded.
"""

from __future__ import annotations

import argparse
import os
import sqlite3
import struct
import sys
import tempfile
from contextlib import closing
from pathlib import Path

MAGIC = 0xC7
VERSION = 1
GRID = 1e7
POLYGON_TABLES = {
    "country": "id",
    "admin1": "id",
    "fua": "efua_id",
    "urban_centre": "uc_id",
    "island": "osm_id",
}

MODE_GRID, MODE_RAW, MODE_EXCEPTIONS = 0, 1, 2


def _uvarint(value: int, out: bytearray) -> None:
    if value < 0:
        raise ValueError("negative varint")
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return


def _read_uvarint(blob: bytes, offset: int) -> tuple[int, int]:
    value = shift = 0
    while True:
        if offset >= len(blob) or shift > 63:
            raise ValueError("truncated or overlong varint")
        byte = blob[offset]
        offset += 1
        value |= (byte & 0x7F) << shift
        if not byte & 0x80:
            if value >= 1 << 64:
                raise ValueError("varint overflows 64 bits")
            return value, offset
        shift += 7


def _zigzag(value: int) -> int:
    return (value << 1) if value >= 0 else ((-value << 1) - 1)


def _unzigzag(value: int) -> int:
    return (value >> 1) if not value & 1 else -((value + 1) >> 1)


def _bits(value: float) -> bytes:
    return struct.pack("<d", value)


def parse_wkb(blob: bytes) -> tuple[int, list[list[tuple[float, ...]]]] | None:
    """(geometry type, [polygon][ring] flat (lon, lat, ...) tuples) of canonical
    little-endian Polygon/MultiPolygon WKB, or None."""
    try:
        if len(blob) < 5 or blob[0] != 1:
            return None
        geometry = struct.unpack_from("<I", blob, 1)[0]
        offset = 5

        def polygon_body() -> list[tuple[float, ...]]:
            nonlocal offset
            (rings,) = struct.unpack_from("<I", blob, offset)
            offset += 4
            if rings == 0:
                raise ValueError("no rings")
            result = []
            for _ in range(rings):
                (count,) = struct.unpack_from("<I", blob, offset)
                offset += 4
                if count == 0:
                    raise ValueError("empty ring")
                result.append(struct.unpack_from("<%dd" % (2 * count), blob, offset))
                offset += 16 * count
            return result

        if geometry == 3:
            polygons = [polygon_body()]
        elif geometry == 6:
            (count,) = struct.unpack_from("<I", blob, offset)
            offset += 4
            if count == 0:
                return None
            polygons = []
            for _ in range(count):
                if blob[offset] != 1 or struct.unpack_from("<I", blob, offset + 1)[0] != 3:
                    return None
                offset += 5
                polygons.append(polygon_body())
        else:
            return None
        if offset != len(blob):
            return None
        return geometry, polygons
    except (struct.error, IndexError, ValueError):
        return None


def write_wkb(geometry: int, polygons: list[list[tuple[float, ...]]]) -> bytes:
    out = bytearray()

    def polygon_body(rings: list[tuple[float, ...]]) -> None:
        out.extend(struct.pack("<I", len(rings)))
        for ring in rings:
            out.extend(struct.pack("<I", len(ring) // 2))
            out.extend(struct.pack("<%dd" % len(ring), *ring))

    out.extend(struct.pack("<BI", 1, geometry))
    if geometry == 3:
        polygon_body(polygons[0])
    else:
        out.extend(struct.pack("<I", len(polygons)))
        for rings in polygons:
            out.extend(struct.pack("<BI", 1, 3))
            polygon_body(rings)
    return bytes(out)


def _encode_ring(ring: tuple[float, ...], out: bytearray) -> None:
    _uvarint(len(ring) // 2, out)
    keys = []
    exceptions = []
    for index, value in enumerate(ring):
        key = round(value * GRID) if value == value and abs(value) < 1e8 else 0
        keys.append(key)
        if _bits(key / GRID) != _bits(value):
            exceptions.append(index)
    if len(exceptions) > len(ring) // 4:
        out.append(MODE_RAW)
        out.extend(struct.pack("<%dd" % len(ring), *ring))
        return
    if exceptions:
        out.append(MODE_EXCEPTIONS)
        _uvarint(len(exceptions), out)
        for index in exceptions:
            _uvarint(index, out)
            out.extend(_bits(ring[index]))
    else:
        out.append(MODE_GRID)
    previous_x = previous_y = 0
    for i in range(0, len(keys), 2):
        x, y = keys[i], keys[i + 1]
        _uvarint(_zigzag(x - previous_x), out)
        _uvarint(_zigzag(y - previous_y), out)
        previous_x, previous_y = x, y


def decode(blob: bytes) -> tuple[int, list[list[tuple[float, ...]]]]:
    """(geometry type, polygons) of a compact blob; raises ValueError."""
    if len(blob) < 3 or blob[0] != MAGIC or blob[1] != VERSION or blob[2] not in (3, 6):
        raise ValueError("not a compact polygon blob")
    geometry = blob[2]
    offset = 3
    polygon_count, offset = _read_uvarint(blob, offset)
    if polygon_count == 0 or (geometry == 3 and polygon_count != 1):
        raise ValueError("bad polygon count")
    polygons = []
    for _ in range(polygon_count):
        ring_count, offset = _read_uvarint(blob, offset)
        if ring_count == 0:
            raise ValueError("no rings")
        rings = []
        for _ in range(ring_count):
            vertices, offset = _read_uvarint(blob, offset)
            if vertices == 0 or offset >= len(blob):
                raise ValueError("empty or truncated ring")
            mode = blob[offset]
            offset += 1
            values = 2 * vertices
            if mode == MODE_RAW:
                if offset + 8 * values > len(blob):
                    raise ValueError("truncated raw ring")
                rings.append(struct.unpack_from("<%dd" % values, blob, offset))
                offset += 8 * values
                continue
            if mode not in (MODE_GRID, MODE_EXCEPTIONS):
                raise ValueError("unknown ring mode")
            replacements = {}
            if mode == MODE_EXCEPTIONS:
                count, offset = _read_uvarint(blob, offset)
                if count == 0:
                    raise ValueError("an exception ring without exceptions")
                last = -1
                for _ in range(count):
                    index, offset = _read_uvarint(blob, offset)
                    if index <= last or index >= values or offset + 8 > len(blob):
                        raise ValueError("bad exception")
                    replacements[index] = struct.unpack_from("<d", blob, offset)[0]
                    offset += 8
                    last = index
            ring = []
            keys = [0, 0]
            for index in range(values):
                delta, offset = _read_uvarint(blob, offset)
                keys[index & 1] += _unzigzag(delta)
                # The app accumulates in Int64 and refuses an overflow.
                if not -(1 << 63) <= keys[index & 1] < (1 << 63):
                    raise ValueError("grid key overflows 64 bits")
                ring.append(replacements.get(index, keys[index & 1] / GRID))
            rings.append(tuple(ring))
        polygons.append(rings)
    if offset != len(blob):
        raise ValueError("trailing bytes")
    return geometry, polygons


def encode(wkb: bytes) -> bytes | None:
    """The compact form of canonical WKB, or None to keep the WKB."""
    parsed = parse_wkb(wkb)
    if parsed is None:
        return None
    geometry, polygons = parsed
    out = bytearray((MAGIC, VERSION, geometry))
    _uvarint(len(polygons), out)
    for rings in polygons:
        _uvarint(len(rings), out)
        for ring in rings:
            _encode_ring(ring, out)
    compact = bytes(out)
    if to_wkb(compact) != wkb:
        raise AssertionError("compact polygon does not round-trip to its WKB")
    return compact if len(compact) < len(wkb) else None


def is_compact(blob: object) -> bool:
    return isinstance(blob, (bytes, bytearray)) and len(blob) >= 3 and blob[0] == MAGIC


def to_wkb(blob: bytes) -> bytes:
    """WKB for any polygon blob the geocoder holds: compact blobs are rebuilt
    byte for byte, anything else passes through."""
    if not is_compact(blob):
        return blob
    geometry, polygons = decode(blob)
    return write_wkb(geometry, polygons)


def pack_connection(db: sqlite3.Connection) -> dict[str, tuple[int, int, int]]:
    """Packs every polygon table of an open, writable geocoder in place.
    Returns per table (rows, compact rows, bytes saved). Commits."""
    stats = {}
    for table, key in POLYGON_TABLES.items():
        columns = {row[1] for row in db.execute(f"PRAGMA table_info({table})")}
        if "wkb" not in columns:
            continue
        rows = db.execute(f"SELECT {key}, wkb FROM {table}").fetchall()
        updates = []
        saved = 0
        for row_key, wkb in rows:
            if wkb is None or is_compact(wkb):
                continue
            compact = encode(bytes(wkb))
            if compact is not None:
                updates.append((compact, row_key))
                saved += len(wkb) - len(compact)
        db.executemany(f"UPDATE {table} SET wkb = ? WHERE {key} = ?", updates)
        stats[table] = (len(rows), len(updates), saved)
    db.commit()
    return stats


def check_round_trip(original: sqlite3.Connection, packed: sqlite3.Connection) -> int:
    """Rows whose packed blob does not rebuild the original WKB exactly."""
    failures = 0
    for table, key in POLYGON_TABLES.items():
        columns = {row[1] for row in original.execute(f"PRAGMA table_info({table})")}
        if "wkb" not in columns:
            continue
        before = dict(original.execute(f"SELECT {key}, wkb FROM {table}"))
        after = dict(packed.execute(f"SELECT {key}, wkb FROM {table}"))
        if before.keys() != after.keys():
            failures += 1
            continue
        for row_key, wkb in before.items():
            if wkb is None:
                failures += after[row_key] is not None
            elif to_wkb(bytes(after[row_key])) != bytes(wkb):
                failures += 1
    return failures


SIDECARS = ("-wal", "-shm", "-journal")


def _outstanding_journal(path: Path) -> Path | None:
    """A WAL with frames or a rollback journal beside `path`: committed or
    in-flight changes the file itself does not hold."""
    for suffix in ("-wal", "-journal"):
        sidecar = Path(f"{path}{suffix}")
        if sidecar.exists() and sidecar.stat().st_size > 0:
            return sidecar
    return None


def _names_same_file(a: Path, b: Path) -> bool:
    if os.path.normcase(str(a)).lower() == os.path.normcase(str(b)).lower():
        return True
    return a.exists() and b.exists() and os.path.samefile(a, b)


def refuse_unsafe_paths(source: Path, output: Path, flag: str = "--input") -> None:
    """Exits unless `source` and `output` (both resolved) are safe for an
    offline build that reads `source` and replaces `output`.

    These are offline tools: nothing may write either file while they run
    (a writer that commits meanwhile is not detected). Checked here: the
    source has no other hard link (its sidecars would sit under the other
    name); the output names neither the source nor one of its sidecars,
    under any alias; and neither file has a journal holding changes."""
    if not source.is_file():
        sys.exit(f"ERROR: {flag} not found: {source}")
    if source.stat().st_nlink > 1:
        sys.exit(f"ERROR: {flag} has other hard links; copy it to a file of its own first")
    if any(_names_same_file(output, Path(f"{source}{suffix}")) for suffix in ("",) + SIDECARS):
        sys.exit(f"ERROR: --output must differ from {flag} and its -wal, -shm and -journal files")
    # The source is read as its main file alone: changes still in a journal
    # would be left out. An old output's journal would be replayed over the
    # new file. A WAL can hold the only copy of committed changes, so never
    # delete one: open the database in sqlite3 and checkpoint it.
    for path in (source, output):
        journal = _outstanding_journal(path)
        if journal:
            sys.exit(f"ERROR: {journal} holds changes; checkpoint them into {path.name} first")
    if output.is_dir():
        sys.exit(f"ERROR: --output is a directory: {output}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--input", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    source, output = args.input.resolve(), args.output.resolve()
    refuse_unsafe_paths(source, output)
    # Built under a temporary name beside --output and moved into place only
    # once every blob round-trips; a failure leaves --output as it was.
    fd, name = tempfile.mkstemp(prefix=f".{output.name}.", suffix=".partial", dir=output.parent)
    os.close(fd)
    candidate = Path(name)
    candidate.unlink()
    try:
        # as_uri escapes characters SQLite would read as URI syntax ("#", "?").
        with closing(sqlite3.connect(source.as_uri() + "?mode=ro&immutable=1", uri=True)) as original:
            original.execute("VACUUM INTO ?", (str(candidate),))
            with closing(sqlite3.connect(candidate)) as packed:
                for table, (rows, compact, saved) in pack_connection(packed).items():
                    print(f"  {table:13s} rows={rows:6d} compact={compact:6d} saved={saved / 1048576:6.1f} MB")
                failures = check_round_trip(original, packed)
                if failures:
                    raise SystemExit(f"ERROR: {failures} blobs do not round-trip; nothing written")
                packed.execute("PRAGMA journal_mode=DELETE")
                packed.execute("VACUUM")
                if packed.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
                    raise SystemExit("ERROR: integrity_check failed; nothing written")
        os.replace(candidate, output)
    finally:
        for suffix in ("", "-journal", "-wal", "-shm"):
            Path(f"{candidate}{suffix}").unlink(missing_ok=True)
    print(f"{source.stat().st_size / 1048576:.1f} MB -> {output.stat().st_size / 1048576:.1f} MB: {output}")


if __name__ == "__main__":
    main()
