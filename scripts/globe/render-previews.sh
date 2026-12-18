#!/bin/bash
# Renders the Stats globe offscreen on the Mac with the app's own renderer
# (no simulator): builds scripts/globe/harness against the app's globe
# files and writes PNGs plus a memory report.
#
#   scripts/globe/render-previews.sh OUTPUT_DIR [ISO codes, comma separated] [one shot]
#
# With one shot (for example dark-zoom-islands) only that frame renders, so
# the process footprint it prints is that state alone.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${1:?usage: render-previews.sh OUTPUT_DIR [CODES]}
CODES=${2:-BR,CA,ZA,AU}
ONLY=${3:-}
BUILD="$OUT/harness-build"
mkdir -p "$BUILD"

APP="$REPO/TravelLog"
xcrun --sdk macosx swiftc -O -swift-version 6 -default-isolation MainActor \
    -enable-upcoming-feature MemberImportVisibility \
    -enable-upcoming-feature InferIsolatedConformances \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -target arm64-apple-macos26.0 -module-name GlobeHarness -o "$BUILD/GlobeHarness" \
    "$REPO/scripts/globe/harness/main.swift" \
    "$APP/Views/Map/GlobeCamera.swift" \
    "$APP/Views/Map/GlobeOverlay.swift" \
    "$APP/Views/Map/GlobeRenderer.swift" \
    "$APP/Views/Map/GlobeShaders.swift" \
    "$APP/Views/Map/GlobeTextureFile.swift" \
    "$APP/Services/Geography/CountryPolygonProvider.swift"

# A command-line tool's main bundle is its folder: the resources sit beside it.
for resource in countries.geojson globe-day.ktxz globe-night.ktxz; do
    ln -sf "$APP/Resources/$resource" "$BUILD/$resource"
done
"$BUILD/GlobeHarness" "$OUT" "$CODES" ${ONLY:+"$ONLY"}
