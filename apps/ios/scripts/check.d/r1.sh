# 完了の確かめ R1（設計 9.4 の3）: 今の作業フォルダからプロジェクトを作り直し、配布ビルドの検査（1〜6）を流し、
# その検査の試験（違反を1つずつ入れた写し）と、カバレッジ B の合わせ方の試験を流す。どれかが失敗すれば失敗で終わる。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"
. "$CHECK_SCRIPTS/check.d/_project.sh"
cd "$CHECK_IOS"

regenerate_project

# 3つは、互いの結果を使わない（書く場所も別）。同時に流し、出力は終わってから順に出す
LOGS=.build/r1-logs
mkdir -p "$LOGS"
NAMES=(check-release test_check_release test_coverage_b)
PIDS=()
for n in "${NAMES[@]}"; do
  bash "$CHECK_SCRIPTS/$n.sh" > "$LOGS/$n.log" 2>&1 &
  PIDS+=("$!")
done
FAILED=""
for i in "${!NAMES[@]}"; do
  rc=0
  wait "${PIDS[$i]}" || rc=$?
  echo "-- ${NAMES[$i]}（終了 ${rc}）"
  cat "$LOGS/${NAMES[$i]}.log"
  if [ "$rc" -ne 0 ]; then FAILED="$FAILED ${NAMES[$i]}"; fi
done
if [ -n "$FAILED" ]; then
  echo "失敗:$FAILED" >&2
  exit 1
fi
