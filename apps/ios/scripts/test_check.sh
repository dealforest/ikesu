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

# この試験は、本物の端末にもビルドにも触らない。偽物に替え忘れた所が本物を呼ぶと、同時に流れている試験の端末を消す。
# 呼ばれたら記録して失敗を返す物を PATH の先頭に置き、最後に記録が空なのを見る。
REAL_CALLS="$SCRATCH/real-calls"
: > "$REAL_CALLS"
mkdir -p "$SCRATCH/guard"
for tool in xcrun xcodebuild; do
  printf '#!/bin/bash\necho "%s $*" >> "%s"\nexit 97\n' "$tool" "$REAL_CALLS" > "$SCRATCH/guard/$tool"
  chmod +x "$SCRATCH/guard/$tool"
done
export PATH="$SCRATCH/guard:$PATH"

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
: > "$E1DIR/e1-iphone.done"
rc=0; e1_require_results "$E1DIR" >/dev/null 2>&1 || rc=$?
expect "4つの結果があっても、片方の端末が最後まで通っていなければ失敗する" 1 1 "$rc"
: > "$E1DIR/e1-ipad.done"
rc=0; e1_require_results "$E1DIR" >/dev/null 2>&1 || rc=$?
expect "4つの結果と、両方の通った印がそろえば e1 の確かめは通る" 0 0 "$rc"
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
for n in ui-iphone ui-iphone-1 ui-iphone-2 app-iphone ui-ipad ui-ipad-1 ui-ipad-2 app-ipad keychain-write keychain-read; do mkdir -p "$CLEANDIR/.build/$n.xcresult"; done
( cd "$CLEANDIR" && e1_clean_device ipad )
if [ -d "$CLEANDIR/.build/ui-iphone.xcresult" ] && [ -d "$CLEANDIR/.build/app-iphone.xcresult" ] \
  && [ -d "$CLEANDIR/.build/ui-iphone-1.xcresult" ] && [ -d "$CLEANDIR/.build/ui-iphone-2.xcresult" ] \
  && [ -d "$CLEANDIR/.build/keychain-write.xcresult" ] && [ ! -e "$CLEANDIR/.build/ui-ipad.xcresult" ] \
  && [ ! -e "$CLEANDIR/.build/ui-ipad-1.xcresult" ] && [ ! -e "$CLEANDIR/.build/ui-ipad-2.xcresult" ] \
  && [ ! -e "$CLEANDIR/.build/app-ipad.xcresult" ]; then
  echo "ok: iPad の消す処理は iPad の結果（分けた列も含む）だけを消す"
else
  echo "失敗: iPad の消す処理が、ほかの結果を消した（または消し残した）" >&2
  fails=$((fails + 1))
fi

# 3つの列（e1_device_run）。ビルド・試験・確かめ・相手・端末は代役にして、呼ばれた順を CALLS に書く。
# 列の終わり方（落ちる・止められる）と、相手・置いたファイル・作った端末の後片付けを見る。
LANES="$SCRATCH/lanes"
mkdir -p "$LANES/.build" "$LANES/e2e" "$LANES/UITests"
cp "$HERE/../UITests/required-e1-iphone.txt" "$HERE/../UITests/required-e1-ipad.txt" \
  "$HERE/../UITests/required-a1-iphone.txt" "$HERE/../UITests/required-a1-ipad.txt" "$LANES/UITests/"
export CALLS="$LANES/calls.txt" HOSTS="$LANES/hosts"
# 相手の代役: --env-only は一時フォルダを作って出す（呼ばれたポートを書く）。--stop は、残すよう頼まれなければ消す。
cat > "$LANES/e2e/run.sh" <<'FAKE'
#!/bin/bash
case "$1" in
  --env-only)
    d="$(mktemp -d "$HOSTS/ike.XXXXXX")"
    [ -z "${IKESU_E2E_RECORD:-}" ] || echo "$d" > "$IKESU_E2E_RECORD"
    echo "env-only relay=${IKESU_IOS_E2E_RELAY_PORT:-default} http=${IKESU_IOS_E2E_HTTP_PORT:-default}" >> "$CALLS"
    echo "$d" ;;
  --stop)
    echo "stop dir=${IKESU_E2E_DIR:-none}" >> "$CALLS"
    [ "${STOP_FAIL:-}" = 1 ] && exit 5
    [ "${KEEP_DIR:-}" = 1 ] || rm -rf "$IKESU_E2E_DIR"
    ;;
esac
FAKE
chmod +x "$LANES/e2e/run.sh"

# 1回流す。引数: 端末の名前。終わりの番号を標準出力へ（記録は $LANES/out.txt と $CALLS）。環境変数で代役の振る舞いを変える。
lanes_once() {
  rm -rf "$LANES/.build" "$LANES/hosts" "$LANES/uploads"
  mkdir -p "$LANES/.build" "$HOSTS" "$LANES/uploads/ikesu-e1-$$-iphone-1" "$LANES/uploads/ikesu-e1-$$-iphone-2" "$LANES/uploads/ikesu-e1-$$-iphone-3" "$LANES/uploads/ikesu-e1-$$-iphone-4"
  : > "$CALLS"
  local rc=0
  (
    cd "$LANES"
    export CHECK_IOS="$LANES" CHECK_SCRIPTS="$HERE"
    E1_CALM_READS=0   # 代役の端末は動いていないので、待たずに始める（待ち方は、下の calm_once で見る）
    build_ui_tests() { echo "build" >> "$CALLS"; }
    check_result() { echo "check $(basename "$1" .xcresult)" >> "$CALLS"; return "${CHECK_RC:-0}"; }
    run_ui_tests() {
      local result="$1" device="$2" name
      name="$(basename "$result" .xcresult)"
      if [ -n "${UI_TEST_PREPARE:-}" ]; then "$UI_TEST_PREPARE" "$device" || return 1; fi
      echo "run $name device=$device e2e=${IKESU_E2E_DIR:-none} upload=$([ -n "${E1_UPLOAD:-}" ] && echo yes || echo no)" >> "$CALLS"
      mkdir -p "$result"
      if [ "${KILL_LANE:-}" = "$name" ]; then sh -c 'kill -TERM $PPID'; fi   # 利用者に止められた代わり（列の親＝この列を止める）
      [ "$name" = "${FAIL_RESULT:-}" ] && return 1
      return 0
    }
    xcrun() {
      if [ "$1" = xcresulttool ]; then   # merge A B C --output-path OUT
        [ -d "$3" ] && [ -d "$4" ] && [ -d "$5" ] || return 1
        echo "merge $(basename "$3") $(basename "$4") $(basename "$5")" >> "$CALLS"
        mkdir -p "${@: -1}"
        return 0
      fi
      case "$2" in
        create) echo "create $3 as $4" >> "$CALLS"; echo "udid-$3" ;;
        delete) echo "delete $3" >> "$CALLS"; [ "${DELETE_FAIL:-}" = 1 ] && return 1; return 0 ;;
        shutdown) echo "shutdown $3" >> "$CALLS"; return 0 ;;
        list)
          [ -n "${STALE:-}" ] && echo "    $STALE (AAAAAAAA-1111-2222-3333-444444444444) (Shutdown)"
          echo "== Devices ==" ;;
        spawn) echo "spawn $3 ${*:4}" >> "$CALLS"; return "${SPAWN_RC:-0}" ;;
        get_app_container) printf 'group.com.apple.FileProvider.LocalStorage\t%s\n' "$LANES/uploads/$3" ;;
        *) return 1 ;;
      esac
    }
    e1_device_run iphone "iPhone 18 Pro"
  ) > "$LANES/out.txt" 2>&1 || rc=$?
  echo "$rc"
}
# 記録（$CALLS）に、パターン（-E）が1行でもあるか。無ければ失敗の数を増やす。
seen() {  # 説明, パターン
  if grep -qE "$2" "$CALLS"; then echo "ok: $1"; else echo "失敗: $1（無い: $2）" >&2; fails=$((fails + 1)); fi
}
unseen() {  # 説明, パターン
  if grep -qE "$2" "$CALLS"; then echo "失敗: $1（有る: $2）" >&2; fails=$((fails + 1)); else echo "ok: $1"; fi
}
count_is() {  # 説明, パターン, 数
  local n
  n="$(grep -cE "$2" "$CALLS" || true)"
  if [ "$n" -eq "$3" ]; then echo "ok: $1（$n 件）"; else echo "失敗: $1（$n 件、期待 $3 件）" >&2; fails=$((fails + 1)); fi
}
rc_is() {  # 説明, 期待（0 か 0 以外）, 実際
  if { [ "$2" = 0 ] && [ "$3" = 0 ]; } || { [ "$2" != 0 ] && [ "$3" != 0 ]; }; then echo "ok: $1（終了 $3）"; else echo "失敗: $1（終了 $3、期待 $2）" >&2; fails=$((fails + 1)); fi
}
unset IKESU_IOS_E2E_RELAY_PORT IKESU_IOS_E2E_HTTP_PORT
# 列そのものが利用者に止められた時も、相手を止める（この列の trap が、親の trap に頼らずに止める）。
rc=0
mkdir -p "$HOSTS" "$LANES/.build"
: > "$CALLS"
(
  cd "$LANES"; export CHECK_IOS="$LANES" CHECK_SCRIPTS="$HERE"
  build_ui_tests() { :; }
  check_result() { return 0; }
  run_ui_tests() { echo "run-slow" >> "$CALLS"; sleep 30 & wait $!; }
  xcrun() {
    case "$2" in
      create) echo "udid-$3" ;;
      delete) echo "delete $3" >> "$CALLS" ;;
    esac
  }
  e1_lane_ui iphone 1 "iPhone 18 Pro" .build/none.txt 0 >/dev/null 2>&1
) &
lane_pid=$!
for _ in $(seq 150); do grep -q '^run-slow' "$CALLS" && break; sleep 0.2; done  # 始まったのを見てから止める（期限30秒）
seen "列が試験を流し始めた" '^run-slow'
kill -TERM "$lane_pid" 2>/dev/null || true
wait "$lane_pid" || rc=$?
rc_is "列そのものが止められても、終わりの値は0以外" 1 "$rc"
count_is "列そのものが止められても、相手を止める" '^stop ' 1
count_is "列そのものが止められても、作った端末を消す" '^delete udid-ikesu-e1-[0-9]+-iphone-1$' 1

rc=$(lanes_once iPhone); rc_is "4つの列が流れて通る" 0 "$rc"
seen "列1は作った端末で、分けた一覧の UI テスト・相手と置いたファイルがある" '^run ui-iphone-1 device=ikesu-e1-[0-9]+-iphone-1 e2e=/.* upload=yes$'
unseen "渡された端末の名前では、何も流さない（UI も app も）" '^run .* device=iPhone 18 Pro '
seen "列2は作った端末で、別の UI テストの一覧・相手と置いたファイルがある" '^run ui-iphone-2 device=ikesu-e1-[0-9]+-iphone-2 e2e=/.* upload=yes$'
seen "列3も作った端末で、別の UI テストの一覧・相手と置いたファイルがある" '^run ui-iphone-3 device=ikesu-e1-[0-9]+-iphone-3 e2e=/.* upload=yes$'
seen "列4はアプリの単体試験の端末（相手なし・ファイルなし）" '^run app-iphone device=ikesu-e1-[0-9]+-iphone-4 e2e=none upload=no$'
seen "列1の相手は今のポート（既定 8797・8798）" '^env-only relay=8797 http=8798$'
seen "列2の相手は列1と違うポート（+10）" '^env-only relay=8807 http=8808$'
seen "列3の相手は、列1・列2と違うポート（+20）" '^env-only relay=8817 http=8818$'
seen "列1の端末も、渡された端末と同じ機種で作る" '^create ikesu-e1-[0-9]+-iphone-1 as iPhone 18 Pro$'
seen "列2の端末は、渡された端末と同じ機種で作る" '^create ikesu-e1-[0-9]+-iphone-2 as iPhone 18 Pro$'
seen "列3の端末も、渡された端末と同じ機種で作る" '^create ikesu-e1-[0-9]+-iphone-3 as iPhone 18 Pro$'
seen "列1の端末が終わりに消える" '^delete udid-ikesu-e1-[0-9]+-iphone-1$'
seen "列1の端末に、S13 のファイルと、キーボードを隠さない設定を書く" '^spawn ikesu-e1-[0-9]+-iphone-1 defaults write com.apple.keyboard.preferences AutomaticMinimizationEnabled -bool false$'
seen "列2の端末にも、同じ設定を書く" '^spawn ikesu-e1-[0-9]+-iphone-2 defaults write com.apple.keyboard.preferences AutomaticMinimizationEnabled -bool false$'
seen "列3の端末にも、同じ設定を書く" '^spawn ikesu-e1-[0-9]+-iphone-3 defaults write com.apple.keyboard.preferences AutomaticMinimizationEnabled -bool false$'
unseen "列4の端末には、UI の支度（設定の書き込み）をしない" '^spawn ikesu-e1-[0-9]+-iphone-4 '
seen "列4の端末も作る" '^create ikesu-e1-[0-9]+-iphone-4 as iPhone 18 Pro$'
seen "作った端末は終わりに消す（列2）" '^delete udid-ikesu-e1-[0-9]+-iphone-2$'
seen "作った端末は終わりに消す（列3）" '^delete udid-ikesu-e1-[0-9]+-iphone-3$'
seen "作った端末は終わりに消す（列4）" '^delete udid-ikesu-e1-[0-9]+-iphone-4$'
seen "3つの UI 結果を1つに合わせる" '^merge ui-iphone-1.xcresult ui-iphone-2.xcresult ui-iphone-3.xcresult$'
seen "合わせた結果を、分ける前の一覧で確かめる" '^check ui-iphone$'
seen "アプリの結果を確かめる" '^check app-iphone$'
count_is "相手は3つ立てて、3つ止める" '^stop ' 3
if [ -n "$(find "$LANES/uploads" -name s13-upload.txt 2>/dev/null)" ]; then
  echo "失敗: 置いたファイルが残った" >&2; fails=$((fails + 1))
else echo "ok: 置いたファイルは残らない"; fi
if [ -n "$(find "$HOSTS" -mindepth 1 -maxdepth 1 2>/dev/null)" ]; then
  echo "失敗: 相手の一時フォルダが残った" >&2; fails=$((fails + 1))
else echo "ok: 相手の一時フォルダは残らない"; fi

rc=$(FAIL_RESULT=ui-iphone-1 lanes_once iPhone); rc_is "列1が落ちたら、全体は失敗" 1 "$rc"
seen "列1が落ちても列2が最後まで流れる" '^run ui-iphone-2 '
seen "列1が落ちても列3が最後まで流れる" '^run ui-iphone-3 '
seen "列1が落ちても列4が最後まで流れる" '^run app-iphone '
unseen "列1が落ちたら、結果の合わせと確かめはしない" '^merge '
count_is "列1が落ちても、相手は3つとも止める" '^stop ' 3

rc=$(FAIL_RESULT=ui-iphone-2 lanes_once iPhone); rc_is "列2が落ちたら、全体は失敗" 1 "$rc"
seen "列2が落ちても、作った端末を消す" '^delete udid-ikesu-e1-[0-9]+-iphone-2$'
count_is "列2が落ちても、相手は3つとも止める" '^stop ' 3

rc=$(FAIL_RESULT=ui-iphone-3 lanes_once iPhone); rc_is "列3が落ちたら、全体は失敗" 1 "$rc"
unseen "列3が落ちたら、結果の合わせと確かめはしない" '^merge '
seen "列3が落ちても、作った端末を消す" '^delete udid-ikesu-e1-[0-9]+-iphone-3$'
count_is "列3が落ちても、相手は3つとも止める" '^stop ' 3

rc=$(SPAWN_RC=1 lanes_once iPhone); rc_is "端末の設定を書けなければ、全体は失敗" 1 "$rc"
unseen "設定を書けなければ、その列は試験を流さない" '^run ui-iphone-1 '
seen "設定を書けなかった列も、作った端末を消す" '^delete udid-ikesu-e1-[0-9]+-iphone-1$'
if grep -q '端末のキーボードの設定を書けない' "$LANES/out.txt"; then echo "ok: 書けないと出す"; else echo "失敗: 書けないと出ていない" >&2; fails=$((fails + 1)); fi

rc=$(FAIL_RESULT=ui-iphone-1 lanes_once iPhone); rc_is "列1が落ちたら、作った端末を消す" 1 "$rc"
seen "列1が落ちても、作った端末を消す（列1）" '^delete udid-ikesu-e1-[0-9]+-iphone-1$'

rc=$(FAIL_RESULT=app-iphone lanes_once iPhone); rc_is "列4が落ちたら、全体は失敗" 1 "$rc"
seen "列4が落ちても、作った端末を消す" '^delete udid-ikesu-e1-[0-9]+-iphone-4$'
seen "列4が落ちても、列1〜列3の結果は確かめる" '^check ui-iphone$'

rc=$(STOP_FAIL=1 lanes_once iPhone); rc_is "相手を止められなければ、試験が通っても失敗" 1 "$rc"
if grep -q '止められない' "$LANES/out.txt"; then echo "ok: 止められないと出す"; else echo "失敗: 止められないと出ていない" >&2; fails=$((fails + 1)); fi
count_is "止められなければ、列ごとにもう一度試す（3列×2回）" '^stop ' 6

rc=$(KEEP_DIR=1 lanes_once iPhone); rc_is "相手の一時フォルダが残っていれば失敗" 1 "$rc"

rc=$(DELETE_FAIL=1 lanes_once iPhone); rc_is "作った端末を消せなければ失敗" 1 "$rc"
if grep -q '端末を消せない' "$LANES/out.txt"; then echo "ok: 消せないと出す"; else echo "失敗: 消せないと出ていない" >&2; fails=$((fails + 1)); fi

# 端末を名前で消さない: 別の作業場所で流れている試験の端末・前からある端末には触らない
rc=$(STALE=ikesu-e1-999-iphone-2 lanes_once iPhone); rc_is "別の実行の端末があっても通る" 0 "$rc"
unseen "別の実行の端末には触らない" 'AAAAAAAA'
seen "作る端末の名前に、この実行の番号が入る" "^create ikesu-e1-$$-iphone-2 as "
same "通った後は、作った物の控えが残らない" "" "$(ls "$LANES/.build/e1-owned")"
if [ -f "$LANES/.build/e1-iphone.done" ]; then echo "ok: 全部通ったら、最後まで通った印を付ける"; else echo "失敗: 最後まで通った印が無い" >&2; fails=$((fails + 1)); fi

# 結果のフォルダはできたのに、試験・一覧の確かめ・片付けのどれかが落ちた時は、印を付けない（e1-final が通さない）
no_mark() {  # 説明
  if [ -f "$LANES/.build/e1-iphone.done" ]; then echo "失敗: $1（印がある）" >&2; fails=$((fails + 1)); else echo "ok: $1"; fi
}
rc=$(FAIL_RESULT=app-iphone lanes_once iPhone); no_mark "アプリの試験の列が落ちたら、印を付けない"
rc=$(CHECK_RC=1 lanes_once iPhone); no_mark "必須の一覧の確かめが落ちたら、印を付けない"
rc=$(DELETE_FAIL=1 lanes_once iPhone); no_mark "片付けが落ちたら、印を付けない"

# 準備（プロジェクトの生成・試験の一覧）で落ちた時も、前の回の印を残さない。残ると、e1-final が古い結果を受け取る
for d in iphone ipad; do
  first="$(grep -nE '^(e1_clean_device|regenerate_project|app_test_classes|e1_device_run)' "$HERE/check.d/e1-$d.sh" | head -1 | cut -d: -f2- | sed 's/ *#.*//')"
  same "e1-$d は、準備より先に、自分の端末の印を消す" "e1_clean_device $d" "$first"
done

# 強制終了で片付けが走らなかった物を、控えから消す（e1_reclaim）。作った実行がまだ動いている物・控えに無い物には触らない。
RECLAIM="$SCRATCH/reclaim"
mkdir -p "$RECLAIM/.build/e1-owned" "$RECLAIM/e2e" "$RECLAIM/hosts/ike.dead01" "$RECLAIM/hosts/ike.live01" "$RECLAIM/hosts/other"
cp "$LANES/e2e/run.sh" "$RECLAIM/e2e/run.sh"
sleep 0 & dead=$!; wait "$dead"
echo "$RECLAIM/hosts/ike.dead01" > "$RECLAIM/.build/e1-owned/$dead.host.iphone-1"
echo "$RECLAIM/hosts/other" > "$RECLAIM/.build/e1-owned/$dead.host.iphone-2"
echo "$RECLAIM/hosts/ike.live01" > "$RECLAIM/.build/e1-owned/$$.host.iphone-1"
: > "$RECLAIM/.build/e1-owned/$dead.udid.DEAD-1"
: > "$RECLAIM/.build/e1-owned/$dead.udid.GONE-1"
: > "$RECLAIM/.build/e1-owned/$$.udid.LIVE-1"
: > "$CALLS"
rc=0
(
  cd "$RECLAIM"; export CHECK_IOS="$RECLAIM"
  xcrun() {
    case "$2" in
      list) printf '    ikesu-e1-1-iphone-1 (DEAD-1) (Shutdown)\n    ikesu-e1-2-iphone-1 (LIVE-1) (Booted)\n    iPhone 18 Pro (USER-1) (Booted)\n' ;;
      delete) echo "delete $3" >> "$CALLS" ;;
    esac
  }
  e1_reclaim
) >/dev/null 2>&1 || rc=$?
expect "消し残しの片付けが通る" 0 0 "$rc"
same "もう無い実行の端末と相手だけを片付ける" "delete DEAD-1 stop dir=$RECLAIM/hosts/ike.dead01" "$(sort "$CALLS" | tr '\n' ' ' | sed 's/ $//')"
same "動いている実行の控えは残す" "$$.host.iphone-1 $$.udid.LIVE-1" "$(ls "$RECLAIM/.build/e1-owned" | tr '\n' ' ' | sed 's/ $//')"
# 端末の一覧を取れない時は、「端末が無い」と取り違えない（控えを消すと、次の回から片付けられない）
: > "$RECLAIM/.build/e1-owned/$dead.udid.KEEP-1"
rc=0
( cd "$RECLAIM"; export CHECK_IOS="$RECLAIM"; xcrun() { return 1; }; e1_reclaim ) >/dev/null 2>&1 || rc=$?
expect "端末の一覧を取れなければ失敗" 1 1 "$rc"
if [ -f "$RECLAIM/.build/e1-owned/$dead.udid.KEEP-1" ]; then echo "ok: 一覧を取れない時は、控えを残す"; else echo "失敗: 控えが消えた" >&2; fails=$((fails + 1)); fi
same "相手の一時フォルダの形でない場所は消さない" "ike.live01 other" "$(ls "$RECLAIM/hosts" | tr '\n' ' ' | sed 's/ $//')"

# 端末が静まるのを待つ（e1_wait_calm）。ps は、1回に「起動している端末の数 重さの合計」を1つずつ使う代役（最後の値を繰り返す）。引数: その並び。CALM_KIND は端末の部品名
CALM="$SCRATCH/calm"
calm_once() {
  local kind="${CALM_KIND:-iphone}"
  : > "$CALLS"
  rm -rf "$CALM"; mkdir -p "$CALM/$E1_OWNED"
  printf '%s\n' "$@" > "$CALM/loads"
  (
    cd "$CALM"
    for k in 1 2 3 4; do : > "$E1_OWNED/$E1_OWNER.udid.CALM-$k"; done
    if [ -n "${CALM_MARK:-}" ]; then : > ".build/$E1_DEVICE_PREFIX$kind.calm"; fi
    sleep() { :; }
    ps() {
      local up load k
      echo read >> "$CALLS"
      read -r up load < loads
      echo '   70     1   0.0 launchd_sim /x/USER-1/bootstrap.plist'
      echo '  700    70 999.0 SpringBoard'
      for k in $(seq "$up"); do printf '  8%s     1   0.0 launchd_sim /x/CALM-%s/bootstrap.plist\n' "$k" "$k"; done
      printf '  801    81 %s chronod\n  802    82 1.0 lsd\n' "$load"
      if [ "$(wc -l < loads)" -gt 1 ]; then sed 1d loads > next; mv next loads; fi
    }
    e1_wait_calm "$E1_DEVICE_PREFIX$kind-4"
    if [ -f ".build/$E1_DEVICE_PREFIX$kind.calm" ]; then echo mark >> "$CALLS"; fi
  ) > "$LANES/out.txt" 2>&1 || echo "calm-rc=$?" >> "$CALLS"
}
calm_once "4 900.0" "4 100.0" "4 900.0" "4 100.0" "4 90.0" "4 900.0"
count_is "2回続けて静かになるまで待つ（利用者の端末の重さは数えない）" '^read$' 5
seen "静まったら、ほかの列のために印を置く" '^mark$'
CALM_KIND=ipad calm_once "4 300.0" "4 300.0" "4 300.0" "4 300.0" "4 900.0" "4 300.0" "4 300.0" "4 300.0" "4 300.0" "4 300.0" "4 900.0"
count_is "iPad は、一度軽くなっただけでは始めず、5回続くまで待つ" '^read$' 10
seen "iPad も、静まったら印を置く" '^mark$'
calm_once "4 300.0" "4 300.0" "4 300.0" "4 300.0" "4 300.0" "4 100.0" "4 100.0"
count_is "iPhone の境は、iPad より低いまま" '^read$' 7
calm_once "1 5.0" "3 5.0" "3 5.0" "4 900.0" "4 5.0" "4 5.0"
count_is "全部の端末が起動するまでは、軽くても始めない" '^read$' 6
calm_once "4 900.0"
count_is "静まらなければ、上限の回数で始める" '^read$' "$E1_CALM_READS"
unseen "静まらなくても、支度の失敗にはしない" '^calm-rc='
unseen "静まらなければ、印は置かない" '^mark$'
if grep -q '静まらないまま始める' "$LANES/out.txt"; then echo "ok: 静まらないまま始めたと出す"; else echo "失敗: 静まらないと出ていない" >&2; fails=$((fails + 1)); fi
CALM_MARK=1 calm_once "4 900.0"
unseen "ほかの列が静まったと見ていれば、待たない" '^read$'

rc=$(lanes_once iPhone)
same "4つの列が、どれも待つ" 4 "$(cat "$LANES"/.build/e1-iphone-[1-4].log | grep -c '端末が静まらないまま始める')"

rc=$(KILL_LANE=ui-iphone-1 lanes_once iPhone); rc_is "列1が利用者に止められたら、失敗で終わる" 1 "$rc"
count_is "止められた列も、相手を止める（立てた3つとも止まる）" '^stop ' 3
unseen "止められた列は、結果の確かめに進まない" '^check ui-iphone$'

rc=$(IKESU_IOS_E2E_RELAY_PORT=9000 lanes_once iPhone); rc_is "既定のポートを変えても、列2は列1と違うポート" 0 "$rc"
seen "ポートの基準（9000）の列1" '^env-only relay=9000 http=8798$'
seen "ポートの基準（9000）の列2は +10" '^env-only relay=9010 http=8808$'
seen "ポートの基準（9000）の列3は +20" '^env-only relay=9020 http=8818$'
rc=$(IKESU_IOS_E2E_RELAY_PORT=8796 lanes_once iPhone); rc_is "中継の点検用のポートが HTTP と重なるなら、始めない" 1 "$rc"
unseen "重なるなら、相手を立てない" '^env-only'
rc=$(IKESU_IOS_E2E_HTTP_PORT=8809 lanes_once iPhone); rc_is "列1の HTTP が、列2の点検用のポートと重なるなら、始めない" 1 "$rc"
rc=$(IKESU_IOS_E2E_HTTP_PORT=8819 lanes_once iPhone); rc_is "列1の HTTP が、列3の点検用のポートと重なるなら、始めない" 1 "$rc"
for port in +8809 08809 88x; do
  rc=$(IKESU_IOS_E2E_HTTP_PORT="$port" lanes_once iPhone); rc_is "ポートの番号の書き方が違う（${port}）なら、始めない" 1 "$rc"
done

# 一覧の分け方（scripts/split-tests.py）。全部の行がどれかの列に1回だけ入る・クラスは分かれない・
# 重い列と軽い列の差が、いちばん重いクラス1つぶん以下・形の違う行・クラスが足りない・重複は失敗（何も書かない）。
SPLIT="$SCRATCH/split"
mkdir -p "$SPLIT"
SPLIT_CHECK='
import glob, os, sys
def rows(path):
    return [l.strip() for l in open(path, encoding="utf-8") if l.strip() and not l.lstrip().startswith("#")]
src, slow, *paths = sys.argv[1:]
weights = {}
for f in glob.glob(os.path.join(slow, "*.txt")):
    for l in open(f, encoding="utf-8"):
        p = l.rstrip("\n").split("\t")
        if len(p) == 3 and p[0].strip() and p[1].strip():
            weights[p[0].strip()] = float(p[1])
def w(row):
    t, c, x = row.split("/")
    return weights.get(t + "." + c + "/" + x, 10.0)
orig, lanes = rows(src), [rows(x) for x in paths]
if sorted(sum(lanes, [])) != sorted(orig):
    print("試験が1回ずつ入っていない", file=sys.stderr); sys.exit(1)
owners = [{"/".join(r.split("/")[:2]) for r in lane} for lane in lanes]
if sum(map(len, owners)) != len(set().union(*owners)):
    print("クラスが2つの列に割れた", file=sys.stderr); sys.exit(1)
cls = {}
for r in orig:
    k = "/".join(r.split("/")[:2])
    cls[k] = cls.get(k, 0.0) + w(r)
loads = [sum(w(r) for r in lane) for lane in lanes]
shown = "・".join("%g" % x for x in loads)
if max(loads) - min(loads) > max(cls.values()):
    print("重さの差が大きい: %s" % shown, file=sys.stderr); sys.exit(1)
print("重さ %s 秒（いちばん重いクラス %g 秒以下の差）" % (shown, max(cls.values())))
'
for d in iphone ipad; do
  rc=0; python3 "$HERE/split-tests.py" --lanes 3 --slow-lists "$HERE/check.d/slow-tests.d" --out-prefix "$SPLIT/$d" \
    "$HERE/../UITests/required-e1-$d.txt" >/dev/null 2>&1 || rc=$?
  expect "本物の required-e1-$d の一覧を3つに分けて通る" 0 0 "$rc"
  if out="$(python3 -I -c "$SPLIT_CHECK" "$HERE/../UITests/required-e1-$d.txt" "$HERE/check.d/slow-tests.d" "$SPLIT/$d-1.txt" "$SPLIT/$d-2.txt" "$SPLIT/$d-3.txt" 2>&1)"; then
    echo "ok: $d の分け方（${out}）"
  else
    echo "失敗: $d の分け方: $out" >&2; fails=$((fails + 1))
  fi
  rc=0; python3 "$HERE/split-tests.py" --lanes 3 --slow-lists "$HERE/check.d/slow-tests.d" --out-prefix "$SPLIT/again-$d" \
    "$HERE/../UITests/required-e1-$d.txt" >/dev/null 2>&1 || rc=$?
  same "同じ一覧は毎回同じに分かれる（${d}）" "$(cat "$SPLIT/$d"-[123].txt)" "$(cat "$SPLIT/again-$d"-[123].txt)"
done
printf 'IkesuE2ETests/S01PairingTests/testA\nIkesuE2ETests/S01PairingTests\nIkesuE2ETests/S03DecisionsTests/testB\n' > "$SPLIT/bad-shape.txt"
printf 'IkesuE2ETests/S01PairingTests/testA\nIkesuE2ETests/S01PairingTests/testA\n' > "$SPLIT/dup.txt"
printf 'IkesuE2ETests/S01PairingTests/testA\nIkesuE2ETests/S01PairingTests/testB\n' > "$SPLIT/one-class.txt"
printf 'IkesuE2ETests/S01PairingTests/testA\n' > "$SPLIT/one-line.txt"
for bad in bad-shape dup one-class; do
  rc=0; python3 "$HERE/split-tests.py" --lanes 2 --slow-lists "$HERE/check.d/slow-tests.d" --out-prefix "$SPLIT/$bad-out" "$SPLIT/$bad.txt" >/dev/null 2>&1 || rc=$?
  expect "一覧が違うと失敗する（${bad}）" 1 1 "$rc"
done
rc=0; python3 "$HERE/split-tests.py" --lanes 2 --slow-lists "$HERE/check.d/slow-tests.d" --out-prefix "$SPLIT/one-out" "$SPLIT/one-class.txt" >/dev/null 2>&1 || rc=$?
if [ -e "$SPLIT/one-out-1.txt" ] || [ -e "$SPLIT/one-out-2.txt" ]; then
  echo "失敗: クラスが足りないのに一覧を書いた" >&2; fails=$((fails + 1))
else echo "ok: クラスが足りなければ一覧を書かない"; fi
# 重さの決まり: 重いクラスから、今いちばん軽い列へ。A=300・B,C,D=100 なら、列1は A、列2は B・C・D（300 秒と 300 秒）。
GREEDY_SLOW="$SPLIT/greedy-slow"
mkdir -p "$GREEDY_SLOW"
printf 'T.A/a1\t300\tテスト用\nT.B/b1\t100\tテスト用\nT.C/c1\t100\tテスト用\nT.D/d1\t100\tテスト用\n' > "$GREEDY_SLOW/w.txt"
printf 'T/A/a1\nT/B/b1\nT/C/c1\nT/D/d1\n' > "$SPLIT/greedy.txt"
rc=0; python3 "$HERE/split-tests.py" --lanes 2 --slow-lists "$GREEDY_SLOW" --out-prefix "$SPLIT/greedy-out" "$SPLIT/greedy.txt" >/dev/null 2>&1 || rc=$?
expect "重さの決まり（重いクラスから、いちばん軽い列へ）が通る" 0 0 "$rc"
same "列1は A、列2は B・C・D" "T/A/a1 / T/B/b1,T/C/c1,T/D/d1" "$(grep -v '^#' "$SPLIT/greedy-out-1.txt" | paste -sd, - ) / $(grep -v '^#' "$SPLIT/greedy-out-2.txt" | paste -sd, - )"
rc=0; python3 "$HERE/split-tests.py" --lanes 2 --slow-lists "$HERE/check.d/slow-tests.d" --out-prefix "$SPLIT/none" "$SPLIT/missing.txt" >/dev/null 2>&1 || rc=$?
expect "読めない一覧は失敗する（traceback ではなく）" 1 1 "$rc"
rc=0; python3 "$HERE/split-tests.py" --lanes 5 --slow-lists "$HERE/check.d/slow-tests.d" --out-prefix "$SPLIT/five" "$SPLIT/greedy.txt" >/dev/null 2>&1 || rc=$?
expect "列の数がクラスより多ければ失敗する" 1 1 "$rc"
rc=0; python3 "$HERE/split-tests.py" --lanes 0 --slow-lists "$HERE/check.d/slow-tests.d" --out-prefix "$SPLIT/zero" "$SPLIT/greedy.txt" >/dev/null 2>&1 || rc=$?
expect "列の数が0なら失敗する" 1 1 "$rc"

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

# e2e/env.sh の e2e_exec_with_ctrl_c: 起こした側が Ctrl+C を無視していても（裏で起こしたシェルの子）、
# 相手のペインの命令は Ctrl+C を受ける。対照: 通さずに起こすと、無視を引き継ぐ。
SHOW_SIGINT='import signal; print(signal.getsignal(signal.SIGINT) == signal.SIG_IGN)'
same "対照: 無視している親からそのまま起こすと、Ctrl+C を無視する" "True" \
  "$( trap '' INT; python3 -I -c "$SHOW_SIGINT" )"
same "無視している親から e2e_exec_with_ctrl_c で起こすと、Ctrl+C を受ける" "False" \
  "$( trap '' INT; . "$HERE/../e2e/env.sh"; e2e_exec_with_ctrl_c python3 -I -c "$SHOW_SIGINT" )"

# e2e/run.sh の install_relay: 2つ同時に呼んでも、部品の導入は1回だけ。導入の失敗は伝わる。途中で切れたフォルダは入れ直す。
INSTALL="$SCRATCH/install"
mkdir -p "$INSTALL/bin" "$INSTALL/relay/node_modules"
printf '#!/bin/bash\necho start >> "%s/log"\nsleep 0.5\n[ "${NPM_RC:-0}" = 0 ] && : > node_modules/.package-lock.json\necho end >> "%s/log"\nexit "${NPM_RC:-0}"\n' "$INSTALL" "$INSTALL" > "$INSTALL/bin/npm"
chmod +x "$INSTALL/bin/npm"
sed -n '/^install_relay()/,/^}/p' "$HERE/../e2e/run.sh" > "$INSTALL/fn.sh"
printf 'install_relay "$1" "$2"\n' >> "$INSTALL/fn.sh"
install_once() { PATH="$INSTALL/bin:$PATH" bash "$INSTALL/fn.sh" "$INSTALL/relay" "$INSTALL/lock"; }
rc=0; NPM_RC=7 install_once || rc=$?
expect "中継の部品の導入の失敗が伝わる" 7 7 "$rc"
: > "$INSTALL/log"
install_once & first=$!
rc=0; install_once || rc=$?
wait "$first" || rc=$?
expect "同時に2つ呼んでも、両方が通る" 0 0 "$rc"
same "同時に2つ呼んでも、導入は1回だけ（途中で切れたフォルダは入れ直す）" "start end" "$(tr '\n' ' ' < "$INSTALL/log" | sed 's/ $//')"

# e2e/run.sh の start_relay: 点検用のポート（inspector）も列ごとに分ける。決めないと、どの列も 9229 を取り合う。
RELAY_T="$SCRATCH/start-relay"
mkdir -p "$RELAY_T/repo/apps/relay"
printf '#!/bin/bash\necho "$@"\n' > "$RELAY_T/wrangler"
chmod +x "$RELAY_T/wrangler"
for port in 8797 8807; do
  (
    eval "$(sed -n '/^inspector_port()/p;/^start_relay()/,/^}/p' "$HERE/../e2e/run.sh")"
    record_pid() { wait "$2"; }
    wait_until() { :; }
    T="$RELAY_T" REPO="$RELAY_T/repo" NODE_DIR=/usr/bin RELAY_WRANGLER="$RELAY_T/wrangler" RELAY_PORT="$port"
    start_relay
  )
done
same "2つの列の中継は、点検用のポートも違う" "8797:8799 8807:8809" \
  "$(sed -E 's/.*--port ([0-9]+) --inspector-port ([0-9]+) .*/\1:\2/' "$RELAY_T/wrangler.log" | tr '\n' ' ' | sed 's/ $//')"

# e2e/run.sh の観測の命令: 「無い」と「見られない」を見分ける
OBS="$SCRATCH/observe"
mkdir -p "$OBS/a"
printf 'x\n画面を開きました\n画面を開きました\n' > "$OBS/a-bridge.log"
printf 'none\n' > "$OBS/b-bridge.log"
printf 'hello' > "$OBS/a/f.txt"
{
  printf 'die() { echo "失敗: $*" >&2; exit 1; }\ncheck_pc() { printf "%%s" "$1" | tr AB ab; }\nT="%s"\n' "$OBS"
  sed -n '/^count_lines()/,/^}/p;/^cmd_screen_opens()/,/^}/p;/^cmd_relay_requests()/p;/^cmd_read()/,/^}/p' "$HERE/../e2e/run.sh"
  printf '"$@"\n'
} > "$OBS/fn.sh"
observe() { local rc=0 out; out="$(bash "$OBS/fn.sh" "$@" 2>/dev/null)" || rc=$?; echo "$rc $out"; }
same "開いた記録の数を読む" "0 2" "$(observe cmd_screen_opens A)"
same "開いた記録が1行も無ければ 0 の1行だけ" "0 0" "$(observe cmd_screen_opens B)"
same "記録そのものが無ければ失敗（0 にしない）" "1 " "$(observe cmd_relay_requests)"
same "ファイルを読む" "0 hello" "$(observe cmd_read A f.txt)"
same "ファイルが無い時だけ 44" "44 " "$(observe cmd_read A none.txt)"
same "読めないパスは 44 にしない" "1 " "$(observe cmd_read A ../x)"

# e2e/run.sh の kill_named: 一時停止中（SIGSTOP）の相手も、強制終了を待たずに、TERM で終わる
KILLDIR="$SCRATCH/kill-named"
mkdir -p "$KILLDIR/pid"
cat > "$KILLDIR/child.py" <<'CHILD'
import signal, sys, time
def bye(*_):
    open(sys.argv[1] + "/term-seen", "w").close(); sys.exit(0)
signal.signal(signal.SIGTERM, bye)
open(sys.argv[1] + "/ready", "w").close()
time.sleep(60)
CHILD
{
  printf 'T="%s"; cd "$T"\n' "$KILLDIR"
  sed -n '/^kill_named()/,/^}/p' "$HERE/../e2e/run.sh"
  printf 'set -m; python3 -I "$T/child.py" "$T" & echo $! > pid/x; set +m\nfor i in $(seq 100); do [ -e ready ] && break; sleep 0.1; done\nkill -STOP "$(cat pid/x)"; kill_named x\n'
} > "$KILLDIR/fn.sh"
bash "$KILLDIR/fn.sh" >/dev/null 2>&1 || true
if [ -e "$KILLDIR/term-seen" ]; then echo "ok: 一時停止中の相手も TERM で終わる"; else echo "失敗: 一時停止中の相手が TERM を受けずに強制終了された" >&2; fails=$((fails + 1)); fi

# 画面がロックされている間は、Mac で流す試験を始めない（守りつきのファイルを開けず、コードの間違いに見える落ち方をする）
LOCKDIR="$SCRATCH/lock"
mkdir -p "$LOCKDIR"
screen_check() {  # ioreg が返す中身
  printf '#!/bin/bash\ncat <<X\n%s\nX\n' "$1" > "$LOCKDIR/ioreg"
  chmod +x "$LOCKDIR/ioreg"
  PATH="$LOCKDIR:$PATH" bash -c 'set -euo pipefail; . "$1"; require_unlocked_screen' _ "$HERE/check-lib.sh" 2>&1
}
rc=0; out="$(screen_check $'<key>CGSSessionScreenIsLocked</key>\n<true/>')" || rc=$?
expect "画面がロックされている間は始めない" 1 1 "$rc"
case "$out" in *ロックされている*) echo "ok: ロックが理由だと言う" ;; *) echo "失敗: 理由を言わない: $out" >&2; fails=$((fails + 1)) ;; esac
rc=0; screen_check $'<key>CGSSessionScreenIsLocked</key>\n<false/>' >/dev/null || rc=$?
expect "ロックされていなければ進む" 0 0 "$rc"
rc=0; screen_check '<key>IOKitBuildVersion</key>' >/dev/null || rc=$?
expect "値が無い Mac（CI）でも進む" 0 0 "$rc"
for n in k1 k2 k3; do
  if grep -q '^require_unlocked_screen$' "$HERE/check.d/$n.sh"; then echo "ok: $n は先に画面のロックを見る"; else echo "失敗: $n が画面のロックを見ない" >&2; fails=$((fails + 1)); fi
done

same "本物の xcrun・xcodebuild を1回も呼ばない" "" "$(cat "$REAL_CALLS")"

if [ "$fails" -ne 0 ]; then
  echo "check.sh の試験: $fails 件失敗" >&2
  exit 1
fi
echo "check.sh の試験: 全部通った"
