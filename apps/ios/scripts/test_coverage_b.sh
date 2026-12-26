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

# 4) 実物の結果4つ（あれば）で coverage-b.sh を通す: 合わせた結果の判定と、端末ごとの参考の数字が出る
if [ -d .build/a1.xcresult ] && [ -d .build/a1-ipad-13.xcresult ] && [ -d .build/a1-ipad-mini.xcresult ]; then
  REAL="$TOP/real"
  mkdir -p "$REAL"
  ln -sfn "$ROOT/.build/a1.xcresult" "$REAL/ui-iphone.xcresult"
  ln -sfn "$ROOT/.build/a1.xcresult" "$REAL/app-iphone.xcresult"
  ln -sfn "$ROOT/.build/a1-ipad-13.xcresult" "$REAL/ui-ipad.xcresult"
  ln -sfn "$ROOT/.build/a1-ipad-mini.xcresult" "$REAL/app-ipad.xcresult"
  rc=0
  out="$(bash "$HERE/coverage-b.sh" "$REAL" 2>&1)" || rc=$?
  if [[ "$out" == *"アプリ本体:"* && "$out" == *"（参考、判定に使わない）"*"iphone.json"* && "$out" == *"ipad.json"* ]]; then
    ok "実物の4つを合わせて判定し、端末ごとの参考の数字が出る（終了 ${rc}）"
  else ng "実物の4つ" "終了 ${rc}: $out"; fi
else
  echo "注: 実物の結果が無いので、4) は飛ばした（.build に a1・a1-ipad の結果が要る）"
fi

echo "試験: ok $PASSED 件・ng $FAILED 件"
if [ "$FAILED" -gt 0 ]; then exit 1; fi
