#!/usr/bin/env bash
# SuperNPUBench 算子编译门禁（Job 3A，门禁计划 §四）。
# 对应 RUNBOOK.md §3（main 线基线实测）：
#   ① 指令级冒烟 tadd_fp32_16x16（res_check=on，断言 TLOAD/TADD/TSTORE）
#   ② 四大代表算子编译链接 + 关键指令断言：
#      matmul/fa -> TMATMUL；reducemax_row -> TROWMAX；topk_tiled -> TCMPS
#   ③ 归档全部 .elf/.elf.diss 与 case-manifest.json（排障留证 + 二期 gfrun 输入）
# 环境依赖（由 pr-gate.yml 注入）：TRACK / BENCH_REF / ARTIFACT_DIR。
set -euo pipefail

fail() { printf '::error::%s\n' "$*"; exit 1; }
log()  { printf '\033[36m[bench-gate]\033[0m %s\n' "$*"; }

: "${TRACK:?need TRACK}"
: "${BENCH_REF:?need BENCH_REF}"
: "${ARTIFACT_DIR:?need ARTIFACT_DIR}"

WORK="${CI_WORK_ROOT:-$HOME/bench-work}"
GATE="${GITHUB_WORKSPACE:-$(pwd)}/bench-artifacts"
mkdir -p "$WORK" "$GATE"

# ── ① 解包 Job 2 产出的工具链 ──
tarball="$(find "$ARTIFACT_DIR" -name '*.tar.gz' -print -quit 2>/dev/null || true)"
[ -n "$tarball" ] || fail "工具链产物缺失（$ARTIFACT_DIR 下无 *.tar.gz，Job 2 是否成功？）"
rm -rf "$WORK/toolchain"
mkdir -p "$WORK/toolchain"
log "解包 $tarball"
tar -xzf "$tarball" -C "$WORK/toolchain"
COMPILER_DIR="$(find "$WORK/toolchain" -maxdepth 3 -type d -name bin -path '*linx_blockisa_llvm_musl*' -print -quit)"
[ -n "$COMPILER_DIR" ] || fail "解包后未找到 linx_blockisa_llvm_musl/bin"
clang_ver="$("$COMPILER_DIR/clang" --version 2>&1 | head -1 || true)"
log "clang: $clang_ver"

# ── ② 克隆并 pin Bench（跳过 LFS；main 线必须 pin ops-20261030，计划 §二 注1）──
BENCH="$WORK/SuperNPUBench"
rm -rf "$BENCH"
GIT_LFS_SKIP_SMUDGE=1 git clone https://github.com/PTO-ISA/SuperNPUBench.git "$BENCH"
git -C "$BENCH" checkout "$BENCH_REF"
BENCH_SHA="$(git -C "$BENCH" rev-parse HEAD)"
log "Bench ref=$BENCH_REF sha=$BENCH_SHA"
cd "$BENCH"

# ── ③ 指令级冒烟：tadd_fp32_16x16（RUNBOOK §3.1）──
make -C microbenchmark/vector COMPILER_DIR="$COMPILER_DIR" \
  TESTCASE=tadd_fp32_16x16 res_check=on diss
elf="$(find . -path '*/output/res_check/*' -name 'tadd_fp32_16x16.elf' -print -quit)"
if [ -z "$elf" ] || [ ! -f "$elf" ]; then fail "tadd_fp32_16x16.elf 未生成"; fi
diss="$elf.diss"
[ -f "$diss" ] || fail "tadd_fp32_16x16.elf.diss 未生成"
for insn in TLOAD TADD TSTORE; do
  n="$(grep -ciE "\b${insn}\b" "$diss" || true)"
  [ "${n:-0}" -gt 0 ] || fail "冒烟反汇编未命中关键指令 $insn（count=0）"
  log "smoke tadd_fp32_16x16: $insn x${n}"
done

# ── ④ 四大代表算子：编译 + 链接 + 反汇编 + 精确指令断言（RUNBOOK §3.2）──
# main 线（Bench@ops-20261030）：四算子全量。
# 0.59 线（Bench@ops-20261110，2026-12-03 实测）：fa_2d_unroll_gmma 因 Bench 侧
#   printf 缺 linx_scalar_shareability("intra") 标注在 0.59 intra-ABI 下编译失败
#   （Bench 上游尚未修复，git log -S linx_scalar_shareability 无任何提交）；
#   TODO(TBD-2)：Bench 修复后恢复 fa，恢复前 0.59 以 matmul/reduce/topk 三算子拦截。
if [ "$TRACK" = "0.59" ]; then
  kernels=(
    "kernel/matmul TMATMUL"
    "kernel/reduction/reducemax_row TROWMAX"
    "kernel/multi_thread/topk_tiled TCMPS"
  )
else
  kernels=(
    "kernel/matmul TMATMUL"
    "kernel/fa TMATMUL"
    "kernel/reduction/reducemax_row TROWMAX"
    "kernel/multi_thread/topk_tiled TCMPS"
  )
fi
for spec in "${kernels[@]}"; do
  d="${spec%% *}"; insn="${spec##* }"
  # 0.59 线反汇编器对部分 TLSU bundle 报 "no complete macro instruction form" 并以
  # 退出码 1 结束，但 .diss 已完整写出（实测 matmul 43370 行/TMATMUL=128）。
  # 因此对 make 失败做条件容忍：diss 产物在即继续断言指令计数；产物缺失才判失败。
  if ! make -C "benchmark/one-level-arch/test/$d" COMPILER_DIR="$COMPILER_DIR" diss; then
    printf '::warning::算子 %s 的 make diss 退出非零（0.59 反汇编 macro-form 告警或真实失败），以产物断言结果为准\n' "$d"
  fi
  dissdir="benchmark/one-level-arch/output/$d/elf"
  ls "$dissdir"/*.elf.diss >/dev/null 2>&1 || fail "未生成反汇编产物（编译或链接失败）：$d"
  n="$(cat "$dissdir"/*.elf.diss 2>/dev/null | grep -ciE "\b${insn}\b" || true)"
  [ "${n:-0}" -gt 0 ] || fail "$d 反汇编未命中关键指令 $insn（count=0）"
  log "kernel $d: $insn x${n}"
done

# ── ⑤ 归档证据：全部 ELF + 反汇编 + case-manifest.json ──
find . -path './.git' -prune -o -path '*/output/*' \
     \( -name '*.elf' -o -name '*.elf.diss' \) -print0 \
  | xargs -0 -r -I{} cp --parents {} "$GATE/"

python3 - "$GATE" "$BENCH_REF" "$BENCH_SHA" "$clang_ver" "$ARTIFACT_DIR" <<'PYEOF'
import hashlib, json, os, sys

gate, bench_ref, bench_sha, clang_ver, artifact_dir = sys.argv[1:6]

def sha256(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()

files = []
for root, _, names in os.walk(gate):
    for n in sorted(names):
        p = os.path.join(root, n)
        files.append({'file': os.path.relpath(p, gate), 'sha256': sha256(p)})

sv = []
sv_path = os.path.join(artifact_dir, 'source-versions.txt')
if os.path.isfile(sv_path):
    sv = [l.strip() for l in open(sv_path, encoding='utf-8').read().splitlines() if l.strip()]

manifest = {
    'gate': 'supernpubench-compile-gate',
    'bench_ref': bench_ref,
    'bench_sha': bench_sha,
    'clang': clang_ver,
    'source_versions': sv,
    'files': files,
}
out = os.path.join(gate, 'case-manifest.json')
with open(out, 'w', encoding='utf-8') as f:
    json.dump(manifest, f, ensure_ascii=False, indent=2)
print('manifest ->', out, f'({len(files)} files)')
PYEOF

log "门禁 Job 3A 全部通过；证据见 bench-artifacts/（ELF + .diss + case-manifest.json）"
