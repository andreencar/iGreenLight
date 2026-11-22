#!/bin/sh
# Builds and runs the Spatial Fill comparison harness. Arguments go to the harness (--help lists them).
#   scripts/spatial-fill/run.sh
#   scripts/spatial-fill/run.sh --frames ~/Pictures/captures --out /tmp/sf
set -e
root="$(cd "$(dirname "$0")/../.." && pwd)"
bin="$root/build/spatial-fill-harness"
mkdir -p "$root/build"
xcrun swiftc -O -o "$bin" "$root/scripts/spatial-fill/main.swift" "$root/Sources/Render/SpatialFill.swift"
cd "$root"
exec "$bin" "$@"
