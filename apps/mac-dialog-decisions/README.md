# mac-dialog-decisions

Ikesu の判断待ち（`ikesu decision ask`、guard の `ask`、画面プロンプト検出など）を、macOS の最前面に開くネイティブダイアログで回答できるようにするプラグインです。Slack・Sabera グラス・アプリ・ターミナルと同じ `ikesu decision watch` の流れに乗る、もう1つの回答窓口です（後回しではなく、created と同時に並行して出ます）。

CLI は `ikesu` を先に探索し、無ければ `ikesu` を使用します。以下の例は `ikesu` に置き換えても動きます。

## 動作

- 常駐デーモンが `ikesu decision watch --all-machines` を購読します。
- `created` イベントで、ネイティブの AppKit パネル（`dialog.swift`）を今いるデスクトップの最前面に1回だけ出します。**作業中のアプリからキーボードを奪いません**（アクティブにしない・何度も前に出し直さない）。パネルを自分でクリックしたときだけ入力先になります（日本語入力もそこから使えます）。
- パネルの中身（上から）:
  - 出どころ: 🤖 エージェント（保存マシンならマシン名）、**プロジェクト（スペース） › タブ › ペイン**。ウィンドウのタイトルにもプロジェクト名が出ます。
  - 質問の見出し（「質問 1/3」など）と題名を大きく、本文（前提）を全文。
  - コマンド・場所・ブランチ・理由・ペインID。
  - 選択肢ごとのカード: 番号・題名・説明文・プレビュー（読めなかったものは「プレビューあり（エージェントの画面で確認）」）。長い本文やプレビューは切り捨てず、パネル内をスクロールできます。
  - 下に固定: 自由入力欄、期限、ほかに待っている件数、「あとで」と「回答する ⌘↩」。
  - 自由入力欄では ⌘V（貼り付け）・⌘C・⌘X・⌘A・⌘Z / ⇧⌘Z が使えます（パネルにメニューバーが無いので、キーを文字欄へ直接渡しています）。
- 回答は `ikesu decision answer <id> <option_id>... --machine <machine.id> --responder mac-dialog [--text ...]` を実行します。
- 他所で回答・取消・期限切れになった判断待ち（`resolved`）や、マシン切断（`machine_down`）では、開いているパネルを即座に閉じます。デーモンが止まった・パネル用ファイルが消えたときもパネルは自分で閉じるので、答えた後に窓が残りません。
- 判断待ちごとに別の窓を開き、同じAppKitプロセスで保持します。新着は通常の窓の層へ1回だけ出し、Dockアイコンは1つ、バッジは開いている窓の数です。Dockの右クリック一覧から出どころと質問で窓を選べます。窓を閉じても、ほかの窓の選択と下書きは保持します。プレビューは折り返さず横にスクロールでき、文字幅は unicode-width 0.2.2 のスカラー幅にそろえます。

## 答え方

- **1つ選ぶ質問**: 選択肢のカード（丸印）をクリックして選び（⌘1〜⌘9 でも可）、右下の「回答する」か ⌘↩ で送ります。**選んだだけでは送りません**（作業中に突然出たパネルを誤ってクリックしても答えにならないように）。選んだカードをもう一度押すと選択を外せます。自由入力に書いてあれば一緒に送ります（エージェントの画面には「『選択肢』を選択。書いた文」として自由入力欄に届きます。プレビュー付きの質問ではその選択肢のメモになります）。選択を外せば文だけ送ることもできます。
- **複数選ぶ質問**: カード（四角印）をクリックしてチェックを付け外しし（⌘1〜⌘9 でも可）、「回答する」か ⌘↩。自由入力も一緒に送ります。
- **自由入力だけの質問**: 書いて ⌘↩ か「回答する」。
- **あとで**（または Esc・閉じるボタン）: 答えずにいったん閉じ、**10分後**（設定で変更可）にまだ答えていなければもう一度出します。その間も Slack・アプリ・グラス・ターミナルでいつでも答えられます。

一般の送信失敗はパネル内に理由を表示し、同じ質問へ手動で再回答できます。Tailscaleの認証URLを含む失敗は回答内容を保持し、既存の15秒間隔・最大120回の範囲で再試行します。マシン切断中は送らず、再接続後に同じ回答を再開します。成功または既決の応答で、resolved通知が届かなくてもその判断待ちを片付けます。空の ⌘↩ は不足を画面内に表示し、音を鳴らしません。

## リンク・画像・添付

見出し・本文・選択肢の説明にある http(s) のリンクは、既定のブラウザで開けます。リンクを押しても選択肢は選ばれず、回答も送られません。取得できた公開ページの題名とサイト名は最大3件表示し、画像があれば縮小表示します。

本文の画像（PNG・JPEG・GIF・WebP）は、絶対パスまたは画像URLから最大4枚・高さ160ptまで表示します。クリックすると「プレビュー」で開きます。表示用画像は10MB・縦横8000画素までで、窓を閉じると読み込みを中止します。別マシンの絶対パスは、そのマシンの保存済みSSH接続先から読み、Mac上の同名ファイルは読みません。

自由入力できる質問では、⌘V・入力欄へのドラッグ・「画像を添付」で画像を足し、×で外せます。添付は4枚・1枚20MBまでで、画像だけでも回答できます。ファイルは元の形式を保持し、貼り付け板のビットマップはPNGとして保存します。画像内の秘密情報は文字の伏せ字では隠れません。

回答時に、パネルの状態フォルダの `attachments/<machine>/<decisionID>/` へ保存します（フォルダ700・ファイル600）。別マシンへは同じSSH接続先に保存してから、読める絶対パスを `添付画像: <path>` としてコメントに加えます。保存・転送に失敗したときは回答を送りません。「あとで」・切断・送信失敗では添付の下書きを保持し、取消・期限切れで削除、回答済みは7日後に削除します。承認・1日許可を選んだコメントもAIへ伝わります。

ページとURL画像の自動取得は公開宛先に限ります。localhost・LAN・Tailscale・リンクローカル、資格情報や伏せ字を含むURLは取得しません。転送先とページ内の画像にも同じ規則を適用し、Cookie・認証は送信せず、転送3回・ページ2MB・5秒を上限にします。

## インストール

Ikesu リポジトリ内から開発リンク:

```bash
ikesu plugin link <repo>/apps/mac-dialog-decisions
```

リンク後、最初の `decision.created` イベントで `ensure-daemon` が走り、デーモンを `ikesu run --label mac-dialog-decisions` ジョブとして起動します。手動で起動する場合はプラグインアクション `start`（`ikesu plugin action invoke start --plugin kazuph.mac-dialog-decisions`）を使います。

配布版は `ikesu mac-dialog install [--version MAJOR.MINOR.PATCH]` で導入し、`ikesu mac-dialog status` で登録版・稼働版・切替待ち・最新版を確認します。署名済み配布ではDeveloper IDを検証したappだけを使い、検証に失敗してもswiftcへ戻りません。新しい版への登録後も未回答・あとで・送信中・再試行中が残る間は旧版を止めません。旧常駐の所有を確認できない時は強制停止せず、稼働版不明・切替待ちを表示します。

開発リンクの前提: macOS のみ（`platforms = ["macos"]`）。Node.js 18 以上と Xcode（`swiftc`）。パネルは初回起動時に `swiftc` でプラグインの状態ディレクトリへビルドし、`dialog.swift` が変わったときだけ作り直します（`DEVELOPER_DIR` が CommandLineTools を指していると SDK と合わずに失敗するため、ビルド時は外します）。

## アプリアイコン

元画像は `docs/brand/mac-dialog-icon.png` です。READMEの鯉をそのまま使う、店長が選んだ候補です。`koi-atlas.png` の紅白と金のコマを最近傍で拡大しています。

元画像を更新した後は、macOSで次を実行します。ImageMagickの `magick` とmacOSの `iconutil` を使います。

```bash
python3 scripts/generate_mac_dialog_icon.py
```

16〜1024pxを最近傍で作り、標準の1x/2x表現をICNSへまとめます。64pxは32ptの2x表現です。配布アプリの `Contents/Resources` に入れ、署名前に全サイズを検査します。署名・配信・版を決める手順は従来どおりです。

## ネットワークの試験

パネルとSlackの全試験は、試験用バイナリ・署名済みアプリ等の環境を設定してから `scripts/test-panels.sh` で実行します。各試験と試験ファイルに `--test-timeout=60000` を付けます。既存のネイティブ処理の上限60秒を使い、実測で最長35.6秒の試験も含めて検査内容を保持します。miniへは `ssh -tt` で起動し、取消時にも遠隔の試験を終了させます。

通常の `test/rich-network.test.mjs` は外部サービスに接続しません。試験内のHTTPサーバーを公開サービスに見立て、名前解決と接続だけを注入します。公開/内部の判定は製品と同じ処理を使い、内部IPへの転送・内部IPを返すDNS・公開/内部混在のDNS・ページ画像を拒否し、内部サーバーへの接続が0件であることを確かめます。5秒の取得期限も実接続で確認するため、その試験は5秒かかります。

実際の公開DNS・TLS・接続先の確認は、外部ネットワーク前提の独立した試験です。インターネットと example.com / httpbin.org の正常応答が必要なので、通常のローカル全試験には含めず、必要時に次で実行します。内部宛て転送の拒否は外部サイトの転送方針に依存しない通常試験で確認します。

```bash
node --test apps/mac-dialog-decisions/test/rich-network.external.mjs
```

## 設定

プラグイン設定は `<config dir>/config.json`（`ikesu plugin config-dir kazuph.mac-dialog-decisions` で確認可）:

| キー | 既定 | 意味 |
| --- | --- | --- |
| `enabled` | `true` | `false` でプラグイン無効（デーモンを起動しません） |
| `ikesu_bin` | 固定入口 / `IKESU_BIN_PATH` | CLIのパス。設定ファイルの指定を優先し、版付きパスは使いません |
| `helper_command` | なし | パネル表示プロセスの差し替え（テスト用。argv の配列。引数に spec JSON のパスが渡り、結果を stdout に JSON 行で返します） |
| `later_minutes` | `10` | 「あとで」で閉じた判断待ちをもう一度出すまでの分数 |
| `present_delay_ms` | `250` | キューの先頭を画面に出すまでの待ち。同時に届いた複数の判断待ちを束ねて、最初のダイアログの「ほかN件」を正確にします |

環境変数でも上書きできます: `MAC_DIALOG_ENABLED`（`0`/`false` で無効）、`MAC_DIALOG_PRESENT_DELAY_MS`、`MAC_DIALOG_LATER_MS`、`MAC_DIALOG_HELPER_CMD`（JSON の argv）、`MAC_DIALOG_STATE_DIR`、`MAC_DIALOG_CONFIG`（設定ファイルのパス）。

`IKESU_PLUGIN_CONFIG_DIR`、`IKESU_PLUGIN_STATE_DIR`、`IKESU_BIN_PATH`、`IKESU_SOCKET_PATH`、`IKESU_PANE_ID` を読みます。実行ファイルは設定ファイルの `ikesu_bin`、固定入口、版付きでない `IKESU_BIN_PATH` の順に探します。

## オフにする方法

設定ファイルに `{"enabled": false}` を書くか、`MAC_DIALOG_ENABLED=0` を環境に入れます。走っているデーモンは `ikesu run list` で `mac-dialog-decisions` ジョブを見つけて `ikesu run cancel` で止められます。

## 起動方式

`decision.created` のプラグインイベントフックが `ensure-daemon` を呼び、デーモンを `ikesu run --label mac-dialog-decisions` のジョブとして起動します（slack-decisions と同じ仕組み）。pid ファイルとロックで二重起動を防ぐので、イベントごとに呼ばれてもデーモンは1つだけ走ります。ログは `ikesu log <job>` で読めます。

## テスト

```bash
node --test apps/mac-dialog-decisions/test/render.test.mjs
```

表示内容の純粋関数を検証する。イベント・回答・常駐と実パネルは、一時 HOME、名前付き session、`[ui.sound] enabled=false`、画面クライアントなしの実サーバーで確認する。別マシンの保存先も一時環境に限定し、実 SSH を使う。パネルはクリックせず、CLI 回答で閉じることを確認する。

## 出典

作者本人の許可に基づき kazuph/herdr の `apps/mac-dialog-decisions` から導入。コマンド・環境変数・設定名・マニフェストを ikesu に合わせて変更した。herdr 本体の実装は使用していない。

command_guard のパネルでは、選択肢を本文のスクロール領域の外に置き、選択と送信は従来どおり分離する。本文に含まれるコマンド・申請文・場所は Origin 欄に重ねて表示しない。判定理由と対象コマンドは見出し直下に強調表示する。

ネイティブ配置の回帰確認は、長い本文の試験用 spec JSON を渡して実パネルを表示し、全選択肢が画面とクリップ領域の内側にあることを数値で検査する。選択だけでは送信されず、再クリックで解除できることも確認する。撮影は自分の試験パネルをダークモードで表示し、`screencapture -l <窓ID>` で実ウィンドウだけを保存する。ほかのアプリは操作しない。

```sh
env -u DEVELOPER_DIR swiftc apps/mac-dialog-decisions/{dialog,preview,unicode-width}.swift apps/mac-dialog-decisions/test/layout/main.swift -o /tmp/ikesu-panel-layout
/tmp/ikesu-panel-layout /absolute/path/to/test-spec.json /absolute/path/to/panel.png
```

動画の窓（幅・音あり・停止・space・パスの非表示）は `test/video.test.mjs` が実パネルと実 AVPlayer で確かめる。`IKESU_VIDEO_EVIDENCE=/absolute/path/to/panel.png` を付けると再生中の窓を撮る。手元の動画で見る時:

```sh
env -u DEVELOPER_DIR swiftc apps/mac-dialog-decisions/{dialog,host,preview,unicode-width}.swift apps/mac-dialog-decisions/test/video/main.swift -o /tmp/ikesu-panel-video
/tmp/ikesu-panel-video /absolute/work/dir /absolute/path/to/video.mp4 /absolute/path/to/panel.png
```

非アクティブなパネルの丸印と選択肢の文字は、最初の1回のクリックで選択できる。選択だけでは送信しない。回帰試験 `test/first-click/main.swift` は、自分の試験ウィンドウを非キー・非アクティブにして、クリック先の first-mouse 受付と、最初のマウス down/up による選択を確認する。`--choice=0`〜`--choice=2` で選択肢、`--title` で文字部分を指定でき、⌘1〜⌘3 が選択だけを行うことも検査する。


## 判断待ちの表示と回答（2026-10-29）

Mac と Slack は、マシン｜プロジェクト｜スペース｜ペイン、実行するコマンド（質問なら見出し）、開いた理由、詳細、選択肢の順に表示する。不明な欄も省かない。コマンドは赤い等幅、見出しは切らずに折り返す。

パネルは横長で、選択肢・コメント・送信欄を本文スクロールの外に固定する。画像・動画・URL は右の一覧に置き、本文リンクから対応カードへ移動できる。同じリンクの複数出現と、符号化された日本語・空白入りローカルパスも対象。動画は再生ボタンか space キーで開始・一時停止でき、初期状態は音あり・停止。MP4/MOV/M4V は AVPlayer、WebM/OGG は WebKit の動画コントロールを使う。space は、コメント欄など文字入力にフォーカスがある間は文字として入る。動画が複数ある時は最後に押した（または space で操作した）動画、無ければ先頭の動画に効く。

動画がある判断待ちは、窓と右の一覧を広げ、16:9 の動画を横 900pt 前後で見せる（画面が狭い・低い時は、選択肢と送信欄が画面内に収まる幅まで縮める）。動画の札は一覧の先頭に置く。動画が無い判断待ちの配置は変わらない。

本文のうち、一覧に出した手元のファイルを指すだけの行（`動画: /…/x.mp4`、絶対パスだけの行、引用符・Markdown で囲んだ同じ形）は窓の本文に表示しない（spec の `display_body`）。一覧の札にはファイル名を出し、絶対パスはツールチップに入れる。判断待ちそのものの本文、文中のパス、http(s) のリンクは変えない。command_guard の本文は対象外。

コメントを入力すると選択を外す。入力後に選択肢を押し直すと、選択とコメントを両方送る。コメントを消しても以前の選択を戻さない。下書き・あとで・添付の処理は保つ。Slack の番号リアクションには15秒の書き足し猶予がある（詳しくは slack-decisions/README.md）。

焦点のある端末の選択中タブで、その判断待ちのペインが実際に見えている間は、窓を作らず Slack にも投稿しない。ズーム・重ねた画面・ポップアップ・全画面コピー・メニューの被覆も反映する。購読準備中は準備を待ち、照会中に表示が変わったときは再照会する。見なくなっても未回答なら初めて通知し、見ている間に回答したものは通知しない。既存の判断待ち窓があれば新しい窓はその後ろに置き、焦点を奪わない。
