#!/usr/bin/env bash
# P1: 相手を立て、Go の相手（本物の中継）に対する IkesuKit の試験（IkesuLinkProbeTests）を流す（設計 7.6・9.2）。
# 中継の応答（403 の読み方など）を見る。飛ばされたまま合格にしない（--strict）。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"

RUN="$CHECK_IOS/e2e/run.sh"
LOG="$CHECK_IOS/.build/p1-test.log"
mkdir -p "$CHECK_IOS/.build"
T=""
cleanup() {
  if [ -n "$T" ]; then
    IKESU_E2E_DIR="$T" env -u BASH_ENV -u ENV "$RUN" --stop || true
  fi
}
trap cleanup EXIT
T="$(env -u BASH_ENV -u ENV "$RUN" --env-only)"

rc=0
IKESU_IOS_E2E_ENV="$T/env.json" swift test --package-path "$CHECK_IOS/IkesuKit" \
  --filter IkesuLinkProbeTests --no-parallel 2>&1 | tee "$LOG" || rc=$?
[ "$rc" -eq 0 ] || { echo "P1: 試験が失敗（終了 $rc）" >&2; exit "$rc"; }

python3 "$CHECK_SCRIPTS/durations.py" --lists "$CHECK_SCRIPTS/check.d/slow-tests.d" --limit 5 \
  --test-log "$LOG" --strict $(duration_args)
