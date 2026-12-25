#!/usr/bin/env bash
# check.sh の試験。一時フォルダの中に、check.sh の写しと、試し用の名前（ok・fail・sleep・no-timeout）を置いて、
# 1. 通る・落ちる（終了コードが伝わる）、2. 知らない名前は 2 で終わる、
# 3. 期限を超えた名前は止められて 0 以外で終わる（期限の決まりは CHECK_TIMEOUT_SECONDS で短くする）、
# 4. `# no-timeout` の名前は期限で止めない、5. 別の作業フォルダ（/）から絶対パスで呼んでも同じ、を確かめる。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$HERE/../.build"
SCRATCH="$(mktemp -d "$HERE/../.build/test-check.XXXXXX")" || exit 1
cleanup() { rm -rf "$SCRATCH"; }
trap cleanup EXIT

FAKE="$SCRATCH/apps/ios"
mkdir -p "$FAKE/scripts/check.d" "$SCRATCH/apps/android"
cp "$HERE/check.sh" "$FAKE/scripts/check.sh"
printf 'echo ok-run\n' > "$FAKE/scripts/check.d/ok.sh"
printf 'echo failing-run\nexit 3\n' > "$FAKE/scripts/check.d/fail.sh"
printf 'sleep 30\n' > "$FAKE/scripts/check.d/sleep.sh"
printf '# no-timeout\nsleep 2\necho finished\n' > "$FAKE/scripts/check.d/no-timeout.sh"
CHECK="$FAKE/scripts/check.sh"

fails=0
expect() {  # 名前, 期待する終了コードの範囲の下限, 上限, 説明, 実際の終了コード
  local label="$1" lo="$2" hi="$3" got="$4"
  if [ "$got" -ge "$lo" ] && [ "$got" -le "$hi" ]; then
    echo "ok: ${label}（終了 ${got}）"
  else
    echo "失敗: ${label}（終了 ${got}、期待 ${lo}〜${hi}）" >&2
    fails=$((fails + 1))
  fi
}

rc=0; bash "$CHECK" ok >/dev/null 2>&1 || rc=$?
expect "通る名前は 0" 0 0 "$rc"

rc=0; bash "$CHECK" fail >/dev/null 2>&1 || rc=$?
expect "落ちる名前の終了コードが伝わる" 3 3 "$rc"

rc=0; bash "$CHECK" nope >/dev/null 2>&1 || rc=$?
expect "知らない名前は 2" 2 2 "$rc"

rc=0; bash "$CHECK" >/dev/null 2>&1 || rc=$?
expect "名前が無いと 2" 2 2 "$rc"

start=$(date +%s)
rc=0; CHECK_TIMEOUT_SECONDS=1 bash "$CHECK" sleep >"$SCRATCH/sleep.out" 2>&1 || rc=$?
elapsed=$(( $(date +%s) - start ))
expect "期限を超えた名前は 0 以外で終わる" 1 255 "$rc"
if [ "$elapsed" -ge 20 ]; then
  echo "失敗: 期限で止まらず 30 秒待った（経過 ${elapsed} 秒）" >&2
  fails=$((fails + 1))
else
  echo "ok: 期限で止まった（経過 ${elapsed} 秒）"
fi
if grep -q '止めました' "$SCRATCH/sleep.out"; then
  echo "ok: 止めたことを出す"
else
  echo "失敗: 止めたことが出ていない" >&2
  fails=$((fails + 1))
fi

rc=0; CHECK_TIMEOUT_SECONDS=1 bash "$CHECK" no-timeout >/dev/null 2>&1 || rc=$?
expect "# no-timeout の名前は期限で止めない" 0 0 "$rc"

rc=0; (cd / && CHECK_TIMEOUT_SECONDS=1 bash "$CHECK" ok >/dev/null 2>&1) || rc=$?
expect "別の作業フォルダ（/）から呼んでも通る" 0 0 "$rc"

if [ "$fails" -ne 0 ]; then
  echo "check.sh の試験: $fails 件失敗" >&2
  exit 1
fi
echo "check.sh の試験: 全部通った"
