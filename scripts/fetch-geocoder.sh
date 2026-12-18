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

fetch Geocoder.sqlite 591f60eef92ad89449fb60290b387da32d5b61c8acf12391879cc36de79e95bb "78 MB" Geocoder-591f60ee.sqlite
fetch PlaceNames.sqlite 2f93fc80cbeb28547818cde91e0f66c6f4465b5ef9abfbdddf3482d719144da6 "6 MB" PlaceNames-2f93fc80.sqlite
