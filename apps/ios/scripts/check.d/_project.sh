# check.d の名前（a1・a1-ipad・r1・e1-*）が最初に読み込む共通の関数（直接は実行しない）。
# 使うのは CHECK_IOS・CHECK_REPO・CHECK_SCRIPTS（check.sh が決めて渡す）。
# 呼ぶ時の作業の場所は $CHECK_IOS（check.sh が cd する）。パスは相対で書く（rm・mkdir の決まり）。

# 流す端末は名前で決める（番号は Mac ごとに違う）。
IPHONE="iPhone 18 Pro"
IPAD="iPad Pro 13-inch (M5)"
IPAD_MINI="iPad mini (A17 Pro)"

# Ikesu.xcodeproj を消して、project.yml から作り直す（生成物はコミットしない。古いものは試験の増減を反映しない）。
regenerate_project() {
  rm -rf Ikesu.xcodeproj
  /opt/homebrew/bin/xcodegen generate --spec project.yml >/dev/null
}

# アプリの単体試験の一覧を作る: AppTests/ の *Tests.swift のファイル名（= クラス名）から
# IkesuAppTests/<クラス> の行を .build/app-classes.txt に書く。KeychainIsolationTests は除く（e1-final が、2つの構成で専用に流す）。
app_test_classes() {
  mkdir -p .build
  : > .build/app-classes.txt
  local f name
  for f in AppTests/*Tests.swift; do
    [ -f "$f" ] || continue
    name="$(basename "$f" .swift)"
    [ "$name" = KeychainIsolationTests ] && continue
    echo "IkesuAppTests/$name" >> .build/app-classes.txt
  done
  if [ ! -s .build/app-classes.txt ]; then
    echo "失敗: アプリの単体試験のクラスが1つも無い（AppTests/*Tests.swift）" >&2
    return 1
  fi
}

# 一覧（複数）から、流す試験の指定（-only-testing:…）を1行ずつ標準出力に出す。
# 行の形: 「ターゲット/クラス/試験」の3つは、どの一覧でも通す。「IkesuAppTests/クラス」の2つは、
# 作った一覧（…/.build/app-classes.txt）でだけ通す。それ以外・空の一覧は失敗する。
only_testing_args() {
  local list line slashes parts a b c count bad=0
  if [ "$#" -eq 0 ]; then
    echo "失敗: 一覧が渡されていない" >&2
    return 1
  fi
  for list in "$@"; do
    count=0
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"
      case "$line" in ''|'#'*) continue ;; esac
      slashes="${line//[^\/]/}"
      parts=$(( ${#slashes} + 1 ))
      IFS=/ read -r a b c <<< "$line"
      if [ "$parts" -eq 3 ] && [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ]; then
        printf -- '-only-testing:%s\n' "$line"
        count=$((count + 1))
      elif [ "$parts" -eq 2 ] && [[ "$list" == *.build/app-classes.txt ]] && [ "$a" = IkesuAppTests ] && [ -n "$b" ]; then
        printf -- '-only-testing:%s\n' "$line"
        count=$((count + 1))
      else
        echo "失敗: 一覧の形が違う（ターゲット/クラス/試験 の3つが要る）: $list: $line" >&2
        bad=$((bad + 1))
      fi
    done < "$list"
    if [ "$count" -eq 0 ]; then
      echo "失敗: 流す試験が1つも無い（一覧が空）: $list" >&2
      bad=$((bad + 1))
    fi
  done
  [ "$bad" -eq 0 ]
}

# アプリと試験を1回だけビルドする（流すのは run_ui_tests。端末ごとにビルドし直さない）。引数: 端末の名前
# 試験は ad hoc の署名で流す（署名なしだと Keychain が使えない: errSecMissingEntitlement -34018。確かめた）。
build_ui_tests() {
  xcodebuild build-for-testing \
    -project Ikesu.xcodeproj -scheme Ikesu -configuration UITest \
    -destination "platform=iOS Simulator,name=$1" \
    CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-
}

# 端末を起動し終えるまで待つ。起動の途中で試験のアプリを入れると、iPad（iOS 27.0）では SpringBoard が壁紙の処理で落ち、
# アプリの場面（UIWindowScene）が無くなって試験が落ちる（落ちた記録の時刻が一致）。xcodebuild に起動を任せない。
# もう動いている端末も、起動の途中のことがあるので、同じように待つ。起動し終えなければ失敗する（試験を始めない）。
boot_device() {
  if ! xcrun simctl bootstatus "$1" -b >/dev/null; then
    echo "失敗: シミュレータが起動し終わらない: $1" >&2
    return 1
  fi
}
# 今動いている端末の一覧を1回読み、その中にあれば yes、無ければ no を書く。一覧を取れなければ失敗する（「動いていない」と取り違えると、利用者の端末を止める）
booted_state() {
  local list
  list="$(xcrun simctl list devices booted)" || { echo "失敗: 動いているシミュレータの一覧を取れない" >&2; return 1; }
  if grep -qF "$1 (" <<< "$list"; then echo yes; else echo no; fi
}

# UI テストと単体試験を、1台の端末で流す（先に build_ui_tests を呼ぶ）。引数: 結果の場所 端末の名前 一覧…（一覧は only_testing_args に渡すもの）。
# 固まった試験は 60秒で止める（分の単位の切り上げ。合否の時間は check-xcresult.py が見る）。長いシナリオを流す E1 だけ、UI_TEST_ALLOWANCE で延ばす。
# UI_TEST_PREPARE に関数の名前があれば、端末が起動した後・試験の前に、端末の名前を渡して呼ぶ（端末へファイルを置く時など。失敗したら試験を流さない）。
# -collect-test-diagnostics never は付ける（設計 9章「試験の時間」）。
run_ui_tests() {
  local result="$1" device="$2" only=() line args already booted=0 rc=0
  shift 2
  args="$(only_testing_args "$@")" || return 1   # 一覧がおかしければ、何も流さずに止める
  while IFS= read -r line; do only+=("$line"); done <<< "$args"
  rm -rf "$result"
  already="$(booted_state "$device")" || return 1   # 分からなければ、何も流さず、端末も触らない
  if [ "$already" = no ]; then booted=1; fi
  if ! boot_device "$device"; then
    if [ "$booted" -eq 1 ]; then xcrun simctl shutdown "$device" || true; fi
    return 1
  fi
  if [ -n "${UI_TEST_PREPARE:-}" ] && ! "$UI_TEST_PREPARE" "$device"; then
    if [ "$booted" -eq 1 ]; then xcrun simctl shutdown "$device" || true; fi
    return 1
  fi
  xcodebuild test-without-building \
    -project Ikesu.xcodeproj -scheme Ikesu -configuration UITest \
    -destination "platform=iOS Simulator,name=$device" \
    -resultBundlePath "$result" \
    -collect-test-diagnostics never \
    -test-timeouts-enabled YES \
    -default-test-execution-time-allowance "${UI_TEST_ALLOWANCE:-60}" \
    -maximum-test-execution-time-allowance "${UI_TEST_ALLOWANCE:-60}" \
    CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- \
    "${only[@]}" || rc=$?
  if [ "$booted" -eq 1 ]; then xcrun simctl shutdown "$device" || true; fi   # 自分で起動した端末だけ止める
  return "$rc"
}

# 結果を、必須の一覧と比べる（check-xcresult.py）。引数: 結果の場所 一覧…
check_result() {
  local result="$1" args=() list
  shift
  for list in "$@"; do args+=(--required "$list"); done
  # shellcheck disable=SC2046
  python3 "$CHECK_SCRIPTS/check-xcresult.py" --bundle "$result" "${args[@]}" $(duration_args)
}
