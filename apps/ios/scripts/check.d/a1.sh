# 完了の確かめ A1（設計 9.1・9.3）: 軽い UI テストと、アプリの単体試験を iPhone 18 Pro で流して結果を読み、
# iPad Pro 13-inch (M5) で build する。本物の相手が要る E2E は流さない。署名なし。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"
. "$CHECK_SCRIPTS/check.d/_project.sh"
cd "$CHECK_IOS"

python3 "$CHECK_SCRIPTS/test_check_xcresult.py"
regenerate_project
app_test_classes

build_ui_tests "$IPHONE"
run_ui_tests .build/a1.xcresult "$IPHONE" .build/app-classes.txt UITests/required-a1-iphone.txt
check_result .build/a1.xcresult .build/app-classes.txt UITests/required-a1-iphone.txt

# iPad で build（試験は a1-ipad が流す）。
xcodebuild build -project Ikesu.xcodeproj -scheme Ikesu -configuration UITest \
  -destination "platform=iOS Simulator,name=$IPAD" CODE_SIGNING_ALLOWED=NO

# 試験用の構成と配布の構成の Bundle ID（9.4章）。UITest は .uitest で終わり、Release は終わらない。
ui_bid="$(xcodebuild -showBuildSettings -project Ikesu.xcodeproj -target Ikesu -configuration UITest 2>/dev/null \
  | awk -F' = ' '/^ *PRODUCT_BUNDLE_IDENTIFIER = /{print $2; exit}')"
rel_bid="$(xcodebuild -showBuildSettings -project Ikesu.xcodeproj -target Ikesu -configuration Release 2>/dev/null \
  | awk -F' = ' '/^ *PRODUCT_BUNDLE_IDENTIFIER = /{print $2; exit}')"
case "$ui_bid" in *.uitest) ;; *) echo "失敗: UITest の Bundle ID が .uitest で終わらない: $ui_bid" >&2; exit 1 ;; esac
case "$rel_bid" in *.uitest) echo "失敗: Release の Bundle ID が .uitest で終わっている: $rel_bid" >&2; exit 1 ;; esac
echo "Bundle ID: UITest=$ui_bid Release=$rel_bid"

# 配布の構成（署名なし・実機向け）が通る。
xcodebuild build -project Ikesu.xcodeproj -scheme Ikesu -configuration Release \
  -destination "generic/platform=iOS" CODE_SIGNING_ALLOWED=NO
