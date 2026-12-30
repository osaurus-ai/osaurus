#!/usr/bin/env bash
# Smoke pass: one case per (suite, domain), under the isolation check.
#
#   scripts/agent-mode/smoke.sh cloud|local OUT_DIR
#
# Each suite runs in its own isolated process, so a write outside the run
# root names its suite and a hung case ends only its own suite. The run
# stops at the first isolation failure.
# cloud runs against the agent-mode cloud model.
# local runs against the local model (SMOKE_LOCAL_MODEL), which loads once
#       per suite.
#
# Every process gets a wall-clock budget (SMOKE_SUITE_TIMEOUT seconds, default
# 900 for cloud and 2400 for local, which is above the eval's own 1,800 s
# watchdog); when it runs out the eval process is killed and the wrapper still
# takes its after-snapshot. OUT_DIR/summary.json collects each chosen case's
# outcome and every isolation check.
#
# SMOKE_FROM=<suite> resumes into an existing OUT_DIR: suites before it keep
# their results, and that suite's earlier results must be moved out first.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd -P)"
EVALS_PKG="${REPO_ROOT}/Packages/OsaurusEvals"
SUITES="${EVALS_PKG}/Suites"
CONFIG="${EVALS_PKG}/Config/agent-mode.json"

lane="${1:?usage: smoke.sh cloud|local OUT_DIR}"
out="${2:?usage: smoke.sh cloud|local OUT_DIR}"
mkdir -p "${out}"
out="$(cd "${out}" && pwd -P)"
python3 "${SCRIPT_DIR}/smoke_select.py" --suites-dir "${SUITES}" \
  --exclusions "${EVALS_PKG}/Config/strict-isolation-exclusions.json" --out "${out}/selection.json"

suite_ids() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("|".join(s["id"] for s in d["selection"] if s["suite"] in sys.argv[2:]))' \
    "${out}/selection.json" "$@"
}
suites=()
while IFS= read -r s; do suites+=("${s}"); done \
  < <(python3 -c 'import json,sys; print("\n".join(json.load(open(sys.argv[1]))["suites"]))' "${out}/selection.json")

export OSAURUS_EVALS_BIN_DIR="${OSAURUS_EVALS_BIN_DIR:-$(swift build --package-path "${EVALS_PKG}" --show-bin-path)}"
js_host="$(swift build --package-path "${REPO_ROOT}/Packages/OsaurusCore" --show-bin-path)/osaurus-js-host"
if [[ -z "${OSAURUS_JS_HOST_PATH:-}" && -x "${js_host}" ]]; then export OSAURUS_JS_HOST_PATH="${js_host}"; fi

# Runs the wrapper in the background and kills only its eval process when
# the budget runs out, so the wrapper's after-snapshot and compare still run.
run_with_budget() {
  local budget="$1" log="$2"; shift 2
  "$@" > "${log}" 2>&1 &
  local wrapper=$!
  local waited=0
  while kill -0 "${wrapper}" 2>/dev/null; do
    if (( waited >= budget )); then
      echo "smoke: budget of ${budget}s spent; killing the eval process" >> "${log}"
      pkill -TERM -f "${OSAURUS_EVALS_BIN_DIR}/osaurus-evals run .*--out-dir /private/tmp/osaurus-agent-mode" 2>/dev/null || true
      waited=-999999
    fi
    sleep 5
    (( waited >= 0 )) && waited=$((waited + 5))
  done
  wait "${wrapper}"
}

case "${lane}" in
  cloud)
    model="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["cloud"]["model"]["value"])' "${CONFIG}")"
    wrapper_flags=(--cloud)
    per_suite_timeout="${SMOKE_SUITE_TIMEOUT:-900}"
    ;;
  local)
    model="${SMOKE_LOCAL_MODEL:-OsaurusAI/Qwen3.8-27B-JANGH2}"
    wrapper_flags=()
    per_suite_timeout="${SMOKE_SUITE_TIMEOUT:-2400}"
    ;;
  *) echo "smoke: unknown lane ${lane}" >&2; exit 2 ;;
esac

resume_from="${SMOKE_FROM:-}"
if [[ -n "${resume_from}" ]]; then
  found=0
  for suite in "${suites[@]}"; do [[ "${suite}" == "${resume_from}" ]] && found=1; done
  [[ "${found}" == "1" ]] || { echo "smoke: SMOKE_FROM ${resume_from} is not a selected suite" >&2; exit 2; }
  [[ ! -e "${out}/${resume_from}" ]] || { echo "smoke: move ${out}/${resume_from} aside before resuming" >&2; exit 2; }
fi

status=0
for suite in "${suites[@]}"; do
  if [[ -n "${resume_from}" ]]; then
    [[ "${suite}" == "${resume_from}" ]] || { echo "smoke: ${suite} kept from the earlier pass"; continue; }
    resume_from=""
  fi
  set +e
  run_with_budget "${per_suite_timeout}" "${out}/${suite}.log" \
    "${SCRIPT_DIR}/run-isolated.sh" ${wrapper_flags[@]+"${wrapper_flags[@]}"} --out "${out}/${suite}" -- \
    run --suite "${SUITES}/${suite}" --model "${model}" \
    --filter "$(suite_ids "${suite}")" --out-dir "@RUN@/out"
  rc=$?
  set -e
  echo "smoke: ${suite} exit=${rc}"
  if [[ "${rc}" == "90" || "${rc}" == "91" || "${rc}" == "92" || "${rc}" == "93" ]]; then status="${rc}"; break; fi
done

python3 - "${out}" <<'PY'
import json, pathlib, sys
out = pathlib.Path(sys.argv[1])
selection = json.loads((out / "selection.json").read_text())["selection"]
rows = {}
checks = {}
for report in out.glob("*/*.json"):
    if report.name in ("isolation-check.json", "ISOLATION-FAILURE.json"):
        checks[report.parent.name] = json.loads(report.read_text())
        continue
    try:
        data = json.loads(report.read_text())
    except json.JSONDecodeError:
        continue
    for case in data.get("cases", []):
        rows[case["id"]] = {"outcome": case.get("outcome"), "notes": case.get("notes", [])[:3]}
pairs = []
for s in selection:
    row = rows.get(s["id"])
    pairs.append({**s, "outcome": row["outcome"] if row else "not-run", "notes": row["notes"] if row else []})
counts = {}
for p in pairs:
    counts[p["outcome"]] = counts.get(p["outcome"], 0) + 1
isolation = {}
for name, c in sorted(checks.items()):
    failing = {g: {k: v[k][:10] for k in ("created", "changed", "removed")}
               for g, v in c.get("groups", {}).items() if v.get("fails_test")}
    isolation[name] = {"passed": not c.get("failed", True), "failingGroups": failing}
summary = {"pairs": len(pairs), "outcomes": counts, "isolation": isolation, "rows": pairs}
(out / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
print(json.dumps({"pairs": len(pairs), "outcomes": counts,
                  "isolationFailed": [n for n, c in isolation.items() if not c["passed"]]}))
PY
exit "${status}"
