#!/usr/bin/env bash
set -euo pipefail

# Exit non-zero unless every required CI check (ci.yml) passed on SHA.
# Tagged releases (build-and-release.yml) and nightlies (nightly.yml) both
# publish only commits that pass this.
#
# Environment: GH_TOKEN, REPO (owner/name), SHA.

: "${GH_TOKEN:?GH_TOKEN is required}"
: "${REPO:?REPO is required}"
: "${SHA:?SHA is required}"

# These must match the job names in .github/workflows/ci.yml.
REQUIRED="test-core test-cli swiftlint shellcheck"
echo "Checking CI check-runs for commit $SHA ..."
RUNS="$(gh api --paginate "repos/$REPO/commits/$SHA/check-runs" \
  -q '.check_runs[] | "\(.name)\t\(.status)\t\(.conclusion)"')"
printf '%s\n' "$RUNS"
FAIL=0
for name in $REQUIRED; do
  # Most recent check-run with this name (last line wins).
  line="$(printf '%s\n' "$RUNS" | awk -F'\t' -v n="$name" '$1==n' | tail -1)"
  if [ -z "$line" ]; then
    echo "::error title=CI gate::No CI check named '$name' found for $SHA. Refusing to publish an unverified commit."
    FAIL=1
    continue
  fi
  status="$(printf '%s' "$line" | cut -f2)"
  conclusion="$(printf '%s' "$line" | cut -f3)"
  if [ "$status" != "completed" ] || [ "$conclusion" != "success" ]; then
    echo "::error title=CI gate::CI check '$name' is status=$status conclusion=$conclusion (need completed/success)."
    FAIL=1
  fi
done
if [ "$FAIL" -ne 0 ]; then
  echo "Blocked: required CI checks are not all green on this commit." >&2
  exit 1
fi
echo "All required CI checks are green."
