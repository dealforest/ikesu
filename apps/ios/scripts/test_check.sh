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

# 流す試験の指定（check.d/_project.sh の only_testing_args）。一覧の形がおかしい時は、何も流さずに止まること。
mkdir -p "$SCRATCH/.build"
CLASSES="$SCRATCH/.build/app-classes.txt"
printf 'IkesuAppTests/SmokeAppTests\n' > "$CLASSES"
printf '# 説明\n\nIkesuUITests/A/testOne\nIkesuUITests/A/testTwo\n' > "$SCRATCH/ui.txt"
printf 'IkesuUITests/A\n' > "$SCRATCH/class-only.txt"
printf 'IkesuUITests\n' > "$SCRATCH/target-only.txt"
printf '# 行が無い\n' > "$SCRATCH/empty.txt"
only() { bash -c '. "$0"; only_testing_args "$@"' "$HERE/check.d/_project.sh" "$@"; }

want="$(printf -- '-only-testing:%s\n' IkesuAppTests/SmokeAppTests IkesuUITests/A/testOne IkesuUITests/A/testTwo)"
got="$(only "$CLASSES" "$SCRATCH/ui.txt" 2>/dev/null)" || got="(失敗)"
if [ "$got" = "$want" ]; then
  echo "ok: 2つの一覧の行を全部出す"
else
  echo "失敗: 2つの一覧の行がそろわない: $got" >&2
  fails=$((fails + 1))
fi
for bad in class-only target-only empty; do
  rc=0; only "$CLASSES" "$SCRATCH/$bad.txt" >/dev/null 2>&1 || rc=$?
  expect "一覧の形がおかしいと失敗する（${bad}）" 1 1 "$rc"
done
rc=0; only >/dev/null 2>&1 || rc=$?
expect "一覧が無いと失敗する" 1 1 "$rc"
# xcodebuild を偽物に替えて、一覧がおかしい時に呼ばれないことを見る
rc=0; bash -c 'set -euo pipefail; . "$0"; xcodebuild() { touch "$1.called"; }; run_ui_tests "$1/r" x "$2"' \
  "$HERE/check.d/_project.sh" "$SCRATCH" "$SCRATCH/class-only.txt" >/dev/null 2>&1 || rc=$?
expect "一覧がおかしい時は止まる" 1 1 "$rc"
if ls "$SCRATCH"/*.called "$SCRATCH".called >/dev/null 2>&1; then
  echo "失敗: 一覧がおかしいのに xcodebuild を呼んだ" >&2
  fails=$((fails + 1))
fi

# 端末の起動と停止（run_ui_tests）。止めてよいのは、自分で起動した端末だけ。xcrun と xcodebuild を偽物に替えて、呼ばれた順を見る
devices() {  # 動いている端末の一覧の形（on・off・broken）, 起動の結果（ok・ng）→ 終了コードと呼ばれた物を1行で書く
  local calls="$SCRATCH/calls.txt" rc=0
  : > "$calls"
  LIST="$1" BOOT="$2" CALLS="$calls" bash -c '
    set -euo pipefail; . "$0"
    xcodebuild() { echo test >> "$CALLS"; }
    xcrun() {
      case "$2" in
        list) case "$LIST" in on) echo "    Phone (1234) (Booted)";; off) echo "== Devices ==";; *) return 1;; esac;;
        bootstatus) echo boot >> "$CALLS"; [ "$BOOT" = ok ];;
        *) echo "$2" >> "$CALLS";;
      esac
    }
    run_ui_tests "$1/result" Phone "$2"' "$HERE/check.d/_project.sh" "$SCRATCH" "$CLASSES" >/dev/null 2>&1 || rc=$?
  echo "$rc $(tr '\n' ' ' < "$calls")" | sed 's/ *$//'
}
same() {  # 説明, 期待, 実際
  if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "失敗: $1（実際: $3、期待: $2）" >&2; fails=$((fails + 1)); fi
}
same "動いていない端末は、起動して流し、止める" "0 boot test shutdown" "$(devices off ok)"
same "もう動いている端末は、止めない" "0 boot test" "$(devices on ok)"
same "起動し終えなければ流さず、自分で起動した端末は止める" "1 boot shutdown" "$(devices off ng)"
same "起動し終えなくても、もう動いていた端末は止めない" "1 boot" "$(devices on ng)"
same "一覧を取れなければ、何も流さず、端末も触らない" "1" "$(devices broken ok)"

if [ "$fails" -ne 0 ]; then
  echo "check.sh の試験: $fails 件失敗" >&2
  exit 1
fi
echo "check.sh の試験: 全部通った"
