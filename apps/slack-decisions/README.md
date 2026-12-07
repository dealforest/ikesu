# slack-decisions

Ikesu の判断待ち（`ikesu decision ask` など）を Slack へ転送し、Slack 上の数字リアクションまたはスレッド返信で回答できるようにするプラグインです。Sabera グラスが繋がっている間は一定時間（既定3分）投稿を遅らせ、グラス優先の動線を崩しません。

店長が herdr フォークで作成したこのプラグインを、店長の許可により MIT ライセンスで ikesu へ移行しています。herdr 本体の実装は使用していません。

## 動作

- 常駐デーモンが `ikesu decision watch --all-machines` を購読します。
- `created` イベントで:
  - Sabera グラス未接続 → 即座に Slack へ投稿
  - Sabera グラス接続中 → `post_delay_ms`（既定 180,000ms = 3分）待機し、その間に解決したら投稿しない
- Slack への回答:
  - 数字リアクション（`:one:`〜`:nine:`）→ 対応するオプションを選択。**番号を押してから15秒は書き足せる**。最後に番号を足し外しした時点から数え直し、返信が無ければ猶予の後で確定する。
  - スレッド返信の数字（`1`, `２`, ...）→ 対応するオプション
  - `allow_text` の判断待ちへのスレッド返信 → `--text` として転送。番号の猶予中にコメントを書くと選択を外し、猶予満了でコメントだけを送る。その後に番号を押し直すと、選択とコメントの両方を送る。確定済み回答は後から覆さない。
  - 複数選択は番号で選び、チェック（`:white_check_mark:`）で確定する。最後の番号操作から15秒以内のチェック確定は、猶予が満了するまで待つ。待機中の番号の足し外しで数え直し、コメントは単一選択と同じく優先する。コメント後に選び直すときは、チェックも押し直して確定する。
  - 猶予の15秒は `REACTION_GRACE_MS` 1か所で定義する。試験では時計を注入して進め、実時間の待機はしない。
  - いずれも `ikesu decision answer <id> <option> --machine <machine.id> --responder slack [--text ...]` を実行
- 回答済み・期限切れの Slack 投稿は削除して閉じます。取消も即座に削除します。同じ質問の作り直しが削除開始前に来たときは既存投稿を引き継ぎ、削除中なら完了を待って1投稿だけ再表示します。取り消し表示の投稿は残しません。
- `machine_down` 中のマシンの pending は投稿しません。投稿済みのものは、切断中は回答できないので削除します（前回から保存していた投稿も同じ）。再接続（`machine_up`）のあとにまだ回答待ちのものは、投稿し直します。
- Socket Mode のイベントは1接続のみ。別のコンシューマ（ai_guard など）にイベントが流れた場合に備え、チャンネル履歴のポーリングでも回答を回収します。

## 確認の本文にある手元の HTML と動画を添付する（📤リアクション / オプトイン）

既定では自動送信は無効（`attach_local_media: false`）です。本文に添付可能なローカル HTML・動画がある場合、投稿に **`:outbox_tray:`（📤）リアクション** が付き、あなたが 📤 を押した時だけスレッドへファイルを添付します。

自動で毎回添付したい場合は、`config.json` に `"attach_local_media": true` を設定する（または環境変数 `SLACK_DECISIONS_ATTACH_LOCAL_MEDIA=1` を指定する）と有効になります。

有効時は、判断待ちの本文にこの Mac の `.html` か動画（`.mp4`・`.mov`・`.m4v`・`.webm`）の絶対パスがあると（`HTML: /…/x.html`・`動画: /…/x.mp4` の行、または文中の空白なしのパス）、判断待ちの投稿のスレッドにそのファイルを添付します。1件に4つまで、HTML は1つ20MB・動画は1つ1GBまでで、通常ファイルだけが対象です。別マシンから来た判断待ちには添付しません。大きい動画は送り終わるまで数分かかります。ボット自身のスレッド投稿は回答として読まれません。判断待ちの投稿を消す時に、添付したファイルも消します。

## 成果物を Slack に送る（deliver）

デーモンの判断待ち転送とは別に、ファイルをそのまま Slack チャンネルへ送る口があります。

```bash
node apps/slack-decisions/slack-decisions.mjs deliver <ファイル> [--title T] [--comment C]
```

- slack-ask（`slack-send.mjs`）と同じ資格情報・チャンネルを使います（`files.getUploadURLExternal` → バイナリ upload → `files.completeUploadExternal`）。`--comment` を付けるとファイルの前に本文を投稿します。`--title` は省略するとファイル名になります。
- 送信が終わると Sabera の hub（`~/.sabera-relay.sock` のローカル依頼）へ `{"type":"notify"}` で「「<題名>」を Slack に送りました」を出します。hub ソケットが無いときは通知を飛ばします（結果 JSON の `notified` が `false`）。
- 結果は stdout に JSON で返します（`{ ok, file_id, channel, path, message_ts, notified }`）。

### プラグイン action `deliver`

`ikesu plugin action invoke deliver --plugin kazuph.slack-decisions`（ペインでテキストを選択しているときに現れます）でも同じ送付を呼べます。プラグイン action は固定 argv なので、ファイルパスは `IKESU_PLUGIN_CONTEXT_JSON.selected_text`（ペインで選択した文字列）から取ります。相対パスはそのペインの cwd から解決します。つまり、成果物のパスをペイン上で選択してから action を呼ぶとそのファイルが送られます。

## OS ユーザーによる送信制限（任意）

設定の `allowed_user` または環境変数 `SLACK_DECISIONS_ALLOWED_USER` を指定した場合、実際の OS ユーザー名（`os.userInfo().username`）が一致しないマシンでは理由をログに出して安全に終了し、Slack へは一切送信しません（`deliver` / `deliver-context` も同じゲートを通ります）。未指定（既定）の場合は OS ユーザー名による制限を行いません（Slack 資格情報を解決できない場合は送信しません）。

## インストール

Ikesu リポジトリ内から開発リンク:

```bash
ikesu plugin link <repo>/apps/slack-decisions
```

リンク後、最初の `decision.created` イベントで `ensure-daemon` が走り、デーモンを `ikesu run --label slack-decisions` ジョブとして起動します。手動で起動する場合はプラグインアクション `start`（`ikesu plugin action invoke start --plugin kazuph.slack-decisions`）を使います。

前提: Node.js 18 以上（標準ライブラリのみ使用・追加依存なし）。

## 設定

資格情報は slack-ask（`slack-approval.mjs`）と同じ探索順で読みます。リポジトリには保存しません。

1. 環境変数 `SLACK_BOT_TOKEN` / `SLACK_CHANNEL`（または `SLACK_CHANNEL_ID`）/ `SLACK_APP_TOKEN`
2. `~/dotfiles/claude/hooks/.env`、`~/.claude/hooks/.env`、`~/.config/claude-slack/credentials`
3. macOS キーチェーン `security -a claude-slack -s SLACK_BOT_TOKEN`（同 `SLACK_CHANNEL` / `SLACK_APP_TOKEN`）
4. `pass` の `claude/slack-bot-token` / `claude/slack-channel` / `claude/slack-app-token`

プラグイン設定は `<config dir>/config.json`（`ikesu plugin config-dir kazuph.slack-decisions` で確認可）:

| キー | 既定 | 意味 |
| --- | --- | --- |
| `enabled` | `true` | `false` でデーモン無効 |
| `allowed_user` | なし（未指定） | 指定した場合、実際の OS ユーザー名が一致するマシンだけで Slack 送信を許可 |
| `post_delay_ms` | `180000` | グラス接続中の投稿遅延 |
| `poll_interval_ms` | `5000` | 履歴ポーリング間隔 |
| `slack_channel` | 資格情報由来 | 投稿先チャンネル |
| `mention` | なし | 投稿ヘッダに載せるメンション |
| `sabera_socket` | `~/.sabera-relay.sock` | Sabera リレーのソケット |
| `socket_mode` | `true` | Socket Mode 接続の有無 |
| `credentials_env_files` | slack-ask と同じ3ファイル | 資格情報 env ファイル |

環境変数 `SLACK_DECISIONS_*`（`POST_DELAY_MS`, `POLL_INTERVAL_MS`, `API_BASE`, `SABERA_SOCK`, `STATE_DIR`, `CHANNEL`, `MENTION`, `ENABLED`, `SOCKET_MODE`, `ALLOWED_USER`）でも上書きできます。

## 起動方式

`decision.created` のプラグインイベントフックが `ensure-daemon` を呼び、デーモンを `ikesu run --label slack-decisions` のジョブとして起動します（saberante hub と同じ仕組み）。`ensure-daemon` は pid ファイルで二重起動を防ぐので、イベントごとに呼ばれてもデーモンは1つだけ走ります。

## テスト

```bash
cd apps/slack-decisions
node --test test/daemon.test.mjs    # ユニット/統合（フェイク Slack・フェイク Sabera）
node --test test/deliver.test.mjs   # deliver CLI（実プロセス + フェイク Slack/Sabera）
node test/e2e.mjs                   # 隔離 ikesu サーバー + 実デーモン + フェイク Slack
```

いずれも実 Slack には接続しません。
