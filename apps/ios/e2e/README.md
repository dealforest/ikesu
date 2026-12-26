# E2E の相手

隔離した本物の中継・ikesu サーバー・bridge 2組（PC「A」「B」）を、一時フォルダに立てて見張る。
iOS アプリの代わりの試験（G2）は `screencheck`、ペアリングの助けは `pairhelper`。

## 流し方

```
apps/ios/scripts/check.sh g1        # Go の道具のビルドと vet（linux・darwin）
apps/ios/scripts/check.sh g2        # 相手を立てて、screencheck の 11 件を1回流す（約 30 秒）
apps/ios/scripts/check.sh g2 --refresh   # 上に加えて、守りの試験の材料（Fixtures/real-screen.bin）を採り直す
```

一時フォルダは `IKESU_E2E_TMP`（無ければ `/tmp`。長いパスは iPhone の画面で2行に折れ、パスの長押しの試験ができない）の下に `mktemp` で作る。
`run.sh` の終わりには、自分が起こした番号だけを止め、一時フォルダを消す（失敗のときも同じ）。

## run.sh

- `run.sh --env-only`: 立てて、見張りを裏で動かして戻る。標準出力に一時フォルダを出す（約 3 秒）。
- `run.sh --do <命令> …`: 立っている見張りに命令を1つ送り、結果を出す（`IKESU_E2E_DIR` が要る）。
- `run.sh --stop`: 止めて消す（`IKESU_E2E_DIR` が要る）。

テストが読む相手の場所は `$T/env.json`（`IKESU_IOS_E2E_ENV`）。鍵・QR・6桁は書かない。

見張りの命令（判断待ちの名前は `env.sh` の表が正）:

| 命令 | 中身 |
|---|---|
| `reset` | PC A・B の HOME・サーバー・bridge を捨てて立て直す（中継はそのまま）。約 0.8 秒 |
| `ask <名前>` / `answer-of <名前>` / `answer <名前> <選択肢>` | 判断待ちを出す / 結果を見る / PC から回答する |
| `list <A\|B>` | 判断待ちの見出しと ID を1行ずつ |
| `pane-list <A\|B>` / `screen-opens <A\|B>` | ペインの一覧 / 「画面を開きました」の記録の数（記録が無ければ失敗） |
| `pair-start <A\|B>` / `pair-confirm <A\|B> <6桁>` | QR と bridge の指紋を出す / 6桁で確定する |
| `devices-add <A\|B> <鍵の1行>` / `devices <A\|B>` / `revoke <A\|B> <端末>` | 端末の登録・一覧・取り消し |
| `freeze-bridge` / `thaw-bridge` / `stop-bridge` / `start-bridge` `<A\|B>` | 止める・再開する（自分が起こした pid だけ） |
| `stop-relay` / `start-relay` / `relay-requests` | 中継を止める・起こす・要求の数 |
| `http-requests` | S14 用の HTTP サーバーに届いた要求の数 |
| `read <A\|B> <HOME からの相対>` | PC の HOME のファイルを読む（`/` 始まり・`..` は受けない）。無ければ、終わりの値は 44 |
| `file-info <A\|B> <HOME からの相対>` | 文字でないファイルを確かめる。「バイト数 sha256 先頭4バイトの16進」の1行 |
| `put <A\|B> <名前> png\|html` | PC の HOME に画像・HTML を置く。`html-probe-all` は S14 用の HTML（`e2e/html-probe-all.html`）を、HTTP サーバーの番号を埋めて置く（`put A s14 html-probe-all`） |

## 守ること（run.sh の作り）

- 親の環境は渡さない。ikesu・bridge は `env -i` で、決まった変数だけを渡す（`env.sh` の `e2e_pc_env`）。
  - 追加した変数: `IKESU_STATE_DIR`（下の「決めた点」を見る）。
- 呼び元のシェルの起動設定（`BASH_ENV` など）は読まない。`run.sh` 自身が `unset BASH_ENV ENV`。
  呼ぶときは `env -u BASH_ENV -u ENV` を付ける（`check.d` の名前は付けている）。
- 自分が起こした pid は `T/pid/<名前>` に書き、止めるときは、その pid の実行の行に一時フォルダのパスが入っていることを確かめてから止める。
  残ったものは一時フォルダのパスで探して止める（`pkill` は使わない）。
- ポートが使われていれば、何も起こさずに失敗する（聞いている相手の有無で見る）。
- 一時フォルダのパスが長すぎるときは、ソケットを作る前に失敗する（pair.sock は 100 バイト、ikesu のソケットは 103 バイトまで）。

## 確かめたこと（2026-12-26、この Mac で）

- PC を2つ（HOME 2つ、サーバーと bridge 2組、中継は1つで鍵は同じ）同時に立てられる（`TestTwoMachinesDoNotMix`）。
- 起こす前後で、ふだんの `~/.config/ikesu`・`~/.local/state/ikesu` のファイル名と時刻が変わらない（2179 件）。
- `reset` は約 0.8 秒。`--env-only` は約 3 秒。`--stop` の後に、プロセス・一時フォルダ・ポートは残らない。
- ペインの右クリック（SGR 2、中央）で、ペインのメニューが `menu`（17 行）の合図で来る。区切りは 3・6・13・16 番目（0 から数えて 2・5・12・15）。
  その前に `panes` の合図も来る（ペインの一覧の合図。試験は `menu` を探す）。
- iPad の大きさ（120×45）のタブの行（1行目・6列目）の右クリックは、`menu`（8 行）。区切りは 3・7 番目、無効な行は 4〜6 番目（S7 と同じ）。
  タブの行は、画面が描き終わってから押す（描き終わる前に押すと反応しない。`settle` で待つ）。
- 判断待ちの組（group）は CLI では作れないので、ソケットに `decision.create` を直接送って作る（`GROUPASK_PY`）。一覧に出ることを確かめた。
- 心拍の値（beat）: 最後に受けた `n` に対し、`n` と `n-1` は受けられ、`n-2` と `n+1` は `stale beat` で断られた（`TestBeatRules`）。
  beat を足した `screen_open` は切断される。
- ペインの大きさ: 100×30 → 60×20 で、`stty size` が 25×98 → 16×58 に変わった（`TestResizeChangesPane`）。
- 初めの `screen_data` が `screen_opened` より先に届いたことは、この環境では無かった（`TestScreenShowsIkesu` の記録）。
- 判断待ちへの回答が operate の前なら、`operate required` で断られ、判断待ちは残る（`TestAnswerBeforeOperateIsRejected`）。
- 材料（`Fixtures/real-screen.bin`）に入っていた種類: 日本語・SGR・OSC 8・OSC 7767 は入った。**Kitty の画像は入らなかった**（守りの試験では、Kitty の画像を別に作って確かめる）。

## 決めた点

- **`IKESU_STATE_DIR` を渡す**（`$T/<PC>/s`）。ikesu のソケットのパスが、一時フォルダの長さで 104 バイトを超えて作れなくなるのを避ける。
- **PC の設定に `[experimental] allow_nested = true` を書く**。ikesu のペインの中から流すと、祖先にふだんの ikesu サーバーがいるため、隔離したサーバーの起動が断られる（「refusing to start a nested ikesu server」）。書くのは一時フォルダの中の設定だけ。
- **PC の設定に `[terminal] shell_mode = "non_login"` を書く**。macOS の login shell は `/etc/bashrc` を読み、利用者名とホスト名の入ったプロンプトを出す。採った材料（`real-screen.bin`）にそれが入るのを避ける。
- **組（group）の判断待ちは、ソケットの `decision.create` で作る**（`decision ask` には group の指定が無い）。
- **iPad の大きさのタブの右クリックは、別の試験に分ける**（`TestNativeMenuTabSignal`）。同じ接続で画面を閉じて別の大きさで開き直すと、タブの行が反応しなかった。
- **`check.sh g2` は、既にある材料を置き換えない**。採り直すのは `--refresh` を付けた時だけ。
