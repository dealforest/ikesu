#!/usr/bin/env bash
# E2E の相手（本物の中継・隔離した ikesu サーバー・bridge 2組・判断待ち）を一時フォルダに立てて見張る（設計 9.3）。
# 試験は流さない。試験（screencheck・UI テスト）は、この見張りへ命令を送って使う。
#
#   apps/ios/e2e/run.sh --env-only     相手を立て、見張りを裏で動かして戻る。標準出力に一時フォルダを出す
#   apps/ios/e2e/run.sh --do <命令> …  立っている見張りに命令を1つ送り、結果を標準出力へ（IKESU_E2E_DIR が要る）
#   apps/ios/e2e/run.sh --stop         自分が起こしたプロセスだけを番号で止め、一時フォルダを消す（IKESU_E2E_DIR が要る）
#
# 一時フォルダ（T）は IKESU_E2E_TMP（無ければ /tmp）の下に mktemp で作る。TMPDIR は使わない: 長くて、iPhone の画面ではパスが2行に折れ、
# 「パスの長押し」の試験（S13・S14）ができない（ペインの中で折れたパスをつながないのは、Android 版と同じ）。
# T の中では相対パスだけで作る・消す。pid は T/pid/<名前> に書く。止めるときは、
# 「その pid の実行の行に T のパスが入っている」ことを確かめてから止める（番号の使い回しを避ける）。
# 鍵（T/session.env・relay.env）は T の中だけに置き、T と一緒に消す。鍵・QR・6桁は表示もログもしない。
# 呼び元のシェルの起動時の設定（BASH_ENV など）は読まない。
unset BASH_ENV ENV
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
# shellcheck source=env.sh
. "$HERE/env.sh"

RELAY_PORT="${IKESU_IOS_E2E_RELAY_PORT:-8797}"
HTTP_PORT="${IKESU_IOS_E2E_HTTP_PORT:-8798}"

die() { echo "失敗: $*" >&2; exit 1; }

# pid を記録する。名前 → T/pid/<名前>
record_pid() { printf '%s\n' "$2" > "pid/$1"; }

# 記録した pid が、自分の一時フォルダのプロセスの時だけ止める。
kill_named() {
  local name="$1" pid cmd i
  [ -f "pid/$name" ] || return 0
  pid="$(cat "pid/$name")"
  cmd="$(ps -o command= -p "$pid" 2>/dev/null || true)"
  if [ -n "$cmd" ] && [[ "$cmd" == *"$T"* ]]; then
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    kill -CONT -- "-$pid" 2>/dev/null || kill -CONT "$pid" 2>/dev/null || true   # 一時停止中は、起こすまで TERM を受けない
    for i in $(seq 1 50); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
  fi
  rm -f "pid/$name"
}

# 自分の一時フォルダのパスを引数に持つプロセスが残っていれば止める（この run.sh 自身は除く）。
kill_leftovers() {
  local p
  for p in $(pgrep -f -- "$T" 2>/dev/null || true); do
    [ "$p" = "$$" ] && continue
    kill -KILL "$p" 2>/dev/null || true
  done
}

# ポートが使われているか（聞いている相手がいるか）を見る。bind で見ない: 前の試験の接続が TIME_WAIT で残っていると、
# 聞いている相手が無くても bind が失敗するため。
port_free() {
  python3 -I -c 'import socket,sys
s=socket.socket()
s.settimeout(1)
busy = s.connect_ex(("127.0.0.1", int(sys.argv[1]))) == 0
s.close()
sys.exit(1 if busy else 0)' "$1"
}

# 状態を見て待つ（時間だけの sleep で合否を決めない）。wait_until <秒> <コマンド…>
wait_until() {
  local limit="$1" i
  shift
  for i in $(seq 1 $((limit * 10))); do
    "$@" && return 0
    sleep 0.1
  done
  return 1
}

check_pc() { case "$1" in A|a) echo a ;; B|b) echo b ;; *) die "PC は A か B" ;; esac; }
upper() { echo "$1" | tr a-z A-Z; }

# PC の ikesu を env -i の環境で動かす（親の変数は渡さない）。引数: <a|b> 命令…
ik_as() {
  local pc="$1" envs=() line
  shift
  while IFS= read -r line; do envs+=("$line"); done < <(e2e_pc_env "$T" "$pc")
  env -i "${envs[@]}" "$T/bin/ikesu" "$@"
}

# 背景で起こす（pid を記録）。引数: <a|b> <pid の名前> <ログ> 命令…
ik_as_bg() {
  local pc="$1" name="$2" logf="$3" envs=() line
  shift 3
  while IFS= read -r line; do envs+=("$line"); done < <(e2e_pc_env "$T" "$pc")
  set -m
  ( e2e_exec_with_ctrl_c env -i "${envs[@]}" "$T/bin/ikesu" "$@" ) >> "$logf" 2>&1 &
  record_pid "$name" "$!"
  set +m
}

bridge_count() { grep -c '中継につながりました' "$T/$1-bridge.log" 2>/dev/null || true; }
bridge_connected() { # <a|b> <前の数>
  local now
  now="$(bridge_count "$1")"
  [ "${now:-0}" -gt "${2:-0}" ]
}

start_bridge() { # <a|b>
  local pc="$1" before
  before="$(bridge_count "$pc")"
  ik_as_bg "$pc" "bridge-$pc" "$T/$pc-bridge.log" bridge android run
  wait_until 20 bridge_connected "$pc" "${before:-0}" || die "PC $pc の bridge が中継につながりません: $(tail -n 3 "$T/$pc-bridge.log")"
}

start_pc() { # <a|b>: サーバー → 中継の設定（無いときだけ）→ bridge
  local pc="$1"
  mkdir -p "$pc/.config/ikesu" "$pc/b" "$pc/c" "$pc/s"
  # 非ログインの shell にする（macOS の /etc/bashrc が、ユーザー名とホスト名の入った PS1 を出すのを避ける）。
  # allow_nested: 試験を ikesu のペインの中から流すと、祖先にふだんの ikesu サーバーがいて、起動を断られる。
  printf 'onboarding = false\n\n[terminal]\nshell_mode = "non_login"\n\n[experimental]\nallow_nested = true\n' > "$pc/.config/ikesu/config.toml"
  ik_as_bg "$pc" "server-$pc" "$T/$pc-server.log" server
  wait_until 20 ik_as "$pc" server ping >/dev/null 2>&1 || die "PC $pc の ikesu サーバーが起きません: $(tail -n 3 "$T/$pc-server.log")"
  if [ ! -f "$pc/c/relay.json" ]; then
    ik_as "$pc" bridge android relay-setup --url "ws://127.0.0.1:$RELAY_PORT" --key "$RELAY_KEY" >/dev/null \
      || die "PC $pc の relay-setup が失敗"
  fi
  start_bridge "$pc"
}

relay_ready() { [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$RELAY_PORT/" || true)" = "404" ]; }

# 中継の点検用のポート（wrangler の inspector）。決めておかないと、どの wrangler も 9229 を取りに行き、
# 2つの列を同時に起こした時に、後の方が「Address already in use」で終わる。
inspector_port() { echo $((RELAY_PORT + 2)); }

start_relay() {
  set -m
  ( cd "$REPO/apps/relay" && exec env -i HOME="$T" PATH="$NODE_DIR:/usr/bin:/bin" \
      "$RELAY_WRANGLER" dev --ip 127.0.0.1 --port "$RELAY_PORT" --inspector-port "$(inspector_port)" --env-file "$T/relay.env" \
      --persist-to "$T/relay-state" >> "$T/wrangler.log" 2>&1 ) &
  record_pid relay "$!"
  set +m
  # 記録は一時フォルダごと消えるので、起きなかった時は最後の所をここで出す
  wait_until 90 relay_ready || { tail -20 "$T/wrangler.log" >&2; die "中継（wrangler dev）が起きません（$T/wrangler.log）"; }
}

HTTP_PY='
import http.server, sys
port, logf, root = int(sys.argv[1]), sys.argv[2], sys.argv[3]
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **k):
        super().__init__(*a, directory=root, **k)
    def log_message(self, fmt, *args):
        with open(logf, "a") as f:
            f.write("request\n")
http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
'

start_http() {
  set -m
  python3 -I -c "$HTTP_PY" "$HTTP_PORT" "$T/http-requests.log" "$T/http" >> "$T/http.log" 2>&1 &
  record_pid http "$!"
  set +m
  wait_until 20 curl -s -o /dev/null "http://127.0.0.1:$HTTP_PORT/" || die "S14 用の HTTP サーバーが起きません"
}

# 組（group）の判断待ちを、ソケットに直接 decision.create で作る（CLI では group を付けられない）。
# 標準入力: 選択肢の行（id<TAB>ラベル<TAB>役割<TAB>group<TAB>group_label）。引数: ソケット 見出し 本文
GROUPASK_PY='
import json, socket, sys
sock_path, title, body = sys.argv[1], sys.argv[2], sys.argv[3]
options = []
for line in sys.stdin.read().splitlines():
    if not line.strip():
        continue
    oid, label, role, group, glabel = line.split("\t")
    options.append({"id": oid, "label": label, "role": role, "group": group, "group_label": glabel})
req = {"id": "e2e-group", "method": "decision.create",
       "params": {"kind": "ask", "title": title, "body": body, "options": options,
                  "allow_text": False, "multi_select": False}}
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(10)
s.connect(sock_path)
s.sendall((json.dumps(req, ensure_ascii=False) + "\n").encode())
resp = b""
while not resp.endswith(b"\n"):
    chunk = s.recv(65536)
    if not chunk:
        break
    resp += chunk
s.close()
if b"\"error\"" in resp:
    sys.exit(1)
'

# 見張りの命令。どれも「その時の状態を見て」結果を出す。失敗は終了コードにする。

# 登録の助けの入力（FIFO）に残った行を捨てる。待たずに読む形で開いて、空になるまで読む。
# シェルの read -t 0 は使わない: macOS の bash 3.2 では、読める行があっても必ず失敗で返る。
drain_pair_fifo() {
  python3 -I -c '
import os, sys
for path in sys.argv[1:]:
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
    try:
        while os.read(fd, 65536):
            pass
    except BlockingIOError:
        pass
    finally:
        os.close(fd)' pair-a.in pair-b.in
}

cmd_reset() {
  kill_named bridge-a; kill_named bridge-b
  kill_named server-a; kill_named server-b
  # 前の回の判断待ち（pid/ask-*）と、登録の助け（pair-a・pair-b）のプロセスを止める。記録が無い・別の物なら何もしない
  local f
  for f in pid/ask-*; do
    [ -e "$f" ] || continue
    kill_named "$(basename "$f")"
  done
  kill_named pair-a; kill_named pair-b
  rm -f ask-*.out ask-*.rc pair-a.out pair-b.out
  drain_pair_fifo
  local pc
  for pc in a b; do
    rm -rf "$pc"
  done
  rm -rf hooks
  mkdir -p hooks
  start_pc a
  start_pc b
}

cmd_ask() {
  local name="$1" pc body opt args=() n
  e2e_ask_spec "$name" || die "知らない判断待ちの名前: $name"
  pc="$(check_pc "$E2E_PC")"
  body="${E2E_BODY//@HOME@/$T/$pc}"
  if [ -n "$E2E_GROUP" ]; then
    e2e_group_options "$E2E_GROUP" | python3 -I -c "$GROUPASK_PY" "$T/$pc/s/default/ikesu.sock" "$E2E_TITLE" "$body" \
      || die "組の判断待ちを作れません: $name"
    return 0
  fi
  args=(decision ask --title "$E2E_TITLE" --body "$body")
  local IFS=,
  for opt in $E2E_OPTS; do args+=(--option "$opt"); done
  unset IFS
  if [ -n "$E2E_FLAGS" ]; then
    local f
    for f in $E2E_FLAGS; do args+=("$f"); done
  fi
  n="ask-$name"
  ( ik_as "$pc" "${args[@]}" > "$T/ask-$name.out" 2>&1; echo $? > "$T/ask-$name.rc" ) &
  record_pid "$n" "$!"
}

cmd_answer_of() {
  local name="$1" pc
  e2e_ask_spec "$name" || die "知らない判断待ちの名前: $name"
  if [ -n "$E2E_GROUP" ]; then   # 組の判断待ちは、待っている decision ask が無い。答えの済んだ一覧から、同じ形で返す
    pc="$(check_pc "$E2E_PC")"
    ik_as "$pc" decision list --status answered | python3 -I -c '
import json,sys
for d in json.load(sys.stdin)["result"]["decisions"]:
    if d["title"]==sys.argv[1]:
        print("answered rc=0"); print(json.dumps({"result":{"decision":d}},ensure_ascii=False)); break
else:
    print("pending")' "$E2E_TITLE"
    return
  fi
  if [ -f "$T/ask-$name.rc" ]; then
    echo "answered rc=$(cat "$T/ask-$name.rc")"
    cat "$T/ask-$name.out"
  else
    echo "pending"
  fi
}

cmd_answer() {
  local name="$1" option="$2" pc id
  e2e_ask_spec "$name" || die "知らない判断待ちの名前: $name"
  pc="$(check_pc "$E2E_PC")"
  id="$(ik_as "$pc" decision list --status pending | python3 -I -c '
import json,sys
want=sys.argv[1]
for d in json.load(sys.stdin)["result"]["decisions"]:
    if d["title"]==want:
        print(d["decision_id"]); break
else:
    sys.exit(1)' "$E2E_TITLE")" || die "判断待ちが見つからない: $name"
  ik_as "$pc" decision answer "$id" "$option"
}

cmd_list() {
  local pc; pc="$(check_pc "$1")"
  ik_as "$pc" decision list --status pending | python3 -I -c '
import json,sys
for d in json.load(sys.stdin)["result"]["decisions"]:
    print(d["title"] + "\t" + d["decision_id"])'
}

cmd_pane_list() { ik_as "$(check_pc "$1")" pane list; }

# ペインの番号（1行に1つ）。pane list の JSON の pane_id
pane_ids() { ik_as "$1" pane list | python3 -c 'import json,sys; d=json.load(sys.stdin); d=d.get("result", d); [print(p["pane_id"]) for p in d["panes"]]'; }
cmd_pane_ids() { pane_ids "$(check_pc "$1")"; }

# 試験用: いま1つのペインを、下へ分ける（今のペインは上に残り、新しいペインが下に出る。フォーカスは動かさない）。
# 出すのは「upper=<今のペイン>」と「lower=<新しいペイン>」。分けた後に、ペインの数が増えたことを見る
cmd_pane_split() {
  local pc old first now new
  pc="$(check_pc "$1")"
  old="$(pane_ids "$pc")" || die "pane list が失敗"
  first="$(printf '%s\n' "$old" | head -1)"
  [ -n "$first" ] || die "分けるペインが無い"
  ik_as "$pc" pane split "$first" --direction down --no-focus >/dev/null || die "pane split が失敗"
  now="$(pane_ids "$pc")" || die "pane list が失敗（分けた後）"
  new="$(comm -13 <(printf '%s\n' "$old" | sort) <(printf '%s\n' "$now" | sort))"
  [ -n "$new" ] || die "分けた後に、新しいペインが無い"
  echo "upper=$first"
  echo "lower=$new"
}

# 試験用: 指定のペインで命令を打つ（pane run。命令は文字として入り、Enter で実行される）
cmd_pane_run() { ik_as "$(check_pc "$1")" pane run "$2" "$3"; }

# 記録の中の、文に当たる行の数。1行も無ければ 0。記録そのものが無ければ失敗（0 と見分ける）
count_lines() {
  [ -f "$2" ] || die "記録が無い: $2"
  grep -c "$1" "$2" || [ "$?" -eq 1 ]
}

cmd_screen_opens() {
  local pc; pc="$(check_pc "$1")"
  count_lines '画面を開きました' "$T/$pc-bridge.log"
}

cmd_pair_start() {
  local pc; pc="$(check_pc "$1")"
  rm -f "pair-$pc.out"
  # 読み手（pairhelper）が開くとき、書き手（見張りの holder）がいる。FIFO は env_only が作り、見張りが開いている。
  "$T/bin/pairhelper" --state "$T/$pc/b" --name "$(upper "$pc")" < "pair-$pc.in" > "pair-$pc.out" 2>> "$T/pair.log" &
  record_pid "pair-$pc" "$!"
  wait_until 20 grep -q '"qr"' "pair-$pc.out" || die "pairhelper が QR を出しません"
  cat "pair-$pc.out"
}

cmd_pair_confirm() {
  local pc code before
  pc="$(check_pc "$1")"; code="$2"
  [[ "$code" =~ ^[0-9]{6}$ ]] || die "6桁の番号ではない"
  before="$(wc -l < "pair-$pc.out" | tr -d ' ')"
  printf '%s\n' "$code" > "pair-$pc.in"
  wait_until 20 bash -c '[ "$(wc -l < "pair-'"$pc"'.out" | tr -d " ")" -gt '"$before"' ]' || die "確定の結果が来ません"
  tail -n 1 "pair-$pc.out"
}

cmd_devices_add() {
  local pc line fields name noise operate
  pc="$(check_pc "$1")"; line="$2"
  fields="$(printf '%s' "$line" | python3 -I -c '
import json,sys
d=json.load(sys.stdin)
if d.get("v")!=1 or d.get("kind")!="ikesu-device": sys.exit(2)
print(d["name"]); print(d["noise"]); print(d["operate"])')" || die "鍵の1行の形が違う"
  name="$(sed -n 1p <<< "$fields")"; noise="$(sed -n 2p <<< "$fields")"; operate="$(sed -n 3p <<< "$fields")"
  ik_as "$pc" bridge android devices add --name "$name" --noise "$noise" --operate "$operate" --pc-name "$(upper "$pc")"
}

cmd_devices() { ik_as "$(check_pc "$1")" bridge android devices; }
cmd_revoke() { ik_as "$(check_pc "$1")" bridge android revoke "$2"; }
cmd_stop_bridge() { kill_named "bridge-$(check_pc "$1")"; }
cmd_start_bridge() { start_bridge "$(check_pc "$1")"; }
cmd_freeze_bridge() { kill -STOP "$(cat "pid/bridge-$(check_pc "$1")")"; }
cmd_thaw_bridge() { kill -CONT "$(cat "pid/bridge-$(check_pc "$1")")"; }
cmd_stop_relay() { kill_named relay; }
cmd_start_relay() { start_relay; }
cmd_relay_requests() { count_lines '/v1/' "$T/wrangler.log"; }
cmd_http_requests() { wc -l < "$T/http-requests.log" | tr -d ' '; }

# ファイルが無い時だけ、終わりの値を 44 にする（読めない・相手と話せない、と見分ける）
cmd_read() {
  local pc="$1" rel="$2" f
  case "$rel" in /*|*..*|"") die "読めないパス" ;; esac
  f="$T/$(check_pc "$pc")/$rel"
  [ -e "$f" ] || { echo "ファイルが無い: $rel" >&2; exit 44; }
  cat "$f"
}

# 文字でないファイル（写真・動画）の中身を確かめる: 「<バイト数> <sha256> <先頭4バイトの16進>」。無ければ失敗。
cmd_file_info() {
  local pc="$1" rel="$2" f size sum head
  case "$rel" in /*|*..*|"") die "読めないパス" ;; esac
  f="$T/$(check_pc "$pc")/$rel"
  [ -f "$f" ] || die "ファイルが無い: $rel"
  size="$(wc -c < "$f" | tr -d ' ')"
  sum="$(shasum -a 256 < "$f" | cut -d' ' -f1)"
  head="$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')"
  echo "$size $sum $head"
}

cmd_put() {
  local pc name kind
  pc="$(check_pc "$1")"; name="$2"; kind="$3"
  [[ "$name" =~ ^[a-z0-9-]+$ ]] || die "名前が不正"
  case "$kind" in
    png) printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==' | base64 -d > "$T/$pc/$name.png" ;;
    html) printf '<!doctype html><meta charset="utf-8"><title>ikesu-e2e</title><p>IKESU-HTML-OK</p>\n' > "$T/$pc/$name.html" ;;
    html-probe-all) sed -e "s/@HTTP_PORT@/$HTTP_PORT/g" "$HERE/html-probe-all.html" > "$T/$pc/$name.html" ;;
    *) die "種類が違う: $kind" ;;
  esac
}

# 見張り本体。T/cmd（FIFO）から「<id> TAB <命令> TAB 引数…」を1行ずつ読む。
# 命令は部分シェルで動かす（失敗で見張りが止まらないように）。
watch_loop() {
  cd "$T"
  set +u
  exec 3<>"$T/cmd"
  # pairhelper の標準入力の FIFO の書き手を、見張りが持っておく（部分シェルが閉じても読み手が EOF にならないように）。
  exec 4<>"$T/pair-a.in" 5<>"$T/pair-b.in"
  local line id cmd parts=() args
  while IFS= read -r -u 3 line; do
    IFS=$'\t' read -r -a parts <<< "$line"
    id="${parts[0]:-}"; cmd="${parts[1]:-}"
    [ -n "$id" ] || continue
    args=("${parts[@]:2}")
    local rc=0
    (
      case "$cmd" in
        reset) cmd_reset ;;
        ask) cmd_ask "${args[0]}" ;;
        answer-of) cmd_answer_of "${args[0]}" ;;
        answer) cmd_answer "${args[0]}" "${args[1]}" ;;
        list) cmd_list "${args[0]}" ;;
        pane-list) cmd_pane_list "${args[0]}" ;;
        pane-ids) cmd_pane_ids "${args[0]}" ;;
        pane-split) cmd_pane_split "${args[0]}" ;;
        pane-run) cmd_pane_run "${args[0]}" "${args[1]}" "${args[2]}" ;;
        screen-opens) cmd_screen_opens "${args[0]}" ;;
        pair-start) cmd_pair_start "${args[0]}" ;;
        pair-confirm) cmd_pair_confirm "${args[0]}" "${args[1]}" ;;
        devices-add) cmd_devices_add "${args[0]}" "${args[1]}" ;;
        devices) cmd_devices "${args[0]}" ;;
        revoke) cmd_revoke "${args[0]}" "${args[1]}" ;;
        stop-bridge) cmd_stop_bridge "${args[0]}" ;;
        start-bridge) cmd_start_bridge "${args[0]}" ;;
        freeze-bridge) cmd_freeze_bridge "${args[0]}" ;;
        thaw-bridge) cmd_thaw_bridge "${args[0]}" ;;
        stop-relay) cmd_stop_relay ;;
        start-relay) cmd_start_relay ;;
        relay-requests) cmd_relay_requests ;;
        http-requests) cmd_http_requests ;;
        read) cmd_read "${args[0]}" "${args[1]}" ;;
        file-info) cmd_file_info "${args[0]}" "${args[1]}" ;;
        put) cmd_put "${args[0]}" "${args[1]}" "${args[2]}" ;;
        *) echo "知らない命令: $cmd" >&2; exit 1 ;;
      esac
    ) > "out/$id.out" 2> "out/$id.err" || rc=$?
    echo "$rc" > "out/$id.rc"
    : > "out/$id.done"
  done
}

do_command() {
  # 見張りへ1命令を送り、終わるまで待って結果を出す（状態を見る）。
  local id line a
  id="r$$.$RANDOM"
  line="$id"
  for a in "$@"; do line="$line"$'\t'"$a"; done
  cd "$T"
  printf '%s\n' "$line" > "cmd"
  wait_until 900 test -f "out/$id.done" || die "命令が終わりません: $1"
  cat "out/$id.out"
  if [ -s "out/$id.err" ]; then cat "out/$id.err" >&2; fi
  return "$(cat "out/$id.rc")"
}

# ----- 起こす・止める -----

# 中継の部品を入れる。同時に起こした2つが一緒に入れると、互いの node_modules を壊すので、鍵のファイルで1つずつにする。
# 入れ終わった印は、npm が最後に書く node_modules/.package-lock.json（フォルダがあるだけでは、途中で切れた物と見分けられない）。
# 引数: 中継のフォルダ, 鍵を置くフォルダ
install_relay() {
  mkdir -p "$2"
  python3 -I -c '
import fcntl, os, subprocess, sys
relay, lock = sys.argv[1:]
with open(lock, "w") as f:
    fcntl.flock(f, fcntl.LOCK_EX)
    if os.path.exists(os.path.join(relay, "node_modules", ".package-lock.json")):
        sys.exit(0)
    sys.exit(subprocess.call(["npm", "ci", "--no-audit", "--no-fund"], cwd=relay))
' "$1" "$2/relay-install.lock"
}

env_only() {
  command -v go >/dev/null || die "go が無い"
  command -v python3 >/dev/null || die "python3 が無い"
  command -v node >/dev/null || die "node が無い（中継に要る）"
  local me port
  # 頭の 0 や + を許すと、文字のまま比べる所と計算する所で、同じ番号が違う物に見える（見るのは起こす時だけ。止める時は、番号の書き方に関係なく片付ける）
  for port in "$RELAY_PORT" "$HTTP_PORT"; do
    case "$port" in ""|0*|*[!0-9]*) die "ポートの番号は、頭に 0 の無い数字だけで書く: $port" ;; esac
  done
  ENV_OK=0
  T="$(mktemp -d "${IKESU_E2E_TMP:-/tmp}/ike.XXXXXX")"
  # 場所を作った時に控える（立てている途中で強制終了されても、呼び元が控えから片付けられる）
  [ -z "${IKESU_E2E_RECORD:-}" ] || printf '%s\n' "$T" > "$IKESU_E2E_RECORD"
  trap 'if [ "${ENV_OK:-0}" = 1 ]; then :; else stop_all; fi' EXIT
  cd "$T"
  mkdir -p pid bin http out

  # 短さの確かめ（ソケットの上限: 104 バイトのうち NUL を除く 103 まで）。
  local sock="$T/a/b/pair.sock"
  if [ "$(printf '%s' "$sock" | wc -c | tr -d ' ')" -gt 100 ]; then
    die "一時フォルダのパスが長すぎて bridge のソケットを作れません: $T（$(printf '%s' "$sock" | wc -c | tr -d ' ') バイト）"
  fi
  local long="$T/a/s/default/ikesu-client.sock"
  [ "$(printf '%s' "$long" | wc -c | tr -d ' ')" -le 103 ] || die "一時フォルダのパスが長すぎて ikesu のソケットを作れません: $T"

  if [ "$HTTP_PORT" = "$RELAY_PORT" ] || [ "$HTTP_PORT" = "$(inspector_port)" ]; then
    die "HTTP のポート $HTTP_PORT が、中継（${RELAY_PORT}）か、その点検用（$(inspector_port)）と重なっている"
  fi
  port_free "$RELAY_PORT" || die "ポート $RELAY_PORT が使われている（IKESU_IOS_E2E_RELAY_PORT で変える）"
  port_free "$HTTP_PORT" || die "ポート $HTTP_PORT が使われている（IKESU_IOS_E2E_HTTP_PORT で変える）"
  port_free "$(inspector_port)" || die "ポート $(inspector_port) が使われている（中継の点検用。IKESU_IOS_E2E_RELAY_PORT の 2 つ後ろ）"

  NODE_BIN="$(cd "$REPO" && node -p process.execPath)"
  NODE_DIR="$(dirname "$NODE_BIN")"
  RELAY_WRANGLER="$REPO/apps/relay/node_modules/.bin/wrangler"
  # 標準出力は、呼び元が一時フォルダの名前として読む。ここの出力を混ぜない
  install_relay "$REPO/apps/relay" "$HERE/../.build" >&2 || die "npm ci（apps/relay）が失敗"

  (cd "$REPO" && go build -o "$T/bin/ikesu" ./cmd/ikesu) || die "ikesu のビルドが失敗"
  (cd "$REPO" && go build -o "$T/bin/pairhelper" ./apps/ios/e2e/testdata/pairhelper) || die "pairhelper のビルドが失敗"

  umask 077
  RELAY_KEY="$(node -e 'console.log(require("crypto").randomBytes(32).toString("base64url"))')"
  printf 'RELAY_KEY=%s\n' "$RELAY_KEY" > relay.env
  {
    printf 'RELAY_KEY=%q\nNODE_DIR=%q\nRELAY_WRANGLER=%q\nRELAY_PORT=%q\nHTTP_PORT=%q\nHERE=%q\nREPO=%q\n' \
      "$RELAY_KEY" "$NODE_DIR" "$RELAY_WRANGLER" "$RELAY_PORT" "$HTTP_PORT" "$HERE" "$REPO"
  } > session.env

  mkfifo cmd pair-a.in pair-b.in
  start_relay
  start_http
  mkdir -p a b
  start_pc a
  start_pc b

  ( exec "$HERE/run.sh" --watch "$T" > "$T/watch.log" 2>&1 ) &
  record_pid watch "$!"

  # テストが読む、相手の場所（鍵・QR・6桁は書かない）。
  me="$(id -un)"
  python3 -I -c '
import json,socket,sys
t,rport,hport,run,me,home=sys.argv[1:7]
d={"dir":t,"relay":"ws://127.0.0.1:"+rport,"http":"http://127.0.0.1:"+hport,"run":run,"bin":t+"/bin/ikesu",
   "pcs":{"A":{"home":t+"/a","state":t+"/a/b","config":t+"/a/c"},"B":{"home":t+"/b","state":t+"/b/b","config":t+"/b/c"}},
   "forbid":[me,socket.gethostname().split(".")[0],home]}
open(t+"/env.json","w").write(json.dumps(d,ensure_ascii=False))' \
    "$T" "$RELAY_PORT" "$HTTP_PORT" "$HERE/run.sh" "$me" "${HOME:-}"
  wait_until 30 test -f "$T/env.json" || die "env.json が書けない"
  ENV_OK=1
  echo "$T"
}

stop_all() {
  [ -n "${T:-}" ] && [ -d "$T" ] || return 0
  cd "$T" 2>/dev/null || return 0
  [ -f session.env ] && . ./session.env 2>/dev/null || true
  local name
  for name in watch bridge-a bridge-b server-a server-b http relay pair-a pair-b; do
    kill_named "$name"
  done
  for name in $(cd pid 2>/dev/null && ls -1 2>/dev/null || true); do
    kill_named "$name"
  done
  kill_leftovers
  cd "$(dirname "$T")"
  rm -rf "./$(basename "$T")"
}

if [ -n "${IKESU_E2E_DIR:-}" ] && [ "${1:-}" != "--env-only" ]; then
  T="$IKESU_E2E_DIR"
  cd "$T"
  # shellcheck disable=SC1091
  if [ "${1:-}" != "--stop" ]; then . ./session.env; fi   # 止める時は、立て終わる前の場所（session.env が無い）も片付ける
fi

case "${1:-}" in
  --env-only) env_only ;;
  --watch)
    T="${2:?}"; cd "$T"; . ./session.env
    trap 'kill_leftovers' EXIT
    watch_loop ;;
  --do)
    [ -n "${IKESU_E2E_DIR:-}" ] || die "IKESU_E2E_DIR が要る"
    shift
    do_command "$@" ;;
  --stop)
    [ -n "${IKESU_E2E_DIR:-}" ] || die "IKESU_E2E_DIR が要る"
    stop_all ;;
  *) echo "使い方: run.sh --env-only | --do <命令> … | --stop" >&2; exit 2 ;;
esac
