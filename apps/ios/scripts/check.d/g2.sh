#!/usr/bin/env bash
# G2: 隔離した本物の中継・ikesu・bridge 2組を相手に、アプリの代わりの試験（screencheck）を1回流す（設計 9.3）。
# 使い方: check.sh g2 [--refresh]
#   --refresh: 守りの試験の材料（Fixtures/real-screen.bin）を採り直す。無いときは、確かめが通った材料を置く。
# 合格: 決めた試験が全部 pass、skip も fail も 0。時間は同じ結果から判定（標準 5 秒・一覧の上限）。
set -euo pipefail
. "$CHECK_SCRIPTS/check-lib.sh"

REFRESH=0
case "${1:-}" in
  --refresh) REFRESH=1 ;;
  "") ;;
  *) echo "使い方: check.sh g2 [--refresh]" >&2; exit 2 ;;
esac

RUN="$CHECK_IOS/e2e/run.sh"
OUT="$CHECK_IOS/.build"
mkdir -p "$OUT"
JSON="$OUT/g2-test.json"
CAP_DIR="$(mktemp -d "${IKESU_E2E_TMP:-${TMPDIR:-/tmp}}/ike-g2.XXXXXX")"
CAPTURE="$CAP_DIR/capture.bin"
FIXTURE="$CHECK_IOS/IkesuKit/Tests/IkesuLinkTests/Fixtures/real-screen.bin"
FIXTURE_README="$CHECK_IOS/IkesuKit/Tests/IkesuLinkTests/Fixtures/README.md"

# 相手を立てる（失敗したら run.sh が片付ける）。最後に必ず止める。
T=""
cleanup() {
  if [ -n "$T" ]; then
    IKESU_E2E_DIR="$T" env -u BASH_ENV -u ENV "$RUN" --stop || true
  fi
  rm -rf "$CAP_DIR"
}
trap cleanup EXIT
T="$(env -u BASH_ENV -u ENV "$RUN" --env-only)"

# 試験の名前（一覧の正。飛ばされた・落ちた・無い名前は失敗にする）。
REQUIRED="TestScreenOpens TestScreenShowsIkesu TestTypedCommandRuns TestScreenCloses TestTwoMachinesDoNotMix TestBeatRules TestResizeChangesPane TestAnswerBeforeOperateIsRejected TestNativeMenuSignal TestNativeMenuTabSignal TestCaptureRealOutput"

rc=0
(cd "$CHECK_REPO" && IKESU_IOS_E2E_ENV="$T/env.json" IKESU_IOS_CAPTURE_OUT="$CAPTURE" \
  go test -count=1 -json ./apps/ios/e2e/testdata/screencheck/) > "$JSON" || rc=$?
if [ "$rc" -ne 0 ] && ! grep -q '"Action":"fail"' "$JSON"; then
  echo "G2: go test が失敗（終了 $rc）" >&2
  exit "$rc"
fi

python3 -I - "$JSON" $REQUIRED <<'PY'
import json, sys
path, required = sys.argv[1], sys.argv[2:]
passed, failed, skipped = set(), set(), set()
for line in open(path, encoding="utf-8"):
    line = line.strip()
    if not line.startswith("{"):
        continue
    ev = json.loads(line)
    name = ev.get("Test")
    if not name:
        continue
    if ev.get("Action") == "pass": passed.add(name)
    elif ev.get("Action") == "fail": failed.add(name)
    elif ev.get("Action") == "skip": skipped.add(name)
missing = [n for n in required if n not in passed]
problems = []
if missing: problems.append("通っていない試験: " + ", ".join(missing))
if failed: problems.append("落ちた試験: " + ", ".join(sorted(failed)))
if skipped: problems.append("飛ばされた試験: " + ", ".join(sorted(skipped)))
if problems:
    print("G2: " + "; ".join(problems), file=sys.stderr)
    sys.exit(1)
print(f"G2: 決めた {len(required)} 件が全部 pass（skip・fail は 0）")
PY

# 個別の結果を報告した後でも、go test が失敗（終了コードが 0 でない）なら、必ず失敗で終わる
if [ "$rc" -ne 0 ]; then
  echo "G2: go test が終了 $rc で終わった（個別の結果が通っていても失敗）" >&2
  exit "$rc"
fi

python3 "$CHECK_SCRIPTS/durations.py" --lists "$CHECK_SCRIPTS/check.d/slow-tests.d" --limit 5 \
  --gojson "$JSON" --strict $(duration_args)

# 守りの試験の材料。無いとき、または --refresh のときだけ、確かめに通った物を置く（既にあれば置き換えない）。
if [ "$REFRESH" = 1 ] || [ ! -f "$FIXTURE" ]; then
  [ -s "$CAPTURE" ] || { echo "G2: 材料が採れていない" >&2; exit 1; }
  cp "$CAPTURE" "$FIXTURE"
  chmod 644 "$FIXTURE"
  python3 -I - "$JSON" "$FIXTURE_README" <<'PY'
import json, re, sys, datetime
path, readme = sys.argv[1], sys.argv[2]
found = {}
for line in open(path, encoding="utf-8"):
    line = line.strip()
    if not line.startswith("{"):
        continue
    out = json.loads(line).get("Output", "")
    m = re.search(r"材料に入った種類 (.+?): (true|false)", out)
    if m:
        found[m.group(1)] = m.group(2) == "true"
lines = [f"- {k}: {'入っている' if v else '入っていない'}" for k, v in found.items()]
open(readme, "w", encoding="utf-8").write(
    "# 守りの試験の材料（real-screen.bin）\n\n"
    "本物の ikesu の画面の出力を、`check.sh g2 --refresh` で採った（採った日: "
    + datetime.date.today().isoformat() + "）。\n\n"
    "- 採り方: `apps/ios/e2e/testdata/screencheck` の `TestCaptureRealOutput`。列 80・行 24 の画面に、"
    "日本語・色・リンク・Kitty の画像・clear・メニューを通し、届いた順の出力をつないだ物（512 KB まで）。\n"
    "- 確かめ: 利用者の名前・ホスト名・ふだんの HOME が、生のバイトと OSC 7767 の中身の両方に無いこと（試験が確かめる）。\n"
    "- 材料に入った種類:\n" + "\n".join("  " + l for l in lines) + "\n")
PY
  echo "G2: 守りの試験の材料を置いた（${FIXTURE}）"
fi
