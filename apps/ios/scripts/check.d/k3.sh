# 段8から・CI: k1 の中身（ビルド・検査の道具の試験）に続けて、IkesuKit の試験とカバレッジの最後の判定
# （4モジュール全部、Placeholder なし、スキップ 0、Go の相手の試験を含む）。E2E の Go の道具のビルドと vet（g1）も流す。
# 試験は1回だけ流し、カバレッジ・時間・判定はその結果から読む。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"
require_unlocked_screen
KIT="$CHECK_IOS/IkesuKit"
LOG="$CHECK_IOS/.build/k3-test.log"
rm -f "$CHECK_IOS/.build"/k3-*
if [ "${IKESU_SKIP_GO_INTEROP:-}" = 1 ]; then
  echo "失敗: 最後の判定では IKESU_SKIP_GO_INTEROP=1 を使えない（Go の相手の試験を飛ばしたまま判定しない）" >&2
  exit 1
fi

kit_build
build_go_peer
bash "$CHECK_SCRIPTS/check.d/g1.sh"
tool_tests
clear_codecov
kit_test "$LOG" --enable-code-coverage
CODECOV="$CHECK_IOS/.build/k3-codecov.json"
export_codecov "$CODECOV"

# 判定は全部流し、どれか失敗したら最後に 1 で終わる（理由を全部ログに残すため、途中で止めない）。
judged=0
python3 "$CHECK_SCRIPTS/durations.py" --lists "$CHECK_SCRIPTS/check.d/slow-tests.d" --limit 5 \
  --test-log "$LOG" --strict $(duration_args) || judged=1
python3 "$CHECK_SCRIPTS/coverage.py" kit --json "$CODECOV" --sources "$KIT/Sources" \
  --test-log "$LOG" --min 90 --final || judged=1
python3 "$CHECK_SCRIPTS/coverage.py" lint-tests "$KIT/Tests" || judged=1
exit "$judged"
