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
prep_ok() { echo "prep-$1" >> "$CALLS"; }
prep_ng() { echo "prep-$1" >> "$CALLS"; return 1; }
export -f prep_ok prep_ng
same "支度は、起動の後・試験の前に、端末の名前で呼ぶ" "0 boot prep-Phone test shutdown" "$(UI_TEST_PREPARE=prep_ok devices off ok)"
same "支度に失敗したら流さず、自分で起動した端末は止める" "1 boot prep-Phone shutdown" "$(UI_TEST_PREPARE=prep_ng devices off ok)"

# E1 の共通の関数（check.d/_e1.sh）。4つの結果がそろっていないと e1-final が失敗すること、
# 端末ごとの消す処理が、ほかの端末の結果を消さないこと。
. "$HERE/check.d/_e1.sh"
E1DIR="$SCRATCH/e1"
mkdir -p "$E1DIR"
for n in ui-iphone app-iphone ui-ipad app-ipad; do mkdir -p "$E1DIR/$n.xcresult"; done
rc=0; e1_require_results "$E1DIR" >/dev/null 2>&1 || rc=$?
expect "4つの結果がそろえば e1 の確かめは通る" 0 0 "$rc"
rm -rf "$E1DIR/app-ipad.xcresult"
rc=0; errs="$(e1_require_results "$E1DIR" 2>&1)" || rc=$?
expect "結果が1つ無いと e1 の確かめは失敗する" 1 1 "$rc"
if grep -q 'app-ipad.xcresult' <<< "$errs"; then
  echo "ok: 無い結果の名前を出す"
else
  echo "失敗: 無い結果の名前が出ていない: $errs" >&2
  fails=$((fails + 1))
fi

# S13 のファイルを端末に置く（xcrun は代役。端末の「ファイル」の置き場の一覧を返す）
UPDIR="$SCRATCH/upload"
mkdir -p "$UPDIR/local storage" "$UPDIR/other"
place() {  # 引数: 置き場の行の名前 → 終了コードと、できたファイル
  local rc=0
  ( xcrun() { printf 'group.other\t%s\n%s\t%s\n' "$UPDIR/other" "$GROUP" "$UPDIR/local storage"; }
    GROUP="$1"; e1_place_upload Phone ) >/dev/null 2>&1 || rc=$?
  echo "$rc $(cd "$UPDIR" && find . -type f | sort | tr '\n' ' ')" | sed 's/ *$//'
}
same "置き場が無ければ、置かずに失敗する" "1" "$(place group.unknown)"
same "S13 のファイルを、端末の「ファイル」の置き場に1つ置く" "0 ./local storage/File Provider Storage/s13-upload.txt" "$(place group.com.apple.FileProvider.LocalStorage)"
same "S13 のファイルは空でない" "ikesu-s13-upload" "$(cat "$UPDIR/local storage/File Provider Storage/s13-upload.txt")"

UPFILE="$UPDIR/local storage/File Provider Storage/s13-upload.txt"
same "前の回の消し残し（同じ中身）は、そのまま使う" "0 ./local storage/File Provider Storage/s13-upload.txt" "$(place group.com.apple.FileProvider.LocalStorage)"
printf 'だいじ\n' > "$UPFILE"
same "同じ名前の別の物があれば、置かずに失敗する" "1 ./local storage/File Provider Storage/s13-upload.txt" "$(place group.com.apple.FileProvider.LocalStorage)"
same "同じ名前の別の物は、中身が変わらない" "だいじ" "$(cat "$UPFILE")"
( E1_UPLOAD=""; e1_remove_upload )
same "置いていなければ、何も消さない" "だいじ" "$(cat "$UPFILE")"
rm "$UPFILE"; ln -s "$UPDIR/other/nothing" "$UPFILE"
same "行き先の無いリンクの先には書かない" "1" "$(place group.com.apple.FileProvider.LocalStorage)"
rm "$UPFILE"
( xcrun() { printf 'group.com.apple.FileProvider.LocalStorage\t%s\n' "$UPDIR/local storage"; }; e1_place_upload Phone && e1_remove_upload )
same "置いたファイルは、終わりに消える" "" "$(cd "$UPDIR" && find . -type f)"

CLEANDIR="$SCRATCH/clean"
mkdir -p "$CLEANDIR/.build"
for n in ui-iphone app-iphone ui-ipad app-ipad keychain-write keychain-read; do mkdir -p "$CLEANDIR/.build/$n.xcresult"; done
( cd "$CLEANDIR" && e1_clean_device ipad )
if [ -d "$CLEANDIR/.build/ui-iphone.xcresult" ] && [ -d "$CLEANDIR/.build/app-iphone.xcresult" ] \
  && [ -d "$CLEANDIR/.build/keychain-write.xcresult" ] && [ ! -e "$CLEANDIR/.build/ui-ipad.xcresult" ] \
  && [ ! -e "$CLEANDIR/.build/app-ipad.xcresult" ]; then
  echo "ok: iPad の消す処理は iPad の2つだけを消す"
else
  echo "失敗: iPad の消す処理が、ほかの結果を消した（または消し残した）" >&2
  fails=$((fails + 1))
fi

# 途中で落ちても・止められても、立てた相手を1回だけ止める（ビルドと試験は代役。相手は、呼ばれた引数を書くだけの代役）
HOSTDIR="$SCRATCH/host"
mkdir -p "$HOSTDIR/e2e" "$HOSTDIR/.build"
printf '#!/bin/bash\necho "$1 ${IKESU_E2E_DIR:-}" >> "%s/calls"\n[ "$1" = --env-only ] && echo "%s/T" && exit 0\nexit "${STOP_RC:-0}"\n' "$HOSTDIR" "$HOSTDIR" > "$HOSTDIR/e2e/run.sh"
chmod +x "$HOSTDIR/e2e/run.sh"
host_calls() {  # 引数: 試験の代役の中身。相手の代役が呼ばれた引数と、最後に終わり方の番号を、1行にして返す
  : > "$HOSTDIR/calls"
  export STOP_RC="${STOP_RC:-0}"
  ( cd "$HOSTDIR"; CHECK_IOS="$HOSTDIR"
    build_ui_tests() { :; }; check_result() { :; }
    eval "run_ui_tests() { $1; }"
    e1_device_run iphone "x" ) >/dev/null 2>&1 && echo "0;" >> "$HOSTDIR/calls" || echo "$?;" >> "$HOSTDIR/calls"
  sed "s#$HOSTDIR/##" "$HOSTDIR/calls" | tr -d '\n'
}
same "E1 が終われば相手を止める" "--env-only --stop T0;" "$(host_calls ':')"
same "E1 の試験が失敗しても相手を止める" "--env-only --stop T1;" "$(host_calls 'return 1')"
same "E1 の途中でシェルが終わっても相手を止める" "--env-only --stop T7;" "$(host_calls 'exit 7')"
same "E1 が止められても相手を止める" "--env-only --stop T143;" "$(host_calls "sh -c 'kill -TERM \$PPID'; :")"
same "試験が通っても、相手を止められなければ失敗（終わりにもう一度試す）" "--env-only --stop T--stop T1;" "$(STOP_RC=5 host_calls ':')"
same "相手を止められなくても、試験の失敗の値は残す" "--env-only --stop T--stop T3;" "$(STOP_RC=5 host_calls 'return 3')"
for how in ':' 'return 1' 'exit 7'; do
  host_calls "E1_UPLOAD='$HOSTDIR/up'; : > '$HOSTDIR/up'; $how" >/dev/null
  same "置いたファイルを残さない（試験の終わり方: ${how}）" "" "$(cd "$HOSTDIR" && find . -name up)"
done
same "置いたファイルを消せなければ、試験が通っても失敗" "--env-only --stop T1;" "$(host_calls "E1_UPLOAD='$HOSTDIR/e2e'")"
mkdir -p "$HOSTDIR/T"
same "止めたのに一時フォルダが残っていれば失敗" "--env-only --stop T--stop T1;" "$(host_calls ':')"
rmdir "$HOSTDIR/T"

# S14 用の HTML（e2e/html-probe-all.html）: しかたの数と印の数（IKESU-PROBE k/N）が合い、移動とフォームの送信が最後に来ること。
PROBE_CHECK='
import re, sys
html = open(sys.argv[1], encoding="utf-8").read()
ways = re.findall(r"\{ way: \"([^\"]+)\"", html)
marks = re.findall(r"IKESU-PROBE (\d+)/(\d+)", html)
n = len(ways)
problems = []
if n == 0: problems.append("しかたが1つも無い")
if sorted(int(k) for k, _ in marks) != list(range(1, n + 1)): problems.append("印の番号が 1〜%d にそろわない" % n)
if any(int(t) != n for _, t in marks): problems.append("印の全部の数がしかたの数 %d と合わない" % n)
if "IKESU-PROBE-END" not in html: problems.append("最後の文字が無い")
nav = ["link-click", "form", "window-open", "location", "meta-refresh"]
if ways[-len(nav):] != nav: problems.append("移動とフォームの送信が最後に来ない: %s" % ways[-len(nav):])
if "@HTTP_PORT@" not in html: problems.append("番号の埋め込み口が無い")
if problems:
    print("html-probe-all: " + "; ".join(problems), file=sys.stderr); sys.exit(1)
filled = html.replace("@HTTP_PORT@", "12345")
if "@HTTP_PORT@" in filled or "127.0.0.1:12345" not in filled: sys.exit(1)
print("html-probe-all: しかた %d 件・印 %d 件がそろう" % (n, len(marks)))
'
if python3 -I -c "$PROBE_CHECK" "$HERE/../e2e/html-probe-all.html"; then
  echo "ok: html-probe-all の数と順"
else
  echo "失敗: html-probe-all の数・順・埋め込み" >&2
  fails=$((fails + 1))
fi

if [ "$fails" -ne 0 ]; then
  echo "check.sh の試験: $fails 件失敗" >&2
  exit 1
fi
echo "check.sh の試験: 全部通った"
