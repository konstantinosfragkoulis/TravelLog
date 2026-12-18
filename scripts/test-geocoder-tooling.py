#!/usr/bin/env python3
"""
Self-contained checks for the geocoder build tooling. Stdlib only:

    python3 scripts/test-geocoder-tooling.py

Covers:
- Full rebuilds publish atomically after validation; failed or interrupted
  builds preserve earlier output, and partial phases keep untouched layers.
- `decode_wkb_to_geojson` honors each MultiPolygon
  sub-geometry's OWN byte-order marker (synthetic mixed-endian fixture:
  a little-endian parent carrying one LE and one BE child).
- The write side stays uniform little-endian (`encode_wkb` round-trip) —
  the app's loadUnaligned parser reads only what this pipeline writes.
- The radius gate: the shipped GHS layers forward-project onto the
  source's 1 km Mollweide grid under MOLLWEIDE_R, and NOT under the
  authalic radius, which displaces metro boundaries.
- ship-trim's binding rules match the resolver SQL's parameters
  (checked before any file is written), the by-name lookup is compared with
  and without a country, and a failed or interrupted trim leaves no file at
  --output.
- The compact polygon codec restores every encodable WKB byte for byte
  (grid, off-grid exceptions, raw rings, signed zero, holes, MultiPolygon),
  keeps anything else as WKB, rejects malformed compact blobs, and
  ship-trim packs a fixture's polygon tables and verifies them decoded.
- supplement-islands refuses an --output that aliases the baseline
  and publishes its output atomically.
- Resolver dump comparisons reject ambiguous labels and mismatched probes.
- Cross-border metro names: a correction renames only the part's name and
  refuses a changed source, a wrong anchor or core, a part that holds its
  core or lies mostly abroad, and any unreviewed foreign-named part, leaving
  the layer untouched; the shipped database carries the pinned renames.
"""

import contextlib
from contextlib import closing
import hashlib
import importlib.util
import io
import json
import math
import os
import random
import re
import shutil
import sqlite3
import struct
import sys
import tempfile
from pathlib import Path

# The build script's filename has dashes — load it as a module by path.
_spec = importlib.util.spec_from_file_location(
    "build_geocoder_db", Path(__file__).parent / "build-geocoder-db.py"
)
bg = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(bg)


def _load_script(module_name: str, file_name: str):
    spec = importlib.util.spec_from_file_location(module_name, Path(__file__).parent / file_name)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


st = _load_script("ship_trim_geocoder", "ship-trim-geocoder.py")
cl = _load_script("geocoder_city_layout", "geocoder_city_layout.py")
si = _load_script("supplement_islands", "supplement-islands.py")
cg = _load_script("compare_geocoder_dumps", "compare-geocoder-dumps.py")
pn = _load_script("build_place_names", "build-place-names.py")
pc = _load_script("geocoder_polygon_codec", "geocoder_polygon_codec.py")


def _polygon_body(end: str, rings):
    parts = [struct.pack(end + "I", len(rings))]
    for ring in rings:
        parts.append(struct.pack(end + "I", len(ring)))
        for x, y in ring:
            parts.append(struct.pack(end + "dd", x, y))
    return b"".join(parts)


def test_mixed_endian_multipolygon():
    ring_a = [(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 0.0)]
    ring_b = [(10.0, 10.0), (11.0, 10.0), (11.0, 11.0), (10.0, 10.0)]

    # Little-endian parent header: MultiPolygon with 2 children.
    blob = struct.pack("<BII", 0x01, 6, 2)
    # Child 1: little-endian Polygon.
    blob += struct.pack("<BI", 0x01, 3) + _polygon_body("<", [ring_a])
    # Child 2: BIG-endian Polygon — the case the old decoder silently
    # misread by assuming the parent's order.
    blob += struct.pack(">BI", 0x00, 3) + _polygon_body(">", [ring_b])

    geom = bg.decode_wkb_to_geojson(blob)
    assert geom["type"] == "MultiPolygon", geom["type"]
    coords = geom["coordinates"]
    assert coords[0][0] == [list(p) for p in ring_a], coords[0][0]
    assert coords[1][0] == [list(p) for p in ring_b], coords[1][0]
    print("✓ mixed-endian MultiPolygon decodes correctly")


def test_encode_round_trip_uniform_le():
    geom = {
        "type": "MultiPolygon",
        "coordinates": [
            [[[0.0, 0.0], [1.0, 0.0], [1.0, 1.0], [0.0, 0.0]]],
            [[[5.0, 5.0], [6.0, 5.0], [6.0, 6.0], [5.0, 5.0]]],
        ],
    }
    wkb = bg.encode_wkb(geom)
    # Writer contract: parent AND every child marker are little-endian.
    assert wkb[0] == 0x01
    n = struct.unpack_from("<I", wkb, 5)[0]
    assert n == 2
    offset = 9
    for _ in range(n):
        assert wkb[offset] == 0x01, "child not little-endian"
        # Skip child: order byte + type + nrings, then rings.
        nrings = struct.unpack_from("<I", wkb, offset + 5)[0]
        offset += 9
        for _ in range(nrings):
            npts = struct.unpack_from("<I", wkb, offset)[0]
            offset += 4 + npts * 16
    decoded = bg.decode_wkb_to_geojson(wkb)
    assert decoded == geom, decoded
    print("✓ encode_wkb emits uniform little-endian and round-trips")


def test_antimeridian_bbox_and_segments():
    """
    a Fiji-like polygon crossing ±180° must NOT get a
    globe-spanning bbox/R*Tree entry. INVARIANT: for any query longitude,
    the feature is probed iff its true wrapped extent contains it.
    """
    # Synthetic Fiji: a MultiPolygon with parts on both sides of ±180.
    fiji = {
        "type": "MultiPolygon",
        "coordinates": [
            [[[179.2, -17.0], [180.0, -17.0], [180.0, -18.0],
              [179.2, -18.0], [179.2, -17.0]]],
            [[[-179.8, -16.5], [-179.1, -16.5], [-179.1, -17.5],
              [-179.8, -17.5], [-179.8, -16.5]]],
        ],
    }
    min_lat, max_lat, min_lon, max_lon = bg.geometry_bbox(fiji)
    # First-vertex frame (anchor 179.2): the west-of-dateline part unwraps
    # to 180.2..180.9 — a ~1.7°-wide box, not 360°.
    assert abs(min_lon - 179.2) < 1e-9, min_lon
    assert abs(max_lon - 180.9) < 1e-9, max_lon
    assert max_lon - min_lon < 2.0, "bbox spans the globe"

    segments = bg.rtree_lon_segments(min_lon, max_lon)
    assert len(segments) == 2, segments
    for seg_min, seg_max in segments:
        assert -180.0 <= seg_min <= seg_max <= 180.0, segments
        assert seg_max - seg_min < 360.0, "segment spans the globe"

    def probed(lon):
        return any(seg_min <= lon <= seg_max for seg_min, seg_max in segments)

    assert probed(179.5), "east-of-dateline interior must be probed"
    assert probed(-179.5), "west-of-dateline interior must be probed"
    assert not probed(23.7), "a Greek-longitude probe must never fetch Fiji"
    assert not probed(0.0) and not probed(-90.0) and not probed(90.0)

    # Westward unwrap (anchor just west of the dateline): frame-space
    # min_lon < -180 exercises the other split branch.
    chukotka_ring = {
        "type": "Polygon",
        "coordinates": [
            [[-179.5, 65.0], [178.5, 65.0], [178.5, 67.0],
             [-179.5, 67.0], [-179.5, 65.0]]
        ],
    }
    _, _, w_min, w_max = bg.geometry_bbox(chukotka_ring)
    assert w_min < -180.0 < w_max <= 180.0, (w_min, w_max)
    w_segments = bg.rtree_lon_segments(w_min, w_max)
    assert len(w_segments) == 2, w_segments
    w_probed = lambda lon: any(a <= lon <= b for a, b in w_segments)
    assert w_probed(179.0) and w_probed(-179.9) and not w_probed(23.7)

    # Non-crossing geometries stay BIT-identical to the old behavior
    # (single segment, raw min/max) — the entire existing dataset.
    greece = {
        "type": "Polygon",
        "coordinates": [
            [[19.3, 39.6], [26.6, 39.6], [26.6, 35.0], [19.3, 35.0], [19.3, 39.6]]
        ],
    }
    _, _, g_min, g_max = bg.geometry_bbox(greece)
    assert g_min == 19.3 and g_max == 26.6, (g_min, g_max)
    assert bg.rtree_lon_segments(g_min, g_max) == [(19.3, 26.6)]
    print("✓ antimeridian polygons get tight split R*Tree segments")


def test_antimeridian_rtree_end_to_end():
    """
    The invariant against a REAL SQLite R*Tree: split rows are fetched by
    probes inside the wrapped extent and never by far-away longitudes.
    """
    import sqlite3

    fiji = {
        "type": "MultiPolygon",
        "coordinates": [
            [[[179.2, -17.0], [180.0, -17.0], [180.0, -18.0],
              [179.2, -18.0], [179.2, -17.0]]],
            [[[-179.8, -16.5], [-179.1, -16.5], [-179.1, -17.5],
              [-179.8, -17.5], [-179.8, -16.5]]],
        ],
    }
    min_lat, max_lat, min_lon, max_lon = bg.geometry_bbox(fiji)

    conn = sqlite3.connect(":memory:")
    conn.execute(
        "CREATE VIRTUAL TABLE t_rtree USING rtree"
        "(id, min_lat, max_lat, min_lon, max_lon)"
    )
    # The build scripts' twin-row shape: distinct rowids per segment.
    for i, (seg_min, seg_max) in enumerate(bg.rtree_lon_segments(min_lon, max_lon)):
        conn.execute(
            "INSERT INTO t_rtree VALUES (?,?,?,?,?)",
            (1 if i == 0 else bg.OSM_DATELINE_OFF + 1,
             min_lat, max_lat, seg_min, seg_max),
        )

    def hits(lat, lon):
        return conn.execute(
            "SELECT COUNT(*) FROM t_rtree "
            "WHERE min_lat <= ?1 AND max_lat >= ?1 "
            "AND min_lon <= ?2 AND max_lon >= ?2",
            (lat, lon),
        ).fetchone()[0]

    assert hits(-17.5, 179.5) == 1, "east side must hit exactly one row"
    assert hits(-17.0, -179.5) == 1, "west side must hit exactly one row"
    assert hits(37.9, 23.7) == 0, "Athens must never fetch Fiji"
    assert hits(-17.5, 0.0) == 0
    conn.close()
    print("✓ split R*Tree rows satisfy the probe-iff-overlap invariant")


def _mollweide_forward(lon_deg: float, lat_deg: float, radius: float):
    """Forward Mollweide (Snyder p. 251), Newton for theta. Test-only twin of
    the build script's inverse — an independent formula, so agreement between
    the two is evidence, not tautology."""
    import math
    phi = math.radians(lat_deg)
    lam = math.radians(lon_deg)
    theta = phi
    for _ in range(50):
        f = 2 * theta + math.sin(2 * theta) - math.pi * math.sin(phi)
        d = 2 + 2 * math.cos(2 * theta)
        if abs(d) < 1e-12:
            break
        theta -= f / d
        if abs(f) < 1e-14:
            break
    x = 2 * math.sqrt(2) * radius * lam * math.cos(theta) / math.pi
    y = math.sqrt(2) * radius * math.sin(theta)
    return x, y


def _grid_fraction(db_path: Path, table: str, radius: float, sample: int = 300) -> float:
    """Fraction of sampled polygon vertices that forward-project to within
    1 m of the source's 1 km Mollweide grid under `radius`."""
    import random
    import sqlite3
    conn = sqlite3.connect(db_path)
    rows = conn.execute(f"SELECT wkb FROM {table}").fetchall()
    conn.close()
    random.seed(20260903)
    total = on_grid = 0
    for (wkb,) in random.sample(rows, min(sample, len(rows))):
        geom = bg.decode_wkb_to_geojson(wkb)
        polys = geom["coordinates"] if geom["type"] == "MultiPolygon" else [geom["coordinates"]]
        for poly in polys:
            for ring in poly:
                for lon, lat in ring[:50]:
                    x, y = _mollweide_forward(lon, lat, radius)
                    residual = max(abs(x - round(x / 1000.0) * 1000.0),
                                   abs(y - round(y / 1000.0) * 1000.0))
                    total += 1
                    on_grid += residual < 1.0
    return on_grid / total if total else 0.0


def test_shipped_projected_layers_sit_on_the_source_grid():
    """The radius gate. GHS-UCDB and GHS-FUA are 1 km grid products in
    World Mollweide, so every shipped vertex must forward-project back onto
    exact 1000 m multiples under MOLLWEIDE_R. The authalic radius the script
    used until 2026-08-03 displaced every boundary by ~5 km (Athens: 5.02 km
    north, 3.13 km east) and puts NO vertex on the grid, which is what this
    check turns into a hard failure. FUA carries ~2.6 % deliberate off-grid
    vertices (great-circle subdivision points), hence its lower bar."""
    assert bg.MOLLWEIDE_R == 6378137.0, "ESRI:54009 sphere is the WGS84 semi-major axis"
    db_path = Path(__file__).resolve().parents[1] / "TravelLog" / "Resources" / "Geocoder.sqlite"
    if not db_path.exists():
        print("⚠ shipped Geocoder.sqlite not present — grid gate skipped")
        return
    uc_ok = _grid_fraction(db_path, "urban_centre", bg.MOLLWEIDE_R)
    fua_ok = _grid_fraction(db_path, "fua", bg.MOLLWEIDE_R)
    uc_bad = _grid_fraction(db_path, "urban_centre", 6371007.181)
    assert uc_ok >= 0.99, f"urban_centre only {uc_ok:.1%} on the 1 km grid — wrong radius or transform"
    assert fua_ok >= 0.95, f"fua only {fua_ok:.1%} on the 1 km grid — wrong radius or transform"
    assert uc_bad < 0.01, f"the authalic radius must NOT fit ({uc_bad:.1%}); the gate would be vacuous"
    print(f"✓ shipped urban_centre {uc_ok:.1%} / fua {fua_ok:.1%} of vertices on the 1 km Mollweide grid "
          f"under R={bg.MOLLWEIDE_R:.0f}; authalic radius fits {uc_bad:.1%}")


# ---------------------------------------------------------------------------
# Shared helpers for the script-lifecycle checks


@contextlib.contextmanager
def _patched(owner, name, value):
    original = getattr(owner, name)
    setattr(owner, name, value)
    try:
        yield
    finally:
        setattr(owner, name, original)


@contextlib.contextmanager
def _argv(*args):
    with _patched(sys, "argv", ["script", *map(str, args)]):
        yield


def _sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _names(directory: Path) -> set:
    return {p.name for p in directory.iterdir()}


def _expect_exit(fn):
    try:
        fn()
    except SystemExit as exit:
        assert exit.code not in (None, 0), f"exited with {exit.code!r}"
        return
    raise AssertionError("expected a non-zero SystemExit")


def _expect_raise(fn, kind):
    try:
        fn()
    except kind:
        return
    raise AssertionError(f"expected {kind.__name__}")


def _write_db(path: Path, script: str, rows=()):
    conn = sqlite3.connect(path)
    conn.executescript(script)
    for sql, params in rows:
        conn.execute(sql, params)
    conn.commit()
    conn.close()


# ---------------------------------------------------------------------------
# ship-trim-geocoder.py


def test_trim_binding_rules_match_resolver_sql():
    """Every rule's declared and emitted parameter count equals the highest
    ?N of the statement GeocodeResolver.swift prepares. The two-parameter
    stmtCityByName rule that met a three-parameter query fails here."""
    statements = st.resolver_statements()
    st.check_signatures(statements)
    for name, forms in statements.items():
        _, declared = st.STATEMENT_BINDINGS[name]
        for sql in forms:
            assert st.parameter_count(name, sql) == declared, name
        for label, params in st.emitted_params(name):
            assert len(params) == declared, label
    # The city statements have an R*Tree form and a compact one.
    for name in ("stmtCity", "stmtCityByName", "stmtCityHomonyms"):
        legacy, compact = statements[name]
        assert "city_v2" not in legacy and "city_v2" in compact, name
    shapes = dict(st.emitted_params("stmtCityByName"))
    assert shapes["stmtCityByName"][2] is None, "the no-country shape leaves ?3 NULL"
    assert shapes["stmtCityByName[iso]"][2] == "GR", "the scoped shape binds the ISO"

    for side in (0, 1):
        drifted = dict(statements)
        forms = list(statements["stmtCityByName"])
        forms[side] = forms[side].replace("LIMIT 1", "AND ?5 IS NULL LIMIT 1")
        drifted["stmtCityByName"] = tuple(forms)
        _expect_exit(lambda: st.check_signatures(drifted))
    _expect_exit(lambda: st.parameter_count("bare", "SELECT 1 WHERE a = ?"))
    _expect_exit(lambda: st.parameter_count("named", "SELECT 1 WHERE a = :name"))

    # The alias shapes find a city by its PlaceNames id alone and with its name.
    shapes = dict(st.lookup_params(st.CITY_NAME, "US", "TX", "paris", 1000))
    assert shapes["[alias]"][:2] == ("\x01", "\x01") and "1000" in shapes["[alias]"][3]
    assert shapes["[alias,iso]"][2] == "US" and shapes["[name+alias]"][0] == "paris"
    homonyms = dict(st.lookup_params(st.CITY_HOMONYMS, "US", "TX", "paris", 1000))
    assert set(homonyms) == {"", "[alias]", "[name+alias]"}

    # A second compact form, or a prepare the reader cannot parse, would
    # leave a statement unverified: both are refused.
    source = st.RESOLVER.read_text(encoding="utf-8")
    marker = 'prepare(&stmtCityHomonyms, sql: CityLayout'
    compact = re.search(r'prepare\(&stmtCityByName,\s*sql:\s*"""\n.*?city_v2.*?"""\)', source, flags=re.S)
    assert compact, "no compact stmtCityByName literal"
    original = st.RESOLVER
    try:
        with tempfile.TemporaryDirectory() as tmp:
            for mutated in (source.replace(compact.group(0), compact.group(0) + "\n" + compact.group(0)),
                            source + '\nprepare(&stmtCity, sql: someBuiltSQL)\n'):
                assert mutated != source
                st.RESOLVER = Path(tmp) / "GeocodeResolver.swift"
                st.RESOLVER.write_text(mutated, encoding="utf-8")
                _expect_exit(st.resolver_statements)
    finally:
        st.RESOLVER = original
    print("✓ trim binding rules match the resolver SQL; drift is refused")


def test_trim_city_by_name_shapes_run_the_real_query():
    """The extracted stmtCityByName runs with the bindings the verifier
    emits: homonyms in two countries, no country, the matching country, a
    foreign country, and a plain name whose folded probe differs."""
    sql = st.resolver_statements()["stmtCityByName"][0]
    db = sqlite3.connect(":memory:")
    db.executescript("""
        CREATE TABLE city (geoname_id INTEGER PRIMARY KEY, name TEXT, name_lc TEXT,
                           iso_country TEXT, lat REAL, lon REAL, population INTEGER);
        INSERT INTO city VALUES (1, 'Paris', 'paris', 'FR', 48.82042, 2.31067, 2100000);
        INSERT INTO city VALUES (2, 'Paris', 'paris', 'US', 33.66, -95.55, 25000);
        INSERT INTO city VALUES (3, 'Bellinzona', 'bellinzona', 'CH', 46.19611, 9.00725, 400000);
    """)

    def run(params):
        row = db.execute(sql, params).fetchone()
        return row[1] if row else None

    shapes = dict(st.lookup_params(st.CITY_NAME, "US", "TX", "paris"))
    assert run(shapes[""]) == "FR", "no country: most populous homonym"
    assert run(shapes["[iso]"]) == "US", "scoped: the city's own country"
    foreign = shapes["[iso]"][:2] + ("DE", "[]")
    assert run(foreign) is None, "a foreign country must not fall back to another"
    folded = dict(st.lookup_params(st.CITY_NAME, "CH", "TI", "bellinzóna"))
    assert folded[""][:2] == ("bellinzóna", "bellinzona"), folded
    assert run(folded[""]) == "CH" and run(folded["[iso]"]) == "CH"
    db.close()
    print("✓ stmtCityByName is compared with and without a country")


def _tiny_master(directory: Path) -> Path:
    master = directory / "master.sqlite"
    _write_db(master, "CREATE TABLE build_meta (key TEXT PRIMARY KEY, value TEXT);",
              [("INSERT INTO build_meta VALUES (?, ?)", ("built", "test"))])
    os.chmod(master, 0o444)
    return master


def test_trim_failed_run_leaves_no_output():
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        master = _tiny_master(directory)
        master_sha = _sha(master)
        output = directory / "ship.sqlite"

        def run():
            with _argv("--master", master, "--output", output, "--points", 10):
                st.main()

        def stale():
            output.write_bytes(b"an earlier candidate")

        def boom(*_args, **_kwargs):
            raise RuntimeError("injected")

        def interrupt(*_args, **_kwargs):
            raise KeyboardInterrupt

        verified = (st, "verify", lambda *a, **k: 0)
        failures = [
            ("verify raises", [(st, "verify", boom)], RuntimeError),
            ("verify interrupted", [(st, "verify", interrupt)], KeyboardInterrupt),
            ("verify mismatches", [(st, "verify", lambda *a, **k: 1)], SystemExit),
            ("trim raises", [(st, "trim", boom)], RuntimeError),
            ("replace fails", [verified, (st.os, "replace", boom)], RuntimeError),
        ]
        for label, patches, kind in failures:
            stale()
            with contextlib.ExitStack() as stack:
                for owner, name, value in patches:
                    stack.enter_context(_patched(owner, name, value))
                _expect_raise(run, kind)
            assert not output.exists(), f"{label}: --output survived a failed run"
            assert _names(directory) == {"master.sqlite"}, f"{label}: {_names(directory)}"
            assert _sha(master) == master_sha, label

        # The master changing under the run is caught after verification.
        stale()
        hashes = iter([master_sha, "changed"])
        with _patched(st, "verify", lambda *a, **k: 0), \
                _patched(st, "sha256_of", lambda _path: next(hashes)):
            _expect_raise(run, SystemExit)
        assert _names(directory) == {"master.sqlite"}, "master drift"

        # SQL drift is refused before a candidate exists.
        swift = directory / "GeocodeResolver.swift"
        swift.write_text(st.RESOLVER.read_text(encoding="utf-8").replace(
            "name_lc IN (?1, ?2)", "name_lc IN (?1, ?2, ?5)", 1))
        stale()
        created = []
        real_mkstemp = st.tempfile.mkstemp
        with _patched(st, "RESOLVER", swift), \
                _patched(st.tempfile, "mkstemp",
                         lambda *a, **k: created.append(1) or real_mkstemp(*a, **k)):
            _expect_raise(run, SystemExit)
        assert not created, "a candidate was created before the signature check"
        assert _names(directory) == {"master.sqlite", "GeocodeResolver.swift"}
        assert _sha(master) == master_sha
    print("✓ a failed or interrupted trim leaves no --output and no temp files")


def test_trim_success_replaces_output_atomically():
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        master = _tiny_master(directory)
        master_sha = _sha(master)
        output = directory / "ship.sqlite"
        output.write_bytes(b"an earlier candidate")
        with _patched(st, "verify", lambda *a, **k: 0), \
                _argv("--master", master, "--output", output, "--points", 10):
            st.main()
        assert _names(directory) == {"master.sqlite", "ship.sqlite"}
        conn = sqlite3.connect(output)
        marker = conn.execute(
            "SELECT value FROM build_meta WHERE key = ?", (st.TRIM_MARKER,)).fetchone()
        licence = conn.execute(
            "SELECT value FROM build_meta WHERE key = ?", (st.LICENCE_KEY,)).fetchone()
        conn.close()
        assert marker == (f"master_sha256={master_sha}",), marker
        assert licence == (st.LICENCE,), licence
        assert "https://opendatacommons.org/licenses/odbl/1-0/" in st.LICENCE
        assert _sha(master) == master_sha
    print("✓ a verified trim replaces --output and leaves the master untouched")


def test_trim_refuses_master_aliases():
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        master = _tiny_master(directory)
        master_sha = _sha(master)
        (directory / "hard.sqlite").hardlink_to(master)
        (directory / "soft.sqlite").symlink_to(master)
        for alias in (master, directory / "." / "master.sqlite",
                      directory / "hard.sqlite", directory / "soft.sqlite"):
            with _argv("--master", master, "--output", alias):
                _expect_exit(st.main)
            assert master.exists() and _sha(master) == master_sha, alias
    print("✓ ship-trim refuses an --output that aliases the master")


# ---------------------------------------------------------------------------
# supplement-islands.py

_ISLAND_SCHEMA = """
    CREATE TABLE island (osm_id INTEGER PRIMARY KEY, name TEXT NOT NULL,
                         name_en TEXT, wikidata TEXT, wkb BLOB NOT NULL);
    CREATE VIRTUAL TABLE island_rtree USING rtree(osm_id, min_lat, max_lat, min_lon, max_lon);
"""


def _supplement_fixture(directory: Path):
    baseline = directory / "base.sqlite"
    _write_db(baseline, _ISLAND_SCHEMA)
    candidates = directory / "relations.geojson"
    square = [[25.1, 37.0], [25.3, 37.0], [25.3, 37.2], [25.1, 37.2], [25.1, 37.0]]
    candidates.write_text(json.dumps({"type": "FeatureCollection", "features": [{
        "type": "Feature",
        "properties": {"@type": "relation", "@id": 452381, "name": "Samos", "wikidata": "Q156882"},
        "geometry": {"type": "Polygon", "coordinates": [square]},
    }]}))
    relations = directory / "rel.csv"
    relations.write_text("osm_rel\n452381\n")
    ways = directory / "ways.csv"
    ways.write_text("osm_way\n")
    return baseline, candidates, relations, ways


def _run_supplement(baseline, output, candidates, relations, ways):
    with _argv("--baseline", baseline, "--output", output, "--candidates", candidates,
               "--wikidata-relations", relations, "--wikidata-ways", ways, "--variant", "B"):
        si.main()


def test_supplement_refuses_baseline_aliases():
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        baseline, candidates, relations, ways = _supplement_fixture(directory)
        baseline_sha = _sha(baseline)
        (directory / "hard.sqlite").hardlink_to(baseline)
        (directory / "soft.sqlite").symlink_to(baseline)
        (directory / "linked").symlink_to(directory, target_is_directory=True)
        aliases = [baseline, directory / "." / "base.sqlite", directory / "hard.sqlite",
                   directory / "soft.sqlite", directory / "linked" / "base.sqlite"]
        upper = directory / "BASE.sqlite"
        if upper.exists():  # case-insensitive volume
            aliases.append(upper)
        before = _names(directory)
        for alias in aliases:
            _expect_exit(lambda: _run_supplement(baseline, alias, candidates, relations, ways))
            assert baseline.exists() and _sha(baseline) == baseline_sha, alias
            assert _names(directory) == before, alias
    print("✓ supplement-islands refuses an --output that aliases the baseline")


def test_supplement_success_publishes_complete_output():
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        baseline, candidates, relations, ways = _supplement_fixture(directory)
        baseline_sha = _sha(baseline)
        output = directory / "base.F.sqlite"
        output.write_bytes(b"an earlier output")
        before = _names(directory)
        _run_supplement(baseline, output, candidates, relations, ways)
        assert _names(directory) == before, _names(directory)
        assert _sha(baseline) == baseline_sha
        conn = sqlite3.connect(output)
        assert conn.execute("PRAGMA journal_mode").fetchone()[0] == "delete"
        assert conn.execute("SELECT name FROM island").fetchall() == [("Samos",)]
        rtree = conn.execute("SELECT osm_id FROM island_rtree").fetchall()
        assert rtree == [(si.REL_OFF + 452381,)], rtree
        marker = conn.execute(
            "SELECT value FROM build_meta WHERE key = 'island_supplement_applied'").fetchone()
        assert marker == ("variant=B, rows=1",), marker
        conn.close()

        trimmed = directory / "trimmed.sqlite"
        _write_db(trimmed, _ISLAND_SCHEMA + "CREATE TABLE build_meta (key TEXT PRIMARY KEY, value TEXT);",
                  [("INSERT INTO build_meta VALUES (?, ?)", ("ship_trim_applied", "x"))])
        _expect_exit(lambda: _run_supplement(trimmed, directory / "t.F.sqlite",
                                             candidates, relations, ways))
        assert not (directory / "t.F.sqlite").exists()
    print("✓ supplement-islands publishes a finalized output and refuses a trimmed baseline")


def test_supplement_failure_keeps_inputs_and_earlier_output():
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        baseline, candidates, relations, ways = _supplement_fixture(directory)
        baseline_sha = _sha(baseline)
        output = directory / "base.F.sqlite"
        output.write_bytes(b"an earlier output")
        earlier_sha = _sha(output)
        before = _names(directory)
        real_finalize = si._finalize

        def boom(*_args, **_kwargs):
            raise RuntimeError("injected")

        def interrupt(*_args, **_kwargs):
            raise KeyboardInterrupt

        def after_vacuum(conn):
            real_finalize(conn)
            raise RuntimeError("injected after VACUUM")

        failures = [
            ("after inserts", si, "_finalize", boom, RuntimeError),
            ("interrupted after inserts", si, "_finalize", interrupt, KeyboardInterrupt),
            ("after finalization", si, "_finalize", after_vacuum, RuntimeError),
            ("journal mode not delete", si, "_finalize", lambda conn: "wal", RuntimeError),
            ("replace fails", si.os, "replace", boom, RuntimeError),
        ]
        for label, owner, name, value, kind in failures:
            with _patched(owner, name, value):
                _expect_raise(lambda: _run_supplement(baseline, output, candidates, relations, ways),
                              kind)
            assert _names(directory) == before, f"{label}: {_names(directory)}"
            assert _sha(baseline) == baseline_sha, label
            assert _sha(output) == earlier_sha, label

        candidates.write_text("{ not json")
        _expect_raise(lambda: _run_supplement(baseline, output, candidates, relations, ways),
                      json.JSONDecodeError)
        assert _names(directory) == before and _sha(output) == earlier_sha
    print("✓ a failed supplement keeps the baseline and an earlier output, and leaves no temp files")


@contextlib.contextmanager
def _synthetic_build_phases():
    """Exercise publication through the real CLI without downloads."""
    def layer(conn, *_args, **_kwargs):
        conn.executescript("CREATE TABLE replacement (value TEXT);"
                           "INSERT INTO replacement VALUES ('new');")

    with contextlib.ExitStack() as stack:
        for name in ("phase_geonames", "phase_admin1_codes", "phase_admin1_polygons",
                     "phase_country_layer", "phase_ghs_fua", "phase_osm_places", "phase_ghs_ucdb"):
            stack.enter_context(_patched(bg, name, layer if name == "phase_geonames"
                                         else lambda *_args, **_kwargs: None))
        yield


def _run_build(output, phase="all"):
    with _argv("--phase", phase, "--output", output):
        bg.main()


def test_full_build_success_replaces_output_atomically():
    with tempfile.TemporaryDirectory() as tmp, _synthetic_build_phases():
        directory = Path(tmp)
        output = directory / "out.sqlite"
        _write_db(output, "CREATE TABLE original (value TEXT);")
        before = _names(directory)
        _run_build(output)
        assert _names(directory) == before
        with sqlite3.connect(output) as conn:
            assert conn.execute("SELECT * FROM replacement").fetchall() == [("new",)]
            assert not conn.execute("SELECT name FROM sqlite_master WHERE name='original'").fetchall()
            assert conn.execute("SELECT value FROM build_meta WHERE key = 'licence'"
                                ).fetchall() == [(st.LICENCE,)], "master carries the ODbL notice"
            assert conn.execute("PRAGMA journal_mode").fetchone()[0] == "delete"
            assert conn.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
    print("✓ full build publishes only its finalized replacement")


def test_full_build_failure_keeps_earlier_output():
    with tempfile.TemporaryDirectory() as tmp, _synthetic_build_phases():
        directory = Path(tmp)
        output = directory / "out.sqlite"
        _write_db(output, "CREATE TABLE original (value TEXT); INSERT INTO original VALUES ('old');")
        earlier_sha, before = _sha(output), _names(directory)
        real_layer, real_finalize, real_open = bg.phase_geonames, bg._finalize_db, bg._open_db

        def after_inserts(conn):
            real_layer(conn)
            raise RuntimeError("injected after inserts")

        def interrupt(conn):
            real_layer(conn)
            raise KeyboardInterrupt

        def after_finalize(conn):
            real_finalize(conn)
            raise RuntimeError("injected after finalization")

        def boom(*_args, **_kwargs):
            raise RuntimeError("injected publication failure")

        class InvalidIntegrityConnection:
            def __init__(self, conn):
                self.conn = conn

            def execute(self, sql, *args):
                if sql == "PRAGMA integrity_check":
                    return self.conn.execute("SELECT 'injected corruption'")
                return self.conn.execute(sql, *args)

            def __getattr__(self, name):
                return getattr(self.conn, name)

        failures = [
            ("after inserts", bg, "phase_geonames", after_inserts, RuntimeError),
            ("interrupted", bg, "phase_geonames", interrupt, KeyboardInterrupt),
            ("after finalization", bg, "_finalize_db", after_finalize, RuntimeError),
            ("journal mode not delete", bg, "_finalize_db", lambda conn: conn.commit(), RuntimeError),
            ("integrity check", bg, "_open_db", lambda path: InvalidIntegrityConnection(real_open(path)), RuntimeError),
            ("replace fails", bg.os, "replace", boom, RuntimeError),
        ]
        for label, owner, name, value, kind in failures:
            with _patched(owner, name, value):
                _expect_raise(lambda: _run_build(output), kind)
            assert _sha(output) == earlier_sha, label
            assert _names(directory) == before, f"{label}: {_names(directory)}"
    print("✓ failed or interrupted full builds preserve earlier bytes and leave no staging files")


def test_partial_build_keeps_other_layers():
    with tempfile.TemporaryDirectory() as tmp, _synthetic_build_phases():
        directory = Path(tmp)
        output = directory / "out.sqlite"
        _write_db(output, "CREATE TABLE original (value TEXT); INSERT INTO original VALUES ('old');")
        before = _names(directory)
        _run_build(output, phase="1b")
        assert _names(directory) == before, _names(directory)
        with sqlite3.connect(output) as conn:
            assert conn.execute("SELECT * FROM original").fetchall() == [("old",)]
            assert conn.execute("SELECT * FROM replacement").fetchall() == [("new",)]
            assert conn.execute("PRAGMA journal_mode").fetchone()[0] == "delete"
    print("✓ partial builds keep untouched layers in the requested database")


def test_comparison_rejects_ambiguous_probes():
    with tempfile.TemporaryDirectory() as tmp:
        baseline, candidate = Path(tmp) / "baseline.tsv", Path(tmp) / "candidate.tsv"
        row = ["probe:1", "37.7", "26.8", "GR", "Greece", "", "", "", "", "Samos"]
        good = "\t".join(row) + "\n"
        baseline.write_text(good)
        lost = "\t".join(row[:-1] + [""]) + "\n"
        cases = [
            (lost + good, "duplicate label"),  # Earlier regression must not be overwritten.
            ("\t".join(row[:-1]) + "\n", "expected a label"),
            ("\t".join([""] + row[1:]) + "\n", "expected a label"),
            (good.replace("37.7", "bad"), "invalid coordinates"),
            (good.replace("37.7", "nan"), "coordinates out of range"),
            (good.replace("26.8", "181"), "coordinates out of range"),
            (good.replace("probe:1", "probe:2"), "label sets differ"),
            (good.replace("37.7", "37.8"), "coordinates differ"),
        ]
        for contents, message in cases:
            candidate.write_text(contents)
            for first, second in ((baseline, candidate), (candidate, baseline)):
                out, err = io.StringIO(), io.StringIO()
                with _argv(first, second), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                    _expect_exit(cg.main)
                assert not out.getvalue(), out.getvalue()
                assert message in err.getvalue(), err.getvalue()
    print("✓ dump comparison rejects duplicates, malformed rows and mismatched probes")


# ---------------------------------------------------------------------------
# Cross-border metro names (fua-name-corrections.json)

# The build gate on the shipped country layer: at most this many GeoNames
# cities may resolve to another country than their own, each one reviewed
# by id in country-layer-overrides.json.
COUNTRY_AUDIT_MAX_MISMATCHES = 40

# Every part the shipped manifest renames, with its source country (ids only:
# the repository carries no place names; the build derives them).
PINNED_FUA_RENAMES = {
    44: "DE", 105: "MO", 142: "KP", 181: "UY", 347: "VE", 455: "OM", 614: "RW",
    1002: "KP", 1561: "AR", 1996: "CA", 2188: "RO", 2204: "US", 2227: "DE",
    2493: "BR", 2524: "MY", 2808: "BF", 2980: "BR", 3090: "CM", 3291: "BR",
    3432: "ZM", 3487: "CM", 3637: "MA", 3950: "GH", 4132: "MA", 4293: "FR",
    4576: "US", 4835: "CN", 5059: "US", 5526: "TR", 6284: "EG", 6980: "CN",
    8815: "CN", 9910: "IN", 10239: "IN", 10514: "IN",
}
# Parts that keep their source name, and why; a part keeping a foreign
# core's name files its stays in that core's country.
PINNED_FUA_KEPT = {
    1982: "holds_core", 1988: "holds_core", 6793: "holds_core",
    589: "core_side", 1640: "core_side", 3038: "core_side", 1335: "reviewed",
}


def _square(lon0, lat0, lon1, lat1):
    return {"type": "Polygon", "coordinates": [[
        [lon0, lat0], [lon1, lat0], [lon1, lat1], [lon0, lat1], [lon0, lat0]]]}


def _naming_fixture(conn):
    """Two fictional countries meeting at 11°E. Part 1, in AA, carries the name
    of BB's core across the border; Hometown is AA's largest city inside it."""
    conn.executescript("""
        CREATE TABLE city (geoname_id INTEGER PRIMARY KEY, name TEXT, iso_country TEXT,
                           population INTEGER, lat REAL, lon REAL);
        CREATE VIRTUAL TABLE city_rtree USING rtree(geoname_id, min_lat, max_lat, min_lon, max_lon);
        CREATE TABLE admin1 (id INTEGER PRIMARY KEY, iso_country TEXT, wkb BLOB);
        CREATE VIRTUAL TABLE admin1_rtree USING rtree(id, min_lat, max_lat, min_lon, max_lon);
        CREATE TABLE fua (efua_id INTEGER PRIMARY KEY, name TEXT, iso_country TEXT,
                          fua_area_km2 REAL, uc_area_km2 REAL, fua_pop_2015 INTEGER,
                          uc_pop_2015 INTEGER, wkb BLOB);
        CREATE VIRTUAL TABLE fua_rtree USING rtree(efua_id, min_lat, max_lat, min_lon, max_lon);
    """)
    for geoname_id, name, iso, population, lat, lon in [
            (10, "Hometown", "AA", 5000, 40.5, 10.5),
            (11, "Smallville", "AA", 100, 40.2, 10.2),
            (20, "Otherton", "BB", 90000, 40.5, 11.5)]:
        conn.execute("INSERT INTO city VALUES (?,?,?,?,?,?)",
                     (geoname_id, name, iso, population, lat, lon))
        conn.execute("INSERT INTO city_rtree VALUES (?,?,?,?,?)", (geoname_id, lat, lat, lon, lon))
    for admin_id, iso, lon0, lon1 in [(1, "AA", 9.0, 11.0), (2, "BB", 11.0, 13.0)]:
        conn.execute("INSERT INTO admin1 VALUES (?,?,?)",
                     (admin_id, iso, bg.encode_wkb(_square(lon0, 39.0, lon1, 42.0))))
        conn.execute("INSERT INTO admin1_rtree VALUES (?,?,?,?,?)", (admin_id, 39.0, 42.0, lon0, lon1))
    for efua_id, iso, lon0, lon1 in [(1, "AA", 10.0, 11.0), (2, "BB", 11.0, 12.0)]:
        conn.execute("INSERT INTO fua VALUES (?,?,?,?,?,?,?,?)",
                     (efua_id, "Otherton", iso, 1.0, 1.0, 10, 10,
                      bg.encode_wkb(_square(lon0, 40.0, lon1, 41.0))))
        conn.execute("INSERT INTO fua_rtree VALUES (?,?,?,?,?)", (efua_id, 40.0, 41.0, lon0, lon1))
    conn.commit()


def _naming_manifest(**changes):
    correction = {"efua_id": 1, "iso_country": "AA", "anchor": {"city": 10}, "core": {"city": 20}}
    correction.update(changes)
    return {"policy_version": 2, "corrections": [correction], "reviewed_kept": []}


def _naming_snapshot(conn):
    tables = [name for (name,) in conn.execute(
        "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")]
    return {table: conn.execute(f"SELECT * FROM {table} ORDER BY 1").fetchall()
            for table in tables if not table.startswith(("city_rtree_", "admin1_rtree_", "fua_rtree_"))}


def _apply_naming(conn, manifest, geonames=None):
    return bg.apply_fua_name_corrections(conn, manifest, "f" * 64, geonames=geonames or {})


def test_fua_name_corrections_rename_only_names():
    conn = sqlite3.connect(":memory:")
    _naming_fixture(conn)
    before = _naming_snapshot(conn)
    meta = _apply_naming(conn, _naming_manifest())
    conn.commit()
    after = _naming_snapshot(conn)
    assert after["fua"][0][1] == "Hometown" and after["fua"][1][1] == "Otherton"
    assert [row[:1] + row[2:8] for row in after["fua"]] == [row[:1] + row[2:] for row in before["fua"]], \
        "IDs, countries, populations and geometry are untouched"
    assert [row[8] for row in after["fua"]] == ["AA", "BB"], "each part files its stays in its country"
    assert after["fua_rtree"] == before["fua_rtree"]
    assert after["fua_superseded_name"] == [(1, "Otherton", "AA")]
    assert meta["fua_naming_policy_version"] == "2" and meta["fua_name_correction_count"] == "1"
    assert meta["fua_name_corrections_sha256"] == "f" * 64
    assert meta["fua_stay_iso_foreign_count"] == "0"

    # A part outside the city table's reach takes the name of the GeoNames
    # place recorded for it by id.
    conn = sqlite3.connect(":memory:")
    _naming_fixture(conn)
    conn.execute("DELETE FROM city WHERE geoname_id IN (10, 11)")
    conn.commit()
    _apply_naming(conn, _naming_manifest(anchor={"geonames": 99}),
                  geonames={99: ("Farmstead", "AA", 40.5, 10.6)})
    assert conn.execute("SELECT name FROM fua WHERE efua_id = 1").fetchone() == ("Farmstead",)
    print("✓ a cross-border part takes its own largest city's name; nothing else changes")


def test_fua_stay_country_follows_the_country_layer():
    """A part's stays take the country the country layer gives most of it,
    which is not always the source's code (an overseas region is FR)."""
    conn = sqlite3.connect(":memory:")
    _naming_fixture(conn)
    conn.executescript("""
        CREATE TABLE country (id INTEGER PRIMARY KEY, iso_country TEXT, source_iso TEXT, wkb BLOB);
        CREATE VIRTUAL TABLE country_rtree USING rtree(id, min_lat, max_lat, min_lon, max_lon);
    """)
    # The country layer puts the true border at 10.3°E: most of part 1 is BB.
    for row_id, iso, lon0, lon1 in [(1, "AA", 9.0, 10.3), (2, "BB", 10.3, 13.0)]:
        conn.execute("INSERT INTO country VALUES (?,?,?,?)",
                     (row_id, iso, iso, bg.encode_wkb(_square(lon0, 39.0, lon1, 42.0))))
        conn.execute("INSERT INTO country_rtree VALUES (?,?,?,?,?)", (row_id, 39.0, 42.0, lon0, lon1))
    conn.commit()
    lookup = bg.CountryLookup(conn)
    sampled = bg.assign_fua_stay_countries(conn, lookup)
    assert dict(conn.execute("SELECT efua_id, stay_iso FROM fua")) == {1: "BB", 2: "BB"}
    assert 1 in sampled and 2 not in sampled, "a part only one country meets is not sampled"
    # Renaming part 1 after an AA city would hand BB stays an AA name: refused.
    _expect_raise(lambda: _apply_naming(conn, _naming_manifest()), RuntimeError)
    print("✓ metro parts file their stays in the country the country layer gives them")


def test_fua_name_corrections_refuse_changed_preconditions():
    """Each entry is checked against the source and the reference layers; a
    failed check leaves the layer as it was."""
    farmstead = {99: ("Farmstead", "AA", 40.5, 10.6)}
    cases = [
        ("country changed", _naming_manifest(iso_country="BB"), None, None),
        ("anchor is not the largest city inside", _naming_manifest(anchor={"city": 11}), None, None),
        ("anchor not in the city table", _naming_manifest(anchor={"city": 12}), None, None),
        ("GeoNames anchor where the city table has one",
         _naming_manifest(anchor={"geonames": 99}), None, farmstead),
        ("GeoNames anchor outside the part", _naming_manifest(anchor={"geonames": 99}),
         "DELETE FROM city WHERE geoname_id IN (10, 11)", {99: ("Farmstead", "AA", 40.5, 9.6)}),
        ("GeoNames anchor missing from the dump", _naming_manifest(anchor={"geonames": 98}),
         "DELETE FROM city WHERE geoname_id IN (10, 11)", farmstead),
        ("core is not foreign", _naming_manifest(core={"city": 10}), None, None),
        ("part mostly abroad", _naming_manifest(),
         "UPDATE admin1 SET iso_country = 'BB' WHERE id = 1", None),
        ("another foreign-named part", _naming_manifest(), "third part", None),
    ]
    for label, manifest, mutation, geonames in cases:
        conn = sqlite3.connect(":memory:")
        _naming_fixture(conn)
        if mutation == "third part":
            conn.execute("INSERT INTO fua VALUES (3, 'Otherton', 'CC', 1, 1, 1, 1, ?)",
                         (bg.encode_wkb(_square(11.6, 40.2, 11.9, 40.8)),))
        elif mutation:
            conn.execute(mutation)
        conn.commit()
        before = _naming_snapshot(conn)
        try:
            _apply_naming(conn, manifest, geonames)
        except RuntimeError:
            pass
        else:
            raise AssertionError(f"{label}: accepted")
        after = _naming_snapshot(conn)
        assert {k: v for k, v in after.items() if k != "fua"} == \
            {k: v for k, v in before.items() if k != "fua"}, f"{label}: tables changed"
        assert [row[:8] for row in after["fua"]] == before["fua"], f"{label}: the layer changed"
        conn.close()

    # A reviewed keep must hold. Kept as holding its core: the core lies outside.
    conn = sqlite3.connect(":memory:")
    _naming_fixture(conn)
    kept = {"policy_version": 2, "corrections": [], "reviewed_kept": [
        {"efua_id": 1, "iso_country": "AA", "keep": "holds_core", "core": {"city": 20}}]}
    _expect_raise(lambda: _apply_naming(conn, kept), RuntimeError)
    # The core inside, but the part's stays file in AA, which would take BB's name.
    conn.execute("UPDATE city SET lon = 10.8 WHERE geoname_id = 20")
    conn.commit()
    _expect_raise(lambda: _apply_naming(conn, kept), RuntimeError)
    kept["reviewed_kept"][0] = {"efua_id": 1, "iso_country": "AA", "keep": "reviewed",
                                "reason": "core_district"}
    _apply_naming(conn, kept)
    print("✓ corrections refuse a changed source, a wrong anchor or core, a foreign-held part "
          "and any unreviewed foreign-named part, leaving the layer untouched")


def test_fua_name_manifest_holds_ids_only():
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "manifest.json"
        for entry in [
                {"efua_id": 1, "iso_country": "AA", "name": "Hometown", "anchor": {"city": 10},
                 "core": {"city": 20}},
                {"efua_id": 1, "iso_country": "AA", "anchor": {"city": 10, "name": "Hometown"},
                 "core": {"city": 20}},
                {"efua_id": 1, "iso_country": "AA", "anchor": {"city": 10},
                 "core": {"geonames": 7, "iso_country": "BB", "lat": 1.0, "lon": 2.0}}]:
            path.write_text(json.dumps({"policy_version": 2, "corrections": [entry],
                                        "reviewed_kept": []}))
            _expect_raise(lambda: bg.load_fua_name_corrections(path), RuntimeError)
        path.write_text(json.dumps({"policy_version": 2, "corrections": [], "reviewed_kept": [
            {"efua_id": 1, "iso_country": "AA", "keep": "reviewed", "reason": "a free-text reason"}]}))
        _expect_raise(lambda: bg.load_fua_name_corrections(path), RuntimeError)
    manifest, _ = bg.load_fua_name_corrections()
    text = bg.FUA_NAME_CORRECTIONS_PATH.read_text()
    assert '"name"' not in text and '"source_name"' not in text
    assert all(set(e) == {"efua_id", "iso_country", "anchor", "core"} for e in manifest["corrections"])
    assert '"lat"' not in text and '"lon"' not in text, "points come from the pinned sources"
    print("✓ the metro naming manifest holds ids only")


def test_fua_names_phase_needs_the_pinned_source_layer():
    with tempfile.TemporaryDirectory() as tmp:
        conn = sqlite3.connect(Path(tmp) / "renamed.sqlite")
        _naming_fixture(conn)
        _expect_raise(lambda: bg.phase_fua_names(conn), RuntimeError)
        conn.execute("CREATE TABLE country (id INTEGER PRIMARY KEY)")
        conn.commit()
        _expect_raise(lambda: bg.phase_fua_names(conn), RuntimeError)
        conn.close()
    print("✓ --phase=1d-names needs the country layer and the pinned source layer")


def test_shipped_fua_naming_matches_the_manifest():
    manifest, manifest_sha = bg.load_fua_name_corrections()
    renames = {entry["efua_id"]: entry["iso_country"] for entry in manifest["corrections"]}
    assert renames == PINNED_FUA_RENAMES, "the reviewed rename list changed"
    assert {entry["efua_id"]: entry["keep"] for entry in manifest["reviewed_kept"]} == PINNED_FUA_KEPT
    db_path = Path(__file__).resolve().parents[1] / "TravelLog" / "Resources" / "Geocoder.sqlite"
    if not db_path.exists():
        print("⚠ shipped Geocoder.sqlite not present — naming checked against the manifest only")
        return
    db = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    meta = dict(db.execute("SELECT key, value FROM build_meta WHERE key LIKE 'fua_%'"))
    assert meta.get("fua_naming_policy_version") == str(manifest["policy_version"]), meta
    assert meta.get("fua_name_corrections_sha256") == manifest_sha, "built from another manifest"
    superseded = {row[0]: row[1:] for row in db.execute("SELECT * FROM fua_superseded_name")}
    assert set(superseded) == set(PINNED_FUA_RENAMES)
    for entry in manifest["corrections"]:
        efua_id = entry["efua_id"]
        name, iso, stay_iso = db.execute(
            "SELECT name, iso_country, stay_iso FROM fua WHERE efua_id = ?", (efua_id,)).fetchone()
        assert iso == PINNED_FUA_RENAMES[efua_id] and superseded[efua_id][1] == iso, efua_id
        assert name != superseded[efua_id][0], efua_id
        assert stay_iso == iso, f"{efua_id}: a renamed part files its stays in its own country"
        if "city" in entry["anchor"]:
            assert db.execute("SELECT name FROM city WHERE geoname_id = ?",
                              (entry["anchor"]["city"],)).fetchone() == (name,), efua_id
    assert db.execute("SELECT COUNT(*) FROM fua WHERE stay_iso IS NULL").fetchone() == (0,)
    db.close()
    print(f"✓ shipped Geocoder.sqlite carries all {len(PINNED_FUA_RENAMES)} cross-border renames, "
          "their superseded names and every part's stay country")


def test_place_names_refuse_an_uncorrected_geocoder():
    db = sqlite3.connect(":memory:")
    db.execute("CREATE TABLE build_meta (key TEXT PRIMARY KEY, value TEXT)")
    assert pn.fua_naming_policy_version(db) == 0
    db.execute("INSERT INTO build_meta VALUES ('fua_naming_policy_version', '1')")
    assert pn.fua_naming_policy_version(db) < pn.MINIMUM_FUA_NAMING_POLICY_VERSION, \
        "a geocoder without stay countries is refused"
    db.execute("UPDATE build_meta SET value = '2'")
    assert pn.fua_naming_policy_version(db) >= pn.MINIMUM_FUA_NAMING_POLICY_VERSION
    db.close()
    print("✓ build-place-names reads the geocoder's FUA naming policy")


def _alias_row(alt_id, geoname_id, name, preferred="1", short="", colloquial="", historic="",
               began="", ended=""):
    return pn.english_alias_candidate(
        [str(alt_id), str(geoname_id), "en", name, preferred, short, colloquial, historic, began, ended])


def test_english_alias_selection():
    """English lookup keys (--alias-only): invented cities of two invented countries."""
    cities = {
        1: ("Velmorra", "QX", 600_000),       # English "Velmore", preferred and short
        2: ("Velmore", "QY", 2_000),           # a small namesake elsewhere
        3: ("Ostrela", "QX", 400_000),         # English "Ostrel" is city 4's name
        4: ("Ostrel", "QX", 30_000),
        5: ("Dunvarra", "QX", 300_000),        # English "Dunvar" is already city 6's key
        6: ("Dunvar Ridge", "QX", 20_000),
        7: ("Kelmarsk", "QX", 200_000),        # ties with city 8 for "Kelmar"
        8: ("Kelmarov", "QX", 200_000),
        9: ("Tarnholt", "QX", 100_000),        # English "Tarnfeld" would take a bare name
        10: ("Tarnfeld", "QY", 50_000),
        11: ("Brisvale", "QX", 9_000),         # under the floor
        12: ("Qexland City", "QX", 800_000),   # English "Qexland" is the country's name
        13: ("Halvmar", "QX", 150_000),        # every refused kind of English row
    }
    rows = [
        _alias_row(100, 1, "Velmore", short="1"),
        _alias_row(101, 1, "Velmora Town", preferred=""),           # unpreferred: review only
        _alias_row(102, 3, "Ostrel"),
        _alias_row(103, 5, "Dunvar"),
        _alias_row(105, 8, "Kelmar"),
        _alias_row(104, 7, "Kelmar"),
        _alias_row(106, 9, "Tarnfeld"),
        _alias_row(107, 11, "Brisport"),
        _alias_row(108, 12, "Qexland"),
        _alias_row(109, 13, "Halvmar Old", historic="1"),
        _alias_row(110, 13, "Halvmar Folk", colloquial="1"),
        _alias_row(111, 13, "Halvmar Since", began="1990"),
        _alias_row(112, 13, "Halvmar Until", ended="2001"),
        _alias_row(113, 13, "Ft. Halvmar"),
        _alias_row(114, 13, "Halvmar, Upper"),
        _alias_row(115, 13, "Halvmar"),                              # its own name: nothing to add
        _alias_row(116, 99, "Nowhere"),                              # not a city of the table
    ]
    assert pn.english_alias_candidate(["1", "2", "de", "Velmor", "1", "", "", "", "", ""]) is None
    existing = {("dunvar", "QX"): 6, ("velmorra", "QX"): 1}
    bare = {"tarnfeld": [(50_000, 10, "QY")], "velmore": [(2_000, 2, "QY")]}
    for order in (rows, list(reversed(rows))):
        accepted, refused, review = pn.select_english_aliases(
            cities, order, existing, {"qexland"}, bare, 15_000)
        assert accepted == {("velmore", "QX"): (1, "Velmore", 100), ("kelmar", "QX"): (7, "Kelmar", 104)}, accepted
        reasons = {(row[1], row[0]) for row in refused}
        assert reasons == {
            ("ostrel", "another city's name in its country"),
            ("dunvar", "key held by another city"),
            ("kelmar", "another city of its country ranks first for it"),
            ("tarnfeld", "would take a bare name from another country's city"),
            ("qexland", "country name"),
            ("halvmar old", "colloquial or historic"),
            ("halvmar folk", "colloquial or historic"),
            ("halvmar since", "time-bounded"),
            ("halvmar until", "time-bounded"),
            ("ft. halvmar", "abbreviation"),
            ("halvmar, upper", "not a clean Latin name"),
        }, reasons
        assert [row[3] for row in review] == ["Velmora Town"], review
    # A lower floor lets the small city in; a higher one keeps keys out.
    accepted, _, _ = pn.select_english_aliases(cities, rows, existing, {"qexland"}, bare, 5_000)
    assert ("brisport", "QX") in accepted
    accepted, _, _ = pn.select_english_aliases(cities, rows, existing, {"qexland"}, bare, 500_000)
    assert set(accepted) == {("velmore", "QX")}
    print("✓ English lookup keys: preferred short names in; collisions, takeovers, countries, "
          "dated and unpreferred names out; ranking ignores row order")


def test_english_alias_build_changes_nothing_else():
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        geocoder, baseline, output = tmp / "Geocoder.sqlite", tmp / "PlaceNames.sqlite", tmp / "out.sqlite"
        _write_db(geocoder, """
            CREATE TABLE city (geoname_id INTEGER PRIMARY KEY, name TEXT, name_lc TEXT,
                iso_country TEXT, admin1_code TEXT, population INTEGER, lat REAL, lon REAL);
            CREATE TABLE fua (efua_id INTEGER PRIMARY KEY, name TEXT, iso_country TEXT, stay_iso TEXT);
            CREATE TABLE admin1_name (iso_country TEXT, admin1_code TEXT, name TEXT);
            INSERT INTO city VALUES (1, 'Velmorra', 'velmorra', 'QX', '01', 600000, 1, 1),
                (2, 'Nazmir', 'nazmir', 'QX', '01', 300000, 2, 2);
            INSERT INTO fua VALUES (1, 'Velmore', 'QX', 'QX');
        """)
        _write_db(baseline, """
            CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE place (name_key TEXT NOT NULL, iso_country TEXT NOT NULL, layer TEXT NOT NULL,
                geoname_id INTEGER NOT NULL, PRIMARY KEY (name_key, iso_country, layer)) WITHOUT ROWID;
            CREATE TABLE name (geoname_id INTEGER NOT NULL, language TEXT NOT NULL, name TEXT NOT NULL,
                PRIMARY KEY (geoname_id, language)) WITHOUT ROWID;
            INSERT INTO meta VALUES ('licence', 'test');
            INSERT INTO place VALUES ('velmorra', 'QX', 'city', 1), ('velmorra', 'QX', 'region', 9);
            INSERT INTO name VALUES (1, 'de', 'Welmorra'), (9, 'de', 'Welmorra-Land');
        """)
        alternate = tmp / "alternateNamesV2.txt"
        alternate.write_text(
            "100\t1\ten\tVelmore\t1\t1\t\t\t\t\n"
            "101\t2\ten\tAdmir\t1\t\t\t\t\t\n"           # a city without names
            "102\t2\ten\tNazmir Old\t1\t\t\t1\t\t\n"
            "103\t7\ten\tQexland\t1\t\t\t\t\t\n", encoding="utf-8")
        geonames = tmp / "allCountries.txt"
        geonames.write_text(
            "7\tRepublic of Qexland\tRepublic of Qexland\t\t0\t0\tA\tPCLI\tQX\t\t\t\t\t\t0\n",
            encoding="utf-8")
        before = _sha(baseline)
        args = ["--alias-only", baseline, "--geocoder", geocoder, "--alternate-names", alternate,
                "--geonames", geonames, "--alias-report", tmp / "report"]
        with _argv(*args, "--output", baseline):
            _expect_exit(pn.main)
        with _argv(*args, "--output", output, "--expect-baseline-sha256", "0" * 64):
            _expect_exit(pn.main)
        assert not output.exists()
        with _argv(*args, "--output", output):
            assert pn.main() == 0
        assert _sha(baseline) == before, "the baseline is never written"
        db = sqlite3.connect(output)
        db.execute("ATTACH ? AS b", (str(baseline),))
        for table in ("place", "name"):
            removed = db.execute(f"SELECT * FROM b.{table} EXCEPT SELECT * FROM main.{table}").fetchall()
            assert removed == [], (table, removed)
        added = db.execute("SELECT * FROM main.place EXCEPT SELECT * FROM b.place ORDER BY 1").fetchall()
        assert added == [("admir", "QX", "city", 2), ("velmore", "QX", "city", 1)], added
        assert db.execute("SELECT * FROM main.name EXCEPT SELECT * FROM b.name").fetchall() == []
        meta = dict(db.execute("SELECT key, value FROM main.meta"))
        assert meta["licence"] == "test"
        assert meta["english_aliases.baseline.sha256"] == before
        assert meta["english_aliases.added_keys"] == "2"
        assert db.execute("PRAGMA main.integrity_check").fetchone() == ("ok",)
        db.close()
        added_report = (tmp / "report" / "added-keys.tsv").read_text(encoding="utf-8").splitlines()
        # The metro stored as "Velmore" now takes the city's names.
        assert any(line.startswith("velmore\t") and line.split("\t")[8] == "1" for line in added_report)
    print("✓ --alias-only adds keys to a copy and leaves every baseline row, name and meta value")


# ---------------------------------------------------------------------------
# Country layer (phase 1G, country-layer-overrides.json)

def _wiggly_border(n=600, seed=11):
    """A detailed fictional land border along 10.5°E from 40°N to 41°N."""
    rng = random.Random(seed)
    border = [(10.5 + 0.004 * math.sin(i / 9.0) + rng.uniform(-0.0004, 0.0004), 40.0 + i / n)
              for i in range(n + 1)]
    border[0], border[-1] = (10.5, 40.0), (10.5, 41.0)
    return border


def _two_country_features():
    """AA west of the border with an enclave CC inside it, BB east of it.
    AA's ring runs up the border, BB's down it, as two relations share a way."""
    border = _wiggly_border()
    enclave = [(10.1 + 0.03 * math.cos(t / 40 * 2 * math.pi),
                40.5 + 0.03 * math.sin(t / 40 * 2 * math.pi)) for t in range(40)]
    west = [(10.0, 40.0)] + border + [(10.0, 41.0)]
    east = list(reversed(border)) + [(11.0, 40.0), (11.0, 41.0)]
    return [
        {"source_iso": "AA", "parts": [[west, list(reversed(enclave))]], "area": 0.5, "admin_level": 2},
        {"source_iso": "BB", "parts": [[east]], "area": 0.5, "admin_level": 2},
        {"source_iso": "CC", "parts": [[enclave]], "area": 0.003, "admin_level": 2},
    ]


def _tile_geometries(features):
    tiles = []
    for feature in features:
        for box, parts in bg.tile_country_feature(feature):
            tiles.append((feature["source_iso"], box, {"type": "MultiPolygon", "coordinates": [
                [[list(p) for p in ring] + [list(ring[0])] for ring in part] for part in parts]}))
    return tiles


def test_country_topology_keeps_shared_borders_gap_free():
    features = _two_country_features()
    stats = bg.simplify_country_topology(features)
    assert stats["vertices_out"] < stats["vertices_in"] / 3, stats
    assert stats["shared_arcs"] >= 2 and stats["rings_dropped"] == 0, stats
    with _patched(bg, "COUNTRY_TILE_MAX_VERTICES", 16):
        tiles = _tile_geometries(features)
    assert len(tiles) > 20, "dense tiles split"
    assert all(-180 <= box[0] < box[2] <= 180 for _, box, _ in tiles)
    rng = random.Random(3)
    points = [(rng.uniform(10.0001, 10.9999), rng.uniform(40.0001, 40.9999)) for _ in range(4000)]
    # Every vertex of the simplified border, and points on tile edges, too.
    points += [p for f in features for part in f["parts"] for ring in part for p in ring
               if 10.0 < p[0] < 11.0 and 40.0 < p[1] < 41.0]
    points += [(box[0], (box[1] + box[3]) / 2) for _, box, _ in tiles if 10.0 < box[0] < 11.0]
    for lon, lat in points:
        holders = [iso for iso, _, geom in tiles if bg.geometry_contains(geom, lon, lat)]
        assert len(holders) == 1, f"({lon}, {lat}) is held by {holders}"
    print("✓ the country layer simplifies a shared border once: no gap or overlap, tiles included")


def test_country_tiles_cross_the_antimeridian():
    # One fictional island country from 179.5°E to 179.5°W.
    ring = [(179.5, -17.0), (-179.5, -17.0), (-179.5, -16.0), (179.5, -16.0)]
    feature = {"source_iso": "DD", "parts": [[ring]], "area": 1.0, "admin_level": 2}
    bg.simplify_country_topology([feature])
    tiles = _tile_geometries([feature])
    assert len(tiles) == 2, [box for _, box, _ in tiles]
    assert all(-180 <= box[0] < box[2] <= 180 for _, box, _ in tiles)
    for lon in (179.8, -179.8, 180.0, -180.0):
        holders = [box for _, box, geom in tiles if bg.geometry_contains(geom, lon, -16.5)]
        assert len(holders) == 1, (lon, holders)
    assert not any(bg.geometry_contains(geom, 179.0, -16.5) for _, _, geom in tiles)
    print("✓ country tiles split at ±180° and hold points on both sides")


def _country_fixture(conn, *, cities):
    """City and admin-1 tables for the two fictional countries; admin-1's
    coarse border sits at 10.6°E, east of the true one."""
    conn.executescript("""
        CREATE TABLE city (geoname_id INTEGER PRIMARY KEY, name TEXT, iso_country TEXT,
                           population INTEGER, lat REAL, lon REAL);
        CREATE VIRTUAL TABLE city_rtree USING rtree(geoname_id, min_lat, max_lat, min_lon, max_lon);
        CREATE TABLE admin1 (id INTEGER PRIMARY KEY, iso_country TEXT, wkb BLOB);
        CREATE VIRTUAL TABLE admin1_rtree USING rtree(id, min_lat, max_lat, min_lon, max_lon);
    """)
    for geoname_id, iso, lat, lon in cities:
        conn.execute("INSERT INTO city VALUES (?, ?, ?, 50000, ?, ?)",
                     (geoname_id, f"Town {geoname_id}", iso, lat, lon))
        conn.execute("INSERT INTO city_rtree VALUES (?,?,?,?,?)", (geoname_id, lat, lat, lon, lon))
    for admin_id, iso, lon0, lon1 in [(1, "AA", 10.0, 10.6), (2, "BB", 10.6, 11.0)]:
        conn.execute("INSERT INTO admin1 VALUES (?,?,?)",
                     (admin_id, iso, bg.encode_wkb(_square(lon0, 40.0, lon1, 41.0))))
        conn.execute("INSERT INTO admin1_rtree VALUES (?,?,?,?,?)", (admin_id, 40.0, 41.0, lon0, lon1))
    conn.commit()


def _country_overrides(directory: Path, **changes) -> Path:
    overrides = {"policy_version": 1, "store_as": {"CC": "AA"}, "defer": [], "prefer": [],
                 "expected_admin1_differences": {}, "expected_globe_differences": {},
                 "expected_city_mismatches": {}}
    overrides.update(changes)
    path = directory / "country-layer-overrides.json"
    path.write_text(json.dumps(overrides))
    return path


def _country_input(directory: Path) -> Path:
    path = directory / "countries.geojsonseq"
    with open(path, "w") as out:
        for feature in _two_country_features():
            props = {"boundary": "administrative", "admin_level": "2",
                     "ISO3166-1:alpha2": feature["source_iso"], "@type": "relation", "@id": 1}
            rings = [[list(p) for p in ring] + [list(ring[0])] for ring in feature["parts"][0]]
            out.write("\x1e" + json.dumps({"type": "Feature", "properties": props,
                                          "geometry": {"type": "Polygon", "coordinates": rings}}) + "\n")
        # Not a country: no ISO 3166-1 code.
        out.write(json.dumps({"type": "Feature", "properties": {"boundary": "administrative"},
                              "geometry": _square(10.0, 40.0, 10.2, 40.2)}) + "\n")
    return path


def test_country_layer_phase_builds_and_checks():
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        conn = sqlite3.connect(directory / "master.sqlite")
        # Town 2 is a border town 3 km inside BB that the coarse admin-1 puts in AA.
        _country_fixture(conn, cities=[(1, "AA", 40.5, 10.3), (2, "BB", 40.3, 10.54),
                                       (3, "BB", 40.5, 10.8), (4, "CC", 40.5, 10.1)])
        overrides = _country_overrides(directory)
        with _patched(bg, "COUNTRY_OVERRIDES_PATH", overrides), \
                _patched(bg, "GLOBE_OVERLAY_PATH", directory / "absent.geojson"):
            bg.phase_country_layer(conn, _country_input(directory))
        lookup = bg.CountryLookup(conn)
        assert lookup.resolved(40.3, 10.54) == "BB", "the border town is in its own country"
        assert lookup.admin1(40.3, 10.54) == "AA", "admin-1 alone puts it across the border"
        assert lookup.resolved(40.5, 10.1) == "AA", "the enclave's code is stored as AA"
        assert conn.execute("SELECT iso_country FROM country_store_as WHERE source_iso = 'CC'"
                            ).fetchone() == ("AA",)
        ids = dict(conn.execute("SELECT source_iso, MIN(id) FROM country GROUP BY source_iso"))
        assert ids["CC"] < ids["AA"], "a smaller feature inside another is looked up first"
        meta = dict(conn.execute("SELECT key, value FROM build_meta WHERE key LIKE 'country_%'"))
        assert meta["country_layer_policy_version"] == str(bg.COUNTRY_LAYER_POLICY_VERSION)
        assert meta["country_feature_count"] == "3"
        assert json.loads(meta["country_city_audit"])["city_mismatches"] == 0

        # `defer` leaves an area to admin-1; `prefer` puts a feature first where two overlap.
        _country_overrides(directory, store_as={}, defer=["CC"],
                           prefer=[{"iso": "AA", "over": "CC", "reason": "fixture"}],
                           expected_city_mismatches={"4": "AA"})
        with _patched(bg, "COUNTRY_OVERRIDES_PATH", overrides), \
                _patched(bg, "GLOBE_OVERLAY_PATH", directory / "absent.geojson"):
            bg.phase_country_layer(conn, _country_input(directory))
        ids = dict(conn.execute("SELECT source_iso, MIN(id) FROM country GROUP BY source_iso"))
        assert ids["AA"] < ids["CC"]
        assert conn.execute("SELECT COUNT(*) FROM country WHERE source_iso = 'CC' "
                            "AND iso_country IS NULL").fetchone()[0] > 0
        conn.close()
    print("✓ the country layer stores codes as stays do, defers and orders by the overrides")


def test_country_layer_refuses_unreviewed_differences():
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        conn = sqlite3.connect(directory / "master.sqlite")
        # GeoNames files city 5 in AA, though it lies in BB.
        _country_fixture(conn, cities=[(1, "AA", 40.5, 10.3), (5, "AA", 40.5, 10.8)])
        cases = [
            ("unlisted city", {}),
            ("listed with another country", {"expected_city_mismatches": {"5": "CC"}}),
            ("stale listing", {"expected_city_mismatches": {"5": "BB", "1": "BB"}}),
            ("unknown code", {"defer": ["ZZ"]}),
        ]
        for label, changes in cases:
            overrides = _country_overrides(directory, **changes)
            with _patched(bg, "COUNTRY_OVERRIDES_PATH", overrides), \
                    _patched(bg, "GLOBE_OVERLAY_PATH", directory / "absent.geojson"):
                try:
                    bg.phase_country_layer(conn, _country_input(directory))
                except RuntimeError:
                    pass
                else:
                    raise AssertionError(f"{label}: accepted")
            conn.rollback()
        overrides = _country_overrides(directory, expected_city_mismatches={"5": "BB"})
        globe = directory / "globe.geojson"
        globe.write_text(json.dumps({"type": "FeatureCollection", "features": [
            {"type": "Feature", "properties": {"ISO_A2": "AA"}, "geometry": _square(10.0, 40.0, 10.45, 41.0)},
            {"type": "Feature", "properties": {"ISO_A2": "BB"}, "geometry": _square(10.6, 40.0, 11.0, 41.0)}]}))
        with _patched(bg, "COUNTRY_OVERRIDES_PATH", overrides), _patched(bg, "GLOBE_OVERLAY_PATH", globe):
            bg.phase_country_layer(conn, _country_input(directory))
        # A globe that draws BB's land as AA is a worldview difference.
        globe.write_text(json.dumps({"type": "FeatureCollection", "features": [
            {"type": "Feature", "properties": {"ISO_A2": "AA"}, "geometry": _square(10.6, 40.0, 11.0, 41.0)}]}))
        with _patched(bg, "COUNTRY_OVERRIDES_PATH", overrides), _patched(bg, "GLOBE_OVERLAY_PATH", globe):
            _expect_raise(lambda: bg.phase_country_layer(conn, _country_input(directory)), RuntimeError)
        conn.close()
    print("✓ the country layer refuses a city, admin-1 or globe difference the overrides do not list")


def test_shipped_country_overrides_are_well_formed():
    overrides, _ = bg.load_country_overrides()
    assert overrides["store_as"].get("RE") == "FR", "French overseas regions stay FR"
    countries_py = _load_script("build_countries_10m", "build-countries-10m.py")
    assert countries_py.stored_codes() == overrides["store_as"]
    assert countries_py.trim_properties({"ISO_A2": "RE"}, overrides["store_as"]) == {"ISO_A2": "FR"}
    globe = json.loads((Path(__file__).resolve().parents[1] / "TravelLog" / "Resources"
                        / "countries.geojson").read_text())
    drawn = {feature["properties"]["ISO_A2"] for feature in globe["features"]}
    assert not drawn & set(overrides["store_as"]), "the globe draws only codes stays store"
    print("✓ the globe overlay and the country layer share one worldview table")


def test_shipped_country_layer_matches_its_audit():
    db_path = Path(__file__).resolve().parents[1] / "TravelLog" / "Resources" / "Geocoder.sqlite"
    if not db_path.exists():
        print("⚠ shipped Geocoder.sqlite not present; country layer checked on fixtures only")
        return
    db = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    overrides, overrides_sha = bg.load_country_overrides()
    meta = dict(db.execute("SELECT key, value FROM build_meta WHERE key LIKE 'country_%'"))
    assert meta.get("country_layer_policy_version") == str(bg.COUNTRY_LAYER_POLICY_VERSION), meta
    assert meta.get("country_overrides_sha256") == overrides_sha, "built under other overrides"
    audit = json.loads(meta["country_city_audit"])
    assert audit["city_mismatches"] == len(overrides["expected_city_mismatches"])
    assert audit["city_mismatches"] <= COUNTRY_AUDIT_MAX_MISMATCHES, audit
    db.close()
    print(f"✓ shipped country layer: {audit['city_mismatches']} reviewed city mismatches of "
          f"{audit['cities']:,}")


# ---------------------------------------------------------------------------
# geocoder_polygon_codec.py

def _codec_wkb(polygons, multi=True):
    if not multi:
        return struct.pack("<BI", 1, 3) + _polygon_body("<", polygons[0])
    parts = [struct.pack("<BII", 1, 6, len(polygons))]
    for rings in polygons:
        parts.append(struct.pack("<BI", 1, 3) + _polygon_body("<", rings))
    return b"".join(parts)


def test_polygon_codec_round_trips_byte_for_byte():
    grid = [(12.9, 44.3), (13.0000001, 44.3), (13.0, 44.4), (12.9, 44.3)]
    hole = [(12.95, 44.33), (12.96, 44.33), (12.96, 44.34), (12.95, 44.33)]
    # One tile-cut vertex off the grid: kept raw in the exception list.
    exception = [(-179.9, -16.5), (179.99999999991, -16.5), (179.9, -16.4), (-179.9, -16.5)]
    # Mostly off the grid: the whole ring stays float64.
    raw = [(0.1 / 3, 0.2 / 3), (0.4 / 3, 0.2 / 3), (0.4 / 3, 0.5 / 3), (0.1 / 3, 0.2 / 3)]
    signed_zero = [(-0.0, 0.0), (1.0, -0.0), (1.0, 1.0), (-0.0, 0.0)]
    shapes = [
        _codec_wkb([[grid]], multi=False),
        _codec_wkb([[grid, hole]], multi=False),
        _codec_wkb([[grid], [exception], [raw], [signed_zero]]),
    ]
    for wkb in shapes:
        compact = pc.encode(wkb)
        assert compact is not None and compact[0] == pc.MAGIC and len(compact) < len(wkb)
        assert pc.to_wkb(compact) == wkb
        assert bg.decode_wkb_to_geojson(compact) == bg.decode_wkb_to_geojson(wkb)
    modes = [ring for poly in pc.decode(pc.encode(shapes[2]))[1] for ring in poly]
    assert [struct.pack("<d", v) for v in modes[3]] == [struct.pack("<d", v) for x, y in signed_zero for v in (x, y)]
    assert pc.to_wkb(shapes[0]) == shapes[0], "WKB passes through"
    print("✓ compact polygons restore their WKB byte for byte")


def test_polygon_codec_keeps_unencodable_blobs_and_rejects_malformed():
    grid = [(12.9, 44.3), (13.0, 44.3), (13.0, 44.4), (12.9, 44.3)]
    big_endian = struct.pack(">BI", 0, 3) + _polygon_body(">", [grid])
    point = struct.pack("<BIdd", 1, 1, 12.9, 44.3)
    trailing = _codec_wkb([[grid]], multi=False) + b"\x00"
    for blob in (big_endian, point, trailing, b"", b"\x01\x03"):
        assert pc.encode(blob) is None, blob
    compact = pc.encode(_codec_wkb([[grid]], multi=False))
    for bad in (compact[:-1], compact + b"\x00", bytes([pc.MAGIC, 2]) + compact[2:],
                compact[:2] + b"\x07" + compact[3:]):
        try:
            pc.decode(bad)
        except ValueError:
            continue
        raise AssertionError(f"accepted malformed blob {bad!r}")
    # Zero exceptions in an exception ring, and grid keys past 64 bits.
    for bad in (bytes.fromhex("c7010301010102000000"),
                bytes.fromhex("c70103010102" "00" "feffffffffffffffff01" "00" "02" "00")):
        try:
            pc.decode(bad)
        except ValueError:
            continue
        raise AssertionError(f"accepted malformed blob {bad.hex()}")
    print("✓ unencodable shapes stay WKB; malformed compact blobs are refused")


def _city_master(path: Path, extra_column: bool = False, off_grid: bool = False):
    """A master-shaped city table and R*Tree: clusters with exact-coordinate
    ties, both hemispheres, the dateline and the poles."""
    rng = random.Random(4)
    cities = []
    for index in range(4000):
        if index % 7 == 0 and cities:
            lat, lon = cities[rng.randrange(len(cities))][1:3]   # an exact tie
        elif index % 11 == 0:
            lat, lon = round(rng.uniform(-90, 90), 5), rng.choice((-180.0, 180.0, 179.99999, -179.99999))
        elif index % 13 == 0:
            lat, lon = rng.choice((90.0, -90.0, 89.99999, -89.99999)), round(rng.uniform(-180, 180), 5)
        else:
            lat = round(rng.choice((44.3, -33.9, 0.0)) + rng.uniform(-0.4, 0.4), 5)
            lon = round(rng.choice((12.9, -70.6, 179.9)) + rng.uniform(-0.4, 0.4), 5)
            lon = lon - 360 if lon > 180 else lon
        cities.append((100 + index, lat, lon))
    if off_grid:
        cities[5] = (cities[5][0], 44.300001, cities[5][2])
    db = sqlite3.connect(path)
    db.executescript(f"""
        CREATE TABLE build_meta (key TEXT PRIMARY KEY, value TEXT);
        CREATE TABLE admin1_name (iso_country TEXT, admin1_code TEXT, name TEXT,
                                  PRIMARY KEY (iso_country, admin1_code));
        INSERT INTO admin1_name VALUES ('AA', '01', 'First'), ('BB', '02', 'Second');
        CREATE TABLE city (geoname_id INTEGER PRIMARY KEY, name TEXT NOT NULL, name_lc TEXT NOT NULL,
                           iso_country TEXT NOT NULL, admin1_code TEXT, population INTEGER NOT NULL DEFAULT 0,
                           lat REAL NOT NULL, lon REAL NOT NULL{", extra TEXT" if extra_column else ""});
        CREATE INDEX city_name_lc_idx ON city(name_lc);
        CREATE VIRTUAL TABLE city_rtree USING rtree(geoname_id, min_lat, max_lat, min_lon, max_lon);
    """)
    names = ["Alpha", "Bravo", "Città", "Delta", "Échelle"]
    for geoname_id, lat, lon in cities:
        name = names[geoname_id % len(names)]
        db.execute("INSERT INTO city (geoname_id, name, name_lc, iso_country, admin1_code, population, lat, lon) "
                   "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                   (geoname_id, name, name.lower(), "AA" if geoname_id % 2 else "BB",
                    None if geoname_id % 5 == 0 else ("01" if geoname_id % 2 else "02"),
                    rng.choice((0, 100, 5000)), lat, lon))
        db.execute("INSERT INTO city_rtree VALUES (?, ?, ?, ?, ?)", (geoname_id, lat, lat, lon, lon))
    db.commit()
    db.close()
    return [(lat, lon) for _, lat, lon in cities]


def test_city_layout_matches_the_rtree():
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        master_path, packed_path = directory / "master.sqlite", directory / "packed.sqlite"
        points = _city_master(master_path)
        shutil.copyfile(master_path, packed_path)
        with closing(sqlite3.connect(packed_path)) as packed:
            assert cl.pack(packed) == {"cities": len(points)}
            assert cl.is_compact(packed)
            tables = {row[0] for row in packed.execute("SELECT name FROM sqlite_master")}
            assert "city_rtree" not in tables and "city_name_lc_idx" not in tables, tables
        with closing(sqlite3.connect(master_path)) as master, closing(sqlite3.connect(packed_path)) as packed:
            # Every window the readers ask, at both radii and across the dateline.
            windows = cl.sample_windows(points, 6000)
            assert cl.check_windows(master, packed, windows) == 0
            hits = sum(len(master.execute(cl.LEGACY_WINDOW.format(columns="city.geoname_id", half=repr(h)),
                                          (lat, lo, hi)).fetchall()) for lat, lo, hi, h in windows)
            assert hits > 6000, f"the windows prove little: {hits} rows"
            # The view keeps the old table's rows for tooling.
            columns = "geoname_id, name, name_lc, iso_country, admin1_code, population, lat, lon"
            assert (master.execute(f"SELECT {columns} FROM city ORDER BY geoname_id").fetchall()
                    == packed.execute(f"SELECT {columns} FROM city ORDER BY geoname_id").fetchall())
            # The resolver's own by-name statements, R*Tree form on the master
            # and compact form on the packed file.
            statements = st.resolver_statements()
            for name_lc in ("alpha", "città", "citta", "échelle", "none"):
                for name, params in (
                        ("stmtCityByName", (name_lc, name_lc, None, "[]")),
                        ("stmtCityByName", (name_lc, name_lc, "BB", "[101, 4099]")),
                        ("stmtCityHomonyms", (name_lc, name_lc, "[]")),
                        ("stmtCityHomonyms", ("none", "none", "[100, 102, 4099]"))):
                    legacy, compact = statements[name]
                    assert master.execute(legacy, params).fetchall() == packed.execute(compact, params).fetchall(), \
                        (name, params)
    print("✓ the compact city layout returns the R*Tree's rows in its order, and the same by-name rows")


def test_city_layout_refuses_what_it_cannot_keep():
    for kind in ("extra_column", "off_grid"):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "master.sqlite"
            _city_master(path, **{kind: True})
            with closing(sqlite3.connect(path)) as db:
                _expect_raise(lambda: cl.pack(db), ValueError)
                assert not cl.is_compact(db), kind
    # Statistics that make SQLite read `city` before the R*Tree would order
    # the R*Tree form's rows differently from `ord`: refused.
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "master.sqlite"
        _city_master(path)
        with closing(sqlite3.connect(path)) as db:
            # Statistics claiming a one-row city table: SQLite then scans
            # `city` first and probes the R*Tree per row.
            db.execute("ANALYZE city")
            db.execute("UPDATE sqlite_stat1 SET stat = '1 1' WHERE tbl = 'city'")
            db.commit()
        with closing(sqlite3.connect(path)) as db:
            plan = [row[3] for row in db.execute(
                "EXPLAIN QUERY PLAN " + cl.LEGACY_WINDOW.format(columns="city.geoname_id", half="0.05"),
                (44.3, 12.8, 13.0))]
            assert plan[0].startswith("SCAN city "), plan
            _expect_raise(lambda: cl.pack(db), ValueError)
            assert not cl.is_compact(db)
    # Whatever this SQLite stores for a minimum, rtree_min rebuilds it with
    # a 0 or 1 step.
    db = sqlite3.connect(":memory:")
    db.execute("CREATE VIRTUAL TABLE t USING rtree(id, a, b)")
    rng = random.Random(9)
    values = [rng.uniform(-180, 180) for _ in range(5000)] + [round(rng.uniform(-180, 180), 5) for _ in range(5000)]
    values += [0.0, -0.0, 90.0, -90.0, 180.0, -180.0, 0.0746, -0.0746]
    db.executemany("INSERT INTO t VALUES (?, ?, ?)", ((i, v, v) for i, v in enumerate(values)))
    for (i, a) in db.execute("SELECT id, a FROM t"):
        assert a in (cl.rtree_min(values[i], 0), cl.rtree_min(values[i], 1)), (values[i], a)
    db.close()
    print("✓ the city layout refuses an unknown column, an off-grid city or a city-first plan; rtree_min rebuilds SQLite's minima")


def test_polygon_codec_refuses_an_aliased_output():
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        source = directory / "Packed.sqlite"
        _write_db(source, "CREATE TABLE admin1 (id INTEGER PRIMARY KEY, wkb BLOB);")
        before = _sha(source)
        aliases = [source, directory / "." / "Packed.sqlite"]
        (directory / "link.sqlite").symlink_to(source)
        aliases.append(directory / "link.sqlite")
        if (directory / "packed.sqlite").exists():  # a case-insensitive volume
            aliases.append(directory / "packed.sqlite")
        for alias in aliases:
            with _argv("--input", source, "--output", alias):
                _expect_exit(pc.main)
            assert source.exists() and _sha(source) == before, alias
    print("✓ the packer refuses an --output that aliases its input")


def test_polygon_codec_refuses_journals_and_reads_uri_names():
    grid = [(12.9, 44.3), (13.0, 44.3), (13.0, 44.4), (12.9, 44.3)]
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        source = directory / "src#1.sqlite"
        _write_db(source, "CREATE TABLE admin1 (id INTEGER PRIMARY KEY, wkb BLOB);",
                  [("INSERT INTO admin1 VALUES (1, ?)", (_codec_wkb([[grid]], multi=False),))])
        # A sidecar name of the input is refused before anything is written.
        for suffix in ("-wal", "-shm", "-journal"):
            with _argv("--input", source, "--output", f"{source}{suffix}"):
                _expect_exit(pc.main)
            assert not Path(f"{source}{suffix}").exists()
        # A "#" in the name opens that file, not the name before it.
        output = directory / "packed.sqlite"
        with _argv("--input", source, "--output", output):
            pc.main()
        assert not (directory / "src").exists()
        with closing(sqlite3.connect(output)) as packed:
            (blob,) = packed.execute("SELECT wkb FROM admin1").fetchone()
        assert pc.is_compact(blob)
        # An input WAL with frames, or an old output's, is refused.
        Path(f"{source}-wal").write_bytes(b"frames")
        with _argv("--input", source, "--output", directory / "other.sqlite"):
            _expect_exit(pc.main)
        Path(f"{source}-wal").unlink()
        Path(f"{output}-wal").write_bytes(b"frames")
        before = _sha(output)
        with _argv("--input", source, "--output", output):
            _expect_exit(pc.main)
        assert _sha(output) == before
        # A hard-linked input: its WAL would sit under the other name.
        os.link(source, directory / "alias.sqlite")
        with _argv("--input", directory / "alias.sqlite", "--output", directory / "other.sqlite"):
            _expect_exit(pc.main)
        (directory / "alias.sqlite").unlink()
        # ship-trim takes the same guard before its cleanup can run: a WAL of
        # the master named as --output survives a refused run.
        wal = Path(f"{source}-wal")
        wal.write_bytes(b"")
        with _argv("--master", source, "--output", wal):
            _expect_exit(st.main)
        assert wal.exists()
        wal.unlink()
    print("✓ the packer and ship-trim refuse sidecar outputs, hard links and outstanding journals, "
          "and open URI-like names")


def test_trim_round_trip_check_catches_a_corrupt_row():
    grid = [(12.9, 44.3), (13.0, 44.3), (13.0, 44.4), (12.9, 44.3)]
    wkbs = {k: _codec_wkb([[[(x + k, y) for x, y in grid]]]) for k in range(1, 6)}
    real_encode = pc.encode
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        master = directory / "master.sqlite"
        _write_db(master, """
            CREATE TABLE build_meta (key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE country (id INTEGER PRIMARY KEY, iso_country TEXT, source_iso TEXT, wkb BLOB);
        """, [("INSERT INTO build_meta VALUES (?, ?)", ("built", "test"))]
            + [("INSERT INTO country VALUES (?, 'ZZ', 'ZZ', ?)", (k, v)) for k, v in wkbs.items()])
        os.chmod(master, 0o444)
        output = directory / "ship.sqlite"

        def corrupt_one(wkb):
            compact = real_encode(wkb)
            # The fourth shape's last coordinate moves one grid step.
            if wkb == wkbs[4]:
                compact = compact[:-1] + bytes([compact[-1] ^ 0x02])
            return compact

        with _patched(st.codec, "encode", corrupt_one), _patched(st, "verify", lambda *a, **k: 0), \
                _argv("--master", master, "--output", output, "--points", 10):
            _expect_exit(st.main)
        assert not output.exists()
    print("✓ ship-trim refuses a packed row that does not decode to the master's WKB")


def test_trim_packs_polygons_and_verifies_them_decoded():
    grid = [(12.9, 44.3), (13.0, 44.3), (13.0, 44.4), (12.9, 44.3)]
    off = [(12.9, 44.3), (13.000000000003, 44.3), (13.0, 44.4), (12.9, 44.3)]
    wkbs = {1: _codec_wkb([[grid]], multi=False), 2: _codec_wkb([[grid], [off]])}
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        master = directory / "master.sqlite"
        _write_db(master, """
            CREATE TABLE build_meta (key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE country (id INTEGER PRIMARY KEY, iso_country TEXT, source_iso TEXT, wkb BLOB);
        """, [("INSERT INTO build_meta VALUES (?, ?)", ("built", "test"))]
            + [("INSERT INTO country VALUES (?, 'ZZ', 'ZZ', ?)", (k, v)) for k, v in wkbs.items()])
        os.chmod(master, 0o444)
        output = directory / "ship.sqlite"
        with _patched(st, "verify", lambda *a, **k: 0), \
                _argv("--master", master, "--output", output, "--points", 10):
            st.main()
        conn = sqlite3.connect(output)
        stored = dict(conn.execute("SELECT id, wkb FROM country"))
        codec_meta = conn.execute(
            "SELECT value FROM build_meta WHERE key = ?", (st.POLYGON_CODEC_KEY,)).fetchone()
        conn.close()
        assert codec_meta == (f"compact-v{pc.VERSION}",), codec_meta
        assert all(pc.is_compact(blob) for blob in stored.values())
        assert {k: pc.to_wkb(v) for k, v in stored.items()} == wkbs
    print("✓ ship-trim packs polygon tables losslessly")


if __name__ == "__main__":
    test_fua_name_corrections_rename_only_names()
    test_fua_stay_country_follows_the_country_layer()
    test_fua_name_corrections_refuse_changed_preconditions()
    test_fua_name_manifest_holds_ids_only()
    test_fua_names_phase_needs_the_pinned_source_layer()
    test_shipped_fua_naming_matches_the_manifest()
    test_place_names_refuse_an_uncorrected_geocoder()
    test_english_alias_selection()
    test_english_alias_build_changes_nothing_else()
    test_country_topology_keeps_shared_borders_gap_free()
    test_country_tiles_cross_the_antimeridian()
    test_country_layer_phase_builds_and_checks()
    test_country_layer_refuses_unreviewed_differences()
    test_shipped_country_overrides_are_well_formed()
    test_shipped_country_layer_matches_its_audit()
    test_full_build_success_replaces_output_atomically()
    test_full_build_failure_keeps_earlier_output()
    test_partial_build_keeps_other_layers()
    test_comparison_rejects_ambiguous_probes()
    test_mixed_endian_multipolygon()
    test_encode_round_trip_uniform_le()
    test_antimeridian_bbox_and_segments()
    test_antimeridian_rtree_end_to_end()
    test_shipped_projected_layers_sit_on_the_source_grid()
    test_trim_binding_rules_match_resolver_sql()
    test_trim_city_by_name_shapes_run_the_real_query()
    test_trim_failed_run_leaves_no_output()
    test_trim_success_replaces_output_atomically()
    test_trim_refuses_master_aliases()
    test_polygon_codec_round_trips_byte_for_byte()
    test_polygon_codec_keeps_unencodable_blobs_and_rejects_malformed()
    test_trim_packs_polygons_and_verifies_them_decoded()
    test_city_layout_matches_the_rtree()
    test_city_layout_refuses_what_it_cannot_keep()
    test_polygon_codec_refuses_an_aliased_output()
    test_polygon_codec_refuses_journals_and_reads_uri_names()
    test_trim_round_trip_check_catches_a_corrupt_row()
    test_supplement_refuses_baseline_aliases()
    test_supplement_success_publishes_complete_output()
    test_supplement_failure_keeps_inputs_and_earlier_output()
    print("All geocoder-tooling checks passed.")
    sys.exit(0)
