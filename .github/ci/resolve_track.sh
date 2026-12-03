#!/usr/bin/env bash
# 双构建线路由（门禁计划 §二）：PR 目标分支 → 配套多仓版本参数。
# 输入：GITHUB_BASE_REF（pull_request 事件自动注入）或 MANUAL_TRACK（workflow_dispatch 输入）
# 输出：写入 GITHUB_OUTPUT（step outputs）与 GITHUB_ENV；非 Actions 环境打印到 stdout。

set -euo pipefail

BASE_REF="${GITHUB_BASE_REF:-${MANUAL_TRACK:-}}"
if [ -z "$BASE_REF" ]; then
  printf '::error::无法确定构建线（GITHUB_BASE_REF / MANUAL_TRACK 均为空）\n'
  exit 1
fi

case "$BASE_REF" in
  dev-llvm15_56 | main)
    TRACK=main
    TCB_BRANCH=main
    # Bench HEAD 自 2026-11 引入仅 0.59 线编译器支持的 builtin/汇编，main 线必须 pin（计划 §二 注1）
    BENCH_REF=ops-20261030
    # 联合验证基线（计划 §二 注2）：main 线按 pto-lock.json pin 3d454919（arch 0.58.7）
    PTO_SPEC_SHA=3d454919fb284e1cf07cab9ec00974cf17b87456
    # main 线 clang 不发射 .note.pto.isa（0.59 线才支持），需旁路 note 身份检查
    NOTE_CHECK=bypass
    ;;
  0.59)
    TRACK=0.59
    TCB_BRANCH=0.59
    BENCH_REF=main        # TODO(TBD-2)：0.59 配套 Bench tag/SHA 待实测锁定
    PTO_SPEC_SHA=         # TODO(TBD-2)：待 0.59 pto-lock.json 锁定后填入
    NOTE_CHECK=strict
    ;;
  *)
    printf '::error::不支持的 PR 目标分支 "%s"（支持 dev-llvm15_56 / 0.59）\n' "$BASE_REF"
    exit 1
    ;;
esac

WITH_TARGET=linx64v5-linux-musl
CLANG_TRIPLE=linx64v5-unknown-linux-musl

emit() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"; fi
  if [ -n "${GITHUB_ENV:-}" ]; then printf '%s=%s\n' "$1" "$2" >>"$GITHUB_ENV"; fi
  printf '%s=%s\n' "$1" "$2"
}

emit track "$TRACK"
emit tcb-branch "$TCB_BRANCH"
emit bench-ref "$BENCH_REF"
emit pto-spec-sha "$PTO_SPEC_SHA"
emit note-check "$NOTE_CHECK"
emit with-target "$WITH_TARGET"
emit clang-triple "$CLANG_TRIPLE"

if [ "$TRACK" = "0.59" ]; then
  printf '::warning::0.59 线 SuperNPUBench 版本与 pto-spec lock 尚未实测锁定（门禁计划 §二 TBD 清单）\n'
fi
