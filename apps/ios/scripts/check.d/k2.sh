# 段2〜7: IkesuKit の試験とカバレッジ（判定するモジュールを絞る。途中の段用）。
# 使い方: check.sh k2 <モジュール,…>
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"
require_unlocked_screen
MODS="${1:-}"
[ -n "$MODS" ] || { echo "使い方: check.sh k2 <モジュール,…>" >&2; exit 2; }
KIT="$CHECK_IOS/IkesuKit"
LOG="$CHECK_IOS/.build/k2-test.log"
rm -f "$CHECK_IOS/.build"/k2-*
clear_codecov

build_go_peer
swift test --package-path "$KIT" --enable-code-coverage --skip IkesuLinkProbeTests 2>&1 | tee "$LOG"
CODECOV="$CHECK_IOS/.build/k2-codecov.json"
export_codecov "$CODECOV"

python3 "$CHECK_SCRIPTS/durations.py" --lists "$CHECK_SCRIPTS/check.d/slow-tests.d" --limit 5 \
  --test-log "$LOG" $(duration_args)
python3 "$CHECK_SCRIPTS/coverage.py" kit --json "$CODECOV" --sources "$KIT/Sources" \
  --test-log "$LOG" --min 90 --modules "$MODS"
python3 "$CHECK_SCRIPTS/coverage.py" lint-tests "$KIT/Tests"
