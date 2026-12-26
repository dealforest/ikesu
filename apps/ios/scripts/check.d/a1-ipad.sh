# iPad の UI テストと単体試験（設計 9.1・9.3）: ビルドは1回、試験は iPad Pro 13-inch (M5) と iPad mini (A17 Pro) で同時に流し、
# 結果を端末ごとに読む。一覧は、単体試験（作った一覧）と iPad の必須の一覧の2つ。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"
. "$CHECK_SCRIPTS/check.d/_project.sh"
cd "$CHECK_IOS"

regenerate_project
app_test_classes

build_ui_tests "$IPAD"

run_ui_tests .build/a1-ipad-13.xcresult "$IPAD" .build/app-classes.txt UITests/required-a1-ipad.txt > .build/a1-ipad-13.log 2>&1 &
pro=$!
run_ui_tests .build/a1-ipad-mini.xcresult "$IPAD_MINI" .build/app-classes.txt UITests/required-a1-ipad.txt > .build/a1-ipad-mini.log 2>&1 &
mini=$!

# 2台とも終わるまで待ち、記録を出してから判定する（片方が落ちても、もう片方の結果も見る）。
failed=0
wait "$pro" || failed=1
wait "$mini" || failed=1
cat .build/a1-ipad-13.log .build/a1-ipad-mini.log
check_result .build/a1-ipad-13.xcresult .build/app-classes.txt UITests/required-a1-ipad.txt || failed=1
check_result .build/a1-ipad-mini.xcresult .build/app-classes.txt UITests/required-a1-ipad.txt || failed=1
exit "$failed"
