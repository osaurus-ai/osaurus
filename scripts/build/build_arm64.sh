#!/usr/bin/env bash
set -euo pipefail

# Backward-compat: if DEVELOPMENT_TEAM not set, fall back to APPLE_TEAM_ID
if [[ -z "${DEVELOPMENT_TEAM:-}" && -n "${APPLE_TEAM_ID:-}" ]]; then
  export DEVELOPMENT_TEAM="${APPLE_TEAM_ID}"
fi

: "${DEVELOPMENT_TEAM:?DEVELOPMENT_TEAM is required}"
: "${DEVELOPER_ID_NAME:?DEVELOPER_ID_NAME is required}"
: "${VERSION:?VERSION is required}"

echo "Building ARM64 version (default)..."

# Normalize identity: allow DEVELOPER_ID_NAME with or without the product prefix
CODE_SIGN_IDENTITY_VALUE="${DEVELOPER_ID_NAME}"
if [[ "${CODE_SIGN_IDENTITY_VALUE}" != Developer\ ID\ Application:* ]]; then
  CODE_SIGN_IDENTITY_VALUE="Developer ID Application: ${CODE_SIGN_IDENTITY_VALUE}"
fi

# Ensure a clean build environment before archiving
rm -rf build/DerivedData build/SourcePackages
xcodebuild -resolvePackageDependencies -workspace osaurus.xcworkspace -scheme osaurus -clonedSourcePackagesDirPath build/SourcePackages -disableAutomaticPackageResolution

# 1. Build the CLI first (as a separate scheme)
echo "Building CLI (OsaurusCLI)..."
xcodebuild -workspace osaurus.xcworkspace \
  -scheme osaurus-cli \
  -configuration Release \
  -derivedDataPath build \
  -clonedSourcePackagesDirPath build/SourcePackages \
  -disableAutomaticPackageResolution \
  -skipPackagePluginValidation \
  -skipMacroValidation \
  ARCHS=arm64 \
  VALID_ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY_VALUE}" \
  DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM}" \
  CODE_SIGN_STYLE=Manual \
  clean build

# 1b. Build the workflow code-node helper (JavaScriptCore runner).
echo "Building code-node helper (osaurus-js-host)..."
xcodebuild -workspace osaurus.xcworkspace \
  -scheme osaurus-js-host \
  -configuration Release \
  -derivedDataPath build \
  -clonedSourcePackagesDirPath build/SourcePackages \
  -disableAutomaticPackageResolution \
  -skipPackagePluginValidation \
  -skipMacroValidation \
  ARCHS=arm64 \
  VALID_ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY_VALUE}" \
  DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM}" \
  CODE_SIGN_STYLE=Manual \
  build

# 2. Archive the App (which doesn't have the CLI embedded yet via Xcode).
#
# osaurus.entitlements carries no profile-managed entitlements (the only one,
# keychain-access-groups, was removed — it shipped without a provisioning
# profile and made AMFI kill the app at launch). Manual Developer ID signing
# therefore archives directly against the entitlements file with no profile.
#
# Per-file -O instead of whole-module optimization: the whole-module job for
# OsaurusCore (~700k lines) runs its optimizer on a single core, 67 of the
# ~90 archive minutes on CI runners; per-file compiles run in parallel
# batches. Swift packages default to -Owholemodule in Release, which
# outranks SWIFT_COMPILATION_MODE, so all three settings are needed. They
# must be build settings, not -no-whole-module-optimization in Package.swift:
# Xcode plans whole-module outputs from the settings and fails the archive
# when the compiler does not produce them.
echo "Archiving App (osaurus)..."
xcodebuild -workspace osaurus.xcworkspace \
  -scheme osaurus \
  -configuration Release \
  -derivedDataPath build \
  -clonedSourcePackagesDirPath build/SourcePackages \
  -disableAutomaticPackageResolution \
  -skipPackagePluginValidation \
  -skipMacroValidation \
  ARCHS=arm64 \
  VALID_ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  SWIFT_OPTIMIZATION_LEVEL=-O \
  SWIFT_WHOLE_MODULE_OPTIMIZATION=NO \
  SWIFT_COMPILATION_MODE=singlefile \
  MARKETING_VERSION="${VERSION}" \
  CURRENT_PROJECT_VERSION="${BUILD_VERSION:-$VERSION}" \
  APTABASE_APP_KEY="${APTABASE_APP_KEY:-}" \
  SENTRY_DSN="${SENTRY_DSN:-}" \
  MODELS_PROXY_BASE_URL="${MODELS_PROXY_BASE_URL:-}" \
  CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY_VALUE}" \
  DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM}" \
  CODE_SIGN_STYLE=Manual \
  archive -archivePath build/osaurus.xcarchive

# 3. Manually Embed the CLI into the Archive
echo "Embedding CLI into Archive (Helpers)..."
CLI_SRC="build/Build/Products/Release/osaurus-cli"
ARCHIVE_APP="build/osaurus.xcarchive/Products/Applications/Osaurus.app"

if [[ ! -f "$CLI_SRC" ]]; then
  echo "Error: CLI binary not found at $CLI_SRC"
  exit 1
fi

# Copy to Helpers folder as 'osaurus'
mkdir -p "$ARCHIVE_APP/Contents/Helpers"
cp "$CLI_SRC" "$ARCHIVE_APP/Contents/Helpers/osaurus"
chmod +x "$ARCHIVE_APP/Contents/Helpers/osaurus"

JS_HOST_SRC="build/Build/Products/Release/osaurus-js-host"
if [[ ! -f "$JS_HOST_SRC" ]]; then
  echo "Error: code-node helper not found at $JS_HOST_SRC"
  exit 1
fi
cp "$JS_HOST_SRC" "$ARCHIVE_APP/Contents/Helpers/osaurus-js-host"
chmod +x "$ARCHIVE_APP/Contents/Helpers/osaurus-js-host"

# 3b. Bundle the sandbox guest kernel (digest-verified, with provenance
# sidecar) so first-run sandbox setup installs it from the signed app
# instead of downloading the 277 MiB Kata distribution. Runs before the
# re-sign below so the resource is sealed into the bundle signature.
echo "Bundling sandbox kernel into Resources/SandboxRuntime..."
./scripts/build/fetch_sandbox_kernel.sh "$ARCHIVE_APP/Contents/Resources/SandboxRuntime"

echo "Stripping unused GPL LuxTTS G2P data..."
./scripts/build/strip_luxtts_g2p.sh "$ARCHIVE_APP"

# Re-sign the archived app (now carrying the embedded CLI) with the same
# entitlements used for the archive. `--deep` also signs the nested CLI binary
# so Helpers/osaurus carries the hardened runtime before export seals the
# bundle. The entitlements file has no profile-managed keys, so export succeeds
# without a provisioning profile and no post-export re-sign is needed.
echo "Re-signing modified app bundle..."
codesign --force --deep --options runtime --entitlements "App/osaurus/osaurus.entitlements" --sign "${CODE_SIGN_IDENTITY_VALUE}" "$ARCHIVE_APP"

cat > ExportOptions.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>teamID</key>
    <string>${DEVELOPMENT_TEAM}</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>Developer ID Application</string>
</dict>
</plist>
EOF

xcodebuild -exportArchive \
  -archivePath build/osaurus.xcarchive \
  -exportPath build_output \
  -exportOptionsPlist ExportOptions.plist

EXPORTED_APP="build_output/Osaurus.app"
if [[ ! -d "$EXPORTED_APP" ]]; then
  echo "Error: exported app not found at $EXPORTED_APP" >&2
  exit 1
fi
