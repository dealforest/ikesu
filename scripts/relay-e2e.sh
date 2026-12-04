#!/usr/bin/env bash
# 中継（apps/relay の Worker）を wrangler dev で手元に立て、Go の bridge（internal/bridge/android）を
# 本当につないで試す。Cloudflare のアカウントもネットも要らない（workerd を手元で動かす）。
#
#   ./scripts/relay-e2e.sh              # internal/bridge/android の RelayE2E 試験を流す
#   ./scripts/relay-e2e.sh -run HalfOpen # go test に追加の引数を渡す（後ろの -run が勝つ）
#   KEEP=1 ./scripts/relay-e2e.sh        # 試験の後も中継を残す（URL と鍵を表示する）
#
# 鍵は毎回作り直す。apps/relay/.dev.vars は使わず、書き換えもしない。
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
relay_dir="$root/apps/relay"
port="${PORT:-8788}"

if [ ! -d "$relay_dir/node_modules" ]; then
  (cd "$relay_dir" && npm ci --no-audit --no-fund)
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/ikesu-relay-e2e.XXXXXX")"
key="$(node -e 'console.log(require("crypto").randomBytes(32).toString("base64url"))')"
log="$work/wrangler.log"

umask 077
printf 'RELAY_KEY=%s\n' "$key" >"$work/relay.env"
# 自分のプロセスグループで起こし（set -m。macOS には setsid が無い）、片付けでは wrangler が起こした workerd ごと止める。
set -m
(cd "$relay_dir" && exec "$relay_dir/node_modules/.bin/wrangler" dev --ip 127.0.0.1 --port "$port" \
  --env-file "$work/relay.env" --persist-to "$work/state" >"$log" 2>&1) &
wrangler_pid=$!
set +m

cleanup() {
  if [ "${KEEP:-}" = "1" ]; then
    echo "中継を残しました: ws://127.0.0.1:$port  鍵: $key  止めるとき: kill -- -$wrangler_pid（ログ $log）"
    return
  fi
  kill -TERM -- "-$wrangler_pid" 2>/dev/null || true
  wait "$wrangler_pid" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

# 中継が答える（/ は 404 の not found）まで待つ。
for _ in $(seq 1 120); do
  if [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/" || true)" = "404" ]; then
    break
  fi
  if ! kill -0 "$wrangler_pid" 2>/dev/null; then
    echo "wrangler dev が止まりました:" >&2
    cat "$log" >&2
    exit 1
  fi
  sleep 0.5
done

cd "$root"
IKESU_RELAY_E2E_URL="ws://127.0.0.1:$port" IKESU_RELAY_E2E_KEY="$key" \
  go test ./internal/bridge/android/ -count=1 -run RelayE2E -v "$@"
