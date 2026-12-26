#!/usr/bin/env bash
# G1: E2E の Go の道具（pairhelper・screencheck）のビルドと vet。試験は流さない（設計 9章「試験の時間」）。
# 作業の場所は $CHECK_REPO（リポジトリの直下）。実行ファイルは一時フォルダに作り、リポジトリに残さない。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"

TMP="$(mktemp -d "${IKESU_E2E_TMP:-${TMPDIR:-/tmp}}/ike-g1.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

cd "$CHECK_REPO"
go build -o "$TMP/pairhelper" ./apps/ios/e2e/pairhelper
go build -o "$TMP/screencheck.test" ./apps/ios/e2e/screencheck
GOOS=linux go vet ./apps/ios/e2e/...
GOOS=darwin go vet ./apps/ios/e2e/...
echo "G1: ビルドと vet（linux・darwin）が通った"
