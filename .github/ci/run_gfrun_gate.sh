#!/usr/bin/env bash
set -euo pipefail

: "${TRACK:?}" "${BENCH_REF:?}" "${EXPECTED_BENCH_SHA:?}" "${ARTIFACT_DIR:?}"
CI_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
GATE="${GITHUB_WORKSPACE:-$(pwd)}/gfrun-artifacts"
mkdir "$GATE"
WORK=$(mktemp -d "${RUNNER_TEMP:-/tmp}/gfrun-gate.XXXXXX")
trap 'rm -rf -- "$WORK"' EXIT
exec > >(tee "$GATE/gate.log") 2>&1

bash "$CI_DIR/check_toolchain_artifact.sh" "$ARTIFACT_DIR"
cp "$ARTIFACT_DIR/source-versions.txt" "$GATE/"
tar -xzf "$ARTIFACT_DIR/linx_blockisa_llvm_musl.tar.gz" -C "$WORK"
compiler="$WORK/linx_blockisa_llvm_musl/bin"

model_config=$(python3 "$CI_DIR/resolve_versions.py" model)
read -r model_sha default_model_repo <<< "$model_config"
model_repo=${GFRUN_MODEL_REPO:-$default_model_repo}
model="$WORK/model"
git init -q "$model"
GIT_LFS_SKIP_SMUDGE=1 git -C "$model" fetch --depth 1 -- "$model_repo" "$model_sha"
GIT_LFS_SKIP_SMUDGE=1 git -C "$model" checkout -q --detach FETCH_HEAD
[[ $(git -C "$model" rev-parse HEAD) == "$model_sha" ]]
cp "$CI_DIR/gfrun-model-finisher.patch" "$GATE/"
git -C "$model" apply --index "$GATE/gfrun-model-finisher.patch"
printf 'track=%s\nbench_ref=%s\nbench_sha=%s\ntoolchain_sha256=%s\nmodel_base_sha=%s\nmodel_build=experimental_finisher_patch\n' \
  "$TRACK" "$BENCH_REF" "$EXPECTED_BENCH_SHA" "$PACKAGE_SHA" "$model_sha" > "$GATE/provenance.txt"

cmake -S "$model" -B "$WORK/model-build" -G Ninja -DWARNINGS_AS_ERRORS=OFF \
  -DCMAKE_RUNTIME_OUTPUT_DIRECTORY="$WORK/model-bin" |& tee "$GATE/model-configure.log"
cmake --build "$WORK/model-build" --target gfrun --parallel 4 |& tee "$GATE/model-build.log"
gfrun="$WORK/model-bin/gfrun"
printf 'gfrun_sha256=%s\n' "$(sha256sum "$gfrun" | cut -d ' ' -f1)" >> "$GATE/provenance.txt"

bench="$WORK/bench"
GIT_LFS_SKIP_SMUDGE=1 git clone --depth 1 --branch "$BENCH_REF" \
  https://github.com/PTO-ISA/SuperNPUBench.git "$bench"
[[ $(git -C "$bench" rev-parse HEAD) == "$EXPECTED_BENCH_SHA" ]]
startup="$bench/benchmark/one-level-arch/test/common/_start.s"
[[ $(grep -cx '_end:' "$startup") == 1 ]]
sed '/^_end:$/,$d' "$startup" > "$GATE/startup.s"
cat "$CI_DIR/gfrun-finisher-exit.s" >> "$GATE/startup.s"
cp "$GATE/startup.s" "$startup"

case_name=tadd_fp32_16x16
vector="$bench/microbenchmark/vector"
source="$vector/src/$case_name.cpp"
elf="$bench/output/res_check/microbenchmark/vector/elf/vector/$case_name.elf"
for variant in positive negative; do
  if [[ "$variant" == negative ]]; then
    python3 - "$source" <<'PY'
from pathlib import Path
import sys

source = Path(sys.argv[1])
text = source.read_text()
reference = 'ref[i]=(float)(a[i]+b[i]);'
if text.count(reference) != 1:
    sys.exit('Expected exactly one TADD reference expression')
source.write_text(text.replace(reference, 'ref[i]=(float)(a[i]+b[i]+1.0f);'))
PY
  fi
  cp "$source" "$GATE/$variant.cpp"
  make -B -C "$vector" COMPILER_DIR="$compiler" PLAT=linx \
    TESTCASE="$case_name" res_check=on all |& tee "$GATE/$variant-build.log"
  cp "$elf" "$GATE/$variant.elf"
  "$compiler/llvm-objdump" -d "$elf" > "$GATE/$variant.diss" 2> "$GATE/$variant-objdump.log"
  for instruction in TLOAD TADD TSTORE; do
    grep -Eiq "^[[:space:]]*[[:xdigit:]]+:[[:space:]]+([[:xdigit:]]{2,16}[[:space:]]+)*${instruction}([[:space:],]|$)" \
      "$GATE/$variant.diss"
  done
done
(cd "$GATE" && sha256sum *.elf startup.s gfrun-model-finisher.patch > inputs.sha256)

run_model() {
  local name=$1 variant=$2 limit=$3 status=0
  shift 3
  (cd "$model" && timeout --kill-after=5s "$limit" "$gfrun" -f "$GATE/$variant.elf" \
    -s softcore.multiThreadNum=1 --dump-run-state "$GATE/$name.json" "$@") \
    > "$GATE/$name.log" 2>&1 || status=$?
  printf '%s\n' "$status" > "$GATE/$name.exit"
}

run_model positive positive 60s --test-finisher 1
# Observe the self-check failure branch separately; this debug stop is never a pass criterion for the positive.
failure_pc=$(awk '$2 == "<tadd_self_check_failed>:" {print $1}' "$GATE/negative.diss")
[[ "$failure_pc" =~ ^[[:xdigit:]]+$ ]]
failure_pc=$((16#$failure_pc))
run_model negative-at-failure negative 60s --test-finisher 1 --stop_pc "$failure_pc"
run_model negative negative 5s --test-finisher 1
run_model finisher-disabled positive 60s

python3 - "$GATE" "$failure_pc" <<'PY'
import json
from pathlib import Path
import re
import sys

gate = Path(sys.argv[1])
failure_pc = int(sys.argv[2])
finisher = 'experimental_test_finisher_stop; formal_kernel_end=not_invoked'
execution_error = re.compile(r'\bgfrun: (?!experimental_test_finisher_stop;)|'
                             r'\b(?:assertion failed|deadlock detected|fault_addr=)', re.I)


def require(condition, message):
    if not condition:
        sys.exit(f'gfrun gate: {message}')


def read_run(name, expected_status):
    status = int((gate / f'{name}.exit').read_text())
    require(status == expected_status, f'{name}: expected exit {expected_status}, got {status}')
    return (gate / f'{name}.log').read_text()


def check_state(name, finished, a0):
    state = json.loads((gate / f'{name}.json').read_text())
    for key, expected in dict(core_sim_end=finished, test_finisher_reached=finished,
                              stop_pc_requested=not finished, block_limit_requested=False,
                              hosted_group_runtime=False).items():
        require(state.get(key) is expected, f'{name}: unexpected {key}')
    threads = state['threads']
    require(len(threads) == 1, f'{name}: expected exactly one PE')
    thread = threads[0]
    require(thread.get('thread') == 0 and thread.get('sim_end') is finished
            and thread.get('blocked') is False and type(thread.get('a0')) is int
            and thread['a0'] == a0, f'{name}: unexpected PE0 state or a0 (R2)')
    return thread


log = read_run('positive', 0)
require(finisher in log and not execution_error.search(log), 'positive: missing finisher or execution error')
check_state('positive', True, 0)

log = read_run('negative-at-failure', 0)
require(finisher not in log and not execution_error.search(log), 'negative diagnostic: unexpected finisher or fault')
thread = check_state('negative-at-failure', False, 1)
require(thread.get('next_pc') == failure_pc, 'negative diagnostic: did not reach self-check failure branch')

log = read_run('negative', 124)
require(finisher not in log and not execution_error.search(log) and not (gate / 'negative.json').exists(),
        'negative: expected timeout without completion or execution error')

log = read_run('finisher-disabled', 1)
require('DataPage: scalar store footprint is not mapped' in log and 'fault_addr=0x10009000' in log
        and finisher not in log, 'finisher-disabled: expected the finisher MMIO store to fault')
print('TADD passed with R2=0; wrong reference reached the failure branch with R2=1; finisher opt-out verified.')
PY
