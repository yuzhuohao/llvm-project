#!/usr/bin/env bash
# Compile-only gate for llvm-ci. Run against a fresh checkout of a reviewed commit.
set -euo pipefail
umask 077
driver_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

track=${1:?expected build track}
case "$track" in
  main|0.59) ;;
  *) echo 'Unsupported build track' >&2; exit 1 ;;
esac
[[ $(id -un) == llvm-ci ]] || { echo 'Run as llvm-ci' >&2; exit 1; }
source_dir=$(cd -- "${2:?expected LLVM checkout}" && pwd -P)
run_lit=${3:-false}
[[ "$run_lit" == true || "$run_lit" == false ]]

export GITHUB_WORKSPACE="$source_dir"
export TRACK="$track"
mirror_config="/home/llvm-gate/config/git-$track.conf"
export GIT_TERMINAL_PROMPT=0
export GIT_LFS_SKIP_SMUDGE=1
[[ -r "$mirror_config" ]] || { echo "Missing Git mirror configuration: $mirror_config" >&2; exit 1; }

for command in clang-format-14 git make gcc g++ cmake ninja ccache lld autoconf m4 pkg-config rsync python3; do
  command -v "$command" >/dev/null || { echo "Missing dependency: $command" >&2; exit 1; }
done
export PR_SHA
PR_SHA=$(git -C "$source_dir" rev-parse HEAD)
[[ $(git -C "$source_dir" rev-parse --show-toplevel) == "$source_dir" ]]
[[ -z $(git -C "$source_dir" status --porcelain) ]] || { echo 'Use a clean LLVM checkout' >&2; exit 1; }
if ! format_base=$(git -C "$source_dir" rev-parse --verify 'HEAD^1^{commit}' 2>/dev/null); then
  [[ -z ${GITHUB_ACTIONS:-} ]] || { echo 'Checkout must contain the first parent for format validation' >&2; exit 1; }
  echo '::warning::Local snapshot has no first parent; no incremental format check will be made'
  format_base=''
fi
export CI_MAX_JOBS=${CI_MAX_JOBS:-8} CI_LINK_JOBS=${CI_LINK_JOBS:-2}
export CLANG_FORMAT_BINARY=clang-format-14

# Each invocation (including reruns) gets fresh work, cache and evidence paths.
run_id=${GITHUB_RUN_ID:-local}
attempt=${GITHUB_RUN_ATTEMPT:-1}
[[ "$run_id" =~ ^(local|[0-9]+)$ && "$attempt" =~ ^[0-9]+$ ]]
for directory in gate-artifacts bench-artifacts lit-artifacts; do
  [[ ! -e "$source_dir/$directory" ]] || { echo "Use a fresh checkout: $directory already exists" >&2; exit 1; }
done
evidence=$(mktemp -d "/home/llvm-gate/ci/artifacts/$track.$run_id.$attempt.${PR_SHA:0:12}.XXXXXX")
work=$(mktemp -d "/home/llvm-gate/ci/builds/$track.$run_id.$attempt.${PR_SHA:0:12}.XXXXXX")
export CI_WORK_ROOT="$work/build" RUNNER_TEMP="$work/tmp" CCACHE_DIR="$work/ccache"
mkdir -p "$RUNNER_TEMP"
printf 'track=%s\nllvm_sha=%s\nformat_base=%s\nwork=%s\n' "$track" "$PR_SHA" "${format_base:-unavailable}" "$work" > "$evidence/run.txt"

stage=pre-check
lit_result=skipped
finish() {
  local result=$? directory
  trap - EXIT
  for directory in gate-artifacts bench-artifacts lit-artifacts; do
    if [[ -d "$source_dir/$directory" ]]; then
      mv -- "$source_dir/$directory" "$evidence/" || result=1
    fi
  done
  printf 'stage=%s\nexit_status=%s\nlit=%s\n' "$stage" "$result" "$lit_result" >> "$evidence/run.txt"
  if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
    printf 'Compile gate: `%s` / `%s` · stage `%s` · exit `%s` · lit `%s`\n' \
      "$track" "$PR_SHA" "$stage" "$result" "$lit_result" >> "$GITHUB_STEP_SUMMARY"
  fi
  if (( result != 0 )); then
    printf '::error::Compile gate failed at %s (exit %s); see the server evidence\n' "$stage" "$result" >&2
  fi
  exit "$result"
}
trap finish EXIT

printf 'Compile-only gate: %s @ %s\nServer evidence: %s\n' "$track" "$PR_SHA" "$evidence"
cd "$source_dir"
unset GITHUB_OUTPUT GITHUB_ENV PR_BASE_SHA GITHUB_BASE_REF GITHUB_HEAD_REF
MANUAL_TRACK="$track" bash .github/ci/resolve_track.sh > "$evidence/track.txt" 2> "$evidence/pre-check.log"
while IFS='=' read -r key value; do
  case "$key" in
    tcb-branch) export TCB_BRANCH="$value" ;;
    with-target) export WITH_TARGET="$value" ;;
    clang-triple) export CLANG_TRIPLE="$value" ;;
    bench-ref) export BENCH_REF="$value" ;;
    bench-sha) export EXPECTED_BENCH_SHA="$value" ;;
  esac
done < "$evidence/track.txt"
: "${TCB_BRANCH:?}" "${WITH_TARGET:?}" "${CLANG_TRIPLE:?}" "${BENCH_REF:?}" "${EXPECTED_BENCH_SHA:?}"
if [[ -n "$format_base" ]]; then
  PR_BASE_SHA="$format_base" bash "$driver_dir/check_format.sh" >> "$evidence/pre-check.log" 2>&1
else
  echo 'Incremental format check skipped: first parent unavailable' >> "$evidence/pre-check.log"
fi

stage=build-toolchain
echo 'Running build-toolchain'
build_outputs="$evidence/build-outputs.txt"
GIT_CONFIG_GLOBAL="$mirror_config" GITHUB_OUTPUT="$build_outputs" \
  bash .github/ci/build_toolchain.sh > "$evidence/build-toolchain.log" 2>&1
export TCB_SHA PACKAGE_SHA
TCB_SHA=$(sed -n 's/^tcb-sha=//p' "$build_outputs")
PACKAGE_SHA=$(sed -n 's/^package-sha=//p' "$build_outputs")
[[ "$TCB_SHA" =~ ^[0-9a-f]{40}$ && "$PACKAGE_SHA" =~ ^[0-9a-f]{64}$ ]]

# Keep lit non-blocking and run it even when Bench fails.
stage=supernpubench-compile-gate
echo 'Running supernpubench-compile-gate'
bench_status=0
GIT_CONFIG_GLOBAL="$mirror_config" ARTIFACT_DIR="$source_dir/gate-artifacts" \
  bash .github/ci/verify_supernpubench.sh \
  > "$evidence/bench.log" 2>&1 || bench_status=$?

if [[ "$run_lit" == true ]]; then
  echo 'Running llvm-lit'
  # Lit recreates the build tree at the same path to reuse this run's ccache.
  if GIT_CONFIG_GLOBAL="$mirror_config" bash .github/ci/run_lit.sh > "$evidence/lit.log" 2>&1; then
    lit_result=success
  else
    lit_result=failure
    echo '::warning::llvm-lit did not pass; see the server report'
  fi
fi

(( bench_status == 0 )) || exit "$bench_status"
stage=complete
