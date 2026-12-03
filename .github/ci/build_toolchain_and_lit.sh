#!/usr/bin/env bash
# 整链构建 + 工具链自检 + llvm-lit 回归（门禁 Job 2 主体）。
# 对应 RUNBOOK.md §1/§2（main 线服务器实测基线），叠加门禁工程化要求：
#   PR 注入防覆盖、跨仓同名分支联编、ccache、链接内存保护、lit 既有失败基线比对（零新增失败）。
# 环境依赖（由 pr-gate.yml 注入）：TRACK / TCB_BRANCH / WITH_TARGET / CLANG_TRIPLE。
# 平台无关：GitHub-hosted 与自有服务器（容器/裸机）均可直接运行（计划 §六）。
set -euo pipefail

fail() { printf '::error::%s\n' "$*"; exit 1; }
log()  { printf '\033[36m[build-gate]\033[0m %s\n' "$*"; }

: "${TRACK:?need TRACK}"
: "${TCB_BRANCH:?need TCB_BRANCH}"
WITH_TARGET="${WITH_TARGET:-linx64v5-linux-musl}"
CLANG_TRIPLE="${CLANG_TRIPLE:-linx64v5-unknown-linux-musl}"
TCB_URL="https://github.com/LinxISA/linx-toolchain-build.git"

PR_SRC="${GITHUB_WORKSPACE:-$(pwd)}"
PR_SHA="${PR_SHA:-${GITHUB_SHA:-}}"
[ -n "$PR_SHA" ] || fail "无法确定被测 commit（PR_SHA / GITHUB_SHA 均为空）"
WORK_ROOT="${CI_WORK_ROOT:-$PR_SRC/../ci-work}"
mkdir -p "$WORK_ROOT"
export GIT_LFS_SKIP_SMUDGE=1

# ── ccache 环境（计划 §三 风险3）──
# GitHub-hosted：CCACHE_DIR 由 actions/cache 托管；自有服务器：可经环境变量指向本地 NVMe 挂载盘。
export CCACHE_DIR="${CCACHE_DIR:-$WORK_ROOT/ccache}"
export CCACHE_COMPRESS=true
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-4G}"
export CCACHE_BASEDIR="$WORK_ROOT"
mkdir -p "$CCACHE_DIR"
if [ -d /usr/lib/ccache ]; then export PATH="/usr/lib/ccache:$PATH"; fi

# ── 自适应并发（计划 §六.3）：云端 4 核自动收敛，多核自有服务器满血 ──
JOBS="${CI_MAX_JOBS:-$(nproc)}"
MEM_GB="$(free -g | awk '/^Mem:/{print $2}')"
MEM_GB="${MEM_GB:-8}"
LINK_JOBS="${CI_LINK_JOBS:-$(( MEM_GB / 7 > 0 ? MEM_GB / 7 : 1 ))}"
log "track=$TRACK  linx-toolchain-build=$TCB_BRANCH  jobs=$JOBS  link_jobs=$LINK_JOBS  PR=$PR_SHA"

# ── 证据收集（失败也由 workflow if:always() 上传）──
GATE_DIR="$PR_SRC/gate-artifacts"
TCB=""
LIT_SUMMARY="$WORK_ROOT/lit-summary.txt"
collect_evidence() {
  mkdir -p "$GATE_DIR"
  if [ -n "$TCB" ] && [ -f "$TCB/source-versions.txt" ]; then
    cp -f "$TCB/source-versions.txt" "$GATE_DIR/"
  fi
  if [ -n "$TCB" ] && [ -f "$TCB/build.log" ]; then
    tail -c 8000000 "$TCB/build.log" > "$GATE_DIR/build.log.tail"
  fi
  if [ -f "$LIT_SUMMARY" ]; then
    cp -f "$LIT_SUMMARY" "$GATE_DIR/lit-summary.txt"
  fi
  return 0
}
trap collect_evidence EXIT

# ── ① 克隆构建仓（同名分支优先，跨仓联调，计划 §二.2）──
TCB_CLONE_REF="$TCB_BRANCH"
if [ -n "${GITHUB_HEAD_REF:-}" ] \
   && git ls-remote --exit-code "$TCB_URL" "refs/heads/${GITHUB_HEAD_REF}" >/dev/null 2>&1; then
  TCB_CLONE_REF="$GITHUB_HEAD_REF"
  log "跨仓联调：linx-toolchain-build 检出同名分支 ${GITHUB_HEAD_REF}"
fi
TCB="$WORK_ROOT/toolchain-build"
rm -rf "$TCB"
git clone --depth 1 -b "$TCB_CLONE_REF" "$TCB_URL" "$TCB"
cd "$TCB"

# ── ② init-src + PR 注入：预置硬链拷贝 → 自愈回退 → SHA 硬校验 ──
# 防止 make init-src 将已就位的 src/llvm-project 重置回远端基线（计划 §二.1）；
# cp -al 硬链拷贝近零磁盘成本，避免重复克隆远端 3GB+ 源码。
seed_pr_tree() {
  rm -rf "$TCB/src/llvm-project"
  mkdir -p "$TCB/src"
  cp -al "$PR_SRC" "$TCB/src/llvm-project"
}
seed_pr_tree
if ! make init-src; then
  log "预置 src/llvm-project 与 init-src 冲突，回退全量 init-src 后重新注入"
  rm -rf "$TCB/src/llvm-project"
  make init-src
  seed_pr_tree
fi
injected="$(git -C "$TCB/src/llvm-project" rev-parse HEAD 2>/dev/null || true)"
if [ "$injected" != "$PR_SHA" ]; then
  log "init-src 重置了 src/llvm-project（当前 $injected），重新注入 PR 树"
  seed_pr_tree
  injected="$(git -C "$TCB/src/llvm-project" rev-parse HEAD 2>/dev/null || true)"
fi
[ "$injected" = "$PR_SHA" ] || fail "PR 注入校验失败：src/llvm-project=$injected，期望=$PR_SHA"
log "PR 注入校验通过：src/llvm-project @ $injected"

# ── ③ 4 个配套仓同名分支联编（计划 §二.2）──
if [ -n "${GITHUB_HEAD_REF:-}" ]; then
  for c in musl jemalloc linux-linxisa Linx-TileOP-API; do
    if git -C "src/$c" ls-remote --exit-code origin "refs/heads/${GITHUB_HEAD_REF}" >/dev/null 2>&1; then
      git -C "src/$c" fetch --depth=1 origin "${GITHUB_HEAD_REF}"
      git -C "src/$c" checkout -q FETCH_HEAD
      log "跨仓联调：$c @ 同名分支 ${GITHUB_HEAD_REF}（$(git -C "src/$c" rev-parse HEAD)）"
    fi
  done
fi

# ── ④ 6 仓版本快照（Artifact 留证，复现凭据，RUNBOOK §1.3）──
{
  printf 'linx-toolchain-build '; git rev-parse HEAD
  for c in llvm-project musl jemalloc linux-linxisa Linx-TileOP-API; do
    printf '%s ' "$c"; git -C "src/$c" rev-parse HEAD
  done
} > source-versions.txt
cat source-versions.txt

# ── ⑤ 整链编译（9 stamp）+ 打包（RUNBOOK §1.4/§1.5）──
# 链接内存保护（计划 §三 风险2）：lld + 限制并行链接任务（约每 7GB 内存 1 槽，防 16G OOM）。
# 注意：LLVM_CMAKE_FLAGS 为向 linx-toolchain-build Makefile 透传 CMake 参数的变量，
# 透传名需与 Makefile 实际实现对齐（见 DEPLOY.md TBD-1）。
LINK_PROTECT="-DLLVM_USE_LINKER=lld -DLLVM_PARALLEL_LINK_JOBS=${LINK_JOBS}"
export LLVM_CMAKE_FLAGS="$LINK_PROTECT"
log "链接保护：$LINK_PROTECT"
make WITH_TARGET="$WITH_TARGET" ENABLE_CCACHE=on THREADS="$JOBS" \
     LLVM_CMAKE_FLAGS="$LINK_PROTECT" 2>&1 | tee build.log
make package 2>&1 | tee -a build.log

OUT="$TCB/output/linx_blockisa_llvm_musl"
COMPILER_DIR="$OUT/bin"
TAR="$TCB/output/linx_blockisa_llvm_musl.tar.gz"
[ -f "$TAR" ] || fail "make package 未产出 linx_blockisa_llvm_musl.tar.gz"

# ── ⑥ 工具链安装树自检 4/4（RUNBOOK §1.5 验收点）──
ver="$("$COMPILER_DIR/clang" --version 2>&1 || true)"
printf '%s\n' "$ver" | head -3
if ! printf '%s' "$ver" | grep -q "$CLANG_TRIPLE" \
   && ! "$COMPILER_DIR/clang" -dumpmachine 2>/dev/null | grep -q "$CLANG_TRIPLE"; then
  fail "clang 自检失败：--version 与 -dumpmachine 均未包含 $CLANG_TRIPLE"
fi
"$COMPILER_DIR/ld.lld" --version || fail "ld.lld --version 执行失败"
if ldd "$COMPILER_DIR/ld.lld" 2>/dev/null | grep -i 'not found'; then
  fail "ldd 检出缺失宿主动态库"
fi
rdir="$("$COMPILER_DIR/clang" -print-resource-dir)"
rev_file="$rdir/include/tileop-api/common/pto_tileop_api_revision.hpp"
[ -f "$rev_file" ] || fail "resource-dir 缺少 TileOP revision 头：$rev_file"
tileop_rev="$(awk '/^#define PTO_TILEOP_API_REVISION/{print $3}' "$rev_file" | head -1 | tr -d '"')"
tileop_expected="$(awk '$1=="Linx-TileOP-API"{print $2}' source-versions.txt | head -1)"
if [ -z "$tileop_rev" ] || [ -z "$tileop_expected" ]; then
  fail "TileOP revision 读取为空（安装树=$tileop_rev 源码=$tileop_expected）"
fi
if [ "$tileop_rev" != "$tileop_expected" ] \
   && [[ "$tileop_expected" != "$tileop_rev"* ]] \
   && [[ "$tileop_rev" != "$tileop_expected"* ]]; then
  fail "PTO_TILEOP_API_REVISION 不一致：安装树=$tileop_rev，源码=$tileop_expected"
fi
log "工具链自检 4/4 通过（Target=$CLANG_TRIPLE，PTO_TILEOP_API_REVISION=$tileop_rev）"

# ── ⑦ llvm-lit 编译器回归（RUNBOOK §2；判据=零新增失败，计划 §四）──
LIT_BUILD="$TCB/build/build-llvm-musl"
LIT="$LIT_BUILD/bin/llvm-lit"
SRC="$TCB/src/llvm-project"
[ -x "$LIT" ] || fail "未找到 llvm-lit：$LIT"
TESTS=""
for t in llvm/test/CodeGen/LinxV5 llvm/test/MC/LinxV5 lld/test/LinxV5 clang/test/LinxV5; do
  if [ -d "$SRC/$t" ]; then TESTS="$TESTS $SRC/$t"; fi
done
[ -n "$TESTS" ] || fail "未找到任何 LinxV5 测试目录"
rm -f "$LIT_SUMMARY"
( cd "$LIT_BUILD" && ./bin/llvm-lit --threads "$JOBS" $TESTS ) > "$LIT_SUMMARY" 2>&1 || true
tail -n 60 "$LIT_SUMMARY"
mkdir -p "$GATE_DIR"
python3 "$PR_SRC/.github/ci/check_lit_failures.py" \
  --summary "$LIT_SUMMARY" \
  --xfail "$PR_SRC/.github/ci/lit-xfail-${TRACK}.txt" 2>&1 | tee "$GATE_DIR/lit-gate-report.txt"

# ── ⑧ 归档 Artifact（Job 3A/3B 下载即用，排障留证）──
mkdir -p "$GATE_DIR"
cp -f "$TAR" "$GATE_DIR/"
collect_evidence
log "门禁 Job 2 全部通过；产物见 gate-artifacts/（tar.gz + source-versions.txt + lit 报告）"
