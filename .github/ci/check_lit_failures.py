#!/usr/bin/env python3
"""llvm-lit 既有失败基线比对（xfail 名单机制）：断言“零新增失败”。

输入为 llvm-lit 的完整文本输出（含末尾 "Failed Tests (N):" 摘要块，
格式与服务器基线 evidence/lit-summary.txt 一致），与 lit-xfail-<track>.txt
名单做集合差集：
  - 失败 ∩ 不在名单 = 新增失败  -> 退出码 1（门禁拦截）
  - 名单 ∩ 不在失败 = 已修复    -> warning（提示收缩名单，不拦截）
  - Unexpectedly Passed         -> warning（同上）

首次生成/刷新基线名单（仅手动场景，名单需提交回仓库）：
  python3 check_lit_failures.py --summary lit.out --xfail lit-xfail-0.59.txt --regen
"""
from __future__ import annotations

import argparse
import pathlib
import re
import sys

SECTION_RE = re.compile(r'^(Failed Tests|Unexpectedly Passed) \((\d+)\):')
ITEM_RE = re.compile(r'^\s+\S+\s+::\s+(.+?)\s*$')


def parse_sections(text: str) -> dict:
    """解析 lit 文本输出的摘要块：{'fail': [...], 'xpass': [...]}。"""
    sections = {'fail': [], 'xpass': []}
    current = None
    for line in text.splitlines():
        m = SECTION_RE.match(line)
        if m:
            current = 'fail' if m.group(1) == 'Failed Tests' else 'xpass'
            continue
        if current is None:
            continue
        m = ITEM_RE.match(line)
        if m:
            sections[current].append(m.group(1))
            continue
        if line.strip():  # 非缩进行 => 摘要块结束
            current = None
    return sections


def load_xfail(path: pathlib.Path) -> list:
    if not path.is_file():
        return []
    return [l.strip() for l in path.read_text(encoding='utf-8').splitlines()
            if l.strip() and not l.strip().startswith('#')]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('--summary', required=True, type=pathlib.Path,
                    help='llvm-lit 完整文本输出')
    ap.add_argument('--xfail', required=True, type=pathlib.Path,
                    help='既有失败基线名单（lit-xfail-<track>.txt）')
    ap.add_argument('--regen', action='store_true',
                    help='用本次失败重写基线名单（首次建基线/刷新用，需提交回仓库）')
    args = ap.parse_args()

    text = args.summary.read_text(encoding='utf-8', errors='ignore')
    if 'Testing Time:' not in text:
        print('::error::lit 输出缺少 "Testing Time:" 摘要，lit 可能未正常运行，按失败处理')
        return 2

    sections = parse_sections(text)
    xfail = load_xfail(args.xfail)
    fail_set, xfail_set = set(sections['fail']), set(xfail)

    new_failures = sorted(fail_set - xfail_set)
    fixed = sorted(xfail_set - fail_set)

    print(f'lit 失败 {len(fail_set)} 项 / 基线名单 {len(xfail_set)} 项 / '
          f'新增 {len(new_failures)} 项 / 已修复 {len(fixed)} 项')

    for t in sections['xpass']:
        print(f'::warning::Unexpectedly Passed（可考虑收缩名单）: {t}')
    for t in fixed:
        print(f'::warning::基线失败已消失，建议从名单移除: {t}')

    if args.regen:
        args.xfail.write_text('\n'.join(sorted(fail_set)) + '\n', encoding='utf-8')
        print(f'已重写基线名单 {args.xfail}（{len(fail_set)} 项），请提交回仓库')
        return 0

    for t in new_failures:
        print(f'::error::新增失败: {t}')
    if new_failures:
        print(f'::error::检测到 {len(new_failures)} 个新增 lit 失败，门禁拦截')
        return 1
    print('lit 门禁通过：零新增失败')
    return 0


if __name__ == '__main__':
    sys.exit(main())
