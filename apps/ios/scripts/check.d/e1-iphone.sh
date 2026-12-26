# 完了の確かめ E1（iPhone）: 相手を立てて、iPhone 18 Pro で UI テストとアプリの単体試験を流す（設計 9.1・9.3）。
# 流す時は locked.py で（決まった端末と相手のポートを、ほかの作業と取り合わない）。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"
. "$CHECK_SCRIPTS/check.d/_project.sh"
. "$CHECK_SCRIPTS/check.d/_e1.sh"
cd "$CHECK_IOS"

regenerate_project
app_test_classes
e1_device_run iphone "$IPHONE"
