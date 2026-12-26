#!/usr/bin/env bash
# カバレッジ B（設計 9.1）。端末ごとに UI テストの結果と単体試験の結果を1つに合わせ、さらに2台を合わせた
# 結果で coverage.py app の判定をする。iPhone だけ・iPad だけの数字も出す（判定には使わない）。
# check.d/e1-final.sh から呼ばれる。4つの結果（ui-iphone・app-iphone・ui-ipad・app-ipad の .xcresult）が
# どれか無ければ、無いものの名前を出して失敗する。
#
# 使い方: coverage-b.sh [結果の置き場（既定は .build）]
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
cd "$ROOT"

DIR="${1:-.build}"
missing=""
for n in ui-iphone app-iphone ui-ipad app-ipad; do
  [ -d "$DIR/$n.xcresult" ] || missing="$missing $n"
done
if [ -n "$missing" ]; then
  echo "失敗: 結果が足りない（$DIR/<名前>.xcresult）:$missing" >&2
  exit 1
fi

W="$DIR/coverage-b"
rm -rf "$W"
mkdir -p "$W"
for d in iphone ipad; do
  xcrun xcresulttool merge "$DIR/ui-$d.xcresult" "$DIR/app-$d.xcresult" --output-path "$W/$d.xcresult"
  xcrun xccov view --report --json "$W/$d.xcresult" > "$W/$d.json"
done
xcrun xcresulttool merge "$W/iphone.xcresult" "$W/ipad.xcresult" --output-path "$W/both.xcresult"
xcrun xccov view --report --json "$W/both.xcresult" > "$W/both.json"

python3 "$HERE/coverage.py" app --json "$W/both.json" --also "$W/iphone.json" "$W/ipad.json" \
  --sources "$ROOT/App" --exclusions "$ROOT/coverage-exclusions.txt" --min 90
