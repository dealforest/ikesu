# E1 の共通の関数（直接は実行しない）。e1-iphone・e1-ipad・e1-final が、check-lib.sh と _project.sh の後に読む。
# 作業の場所は $CHECK_IOS（check.sh が cd する）。パスは相対で書く（rm・mkdir の決まり）。

# 端末1台ぶんの結果だけを消す（ほかの端末・保存の分離の結果は消さない）。引数: iphone か ipad
e1_clean_device() {
  rm -rf ".build/ui-$1.xcresult" ".build/app-$1.xcresult"
}

# 保存の分離の結果を消す
e1_clean_keychain() {
  rm -rf .build/keychain-write.xcresult .build/keychain-read.xcresult
}

# 4つの結果（ui・app の iPhone と iPad）が全部あるか。無いものの名前を出して失敗する。引数: 結果の置き場
e1_require_results() {
  local dir="$1" n missing=""
  for n in ui-iphone app-iphone ui-ipad app-ipad; do
    [ -d "$dir/$n.xcresult" ] || missing="$missing $dir/$n.xcresult"
  done
  if [ -n "$missing" ]; then
    echo "失敗: 結果が足りない:${missing}（先に e1-iphone・e1-ipad を流す）" >&2
    return 1
  fi
}

# 立てた相手を止めて消す（立てていなければ何もしない。2回呼んでも同じ）。止められなければ失敗で返し、場所を覚えたままにする
# （終わりの trap が、もう一度試せる）。試験用の鍵の入った一時フォルダが残っていないことまで見る。
E1_HOST_DIR=""
e1_stop_host() {
  [ -n "$E1_HOST_DIR" ] || return 0
  local dir="$E1_HOST_DIR" rc=0
  IKESU_E2E_DIR="$dir" env -u BASH_ENV -u ENV "$CHECK_IOS/e2e/run.sh" --stop || rc=$?
  if [ "$rc" -ne 0 ] || [ -d "$dir" ]; then
    echo "失敗: UI テストの相手を止められない（終了 ${rc}）。残った場所: $dir" >&2
    return 1
  fi
  E1_HOST_DIR=""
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

# 1台ぶんの E1: 相手を立てる → UI テスト（本物の相手が要る試験）→ アプリの単体試験と軽い UI テスト → 相手を止める。
# 引数: 端末の部品名（iphone・ipad）、端末の名前。1つでも失敗したら、そこで止めて失敗で返す。
e1_device_run() {
  local d="$1" device="$2" T rc=0
  e1_clean_device "$d"
  build_ui_tests "$device" || return 1
  T="$(env -u BASH_ENV -u ENV "$CHECK_IOS/e2e/run.sh" --env-only)" || return 1
  E1_HOST_DIR="$T"
  # 途中で失敗しても、期限や利用者に止められても、相手を残さない
  trap 'e1_remove_upload || true; e1_stop_host || true' EXIT   # 元の失敗の値を変えない
  export IKESU_E2E_DIR="$T"
  export TEST_RUNNER_IKESU_E2E_DIR="$T"
  UI_TEST_PREPARE=e1_place_upload UI_TEST_ALLOWANCE=180 \
    run_ui_tests ".build/ui-$d.xcresult" "$device" "UITests/required-e1-$d.txt" || rc=$?
  if [ "$rc" -eq 0 ]; then
    check_result ".build/ui-$d.xcresult" "UITests/required-e1-$d.txt" || rc=$?
  fi
  if [ "$rc" -eq 0 ]; then
    run_ui_tests ".build/app-$d.xcresult" "$device" .build/app-classes.txt "UITests/required-a1-$d.txt" || rc=$?
  fi
  if [ "$rc" -eq 0 ]; then
    check_result ".build/app-$d.xcresult" .build/app-classes.txt "UITests/required-a1-$d.txt" || rc=$?
  fi
  # 試験が通っても、相手を止められなければ失敗にする（試験の失敗があれば、その値を残す）
  if ! e1_remove_upload && [ "$rc" -eq 0 ]; then rc=1; fi
  if ! e1_stop_host && [ "$rc" -eq 0 ]; then rc=1; fi
  unset IKESU_E2E_DIR TEST_RUNNER_IKESU_E2E_DIR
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
