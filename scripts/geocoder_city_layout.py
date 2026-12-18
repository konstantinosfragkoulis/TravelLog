#!/usr/bin/env python3
"""
The bundled geocoder's compact city layout: one ordinary table in place of
`city`, `city_rtree` and `city_name_lc_idx`, with the same answers. Stdlib only.

# Layout

- `city_v2`, WITHOUT ROWID, clustered by (`cell`, `lon_e5`, `geoname_id`):
  the city's columns with its coordinates as integers on the 1e-5 grid every
  GeoNames city lies on (`lat = lat_e5 / 100000.0` exactly), `cell` its
  0.1-degree latitude band, `ord`, the city's position in the R*Tree it
  replaces, and `lat_low`/`lon_low`, which float32 that R*Tree held for the
  point (0: the largest float32 not above it; 1: one step lower, as older
  SQLite versions rounded). 0 and 1 take no record bytes.
- `city_v2_id`: `city_v2(geoname_id)`, for the by-name statements' id probes.
- `city_name(name_lc, geoname_id)`, WITHOUT ROWID: the lowercase name key.
- `city`, a view with the old table's columns, for tooling that reads
  every city (`build-place-names.py`). The app never reads it.

# Same rows, same order

The R*Tree held each point as float32 rounded outward and compared that
value with the query's doubles. The compact window statements (`window_sql`)
seek the 0.1-degree cells and longitude range around the window, a little
wider, then apply the R*Tree's own comparison through `rtree_min(x, low)`, a
deterministic SQL function the app and these scripts register on the
connection, which rebuilds the exact float32 the R*Tree stored. An R*Tree query
returns its rows in one fixed order (its depth-first leaf order, the order of
a full scan); `ord` records it, and the statements sort by it, so the
"first row read wins" tie-breaks in `GeocodeResolver.nearestCity`,
`StayAreaTable` and `AirportGround` pick the same city. `pack` refuses a
master where any of this does not hold, and `check_windows` compares the two
layouts' ordered rows for sampled windows.
"""

from __future__ import annotations

import math
import random
import re
import sqlite3
import struct
from pathlib import Path
from typing import Iterable

LAYOUT_KEY = "city_layout"
LAYOUT = "compact-v1"

GRID = 100_000          # coordinates are integers of 1e-5 degree
CELL = 10_000           # 0.1 degree of latitude
CELL_SHIFT = 9_000_000  # keeps (lat_e5 + shift) / CELL non-negative
MARGIN = 10             # e5 units: float32 rounding moves a value by at most 5

def _f32(value: float) -> float:
    return struct.unpack("<f", struct.pack("<f", value))[0]


def _f32_next_down(value: float) -> float:
    bits = struct.unpack("<I", struct.pack("<f", value))[0]
    if value > 0:
        bits -= 1
    elif value == 0:
        bits = 0x80000001
    else:
        bits += 1
    return struct.unpack("<f", struct.pack("<I", bits))[0]


def rtree_min(value, lowered):
    """`CityLayout.rtreeMin`: the largest float32 not above `value`, one step
    lower again when `lowered` is 1."""
    if value is None or lowered is None:
        return None
    value = float(value)
    rounded = _f32(value)
    if rounded > value:
        rounded = _f32_next_down(rounded)
    if lowered:
        rounded = _f32_next_down(rounded)
    return rounded


def register(conn: sqlite3.Connection) -> None:
    conn.create_function("rtree_min", 2, rtree_min, deterministic=True)


def is_compact(conn: sqlite3.Connection) -> bool:
    return conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'city_v2'").fetchone() is not None


SWIFT_LAYOUT = Path(__file__).resolve().parent.parent / "TravelLog" / "Services" / "Geography" / "CityLayout.swift"


def window_template() -> str:
    """`CityLayout.windowTemplate`, read from the Swift source as Swift reads
    its multi-line literal (the closing delimiter's indentation removed), so
    these scripts run the app's exact text."""
    source = SWIFT_LAYOUT.read_text(encoding="utf-8")
    match = re.search(r'static let windowTemplate = """\n(.*?)\n([ ]*)"""', source, flags=re.S)
    if not match:
        raise RuntimeError(f"CityLayout.windowTemplate not found in {SWIFT_LAYOUT}")
    indent = match.group(2)
    lines = match.group(1).split("\n")
    if "\\" in match.group(1) or any(line and not line.startswith(indent) for line in lines):
        raise RuntimeError("CityLayout.windowTemplate must be plain text indented past its closing delimiter")
    return "\n".join(line[len(indent):] for line in lines)


def window_sql(columns: str, half: str) -> str:
    """`CityLayout.windowSQL(columns:half:)`: the compact form of
    `SELECT <columns> FROM city_rtree JOIN city ... WHERE city_rtree.min_lat
    BETWEEN ?1 - <half> AND ?1 + <half> AND city_rtree.min_lon BETWEEN ?2 AND ?3`,
    the same rows in the same order. `columns` names `city_v2` columns (lat
    and lon as `lat_e5 / 100000.0`)."""
    return window_template().replace("{columns}", columns).replace("{half}", half)


LEGACY_WINDOW = """SELECT {columns}
FROM city_rtree JOIN city ON city.geoname_id = city_rtree.geoname_id
WHERE city_rtree.min_lat BETWEEN ?1 - {half} AND ?1 + {half}
  AND city_rtree.min_lon BETWEEN ?2 AND ?3"""

# The columns every window reader takes, in both layouts' spelling.
WINDOW_COLUMNS = (
    "city.geoname_id, city.name, city.iso_country, city.admin1_code, city.population, city.lat, city.lon",
    "city_v2.geoname_id, city_v2.name, city_v2.iso_country, city_v2.admin1_code, city_v2.population, "
    "city_v2.lat_e5 / 100000.0, city_v2.lon_e5 / 100000.0",
)


CITY_COLUMNS = {"geoname_id", "name", "name_lc", "iso_country", "admin1_code", "population", "lat", "lon"}


def pack(conn: sqlite3.Connection) -> dict[str, int]:
    """Replaces `city`, `city_rtree` and `city_name_lc_idx` with the compact
    layout and commits (run it on a copy). Raises when a city is off the
    1e-5 grid or its R*Tree minimum is not its point rounded down."""
    register(conn)
    tables = {row[0] for row in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    if not tables & {"city", "city_rtree"}:
        return {"cities": 0}
    columns = {row[1] for row in conn.execute("PRAGMA table_info(city)")}
    if columns != CITY_COLUMNS:
        # An unknown column would be silently left out of the compact table.
        raise ValueError(f"city has columns {sorted(columns)}, the compact layout keeps {sorted(CITY_COLUMNS)}")
    # `ord` is the R*Tree's scan order; the R*Tree-form windows return rows
    # in it only while the R*Tree drives their join (no ANALYZE statistics
    # may steer the plan to `city` first).
    plan = [row[3] for row in conn.execute(
        "EXPLAIN QUERY PLAN " + LEGACY_WINDOW.format(columns="city.geoname_id", half="0.05"), (44.3, 12.8, 13.0))]
    if not plan or not plan[0].startswith("SCAN city_rtree"):
        raise ValueError(f"the R*Tree window does not scan city_rtree first: {plan}")
    order = [row[0] for row in conn.execute("SELECT geoname_id FROM city_rtree")]
    position = {geoname_id: index for index, geoname_id in enumerate(order)}
    rows = conn.execute(
        "SELECT city.geoname_id, name, name_lc, iso_country, admin1_code, population, lat, lon, "
        "min_lat, min_lon FROM city JOIN city_rtree USING (geoname_id)").fetchall()
    total = conn.execute("SELECT COUNT(*) FROM city").fetchone()[0]
    if len(rows) != total or len(position) != total or len(order) != total:
        raise ValueError(f"city and city_rtree differ: {total} cities, {len(order)} boxes, {len(rows)} joined")
    packed = []
    for geoname_id, name, name_lc, iso, admin1, population, lat, lon, min_lat, min_lon in rows:
        lat_e5, lon_e5 = round(lat * GRID), round(lon * GRID)
        if lat_e5 / GRID != lat or lon_e5 / GRID != lon:
            raise ValueError(f"city {geoname_id} is off the 1e-5 grid")
        lows = []
        for value, stored in ((lat, min_lat), (lon, min_lon)):
            low = next((low for low in (0, 1) if rtree_min(value, low) == stored), None)
            if low is None:
                raise ValueError(f"city {geoname_id}'s R*Tree minimum {stored} is not {value} rounded down")
            # The windows search MARGIN e5 units wider than asked: rounding
            # may only ever lower a coordinate, by less than half of that.
            if not 0 <= value - stored < MARGIN / 2 / GRID:
                raise ValueError(f"city {geoname_id}: float32 rounding moves {value} too far")
            lows.append(low)
        packed.append(((lat_e5 + CELL_SHIFT) // CELL, lon_e5, geoname_id, lat_e5, position[geoname_id],
                       lows[0], lows[1], name, iso, admin1, population, name_lc))
    conn.executescript("""
        CREATE TABLE city_v2 (
            cell         INTEGER NOT NULL,
            lon_e5       INTEGER NOT NULL,
            geoname_id   INTEGER NOT NULL,
            lat_e5       INTEGER NOT NULL,
            ord          INTEGER NOT NULL,
            lat_low      INTEGER NOT NULL,
            lon_low      INTEGER NOT NULL,
            name         TEXT NOT NULL,
            iso_country  TEXT NOT NULL,
            admin1_code  TEXT,
            population   INTEGER NOT NULL,
            PRIMARY KEY (cell, lon_e5, geoname_id)
        ) WITHOUT ROWID;
        CREATE TABLE city_name (
            name_lc      TEXT NOT NULL,
            geoname_id   INTEGER NOT NULL,
            PRIMARY KEY (name_lc, geoname_id)
        ) WITHOUT ROWID;
    """)
    conn.executemany("INSERT INTO city_v2 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", (row[:11] for row in packed))
    conn.executemany("INSERT INTO city_name VALUES (?, ?)", ((row[11], row[2]) for row in packed))
    conn.executescript("""
        CREATE INDEX city_v2_id ON city_v2(geoname_id);
        DROP INDEX IF EXISTS city_name_lc_idx;
        DROP TABLE city_rtree;
        DROP TABLE city;
        CREATE VIEW city AS
            SELECT city_v2.geoname_id AS geoname_id, city_v2.name AS name, city_name.name_lc AS name_lc,
                   city_v2.iso_country AS iso_country, city_v2.admin1_code AS admin1_code,
                   city_v2.population AS population,
                   city_v2.lat_e5 / 100000.0 AS lat, city_v2.lon_e5 / 100000.0 AS lon
            FROM city_v2 JOIN city_name ON city_name.geoname_id = city_v2.geoname_id;
    """)
    conn.execute("INSERT OR REPLACE INTO build_meta(key, value) VALUES (?, ?)", (LAYOUT_KEY, LAYOUT))
    conn.commit()
    return {"cities": len(packed)}


def sample_windows(cities: list[tuple[float, float]], count: int, seed: int = 20261218) -> list[tuple]:
    """(lat, lon_min, lon_max, half) windows: jittered near cities, uniform,
    across the dateline and at both radii the app uses."""
    rng = random.Random(seed)
    windows = []
    for index in range(count):
        if index % 4 == 3:
            lat, lon = rng.uniform(-89.9, 89.9), rng.uniform(-180, 180)
        else:
            lat, lon = rng.choice(cities)
            lat += rng.uniform(-0.06, 0.06)
            lon += rng.uniform(-0.06, 0.06)
        half = 0.25 if index % 5 == 0 else 0.05
        width = half / max(abs(math.cos(math.radians(lat))), 0.01)
        low, high = lon - width, lon + width
        if index % 13 == 0:
            low, high = -180.0, min(high, 180.0)
        if index % 17 == 0:
            low, high = max(low, -180.0), 180.0
        windows.append((lat, low, high, half))
    return windows


def check_windows(master: sqlite3.Connection, packed: sqlite3.Connection,
                  windows: Iterable[tuple]) -> int:
    """Windows whose ordered rows differ between the R*Tree layout (`master`)
    and the compact one (`packed`); 0 when every one matches."""
    register(packed)
    legacy_columns, compact_columns = WINDOW_COLUMNS
    statements = {}
    failures = 0
    for lat, low, high, half in windows:
        key = repr(half)
        if key not in statements:
            statements[key] = (LEGACY_WINDOW.format(columns=legacy_columns, half=key),
                               window_sql(compact_columns, key))
        legacy, compact = statements[key]
        if master.execute(legacy, (lat, low, high)).fetchall() != packed.execute(compact, (lat, low, high)).fetchall():
            failures += 1
    return failures
