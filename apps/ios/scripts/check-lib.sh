# check.d の名前から読み込む共通の関数（直接は実行しない）。
# 使うのは CHECK_IOS・CHECK_REPO・CHECK_SCRIPTS（check.sh が決めて渡す）。

# 試験の時間の一覧に渡す引数。CI では記録だけにする（設計 9章「試験の時間」）。
duration_args() {
  if [ "${CI:-}" = true ]; then
    printf '%s\n' --record-only
  fi
}

# Go の相手（peer.go）を1回だけビルドし、IKESU_GO_PEER に入れる（設計 9.2）。
# IKESU_SKIP_GO_INTEROP=1 のときだけ飛ばす。go が無ければ失敗。
build_go_peer() {
  if [ "${IKESU_SKIP_GO_INTEROP:-}" = 1 ]; then
    return 0
  fi
  command -v go >/dev/null 2>&1 || { echo "失敗: go が無い（Go の相手をビルドできない）" >&2; return 1; }
  (cd "$CHECK_REPO" && go build -o "$CHECK_IOS/.build/gopeer" ./apps/android/app/src/test/testdata/peer.go)
  export IKESU_GO_PEER="$CHECK_IOS/.build/gopeer"
}

# 画面がロックされている間の Mac は、守りつき（FileProtectionType.complete）のファイルを開かせない（Operation not permitted）。
# 写真・動画の置き場の試験が 100 件以上「一時ファイルを開けませんでした」で落ち、コードの間違いに見えるので、流す前に理由を言って失敗にする。
# 端末（シミュレータ）の中では開ける。CI の Mac にはこの値が無いので、そのまま進む。
require_unlocked_screen() {
  if ioreg -n Root -d1 -a 2>/dev/null | grep -A1 'CGSSessionScreenIsLocked' | grep -q '<true/>'; then
    echo "失敗: Mac の画面がロックされている。守りつきのファイルを開けず、置き場の試験が落ちる。ロックを外してから流す" >&2
    return 1
  fi
}

# 前の計測の結果（回数の記録と JSON）を消す。残っていると、今は無い試験が通した行まで数えてしまう。
clear_codecov() {
  [ -d "$CHECK_IOS/IkesuKit/.build" ] || return 0
  find "$CHECK_IOS/IkesuKit/.build" -path '*/codecov/*' \
    \( -name '*.json' -o -name '*.profraw' -o -name '*.profdata' \) -exec rm -f {} +
}

# カバレッジの JSON を $1 に書き出す。swift test が作る JSON は使わない: Xcode 27 の swift test は、
# 試験のターゲットごとに別の実体を作るが、JSON にはその1つに入っているソースしか出ない。
# まとめた回数の記録（default.profdata）に、全部のターゲットの実体を渡して、自分で書き出す。
export_codecov() {
  local out="$1" dir products bundle name
  local objects=()
  dir="$(dirname "$(swift test --package-path "$CHECK_IOS/IkesuKit" --show-codecov-path | tail -n 1)")"
  products="$(dirname "$dir")"
  for bundle in "$products"/*.xctest; do
    name="$(basename "$bundle" .xctest)"
    [ -f "$bundle/Contents/MacOS/$name" ] || { echo "失敗: 試験の実体が無い: $bundle" >&2; return 1; }
    objects+=(-object "$bundle/Contents/MacOS/$name")
  done
  xcrun llvm-cov export -instr-profile "$dir/default.profdata" "${objects[@]}" > "$out"
}

# IkesuKit のビルド（k1・k3 の共通）。
kit_build() {
  swift build --package-path "$CHECK_IOS/IkesuKit"
}

# IkesuKit の試験を1回流し、標準出力をログ（$1）に書く（k1・k3 の共通）。
# 残りの引数は swift test に渡す（k3 は --enable-code-coverage）。Go の相手を使わない試験は常に
# IkesuLinkProbeTests を除く（本物の中継が要るため）。
kit_test() {
  local log="$1"
  shift
  swift test --package-path "$CHECK_IOS/IkesuKit" --skip IkesuLinkProbeTests "$@" 2>&1 | tee "$log"
}

# 検査の道具そのものの試験（k1・k3 の共通）。先に流し、最後の判定で止まってもログに残る。
tool_tests() {
  python3 "$CHECK_SCRIPTS/test_coverage.py"
  python3 "$CHECK_SCRIPTS/test_durations.py"
  bash "$CHECK_SCRIPTS/test_check.sh"
}
