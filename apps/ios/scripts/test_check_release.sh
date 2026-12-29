#!/usr/bin/env bash
# check-release.sh の試験（設計 9.4 の3 の検査そのものの試験）。
# 違反を1つずつ入れた写しで、その違反の番号（[1a] など）の失敗が出て、非 0 で終わること。
# 違反の無い写しでは通ること。ほかの理由で落ちても合格にしない（番号を見る）。
# 写しと材料は apps/ios/.build/test-release/ の下に作る（リポジトリのファイルは変えない）。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
cd "$ROOT"

TOP=.build/test-release
TOP="${IKESU_RELEASE_TEST_TOP:-$TOP}"   # 組ごとに別のフォルダ（同時に流すため）
rm -rf "$TOP"
mkdir -p "$TOP/fixtures" "$TOP/cases"
FIX="$ROOT/$TOP/fixtures"
PASSED=0
FAILED=0
RC=0
OUTTXT=""
EXTRA=()
# 組の分け（同時に流す用）。IKESU_RELEASE_TEST_SHARD=k/n のとき、場合を順に n 組へ回し、k 番目の組の分だけ流す。既定は全部（1/1）
SHARD_K=1; SHARD_N=1; SHARD_I=0
if [ -n "${IKESU_RELEASE_TEST_SHARD:-}" ]; then SHARD_K="${IKESU_RELEASE_TEST_SHARD%%/*}"; SHARD_N="${IKESU_RELEASE_TEST_SHARD##*/}"; fi
mine() { # 今の場合を、この組で流すなら 0（場合の順は、どの組でも同じ）
  SHARD_I=$((SHARD_I + 1))
  [ $(( (SHARD_I - 1) % SHARD_N )) -eq $(( SHARD_K - 1 )) ]
}

# ---------------------------------------------------------------- 材料（実機・シミュレータのビルドの代わり）

printf 'Ikesu release build\n' > "$FIX/bin-release"
printf 'Ikesu test build\nIKESU_TEST_HOOKS_PRESENT_7f3a9c\n' > "$FIX/bin-sim"
printf 'Ikesu sim without the mark\n' > "$FIX/bin-plain"
printf 'Ikesu release with hooks\nIKESU_HOOK_DIR\n' > "$FIX/bin-hook"
printf 'Ikesu release with the mark\nIKESU_TEST_HOOKS_PRESENT_7f3a9c\n' > "$FIX/bin-mark"
mkdir -p "$FIX/app" "$FIX/app-plugins/PlugIns" "$FIX/mark-app" "$FIX/hook-app" "$FIX/sim-app" "$FIX/sim-plain"
cp "$FIX/bin-release" "$FIX/app/Ikesu"
cp "$FIX/bin-release" "$FIX/app-plugins/Ikesu"
cp "$FIX/bin-mark" "$FIX/mark-app/Ikesu"
cp "$FIX/bin-hook" "$FIX/hook-app/Ikesu"
cp "$FIX/bin-sim" "$FIX/sim-app/Ikesu"
cp "$FIX/bin-plain" "$FIX/sim-plain/Ikesu"
cat > "$FIX/plist-ok.xml" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.kazuph.ikesu.mobile</string></dict></plist>
PLIST
cp "$FIX/plist-ok.xml" "$FIX/app/Info.plist"
# 7c の材料（配布のビルドの Metadata.appintents の形。試験が持つ固定の物。並んで走る本物の出力は見ない）
mkdir -p "$FIX/meta-ok" "$FIX/app/Metadata.appintents"
cat > "$FIX/meta-ok/extract.actionsdata" <<'META'
{"actions":{"OpenDecisionsIntent":{"allowedTargets":[{"type":1}],"assistantDefinedSchemaTraits":[],"assistantDefinedSchemas":[],"authenticationPolicy":2,"availabilityAnnotations":{"LNPlatformNameWildcard":{"introducedVersion":"*"}},"descriptionMetadata":{"descriptionText":{"alternatives":[],"key":"ikesu の判断待ちの一覧を開きます"},"searchKeywords":[]},"effectiveBundleIdentifiers":[],"fullyQualifiedTypeName":"Ikesu.OpenDecisionsIntent","identifier":"OpenDecisionsIntent","isAuthPolExplicit":true,"isDiscoverable":true,"mangledTypeName":"5Ikesu19OpenDecisionsIntentV","mangledTypeNameByBundleIdentifier":{},"mangledTypeNameByBundleIdentifierV2":{},"mangledTypeNameV2":"5Ikesu19OpenDecisionsIntentV","openAppWhenRun":true,"outputFlags":0,"parameters":[],"presentationStyle":0,"requiredCapabilities":[],"supportedModes":2,"systemProtocolMetadata":[],"systemProtocolMetadataV2":[],"systemProtocols":[],"title":{"alternatives":[],"key":"判断待ちを開く"},"typeSpecificMetadata":[],"visibilityMetadata":{"assistantOnly":false,"isDiscoverable":true}}},"assistantEntities":[],"assistantIntentNegativePhrases":[],"assistantIntents":[],"autoShortcutProviderMangledName":"5Ikesu0A9ShortcutsV","autoShortcuts":[{"actionIdentifier":"OpenDecisionsIntent","availabilityAnnotations":{"LNPlatformNameWildcard":{"introducedVersion":"*"}},"phraseTemplates":[{"alternatives":[],"key":"${applicationName} の判断待ちを開く"},{"alternatives":[],"key":"${applicationName} で判断待ちを開いて"}],"shortTitle":{"alternatives":[],"key":"判断待ちを開く"},"systemImageName":"bell"}],"entities":{},"enums":[],"generator":{"name":"xcode-tools","version":"27A266a"},"negativePhrases":[],"queries":{},"shortcutTileColor":14,"version":1}
META
printf '{\n  "toolsVersion" : "27A266a",\n  "version" : "3.0"\n}\n' > "$FIX/meta-ok/version.json"
cp "$FIX/meta-ok/"* "$FIX/app/Metadata.appintents/"
# 7d の材料: 配布の権利に aps-environment を足した物・設定の元の写し（7d の試験で書き換えて戻す）
cat > "$FIX/ent-push.entitlements" <<'ENT'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>aps-environment</key><string>development</string></dict></plist>
ENT
cat > "$FIX/plist-bad.xml" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict></dict></plist>
PLIST
printf 'error: IKESU_TEST_HOOKS_DEVICE_BUILD: 試験用の差し込み口は実機向けにビルドできません\n' > "$FIX/devlog-ok.txt"
printf 'error: no such module SwiftTerm\n' > "$FIX/devlog-bad.txt"
# 実物の形（場所つき）の error・警告だけの形・目印が note にだけある形
printf '/x/App/TestHooks/TestHooks.swift:1:2: error: IKESU_TEST_HOOKS_DEVICE_BUILD: 試験用の差し込み口は実機向けにビルドできません\n' > "$FIX/devlog-ok-path.txt"
printf '/x/App/TestHooks/TestHooks.swift:1:2: warning: IKESU_TEST_HOOKS_DEVICE_BUILD: 試験用の差し込み口は実機向けにビルドできません\n' > "$FIX/devlog-warn.txt"
printf 'note: IKESU_TEST_HOOKS_DEVICE_BUILD は警告ではない\n' > "$FIX/devlog-note.txt"
cat > "$FIX/settings-ok.txt" <<'SET'
    CODE_SIGN_ENTITLEMENTS = 
    PRODUCT_BUNDLE_IDENTIFIER = com.kazuph.ikesu.mobile
    SWIFT_ACTIVE_COMPILATION_CONDITIONS = 
SET
cp "$FIX/settings-ok.txt" "$FIX/settings-ok.orig"
sed 's/SWIFT_ACTIVE_COMPILATION_CONDITIONS = $/SWIFT_ACTIVE_COMPILATION_CONDITIONS = IKESU_TEST_HOOKS/' "$FIX/settings-ok.txt" > "$FIX/settings-hooks.txt"
sed 's/com.kazuph.ikesu.mobile$/com.kazuph.ikesu.mobile.uitest/' "$FIX/settings-ok.txt" > "$FIX/settings-uitest-id.txt"
grep -v 'PRODUCT_BUNDLE_IDENTIFIER' "$FIX/settings-ok.txt" > "$FIX/settings-no-bid.txt"
grep -v 'SWIFT_ACTIVE_COMPILATION_CONDITIONS' "$FIX/settings-ok.txt" > "$FIX/settings-no-swift.txt"
sed "s|CODE_SIGN_ENTITLEMENTS = $|CODE_SIGN_ENTITLEMENTS = $FIX/ent-bad.entitlements|" "$FIX/settings-ok.txt" > "$FIX/settings-ent.txt"
cat > "$FIX/ent-bad.entitlements" <<'ENT'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>com.apple.developer.associated-domains</key><array><string>applinks:example.com</string></array></dict></plist>
ENT

# ---------------------------------------------------------------- 写しを作る・流す

# 写し（ROOT と同じ形）を .build/test-release/cases/<名前> に作る。scripts も写す（この写しの中の検査が動く）。
make_case() {
  local dir="$TOP/cases/$1"
  mkdir -p "$dir/IkesuKit" "$dir/Config"
  cp -R scripts "$dir/scripts"
  cp -R App "$dir/App"
  cp -R IkesuKit/Sources "$dir/IkesuKit/Sources"
  cp -R UITests "$dir/UITests"
  cp Config/*.xcconfig "$dir/Config/"
  cp project.yml "$dir/project.yml"
}

# 写しを1つ作り、変形（関数）を写しの中で行い、check-release.sh を流す。結果は RC と OUTTXT に入る。
# 引数: 名前 変形の関数 [check-release.sh へ渡す追加の引数…]。EXTRA に入れた引数は後ろに足す。
run_case() {
  local name="$1" mut="$2" dir
  shift 2
  dir="$TOP/cases/$name"
  make_case "$name"
  EXTRA=()
  # 3つのビルドの終了値（既定は、配布と対照は成功、実機向けの試験は失敗＝設計 9.4 の3どおり）
  RCARGS=(--release-rc 0 --sim-rc 0 --device-uitest-rc 1)
  cd "$dir"
  "$mut"
  cd "$ROOT"
  RC=0
  OUTTXT="$(bash "$ROOT/$dir/scripts/check-release.sh" \
    --binary "$FIX/app/Ikesu" --sim-binary "$FIX/sim-app/Ikesu" \
    --device-build-log "$FIX/devlog-ok.txt" --settings-file "$FIX/settings-ok.txt" \
    --plist "$FIX/app/Info.plist" "$@" ${EXTRA[@]+"${EXTRA[@]}"} ${RCARGS[@]+"${RCARGS[@]}"} 2>&1)" || RC=$?
}

has_id() { # 番号が失敗の出力にあるか
  case "$OUTTXT" in *"[$1]"*) return 0 ;; esac
  return 1
}
has_text() { # 出力に文字列があるか（違反を入れた場所・理由の文）
  case "$OUTTXT" in *"$1"*) return 0 ;; esac
  return 1
}

record() { # 結果を1行に書く。引数: 判定（ok か ng）名前 理由
  if [ "$1" = ok ]; then PASSED=$((PASSED + 1)); echo "ok: $2"; else FAILED=$((FAILED + 1)); echo "ng: $2 — $3"; fi
}

# 違反: 番号の失敗が出て、非 0 で終わり、失敗の文に入れた違反の場所・理由（証拠の文）が出ること。
# 実物の木に既にある違反で落ちているだけでは合格にしない。
expect_violation() { # 番号 名前 変形 証拠の文
  local id="$1" name="$2" mut="$3" ev="$4"
  mine || return 0
  run_case "$name" "$mut"
  if [ "$RC" -ne 0 ] && has_id "$id" && has_text "$ev"; then record ok "$name → [${id}]"
  else record ng "$name" "[${id}]「${ev}」の失敗が出ない、または通ってしまった（終了 ${RC}）"; fi
}

# 違反ではないもの: 入れた物の場所が、失敗の文に出ないこと（木の残りの違反は見ない）
expect_not_mentioned() { # 名前 変形 場所
  local name="$1" mut="$2" place="$3"
  mine || return 0
  run_case "$name" "$mut"
  if has_text "$place"; then record ng "$name" "「${place}」で落ちた（落ちてはいけない）"; else record ok "${name}（「${place}」は出ない）"; fi
}

# 写しの読めない・動かない: 0 以外で終わり、通ったとは言わないこと
expect_error() { # 名前 変形
  local name="$1" mut="$2"
  mine || return 0
  run_case "$name" "$mut"
  if [ "$RC" -ne 0 ] && ! has_text "1〜6 が通った"; then record ok "$name → 非 0 で終わる"
  else record ng "$name" "非 0 で終わらない、または通ったと言っている（終了 ${RC}）"; fi
}

expect_clean() { # 名前 変形（木の全部が通ること）
  local name="$1" mut="$2"
  mine || return 0
  run_case "$name" "$mut"
  if [ "$RC" -eq 0 ]; then record ok "$name → 通る"; else record ng "$name" "違反の無い写しで落ちた（終了 ${RC}）: $(printf '%s' "$OUTTXT" | grep '失敗' | tr '\n' ' ')"; fi
}

# ---------------------------------------------------------------- 変形（写しの中で行う。引数なし）

m_none() { :; }
m_1b_name_in_kit() { printf 'let f = allowInsecureLoopback\n' > IkesuKit/Sources/IkesuCore/Mut2.swift; }
m_1c_equals() { mkdir -p App/Composition; printf 'let p = RelayURLPolicy(allowInsecureLoopback = true)\n' > App/Composition/Mut.swift; }
m_1d_ifdebug() { printf '#if DEBUG\nlet d = 1\n#endif\n' > IkesuKit/Sources/IkesuCore/Mut3.swift; }
m_1e_sfspeech() { mkdir -p App/Adapters; printf 'let r = SFSpeechRecognizer()\n' > App/Adapters/Mut.swift; }
m_1e_sf_url() { mkdir -p App/Adapters; printf 'let r = SFSpeechURLRecognitionRequest(url: u)\n' > App/Adapters/Mut.swift; }
m_1e_tap() { mkdir -p App/Adapters; printf 'input.installTap(onBus: 0, bufferSize: 4096, format: nil, block: b)\n' > App/Adapters/Mut.swift; }
m_1e_interruption() { mkdir -p App/Views; printf 'let n = AVAudioSession.interruptionNotification\n' > App/Views/Mut.swift; }
m_1e_audio_tap_in_sfspeech_ok() { printf '_ = input.installAudioTap(onBus: 0, bufferSize: 4096, format: nil, tapProvider: t)\n' >> App/Adapters/SFSpeechAdapter.swift; }   # 呼んでよい所（SFSpeechAdapter.swift）
m_1h_audio_tap_views() { mkdir -p App/Views; printf 'input.installAudioTap(onBus: 0, bufferSize: 4096, format: nil, tapProvider: t)\n' > App/Views/Mut.swift; }
m_1h_audio_tap_in_testhook() { mkdir -p App/TestHooks; printf '#if IKESU_TEST_HOOKS && targetEnvironment(simulator)\ninput.installAudioTap(onBus: 0, bufferSize: 4096, format: nil, tapProvider: t)\n#endif\n' > App/TestHooks/Mut.swift; }
m_1e_request_only() { mkdir -p App/Views; printf 'let r = SFSpeechAudioBufferRecognitionRequest()\n' > App/Views/Mut.swift; }
m_1e_in_testhook() { mkdir -p App/TestHooks; printf '#if IKESU_TEST_HOOKS && targetEnvironment(simulator)\nlet r = SFSpeechRecognizer()\n#endif\n' > App/TestHooks/Mut.swift; }
m_1f_audiotap_in_testhook() { mkdir -p App/TestHooks; printf '#if IKESU_TEST_HOOKS && targetEnvironment(simulator)\nlet t: AudioTap? = nil\n#endif\n' > App/TestHooks/Mut.swift; }
m_1g_else_outer() { mkdir -p App/TestHooks; printf '#if IKESU_TEST_HOOKS && targetEnvironment(simulator)\nlet a = 1\n#else\nlet b = 2\n#endif\n' > App/TestHooks/Mut.swift; }
m_1g_else_inner_ok() { mkdir -p App/TestHooks; printf '#if IKESU_TEST_HOOKS && targetEnvironment(simulator)\n#if DEBUG\nlet a = 1\n#else\nlet b = 2\n#endif\n#endif\n' > App/TestHooks/Mut.swift; }
m_1g_subfolder() { mkdir -p App/TestHooks/Sub; printf 'let a = 1\n' > App/TestHooks/Sub/Mut.swift; }
m_1f_tapframe_in_views() { mkdir -p App/Views; printf 'let f: TapFrame? = nil\n' > App/Views/Mut.swift; }
m_1f_buffer_in_kit() { printf 'import AVFoundation\nlet b: AVReadOnlyAudioPCMBuffer? = nil\n' > IkesuKit/Sources/IkesuCore/Mut4.swift; }
m_1f_allowed_ok() { printf '// TapFrame の行き先（許された所）\n' >> App/Adapters/TranscriptionRun.swift; }
m_1e_multiline() { mkdir -p App/Adapters; printf 'input.installTap(\n    onBus: 0, bufferSize: 4096, format: nil, block: b)\n' > App/Adapters/Mut.swift; }
m_1e_own_api_ok() { mkdir -p App/Adapters; printf 'func installTap(_ tap: @escaping Tap) throws {}\n' > App/Adapters/Mut.swift; }
m_1f_audiotap_in_views() { mkdir -p App/Views; printf 'let t: AudioTap? = nil\n' > App/Views/Mut.swift; }
m_1f_pcmbuffer_in_views() { mkdir -p App/Views; printf 'let b = AVAudioPCMBuffer()\n' > App/Views/Mut.swift; }
m_1g_code_after_endif() { printf 'let late = 1\n' >> App/TestHooks/HookQRScanner.swift; }
m_1g_code_before_if() { { printf 'let early = 1\n'; cat App/TestHooks/HookQRScanner.swift; } > App/TestHooks/Mut.swift; }
m_1g_code_between() { printf '#if IKESU_TEST_HOOKS && targetEnvironment(simulator)\nlet a = 1\n#endif\nlet b = 2\n#if IKESU_TEST_HOOKS && targetEnvironment(simulator)\n#endif\n' > App/TestHooks/Mut.swift; }
m_1g_hook_ok() { printf '#if IKESU_TEST_HOOKS && targetEnvironment(simulator)\nlet a = 1\n#endif\n' > App/TestHooks/Mut.swift; }
m_dot_print_ok() { mkdir -p App/Views; printf 'let v = x.print(1)\n' > App/Views/Mut.swift; }
m_log_plain_ok() { mkdir -p App/Adapters; printf 'logger.info("plain")\n' > App/Adapters/Mut.swift; }
m_2b_allowlist_prefix() { mkdir -p App/Adapters; printf 'logger.info("state \\(state.rawValue)")\n' > App/Adapters/Mut.swift
printf 'App/Adapters/Mut.swift\tlogger.info("state \\(state.rawValue)") // extra\n' >> scripts/log-allowlist.txt; }
m_2a_dump_in_views() { mkdir -p App/Views; printf 'let v = dump(x)\n' > App/Views/Mut.swift; }
m_2b_allowlist_indented_ok() { mkdir -p App/Adapters; printf '    logger.info("state \\(state.rawValue)")\n' > App/Adapters/Mut.swift
printf 'App/Adapters/Mut.swift\tlogger.info("state \\(state.rawValue)")\n' >> scripts/log-allowlist.txt; }
m_xcconfig_comment_ok() { printf '// IKESU_TEST_HOOKS は UITest だけに入る\n' >> Config/Release.xcconfig; }
m_1a_hook_in_views() { mkdir -p App/Views; printf 'let s = "IKESU_HOOK_DIR"\n' > App/Views/Mut.swift; }
m_1b_name_in_views() { mkdir -p App/Views; printf 'let f = allowInsecureLoopback\n' > App/Views/Mut.swift; }
m_1c_true_in_composition() { mkdir -p App/Composition; printf 'let p = RelayURLPolicy(allowInsecureLoopback: true)\n' > App/Composition/Mut.swift; }
m_1c_true_split_lines() { mkdir -p App/Composition; printf 'let p = RelayURLPolicy(allowInsecureLoopback:\n    true)\n' > App/Composition/Mut.swift; }
m_1d_processinfo_in_kit() { printf 'import Foundation\nlet v = ProcessInfo.processInfo\n' > IkesuKit/Sources/IkesuCore/Mut.swift; }
m_2a_print_in_views() { mkdir -p App/Views; printf 'func f() { print("x") }\n' > App/Views/Mut.swift; }
m_2b_secret_in_os_log() { mkdir -p App/Adapters; cat > App/Adapters/Mut.swift <<'SWIFT'
let s = os_log("\(secret)")
SWIFT
}
m_2b_secret_in_logger() { mkdir -p App/Adapters; cat > App/Adapters/Mut.swift <<'SWIFT'
logger.info("\(secret)")
SWIFT
}
m_2b_allowed_state_log() { mkdir -p App/Adapters; cat > App/Adapters/Mut.swift <<'SWIFT'
logger.info("state \(state.rawValue)")
SWIFT
printf 'App/Adapters/Mut.swift\tlogger.info("state \\(state.rawValue)")\n' >> scripts/log-allowlist.txt; }
m_fingerprint_ok() { mkdir -p App/Views; printf 'let f = fingerprint(x)\n' > App/Views/Mut.swift; }
m_3a_hooks_in_release_xcconfig() { printf 'SWIFT_ACTIVE_COMPILATION_CONDITIONS = IKESU_TEST_HOOKS\n' >> Config/Release.xcconfig; }
m_3b_no_hooks_in_uitest() { sed -i '' '/IKESU_TEST_HOOKS/d' Config/UITest.xcconfig; }
m_3c_hooks_in_settings() { EXTRA=(--settings-file "$FIX/settings-hooks.txt"); }
m_3d_uitest_bundle_id() { EXTRA=(--settings-file "$FIX/settings-uitest-id.txt"); }
m_3e_no_bundle_line() { EXTRA=(--settings-file "$FIX/settings-no-bid.txt"); }
m_4a_mark_in_binary() { EXTRA=(--binary "$FIX/mark-app/Ikesu"); }
m_4b_hook_in_binary() { EXTRA=(--binary "$FIX/hook-app/Ikesu"); }
m_4c_no_mark_in_sim() { EXTRA=(--sim-binary "$FIX/sim-plain/Ikesu"); }
m_4_missing_binary() { EXTRA=(--binary "$FIX/none/Ikesu"); }
m_5a_url_types_in_source() { cat > App/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleURLTypes</key><array/></dict></plist>
PLIST
}
m_5b_local_networking_in_built() { EXTRA=(--plist "$FIX/plist-bad.xml"); }
m_5c_associated_domains() { EXTRA=(--settings-file "$FIX/settings-ent.txt"); }
m_5d_plugins_folder() { EXTRA=(--binary "$FIX/app-plugins/Ikesu" --plist "$FIX/app/Info.plist"); }
m_6_no_device_marker() { EXTRA=(--device-build-log "$FIX/devlog-bad.txt"); }
m_missing_app_source() { rm -rf App; }
m_no_swift_line() { EXTRA=(--settings-file "$FIX/settings-no-swift.txt"); }
m_unreadable_swift() { mkdir -p App/Views; printf 'let x = 1\n' > App/Views/Mut.swift; chmod 000 App/Views/Mut.swift; }
m_missing_settings_file() { EXTRA=(--settings-file "$FIX/none.txt"); }
m_uitests_hook_name() { mkdir -p UITests; printf 'let d = "IKESU_HOOK_DIR"\n' > UITests/Mut.swift; }
m_t04_relay_policy() { sed -i '' '3s/.*/    public var allowInsecureLoopback: Bool   \/\/ 既定 false/' IkesuKit/Sources/IkesuProtocol/RelayURLPolicy.swift; }
# 記録の呼び出しを改行した形（呼び出し全体を単位にして見る）
m_2b_multiline_secret() { mkdir -p App/Adapters; cat > App/Adapters/Mut.swift <<'SWIFT'
logger.info(
    "本文 \(body, privacy: .public)"
)
SWIFT
}
m_2b_nested_parens_before_interp() { mkdir -p App/Adapters; cat > App/Adapters/Mut.swift <<'SWIFT'
logger.info(
    compute(1),
    "x \(secret)"
)
SWIFT
}
m_2b_paren_in_string() { mkdir -p App/Adapters; cat > App/Adapters/Mut.swift <<'SWIFT'
logger.info("a ) b \(secret)")
SWIFT
}
m_2b_paren_in_comment() { mkdir -p App/Adapters; cat > App/Adapters/Mut.swift <<'SWIFT'
logger.info(
    // note ) here
    "\(secret)"
)
SWIFT
}
m_2b_paren_in_interp_string() { mkdir -p App/Adapters; cat > App/Adapters/Mut.swift <<'SWIFT'
logger.info("\(f(")"))" + "\(secret)")
SWIFT
}
m_2b_multiline_string() { mkdir -p App/Adapters; cat > App/Adapters/Mut.swift <<'SWIFT'
logger.info("""
    body \(secret)
    """)
SWIFT
}
m_2b_block_comment_paren() { mkdir -p App/Adapters; cat > App/Adapters/Mut.swift <<'SWIFT'
logger.info(
    /* note ) and ( here */
    "\(secret)"
)
SWIFT
}
m_2b_multiline_string_quote() { mkdir -p App/Adapters; cat > App/Adapters/Mut.swift <<'SWIFT'
logger.info("""
    say " \(secret)
    """)
SWIFT
}
m_2c_unterminated() { mkdir -p App/Adapters; cat > App/Adapters/Mut.swift <<'SWIFT'
logger.info(
    "\(secret)"
SWIFT
}
m_2b_multiline_allowed() { mkdir -p App/Adapters; cat > App/Adapters/Mut.swift <<'SWIFT'
logger.info(
    "state \(state.rawValue)"
)
SWIFT
printf 'App/Adapters/Mut.swift\tlogger.info("state \\(state.rawValue)")\n' >> scripts/log-allowlist.txt; }
m_2b_multiline_plain_ok() { mkdir -p App/Adapters; cat > App/Adapters/Mut.swift <<'SWIFT'
logger.info(
    "plain"
)
SWIFT
}
# 配布の build の終了値（成功が必須・失敗が必須・失敗の理由の目印）
m_0a_release_failed() { RCARGS=(--release-rc 1 --sim-rc 0 --device-uitest-rc 1); }
m_0a_release_no_rc() { RCARGS=(--sim-rc 0 --device-uitest-rc 1); }
m_0b_sim_failed() { RCARGS=(--release-rc 0 --sim-rc 65 --device-uitest-rc 1); }
m_6a_device_warning_succeeded() { EXTRA=(--device-build-log "$FIX/devlog-warn.txt"); RCARGS=(--release-rc 0 --sim-rc 0 --device-uitest-rc 0); }
m_6_device_warning_failed() { EXTRA=(--device-build-log "$FIX/devlog-warn.txt"); }
m_6_device_note_failed() { EXTRA=(--device-build-log "$FIX/devlog-note.txt"); }
m_6_device_no_rc() { RCARGS=(--release-rc 0 --sim-rc 0); }
m_device_path_error_ok() { EXTRA=(--device-build-log "$FIX/devlog-ok-path.txt"); }

# ---------------------------------------------------------------- 流す

expect_clean base_clean m_none
expect_violation 1a v_1a_hook_in_views m_1a_hook_in_views "App/Views/Mut.swift"
expect_violation 1b v_1b_name_in_views m_1b_name_in_views "App/Views/Mut.swift"
expect_violation 1c v_1c_true_in_composition m_1c_true_in_composition "App/Composition/Mut.swift"
expect_violation 1c v_1c_true_split_lines m_1c_true_split_lines "App/Composition/Mut.swift"
expect_violation 1d v_1d_processinfo_in_kit m_1d_processinfo_in_kit "IkesuCore/Mut.swift"
expect_violation 2a v_2a_print_in_views m_2a_print_in_views "App/Views/Mut.swift"
expect_violation 2b v_2b_secret_in_os_log m_2b_secret_in_os_log "App/Adapters/Mut.swift"
expect_violation 2b v_2b_secret_in_logger m_2b_secret_in_logger "App/Adapters/Mut.swift"
expect_violation 2a v_2a_dump_in_views m_2a_dump_in_views "App/Views/Mut.swift"
expect_not_mentioned p_2b_allowed_state_log m_2b_allowed_state_log "App/Adapters/Mut.swift"
expect_not_mentioned p_fingerprint m_fingerprint_ok "App/Views/Mut.swift"
expect_violation 3a v_3a_hooks_in_release_xcconfig m_3a_hooks_in_release_xcconfig "Config/Release.xcconfig"
expect_violation 3b v_3b_no_hooks_in_uitest m_3b_no_hooks_in_uitest "Config/UITest.xcconfig"
expect_violation 3c v_3c_hooks_in_settings m_3c_hooks_in_settings "IKESU_TEST_HOOKS が有効"
expect_violation 3d v_3d_uitest_bundle_id m_3d_uitest_bundle_id ".uitest で終わっている"
expect_violation 3e v_3e_no_bundle_line m_3e_no_bundle_line "Release の設定が読めない"
expect_violation 4a v_4a_mark_in_binary m_4a_mark_in_binary "目印がある"
expect_violation 4b v_4b_hook_in_binary m_4b_hook_in_binary "IKESU_HOOK_ の文字がある"
expect_violation 4c v_4c_no_mark_in_sim m_4c_no_mark_in_sim "対照のアプリ（試験の構成）に目印が無い"
expect_violation 4a v_4_missing_binary m_4_missing_binary "配布ビルドの実行ファイルが無い"
expect_violation 5a v_5a_url_types_in_source m_5a_url_types_in_source "App/Info.plist に禁じた鍵"
expect_violation 5b v_5b_local_networking_in_built m_5b_local_networking_in_built "できた Info.plist に禁じた鍵"
expect_violation 5c v_5c_associated_domains m_5c_associated_domains "権利のファイル"
expect_violation 5d v_5d_plugins_folder m_5d_plugins_folder "PlugIns・Extensions"
expect_violation 6 v_6_no_device_marker m_6_no_device_marker "差し込み口の理由で失敗していない"
expect_not_mentioned p_uitests_hook_name m_uitests_hook_name "UITests/Mut.swift"
expect_not_mentioned p_t04_relay_policy m_t04_relay_policy "RelayURLPolicy.swift"
expect_not_mentioned p_no_swift_line m_no_swift_line "IKESU_TEST_HOOKS が有効"
expect_violation 1b v_1b_name_in_kit m_1b_name_in_kit "IkesuCore/Mut2.swift"
expect_violation 1c v_1c_equals m_1c_equals "App/Composition/Mut.swift"
expect_violation 1d v_1d_ifdebug m_1d_ifdebug "IkesuCore/Mut3.swift"
expect_violation 1e v_1e_sfspeech m_1e_sfspeech "App/Adapters/Mut.swift"
expect_violation 1e v_1e_sf_url m_1e_sf_url "App/Adapters/Mut.swift"
expect_violation 1e v_1e_tap m_1e_tap "App/Adapters/Mut.swift"
expect_violation 1e v_1e_interruption m_1e_interruption "App/Views/Mut.swift"
expect_not_mentioned p_1e_audio_tap_in_sfspeech m_1e_audio_tap_in_sfspeech_ok "[1h]"
expect_violation 1h v_1h_audio_tap_views m_1h_audio_tap_views "App/Views/Mut.swift"
expect_violation 1h v_1h_audio_tap_in_testhook m_1h_audio_tap_in_testhook "App/TestHooks/Mut.swift"
expect_violation 1e v_1e_request_only m_1e_request_only "App/Views/Mut.swift"
expect_violation 1e v_1e_in_testhook m_1e_in_testhook "App/TestHooks/Mut.swift"
expect_violation 1f v_1f_audiotap_in_testhook m_1f_audiotap_in_testhook "App/TestHooks/Mut.swift"
expect_violation 1f v_1f_tapframe_in_views m_1f_tapframe_in_views "App/Views/Mut.swift"
expect_violation 1f v_1f_buffer_in_kit m_1f_buffer_in_kit "IkesuCore/Mut4.swift"
expect_not_mentioned p_1f_allowed m_1f_allowed_ok "App/Adapters/TranscriptionRun.swift"
expect_violation 1e v_1e_multiline m_1e_multiline "App/Adapters/Mut.swift"
expect_not_mentioned p_1e_own_api m_1e_own_api_ok "[1e]"
expect_violation 1f v_1f_audiotap_in_views m_1f_audiotap_in_views "App/Views/Mut.swift"
expect_violation 1f v_1f_pcmbuffer_in_views m_1f_pcmbuffer_in_views "App/Views/Mut.swift"
expect_violation 1g v_1g_code_after_endif m_1g_code_after_endif "App/TestHooks/HookQRScanner.swift"
expect_violation 1g v_1g_code_before_if m_1g_code_before_if "App/TestHooks/Mut.swift"
expect_violation 1g v_1g_code_between m_1g_code_between "App/TestHooks/Mut.swift"
expect_not_mentioned p_1g_hook_ok m_1g_hook_ok "[1g]"
expect_violation 1g v_1g_else_outer m_1g_else_outer "App/TestHooks/Mut.swift"
expect_not_mentioned p_1g_else_inner m_1g_else_inner_ok "[1g]"
expect_violation 1g v_1g_subfolder m_1g_subfolder "App/TestHooks/Sub/Mut.swift"
expect_not_mentioned p_dot_print m_dot_print_ok "App/Views/Mut.swift"
expect_not_mentioned p_log_plain m_log_plain_ok "App/Adapters/Mut.swift"
expect_violation 2b v_2b_allowlist_prefix m_2b_allowlist_prefix "App/Adapters/Mut.swift"
expect_not_mentioned p_2b_allowlist_indented m_2b_allowlist_indented_ok "App/Adapters/Mut.swift"
expect_not_mentioned p_xcconfig_comment m_xcconfig_comment_ok "Config/Release.xcconfig"
expect_violation 2b v_2b_multiline_secret m_2b_multiline_secret "App/Adapters/Mut.swift"
expect_violation 2b v_2b_nested_parens_before_interp m_2b_nested_parens_before_interp "App/Adapters/Mut.swift"
expect_violation 2b v_2b_paren_in_string m_2b_paren_in_string "App/Adapters/Mut.swift"
expect_violation 2b v_2b_paren_in_comment m_2b_paren_in_comment "App/Adapters/Mut.swift"
expect_violation 2b v_2b_paren_in_interp_string m_2b_paren_in_interp_string "App/Adapters/Mut.swift"
expect_violation 2b v_2b_multiline_string m_2b_multiline_string "App/Adapters/Mut.swift"
expect_violation 2b v_2b_block_comment_paren m_2b_block_comment_paren "App/Adapters/Mut.swift"
expect_violation 2b v_2b_multiline_string_quote m_2b_multiline_string_quote "App/Adapters/Mut.swift"
expect_violation 2c v_2c_unterminated m_2c_unterminated "終わりが見つからない"
expect_not_mentioned p_2b_multiline_allowed m_2b_multiline_allowed "App/Adapters/Mut.swift"
expect_not_mentioned p_2b_multiline_plain m_2b_multiline_plain_ok "App/Adapters/Mut.swift"
expect_violation 0a v_0a_release_failed m_0a_release_failed "Release のビルドが失敗した"
expect_violation 0a v_0a_release_no_rc m_0a_release_no_rc "Release の終了値が無い"
expect_violation 0b v_0b_sim_failed m_0b_sim_failed "シミュレータ向け"
expect_violation 6a v_6a_device_warning_succeeded m_6a_device_warning_succeeded "実機向けの試験の構成のビルドが成功した"
expect_violation 6 v_6_device_warning_failed m_6_device_warning_failed "error: の行が無い"
expect_violation 6 v_6_device_note_failed m_6_device_note_failed "error: の行が無い"
expect_violation 6 v_6_device_no_rc m_6_device_no_rc "実機向けの試験の構成の終了値が無い"
expect_clean p_device_path_error_ok m_device_path_error_ok
# ---------------------------------------------------------------- 7（近道の形・配布の物の形・通知の決まり）
# 7c の変形は共有の材料を書き換えるので、1つごとに戻す（restore_meta）。7d の設定の変形も同じく戻す。
restore_meta() {
  rm -rf "$FIX/app/Metadata.appintents"; mkdir -p "$FIX/app/Metadata.appintents"
  cp "$FIX/meta-ok/"* "$FIX/app/Metadata.appintents/"
  cp "$FIX/settings-ok.orig" "$FIX/settings-ok.txt"
}
m_7a_intents_outside() { mkdir -p App/Views; printf 'import AppIntents\n' > App/Views/Mut.swift; }
meta_edit() { python3 -c "import json,sys; p=sys.argv[1]; d=json.load(open(p, encoding='utf-8')); $1; json.dump(d, open(p, 'w', encoding='utf-8'), ensure_ascii=False)" "$FIX/app/Metadata.appintents/extract.actionsdata"; }
m_7c_params() { meta_edit 'd["actions"]["OpenDecisionsIntent"]["parameters"]=[{"name":"x"}]'; }
m_7c_output() { meta_edit 'x=d["actions"]["OpenDecisionsIntent"]; x["outputType"]={"type":"x"}; x["outputFlags"]=1'; }
m_7c_enums() { meta_edit 'd["enums"]=[{"name":"E"}]'; }
m_7c_queries() { meta_edit 'd["queries"]={"Q":{}}'; }
m_7c_auth() { meta_edit 'x=d["actions"]["OpenDecisionsIntent"]; x["authenticationPolicy"]=0; x["isAuthPolExplicit"]=False'; }
m_7c_modes() { meta_edit 'x=d["actions"]["OpenDecisionsIntent"]; x["supportedModes"]=1; x["openAppWhenRun"]=False'; }
m_7c_targets() { meta_edit 'del d["actions"]["OpenDecisionsIntent"]["allowedTargets"]'; }
m_7b_extra_decl() { printf '\nstruct Extra {}\n' >> App/Intents/OpenDecisionsIntent.swift; }
m_7b_param() { printf '\n@Parameter var m: String\n' >> App/Intents/OpenDecisionsIntent.swift; }
m_7c_missing() { rm -rf "$FIX/app/Metadata.appintents"; }
m_7c_unreadable() { printf 'not json\n' > "$FIX/app/Metadata.appintents/extract.actionsdata"; }
m_7c_extra_action() { python3 - "$FIX/app/Metadata.appintents/extract.actionsdata" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
d["actions"]["Other"] = dict(d["actions"]["OpenDecisionsIntent"])
json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False)
PY
}
m_7c_entities() { python3 - "$FIX/app/Metadata.appintents/extract.actionsdata" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
d["entities"] = {"X": {}}
json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False)
PY
}
m_7d_background() { printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>UIBackgroundModes</key><array><string>fetch</string></array></dict></plist>\n' > App/Info.plist; }
m_7d_push() { sed "s|CODE_SIGN_ENTITLEMENTS = $|CODE_SIGN_ENTITLEMENTS = $FIX/ent-push.entitlements|" "$FIX/settings-ok.orig" > "$FIX/settings-ok.txt"; }
m_7e_usernotif() { mkdir -p App/Views; printf 'import UserNotifications\n' > App/Views/Mut.swift; }
m_7e_extra_decl() { printf '\nstruct Extra {}\n' >> App/Adapters/LocalNotifications.swift; }
m_7e_content() { printf '\nlet _x = { (c: UNMutableNotificationContent) in c.title = "x" }\n' >> App/Adapters/LocalNotifications.swift; }
m_7e_print() { printf '\nfunc _p() { print("x") }\n' >> IkesuKit/Sources/IkesuFeatures/ReminderModel.swift; }

expect_clean p_7_ok m_none
expect_violation 7a v_7a_intents_outside m_7a_intents_outside "App/Views/Mut.swift"
expect_violation 7b v_7b_extra_decl m_7b_extra_decl "宣言が、ちょうど"
expect_violation 7b v_7b_param m_7b_param "引数・戻り値"
expect_violation 7c v_7c_missing m_7c_missing "Metadata.appintents のフォルダが無い"
restore_meta
expect_violation 7c v_7c_unreadable m_7c_unreadable "読めない・知らない形"
restore_meta
expect_violation 7c v_7c_extra_action m_7c_extra_action "actions の鍵が"
restore_meta
expect_violation 7c v_7c_entities m_7c_entities "entities が空ではない"
restore_meta
expect_violation 7c v_7c_params m_7c_params "parameters が"
restore_meta
expect_violation 7c v_7c_output m_7c_output "outputType がある"
restore_meta
expect_violation 7c v_7c_enums m_7c_enums "enums が空の配列ではない"
restore_meta
expect_violation 7c v_7c_queries m_7c_queries "queries が空ではない"
restore_meta
expect_violation 7c v_7c_auth m_7c_auth "authenticationPolicy が 0"
restore_meta
expect_violation 7c v_7c_modes m_7c_modes "supportedModes が 1"
restore_meta
expect_violation 7c v_7c_targets m_7c_targets "allowedTargets が"
restore_meta
expect_violation 7d v_7d_background m_7d_background "近道と関係ない鍵"
expect_violation 7d v_7d_push m_7d_push "aps-environment"
restore_meta
expect_violation 7e v_7e_usernotif m_7e_usernotif "UserNotifications の語が"
expect_violation 7e v_7e_extra_decl m_7e_extra_decl "宣言が、ちょうど3つ"
expect_violation 7e v_7e_content m_7e_content "通知の中身に入れない語"
expect_violation 7e v_7e_print m_7e_print "ログを書く道具"
expect_error e_missing_app_source m_missing_app_source
expect_error e_unreadable_swift m_unreadable_swift
expect_error e_missing_settings_file m_missing_settings_file

echo "試験: ok $PASSED 件・ng $FAILED 件"
if [ "$FAILED" -gt 0 ]; then exit 1; fi
