#!/usr/bin/env python3
"""E1 の UI テストの一覧を、同時に流す列に分ける（標準の Python だけ）。

使い方:
  split-tests.py --lanes N --slow-lists <フォルダ> --out-prefix <前置き> <一覧>

一覧（1行が `ターゲット/クラス/試験`）を、クラスごとに N 個へ分け、<前置き>-1.txt … <前置き>-N.txt に書く。
- 1つのクラスは分けない（同じクラスの試験を2つの列で同時に流すと、相手や端末の状態を取り合うため）。
- 重さは試験ごとに slow-tests.d の上限の秒（無ければ既定の秒）を足したもの。
- 重いクラスから、今いちばん軽い列へ入れる。同点は番号の小さい列。並びは毎回同じになる。
- 列の中の並びは、一覧の並びのまま。

一覧の読み方は check-xcresult.py の load_required と同じ（`#` の行と空行は読まない・形の違う行は失敗）。
次の時は失敗し、何も書かない（空の一覧を作らない）: 形の違う行、同じ試験の重複、クラスが N より少ない、slow-tests.d の形が違う。
"""

import argparse
import importlib.util
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import durations  # noqa: E402  （試験の時間の一覧の読み方を、check-xcresult.py と同じにする）


def _load_checker():
    # check-xcresult.py は名前に - を含むので、ファイルから読み込む（load_required を同じ決まりで使う）
    spec = importlib.util.spec_from_file_location("check_xcresult", os.path.join(HERE, "check-xcresult.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


check_xcresult = _load_checker()

DEFAULT_WEIGHT = 10.0   # slow-tests.d に無い試験の重さ（秒）


def split(rows, lanes, slow_entries):
    """rows は (ターゲット, クラス, 試験) の並び。返り値は (列ごとの行の並び, 列ごとの重さ, 失敗の文の一覧)。"""
    problems = []
    seen = set()
    for row in rows:
        if row in seen:
            problems.append(f"同じ試験が2回ある: {'/'.join(row)}")
        seen.add(row)

    classes = {}   # (ターゲット, クラス) -> [(一覧での番号, 行)]
    order = []     # クラスの初めて出た順
    for i, row in enumerate(rows):
        key = (row[0], row[1])
        if key not in classes:
            classes[key] = []
            order.append(key)
        classes[key].append((i, row))

    if len(order) < lanes:
        problems.append(f"クラスが {len(order)} 個しか無く、{lanes} 列に分けられない")
    if problems:
        return None, None, problems

    def weight(row):
        entry = slow_entries.get(f"{row[0]}.{row[1]}/{row[2]}")   # slow-tests.d の名前は「ターゲット.クラス/試験」
        return entry[0] if entry else DEFAULT_WEIGHT

    class_weight = {k: sum(weight(r) for _, r in classes[k]) for k in order}
    position = {k: n for n, k in enumerate(order)}
    ranked = sorted(order, key=lambda k: (-class_weight[k], position[k]))

    load = [0.0] * lanes
    members = [[] for _ in range(lanes)]
    for k in ranked:
        lane = min(range(lanes), key=lambda j: (load[j], j))   # 同点は番号の小さい列
        load[lane] += class_weight[k]
        members[lane].extend(i for i, _ in classes[k])

    lists = [[rows[i] for i in sorted(m)] for m in members]
    return lists, load, []


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--lanes", required=True, type=int, help="列の数（1以上）")
    ap.add_argument("--slow-lists", required=True, help="試験の時間の一覧のフォルダ（slow-tests.d）")
    ap.add_argument("--out-prefix", required=True, help="出す一覧の前置き（<前置き>-1.txt … に書く）")
    ap.add_argument("list", help="必須の一覧（ターゲット/クラス/試験）")
    args = ap.parse_args(argv)

    if args.lanes < 1:
        print("失敗: 列の数は1以上", file=sys.stderr)
        return 1

    try:
        rows, errors = check_xcresult.load_required(args.list)
    except OSError as e:
        print(f"失敗: 一覧を読めない: {e}", file=sys.stderr)
        return 1
    slow_entries, slow_errors = durations.load_lists(args.slow_lists)
    errors = errors + slow_errors
    if errors:
        for line in errors:
            print("失敗: " + line, file=sys.stderr)
        return 1

    lists, load, problems = split(rows, args.lanes, slow_entries)
    if problems:
        for line in problems:
            print("失敗: " + line, file=sys.stderr)
        return 1

    for n, members in enumerate(lists, 1):
        path = f"{args.out_prefix}-{n}.txt"
        with open(path, "w", encoding="utf-8") as f:
            f.write(f"# 列 {n}（split-tests.py が作る。手で直さない。重さ {load[n - 1]:g} 秒）\n")
            for row in members:
                f.write("/".join(row) + "\n")
        print(f"列 {n}: 試験 {len(members)} 件・重さ {load[n - 1]:g} 秒 -> {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
