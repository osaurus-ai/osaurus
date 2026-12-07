#!/usr/bin/env bash
# Live first-launch proof of a 1.x app on an Osaurus Classic data root.
#
#   scripts/live-proof/run-classic-upgrade-proof.sh /path/to/osaurus.app [proof-dir]
#
# Build the app with build-keychain-free-osaurus.sh and a unique bundle id
# (the script refuses com.dinoki.osaurus, so the real install's UserDefaults
# are never touched). The Classic root comes from
# Packages/OsaurusCore/Tests/Upgrade/ClassicRootFixture, or set
# CLASSIC_ROOT to a root copied from a real Classic install.
#
# Launches twice. After each launch it checks the app is alive and idle
# (not spinning on the main thread), that schedules, the watcher and the
# Telegram route became events, that the active theme converted, and that
# every Classic JSON file is byte-identical. Writes report.txt; exits
# non-zero when any row fails.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
APP="${1:?usage: $0 /path/to/osaurus.app [proof-dir]}"
PROOF="${2:-/tmp/osaurus-classic-upgrade-proof-$(date +%Y%m%d-%H%M%S)}"
CLASSIC_ROOT="${CLASSIC_ROOT:-$ROOT/Packages/OsaurusCore/Tests/Upgrade/ClassicRootFixture}"
SETTLE_SECONDS="${SETTLE_SECONDS:-25}"

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")"
if [[ "$BUNDLE_ID" == "com.dinoki.osaurus" ]]; then
  echo "refusing to seed the real com.dinoki.osaurus defaults; build with a unique bundle id" >&2
  exit 64
fi

DATA="$PROOF/root"
REPORT="$PROOF/report.txt"
rm -rf "$DATA"
mkdir -p "$PROOF"
cp -R "$CLASSIC_ROOT" "$DATA"
rm -f "$DATA/FIXTURE_SOURCE" "$DATA/FIXTURE_DEFAULTS.json"

ACTIVE_THEME=""
if [[ -f "$CLASSIC_ROOT/FIXTURE_DEFAULTS.json" ]]; then
  ACTIVE_THEME="$(plutil -extract activeThemeId raw -o - "$CLASSIC_ROOT/FIXTURE_DEFAULTS.json" 2>/dev/null || true)"
fi
defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
defaults write "$BUNDLE_ID" hasCompletedOnboarding -bool true
[[ -n "$ACTIVE_THEME" ]] && defaults write "$BUNDLE_ID" activeThemeId -string "$ACTIVE_THEME"

classic_hashes() {
  (cd "$DATA" && find schedules watchers themes agents providers -maxdepth 1 -name '*.json' -type f 2>/dev/null |
    LC_ALL=C sort | xargs shasum -a 256)
}
classic_hashes > "$PROOF/classic-before.sha256"

FAILED=0
row() {
  local status="$1"; shift
  printf '%-7s %s\n' "$status" "$*" | tee -a "$REPORT"
  [[ "$status" == "PASS" ]] || FAILED=1
}

{
  echo "app=$APP"
  echo "bundle_id=$BUNDLE_ID"
  echo "app_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
  echo "classic_root=$CLASSIC_ROOT"
  [[ -f "$CLASSIC_ROOT/FIXTURE_SOURCE" ]] && cat "$CLASSIC_ROOT/FIXTURE_SOURCE"
  echo
} > "$REPORT"

launch_and_check() {
  local label="$1"
  local out pid cpu
  out="$("$ROOT/scripts/live-proof/launch-keychain-free-osaurus.sh" "$APP" "$DATA")"
  pid="$(printf '%s\n' "$out" | sed -n 's/^pid=//p')"
  sleep "$SETTLE_SECONDS"

  if ! kill -0 "$pid" 2>/dev/null; then
    row FAIL "$label: app exited (see $DATA/osaurus.log)"
    return
  fi
  row PASS "$label: app running (pid $pid)"

  # A main-thread spin shows as a core pinned for the whole window.
  cpu="$(ps -o %cpu= -p "$pid" | tr -d ' ')"
  sleep 5
  cpu="$cpu $(ps -o %cpu= -p "$pid" | tr -d ' ')"
  sample "$pid" 3 -file "$PROOF/$label-sample.txt" >/dev/null 2>&1 || true
  if awk -v a="${cpu% *}" -v b="${cpu#* }" 'BEGIN { exit !(a > 90 && b > 90) }'; then
    row FAIL "$label: CPU $cpu% (spinning; see $label-sample.txt)"
  else
    row PASS "$label: CPU $cpu%"
  fi

  local missing=()
  for f in "$DATA"/schedules/*.json "$DATA"/watchers/*.json; do
    [[ -f "$DATA/events/$(basename "$f")" ]] || missing+=("$(basename "$f")")
  done
  if [[ -d "$DATA/events" ]] && ((${#missing[@]} == 0)); then
    row PASS "$label: schedules and watchers present in events/ ($(find "$DATA/events" -maxdepth 1 -name '*.json' | wc -l | tr -d ' ') events)"
  else
    row FAIL "$label: events missing for ${missing[*]:-<no events dir>}"
  fi

  if [[ -n "$ACTIVE_THEME" ]]; then
    if [[ -f "$DATA/themes/library/$ACTIVE_THEME.json" ]]; then
      row PASS "$label: active Classic theme converted into themes/library"
    else
      row FAIL "$label: themes/library/$ACTIVE_THEME.json missing"
    fi
  fi

  classic_hashes > "$PROOF/classic-$label.sha256"
  if diff -u "$PROOF/classic-before.sha256" "$PROOF/classic-$label.sha256" > "$PROOF/classic-$label.diff"; then
    row PASS "$label: Classic JSON files unchanged ($(wc -l < "$PROOF/classic-before.sha256" | tr -d ' ') files)"
  else
    row FAIL "$label: Classic JSON files changed (see classic-$label.diff)"
  fi

  kill "$pid" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
  kill -9 "$pid" 2>/dev/null || true
  cp "$DATA/osaurus.log" "$PROOF/$label-osaurus.log" 2>/dev/null || true
}

launch_and_check first
if [[ -n "$ACTIVE_THEME" ]] && defaults read "$BUNDLE_ID" activeThemeId >/dev/null 2>&1; then
  row FAIL "first: Classic activeThemeId default was not consumed"
else
  row PASS "first: Classic activeThemeId default consumed"
fi
launch_and_check second

echo
echo "report=$REPORT"
exit "$FAILED"
