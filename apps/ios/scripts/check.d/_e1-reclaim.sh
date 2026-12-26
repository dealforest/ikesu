# e1 が期限で強制終了された後の片付け（check.sh が呼ぶ）。控え（.build/e1-owned）のうち、作った実行がもう無い物だけを消す。
set -euo pipefail
. "$CHECK_SCRIPTS/check.d/_e1.sh"
cd "$CHECK_IOS"
e1_reclaim
