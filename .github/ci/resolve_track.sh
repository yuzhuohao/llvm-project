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
    BENCH_SHA=92ecf231270dcfdbca975580d9644c7e68eb0ed6
    # 联合验证基线（计划 §二 注2）：main 线按 pto-lock.json pin 3d454919（arch 0.58.7）
    PTO_SPEC_SHA=3d454919fb284e1cf07cab9ec00974cf17b87456
    # main 线 clang 不发射 .note.pto.isa（0.59 线才支持），需旁路 note 身份检查
    NOTE_CHECK=bypass
    ;;
  0.59)
    TRACK=0.59
    TCB_BRANCH=0.59
    # 0.59 线 Bench 配套（2026-12-03 服务器实测锁定，TBD-2）：
    #   Bench>=008123ef(11-12) 起 SSM 入口使用 .pto_pe_domain 汇编指示，
    #   当前 0.59/main 两条编译器线均不支持（第三次跨仓配套漂移，同 main 线教训）。
    #   ops-20261110 = 52182c787a236196a4bd94d3395833b04b71822f，实测：
    #   tadd/reduce/motmul/topk 编译链接全过；fa 因 Bench 侧缺 linx_scalar_shareability
    #   标注而编译失败（0.59 intra-ABI，Bench 上游尚未修复，见 verify_supernpubench.sh）。
    BENCH_REF=ops-20261110
    BENCH_SHA=52182c787a236196a4bd94d3395833b04b71822f
    # 联合验证（TBD-2）：asl-model 上游仅有 0.58.7 语料锁（pto_commit 3d454919），
    # 0.59 asl-model 语料尚未发布。现阶段沿用 0.58.7 冒烟语料（tile_tadd_stop_pc 为
    # 纯 .byte 编码用例，不依赖编译器 ISA 版本），0.59 工具链实测 RESULT≡GOLDEN 通过。
    PTO_SPEC_SHA=3d454919fb284e1cf07cab9ec00974cf17b87456
    # strict 模式的两个前置（未满足前必须 bypass）：
    #   1) PTO-ISA 发布 0.59 asl-model 语料（含 0.59 编码投影的用例与 lock）；
    #   2) case 编译参数补 -mllvm -linxv5-emit-pto-isa-identity（0.59 note 发射开关，默认关）。
    NOTE_CHECK=bypass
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
emit bench-sha "$BENCH_SHA"
emit pto-spec-sha "$PTO_SPEC_SHA"
emit note-check "$NOTE_CHECK"
emit with-target "$WITH_TARGET"
emit clang-triple "$CLANG_TRIPLE"

if [ "$TRACK" = "0.59" ]; then
  printf '::warning::0.59 线联合验证沿用 0.58.7 冒烟语料（note-check bypass）；strict 模式待 PTO-ISA 发布 0.59 asl-model 语料后启用（见本文件 0.59 分支注释）。\n'
fi
