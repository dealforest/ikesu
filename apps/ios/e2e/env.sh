# E2E の相手（run.sh が読む。直接は実行しない）。
#  - e2e_pc_env: PC 1台の ikesu を起こすときの環境（env -i で渡す変数だけ。親の環境は渡さない）
#  - e2e_ask_spec: 判断待ちの名前の表。S3〜S19 が使う名前を、ここで全部決める（UITests/E2E も同じ名前を使う）
# 表の値: PC（A か B）・見出し（title）・本文（body）・選択肢（id:ラベル:役割 を , で区切る）・
# 付加の指定（flags。CLI に渡す）・group（選択肢に group を付けて API で作る。CLI では付けられない）。
# 本文の @HOME@ は、その PC の HOME に置き換える。

# e2e_pc_env <T> <PC の文字 a|b> : 1台分の環境変数を 1行ずつ出す（env -i の後ろに渡す）
e2e_pc_env() {
  local t="$1" pc="$2"
  printf '%s\n' \
    "HOME=$t/$pc" \
    "XDG_CONFIG_HOME=$t/$pc/.config" \
    "SHELL=/bin/sh" \
    "TERM=xterm-256color" \
    "PATH=/usr/bin:/bin:/usr/sbin:/sbin" \
    "LANG=ja_JP.UTF-8" \
    "IKESU_BIN_PATH=$t/bin/ikesu" \
    "IKESU_PLUGIN_STATE_DIR=$t/$pc/b" \
    "IKESU_PLUGIN_CONFIG_DIR=$t/$pc/c" \
    "IKESU_STATE_DIR=$t/$pc/s"
}

# e2e_ask_spec <名前> : 変数 E2E_PC E2E_TITLE E2E_BODY E2E_OPTS E2E_FLAGS E2E_GROUP を決める。
# 知らない名前は失敗（return 1）。
e2e_ask_spec() {
  E2E_PC=A; E2E_BODY=""; E2E_FLAGS=""; E2E_GROUP=""
  local std="ok:承認:approve,ng:却下:reject"
  case "$1" in
    s3-1)  E2E_TITLE="S3 判断 1件目"; E2E_BODY="S3 本文 一件目 ikesu-s3-first"; E2E_OPTS="$std" ;;
    s3-2)  E2E_TITLE="S3 判断 2件目"; E2E_BODY="S3 本文 二件目 ikesu-s3-second"; E2E_OPTS="$std" ;;
    s4)    E2E_TITLE="S4 判断"; E2E_BODY="S4 本文 ikesu-s4"; E2E_OPTS="$std" ;;
    s5-1)  E2E_TITLE="S5 複数選択"; E2E_BODY="S5 本文 複数 ikesu-s5-multi"; E2E_OPTS="a:項目A:other,b:項目B:other,c:項目C:other"; E2E_FLAGS="--multi-select --allow-text" ;;
    s5-2)  E2E_TITLE="S5 時間を選ぶ"; E2E_BODY="S5 本文 時間 ikesu-s5-time"; E2E_GROUP=time ;;
    s5-3)  E2E_TITLE="S5 あとで"; E2E_BODY="S5 本文 あとで ikesu-s5-later"; E2E_OPTS="$std" ;;
    s5-4)  E2E_TITLE="S5 同じ組"; E2E_BODY="S5 本文 同じ組 ikesu-s5-group"; E2E_GROUP=time2 ;;
    s6-1)  E2E_TITLE="S6 質問 1"; E2E_BODY="S6 本文 1 ikesu-s6-1"; E2E_OPTS="a:項目A:other,b:項目B:other,c:項目C:other"; E2E_FLAGS="--allow-text" ;;
    s6-2)  E2E_TITLE="S6 質問 2"; E2E_BODY="S6 本文 2 ikesu-s6-2"; E2E_OPTS="a:項目A:other,b:項目B:other,c:項目C:other"; E2E_FLAGS="--allow-text" ;;
    s6-3)  E2E_TITLE="S6 質問 3"; E2E_BODY="S6 本文 3 ikesu-s6-3"; E2E_OPTS="a:項目A:other,b:項目B:other,c:項目C:other"; E2E_FLAGS="--allow-text" ;;
    s8)    E2E_TITLE="S8 判断"; E2E_BODY="S8 本文 ikesu-s8"; E2E_OPTS="$std" ;;
    s9)    E2E_TITLE="S9 判断"; E2E_BODY="S9 本文 ikesu-s9"; E2E_OPTS="$std" ;;
    s10)   E2E_TITLE="S10 判断"; E2E_BODY="S10 本文 ikesu-s10"; E2E_OPTS="$std"; E2E_FLAGS="--allow-text" ;;
    s11-a) E2E_TITLE="S11 A の判断"; E2E_BODY="S11 本文 A ikesu-s11-a"; E2E_OPTS="$std" ;;
    s11-b1) E2E_PC=B; E2E_TITLE="S11 B の判断 1"; E2E_BODY="S11 本文 B 一 ikesu-s11-b1"; E2E_OPTS="$std" ;;
    s11-b2) E2E_PC=B; E2E_TITLE="S11 B の判断 2"; E2E_BODY="S11 本文 B 二 ikesu-s11-b2"; E2E_OPTS="$std" ;;
    s13)   E2E_TITLE="S13 画像"; E2E_BODY="S13 本文 ikesu-s13
@HOME@/s13.png"; E2E_OPTS="$std" ;;
    s15-a) E2E_TITLE="S15 A の見出し"; E2E_BODY="S15 本文 ikesu-s15-a"; E2E_OPTS="$std" ;;
    s15-b) E2E_PC=B; E2E_TITLE="S15 B の見出し"; E2E_BODY="S15 本文 B ikesu-s15-b"; E2E_OPTS="$std" ;;
    s16)   E2E_TITLE="S16 判断"; E2E_BODY="S16 本文 ikesu-s16"; E2E_OPTS="$std" ;;
    s17a-1) E2E_TITLE="S17a 判断 1"; E2E_BODY="S17a 本文 一 ikesu-s17a-1"; E2E_OPTS="$std" ;;
    s17a-2) E2E_TITLE="S17a 判断 2"; E2E_BODY="S17a 本文 二 ikesu-s17a-2"; E2E_OPTS="$std" ;;
    s17b)  E2E_TITLE="S17b 判断"; E2E_BODY="S17b 本文 ikesu-s17b"; E2E_OPTS="$std" ;;
    s19)   E2E_TITLE="S19 判断"; E2E_BODY="S19 本文 ikesu-s19"; E2E_OPTS="$std" ;;
    d-long) E2E_TITLE="長い判断"; E2E_BODY="$(printf '長い本文 ikesu-d-long %s\n' $(seq 1 200))"; E2E_OPTS="$std" ;;
    *) return 1 ;;
  esac
  E2E_NAME="$1"
}

# 組（group）の選択肢。E2E_GROUP の値ごとに、選択肢の並びを決める（先頭が既定）。
# 出力: 1行に1つ、id<TAB>ラベル<TAB>役割<TAB>group<TAB>group_label
e2e_group_options() {
  case "$1" in
    time)
      printf '%s\t%s\t%s\t%s\t%s\n' "space_1h" "1時間任せる" "approve" "time" "任せる"
      printf '%s\t%s\t%s\t%s\t%s\n' "space_3h" "3時間任せる" "approve" "time" "任せる" ;;
    time2)
      printf '%s\t%s\t%s\t%s\t%s\n' "space_1h" "1時間任せる" "approve" "time2" "任せる"
      printf '%s\t%s\t%s\t%s\t%s\n' "space_3h" "3時間任せる" "approve" "time2" "任せる" ;;
    *) return 1 ;;
  esac
}

# Ctrl+C（SIGINT・SIGQUIT）を「無視」から元に戻して、命令に替わる（exec）。引数: 命令…
# 背景（`&`）で起こされたシェルは SIGINT を無視し、子にも引き継ぐ。すると、PC 役のペインの中の命令が Ctrl+C で止まらない。
# 親がもう無視している時は、シェルの set -m・trap では戻せないので、ここで戻す。
e2e_exec_with_ctrl_c() {
  exec python3 -I -c 'import os, signal, sys
for s in (signal.SIGINT, signal.SIGQUIT):
    signal.signal(s, signal.SIG_DFL)
os.execvp(sys.argv[1], sys.argv[1:])' "$@"
}
