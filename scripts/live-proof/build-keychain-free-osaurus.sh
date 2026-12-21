#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

if [[ $# -ne 2 ]]; then
  echo "usage: $0 /absolute/DerivedData com.dinoki.osaurus.uniqueproofid" >&2
  exit 64
fi

DERIVED_DATA="$1"
BUNDLE_ID="$2"

if [[ "$DERIVED_DATA" != /* ]]; then
  echo "DerivedData path must be absolute: $DERIVED_DATA" >&2
  exit 64
fi
if [[ ! "$BUNDLE_ID" =~ ^com\.dinoki\.osaurus\.[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then
  echo "proof bundle id must be a unique com.dinoki.osaurus.* domain: $BUNDLE_ID" >&2
  exit 64
fi

mkdir -p "$(dirname "$DERIVED_DATA")"

echo "derived_data=$DERIVED_DATA"
echo "configuration=Release"
echo "code_coverage=disabled"
echo "build_jobs=2"
echo "xcode_signing=disabled"
echo "bundle_seal=ad-hoc-keychain-free"
echo "bundle_id=$BUNDLE_ID"
echo "user_defaults_domain=$BUNDLE_ID"

TEMP_SECRETS=0
if [[ ! -f "$ROOT/App/osaurus/Secrets.xcconfig" ]]; then
  : > "$ROOT/App/osaurus/Secrets.xcconfig"
  TEMP_SECRETS=1
fi
cleanup_secrets() {
  if [[ "$TEMP_SECRETS" == "1" ]]; then
    rm -f "$ROOT/App/osaurus/Secrets.xcconfig"
  fi
}
trap cleanup_secrets EXIT

env \
  DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}" \
  xcodebuild \
    -workspace "$ROOT/osaurus.xcworkspace" \
    -scheme osaurus-cli \
    -configuration Release \
    -jobs 4 \
    -skipPackagePluginValidation \
    -skipMacroValidation \
    -derivedDataPath "$DERIVED_DATA" \
    ENABLE_CODE_COVERAGE=NO \
    CLANG_COVERAGE_MAPPING=NO \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY= \
    ENABLE_USER_SCRIPT_SANDBOXING=NO \
    build

env \
  DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}" \
  OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS=1 \
  xcodebuild \
    -workspace "$ROOT/osaurus.xcworkspace" \
    -scheme osaurus \
    -configuration Release \
    -jobs 4 \
    -skipPackagePluginValidation \
    -skipMacroValidation \
    -derivedDataPath "$DERIVED_DATA" \
    ENABLE_CODE_COVERAGE=NO \
    CLANG_COVERAGE_MAPPING=NO \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY= \
    AD_HOC_CODE_SIGNING_ALLOWED=NO \
    ENABLE_USER_SCRIPT_SANDBOXING=NO \
    PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
    build

APP="$DERIVED_DATA/Build/Products/Release/osaurus.app"
BIN="$APP/Contents/MacOS/osaurus"

if [[ ! -x "$BIN" ]]; then
  echo "missing built app executable: $BIN" >&2
  exit 66
fi

BUILT_BUNDLE_ID="$(
  /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist"
)"
if [[ "$BUILT_BUNDLE_ID" != "$BUNDLE_ID" ]]; then
  echo "built bundle id mismatch: expected $BUNDLE_ID, got $BUILT_BUNDLE_ID" >&2
  exit 65
fi

CLI="$DERIVED_DATA/Build/Products/Release/osaurus-cli"
if [[ ! -x "$CLI" ]]; then
  echo "missing built CLI executable: $CLI" >&2
  exit 66
fi
mkdir -p "$APP/Contents/Helpers"
cp "$CLI" "$APP/Contents/Helpers/osaurus"
"$ROOT/scripts/build/strip_luxtts_g2p.sh" "$APP"

# Ensure dynamic TrexFFI.framework is embedded when TrexLM is vendored.
TREX_FW_SRC=""
for candidate in \
  "$DERIVED_DATA/Build/Products/Release/TrexFFI.framework" \
  "$DERIVED_DATA/Build/Products/Release/PackageFrameworks/TrexFFI.framework" \
  "$ROOT/Packages/Vendor/TrexLM/TrexFFI.xcframework/macos-arm64/TrexFFI.framework"; do
  if [[ -d "$candidate" ]]; then
    TREX_FW_SRC="$candidate"
    break
  fi
done
if [[ -n "$TREX_FW_SRC" ]]; then
  mkdir -p "$APP/Contents/Frameworks"
  rm -rf "$APP/Contents/Frameworks/TrexFFI.framework"
  ditto "$TREX_FW_SRC" "$APP/Contents/Frameworks/TrexFFI.framework"
fi

# macOS 26 rejects the raw CODE_SIGNING_ALLOWED=NO bundle for UI launch
# because app resources are not sealed. This ad-hoc seal uses no identity,
# certificate, timestamp, notarization, or login Keychain item.
/usr/bin/codesign --force --deep --sign - --timestamp=none "$APP"

echo "app=$APP"
