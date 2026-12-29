#!/usr/bin/env bash
# Xcode から直接 Archive した時も、Enhanced Security が外れていれば失敗させる（project.yml の「配布の守りを確かめる」が呼ぶ）。
# 配布の検査（check.sh r1）を流さずに、守りの無い配布物を作ってしまう道をふさぐ。
# 使うのは、ビルドが渡す値（ACTION・SRCROOT・ARCHS など）だけ。Archive でない時は、何もしない。
set -euo pipefail
if [ "${ACTION:-}" != install ]; then exit 0; fi
bad=0
say() { echo "error: 守りの外れた配布物は作れない: $1"; bad=1; }

if [ "${ENABLE_ENHANCED_SECURITY:-}" != YES ] || [ -z "${CODE_SIGN_ENTITLEMENTS:-}" ]; then
  say "Enhanced Security が外れている（構成: ${CONFIGURATION:-不明}）。Release で作る。Local.xcconfig に IKESU_ENHANCED_SECURITY の行があれば消す"
else
  case "$CODE_SIGN_ENTITLEMENTS" in /*) file="$CODE_SIGN_ENTITLEMENTS" ;; *) file="$SRCROOT/$CODE_SIGN_ENTITLEMENTS" ;; esac
  out="$("$(dirname "$0")/check-entitlements.sh" "$file")" || while IFS= read -r line; do say "$line"; done <<< "${out:-権限のファイルを調べられない: $file}"
fi
if [ "${ENABLE_POINTER_AUTHENTICATION:-}" != YES ]; then say "ポインタの署名（ENABLE_POINTER_AUTHENTICATION）が有効になっていない"; fi
for arch in arm64 arm64e; do
  case " ${ARCHS:-} " in *" $arch "*) ;; *) say "作る形に ${arch} が無い（形: ${ARCHS:-読めない}）" ;; esac
done
exit "$bad"
