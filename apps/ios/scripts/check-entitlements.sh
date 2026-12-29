#!/usr/bin/env bash
# 権限のファイルに、Enhanced Security の値が正しい型でそろっているかを見る。違反を1行ずつ標準出力に出し、1つでもあれば 1 で終わる。
# 配布の検査（check-release.sh の 7b）と、Archive の時の検査（check-archive.sh）の両方が使う。値を書く所は、ここだけ。
# 使い方: check-entitlements.sh <権限のファイル>
set -euo pipefail
file="${1:?権限のファイルが要る}"
bad=0
say() { echo "$1"; bad=1; }

if ! xml="$(plutil -convert xml1 -o - "$file" 2>/dev/null)"; then echo "権限のファイルが読めない: $file"; exit 1; fi

# 値は、Xcode が権限を足した時に入れる物と同じ。型も見る（真偽の true と文字の "true" は、値だけ取り出すと同じ文字になる）
while read -r type key want; do
  got="$(plutil -extract "${key//./\\.}" raw -expect "$type" -o - "$file" 2>/dev/null)" || got=""
  if [ "$got" != "$want" ]; then say "権限のファイルの値か型が違う: ${key}（要る値: ${want}、型: ${type}）"; fi
done <<'KEYS'
bool com.apple.security.hardened-process true
bool com.apple.security.hardened-process.dyld-ro true
string com.apple.security.hardened-process.enhanced-security-version-string 2
bool com.apple.security.hardened-process.hardened-heap true
string com.apple.security.hardened-process.platform-restrictions-string 2
KEYS

# ハードウェアのメモリの印付けは、まだ入れない。鍵の行だけを見る（変換した後なので、注釈の文字は残らない）
if grep -qF '<key>com.apple.security.hardened-process.checked-allocations' <<< "$xml"; then
  say "権限のファイルに checked-allocations がある（ハードウェアのメモリの印付けは、対応する実機で確かめてから入れる）"
fi
exit "$bad"
