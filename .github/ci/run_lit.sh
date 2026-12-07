#!/usr/bin/env bash
# 门禁 Job 2B：llvm-lit 编译器回归 + 既有失败基线比对（零新增失败，计划 §四）。
# 由 build_toolchain_and_lit.sh 拆分而来：Job 2A（build_toolchain.sh）产工具链，
# 本 Job 在独立 Runner 上以相同布局重建 LLVM 构建树（ccache 命中，仅重链接）
# 后运行 lit——构建树 ~7G 过大不走 Artifact 传递，故采用"ccache 重建"方案。
# ⚠️ 与 build_toolchain.sh 保持同构（布局/参数逐字节一致）是 ccache 命中的前提：
#    WORK_ROOT/TCB/src 路径、LLVM_CMAKE_FLAGS、CCACHE_BASEDIR 三者任一漂移都会
#    导致全量 miss（重建成本 = 冷构建 35-50 分钟），改动任一脚本须同步另一个。
# CI 从本轮构建接收固定 TCB_SHA，从预热缓存恢复 ccache。
set -euo pipefail

fail() { printf '::error::%s\n' "$*"; exit 1; }
log()  { printf '\033[36m[lit-gate]\033[0m %s\n' "$*"; }

: "${TRACK:?need TRACK}"
: "${TCB_BRANCH:?need TCB_BRANCH}"
if [ "${GITHUB_EVENT_NAME:-}" = pull_request ]; then
  : "${PR_BASE_SHA:?missing PR base SHA}" "${TCB_SHA:?missing build repository SHA}"
fi
CLANG_TRIPLE="${CLANG_TRIPLE:-linx64v5-unknown-linux-musl}"
TCB_URL="https://github.com/LinxISA/linx-toolchain-build.git"

PR_SRC="${GITHUB_WORKSPACE:-$(pwd)}"
# 被测 commit = 工作树实际检出的 HEAD（与 workflow checkout ref 自洽的唯一事实源；
# 不用 GITHUB_SHA——与事件 payload merge_commit_sha 存在竞态，见 build_toolchain.sh 注）。
PR_SHA="${PR_SHA:-$(git -C "$PR_SRC" rev-parse HEAD 2>/dev/null || true)}"
[ -n "$PR_SHA" ] || fail "无法确定被测 commit（工作树 HEAD 解析失败）"
WORK_ROOT="${CI_WORK_ROOT:-$PR_SRC/../ci-work}"
mkdir -p "$WORK_ROOT"
WORK_ROOT="$(cd "$WORK_ROOT" && pwd)"
export GIT_LFS_SKIP_SMUDGE=1

# ── ccache 环境（与 build_toolchain.sh 严格一致）──
export CCACHE_DIR="${CCACHE_DIR:-$WORK_ROOT/ccache}"
export CCACHE_COMPRESS=true
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-4G}"
export CCACHE_BASEDIR="$WORK_ROOT"
mkdir -p "$CCACHE_DIR"
if [ -d /usr/lib/ccache ]; then export PATH="/usr/lib/ccache:$PATH"; fi

JOBS="${CI_MAX_JOBS:-$(nproc)}"
MEM_GB="$(free -g | awk '/^Mem:/{print $2}')"
MEM_GB="${MEM_GB:-8}"
LINK_JOBS="${CI_LINK_JOBS:-$(( MEM_GB / 7 > 0 ? MEM_GB / 7 : 1 ))}"
log "track=$TRACK  linx-toolchain-build=$TCB_BRANCH  jobs=$JOBS  link_jobs=$LINK_JOBS  PR=$PR_SHA"

# ── 证据收集（失败也由 workflow if:always() 上传）──
GATE_DIR="$PR_SRC/lit-artifacts"
LIT_SUMMARY="$WORK_ROOT/lit-summary.txt"
TCB=""
collect_evidence() {
  mkdir -p "$GATE_DIR"
  for report in lit-summary.txt lit-build.log ccache-before.txt ccache-after.txt; do
    if [ -f "$WORK_ROOT/$report" ]; then cp -f "$WORK_ROOT/$report" "$GATE_DIR/"; fi
  done
  return 0
}
trap collect_evidence EXIT

# ── ① 克隆构建仓（优先复用 Job 2A 的构建仓 SHA；lit 只需 Makefile + LLVM 源，
#        不做 init-src——build-llvm 单 stamp 不依赖其余 4 个配套仓）──
TCB_CLONE_REF="$TCB_BRANCH"
if [ "$TRACK" != main ] && [ -z "${TCB_SHA:-}" ] && [ -n "${GITHUB_HEAD_REF:-}" ] \
   && git ls-remote --exit-code "$TCB_URL" "refs/heads/${GITHUB_HEAD_REF}" >/dev/null 2>&1; then
  TCB_CLONE_REF="$GITHUB_HEAD_REF"
  log "跨仓联调：linx-toolchain-build 检出同名分支 ${GITHUB_HEAD_REF}"
fi
TCB="$WORK_ROOT/toolchain-build"
rm -rf "$TCB"
if [ -n "${TCB_SHA:-}" ]; then
  git init -q "$TCB"
  git -C "$TCB" fetch --depth 1 "$TCB_URL" "$TCB_SHA"
  git -C "$TCB" checkout --detach FETCH_HEAD
  [ "$(git -C "$TCB" rev-parse HEAD)" = "$TCB_SHA" ] || fail "构建仓 SHA 不一致"
else
  git clone --depth 1 -b "$TCB_CLONE_REF" "$TCB_URL" "$TCB"
fi
cd "$TCB"

# ── ② PR 注入（与 Job 2A 同构；无 init-src 干扰，一次注入即可）──
rm -rf "$TCB/src/llvm-project"
mkdir -p "$TCB/src"
if ! cp -al "$PR_SRC" "$TCB/src/llvm-project" 2>/dev/null; then
  log "硬链拷贝不可用（跨文件系统），回退全量拷贝"
  rm -rf "$TCB/src/llvm-project"
  cp -a "$PR_SRC" "$TCB/src/llvm-project"
fi
injected="$(git -C "$TCB/src/llvm-project" rev-parse HEAD 2>/dev/null || true)"
[ "$injected" = "$PR_SHA" ] || fail "PR 注入校验失败：src/llvm-project=$injected，期望=$PR_SHA"
log "PR 注入校验通过：src/llvm-project @ $injected"

# ── ③ 仅重建 LLVM 构建树（单 stamp；ccache 命中下编译全跳过，仅重链接）──
LINK_PROTECT="-DLLVM_USE_LINKER=lld -DLLVM_PARALLEL_LINK_JOBS=${LINK_JOBS}"
export LLVM_CMAKE_FLAGS="$LINK_PROTECT"
ccache -s > "$WORK_ROOT/ccache-before.txt" 2>/dev/null || true
log "重建 LLVM 构建树（make build-llvm，链接保护：$LINK_PROTECT）"
make build-llvm WITH_TARGET="${WITH_TARGET:-linx64v5-linux-musl}" ENABLE_CCACHE=on THREADS="$JOBS" \
     LLVM_CMAKE_FLAGS="$LINK_PROTECT" 2>&1 | tee "$WORK_ROOT/lit-build.log"
ccache -s > "$WORK_ROOT/ccache-after.txt" 2>/dev/null || true
if grep -qE 'Cache hit\s+[1-9]' "$WORK_ROOT/ccache-after.txt" 2>/dev/null; then
  :  # 命中统计仅供排障，不做硬断言（首次/缓存淘汰后允许 miss，只是慢）
fi
log "ccache 命中情况（before/after 差值见 ccache-*.txt，随 Artifact 归档）"

# ── ④ llvm-lit 四套件（RUNBOOK §2；判据=零新增失败，计划 §四）──
LIT_BUILD="$TCB/build/build-llvm-musl"
LIT="$LIT_BUILD/bin/llvm-lit"
SRC="$TCB/src/llvm-project"
[ -x "$LIT" ] || fail "未找到 llvm-lit：$LIT_BUILD/bin/llvm-lit（make build-llvm 是否成功？）"
mkdir -p "$GATE_DIR"
printf 'llvm-project %s\nlinx-toolchain-build %s\n' "$injected" "$(git rev-parse HEAD)" > "$GATE_DIR/source-versions.txt"
TESTS=()
: > "$GATE_DIR/lit-discovered.txt"
for t in llvm/test/CodeGen/LinxV5 llvm/test/MC/LinxV5 lld/test/LinxV5 clang/test/LinxV5; do
  [ -d "$SRC/$t" ] || fail "缺少必跑目录：$t"
  TESTS+=("$SRC/$t")
  discovery_log="$GATE_DIR/discovery-${t%%/test/*}-$(basename "$(dirname "$t")").log"
  ( cd "$LIT_BUILD" && "$LIT" --show-tests "$SRC/$t" ) > "$discovery_log" 2>&1 \
    || fail "无法发现测试：$t"
  sed -n '/^-- Available Tests --$/,$s/^  \(.* :: .*\)$/\1/p' "$discovery_log" > "$GATE_DIR/discovery-tests.txt"
  [ -s "$GATE_DIR/discovery-tests.txt" ] || fail "未发现测试：$t"
  cat "$GATE_DIR/discovery-tests.txt" >> "$GATE_DIR/lit-discovered.txt"
done
LIT_JSON="$GATE_DIR/lit-results.json"
rm -f "$LIT_JSON"
lit_status=0
( cd "$LIT_BUILD" && "$LIT" --threads "$JOBS" --output "$LIT_JSON" "${TESTS[@]}" ) > "$LIT_SUMMARY" 2>&1 || lit_status=$?
tail -n 60 "$LIT_SUMMARY"

# ── ⑤ 既有失败基线比对：零新增（RUNBOOK §2 / 门禁计划 §四）──
mkdir -p "$GATE_DIR"
cp -f "$WORK_ROOT/ccache-before.txt" "$GATE_DIR/" 2>/dev/null || true
cp -f "$WORK_ROOT/ccache-after.txt" "$GATE_DIR/" 2>/dev/null || true
baseline=".github/ci/lit-xfail-${TRACK}.txt"
if [ -n "${PR_BASE_SHA:-}" ]; then
  git -C "$PR_SRC" fetch --depth 1 origin "$PR_BASE_SHA"
  git -C "$PR_SRC" show "$PR_BASE_SHA:$baseline" > "$GATE_DIR/lit-baseline.txt"
else
  cp "$PR_SRC/$baseline" "$GATE_DIR/lit-baseline.txt"
fi
python3 "$PR_SRC/.github/ci/check_lit_failures.py" \
  --report "$LIT_JSON" --discovered "$GATE_DIR/lit-discovered.txt" --lit-status "$lit_status" \
  --xfail "$GATE_DIR/lit-baseline.txt" 2>&1 | tee "$GATE_DIR/lit-gate-report.txt"
collect_evidence
log "门禁 Job 2B（llvm-lit）全部通过；产物见 lit-artifacts/（lit-summary + lit-gate-report + ccache 统计）"
