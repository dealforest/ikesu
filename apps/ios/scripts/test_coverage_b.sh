#!/usr/bin/env bash
# coverage-b.sh と coverage.py app の試験（小さい見本の入力）。
# 1) 結果が1つでも足りなければ、失敗して名前を出す。 2) xccov の実物（あれば）が coverage.py app で読める。
# 3) 見本の報告で、判定が正しく落ちる・通る（欠けたファイル、ディスクに無いファイル、同じファイルの2回）。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
cd "$ROOT"

TOP=.build/test-coverage-b
rm -rf "$TOP"
mkdir -p "$TOP/empty" "$TOP/app/Views"
SRC="$ROOT/$TOP/app"
PASSED=0
FAILED=0
ok() { PASSED=$((PASSED + 1)); echo "ok: $1"; }
ng() { FAILED=$((FAILED + 1)); echo "ng: $1 — $2"; }

# 1) 結果が足りない
rc=0
out="$(bash "$HERE/coverage-b.sh" "$TOP/empty" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && [[ "$out" == *"ui-iphone"* && "$out" == *"app-ipad"* ]]; then ok "結果が無い → 失敗し、名前を出す"
else ng "結果が無い" "終了 $rc: $out"; fi

# 判定の下限は設計 9.1 の 90 のまま（実物の数字が下限を越えないので、通る形では見られない）
if grep -qF -- '--min 90' "$HERE/coverage-b.sh"; then ok "判定の下限が 90（設計 9.1）"
else ng "判定の下限" "coverage-b.sh の --min 90 が無い"; fi

# 2) 見本の報告（小さい入力）
printf 'func a() {\n    let x = 1\n}\n' > "$SRC/Views/A.swift"
printf 'func b() {\n    let y = 2\n}\n' > "$SRC/Views/B.swift"
sample() { # 名前 報告の files（JSON の配列の中身）
  printf '{"targets":[{"name":"Ikesu.app","files":[%s]}]}\n' "$2" > "$TOP/$1.json"
}
A="{\"path\":\"$SRC/Views/A.swift\",\"executableLines\":2,\"coveredLines\":2}"
B="{\"path\":\"$SRC/Views/B.swift\",\"executableLines\":2,\"coveredLines\":2}"
sample full "$A,$B"
sample missing_b "$A"
sample not_on_disk "$A,$B,{\"path\":\"$SRC/Views/C.swift\",\"executableLines\":2,\"coveredLines\":2}"
sample duplicate "$A,$A,$B"
judge() { # 報告の名前 → 出力と終了の値
  rc=0
  out="$(python3 "$HERE/coverage.py" app --json "$TOP/$1.json" --sources "$SRC" --exclusions "$ROOT/coverage-exclusions.txt" --min 90 2>&1)" || rc=$?
}

judge full
if [ "$rc" -eq 0 ] && [[ "$out" == *"アプリ本体: 4/4"* ]]; then ok "見本: 全部そろっている → 通る"
else ng "見本: 全部そろっている" "終了 $rc: $out"; fi

judge missing_b
if [ "$rc" -ne 0 ] && [[ "$out" == *"報告に無いファイル"*"B.swift"* ]]; then ok "見本: 報告に無いファイル → 失敗"
else ng "見本: 報告に無いファイル" "終了 $rc: $out"; fi

judge not_on_disk
if [ "$rc" -ne 0 ] && [[ "$out" == *"ディスクに無いファイル"* ]]; then ok "見本: ディスクに無いファイル → 失敗"
else ng "見本: ディスクに無いファイル" "終了 $rc: $out"; fi

judge duplicate
if [ "$rc" -ne 0 ] && [[ "$out" == *"同じファイルが2回"* ]]; then ok "見本: 同じファイルが2回 → 失敗"
else ng "見本: 同じファイルが2回" "終了 $rc: $out"; fi

# 3) xccov の実物（あれば）。形が合うかを見る（判定の数字は見ない）
for r in .build/a1.xcresult .build/a1-ipad-13.xcresult; do
  if [ -d "$r" ]; then
    xcrun xccov view --report --json "$r" > "$TOP/real.json"
    rc=0
    out="$(python3 "$HERE/coverage.py" app --json "$TOP/real.json" --sources "$ROOT/App" --exclusions "$ROOT/coverage-exclusions.txt" 2>&1)" || rc=$?
    if [[ "$out" == *"アプリ本体:"* ]] && [[ "$out" != *"Traceback"* ]]; then ok "xccov の実物（${r}）が coverage.py app で読める"
    else ng "xccov の実物（${r}）" "読めない: $out"; fi
  fi
done

# 4) 実物の結果4つ（あれば）で coverage-b.sh を通す: 合わせた結果の判定と、端末ごとの参考の数字が出る。
# 4つは e1 が作る別々の結果（ui-iphone・app-iphone・ui-ipad・app-ipad）。同じ結果へのリンクは使わない。
if [ -d .build/ui-iphone.xcresult ] && [ -d .build/app-iphone.xcresult ] && [ -d .build/ui-ipad.xcresult ] && [ -d .build/app-ipad.xcresult ]; then
  REAL="$TOP/real"
  mkdir -p "$REAL"
  ln -sfn "$ROOT/.build/ui-iphone.xcresult" "$REAL/ui-iphone.xcresult"
  ln -sfn "$ROOT/.build/app-iphone.xcresult" "$REAL/app-iphone.xcresult"
  ln -sfn "$ROOT/.build/ui-ipad.xcresult" "$REAL/ui-ipad.xcresult"
  ln -sfn "$ROOT/.build/app-ipad.xcresult" "$REAL/app-ipad.xcresult"
  rc=0
  out="$(bash "$HERE/coverage-b.sh" "$REAL" 2>&1)" || rc=$?
  if [[ "$out" == *"アプリ本体:"* && "$out" == *"（参考、判定に使わない）"*"iphone.json"* && "$out" == *"ipad.json"* ]]; then
    ok "実物の4つを合わせて判定し、端末ごとの参考の数字が出る（終了 ${rc}）"
  else ng "実物の4つ" "終了 ${rc}: $out"; fi
else
  echo "注: 実物の4つの結果（.build の ui-iphone・app-iphone・ui-ipad・app-ipad）が無いので、4) は飛ばした"
fi

# 5) 見本の4つの入力（xcresult の代わりに、行ごとの通過を書いた見本）で coverage-b.sh を流す。
# xcrun は見本の置き換え（bin/xcrun）: xcresulttool merge は「行ごとに、どれかで通れば通る」で合わせ、
# xccov view は見本の行から報告を作る。端末ごとの数字と、合わせた後の数字・終了の値を比べる。
# 見本の入力: App/Views/A.swift と B.swift の、それぞれ 20 行（1〜20）。
# 片方の端末（ui か app）だけで通った行を持たせ、合わせて初めて 90% を超える・超えない例を置く。
FIXROOT="$ROOT/$TOP/root"
mkdir -p "$FIXROOT/scripts" "$FIXROOT/App/Views" "$TOP/bin"
cp "$HERE/coverage-b.sh" "$HERE/coverage.py" "$HERE/durations.py" "$FIXROOT/scripts/"
cp "$ROOT/coverage-exclusions.txt" "$FIXROOT/coverage-exclusions.txt"
printf 'struct A {}\n' > "$FIXROOT/App/Views/A.swift"
printf 'struct B {}\n' > "$FIXROOT/App/Views/B.swift"
cat > "$TOP/xcrun.py" <<'PYEOF'
import json, os, sys

args = sys.argv[1:]
if args[:2] == ['xcresulttool', 'merge']:
    rest = args[2:]
    out = rest[rest.index('--output-path') + 1]
    ins = [a for i, a in enumerate(rest) if a != '--output-path' and (i == 0 or rest[i - 1] != '--output-path')]
    if os.path.exists(out):
        sys.exit('見本: 出力が既にある ' + out)
    merged = {}
    for d in ins:
        with open(os.path.join(d, 'lines.json'), encoding='utf-8') as f:
            for path, lines in json.load(f).items():
                m = merged.setdefault(path, {})
                for ln, cnt in lines.items():
                    m[ln] = max(m.get(ln, 0), cnt)
    os.makedirs(out)
    with open(os.path.join(out, 'lines.json'), 'w', encoding='utf-8') as f:
        json.dump(merged, f)
elif args[:2] == ['xccov', 'view']:
    with open(os.path.join(args[-1], 'lines.json'), encoding='utf-8') as f:
        data = json.load(f)
    files = [{'path': p, 'executableLines': len(l), 'coveredLines': sum(1 for c in l.values() if c > 0)}
             for p, l in sorted(data.items())]
    print(json.dumps({'targets': [{'name': 'Ikesu.app', 'files': files}]}))
else:
    sys.exit('見本: 知らない呼び出し ' + ' '.join(args))
PYEOF
cat > "$TOP/mk.py" <<'PYEOF'
import json, os, sys

out, root, spec = sys.argv[1], sys.argv[2], sys.argv[3]
covered = {}
for part in spec.split():
    name, rng = part.split(':')
    a, b = (int(x) for x in rng.split('-'))
    covered.setdefault(name, set()).update(range(a, b + 1))
os.makedirs(out)
data = {}
for name in ('A', 'B'):
    data[os.path.join(root, 'App', 'Views', name + '.swift')] = {
        str(i): (1 if i in covered.get(name, set()) else 0) for i in range(1, 21)}
with open(os.path.join(out, 'lines.json'), 'w', encoding='utf-8') as f:
    json.dump(data, f)
PYEOF
printf '#!/usr/bin/env bash\nexec python3 -I "%s/%s/xcrun.py" "$@"\n' "$ROOT" "$TOP" > "$TOP/bin/xcrun"
chmod +x "$TOP/bin/xcrun"

# 見本の4つの入力を作って流す。引数: 名前 ui-iphone app-iphone ui-ipad app-ipad（通った行の並び。空も可）
# 結果は rc と out に入る（coverage-b.sh の終了の値と出力）。
terminals() {
  local dir="$TOP/case/$1"
  rm -rf "$dir"; mkdir -p "$dir"
  python3 -I "$TOP/mk.py" "$dir/ui-iphone.xcresult" "$FIXROOT" "$2"
  python3 -I "$TOP/mk.py" "$dir/app-iphone.xcresult" "$FIXROOT" "$3"
  python3 -I "$TOP/mk.py" "$dir/ui-ipad.xcresult" "$FIXROOT" "$4"
  python3 -I "$TOP/mk.py" "$dir/app-ipad.xcresult" "$FIXROOT" "$5"
  rc=0
  out="$(PATH="$ROOT/$TOP/bin:$PATH" bash "$FIXROOT/scripts/coverage-b.sh" "$ROOT/$dir" 2>&1)" || rc=$?
}
# 期待: 合わせた判定の行（アプリ本体: 通過/計測）と、端末ごとの参考の行（終了の値も見る）
expect_terms() { # 名前 期待の終了（0 か 非 0）期待の文…
  local name="$1" want="$2" s
  shift 2
  for s in "$@"; do
    if [[ "$out" != *"${s}"* ]]; then ng "$name" "出力に「${s}」が無い（終了 ${rc}）: ${out}"; return 0; fi
  done
  if [ "$want" = 0 ] && [ "$rc" -ne 0 ]; then ng "$name" "通るはずが終了 ${rc}: $out"; return 0; fi
  if [ "$want" != 0 ] && [ "$rc" -eq 0 ]; then ng "$name" "失敗するはずが通った: $out"; return 0; fi
  ok "${name}（終了 ${rc}）"
}

# S1: 片方だけでは届かない。iPhone は 28/40（70%）、iPad は 9/40（22.5%）。合わせると 37/40 = 92.5% で通る
terminals merge_passes "A:1-10" "A:11-20 B:1-8" "B:9-12" "B:13-17"
expect_terms "合わせて初めて90%を超える例は通り、端末ごとの数字が出る" 0 \
  "アプリ本体: 37/40 行 = 92.50%" "iphone.json: 28/40 行 = 70.00%" "ipad.json: 9/40 行 = 22.50%"
# S2: 合わせても超えない。35/40 = 87.5% は失敗（終了の値は 0 ではない）
terminals merge_below "A:1-10" "A:11-20 B:1-8" "B:9-15" ""
expect_terms "合わせても90%を超えない例は失敗する" 1 "アプリ本体: 35/40 行 = 87.50%" "87.50% < 90"
# S3: ちょうど下限。36/40 = 90.00% は通る（下限は 90 以上）。4つの入力のどれを落としても、下限を割る
terminals merge_exact "A:1-10" "A:11-20 B:1-8" "B:9-15" "B:16-16"
expect_terms "ちょうど90%は通る" 0 "アプリ本体: 36/40 行 = 90.00%"
# S4: iPhone は ui と app を合わせて初めて届く例（iPad の入力は空）
terminals iphone_only_passes "A:1-10 A:11-20" "B:1-18" "" ""
expect_terms "iPhone の ui と app を合わせて届く例は通り、iPad の数字は 0 になる" 0 "アプリ本体: 38/40 行 = 95.00%" "ipad.json: 0/40 行 = 0.00%"

echo "試験: ok $PASSED 件・ng $FAILED 件"
if [ "$FAILED" -gt 0 ]; then exit 1; fi
