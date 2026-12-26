#!/usr/bin/env bash
# G1: E2E の Go の道具（pairhelper・screencheck）のビルドと vet。試験は流さない（設計 9章「試験の時間」）。
# 道具は testdata の中にあり、リポジトリ全体の `./...` の対象に入らない（信頼台帳が見るのは cmd・internal・tests・tools だけ）。
# bridge の側の変更で壊れても気づけるように、CI で流す k3 からも呼ぶ。
# 作業の場所は $CHECK_REPO（リポジトリの直下）。実行ファイルは一時フォルダに作り、リポジトリに残さない。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"

TMP="$(mktemp -d "${IKESU_E2E_TMP:-${TMPDIR:-/tmp}}/ike-g1.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

cd "$CHECK_REPO"
go build -o "$TMP/pairhelper" ./apps/ios/e2e/testdata/pairhelper
go build -o "$TMP/screencheck.test" ./apps/ios/e2e/testdata/screencheck
GOOS=linux go vet ./apps/ios/e2e/testdata/pairhelper ./apps/ios/e2e/testdata/screencheck
GOOS=darwin go vet ./apps/ios/e2e/testdata/pairhelper ./apps/ios/e2e/testdata/screencheck
echo "G1: ビルドと vet（linux・darwin）が通った"
