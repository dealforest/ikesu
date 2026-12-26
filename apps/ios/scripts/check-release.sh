#!/usr/bin/env bash
# 配布ビルドの検査（設計 9.4 の3）。1〜6 を全部流し、1つでも破っていれば最後に 1 で終わる。
# 読めない・動かない（ファイルが無い、道具が失敗した）は、その場で非 0 で終わる。
#
# 使い方: check-release.sh [--binary F] [--sim-binary F] [--device-build-log F] [--plist F]
#                          [--settings-file F] [--allowlist F]
# 省略すると、この作業フォルダで実際にビルドする（4〜6）。引数は、試験（test_check_release.sh）が
# ビルドの出力を差し替えて判定の文字だけを試すためのもの。
#
# 途中の失敗の扱い: この関数の中の文は、set -e で止まる。if・|| の中では止まらないので、
# そこでは rc を自分で見る。判定の違反は fail で数え、最後に 1 で終わる。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
cd "$ROOT"

OUT=.build/release-check
BIN=""; SIMBIN=""; DEVLOG=""; PLIST=""; SETTINGS=""; ALLOWLIST="$HERE/log-allowlist.txt"
while [ "$#" -gt 0 ]; do
  if [ "$#" -lt 2 ]; then echo "使い方が違う: $1 には値が要る" >&2; exit 2; fi
  case "$1" in
    --binary) BIN="$2" ;;
    --sim-binary) SIMBIN="$2" ;;
    --device-build-log) DEVLOG="$2" ;;
    --plist) PLIST="$2" ;;
    --settings-file) SETTINGS="$2" ;;
    --allowlist) ALLOWLIST="$2" ;;
    *) echo "使い方が違う: $1" >&2; exit 2 ;;
  esac
  shift 2
done

FAILS=0
fail() { # 番号 理由
  echo "失敗: [$1] $2" >&2
  FAILS=$((FAILS + 1))
}
show_hits() { # 一致の行を字下げして出す
  printf '%s\n' "$1" | sed 's/^/    /' >&2
}

# ---------------------------------------------------------------- 準備（ビルドと設定の読み込み）

mkdir -p "$OUT"
[ -f "$ALLOWLIST" ] || { echo "失敗: 許した一覧が無い: $ALLOWLIST" >&2; exit 1; }

if [ -z "$SETTINGS" ]; then
  SETTINGS="$OUT/release-settings.txt"
  rm -f "$SETTINGS"
  [ -f Ikesu.xcodeproj/project.pbxproj ] || { echo "失敗: Ikesu.xcodeproj が無い（check.sh r1 は先に作る）" >&2; exit 1; }
  xcodebuild -showBuildSettings -project Ikesu.xcodeproj -target Ikesu -configuration Release > "$SETTINGS"
fi

# 作る。失敗してもここでは止めない（できたものの有無で判定する）。今回の実行の結果だけを読むため、
# 前の製品は先に消す。DerivedData は残して、差分だけ作り直す。
build_device_release() {
  rm -rf "$OUT/device/Build/Products/Release-iphoneos"
  xcodebuild build -project Ikesu.xcodeproj -scheme Ikesu -configuration Release \
    -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO \
    -derivedDataPath "$OUT/device" > "$OUT/device-release.log" 2>&1 || return 0
}
build_sim_uitest() {
  rm -rf "$OUT/sim/Build/Products/UITest-iphonesimulator"
  xcodebuild build -project Ikesu.xcodeproj -scheme Ikesu -configuration UITest \
    -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO \
    -derivedDataPath "$OUT/sim" > "$OUT/sim-uitest.log" 2>&1 || return 0
}
build_device_uitest() {
  rm -f "$OUT/device-uitest.log"
  xcodebuild build -project Ikesu.xcodeproj -scheme Ikesu -configuration UITest \
    -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO \
    -derivedDataPath "$OUT/device-uitest" > "$OUT/device-uitest.log" 2>&1 || return 0
}

# 独立したビルドは2つまで同時に流す（重い物を3つ重ねない）。3つ目は、その後に流す。
if [ -z "$BIN" ]; then build_device_release & p_rel=$!; fi
if [ -z "$SIMBIN" ]; then build_sim_uitest & p_sim=$!; fi
if [ -n "${p_rel:-}" ]; then wait "$p_rel"; fi
if [ -n "${p_sim:-}" ]; then wait "$p_sim"; fi
if [ -z "$DEVLOG" ]; then
  DEVLOG="$OUT/device-uitest.log"
  build_device_uitest
fi
[ -n "$BIN" ] || BIN="$OUT/device/Build/Products/Release-iphoneos/Ikesu.app/Ikesu"
[ -n "$SIMBIN" ] || SIMBIN="$OUT/sim/Build/Products/UITest-iphonesimulator/Ikesu.app/Ikesu"
APPDIR="$(dirname "$BIN")"
[ -n "$PLIST" ] || PLIST="$APPDIR/Info.plist"

# ---------------------------------------------------------------- 検索の道具

# 配布するソース: App/ の TestHooks の外と、IkesuKit/Sources の Swift のファイル（相対パス・並べ替え）
shipped_files() {
  find App IkesuKit/Sources -type f -name '*.swift' -not -path 'App/TestHooks/*' | LC_ALL=C sort
}

# 配布するソースの中で、正規表現に当たる行を「ファイル:行:中身」で出す（一致が無ければ何も出さない）。
# $2 は除くファイルの glob（__none__ で除かない）、$3 は調べるファイルの glob（* で全部）。
# 読めない時は非 0 で終わる（grep の 2）。
scan() {
  local pat="$1" skip="$2" only="$3" files f rc=0
  local list=()
  files="$(shipped_files)"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    case "$f" in $skip) continue ;; esac
    case "$f" in $only) ;; *) continue ;; esac
    list+=("$f")
  done <<< "$files"
  [ "${#list[@]}" -gt 0 ] || return 0
  grep -HnE -- "$pat" "${list[@]}" || rc=$?
  if [ "$rc" -gt 1 ]; then echo "失敗: 読めない（grep の終了 ${rc}）" >&2; exit 1; fi
}

# ---------------------------------------------------------------- 1 ソース

check_1_sources() {
  local out f stripped
  out="$(scan '(IKESU_TEST_HOOKS|IKESU_HOOK_)' 'App/Composition/*' '*')"
  if [ -n "$out" ]; then fail 1a "試験用の差し込み口の名前が、App/Composition の外にある"; show_hits "$out"; fi

  out="$(scan 'allowInsecureLoopback' 'IkesuKit/Sources/IkesuProtocol/RelayURLPolicy.swift' '*')"
  if [ -n "$out" ]; then fail 1b "allowInsecureLoopback という名前が、RelayURLPolicy.swift の外にある"; show_hits "$out"; fi

  # 空白と改行を除いてから見る（allowInsecureLoopback: true の書き方が違っても、どこにあっても失敗）
  out=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    stripped="$(tr -d ' \t\r\n' < "$f")"
    if [[ "$stripped" =~ allowInsecureLoopback(:Bool)?[:=]true ]]; then out="$out$f"$'\n'; fi
  done <<< "$(shipped_files)"
  if [ -n "$out" ]; then fail 1c "allowInsecureLoopback を true にしている所が、配布するソースにある"; show_hits "$out"; fi

  out="$(scan 'ProcessInfo|(^|[^A-Za-z0-9_.])getenv\(|#if[[:space:]]+DEBUG' '__none__' 'IkesuKit/Sources/*')"
  if [ -n "$out" ]; then fail 1d "IkesuKit/Sources が、環境変数・DEBUG の条件を読んでいる"; show_hits "$out"; fi
}

# ---------------------------------------------------------------- 2 記録

check_2_records() {
  local out hits hit rest file lineno text content key
  out="$(scan '(^|[^A-Za-z0-9_.])(print|debugPrint|dump|NSLog)\(' '__none__' '*')"
  if [ -n "$out" ]; then fail 2a "print・debugPrint・dump・NSLog の呼び出しがある"; show_hits "$out"; fi

  hits="$(scan '(os_log\(|\.(debug|info|notice|log|warning|error|fault|critical|trace)\()' '__none__' '*')"
  while IFS= read -r hit; do
    [ -n "$hit" ] || continue
    case "$hit" in *'\('*) ;; *) continue ;; esac
    file="${hit%%:*}"; rest="${hit#*:}"; lineno="${rest%%:*}"; text="${rest#*:}"
    content="$(printf '%s' "$text" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    key="$file"$'\t'"$content"
    if ! grep -Fxq -- "$key" "$ALLOWLIST"; then
      fail 2b "記録の行に値を埋めている（許した一覧に無い）: $file:$lineno"
      show_hits "$hit"
    fi
  done <<< "$hits"
}

# ---------------------------------------------------------------- 3 設定

# 設定の1行の値を出す（NAME = 値）。行が無ければ非 0。
setting_line() {
  local line
  line="$(grep -m1 -E "^[[:space:]]*$1 = " "$2" || true)"
  [ -n "$line" ] || return 1
  printf '%s' "${line#*= }"
}

# 設定の本文（# と // で始まる行＝注釈を除く）。注釈の文字は、設定の値として数えない。
setting_body() {
  local body
  body="$(grep -vE '^[[:space:]]*(#|//)' "$1" || true)"
  printf '%s' "$body"
}

check_3_settings() {
  local f val bid ent body
  for f in project.yml Config/*.xcconfig; do
    if [ ! -f "$f" ]; then fail 3e "設定のファイルが読めない: $f"; continue; fi
    body="$(setting_body "$f")"
    if [ "$f" != Config/UITest.xcconfig ] && [[ "$body" == *IKESU_TEST_HOOKS* ]]; then
      fail 3a "IKESU_TEST_HOOKS が UITest 以外の設定にある: $f"
    fi
  done
  if [ ! -f Config/UITest.xcconfig ]; then
    fail 3b "Config/UITest.xcconfig が読めない"
  elif ! body="$(setting_body Config/UITest.xcconfig)" || [[ "$body" != *IKESU_TEST_HOOKS* ]]; then
    fail 3b "IKESU_TEST_HOOKS が UITest の設定に無い（Config/UITest.xcconfig）"
  fi

  # 値が空の設定は、xcodebuild が行を出さない（SWIFT_ACTIVE_COMPILATION_CONDITIONS など）。
  # 読めたかどうかは、必ず出る Bundle ID の行で確かめる。
  if ! bid="$(setting_line PRODUCT_BUNDLE_IDENTIFIER "$SETTINGS")" || [ -z "$bid" ]; then
    fail 3e "Release の設定が読めない（Bundle ID の行が無い）: $SETTINGS"
  elif [[ "$bid" == *.uitest ]]; then
    fail 3d "Release の Bundle ID が .uitest で終わっている: $bid"
  fi
  val="$(setting_line SWIFT_ACTIVE_COMPILATION_CONDITIONS "$SETTINGS" || true)"
  if [[ "$val" == *IKESU_TEST_HOOKS* ]]; then
    fail 3c "Release の構成で IKESU_TEST_HOOKS が有効になっている"
  fi
  ent="$(setting_line CODE_SIGN_ENTITLEMENTS "$SETTINGS" || true)"
  printf '%s' "$ent" > "$OUT/release-entitlements-path.txt"
}

# ---------------------------------------------------------------- 4 できたもの（実行ファイル）

# 文字列が、フォルダの中のどこかのファイルにあるか。一致したファイルの名前を出す（無ければ何も出さない）。
# 差し込み口の本体は、試験の構成では実行ファイルの外（Ikesu.debug.dylib）に入るので、アプリ全体を探す。
files_with() { # 文字列 フォルダ
  local rc=0 out
  out="$(grep -rlaF -- "$1" "$2")" || rc=$?
  if [ "$rc" -gt 1 ]; then echo "失敗: 読めない: $2" >&2; exit 1; fi
  printf '%s' "$out"
}

check_4_binaries() {
  local hit simapp
  if [ ! -f "$BIN" ]; then
    fail 4a "配布ビルドの実行ファイルが無い: ${BIN}（ログ: $OUT/device-release.log）"
  else
    hit="$(files_with IKESU_TEST_HOOKS_PRESENT_7f3a9c "$APPDIR")"
    if [ -n "$hit" ]; then fail 4a "配布のアプリの中に、試験用の差し込み口の目印がある"; show_hits "$hit"; fi
    hit="$(files_with IKESU_HOOK_ "$APPDIR")"
    if [ -n "$hit" ]; then fail 4b "配布のアプリの中に IKESU_HOOK_ の文字がある"; show_hits "$hit"; fi
  fi

  # 対照: 試験の構成のシミュレータ向けのアプリには目印が必ずある（探し方が効いている証拠）
  if [ ! -f "$SIMBIN" ]; then
    fail 4c "対照の実行ファイルが無い: ${SIMBIN}（ログ: $OUT/sim-uitest.log）"
    return 0
  fi
  simapp="$(dirname "$SIMBIN")"
  hit="$(files_with IKESU_TEST_HOOKS_PRESENT_7f3a9c "$simapp")"
  if [ -z "$hit" ]; then fail 4c "対照のアプリ（試験の構成）に目印が無い。探し方が効いていない: $simapp"; fi
}

# ---------------------------------------------------------------- 5 できたものの設定

# plist を XML にして、禁じた鍵があれば、その名前を空白で区切って出す。読めなければ非 0。
plist_banned_keys() {
  local file="$1" tmp="$OUT/plist-check.xml" k bad=""
  if ! plutil -convert xml1 -o "$tmp" "$file" >/dev/null 2>&1; then return 1; fi
  for k in NSAllowsLocalNetworking NSAllowsArbitraryLoads CFBundleURLTypes; do
    if grep -qF "<key>$k</key>" "$tmp"; then bad="$bad $k"; fi
  done
  printf '%s' "$bad"
}

check_5_plist_and_bundle() {
  local bad ent
  if ! bad="$(plist_banned_keys App/Info.plist)"; then
    fail 5a "App/Info.plist が読めない"
  elif [ -n "$bad" ]; then
    fail 5a "App/Info.plist に禁じた鍵がある:$bad"
  fi

  if [ ! -f "$PLIST" ]; then
    fail 5b "できた Info.plist が無い: $PLIST"
  elif ! bad="$(plist_banned_keys "$PLIST")"; then
    fail 5b "できた Info.plist が読めない: $PLIST"
  elif [ -n "$bad" ]; then
    fail 5b "できた Info.plist に禁じた鍵がある:$bad"
  fi

  ent="$(cat "$OUT/release-entitlements-path.txt")"
  if [ -n "$ent" ]; then
    if [ ! -f "$ent" ]; then
      fail 5c "権利のファイルが読めない: $ent"
    elif grep -qF 'com.apple.developer.associated-domains' "$ent" || grep -qF 'com.apple.security.application-groups' "$ent"; then
      fail 5c "権利のファイルに Associated Domains か App Groups がある: $ent"
    fi
  fi

  if [ -e "$APPDIR/PlugIns" ] || [ -e "$APPDIR/Extensions" ]; then
    fail 5d "配布するアプリの中に PlugIns・Extensions のフォルダがある: $APPDIR"
  fi
}

# ---------------------------------------------------------------- 6 実機向けの試験の構成

check_6_device_uitest() {
  if [ ! -f "$DEVLOG" ]; then
    fail 6 "実機向けの試験の構成のビルドのログが無い: $DEVLOG"
    return 0
  fi
  if ! grep -qF 'IKESU_TEST_HOOKS_DEVICE_BUILD' "$DEVLOG"; then
    fail 6 "実機向けの試験の構成が、差し込み口の理由で失敗していない（ログに目印が無い）: $DEVLOG"
  fi
}

check_1_sources
check_2_records
check_3_settings
check_4_binaries
check_5_plist_and_bundle
check_6_device_uitest

if [ "$FAILS" -gt 0 ]; then
  echo "配布ビルドの検査: 失敗 $FAILS 件" >&2
  exit 1
fi
echo "配布ビルドの検査: 1〜6 が通った"
