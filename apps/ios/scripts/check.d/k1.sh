# 段1: IkesuKit のビルドと試験（Go の相手と本物の中継が要る試験は除く）と、検査の道具の試験。
# k3 は、この中身に続けて最後の判定を行う（ビルドと道具の試験は共通の関数）。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"
require_unlocked_screen
LOG="$CHECK_IOS/.build/k1-test.log"
rm -f "$LOG"

kit_build
tool_tests
kit_test "$LOG" --skip InteropTests

python3 "$CHECK_SCRIPTS/durations.py" --lists "$CHECK_SCRIPTS/check.d/slow-tests.d" --limit 5 \
  --test-log "$LOG" $(duration_args)
