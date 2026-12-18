# Stats globe textures

`TravelLog/Resources/globe-day.ktxz` (light appearance) and `globe-night.ktxz`
(dark) are stylized maps, not photographs: neutral land and sea and the
lakes, so the visited countries the app draws in its accent colour are the
only colour on the globe.

- **Source:** Natural Earth 1:10m, 1:50m and 1:110m (public domain).
- **Fills only:** the textures hold land, sea and lake colours. Every border
  and coastline is drawn by the app as crisp screen-space lines from
  `countries.geojson` (`GlobeBaseBorders`), so the lines stay sharp at every
  zoom while the magnified fills soften. `--lines` bakes them in instead.
- **Levels:** every mip level is drawn on its own: 8192 and 4096 from 1:10m,
  2048 from 1:50m, 1024 and 512 from 1:110m, smaller ones box-filtered.
- **Format:** ASTC 8x8 (flat fills), 8192 x 4096 with the full chain to 1 x 1,
  equirectangular, North Pole on row 0 (`GlobeTextureFile`). Each level is
  LZFSE-compressed on its own behind the KTX 1 header (`pack_ktx.py`): about
  0.5 MB per file instead of 11 MB, and a view decodes only the levels it uploads.

Rebuild with `scripts/globe/build.sh WORK_DIR [--previews]`; colours and line
weights are `STYLES` and `LEVELS` in `stylized_textures.py`.
`scripts/globe/render-previews.sh OUT_DIR` renders the app's own globe code
offscreen on the Mac (no simulator) and prints its memory.
