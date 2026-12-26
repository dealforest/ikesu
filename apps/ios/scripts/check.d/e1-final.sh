# 完了の確かめ E1（最後）: 4つの結果がそろっていることを見てから、保存の分離（UITest と Debug の2回）を確かめ、
# カバレッジ B を判定する（設計 9.1・9.4）。先に e1-iphone・e1-ipad を流す。これだけを流しても、プロジェクトは作り直す。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"
. "$CHECK_SCRIPTS/check.d/_project.sh"
. "$CHECK_SCRIPTS/check.d/_e1.sh"
cd "$CHECK_IOS"

regenerate_project
e1_require_results .build

e1_clean_keychain
e1_keychain_run UITest .build/keychain-write.xcresult UITests/required-keychain-write.txt
python3 "$CHECK_SCRIPTS/check-xcresult.py" --bundle .build/keychain-write.xcresult \
  --required UITests/required-keychain-write.txt --slow-lists "$CHECK_SCRIPTS/check.d/slow-tests.d" $(duration_args)
e1_keychain_run Debug .build/keychain-read.xcresult UITests/required-keychain-read.txt
python3 "$CHECK_SCRIPTS/check-xcresult.py" --bundle .build/keychain-read.xcresult \
  --required UITests/required-keychain-read.txt --slow-lists "$CHECK_SCRIPTS/check.d/slow-tests.d" $(duration_args)

# 試験用の構成と配布の構成で、保存の場所（Bundle ID）が分かれていること
ui_bid="$(xcodebuild -showBuildSettings -project Ikesu.xcodeproj -target Ikesu -configuration UITest 2>/dev/null \
  | awk -F' = ' '/^ *PRODUCT_BUNDLE_IDENTIFIER = /{print $2; exit}')"
dbg_bid="$(xcodebuild -showBuildSettings -project Ikesu.xcodeproj -target Ikesu -configuration Debug 2>/dev/null \
  | awk -F' = ' '/^ *PRODUCT_BUNDLE_IDENTIFIER = /{print $2; exit}')"
case "$ui_bid" in *.uitest) ;; *) echo "失敗: UITest の Bundle ID が .uitest で終わらない: $ui_bid" >&2; exit 1 ;; esac
case "$dbg_bid" in *.uitest) echo "失敗: Debug の Bundle ID が .uitest で終わっている: $dbg_bid" >&2; exit 1 ;; esac
echo "Bundle ID: UITest=$ui_bid Debug=$dbg_bid"

# カバレッジ B（判定の下限は変えない。足りなければ失敗する）
bash "$CHECK_IOS/scripts/coverage-b.sh" .build
