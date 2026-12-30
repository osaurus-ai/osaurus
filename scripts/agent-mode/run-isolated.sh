#!/usr/bin/env bash
# Run osaurus-evals for agent mode inside the isolation sandbox.
#
#   scripts/agent-mode/run-isolated.sh [--cloud] [--keep] --out DIR -- <osaurus-evals args>
#
# The eval runs under scripts/agent-mode/isolation.sb against a throwaway
# run root, with strict bootstrap on (no copy of, or link to, the real
# ~/.osaurus). The run root is a sparse APFS image mounted inside a run
# directory in /private/tmp; the fingerprints stay in the run directory,
# outside what the eval can write. In the eval arguments, @RUN@ expands to
# the run root, so reports land inside it; DIR receives a copy afterwards.
#
# PATH gains one folder inside the run root holding only a `node` symlink
# (AGENT_MODE_NODE, default /opt/homebrew/bin/node, resolved), so checks
# that run Node find it without exposing anything else on the host PATH.
#
# --cloud passes NEARAI_API_KEY from the repository's .env to the eval,
#         refuses to start once the spend ledger reaches the cap in
#         Packages/OsaurusEvals/Config/agent-mode.json, and charges the
#         run's reports to the ledger afterwards.
# --keep  leaves the run directory in place.
#
# A running Osaurus app writes its own instance data, which the strict
# instance-roots check cannot tell apart from the eval's, so the wrapper
# refuses to start while one runs. A watcher lists in DIR/app-watch.log any
# that start between the two fingerprints.
#
# Other processes (system cache cleanup, other sessions) change eval-named
# leftovers in the shared folders the check watches, so the wrapper also
# refuses to start while any exists (isolation_fingerprint.py leftovers).
#
# Exit status: the eval's own status, 90 when the write-outside-root check
# fails (DIR/ISOLATION-FAILURE.json says why), 91 when the cloud spend cap
# is reached, 92 when an Osaurus app is running at start, or 93 when
# eval-named leftovers exist at start.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd -P)"
EVALS_PKG="${REPO_ROOT}/Packages/OsaurusEvals"
PROFILE="${SCRIPT_DIR}/isolation.sb"
FINGERPRINT="${SCRIPT_DIR}/isolation_fingerprint.py"
LEDGER="${SCRIPT_DIR}/spend_ledger.py"
AGENT_MODE_CONFIG="${EVALS_PKG}/Config/agent-mode.json"
REAL_HOME="$(python3 -c 'import os,pwd;print(pwd.getpwuid(os.getuid()).pw_dir)')"

cloud=0
keep=0
out_dir=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cloud) cloud=1; shift ;;
    --keep) keep=1; shift ;;
    --out) out_dir="$2"; shift 2 ;;
    --) shift; break ;;
    *) echo "run-isolated: unknown option $1" >&2; exit 2 ;;
  esac
done
[[ -n "${out_dir}" ]] || { echo "run-isolated: --out DIR is required" >&2; exit 2; }
[[ $# -gt 0 ]] || { echo "run-isolated: no osaurus-evals arguments" >&2; exit 2; }
mkdir -p "${out_dir}"
out_dir="$(cd "${out_dir}" && pwd -P)"

bin_dir="${OSAURUS_EVALS_BIN_DIR:-$(swift build --package-path "${EVALS_PKG}" --show-bin-path)}"
bin="${bin_dir}/osaurus-evals"
[[ -x "${bin}" ]] || { echo "run-isolated: ${bin} is not built" >&2; exit 2; }

models_dir="${AGENT_MODE_MODELS_DIR:-${REAL_HOME}/MLXModels}"
models_dir="$(cd "${models_dir}" && pwd -P)"

host_version="$(sed -n 's:.*<sparkle\:shortVersionString>\(.*\)</sparkle\:shortVersionString>.*:\1:p' "${REPO_ROOT}/docs/appcast.xml" | head -1)"

node_bin="${AGENT_MODE_NODE:-/opt/homebrew/bin/node}"
if [[ -x "${node_bin}" ]]; then
  node_bin="$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "${node_bin}")"
  case "${node_bin}" in
    "${REAL_HOME}"/*) echo "run-isolated: ${node_bin} is under the home folder, which the sandbox cannot read" >&2; exit 2 ;;
  esac
else
  echo "run-isolated: no Node at ${node_bin}; cases that run node will fail" >&2
  node_bin=""
fi

osaurus_app_processes() { pgrep -ifl '\.app/Contents/MacOS/osaurus' || true; }
running_apps="$(osaurus_app_processes)"
if [[ -n "${running_apps}" ]]; then
  echo "run-isolated: quit Osaurus before a strict run; running:" >&2
  echo "${running_apps}" >&2
  exit 92
fi

leftovers="$(python3 "${FINGERPRINT}" leftovers || true)"
if [[ -n "${leftovers}" ]]; then
  echo "run-isolated: remove these eval-named leftovers before a strict run:" >&2
  echo "${leftovers}" >&2
  exit 93
fi

# The run directory holds the fingerprints, which the eval cannot write, and
# a sparse APFS image mounted at run_dir/root, the eval's only writable
# place. On its own volume, Foundation stages atomic writes in the volume's
# .TemporaryItems instead of the per-user temp folder outside the root.
run_dir="$(mktemp -d /private/tmp/osaurus-agent-mode.XXXXXX)"
run_dir="$(cd "${run_dir}" && pwd -P)"
mounted=0
watcher_pid=""
cleanup() {
  if [[ -n "${watcher_pid}" ]]; then kill "${watcher_pid}" 2>/dev/null || true; fi
  if [[ "${mounted}" == "1" ]]; then
    hdiutil detach -quiet "${run_dir}/root" 2>/dev/null || hdiutil detach -quiet -force "${run_dir}/root" 2>/dev/null || true
    mounted=0
  fi
  if [[ "${keep}" != "1" ]]; then rm -rf "${run_dir}"; fi
}
trap cleanup EXIT

app_running=0
if [[ -n "$(osaurus_app_processes)" ]]; then app_running=1; fi

: > "${out_dir}/app-watch.log"
(
  while sleep 5; do
    seen="$(osaurus_app_processes)"
    if [[ -n "${seen}" ]]; then printf '%s\n%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "${seen}" >> "${out_dir}/app-watch.log"; fi
  done
) &
watcher_pid=$!

python3 "${FINGERPRINT}" snapshot "${run_dir}/fingerprint-before.json" --run-root "${run_dir}" --models-dir "${models_dir}"

hdiutil create -quiet -size 64g -fs APFS -type SPARSE -volname osaurus-agent-mode-run -o "${run_dir}/root.sparseimage"
mkdir -p "${run_dir}/root"
hdiutil attach -quiet -nobrowse -noverify -noautoopen -owners on -mountpoint "${run_dir}/root" "${run_dir}/root.sparseimage"
mounted=1
run_root="${run_dir}/root"
touch "${run_root}/.osaurus-agent-mode-run"
mkdir -p "${run_root}/tmp" "${run_root}/out" "${run_root}/preboot-root" "${run_root}/bin"
if [[ -n "${node_bin}" ]]; then ln -s "${node_bin}" "${run_root}/bin/node"; fi

eval_args=()
for arg in "$@"; do eval_args+=("${arg//@RUN@/${run_root}}"); done

env_args=(
  "PATH=${run_root}/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  "HOME=${REAL_HOME}"
  "USER=${USER:-$(id -un)}"
  "LOGNAME=${LOGNAME:-$(id -un)}"
  "LANG=en_US.UTF-8"
  "TMPDIR=${run_root}/tmp/"
  "OSAURUS_TEST_ROOT=${run_root}/preboot-root"
  "OSAURUS_EVALS_STRICT_ISOLATION=1"
  "OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS=1"
  "OSU_MODELS_DIR=${models_dir}"
  "OSAURUS_HOST_VERSION=${host_version}"
  "OSAURUS_EVALS_STRICT_EXCLUSIONS=${EVALS_PKG}/Config/strict-isolation-exclusions.json"
)
for passthrough in OSAURUS_EVAL_PROVIDER_TIMEOUT JUDGE_MODEL AGENT_MODE_SPEND_LEDGER OSAURUS_JS_HOST_PATH OSAURUS_MLX_METALLIB OSAURUS_EVALS_HELDOUT_DIR; do
  if [[ -n "${!passthrough:-}" ]]; then env_args+=("${passthrough}=${!passthrough}"); fi
done
ledger="${AGENT_MODE_SPEND_LEDGER:-${REPO_ROOT}/build/agent-mode/spend-ledger.json}"
if [[ "${cloud}" == "1" ]]; then
  key="$(set -a; . "${REPO_ROOT}/.env" >/dev/null 2>&1; set +a; printf '%s' "${NEARAI_API_KEY:-}")"
  [[ -n "${key}" ]] || { echo "run-isolated: NEARAI_API_KEY not found in .env" >&2; exit 2; }
  if ! python3 "${LEDGER}" check --ledger "${ledger}" --config "${AGENT_MODE_CONFIG}" >&2; then
    echo "run-isolated: cloud spend cap reached; see ${ledger}" >&2
    exit 91
  fi
  env_args+=("NEARAI_API_KEY=${key}")
fi

set +e
sandbox-exec -f "${PROFILE}" \
  -D RUN_ROOT="${run_root}" \
  -D HOME_DIR="${REAL_HOME}" \
  -D REPO_ROOT="${REPO_ROOT}" \
  -D MODELS_DIR="${models_dir}" \
  /usr/bin/env -i "${env_args[@]}" "${bin}" "${eval_args[@]}"
eval_status=$?
set -e

cp -R "${run_root}/out/." "${out_dir}/" 2>/dev/null || true

if [[ "${cloud}" == "1" ]]; then
  reports=()
  while IFS= read -r -d '' report; do reports+=("${report}"); done \
    < <(find "${run_root}/out" \( -name '*.json' -o -name '*.jsonl' \) -print0)
  python3 "${LEDGER}" charge --ledger "${ledger}" --config "${AGENT_MODE_CONFIG}" ${reports[@]+"${reports[@]}"} >&2 || true
fi

hdiutil detach -quiet "${run_root}" || hdiutil detach -quiet -force "${run_root}"
mounted=0

python3 "${FINGERPRINT}" snapshot "${run_dir}/fingerprint-after.json" --run-root "${run_dir}" --models-dir "${models_dir}"
set +e
python3 "${FINGERPRINT}" compare "${run_dir}/fingerprint-before.json" "${run_dir}/fingerprint-after.json" \
  --app-running "${app_running}" > "${out_dir}/isolation-check.json"
check_status=$?
set -e
kill "${watcher_pid}" 2>/dev/null || true
wait "${watcher_pid}" 2>/dev/null || true
watcher_pid=""
if [[ -s "${out_dir}/app-watch.log" ]]; then
  echo "run-isolated: an Osaurus app ran during the run; see ${out_dir}/app-watch.log" >&2
fi

if [[ "${keep}" == "1" ]]; then echo "run-isolated: kept ${run_dir} (image detached)" >&2; fi

if [[ "${check_status}" != "0" ]]; then
  cp "${out_dir}/isolation-check.json" "${out_dir}/ISOLATION-FAILURE.json"
  echo "run-isolated: WRITE-OUTSIDE-ROOT CHECK FAILED; see ${out_dir}/ISOLATION-FAILURE.json" >&2
  exit 90
fi
exit "${eval_status}"
