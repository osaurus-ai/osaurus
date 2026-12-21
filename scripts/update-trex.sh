#!/usr/bin/env bash
# Vendors the TREX Swift SDK (TrexLM + dynamic TrexFFI.xcframework) into Packages/Vendor/TrexLM.
#
#   scripts/update-trex.sh --local ~/trex          # a TREX checkout whose XCFramework is built
#   scripts/update-trex.sh --remove                # back to a vMLX-only build
#
# Build the XCFramework in the TREX checkout first, as a dynamic framework:
#   LINKAGE=dynamic scripts/build-xcframework.sh
# (osaurus already links osaurus-sync's Rust static library next to C++ and Objective-C code; a
# second Rust static library exceeds ld's compact-unwind personality limit.)
# Packages/Vendor/TrexLM is not tracked: TREX is a separate, private repository, so its
# sources and binaries never enter this one. OsaurusCore's Package.swift links TrexLM only
# when Packages/Vendor/TrexLM/Package.swift exists; without it the app builds with vMLX
# only. The source commit is recorded in Packages/Vendor/TrexLM/VENDORED.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/Packages/Vendor/TrexLM"

usage() {
  sed -n '2,11p' "$0" >&2
  exit 2
}

[ $# -ge 1 ] || usage
case "$1" in
  --remove)
    rm -rf "$DEST"
    echo "removed $DEST (vMLX-only build)"
    exit 0
    ;;
  --local)
    [ $# -eq 2 ] || usage
    SRC="$(cd "$2" && pwd)"
    ;;
  *) usage ;;
esac

PKG="$SRC/bindings/swift"
for f in Package.swift Sources/TrexLM Sources/TrexBindings/Generated/TrexBindings.swift TrexFFI.xcframework/Info.plist; do
  [ -e "$PKG/$f" ] || { echo "missing $PKG/$f (run LINKAGE=dynamic scripts/build-xcframework.sh in $SRC)" >&2; exit 1; }
done

[ -d "$PKG/TrexFFI.xcframework/macos-arm64/TrexFFI.framework" ] || {
  echo "$PKG/TrexFFI.xcframework is not the dynamic framework; rebuild it with LINKAGE=dynamic scripts/build-xcframework.sh" >&2
  exit 1
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/TrexLM"
# The package as TREX ships it, minus build output.
(cd "$PKG" && tar --exclude .build --exclude .swiftpm -cf - .) | (cd "$WORK/TrexLM" && tar -xf -)
printf 'source %s%s\nvendored %s\n' \
  "$(git -C "$SRC" rev-parse HEAD)" \
  "$(git -C "$SRC" diff --quiet -- bindings crates || echo ' (dirty)')" \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$WORK/TrexLM/VENDORED"

rm -rf "$DEST"
mkdir -p "$(dirname "$DEST")"
mv "$WORK/TrexLM" "$DEST"
echo "vendored TrexLM from $SRC ($(head -1 "$DEST/VENDORED"))"
du -sh "$DEST/TrexFFI.xcframework"
