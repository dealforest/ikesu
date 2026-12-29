#!/usr/bin/env bash
# 配布ビルドの検査（設計 9.4 の3）。0（3つのビルドの終了値）と 1〜6 を全部流し、1つでも破っていれば最後に 1 で終わる。
# 読めない・動かない（ファイルが無い、道具が失敗した）は、その場で非 0 で終わる。
#
# 使い方: check-release.sh [--binary F] [--sim-binary F] [--device-build-log F] [--plist F]
#                          [--settings-file F] [--allowlist F]
# 省略すると、この作業フォルダで実際にビルドする（0・4〜6）。引数は、試験（test_check_release.sh）が
# ビルドの出力を差し替えて判定の文字だけを試すためのもの。外から渡した製品・ログには、その終了値を
# --release-rc・--sim-rc・--device-uitest-rc で渡す（渡さなければ、その判定は失敗）。
#
# 途中の失敗の扱い: この関数の中の文は、set -e で止まる。if・|| の中では止まらないので、
# そこでは rc を自分で見る。判定の違反は fail で数え、最後に 1 で終わる。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
cd "$ROOT"

OUT=.build/release-check
BIN=""; SIMBIN=""; DEVLOG=""; PLIST=""; SETTINGS=""; ALLOWLIST="$HERE/log-allowlist.txt"
# 3つのビルドの終了値。ビルドを流した時は、実際の終了値で上書きする。外から製品・ログを渡した時は、
# この引数で渡す（渡さなければ、その判定は失敗になる＝通さない）。
RC_REL=""; RC_SIM=""; RC_DEV=""
while [ "$#" -gt 0 ]; do
  if [ "$#" -lt 2 ]; then echo "使い方が違う: $1 には値が要る" >&2; exit 2; fi
  case "$1" in
    --binary) BIN="$2" ;;
    --sim-binary) SIMBIN="$2" ;;
    --device-build-log) DEVLOG="$2" ;;
    --plist) PLIST="$2" ;;
    --settings-file) SETTINGS="$2" ;;
    --allowlist) ALLOWLIST="$2" ;;
    --release-rc) RC_REL="$2" ;;
    --sim-rc) RC_SIM="$2" ;;
    --device-uitest-rc) RC_DEV="$2" ;;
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

# 作る。失敗してもここでは止めない（終了値と製品の有無で判定する）。終了値は、そのビルドの .rc に書く
# （背景で流すので変数では返せない）。今回の実行の結果だけを読むため、前の製品と終了値は先に消す。
# DerivedData は残して、差分だけ作り直す。
build_device_release() {
  rm -rf "$OUT/device/Build/Products/Release-iphoneos" "$OUT/device-release.rc"
  local rc=0
  xcodebuild build -project Ikesu.xcodeproj -scheme Ikesu -configuration Release \
    -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO \
    -derivedDataPath "$OUT/device" > "$OUT/device-release.log" 2>&1 || rc=$?
  printf '%s' "$rc" > "$OUT/device-release.rc"
}
build_sim_uitest() {
  rm -rf "$OUT/sim/Build/Products/UITest-iphonesimulator" "$OUT/sim-uitest.rc"
  local rc=0
  xcodebuild build -project Ikesu.xcodeproj -scheme Ikesu -configuration UITest \
    -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO \
    -derivedDataPath "$OUT/sim" > "$OUT/sim-uitest.log" 2>&1 || rc=$?
  printf '%s' "$rc" > "$OUT/sim-uitest.rc"
}
build_device_uitest() {
  rm -f "$OUT/device-uitest.log" "$OUT/device-uitest.rc"
  local rc=0
  xcodebuild build -project Ikesu.xcodeproj -scheme Ikesu -configuration UITest \
    -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO \
    -derivedDataPath "$OUT/device-uitest" > "$OUT/device-uitest.log" 2>&1 || rc=$?
  printf '%s' "$rc" > "$OUT/device-uitest.rc"
}
# 作ったビルドの終了値を読む（書かれていなければ空。空は失敗として扱う）
read_rc() { cat "$OUT/$1.rc" 2>/dev/null || true; }

# 独立したビルドは2つまで同時に流す（重い物を3つ重ねない）。3つ目は、その後に流す。
# 流したビルドだけ、その終了値とログを使う。流さなかったものは、引数で渡された終了値を使う。
REL_LOG=""; SIM_LOG=""; DEV_LOG=""
if [ -z "$BIN" ]; then build_device_release & p_rel=$!; REL_LOG="$OUT/device-release.log"; fi
if [ -z "$SIMBIN" ]; then build_sim_uitest & p_sim=$!; SIM_LOG="$OUT/sim-uitest.log"; fi
if [ -n "${p_rel:-}" ]; then wait "$p_rel"; RC_REL="$(read_rc device-release)"; fi
if [ -n "${p_sim:-}" ]; then wait "$p_sim"; RC_SIM="$(read_rc sim-uitest)"; fi
if [ -z "$DEVLOG" ]; then
  DEVLOG="$OUT/device-uitest.log"
  DEV_LOG="$DEVLOG"
  build_device_uitest
  RC_DEV="$(read_rc device-uitest)"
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

# 音の検査で使う: App/ と IkesuKit/Sources のすべての Swift（App/TestHooks を含む）
all_swift_files() {
  find App IkesuKit/Sources -type f -name '*.swift' | LC_ALL=C sort
}

# 配布するソースの中で、正規表現に当たる行を「ファイル:行:中身」で出す（一致が無ければ何も出さない）。
# $2 は除くファイルの glob（__none__ で除かない）、$3 は調べるファイルの glob（* で全部）。
# 読めない時は非 0 で終わる（grep の 2）。
scan() { scan_from shipped_files "$@"; }
scan_audio() { scan_from all_swift_files "$@"; }

scan_from() {
  local src="$1" pat="$2" skip="$3" only="$4" files f rc=0
  local list=()
  files="$($src)"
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

  # 音声を Apple のサーバーへ送りうる古い認識器（SFSpeech の認識の要求・URL の認識）と、非推奨の tap・中断の古い知らせを残さない
  out="$(scan_audio 'SFSpeechRecognizer|SFSpeechAudioBufferRecognitionRequest|SFSpeechURLRecognitionRequest|installTap\(onBus|AVAudioSession\.interruptionNotification' '__none__' '*')"
  if [ -n "$out" ]; then fail 1e "音声を Apple のサーバーへ送りうる古い認識器・非推奨の tap が残っている"; show_hits "$out"; fi

  # 音（TapFrame・AVReadOnlyAudioPCMBuffer）の行き先を増やさない（決まった4つのファイルの外に出てきたら失敗）
  out="$(scan_audio 'TapFrame|AVReadOnlyAudioPCMBuffer|\bAudioTap\b|AVAudioPCMBuffer' '__none__' '*')"
  if [ -n "$out" ]; then
    out="$(printf '%s\n' "$out" | grep -v -E '^App/(Adapters/(SFSpeechAdapter|SpeechAnalyzerAdapter|TranscriptionRun)\.swift|TestHooks/HookSpeech\.swift):' || true)"
  fi
  if [ -n "$out" ]; then fail 1f "音（TapFrame・AVReadOnlyAudioPCMBuffer）を渡す所が、決まった4つのファイルの外にある"; show_hits "$out"; fi

  # 1e の別の見方: 空白と改行を除いてから見る（installTap(の後に改行が入っても、同じ呼び出しとして見つける）。自分の口（installTap(_ tap:）と installAudioTap は当てない
  local re_old='(SFSpeechRecognizer|SFSpeechAudioBufferRecognitionRequest|SFSpeechURLRecognitionRequest|installTap\(onBus|AVAudioSession\.interruptionNotification)'
  out=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    stripped="$(tr -d ' \t\r\n' < "$f")"
    if [[ "$stripped" =~ $re_old ]]; then out="$out$f"$'\n'; fi
  done <<< "$(all_swift_files)"
  if [ -n "$out" ]; then fail 1e "音声を Apple のサーバーへ送りうる古い認識器・非推奨の tap が残っている（空白を除いて見た）"; show_hits "$out"; fi

  # 1h: installAudioTap を呼べるのは、SFSpeechAdapter.swift だけ（音の入口を1か所に保つ）
  out="$(scan_audio 'installAudioTap\(' '__none__' '*')"
  if [ -n "$out" ]; then out="$(printf '%s\n' "$out" | grep -v -E '^App/Adapters/SFSpeechAdapter\.swift:' || true)"; fi
  if [ -n "$out" ]; then fail 1h "installAudioTap を、SFSpeechAdapter.swift の外で呼んでいる"; show_hits "$out"; fi

  # 1g: App/TestHooks の中身は、条件コンパイル（IKESU_TEST_HOOKS かつ シミュレータ）の中だけにある。最初の実の行はその #if（先頭の #error の塊は許す）、最後の実の行は #endif、途中で外へ出ない
  out="$(python3 - <<'PY'
import glob
MAIN = "#if IKESU_TEST_HOOKS && targetEnvironment(simulator)"
GUARD = "#if IKESU_TEST_HOOKS && !targetEnvironment(simulator)"
for f in sorted(glob.glob("App/TestHooks/**/*.swift", recursive=True)):
    lines = [l.strip() for l in open(f, encoding="utf-8") if l.strip() and not l.strip().startswith("//")]
    i = 0
    if lines[:1] == [GUARD] and len(lines) > 2 and lines[1].startswith("#error") and lines[2] == "#endif":
        i = 3
    ok = i < len(lines) and lines[i] == MAIN and lines[-1] == "#endif"
    depth = 0
    for k in range(i, len(lines)):
        if lines[k].startswith("#if"):
            depth += 1
        elif lines[k].startswith("#endif"):
            depth -= 1
            if depth == 0 and k != len(lines) - 1:
                ok = False
        elif lines[k].startswith("#else"):   # #else と #elseif。外側の #if に付いていたら違反（内側の #if の #else は通す）
            if depth == 1:
                ok = False
    if not ok:
        print(f)
PY
)"
  if [ -n "$out" ]; then fail 1g "App/TestHooks の中に、条件コンパイルの外へ出るコードがある（配布に入りうる）"; show_hits "$out"; fi
}

# ---------------------------------------------------------------- 2 記録

# 記録の呼び出しを調べる python（check_2_records から流す）。
# 記録の名前（os_log・.info など）の後ろの ( から、対応する ) までを1つの単位にして見る。
# Swift の字句（文字列・\( の補間・複数行の """・// と /* */ の注釈・入れ子の括弧）を追い、
# 括弧の中の文字は数えない。終わりの ) が見つからない時は、ERR を出す（通さない）。
# 単位に補間（\( ）があり、「行の頭から ) まで、各行の前後の空白を除いて続けた形」が許した一覧に
# 無ければ、VIOL を出す。出力は1行ずつ: VIOL/ERR<TAB>ファイル<TAB>行<TAB>中身。
read -r -d '' RECORD_PY <<'PYEOF' || true
import re
import sys

REC = re.compile(r'(?:os_log|\.(?:debug|info|notice|log|warning|error|fault|critical|trace))\s*\(')
INTERP = []


class Unterminated(Exception):
    pass


def block_comment_end(s, i):
    depth = 0
    while i < len(s):
        if s.startswith('/*', i):
            depth += 1
            i += 2
        elif s.startswith('*/', i):
            depth -= 1
            i += 2
            if depth == 0:
                return i
        else:
            i += 1
    raise Unterminated('ブロック注釈の終わりが無い')


def string_end(s, i, hashes, multi):
    close = '"' * (3 if multi else 1) + '#' * hashes
    esc = '\\' + '#' * hashes
    while i < len(s):
        if s.startswith(close, i):
            return i + len(close)
        if s.startswith(esc + '(', i):
            INTERP.append(i)
            i = code_end(s, i + len(esc) + 1) + 1
            continue
        if hashes == 0 and s[i] == '\\':
            i += 2
            continue
        i += 1
    raise Unterminated('文字列の終わりが無い')


def code_end(s, i):
    depth = 0
    n = len(s)
    while i < n:
        if s.startswith('//', i):
            j = s.find('\n', i)
            if j < 0:
                raise Unterminated('行末の注釈の後に、閉じ括弧が無い')
            i = j + 1
            continue
        if s.startswith('/*', i):
            i = block_comment_end(s, i)
            continue
        c = s[i]
        if c == '"':
            multi = s.startswith('"""', i)
            i = string_end(s, i + (3 if multi else 1), 0, multi)
            continue
        if c == '#':
            h = 0
            while i + h < n and s[i + h] == '#':
                h += 1
            if i + h < n and s[i + h] == '"':
                multi = s.startswith('"""', i + h)
                i = string_end(s, i + h + (3 if multi else 1), h, multi)
                continue
            i += 1
            continue
        if c == '(':
            depth += 1
        elif c == ')':
            if depth == 0:
                return i
            depth -= 1
        i += 1
    raise Unterminated('閉じ括弧が無い')


def main():
    allowlist, files = sys.argv[1], sys.argv[2:]
    with open(allowlist, encoding='utf-8') as f:
        allowed = set(line.rstrip('\n') for line in f)
    for path in files:
        with open(path, encoding='utf-8') as f:
            s = f.read()
        for m in REC.finditer(s):
            ln = s.count('\n', 0, m.start()) + 1
            del INTERP[:]
            try:
                close = code_end(s, m.end())
            except Unterminated as e:
                print('ERR\t%s\t%d\t記録の呼び出しの終わりが見つからない（%s）' % (path, ln, e))
                continue
            if not INTERP:
                continue
            ls = s.rfind('\n', 0, m.start()) + 1
            key = ''.join(part.strip() for part in s[ls:close + 1].split('\n'))
            if path + '\t' + key in allowed:
                continue
            print('VIOL\t%s\t%d\t%s' % (path, ln, key.replace('\t', ' ')))


main()
PYEOF

check_2_records() {
  local out rec kind file lineno text rc=0 f
  local list=()
  out="$(scan '(^|[^A-Za-z0-9_.])(print|debugPrint|dump|NSLog)\(' '__none__' '*')"
  if [ -n "$out" ]; then fail 2a "print・debugPrint・dump・NSLog の呼び出しがある"; show_hits "$out"; fi

  while IFS= read -r f; do
    [ -n "$f" ] || continue
    list+=("$f")
  done <<< "$(shipped_files)"
  rec="$(python3 -I -c "$RECORD_PY" "$ALLOWLIST" ${list[@]+"${list[@]}"})" || rc=$?
  if [ "$rc" -ne 0 ]; then echo "失敗: 記録の検査が読めない（終了 ${rc}）" >&2; exit 1; fi
  while IFS=$'\t' read -r kind file lineno text; do
    case "$kind" in
      VIOL) fail 2b "記録の呼び出しに値を埋めている（許した一覧に無い）: $file:$lineno"; show_hits "$text" ;;
      ERR) fail 2c "$text: $file:$lineno" ;;
    esac
  done <<< "$rec"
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

# ビルドの終了値の判定（設計 9.4 の3）。配布と対照のシミュレータ向けは成功が必須。
# 失敗した時は、その理由（error: の行）と、ログの場所を出す。
check_0_builds() {
  local log
  if [ "$RC_REL" != 0 ]; then
    log="${REL_LOG:-（渡された製品のため、ログは無い）}"
    if [ -z "$RC_REL" ]; then
      fail 0a "Release の終了値が無い（ビルドを流していない時は --release-rc で渡す）"
    else
      fail 0a "Release のビルドが失敗した（終了 ${RC_REL}）。ログ: $log"
      [ -z "$REL_LOG" ] || show_hits "$(grep -E ' error: |^error: ' "$REL_LOG" | head -n 5 || true)"
    fi
  fi
  if [ "$RC_SIM" != 0 ]; then
    log="${SIM_LOG:-（渡された製品のため、ログは無い）}"
    if [ -z "$RC_SIM" ]; then
      fail 0b "シミュレータ向けの UITest の終了値が無い（ビルドを流していない時は --sim-rc で渡す）"
    else
      fail 0b "シミュレータ向けの UITest のビルドが失敗した（終了 ${RC_SIM}）。ログ: $log"
      [ -z "$SIM_LOG" ] || show_hits "$(grep -E ' error: |^error: ' "$SIM_LOG" | head -n 5 || true)"
    fi
  fi
}

# 7c 用: Metadata.appintents（配布のビルドの実物で確かめた形）。問題を1行ずつ出し、無ければ何も出さない
SHORTCUT_METADATA_CHECK='
import json, os, sys
d = sys.argv[1]
probs = []
def strict_pairs(pairs):
    keys = [k for k, _ in pairs]
    dup = sorted({k for k in keys if keys.count(k) > 1})
    if dup:
        raise ValueError("重複した鍵: " + ", ".join(dup))
    return dict(pairs)
def refuse_constant(name):
    raise ValueError("拒む数値: " + name)
def load(name):
    with open(os.path.join(d, name), encoding="utf-8") as f:
        return json.load(f, object_pairs_hook=strict_pairs, parse_constant=refuse_constant)
def canon(v):
    return json.dumps(v, sort_keys=True, allow_nan=False)
def same(got, want):
    return canon(got) == canon(want)
def fixed_text(got, key):
    return same(got, {"alternatives": [], "key": key})
def g(o, k):
    return o.get(k) if isinstance(o, dict) else None
try:
    a = load("extract.actionsdata")
    v = load("version.json")
except Exception as e:
    print("読めない: %s" % e)
    sys.exit(1)
if not same(a.get("version"), 1): probs.append("version が 1 ではない: %r" % (a.get("version"),))
acts = a.get("actions")
if not isinstance(acts, dict) or list(acts.keys()) != ["OpenDecisionsIntent"]:
    probs.append("actions の鍵が OpenDecisionsIntent の1つだけではない")
else:
    x = acts["OpenDecisionsIntent"]
    want = {"identifier": "OpenDecisionsIntent", "parameters": [], "outputFlags": 0, "openAppWhenRun": True,
            "supportedModes": 2, "authenticationPolicy": 2, "isAuthPolExplicit": True, "allowedTargets": [{"type": 1}]}
    for k, val in want.items():
        if not same(g(x, k), val): probs.append("%s が %s（想定 %s）" % (k, canon(g(x, k)), canon(val)))
    if "outputType" in x: probs.append("outputType がある（戻り値・ダイアログの形。近道には無い）")
    if not fixed_text(g(x, "title"), "判断待ちを開く"): probs.append("題が想定と違う（型・alternatives を含めて）")
    if not fixed_text(g(g(x, "descriptionMetadata"), "descriptionText"), "ikesu の判断待ちの一覧を開きます"):
        probs.append("説明が想定と違う（型・alternatives を含めて）")
ac = a.get("autoShortcuts")
if not isinstance(ac, list) or len(ac) != 1:
    probs.append("autoShortcuts が1つではない")
else:
    s = ac[0]
    if not same(g(s, "actionIdentifier"), "OpenDecisionsIntent"): probs.append("近道が OpenDecisionsIntent を指していない")
    pts = g(s, "phraseTemplates")
    if not isinstance(pts, list) or len(pts) != 2:
        probs.append("言い方が2つではない")
    else:
        if not fixed_text(pts[0], "${applicationName} の判断待ちを開く") or not fixed_text(pts[1], "${applicationName} で判断待ちを開いて"):
            probs.append("言い方が想定と違う（型・alternatives を含めて）")
    if not fixed_text(g(s, "shortTitle"), "判断待ちを開く"): probs.append("短い題が想定と違う（型・alternatives を含めて）")
    if not same(g(s, "systemImageName"), "bell"): probs.append("絵が想定と違う: %s" % canon(g(s, "systemImageName")))
for k in ["entities", "queries"]:
    if not same(a.get(k), {}): probs.append("%s が空の辞書ではない（鍵が無い時も失敗）: %s" % (k, canon(a.get(k))))
for k in ["enums", "assistantEntities", "assistantIntents", "negativePhrases"]:
    if not same(a.get(k), []): probs.append("%s が空の配列ではない（鍵が無い時も失敗）: %s" % (k, canon(a.get(k))))
if not same(g(v, "version"), "3.0"): probs.append("version.json の version が 3.0 ではない: %s" % canon(g(v, "version")))
for pr in probs: print(pr)
sys.exit(0)
'

# 7d 用: plist（xml・バイナリ）に、指定の鍵があるかを空白で出す。読めなければ rc 1
plist_keys_present() {
  local file="$1" tmp="$OUT/plist7-check.xml" k found="" rc
  shift
  if ! plutil -convert xml1 -o "$tmp" "$file" >/dev/null 2>&1; then return 1; fi
  for k in "$@"; do
    rc=0
    grep -F "<key>$k</key>" "$tmp" >/dev/null || rc=$?
    if [ "$rc" -eq 0 ]; then found="$found $k"
    elif [ "$rc" -ne 1 ]; then return 1   # 2 以上は、読めなかった（無い、ではない）
    fi
  done
  printf '%s' "$found"
}

# 実機向けの UITest のビルドは、必ず失敗する（差し込み口は実機向けに作れない）。失敗して、
# 決まった目印の付いた error: の行が出ていることが必須。警告だけでは不合格。
# 7: 「判断待ちを開く」の近道（計画 5.3・7a・7b）。AppIntents を使うのは、近道のファイルだけ。
# 宣言はちょうど2つ、引数・戻り値・問い合わせ・エンティティ・寄付・依存を持たない、割り当ては1つ。
# 7c: できたアプリの Metadata.appintents（配布のビルドの実物の形）を、型まで比べる。読めない・知らない形は失敗にする
check_7_outside_entries() {
  local out f="App/Intents/OpenDecisionsIntent.swift" decls
  out="$(scan 'AppIntents|\bAppIntent\b|AppShortcut' "$f" '*')"
  if [ -n "$out" ]; then fail 7a "AppIntents の語が、近道のファイル（${f}）の外にある"; show_hits "$out"; fi

  if [ ! -f "$f" ]; then fail 7b "近道のファイル（${f}）が無い"; return 0; fi
  # 宣言の名前（struct・class・enum・actor・extension・protocol・typealias）の並びが、ちょうど2つ
  decls="$(grep -oE '(struct|class|enum|actor|extension|protocol|typealias)[[:space:]]+[^[:space:]:{<(]+' "$f" | awk '{print $1" "$2}' | LC_ALL=C sort || true)"
  if [ "$decls" != "$(printf 'struct IkesuShortcuts\nstruct OpenDecisionsIntent')" ]; then
    fail 7b "近道のファイルの宣言が、ちょうど IkesuShortcuts と OpenDecisionsIntent の2つではない"; show_hits "$decls"
  fi
  out="$(grep -oF 'AppShortcut(' "$f" | wc -l | tr -d ' ')"
  if [ "$out" != 1 ]; then fail 7b "AppShortcut( が1つではない（今: ${out}）"; fi
  out="$(scan 'Parameter|Entity|Query|AppEnum|Dialog|ReturnsValue|Snippet|donate|Dependency|extension|dialog' __none__ "$f")"
  if [ -n "$out" ]; then fail 7b "近道のファイルに、引数・戻り値・エンティティ・寄付・依存の語がある"; show_hits "$out"; fi

  # 7c: できたアプリの Metadata.appintents（計画 5.3）。近道の形が、実物のとおりか。フォルダが無い・読めない・知らない形は失敗
  local meta="$APPDIR/Metadata.appintents" pyout pyrc=0
  if [ ! -d "$meta" ]; then
    fail 7c "できたアプリに Metadata.appintents のフォルダが無い: $meta"
  else
    pyout="$(python3 -c "$SHORTCUT_METADATA_CHECK" "$meta" 2>&1)" || pyrc=$?
    if [ "$pyrc" -ne 0 ]; then fail 7c "Metadata.appintents が読めない・知らない形: $pyout"
    elif [ -n "$pyout" ]; then fail 7c "Metadata.appintents が近道の形と違う:"; show_hits "$pyout"
    fi
  fi

  # 7d: 近道を足して、バックグラウンド・ユーザーの活動・拡張・プッシュの権利を増やしていない
  local pl found ent
  for pl in App/Info.plist "$PLIST"; do
    if [ ! -f "$pl" ]; then fail 7d "Info.plist が読めない: $pl"; continue; fi
    if ! found="$(plist_keys_present "$pl" UIBackgroundModes NSUserActivityTypes NSExtension)"; then
      fail 7d "Info.plist が読めない（plutil）: $pl"
    elif [ -n "$found" ]; then
      fail 7d "Info.plist に近道と関係ない鍵がある:${found}（${pl}）"
    fi
  done
  # 設定のファイルが本物かを先に見る（空でなく、必ずある行 PRODUCT_BUNDLE_IDENTIFIER が読める）。
  # 権利の行は、無い時と有る時がある: 無い = 権利を設定していない（まとめ枝の Release。push の権利は無い）、有る = そのファイルを見る。
  ent=""
  if [ ! -s "$SETTINGS" ]; then
    fail 7d "設定のファイルが読めない・空: $SETTINGS"
  elif ! setting_line PRODUCT_BUNDLE_IDENTIFIER "$SETTINGS" >/dev/null; then
    fail 7d "設定のファイルに PRODUCT_BUNDLE_IDENTIFIER の行が無い（本物の設定ではない）: $SETTINGS"
  elif setting_line CODE_SIGN_ENTITLEMENTS "$SETTINGS" >/dev/null; then
    ent="$(setting_line CODE_SIGN_ENTITLEMENTS "$SETTINGS")"
    if [ -z "$ent" ]; then fail 7d "権利の行の値が空（CODE_SIGN_ENTITLEMENTS）: $SETTINGS"; fi
  fi
  if [ -n "$ent" ]; then
    if [ ! -f "$ent" ]; then fail 7d "権利のファイルが読めない: $ent"
    elif ! found="$(plist_keys_present "$ent" aps-environment)"; then fail 7d "権利のファイルを plist として読めない: $ent"
    elif [ -n "$found" ]; then fail 7d "権利のファイルに aps-environment がある（プッシュは作らない）: $ent"
    fi
  fi

  # 7e: 4.9 の S1・S2・S3 と同じ事を、配布するソースで（試験の AppSourceRulesTests と同じ語・同じ数え方）
  out="$(scan 'UserNotifications|UNUserNotificationCenter' 'App/Adapters/LocalNotifications.swift' '*')"
  if [ -n "$out" ]; then fail 7e "S1: UserNotifications の語が、LocalNotifications.swift の外にある"; show_hits "$out"; fi
  local ln="App/Adapters/LocalNotifications.swift" n
  if [ ! -f "$ln" ]; then
    fail 7e "S2: LocalNotifications.swift が読めない"
  else
    decls="$(grep -oE '(struct|class|enum|actor|extension|protocol|typealias)[[:space:]]+[^[:space:]:{<(]+' "$ln" | awk '{print $1" "$2}' | LC_ALL=C sort || true)"
    if [ "$decls" != "$(printf 'class LocalNotifications\nenum ReminderNotice\nenum Route')" ]; then fail 7e "S2: LocalNotifications.swift の宣言が、ちょうど3つ（LocalNotifications・ReminderNotice・Route）ではない"; show_hits "$decls"; fi
    for call in 'UNUserNotificationCenter.current()' 'UNNotificationRequest(' '.add('; do
      n="$(grep -oF "$call" "$ln" | wc -l | tr -d ' ')"
      if [ "$n" != 1 ]; then fail 7e "S2: $call が1つではない（今: ${n}）"; fi
    done
    out="$(scan 'userInfo|targetContentIdentifier|filterCriteria|threadIdentifier|attachments|\.title|\.subtitle|\.badge|UNTextInputNotificationAction|timeSensitive|critical|registerForRemoteNotifications' __none__ "$ln")"
    if [ -n "$out" ]; then fail 7e "S2: 通知の中身に入れない語がある（計画 4.6）"; show_hits "$out"; fi
  fi
  out="$(scan '(^|[^A-Za-z0-9_])(Logger|os_log|print\(|debugPrint\(|NSLog)' __none__ 'App/Adapters/LocalNotifications.swift')"
  for f in App/Composition/OutsideEntry.swift App/Adapters/FrontSurface.swift IkesuKit/Sources/IkesuFeatures/ReminderModel.swift "$f"; do
    out="$out$(scan '(^|[^A-Za-z0-9_])(Logger|os_log|print\(|debugPrint\(|NSLog)' __none__ "$f")"
  done
  if [ -n "$out" ]; then fail 7e "S3: 通知・入口・前に出ている物・予約・近道の決まりのファイルに、ログを書く道具がある（計画 0.4）"; show_hits "$out"; fi
}

check_6_device_uitest() {
  local re='^(.*:[0-9]+:[0-9]+: )?error: .*IKESU_TEST_HOOKS_DEVICE_BUILD'
  if [ ! -f "$DEVLOG" ]; then
    fail 6 "実機向けの試験の構成のビルドのログが無い: $DEVLOG"
    return 0
  fi
  if [ -z "$RC_DEV" ]; then
    fail 6 "実機向けの試験の構成の終了値が無い（ビルドを流していない時は --device-uitest-rc で渡す）: $DEVLOG"
    return 0
  fi
  if [ "$RC_DEV" = 0 ]; then
    fail 6a "実機向けの試験の構成のビルドが成功した（失敗が必要）。ログ: $DEVLOG"
    return 0
  fi
  if ! grep -qE -- "$re" "$DEVLOG"; then
    fail 6 "実機向けの試験の構成が、差し込み口の理由で失敗していない（決まった目印の付いた error: の行が無い。warning だけでは不合格）。終了 ${RC_DEV}、ログ: $DEVLOG"
  fi
}

check_0_builds
check_1_sources
check_2_records
check_3_settings
check_4_binaries
check_5_plist_and_bundle
check_6_device_uitest
check_7_outside_entries

if [ "$FAILS" -gt 0 ]; then
  echo "配布ビルドの検査: 失敗 $FAILS 件" >&2
  exit 1
fi
echo "配布ビルドの検査: 1〜6 が通った"
