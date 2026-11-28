#!/usr/bin/env python3
"""
Export the country layer's input (`build-geocoder-db.py --phase=1g
--country-input`) from an Overture Maps divisions release.

Overture's `division_area` rows of subtype `country` and `dependency` are
OpenStreetMap boundary relations with an ISO 3166-1 code (ODbL), each as
one land area and one territorial area out to the 12-mile limit. This keeps
the territorial area (the land area where a country has no sea), so a stay
on a beach or a pier is inside its country, and writes it as the GeoJSON
sequence osmium would export: `boundary`, `admin_level`,
`ISO3166-1:alpha2` and the source relation's `@id`.

Needs DuckDB with its spatial extension (`pip install duckdb`); the
geocoder build itself stays stdlib-only. Download the release's
`theme=divisions/type=division_area` Parquet files first (see
scripts/REBUILD_GEOCODER.md, Country layer).

Usage:
    python3 scripts/export-country-boundaries.py /path/division_area/ countries.geojsonseq
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("parquet_dir", type=Path, help="Directory of division_area Parquet files")
    parser.add_argument("output", type=Path, help="GeoJSON sequence to write")
    args = parser.parse_args()

    import duckdb  # noqa: PLC0415 (only this exporter needs it)

    con = duckdb.connect()
    con.execute("INSTALL spatial; LOAD spatial;")
    rows = con.execute(
        """
        SELECT country, subtype, ST_AsGeoJSON(geometry),
               list_filter(sources, lambda s: s.dataset = 'OpenStreetMap' AND s.property = '')[1].record_id
        FROM read_parquet(?)
        WHERE subtype IN ('country', 'dependency') AND is_territorial
        ORDER BY country, subtype
        """,
        [str(args.parquet_dir / "*.parquet")],
    ).fetchall()
    codes = [row[0] for row in rows]
    if len(set(codes)) != len(codes):
        raise SystemExit("More than one territorial area for a code; check the release")
    tmp = args.output.with_name(args.output.name + ".tmp")
    with open(tmp, "w", encoding="utf-8") as out:
        for code, subtype, geometry, relation in rows:
            if not relation:
                raise SystemExit(f"{code}: no OpenStreetMap source geometry")
            props = {
                "boundary": "administrative",
                "admin_level": "2" if subtype == "country" else "3",
                "ISO3166-1:alpha2": code,
                "@type": "relation",
                "@id": relation,
            }
            out.write(json.dumps({"type": "Feature", "properties": props,
                                  "geometry": json.loads(geometry)}, separators=(",", ":")) + "\n")
    tmp.replace(args.output)
    print(f"Wrote {len(rows)} country and dependency areas to {args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
