#!/usr/bin/env python3
"""xcodebuild の結果（.xcresult）を読み、必須の一覧と比べる（設計 9.3・9章「試験の時間」）。

使い方:
  check-xcresult.py --bundle <x.xcresult> --required <一覧> [--required <一覧>…]
                    [--slow-lists <フォルダ>] [--record-only]

確かめること（1つでも違えば 0 以外で終わり、欠けた・余分な・落ちた・飛ばされた試験の名前を出す）:
  (0) どの一覧にも行が1つも無い、または渡された一覧の試験が結果に1件も無い → 失敗。
  (1) 一覧の行の試験が全部あり、どれも「通った」。クラスだけの行は、そのクラスの試験が1件以上あり全部通ったこと。
  (2) 一覧に無い試験が流れていない。
  (3) 失敗が 0。  (4) スキップが 0。  (5) 期待された失敗が 0。
  (6) 試験ごとの時間が、一覧の上限（slow-tests.d）か標準の上限（単体試験 5秒・UI テスト 30秒）の中。
      --record-only のときは (6) の超過を出すだけにする（CI）。

一覧の形: 1行が `ターゲット/クラス/試験`。クラスだけの行 `IkesuAppTests/クラス` は、
`.build/app-classes.txt`（check.d/_project.sh が作る）でだけ許す。`#` で始まる行と空行は読まない。

xcresulttool の JSON の形（Xcode 27 の実物で確かめた）: 上の `testNodes` の木。ターゲットは
nodeType に "bundle" を含む節（"Unit test bundle" / "UI test bundle"）、クラスは "Test Suite"、
試験は nodeType "Test Case"（name は "testX()"）、結果は result（"Passed"・"Failed"・"Skipped"・"Expected Failure"）、
時間は durationInSeconds（数）。無い時は duration の文字（"5s"・"0.0009s"）。
"""

import argparse
import json
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import durations  # noqa: E402  （試験の時間の一覧の読み方を、durations.py と同じにする）

STANDARD_UNIT = 5.0     # IkesuAppTests（単体試験）の標準の上限（秒）
STANDARD_UI = 30.0      # IkesuUITests・IkesuE2ETests（UI テスト）の標準の上限（秒）
DEFAULT_SLOW = os.path.join(os.path.dirname(os.path.abspath(__file__)), "check.d", "slow-tests.d")
DURATION = re.compile(r"^\s*(\d+(?:\.\d+)?)\s*s\s*$")


def walk(node, bundle=None, suite=None, out=None):
    """木をたどり、試験の結果を out に集める。out の要素は (ターゲット, クラス, 試験名, 結果, 秒)。"""
    if out is None:
        out = []
    ntype = node.get("nodeType", "")
    name = node.get("name", "")
    if "bundle" in ntype.lower():
        bundle = name
        suite = None
    elif ntype == "Test Suite":
        suite = name
    elif ntype == "Test Case":
        test = re.sub(r"\(\)$", "", name)
        # durationInSeconds（実物にある。Xcode 27 の JSON）を使い、無ければ duration の文字（"5s"・"0.0009s"）を読む。
        secs = node.get("durationInSeconds")
        if not isinstance(secs, (int, float)):
            m = DURATION.match(node.get("duration", "") or "")
            secs = float(m.group(1)) if m else None
        out.append((bundle or "?", suite or "?", test, node.get("result", ""), secs))
    for child in node.get("children", []) or []:
        walk(child, bundle, suite, out)
    return out


def tests_from_tree(tree):
    out = []
    for n in tree.get("testNodes", []):
        walk(n, out=out)
    return out


def load_required(path):
    """一覧を読む。返り値は (行の集合, 形の間違い)。クラスだけの行は app-classes.txt でだけ許す。"""
    lines, errors = [], []
    allow_class = path.replace("\\", "/").endswith(".build/app-classes.txt")
    with open(path, encoding="utf-8") as f:
        for n, raw in enumerate(f, 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split("/")
            if len(parts) == 3 and all(parts):
                lines.append(tuple(parts))
            elif len(parts) == 2 and all(parts) and allow_class and parts[0] == "IkesuAppTests":
                lines.append(tuple(parts))
            else:
                errors.append(f"{path}:{n}: 形が違う（ターゲット/クラス/試験 の3つが要る）: {line}")
    if not lines and not errors:
        errors.append(f"{path}: 行が1つも無い")
    return lines, errors


def match(row, t):
    """一覧の行（3つ or クラスだけの2つ）が、結果の試験 t（ターゲット, クラス, 試験, …）に当たるか。"""
    if len(row) == 3:
        return row == (t[0], t[1], t[2])
    return row == (t[0], t[1])


def analyze(results, required, slow_entries, record_only=False, unit=STANDARD_UNIT, ui=STANDARD_UI):
    """results は tests_from_tree の返り値。required は {一覧の名前: 行の一覧}。返り値は失敗の文の一覧。"""
    fails, over = [], []
    if not any(required.values()):
        fails.append("一覧に行が1つも無い")
    for listname, rows in required.items():
        if not rows:
            fails.append(f"一覧が空: {listname}")
        elif not any(match(row, t) for row in rows for t in results):
            fails.append(f"結果に1件も無い（この一覧の試験が流れていない）: {listname}")

    def covered_by_any(t):
        return any(match(row, t) for rows in required.values() for row in rows)

    seen_required = set()
    for bundle, suite, test, result, secs in results:
        key = f"{bundle}/{suite}/{test}"
        if not covered_by_any((bundle, suite, test)):
            fails.append(f"一覧に無い試験が流れた: {key}")
        if result == "Failed":
            fails.append(f"落ちた: {key}")
        elif result == "Skipped":
            fails.append(f"スキップ: {key}")
        elif result == "Expected Failure":
            fails.append(f"期待された失敗: {key}")
        elif result != "Passed":
            fails.append(f"通っていない（{result or '空'}）: {key}")
        seen_required.add((bundle, suite, test))
        if secs is None:
            fails.append(f"時間が読めない: {key}")
            continue
        listed = f"{bundle}.{suite}/{test}"
        standard = unit if bundle == "IkesuAppTests" else ui
        if listed in slow_entries:
            limit = slow_entries[listed][0]
            if secs > limit:
                over.append(f"一覧の上限を超えた: {key} {secs:.3f}秒 > {limit:g}秒")
        elif secs > standard:
            over.append(f"一覧に無くて標準の上限を超えた: {key} {secs:.3f}秒 > {standard:g}秒")
    if over and not record_only:
        fails.extend(over)

    for listname, rows in required.items():
        for row in rows:
            if len(row) == 3:
                if row not in seen_required:
                    fails.append(f"欠けた試験: {'/'.join(row)}（{listname}）")
                else:
                    ok = [t for t in results if (t[0], t[1], t[2]) == row]
                    if not all(t[3] == "Passed" for t in ok):
                        fails.append(f"通っていない試験: {'/'.join(row)}（{listname}）")
            else:
                mine = [t for t in results if (t[0], t[1]) == row]
                if not mine:
                    fails.append(f"欠けたクラス: {'/'.join(row)}（{listname}）")
                elif not all(t[3] == "Passed" for t in mine):
                    fails.append(f"通っていない試験があるクラス: {'/'.join(row)}（{listname}）")
    return fails, over


def read_xcresult(path):
    proc = subprocess.run(
        ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", path],
        capture_output=True, text=True, check=False,
    )
    if proc.returncode != 0:
        raise SystemExit(f"失敗: xcresulttool が読めない: {proc.stderr.strip()}")
    return json.loads(proc.stdout)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bundle", required=True, help=".xcresult のフォルダ")
    ap.add_argument("--required", action="append", required=True, help="必須の一覧（何回でも）")
    ap.add_argument("--slow-lists", default=DEFAULT_SLOW, help="試験の時間の一覧のフォルダ")
    ap.add_argument("--record-only", action="store_true", help="時間の超過を出すだけにする（CI）")
    args = ap.parse_args(argv)

    required, errors = {}, []
    for path in args.required:
        rows, errs = load_required(path)
        required[path] = rows
        errors.extend(errs)
    slow_entries, slow_errors = durations.load_lists(args.slow_lists)
    results = tests_from_tree(read_xcresult(args.bundle))
    fails, over = analyze(results, required, slow_entries, args.record_only)
    print(f"試験 {len(results)} 件（通った {sum(1 for t in results if t[3] == 'Passed')}）・時間の超過 {len(over)} 件")
    for line in over:
        print(("記録: " if args.record_only else "超過: ") + line)
    for line in errors + slow_errors + fails:
        print("失敗: " + line, file=sys.stderr)
    return 1 if (fails or errors or slow_errors) else 0


if __name__ == "__main__":
    sys.exit(main())
