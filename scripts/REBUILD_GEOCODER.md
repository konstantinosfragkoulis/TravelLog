# Geocoder rebuild

Use Python 3.10 or later, `osmium-tool`, the intended planet PBF, the Overture divisions release (Country layer), the local Wikidata island CSVs, and a **full master**. Never rebuild from the trimmed bundle. Keep masters/intermediates outside synchronized `TravelLog/`; keep off-machine backups of the master and the CSVs because both are gitignored. Scripts own constants, phase inputs, and validation details.

## First master

Neither the master nor the Wikidata CSVs are in the repository; the released `Geocoder.sqlite` is a trimmed bundle and cannot be a starting point. A first master needs:

1. The OSM places extract: run the `osmium` steps under **OSM rebuild** to produce `$G/places.geojsonseq`.
2. The GHS-UCDB R2024A GeoPackage (`GHS_UCDB_GLOBE_R2024A.gpkg`), downloaded by hand from the GHSL site.
3. A full build, which downloads GeoNames, Natural Earth and GHS-FUA itself: `python3 scripts/build-geocoder-db.py --output="$G/Geocoder.master.sqlite" --osm-input="$G/places.geojsonseq" --ucdb-input=/path/GHS_UCDB_GLOBE_R2024A.gpkg`.
4. The two Wikidata CSVs (the query is under **Island supplement**), then that supplement with that master as `--baseline`; the supplemented output becomes the master.

Then follow **Verification** and **Promotion**.

## OSM rebuild

From the repository root, with fresh output paths:

```sh
G=.build-cache/geocoder
mkdir -p "$G"
osmium fileinfo --extended /path/to/planet.osm.pbf
osmium tags-filter /path/to/planet.osm.pbf \
    nwr/place=neighbourhood,suburb,quarter,island -o "$G/places.pbf"
osmium export "$G/places.pbf" --geometry-types=point,polygon \
    -a id,type -f geojsonseq -o "$G/places.geojsonseq"
cp "$G/Geocoder.master.sqlite" "$G/Geocoder.sqlite.new"
chmod u+w "$G/Geocoder.sqlite.new"
python3 scripts/build-geocoder-db.py --phase=1e --wipe-supplement \
    --osm-input="$G/places.geojsonseq" --output="$G/Geocoder.sqlite.new"
```

Keep `nwr` to retain polygon neighbourhoods and `-a id,type` for supplement identity. Require `Phase 1E complete`; missing input can skip the phase. Always supplement afterward: Phase 1E replaces OSM tables. `--phase=all` also rebuilds non-OSM layers and needs their inputs, including GHS-UCDB; read the builder before using it.

### Island supplement

Prepare two ID files from `scripts/wikidata-island-{relations,ways}.csv`: numeric `osm_rel` values prefixed `r`, numeric `osm_way` values prefixed `w`, one per line. Extract from the same PBF; the supplement excludes baseline IDs. Fresh CSVs can be queried from Wikidata island/subclass Q23442 using P402 for relations and P10689 for ways; verify CSV headers before replacing the existing CSVs.

```sh
osmium getid /path/to/planet.osm.pbf --id-file=/path/rel-ids.txt \
    -r -t -o "$G/relations.pbf"
osmium export "$G/relations.pbf" -a id,type -f geojson -o "$G/relations.geojson"
osmium getid /path/to/planet.osm.pbf --id-file=/path/way-ids.txt \
    -r -t -o "$G/ways.pbf"
osmium export "$G/ways.pbf" -a id,type -f geojson -o "$G/ways.geojson"
python3 scripts/supplement-islands.py --variant F \
    --baseline "$G/Geocoder.sqlite.new" --output="$G/Geocoder.sqlite.F" \
    --candidates "$G/relations.geojson" --candidates-ways "$G/ways.geojson"
```

## Country layer

A stay's country comes from the `country` layer (phase 1G) before the admin-1 polygons and the nearest city. Its input is OpenStreetMap's country and dependency boundary relations out to the territorial-sea limit, as the Overture Maps divisions release publishes them (ODbL 1.0, © OpenStreetMap contributors, Overture Maps Foundation; credited in `THIRD_PARTY_NOTICES.md`, `build_meta.licence` and Settings → Data Sources). Download the release's `theme=divisions/type=division_area` Parquet files (about 4.8 GB for 2026-11-18.0) from `s3://overturemaps-us-west-2/release/<release>/`, then export and build:

```sh
python3 -m venv "$G/venv" && "$G/venv/bin/pip" install duckdb
"$G/venv/bin/python" scripts/export-country-boundaries.py /path/division_area "$G/countries.geojsonseq"
python3 scripts/build-geocoder-db.py --phase=1g \
    --country-input="$G/countries.geojsonseq" --output="$G/Geocoder.sqlite.new"
```

The builder keeps one feature per ISO code, simplifies the borders topologically (each border shared by two countries is simplified once, at 0.0005°, so neighbours keep identical vertices and no point falls in a gap or an overlap; coasts and sea limits at 0.002°), and tiles the result on an 8° grid split down to 1/64° while a tile holds more than 400 vertices. Rows are looked up in id order: the smaller feature first, so a territory inside its sovereign's relation wins there.

`scripts/country-layer-overrides.json` is the reviewed worldview, shared with `build-countries-10m.py` (the globe): `store_as` maps a source code to the code stays store (French overseas regions are FR, Bonaire NL, Svalbard NO, as admin-1 has them); `defer` leaves the source's disputed-area codes to admin-1; `defer_admin1` puts admin-1 polygons first where admin-1's country stands (Crimea RU; Western Sahara as admin-1 assigns it, id 55 EH and 56-57 MA); `prefer` orders overlapping features. The build compares the layer with GeoNames' city countries, the admin-1 layer and the globe, and fails on any difference the overrides' expected tables do not list by id, or on a listed one that no longer differs. Review a failure; never relist blindly. When the layer's contract changes, bump `COUNTRY_LAYER_POLICY_VERSION`, `GeocodeResolver.expectedCountryLayerPolicy` and the backfill key together; also bump `policy_version` in the overrides when the worldview changes. Phase 1G records the source and overrides digests, the tolerances, the feature, row and vertex counts, the layer digest and the city audit in `build_meta`. After it, run phase 1D-names: metro parts take their stays' country from it.

## Cross-border metro names

GHS-FUA names every country's part of a cross-border urban area after the area's main core, so a part can carry a foreign city's name (San Diego's part is "Tijuana"). `scripts/fua-name-corrections.json` renames those parts. It holds ids only (eFUA id, ISO code, GeoNames anchor and core ids); the build derives every name and point from the pinned sources, reading places outside the city table from the GeoNames dump (`allCountries.zip`, cached or downloaded). Phase 1D applies it to every fresh layer. `--phase=1d-names` applies it to a master's existing source layer without rebuilding the geometry, because a newer SQLite can round R*Tree bounds differently; it first puts back the names an earlier pass replaced, so it can be rerun. Both give every part `stay_iso`, the country its stays store (the majority of the part by the country layer; a kept part files its stays in its core's country, so its own side takes no metro from it), check every entry against the source, the city table and the country layer, and refuse any part named like a foreign city near it that neither the corrections nor `reviewed_kept` cover. A failure means re-reviewing the manifest, not loosening its checks. `--fua-names-report=<path>` writes the readable rename list with names; keep it out of the repository.

The build records `fua_naming_policy_version`, the manifest's SHA-256, a digest of the renamed layer, a digest of `stay_iso` and `fua_superseded_name`, which lists the replaced names for the app's late-import repair. `fua_layer_sha256` stays the source layer's digest. When the policy version or the renames change, also bump the backfill key and `GeocodeResolver.expectedMetroNamingPolicy` together. `build-place-names.py` refuses a geocoder built before policy 2.

## Verification

Check supplemented `.F`, not `.new`: SQLite `integrity_check = ok`, `journal_mode = delete`, supplement marker `variant=F`, and `python3 scripts/test-geocoder-tooling.py`. Require no out-of-range/globe-spanning OSM R*Tree rows. Preserve all untouched layer contents/metadata in an OSM-only rebuild; counts alone are insufficient. Investigate lost islands, including those supplied by the missing-tag supplement. Do not change pinned expectations just to pass.

### Resolver comparison

The trim also packs the bundle: polygons into a lossless compact encoding and the cities into `city_v2`, a table that returns the R*Tree's rows in the R*Tree's order (`scripts/geocoder_city_layout.py`). The app reads both layouts. Its verifier runs each resolver statement in its R*Tree form on the master and its compact form on the output. Trim the candidate and require zero sampled ordered-query mismatches. A failed trim deletes its `--output`, so chain every copy of it with `&&`. Keep the original bundle outside `TravelLog/`:

```sh
cp TravelLog/Resources/Geocoder.sqlite "$G/original.ship.sqlite" &&
python3 scripts/ship-trim-geocoder.py \
    --master "$G/Geocoder.sqlite.F" --output "$G/candidate.ship.sqlite"
```

Run `GeocoderSnapshotDumpTests` once with each bundle and distinct outputs (install the candidate with `cp "$G/candidate.ship.sqlite" TravelLog/Resources/Geocoder.sqlite`), then restore the original:

```sh
xcodebuild test -project TravelLog.xcodeproj -scheme TravelLog \
    -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
    -only-testing:TravelLogTests/GeocoderSnapshotDumpTests \
    TEST_RUNNER_TRAVELLOG_GEOCODER_DUMP=1 \
    TEST_RUNNER_GEOCODER_DUMP_INPUT=/path/probe.tsv \
    TEST_RUNNER_GEOCODER_DUMP_OUTPUT=/path/resolved.tsv
python3 scripts/compare-geocoder-dumps.py baseline.tsv candidate.tsv apt,island,lost,20
```

Input TSV: label, latitude, longitude. Include stays/pings, dateline probes, and remote points inside islands supplied by the missing-tag supplement. Verify the expected island name against the baseline before comparing the candidate. OSM-only rebuilds must preserve country/admin/metro/locality output; adjudicate island/sub-locality changes. Intentionally rebuilt urban-centre data also needs `HomeShapeTests` against the candidate.

## Promotion

Preserve the previous master before replacing it with verified `.F`; back up the new master off-machine. Generate the bundled copy:

```sh
python3 scripts/ship-trim-geocoder.py \
    --master "$G/Geocoder.master.sqlite" --output="$G/Geocoder.ship.sqlite" &&
cp "$G/Geocoder.ship.sqlite" TravelLog/Resources/Geocoder.sqlite
```

Publish the bundle as a new asset named `Geocoder-<first 8 hex of its SHA-256>.sqlite` on the `geocoder-a9e4fceb` release (keep the old assets for older checkouts), then pin its checksum, size and name in `scripts/fetch-geocoder.sh` and run the script to check the download. Bump the current `offlineGeocoderBackfillCompletedKey` suffix in `AppDelegate` when changed coverage requires existing installs to heal. Build and check the bundle, affected/known-good trips, and backfill completion on device before retiring backups. New resolver queries, and new parameters in existing ones, need bindings in the trim verifier; it refuses to trim until the declared parameter counts match.
