#!/bin/sh
# Downloads the offline databases into TravelLog/Resources: the geocoder (Geocoder.sqlite) and the
# place-name table (PlaceNames.sqlite). Both ship as release assets; the geocoder is larger than
# GitHub's per-file limit. Building them from public data instead takes the full pipeline in
# scripts/REBUILD_GEOCODER.md, and scripts/build-place-names.py.
set -eu

RELEASE="https://github.com/konstantinosfragkoulis/TravelLog/releases/download/geocoder-a9e4fceb"

root="$(cd "$(dirname "$0")/.." && pwd)"

# fetch <file name> <sha256> <size> [asset name]: a rebuilt table ships as a new asset name, so
# older checkouts keep the asset their checksum pins.
fetch() {
    name="$1" sha256="$2" size="$3" asset="${4:-$1}"
    dest="$root/TravelLog/Resources/$name"

    if [ -f "$dest" ] && [ "$(shasum -a 256 "$dest" | cut -d' ' -f1)" = "$sha256" ]; then
        echo "$name is already up to date."
        return
    fi

    tmp="$dest.download"
    trap 'rm -f "$tmp"' EXIT
    echo "Downloading $name (about $size)..."
    curl --fail --location --progress-bar --output "$tmp" "$RELEASE/$asset"

    actual="$(shasum -a 256 "$tmp" | cut -d' ' -f1)"
    if [ "$actual" != "$sha256" ]; then
        echo "Checksum mismatch for $name: expected $sha256, got $actual" >&2
        exit 1
    fi
    mv "$tmp" "$dest"
    trap - EXIT
    echo "Saved $dest"
}

fetch Geocoder.sqlite b948f574b637c3656f46d4036f95367c0a9de2fc86e3f696025938b47aa32a2e "123 MB" Geocoder-b948f574.sqlite
fetch PlaceNames.sqlite 5b85a6c179940d8b8d75d73d1d2f547199708546bcd8dc1ceca698fb9cc1b179 "6 MB" PlaceNames-5b85a6c1.sqlite
