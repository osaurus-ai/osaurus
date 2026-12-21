#!/usr/bin/env bash
# Keeps the long-running TREX integration branch (trex/engine-swap) up to date
# with origin/main and verifies the TREX integration gate.
#
# Usage:
#   scripts/sync-osaurus-main.sh [--trex ~/trex] [--skip-tests]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TREX_PATH=""
SKIP_TESTS=0

while [ $# -gt 0 ]; do
  case "$1" in
    --trex)
      [ $# -ge 2 ] || { echo "missing path after --trex" >&2; exit 2; }
      TREX_PATH="$2"
      shift 2
      ;;
    --skip-tests)
      SKIP_TESTS=1
      shift
      ;;
    -h|--help)
      sed -n '2,8p' "$0"
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

cd "$ROOT"

BRANCH="$(git rev-parse --abbrev-ref HEAD)"
if [ "$BRANCH" = "main" ]; then
  echo "Refusing to run on 'main'; check out the integration branch (e.g. trex/engine-swap) first." >&2
  exit 1
fi

if ! git diff --quiet || ! git diff --cached --quiet; then
  echo "Working tree has uncommitted changes; commit or stash before syncing origin/main." >&2
  exit 1
fi

echo "==> Fetching origin/main..."
git fetch origin main

BEHIND="$(git rev-list --count HEAD..origin/main)"
if [ "$BEHIND" -eq 0 ]; then
  echo "==> $BRANCH is already up to date with origin/main ($(git rev-parse --short origin/main))."
else
  echo "==> Merging $BEHIND commit(s) from origin/main ($(git rev-parse --short origin/main)) into $BRANCH..."
  git merge --no-edit origin/main
fi

if [ -n "$TREX_PATH" ]; then
  echo "==> Refreshing vendored TrexLM from $TREX_PATH..."
  "$ROOT/scripts/update-trex.sh" --local "$TREX_PATH"
fi

if [ "$SKIP_TESTS" -eq 0 ]; then
  export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
  echo "==> Running Osaurus TREX integration verification suite..."
  swift test --package-path "$ROOT/Packages/OsaurusCore" \
    --filter "LocalRuntimeBackendTests|LocalMediaCodecsTests|Trex|SettingsSearchIndexTests|SettingsSearchLandingCoverageTests|SettingsSearchSelfFindProbe|SettingsKitLintTests"
fi

echo "==> Sync & checks complete on $BRANCH (main @ $(git rev-parse --short origin/main))."
