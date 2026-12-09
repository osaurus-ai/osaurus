#!/usr/bin/env bash
# Regenerate the Osaurus Classic data root used by ClassicRootUpgradeTests.
#
#   scripts/classic-fixture/generate.sh /path/to/classic-checkout [output-dir]
#
# The checkout must be a Classic (0.25.x) tree, e.g.
#   git worktree add /tmp/osaurus-classic 0.25.33
# The generator test is copied into it, run with Classic's own stores, and
# removed again. Nothing in the checkout is committed.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHECKOUT="${1:?usage: $0 /path/to/classic-checkout [output-dir]}"
OUT="${2:-$ROOT/Packages/OsaurusCore/Tests/Upgrade/ClassicRootFixture}"
CORE="$CHECKOUT/Packages/OsaurusCore"
TEST_DIR="$CORE/Tests/ClassicFixture"

if [[ ! -f "$CORE/Package.swift" ]]; then
  echo "not an Osaurus checkout: $CHECKOUT" >&2
  exit 64
fi
VERSION="$(git -C "$CHECKOUT" describe --tags --always)"
if [[ "$VERSION" != 0.* ]]; then
  echo "expected a Classic (0.x) checkout, got $VERSION" >&2
  exit 64
fi

mkdir -p "$TEST_DIR"
cp "$ROOT/scripts/classic-fixture/ClassicFixtureGeneratorTests.swift" "$TEST_DIR/"
trap 'rm -rf "$TEST_DIR"' EXIT

WORK="$(mktemp -d)"
env \
  OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS=1 \
  OSAURUS_TEST_ROOT="$WORK/test-root" \
  OSU_MODELS_DIR="$WORK/models" \
  OSAURUS_CLASSIC_FIXTURE_OUT="$WORK/root" \
  swift test --package-path "$CORE" --filter ClassicFixtureGeneratorTests

# SQLite sidecars are checkpointed into the database by close(); drop any left.
find "$WORK/root" \( -name '*-wal' -o -name '*-shm' \) -delete
rm -rf "$OUT"
mkdir -p "$(dirname "$OUT")"
cp -R "$WORK/root" "$OUT"
printf '%s\n' "generated_from=$VERSION ($(git -C "$CHECKOUT" rev-parse HEAD))" > "$OUT/FIXTURE_SOURCE"
rm -rf "$WORK"
echo "wrote $OUT from $VERSION"
