# 完了の確かめ R1（設計 9.4 の3）: 今の作業フォルダからプロジェクトを作り直し、配布ビルドの検査（1〜6）を流し、
# その検査の試験（違反を1つずつ入れた写し）と、カバレッジ B の合わせ方の試験を流す。どれかが失敗すれば失敗で終わる。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"
. "$CHECK_SCRIPTS/check.d/_project.sh"
cd "$CHECK_IOS"

regenerate_project
bash "$CHECK_SCRIPTS/check-release.sh"
bash "$CHECK_SCRIPTS/test_check_release.sh"
bash "$CHECK_SCRIPTS/test_coverage_b.sh"
