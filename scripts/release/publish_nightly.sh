#!/usr/bin/env bash
set -euo pipefail

# Publish a nightly build of main to the Hugging Face releases dataset:
#
#   datasets/OsaurusAI/osaurus-releases/nightly/appcast.xml               Sparkle feed (channel nightly)
#   datasets/OsaurusAI/osaurus-releases/nightly/Osaurus-<VERSION>.dmg     this build
#   datasets/OsaurusAI/osaurus-releases/nightly/Osaurus-nightly.dmg       stable link for a first install
#   datasets/OsaurusAI/osaurus-releases/nightly/latest.json
#
# Everything, including deleting DMGs beyond the newest five, lands in one Hub
# commit, so a cancelled run publishes all of it or none of it. Nightlies never
# touch GitHub Releases, appcast.xml or appcast-next.xml.
#
# Environment:
#   SPARKLE_PRIVATE_KEY  EdDSA key that signs updates (required)
#   HF_TOKEN             write token for the OsaurusAI org (required)
#   VERSION              display version, e.g. 1.0.18-nightly.4312 (from nightly.py export)
#   BUILD_VERSION        build version, e.g. 1.0.17.4312 (from nightly.py export)
#   NIGHTLY_SHA          commit being published (default: HEAD)
#   HF_RELEASES_REPO     override the dataset (default OsaurusAI/osaurus-releases)

: "${SPARKLE_PRIVATE_KEY:?SPARKLE_PRIVATE_KEY is required}"
: "${HF_TOKEN:?HF_TOKEN is required}"
: "${VERSION:?VERSION is required}"
: "${BUILD_VERSION:?BUILD_VERSION is required}"

NIGHTLY_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/nightly.py"
SHA="${NIGHTLY_SHA:-$(git rev-parse HEAD)}"
HF_RELEASES_REPO="${HF_RELEASES_REPO:-OsaurusAI/osaurus-releases}"
PREFIX="https://huggingface.co/datasets/${HF_RELEASES_REPO}/resolve/main/nightly/"
DMG_NAME="Osaurus-${VERSION}.dmg"
DMG_PATH="build_output/${DMG_NAME}"

if [[ ! -f "$DMG_PATH" ]]; then
  echo "ERROR: nightly DMG not found at ${DMG_PATH}" >&2
  exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "${WORK}/archives" "${WORK}/stage/nightly" "${WORK}/sparkle"

curl -fsSL -o "${WORK}/sparkle.tar.xz" \
  "https://github.com/sparkle-project/Sparkle/releases/download/2.9.0/Sparkle-2.9.0.tar.xz"
tar -xf "${WORK}/sparkle.tar.xz" -C "${WORK}/sparkle"

# 1. Sign. generate_appcast reads both versions, the minimum macOS and the
#    architecture from the app inside the DMG; sign_update produces the
#    signature, which generate_appcast omits when the app's SUPublicEDKey does
#    not match the key.
cp -c "$DMG_PATH" "${WORK}/archives/${DMG_NAME}" 2>/dev/null || cp "$DMG_PATH" "${WORK}/archives/${DMG_NAME}"
printf '%s\n' "$SPARKLE_PRIVATE_KEY" > "${WORK}/private_key.txt"
chmod 600 "${WORK}/private_key.txt"
"${WORK}/sparkle/bin/generate_appcast" \
  --ed-key-file "${WORK}/private_key.txt" \
  --download-url-prefix "$PREFIX" \
  --channel nightly \
  -o "${WORK}/generated.xml" \
  "${WORK}/archives/"
"${WORK}/sparkle/bin/sign_update" --ed-key-file "${WORK}/private_key.txt" "${WORK}/archives/${DMG_NAME}" \
  > "${WORK}/signature.txt"
rm -f "${WORK}/private_key.txt"

# 2. The live feed, so an older build never replaces a newer one. A 404 means
#    this is the first nightly.
STATUS="$(curl -sSL -o "${WORK}/live.xml" -w '%{http_code}' "${PREFIX}appcast.xml" || true)"
case "$STATUS" in
  200) ;;
  404) rm -f "${WORK}/live.xml"; echo "No nightly feed published yet." ;;
  *) echo "ERROR: could not read the live nightly feed (HTTP ${STATUS})" >&2; exit 1 ;;
esac

# 3. Notes and feed.
python3 "$NIGHTLY_PY" notes --ref "$SHA" --output "${WORK}/notes.md"
python3 "$NIGHTLY_PY" feed --generated "${WORK}/generated.xml" --version "$VERSION" \
  --build-version "$BUILD_VERSION" --notes "${WORK}/notes.md" --signature "${WORK}/signature.txt" \
  --live "${WORK}/live.xml" \
  --output "${WORK}/stage/nightly/appcast.xml"
if command -v xmllint >/dev/null 2>&1; then
  xmllint --noout "${WORK}/stage/nightly/appcast.xml"
fi

# 4. Stage the files exactly as they appear on the Hub.
DMG_SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
cp -c "$DMG_PATH" "${WORK}/stage/nightly/${DMG_NAME}" 2>/dev/null || cp "$DMG_PATH" "${WORK}/stage/nightly/${DMG_NAME}"
cp -c "$DMG_PATH" "${WORK}/stage/nightly/Osaurus-nightly.dmg" 2>/dev/null \
  || cp "$DMG_PATH" "${WORK}/stage/nightly/Osaurus-nightly.dmg"
python3 "$NIGHTLY_PY" manifest --version "$VERSION" --build-version "$BUILD_VERSION" --commit "$SHA" \
  --dmg "$DMG_PATH" --sha256 "$DMG_SHA256" --output "${WORK}/stage/nightly/latest.json"

# 5. One atomic Hub commit: add this build, delete DMGs beyond the newest five.
VENV="${WORK}/hf-venv"
python3 -m venv "$VENV"
"${VENV}/bin/pip" install --quiet --upgrade pip
"${VENV}/bin/pip" install --quiet "huggingface_hub>=0.34"

echo "Publishing nightly ${VERSION} (${BUILD_VERSION}) from ${SHA} to ${HF_RELEASES_REPO}..."
HF_TOKEN="$HF_TOKEN" "${VENV}/bin/python" - "$HF_RELEASES_REPO" "${WORK}/stage" "$VERSION" "$NIGHTLY_PY" <<'PY'
import os, subprocess, sys
from pathlib import Path
from huggingface_hub import CommitOperationAdd, CommitOperationDelete, HfApi

repo_id, stage, version, nightly_py = sys.argv[1:5]
api = HfApi(token=os.environ["HF_TOKEN"])
staged = sorted(path for path in Path(stage).rglob("*") if path.is_file())
# With the commit that last changed each file, whose date says how long a DMG has been out.
existing = {entry.path: entry.last_commit for entry in
            api.list_repo_tree(repo_id, "nightly", repo_type="dataset", expand=True, recursive=True)}
candidates = [f"{path}\t{commit.date.isoformat() if commit else ''}" for path, commit in existing.items()]
candidates += [str(path.relative_to(stage)) for path in staged]
stale = subprocess.run([sys.executable, nightly_py, "prune"], input="\n".join(candidates), text=True,
                       capture_output=True, check=True).stdout.split()
operations = [CommitOperationAdd(path_in_repo=str(path.relative_to(stage)), path_or_fileobj=str(path))
              for path in staged]
operations += [CommitOperationDelete(path_in_repo=path) for path in stale if path in existing]
api.create_commit(repo_id=repo_id, repo_type="dataset", operations=operations,
                  commit_message=f"Osaurus nightly {version}")
print(f"Published nightly {version}; removed {len([p for p in stale if p in existing])} older DMG(s)")
PY

# 6. Confirm what Sparkle and a first install will fetch.
for url in "${PREFIX}appcast.xml" "${PREFIX}${DMG_NAME}" "${PREFIX}Osaurus-nightly.dmg"; do
  for attempt in 1 2 3 4 5 6; do
    if curl -fsIL -o /dev/null "$url"; then
      break
    fi
    if [[ $attempt -eq 6 ]]; then
      echo "ERROR: ${url} does not resolve after upload" >&2
      exit 1
    fi
    sleep 10
  done
done
if ! curl -fsSL "${PREFIX}appcast.xml" | grep -q "<sparkle:version>${BUILD_VERSION}</sparkle:version>"; then
  echo "ERROR: the published nightly feed does not offer ${BUILD_VERSION}" >&2
  exit 1
fi

echo "Nightly ${VERSION} published: ${PREFIX}${DMG_NAME}"
echo "Feed: ${PREFIX}appcast.xml"
