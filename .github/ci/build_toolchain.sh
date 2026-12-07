#!/usr/bin/env bash
# 门禁 Job 2A：整链构建 + 工具链自检（不含 llvm-lit，lit 已拆至 run_lit.sh / Job 2B）。
# 对应 RUNBOOK.md §1（main/0.59 线服务器实测基线），叠加门禁工程化要求：
#   PR 注入防覆盖、配套版本选择、ccache、链接内存保护。
# 环境依赖（由 pr-gate.yml 注入）：TRACK / TCB_BRANCH / WITH_TARGET / CLANG_TRIPLE。
# 平台无关：GitHub-hosted 与自有服务器（容器/裸机）均可直接运行（计划 §六）。
# ⚠️ 与 run_lit.sh 保持同构：WORK_ROOT/TCB 布局与 CMake 参数必须逐字节一致，
#    否则 Job 2B 的 ccache 无法命中（其重建成本 = 冷构建）。
set -euo pipefail

fail() { printf '::error::%s\n' "$*"; exit 1; }
log()  { printf '\033[36m[build-gate]\033[0m %s\n' "$*"; }

: "${TRACK:?need TRACK}"
: "${TCB_BRANCH:?need TCB_BRANCH}"
WITH_TARGET="${WITH_TARGET:-linx64v5-linux-musl}"
CLANG_TRIPLE="${CLANG_TRIPLE:-linx64v5-unknown-linux-musl}"
TCB_URL="https://github.com/LinxISA/linx-toolchain-build.git"

PR_SRC="${GITHUB_WORKSPACE:-$(pwd)}"
# 被测 commit = 工作树实际检出的 HEAD（与 workflow checkout ref 自洽的唯一事实源）。
# 旧实现取 GITHUB_SHA 曾致误红：synchronize 事件里事件 payload 的
# merge_commit_sha 与运行时 refs/pull/N/merge 有竞态（checkout 拿到陈旧值，
# GITHUB_SHA 拿到新值，注入校验两源不一致即拦，2026-12-03 云端实测）。
# workflow 侧已同步改为 PR 事件检出 github.ref（refs/pull/N/merge，恒为最新
# merge commit），两处共同消除竞态；GITHUB_SHA 仅留痕比对不再作判据。
PR_SHA="${PR_SHA:-$(git -C "$PR_SRC" rev-parse HEAD 2>/dev/null || true)}"
[ -n "$PR_SHA" ] || fail "无法确定被测 commit（工作树 HEAD 解析失败）"
WORK_ROOT="${CI_WORK_ROOT:-$PR_SRC/../ci-work}"
mkdir -p "$WORK_ROOT"
WORK_ROOT="$(cd "$WORK_ROOT" && pwd)"
export GIT_LFS_SKIP_SMUDGE=1

# ── ccache 环境（计划 §三 风险3）──
export CCACHE_DIR="${CCACHE_DIR:-$WORK_ROOT/ccache}"
export CCACHE_COMPRESS=true
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-4G}"
export CCACHE_BASEDIR="$WORK_ROOT"
mkdir -p "$CCACHE_DIR"
if [ -d /usr/lib/ccache ]; then export PATH="/usr/lib/ccache:$PATH"; fi

# ── 自适应并发（计划 §六.3）──
JOBS="${CI_MAX_JOBS:-$(nproc)}"
MEM_GB="$(free -g | awk '/^Mem:/{print $2}')"
MEM_GB="${MEM_GB:-8}"
LINK_JOBS="${CI_LINK_JOBS:-$(( MEM_GB / 7 > 0 ? MEM_GB / 7 : 1 ))}"
log "track=$TRACK  linx-toolchain-build=$TCB_BRANCH  jobs=$JOBS  link_jobs=$LINK_JOBS  PR=$PR_SHA"

# ── 证据收集（失败也由 workflow if:always() 上传）──
GATE_DIR="$PR_SRC/gate-artifacts"
TCB=""
collect_evidence() {
  mkdir -p "$GATE_DIR"
  cp "$PR_SRC/.github/ci/versions.json" "$GATE_DIR/versions.json"
  if [ -n "$TCB" ] && [ -f "$TCB/source-versions.txt" ]; then
    cp -f "$TCB/source-versions.txt" "$GATE_DIR/"
  fi
  if [ -n "$TCB" ] && [ -f "$TCB/build.log" ]; then
    tail -c 8000000 "$TCB/build.log" > "$GATE_DIR/build.log.tail"
  fi
  return 0
}
trap collect_evidence EXIT

# ── ① 选择构建仓（main 使用配置分支或 SHA，不自动联调）──
TCB_CLONE_REF="$TCB_BRANCH"
PINS=$(python3 "$PR_SRC/.github/ci/resolve_versions.py" pins "$TRACK")
if [ -n "$PINS" ]; then
  read -r repo pinned_branch pinned_sha <<< "$PINS"
  [ "$repo" = linx-toolchain-build ] && [ "$pinned_branch" = "$TCB_BRANCH" ] \
    || fail "构建仓版本锁与构建线不一致"
elif [ "$TRACK" != main ] && [ -n "${GITHUB_HEAD_REF:-}" ] \
   && git ls-remote --exit-code "$TCB_URL" "refs/heads/${GITHUB_HEAD_REF}" >/dev/null 2>&1; then
  TCB_CLONE_REF="$GITHUB_HEAD_REF"
  log "跨仓联调：linx-toolchain-build 检出同名分支 ${GITHUB_HEAD_REF}"
fi
TCB="$WORK_ROOT/toolchain-build"
rm -rf "$TCB"
if [ -n "$PINS" ]; then
  git init -q "$TCB"
  git -C "$TCB" fetch --depth 1 "$TCB_URL" "$pinned_sha"
  git -C "$TCB" checkout -q --detach FETCH_HEAD
  [ "$(git -C "$TCB" rev-parse HEAD)" = "$pinned_sha" ] || fail "构建仓 SHA 不一致"
else
  git clone --depth 1 -b "$TCB_CLONE_REF" "$TCB_URL" "$TCB"
fi
cd "$TCB"

# ── ①b 组件仓浅克隆（性能优化）：init-src.sh 默认全量克隆 5 仓（~4.5G，含
#        linux 内核全历史）；门禁只需各分支头（版本快照走 rev-parse HEAD，
#        同名分支联编走 --depth=1 fetch，均兼容浅克隆）。
sed -i 's|git -C "${dir}" fetch --prune origin "${branch}"|git -C "${dir}" fetch --depth 1 --prune origin "${branch}"|' scripts/init-src.sh
sed -i 's|git clone --branch "${branch}" --single-branch "${url}" "${dir}"|git clone --depth 1 --branch "${branch}" --single-branch "${url}" "${dir}"|' scripts/init-src.sh
grep -q 'clone --depth 1 --branch' scripts/init-src.sh \
  || fail "init-src.sh 浅克隆补丁未生效（上游命令格式变化？请核对 scripts/init-src.sh）"

# ── ② init-src + PR 注入：预置硬链拷贝 → 自愈回退 → SHA 硬校验 ──
seed_pr_tree() {
  rm -rf "$TCB/src/llvm-project"
  mkdir -p "$TCB/src"
  # 硬链拷贝近零磁盘成本；跨文件系统（自有服务器挂载卷场景，计划 §六）时回退全量拷贝。
  if ! cp -al "$PR_SRC" "$TCB/src/llvm-project" 2>/dev/null; then
    log "硬链拷贝不可用（跨文件系统），回退全量拷贝"
    rm -rf "$TCB/src/llvm-project"
    cp -a "$PR_SRC" "$TCB/src/llvm-project"
  fi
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

# ── ③ 校验固定配套仓；0.59 TileOP API 跟随配置分支 ──
if [ -n "$PINS" ]; then
  for c in musl jemalloc linux-linxisa Linx-TileOP-API; do
    read -r branch sha <<< "$(awk -v repo="$c" '$1 == repo {print $2, $3}' <<< "$PINS")"
    [ "$(git -C "src/$c" branch --show-current)" = "$branch" ] || fail "$c 配套分支不一致"
    if [ "$sha" = - ]; then
      # init-src has just cloned the configured branch. Keep that snapshot for this run.
      log "$c 跟随分支 $branch @ $(git -C "src/$c" rev-parse HEAD)"
      continue
    fi
    if [ "$(git -C "src/$c" rev-parse HEAD)" != "$sha" ]; then
      git -C "src/$c" fetch --depth 1 origin "$sha"
      git -C "src/$c" checkout -q --detach FETCH_HEAD
    fi
    [ "$(git -C "src/$c" rev-parse HEAD)" = "$sha" ] || fail "$c SHA 不一致"
  done
elif [ "$TRACK" != main ] && [ -n "${GITHUB_HEAD_REF:-}" ]; then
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
# 模式必须尾随空格锚定：头文件里还有同前缀的 include-guard
# `#define PTO_TILEOP_API_REVISION_HPP`（$3 为空）与 `..._REVISION_IS_EXACT`，
# 前缀匹配 + head -1 会取到空行（2026-12-03 本地拆分实测抓到的缺陷）。
tileop_rev="$(awk '/^#define PTO_TILEOP_API_REVISION /{print $3}' "$rev_file" | head -1 | tr -d '"')"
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

# ── ⑦ 归档 Artifact（Job 3A/3B 下载即用，排障留证）──
mkdir -p "$GATE_DIR"
cp -f "$TAR" "$GATE_DIR/"
collect_evidence
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  checksum=$(sha256sum "$TAR")
  printf 'tcb-sha=%s\npackage-sha=%s\n' "$(git rev-parse HEAD)" "${checksum%% *}" >> "$GITHUB_OUTPUT"
fi
log "门禁 Job 2A（build-toolchain）全部通过；产物见 gate-artifacts/（tar.gz + source-versions.txt + build.log.tail）"
