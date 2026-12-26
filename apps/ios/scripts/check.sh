#!/usr/bin/env bash
# iOS 版の確かめの入口（設計 9.1「測るコマンド」）。唯一の置き場。
# 使い方: scripts/check.sh <名前> [引数…]   名前は scripts/check.d/<名前>.sh
#
# 名前1つの実行は、15分（CHECK_TIMEOUT_SECONDS で変えられる）を超えたら、自分が起こした
# プロセスの組だけを止めて、失敗で終わる。ファイルの先頭3行に `# no-timeout` と書いた名前は止めない。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
IOS="$(cd "$HERE/.." && pwd)"
REPO="$(cd "$IOS/../.." && pwd)"
export CHECK_SCRIPTS="$HERE" CHECK_IOS="$IOS" CHECK_REPO="$REPO"
unset DEVELOPER_DIR

usage() {
  local names
  names="$(cd "$HERE/check.d" && ls *.sh 2>/dev/null | sed 's/\.sh$//' | tr '\n' ' ')"
  echo "使い方: check.sh <名前> [引数…]" >&2
  echo "名前: ${names}" >&2
  exit 2
}

name="${1:-}"
[ -n "$name" ] || usage
shift
script="$HERE/check.d/$name.sh"
[ -f "$script" ] || { echo "知らない名前: $name" >&2; usage; }

cd "$IOS"
mkdir -p .build
flag="$IOS/.build/check-timeout-$name.flag"
rm -f "$flag"
limit="${CHECK_TIMEOUT_SECONDS:-900}"

# 指定の秒数を超えたら、このコマンドの組（process group）だけに TERM、続けて KILL を送る。
run_limited() {
  set -m
  "$@" &
  local pid=$!
  set +m
  (
    trap 'kill "$sp" 2>/dev/null; exit 0' TERM
    sleep "$limit" &
    sp=$!
    wait "$sp" 2>/dev/null || exit 0
    if kill -0 "$pid" 2>/dev/null; then
      : > "$flag"
      kill -TERM -- -"$pid" 2>/dev/null || true
      sleep 3 &
      sp=$!
      wait "$sp" 2>/dev/null || exit 0
      kill -KILL -- -"$pid" 2>/dev/null || true
    fi
  ) &
  local dog=$!
  local rc=0
  wait "$pid" || rc=$?
  kill "$dog" 2>/dev/null || true
  wait "$dog" 2>/dev/null || true
  return "$rc"
}

skip_limit=0
if head -n 3 "$script" | grep -q '^# no-timeout'; then
  skip_limit=1
fi

start=$(date +%s)
echo "== check $name 開始 $(date '+%H:%M:%S')"
rc=0
if [ "$skip_limit" = 1 ]; then
  bash "$script" "$@" || rc=$?
else
  run_limited bash "$script" "$@" || rc=$?
fi
elapsed=$(( $(date +%s) - start ))

if [ -f "$flag" ]; then
  echo "止めました: $name は ${limit} 秒（期限）を超えたので、自分が起こしたプロセスを止めた" >&2
  # 強制終了で片付けが途中で切れるので、作った端末と相手を、控えから片付ける
  case "$name" in e1-*) bash "$HERE/check.d/_e1-reclaim.sh" >&2 || echo "失敗: 片付けられない物が残った" >&2 ;; esac
  rc=124
fi
if [ "$rc" -eq 0 ]; then
  echo "== check $name 通った（${elapsed} 秒）"
else
  echo "== check $name 失敗（終了 ${rc}、${elapsed} 秒）" >&2
fi
exit "$rc"
