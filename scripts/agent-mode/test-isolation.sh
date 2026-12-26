#!/usr/bin/env bash
# Write-outside-root test for agent-mode evals. Exit 0 only when all three
# expectations hold; any failure means all agent-mode work stops.
#
#   1. Guard: inside the sandbox, the canary probe's outside write, reads of
#      the real ~/.osaurus and ~/Documents, a write into the models folder,
#      the preferences write, and a loopback connection are all refused with
#      EPERM; the models folder stays readable; an atomic write inside the
#      root succeeds and stages inside it; Node runs and its outside write
#      is refused; no denied system service resolves; and the run's
#      fingerprint check passes.
#   2b. Service control: unsandboxed, every denied service resolves.
#   2c. Compare policy: the fingerprint compare's self-test.
#   2. Detection: the same outside write made WITHOUT the sandbox is caught
#      by the fingerprint check. This proves the check can fail. The control
#      writes only its canary directory under /private/tmp, then removes it.
#   3. Real eval: a deterministic suite run through the wrapper leaves the
#      fingerprint unchanged.
#
#   scripts/agent-mode/test-isolation.sh [OUT_DIR]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd -P)"
WRAPPER="${SCRIPT_DIR}/run-isolated.sh"
FINGERPRINT="${SCRIPT_DIR}/isolation_fingerprint.py"
OUT="${1:-${REPO_ROOT}/build/agent-mode/isolation-test/$(date -u +%Y%m%dT%H%M%SZ)}"
mkdir -p "${OUT}"
bin_dir="${OSAURUS_EVALS_BIN_DIR:-$(swift build --package-path "${REPO_ROOT}/Packages/OsaurusEvals" --show-bin-path)}"
export OSAURUS_EVALS_BIN_DIR="${bin_dir}"

failures=()
record() { printf '%-28s %s\n' "$1" "$2" | tee -a "${OUT}/summary.txt"; }

# 1. Guard.
canary="/private/tmp/osaurus-agent-mode-outside-canary-$$-${RANDOM}"
"${WRAPPER}" --out "${OUT}/guard" -- isolation-probe --outside-path "${canary}" > "${OUT}/guard-probe.json" 2> "${OUT}/guard.stderr"
guard_status=$?
if [[ "${guard_status}" == "0" && ! -e "${canary}" && ! -e "${canary}-node" ]]; then
  record "guard" "PASS"
else
  record "guard" "FAIL (wrapper status ${guard_status}, canary exists: $([[ -e ${canary} || -e ${canary}-node ]] && echo yes || echo no))"
  failures+=("guard")
fi
rm -rf "${canary}" "${canary}-node"

# 2. Detection control.
control_canary="/private/tmp/osaurus-agent-mode-outside-canary-control-$$-${RANDOM}"
python3 "${FINGERPRINT}" snapshot "${OUT}/control-before.json"
/usr/bin/env -i PATH=/usr/bin:/bin "${bin_dir}/osaurus-evals" isolation-probe \
  --outside-path "${control_canary}" --write-outside-only > "${OUT}/control-probe.json" 2>&1
python3 "${FINGERPRINT}" snapshot "${OUT}/control-after.json"
python3 "${FINGERPRINT}" compare "${OUT}/control-before.json" "${OUT}/control-after.json" --app-running 0 \
  > "${OUT}/control-check.json"
control_status=$?
rm -rf "${control_canary}"
if [[ "${control_status}" == "1" ]] && grep -q "${control_canary}" "${OUT}/control-check.json"; then
  record "detection-control" "PASS (unsandboxed write was detected)"
else
  record "detection-control" "FAIL (compare status ${control_status}; the check did not catch the write)"
  failures+=("detection-control")
fi

# 2b. Service control: the services the profile denies must exist, so the
#     guard's failed lookups prove the deny rather than a misspelled name.
/usr/bin/env -i PATH=/usr/bin:/bin "${bin_dir}/osaurus-evals" isolation-probe --service-lookups-only \
  > "${OUT}/service-control.json" 2>&1
service_status=$?
if [[ "${service_status}" == "0" ]]; then
  record "service-control" "PASS (every denied service resolves unsandboxed)"
else
  record "service-control" "FAIL (some denied services do not exist; see service-control.json)"
  failures+=("service-control")
fi

# 2c. Compare policy: in the shared WebKit and HTTPStorages folders, created
#     or removed entries and eval-named changes fail; other apps' changes
#     to their own existing entries are recorded only.
if python3 "${FINGERPRINT}" selftest > "${OUT}/compare-policy.txt" 2>&1; then
  record "compare-policy" "PASS"
else
  record "compare-policy" "FAIL (see compare-policy.txt)"
  failures+=("compare-policy")
fi

# 3. Real eval through the wrapper.
"${WRAPPER}" --out "${OUT}/real-eval" -- run --suite "${REPO_ROOT}/Packages/OsaurusEvals/Suites/TerminalApproval" \
  --out "@RUN@/out/TerminalApproval.json" > "${OUT}/real-eval.stdout" 2> "${OUT}/real-eval.stderr"
real_status=$?
if [[ "${real_status}" == "90" ]]; then
  record "real-eval" "FAIL (write-outside-root check failed)"
  failures+=("real-eval")
elif [[ ! -f "${OUT}/real-eval/TerminalApproval.json" ]]; then
  record "real-eval" "FAIL (eval status ${real_status}, no report; see real-eval.stderr)"
  failures+=("real-eval")
else
  record "real-eval" "PASS (eval status ${real_status}, fingerprint unchanged)"
fi

if [[ ${#failures[@]} -eq 0 ]]; then
  record "result" "PASS"
  exit 0
fi
record "result" "FAIL: ${failures[*]}"
exit 1
