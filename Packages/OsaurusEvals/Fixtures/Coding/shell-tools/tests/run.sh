#!/usr/bin/env bash
# usage: bash tests/run.sh
set -u

here=$(cd "$(dirname "$0")/.." && pwd)
fails=0
pass() { echo "ok - $1"; }
fail() { echo "not ok - $1"; fails=$((fails + 1)); }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# backup.sh
mkdir -p "$work/src/subfolder" "$work/dest"
printf 'a' > "$work/src/notes.txt"
printf 'b' > "$work/src/tax return.pdf"
printf 'c' > "$work/src/receipt (1).jpg"
printf 'd' > "$work/src/subfolder/skip.txt"
out=$(bash "$here/backup.sh" "$work/src" "$work/dest" 2026-01-31 2>&1)
day="$work/dest/2026-01-31"
if [ -f "$day/notes.txt" ] && [ -f "$day/tax return.pdf" ] && [ -f "$day/receipt (1).jpg" ]; then
  pass "backup copies every file, spaces included"
else
  fail "backup copies every file, spaces included: $out"
fi
[ ! -e "$day/skip.txt" ] && pass "backup leaves subfolders out" || fail "backup leaves subfolders out"
case $out in
  *"backed up 3 file(s)"*) pass "backup counts the files" ;;
  *) fail "backup counts the files: $out" ;;
esac
bash "$here/backup.sh" "$work/src" >/dev/null 2>&1
[ $? -eq 2 ] && pass "backup shows usage" || fail "backup shows usage"

# check.sh
cd "$work"
out=$(bash "$here/check.sh" echo compiled 2>&1)
status=$?
if [ $status -eq 0 ] && [ "${out##*$'\n'}" = "OK" ]; then
  pass "check passes a good build"
else
  fail "check passes a good build: exit $status: $out"
fi
grep -q compiled build.log && pass "check keeps the log" || fail "check keeps the log"
out=$(bash "$here/check.sh" sh -c 'echo broken; exit 3' 2>&1)
status=$?
if [ $status -eq 3 ] && [ "${out##*$'\n'}" = "FAIL (exit 3)" ]; then
  pass "check reports a failed build"
else
  fail "check reports a failed build: exit $status: $out"
fi

if [ $fails -eq 0 ]; then
  echo "all tests passed"
else
  echo "$fails test(s) failed"
  exit 1
fi
