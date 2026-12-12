#!/usr/bin/env bash
set -uo pipefail

# Osaurus optimization loop — one command: prep → run every suite per
# model into a timestamped dir → cross-model matrix (scoreboard) →
# (optional) diff vs a saved baseline. This is the maintainer pipeline:
# run it, read the matrix + diff, fix a root cause, run it again, and
# promote the new dir to baseline when the delta is a win.
#
#   measure ──▶ scoreboard ──▶ diff vs baseline ──▶ triage/promote
#
# It is NOT an agent orchestrator: it's a robust test driver. Local-model
# work stays sequential (one MLX process at a time keeps GPU work from
# contending); each model's suites run in ONE process so the model loads
# and warms once (multi-suite mode); remote-provider models — network-bound,
# no GPU contention — run in a parallel lane when PARALLEL_REMOTE=1.
#
# Env overrides:
#   MODELS         space-separated model ids run through the LLM suites.
#                  Default: "foundation auto" — "auto" resolves to the currently
#                  configured local model (a bare shortcut like "qwen3-4b" does
#                  NOT resolve to a repo tail and would error every case, so the
#                  default stays resolvable). Pass a full repo id to pin a local
#                  model, e.g. MODELS="foundation mlx-community/Qwen3.5-4B-OptiQ-4bit".
#                  Add a remote frontier with e.g.
#                  MODELS="foundation auto xai/grok-4.7" (requires XAI_API_KEY).
#   DET_MODEL      model for the deterministic / model-independent suites
#                  (no LLM call). Default: "auto".
#   LLM_SUITES     space-separated per-model suites to run. Default is the full
#                  set; override to scope a run, e.g.
#                  LLM_SUITES="Subagent ComputerUseLoop SandboxFrontier".
#   DET_SUITES     space-separated model-free suites (override to scope/skip).
#   LOOP_OUT_ROOT  parent dir for timestamped runs. Default build/evals/loop.
#   BASELINE       dir of a previous run to diff against (enables the gate).
#   FILTER         only run cases whose id contains this substring.
#   STRICT         "1" → exit non-zero if BASELINE diff finds blocking
#                  regressions (CI gate). Default off (case failures are
#                  the signal we measure, not a loop failure).
#   RECORD         "1" → also refresh reports/SNAPSHOT.{md,json} (the latest
#                  committed scoreboard) and append one row per model to
#                  reports/history.jsonl (the append-only trend log), so the
#                  run is publishable with a tiny diff. Default off: a bare
#                  run only writes the git-ignored timestamped dir. See
#                  reports/README.md for the commit workflow.
#   LABEL          free-form note recorded in each history row (with RECORD=1),
#                  e.g. LABEL="qwen tool-call fix".
#   SNAPSHOT_DIR   where the committed scoreboard lives. Default <repo>/reports.
#   SKIP_DET       "1" → skip the deterministic (model-independent) suites and
#                  run only the per-model LLM suites. Used by the crowdsourced
#                  contribution flow (scripts/evals/contribute.sh): those suites
#                  validate Osaurus's own parsing and don't vary by the
#                  contributor's model, so they add nothing to a per-model
#                  compatibility report. Default off.
#   OSAURUS_EVALS_SKIP_PREP=1   skip the asset-prep step.
#   SUITE_TIMEOUT_SEC   hard wall-clock cap (seconds) PER SUITE. Multi-suite
#                  batches get cap × suite-count for the whole subprocess.
#                  Backstop so a wedged process can't stall the
#                  whole sequential matrix (the in-process per-case watchdog,
#                  OSAURUS_EVALS_CASE_TIMEOUT_SEC, is the first line of
#                  defense; this catches a hang the in-process timer can't,
#                  e.g. a CPU-bound spin that never yields). Default 2700
#                  (45m). 0 disables. Requires `timeout`/`gtimeout` on PATH;
#                  if neither is present the cap is skipped with a warning.
#   EVALS_REPEAT   run every case N times per suite (one process, model stays
#                  warm) and report merged majority outcomes + passRate; flaky
#                  rows are marked and the diff treats their flips as
#                  non-blocking. Default 1 (single execution).
#   EVALS_TRANSCRIPTS "1" (default) → pass --transcripts so every failed or
#                  errored LLM case keeps its FULL transcript (system prompt,
#                  tool calls + result previews, final text) in a
#                  <report>.transcripts/ sidecar inside the run dir. The run
#                  dir is git-ignored, so nothing sensitive can land in a
#                  commit; RECORD=1 snapshots never copy sidecars. "0" turns
#                  it off.
#   OSAURUS_EVALS_SIM_RAM_GB  simulate a smaller target machine's memory
#                  policy (e.g. 16 for the 16 GB Mac profile). The eval CLI
#                  scales memorySafety.customPhysicalMemoryFraction through
#                  the production resolver so the resolved ABSOLUTE load
#                  budget equals the target machine's, and defaults the
#                  disk-L2 cap to a safe 2 GB (an explicit
#                  OSAURUS_EVALS_DISK_L2_CAP_GB still wins). Artifacts carry
#                  BOTH the real host RAM and the simulated value, labelled
#                  SIMULATED — this proves the policy budget and footprint
#                  ceiling only, never real paging/thermal/memory-pressure
#                  behavior on the target machine. Values ≥ host RAM are
#                  ignored (label stays provenance-only).
#   CTX_OPTIMIZE   "1" → run the staged context-optimization search
#                  (`osaurus-evals optimize-context`) instead of the
#                  scoreboard matrix. See the mode block below for its
#                  CTX_* knobs; artifacts land under
#                  <run dir>/context-optimize/<model>/.
#   PARALLEL_REMOTE "1" (default) → when MODELS mixes local and remote-provider
#                  ids, run the remote models' LLM pass in a background lane
#                  concurrent with the local lane (remote decode is
#                  network-bound — no GPU contention). Every eval process runs
#                  in its own hermetic throwaway storage root (with copied
#                  chat/sandbox config snapshots), so concurrent lanes can
#                  never race each other — or the developer's live app — on
#                  the real ~/.osaurus. The sandbox-VM suite is still
#                  serialized across lanes with a lock (Apple Containerization
#                  is host-global). "0" restores the fully sequential order.
#   MIN_FREE_GB    minimum free disk space (GiB) required before starting a
#                  suite or batch; pauses when free space falls below this
#                  threshold and resumes only once free space reaches
#                  RESUME_FREE_GB. Default 6 / 10. Set SKIP_DISK_GUARD=1 to
#                  disable.
#   REQUIRE_AC     "1" → abort if the Mac is not on AC power (default 0: warn
#                  only). `caffeinate -i -s` is held automatically unless
#                  NO_CAFFEINATE=1.
#   OUT_DIR        explicit output directory (default build/evals/loop/<stamp>).
#   BIN_SNAPSHOT_ROOT  parent dir for per-SHA binary snapshots (default
#                  <LOOP_OUT_ROOT>/bins). Copies osaurus-evals + bundles +
#                  frameworks + metallib so later rebuilds cannot clobber a
#                  long-running pass. Set SNAPSHOT_BIN=0 to run in-place.
#   EVALS_THINKING optional "on" or "off" → pass `--thinking <mode>` to runs.
#   EVALS_RESUME   "1" → pass `--resume` when re-running into an existing OUT_DIR.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
EVALS_PKG="${REPO_ROOT}/Packages/OsaurusEvals"

MODELS="${MODELS:-foundation auto}"
DET_MODEL="${DET_MODEL:-auto}"
LOOP_OUT_ROOT="${LOOP_OUT_ROOT:-${REPO_ROOT}/build/evals/loop}"
OUT_DIR="${OUT_DIR:-}"
BASELINE="${BASELINE:-}"
FILTER="${FILTER:-}"
STRICT="${STRICT:-0}"
RECORD="${RECORD:-0}"
LABEL="${LABEL:-}"
SNAPSHOT_DIR="${SNAPSHOT_DIR:-${REPO_ROOT}/reports}"
SKIP_DET="${SKIP_DET:-0}"
SUITE_TIMEOUT_SEC="${SUITE_TIMEOUT_SEC:-2700}"
EVALS_BUILD_CONFIGURATION="${EVALS_BUILD_CONFIGURATION:-debug}"
MIN_FREE_GB="${MIN_FREE_GB:-6}"
RESUME_FREE_GB="${RESUME_FREE_GB:-10}"
DISK_GUARD_POLL_SEC="${DISK_GUARD_POLL_SEC:-60}"
SKIP_DISK_GUARD="${SKIP_DISK_GUARD:-0}"
REQUIRE_AC="${REQUIRE_AC:-0}"
NO_CAFFEINATE="${NO_CAFFEINATE:-0}"
SNAPSHOT_BIN="${SNAPSHOT_BIN:-1}"
BIN_SNAPSHOT_ROOT="${BIN_SNAPSHOT_ROOT:-${LOOP_OUT_ROOT}/bins}"
EVALS_THINKING="${EVALS_THINKING:-}"
EVALS_RESUME="${EVALS_RESUME:-0}"
EVALS_TRANSCRIPTS_ALL="${EVALS_TRANSCRIPTS_ALL:-0}"

# Resolve a `timeout`-compatible command once (GNU coreutils ships `gtimeout`
# on macOS via Homebrew; Linux/CI has `timeout`). Empty when neither exists,
# in which case the per-suite cap is a documented no-op (the in-process
# per-case watchdog still applies).
TIMEOUT_BIN=""
if command -v gtimeout >/dev/null 2>&1; then
  TIMEOUT_BIN="gtimeout"
elif command -v timeout >/dev/null 2>&1; then
  TIMEOUT_BIN="timeout"
fi

# Suites that never call an LLM (pure-data validators + the embedder-only
# capability_search lane) — run ONCE with DET_MODEL.
# Override with a space-separated DET_SUITES env var (e.g. a scoped run).
# `read -ra` is the robust, SC2206-clean way to split the space-separated
# override/default into the array (and is bash 3.2-safe). The `${VAR:-...}`
# default is expanded before `read` reassigns the same name.
read -ra DET_SUITES <<< "${DET_SUITES:-AgentChannels ArgumentCoercion CapabilitySearch ComputerUse PrefixHash SandboxDiagnostics Schema ScreenContext ToolEnvelope ToolResultGrounding}"
# Suites that drive a model (or the sandbox VM) — run PER model.
# `Subagent` runs all subagent flows through the one SubagentSession host:
# its scripted cases are model-independent (identical per model) while the live
# lanes (spawn, computer_use-on-scripted-world, image) vary with
# the run model, so it lands real `subagent` rows in the cross-model matrix.
# Override with a space-separated LLM_SUITES env var to scope a run, e.g.
# LLM_SUITES="Subagent ComputerUseLoop SandboxFrontier" for a subagent-focused matrix.
# `read -ra` splits the override/default into the array (SC2206-clean, bash 3.2-safe).
read -ra LLM_SUITES <<< "${LLM_SUITES:-AgentDB AgentLoop AgentLoopFrontier CacheProof CapabilityClaims Coding ComputerUseLoop Configurator Everyday HTTPAPI Memory MicroPerf Orchestrator PromptInjection ReasoningChannel SandboxFrontier Subagent}"

log() { printf '[opt-loop] %s\n' "$*"; }

# Fail before a long build/model load when a configured suite was renamed or
# removed. A stale name previously produced only a late "no report" warning,
# silently shrinking the optimization gate.
validate_suite_list() {
  local missing=0 suite
  if [[ "${SKIP_DET}" != "1" ]]; then
    for suite in "${DET_SUITES[@]}"; do
      if [[ ! -d "${EVALS_PKG}/Suites/${suite}" ]]; then
        log "ERROR: configured suite does not exist: Suites/${suite}"
        missing=1
      fi
    done
  fi
  for suite in "${LLM_SUITES[@]}"; do
    if [[ ! -d "${EVALS_PKG}/Suites/${suite}" ]]; then
      log "ERROR: configured suite does not exist: Suites/${suite}"
      missing=1
    fi
  done
  [[ ${missing} -eq 0 ]]
}

if ! validate_suite_list; then
  exit 2
fi

# ── 0. Host power + free-disk guards ─────────────────────────────────────
# Keep the Mac awake across long local-model passes and warn/abort when on
# battery (macOS `caffeinate -s` only prevents sleep on AC power).
check_ac_power() {
  if ! command -v pmset >/dev/null 2>&1; then
    return 0
  fi
  local batt
  batt="$(pmset -g batt 2>/dev/null || true)"
  if [[ -n "${batt}" ]] && ! printf '%s\n' "${batt}" | grep -q 'AC Power'; then
    if [[ "${REQUIRE_AC}" == "1" ]]; then
      log "ERROR: Mac is not on AC power (REQUIRE_AC=1). Plug in power and retry."
      exit 2
    fi
    log "WARNING: Mac is not on AC power — caffeinate -s will not prevent sleep if the lid closes (set REQUIRE_AC=1 to abort on battery)."
  fi
}

CAFFEINATE_PID=""
# shellcheck disable=SC2329  # invoked via trap EXIT
cleanup_caffeinate() {
  if [[ -n "${CAFFEINATE_PID}" ]]; then
    kill "${CAFFEINATE_PID}" 2>/dev/null || true
  fi
}

start_caffeinate() {
  if [[ "${NO_CAFFEINATE}" == "1" ]] || ! command -v caffeinate >/dev/null 2>&1; then
    return 0
  fi
  caffeinate -i -s -w "$$" &
  CAFFEINATE_PID=$!
  trap cleanup_caffeinate EXIT
  log "Holding wake assertion via caffeinate -i -s (pid=${CAFFEINATE_PID})."
}

free_gb_on() {
  local target="$1"
  while [[ ! -e "${target}" && "${target}" != "/" ]]; do
    target="$(dirname "${target}")"
  done
  df -Pk "${target}" | awk 'NR==2 {printf "%d", int($4 / 1048576)}'
}

wait_for_disk_space() {
  [[ "${SKIP_DISK_GUARD}" == "1" ]] && return 0
  local target="${1:-${LOOP_OUT_ROOT}}"
  local free_gb
  free_gb="$(free_gb_on "${target}")"
  if (( free_gb >= MIN_FREE_GB )); then
    return 0
  fi
  log "WARNING: free disk space ${free_gb} GB < ${MIN_FREE_GB} GB on ${target}; pausing until >= ${RESUME_FREE_GB} GB…"
  while (( free_gb < RESUME_FREE_GB )); do
    sleep "${DISK_GUARD_POLL_SEC}"
    free_gb="$(free_gb_on "${target}")"
    log "  free disk space: ${free_gb} GB (resuming at ${RESUME_FREE_GB} GB)…"
  done
  log "Free disk space recovered (${free_gb} GB >= ${RESUME_FREE_GB} GB); resuming."
}

# Resolve relative paths against REPO_ROOT before any subshell `cd`s into
# Packages/OsaurusEvals (otherwise relative OUT_DIR / BIN_SNAPSHOT_ROOT / BIN
# break with rc=127 inside `run_suite` / `run_suites_batch`).
abs_path() {
  case "$1" in
    /*) printf '%s' "$1" ;;
    *) printf '%s/%s' "${REPO_ROOT}" "$1" ;;
  esac
}

LOOP_OUT_ROOT="$(abs_path "${LOOP_OUT_ROOT}")"
[[ -n "${OUT_DIR}" ]] && OUT_DIR="$(abs_path "${OUT_DIR}")"
[[ -n "${BASELINE}" ]] && BASELINE="$(abs_path "${BASELINE}")"
BIN_SNAPSHOT_ROOT="$(abs_path "${BIN_SNAPSHOT_ROOT}")"
[[ -n "${BIN:-}" ]] && BIN="$(abs_path "${BIN}")"

check_ac_power
start_caffeinate
wait_for_disk_space "${LOOP_OUT_ROOT}"

STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="${OUT_DIR:-${LOOP_OUT_ROOT}/${STAMP}}"
mkdir -p "${OUT}" "${LOOP_OUT_ROOT}"

# Copy a path using APFS clonefile (-c) when available so per-SHA binary
# snapshots cost almost zero extra disk space, falling back to plain cp.
clone_copy() {
  local src="$1" dst="$2"
  cp -cR "${src}" "${dst}" 2>/dev/null || cp -R "${src}" "${dst}"
}

# ── 1. Prep + build + per-SHA binary snapshot ────────────────────────────
ENTITLEMENTS="${EVALS_PKG}/osaurus-evals.entitlements"
ensure_signed_eval_binary() {
  local bin_path="$1"
  if [[ -f "${ENTITLEMENTS}" ]] \
    && ! codesign -d --entitlements - "${bin_path}" 2>/dev/null \
         | grep -q 'com.apple.security.virtualization'; then
    log "Signing ${bin_path} with eval entitlements (sandbox VM support)…"
    codesign --force --sign - --entitlements "${ENTITLEMENTS}" "${bin_path}" \
      || log "WARNING: codesign failed — SandboxFrontier cases will skip"
  fi
}

if [[ -n "${BIN:-}" && -x "${BIN}" ]]; then
  log "Using prebuilt osaurus-evals binary: ${BIN}"
  ensure_signed_eval_binary "${BIN}"
else
  if [[ "${OSAURUS_EVALS_SKIP_PREP:-0}" != "1" ]]; then
    log "Preparing eval assets (metallib + embedder)…"
    bash "${SCRIPT_DIR}/prepare-evals-env.sh"
  fi

  log "Building osaurus-evals…"
  swift build --package-path "${EVALS_PKG}" -c "${EVALS_BUILD_CONFIGURATION}" >/dev/null
  BUILT_BIN_DIR="$(swift build --package-path "${EVALS_PKG}" -c "${EVALS_BUILD_CONFIGURATION}" --show-bin-path)"
  BUILT_BIN="${BUILT_BIN_DIR}/osaurus-evals"
  if [[ ! -x "${BUILT_BIN}" ]]; then
    log "ERROR: osaurus-evals binary not found at ${BUILT_BIN}"
    exit 2
  fi
  ensure_signed_eval_binary "${BUILT_BIN}"

  if [[ "${SNAPSHOT_BIN}" == "1" ]]; then
    GIT_SHA="$(git -C "${REPO_ROOT}" rev-parse --short=9 HEAD 2>/dev/null || echo unknown)"
    IS_DIRTY=0
    if [[ -n "$(git -C "${REPO_ROOT}" status --porcelain -- Packages/OsaurusCore Packages/OsaurusEvals 2>/dev/null || true)" ]]; then
      IS_DIRTY=1
    fi
    if [[ "${IS_DIRTY}" == "1" ]]; then
      BIN_TAG="${GIT_SHA}-dirty-${STAMP}"
    else
      BIN_TAG="${GIT_SHA}"
    fi
    SNAP_DIR="${BIN_SNAPSHOT_ROOT}/${BIN_TAG}"
    if [[ ! -x "${SNAP_DIR}/osaurus-evals" || "${IS_DIRTY}" == "1" ]]; then
      rm -rf "${SNAP_DIR}"
      mkdir -p "${SNAP_DIR}"
      clone_copy "${BUILT_BIN}" "${SNAP_DIR}/osaurus-evals"
      shopt -s nullglob
      for asset in "${BUILT_BIN_DIR}"/*.bundle "${BUILT_BIN_DIR}"/*.framework; do
        clone_copy "${asset}" "${SNAP_DIR}/$(basename "${asset}")"
      done
      shopt -u nullglob
      if [[ -d "${BUILT_BIN_DIR}/PackageFrameworks" ]]; then
        clone_copy "${BUILT_BIN_DIR}/PackageFrameworks" "${SNAP_DIR}/PackageFrameworks"
      fi
      for metallib in default.metallib mlx.metallib; do
        if [[ -f "${BUILT_BIN_DIR}/${metallib}" ]]; then
          clone_copy "${BUILT_BIN_DIR}/${metallib}" "${SNAP_DIR}/${metallib}"
        fi
      done
      ensure_signed_eval_binary "${SNAP_DIR}/osaurus-evals"
    fi
    if ! "${SNAP_DIR}/osaurus-evals" --help >/dev/null 2>&1; then
      log "ERROR: snapshotted binary failed smoke check: ${SNAP_DIR}/osaurus-evals"
      exit 2
    fi
    BIN="${SNAP_DIR}/osaurus-evals"
    log "Pinned eval binary: ${BIN}"
  else
    BIN="${BUILT_BIN}"
  fi
fi

# Auto-wire osaurus-js-host when workflow/architect/orchestrator/firstrun suites
# are selected and the caller did not already provide OSAURUS_JS_HOST_PATH.
if [[ -z "${OSAURUS_JS_HOST_PATH:-}" ]]; then
  need_js_host=0
  for s in "${LLM_SUITES[@]}"; do
    case "${s}" in
      Workflow|Architect|ArchitectInline|FirstRun|Orchestrator|Onboarding)
        need_js_host=1
        break
        ;;
    esac
  done
  if [[ "${need_js_host}" == "1" ]]; then
    log "Building osaurus-js-host for workflow/orchestrator suites…"
    if swift build --package-path "${REPO_ROOT}/Packages/OsaurusCore" --product osaurus-js-host -c "${EVALS_BUILD_CONFIGURATION}" >/dev/null; then
      JS_HOST_BIN="$(swift build --package-path "${REPO_ROOT}/Packages/OsaurusCore" --show-bin-path -c "${EVALS_BUILD_CONFIGURATION}")/osaurus-js-host"
      if [[ -x "${JS_HOST_BIN}" ]]; then
        if [[ "${SNAPSHOT_BIN}" == "1" && -n "${SNAP_DIR:-}" && -d "${SNAP_DIR}" ]]; then
          clone_copy "${JS_HOST_BIN}" "${SNAP_DIR}/osaurus-js-host"
          export OSAURUS_JS_HOST_PATH="${SNAP_DIR}/osaurus-js-host"
        else
          export OSAURUS_JS_HOST_PATH="${JS_HOST_BIN}"
        fi
        log "Wired OSAURUS_JS_HOST_PATH=${OSAURUS_JS_HOST_PATH}"
      fi
    else
      log "WARNING: failed to build osaurus-js-host; workflow code nodes may fail."
    fi
  fi
fi

log "Run dir: ${OUT}"

# ── Context-optimization mode (CTX_OPTIMIZE=1) ───────────────────────────
# Runs the staged `optimize-context` search instead of the scoreboard
# matrix: deterministic surface census → one-factor ablations → pruning →
# combination candidates → sequential warm-model quality runs (baseline
# first, one process per model so the model loads once) → flake-aware
# no-regression gate vs the in-process baseline → Pareto artifacts
# (plan.json, baseline.json, candidate-*.json, pareto.{json,md}) under
# <run dir>/context-optimize/<model>/.
#
#   CTX_SUITES     suites for the quality lane. Default "AgentLoop".
#   CTX_REPEAT     trials per case (default 3 — the search phase floor).
#   CTX_MIN_SAVINGS surface-token prune floor (default 25).
#   CTX_MAX_CANDIDATES model-tested candidate cap (default 10).
#   CTX_CENSUS_ONLY "1" → stop after the deterministic plan (no model runs).
#
# The judge stays whatever JUDGE_MODEL/XAI_API_KEY resolve to — pin it for
# comparable runs (see Packages/OsaurusEvals/README.md).
if [[ "${CTX_OPTIMIZE:-0}" == "1" ]]; then
  read -ra CTX_SUITES <<< "${CTX_SUITES:-AgentLoop}"
  ctx_suite_args=()
  for suite in "${CTX_SUITES[@]}"; do
    if [[ ! -d "${EVALS_PKG}/Suites/${suite}" ]]; then
      log "ERROR: CTX_SUITES entry does not exist: Suites/${suite}"
      exit 2
    fi
    ctx_suite_args+=(--suite "${EVALS_PKG}/Suites/${suite}")
  done
  ctx_filter_args=()
  [[ -n "${FILTER}" ]] && ctx_filter_args=(--filter "${FILTER}")
  ctx_census_args=()
  [[ "${CTX_CENSUS_ONLY:-0}" == "1" ]] && ctx_census_args=(--census-only)
  ctx_exit=0
  for model in ${MODELS}; do
    model_label="$(printf '%s' "${model}" | tr '/' '-')"
    ctx_out="${OUT}/context-optimize/${model_label}"
    mkdir -p "${ctx_out}"
    log "optimize-context: ${model} → ${ctx_out}"
    "${BIN}" optimize-context \
      "${ctx_suite_args[@]}" \
      --model "${model}" \
      --out-dir "${ctx_out}" \
      --repeat "${CTX_REPEAT:-3}" \
      --min-savings "${CTX_MIN_SAVINGS:-25}" \
      --max-candidates "${CTX_MAX_CANDIDATES:-10}" \
      --resume \
      "${ctx_filter_args[@]}" \
      "${ctx_census_args[@]}" \
      || ctx_exit=$?
    [[ -f "${ctx_out}/pareto.md" ]] && log "pareto: ${ctx_out}/pareto.md"
  done
  exit "${ctx_exit}"
fi

# Surface the simulated target-RAM profile loudly at the top of the run so a
# reader of the log can never mistake a policy-budget simulation for a real
# constrained-hardware run. The eval CLI applies (and re-logs) the actual
# runtime override per process; values ≥ host RAM are ignored there.
if [[ -n "${OSAURUS_EVALS_SIM_RAM_GB:-}" ]]; then
  log "SIMULATED target-RAM profile: ${OSAURUS_EVALS_SIM_RAM_GB} GB (policy budget only — NOT real hardware proof)"
fi

filter_args=()
[[ -n "${FILTER}" ]] && filter_args=(--filter "${FILTER}")

# Optional per-case repeat trials (EVALS_REPEAT=N → merged majority outcome +
# passRate per case; the kit marks inconsistent rows flaky).
repeat_args=()
[[ "${EVALS_REPEAT:-1}" != "1" ]] && repeat_args=(--repeat "${EVALS_REPEAT}")

# Failed-case transcript sidecars (on by default: the run dir is git-ignored,
# and a failed row without its transcript usually means a re-run).
transcript_args=()
if [[ "${EVALS_TRANSCRIPTS_ALL}" == "1" ]]; then
  transcript_args=(--transcripts-all)
elif [[ "${EVALS_TRANSCRIPTS:-1}" == "1" ]]; then
  transcript_args=(--transcripts)
fi

thinking_args=()
[[ -n "${EVALS_THINKING}" ]] && thinking_args=(--thinking "${EVALS_THINKING}")

resume_args=()
[[ "${EVALS_RESUME}" == "1" ]] && resume_args=(--resume)

# Sanitize a model id into a filename-safe label (xai/grok-4.3 → xai-grok-4.3).
label_for() { printf '%s' "$1" | tr '/' '-'; }

# Remote-provider routing prefixes the CLI can bootstrap ephemerally — must
# mirror `EvalRemoteProviderBootstrap.presets`. A slash alone doesn't mean
# remote (local HF repo ids like mlx-community/Qwen3-4B also have one); only
# a known provider prefix routes off-device.
REMOTE_PREFIXES="xai openai groq openrouter anthropic google huggingface deepseek nearai"
is_remote_model() {
  local model="$1"
  case "${model}" in */*) ;; *) return 1 ;; esac
  local prefix
  prefix="$(printf '%s' "${model%%/*}" | tr '[:upper:]' '[:lower:]')"
  local p
  for p in ${REMOTE_PREFIXES}; do
    [[ "${prefix}" == "${p}" ]] && return 0
  done
  return 1
}

# Default OSAURUS_HOST_VERSION from docs/appcast.xml (matching Makefile) when
# unset so standalone runs of optimization-loop.sh can load version-gated local
# model bundles instead of failing every case with "app's version could not be read".
if [[ -z "${OSAURUS_HOST_VERSION:-}" && -f "${REPO_ROOT}/docs/appcast.xml" ]]; then
  _appcast_ver="$(sed -n 's:.*<sparkle\:shortVersionString>\(.*\)</sparkle\:shortVersionString>.*:\1:p' "${REPO_ROOT}/docs/appcast.xml" | head -1)"
  if [[ -n "${_appcast_ver}" ]]; then
    export OSAURUS_HOST_VERSION="${_appcast_ver}"
  fi
fi

# Serialize sandbox-VM suites across parallel lanes: Apple Containerization
# state (rootfs, container name) is host-global, and two concurrent boots can
# corrupt the guest. mkdir is the atomic test-and-set; record the owning PID
# inside the lock dir so an interrupted run reusing OUT_DIR can recover a
# stale lock instead of waiting forever.
SANDBOX_LOCK_DIR="${OUT}/.sandbox-vm.lock"
with_sandbox_lock() {
  local waited=0
  while ! mkdir "${SANDBOX_LOCK_DIR}" 2>/dev/null; do
    if [[ -f "${SANDBOX_LOCK_DIR}/pid" ]]; then
      local owner_pid
      owner_pid="$(cat "${SANDBOX_LOCK_DIR}/pid" 2>/dev/null || true)"
      if [[ "${owner_pid}" =~ ^[0-9]+$ ]] && ! kill -0 "${owner_pid}" 2>/dev/null; then
        log "  breaking stale sandbox-VM lock held by dead pid=${owner_pid}"
        rm -rf "${SANDBOX_LOCK_DIR}" 2>/dev/null || true
        continue
      fi
    elif (( waited >= 15 )); then
      # Legacy/empty lock dir without a pid file from an interrupted prior run
      # reusing OUT_DIR; break it after a short grace period.
      log "  breaking stale ownerless sandbox-VM lock (${SANDBOX_LOCK_DIR})"
      rm -rf "${SANDBOX_LOCK_DIR}" 2>/dev/null || true
      continue
    fi
    sleep 5
    waited=$((waited + 5))
    if (( waited % 300 == 0 )); then
      log "  (waited ${waited}s for the sandbox-VM lock…)"
    fi
  done
  printf '%s\n' "$$" > "${SANDBOX_LOCK_DIR}/pid" 2>/dev/null || true
  "$@"
  local rc=$?
  rm -rf "${SANDBOX_LOCK_DIR}" 2>/dev/null || true
  return ${rc}
}

run_suite() {
  # run_suite <model> <label> <suite>
  local model="$1" label="$2" suite="$3"
  local out_path="${OUT}/${label}-${suite}.json"
  local log_path="${OUT}/${label}-${suite}.log"
  wait_for_disk_space "${OUT}"
  log "  ${label} / ${suite} …"
  # NOTE: `${filter_args[@]+"${filter_args[@]}"}` (not a bare
  # `"${filter_args[@]}"`) — under `set -u`, macOS's stock bash 3.2 treats an
  # EMPTY array expansion as an unbound variable and aborts before invoking the
  # binary, which silently zeroes every suite (no `--out` JSON written). The
  # `+`-guarded form expands to nothing when no FILTER is set and to the args
  # otherwise, safe on bash 3.2.
  # Optional hard cap on the suite/model subprocess. `gtimeout --signal=KILL`
  # after a grace TERM so a process wedged in an uninterruptible state is still
  # reaped; rc=124 marks the timeout in the log for triage.
  local timeout_cmd=()
  if [[ -n "${TIMEOUT_BIN}" && "${SUITE_TIMEOUT_SEC}" != "0" ]]; then
    timeout_cmd=("${TIMEOUT_BIN}" --kill-after=30 "${SUITE_TIMEOUT_SEC}")
  fi
  ( cd "${EVALS_PKG}" && "${timeout_cmd[@]+${timeout_cmd[@]}}" "${BIN}" run \
      --suite "Suites/${suite}" \
      --model "${model}" \
      --out "${out_path}" \
      ${repeat_args[@]+"${repeat_args[@]}"} \
      ${transcript_args[@]+"${transcript_args[@]}"} \
      ${thinking_args[@]+"${thinking_args[@]}"} \
      ${resume_args[@]+"${resume_args[@]}"} \
      ${filter_args[@]+"${filter_args[@]}"} ) >"${log_path}" 2>&1
  local rc=$?
  if [[ ${rc} -eq 124 || ${rc} -eq 137 ]]; then
    log "    rc=${rc} (SUITE TIMEOUT after ${SUITE_TIMEOUT_SEC}s) → ${label}/${suite} KILLED"
  else
    log "    rc=${rc} → ${out_path##*/}"
  fi
  # A missing report means the run failed BEFORE writing (bad model id, startup
  # crash, or a script-level error) — distinct from case failures, which still
  # produce a JSON. Surface it loudly so a systematic failure can't hide behind
  # the intentional `return 0` below.
  if [[ ! -s "${out_path}" ]]; then
    log "    WARNING: no report written for ${label}/${suite} — see ${log_path##*/}"
  fi
  return 0  # case failures are the measurement, never abort the loop
}

run_suites_batch() {
  # run_suites_batch <model> <label> <batch-name> <suite...>
  # ONE CLI process for all the suites: the model loads + warms once and stays
  # resident across them (the CLI's repeatable --suite mode) — the biggest
  # wall-clock lever for a local-model pass vs. the old process-per-suite
  # order. Report names match run_suite's exactly (--out-dir + --out-prefix
  # resolve to ${OUT}/${label}-<Suite>.json), so matrix/diff see no change.
  local model="$1" label="$2" batch="$3"
  shift 3
  local suites=("$@")
  [[ ${#suites[@]} -eq 0 ]] && return 0
  if [[ ${#suites[@]} -eq 1 ]]; then
    run_suite "${model}" "${label}" "${suites[0]}"
    return 0
  fi
  local log_path="${OUT}/${label}-${batch}.log"
  local suite_args=()
  local s
  for s in "${suites[@]}"; do
    suite_args+=(--suite "Suites/${s}")
  done
  wait_for_disk_space "${OUT}"
  log "  ${label} / ${#suites[@]} suites in one process: ${suites[*]}"
  # SUITE_TIMEOUT_SEC is a per-suite cap; the batch process gets cap × count.
  local batch_timeout=$((SUITE_TIMEOUT_SEC * ${#suites[@]}))
  local timeout_cmd=()
  if [[ -n "${TIMEOUT_BIN}" && "${SUITE_TIMEOUT_SEC}" != "0" ]]; then
    timeout_cmd=("${TIMEOUT_BIN}" --kill-after=30 "${batch_timeout}")
  fi
  ( cd "${EVALS_PKG}" && "${timeout_cmd[@]+${timeout_cmd[@]}}" "${BIN}" run \
      "${suite_args[@]}" \
      --model "${model}" \
      --out-dir "${OUT}" \
      --out-prefix "${label}-" \
      ${repeat_args[@]+"${repeat_args[@]}"} \
      ${transcript_args[@]+"${transcript_args[@]}"} \
      ${thinking_args[@]+"${thinking_args[@]}"} \
      ${resume_args[@]+"${resume_args[@]}"} \
      ${filter_args[@]+"${filter_args[@]}"} ) >"${log_path}" 2>&1
  local rc=$?
  if [[ ${rc} -eq 124 || ${rc} -eq 137 ]]; then
    log "    rc=${rc} (BATCH TIMEOUT after ${batch_timeout}s) → ${label} batch KILLED"
  else
    log "    rc=${rc} → ${label}-*.json"
  fi
  # Self-heal: a timeout/watchdog kill mid-batch leaves LATER suites
  # reportless — a robustness gap process-per-suite never had. Re-run just the
  # missing suites individually so one wedged suite can't zero its siblings.
  # If EVERY suite is missing the failure is systematic (bad model id, startup
  # crash); re-running each would fail identically, so only warn loudly.
  local missing=()
  for s in "${suites[@]}"; do
    [[ -s "${OUT}/${label}-${s}.json" ]] || missing+=("${s}")
  done
  if [[ ${#missing[@]} -eq ${#suites[@]} ]]; then
    log "    WARNING: batch wrote no reports at all for ${label} — see ${log_path##*/}"
  elif [[ ${#missing[@]} -gt 0 ]]; then
    log "    batch left ${#missing[@]} suite(s) without a report; re-running individually…"
    for s in "${missing[@]}"; do
      run_suite "${model}" "${label}" "${s}"
    done
  fi
  return 0  # case failures are the measurement, never abort the loop
}

# LLM suites that boot the Apple Containerization VM — split out of the batch
# so with_sandbox_lock can serialize them across the parallel lanes. The VM is
# the only host-global resource worth a lock: ComputerUseLoop drives an
# in-process scripted world, so serializing it would only cost the local
# lane an extra model load for no safety gain.
SANDBOX_VM_SUITES="SandboxFrontier"

run_model_lane() {
  # run_model_lane <model> <label> — the full LLM pass for one model: every
  # non-VM suite in one warm process, then the VM suites under the lock.
  local model="$1" label="$2"
  local batch_suites=() vm_suites=()
  local s
  for s in "${LLM_SUITES[@]}"; do
    if [[ " ${SANDBOX_VM_SUITES} " == *" ${s} "* ]]; then
      vm_suites+=("${s}")
    else
      batch_suites+=("${s}")
    fi
  done
  run_suites_batch "${model}" "llm-${label}" "batch" ${batch_suites[@]+"${batch_suites[@]}"}
  for s in ${vm_suites[@]+"${vm_suites[@]}"}; do
    # VM suites run hermetically like every other suite: the eval process's
    # isolated root carries a COPY of the host's provisioned sandbox.json
    # (so setupComplete reads true) and a `container/` symlink to the real
    # host-global VM runtime. Cross-lane contention on that shared VM is
    # serialized by with_sandbox_lock.
    with_sandbox_lock run_suite "${model}" "llm-${label}" "${s}"
  done
}

# ── 2. Deterministic suites (once) ───────────────────────────────────────
if [[ "${SKIP_DET}" == "1" ]]; then
  log "Skipping deterministic suites (SKIP_DET=1)."
else
  log "Deterministic suites (model=${DET_MODEL}):"
  run_suites_batch "${DET_MODEL}" "det" "batch" ${DET_SUITES[@]+"${DET_SUITES[@]}"}
fi

# ── 2b. Judge calibration (once) ─────────────────────────────────────────
# Grades the RESOLVED judge (JUDGE_MODEL / strong *_API_KEY / self-judge
# fallback) against fixtures with KNOWN verdicts — the judge doesn't vary by
# run model, so this runs once per loop, not once per MODELS entry. Burns a
# handful of judge calls (~1 per case). Skipped alongside SKIP_DET so the
# crowdsourced contribute flow (per-model compat only) is unchanged; skip
# individually with JUDGE_CAL=0.
if [[ "${SKIP_DET}" == "1" ]]; then
  JUDGE_CAL="${JUDGE_CAL:-0}"
else
  JUDGE_CAL="${JUDGE_CAL:-1}"
fi
if [[ "${JUDGE_CAL}" != "1" ]]; then
  log "Skipping judge calibration (SKIP_DET=${SKIP_DET}, JUDGE_CAL=${JUDGE_CAL})."
else
  log "Judge calibration (measures the judge itself):"
  run_suite "${DET_MODEL}" "judge" "JudgeCalibration"
fi

# ── 3. LLM suites (per model) ────────────────────────────────────────────
# Split MODELS into the local lane (sequential — MLX GPU work must not
# contend) and the remote lane (network-bound provider APIs). With
# PARALLEL_REMOTE=1 and both lanes non-empty, the remote lane runs in the
# background while the local lane keeps the GPU busy.
LOCAL_MODELS=()
REMOTE_MODELS=()
for model in ${MODELS}; do
  if is_remote_model "${model}"; then
    REMOTE_MODELS+=("${model}")
  else
    LOCAL_MODELS+=("${model}")
  fi
done

remote_lane() {
  # Each eval process already runs in its own hermetic storage root, so the
  # remote lane cannot race the local lane — or the developer's live app —
  # on shared config state.
  local model label
  for model in ${REMOTE_MODELS[@]+"${REMOTE_MODELS[@]}"}; do
    label="$(label_for "${model}")"
    log "LLM suites for model=${model} (label=${label}) [remote lane]:"
    run_model_lane "${model}" "${label}"
  done
}

PARALLEL_REMOTE="${PARALLEL_REMOTE:-1}"
if [[ "${PARALLEL_REMOTE}" == "1" && ${#REMOTE_MODELS[@]} -gt 0 && ${#LOCAL_MODELS[@]} -gt 0 ]]; then
  log "Parallel lanes: ${#LOCAL_MODELS[@]} local + ${#REMOTE_MODELS[@]} remote model(s) (PARALLEL_REMOTE=0 to serialize)."
  remote_lane &
  remote_lane_pid=$!
  for model in "${LOCAL_MODELS[@]}"; do
    label="$(label_for "${model}")"
    log "LLM suites for model=${model} (label=${label}) [local lane]:"
    run_model_lane "${model}" "${label}"
  done
  wait "${remote_lane_pid}" || true
  log "Remote lane finished."
else
  for model in ${MODELS}; do
    label="$(label_for "${model}")"
    log "LLM suites for model=${model} (label=${label}):"
    run_model_lane "${model}" "${label}"
  done
fi

# ── 4. Scoreboard (cross-model matrix) ───────────────────────────────────
log "Writing cross-model matrix…"
"${BIN}" matrix "${OUT}" \
  --out "${OUT}/matrix.json" \
  --markdown "${OUT}/matrix.md" || log "matrix step failed (non-fatal)"

# ── 4b. Record committed snapshot + history (opt-in: RECORD=1) ───────────
# Refresh the small, committed scoreboard. Raw per-case reports stay in the
# git-ignored run dir; only SNAPSHOT.{md,json} + the append-only history.jsonl
# are version-controlled (see reports/README.md). This rebuilds the snapshot
# from THIS run's reports so the latest committed scoreboard always matches the
# newest recorded run.
if [[ "${RECORD}" == "1" ]]; then
  rec_commit="$(git -C "${REPO_ROOT}" rev-parse --short HEAD 2>/dev/null || true)"
  log "Recording scoreboard → ${SNAPSHOT_DIR}/SNAPSHOT.{md,json} + history.jsonl"
  "${BIN}" matrix "${OUT}" \
    --out "${SNAPSHOT_DIR}/SNAPSHOT.json" \
    --markdown "${SNAPSHOT_DIR}/SNAPSHOT.md" \
    --history "${SNAPSHOT_DIR}/history.jsonl" \
    --commit "${rec_commit}" \
    --label "${LABEL}" || log "record step failed (non-fatal)"
fi

# ── 5. Diff vs baseline (optional gate) ──────────────────────────────────
gate_rc=0
if [[ -n "${BASELINE}" ]]; then
  if [[ -d "${BASELINE}" ]]; then
    log "Diffing against baseline ${BASELINE}…"
    # Build the optional gate flag as an array (not an unquoted command
    # substitution) so it's both word-split-safe — SC2046 — and bash 3.2-safe
    # via the same `+`-guarded empty-array expansion documented for filter_args.
    strict_args=()
    [[ "${STRICT}" == "1" ]] && strict_args=(--fail-on-regression)
    "${BIN}" diff "${BASELINE}" "${OUT}" \
      --out "${OUT}/diff.json" \
      --markdown "${OUT}/diff.md" \
      ${strict_args[@]+"${strict_args[@]}"}
    gate_rc=$?
  else
    log "WARNING: BASELINE='${BASELINE}' is not a directory; skipping diff."
  fi
fi

# ── 6. latest symlink + summary ──────────────────────────────────────────
ln -sfn "${OUT}" "${LOOP_OUT_ROOT}/latest"
echo ""
log "Done. Artifacts in ${OUT}"
log "  scoreboard: ${OUT}/matrix.md"
[[ -n "${BASELINE}" ]] && log "  diff:       ${OUT}/diff.md"
log "  promote to baseline:  BASELINE=${OUT} bash scripts/evals/optimization-loop.sh"
if [[ "${RECORD}" == "1" ]]; then
  log "  recorded:   ${SNAPSHOT_DIR}/SNAPSHOT.md + history.jsonl"
  log "  publish:    git add reports/SNAPSHOT.md reports/SNAPSHOT.json reports/history.jsonl && git commit"
else
  log "  (set RECORD=1 to refresh the committed reports/SNAPSHOT + history.jsonl)"
fi

if [[ "${STRICT}" == "1" && ${gate_rc} -ne 0 ]]; then
  log "STRICT gate: blocking regression(s) detected (exit 1)."
  exit 1
fi
exit 0
