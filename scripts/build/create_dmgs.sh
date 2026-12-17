#!/usr/bin/env bash
set -euo pipefail

# Build a signed DMG for one distribution variant.
#
#   DMG_VARIANT=light (default)  build_output/Osaurus.app
#                                -> build_output/Osaurus-${VERSION}.dmg (+ Osaurus.dmg copy)
#                                UDZO (zlib): the ~70 MB app compresses well.
#   DMG_VARIANT=full             build_output/full/Osaurus.app
#                                -> build_output/Osaurus-${VERSION}-full.dmg
#                                ULFO (lzfse): the bundled JANG_6M weights are
#                                incompressible, so zlib would spend minutes
#                                for no size gain; lzfse is the fast path.
#
# Only the light DMG feeds Sparkle/Homebrew (see generate_and_deploy_appcast.sh).
#
# Local preview of the install window, from any built app and without a
# Developer ID. Outputs land in ./build_output, so run it from a scratch
# directory:
#
#   cd "$(mktemp -d)" && VERSION=preview DMG_SKIP_SIGN=1 \
#     APP_PATH=/Applications/Osaurus.app bash <repo>/scripts/build/create_dmgs.sh
#
# The window art is assets/dmg-bg.tiff, rendered by
# scripts/design-handoff/build-dmg-background.swift. The window size and icon
# positions below must match the layout constants in that script.

: "${VERSION:?VERSION is required}"
DMG_SKIP_SIGN="${DMG_SKIP_SIGN:-0}"
if [[ "$DMG_SKIP_SIGN" != "1" ]]; then
  : "${DEVELOPER_ID_NAME:?DEVELOPER_ID_NAME is required}"
fi

DMG_VARIANT="${DMG_VARIANT:-light}"
WORKSPACE="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"

case "$DMG_VARIANT" in
  light)
    APP_PATH="${APP_PATH:-build_output/Osaurus.app}"
    DMG_PATH="build_output/Osaurus-${VERSION}.dmg"
    DMG_FORMAT="UDZO"
    ;;
  full)
    APP_PATH="${APP_PATH:-build_output/full/Osaurus.app}"
    DMG_PATH="build_output/Osaurus-${VERSION}-full.dmg"
    DMG_FORMAT="ULFO"
    ;;
  *)
    echo "ERROR: DMG_VARIANT must be 'light' or 'full' (got '${DMG_VARIANT}')" >&2
    exit 1
    ;;
esac

if [[ ! -d "$APP_PATH" ]]; then
  echo "ERROR: app not found at ${APP_PATH}" >&2
  exit 1
fi

if ! command -v create-dmg >/dev/null 2>&1; then
  brew install create-dmg
fi

# create-dmg expects a source folder containing only the app so the DMG
# root does not pick up sibling build artifacts.
STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
ditto "$APP_PATH" "${STAGING}/Osaurus.app"

mkdir -p "$(dirname "$DMG_PATH")"

# The mounted volume wears the app's own icon, so it can never drift from it.
VOLICON_ARGS=()
ICON_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "${APP_PATH}/Contents/Info.plist" 2>/dev/null || echo AppIcon)"
ICON_PATH="${APP_PATH}/Contents/Resources/${ICON_NAME%.icns}.icns"
if [[ -f "$ICON_PATH" ]]; then
  VOLICON_ARGS=(--volicon "$ICON_PATH")
else
  echo "::warning::No app icon at ${ICON_PATH}; the volume keeps the generic disk icon."
fi

# create-dmg styles the window by scripting Finder, which occasionally times
# out on CI runners. Retry before giving up on the styled window.
for attempt in 1 2 3; do
  rm -f "$DMG_PATH" "$(dirname "$DMG_PATH")"/rw.*."$(basename "$DMG_PATH")"
  if create-dmg \
    --background "${WORKSPACE}/assets/dmg-bg.tiff" \
    --volname "Osaurus" \
    ${VOLICON_ARGS[@]+"${VOLICON_ARGS[@]}"} \
    --window-pos 200 120 \
    --window-size 520 640 \
    --icon-size 128 \
    --text-size 13 \
    --icon "Osaurus.app" 260 182 \
    --hide-extension "Osaurus.app" \
    --app-drop-link 260 432 \
    --format "$DMG_FORMAT" \
    "$DMG_PATH" \
    "$STAGING" && [[ -f "$DMG_PATH" ]]; then
    break
  fi
  echo "create-dmg attempt ${attempt} failed"
done

if [[ ! -f "$DMG_PATH" ]]; then
  echo "::warning::create-dmg failed three times; shipping an unstyled DMG (no background or icon layout)."
  hdiutil create -volname "Osaurus" \
    -srcfolder "$STAGING" \
    -ov -format "$DMG_FORMAT" \
    "$DMG_PATH"
fi

if [[ "$DMG_SKIP_SIGN" == "1" ]]; then
  echo "DMG_SKIP_SIGN=1: leaving ${DMG_PATH} unsigned (preview only)"
else
  # Normalize identity: allow DEVELOPER_ID_NAME with or without the product prefix
  CODE_SIGN_IDENTITY_VALUE="${DEVELOPER_ID_NAME}"
  if [[ "${CODE_SIGN_IDENTITY_VALUE}" != Developer\ ID\ Application:* ]]; then
    CODE_SIGN_IDENTITY_VALUE="Developer ID Application: ${CODE_SIGN_IDENTITY_VALUE}"
  fi

  codesign --force --sign "${CODE_SIGN_IDENTITY_VALUE}" "$DMG_PATH"
fi

if [[ "$DMG_VARIANT" == "light" ]]; then
  cp "$DMG_PATH" "build_output/Osaurus.dmg"
fi

echo "Created ${DMG_VARIANT} DMG at ${DMG_PATH} ($(stat -f %z "$DMG_PATH") bytes, ${DMG_FORMAT})"
