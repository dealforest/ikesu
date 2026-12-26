# no-timeout
# E1 の全体（設計 9.1・9.3）: r1 → e1-iphone → e1-ipad → e1-final を順に流す。同じ端末・相手のポートを取り合うので、同時には流さない。
# 1つでも失敗したら、そこで止める。最後に、それぞれにかかった時間を並べて出す。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"
cd "$CHECK_IOS"

# 前の回の結果を消す（今回の結果として数えられないように）
rm -rf .build/ui-iphone.xcresult .build/app-iphone.xcresult .build/ui-ipad.xcresult .build/app-ipad.xcresult \
  .build/keychain-write.xcresult .build/keychain-read.xcresult

NAMES=()
SECS=()
print_times() {
  local i
  echo "== E1 の時間"
  for i in "${!NAMES[@]}"; do echo "  ${NAMES[$i]}: ${SECS[$i]} 秒"; done
}
trap print_times EXIT

for name in r1 e1-iphone e1-ipad e1-final; do
  start=$(date +%s)
  rc=0
  bash "$CHECK_SCRIPTS/check.sh" "$name" || rc=$?
  NAMES+=("$name")
  SECS+=("$(( $(date +%s) - start ))")
  if [ "$rc" -ne 0 ]; then
    echo "E1 は $name で失敗した（終了 $rc）" >&2
    exit "$rc"
  fi
done
echo "E1: 全部通った"
