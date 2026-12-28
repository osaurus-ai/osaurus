#!/usr/bin/env bash
# Agent-mode eval lanes, each under the isolation wrapper.
#
#   scripts/agent-mode/lane.sh dev|behavior|folds|stress|heldout|baselines local|cloud OUT_DIR
#
# dev        arm-run over the v2 and missing-input dev suites (router,
#            native-all, and gateway arms, all catalogs), then arm_report.py.
#            Scores are dev-set scores. These narrow or change it:
#              AGENT_MODE_ARMS      comma list of arms
#              AGENT_MODE_CATALOGS  comma list of catalogs
#              AGENT_MODE_SUITES    comma list of folders under Suites
#              AGENT_MODE_FILTER    case id substring
#              AGENT_MODE_RUNS      runs per arm, instead of the config's
#              AGENT_MODE_BUILTIN_SKILLS=1  keep the app's own skills in the
#                                   gateway's index
#              AGENT_MODE_CONCURRENCY  cases in flight, instead of the config's
#            The gatewayHot arm runs only when AGENT_MODE_ARMS names it.
# behavior   the agent-behavior dev suite (OrchestratorAgentBehavior), with
#            transcripts, then behavior_report.py. AGENT_MODE_RUNS and
#            AGENT_MODE_FILTER apply.
# folds      fold-run over Fixtures/FoldCases (or AGENT_MODE_FOLD_CASES), then
#            fold_report.py. AGENT_MODE_RUNS, _FILTER, _CONCURRENCY, and
#            _ARMS (folded,unfolded) apply.
# stress     stress-run: the matrix, the soak, and the failure and hostile
#            cases, then stress_report.py. The long conversations are written
#            to OUT_DIR/plan first. AGENT_MODE_STRESS_PARTS narrows the parts
#            (comma list of matrix,soak,cases); AGENT_MODE_RUNS, _FILTER, and
#            _CONCURRENCY apply, and AGENT_MODE_FIRST_RUN numbers the first
#            run when runs are split over lanes. The kinds of case that run
#            come from the config (stress.caseKinds).
# heldout    arm-run --heldout over OSAURUS_EVALS_HELDOUT_DIR, which must sit
#            under the repository (the only place besides the models folder
#            the sandbox can read). Writes aggregate counts only.
# baselines  the router reference suites (Orchestrator, AgentLoop,
#            AgentLoopFrontier), each in its own isolated process, then the
#            dev lane. OUT_DIR/manifest.json records the source and vmlx pins.
#
# Runs per arm or suite, the arm iteration budget, and the gateway hot set
# come from Packages/OsaurusEvals/Config/agent-mode.json. The local model is
# AGENT_MODE_LOCAL_MODEL (default OsaurusAI/Qwen3.8-27B-JANGH2); the cloud
# model comes from the same config. Only one lane runs at a time: a second
# lane refuses to start while build/agent-mode/lane.lock exists. Exit status
# is the first failing wrapper's (90 isolation, 91 spend cap, 92 app running, 93 eval-named leftovers)
# 3 when another lane holds the lock, or 4 on battery. A lane keeps the Mac
# awake while it runs, which macOS only guarantees on power.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd -P)"
EVALS_PKG="${REPO_ROOT}/Packages/OsaurusEvals"
SUITES="${EVALS_PKG}/Suites"
CONFIG="${EVALS_PKG}/Config/agent-mode.json"
usage="usage: lane.sh dev|behavior|folds|stress|heldout|baselines local|cloud OUT_DIR"

lane="${1:?${usage}}"
target="${2:?${usage}}"
out="${3:?${usage}}"
case "${lane}" in dev|behavior|folds|stress|heldout|baselines) ;; *) echo "lane: unknown lane ${lane}" >&2; exit 2 ;; esac

config_value() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))
for k in sys.argv[2].split("."): d=d[k]
print(d)' "${CONFIG}" "$1"
}
runs="${AGENT_MODE_RUNS:-$(config_value baselines.runsPerArm.value)}"
max_iterations="$(config_value baselines.armMaxIterations.value)"
hot_set="$(python3 -c 'import json,sys; print(",".join(json.load(open(sys.argv[1]))["gateway"]["hotSet"]["value"]))' "${CONFIG}")"
hot_arm_set="$(python3 -c 'import json,sys; print(",".join(json.load(open(sys.argv[1]))["gateway"]["hotArmSet"]["value"]))' "${CONFIG}")"
case "${target}" in
  local) model="${AGENT_MODE_LOCAL_MODEL:-OsaurusAI/Qwen3.8-27B-JANGH2}"; wrapper_flags=(); concurrency=1 ;;
  cloud) model="$(config_value cloud.model.value)"; wrapper_flags=(--cloud)
         concurrency="${AGENT_MODE_CONCURRENCY:-$(config_value baselines.armConcurrency.value)}" ;;
  *) echo "lane: unknown target ${target}" >&2; exit 2 ;;
esac

if [[ "${lane}" == "heldout" ]]; then
  heldout_dir="${OSAURUS_EVALS_HELDOUT_DIR:-}"
  [[ -n "${heldout_dir}" && -d "${heldout_dir}" ]] || { echo "lane: heldout needs OSAURUS_EVALS_HELDOUT_DIR" >&2; exit 2; }
  heldout_dir="$(cd "${heldout_dir}" && pwd -P)"
  case "${heldout_dir}" in
    "${REPO_ROOT}"/*) ;;
    *) echo "lane: OSAURUS_EVALS_HELDOUT_DIR must be under ${REPO_ROOT}" >&2; exit 2 ;;
  esac
  export OSAURUS_EVALS_HELDOUT_DIR="${heldout_dir}"
fi

if [[ "$(pmset -g batt)" != *"AC Power"* ]]; then
  echo "lane: on battery, where the Mac can sleep mid-run; plug it in first" >&2
  exit 4
fi
caffeinate -dims -w $$ &

mkdir -p "${REPO_ROOT}/build/agent-mode"
lock="${REPO_ROOT}/build/agent-mode/lane.lock"
if ! mkdir "${lock}" 2>/dev/null; then
  echo "lane: another lane is running (${lock}); only one runs at a time" >&2
  exit 3
fi
trap 'rmdir "${lock}" 2>/dev/null || true' EXIT

mkdir -p "${out}"
out="$(cd "${out}" && pwd -P)"
export OSAURUS_EVALS_BIN_DIR="${OSAURUS_EVALS_BIN_DIR:-$(swift build --package-path "${EVALS_PKG}" --show-bin-path)}"
js_host="$(swift build --package-path "${REPO_ROOT}/Packages/OsaurusCore" --show-bin-path)/osaurus-js-host"
if [[ -z "${OSAURUS_JS_HOST_PATH:-}" && -x "${js_host}" ]]; then export OSAURUS_JS_HOST_PATH="${js_host}"; fi

isolated() {
  local dest="$1"; shift
  "${SCRIPT_DIR}/run-isolated.sh" ${wrapper_flags[@]+"${wrapper_flags[@]}"} --out "${dest}" -- "$@"
}

arm_args=(arm-run --model "${model}" --runs "${runs}" --max-iterations "${max_iterations}" --concurrency "${concurrency}")
if [[ -n "${hot_arm_set}" ]]; then arm_args+=(--hot-arm-set "${hot_arm_set}"); fi
if [[ -n "${hot_set}" ]]; then arm_args+=(--hot-set "${hot_set}"); fi
if [[ -n "${AGENT_MODE_ARMS:-}" ]]; then arm_args+=(--arms "${AGENT_MODE_ARMS}"); fi
if [[ "${lane}" == "dev" ]]; then
  if [[ -n "${AGENT_MODE_CATALOGS:-}" ]]; then arm_args+=(--catalog "${AGENT_MODE_CATALOGS}"); fi
  if [[ -n "${AGENT_MODE_SUITES:-}" ]]; then arm_args+=(--suite "${AGENT_MODE_SUITES}"); fi
  if [[ -n "${AGENT_MODE_FILTER:-}" ]]; then arm_args+=(--filter "${AGENT_MODE_FILTER}"); fi
  if [[ "${AGENT_MODE_BUILTIN_SKILLS:-0}" == "1" ]]; then arm_args+=(--with-builtin-skills); fi
fi

run_dev() {
  local dest="${out}/arms"
  isolated "${dest}" "${arm_args[@]}" --out "@RUN@/out/arms.jsonl" > "${out}/arms.log" 2>&1 || return $?
  python3 "${SCRIPT_DIR}/arm_report.py" "${dest}/arms.jsonl" --out "${out}/report" --config "${CONFIG}"
}

status=0
case "${lane}" in
  dev)
    run_dev || status=$?
    ;;
  behavior)
    behavior_args=(run --suite "${SUITES}/OrchestratorAgentBehavior" --model "${model}" --repeat "${runs}")
    if [[ -n "${AGENT_MODE_FILTER:-}" ]]; then behavior_args+=(--filter "${AGENT_MODE_FILTER}"); fi
    isolated "${out}/behavior" "${behavior_args[@]}" --out-dir "@RUN@/out" > "${out}/behavior.log" 2>&1 || status=$?
    if [[ "${status}" == "0" || "${status}" == "1" ]]; then
      python3 "${SCRIPT_DIR}/behavior_report.py" "${out}/behavior" --out "${out}/report" || status=$?
    fi
    ;;
  folds)
    fold_args=(fold-run --model "${model}" --runs "${runs}" --max-iterations "${max_iterations}"
               --concurrency "${concurrency}" --unfolded-window "$(config_value folds.unfoldedContextWindow.value)")
    if [[ -n "${AGENT_MODE_FOLD_CASES:-}" ]]; then fold_args+=(--cases "${AGENT_MODE_FOLD_CASES}"); fi
    if [[ -n "${AGENT_MODE_ARMS:-}" ]]; then fold_args+=(--arms "${AGENT_MODE_ARMS}"); fi
    if [[ -n "${AGENT_MODE_FILTER:-}" ]]; then fold_args+=(--filter "${AGENT_MODE_FILTER}"); fi
    isolated "${out}/folds" "${fold_args[@]}" --out "@RUN@/out/folds.jsonl" > "${out}/folds.log" 2>&1 || status=$?
    if [[ "${status}" == "0" ]]; then
      python3 "${SCRIPT_DIR}/fold_report.py" "${out}/folds/folds.jsonl" --out "${out}/report" || status=$?
    fi
    ;;
  stress)
    plan="${out}/plan"
    python3 "${SCRIPT_DIR}/build_stress_conversations.py" "${plan}" --config "${CONFIG}" \
      --suite "${SUITES}/OrchestratorAgentV2" | tee "${out}/plan.txt"
    parts=()
    for part in $(tr ',' ' ' <<< "${AGENT_MODE_STRESS_PARTS:-cases,matrix,soak}"); do
      part_runs="${runs}"; part_iterations="${max_iterations}"
      if [[ "${part}" == "soak" ]]; then part_runs="${AGENT_MODE_RUNS:-$(config_value stress.soakRuns.value)}"; fi
      if [[ "${part}" == "cases" ]]; then part_iterations="$(config_value stress.caseMaxIterations.value)"; fi
      stress_args=(stress-run --part "${part}" --model "${model}" --runs "${part_runs}" --max-iterations "${part_iterations}"
                   --context-window "$(config_value stress.contextWindow.value)" --concurrency "${concurrency}"
                   --first-run "${AGENT_MODE_FIRST_RUN:-1}" --plan "${plan}")
      if [[ -n "${AGENT_MODE_FILTER:-}" ]]; then stress_args+=(--filter "${AGENT_MODE_FILTER}"); fi
      if [[ "${part}" == "soak" ]]; then stress_args+=(--soak-pauses "$(config_value stress.soakPauseSeconds.value)"); fi
      if [[ "${part}" == "cases" ]]; then stress_args+=(--kinds "$(config_value stress.caseKinds.value)"); fi
      isolated "${out}/${part}" "${stress_args[@]}" --out "@RUN@/out" > "${out}/${part}.log" 2>&1 || { status=$?; break; }
      parts+=("${out}/${part}")
    done
    if [[ "${status}" == "0" ]]; then
      python3 "${SCRIPT_DIR}/stress_report.py" "${parts[@]}" --out "${out}/report" --config "${CONFIG}" || status=$?
    fi
    ;;
  heldout)
    isolated "${out}/heldout" "${arm_args[@]}" --heldout --out "@RUN@/out/heldout-aggregate.json" \
      > "${out}/heldout.log" 2>&1 || status=$?
    ;;
  baselines)
    python3 - "${out}/manifest.json" "${REPO_ROOT}" "${model}" "${runs}" "${max_iterations}" <<'PY'
import json, pathlib, subprocess, sys
path, repo, model, runs, iters = sys.argv[1:]
def git(*args):
    return subprocess.run(["git", *args], cwd=repo, capture_output=True, text=True).stdout.strip()
resolved = json.loads((pathlib.Path(repo) / "Packages/OsaurusEvals/Package.resolved").read_text())
pins = {p["identity"]: p["state"].get("revision") for p in resolved["pins"] if "mlx" in p["identity"]}
json.dump({"source": git("rev-parse", "HEAD"), "dirty": bool(git("status", "--porcelain", "--untracked-files=no")),
           "pins": pins, "model": model, "runs": int(runs), "armMaxIterations": int(iters),
           "devSetOnly": True}, open(path, "w"), indent=2)
PY
    for suite in Orchestrator AgentLoop AgentLoopFrontier; do
      rc=0
      isolated "${out}/router-${suite}" run --suite "${SUITES}/${suite}" --model "${model}" \
        --repeat "${runs}" --out-dir "@RUN@/out" > "${out}/router-${suite}.log" 2>&1 || rc=$?
      echo "lane: router ${suite} exit=${rc}"
      if [[ "${rc}" == "90" || "${rc}" == "91" || "${rc}" == "92" || "${rc}" == "93" ]]; then status="${rc}"; break; fi
    done
    if [[ "${status}" == "0" ]]; then run_dev || status=$?; fi
    ;;
esac
echo "lane: ${lane} ${target} exit=${status} (dev-set scores only)"
exit "${status}"
