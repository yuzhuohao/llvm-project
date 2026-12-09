#!/usr/bin/env bash
set -euo pipefail

: "${TRACK:?}" "${BENCH_REF:?}" "${EXPECTED_BENCH_SHA:?}" "${ARTIFACT_DIR:?}" "${PR_SHA:?}" "${PACKAGE_SHA:?}"
ROOT="${GITHUB_WORKSPACE:-$(pwd)}"
GATE="$ROOT/bench-artifacts"
mkdir -p "$GATE"
WORK=$(mktemp -d "${RUNNER_TEMP:-/tmp}/bench-gate.XXXXXX")
stage=artifact
case_id=setup
finish() {
  local status=$?
  python3 - "$GATE" "$TRACK" "$BENCH_REF" "$EXPECTED_BENCH_SHA" "$PR_SHA" "$PACKAGE_SHA" "$case_id" "$stage" "$status" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

gate = Path(sys.argv[1])
keys = ('track', 'bench_ref', 'bench_sha', 'llvm_sha', 'package_sha256', 'case', 'stage')
manifest = dict(zip(keys, sys.argv[2:-1]))
manifest['exit_status'] = int(sys.argv[-1])
manifest['files'] = {p.relative_to(gate).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
                     for p in sorted(gate.glob('*/*')) if p.is_file()}
(gate / 'case-manifest.json').write_text(json.dumps(manifest, indent=2) + '\n', encoding='utf-8')
PY
  rm -rf "$WORK"
}
trap finish EXIT

bash "$ROOT/.github/ci/check_toolchain_artifact.sh" "$ARTIFACT_DIR"
cp "$ARTIFACT_DIR/source-versions.txt" "$GATE/"
tar -xzf "$ARTIFACT_DIR/linx_blockisa_llvm_musl.tar.gz" -C "$WORK"
COMPILER_DIR="$WORK/linx_blockisa_llvm_musl/bin"
stage=checkout
for attempt in {1..10}; do
  echo "Cloning SuperNPUBench ($BENCH_REF), attempt $attempt/10"
  if GIT_TERMINAL_PROMPT=0 GIT_LFS_SKIP_SMUDGE=1 timeout --kill-after=5s 150s \
      git clone --depth 1 --branch "$BENCH_REF" \
      https://github.com/PTO-ISA/SuperNPUBench.git "$WORK/bench"; then
    break
  else
    clone_status=$?
  fi
  if (( attempt == 10 )); then
    echo "::error::Failed to clone SuperNPUBench after 10 attempts (exit $clone_status)"
    exit "$clone_status"
  fi
  rm -rf -- "$WORK/bench"
  sleep 10
done
cd "$WORK/bench"
actual_bench_sha=$(git rev-parse HEAD)
if [[ "$actual_bench_sha" != "$EXPECTED_BENCH_SHA" ]]; then
  echo "::error::SuperNPUBench SHA mismatch: expected $EXPECTED_BENCH_SHA, got $actual_bench_sha"
  exit 1
fi

verify_case() {
  case_id=$1
  local directory=$2 elf=$3 instructions=$4
  shift 4
  local evidence="$GATE/$case_id" status=0 instruction
  mkdir -p "$evidence"
  stage=build
  make -C "$directory" COMPILER_DIR="$COMPILER_DIR" PLAT=linx "$@" all 2>&1 | tee "$evidence/build.log" || status=$?
  if [[ -f "$elf" ]]; then cp "$elf" "$evidence/"; fi
  (( status == 0 )) || return "$status"
  stage=elf
  [[ -s "$elf" ]] || { echo "::error::Missing expected ELF: $elf"; return 1; }
  python3 - "$elf" <<'PY'
import sys
with open(sys.argv[1], 'rb') as elf:
    header = elf.read(64)
if (len(header) != 64 or header[:7] != b'\x7fELF\x02\x01\x01'
        or int.from_bytes(header[16:18], 'little') not in (2, 3)
        or int.from_bytes(header[18:20], 'little') != 0xe9):
    sys.exit('Expected an ELF64 little-endian LinxV5 executable')
PY
  stage=disassemble
  local diss="$evidence/$(basename "$elf").diss" diagnostics="$evidence/objdump.log"
  "$COMPILER_DIR/llvm-objdump" -d "$elf" > "$diss" 2> "$diagnostics" || status=$?
  if (( status != 0 )); then
    cat "$diagnostics" >&2
    if [[ "$TRACK" != 0.59 || "$case_id" != matmul || "$status" != 1 ]] ||
      ! grep -Eq '^LinxV5 error: [1-9][0-9]* TileOp bundle\(s\) have no complete macro instruction form$' "$diagnostics" ||
      ! grep -Fq "TileOp header 'BSTART.TLSU'" "$diagnostics" ||
      grep -Evq "^LinxV5 error: (TileOp header 'BSTART\.TLSU' at 0x[0-9A-Fa-f]+ has no complete macro instruction form; disassembly continues in physical form \(use --disassembler-options=no-tile-macros to inspect it\)|[1-9][0-9]* TileOp bundle\(s\) have no complete macro instruction form)$" "$diagnostics"; then
      return "$status"
    fi
    # Verify a complete physical disassembly independently of macro folding.
    "$COMPILER_DIR/llvm-objdump" -d --disassembler-options=no-tile-macros "$elf" \
      > "$evidence/physical.diss" 2> "$evidence/physical.log"
    [[ -s "$evidence/physical.diss" && ! -s "$evidence/physical.log" ]]
    if grep -Eq '^[[:space:]]*[[:xdigit:]]+:.*<unknown>' "$evidence/physical.diss"; then
      echo '::error::Unknown instruction in physical disassembly'
      return 1
    fi
    echo "::warning::0.59 matmul: known TLSU macro-form diagnostic (exit $status)"
  fi
  stage=instructions
  for instruction in $instructions; do
    local mnemonic=$instruction
    if [[ "$instruction" == TMATMUL ]]; then mnemonic='TMATMUL(\.(ACC|BIAS))?'; fi
    if ! grep -Eiq "^[[:space:]]*[[:xdigit:]]+:[[:space:]]+([[:xdigit:]]{2,16}[[:space:]]+)*(BSTART\.[[:alnum:]_.]+[[:space:]]+)?${mnemonic}([[:space:],]|$)" "$diss"; then
      echo "::error::$case_id: missing $instruction in instruction lines"
      return 1
    fi
  done
}

verify_case tadd microbenchmark/vector \
  output/res_check/microbenchmark/vector/elf/vector/tadd_fp32_16x16.elf \
  'TLOAD TADD TSTORE' TESTCASE=tadd_fp32_16x16 res_check=on

test_root=benchmark/one-level-arch/test
output=benchmark/one-level-arch/output
verify_case matmul "$test_root/kernel/matmul" \
  "$output/kernel/matmul/elf/kernel_matmul_matmul_shared_B1_M256_N256_K256_tM32_tN32_tK32.elf" \
  TMATMUL TESTCASE=matmul_shared DTYPE=float B=1 M=256 N=256 K=256 tM=32 tN=32 tK=32
if [[ "$TRACK" == main ]]; then
  verify_case fa "$test_root/kernel/fa" \
    "$output/kernel/fa/elf/kernel_fa_fa_2d_unroll_gmma_Sq512_Skv512_Tm16_Tk16_X1_Y1_CubeFP32_VectorFP32.elf" \
    TMATMUL TESTCASE=fa_2d_unroll_gmma Sq=512 Skv=512 Tm=16 Tk=16 X_dim=1 Y_dim=1 FA_MODE=FP32_VECFP32
else
  echo '::notice::0.59 skips FA pending the Bench intra-ABI baseline fix'
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    echo '0.59 暂不覆盖 FA，等待 Bench intra-ABI 基线修复。' >> "$GITHUB_STEP_SUMMARY"
  fi
fi
verify_case reducemax_row "$test_root/kernel/reduction/reducemax_row" \
  "$output/kernel/reduction/reducemax_row/elf/kernel_reduction_reducemax_row_reducemax_row_PE4.elf" \
  TROWMAX TESTCASE=reducemax_row PE_NUM=4
verify_case topk_tiled "$test_root/kernel/multi_thread/topk_tiled" \
  "$output/kernel/multi_thread/topk_tiled/elf/kernel_multi_thread_topk_tiled_topk_tiled_PE4.elf" \
  TCMPS TESTCASE=topk_tiled PE_NUM=4
stage=complete
