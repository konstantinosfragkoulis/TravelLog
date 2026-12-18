#!/bin/bash
# Rebuilds the Stats globe's textures (TravelLog/Resources/globe-*.ktxz) from
# Natural Earth vectors (public domain): stylized, not photographic.
#
#   scripts/globe/build.sh WORK_DIR [--previews]
#
# Drawing needs Python 3 with Pillow, pyshp and NumPy (any machine; a Linux
# box is fine, copy the level PNGs back). Packing needs macOS: Xcode's
# TextureConverter compresses each level to ASTC 8x8 (flat fills need no more).
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
WORK=${1:?usage: build.sh WORK_DIR [--previews]}
PREVIEWS=()
[ "${2:-}" = "--previews" ] && PREVIEWS=(--previews --countries "$WORK/ne/ne_50m_admin_0_countries/ne_50m_admin_0_countries.shp")
PYTHON=${PYTHON:-python3}

mkdir -p "$WORK/ne"
for scale in 10m 50m 110m; do
    for layer in physical/ne_${scale}_land physical/ne_${scale}_lakes physical/ne_${scale}_coastline \
                 cultural/ne_${scale}_admin_0_boundary_lines_land; do
        name=$(basename "$layer")
        [ -s "$WORK/ne/$name.zip" ] || curl -fsSL --retry 3 -o "$WORK/ne/$name.zip" "https://naciscdn.org/naturalearth/$scale/$layer.zip"
        mkdir -p "$WORK/ne/$name" && unzip -oq "$WORK/ne/$name.zip" -d "$WORK/ne/$name"
    done
done
if [ ${#PREVIEWS[@]} -gt 0 ]; then
    name=ne_50m_admin_0_countries
    [ -s "$WORK/ne/$name.zip" ] || curl -fsSL --retry 3 -o "$WORK/ne/$name.zip" "https://naciscdn.org/naturalearth/50m/cultural/$name.zip"
    mkdir -p "$WORK/ne/$name" && unzip -oq "$WORK/ne/$name.zip" -d "$WORK/ne/$name"
fi

# Light appearance: slate. Dark: ink. Levels 8192 ... 512 drawn, the rest
# box-filtered down to 1 x 1.
"$PYTHON" "$REPO/scripts/globe/stylized_textures.py" "$WORK/ne" "$WORK/levels" --styles slate,ink \
    ${PREVIEWS[@]+"${PREVIEWS[@]}"}
"$PYTHON" - "$WORK/levels" <<'PY'
import sys
from PIL import Image
for style in ("slate", "ink"):
    image = Image.open(f"{sys.argv[1]}/{style}/L512.png")
    w, h = image.size
    while (w, h) != (1, 1):
        w, h = max(w // 2, 1), max(h // 2, 1)
        image = image.resize((w, h), Image.BOX)
        image.save(f"{sys.argv[1]}/{style}/L{w}x{h}.png")
PY

python3 "$REPO/scripts/globe/pack_ktx.py" "$WORK/levels/slate" "$REPO/TravelLog/Resources/globe-day.ktxz" --format ASTC8x8
python3 "$REPO/scripts/globe/pack_ktx.py" "$WORK/levels/ink" "$REPO/TravelLog/Resources/globe-night.ktxz" --format ASTC8x8
