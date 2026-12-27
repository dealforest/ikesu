# E1 の共通の関数（直接は実行しない）。e1-iphone・e1-ipad・e1-final が、check-lib.sh と _project.sh の後に読む。
# 作業の場所は $CHECK_IOS（check.sh が cd する）。パスは相対で書く（rm・mkdir の決まり）。

# 端末1台ぶんの結果だけを消す（ほかの端末・保存の分離の結果は消さない）。引数: iphone か ipad
e1_clean_device() {
  rm -f ".build/e1-$1.done" .build/ikesu-e1-*-"$1".calm
  rm -rf ".build/ui-$1.xcresult" ".build/ui-$1-1.xcresult" ".build/ui-$1-2.xcresult" ".build/ui-$1-3.xcresult" ".build/app-$1.xcresult"
}

# 保存の分離の結果を消す
e1_clean_keychain() {
  rm -rf .build/keychain-write.xcresult .build/keychain-read.xcresult
}

# 4つの結果（ui・app の iPhone と iPad）が全部あり、どちらの端末も最後まで通った印（e1_device_run が付ける）があるか。
# 結果のフォルダは、試験や片付けで落ちた列でも残るので、あるだけでは足りない。無いものの名前を出して失敗する。引数: 結果の置き場
e1_require_results() {
  local dir="$1" n missing=""
  for n in ui-iphone app-iphone ui-ipad app-ipad; do
    [ -d "$dir/$n.xcresult" ] || missing="$missing $dir/$n.xcresult"
  done
  for n in e1-iphone e1-ipad; do
    [ -f "$dir/$n.done" ] || missing="$missing $dir/$n.done"
  done
  if [ -n "$missing" ]; then
    echo "失敗: 結果が足りない:${missing}（先に e1-iphone・e1-ipad を流す）" >&2
    return 1
  fi
}

# 立てた相手を止めて消す（立てていなければ何もしない。2回呼んでも同じ）。止められなければ失敗で返し、場所を覚えたままにする
# （終わりの trap が、もう一度試せる）。試験用の鍵の入った一時フォルダが残っていないことまで見る。
E1_HOST_DIR=""
E1_HOST_RECORD=""   # 相手の場所の控え（run.sh が、場所を作った時に書く）
e1_stop_host() {
  # 立てている途中で止められた時は、控えから場所を知る
  if [ -z "$E1_HOST_DIR" ] && [ -n "$E1_HOST_RECORD" ] && [ -s "$E1_HOST_RECORD" ]; then
    E1_HOST_DIR="$(cat "$E1_HOST_RECORD")"
  fi
  [ -n "$E1_HOST_DIR" ] || return 0
  local dir="$E1_HOST_DIR" rc=0
  if [ ! -d "$dir" ]; then   # もう無い（立てるのに失敗した時は、run.sh が自分で消している）
    E1_HOST_DIR=""
    [ -z "$E1_HOST_RECORD" ] || rm -f "$E1_HOST_RECORD"
    return 0
  fi
  IKESU_E2E_DIR="$dir" env -u BASH_ENV -u ENV "$CHECK_IOS/e2e/run.sh" --stop || rc=$?
  if [ "$rc" -ne 0 ] || [ -d "$dir" ]; then
    echo "失敗: UI テストの相手を止められない（終了 ${rc}）。残った場所: $dir" >&2
    return 1
  fi
  E1_HOST_DIR=""
  [ -z "$E1_HOST_RECORD" ] || rm -f "$E1_HOST_RECORD"
}

# S13 が選ぶファイルを、端末の「ファイル」の「この iPhone 内」（iPad では「この iPad 内」）に1つ置く。端末が起動した後に呼ぶ。引数: 端末の名前
# 同じ名前の物が前からあれば、上書きせずに失敗する（中身が、置く物と同じ1行の時だけは、前の回の消し残しとして使う）。
E1_UPLOAD=""   # この回に置いたファイル（終わりに e1_remove_upload が消す）
E1_UPLOAD_TEXT="ikesu-s13-upload"
e1_place_upload() {
  local groups dir file
  groups="$(xcrun simctl get_app_container "$1" com.apple.DocumentsApp groups)" || return 1
  dir="$(awk -F'\t' '$1 == "group.com.apple.FileProvider.LocalStorage" { print $2 }' <<< "$groups")"
  if [ -z "$dir" ] || [ ! -d "$dir" ]; then
    echo "失敗: 端末の「ファイル」の置き場が分からない: $1" >&2
    return 1
  fi
  file="$dir/File Provider Storage/s13-upload.txt"
  ( cd "$dir" && mkdir -p "File Provider Storage" ) || return 1
  if ! ( set -C; printf '%s\n' "$E1_UPLOAD_TEXT" > "$file" ) 2>/dev/null; then   # set -C = 前からある物には書かない
    if [ -L "$file" ] || [ ! -f "$file" ] || [ "$(cat "$file")" != "$E1_UPLOAD_TEXT" ]; then
      echo "失敗: 端末の「ファイル」に、同じ名前の別の物がある（上書きしない）: $file" >&2
      return 1
    fi
  fi
  E1_UPLOAD="$file"
}

# この回に置いたファイルを消す（置いていなければ、何もしない）
e1_remove_upload() {
  [ -n "$E1_UPLOAD" ] || return 0
  rm -f "$E1_UPLOAD" || return 1
  E1_UPLOAD=""
}

# 作った物の控え。作った端末の UDID と相手の場所を、作った時に1つずつファイルへ書き、消せたらファイルも消す。
# 名前の頭は、作った実行のプロセスの番号。強制終了などで片付けが走らなかった物を、e1_reclaim が控えから消す。
# 端末を名前で探して消さない: 同じ Mac の別の作業場所で流れている試験の端末や、利用者の端末を消すため。
E1_OWNED=".build/e1-owned"
E1_OWNER="${E1_OWNER:-$$}"
# 作る端末の名前の前置き。実行ごとに違う名前にする（別の作業場所で同時に流しても重ならない）
E1_DEVICE_PREFIX="ikesu-e1-$E1_OWNER-"
E1_LANE_UDID=""   # この列が作った端末の UDID（終わりに e1_lane_finish が消す）
E1_LANE_PIDS=""   # 立てた列のプロセス（利用者に止められた時に、まとめて止める）

# 端末を止めて消す（止まっていても消す）。消せなければ失敗。引数: UDID
e1_drop_device() {
  xcrun simctl shutdown "$1" >/dev/null 2>&1 || true   # もう止まっていれば、エラーになるが構わない
  if ! xcrun simctl delete "$1"; then
    echo "失敗: 端末を消せない: $1" >&2
    return 1
  fi
  rm -f "$E1_OWNED"/*.udid."$1"
}

# 端末を作り、控えに書く。作った端末の UDID を標準出力へ。引数: 作る端末の名前, 端末の種類（利用者の端末の名前と同じ機種）
e1_new_device() {
  local udid
  mkdir -p "$E1_OWNED"
  if ! udid="$(xcrun simctl create "$1" "$2")"; then
    echo "失敗: 端末を作れない: $1（$2）" >&2
    return 1
  fi
  : > "$E1_OWNED/$E1_OWNER.udid.$udid"
  echo "$udid"
}

# 前の回の消し残しを、控えから片付ける。作った実行がまだ動いている物には触らない。消せない物があれば失敗（控えは残る）。
e1_reclaim() {
  local f base dir udid rc=0 devices=""
  for f in "$E1_OWNED"/*; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    if kill -0 "${base%%.*}" 2>/dev/null; then continue; fi
    case "$base" in
      *.host.*)
        dir="$(cat "$f")"
        case "$dir" in */ike.??????) ;; *) rm -f "$f"; continue ;; esac   # 相手の一時フォルダの形でなければ触らない
        echo "前の回の相手を片付ける: $dir"
        ( E1_HOST_DIR="$dir"; E1_HOST_RECORD="$f"; e1_stop_host ) || rc=1 ;;
      *.udid.*)
        udid="${base##*.udid.}"
        # 一覧を取れなかった時は、端末が無いのと取り違えない（控えを消すと、次から片付けられない）
        if [ -z "$devices" ] && ! devices="$(xcrun simctl list devices)"; then
          echo "失敗: 端末の一覧を取れない（控えは残す）: $udid" >&2
          devices=""
          rc=1
          continue
        fi
        if [[ "$devices" == *"($udid)"* ]]; then   # パイプで grep -q に渡さない（先に見つけて閉じると、書く側が落ちて「無い」になる）
          echo "前の回の端末を片付ける: $udid"
          e1_drop_device "$udid" || rc=1
        else
          rm -f "$f"
        fi ;;
    esac
  done
  return "$rc"
}

# 1列の後片付け（何度呼んでも同じ）: 置いたファイル・立てた相手・作った端末を消す。1つでも消せなければ失敗で返す。
e1_lane_finish() {
  local rc=0
  e1_remove_upload || rc=1
  e1_stop_host || rc=1
  if [ -n "$E1_LANE_UDID" ]; then
    if e1_drop_device "$E1_LANE_UDID"; then E1_LANE_UDID=""; else rc=1; fi
  fi
  return "$rc"
}

# 立てた列を止めて、終わるまで待つ（利用者に止められた時）。列の中の後片付けが走る。
e1_stop_lanes() {
  local p
  for p in $E1_LANE_PIDS; do kill "$p" 2>/dev/null || true; done
  wait || true
  E1_LANE_PIDS=""
}

# 必須の一覧を、3つの列に分ける（scripts/split-tests.py）。引数: 端末の部品名（iphone・ipad）
e1_split_lanes() {
  python3 "$CHECK_SCRIPTS/split-tests.py" --lanes 3 --slow-lists "$CHECK_SCRIPTS/check.d/slow-tests.d" \
    --out-prefix ".build/e1-$1-lane" "UITests/required-e1-$1.txt"
}

# この機種の端末が全部起動して、初めの準備（ウィジェット・壁紙・検索の索引など。1台で約10コアを1分ほど使う）が静まるまで待つ。
# 待たないと、4台の準備が重なり、各列の最初の試験だけが時間の上限を超える。約5分で静まらなければ、そのまま始める（合否は、試験とその時間で決まる）。
# 自分の端末だけを見ると、ほかの端末に CPU を取られて軽く見えた時に早く始めてしまうので、この実行が作った端末を全部足して見る（利用者の端末は数えない）。
# iPad は、起動から200秒ほどで一度軽くなった後、240〜310秒にもう一度重くなり（約10コア）、その後は3コアほどが400秒まで続く（4台で測った）。
# 一度目の軽い所で始めないよう、少し高めの境で、続けて5回見る。
# 先に静まったと見た列が印を置き、ほかの列もそれで始める（始めた列の試験の重さで、残りの列が待ち続けないように）。引数: 端末の名前
E1_LANES=4          # 同時に流す列の数（= この機種の端末の数）
E1_CALM_READS=90    # 見る回数の上限（3秒おき）
e1_wait_calm() {
  local mark=".build/${1%-*}.calm" udids f found used="?" calm=0 i
  local below=200 need=2   # 端末の処理の合計が below（%。100 で1コア）より小さい時が、need 回続けば、静か
  case "$1" in *-ipad-*) below=350; need=5 ;; esac
  for i in $(seq "$E1_CALM_READS"); do
    if [ -f "$mark" ]; then echo "端末が静まった: $1（ほかの列が見た）"; return 0; fi
    udids=""
    for f in "$E1_OWNED/$E1_OWNER".udid.*; do udids="$udids ${f##*.udid.}"; done
    # 1つ目の数は、起動している端末の数。2つ目は、その端末の処理の重さの合計
    found="$(ps -Ao pid,ppid,pcpu,command | awk -v udids="$udids" '
      BEGIN { n = split(udids, want, " ") }
      { cpu[$2] += $3 }
      /launchd_sim/ { for (k = 1; k <= n; k++) if (index($0, want[k])) root[$1] = 1 }
      END { for (r in root) { count++; sum += cpu[r] } printf "%d %d", count, sum }')"
    used="${found#* }"
    if [ "${found% *}" -ge "$E1_LANES" ] && [ "$used" -lt "$below" ]; then calm=$((calm + 1)); else calm=0; fi
    if [ "$calm" -ge "$need" ]; then : > "$mark"; echo "端末が静まった: $1（$i 回目）"; return 0; fi   # 1回だけ下がった所では始めない
    sleep 3
  done
  echo "端末が静まらないまま始める: $1（$used%）"
}

# UI の試験の支度（UI_TEST_PREPARE）。端末が起動した後・試験の前に、作った端末へ S13 のファイルを置き、
# 外付けキーを打った後も画面のキーボードを隠さないようにする（これが無いと前の状態に左右されて S6 が落ちる）。失敗したら試験を流さない。引数: 端末の名前
e1_prepare_ui() {
  e1_place_upload "$1" || return 1
  if ! xcrun simctl spawn "$1" defaults write com.apple.keyboard.preferences AutomaticMinimizationEnabled -bool false; then
    echo "失敗: 端末のキーボードの設定を書けない: $1" >&2
    return 1
  fi
  e1_wait_calm "$1"
}

# 3つの列の相手が使うポート（中継・HTTP・中継の点検用 = 中継の2つ後ろ。列2 は 10、列3 は 20 ずつ後ろ）が、1つも重ならないか。
# 起こす前の「空いているか」の確かめでは分からない（どちらの列も、まだ起きていない）
e1_check_ports() {
  local relay="${IKESU_IOS_E2E_RELAY_PORT:-8797}" http="${IKESU_IOS_E2E_HTTP_PORT:-8798}" port twice
  for port in "$relay" "$http"; do
    case "$port" in
      0*|*[!0-9]*) echo "失敗: ポートの番号は、頭に 0 の無い数字だけで書く: $port" >&2; return 1 ;;
    esac
  done
  twice="$(printf '%s\n' "$relay" "$((relay + 2))" "$http" "$((relay + 10))" "$((relay + 12))" "$((http + 10))" \
    "$((relay + 20))" "$((relay + 22))" "$((http + 20))" | sort | uniq -d)"
  if [ -n "$twice" ]; then
    echo "失敗: 列の相手のポートが重なる: $(echo $twice)（IKESU_IOS_E2E_RELAY_PORT・IKESU_IOS_E2E_HTTP_PORT で変える）" >&2
    return 1
  fi
}

# UI テストの列（列1・列2・列3）。相手を立てて、分けた一覧で UI テストを流し、相手と作った端末を片付ける。
# 引数: 端末の部品名, 列の番号, 作る端末の種類（渡された端末の名前と同じ機種）, 分けた一覧, 相手のポートの増分（0 は今のまま）
# 端末は作った物（ikesu-e1-<実行の番号>-<d>-<列>）を使う。利用者の端末は、前の状態や残ったファイルに左右されるため使わない。
# 列は別のプロセスで流すので、E1_HOST_DIR・E1_UPLOAD・E1_LANE_UDID は列ごとの値になる。
e1_lane_ui() {
  local d="$1" lane="$2" make="$3" list="$4" offset="$5" device rc=0
  local relay="${IKESU_IOS_E2E_RELAY_PORT:-8797}" http="${IKESU_IOS_E2E_HTTP_PORT:-8798}"
  device="$E1_DEVICE_PREFIX$d-$lane"
  E1_HOST_DIR=""
  E1_HOST_RECORD="$CHECK_IOS/$E1_OWNED/$E1_OWNER.host.$d-$lane"
  E1_UPLOAD=""
  E1_LANE_UDID=""
  # 途中で失敗しても、利用者に止められても、相手・置いたファイル・作った端末を残さない（元の終わりの値は変えない）
  trap 'e1_lane_finish || true; exit 143' TERM
  trap 'e1_lane_finish || true; exit 130' INT
  trap 'e1_lane_finish || true' EXIT
  E1_LANE_UDID="$(e1_new_device "$device" "$make")" || rc=1
  if [ "$rc" -eq 0 ]; then
    # 相手のポートは、列ごとに分ける（同じポートでは立てられない）
    # 片付けが見る名前へ直に受ける（別の名前で受けてから写すと、その間に止められた時に相手が残る）
    E1_HOST_DIR="$(IKESU_IOS_E2E_RELAY_PORT=$((relay + offset)) IKESU_IOS_E2E_HTTP_PORT=$((http + offset)) \
      IKESU_E2E_RECORD="$E1_HOST_RECORD" env -u BASH_ENV -u ENV "$CHECK_IOS/e2e/run.sh" --env-only)" || rc=1
  fi
  if [ "$rc" -eq 0 ]; then
    export IKESU_E2E_DIR="$E1_HOST_DIR"
    export TEST_RUNNER_IKESU_E2E_DIR="$E1_HOST_DIR"
    UI_TEST_PREPARE=e1_prepare_ui UI_TEST_ALLOWANCE=180 \
      run_ui_tests ".build/ui-$d-$lane.xcresult" "$device" "$list" || rc=$?
  fi
  if ! e1_lane_finish && [ "$rc" -eq 0 ]; then rc=1; fi
  return "$rc"
}

# アプリの単体試験と軽い UI テストの列（列4）。相手は要らない。作った端末は終わりに消す。
# 引数: 端末の部品名, 作る端末の名前, 端末の種類
e1_lane_app() {
  local d="$1" device="$2" make="$3" rc=0
  E1_LANE_UDID=""
  trap 'e1_lane_finish || true; exit 143' TERM
  trap 'e1_lane_finish || true; exit 130' INT
  trap 'e1_lane_finish || true' EXIT
  E1_LANE_UDID="$(e1_new_device "$device" "$make")" || rc=1
  if [ "$rc" -eq 0 ]; then
    UI_TEST_PREPARE=e1_wait_calm run_ui_tests ".build/app-$d.xcresult" "$device" .build/app-classes.txt "UITests/required-a1-$d.txt" || rc=$?
  fi
  if ! e1_lane_finish && [ "$rc" -eq 0 ]; then rc=1; fi
  return "$rc"
}

# 1台ぶんの E1: 一覧を3つに分け、列1〜列3（UI テスト。別の相手・別の端末）と列4（アプリの単体試験と軽い UI テスト）を同時に流す。
# 4つとも終わるまで待ち、記録を順に出してから判定する（1つが落ちても、ほかの結果も残す）。
# 引数: 端末の部品名（iphone・ipad）、端末の名前。1つでも失敗したら失敗で返す。
e1_device_run() {
  local d="$1" device="$2" lane rc=0 r1=0 r2=0 r3=0 r4=0 p1 p2 p3 p4
  e1_check_ports || return 1
  e1_clean_device "$d"
  e1_reclaim || return 1
  build_ui_tests "$device" || return 1
  e1_split_lanes "$d" || return 1

  trap 'e1_stop_lanes; exit 143' TERM
  trap 'e1_stop_lanes; exit 130' INT
  ( e1_lane_ui "$d" 1 "$device" ".build/e1-$d-lane-1.txt" 0 ) > ".build/e1-$d-1.log" 2>&1 &
  p1=$!
  ( e1_lane_ui "$d" 2 "$device" ".build/e1-$d-lane-2.txt" 10 ) > ".build/e1-$d-2.log" 2>&1 &
  p2=$!
  ( e1_lane_ui "$d" 3 "$device" ".build/e1-$d-lane-3.txt" 20 ) > ".build/e1-$d-3.log" 2>&1 &
  p3=$!
  ( e1_lane_app "$d" "$E1_DEVICE_PREFIX$d-4" "$device" ) > ".build/e1-$d-4.log" 2>&1 &
  p4=$!
  E1_LANE_PIDS="$p1 $p2 $p3 $p4"
  wait "$p1" || r1=$?
  wait "$p2" || r2=$?
  wait "$p3" || r3=$?
  wait "$p4" || r4=$?
  E1_LANE_PIDS=""
  trap - TERM INT
  rm -f ".build/$E1_DEVICE_PREFIX$d.calm"

  cat ".build/e1-$d-1.log" ".build/e1-$d-2.log" ".build/e1-$d-3.log" ".build/e1-$d-4.log"
  if [ "$r1" -ne 0 ] || [ "$r2" -ne 0 ] || [ "$r3" -ne 0 ] || [ "$r4" -ne 0 ]; then
    echo "失敗: 列の終了 列1=$r1 列2=$r2 列3=$r3 列4=$r4" >&2
    rc=1
  fi

  # UI テストの3つの結果を1つにして、分ける前の必須の一覧と比べる（分け方で抜けた試験は、ここで落ちる）
  if [ "$r1" -eq 0 ] && [ "$r2" -eq 0 ] && [ "$r3" -eq 0 ]; then
    if xcrun xcresulttool merge ".build/ui-$d-1.xcresult" ".build/ui-$d-2.xcresult" ".build/ui-$d-3.xcresult" --output-path ".build/ui-$d.xcresult"; then
      check_result ".build/ui-$d.xcresult" "UITests/required-e1-$d.txt" || rc=1
    else
      echo "失敗: UI テストの結果を合わせられない" >&2
      rc=1
    fi
  fi
  if [ "$r4" -eq 0 ]; then
    check_result ".build/app-$d.xcresult" .build/app-classes.txt "UITests/required-a1-$d.txt" || rc=1
  fi
  # 試験・一覧の確かめ・片付けの全部が通った時だけ、最後まで通った印を付ける（e1-final が見る）
  if [ "$rc" -eq 0 ]; then : > ".build/e1-$d.done"; fi
  return "$rc"
}

# 保存の分離の1回: 構成（UITest か Debug）・結果の場所・一覧（1行1試験）。iPhone のシミュレータで流す。
# 流す試験の指定は一覧から作る（only_testing_args）。失敗したら失敗で返す。
e1_keychain_run() {
  local config="$1" result="$2" list="$3" args_text line args=() rc=0
  args_text="$(only_testing_args "$list")" || return 1
  while IFS= read -r line; do args+=("$line"); done <<< "$args_text"
  rm -rf "$result"
  boot_device "$IPHONE" || return 1
  xcodebuild test \
    -project Ikesu.xcodeproj -scheme Ikesu -configuration "$config" \
    -destination "platform=iOS Simulator,name=$IPHONE" \
    -resultBundlePath "$result" \
    -collect-test-diagnostics never \
    -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 60 \
    -maximum-test-execution-time-allowance 60 \
    CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- \
    "${args[@]}" || rc=$?
  return "$rc"
}
