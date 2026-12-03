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
import json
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


def check_report(args: argparse.Namespace) -> int:
    failure_codes = {'FAIL', 'UNRESOLVED', 'TIMEOUT', 'XPASS'}
    allowed_codes = failure_codes | {'PASS', 'XFAIL', 'FLAKYPASS', 'UNSUPPORTED'}
    if args.lit_status not in (0, 1):
        raise ValueError(f'lit infrastructure failure, exit status {args.lit_status}')
    expected = args.discovered.read_text(encoding='utf-8').splitlines()
    tests = json.loads(args.report.read_text(encoding='utf-8'))['tests']
    results = {}
    for test in tests:
        name, code = test['name'], test['code']
        if not isinstance(name, str) or name in results or code not in allowed_codes:
            raise ValueError(f'invalid or duplicate lit result: {name!r} {code!r}')
        results[name] = code
    if not expected or len(expected) != len(set(expected)) or set(results) != set(expected):
        raise ValueError(f'lit report does not match discovery; missing={sorted(set(expected) - results.keys())!r}, '
                         f'extra={sorted(results.keys() - set(expected))!r}')
    if not args.regen and not args.xfail.is_file():
        raise ValueError(f'missing baseline: {args.xfail}')
    baseline = {}
    for entry in load_xfail(args.xfail):
        status, sep, name = entry.partition('\t')
        if not sep:
            # Compatibility with the path-only lists on existing target branches.
            status = 'FAIL'
            suite = 'Clang' if entry.startswith('LinxV5/') else 'LLVM'
            name = f'{suite} :: {entry}'
        if status not in failure_codes or ' :: ' not in name or name in baseline:
            raise ValueError(f'invalid baseline entry: {entry!r}')
        baseline[name] = status
    failures = {name: code for name, code in results.items() if code in failure_codes}
    if bool(failures) != bool(args.lit_status):
        raise ValueError('lit exit status disagrees with report')
    if args.regen:
        args.xfail.write_text(''.join(f'{code}\t{name}\n' for name, code in sorted(failures.items())),
                              encoding='utf-8')
        return 0
    regressions = {name: code for name, code in failures.items() if baseline.get(name) != code}
    for name in sorted(baseline.keys() - failures.keys()):
        code = results.get(name, 'MISSING')
        if code == 'PASS':
            print(f'::warning::基线用例已通过: {name}')
        else:
            regressions[name] = code
    for name, code in sorted(regressions.items()):
        print(f'::error::{code}: {name}')
    print(f'lit 检查 {len(results)} 项，新增或变更失败 {len(regressions)} 项')
    return int(bool(regressions))


def main() -> int:
    ap = argparse.ArgumentParser()
    inputs = ap.add_mutually_exclusive_group(required=True)
    inputs.add_argument('--summary', type=pathlib.Path,
                    help='llvm-lit 完整文本输出')
    inputs.add_argument('--report', type=pathlib.Path, help='llvm-lit JSON 输出')
    ap.add_argument('--discovered', type=pathlib.Path, help='此次发现的完整测试名称')
    ap.add_argument('--lit-status', type=int, help='llvm-lit 原始退出码')
    ap.add_argument('--xfail', required=True, type=pathlib.Path,
                    help='既有失败基线名单（lit-xfail-<track>.txt）')
    ap.add_argument('--regen', action='store_true',
                    help='用本次失败重写基线名单（首次建基线/刷新用，需提交回仓库）')
    args = ap.parse_args()
    if args.report:
        if args.discovered is None or args.lit_status is None:
            ap.error('--report requires --discovered and --lit-status')
        try:
            return check_report(args)
        except (OSError, ValueError, KeyError, TypeError) as error:
            print(f'::error::{error}')
            return 2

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
