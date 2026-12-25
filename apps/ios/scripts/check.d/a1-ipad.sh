# iPad の UI テストと単体試験（設計 9.1・9.3）: iPad Pro 13-inch (M5)、次に iPad mini (A17 Pro) で流し、
# 結果を端末ごとに読む。一覧は、単体試験（作った一覧）と iPad の必須の一覧の2つ。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"
. "$CHECK_SCRIPTS/check.d/_project.sh"
cd "$CHECK_IOS"

regenerate_project
app_test_classes

run_ui_tests .build/a1-ipad-13.xcresult "$IPAD" .build/app-classes.txt UITests/required-a1-ipad.txt
check_result .build/a1-ipad-13.xcresult .build/app-classes.txt UITests/required-a1-ipad.txt

run_ui_tests .build/a1-ipad-mini.xcresult "$IPAD_MINI" .build/app-classes.txt UITests/required-a1-ipad.txt
check_result .build/a1-ipad-mini.xcresult .build/app-classes.txt UITests/required-a1-ipad.txt
