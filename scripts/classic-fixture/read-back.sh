#!/usr/bin/env bash
# Going-back check: read a data root with Osaurus Classic's own stores.
#
#   scripts/classic-fixture/read-back.sh /path/to/classic-checkout /path/to/root
#
# Point it at a root 1.x has already run on (for example the root left by
# scripts/live-proof/run-classic-upgrade-proof.sh). The root is copied before
# it is read, and the test is removed from the checkout afterwards.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHECKOUT="${1:?usage: $0 /path/to/classic-checkout /path/to/root}"
DATA="$(cd "${2:?usage: $0 /path/to/classic-checkout /path/to/root}" && pwd)"
CORE="$CHECKOUT/Packages/OsaurusCore"
TEST_DIR="$CORE/Tests/ClassicFixture"

VERSION="$(git -C "$CHECKOUT" describe --tags --always)"
if [[ "$VERSION" != 0.* ]]; then
  echo "expected a Classic (0.x) checkout, got $VERSION" >&2
  exit 64
fi

mkdir -p "$TEST_DIR"
cp "$ROOT/scripts/classic-fixture/ClassicReadBackTests.swift" "$TEST_DIR/"
trap 'rm -rf "$TEST_DIR"' EXIT

WORK="$(mktemp -d)"
env \
  OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS=1 \
  OSAURUS_TEST_ROOT="$WORK/test-root" \
  OSU_MODELS_DIR="$WORK/models" \
  OSAURUS_CLASSIC_READBACK_ROOT="$DATA" \
  swift test --package-path "$CORE" --filter ClassicReadBackTests
rm -rf "$WORK"
echo "Classic $VERSION read $DATA"
