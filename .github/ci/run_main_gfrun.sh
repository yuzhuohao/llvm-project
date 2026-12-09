#!/usr/bin/env bash
# Standard main-line TADD smoke: run the original Bench ELF, without rebuilding it.
set -euo pipefail

: "${TRACK:?}" "${BENCH_REF:?}" "${EXPECTED_BENCH_SHA:?}" "${PR_SHA:?}" "${TCB_SHA:?}" "${PACKAGE_SHA:?}"
[[ "$TRACK" == main ]]
CI_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BENCH=$(cd "${1:?need Bench artifact directory}" && pwd)
GATE="${GITHUB_WORKSPACE:-$(pwd)}/gfrun-artifacts"
mkdir -p "$GATE"
GATE=$(cd "$GATE" && pwd)
WORK=$(mktemp -d "${RUNNER_TEMP:-/tmp}/main-gfrun.XXXXXX")
trap 'rm -rf -- "$WORK"' EXIT
exec > >(tee "$GATE/gate.log") 2>&1

elf=$(python3 "$CI_DIR/check_main_gfrun.py" artifact "$BENCH")
cp "$BENCH/case-manifest.json" "$BENCH/source-versions.txt" "$GATE/"
model_config=$(python3 "$CI_DIR/resolve_versions.py" model main)
read -r model_sha default_model_repo <<< "$model_config"
fetch_options=()
if [[ -n "${GFRUN_LOCAL_MODEL_DIR:-}" ]]; then
  model_repo="$GFRUN_LOCAL_MODEL_DIR/.git"
  if [[ ! -d "$model_repo" || ! -r "$model_repo/HEAD" ]]; then
    echo "::error::Cannot read local SuperScalarModel repository at $GFRUN_LOCAL_MODEL_DIR"
    exit 1
  fi
  # Trust the provisioned root-owned repository for this upload-pack only.
  export GFRUN_LOCAL_MODEL_DIR
  fetch_options+=(--upload-pack='git -c "safe.directory=$GFRUN_LOCAL_MODEL_DIR/.git" upload-pack')
else
  model_repo=${GFRUN_MODEL_REPO:-$default_model_repo}
  if [[ ! "$model_repo" =~ ^https://github\.com/[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ ]]; then
    echo '::error::GFRUN_MODEL_REPO must be a GitHub HTTPS repository URL without credentials'
    exit 1
  fi
fi
printf 'track=%s\nllvm_sha=%s\nbench_sha=%s\npackage_sha256=%s\nmodel_sha=%s\nmodel_repo=%s\nelf=%s\npe=1\n' \
  "$TRACK" "$PR_SHA" "$EXPECTED_BENCH_SHA" "$PACKAGE_SHA" "$model_sha" "$model_repo" "$elf" > "$GATE/provenance.txt"
sha256sum "$elf" >> "$GATE/provenance.txt"
model="$WORK/model"
git init -q "$model"
if ! GIT_TERMINAL_PROMPT=0 GIT_LFS_SKIP_SMUDGE=1 git -C "$model" fetch --depth 1 "${fetch_options[@]}" "$model_repo" "$model_sha"; then
  echo "::error::Cannot fetch SuperScalarModel commit $model_sha from $model_repo. Check runner read access and that the pinned commit is available."
  exit 1
fi
GIT_LFS_SKIP_SMUDGE=1 git -C "$model" checkout -q --detach FETCH_HEAD
[[ $(git -C "$model" rev-parse HEAD) == "$model_sha" ]]

(cd "$model" && python3 build.py all --build-dir "$WORK/model-build" --target gfrun -G Ninja -j"${CI_MAX_JOBS:-$(nproc)}") \
  2>&1 | tee "$GATE/model-build.log"
gfrun="$model/bin/gfrun"
[[ -x "$gfrun" ]]
before=$(sha256sum "$gfrun")
printf 'gfrun_before=%s\ncommand=%s -f %s -s softcore.multiThreadNum=1\n' "$before" "$gfrun" "$elf" >> "$GATE/provenance.txt"
status=0
(cd "$model" && timeout --kill-after=5s 600s "$gfrun" -f "$elf" -s softcore.multiThreadNum=1) \
  > "$GATE/gfrun.log" 2>&1 || status=$?
after=$(sha256sum "$gfrun")
printf 'gfrun_after=%s\nexit_code=%s\n' "$after" "$status" >> "$GATE/provenance.txt"
[[ "$before" == "$after" ]]
python3 "$CI_DIR/check_main_gfrun.py" result "$GATE/gfrun.log" "$status" | tee "$GATE/result.txt"
