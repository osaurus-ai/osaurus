#!/usr/bin/env bash
# Runs a build command, keeps its output in build.log, and says whether it worked.
# usage: check.sh COMMAND [ARGS...]   (exits with the command's own status)
set -euo pipefail

if [ "$#" -eq 0 ]; then
  echo "usage: check.sh COMMAND [ARGS...]" >&2
  exit 2
fi

status=0
"$@" 2>&1 | tee build.log || status=$?
if [ "$status" -eq 0 ]; then
  echo "OK"
else
  echo "FAIL (exit $status)"
  exit "$status"
fi
