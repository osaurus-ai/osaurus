#!/usr/bin/env bash
# Builds Packages/Vendor/OsaurusTEE/OsaurusTEEFFI.xcframework from the Rust crate beside it.
#
#   scripts/build-osaurus-tee.sh
#
# Needs rustup with the aarch64-apple-darwin, aarch64-apple-ios and aarch64-apple-ios-sim
# targets, and Xcode; cargo-about regenerates THIRD_PARTY_NOTICES.md. The crate's Cargo.lock
# pins every dependency (dcap-qvl does the quote verification). Each slice is a dynamic
# framework (see rust/Cargo.toml for why); the binaries are tracked with Git LFS (see
# .gitattributes), and the toolchain and lockfile digest are recorded in
# Packages/Vendor/OsaurusTEE.version.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/Packages/Vendor/OsaurusTEE"
CRATE="$PKG/rust"
NAME=OsaurusTEEFFI
OUT="$PKG/$NAME.xcframework"
VERSION="$(awk -F'"' '/^version/ {print $2; exit}' "$CRATE/Cargo.toml")"

export MACOSX_DEPLOYMENT_TARGET=14.0
export IPHONEOS_DEPLOYMENT_TARGET=17.0

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

plist() { # platform min-os-key min-os
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>$NAME</string>
  <key>CFBundleIdentifier</key><string>ai.osaurus.$NAME</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$1</string></array>
  <key>$2</key><string>$3</string>
</dict>
</plist>
EOF
}

build() { # target install-name
  rustup target add "$1" >/dev/null
  cargo rustc --manifest-path "$CRATE/Cargo.toml" --locked --release --lib --target "$1" \
    -- -C "link-arg=-Wl,-install_name,$2"
  echo "$CRATE/target/$1/release/libosaurus_tee_ffi.dylib"
}

headers() { # dest
  mkdir -p "$1/Headers" "$1/Modules"
  cp "$CRATE/include/$NAME.h" "$1/Headers/"
  cp "$CRATE/include/module.modulemap" "$1/Modules/"
}

# macOS: versioned bundle.
MAC="$WORK/macos/$NAME.framework"
DYLIB="$(build aarch64-apple-darwin "@rpath/$NAME.framework/Versions/A/$NAME" | tail -1)"
mkdir -p "$MAC/Versions/A/Resources"
cp "$DYLIB" "$MAC/Versions/A/$NAME"
headers "$MAC/Versions/A"
plist MacOSX LSMinimumSystemVersion "$MACOSX_DEPLOYMENT_TARGET" > "$MAC/Versions/A/Resources/Info.plist"
ln -s A "$MAC/Versions/Current"
for link in "$NAME" Headers Modules Resources; do ln -s "Versions/Current/$link" "$MAC/$link"; done

# iOS device and simulator: flat bundles.
ARGS=(-framework "$MAC")
for target in aarch64-apple-ios aarch64-apple-ios-sim; do
  FW="$WORK/$target/$NAME.framework"
  DYLIB="$(build "$target" "@rpath/$NAME.framework/$NAME" | tail -1)"
  mkdir -p "$FW"
  cp "$DYLIB" "$FW/$NAME"
  headers "$FW"
  plist "$([ "$target" = aarch64-apple-ios ] && echo iPhoneOS || echo iPhoneSimulator)" \
    MinimumOSVersion "$IPHONEOS_DEPLOYMENT_TARGET" > "$FW/Info.plist"
  ARGS+=(-framework "$FW")
done

for fw in "${ARGS[@]}"; do
  [ "$fw" = -framework ] && continue
  codesign --force --sign - --timestamp=none "$fw" >/dev/null
done
rm -rf "$OUT"
xcodebuild -create-xcframework "${ARGS[@]}" -output "$OUT" >/dev/null

if command -v cargo-about >/dev/null; then
  (cd "$CRATE" && cargo about generate --locked --fail -c about.toml -m Cargo.toml \
    about/notices.hbs -o "$PKG/THIRD_PARTY_NOTICES.md")
else
  echo "cargo-about not installed; THIRD_PARTY_NOTICES.md not regenerated" >&2
fi

printf 'rustc %s\nCargo.lock sha256 %s\n' \
  "$(rustc --version | awk '{print $2}')" \
  "$(shasum -a 256 "$CRATE/Cargo.lock" | awk '{print $1}')" \
  > "$ROOT/Packages/Vendor/OsaurusTEE.version"
echo "built $OUT"
