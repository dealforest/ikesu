#!/usr/bin/env python3
"""カバレッジの判定（設計 9.1）。Python 3 の標準ライブラリだけを使う。

サブコマンド:
  kit        IkesuKit の4モジュールの行カバレッジ（分母はディスクの .swift から作る）
  app        アプリ本体（App/ の下）の行カバレッジ（xccov の JSON）
  app-merge  端末ごとの行の結果を、1つの結果に合わせる
  lint-tests 試験の関数に、比べる文（XCTAssert・XCTUnwrap・XCTFail）が無いものを見つける
"""

import argparse
import glob
import json
import os
import re
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPT_DIR)

import durations  # noqa: E402  swift test の結果を読む関数は durations.py の1つだけ

MODULES = ["IkesuProtocol", "IkesuCore", "IkesuLink", "IkesuFeatures"]
PLACEHOLDER = "Placeholder.swift"

# アプリ本体から除いてよいファイル（設計 9.1 の表。パスと理由の文を、1文字も変えない）
APP_FIXED_EXCLUSIONS = [
    ("Adapters/SecureEnclaveOperateKey.swift", ".biometryCurrentSet 付きの鍵はシミュレータで作れない（1章）"),
    ("Adapters/DataScannerAdapter.swift", "シミュレータにカメラが無い"),
    ("Adapters/CameraPicker.swift", "シミュレータにカメラが無い"),
    ("Adapters/SFSpeechAdapter.swift", "シミュレータは端末内の認識に対応しない（1章）"),
]


# ---------------------------------------------------------------- ソースの読み方

STRING_OPEN = re.compile(r'#*"')


def _blank(chunk):
    """改行は残し、それ以外を空白にする（行の番号を保つ）。"""
    return "".join("\n" if c == "\n" else " " for c in chunk)


def _block_comment_end(text, i):
    """text[i:] は /* で始まる。Swift のブロックコメントは入れ子になる。終わりの次の位置。"""
    depth = 0
    j = i
    while j < len(text):
        if text.startswith("/*", j):
            depth += 1
            j += 2
        elif text.startswith("*/", j):
            depth -= 1
            j += 2
            if depth == 0:
                return j
        else:
            j += 1
    return len(text)


def _string_end(text, i):
    """text[i:] は文字列の始まり（#* の後に "）。文字列の終わりの次の位置を返す。
    # の数が h の文字列では、エスケープは「バックスラッシュと h 個の #」で始まり、
    その後に ( が続けば補間（中はコードとして読む）。"""
    m = STRING_OPEN.match(text, i)
    h = m.end() - i - 1
    quote = m.end() - 1
    multi = text.startswith('"""', quote)
    j = quote + (3 if multi else 1)
    end_mark = ('"""' if multi else '"') + "#" * h
    esc = "\\" + "#" * h
    while j < len(text):
        if text.startswith(esc, j):
            k = j + len(esc)
            if text.startswith("(", k):
                j = _scan(text, k + 1, True)[1]  # 補間の中は、コードとして読む
            else:
                j = k + 1  # エスケープされた1文字を飛ばす
            continue
        if text.startswith(end_mark, j):
            return j + len(end_mark)
        if not multi and text[j] == "\n":
            return j  # 閉じられていない（行の終わりで止める）
        j += 1
    return len(text)


def _scan(text, i, in_interp):
    """i からコードを読み、コメントと文字列の中身を消す。補間の中（in_interp）では、
    対応する ) で止まる。返り値は (消した後の文字列, 止まった次の位置)。"""
    out = []
    depth = 0
    n = len(text)
    while i < n:
        c = text[i]
        if in_interp:
            if c == "(":
                depth += 1
            elif c == ")":
                if depth == 0:
                    return "".join(out), i + 1
                depth -= 1
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
            continue
        if text.startswith("/*", i):
            j = _block_comment_end(text, i)
            out.append(_blank(text[i:j]))
            i = j
            continue
        if c in '#"' and STRING_OPEN.match(text, i):
            j = _string_end(text, i)
            out.append('""' + "\n" * text.count("\n", i, j))
            i = j
            continue
        out.append(c)
        i += 1
    return "".join(out), i


def strip_code(text):
    """コメントと文字列の中身を消す（数え方と、試験の関数を見つけるため）。改行は残す。
    文字列は "" に置き換える。文字列の中の // や /* や { は、コードとして読まない。"""
    return _scan(text, 0, False)[0]


PROTOCOL_HEAD = re.compile(
    r"^\s*(?:@\w+(?:\([^)\n]*\))?\s+)*(?:(?:public|internal|private|fileprivate|package)\s+)?protocol\s+\w+[^{\n]*\{", re.M
)


def match_brace(text, open_index):
    """text[open_index] は '{'。対応する '}' の位置を返す（無ければ -1）。"""
    depth = 0
    for i in range(open_index, len(text)):
        c = text[i]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return i
    return -1


def blank_protocol_bodies(text):
    """protocol の波かっこの中を空白にする（要求には実行できる行が無い）。"""
    out = text
    pos = 0
    while True:
        m = PROTOCOL_HEAD.search(out, pos)
        if not m:
            return out
        open_index = m.end() - 1
        close = match_brace(out, open_index)
        if close < 0:
            return out
        body = out[open_index + 1:close]
        blanked = re.sub(r"[^\n]", " ", body)
        out = out[:open_index + 1] + blanked + out[close:]
        pos = close


MEASURABLE = re.compile(r"\bfunc\b|\binit\b|\{\s*get\b|\bvar\b[^\n=]*\{|(?<![=!<>])=(?!=)")


def is_measurable(text):
    """実行できる行（関数・初期化・計算つきのプロパティ・代入）があるか。"""
    return MEASURABLE.search(blank_protocol_bodies(strip_code(text))) is not None


def swift_files_under(root, skip_prefixes=()):
    out = []
    for dirpath, _dirnames, filenames in os.walk(root):
        for name in filenames:
            if not name.endswith(".swift"):
                continue
            rel = os.path.relpath(os.path.join(dirpath, name), root)
            if any(rel == p or rel.startswith(p.rstrip("/") + "/") for p in skip_prefixes):
                continue
            out.append(rel)
    return sorted(out)


def read_text(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def load_json(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def pct(covered, count):
    return covered / count * 100.0


# ---------------------------------------------------------------- kit

def check_test_log(log_path, final, fails):
    result = durations.read_swift_log(read_text(log_path))
    for name in result["failed"]:
        fails.append(f"落ちた試験: {name}")
    for problem in result["problems"]:
        fails.append(f"試験の結果が終わっていない: {problem}")
    if final:
        for name in result["skipped"]:
            fails.append(f"スキップされた試験（最後の判定では不可）: {name}")
        if result["ran"] == 0:
            fails.append("実行した試験が 0 件（最後の判定では不可）")
    return result


def kit_check(json_path, sources, log_path, min_pct, modules, final):
    fails = []
    report = {}  # モジュール -> {相対パス: (行数, 通った行数)}
    data = load_json(json_path)
    files = data["data"][0]["files"]
    for entry in files:
        filename = entry["filename"]
        for m in MODULES:
            marker = f"/Sources/{m}/"
            if marker in filename:
                rel = filename.split(marker, 1)[1]
                break
        else:
            continue
        if os.path.basename(rel) == PLACEHOLDER:
            continue
        bucket = report.setdefault(m, {})
        if rel in bucket:
            fails.append(f"報告に同じファイルが2回ある: {m}/{rel}")
            continue
        lines = entry["summary"]["lines"]
        bucket[rel] = (int(lines["count"]), int(lines["covered"]))

    if final:
        for placeholder in glob.glob(os.path.join(sources, "*", PLACEHOLDER)):
            fails.append(f"Placeholder.swift が残っている: {os.path.relpath(placeholder, sources)}")

    rows = []
    for m in MODULES:
        mdir = os.path.join(sources, m)
        if not os.path.isdir(mdir):
            fails.append(f"モジュールのフォルダが無い: {m}")
            continue
        disk = swift_files_under(mdir)
        disk = [r for r in disk if os.path.basename(r) != PLACEHOLDER]
        bucket = report.get(m, {})
        no_lines = []
        for rel in disk:
            if rel in bucket:
                continue
            if is_measurable(read_text(os.path.join(mdir, rel))):
                fails.append(f"報告に無いファイル（実行できる行がある）: {m}/{rel}")
            else:
                no_lines.append(rel)
        for rel in bucket:
            if rel not in disk:
                fails.append(f"報告にあるがディスクに無いファイル: {m}/{rel}")
        count = sum(c for c, _ in bucket.values())
        covered = sum(v for _, v in bucket.values())
        rows.append((m, count, covered, bucket, no_lines))

    judged = MODULES if modules is None else modules
    for m, count, covered, bucket, no_lines in rows:
        if m not in judged:
            continue
        if count == 0:
            print(f"{m}: 行なし（計測できる行が 0）")
            if final:
                fails.append(f"{m}: 行が 0（最後の判定では不可）")
            continue
        p = pct(covered, count)
        verdict = "OK" if p >= min_pct else "未満"
        print(f"{m}: {covered}/{count} 行 = {p:.2f}% [{verdict}]")
        if p < min_pct:
            fails.append(f"{m}: {p:.2f}% < {min_pct:g}%")
        for rel, (c, v) in sorted(bucket.items()):
            if c and pct(v, c) < 70:
                print(f"  70%未満: {m}/{rel} {v}/{c}")
        if no_lines:
            print(f"  行なし（宣言だけ）: {', '.join(no_lines)}")

    check_test_log(log_path, final, fails)
    return fails


def cmd_kit(args):
    modules = None
    if args.modules:
        modules = [m.strip() for m in args.modules.split(",") if m.strip()]
        unknown = [m for m in modules if m not in MODULES]
        if unknown:
            print(f"失敗: 知らないモジュール: {', '.join(unknown)}", file=sys.stderr)
            return 1
    fails = kit_check(args.json, args.sources, args.test_log, args.min, modules, args.final)
    return report_fails(fails)


# ---------------------------------------------------------------- app

def load_report_files(json_path):
    """xccov の JSON（またはその形の結果）から、ターゲット Ikesu.app のファイルを取る。"""
    data = load_json(json_path)
    targets = data if isinstance(data, list) else data.get("targets", [])
    for t in targets:
        if t.get("name") == "Ikesu.app":
            return t.get("files", [])
    raise SystemExit("失敗: 報告に Ikesu.app のターゲットが無い")


def read_exclusions(path):
    pairs = []
    with open(path, encoding="utf-8") as f:
        for raw in f:
            line = raw.rstrip("\n")
            if not line.strip():
                continue
            parts = line.split("\t")
            if len(parts) != 2:
                pairs.append(("<形が違う>", line))
            else:
                pairs.append((parts[0], parts[1]))
    return pairs


def app_check(json_path, sources, exclusions_path, min_pct, max_excluded, also):
    fails = []
    fixed = dict(APP_FIXED_EXCLUSIONS)
    fixed_paths = set(fixed)

    if sorted(read_exclusions(exclusions_path)) != sorted(APP_FIXED_EXCLUSIONS):
        fails.append("除外の一覧が、スクリプトの固定の4つと違う（パスか理由の文）")

    def per_file(files):
        out = {}
        for f in files:
            path = f["path"]
            if not path.startswith(sources + os.sep):
                continue
            rel = os.path.relpath(path, sources)
            if rel.startswith("TestHooks" + os.sep):
                continue
            if rel in out:
                fails.append(f"報告に同じファイルが2回ある: {rel}")
                continue
            out[rel] = (int(f["executableLines"]), int(f["coveredLines"]))
        return out

    report = per_file(load_report_files(json_path))
    for rel in report:
        if not os.path.isfile(os.path.join(sources, rel)):
            fails.append(f"報告にあるがディスクに無いファイル: {rel}")
    disk = swift_files_under(sources, skip_prefixes=("TestHooks",))
    no_lines = []
    for rel in disk:
        if rel in report or rel in fixed_paths:
            continue
        if is_measurable(read_text(os.path.join(sources, rel))):
            fails.append(f"報告に無いファイル（実行できる行がある）: {rel}")
        else:
            no_lines.append(rel)

    total = sum(n for n, _ in report.values())
    excluded = sum(report[r][0] for r in report if r in fixed_paths)
    rest_exec = total - excluded
    rest_cov = sum(report[r][1] for r in report if r not in fixed_paths)
    if total == 0 or rest_exec == 0:
        fails.append("計測できる行が 0")
    else:
        ex_pct = pct(excluded, total)
        print(f"除いた行: {excluded}/{total} = {ex_pct:.2f}%（上限 {max_excluded:g}%）")
        if ex_pct > max_excluded:
            fails.append(f"除いた行が多すぎる: {ex_pct:.2f}% > {max_excluded:g}%")
        p = pct(rest_cov, rest_exec)
        print(f"アプリ本体: {rest_cov}/{rest_exec} 行 = {p:.2f}%")
        if p < min_pct:
            fails.append(f"アプリ本体: {p:.2f}% < {min_pct:g}%")
        for rel, (n, c) in sorted(report.items()):
            if rel not in fixed_paths and n and pct(c, n) < 70:
                print(f"  70%未満: {rel} {c}/{n}")
    if no_lines:
        print(f"行なし（宣言だけ）: {', '.join(no_lines)}")

    for extra in also:
        other = per_file(load_report_files(extra))
        o_total = sum(n for n, _ in other.values())
        o_fixed = sum(other[r][0] for r in other if r in fixed_paths)
        o_rest = o_total - o_fixed
        o_cov = sum(other[r][1] for r in other if r not in fixed_paths)
        if o_rest:
            print(f"（参考、判定に使わない）{extra}: {o_cov}/{o_rest} 行 = {pct(o_cov, o_rest):.2f}%")
    return fails


def cmd_app(args):
    fails = app_check(args.json, args.sources, args.exclusions, args.min, args.max_excluded, args.also or [])
    return report_fails(fails)


def cmd_app_merge(args):
    per_path = {}  # パス -> (行の集合, 通った行の集合)
    for path in args.lines:
        data = load_json(path)
        for p, lines in data.items():
            execs, covs = per_path.setdefault(p, (set(), set()))
            for line_no, count in lines.items():
                execs.add(str(line_no))
                if int(count) > 0:
                    covs.add(str(line_no))
    files = [{"path": p, "executableLines": len(e), "coveredLines": len(c)}
             for p, (e, c) in sorted(per_path.items())]
    with open(args.out, "w", encoding="utf-8") as f:
        json.dump([{"name": "Ikesu.app", "files": files}], f, ensure_ascii=False, indent=1)
    print(f"合わせた: {len(files)} ファイル -> {args.out}")
    return 0


# ---------------------------------------------------------------- lint-tests

TEST_FUNC = re.compile(r"\bfunc\s+(test\w*)\s*\(")
COMPARISON = re.compile(r"XCTAssert\w*|XCTUnwrap|XCTFail")


def cmd_lint_tests(args):
    fails = []
    files = []
    for dirpath, _d, names in os.walk(args.folder):
        for n in names:
            if n.endswith(".swift"):
                files.append(os.path.join(dirpath, n))
    for path in sorted(files):
        text = strip_code(read_text(path))
        for m in TEST_FUNC.finditer(text):
            open_index = text.find("{", m.end())
            close = match_brace(text, open_index) if open_index >= 0 else -1
            if close < 0:
                fails.append(f"{os.path.relpath(path, args.folder)}: {m.group(1)} の本体が読めない")
                continue
            body = text[open_index + 1:close]
            if not body.strip():
                fails.append(f"{os.path.relpath(path, args.folder)}: {m.group(1)} の本体が空")
            elif not COMPARISON.search(body):
                fails.append(f"{os.path.relpath(path, args.folder)}: {m.group(1)} に比べる文が無い")
    return report_fails(fails)


# ---------------------------------------------------------------- 共通

def report_fails(fails):
    for f in fails:
        print(f"失敗: {f}", file=sys.stderr)
    return 1 if fails else 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    k = sub.add_parser("kit")
    k.add_argument("--json", required=True)
    k.add_argument("--sources", required=True)
    k.add_argument("--test-log", required=True)
    k.add_argument("--min", type=float, default=90.0)
    group = k.add_mutually_exclusive_group()
    group.add_argument("--modules")
    group.add_argument("--final", action="store_true")
    k.set_defaults(fn=cmd_kit)

    a = sub.add_parser("app")
    a.add_argument("--json", required=True)
    a.add_argument("--also", nargs="*")
    a.add_argument("--sources", required=True)
    a.add_argument("--exclusions", required=True)
    a.add_argument("--min", type=float, default=90.0)
    a.add_argument("--max-excluded", type=float, default=10.0)
    a.set_defaults(fn=cmd_app)

    m = sub.add_parser("app-merge")
    m.add_argument("--lines", nargs="+", required=True)
    m.add_argument("--out", required=True)
    m.set_defaults(fn=cmd_app_merge)

    lt = sub.add_parser("lint-tests")
    lt.add_argument("folder")
    lt.set_defaults(fn=cmd_lint_tests)

    args = ap.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
