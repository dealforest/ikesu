#!/usr/bin/env python3
"""試験の時間と結果の読み取り（設計 9章「試験の時間」）。

- read_swift_log / read_go_json: 試験の標準出力を読み、落ちた・飛ばした・0 件・終わっていない、
  を見分ける。coverage.py も、この関数を読み込んで使う（同じ読み方を2か所に書かない）。
- main: scripts/check.d/slow-tests.d/*.txt の一覧と、試験ごとの時間を比べる。
  一覧に無くて標準の上限（--limit）を超えた、一覧の上限を超えた、一覧の形が違う、は失敗。
  --record-only は時間の超過だけを出して 0 で終わる（一覧の形・落ちた・終わっていない は失敗）。
  --strict は、実行した試験が 0 件、またはスキップが 1 件以上なら失敗（--record-only でも失敗）。
"""

import argparse
import glob
import json
import os
import re
import sys

# swift test（XCTest, macOS）の形:
#   Test Case '-[IkesuProtocolTests.B64Tests testEncode]' started.
#   Test Case '-[IkesuProtocolTests.B64Tests testEncode]' passed (0.002 seconds).
#   \t Executed 2 tests, with 0 failures (0 unexpected) in 0.002 (0.003) seconds
TEST_LINE = re.compile(
    r"^\s*Test Case '-\[(\S+) ([^\]\s]+)\]' (started\.|passed|failed|skipped)"
)
SECONDS = re.compile(r"\((\d+(?:\.\d+)?) seconds\)")
EXECUTED = re.compile(r"^\s*Executed \d+ tests?, ")
NO_MATCHING = "No matching test cases were run"


def _result(durations, failed, skipped, ran, unfinished, problems):
    return {
        "durations": durations,
        "failed": failed,
        "skipped": skipped,
        "ran": ran,
        "unfinished": unfinished,
        "problems": problems,
    }


def read_swift_log(text):
    """swift test の標準出力を読む。名前は「モジュール.クラス/試験」の形。"""
    durations = {}
    failed = []
    skipped = []
    starts = []
    ends = []
    last_test_line = -1
    last_executed = -1
    lines = text.splitlines()
    for i, line in enumerate(lines):
        if EXECUTED.match(line):
            last_executed = i
            continue
        m = TEST_LINE.match(line)
        if not m:
            continue
        last_test_line = i
        cls, method, state = m.group(1), m.group(2), m.group(3)
        name = f"{cls}/{method}"
        if state == "started.":
            starts.append(name)
            continue
        ends.append(name)
        sec = SECONDS.search(line)
        if sec:
            durations[name] = float(sec.group(1))
        if state == "failed":
            failed.append(name)
        elif state == "skipped":
            skipped.append(name)
    problems = []
    unfinished = False
    # 試験が1つも無い（--skip で全部外れた、を含む）時は、Executed の行の代わりにこの警告が出る。
    no_tests = NO_MATCHING in text and not starts and not ends
    if no_tests:
        pass
    elif last_executed < 0:
        unfinished = True
        problems.append("終わりの行（Executed）が無い")
    elif last_test_line > last_executed:
        unfinished = True
        problems.append("最後の Test Case の行より後ろに、終わりの行が無い")
    if sorted(starts) != sorted(ends):
        unfinished = True
        problems.append("始まりの行と終わりの行の数が合わない")
    return _result(durations, failed, skipped, len(ends), unfinished, problems)


def read_go_json(text):
    """go test -json の出力を読む。名前は Test の名前。"""
    durations = {}
    failed = []
    skipped = []
    ran = 0
    package_done = False
    for raw in text.splitlines():
        raw = raw.strip()
        if not raw:
            continue
        try:
            ev = json.loads(raw)
        except json.JSONDecodeError:
            continue
        action = ev.get("Action")
        test = ev.get("Test")
        if test is None:
            if action in ("pass", "fail"):
                package_done = True
            if action == "fail":   # 個別の試験は全部 pass でも、パッケージが落ちたら失敗（テストの無い行の fail）
                failed.append(f"パッケージ {ev.get('Package', '?')}")
            continue
        if action not in ("pass", "fail", "skip"):
            continue
        ran += 1
        durations[test] = float(ev.get("Elapsed", 0))
        if action == "fail":
            failed.append(test)
        elif action == "skip":
            skipped.append(test)
    problems = []
    unfinished = not package_done
    if unfinished:
        problems.append("パッケージの終わりの行が無い")
    return _result(durations, failed, skipped, ran, unfinished, problems)


def load_lists(folder):
    """一覧を読む。返り値は (名前 -> (上限秒, ファイル名)) と、形の間違いの一覧。"""
    entries = {}
    errors = []
    if not os.path.isdir(folder):
        return entries, [f"一覧のフォルダが無い: {folder}"]
    for path in sorted(glob.glob(os.path.join(folder, "*.txt"))):
        base = os.path.basename(path)
        with open(path, encoding="utf-8") as f:
            for n, raw in enumerate(f, 1):
                line = raw.rstrip("\n")
                if not line.strip() or line.lstrip().startswith("#"):
                    continue
                parts = line.split("\t")
                where = f"{base}:{n}"
                if len(parts) != 3:
                    errors.append(f"{where}: 名前・上限の秒・理由の3つを TAB で区切る")
                    continue
                name, limit_text, reason = parts[0].strip(), parts[1].strip(), parts[2].strip()
                if not name:
                    errors.append(f"{where}: 試験の名前が空")
                    continue
                try:
                    limit = float(limit_text)
                except ValueError:
                    limit = 0.0
                if limit <= 0:
                    errors.append(f"{where}: 上限の秒が正の数ではない: {limit_text!r}")
                    continue
                if not reason:
                    errors.append(f"{where}: 理由が空")
                    continue
                if name in entries:
                    errors.append(f"{where}: 同じ試験が {entries[name][1]} にもある: {name}")
                    continue
                entries[name] = (limit, base)
    return entries, errors


def check(lists_dir, limit, result, record_only, strict):
    """返り値は (失敗の一覧, 超えた試験の一覧)。"""
    entries, errors = load_lists(lists_dir)
    fails = list(errors)
    over = []
    for name, sec in sorted(result["durations"].items()):
        if name in entries:
            list_limit = entries[name][0]
            if sec > list_limit:
                over.append(f"一覧の上限を超えた: {name} {sec:.3f}秒 > {list_limit:g}秒")
        elif sec > limit:
            over.append(f"一覧に無くて標準の上限を超えた: {name} {sec:.3f}秒 > {limit:g}秒")
    if over and not record_only:
        fails.extend(over)
    for name in result["failed"]:
        fails.append(f"落ちた: {name}")
    for p in result["problems"]:
        fails.append(f"終わっていない: {p}")
    if strict:
        if result["ran"] == 0:
            fails.append("実行した試験が 0 件")
        for name in result["skipped"]:
            fails.append(f"スキップ: {name}")
    return fails, over


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--lists", required=True, help="一覧のフォルダ（slow-tests.d）")
    ap.add_argument("--limit", required=True, type=float, help="標準の上限（秒）")
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--test-log", help="swift test の標準出力のファイル")
    src.add_argument("--gojson", help="go test -json の出力のファイル")
    ap.add_argument("--record-only", action="store_true", help="時間の超過を出すだけで 0 で終わる")
    ap.add_argument("--strict", action="store_true", help="0 件・スキップがあれば失敗")
    args = ap.parse_args(argv)

    path = args.test_log or args.gojson
    with open(path, encoding="utf-8", errors="replace") as f:
        text = f.read()
    result = read_swift_log(text) if args.test_log else read_go_json(text)

    fails, over = check(args.lists, args.limit, result, args.record_only, args.strict)
    print(f"試験 {result['ran']} 件・スキップ {len(result['skipped'])} 件・落ちた {len(result['failed'])} 件"
          f"・時間を測った {len(result['durations'])} 件")
    for line in over:
        print(("記録: " if args.record_only else "超過: ") + line)
    for line in fails:
        print("失敗: " + line, file=sys.stderr)
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
