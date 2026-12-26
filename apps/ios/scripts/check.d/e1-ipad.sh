# 完了の確かめ E1（iPad）: 相手を立てて、iPad Pro 13-inch (M5) で UI テストとアプリの単体試験を流す（設計 9.1・9.3）。
# 流す時は locked.py で（決まった端末と相手のポートを、ほかの作業と取り合わない）。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"
. "$CHECK_SCRIPTS/check.d/_project.sh"
. "$CHECK_SCRIPTS/check.d/_e1.sh"
cd "$CHECK_IOS"

e1_clean_device ipad   # 準備で落ちても、前の回の「最後まで通った」印を残さない
regenerate_project
app_test_classes
e1_device_run ipad "$IPAD"
