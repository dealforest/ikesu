# ikesu for iOS / iPadOS 設計

Android アプリ（`apps/android`）と同じ役割のアプリを iPhone と iPad 向けに作るための設計。通信の約束は `apps/android/PROTOCOL.md` のまま使い、bridge（`internal/bridge/android`）と中継（`apps/relay`）は変えない。

行番号は 2026-12-24 時点の `origin/main`（`63e48270`）のもの。Kotlin のファイルは `apps/android/app/src/main/java/kazuph/ikesu/decisions/` にある（ソースのコメントでは `K/` と書く。`KT/` はその試験のフォルダ）。

## 1. 前提と、確かめたこと

| 項目 | 結果 | 確かめ方 |
|---|---|---|
| 開発環境 | Xcode 27.0、Swift 6.4、xcodegen 2.46.0。シミュレータは iOS 27.0 だけ | `xcodebuild -version`、`xcrun simctl list` |
| Noise の握手と暗号 | CryptoKit（X25519・ChaChaPoly）と自作の BLAKE2b で、Go の `NoiseResponder` と握手・送受信できた | 試し書きを `apps/android/app/src/test/testdata/peer.go` の `/echo` につないだ |
| BLAKE2b | CryptoKit に無い。RFC 7693 の `abc` と空入力のテストベクタに一致する実装を約90行で書けた | 同上 |
| WebSocket | `URLSessionWebSocketTask` は `Authorization` ヘッダーをそのまま送る。既定の `maximumMessageSize` は 1 MiB | 手元の HTTP サーバーで要求を見た |
| 操作用の鍵 | `SecureEnclave.P256.Signing.PrivateKey(accessControl:authenticationContext:)`、公開鍵と署名の `derRepresentation` がある | iOS 27 SDK の `CryptoKit.swiftinterface` |
| シミュレータの Secure Enclave | `SecureEnclave.isAvailable` は true。条件なしの鍵は作れて署名でき、検証も通る。`.biometryCurrentSet` を付けた鍵は作れない（`LAError -1020 "This call is not supported on iOS Simulator."`）。生体認証は未登録（`canEvaluatePolicy` が false） | iPhone 18 Pro（iOS 27.0）のシミュレータで XCTest を流した |
| シミュレータの音声認識 | `SpeechTranscriber.isAvailable` は false。`modelStatus` は、iPhone のシミュレータで `installed`、iPad で `missing`。`installed` でも `bestAvailableAudioFormat` は nil で、認識器は作れない（録音を始めない） | `testRealModelStatusAnswersWithoutCrash` の記録（2026-12-28） |
| 端末表示 | SwiftTerm 1.11.2 が iOS シミュレータ向けにビルドできた。全角と絵文字は幅2。端末の自動応答は delegate の `send` にだけ出る。OSC 52 の書き込みは `clipboardCopy` に来て、読み出しには応答しない | 試し書きと `xcodebuild` |
| SwiftTerm 1.19.0 | **このマシンではビルドできない**。`Shaders.metal` のコンパイルに Metal Toolchain が要り、`xcodebuild -showComponent MetalToolchain` は `uninstalled` | `swift build` の失敗 |
| SwiftTerm 1.11.2 と悪い出力 | 短い Sixel の列（`ESC P q #0;2;0;0;0#0~~@@vv@@~~ ESC \\`）で落ちる（`Index out of range`）。`ESC P q #0!999999999~ ESC \\` は25秒たっても返らない。大きな CSI・OSC・Kitty 画像の大きさ・くり返し（REP）・カーソル移動の大きな数では落ちず、メモリも増えなかった | Mac でエンジン（`Terminal`）に直接食べさせた。5.2節 |
| GhosttyKit | リポジトリが配る `GhosttyKit-darwin-arm64.xcframework` は macOS arm64 だけ。iOS 用の配布物は無い | `.github/workflows/ci.yml:313-331` |

設計の時点で未確認だったことと、その後の結果は11章にある。

## 2. 主な決定

1. **端末表示は SwiftTerm 1.11.2 に固定する**（5章）。libghostty の iOS 版は配布物が無く、Zig でのビルドと描画の自作が要る。SwiftTerm は MIT で、iOS 用の `TerminalView` がある。1.12.0 以降は Metal Toolchain の追加インストールが要るので、それが要らない最後の版にする。
2. **判断のロジックは全部 SwiftPM のパッケージ `IkesuKit` に置き、Mac の `swift test` だけで試す**（4章）。OS に触れる所（Keychain、Secure Enclave、カメラ、音声、クリップボードなど）は薄い境界（protocol）に切り出し、アプリ本体には画面の部品とその境界の実装だけを置く。単体試験のカバレッジは 90% を合格の条件にする（9.1節）。
3. **裏へ回ったら接続を全部切る**。Android は通知のために常駐サービスで接続を保つが、今回は通知を作らないので保つ理由が無い。切る前に `screen_close` と `operate_end` を送る。前面へ戻ったらつなぎ直し、Face ID をもう一度通す。
4. **音量ボタンの操作は今回は作らない**（10.2節の TODO）。代わりの操作も作らない。同じ機能に Android で画面上の別の入口があるもの（≡、🎤、⏎、ベル、閉じる）は、その入口を移す。
5. **音声入力は Apple の Speech のオンデバイス認識にする**。Android の「OpenAI 互換の接続先へ送る」方式は作らない。音声は端末から出ない。
6. **判断待ちのパネルは、広い幅では端末の右に並べ、狭い幅ではシートで出す**（同じ中身を、自分の `HStack` と `.sheet` に置く。`.inspector` は使わない。理由は 6.1節）。
7. **bridge・中継・PROTOCOL は変更しない**。
8. **UI テストの相手は、隔離して立てた本物の中継と本物の bridge にする**（9.3節）。シミュレータでできないこと（QR のカメラ、生体認証）だけ、配布ビルドに入らない試験用の差し込み口で補う（9.4節）。

## 3. Android の機能の一覧

区分は「同じ」「置換」（Apple の標準機能に置き換える）「作らない」の3つ。

### 3.1 接続と暗号

| # | 機能 | Android での挙動 | iOS での作り方 | 区分 |
|---|---|---|---|---|
| A1 | Noise IK の握手と暗号 | `RelayCrypto.kt:46-132`。noise-java。prologue は `"ikesu-mobile/1"` ‖ room。平文は 60,000 バイトまで、超えたら 0x01 の分割 | `IkesuProtocol.NoiseSession`。CryptoKit の `Curve25519.KeyAgreement`・`ChaChaPoly` と自作の `Blake2b` | 同じ |
| A2 | 6桁・proof・指紋・操作の署名文 | `RelayCrypto.kt:17-43` | `IkesuProtocol.RelayMath`。CryptoKit の `HMAC<SHA256>`・`SHA256` | 同じ |
| A3 | 中継への WebSocket | `RelayLink.kt:19-191`。OkHttp。`Authorization: IKESU-RELAY <tag>`、ping 45秒（**次の ping までに前の返事が無ければ切る**。`RelayLink.kt:184`）、65,535 バイトを超える1通で切る、文字の1通で切る、転送に従わない | `IkesuLink.RelayLink`（`final class`。4.1節）。`URLSessionWebSocketTask`、`sendPing`（**返事を待ち、次の ping の時点で前の返事が無ければ、応答の期限と同じ扱いで閉じる**。`sendPing` は自分では切らない）、`maximumMessageSize = 65_535`、`URLSessionTaskDelegate` で転送を断る | 置換 |
| A4 | 応答の期限 | `RelayLink.kt:42-74`。つなぎ始めてから WebSocket が開くまで 30秒（`RelayLink.kt:74` の `relay`）、握手・`operate_ok`・`screen_opened`・`beat` は 20秒。`sequence` 付きの `error` は期限を消さない（キーの無い `error` は、文を見ずに `operate_ok`・`screen_opened` の期限を消す）。**返事の期限は、列に積んだ時ではなく、実際に送り始める直前から数える**（`RelayLink.kt:143-147`。前に大きな添付が並んでいても、その分は数えない） | 同じ規則を `RelayLink` の中に持つ。数え始めは、その通の最初の片を `task.send` に渡す直前。**違うのは1つ**: キーの無い `error` のうち、画面を開く要求への返事ではないと分かるもの（7.6節「キーが無い `error` の分け方」の `laterNotFound`・`fileSaveFailed`・`staleBeat` と、**その接続で、番号の読める `screen_opened` が1回でも届いた後の `permissionDenied`**）では、期限を消さない（消すと、画面の応答待ちだけが残り、期限で閉じることも開き直すこともできなくなる）。`sequence` が `null` のものは「キーがある」に入る。**画面の番号（`screen`）が読めない `screen_opened` は、応答として数えない**（期限を残し、期限で閉じてつなぎ直す。番号の読み方は、`RelayLink` と `ScreenSession` が同じ1つの関数を使う） | 置換 |
| A5 | 大きな1通の送り方 | `RelayLink.kt:125-160`。1本の直列の送信、分割は毎秒約 3 MB、送信待ちが 1 MB を超えたら待つ。**送信が20秒進まなければ切る**（`RelayLink.kt:135-140`） | 送信専用の Task が1つずつ seal して送り、完了を待つ。**1回の `task.send` が20秒返らなければ、応答の期限と同じ扱いで閉じる**。分割の間は `大きさ ÷ 3,000,000` 秒だけ待つ | 同じ |
| A6 | つなぎ直し | `DecisionService.kt:240-367`。世代番号、2秒から倍々で最大60秒、bridge が居ないだけ（1001・1012・1013）なら2秒、回線が戻ったら切れている PC だけつなぐ。**つなぎ直しの回数は、握手が終わった・回線が戻った・全部つなぎ直す、で 0 に戻す**（`DecisionService.kt:250, 275, 324`） | `IkesuLink.ConnectionManager`（@MainActor）。回線の監視は `NWPathMonitor` | 置換 |
| A7 | QR でのペアリング | `Pairing.kt:18-84`、`Machines.kt:36-51`、`MainActivity.kt:800-811`。zxing。**カメラの許可を求めてから読み取りへ進む**（`MainActivity.kt:801-816`）。名前と指紋を見せて確認、6桁を表示（**端末のボタンは「やめる」だけ**）、`paired` を受けて**自動で**保存し、「<名前> を登録しました」を出して設定を閉じる（`Pairing.kt:46-62`、`MainActivity.kt:738`） | QR は VisionKit の `DataScannerViewController`。**読み取りの前に `AVCaptureDevice.requestAccess(for: .video)` で許可を求める**（8.4節）。流れは `IkesuLink.PairingFlow` | 置換 |
| A8 | QR を使わない登録 | `Machines.kt:54-70`、`MainActivity.kt:773-799`。公開鍵の1行を出してコピー、**この端末の鍵の指紋を一緒に出す**（`MainActivity.kt:777-779`）、接続情報を貼って追加、指紋を見せる | 同じ。コピーは `UIPasteboard`、共有は `ShareLink` | 同じ |
| A9 | PC の一覧と削除 | `Machines.kt:72-82`、`MainActivity.kt:745-772`。同じ room と bridge の組は置き換える | `MachineFileStore`（境界は `MachinePersisting`）。Application Support のファイルに保存（7.4節）。置き換えた PC は一覧の末尾に入る（`Machines.kt:80`） | 置換 |
| A10 | Noise の静的な鍵 | `Machines.kt:84-123`。認証なしの Keystore の鍵で包んで保存 | Keychain（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`、同期しない） | 置換 |
| A11 | 操作用の鍵 | `Machines.kt:125-155`。Keystore の P-256。強い生体認証1回で署名1回。生体の登録が変わると無効 | Secure Enclave の P-256。`SecAccessControl` は `[.privateKeyUsage, .biometryCurrentSet]`。公開鍵は SPKI DER、署名は DER | 置換 |
| A12 | 生体認証で開く | `Pairing.kt:87-121`。つながっている全 PC の握手ハッシュ（8個まで）を1つの署名に入れる。鍵が無効なら作り直して案内（iOS での順は 7.6節 E23） | 署名の呼び出しが Face ID / Touch ID を出す。`LAContext` に理由の文を渡す | 置換 |
| A13 | 古い合言葉接続の後始末 | `DecisionService.kt:199-201` | — | 作らない（iOS に旧版が無い） |

### 3.2 判断待ち

| # | 機能 | Android での挙動 | iOS での作り方 | 区分 |
|---|---|---|---|---|
| B1 | 一覧の統合 | `DecisionService.kt:35-132, 423-489`。id は `<PC>~<id>`。`notice` は見出しだけ、`snapshot` は全部。`location` の頭に PC 名を足す。**見出しだけにするときの `kind` は、いつも `agent_prompt`**（`DecisionService.kt:127, 435`。題が空なら「エージェントの質問」） | `IkesuLink.DecisionStore` | 同じ |
| B2 | 一覧の画面 | `MainActivity.kt:216, 233, 362, 379-391`。件数、見出し（**元は `raw_title`・`raw_body`。頭に「1. 」のような番号**。詳細は `title`・`body`）、場所、質問のラベル。**一覧の上に、PC とつながっているか**（iOS は、つながっていない PC の名前を「未接続: <名前>」で出す。全部つながっていれば出さない） | SwiftUI の `List` | 置換 |
| B3 | 鍵がかかった表示 | `MainActivity.kt:398-404`、`DecisionService.kt:121-131`。見出しだけ出し「顔・指紋で開く」 | 同じ | 同じ |
| B4 | 詳細の表示 | `MainActivity.kt:392-454`、`DecisionPresentation.kt:3-66`。見出しと本文の分け方、コマンドの各行（赤い行・理由・規則）、理由・注記・コマンド・警告、詳細、マシン停止、SSH の再承認、再試行の失敗、メディアの失敗。**赤くないコマンドの行は2行で省略し、赤い行は全文**（277）。**理由・注記・警告は値だけを出す**（見出し語は出さない。432-437）。**確認の行が読む変数の中身**（`approval_units[].variables`。赤い行だけ、コマンドのすぐ下・注記の前に、1つ1行）と、行に分けない時の `approval_variables`（理由・注記・コマンド・警告の後、詳細の前）を、緑の等幅で出す。空の文は出さない | 計算は `IkesuCore.DecisionPresentation`。表示は SwiftUI | 同じ |
| B5 | 選択肢 | `MainActivity.kt:455-495, 585-628`、`DecisionPresentation.kt:68-105`。単一・複数、同じ `group` は1行とプルダウン。**単一は、もう一度押しても外れない**（488）。**`group` の行を押すと、今出ている選択肢を選ぶ**（614。既定のままでも選べる）。**選択肢の行の中は、リンクにも文字選択にもしない**（623-625） | SwiftUI。**標準のプルダウン（`Picker`）は使わない**（6.1節）。行の中のボタンを押すと、選択肢が**その行の下に開き**、選ぶと閉じる。行のタップと、開いた選択肢を押す、の両方が同じ「選ぶ」を呼ぶ | 置換 |
| B6 | コメント | `MainActivity.kt:496-523`。**`allow_text` が false なら、コメント・🎤・添付の全部を出さない**。案内の文字は「コメントを入力」。入力中に一覧が更新されても入力欄を作り直さない（`KeySwipe.kt:82-101`） | `TextEditor`。下書きは詳細の画面の外に持つので、更新で入力が切れない | 置換 |
| B7 | 画像の添付 | `MainActivity.kt:518-522, 905-926`。4枚まで、1枚 20 MB まで。写真を選ぶ・カメラで撮る。撮った写真は端末に残さない。**読めなかったら「画像を開けません」と知らせる**（919-922） | 写真は `PHPickerViewController`、カメラは `UIImagePickerController`（`.camera`）を包んだ部品（どちらも 7.0節「選ぶ画面の結果」の同じ仕組みで出す）。撮った写真は写真ライブラリに保存しない | 置換 |
| B8 | 回答の送信 | `MainActivity.kt:174-242, 873-882`、`DecisionService.kt:95-102`。`sequence` は UUID。結果の文言。`unknown` は「保存状態を確認」で同じ番号を送り直す。切れたら再接続後に同じ番号で送り直す | `IkesuLink.AnswerTracker` | 同じ |
| B9 | あとで | `MainActivity.kt:528`。**送れたときだけ一覧へ戻る**（判断待ちは一覧に残る） | 同じ | 同じ |
| B10 | 切れても読める | `ReadRetention.kt`、`DecisionService.kt:340-358, 451-455`、`MainActivity.kt:408-423`。前面で開いていた中身は閲覧のみで残し、バナーを出す | `IkesuCore.ReadRetentionPolicy` | 同じ |
| B11 | 答え終えたら閉じる | `KeySwipe.kt:76-80`、`MainActivity.kt:214` | 同じ規則でパネルを閉じる | 同じ |
| B12 | 文中の URL | `VolumeNav.kt:119-138`、`MainActivity.kt:251-256, 286-290, 441`。押すとブラウザで開く。文字は選べる。**リンクにするのは、見出し・本文・警告・詳細・SSH の再承認の文（再承認の URL を含む）・再試行の失敗の文**。選択肢の行の中は、リンクにも文字選択にもしない | `IkesuCore.UrlFinder` で範囲を出し `AttributedString` のリンクにする（リンクにするのは `http`・`https` だけ）。`.textSelection(.enabled)` | 置換 |
| B13 | 文字の大きさ | `MainActivity.kt:68-90`、`VolumeNav.kt:109-117`。ピンチで 0.6〜2.5 倍、保存 | Dynamic Type に従う（設定アプリやコントロールセンターで変える）。パネルの文字は標準の文字スタイルを使い、固定のポイントを書かない | 置換 |
| B14 | 音量ボタンでの移動（上下で行を移る、下の長押しで決定、上の長押しで戻る。選んでいる行の強調） | `VolumeNav.kt:3-99`、`MainActivity.kt:98, 837-872, 891-904` | — | 今回は作らない（TODO。10.2節）。行のタップ・「回答する」・戻るは B2・B5・B8・B15 で移す |
| B15 | 戻る | `VolumeNav.kt:101-107`、`MainActivity.kt:342-349` | パネルのいちばん上の1行に置く「戻る」（詳細 → 一覧 → 閉じる）、シートを下げる。**狭い幅の詳細は、シートの中の `NavigationStack` の `navigationDestination` で出す**（系の「戻る」と左端からの払いが、そのまま一覧へ戻る）。閉じる時は、出した時の箱の今の中身を閉じる（6.1節の「回の番号とは比べない」）。広い幅の「戻る」（`decisions.back`）は、今の詳細を閉じる | 置換 |
| B16 | 試験用の文字の倍率 | `VolumeNav.kt:111`（デバッグ版だけ） | — | 作らない（Dynamic Type をシミュレータの設定で変えられる） |
| B17 | 本文に埋まった画像・カード・動画 | `MainActivity.kt:444-451, 629-684`、`DecisionService.kt:568-592`（`video_chunk`・`video_end`） | — | 作らない（Go の bridge は `images`・`cards`・`videos` を常に空で送り、`video_*` を送らない。`registry.go:624-626`） |

### 3.3 PC の画面

| # | 機能 | Android での挙動 | iOS での作り方 | 区分 |
|---|---|---|---|---|
| C1 | 画面を開く・大きさ・閉じる | `ScreenActivity.kt:36-82, 1159-1219`。別の PC から来た `screen_opened` は閉じる。開く応答待ちの間の大きさの変化は最後の1つだけ送る | `IkesuLink.ScreenSession`（届いた通の照合は、7.6節の照合の表。**Android の `screenRoute` の規則は、「捨てる」の印を知らないので移さない**）。大きさを送るかは `IkesuCore.ScreenSizing`（Android の `ScreenSizeGate` は移さない。6.2節） | 同じ |
| C2 | 端末の描画 | `ScreenActivity.kt:1258-1341`。libghostty-android。履歴 2,000 行、ブロックのカーソル、点滅なし | SwiftTerm の `TerminalView`（5章） | 置換 |
| C3 | 端末の自動応答 | `TerminalReplyFilter.kt`、`ScreenActivity.kt:70-72, 1248-1255, 1329-1331`。許した応答だけを `screen_reply` で送る。セルの大きさが変わったら `CSI 6;高さ;幅 t` | `IkesuCore.TerminalReplyFilter`。SwiftTerm の delegate の `send` を通す。**許す形の正は、受ける側の表**（`internal/bridge/android/screen.go:378-382`。端末の種類の応答は、`?`・`>` の後の数字を省いた形も通す。Android は数字を1つ以上求める） | 同じ（許す形は bridge の表に合わせる） |
| C4 | メニューとダイアログの合図 | `NativeUi.kt:6-49, 93-102`、`ScreenActivity.kt:856-964`。OSC 7767 を画面のバイト列から切り出す。一覧は1歩ずつ矢印を送り3秒で諦める。区切りの行と無効な行は飛ばす。一覧が作り直されたら、題名・ラベル・詳細で目当ての行を探し直し、無くなっていたら Enter を送らない。`filterable` は手元で絞り込む。`no_buttons` は閉じられない進み具合の表示、`continue_only` は続けるだけ。入力は Ctrl+U・文字（**改行は空白に替え**、制御文字を除く）・Enter。**メニューを選ばずに閉じると Esc を送る**（933-935）。**ダイアログのボタンの名前は、合図の `confirm`・`cancel`**（空なら「OK」「やめる」。947, 956）。**メニューの行の2行目に、詳細と状態（`status`）**（902）。**選んだ後・答えた後の途中の合図は出さない**（881-884）。**その間も、利用者の入力は PC へ送る**（`send` は `choosing` を見ない = 1221-1240） | 切り出しと進め方は `IkesuCore`。**進めている最中は、利用者から始まる物（端末への入力と、ファイル）を止める**（Android と違う。途中の Enter が、目当てでない行を実行するのを防ぐ。判定は `ScreenSession` の1つ。7.6節）。**送っただけでは、手元の覚えを消さない**（Android は、Enter・Esc・答えを送った時に消す = 857・867・934-957。届かなかった時に、PC だけに残る）。**矢印は、選んでいる行が変わった合図を見てから、次を送る**（Android は、新しい一覧が届くたびに送る = 860-879。PC が一覧を作り直しただけの合図で、2つ進む）。**`confirm` が空のダイアログには、決定のボタンを出さない**（Android は「OK」「続ける」で埋める = 947。PC の側で効かないボタン）。**決定の文字が `close`・`cancel` のダイアログは、Enter でなく Esc を送る**（Android は Enter を送る = 946-957。PC が自分で次の問いへ進んだ時に、次の問いを決定してしまう）。**3秒進まなければ、出し直さずに、画面を開き直す**（Android は、最後の一覧を出し直す = 404。出し直した一覧から選び直すと、PC の選んでいる行とずれて、別の行が実行される。本物の Go で「Rename」→「Close tab」を再現した）。表示は、SwiftUI の1つのシート（一覧もダイアログも、同じシートの中身。6.1節） | 置換 |
| C5 | ペインの範囲とスペース名 | `NativeUi.kt:51-91`、`ScreenActivity.kt:264-274` | `IkesuCore.TerminalPaneLayout` | 同じ |
| C6 | タップ・ダブルタップ・スクロール | `ScreenActivity.kt:1343-1393`、`KeyBytes`（`ScreenActivity.kt:206-212`）。タップは SGR のクリック、2回目は1回目と同じマス、3行ごとにホイール1つ（**1回の動きの分は1通にまとめる**。1384-1393）、はじくと慣性。**ホイールの相手は、引きずり始めたマス**（1357-1366）。**指を置いた時点で慣性を止める**（1433） | `UITapGestureRecognizer` を2つ（1回・2回）と `UIPanGestureRecognizer`（慣性は速度から計算）。トラックパッドのスクロールも同じ認識器で受ける。**送る数は Android と同じ: 1回のタップでクリック1つ、続けて2回で合計2つ（どちらも1回目のマス）**。1回目のマスを覚えるのはモデル（`TerminalInteractionModel`）。**2つの認識器は、待たせない（`require(toFail:)` を付けない）し、delegate でも止めない**: 見本アプリで測ると、続けて2回押した時、1回の認識器は1回目だけ、2回の認識器は2回目に1回、発火した（合計2つ。離れた2点を続けて押すと、1回の認識器が2回で、2回の認識器は 0）。測ったのは iPhone 17 のシミュレータ（iOS 27.0）で、XCUITest の `tap()`・`doubleTap()`。**実機の指と、トラックパッドの主ボタンでは未確認**（9.5節） | 置換 |
| C7 | ピンチで文字の大きさ | `ScreenActivity.kt:1394-1419`。7〜28、離したときに確定、保存。**初めは 13。開いたときに保存した値で始める**（423, 1269, 1279） | `UIPinchGestureRecognizer`。7〜28 pt。初めは 13 pt。端末を作り直した後も同じ値を入れ直す | 置換 |
| C8 | 長押しのメニュー | `TerminalLongPressMenu.kt`、`ScreenActivity.kt:966-981`。**切れて閲覧のみの間も働く**（967）。「ペインの文字」は、選べる文字と「すべてコピー」「元のままコピー」（`TerminalLongPressMenu.kt:58-75`）。アプリ内で開く、パスをコピー、リンクを開く・コピー、ペインの文字をコピー、ダブルクリック、クリック、右クリック、貼り付け、写真を送る、ファイルを送る、キーボードを出す | SwiftUI のシート（PC の画面の、ただ1つの短いシートの中身。6.1節）。副ボタンのクリックでも同じメニュー | 置換 |
| C9 | 押した場所の読み取り | `TerminalPress.kt`、`CopyText.kt`、`MediaLinkFinder.kt`、`UnicodeWidth.kt` | `IkesuCore` に同じ計算。セルは SwiftTerm の `getCharData` から直接取る | 同じ。違いは1つ: `file://` のパスの `+` は、`+` のまま読む（Android は空白に変えるので、名前に `+` のあるファイルを開けない） |
| C10 | 追加のキー | `ScreenActivity.kt:443-506, 691-759, 807-834`、`KeySwipe.kt:3-74`、`KeyPanel.kt`。3行の配列、山形で出し入れ、上へはじくと別のキー、長押しの吹き出し、押し続けでくり返し、修飾キーは次の1打に付く（**もう一度押すと外れる。重ねられる**。813）。**くり返しを始める条件は、Android と違う**（Android は、最初の1打の結果を見ずに、次を予約する = 729。iOS は、送れた時と、文字を入力欄へ入れた時だけ = `RULES.md` の `ExtraKeysModel.touchDown`） | SwiftUI。指の動きの判定は `IkesuCore.KeySwipe`。**押すたびに番号を付け、動いた・離した・中断した、を番号で知らせる**（指が2本重なっても、前の指の知らせで後のキーを動かさない。前のキーを離す前に次を押したら、前のキーを離した時と同じに終わらせる。例外は、上げている途中の ESC）。**指の動きが途中で終わった時（シートが出た・キーの段をしまった）は、画面の側が必ず知らせて、くり返しを止める**（端末の上に何か出た時は、`ScreenView` が、入力欄にカーソルがあっても知らせる）。待っている修飾キーは、段を開いている間はそのキーの色で、閉じている間と、今出している組にそのキーが無い間は、取っ手の文字で見せる。**Android と違う所は3つ**: 横向きの iPhone と大きな文字での並べ方（6.3節「追加のキーの並べ方」）と、入力欄を編集している間の文字のキー（C26）と、**ESC を上へはじいた時の `exit` は、指を離した時だけ送る**（上がったら、350ms を待たずに吹き出しを出す。下へ戻して離せば、何も送らない。離した所の高さで決め直し、「離すと `exit`」の色の吹き出しを見せないまま上で離した時は何も送らない。上げている間に別の指で次のキーを押したら、送らずに取り消す。シェルを終わらせる取り消せない操作なので、Android のように、はじいたその場では送らない。ほかのキーは Android と同じ） | 置換 |
| C11 | 入力欄 | `ScreenActivity.kt:761-805, 847-854`。**打った文字は、そのまま送る**（Android は、大文字にも、別の記号にも替えない。iOS は、放っておくと替えるので、6.3節の決まりで止める）。Enter で打った文字を送る（Enter は送らない）。空なら Enter を送る。修飾キーが待っていれば次の1文字をすぐ送る。**待っている修飾キーは空の Enter にも付く**（763-772）。**Enter では、外れるのは、送れたときだけ**。修飾キーを待たせて打った1文字は、送れたかを見ずに、文字を消して、修飾キーを外す（792-800。**iOS は、送れなかった時に、文字も修飾キーも残す** = iOS の決定。6.7節「送れなかった時の知らせと認証」の表）（どの操作に付くか・外れるかは、ソースの `ExtraKeysModel.takeMods` のコメントの表の1か所。欄に1文字だけある時の Enter は、その文字に付く。2文字以上・貼付・声の文字には付かない = 847-854, 983-989, 1066）。**鍵がかかっている間に、Enter・⏎ で送ろうとすると、知らせに加えて認証を出す**（1229-1232。修飾キーを待たせて打った1文字では、出さない = 6.7節「送れなかった時の知らせと認証」の表）。**裏へ回っても・時間が切れても、打ちかけの文字は残る**（1138-1157） | `TextField`。日本語の変換は入力欄の中で済む | 置換 |
| C12 | キーのバイト列 | `ScreenActivity.kt:104-213` | `IkesuCore.KeyBytes`。キーの名前は Android の番号ではなく自前の enum | 同じ |
| C13 | 貼り付け | `ScreenActivity.kt:983-989`。bracketed paste、ESC を除く、48 KB ずつ。**Android は、囲んだ全体をバイトの数だけで切るので、マルチバイトの文字の途中でも切る** | `UIPasteboard.general.string`。`KeyBytes.paste` は、全体を1回だけ囲んだ1つの列を返す。**分けるのは、PC の画面へ送る1つの関数だけ**（ほかの入力と同じ 64 KB。**UTF-8 の文字の途中では切らない**。決まりは `RULES.md` の `ScreenSession.InputResult`） | 置換。分ける大きさと、切る所が違う |
| C14 | 外付けキーボード | `ScreenActivity.kt:673-682, 1503-1517`。Ctrl+Tab は入力欄にフォーカスがあっても PC へ | `pressesBegan`（`UIKey`）。入力欄にいる時の Ctrl+Tab は、欄の `onKeyPress` | 置換 |
| C15 | ファイルと写真を送る | `ScreenActivity.kt:991-1047`。20 MB まで。開き直し中は開くまで持つ（Android は1つだけ持ち、後の物で置き換える = 先の物は、黙って消える。`ScreenActivity.kt:408, 1036, 1193`）。保存先を知らせる | 写真は `PHPickerViewController`（画像と動画）、ファイルは `UIDocumentPickerViewController`（写しを受け取る）を包んだ部品（7.0節「選ぶ画面の結果」）。選ぶ間もアプリは前面のままなので、画面は閉じない。**預かるのは1件までで、既に預かっている時の次の物は、送らずに帯を出す**（先の物を残す。黙って消さない） | 置換 |
| C16 | 音声で打つ（🎤 のボタン） | `ScreenActivity.kt:1049-1109`。話す→文字にする→打つ（Enter は押さない）。**改行・タブの並びは空白1つに替え**、ほかの制御文字を除く（1065）。**打てなければ、入力欄の末尾に足す（知らせと認証は、6.7節「送れなかった時の知らせと認証」の表の、声の文字の行）**（切れている・鍵でも。1066-1078） | Speech のオンデバイス認識（7.3節） | 置換 |
| C17 | 上の帯 | `ScreenActivity.kt:84-85, 264-278, 346-373, 427-441`。≡（F12）、PC 名（2台以上なら ▾。**名前を押すと、台数に関係なく一覧が出る**。つながっていない PC は「（未接続）」。一覧の題の帯の右上に**「設定」（歯車）**。最後の画面を残して帯を出している間は、名前に「（閲覧のみ）」。285-300, 346-360）、スペース名、ベルと件数 | スペースの一覧が開いている間（狭い幅）は、題が「<PC> のスペース」、≡ が × に替わる（6.1節「スペースの一覧の間」）。**自分の1行**（SwiftUI の帯に項目を置かない。長い名前で、標準の「…」に畳まれる。6.1節）。≡ とベルは縮めず、PC 名とスペース名は1行で真ん中を省く。PC 名はふつうのボタンで、一覧は、PC の画面の短いシートの1つとして出す（**標準の `Menu` は使わない**。6.1節）。件数は `badge`（**全部の PC の判断待ちの合計**。鍵がかかっていて見出しだけのものも数える） | 置換 |
| C18 | 見せられないときの表示 | `ScreenActivity.kt:280-334`。未登録、接続中、鍵がかかっている、切れた（最後の画面は読める）、入力欄の案内 | 状態の判定は `IkesuCore.ScreenStatus`。表示は `ContentUnavailableView` と帯。**文言は 6.7節の表** | 置換 |
| C19 | 開いたら生体認証 | `ScreenActivity.kt:630-644, 306-314`、`MainActivity.kt:740-744`。前面に来たとき、つながった直後に1回 | 7.6節「自動の認証」の3つのきっかけ（押した・裏から戻った・今見ている PC の握手が終わった） | 同じ |
| C19a | 切れて残した本文の、その後 | `DecisionService.kt:341-353`。切れるたびに「切れた接続が操作できていたか」で分けるので、**残した後のつなぎ直しが握手の前に失敗すると、2回目の切断で本文が消える**（2回目は操作できていない。読んで確かめた。動かしてはいない） | 切れた時点で本文が読めていれば残す（7.6節の片付けの表の ①）。つながるまで読める | 違う。B10「切れても読める」の意図には、iOS の方が合う |
| C20 | 音量ボタン（上の長押しでスペース一覧、一覧が開いている間の上下で前後のスペース、上で録音、下で Enter または録音の終了、下の長押しで判断待ち。文字にしている間に押した下は、打ち終えてから Enter を1回） | `VolumeNav.kt:47-64`、`KeySwipe.kt:43-62`、`ScreenActivity.kt:647-689` | — | 今回は作らない（TODO。10.2節）。≡・🎤・⏎・ベルは C10・C16・C17 で移す |
| C21 | 保存したという通知 | `ScreenActivity.kt:836-845`（端末の通知）。「<PC の名前> に保存しました」とパス | 画面の上に数秒出る帯（同じ文） | 置換（通知を作らないため） |
| C22 | ほかのアプリからの起動の引数 | `ScreenActivity.kt:600-628` | — | 作らない（通知からの遷移が無い。URL スキームも持たない） |
| C23 | 送ろうとして送れなかった時の、一時の知らせの文 | `ScreenActivity.kt:1226-1244`。画面が無い =「画面を再接続中です。少し待って送り直してください」、列に積めない =「送信できませんでした。接続を確認して送り直してください」 | 画面が無い =「PC の画面が開いていないので、送れませんでした」、列に積めない =「送信できませんでした。もう一度送ってください」（6.7節「一時の知らせ」の表） | 変更（iOS では、表示できない大きさ・「開き直す」が出ている時にも、同じ文が出る。どの理由でも合う言い方にした。理由を選ぶ決まりは足さない） |
| C24 | 追加のキーで待っている修飾キー（CTRL など）と、外付けキー | `ScreenActivity.kt:424, 847-854`。外付けキーの1文字も `sendKeyBytes` を通るので、待っている CTRL などが付いて、外れる（CTRL を待たせて外付けキーの `a` → `0x01`） | 付けない。待ったまま残る（6.3節） | 変更（外付けキーボードには、自分の修飾キーがある） |
| C25 | 追加のキーの最初の1打と、≡ が、送れなかった時 | `ScreenActivity.kt:543, 811-817, 1221-1245`。追加のキーの文字・コードも、≡ も、`userInitiated` が false のまま送るので、何も出さない | 理由の知らせを出し、鍵がかかっていれば、認証も始める（6.7節「送れなかった時の知らせと認証」の表） | 変更（押したのに何も起きない、を無くすため。決まりは、前からの B4 のまま） |
| C26 | 追加のキーの文字（`/`・`\|`・`$`・`#`・`@`・`\`・`!`・`~`・`^`）と「/clear」を、入力欄を編集している間に押した時 | `ScreenActivity.kt:811-817`。いつも、すぐ PC へ送る（入力欄には入らない。`/` の続きを欄に打つと、`/` だけ先に届き、欄には続きだけが残る） | 入力欄のカーソルの所へ入れ、送らない。続きと一緒に Return で送る。編集していない間と、修飾キーが待っている時の1文字は、Android と同じで、すぐ送る。ほかのキー（ESC・TAB・矢印・BKSP・^C・貼付など）は、編集中もすぐ送る（6.3節） | 変更（`/compact` のような続きのある文字を、欄で見ながら打てるように。2026-12-30 の依頼者の決定） |

### 3.4 メディア

| # | 機能 | Android での挙動 | iOS での作り方 | 区分 |
|---|---|---|---|---|
| D1 | 押したときに取りに行く | `DecisionService.kt:593-715`、`MediaOpener.kt`、`MainActivity.kt:546-584`。`media_fetch`、順番の確認、進み具合、取り消し、SHA-256 の照合。行は `media_items` と、本文・補足から `MediaLinkFinder.findAll` で見つけたパスの両方から作り、**`media_items` は全部出し（同じファイル名でも別の行）、本文から足すパスだけ、既に出た名前を除く**。PC が大きさを入れていれば行に「 (1.2 MB)」と出し、置き場にあるものは残り時間を出す。**置き場にあれば、接続の状態によらず開く**（`MediaOpener.kt:32-54`） | `IkesuLink.MediaFetcher`。SHA-256 は CryptoKit。行の組み立ては `IkesuCore`（7.7節） | 同じ |
| D2 | 専用の置き場 | `SecureMediaStore.kt`。24時間で消す、合計 250 MB まで、古い順に消す、30分より古い作りかけを消す、1時間ごとに掃除。置き場のファイル名は `item-<id>.bin`（Android の部品は中身で種類を見分ける） | `IkesuCore.SecureMediaStore`。**ファイル名は `<ID>.<拡張子>`**（7.7節。拡張子が無いと `AVURLAsset` が開けない）。Application Support の下、バックアップから除く、`FileProtectionType.complete`（**iOS でこの2つを設定できなければ、保存・共有を失敗にし、作った物を消す**） | 同じ（ファイル名だけ変える） |
| D3 | 画像を見る | `ImageViewer.kt`。拡大・移動・ダブルタップ、残り時間、保存、閉じる。壊れていれば「画像を開けませんでした」（`MediaOpener.kt:131-135`） | QuickLook（`QLPreviewController`）。**開く前に `CGImageSource` で読めるかを見る** | 置換 |
| D3b | 音量上の長押しでビューアを閉じる | `ImageViewer.kt:146-154` | — | 今回は作らない（TODO。10.2節）。閉じるボタンは D3 で移す |
| D4 | 動画を見る | `VideoViewer.kt:41-106`。すぐ再生、音なし、くり返し、音を出すボタン。再生できなければその旨 | AVKit（`AVPlayerViewController` と `AVPlayerLooper`）。AirPlay と PiP は切る。`.webm`・`.ogv`・`.ogg` は AVFoundation が再生できない。**再生できない動画も、文（「この動画はこの端末で再生できません」）と共有のボタンで開く**（`VideoViewer.kt:84-86, 98-101`） | 置換 |
| D5 | HTML を見る | `HtmlViewer.kt`。外への通信を全部止める、Cookie・保存領域なし、外部リンクは開かない（**断ったことを、ビューアの上に知らせる**）、**文字コードを UTF-8 と伝える**（69-76） | `WKWebView`（7.2節） | 置換 |
| D6 | 書き出し | `SecureMediaStore.kt:70-93`。保存ボタンで `Downloads/ikesu` へ（**元の名前で**） | 共有シート（`UIActivityViewController` を包んだ部品。iPad では出どころの部品を渡す）。**渡すのは、整えた元の名前の写し**（7.7節）。ファイルに保存・写真に保存を利用者が選ぶ | 置換 |

### 3.5 音声・設定・通知

| # | 機能 | Android での挙動 | iOS での作り方 | 区分 |
|---|---|---|---|---|
| E1 | 録音と文字起こし | `VoiceInput.kt`。AAC で録り、設定した OpenAI 互換の接続先へ送る。転送は断る | `SpeechAnalyzer`（`SpeechTranscriber` か `DictationTranscriber`）と `AVAudioEngine` の tap（`installAudioTap`）。アダプタは `SpeechAnalyzerAdapter`。シミュレータでは使えない（1章）ので実機で確かめる | 置換 |
| E2 | 文字起こしの接続先の設定 | `MainActivity.kt:818-835`、`VoiceInput.kt:17-43` | — | 作らない（標準機能に置き換えるので要らない。12章） |
| E3 | コメント欄への追記 | `VoiceInput.kt:110-116`、`MainActivity.kt:350-355, 688-737`。**録音中**に画面を移ったら録音を止めて知らせる。**文字にしている間**に移っても、終わったら元の判断待ちの下書きに入る。🎤 は、録音中の判断待ちのものだけが「止める」で、ほかは押せない | `IkesuCore.VoiceText.append` | 同じ |
| E4 | 設定の画面 | `MainActivity.kt:745-835` | SwiftUI の `Form`。**PC の登録・外す・並べ替えは設定に置かず、PC の一覧に集める**（6.1節「PC の一覧と、PC を追加」） | 置換 |
| E4a | 声の「確かめてから送る」 | Android にない（新しい設定） | 設定の「声の入力」の節のスイッチ（既定は切）。止めた時の値を、その録音に固定する（7.3節）。入の時は、文字を PC へ打たず入力欄へ足す | 追加 |
| E5 | 画面の写しを止める | `MainActivity.kt:111`、`ScreenActivity.kt:412`（FLAG_SECURE） | 7.1節。スクリーンショットそのものは止められない | 置換（弱くなる。12章） |
| E6 | 常駐と接続状態の通知 | `DecisionService.kt:188-238` | — | 作らない（10章の TODO） |
| E7 | 判断待ちの通知・通知からの回答・時計 | `DecisionService.kt:299-307, 492-566`、`DecisionPresentation.kt:107-168` | — | 作らない（10章の TODO） |
| E8 | 通知を出したと PC に知らせる（`shown`） | `DecisionService.kt:84-91, 479-481` | 送らない | 作らない（通知を出していないのに「届いた」とは言えない。bridge は `shown` を「人に届いた」の印に使う。`registry.go:529-541`） |

アプリが前面にあるときの一覧と件数（B2・C17）は通知ではないので作る。

### 3.6 音量ボタンでしか届かない機能

音量ボタンの操作（B14・C20・D3b）のうち、Android に画面上の別の入口が無いものは次の3つ。今回の iOS 版には入らない。

| 機能 | Android | 同じ結果を得るほかの道 |
|---|---|---|
| 前後のスペースへ1回の操作で移る（F9・F10 を送る） | 一覧が開いている間の音量の上下だけ。追加のキーに F9・F10 は無い（`ScreenActivity.kt:443-506`） | ≡ で一覧を開き、スペースをタップする。外付けキーボードの F9・F10 はそのまま PC に届く（キーボードで端末へ打つ機能の一部） |
| 文字にしている間に押した Enter を、打ち終えてから1回だけ送る | 音量の下だけ（`VoiceDownKey`）。画面の ⏎ にこの規則は無い（`ScreenActivity.kt:847-854`） | 文字が入ってから ⏎ を押す |
| パネルで「選んでいる行」を動かして決める | 音量の上下と長押しだけ（`DetailCursor`） | 行をタップする |

残りの音量ボタンの機能には画面上の入口がある（スペース一覧 = ≡、録音 = 🎤、Enter = ⏎、判断待ち = ベル、ビューアを閉じる = 閉じる）。

## 4. 構成

```
apps/ios/
  DESIGN.md
  README.md                 導入と試験の手順
  project.yml               xcodegen の定義（Ikesu.xcodeproj は生成物。コミットしない）
  Local.xcconfig.example    開発チームと Bundle ID の上書き（Local.xcconfig はコミットしない）
  IkesuKit/                 SwiftPM のパッケージ。UIKit・SwiftUI に依存しない
    Package.swift
    Sources/IkesuProtocol/  暗号・符号化・メッセージの形
    Sources/IkesuCore/      純粋な計算と、ファイルだけを触る置き場
    Sources/IkesuLink/      WebSocket・接続の管理・状態
    Sources/IkesuFeatures/  画面ごとの判断のロジック（モデル）と、OS との境界（protocol）
    Tests/…                 それぞれの単体試験と、Go との相互運用
  App/
    Views/                  SwiftUI の画面。モデルの値を出し、操作をモデルへ渡すだけ
    Adapters/               境界の実装（Keychain、Secure Enclave、SwiftTerm、WebKit、Speech など）
    Composition/            本物の実装を組み立てる所。試験用の差し込み口を選ぶのはここだけ
    TestHooks/              試験用の差し込み口。UITest 構成だけでコンパイルする（9.4節）
  AppTests/                 シミュレータで動くアダプターの単体試験（Keychain など）
  UITests/                  XCUITest のシナリオ
  e2e/                      隔離した中継・ikesu・bridge を立てるスクリプトと、ペアリングの助け
  scripts/                  カバレッジと配布ビルドの検査
```

| ターゲット | 中身 | 依存 | 試し方 |
|---|---|---|---|
| `IkesuProtocol` | `B64`、`JSONValue`、`Blake2b`、`RelayMath`、`NoiseSession`、`Machine`、`PairingCode`、`ManualLink`、`RelayURLPolicy` | Foundation、CryptoKit | `swift test`（Mac） |
| `IkesuCore` | 3章で `IkesuCore` と書いたもの全部 | `IkesuProtocol`、Foundation、CryptoKit（SHA-256 だけ）、ImageIO・UniformTypeIdentifiers（回答の添付の確かめと変換 = `Attachment.prepare` だけ） | `swift test`（Mac） |
| `IkesuLink` | `RelayLink`、`ConnectionManager`、`DecisionStore`、`AnswerTracker`、`MediaFetcher`、`PairingFlow`、`ScreenSession` | 上の2つ、Observation | `swift test`（Mac）。Go の `peer.go` と相互運用 |
| `IkesuFeatures` | `AppModel`、前面と裏の切り替え、鍵を開ける流れ、設定・登録・パネル・PC の画面・ビューア・音声のモデル、境界の protocol | 上の3つ、Observation | `swift test`（Mac）。境界は試験用の偽物に差し替える |
| `Ikesu`（アプリ） | `Views`・`Adapters`・`Composition`・`TestHooks` | `IkesuKit`、SwiftTerm、UIKit、SwiftUI、VisionKit、Speech、AVKit、QuickLook、WebKit、PhotosUI、LocalAuthentication、Network | シミュレータ（`AppTests` と `UITests`） |

OS との境界（`IkesuFeatures` に protocol を置き、`App/Adapters` が実装する。**`OperateSigning` と `LinkMaking` の2つだけは、`IkesuLink` の `ConnectionManager` が使うので `IkesuLink` に置く**。`IkesuFeatures` で宣言し直さない。**`LinkMaking` は、接続を作れないときに投げる**（URL を作れない・鍵を復号できない・Noise の鍵を読めない。空の URL・空の鍵で接続を作らない。7.6節 E27）。中継の URL（`/v1/app/<room>/<device>`・`/v1/pair/<room>/<pairing>/<exp>`）を組み立てるのは、`IkesuLink` の純粋な関数（`RelayEndpoint`）だけで、本物の `LinkMaking` はそれを通る。**保存先（登録の一覧のファイル・メディアの置き場）を用意できないときは、空のパスで進まず、アプリのモデルを作らずにエラーの画面を出す**（6.7節）。型・関数・引数の宣言は、ソースにだけ置く（この文書には書き写さない。長い決まりは `RULES.md`））: 通知の境界は `ReminderScheduling`（`IkesuFeatures`）。`UserNotifications` を使うのは `App/Adapters/LocalNotifications.swift` だけ（PR-S1 の試験 S1）。

| protocol | 本物の実装 | 何を隠すか |
|---|---|---|
| `SecretStoring` | `KeychainStore` | Keychain の読み書き |
| `OperateKeyProviding` / `OperateSigning` | `SecureEnclaveOperateKey` | Secure Enclave の鍵と、生体認証つきの署名 |
| `MachinePersisting` | `MachineFileStore` | PC の一覧のファイル |
| `PathMonitoring` | `NWPathMonitorAdapter` | 回線の変化 |
| `BackgroundTasking` | `UIApplicationBackgroundTask` | 裏へ回るときの猶予 |
| `PasteboardAccessing` | `UIPasteboardAdapter` | クリップボード |
| `URLOpening` | `UIApplicationURLOpener` | 外のブラウザで開く |
| `QRScanning` | `DataScannerAdapter` | カメラでの QR の読み取り |
| `PrivacyCovering` | `PrivacyCoverWindow` | 覆いの窓を出す・消す（7.1節） |
| `SpeechRecognizing` | `SpeechAnalyzerAdapter`（OS の呼び出しは `AnalyzerPlatform` の本物 = `OSAnalyzerPlatform`、認識の1回分は `TranscriptionRun`） | 録音と文字起こし、モデルの取得 |
| `TerminalRendering` | `TerminalHostView`（SwiftTerm） | 端末への書き込み、大きさ、マスの読み取り、応答 |
| `PreferencesStoring` | `UserDefaultsAdapter` | 端末の文字の大きさなど |

決まり:

- `App/Views` に条件分岐で決める処理を書かない（「何を出すか」「押したら何を送るか」はモデルが決める）。`App/Adapters` は、protocol の1つのメソッドが OS の呼び出し1〜数個に対応する薄さにする。変換や判定が要るなら `IkesuFeatures` か `IkesuCore` に移す。
- `IkesuKit` の `Package.swift` は `swift-tools-version: 6.0`、`platforms: [.iOS("27.0"), .macOS(.v14)]`、言語モードは Swift 6（全ターゲットに `.swiftLanguageMode(.v6)`）。アプリと試験のターゲットも `project.yml` で `SWIFT_VERSION: 6.0` にする。並行処理の取り違えをコンパイラが止める状態で作り始める（宣言の骨組みは、Swift 6 の言語モードで、`IkesuKit`（試験を含む）もアプリ側もエラー 0・警告 0 で通ることを確かめた）。`@unchecked Sendable`・`nonisolated(unsafe)`・`@preconcurrency` で通さない。外の部品（SwiftTerm・AVFoundation・VisionKit など）の都合でどうしても要るときは、使わずに、この文書の見直しに戻す。CI のランナーは、手元と同じ世代の Xcode がある `xcode-27` を使う（9.6節）。
- SwiftTerm は `IkesuKit` に入れず、アプリのターゲットだけが使う（`project.yml` の `packages` に `exactVersion: 1.11.2`）。`swift test` が SwiftTerm をビルドせずに済む。
- `IkesuKit` の `swift test` は全部で60秒以内を目安にする（目安で、合否ではない。合否と止める条件は 9章「試験の時間」）。Go の相互運用は `go build` した実行ファイルを1回だけ起こす。
- プロジェクトは `cd apps/ios && xcodegen generate` で作る。`Ikesu.xcodeproj` は `.gitignore` に入れる。
- ビルド構成は `Debug`・`UITest`・`Release` の3つ。試験用の差し込み口が入るのは `UITest` だけ（9.4節）。
- Bundle ID の案は `com.kazuph.ikesu.mobile`。`project.yml` では `$(IKESU_BUNDLE_ID)` とし、`Local.xcconfig` で `IKESU_BUNDLE_ID` と `DEVELOPMENT_TEAM` を上書きできるようにする（12章）。`UITest` 構成だけは `$(IKESU_BUNDLE_ID).uitest`（別のアプリとして入り、保存する場所が分かれる。9.4節）。
- PC の登録には、登録のたびに作る UUID を付け、これを保存・下書き・置き場の鍵・送り先の固定に使う（Android と同じ。`Machines.kt:21-31, 60, 80`、`Pairing.kt:49-57`）。同じ PC かどうかの判定（重複の登録を断る・置き換える）は `(room, bridge)` の組で別に行う。登録し直すと UUID が変わるので、前の登録の下書き・送信待ち・置き場の中身は引き継がない（**置き換え後の一覧を先に保存し、保存できてから、消える前の登録に PC を消したときと同じ片付けをする**。保存できなければ何も変えない。7.6節「PC を消す・置き換える」）。判断待ちを指す ID は「登録の UUID + `~` + 判断待ちの id」で、最初の `~` で切る（`DecisionService.kt:68-82`。UUID に `~` は入らない）。
- 最低の iOS は **27.0**（依頼者が決めた。2026-12-27）。声の入力を SpeechAnalyzer・`installAudioTap`・`AnalyzerInputConverter`・型付きの中断の知らせなど 27.0 の API に作り替えた（V8）ため、この版にする。手元で試せるのは 27.0 だけなので、試していない古い版を対象に含めない。**27 だけの API を使うのは、アプリのターゲット（`App/Adapters` と、試験用の `App/TestHooks`）だけ**。`IkesuKit` には置かない（Mac の `swift test` で試すため）。
- `UIApplicationSupportsMultipleScenes` は false（窓は1つ。接続の組も1つ）。`UIRequiresFullScreen` は false（分割表示に入れる）。向きは全部。

### 4.1 並行処理

| 場所 | 方針 |
|---|---|
| `NoiseSession` | 値を持つだけの型。スレッドの保護は持たない。`RelayLink` の中だけで使う |
| `RelayLink` | `final class`（actor にしない。門の開け閉めと `send` の受け付けを、待ちを挟まない同期の処理にするため。中の状態は鍵つきで守る）。受信の Task が1つ、送信の Task が1つ。**seal と送信は送信の Task の中だけで行う**（Noise の番号が送る順に並ぶため）。外からは `send(_:)` が送信待ちの列に積むだけ。送信待ちの列は 256 通・合計 160,000,000 バイト（160 MB）まで、受信の流れは 256 件・合計の量（`JSONValue.estimatedMemory` のおおよその値）160,000,000 までで、超えたら接続を閉じる（ためない。**流れが空の時の1件は、量に関係なく積む**。件数だけだと、大きな文字列の通が並んだ時に、メモリに上限が無い）。`send` は「列に積めたか」を返す（積めなかった = 握手の前・閉じた後・門が閉じている間の大きな通・列がいっぱい）。届いたことの返事ではない。**1通が JSON の本体の上限（128 MiB。8.3節）を超える時も、積まずに false**（接続は閉じない。画像4枚だけなら最大で約 107 MB だが、コメントの長さに上限が無いので、超えることはある。回答は、送る前に `AnswerTracker.submit` が見て断る。7.0節の送信待ちの表） |
| 送信の門 | 接続ごとに「大きな通（JSON の本体が 60,000 バイト以上 = 分割が要るもの）を送ってよいか」の印を持つ。初めは閉じている。`operate_ok` で開け、鍵がかかる・切れるときに閉じる（7.6節 E5・②③の手順）。開け閉めするのは `ConnectionManager` だけ。門の開け閉めと `send` の受け付けは、待ちを挟まない同期の処理にする（E5 で門を開けた直後の送り直しが、必ず開いた門で判定される） |
| 終わりの知らせ | 受ける側は、接続ごとに1つの処理で「受信の流れを最後まで読む → 終わりの値を受け取って適用する」の順に行う（7.6節「受信と終わりの順」）。接続は、終わるとき、受信済みのメッセージを流れに出し終えてから流れを閉じる。`closed` は、受信の流れ（数に上限がある）とは**別の道**で伝える（接続ごとに1回だけ完了する `closed()` の待ち。受信の流れがいっぱいで新しい要素が捨てられても、終わりの知らせは失われない）。受信があふれたら、その場で接続を閉じ、終わりの種類を「受信のあふれ」にして `closed` を1回流す（**終わりの種類は、通を落としたのと同じ、待ちを挟まない1回の処理で決める**。後から決めると、その間に期限などが「ふつうの切断」で終わらせる。あふれたときは、届いたはずの `operate_expired` などを落としているかもしれないので、閲覧のみで残さない。7.6節 E21） |
| `RelayLink` を閉じる | `shutdown(final:deadline:)`（async）。(1) まだ暗号にしていない送信待ちを全部捨てる（**境目は、送信の Task が列から取り出して、終わりの印が立っていないのを確かめた時点**。確かめた後の1通は「暗号にし始めた物」で、終わりのメッセージより前に、正しい番号で出る）。(2) 分割の途中まで送った通があれば、その接続では何も足さずに閉じる（暗号にした片を飛ばして同じ接続を使い続けない）。(3) 途中の通が無ければ、終わりのメッセージ（`screen_close`・`operate_end`）を順に暗号にして送り、送信の完了を期限（既定 2秒）まで待つ。(4) 閉じる。送信の完了は相手が受け取ったことの保証ではないので、届かなくても安全な側（bridge は接続が切れれば画面と操作を閉じる）に倒れる |
| `RelayLink` をその場で閉じる | `close()`（同期）。**送信待ちを全部捨てて、その場で閉じる**（終わりのメッセージは送らない）。**`shutdown` を使うのは、裏へ回る時の1つだけ**（終わりのメッセージを送るため）。PC を消した・鍵を作り直した時は、送る物が無いので、`close()` |
| `RelayLink` から外へ | `AsyncStream<LinkEvent>`（`ready`・`message`）と、別の道の `closed`（下）。`closed` は必ず1回だけ |
| `ConnectionManager`・`DecisionStore`・`AnswerTracker`・`MediaFetcher`・`ScreenSession` | 全部 `@MainActor @Observable`。Android の「メインスレッドで扱う」と同じ |
| 画面の状態 | `IkesuFeatures` の `AppModel`（`@MainActor @Observable`）が上の全部を持つ。**画面は、状態を持つ型を直接読む**（`app.connections.sources`・`app.store.items`・`app.screen.menu` など）。`AppModel` に写しを作らない（写しは、元とずれる）。ほかのモデルが反応する必要がある所だけ、戻り値・出来事の知らせ（`ConnectionManager.onEvent`）・片付けの知らせを使う。`@Observable` が展開するコードがカバレッジの数字に入るかは未確認 |
| 画面を出し入れする値 | パネル・設定・覆い・詳細・ビューア・端末のメニュー・登録の段階・PC の並びは、**値を先に書き換えてから、変わった事を知らせる**（`@Observable` の素の形は、知らせが先）。SwiftUI は知らせを受けたその場で、たまっていた描き直しを片付ける事があり、知らせが先だと古い値で描いて、閉じた物が画面に残る（iPadOS 27 で実測）。書き方は `AppModel.ui`、確かめは `StoreThenNotifyTests` |
| OS との境界 | 画面で使うもの（UIKit を触るもの）は `@MainActor` の protocol。`SecretStoring`・`OperateKeyProviding`・`MachinePersisting`・`PreferencesStoring` は付けない。`OperateSigning` は `Sendable`（署名は MainActor の外で待つ） |
| 重い処理 | **MainActor の外で行うのは、ファイルの読み込み・画像の変換・サムネイル・ディスクの大きな読み書き**（`Task.detached` などで行い、結果だけ MainActor へ戻す）。**共有の写し（`exportCopy`）は、その場で作る**: 置き場と同じボリュームの中の複製（APFS の clone）なので、中身を読み書きしない（Mac と iOS 27.0 のシミュレータで、50 MiB が約 0.1 ms。実機は未確認）。**base64・JSON の書き出しと読み取り・片ごとの SHA-256 と書き足しは、その場で同期に行う**（受けた順と、「列に積めたか」の戻り値を守るため。Android も同じ）。 Mac で測った数（最適化あり）: base64 は 20 MB で 7 ms・20 MB×4枚で 27 ms、SHA-256 は 20 MB で 7 ms、`media_chunk` は bridge が 32 KB ずつ送るので1片 1 ms 未満。重いのは JSON の書き出し（4枚で 128 ms）と読み直し（149 ms）なので、**同じ回答を、書き出して読み直すことはしない**: 固めた回答は `JSONValue` のまま持ち、書き出しは `RelayLink.send` の中の1回だけ（7.0節の「回答」の行）。**iPhone の実機での時間は未確認**（9.5節で確かめる）。**回答の添付の確かめと変換は、`Attachment.prepare`（`@concurrent`）の中で、MainActor の外で行う**（7.0節「選ぶ画面の結果」の「添付の形式」） |
| 端末への書き込み | `TerminalView.feed` は MainActor で呼ぶ |

世代番号（Android の `generation`）は `ConnectionManager` が持つ。古い世代の `RelayLink` から来た出来事は捨てる。

受けたメッセージと状態の変化を、どのモデルへ・どの順で渡すかは、7.6節の「出来事ごとの手順」の表で決める（決まりの置き場はそこだけ）。偽の接続から出来事を入れ、`AppModel` の見える状態が変わるところまでを、表の1行ごとに試験で確かめる。

### 4.2 状態

```
AppModel (@MainActor, @Observable)
 ├─ machines: [Machine]                     MachinePersisting から
 ├─ connections: ConnectionManager
 │    └─ sources: [String: Source]          PC ごと。認証の状態・世代・beat・最後に切れた理由
 ├─ store: DecisionStore                    全 PC を合わせた判断待ちの一覧（表示用）
 ├─ answers: AnswerTracker                  下書き（見える）と、確定した回答の送信待ち（見えない。7.0節）
 ├─ media: MediaFetcher                     取りに行っている最中のメディア
 ├─ screen: ScreenSession                   今見ている PC、画面 ID、PC ごとの「開く応答待ち」、ペインの範囲
 └─ ui: パネルと設定の出し入れ・帯の文言・鍵の案内（開いている判断待ち・ビューア・登録の途中は、それぞれのモデルが持つ）
```

判断待ちの中身は `JSONValue`（JSON をそのまま持つ enum）で持ち、`Decision` という薄い包みから項目を読む。bridge が項目を足しても落ちない。「表示が同じか」は `notify` を除いた `JSONValue` の比較で決める（`DecisionPresentation.kt:128-133`）。

## 5. 端末表示: SwiftTerm と libghostty の比較

| 観点 | SwiftTerm 1.11.2 | libghostty（iOS） |
|---|---|---|
| 入手 | SwiftPM で版を固定できる | 配布物が無い。リポジトリの GhosttyKit は macOS arm64 だけ。Zig で自分でビルドする |
| ライセンス | MIT | MIT |
| iOS の表示部品 | `TerminalView`（UIKit）がある | 自分で作る |
| 日本語の幅 | 全角2、絵文字2（試した） | Android 版と同じ（libghostty） |
| OSC 7767 の横取り | 端末に渡す前に `NativeUiScanner` で切り出すので、部品の機能は要らない | 同じ |
| 画面の文字の読み出し | `Terminal.getCharData(col:row:)` でマスごとに取れる | Android 版は文字列から幅を数え直している |
| 自動応答の抑止 | 応答は delegate の `send` にだけ出る。送るかどうかはこちらが決める | Android 版と同じ |
| Kitty の画像 | 対応（問い合わせに `OK` を返すのを試した） | 対応 |
| 必要な追加の道具 | なし | Zig、iOS 用のビルド手順 |
| Mac アプリとの共通 | `apps/mac-client` は SwiftTerm 1.19.0 を使っている | `apps/mac-client` は GhosttyKit も使っている |

**SwiftTerm 1.11.2 に決める。**

- 1.19.0（Mac アプリと同じ版）にしない理由: 1.12.0 から Metal の描画が入り、`Shaders.metal` のコンパイルに Xcode の追加部品（Metal Toolchain）が要る。このマシンには入っておらず、ビルドが止まる。1.11.2 は Metal を含まない最後の版である。Metal Toolchain を入れてよいなら 1.19.0 にそろえられる（12章）。
- 1.11.2 では `BufferLine.isWrapped` が公開されていない。`TerminalPress` に渡す「折り返しの印」は全部 false にする。Android 版も、画面いっぱいに行がある（ikesu の画面はいつもそうである）ときは全部 false になるので、挙動は変わらない（`TerminalPress.kt:19-22`）。
- `apps/mac-client` の Swift（`SwiftTermSurface.swift`・`GhosttyRuntime.swift` など）は AppKit に結び付いていて、そのまま使える部品は無い。考え方（`send` を上書きして送る先を変える）だけを参考にする。

### 5.1 端末の包み方

- `TerminalView` の上に、同じ大きさの透明な `UIView`（`TerminalTouchView`）を重ね、指とポインタの操作は全部そこで受ける。`TerminalView` は `isUserInteractionEnabled = false` にする。SwiftTerm の自前の選択・リンク・マウス報告・キーボードは使わない（Android 版も `onInterceptTouchEvent` で全部受けている。`ScreenActivity.kt:1430`）。
- **端のぼかしを切る**: iOS 26 は、スクロールする部品（SwiftTerm の `TerminalView` も）が画面の端の帯に重なると、端に自動でぼかしを付ける。端の行の文字と絵が薄れて、外へにじむ（実測: 赤 255 が 163 になる）。端末を作る所で、4つの端（`topEdgeEffect`・`bottomEdgeEffect`・`leftEdgeEffect`・`rightEdgeEffect`）を隠す。
- こうすると `TerminalView` は利用者の入力を作らないので、`TerminalViewDelegate.send` に来るのは端末の自動応答だけになる。これを `TerminalReplyFilter` に通し、残ったものだけを `screen_reply` で送る。bridge が `screen_opened` に `terminal_reply: true` を付けたときだけ送る。
- `feed` の前に `TerminalInputFilter` を通す（5.2節）。順は「合図の切り出し（`NativeUiScanner`）→ 守り → 端末」。
- `clipboardCopy` は何もしない（OSC 52 でクリップボードを書かせない。守りでも OSC 52 を捨てる）。`requestOpenLink`・`bell` も何もしない。
- セルの大きさは `cellSizeInPixels(source:)` を `contentScaleFactor` で割って出す。押した場所のマスは Android と同じ式（`ScreenActivity.kt:1439-1446`）で出す。
- cols と rows は、包みの配置の計算（広さ ÷ セルの大きさ）から求め、20〜300・10〜200 に丸める（SwiftTerm の `sizeChanged(source:newCols:newRows:)` からは取らない。フォントを入れただけでも・後から遅れても来るため）。**端末の表示部品そのものの大きさも、300 列・200 行ぶんまでに抑える**（部品の枠を「セルの大きさ × 丸めた列・行」にして左上に置き、残りは余白にする）。送る数だけを丸めて部品がそれより広いと、押した場所のマスが PC とずれるため。余白を押しても何も送らない。
- セルの大きさ（ピクセル）だけが変わって列・行が同じとき、`sizeChanged` は来ない（SwiftTerm は列・行の変化で知らせる。`AppleTerminalView.swift:141-155`）。包みの側で、配置のたびにセルの大きさを前の値と比べ、変わっていたら `CSI 6;高さ;幅 t` を許した応答として送る（`ScreenActivity.kt:1315-1331`）。
- **縦が 10 行に足りないだけでは、「小さすぎる」にしない**（キーボードが出た横向きの iPhone では、端末が約1行ぶんしか残らない。Android は行を 10〜200 に丸めて送るので、そのまま打てる。`ScreenActivity.kt:1297-1298, 1315-1316`）。端末の部品を **10 行の高さのまま、いつもと同じ左上**に置く（下がはみ出して隠れる。Android と同じで、押した場所の計算も同じになる。下ぞろえにはしない: 横向きの iPhone で測ると、見える下の約2行は ikesu の枠と操作の帯で、打った行ではなかった）。PC へ送る行は 10。
- **「小さすぎる」は2つだけ**: 20 列に足りない（細い窓）・1 行も入らない。このときは、端末を出さずに「表示するには画面が小さすぎます」を出し、大きさも入力も送らない。包みは「表示できる・できない」を、**最初の配置で必ず1回**、その後は変わるたびに、モデルへ知らせる（7.6節 E24）。できない間は、外付けキーボード・押し続け・慣性を含めて何も送らない。広さが戻ったら、列・行が前と同じでも今の大きさを送る。
- SwiftTerm の `TerminalView` は、操作を受けない設定にしても「第一応答者になれる」と答える（`iOSTerminalView.swift:1222-1228`）。包みは、これを false に変えた派生クラスを使う（派生できなければ、試験で「実際に第一応答者になっていない」ことを確かめる）。
- 「消す」は `TerminalView` を作り直す（Android の `attachFreshSession` と同じ。前の PC の画面を残さない）。**作り直しは同期に行う**: `reset()` が戻った時点で、次の `feed` を受けられる新しい端末がある（UIKit の入れ物の中でその場で差し替える。SwiftUI の次の描画を待つ作りにしない）。7.6節の `screen_opened` の手順は、`onReset` の直後に、取っておいた `screen_data` を流す。

### 5.2 端末に渡すバイト列の守り（許可の表）

**この節が、端末に通す列の決まりの唯一の置き場である。**試験は、この節の表を参照する（書き写さない）。

**何が届くか（根拠）**

PC のペインの中のプログラムが出したバイト列は、そのままスマホへは来ない。PC の ikesu が自前の端末エンジンで解釈し、描き直したものが来る。根拠は2つ。

1. 実測（`probe/screen_probe.py` で、隔離した ikesu のペインに Sixel・DCS・DECRQSS・OSC 7767・Kitty のファイル参照・OSC 1337 を出し、PTY の出力を調べた）: `ESC P`（DCS）・APC・OSC 1337・ペインが出した OSC 7767 は1つも出なかった。全体は正しい UTF-8 で、C1 の文字は 0。**ペインが出した OSC 52 は通った**（1件）。
2. `internal/render` と `internal/tui` が書き出す列の洗い出し（親）。出すのは次のものだけ。

| 種類 | ikesu が出すもの |
|---|---|
| CSI | カーソルの位置（`H`）、消去（`2J`）、SGR（`m`）、`?25`・`?1000`・`?1002`・`?1003`・`?1004`・`?1006`・`?1016`・`?1049`・`?2004`・`?2026`・`?2031` の `h`／`l`、`?1016$p`、`14t`・`16t`、`5n`、`?996n`、`>…u`・`<1u`、`>4;…m` |
| OSC | 0（題名）、8（リンク）、`11;?`（背景色の問い合わせ）、52、7767 |
| Kitty の画像 | `a=t,t=d` と続きの片、`a=p`（`U=1` の形、`C=1` の形。`x,y,w,h` と `X,Y` と負の `z` を含む）、`a=d,d=I` と `d=i` |

言えるのはここまでである。「この範囲で、ペインの出力に入れた列は届かなかった」のであって、どんな入力でも届かないと証明したわけではない。bridge や PC の ikesu が乗っ取られた・壊れたときは、何でも届く。だから守りを入れる。

**描き直しても、文字そのものは残る**。1マスに結合文字を何万個も重ねた文字は、ペインで `cat` しただけで、そのまま届く（`internal/render` は、1マスの字の長さに上限を持たない）。Kitty の画像も、`[experimental] kitty_graphics = true` なら、ペインのプログラムが置いた物が届く。だから、**文字と画像の表示の量も、守りで決める**。

**SwiftTerm 1.11.2 の弱い所（確かめたこと）**

1.11.2 は 2026-02-20 の版で、1.19.0（2026-08-18）までに 221 件の変更がある。エンジンに直接食べさせると、`ESC P q #0;2;0;0;0#0~~@@vv@@~~ ESC \` で落ち（`Index out of range`）、`ESC P q #0!999999999~ ESC \` は25秒たっても返らない。どちらも 1.16.0 で直っている（`58915b1`、`d327a2b`）。SwiftTerm には、ikesu が使わない読み込み方もある（Kitty 画像のファイル・一時ファイル・共有メモリからの読み込み、OSC 1337 の画像。`KittyGraphics.swift:626-641, 738-769`、`Terminal.swift:1774-1795`）。画像のデータは複数の APC にまたがって1つの置き場に連結され（`KittyGraphics.swift:138, 145-171`）、同じキーが2回あると後の値が勝ち（同 `189-200`）、PNG の大きさは画像のデータから読む（同 `644-654, 708-735`）。OSC・APC の中にも、解析を打ち切るバイトがある（`EscapeSequenceParser.swift:196-206, 781-805`）。

ふつうの列や文字でも、量が多いと固まる・メモリを使い切る。(1) 幅の無い文字が1つ来るたびに、前の字とつないだ新しい字を、消さない2つの表に足す（`Terminal.swift:1185-1262, 1279-1297`）。1マスに n 個重ねると、時間もメモリも n の2乗で増える。(2) `L`・`M`・`S`・`T` は、履歴の行を、引数の数だけくり返し動かす（同 `2310-2355`）。(3) 画像の表示は、1回ごとに行の数だけ絵を作り、番号が違えば同じ場所にも重なって残る（`AppleTerminalView.swift:1737-1880`）。

**守りの原則**（`IkesuCore.TerminalInputFilter`）

1. 通すものを決め、ほかは全部捨てる。
2. 制御の列は終わりまで自分でためて判定し、**通すと決めた列だけを、丸ごと端末へ渡す**。判定が済むまで端末に1バイトも出さない。端末には、いつも完結した列だけが届く（端末の解析の途中の状態に頼らない）。
3. 通す順は「合図の切り出し（`NativeUiScanner`。OSC 7767 はここで取る）→ この守り → 端末」。

**表1: 列の種類ごとの扱い**

| 入力 | 扱い | 上限 |
|---|---|---|
| ふつうの文字（UTF-8） | 通す。呼び出しの切れ目で途中になった文字は、続きが来るまで持つ。不正なバイト・途中で終わった文字は U+FFFD にする（途中で終わった1つの文字につき、U+FFFD は1つ） | 幅の無い文字と、つながる絵文字は、下の「1マスに重なる文字」 |
| C0 の制御文字 | BEL・BS・HT・LF・VT・FF・CR・SO・SI は通す。ほかの C0 と DEL は捨てる | — |
| C1（復号した文字が U+0080〜U+009F） | 捨てる | — |
| CSI（`ESC [`） | 表2 に当たるものだけ通す。**途中に C0・`ESC`・UTF-8 の文字（0x80 以上）が来たら、その CSI を捨て、その字から読み直す** | 全体 512 バイト、引数 64 個（`:` で分けた下位も、1個ずつ数える）。数は**値で** 0〜65,535（5桁でも 65,536 以上は捨てる。頭の 0 を含めて 5桁まで） |
| OSC（`ESC ]` … BEL または `ESC \`） | `11;?`（背景色の問い合わせ）だけ通す。ほか（8・52・1337 など）は捨てる。**題名（`0`）も捨てる**: アプリは題名を使わず、文字を持つ列は、端末が途中で打ち切ると、残りが画面の字や命令になる（下の「小分け」の、文字の途中で切った時）。**CAN・SUB では打ち切らない**（本文の C0 として扱う） | 全体 4,096 バイト（終わりの印を入れて数える） |
| Kitty の画像（`ESC _ G` … `ESC \`） | 表3 の形だけ通す。**BEL で終わった列は捨て、その BEL を列の終わりと見る**（後ろを捨て続けない） | 表3 |
| ほかの APC、DCS（`ESC P`）、SOS（`ESC X`）、PM（`ESC ^`） | 終わりの印（`ESC \`・BEL）まで捨てる。中身はためない。CAN・SUB でも打ち切る | — |
| ほかの ESC の列 | `ESC 7`・`ESC 8`・`ESC =`・`ESC >`・`ESC M`・`ESC D`・`ESC E`・`ESC H`・`ESC ( B`・`ESC ( 0`・`ESC ) B`・`ESC ) 0` だけ通す（実測には出ていないが、ふつうの端末の列で、ikesu の版が上がっても壊れないように通す）。ほか（`ESC c` の初期化を含む）は捨てる | 3 バイト |

**1マスに重なる文字**（`TerminalCellGuard`）: 「幅の無い文字」は、新しいマスを取らず、前の字に足される文字（一般カテゴリが Mn・Mc・Me・Cf（U+00AD を除く）・Zl・Zp の物、肌の色、異体字セレクタ、ハングルの中声・終声）。

1. 幅の無い文字を通すのは、**新しいマスに書いた字のすぐ後だけ**（間に列も制御文字も無いとき）。SwiftTerm は「最後に書いたマス」を位置で覚えているので、間に行の削除や画面の入れ替えがあると、別の字に足し続けてしまう。
2. 1マスは、元の字を入れて **16 文字**まで。超えた分は捨てる（家族の絵文字は 7〜10、旗は 7）。**国旗の文字（U+1F1E6〜1F1FF）には、何も重ねない**: SwiftTerm は、2つ続いた国旗の文字を1マスにまとめ、しかも前のマスを位置で見る（間に列があってもまとめる。`Terminal.swift:1201-1207`）ので、重ねると、数えた字と端末の表に入る字が変わる。
3. ZWJ（U+200D）は持っておき、次の字と1つの字になるときだけ、その字と一緒に渡す。ならなければ捨てる（ZWJ で終わったマスを残すと、後から来た絵文字が離れたマスにつながる）。
4. SwiftTerm の字の表に入る種類（1文字で UTF-16 が2つ以上になる字）は、端末を作り直すまでに **100,000 種類**まで。超えたら、新しい種類の重なる文字は捨て、BMP の外の字は U+FFFD にする（もう入っている字は、その後も出る）。国旗は、2文字の組み合わせも別の種類として入るので、この上限の外で最大 676 種類増える。

どの文字が新しいマスを取るかは、SwiftTerm の判定と合っていないと、上限が効かない。`TerminalWorkLimitScreenTests` が、全部の文字を本物の端末に出して突き合わせる（SwiftTerm の版を上げるときに見る物）。

上限を超えた列・形に合わない列は、**丸ごと**捨てる（頭だけ出して残りを捨てることはしない）。文字列の中で `ESC` の次が `\` でないときは、文字列をそこで打ち切って捨て、その `ESC` から新しい列として読み直す。終わりの無い文字列は、終わりの印か `reset()` が来るまで後ろを捨て続ける（ためる量は増えない）。

**カーソルの位置を戻す列**（`ESC 8`・`?1049l`）を通した後には、`ESC [ ? 7 h`（行の端で折り返す）を1つ足す。SwiftTerm は、保存していなくても折り返しの設定まで戻し、その初めの値が「折り返さない」（`Buffer.swift:147`、`Terminal.swift:2462-2474`）。折り返さない端末は、右の端に入らない幅 2 の字を書かずに捨て、後の幅の無い文字を前のマスに足し続けるので、1マスの上限が効かなくなる（実測: 19 KB で1マスに 8,836 文字）。

**小分け**（`TerminalHostView.feed`）: 守りを通った列は、端末へ 64 バイトずつ（文字の途中では切らず、その文字の終わりまで）食べさせ、**続けて 10 ミリ秒を超えたら、残りは、使った時間と同じだけ（4〜100 ミリ秒）画面の操作に番を回してから、届いた順に続ける**。上の表の上限は、1つの列の重さと、置いている量を決めるだけで、上限の中の列を続けて送られると、1通（本物の bridge は 40 KB まで。`screen.go:26`）で数秒〜数十秒かかる（同じ番号の画像の置き換え・大きい PNG を小さく置く・行数いっぱいのスクロール・画面の消去。実測）。どの列がどれだけ重いかを数え切れないので、時間で切る。使った時間は、主スレッドの手が空く（run loop が待ちに入る）まで、`feed` をまたいで、間のほかの仕事（届いた通の解析など）も入れて数える（短くて重い出力を続けて渡されても、主スレッドを使い続けない）。**文字の途中で切ると、SwiftTerm は、渡された束の先頭の 0x80〜0x9F を制御文字として読み、読んでいる途中の列を打ち切る**（`EscapeSequenceParser.swift:170-179`）。軽い列は、`feed` から戻った時に全部出ている（ふつうの文字は、59万バイトで約 19 ミリ秒）。

- **溜まる量の上限は 64 MB**（画像1枚の上限と同じ）。受信の流れからは取り出した後なので、受信の側の上限は効かない。超えたら、途中だけを捨てて続けることはしない（後の列の意味が変わる）: 溜まった物を全部捨て、`ScreenSession` が画面を閉じて（`screen_close`）、「利用者が押すまで自動で開かない」印を立ててから、端末と解析の途中を作り直し、帯を出す（6.7節）。自動で開き直すと、また同じ量が届く。
- 端末を作り直す・外す時は、残りを捨てる（前の画面の中身を、新しい画面に出さない）。
- **出していない物が残っている間は、長押しで画面の文字を読まない**（ペインの範囲の合図は先に届いて新しくなっているので、別のペインの文字やリンクを出してしまう）。文字を使わない項目（クリック・貼り付けなど）は出す。
- 設定の文字の大きさは、設定を閉じた時に端末へ当てる。`ScreenView` の設定のシートの `onDismiss` から `TerminalInteractionModel.applySavedTextSize()` を1か所だけで呼ぶ。閉じ方は2つ（アプリが閉じる・利用者が引き下げる）で、どちらも同じ。設定を出している間は、当てた大きさのまま（その間に端末を付け直しても、保存の値は当てない）。試験は `SettingsFontSheetTests`。
- 文字の大きさは、出していない物が残っている間は替えず、出し終えてから替える（守りは、元の大きさのまま置く画像のマスの数を、受けた時の文字の大きさで数えている）。替えたら、その場で列・行も決め直して知らせる（次に受ける物を、古い列・行で数えない）。端末を作り直した時も同じ。**作り直しの中で大きさが知らされることがある**ので、`ScreenSession` は、画面の番号・「自動で開かない」印を決めてから作り直す（後だと、画面をもう1つ開く。順は 7.6節の `screen_opened` の行）。
- **区切らない所**: `screen_opened` より先に届いた `screen_data`（合計 2 MB まで。7.6節）は、開いた時に、合図の切り出しと守りを続けて通す（端末へ渡す所は、上のとおり区切る）。大きさと預かったファイルを送る順（7.6節）が、全部を通し終えていることに頼るため。2 MB を通す時間は、1,024 バイト以上ずつなら最長で約 0.2 秒、1バイトずつでも 0.4 秒（Mac、最適化あり。実測）で、画面を開く時の1回だけ。**開いた後の1通も、2 MB を超えたら通さず、溢れた時と同じに画面を閉じる**（どちらも、base64 の長さだけで超えると分かる物は、復号もしない。通信の1通の上限は 128 MB なので、まとめて送られると、守りだけで何秒も止まる）。
- 試験は、主スレッドが続けて使う時間を、続きの分も含めて見る（試験の列では、最長で約 50 ミリ秒 = 列1つの重さ。圧縮した文字を 61 KB 持つ PNG は、表示1回で約 90 ミリ秒）。

**表2: 通す CSI**（頭の印・引数・中間・終わりの文字の組で決める。表に無い組は捨てる）

| 頭の印 | 中間 | 終わりの文字 | 意味 | 根拠 |
|---|---|---|---|---|
| なし | なし | `A B C D E F G H f d` | カーソルの移動・位置 | ikesu が出す（`H`）。ほかは、ikesu の版が上がっても壊れないように通す |
| なし | なし | `J K` | 画面・行の消去 | ikesu が出す（`2J`）。同上 |
| なし | なし | `L M S T` | 行の挿入・削除、スクロール。**引数は、今の端末の行数まで**（超えたら捨てる） | 同上（今は出していない） |
| なし | なし | `@ P X` | 文字の挿入・削除・消去。**引数は、今の端末の列数まで**（超えたら捨てる） | 同上（今は出していない） |
| なし | なし | `r` | スクロールの範囲 | 同上（今は出していない） |
| なし | なし | `m` | SGR（`:` で分けた形を含む） | ikesu が出す |
| `?` | なし | `h l` | 引数が `25 1000 1002 1003 1004 1006 1016 1049 2004 2026 2031` のどれかだけ（複数可） | ikesu が出す |
| `?` | `$` | `p` | 引数が `1016` | ikesu が出す |
| なし | なし | `t` | 引数が `14` または `16` | ikesu が出す |
| なし | なし | `n` | 引数が `5` | ikesu が出す |
| `?` | なし | `n` | 引数が `996` | ikesu が出す |
| `>` | なし | `u` | 数の引数（1つ以上。引数の無い形は捨てる） | ikesu が出す |
| `<` | なし | `u` | 引数が `1` | ikesu が出す |
| `>` | なし | `m` | 最初の引数が `4` | ikesu が出す |

引数を `:` で分けた形は、頭の印の無い `m` だけに許す（ほかの行に付いていたら捨てる）。`b`（直前の文字のくり返し）は通さない（ikesu は出さず、大きな数でメモリを使わせられる）。

**表3: 通す Kitty の画像**（キーの重複があれば捨てる。値は数字 10桁までか英字1文字。`z` だけ頭に `-` を許す。**`f=100` に付いた `s`・`v` も、数字かどうかは見る**: SwiftTerm は APC の中の 0x18・0x1A・0x9C で列を終えるので、値にそれを入れて通すと、残りが生のまま端末へ流れる（`EscapeSequenceParser.swift:203-206`）。データの `=` は、最後の片の末尾に2つまでで、どの片も長さは4の倍数。**`;` の無い列は、データが空の列と同じに扱う。データを持てるのは「転送の始め」と「続きの片」だけ**で、表示・削除にデータが付いていたら、捨てる形。ikesu は、必ず `;` の後を空で出す）

| 形 | 必ず要るキー | 付けてよいキー | 条件 |
|---|---|---|---|
| 転送の始め | `a=t`、`t=d`、`f`、`i`、`m` | `s`、`v`、`q` | `m` は 0 か 1。`f` は 24・32・100。`f` が 24・32 なら `s` と `v` が要り、どちらも 1 以上で、`s ≤ 16,000,000 ÷ v`（掛け算をしない）。`f=100`（PNG）なら、最初の片のデータを復号した頭に PNG の印と IHDR があり、そこに書かれた幅と高さが同じ条件を満たすこと（最初の片が IHDR に足りなければ捨てる）。**PNG は中身も見る**（下の決まり）。データは base64 の文字だけ、4,096 バイトまで |
| 続きの片 | `m` | なし | `m` は 0 か 1。**転送の途中のときだけ**。データは base64 の文字だけ、4,096 バイトまで |
| 表示 | `a=p`、`i`、`p`、**`c`、`r`** | `z C U x y w h X Y q` | 転送の途中でないこと。**`c`（列）と `r`（行）は両方とも要る**（片方でも無ければ捨てる。ikesu はいつも両方を出す。`internal/render/graphics.go:126, 143`、`koi_encode.go:184`）。**両方 0 は、元の大きさのまま置く形**（鯉の絵。`koi_encode.go:177-184`）で、`U` の無い時だけ通す。守りが、転送の時に覚えた画素の幅・高さ（切り抜きの `w`・`h` があれば、小さい方）を、端末の1マスの大きさ（点。端数は切り捨て）で割って切り上げ、`c`・`r` の代わりに使う（SwiftTerm は、さらに画面の倍率で割る。`AppleTerminalView.swift:1749, 1811-1812`。倍率は、窓に付いているかなどで変わる（`iOSTerminalView.swift:1059-1061`）が、1 以上なので、割らなければ少なく数えることは無い。鯉の絵は1匹が最大 10×5 マス（`internal/render/koi_residents.go:13`）なので、多めに数えても上限に届かない。送り直した画像は、幅も高さも大きい方。画像かマスの大きさが分からなければ捨てる）。片方だけ 0 は捨てる。それぞれ 1 以上で、**今の端末の列数・行数の4倍まで、かつ 1,000 まで**（端末そのものの大きさ。狭すぎて PC に知らせない間（E24）も、届いた物は端末に出るので、PC に知らせた大きさは使わない）。`c × r` は 100,000 まで（画像の元の画素数とは別に、表示のときの処理の量を決めるため。`AppleTerminalView.swift:1746-1752, 1795-1812, 1834-1854`）。**置いている表示の合計は、下の決まり**。`U` は 1 だけ。`p` は下の決まり |
| 画像ごと消す | `a=d`、`d=I`、`i` | `q` | 転送の途中でないこと（`p` は付けられない） |
| 配置を消す | `a=d`、`d=i`、`i`、`p` | `q` | 転送の途中でないこと |

- **PNG の中身**（`PNGChunkScan`）: 端末は、転送と表示のたびに PNG の中身を全部読むので、届いた長さの割に重い物がある。片が届くたびに塊を IEND まで順に読み（後ろは、端末も読まない）、次のどれかなら通さない（最初の片なら捨て、続きの片なら異常）。画素でない塊を種類ごとに見分けず、合計で縛るのは、重い形を数え切れないため。
  - 画素でない塊（IDAT 以外の全部）の長さと、全部の塊の頭（1つ 12 バイト）の合計が 1 MB を超える。項目の多い EXIF 31 MB で 4 秒、1文字の tEXt 300 万個で 2 秒かかる（実測）。
  - その中の、zTXt・iCCP・iTXt の合計が 64 KB を超える。よく縮む文字を詰めた zTXt 7.7 MB で 7 秒、61 KB で 0.09 秒（実測）。
  - 圧縮した iTXt がある（長さを問わない）。XMP は、ほどいて XML として読まれ、15 KB で 1.7 秒、62 KB で 8.8 秒（実測）。
  - 画素のデータ（IDAT）をほどいた長さが、IHDR の大きさ・色の形・段に分けた形（Adam7）から決まる長さと、ちょうど同じでない・壊れている・終わった後に続きがある・IHDR が2つある。圧縮すると千分の1になるので、47 MB で 45 GB にほどける（表示1回で 11 秒。実測）。守りでは、ほどいて長さだけを数え、超えた所で止める。
  - 画素のデータの圧縮の区切り（deflate のブロック）が、1,024 個 + ほどいた長さ 1 KB ごとに1個、を超える。中身の無いブロックを並べると、ほどいた長さが正しいまま重くなる（46 MB・400 万個で、表示1回が 2.2 秒。実測）。ふつうの圧縮は、1個に 16 KB より多く入れる（zlib・Go で書いた物と、macOS に入っている物など、約 1,000 枚で、最大でも上限の 5%。実測）。正しい画像でも、zlib の一番小さいメモリの設定（`memLevel 1`。1個 127 バイト）や、短い間隔で区切る書き方（1行ごとの `Z_SYNC_FLUSH` など）で書いた物は、当たることがある（その画像は出ない）。
  - 最後の片で IEND の終わりまで来ない・IEND に中身がある（端末は、読めない画像を断り、同じ番号の前の画像を持ち続ける）。
  - ikesu が送る PNG は、Go の `image/png` で読めた物だけ（`internal/kitty/store.go`）で、これも画素のデータの長さと IEND を同じように確かめる。
- 画像の番号 `i` は 1 以上 4,294,967,295 以下。配置の番号 `p` は、**表示で `U=1`（文字のマスに置く仮想の配置）が付いているときだけ 0 以上**、それ以外（ふつうの表示と、「配置を消す」）は 1 以上で、どちらも 4,294,967,295 以下。どの数も頭に余分な 0 を付けない（`0` そのものは、許される所でだけ通る）。ikesu は、配置の番号を持たない仮想の配置に `p=0` を出す（`internal/render/graphics.go:126, 206-214`、`internal/kitty/store.go:324-335`）。
- **置いている表示の合計**: 表示を、画像の番号と配置の番号の組ごとに覚え、`c × r` の合計を**今の画面の 8 枚分**（列数 × 行数 × 8）まで、数を 10,000 個までにする。超える表示は捨てる。同じ組の表示は置き換え（SwiftTerm も、前の絵を消して置く。`KittyGraphics.swift:1129-1131, 1416-1427`）で、小さくなる置き換えは、画面が狭くなって合計が上限を超えている間も通す。**小さくなる置き換えの前には、`ESC _ G a=d,d=i,i=<画像>,p=<配置>,q=2; ESC \` を1つ足して、前の表示を消す**: SwiftTerm は、切り抜きの範囲や PNG の中身が悪いと、前の表示を消さずに戻る（`KittyGraphics.swift:1061-1094`）ので、消さないと、大きな絵を残したまま小さい方で数えることになる。仮想の配置（`U=1`）は、それだけでは絵を作らないので、面積は 0 と数える（数には入れる）。**番号の無い仮想の配置（`p=0`）は、1回ごとに1つと数える**（SwiftTerm は、毎回新しい番号で覚えて置き換えない。`KittyGraphics.swift:1014, 1201-1209`）。引くのは、「配置を消す」「画像ごと消す」と、下の「異常のとき」。`p` の無い表示は、置き換わらずに増え続けるので通さない（ikesu は、いつも `p` を付ける。`internal/render/graphics.go:126, 143`、`internal/render/koi_encode.go:184`）。
- 転送は同時に1つ。途中に、続きの片でない Kitty の列（別の転送の始め・表示・削除・捨てる形）が来たら、**異常**として扱う。
- 合計: 1つの画像 64 MB（base64 の長さ）、同時に持つ画像の合計 128 MB・10,000 個（中身が空の画像は、個数だけが増えて合計に出ないので、置いた画像として通さない）。`f` が 24・32 のとき、受けたデータを復号した長さが `s×v×3`（24）・`s×v×4`（32）を超えたら異常。**最後の片まで来たら、ちょうど同じ長さであること**（足りなければ異常。1片だけの転送なら捨てる。SwiftTerm は、合わない画像を断り、同じ番号の前の画像を持ち続ける。`KittyGraphics.swift:663-666, 681-684`）。上限を超えても異常。
- **異常のとき**: 端末に `ESC _ G a=d,d=I,i=<その番号>,q=2; ESC \` を1つ渡す。SwiftTerm は、転送の途中に削除が来ると、ためた分を捨てる（`KittyGraphics.swift:154-170`）。`m=0` の片は渡さない（途中までのデータを、完成した画像として処理してしまう）。その画像の残りの片は捨てる。異常を起こした列そのものも捨てる。
- 合計から引くのは、「画像ごと消す」を通したときと、**上の「異常のとき」に `d=I` を端末に渡したとき**（その番号の、それまでに数えた分。前に送り終えた同じ番号の画像があれば、それも）だけ（「配置を消す」では、画像は端末に残る）。同じ番号の画像を送り直して最後の片まで届いたときは、**前の画像と新しい画像の、大きい方で数える**（SwiftTerm は置き換える（`KittyGraphics.swift:1733-1739`）が、中身の壊れた PNG は断って前の画像を持ち続け、どちらが残ったかは守りから分からない）。
- 転送の始めの片そのものが上限を超えたときは、端末にまだ何も渡していないので、捨てるだけにする（`d=I` を出さない。残りの片は「転送の途中でない続きの片」として捨てる）。
- **分かっている制約**（11.1節の 1）: SwiftTerm の `d=I` は、番号に関係なく「今どこにも置かれていない画像」を全部消す（`KittyGraphics.swift:368-379, 425-426, 1722-1728, 1822-1842`）。ikesu は、メニューなどに隠れた画像を、置かないまま残すことがある（`internal/render/graphics_overlay.go:99, 116`）。その間に別の画像が消されると、隠れていた画像も端末から消え、メニューを閉じても絵が出ない。守りで列を書き換えて直すことはしない。
- 本物の ikesu の出力が、表示の上限（`c`・`r`）を超えないことは、本物の出力を通す試験（下）で確かめる。

OSC 52 と OSC 8 はこの守りで捨てる。端末の `clipboardCopy` と `requestOpenLink` も何もしない（2重）。リンクは、長押しのメニューが画面の文字から見つける（3.3節 C8・C9）ので、OSC 8 が無くても使える。

**試験**（どれも、決まりはこの節の表から取る）

| 試験 | 置き場 | 確かめること |
|---|---|---|
| 量の上限 | `swift test`（`TerminalWorkLimitTests`）と `AppTests`（`TerminalWorkLimitScreenTests`） | 「1マスに重なる文字」の4つの決まり、`L M S T @ P X` の引数、置いている表示の合計の、境目・置き換え・消した後・異常の後。本物の端末に食べさせて、でたらめな編集を混ぜてもどのマスも上限を超えない・1秒以内に返る・後の `ok` が出る |
| 守りそのもの | `swift test` | 表1〜3 の各行の「通す」「捨てる」（表示で `c`・`r` の片方・両方が無いもの、仮想の配置の `p=0`、ふつうの表示の `p=0` を含む）。日本語をどのバイト位置で切っても壊れない。境目（65,535 と 65,536、4,096 と 4,097 バイト、画素の上限ちょうどと 1 超え）。キーの重複。転送の途中の割り込み。でたらめなバイト列で、出力が正しい UTF-8・C1 なし・どの列も表の「通す」形で完結 |
| 終わりの無い列 | 同上 | 終わりの無い DCS・OSC・APC の後に 10 MB 流しても、出力が空で、ためる量が増えない。**その後に終わりの印か `reset()` を与えてから**流した `ok` が出る |
| 合図の切り出しと合わせて | `swift test`（`NativeUiScanner` の試験） | 合図（OSC 7767）は `signals` に出て、画面の側に残らない。合図の途中で切っても同じ |
| **本物の ikesu の出力をそのまま通す** | `swift test`（材料は `e2e/` の道具で録った出力） | `screen_probe.py` と同じやり方で採った本物の出力（日本語・色・画像・リンクを含む）を、合図の切り出し → 守り の順に通す。捨てる列（OSC 8・52・7767 と、カーソルの形 `CSI … SP q`）を材料から除いたものと、出力が**1バイトも違わない**。**カーソルの形は、引数がいくつでも捨てる**（通すと、点滅に戻り、XCUITest が押すたびに待つ。守りは「通すか捨てるか」だけで、書き換えない。本物の ikesu は、既定の設定では、この列を送らない。測って確かめた） |
| 端末と合わせて | `AppTests` | 落ちた列・止まった列・ファイル参照の Kitty・OSC 1337・OSC 52・大きな引数を、守りを通してから端末に食べさせ、落ちない・決めた時間で返る・後に流した `ok` が画面のマスに出る。画像は、小さくした上限で「上限を超えたら残りが捨てられ、消す列が出て、次の正しい画像が守りを通り、端末が応答し続ける」ことを見る（メモリの量の測定は参考で、合否にしない）。**次の画像が実際に画面に出たこと**は、端末の部品を画像に描いて、置いたマスの画素の色で確かめる（描いて確かめられるかは未確認。できなければ、保証するのは「守りを通ることと、端末が応答し続けること」までとし、絵が出ることは実機の確認項目にする）。上の「分かっている制約」は、「置いていない画像が、別の画像の削除で消えても、落ちない・端末が応答し続ける・同じ番号で送り直した画像は出る」ことを見る。`feed` は MainActor で同期に動くので、返らない場合に備えて試験の外側の期限でも止める |

版を上げるときは、同じ試験を流してから上げる。版は 1.11.2 のままにする（12章 A3）。

## 6. iPhone と iPad の画面

### 6.1 全体

最初の画面は PC の画面（端末）。Android と同じく、判断待ちと設定はその上に出す。登録の入口は2つ: PC が0台の時の「QR を読み取る」（6.7節の行 1）と、PC の一覧の「PC を追加」の「QR で PC を追加」。どちらも `PairingModel` の読み取りを始め、QR の面は「PC を追加」のページの中に出る。

```
NavigationStack
 └─ ScreenView                       端末、上の帯、切れたときの帯、追加のキー、入力欄
      上の帯（自分の1行）            ≡ / PC 名（ボタン）/ スペース名 / ベル（件数）。NavigationStack の帯は隠す
      HStack の右 / .sheet          DecisionsPanel（一覧 → 詳細。広い幅では右に並べ、狭い幅ではシート）
      .sheet                         SettingsView、短いシート（1つ。中身は下の「ただ1つ」の段落。PC の一覧は、その中で「PC を追加」→「接続情報で追加」へ進む）
      .alert                         「外す」の確認（PC の一覧のシートの中）、鍵を作り直す確認（設定の中）
      .fullScreenCover               画像・動画・HTML のビューア（下の「置き場所」の3か所に同じ修飾を付ける）。QR の読み取りは、「PC を追加」のページの中身を入れ替えて出す
```

**`App/` の見た目の決まり**（検査が見る。`AppSourceRulesTests`。決まりの一覧は `RULES.md`）: `.toolbar { }` は `Views/Settings/`・短いシートの中身（PC の一覧・ikesu のメニュー）と `Views/Viewers/ViewerHost.swift` の2つだけに書く（ほかの帯は項目を置かない。理由は下の「同じ理由で」）。`isPresented:` に渡す値は `.presented(` で始める（下の「標準の部品の『閉じた』の受け方は1つ」）。開いているかを読めない部品（`Menu`・`.contextMenu`・`Picker`・`.pickerStyle(.menu)`）は使わない。`safeAreaBar`・`scrollEdgeEffect*` は使わない。

**重ねて出すものの置き場所**: 画面に名前を付けて測った結果（iPhone 18 Pro と iPad Pro 13-inch、iOS 27.0 のシミュレータ。各3回とも同じ）は次のとおり。

| したこと | 起きたこと |
|---|---|
| パネルのシートが出ている間に、その下の画面（`RootView`）からビューアを出す | ビューアは出る。ただし**パネルと入れ替わる**（パネルの印が false に戻り、ビューアを閉じてもパネルは戻らない） |
| パネルのシートが出ている間に、その下の画面から設定を出す | 同じく、パネルと入れ替わって設定が出る。設定を閉じてもパネルは戻らない |
| パネルの中身からビューアを出す | パネルの上に重なる。閉じるとパネルが残る |
| 設定の中身からビューアを出す | 設定の上に重なる |
| パネルを閉じる印と、設定を開く印を、同時に変える | 設定が出る |
| 短いシートを閉じる印と、親のビューアの印を、同時に変える | ビューアが出る |
| パネルの上にビューアを出したまま、幅が広がって置き場所を親へ同時に替える | 親のビューアが出る（続けて5回とも）。狭まる向き（親 → パネルの中身。パネルのシートも一緒に出し直す）も出る |

下の画面から出すと、入れ替わってパネルが閉じ、読んでいた詳細に戻れない。そこで、**「開くかどうかの判断」と「出す場所」を分ける**。

- 判断は1か所: 取得の終わりを受けてビューアを開くのは、`ViewerModel` の1か所だけ（取得の状態を、画面を通さずに受ける。7.7節。開く操作の番号ごとに1回）。
- 出す場所は、**1つの値（置き場所）**で決める。値は次の表を上から順に当てはめた結果で、純粋な関数1つが決める。同じ修飾（ビューア・取得中の表示・一時の知らせを出すもの）を `RootView`・パネルの中身・設定の中身の3か所に付け、**値と同じ所の1つだけが出す**（2か所が同時に出すことは無い）。
- 端末の下の端の知らせと取得中の形は、端末の高さ（上の帯を引いた残り）と要る高さだけで決める（`NoticeForm.resolve`。100pt などの決め打ちはしない）。端末が 44pt 未満の時は、取得中（「キャンセル」の 44）が上の帯と重なる事を許す（「キャンセル」を押せる事を優先）。知らせは出た時に全文を1回読み上げる（置き場所が替わっただけでは読まない）。

| 上から順に | 置き場所 | 出す所 |
|---|---|---|
| 設定のシートが出ている | 設定 | 設定の中身 |
| **写真・カメラ・書類を選ぶ画面が出ている**（PC の画面へ送る物も、回答に添付する物も。`ui.pickerShown`。**狭い幅のパネルより先**: パネルの中で添付の写真を選んでいる間に、パネルからビューアを出さない） | 待つ | 下の「待つ」と同じ |
| 判断待ちのパネルを出していて、幅が狭い（パネルがシート） | パネル | パネルの中身 |
| PC の画面が、自分のシートを出している（下の「PC の画面から出す短いシートは、ただ1つ」と、📎 の選択） | 待つ | どこにも出さない。**閉じるまで待つ**（開いたビューアは持ったままで、閉じた時に下の行になって出る。一時の知らせは、待つ間に 3秒が過ぎれば見えないまま消える。**ファイルを送れなかった知らせだけは、エラーの帯に出す**ので、シートを閉じた後も残っている = 6.7節「エラーの帯」の表の「ファイル」の行） |
| 上のどれでもない（iPad の広い幅でパネルが並んでいるときを含む） | 親 | `RootView` |

`RootView` の側から出るもの・シートの上に出る必要があるものを、1行ずつ決める。

| 出すもの | 持ち主 | パネル・設定のシートが出ている間に出る必要 | 出し方 |
|---|---|---|---|
| 画像・動画・HTML のビューア（開けなかった理由だけがあるときも含む。文と閉じるボタンを出す） | `ViewerModel` | ある（パネルの行から開く。取得は、設定を開いている間に終わることもある） | 置き場所の決まり。出す条件は「出すものがある、または、開けなかった理由がある」 |
| 取得中の表示（ファイル名・「安全に取得中」・キャンセル） | `MediaFetcher` の状態 | ある（パネルの行から始める） | 置き場所の決まり（重ねて描く） |
| 一時の知らせ | `AppModel` | ある（パネルで「取得できます」、設定を開いている間の知らせ） | 置き場所の決まり（重ねて描く） |
| エラーの帯 | `AppModel` | ある | 置き場所の決まりを使わない。PC の画面・パネル・設定のそれぞれが、自分のいちばん上に同じ文を描く（6.7節） |
| 共有シート・保存（ビューアの中のボタン） | ビューア | — | ビューアの中身から出す（ビューアがどこから出ていても、その上に出る） |
| 画像の表示（QuickLook） | ビューア | — | ビューアの中身として埋め込む（別に出さない） |
| QR の読み取り | 「PC を追加」のページ（PC の一覧のシートの中） | — | ページの中身から出す（もともとシートの中） |
| 写真の選択・カメラ（回答の添付） | パネル | — | パネルの中身から出す（もともとパネルの中）。**出ている間、幅によらず（狭い幅のシートのパネルでも、広い幅で並んでいても）、置き場所は「待つ」**（端末が見えたままなので、数えないと、外付けキーが PC へ行く。測って確かめた） |
| 写真・ファイルの選択（PC の画面へ送る）、PC の画面の短いシート（中身は下の「ただ1つ」の段落） | PC の画面 | 無い（パネルがシートの間は、端末が見えていないので始められない） | `ScreenView` から出す。出ている間、置き場所は「待つ」。**「選ぶ画面が出ている」は、1つの値**（`ui.pickerShown`。選ぶ画面を出す部品 `PickerSheetHost` の中の1か所が知らせる。PC の画面と詳細が、別々に数えない） |
| 起動できなかったときの画面 | `IkesuApp` | 無い（ほかの画面が無い） | そのまま |
| 覆い | 別の窓 | ある | 別の窓（7.1節。全部の上） |
| 顔・指紋の認証 | OS | — | OS が出す |

**開いたまま置き場所が替わるとき**（iPad で、パネルを出したまま幅が変わる。iPhone の大きい機種の回転）: ビューアは閉じない。前の所が出すのをやめ、新しい所が出し直す（同じファイルを開き直すので、動画は最初から、HTML は読み込み直しになる）。上の表のとおり、どちらの向きも出し直されることは測ってある。**実際のアプリで、出し直しが1回で、どちらにも出ていない状態で終わらないこと**は `AdaptiveLayoutTests` で確かめる。

**パネルから設定を開くとき**: 入れ替わりに任せない。**パネルを閉じる印と、設定を開く印を、同じ1回の更新で変える**（設定を開く入口は1つの関数）。開いていた詳細は、そこで閉じる（詳細を閉じたときの片付け = 取得の取り消しなどが、この道でも1回だけ走る）。設定を閉じたら PC の画面に戻る（パネルは開き直さない）。

| 幅の区分（`horizontalSizeClass`） | 判断待ちのパネル | 設定 |
|---|---|---|
| 狭い（iPhone の縦。小さい iPhone の横。iPad の Slide Over・分割の狭い側・Stage Manager の細い窓） | シート。高さは `.large`（Android の「画面の 82%」に近い） | シート |
| 広い（iPad の全画面・分割の広い側。**大きい iPhone の横**） | 端末の右に並ぶ。幅は 380 で固定（利用者は変えられない）。端末と同時に見える | フォームのシート |

**形**（`.inspector` は使わない）: `ScreenView` の中身を、**いつも** `HStack(spacing: 0)` の左に置き、広い幅でパネルを出している時だけ、右に `DecisionsPanel` を幅 380 で並べる。狭い幅では、同じ `DecisionsPanel` を `.sheet`（`.presentationDetents([.large])`）に出す。**端末の部品は、どちらでも同じ位置にある**（出す・しまう・回転で作り直されない。測って確かめた）。

- **`.inspector` を使わない理由**（ iOS 27.0 で測った）: `.inspector` は、シートを少し下へ引いただけで Binding に false → true を書き、iPhone の大きい機種と iPad mini の回転でも書く。iPad では、前に開いていた状態を戻そうとして、起動の直後に true も書く。どの受け方をしても、詳細が閉じる・パネルが消える・「戻る」が効かなくなる、のどれかが起きた。自分の `HStack` と `.sheet` に替えると、少し引いても詳細が残り、回転を4回ずつくり返しても詳細・ビューア・端末が残った。
- **「今も狭いか」は、モデルの今の値（`ui.compactWidth`）で読む**。`@Environment(\.horizontalSizeClass)` は、モデルへ知らせるためだけに読み、Binding や閉包の中では読まない（描いた時の古い値を捕まえる。環境値で書いた見本は、大きい iPhone の回転でパネルが閉じた）。**写真・書類を選ぶ依頼を預かった時（前のシートが閉じ切るのを待っている間を含む）から、選ぶ画面が閉じるまでは、幅が変わっても知らせず、閉じた時にその時の幅を知らせる**（パネルの置き場所が変わると、選ぶ画面を出している画面が作り直され、選んだ物の行き先が無くなる。待っている間なら、パネルのシートと選ぶ画面を同時に出そうとする）。**待っている間に、利用者が設定・狭い幅のパネルを開いた時は、依頼を捨てる**（知らせは出さない）。

**標準の部品の「閉じた」の受け方は1つ**（SwiftUI のシート・全画面・アラートの全部。`App/Adapters/Presented.swift` の `Binding.presented(_:closed:)` が、ただ1つの口。宣言と形はソースのコメント）。標準の部品は、「閉じた」を**遅れて**（自分のコードで閉じた約 0.5 秒後）、または**余計に**（出す場所が替わった時に、前の場所から）書く。そのまま受けると、後から出した別の物を閉じる。そこで、「閉じた」が来た時に、**モデルの今の値で「今も出しているか」を読み、出している時だけ**、閉じる処理を呼ぶ。「出す」は受けない（出すのは自分のコードだけ）。

| 出す物 | 今、出しているか（モデルの今の値） | 「閉じた」で呼ぶ処理 |
|---|---|---|
| パネルのシート | パネルを出していて、かつ狭い（幅が広がってシートが消えた後に来る「閉じた」では、パネルを閉じない） | パネルを閉じる入口 |
| 設定 | 設定を出している | 設定を閉じる入口（`AppModel.closeSettings()`。設定の「閉じる」のボタンは、標準の「閉じる」（`dismiss`）を呼ぶだけで、この知らせを通ってここへ1回来る） |
| ビューア（3か所の同じ修飾） | 置き場所がその場所で、出す物がある（判定は `OverlayPresenter.presentsViewer` の1つ。置き場所が替わると、前の場所が「閉じた」を書く。その時は閉じない） | ビューアを閉じる |
| PC の画面の短いシート（1つ） | ikesu のメニューかダイアログ・長押しのメニュー・ペインの文字・PC 名の一覧の、どれかがある | **今出ている物**を閉じる: ikesu のメニューとダイアログ → `NativeUiModel.sheetClosed()`（今出ている回の取り消し。メニューなら Esc を1回）、長押しのメニュー → `TerminalInteractionModel.dismissMenu()`、ペインの文字 → `closePaneText()`、PC 名の一覧 → `AppModel.setMachineListShown(false)` |
| 「外す」の確認・鍵を作り直す確認（登録の照合は、アラートでなくページの中身。取り消しは `PairingModel.cancel()`・`SettingsModel.cancelPasted()`） | その確認を出している | それぞれの取り消し（`cancelRemove()`・`cancelRegenerate()`。「はい」「追加する」「外す」「作り直す」のボタンの処理は、この知らせより先に走る。測って確かめた。「外す」の確認が出るのは PC の一覧だけ） |
| ほかのシートとアラート | その物を出している | それぞれの閉じる処理 |

- **回の番号とは比べない**（「出し直すたびに番号を進めて比べる」だったが、採らなかった）。前の形（Binding を作った時の回と、今の回が同じ時だけ閉じる）は、**中身が直接入れ替わった時に、払っても閉じなくなった**（メニュー → メニュー、ダイアログ → メニュー。iPhone・iPad mini とも。測って確かめた）。「狭い → 広い → 狭い」の往復は、0〜600 ミリ秒の間隔で、パネル・詳細・ビューアが全部残った。**シートは、出し直された後には「閉じた」を書かない**。上の形で、メニュー・ダイアログの入れ替わり4通り × 間隔5通りと、幅の往復6通りの計 26 通りが、iPhone 18 Pro と iPad mini の両方で成り立った。

**PC の画面から出す短いシートは、ただ1つ**（中身は、上から順に: ikesu のメニューとダイアログ → 長押しのメニュー → ペインの文字 → PC 名の一覧。**一覧で「PC を追加」を出している間だけは、一覧がいちばん先**: 登録の途中を PC のメニューで壊さない。メニューは一覧を閉じた後に出る。どれを出すかは、純粋な関数 `ShortSheet.resolve` の1つで決める。重ねて出すものの置き場所と同じ考え方）。写真・カメラ・書類の選択だけは、別の口（`PickerSheetHost`）のまま。

**PC 名の長押し: その場の小さな一覧**（`MachinePopup`・`ScreenToolbar` の PC 名）。帯の PC 名を長押しすると、列（`ScreenView`）の中に重ねて、PC 名の下から一覧が広がる（左は PC 名に合わせ、右の端からはみ出さない。高さは列の下端まで）。短く押すのは今まで通りで、下から出る一覧（上の段落）。`Menu`・`.contextMenu`・`.popover`・新しいシートは使わない（開いているかを読めず、外付けキーの文字が裏の PC に届くため。`.popover` と新しいシートは、PC から来る ikesu のメニューのシートと重なると片方が出なくなる）。中身は `screen.machineChoices` をそのまま並べる（今見ている PC にチェック・判断待ちの件数は行の右・未接続は「（未接続）」）。押すと `AppModel.choosePopupMachine(id:needsConfirm:)`: 今見ている PC なら閉じるだけ。打ちかけの文字・声が残っていれば替えず、一覧をその PC の確かめ（U10）から開く（確かめは1つだけ）。それ以外は替える。
開く条件: PC が2台以上・ほかに何も出ていない（一覧・設定・選ぶ画面・ビューアが出ていない。**判断のパネルは、横に並ぶ広い幅の時は出ていても開く**。狭い幅のパネル（シート）が出ている間は開かない）。横に並ぶパネルの上には、小さな一覧が出ている間だけ受ける面を重ねる（外を押すと小さな一覧だけが閉じ、押しはパネルへ抜けない）。1台・0台の長押しは、短く押した時と同じ（一覧を開く）。閉じる条件（入口は `AppModel.closeMachinePopup` の1つ）: 行を選んだ・外を押した・Esc・一覧や設定やパネルや選ぶ画面やビューアや PC の画面のシートが出た・裏へ回った（③）・PC が2台を切った・幅か、縦横のサイズ区分が変わった（回転）。高さだけの変更では閉じず、一覧の高さが合わせて変わる。出している間は新しい質問の知らせを出さず、出る時に今の知らせも消す（`canOpenDecisionsFromOutside`）。
長押しと短押しは1つの gesture（長押しが先。成れば、離しても短押しは起きない）。長押しが成った時に軽い触感（`sensoryFeedback`）。長押しの長さは OS の既定。読み上げは、PC 名のボタンに「PC を切り替える」（`accessibilityAction(named:)`）を足す。小さな一覧は `isModal`・開いた時は今見ている PC の行に焦点・Esc（`accessibilityAction(.escape)` と、隠した cancelAction のボタン）で閉じ、閉じた後は焦点を PC 名へ戻す。行は 44pt 以上で、名前は切らずに折り返す。

- **長押しのメニューも、SwiftUI のシートで出す**（UIKit の `UIAlertController` は使わない）。`UIAlertController` は、モデルが片付けても画面に残り（鍵がかかった後も、ファイル名の入った題が読めた）、出ている最中に PC のメニューが来ると、項目の処理も取り消しの処理も呼ばれずに消えて、置き場所が「待つ」から抜けなくなった（測って確かめた）。UIKit とモデルを合わせる処理は足さない。
- **開いているかが分からない標準の部品を、`App/` で使わない**: `Menu`・`.contextMenu`・`Picker`・`.pickerStyle(.menu)`（検査が見る。写真を選ぶ `PHPickerViewController` と `PickerSheetHost` は、別の物）。これらは、開いているかをアプリから読めないので、「端末の上に何か出ている」に入らず、**開いたまま外付けキーボードで打つと、文字も矢印も PC の端末へ届いた**（iPhone 18 Pro・iPad Pro 13 で測った。PC 名の `Menu` と、広い幅で端末と並ぶ `group` の `Picker` の両方）。**同じ理由で、PC の画面とパネルでは、SwiftUI の帯に項目を置かない**（`.toolbar { }`。検査が見る）: iPhone で PC の名前が長いと、項目が標準の「…」に畳まれて、PC 名・ベル・≡ が消え、開いている間のキーは PC へ行った（測って確かめた。「太郎のMacBook Pro（閲覧のみ）」の長さ）。設定のシートは対象外（出ている間は、端末がキーを受けない。帯に置くのは題と「閉じる」だけで、畳まれる長さにならない）。代わりの形は2つ: **PC 名の一覧は、短いシートの4つ目**（開いているかは `ui.showMachines` の1か所。PC を選ぶ・「設定」を選ぶ・払う・「閉じる」・③ で閉じる）。**`group` の選択肢は、行の下に開く**（何も重ねない。開いているかは `DecisionDetailModel.openGroup`）。直した形を両方の機種で測った: 一覧が開いている間は端末へ 0 文字、閉じると届く、選べる、「設定」も開く。PC 名の一覧は、今見ている PC にチェックの印と薄い緑の地を付け、「設定」「閉じる」は題の帯に置く。**広い幅の iPad では、標準の大きさのシートで出す**（中身の幅に合わせると、PC の名前が短い時に細長いシートになった。📎 の選択も同じで、上下のボタンが切れた）。
- 4つを1つのシートにまとめると、出ている・いないは「どれかがある」の1つになる。長押しのメニューが出ている最中に PC のメニューが来れば、入れ替わって出て、閉じると長押しのメニューに戻る。
-  iPhone 18 Pro と iPad mini で測った: 項目を選んでから次（PC のメニュー・ペインの文字・写真・カメラ・ビューア）が出るまで 0〜700 ミリ秒の全部、出ている最中に PC のメニューが来る、片付け、払って閉じる、が全部成り立った。
- 長押しの項目を選んだら、要る物を取り出してから、最初にメニューを消す（送り先が無効で何も送らない時も消す）。

**スペースの一覧の間（狭い幅）**: PC の側の一覧（≡ = F12）が開いている間は、上の帯の題を「<PC> のスペース」（`screen.spaces.title`）、≡ を × に替え、下の入力欄とキーの場所に「PC」「設定」の2つのボタン（`SpacesBar`。`screen.spaces.machines`・`screen.spaces.settings`）を重ねる。一覧の間は文字を打たないため。
- 開いているかは、PC から届く配置だけで決める（`TerminalPaneLayout.spacesVisible` → `ScreenSession.spacesOpen` → `ScreenModel.spacesShown`）。アプリは「押したから開いた」と覚えない。広い幅では替えない（一覧が端末の横に並び、入力欄は使えるまま）。
- 「ペインの範囲が空で、一覧が開いている」だけでは決めない。左に一覧が並ぶ画面でも、小窓や通知が重なると同じ形で届く。**PC がスマホ用の形で描いていると分かっている時だけ**、全面の一覧とみなす（`TerminalPaneLayout.isPhoneShaped` → `ScreenSession.isPhoneLayout`）。スマホ用の形 = 左下と右下の角のペインが、画面の下の端まで届く（枠のあるペインは、端から1つ内側）。広い画面用は、いちばん下の1行が操作の行なので、どんな分け方でも届かない。余白の合計では見分けない（幅か高さが2以下のペインには枠が付かず、広い画面用でも同じ余白になる分け方がある。試験は、分け方の総当たりで見る）。境目の幅は PC の設定（`mobile_width_threshold`）で替わるので、決め打ちせず、届いた配置で覚える（`PhoneLayoutWidth`）。1度スマホ用で届いたら、広い形を見るまでは、既定の境目（64列）までをスマホ用とみなす。**今の幅は、届いた配置と、PC へ最後に送った大きさの、広い方で見る**（一覧と小窓でペインが隠れている間、PC は、幅が替わっても知らせを省くことがある。届いた物だけで見ると、文字を小さくして左に一覧が並ぶ幅まで広がった時に、入力欄が戻らない）。**分からない時は、入力欄を残す**。帯にスペース名を出すか（スマホ用なら、PC がすぐ下の行に描く）も、同じ判定を使う。
- 入力欄とキーは消さず、見えなく・押せなくするだけにする。**盆の高さを変えない**（変わると端末の行数が替わり、PC へ大きさを送り直す）。打ちかけの文字は残る。一覧が開いたら、キーボードを閉じ、押しっぱなしのキーを離した扱いにする。隠した入力欄は無効にし、長押しのメニューの「キーボードを出す」も並べない（見えない欄にカーソルが戻るのを防ぐ）。外付けキーの行き先は替えない（端末を選んだ扱いにすると、閉じた後に打つ下書きの続きが PC へ届く）。
- 端末への声が準備中・録音中・文字にしている間は、入力欄のままにする（止める・取り消すのボタンを隠さないため）。一覧の間に声が文字になったら、PC へ打たず入力欄に入れ、「スペースの一覧が開いているので、声の文字を入力欄に入れました」と知らせる（PC は、一覧の間の文字を受け取らずに捨てる）。「確かめてから送る」が入の時は、いつもどおり知らせずに入力欄へ入れる。声の間に、その入力欄から手で送ろうとした時（「送信」・外付けの ⏎）も、送らずに「スペースの一覧を閉じてから送ってください」と知らせ、下書きを残す。

**PC の一覧と、PC を追加**: PC に関わる操作（切り替え・追加・外す・並べ替え）は、PC の一覧のシートの1か所に集める。設定には置かない。
- 行は、PC のアイコン・名前・2段目（「操作できる」「顔と指紋で開く前」「未接続」と、判断待ちの件数）・今見ている PC のチェックと薄い緑の地。最後の節に「PC を追加」（`screen.machines.add`）、その下に行の操作の説明（1台は「行を左へはじくと外せます。」、2台以上は「長押しで並べ替えます。」も）。
- 「PC を追加」は、同じシートの次の段（`AddMachineView`。命令・QR・「接続情報を貼って追加」）、その次の段が `ManualAddView`（接続情報の欄と、この端末の鍵の1行）。出しているかは `ui.addingMachine` と `ui.addingManually`（画面の部品には持たせない。幅が変わって判断待ちのシートが先に出ると、このシートは作り直され、照合の途中の段が失われる）。入口は `AppModel.openAddMachine()`（設定・小さな一覧・狭い幅のパネルを閉じてから出す）と `closeAddMachine()`。QR での登録が済むと、一覧ごと閉じて知らせを出す。接続情報での登録が済むと、一覧へ戻り、足した行を見せる。
- **段の並びは、1つの値（`MachineSheetPages` の `path`）で渡す。** 段の中の `navigationDestination(isPresented:)` を入れ子にすると、SwiftUI が段の組み立てと描き直しを終わりなくくり返し、アプリが固まった（iOS 27.0 で測った）。
- 登録の途中（読み取り・照合・6桁）は、同じページの中身が入れ替わる。前の段へ戻る・払って閉じるは止め、取り消しは「やめる」だけ。追加の段が出ている間のエラーの帯は `machines.banner`。

**ikesu のメニューとダイアログは、その短いシートの、同じ1つの中身**（メニューかダイアログかで分ける。`.alert` は使わない）。

- **理由**: `.alert` は、出ている間に中身が替わらない。PC は、合図の `none` を挟まずに問いを替えることがある（マージ済みのワークスペースの掃除: 走査中 → 一覧 → 消す確認。使っていないペインの削除。SSH の確認）。`.alert` では、前の問いを見たまま押した答えが、新しい問いに届いた（測って確かめた）。`no_buttons` のアラートには、SwiftUI が「OK」を足す、という不都合もあった。
- **「出した回の番号」は、メニューとダイアログで1つ**（7.6節「番号と実体の表」）。使い道は2つだけ。(a) シートの中身に、番号で `.id` を付ける（入力欄の文字・絞り込みの文字を、次の回へ持ち越さない。**この2つの文字は、中身の部品だけが持つ**。モデルは持たない）。(b) **決定・取り消し・項目の選択は、押したボタンが描かれた時の番号を渡し、今の番号と違えば何も送らない**。
- メニューは、PC の一覧と同じ形（題の帯の左上に「閉じる」= `nativeMenu.close`、中身は `List`）。PC から届いた区切りの行は、行として出さず、そこで節を分ける。どの PC のメニューかは、最初の節の見出しに出す。
- 利用者が閉じられない物（`no_buttons`・`continue_only`）は、払って閉じられなくする（`.interactiveDismissDisabled`）。
- ダイアログは、文と入力欄を送れる入れ物（`ScrollView`）に入れ、**ボタンはその外**に置く（いちばん大きい文字で、消す物の一覧が長くても、送らずにボタンを押せる。測って確かめた）。
- 有効な決定・取り消しを受けたら、PC の次の合図を待たずに、その場で表示と番号を消す。閉じる知らせが続けて来ても、送るのは1通。

写真・書類・カメラを選ぶ画面だけは、同じ考え方の別の口（`PickerSheetState`。7.0節「選ぶ画面の結果」。その回の値を返す Binding が要るため）を使う。**`App/` の中の `isPresented:` に渡す値は、どれも `.presented(` で始める**（検査が見る。`isPresented:` でない Binding は、ふつうに書いてよい）。

iPad の広い幅でパネルを開くと端末の幅が狭くなる。そのぶん cols が減り、`screen_resize` を送る。

**ベル（判断待ち）の入口（U1）**: 押す時の決まりは `DecisionsPanelModel.bellTapped()` の1つだけ。パネルが出ていれば閉じる。出ていなければ、判断待ちがちょうど1件の時は、その詳細を直に開く（id は押した時に1回だけ読み、パネルを出した後に読み直さない）。0件・2件以上は一覧を出す。鍵がかかっていても、1件なら同じく直に開く（ベルの決まりは鍵を見ない）。

**PC の一覧の件数と、切り替えの確かめ（U10）**: 行の2段目に、つながり方に続けて「判断待ち N件」を出す（0件・つながっていない PC は件数を出さない）。読み上げには、PC 名を今のまま言い、2段目は値（`accessibilityValue`）で言う。
- 別の PC の行を押した時、入力欄に文字がある、または端末への声が準備中・録音中・文字にしている間なら、替えずに、その行の下に確かめを出す（`MachineSwitch.confirmMessage`。文は実際に消える物だけ: 「切り替えると、打ちかけの文字と録音が消えます」など。コメントの録音は数えない）。確かめは「文の行」「切り替える」「やめる」の3行で、後の2つは別の行（1つの行に2つのボタンを置かない）。
- 確かめの状態はシートの中だけ（押した時に見ていた PC と、押した先の PC。ほかのモデルには置かない）。確かめの文が替わったら、文だけ合わせる。消える物が無くなったら、確かめも消える。
- 「切り替える」は、確かめが今も成り立ち（押した時に見ていた PC のまま・先の PC が一覧にあり・消える物がある）、文も押した時のまま同じ時だけ替える。文が替わっていたら、替えずに文を合わせる。「やめる」は確かめを消すだけ。
- 確かめは、シートが閉じると消える（設定へ移る・画面の片付け（③）・利用者が閉じる）。
- **PC の順番**: 一覧の PC は、行を長押しして動かすと並びが替わる（`ForEach` の `onMove`。編集の段は作らない）。PC が1台だけの時と、切り替えの確かめが出ている間（確かめの3行も含む）は動かせない。支援機能として、行に「上へ移動」「下へ移動」を付ける（端の行には、外へ動く方を出さない。動かした後は、読み上げの焦点がその行に残る）。順番は保存し、読み直しても同じ。保存に失敗したら、元の順番のまま、外す時と同じ文を一覧の上に出す。今見ている PC・つながり・下書き・送信待ちは変えない。設定の「登録した PC の指紋」も、同じ順番で出る（並べ替えの操作は付けない）。**並べ替えると、一番上の PC が、アプリを開き直した時に最初に開く**（7.6節の「今見ている PC」の決まり（つながって操作できる → つながっている → 一覧の最初）のとおり。つながっていない時は一覧の最初になる。並べ替えても、今見ている PC は替えない）。並べ替えの途中で一覧が変わった時（PC が外れた・増えた）は、動かしている行が1つ違う位置に着くことがあるが、見えている順番のまま、ほかの行は変えない。
- **外す（はじき）**: PC の行を左へはじくと「外す」が出る（`screen.machine.swipeDelete.<名前>`。全幅では消さない。`role` は付けず、色だけ赤）。確かめの3行には付けない。押すと、確認が一覧のシートの中に出る（`SettingsModel.askRemove` → `removalAlert`）。確認の「外す」で行が消え、一覧は開いたまま（今見ている PC を外したら、残りの PC が選ばれる。`AppModel.forget` のまま）。0台になったら、一覧に「まだ登録した PC はありません。」の1行が出る（「設定」は題の帯の歯車で、0台でも押せる）。**保存できなかった時**は、一覧の一番上に保存の文を出す（この一覧を開いてからの失敗だけ。開いた時に、前の文を `clearError()` で消す）。次の「外す」で消える。**閉じた時**（払う・閉じる・設定へ移る）は、確認の印を `cancelRemove()` で消す（次に開いた時に残らない）。外した PC の確かめ（U10）は、行と一緒に消える。
  同じ名前の PC が2台ある時だけ、行の名前の下に指紋（等幅・小さく）を出し、読み上げの値にも入れる。外す確認の文にも「鍵の指紋: …」の1行を足す（どちらも、名前が違えば出ない）。PC 名の長押しで出る小さな一覧の行にも同じ指紋を出し、その時だけ幅の下限を 272 にする（指紋を1行に収めるため）。

判断待ちの一覧の一番上に、巡回の入口を1つ置く（`decisions.tour.start`）。候補が2件以上で、巡回中でない時は「N件を順に見る」、中断している時は「続きを見る（残り N件）」。巡回中の詳細は、題の場所に「今の位置 / 始めた時の数」（例: 2 / 5）を出す。広い幅は上の1行（一覧の「判断待ち N 件」と同じ場所・同じ字の大きさ）、狭い幅は詳細の題。読み上げは「5件中 2件目」（「5分の2」「2月5日」と読まれないように）。位置は、開いている詳細が巡回の今の質問の時だけ出す。

### 6.2 大きさが変わったとき

- 向きの変化、分割表示の幅の変化、Stage Manager の窓の大きさ、ソフトウェアキーボードの出し入れ、パネルの出し入れ、ピンチでの文字の大きさの変化は、どれも端末の表示部品の大きさを変える。
- cols と rows が変わったら `screen_resize` を送る。**200ミリ秒のあいだ大きさが変わらなかったときだけ送る**（分割表示の境目を引きずる間、何十回も送らないため。**例外は、画面が開いた直後の1回だけで、待たずに送る**）。Android には無い規則である。**送るかどうかは、今の状態だけで決める1つの関数**（`IkesuCore.ScreenSizing.shouldSend`。画面がある・表示できる・見えている・今の大きさが分かっている・最後に送った大きさと違う。呼ぶ所と待ち方は、`RULES.md` の `ScreenSession.viewSize`）**が持つ。下の3つは、その関数から出る結果**である。
- 開く応答待ちの間（`screen_open` の返事待ち）の変化は、今の大きさを替えるだけで、`screen_opened` が来てから、**最後に送ったと覚えている大きさ**と違えば `screen_resize` を送る（応答待ちの間に E24 で忘れていれば、開く時と同じ大きさでも送る）。
- 20〜300 列・10〜200 行に丸める。13インチの iPad で文字を最小にすると 300 列を超えるので、そのときは 300 列で止め、右側は余白になる。
- パネルがシートで出ている間（狭い幅）は、下の端末の大きさを PC に送らない（Android の「前面の端末だけが大きさを決める」と同じ。`ScreenActivity.kt:48-64`）。シートを閉じたら、そのときの大きさを送る（最後に送った大きさと同じなら、送らない。**シートが出ている間に画面が開いた時も、送るのは閉じた後**）。
- 窓の幅が広い ↔ 狭いと変わってパネルの出方が切り替わっても、開いている判断待ち・選んだ選択肢・書きかけのコメントは残す（状態はビューではなく `AnswerTracker` とパネルのモデルが持つ）。広い → 狭い → 広い、と変えた後に残っていること、最後の大きさが送られることを試験で確かめる。
- 列・行が同じでセルの大きさだけが変わったとき、表示を 300 列・200 行で止めること、20 列に足りない・縦が 10 行に足りないときの扱いは 5.1節。

### 6.3 キーボード

- ソフトウェアキーボードは入力欄からだけ使う。日本語の変換は入力欄の中で済ませ、Enter で確定した文字を送る。
- キーボードが出たら、追加のキーと入力欄をその上に上げる（SwiftUI の既定のキーボード回避に従う）。**端末をキーボードで縮めるのは、「PC の画面の入力欄」か「横に並べたパネルのコメントの欄」にフォーカスがある間だけ**（1つの値 = `KeyFocusPolicy.shrinksTerminalForKeyboard`。それ以外は、縦に並べた入れ物が、下のキーボードの分を無視する）。**シートの中の欄（ikesu のダイアログ・絞り込み・設定・狭い幅のパネル）のキーボードでは、後ろの端末の大きさを変えない**（横向きの iPhone で、ダイアログの欄を押すと、端末が 218 → 14 ポイントに縮み、1 行も入らなくなった。 iPhone 18 Pro で測った。「シートが出ている間は縮めない」という条件は使わない = 閉じる時に一瞬縮む）。
- **小さな一覧（6.1節の PC 名の長押し）が出ている間は、外付けキーの文字を PC へ送らない**（`KeyGate.stops` の popupShown）。外側を押すと閉じ、その触れは端末へ抜けない。入力欄のカーソルは外さない（選ばずに閉じたら、そのまま打ち続けられる）。
- **打った文字を、iOS に書き換えさせない**（どの欄も。端末の入力欄・コメント・設定・ダイアログ・絞り込み。**止めるのは4つ: 最初の文字の大文字・綴りの直し・`--`・引用符**。**空白を2回続けるとピリオドになる変換と、ユーザ辞書（例: `omw`）は、iOS の設定のまま**で、欄の設定では止まらない。欄の設定を全部試して測った。1文字ずつ見て戻す処理は足さない。送る前に、欄で見える）。SwiftUI の `TextField` は、何も指定しないと、最初の文字を大文字にし、綴りを直し、`--` を `—` に、`"` と `'` を曲がった引用符に替える。コマンドが、画面のキーボードから打てなくなる（Android の入力欄は、どれもしない。`ScreenActivity.kt:779`）。直し方は2つを両方（ iPhone 18 Pro と iPad mini で、1行・複数行・シートの中の全部で、上の4つが起きないのを測った）:
  - (a) いちばん外の画面（`RootView`）に、自動修正なし・自動の大文字なしを1回付ける（シートの中にも効く）。
  - (b) これだけでは `--` と引用符の変換が止まらないので、欄が編集を始めた知らせを受けて、その欄の「賢い引用符・賢いダッシュ・賢い空白」を切る（3つのどれかが残っていれば、3つとも切る。`App/Adapters/PlainTyping.swift`。アプリの起動で1回始める。宣言と形はソースのコメント）。標準の見た目の設定（`appearance()`）から入れる形は、アプリが落ちたので使わない。
  - **XCUITest の `typeText` では、この変換が起きない**（間違った作りでも合格する）。E2E の S6 は、画面のキーボードのキーを1つずつ押す手順で確かめる。
  - **E2E では、シートの中の欄に `typeKey` を使わない**（iPad で、XCUITest が「動きの終わり」を 60 秒待つことがある。`typeText` では1秒未満だった。測って確かめた。`typeKey` を使うのは、広い iPad でパネルが並んでいる時の S12 の1行だけ。**その行でも、欄へ移る前には `typeKey` を使わない**: 使うと、iPad で 150 秒でも終わらなかった）。**外付けの Return は `typeKey("\n")`**（`typeKey(.return)` は届かず、**`typeKey(.enter)` は Ctrl+C として届く**。測って確かめた）。**Esc が要る時は `typeKey(".", modifierFlags: .command)`**（`typeKey(.escape)` は届かない。測って確かめた）。
- **追加のキーの文字は、入力欄を編集している間は、欄へ入れる**（3.3節の C26。決まりは、ソースの `ExtraKeysModel` の頭の (3')）。
  - 「編集している」は、端末の入力欄にカーソルがあること（画面のキーボードが出ている間。外付けキーボードで欄に打っている間も同じ）。横のパネルのコメントの欄に書いている間は、入らない（端末の入力欄を使っていないので、すぐ PC へ送る）。
  - 入れる道は、iOS のキーボードと同じ `UITextField.insertText`（`TextFieldInput`）。カーソルの所に入り、選んだ範囲は置き換わる。日本語の変換の途中なら、見えている文字で確定してから入れる（確定しないと、未確定の文字が消える）。変換を待っていた声の文字は、その後の末尾に足す。編集が終わる時（キーボードを閉じた・スペースの一覧が開いた）にも確定する（未確定の印が残ると、次に打つ文字が前の文字を置き換える）。
  - 待っている修飾キーがある時の1文字は、欄に打った1文字と同じで、付けてすぐ送る。「/clear」には付けず、残す（`ExtraKeysModel.takeMods` の上の表）。
  - 押し続けでくり返すキー（`#` など）は、欄の中でもくり返す。押している間に行き先（欄か PC か）が替わったら、何もしない（修飾キーを付けて PC へ送った押しのくり返しも、欄へは入れない）。
  - **モデルが欄の文字を変える口は1つで、欄にもその場で写す**（`InputLineModel.write` と `InputField.show`）。欄が書いた値を、画面が描き直される前にモデルが書き換えると、SwiftUI は欄へ写さない（測った）。そのままだと、2本の指で送信と記号を続けて押した時に、送った文字が欄に残ってもう一度送られ、変換が決まった時に足した声の文字が、欄に見えないまま Return で送られる。声の文字を末尾に足す時、カーソルが途中にあれば、動かさない。
- **追加のキーの並べ方は4つ**（`IkesuCore.KeyLayout`。キーのラベル・中身・上へはじいた時は、どれも同じ）:

  | 並べ方 | いつ | 形 |
  |---|---|---|
  | 3段 | ふつう | Android と同じ並び |
  | 1段 | 縦が短い画面（`verticalSizeClass` が compact = 横向きの iPhone） | 22個を、「矢印と修飾」「記号と貼付」の2組（11個ずつ）に分け、「記号」「矢印」のボタンで替える。開いている間は、取っ手と「キーボードを閉じる」も同じ段に入れる。帯と下の段の文字は accessibility1 まで |
  | 1段（細かい組） | 縦が短く、11個を並べると名前が6割より縮む幅（大きい iPhone の横向きでパネルを並べた時・小さい iPhone の大きな文字） | 1段のまま、4組（矢印と Enter・修飾と TAB・貼付とファイル・記号。1組に6個まで）に分ける |
  | 1段に4つまで | 文字が大きくて、3段の1つの幅に、いちばん長い名前（BKSP）が7割に縮めても入らない | 同じ2組を、4つ・4つ・3つの3段に並べる（4つ目の空きに、組を替えるボタン）。入力欄は1段を全部使い、ESC・🎤・⏎ をその下の段に置く |

  3段のままだと、横向きの iPhone でキーボードと一緒に出した時に、上の帯・端末・取っ手・「キーボードを閉じる」が画面の外へ出て、何も押せなくなった。最大の文字では、名前が「E…」「…」になり、CTRL と ALT を見分けられなかった（どちらも画面を撮って確かめた）。キーの文字は accessibility3 までにする（それより大きいと、4列でも名前が入らず、段だけが高くなって端末が隠れる）。
- **iPad では、下の段を、窓の下の縁から 56 ポイントより上に置く**（`IkesuCore.WindowEdge`。キーボードが出ている間は、その上なので、ふだんの空き）。iPadOS は、窓の下の縁と角から動かし始めた指を「窓の大きさを変える」と受け取り、アプリに渡さない。縁の近くに置くと、ESC を上へはじいた時に、`exit` が届かず、窓が縮んだ（iPadOS 27 のシミュレータで、下から 8〜84 ポイントを順にはじいて測った。角は 44 で取られ、56 では取られない）。
- **キーボードの閉じ方は1つ**: 入力欄にフォーカスがある間だけ、追加のキーの取っ手の段の右端に「キーボードを閉じる」ボタン（SF Symbols の `keyboard.chevron.compact.down`）を出し、押すと入力欄のフォーカスを外す。段の高さは増やさない。**中身を送る画面（設定・判断の詳細・ikesu のメニューとダイアログ）のキーボードは、下へ引くと閉じる。画面のキーボードが出ている間は送った時に閉じ（`.immediately`）、出ていない間は指に合わせて閉じる（`.interactively`）**。1つの修飾（`dismissesKeyboardOnScroll()`。`App/Adapters/KeyboardWatch.swift`）を4か所で使う。コメントの欄（`TextEditor`）だけは、長い文の途中で閉じないように、直接 `.interactively` を付ける（iPhone で測った）。画面のキーボードが出ているかは、`KeyboardWatch` の1か所で決める（キーボードの枠の知らせ。画面と重なる高さが 120 ポイントを超えたら出ている。外付けキーボードの細い帯は出ていない）。設定の欄のキーボードは、「QR で PC を追加」を押した時にも閉じる（残すと、ボタンの下に出る断った理由が、キーボードの裏に隠れる）。Android は「戻る」で閉じられるが、iPhone には無いので、その代わり（横向きの iPhone では、閉じないと端末がほとんど見えない）。
- **端末のなぞり・ピンチで、キーボードを閉じる**（`TerminalInteractionModel.gestureScrollBegan`。入口は `TerminalTouchView` の、パンの `.began` とピンチの `.began` だけ。短い押し・2回押し・長押しでは閉じない）。出ていれば、「キーボードを閉じる」と同じ道（`hideKeyboard()`）で閉じ、打っていた文字は残す。**端末は、「キーボードを閉じる」と同じく、その場で広がり、PC へも大きさを送る**（指を離す・余韻が終わるのを待たない。前は待っていて、はじくたびに待ちが先へ延び、読み進める間ずっと、キーボードのあった所が空いた。iPhone 18 Pro のシミュレータで、続けて8回・約5秒はじく間、PC の行数が半分のままだった）。**引きずりの途中で画面の大きさが変わったら、続きのホイールは、指を置いた時に見えていたペインの、同じ辺りへ送る**（PC が知らせるペインの範囲の、番号で追う。`TerminalPaneLayout.place`・`cell(of:)`。画面全体の比で写すと、分け方が偏っている時に別のペインへ行く）。大きさを送ってから、PC がペインを並べ直した知らせが来るまで（`ScreenSession.redraw` が `.pending`。最大1秒）のホイールは、動かした順のまま溜めて、後で送る。**PC は、並べ直す前に1度、新しい大きさと前の範囲を知らせる**（`internal/client/machines.go` の `handleResize`）ので、範囲が前から動いた知らせだけを、並べ直しと数える（`TerminalPaneLayout.moved(from:)`）。溜めた分は、次の指を置いたら捨てる（余韻が止まるのと同じ）。そのペインが消えた（閉じた・タブが替わった）、または、範囲が分からないまま大きさが変わった（PC の画面に何か重なっている・範囲を知らせない PC）なら、その操作は終わりにする。次の操作からは、また送る。画面を開き直して端末を作り直した時は、なぞりを終わらせる（`terminalReset`。慣性も止める）。別のアプリのキーボードの知らせ（`keyboardIsLocalUserInfoKey` が false）は、この窓の入力として数えない。**外付けキーボードでは、細い帯が「出ていない」扱いなので閉じず、なぞっても欄のカーソルは残る**。**横に並ぶパネルのコメントの欄も閉じる**（入力欄と同じ1つの値。端末を押した時と同じく、欄の編集をやめる）。**2本目以降の指では、操作を始めず、進んでいる引きずりを止めない**（止めると、押したマスと、その時の画面の大きさの組が替わり、続きが別の所へ行く）。
- 外付けキーボード: **どの欄でも、書き始めたら端末から外れる。端末へ戻るのは、端末を押すか、キーボードを閉じた時だけ**（ダイアログ・絞り込みの欄に書いた後も同じ。欄に書いていなければ = 欄の無いメニューなど、閉じればそのまま端末に打てる）。閉じる操作をした時点で、画面が動き終わる前でも、打った字は端末へ行く（止めると、閉じた直後の最初の字が黙って消えるため）。押した・離したの両方の知らせでキーを受けるのは、`HardwareKeyController`（`App/Adapters`。`UIViewController`。端末の包みとは別の部品で、`ScreenView` が、条件なしで1つ置く）だけ（入力欄の側の Ctrl+Tab は、この節の、Ctrl+Tab の項）。SwiftTerm の `TerminalView` は第一応答者にしない。**形の正は ソースの `HardwareKeyController` のコメント**（iPhone 18 Pro と iPad Pro 13 で、16 の操作と、切れている間・ダイアログなどの7つを通した形）。
  - **状態は1つ: 「利用者が端末を選んでいる」**（初めは選んでいる。**置くのは `InputLineModel`** = 場面が作り直されて、画面の部品が新しくなっても残る。7.6節の片付けの表）。**どの欄でも**（端末の入力欄・コメント・設定・ダイアログ・絞り込み。どこに出ている欄かで分けない）、編集が始まると「選んでいない」になる。「選んでいる」に戻るのは、**端末を選ぶ操作**: 端末を短く押す（長押しは入らない。端末の入力欄が編集中に押しても入らない。切れている・鍵がかかっている間に押しても入る）、「キーボードを閉じる」を押す、入力欄のキーボードが画面に出ている時の、端末のなぞり・ピンチの始まり（閉じる操作と同じ道。キーボードが出ていなければ入らない）。ほかの時には変わらない（欄が消えた・無効になった・パネルやダイアログが勝手に閉じた・PC 側が閉じた・**メニューやダイアログを利用者が決めた・取り消した・払った**・裏へ回って戻った・設定やパネルを閉じた・片付け、のどれでも。端末を押せば戻る）。**端末を選ぶ処理は、SwiftUI が状態を書き換えている途中（シートが閉じた知らせなど）から呼ばない**（欄に書いている途中でシートを払うと、アプリが落ちる。両方の機種で測った。理由は ソースの `HardwareKeyController.takeKeys` のコメント）。
  - **キーを取る・PC へ送るのは、次の式が成り立つ間だけ**: 画面が開いていて操作できる、端末の上に何も出ていない（**出ている = 重ねて出すものの置き場所が「親」でない（設定・狭い幅のパネル・PC の画面の短いシート・📎 の選択・写真やカメラや書類を選ぶ画面）、または、ビューアが出ている**。アラートは設定の中にしか無い）、利用者が端末を選んでいる。**送るかどうかは、その場で変わる**（何か出た直後のキーは送らず、閉じた直後のキーは送る）。写真などを選ぶ依頼を預かっている間も止める。閉じる操作の後、端末が選ばれていれば、通常の閉じ方でそのまま送る。**次の回にするのは、第一応答者を取る・やめる、だけ**（シートが閉じる間は、一瞬どこにもフォーカスが無い）。端末を選ぶ操作の時は、すぐ取る。**送れない間に端末を選ぶ操作をした時は、欄の編集を終わらせる**（欄にカーソルを残さない。つながった瞬間に、書いている途中の欄からキーを取ることが無い）。
  - 理由: 前の4つの形（画面がフォーカスを渡す・欄の終わりの知らせで取る・条件が変わった時に取る・上に何か出ている間の欄は数えない）は、どれも、コメントやダイアログのつもりの文字と改行が PC のシェルへ行く道が残った（入力欄からコメントへ移る、コメント中に詳細が消える、コメント中に裏へ回って戻る、狭い幅でコメント中にパネルが自動で閉じる、入力のあるダイアログを PC 側が閉じる。測って確かめた）。場合分けを消して、決まりを1つにした。「ダイアログを終えたら端末へ戻す」も、上の落ち方があるので、やめた。
- **外付けキーの文字の決め方と、押し続け**（宣言と順は ソースの `HardwareKeyMap` が正。測って確かめた値: `UIKey.characters` は、Shift+a で `A`、Ctrl+a で 0x01、Ctrl+Shift+- で 0x1F、Option+b で `∫`、矢印で `UIKeyInputUpArrow` という文字列、⌘+. で `UIKeyInputEscape` という文字列（番号はピリオド、修飾なし）。修飾キーだけでも知らせは来る）:
  - 上から順に: (1) 番号が特別なキー（矢印・Home/End・PageUp/Down・F1〜F12・Esc・Tab・Return・テンキーの Enter・削除・前方削除・Insert）は、文字を見ずに `KeyBytes` のそのキー。(2) 文字が `UIKeyInputEscape`（⌘+. = Esc の無いキーボードの Esc）は Esc。(3) 修飾キーだけは送らない。(4) ⌘ が無く Ctrl があり、iOS の作った文字が制御文字1つなら、それをそのまま送る（Option があれば前に ESC）。(5) ⌘ か Ctrl があれば、修飾を除いた文字に修飾を付ける。(6) ほかは、iOS が作った文字が印字できる文字なら、修飾を付けずにそのまま送る（Option+b は `∫`、日本語配列の Option+¥ は `\`。Android も作られた文字をそのまま送る = `ScreenActivity.kt:1514`。Mac のターミナルの初めの設定とも同じ）。`UIKeyInput` で始まる文字列・制御文字・空は送らない。
  - **追加のキーで待っている修飾キー（CTRL など）は、外付けキーには付けない。待ったまま残る**（次に押した追加のキーや、画面から送る文字に付く。**Android と違う** = 3.3節の C24。決まりは ソースの `ExtraKeysModel.takeMods` の上の表）。
  - **押し続け**（Android は OS がくり返す）: **始める条件・止める条件・固定する物・送れなかった時は、ソースの `ExtraKeysModel.hardwareDown` のコメントが正**（追加のキーは `touchDown` のコメント。くり返さないキーは `HardwareKeyMap.repeats` のコメント。ここに書き写さない）。この形にした理由: iOS が、押し続けの知らせを自分でくり返しても・くり返さなくても、二重にならない（SwiftTerm 1.11.2 も、`pressesBegan` で自分の時計を始め、`pressesEnded` で止めている = `iOSTerminalView.swift` の 1479・1621・1636 行。読んだ）。速さと時計は、追加のキーの押し続けと同じ1つ（新しい時計を作らない）。
- **入力欄の Return**: 文字を送った後、入力欄のフォーカスを入れ直す（SwiftUI の `TextField` は、Return でフォーカスを外す。外れたままだと、コマンドを動かす2回目の Return も、次の文字も、どこにも行かない。Android は Return を自分で受けるので、フォーカスが残る = `ScreenActivity.kt:782`。測って確かめた）。
- 第一応答者の間は `pressesBegan` でキーを受け、`KeyBytes` で PC に送る（端末がカーソルキーの応用モードかどうか = `cursorApp` を渡す。`KeyBytesTest.kt:51-57`）。F1〜F12 もそのまま届く。⌘ 付きのキーは kitty の形（CSI u）で PC に送る。⌘H や ⌘Tab のように iPadOS が先に取るキーは届かない。
- 文字を打つ部品にフォーカスがある間は、キーを PC へ転送しない。例外は Ctrl+Tab だけで、**端末の入力欄にフォーカスがあるときに限り** PC に送る（コメントや設定の欄では送らない。Shift・Option・⌘ が付いた Tab も送らない）。受けるのは、入力欄の SwiftUI の `onKeyPress(.tab, phases: .down)`（iPad Pro 13 のシミュレータで、欄に書いている間の Ctrl+Tab が1回だけ PC に届き、Ctrl+Shift+Tab が届かないことを見た。`UIKeyCommand` を足す必要は無い）。上に物が出ている間（設定・狭い幅のパネル・PC の画面の短いシートと選ぶ画面・ビューア。`presenting` と同じ式）は、欄の Ctrl+Tab も PC へ送らず、欄にも入れない。欄の Return（送る道）と、待っている CTRL の後の1字も、同じく送らず、文字と CTRL を残す（onSubmit と onChange の道。`InputLineView` の `stopped`。`InputLineModel.stopped`（上に物が出ている間の印）と `InputLineModel.changed(_:)`）。
- 外付けキーボードでの日本語は、入力欄にフォーカスを移して打つ（⌘ 付きでない文字キーを打ち始めたら入力欄へ移る、という自動の切り替えはしない）。

- **キーの送り先の1行（U13(b)）**: 端末の画面の下の段の、取っ手の行の左の空きに、今の送り先を1行で出す（高さは増やさない。`ExtraKeysView` の上に重ねる）。2通り: 外付けキーが PC へ行く時は「外付けキー → <PC 名>」、行かない時は「端末への直接入力はオフ」（止まっているのは、端末へ直に打つ道だけ。入力欄の Return などは PC へ行くので、「PC へのキーは停止中」とは言わない）。読み上げは「外付けキーの送り先は <PC 名>」と、「端末への直接入力はオフ」（矢印は読ませない）。送るかは `KeyGate.sends(screenOperable:stops:terminalChosen:)` の1つで決め、画面は別の判定を作らない。`screenOperable` は、入力を受けられる（メニュー・ダイアログ・PC の応答を待つ間は受けない）ことも含む。出すのは、広い幅で、低い場所（横向きの iPhone と、列が 400 より低い iPad の窓）でない時だけ。文字の幅は、40% と、取っ手の文字の手前（左の端より6 pt 手前）の小さい方で止める。文字は caption で、大きい文字（accessibility の大きさ）の時だけ縮め、長い名前は中央を省く（1行に収める）。押しは取っ手に届く（この1行は押しを取らない）。
**広い幅で一覧を開いた後も、押し続けたキーは PC へ届く**（ベルでも、外からでも同じ。今の持ち主が決める）。
- **「キーの使い方」の表（設定の「操作」の次の段）**: 表は `KeyGuide`（IkesuCore）の値で、押す所と起きることの文は画面と同じ。各行は、`ExtraKeys` と `HardwareKeyMap` の今の決まりと合うことを `KeyGuideTests` で見る。画面の行は目印 `mark.settings.keyGuide.<番号>`（押す所・起きる事は `.keys`・`.action`）で、表の順に出る。

### 6.4 音量ボタン

今回は作らない。代わりの操作も足さない（3.6節、10.2節）。

### 6.5 ポインタ（トラックパッド・マウス）

- 主ボタンのクリックはタップと同じ。
- 副ボタンのクリックは長押しのメニューを出す。認識器は `buttonMaskRequired = .secondary` に加えて `allowedTouchTypes` を間接ポインタ（`UITouch.TouchType.indirectPointer`）だけにする（ボタンの指定は間接の入力でしか見られないので、これが無いと指のタップにも反応する）。指のタップ・主ボタン・副ボタンのそれぞれ1回で、出来事が1つだけ起きることを確かめる（**認識器どうしの重なりは、ハンドラを直接呼ぶ単体の試験では見えないので、レビューと、9.5節の実機の行で見る**）。
- 2本指のスクロールとホイールは、指で引きずるのと同じ計算でホイールを送る（`UIPanGestureRecognizer.allowedScrollTypesMask = .all`）。
- ボタンと一覧の行は、SwiftUI の標準の部品を使うのでポインタの強調が付く。

### 6.6 見た目

端末は黒地。窓の根の画面（PC の画面・上の帯・端末・キー・入力欄・iPad の横のパネル）は、明るい設定でも暗い。`DarkChrome`（App/Adapters）が、窓の根の画面の `overrideUserInterfaceStyle` を `.dark` にする。PC の画面から出すシート（PC の一覧・PC を追加・設定・ikesu のメニューとダイアログ・長押しのメニュー・ペインの文字・添付の選択）も、いつも暗い（`DarkSheet` = シートの中身に付ける `.preferredColorScheme(.dark)`。端末から続けて使う物なので、明るい設定でも色が跳ばないようにする）。狭い幅の判断待ちのシートとビューアは、窓の見え方（OS）に従い、明るい設定では明るく出る。この2つの中身には `FollowsOSScheme` を付ける（暗いシートが閉じきる前に出すと、SwiftUI が入れ物の画面を使い回し、暗い指定が残る。iOS 27.0 で測った。付いた時に、残った指定を外す）。窓の根に `.preferredColorScheme` を付けて窓ごと暗くすると、判断待ちとビューアまで暗くなるので、使わない。配色を OS の値で決めない（`DarkChrome` の目印が読むだけ。窓の上書きを読まない場面の値は、窓の見え方と食い違う事を実機で確かめた）。写真・書類・カメラの選ぶ画面は OS の物なので触らない。配色の指定に触るのは `DarkChrome.swift` の1つのファイル（固定する `DarkChrome`・`DarkSheet` と、外す `FollowsOSScheme`）だけで、`AppSourceRulesTests` が見る。配色を環境で上書きするのは、画像の後ろを黒にする `ViewerHost` の1か所だけ（ほかは、シートの見え方を固定してしまう）。起動の画面の地は黒（`LaunchBackground`）。エラーの赤は `Color.danger`（明るい表示 `#C4001A`、暗い表示 `#FF6467`。OS の赤は文字の基準 4.5 に届かない）。強調色は、明るい表示 `#006B36`・暗い表示 `#33FF66`（コントラストを上げた時は `#004D27`・`#85FFA8`）。緑の上の文字は `Color.onAccent`（明るい表示は白、暗い表示は黒）。 Android の「黒地に緑の枠」を1つずつ再現することはしない。

**設定の中身**: 節は、「操作」「声の入力」「鍵の管理」の順（PC の登録・外すは PC の一覧に集めた。6.1節）。「鍵の管理」は、鍵を作り直せなかった理由（ある時だけ。`settings.keyError`）・「登録した PC の指紋」（次の段。名前と指紋を並べるだけ）・鍵を作り直す。鍵を作り直すは一番下のまま（押し間違えを減らすため）。「操作」の中は、「端末の文字の大きさ」（「−」「＋」（それぞれ 44 以上）と、真ん中の現在の値・「標準に戻す」・見本1行。読み上げは「13ポイント」。値は `SettingsModel.terminalFontSize`、7〜28、既定 13。端末へは、設定を閉じた時に当てる（5.1節））と、「キーの使い方」の1行（次の段へ進む。表は次の段の中で、押す所を太字・起きる事を普通の字で、最大の文字では縦に積む）。次の段は状態で出し入れする。「声の入力」の節は、「確かめてから送る」のスイッチ1つ（既定は切。説明の文は「入にすると、話した文字を端末へ打たずに、入力欄に入れます。」）。

### 6.7 見せられないときの文言

**この表が、画面が見せられない・操作できないときの文言の唯一の置き場である。**（PC 名の小さな一覧（6.1節）は、新しい文を足さない。件数は一覧と同じ「判断待ち N件」、支援機能の名前は「PC を切り替える」）`IkesuCore.ScreenStatus` がこの表のとおりに返し、試験はこの表を引く（`<PC>` は PC の名前）。上の行から順に当てはめ、最初に合った行を使う。

| # | 状態 | 出す所 | 文言 | ボタン |
|---|---|---|---|---|
| 1 | PC が1台も登録されていない（**この行の間は、入力欄と送信と 🎤 を、出したまま無効にする**。押すとキーボードが出て手順が隠れるため、録音しても入れる先が無いため。PC を登録すると有効に戻る） | 画面の中央 | 「PC が登録されていません。PC を登録してください。」（下に「0台の手順」） | 「QR を読み取る」（主）と「PC を追加」（次の手。一段弱い） |
| 2 | 鍵を作れなかった（7.6節 E23 の (7)。**鍵の作り直しに失敗したままの間だけ**。鍵の1行・登録で鍵を作れなかっただけの時は、この行に当たらない） | 画面の中央 | 「鍵を作れませんでした。設定で、もう一度作ってください。」 | 「設定を開く」 |
| 3 | 登録を外された（E20。**取り消しの印が立っている間**。その後の試し直しが、別の理由で握手の前に終わっても、この行のまま）。**この行の間は、入力欄と送信と 🎤 を、出したまま無効にする**（iOS だけの違い。Android は、取り消しでも入力欄を無効にしない。ほかの行では無効にしない。1 の行も同じ扱い。録音の途中なら、止める・取り消すは今のまま。始めるだけが止まる） | 画面の中央 | 「この端末は PC の登録から外されています。もう一度登録してください」 | 「PC を追加」 |
| 4 | 中継に入れなかった（401） | 画面の中央 | 「中継に入れませんでした」 | なし |
| 4a | 接続を準備できなかった（7.6節 E27。接続先の URL を作れない・鍵を読めない） | 画面の中央 | 「接続を準備できませんでした。PC を登録し直してください。」 | 「PC を追加」 |
| 5 | 表示できる大きさでない（E24。20 列に足りない・1 行も入らない、の2つだけ。縦が 10 行に足りないだけの時は、ここに来ない。5.1節） | 画面の中央 | 「表示するには画面が小さすぎます」 | なし |
| 6 | 切れていて、最後の画面が残っている | 帯 | 「回線が切れました · 再接続中（閲覧のみ）」 | なし |
| 7 | 切れていて、画面が無い | 画面の中央 | 「<PC> に接続しています…」 | なし |
| 8 | つながっていて鍵がかかっている。最後の画面が残っている | 帯 | 「再接続しました（閲覧のみ）」 | 「顔・指紋で操作再開」 |
| 9 | つながっていて鍵がかかっている。画面が無い | 画面の中央 | 「<PC> の画面は、顔・指紋で開くと出ます。」 | 「顔・指紋で開く」 |
| 10 | 今見ている PC が操作できて、画面が無く、**「利用者が押すまで自動で開かない」印が立っている**（立てる・下ろす時は、7.6節「利用者が押すまで自動で開かない」印） | 帯 | 「PC の画面が開いていません」 | 「開き直す」 |
| 11 | 操作できて、開く応答待ち（**前の画面が端末に残っていてもよい**。つなぎ直して認証が通り、新しい画面の応答を待っている間を含む） | 入力欄の案内 | 「画面を開いています…」 | なし |

**状態の読み方**: この表を引く入力は、「開く応答待ちか」「今の画面に入力できるか（開いた画面があり、操作でき、表示できる）」「端末に最後の画面が残っているか」を**別々に**持つ。6〜9 の「最後の画面が残っている」は3つ目、11 は1つ目、入力欄の「送れるとき」は2つ目で決める（最後の画面が残っていることを、入力できることの代わりに使わない）。

**0台の手順**（U5。行 1 の文の下。その行の間だけ）: 番号つきの4つの文（Mac が主語。中継と bridge は Mac だけなので）。1. Mac のターミナルで、次を実行します／命令は `PairingCopy.command` の1つの値（「PC を追加」のページと同じ。等幅で、長押しで写せる。写すボタンは置かない）／命令の下に小さい文「「自宅Mac」は好きな名前に変えられます。長押しでコピーできます。」／2. 出た QR を、この端末で読み取ります／3. 鍵の指紋を照合して、「登録する」を押します／4. この端末に出た6桁を Mac に打ち、Enter を押します。その下に小さい注「QR が出てから5分以内に、ここまで済ませます。」（期限は、読み取るまでではなく、6桁を打ち終わるまで。`bridge` の `Confirm` も同じ）。その下に小さいリンク「Mac の準備のしかた」（`PairingCopy.guideURL` = `apps/ios/README.md` の節「Mac の準備」。押した時だけ開く。押せる高さ 44pt）。1つの文が、1つの読み上げ。文に PC の名前は入れない。ボタンは「QR を読み取る」（主。識別子 `screen.scanQR`。押すと `PairingModel.beginFromFirstScreen`: 「PC を追加」を開き、始められる時だけ読み取りを始める。カメラが許されない理由は、そのページの中に出る）と「PC を追加」（次の手。一段弱く置く）。低い画面（横向き。`lowArea`）で、アクセシビリティの大きさより小さい文字なら、左に文と手順（幅 360 で、その中で動かせる）、右に2つのボタン（縦の中ほど。動かさずに見える。窓が 568×320 でも盆の上に全部出る）を置く。アクセシビリティの大きさ、または横（幅と高さの両方）に入らない時は、全部を1つの縦の地に並べ、動かして届かせる。左の文の列は、理想の高さを0にして、高さは右のボタンの列で決める。左の列は、動かせる印（続きがある印）を出した時に一度見せる。ボタンは、どちらの形でも盆の上に全部出る（盆より下には入らない）。命令は `.footnote` の等幅で、幅390・標準の文字で1行に入る。

**閲覧のみの詳細の下の文**（U4。判断待ちの詳細で、①の後に、送らずに残した下書きがあるとき。`DecisionDetailModel.draftKeptNote`。閲覧のみの文の下に1行。回答の状態の文（失敗の「書いた内容は残っています」など）が出ている時は出さない。同時に1つ）: 切れている「書きかけの回答は残っています。つながって認証すると、続きから答えられます」、つながっている（認証待ち）「書きかけの回答は残っています。顔・指紋で操作を再開すると、続きから答えられます」。上の帯の「回線が切れました」「再接続しました」と同じ分け方。ボタンなし。

**入力欄の案内**（何も打っていないときの薄い文字。上から順に当てはめる。元: `ScreenActivity.kt:325-334`）: **0台**（PC が1台も登録されていない。行 1 と同じ判定。いちばん上で当てはめる）「PC を登録すると使えます」（iOS で足した行。つなぐ相手が無いので「再接続中」と言わない）。**登録を外されたとき**（行 3 と同じ判定。0台の次に当てはめる）「登録し直すと使えます」（iOS で足した行。待ってもつながらないので「再接続中」と言わない）。送れるとき（今の画面に入力できるとき）「ここに打って Enter で送る（空で Enter は改行を送る）」。切れているとき「再接続中（送信できません）」。鍵がかかっているとき「閲覧のみ（顔・指紋で操作再開すると送れます）」。**操作できて画面が無いとき**: **上の表で、実際に 10 の行が選ばれている時だけ**（印が立っていても、5 の行 = 小さすぎる、が先に選ばれていれば、こちらではない）「「開き直す」を押すと、画面を開きます」、**ほか（開く応答待ち・大きさを待っている・表示できない大きさ など）は、いつも「画面を開いています…」**。

元: `ScreenActivity.kt:280-334`（1・6・7・8・9・11 と入力欄の案内は Android の文言。1 は「右上の ⚙ の」を除いた。2・3・4・4a・5・10 は iOS で足した行で、3・4 は 7.6節「切れた理由の見分け」、4a は E27、10 は「利用者が押すまで自動で開かない」印）。

**PC の画面の帯は、端末の上に重ねて描く**（上の表の「帯」の行も、下のエラーの帯も。**端末の広さを変えない**。帯のぶん端末を縮めると、横向きの iPhone でキーボードが出ている時に、帯が出る → 1 行に足りない → 5 の行に替わって帯が消える → 広さが戻る → 帯が出る、を終わりなくくり返す。測って確かめた。切れるたびに大きさを送り直すことも無い）。**2種類の帯が同時に出る時**（例: E14 は、エラーの帯と 10 の行の「開き直す」を一緒に出す）**は、1つの縦の入れ物に入れて重ねる**（エラーの帯が上。別々に重ねると、片方がもう片方のボタンを隠す）。**パネルと設定のエラーの帯は、重ねずに、中身の上に積む**（中身が下へずれる。重ねると、パネルの「戻る」・件数と、設定の「閉じる」を隠す。端末の広さの理由は、パネルと設定には無い）。

**エラーの帯**: 出来事の手順（7.6節）が「エラーの帯に出す」と書いた文は、上の表とは別の、**1つだけの帯**に出す（新しい文が来たら置き換える）。PC の画面・判断待ちのパネル・設定のいちばん上に同じ文が出て、× で消せる。帯は、文のほかに「どの PC の」「何の」を持つ。**帯と一時の知らせに出す文は、1件につき先頭 1,000 個の Unicode スカラーまで**（超えたら切って「…」を付ける。PC が送る文なので、長さに上限を付ける）。

| 種類 | 文 | どの PC の | 消える時（× と置き換えのほかに） |
|---|---|---|---|
| 画面を開く | **開く要求が失敗した**「PC 側: <message>」（E14 で、`openFailed` が `.failed`）、「PC の画面を開けませんでした」（`handle` が `.openDataOverflow` = 応答より先に届いたデータが多すぎた）、「PC の画面の出力が多すぎるので、画面を閉じました」（`handle` が `.outputOverflow` = 1通が 2 MB を超えた、または、端末に出し切れない量が溜まった。5.2節「小分け」）、「PC 側で画面が閉じました」（`handle` が `.closedNeedsManualReopen`）。**応答待ちの間かどうかでは分けない** | その PC | **その PC の画面を開けた時**（`screen_opened` を受け入れた） |
| 認証 | 「顔・指紋で開いた時間が切れました…」「この PC に登録された鍵と合いません…」、署名が使えない理由（鍵を読めなかった時は「鍵を読めませんでした。もう一度「顔・指紋で開く」を押してください」） | その PC（署名が使えないときは、どの PC でも） | **その PC の認証が通った時**（`operate_ok`） |
| PC の一覧 | 「PC の一覧を読めませんでした…」 | — | **読み直せた時・保存できた時** |
| ファイル | 「ファイルを送れませんでした」（定数は `ScreenSendBlock.fileFailureText` の1つ）。**出す時 = ファイル・写真を送れなかった時の全部**: (1) その場で送れなかった（`FileSendModel` が出す）= **読めなかった、または、読み終えた後の `ScreenSession.sendFile` が false を返した、の全部**（理由を、ここで選ばない。false の理由は: 送り先が無効になっていた・PC のメニューやダイアログが出ていた（進めている最中を含む）・送る列に積めなかった・既に1件を預かっている・**手動で開く印が立っている**（7.6節。上限を超えた後・E14 の後に、開き直す前に読み終えた）。一覧は、`RULES.md` の `ScreenSession.sendFile`）。(2) **開く応答待ちの間に預かった物を、送れずに手放した**（`ScreenSession.onHeldFileDropped` を受けた `AppModel` が出す。**理由によらない**。理由の一覧は、`RULES.md` の `ScreenSession.onHeldFileDropped`）。**同じ出来事が、自分の帯（「PC 側: …」・認証・回答・鍵）も出す時は、出来事の帯を後に出す**（帯は1つなので、出来事の帯が残る。7.6節「②の手順」の 4 の後）。**出さない時**: 20 MB を超えた・選び始める前に送れない（一時の知らせ）。**一時の知らせにしない**: PC のダイアログ・選ぶ画面が前にあると、見えないまま消える（見本で測った）。**ファイルの帯の決まりは、この行だけに書く**（ほかの節・ソースのコメントは、ここを指す） | —（**`source` は nil**。どの PC のファイルでも同じ帯） | **次のファイルを選んだ時**（`FileSendModel.picked` の始め。読み込む前。どの PC でも）。送れなければ、帯は出直す。**送れた時には消さない**: 先に選んだ物が、後に選んだ物の失敗より遅れて送れると、後の失敗の帯を消してしまう（2件の順 12 通りを、模型で数えた） |
| 鍵 | 「鍵を作り直しました。各 PC に登録し直してください」 | — | ×、次に鍵を作り直し始めた時（7.6節 E23 の始め） |
| 回答 | 「送信中だった回答が PC に届いたか分かりません…」（E12 のときは、認証の帯の文の後ろに付く） | — | × だけ |
| そのほか | 開く要求の失敗でない「PC 側: <message>」（E15・E15a。**開く応答待ちの間に届いた物も、ここ**: 別の操作の失敗なので、その後で画面を開けても消さない） | その PC | × だけ |

消えるのは、×・次の文での置き換え・上の表の「消える時」の列に書いた時・**帯の「どの PC の」の PC が、登録の一覧から消えた時**（消した・同じ PC を登録し直した。「PC に登録し直してください」が、登録し直した後に残らない。`AppModel.forget` で、保存の後・②の手順の前）、の4つだけ（Android は、画面を開けた時に状態の文を PC の名前へ戻す。`setStatusText`）。**片付け ①②③ や、ほかの PC の出来事では消えない**（B の画面が開いても、A の「画面を開く」の帯は残る）。**「開き直す」のボタンは、この帯には付けない**。ボタンは上の表の 10 の行が出す（印が立っていて、10 の行が選ばれている間。**表示できない大きさの間は、5 の行が先に選ばれるので、出ない。印は残っているので、大きさが戻れば、また出る**）ので、帯の文が置き換わっても・消えても、開き直す入口は消えない。

**書きかけを消したことの知らせ（U4）**: 文は「安全のため、書きかけの回答と添付を消しました」。`app.showToast` で出す（下の一時の知らせと同じ 3秒）。出すのは、その PC の書きかけを鍵の片付けで捨てた後、その PC が**操作できるようになった時の1回だけ**。登録を外された時は出さず、印も消す。印は `Coordinator.draftsDropped` が持つ（PC ごとの印。鍵・認証の画面の表示には関係しない）。

**一時の知らせ（数秒で消える）**: 3秒で消える。次の知らせが来たら置き換える。**ただし、前の文を出してから1秒以内（時刻の差で比べる。ちょうど1秒を含む）に次の文が来たら、置き換えずに改行で足す**（**同じ文が来たら、足さずに、3秒だけ数え直す**。別の文を足した時も、3秒を数え直す。同じ出来事から続けて出る2つの知らせ = 時間切れと「保存できたか分かりません」、切れた時の回答の送り直しと「保存できたか分かりません」などが、片方に消されない）。**足すのは10件までで、超えたら古い文から落とす**（裏で覚える分も同じ。PC が送る文なので、数に上限を付ける）。裏へ回ったら消す。**裏にいる間（裏へ回る片付けの中と、戻る途中の `.inactive` を含む。7.6節「自動の認証」の (b)）に出そうとした知らせは、出さずに順に覚え、前面に戻った時に、1つの知らせにまとめて出す**（改行でつなぐ。同じ文は1つにまとめる。保存を確かめられなかったファイル・止めた録音。知らせを出す関数の中の1か所の決まり）。文は次のとおり。

| いつ | 文（特に書いていなければ Android と同じ。違うものは、その行に理由を書く） |
|---|---|
| ふつうに使っていて PC 側の画面が終わり、自動で開き直した | 「PC 側で画面が閉じました」 |
| 利用者が打った・送ろうとしたが、切れている | 「回線が切れています。再接続後に送り直してください」 |
| 同じく、鍵がかかっている | 「閲覧のみです。顔・指紋で操作再開してから送ってください」 |
| 同じく、今の送り先に、画面の番号が無い（開く応答待ち・「開き直す」が出ている・**表示できない大きさ = 画面が開いたままでも、送り先が無い**、のどれでも。見る値は ソースの `ScreenRouting.sendBlock` のコメントの1か所） | 「PC の画面が開いていないので、送れませんでした」（**Android と違う**: 「画面を再接続中です。少し待って送り直してください」は、待っても開かない時に合わない。3節の C23） |
| 同じく、送る列に**1通も**積めなかった（**64 KB で分けた途中から積めなくなった時は、出さない** = 送れた扱いで、欄を空にする。その時は接続が閉じていて、切断の帯が出る。**ファイルは、この表ではなく、上の「エラーの帯」の表の「ファイル」の行**。どの入口が出すかは、この節の「送れなかった時の知らせと認証」の表） | 「送信できませんでした。もう一度送ってください」（**Android と違う**: 「接続を確認して」は、接続に問題が無い時に合わない。3節の C23） |
| メニュー・ダイアログを進めていて、PC の返事が3秒無かった（画面を開き直した。7.6節） | 「PC の返事が無いので、画面を開き直します。映っている所を確かめてください」（Android には無い。Android は一覧を出し直す。**開けたかは見ない**: 端末が見えていない間なら、開くのは、見えるようになった時。遠いマシンを見ていた時は、手元のマシンに戻る） |
| メディアを開こうとしたが、置き場に無く、その PC が操作できない（置き場にあれば、閲覧のみでも開く。7.7節） | 「顔・指紋で開いて接続中にすると取得できます」 |
| メディアの取得を始められなかった（送る列に積めなかった） | 「通信中のPCに接続できませんでした」 |
| メディアの取得に失敗した | 「開けませんでした: <理由>」 |
| クリップボードが空で貼り付けた（追加のキーの「貼付」・長押しのメニューの「貼り付け」の両方） | 「クリップボードが空です」 |
| 回答の結果: 回答できた | 「回答しました」 |
| 同: ほかで回答された | 「ほかの窓口で回答されました」 |
| 同: 取り消された | 「判断待ちは取り消されました」 |
| 同: 期限が切れた | 「判断待ちは期限切れです」 |
| 同: そのほかの失敗（`sequence` 付きの `error` を含む） | PC の文（`message`）。無ければ「回答できませんでした」 |
| 同: SSH の再承認が要る（`reauth`） | PC の文（`message`）。無ければ「SSH の再承認が必要です」 |
| 同: 届いたか分からないまま、判断待ちが一覧から消えた | 「判断待ちは終わりました。この端末の回答が使われたかは、PC で確かめてください」 |
| 送ったファイルの保存の知らせ（`screen_file_saved`）が来る前に、その画面が片付いた | 「ファイルを PC に保存できたか分かりません。PC で確かめてください」 |
| **その判断待ちの**コメントの準備中・録音中・文字にしている最中に「回答する」を押した | 「話した内容を文字にし終わってから送ってください」（送らない） |
| 回答の結果: 届いたか分からない（`unknown`）。判断待ちは一覧に残っている | PC の文（`message`）。無ければ「保存結果を確認できません」（詳細には「保存状態を確認」が出る。`MainActivity.kt:198`） |
| 回答を送って結果を待っている間に、その PC との通信が切れた（再接続待ちに変わった時に1回） | 「接続が切れました。つながって認証すると、回答を送り直します」（Android は「再接続後に保存状態を確認してください」。iOS は、認証し直した後に同じ番号で自動で送り直すので、文を合わせた。`MainActivity.kt:179-183`） |
| コメントの準備中・録音中に、詳細を離れた（一覧へ戻る・別の詳細・パネルを閉じる・設定へ移る） | 「画面を移ったので、録音を止めました」（`MainActivity.kt:354`） |
| コメントの準備中・録音中に、新しい一覧で、その判断待ちがコメントを書けない物になった（`allow_text` が false・見出しだけ） | 「コメントを書けなくなったので、録音を止めました」（Android には無い。🎤 が消えて、録音を止める所が無くなるため） |
| 録音中・文字にしている最中に裏へ回り、前面に戻った | 「アプリから離れたので、録音を止めました」（戻った時に1回。`MainActivity.kt:733`） |
| 録音を止めたが、音が取れていなかった | 「録音できませんでした」（`MainActivity.kt:701`） |
| 文字起こしに失敗した（5秒で返らなかったときも） | 認識の部品の文。無ければ「文字起こしに失敗しました」（`MainActivity.kt:715`） |
| 声を聞き取れなかった（結果が空） | 「声を聞き取れませんでした」 |
| 録音中に電話などで音声が止められた | 「電話などで音声が止められたので、録音を止めました」（1回。途中の文は送らない）。止めるボタンを先に押していた時は、結果の文として「電話などで音声が止められました」（どちらの順でも、知らせは1回だけ） |
| 録音中に認識が失敗した | 認識の部品の文。無ければ「文字起こしに失敗しました」（録音を止める。途中の文は送らない） |
| 日本語の音声認識のモデルを取りに行った | 取得中は「日本語の音声認識を準備しています。終わったら、もう一度 🎤 を押してください」。できた時は「日本語の音声認識の準備ができました。🎤 を押すと録音できます」。取れなかった時は「日本語の音声認識を準備できませんでした。通信できる所で、もう一度 🎤 を押してください」（録音は始めない） |
| スペースの一覧の間に、声が文字になった（送れる時だけ。「確かめてから送る」が入の時は出さない） | 「スペースの一覧が開いているので、声の文字を入力欄に入れました」 |
| スペースの一覧の間（声の途中で、入力欄が残っている時）に「送信」・⏎ を押した | 「スペースの一覧を閉じてから送ってください」（送らない） |
| PC の登録が終わった | 「<名前> を登録しました」（QR の時は、出して、PC の一覧のシートを閉じる。`Pairing.kt:60`） |
| 今見ている PC の、顔・指紋で開いた時間が切れた（E9・E11） | 「顔・指紋で開いた時間が切れました」（Android は「接続が切れたか、顔・指紋で開いた時間が切れました」。iOS は切断を別の帯で出すので、後ろ半分だけ。`ScreenActivity.kt:1216`） |
| キーの無い `error` のうち、`later` の返事・ファイルの保存の失敗・`stale beat` と `permission denied`（待っているファイルがある時）。分け方は 7.6節「キーが無い `error` の分け方」 | 「PC 側: <message>」 |
| その詳細で、写真・カメラを読み込んでいる間に「回答する」を押した | 「写真を読み込み終わってから送ってください」（送らない） |
| 送るファイルが大きすぎる | 「20 MB までのファイルを選んでください」（`ScreenActivity.kt:1028`） |
| メディアの取得中に通信が切れた | 「開けませんでした: 接続が切れました」（`DecisionService.kt:347`） |
| HTML のビューアでリンクを押した | 「安全表示のため外部リンクは開きません」（**ビューアの中に出す**。下の「ビューアの中の知らせ」） |
| ビューアで共有を押したが、期限が切れていた | 「ファイルの期限が切れました。もう一度開いてください」（ビューアの中に出す） |
| ビューアで共有を押したが、写しを作れなかった（空きが無いなど） | 「共有するファイルを作れませんでした」（ビューアの中に出す） |

打った文字は、送れたときだけ入力欄から消す（送れなかったら残す。`ScreenActivity.kt:770`）。元: `ScreenActivity.kt:978, 985, 1226-1244`、`MediaOpener.kt:67, 106, 113`、`MainActivity.kt:193-199`。

**送れなかった時の知らせと認証**（入口ごと。**正は、この表**。ソースのコメントは、ここを参照する）。「知らせ」= 「一時の知らせ」の表の、理由に当たる文（切れている・鍵がかかっている・画面の番号が無い・列に積めなかった）。「認証」= 鍵がかかっている時に、知らせに続けて、認証を始める（7.6節「自動の認証」）。**`ScreenSession.input` を呼ぶ入口では、その戻り値で決まる**（`input` を呼ばずに終わる条件は、その行の中に書く。戻り値の意味は、`RULES.md` の `ScreenSession.InputResult`）: **`.sent`** → 出さない。**`.held`**（PC のメニュー・ダイアログが出ている間も、進めている間も）→ どの入口も、知らせも認証も出さない（例外は、声の文字の行だけ）。**`.failed`** → この表。**表に無い入口は、知らせも認証も出さない**。ファイルの失敗（読めなかった・送れなかった）は、「エラーの帯」の表の「ファイル」の行。利用者が1回ずつ押していない物（くり返し・慣性・自動応答）は、出さない（`ScreenActivity.kt:1221-1245` の `userInitiated`）。

| 入口・送れなかった条件 | 知らせ | 認証 | 送れなかった物 |
|---|---|---|---|
| 入力欄の Return・いつも出ている段の ⏎（`.failed`） | 出す | 出す | 入力欄に残す（認証の後に、自動では送らない） |
| 追加のキーで、PC へ送るキー（貼付も）の、最初の1打（押した時・離した時・上へはじいた時に打つ物。`.failed`） | 出す | 出す | 残さない。**押した時と打つ時で、送り先が違えば、何もしない**（`input` を呼ばない。知らせも認証も出さない。ソースの `ExtraKeysModel` の頭のコメント）。貼付で、クリップボードが空なら「クリップボードが空です」だけ（`input` を呼ばない）。**いつも出ている段の ⏎ は、送り先の確認だけを、この行の決まりで行い、その後は、上の行に従う**（文字を残す。出し入れする段の ⏎ は、この行） |
| 追加のキーの文字を、編集している入力欄へ入れた時（`input` は呼ばない） | 出さない | 出さない | 入力欄に残る（送るのは、欄の Return・⏎。上の行のとおり） |
| ≡（F12。`.failed`） | 出す | 出す | 残さない（追加のキーの最初の1打と同じ扱い） |
| 入力欄に打った1文字（修飾キーが待っている時。`.failed`） | 出さない | 出さない | 欄に残る。修飾キーも残る（打つたびに認証が出るのを避ける。続けて ⏎ を押せば、上の行のとおり、理由が出る） |
| 追加のキーのくり返しの、2打目から（`.sent` でない） | 出さない | 出さない | くり返しを止めるだけ（`RULES.md` の `ExtraKeysModel.touchDown`） |
| 外付けキー（最初の1打も、くり返しも。`.sent` でない） | 出さない | 出さない | 同上（`hardwareDown` のコメント。Android と同じ = `ScreenActivity.kt:424, 847`） |
| 📎（選び始める時に、送れない状態 = `FileSendModel.begin()` が nil。`input` は呼ばない） | 出す | 出さない（7.6節「自動の認証」の (a) の ③ に、ファイルは入っていない。Android の `pickFile` も鍵を見ない） | 選ぶ画面を出さない。選んだ後に読めなかった・送れなかった時は、上の「エラーの帯」の表の「ファイル」の行 |
| 声の文字（`.sent` でない。始めた時の送り先が無い・無効になっていて、`input` を呼ばない時も） | 出す（`.held` でも） | 出す | 入力欄の末尾に足す（7.0節「送り先の固定」）。**「確かめてから送る」が入の録音では、この行の知らせも認証も出さず、欄へ足すだけ**（7.3節） |
| 端末のタップ・ダブルタップ（`.sent` でない。送り先が無くて、`input` を呼ばない時も） | 出さない | 出さない | — |
| 長押しのメニューの、PC へ送る項目（クリック・ダブルクリック・右クリック・貼り付け） | 出さない | 出さない | —（送り先が無い時は、項目を出さない。写真・ファイルは、📎 の行） |
| 引きずりと慣性（スクロール。`.sent` でない。送り先が無い時も） | 出さない | 出さない | その操作を終える（次に指を置くまで、送らない） |
| 端末の自動応答（`terminalReply`・`cellSizeChanged`。`input` は通らない） | 出さない | 出さない | — |

**回答の状態ごとの操作**（詳細の画面。`AnswerStatus` の全部の値。元: `MainActivity.kt:471-488, 499-500, 518-521, 528-529, 688-695, 873-880`。Android は、送信番号を持つ間、選択・コメント・添付・録音を止める）:

| 状態 | 選択肢・コメント・添付を変えられるか | 回答のボタンの文言 | 押せるか | 押すと起きること | コメントの録音を始められるか | 「あとで」を押せるか |
|---|---|---|---|---|---|---|
| 送っていない（`.idle`） | ○ | 「回答する」など（選んだ数で変わる。`answerLabel`） | 操作できるとき（**選択の条件は付けない**。`MainActivity.kt:529`。選択・コメント・添付の全部が空なら、アプリは送らずに「回答が空です」を出す。送信待ちは作らず、下書きは残す。PC が同じ文を返した時（古い版の PC など。今の PC は sequence 付きの `error` で返す）も、その文を出す） | 回答を固めて送る（新しい `sequence`） | ○ | 操作できるとき |
| 失敗した（`.failed`。下書きは、その時に持っている物のまま） | ○ | 同上 | 同上 | 同上（新しい `sequence`） | ○ | 操作できるとき |
| 送信中（`.sending`） | × | 「送信中」 | × | — | × | 操作できるとき |
| 再接続待ち（`.awaitingReconnect`） | × | 「送信待ち」 | × | —（認証し直した後に、同じものが1回送られる） | × | 操作できるとき（ふつうは切れているので押せない） |
| 利用者の確認待ち（`.unknown`） | × | 「保存状態を確認」 | 操作できるとき | 7.0節「送信待ちの状態と出来事」の表の「保存状態を確認」の行（新しい回答は作らない。Android も、送れなければ知らせを出すだけ） | × | 操作できるとき |
| 回答できた（`.answered`。結果は来たが、一覧からまだ消えていない間） | × | 「回答しました」 | × | —（**もう一度押しても、2通目は出ない**。この状態を消す所は、7.0節「送信待ちの状態と出来事」の表の下） | × | × |

鍵がかかっている・閲覧のみのときは、状態に関係なく、変えられず・押せない。**PC ごとの状態だけでなく、その判断待ちの項目も見る**: その項目が「見出しだけ」（本文がまだ届いていない）または「閲覧のみ」（切れた後に残した表示）の間は、**その PC が操作できても**、変えられず・押せない（回答・「保存状態を確認」・「あとで」・録音・写真の全部。**閉じた・別の判断待ちに替えた後の、前の詳細からも同じ**。つなぎ直して認証が通った直後 = `operate_ok` の後で、新しい `snapshot` がまだ届いていない間を含む。`hub.go` は `operate_ok` と `snapshot` を別々に送る）。**判断待ちを見出しだけで出す（鍵の表示）のは、その PC の本文が読めないとき（7.7節の1つの判定）、または、その項目が「見出しだけ」のとき。一覧の行と詳細が、同じ1つの判定を使う**（切れて残した本文 A が読める PC に、つなぎ直した後の `notice` で新しい判断待ち B が届いたとき、B は見出しと「顔・指紋で開く」だけ。A は本文を閲覧のみで出す）。送信待ちがあって「送った時の中身」を出している間は、今までどおり。**その判断待ちのコメントの準備中・録音中・文字にしている最中は、「回答する」を押しても送らず**（PC の画面への録音や、ほかの判断待ちの文字起こしでは止めない。録音の持ち主は `VoiceModel` が公開する。7.3節）、「話した内容を文字にし終わってから送ってください」と知らせる（文字が入る前の回答を固めない。`MainActivity.kt:875`）。文字になってコメントに入った後に、もう一度押す。**同じ形で、その詳細で選んだ写真・撮った写真の読み込み中も、「回答する」を押しても送らず**、「写真を読み込み終わってから送ってください」と知らせる（写真が入る前の回答を固めない）。読み込みが終わった・失敗した・片付けで解ける（選ばずに閉じた・撮らずに閉じた時は、読み込み中にならない）。両方に当たるときは、録音の文を出す。詳細を閉じて開き直せば、前の読み込みは捨てられるので、止まらない。

**回答の結果の知らせ**（E13）: `AnswerTracker` が、PC と `sequence` の両方が合った結果だけを受け入れて、その結果を返す。`Coordinator` が、返ってきた結果ごとに**1回だけ**一時の知らせを出す（同じ結果がもう一度届いても、2回目は出ない: `answered` などは送信待ちがもう無く、`unknown` の後は、確認待ちの間の結果を受け入れない = 7.0節「送信待ちの状態と出来事」の表）。**`unknown` のときだけ、知らせの前に「一覧を受けた後の整理」を行う**: その判断待ちが一覧に残っていれば PC の文を出し（詳細には「保存状態を確認」が出る）、今の世代の `snapshot` を受けていて一覧に無ければ、下の「一覧から消えた」の文だけを出す（PC の文は出さない = どちらか1つ）。一時の知らせは置き場所の決まり（6.1節）で出るので、**パネルが閉じた後も、PC の画面の上に残り 3秒まで見える**。

- **`reauth`（SSH の再承認が要る。`internal/bridge/android/registry.go:853-882`）は「受け入れた結果」**: 送信待ちを解き（状態は「送っていない」に戻る）、**下書きは残し**、PC の文を一時の知らせに出す。**アプリは送り直さない**（つなぎ直した後も。再試行は bridge が自分で行う。`registry.go:1030-1088`）。詳細の `reauth_url` と `retry_error` の表示は、今までどおり一覧の中身から出す。bridge の再試行が後で成功すると、判断待ちが一覧から消えるだけで、「回答しました」は出ない（Android と同じ）。
- **届いたか分からない（`unknown`）まま、その判断待ちが一覧から消えたとき**（bridge は、回答済みと分かっても、それが今回の送信かを特定できないことがある。`registry.go:1009-1017`）: その PC が**今の世代の `snapshot` を受けていて**、その一覧に判断待ちが無ければ、送信待ちと下書きを解き、詳細を閉じ、「判断待ちは終わりました。この端末の回答が使われたかは、PC で確かめてください」を一時の知らせに出す（`unknown` が先でも、一覧から消えるのが先でも同じ）。一覧に残っている `unknown` は、今までどおり「保存状態を確認」。**確認待ちの行は作らない**。Android は詳細を開いたまま残すが、一覧へ戻ると確認へ戻る道が無い（12章 A12）。
- **閉じる判定は1つ**: 判断待ちの一覧が変わった時（`notice`・`snapshot` を入れた後）と、回答の結果を受け入れた時の**どちらでも**、`Coordinator` が同じ1つの判定（`DecisionsPanelModel.decisionsOrAnswersChanged`）を呼ぶ。「このパネルを開いている間に、この端末の回答が `answered` になった」（`answeredHere`。`MainActivity.kt:191`）は `DecisionsPanelModel` が持つ。**パネルを閉じた時に false に戻し、閉じている間に届いた結果では立てない**（だから、開いた時は、いつも false）。パネルの開閉をこのモデルに伝える口は1組だけで、**パネルを出す・しまう印を変える所は、1つの入口（`AppModel.setDecisionsShown`。ベル・シートを下げた・設定へ移る・自動で閉じる、の全部）を通り、値が実際に変わった時だけ伝える**（幅が変わってシートと横の欄が入れ替わるだけでは、伝えない）。例: 2件のうち1件に答えてパネルを手で閉じ、開き直した後に、残りの1件がほかで回答されても、パネルは自動で閉じない。判定の中身: (1) **開いている詳細に、出す中身が無ければ、詳細を閉じる**（判断待ちが一覧に無く、送った時の中身も無い。**回答の状態は見ない** = 送信待ちが残っていても、中身が ②③ で消えていれば閉じる。別の判断待ちの詳細は閉じない）。(2) `PanelClose.afterAnswer`（`answeredHere`・残りの件数・送信中の件数・設定が出ているか）が true なら、パネルを閉じる。**「一覧から消える → `answered`」「`answered` → 一覧から消える」のどちらの順でも、2つ目が来た時に閉じる**（後の順では、結果が来た時点の残りがまだ1件なので、その時は閉じない）。
- **一覧を受けた後の整理は1つの関数**（`AnswerTracker.reconcile`。呼ぶのは `Coordinator`。その PC が今の世代の `snapshot` を受けているときだけ。**回答の結果を受け入れた後は、変わったのはその1件だけなので、同じ決まりをその1件にだけ使う** = `endRemoved(id:)`。結果ごとに一覧・下書きの全部を調べ直さない。一覧の id の集合 `DecisionStore.ids` は、一覧が変わった時にだけ作る）: 今の一覧に無い判断待ちについて、**送信待ちが無ければ、下書き（選択・コメント・添付の画像）と表示用の状態を消す**（`MainActivity.kt:204-214`。例: コメントや画像を用意している間にほかで回答された。`reauth` で下書きを残した後に bridge の再試行が成功した。対象が消えて `sequence` 付きの `error` が返り、下書きが残っている）。**届いたか分からない（`unknown`）ものは、送信待ちを解いて、終わりの知らせを出す**（結果の知らせとの順は、7.6節 E13・E13a の行）。送信中・再接続待ちの固めた回答は残す（結果が来るまで持つ）。
- **順**: (1) 一時の知らせを出す → (2) 上の判定（詳細を閉じる → 最後の1件ならパネルを閉じる）。**送る前に、ほかで回答されて一覧から消えた判断待ち**を開いていたときは、知らせは出さず、詳細を閉じて一覧に戻る（S17a）。

**保存できなかったとき**: PC の登録・削除で一覧を保存できなかったら、操作したシートの中のいちばん上（外す・並べ替えは PC の一覧、貼り付けでの追加は「接続情報で追加」）に「PC の一覧を保存できませんでした。もう一度試してください」（何も変わっていないので、同じ操作をもう一度できる）。QR での登録の最後（`paired` が届いた後）に保存できなかったら、「PC の登録を保存できませんでした。PC 側でこの端末の登録を消してから、もう一度登録してください」（PC 側には登録が残っているため）。同じ所で、登録に使った鍵を、今の鍵と同じだと確かめられなかったら（違う = 登録の途中で鍵を作り直した・無い・読めない、のどれでも同じ。見る所は `RULES.md` の `PairingModel.confirmPC`）、保存せずに「登録に使った鍵を確認できませんでした。PC 側でこの端末の登録を消してから、もう一度登録してください」（守るのは「古い鍵で始めた登録を、iOS の一覧に保存しない」だけ。bridge は保存してから `paired` を送るので、PC 側には登録が残りうる。`internal/bridge/android/hub.go:595-636`）。

**確認・案内・見出しの文言**（Android と同じ文は、元の行を書く。一時の知らせでないもの）:

| 所 | いつ | 文 | 元 |
|---|---|---|---|
| PC の一覧 | PC を外す前の確認（行を左へはじいて出る「外す」を押した時） | 題「<名前> を外しますか？」、文「この端末から <名前> の登録を消します。PC 側の登録も外すには、PC で devices と revoke を実行してください。」、ボタン「外す」「やめる」（「やめる」では何も変わらない） | `MainActivity.kt:762-767` |
| 設定 | 鍵を作り直す前の確認（失敗したままの「もう一度」では出さない: 前の作り直しで、もう全部切れている） | 題「この端末の鍵を作り直しますか？」、文「すべての PC で登録し直すまで、この端末から操作できなくなります。書きかけの回答も消えます。元には戻せません。」、ボタン「作り直す」「やめる」（「やめる」では何も変わらない）。「鍵を作り直す」のボタンは、「コピー」と押し間違えないように、設定のいちばん下の別の組に置き、QR の登録の途中は押せない。設定を閉じたら、確認の印も消す | —（Android には確認が無い） |
| PC の一覧 | PC の行の2段目（名前の下） | 「未接続」（切れている・つなぎ中）、「操作できる」、「顔と指紋で開く前」（握手が済んで、操作できない）。判断待ちがあれば、件数を続ける。Touch ID の端末でも、同じ文 | `MainActivity.kt:751` |
| 接続情報で追加 | 使い方の案内 | 鍵の1行の上に「この1行を PC の持ち主へ送ります。秘密鍵はこの端末から出ません。」、欄の上に見出し「返ってきた接続情報」 | `MainActivity.kt:773` |
| PC を追加 | 使い方の案内（QR） | iOS: 「1. 中継の設定が済んだ PC のターミナルで、次を実行します。」の下に命令（`PairingCopy.command`）、「2. 出た QR を、この端末で読みます。」の下にボタン「QR で PC を追加」、「3. PC の名前と鍵の指紋を確かめてから、この端末に出る6桁を PC に打ちます。」（メニューの名前は書かない。標準メニューの設定では出ないため）。Android の元の文: 「PC の ikesu で [menu] → Android pairing QR... を開き、表示された QR を読んでください。」 | `MainActivity.kt:800` |
| 接続情報で追加 | この端末の鍵の指紋 | 鍵の1行の下に指紋を出し、「PC は登録した鍵の指紋を出します。同じ指紋なら、途中で差し替えられていません。」 | `MainActivity.kt:777-779` |
| 設定・PC を追加・接続情報で追加 | 鍵を作れない（端末に顔・指紋が登録されていない） | 「設定アプリで Face ID / Touch ID を登録してください」 | `MainActivity.kt:785`、`Pairing.kt:35` |
| 設定・PC を追加・接続情報で追加 | 鍵を作れない（ほか） | 「鍵を作れませんでした。もう一度」 | — |
| 登録 | カメラが許可されていない | 「カメラが許可されていません。設定アプリで、ikesu のカメラを許可してください。」とボタン「設定アプリを開く」 | `MainActivity.kt:801-816`（文は iOS で足した） |
| 登録 | この端末では読み取れない | 「この端末では読み取れません。貼り付けで登録してください」 | — |
| 登録 | 読み取りを始められなかった・読み取りの途中で使えなくなった | 「QR の読み取りを始められませんでした。貼り付けで登録してください」 | —（文は iOS で足した。`DataScannerViewController.startScanning()` は投げる・途中で使えなくなると知らせが来る = `VisionKit.swiftinterface`） |
| 登録 | 6桁の画面 | 「PC の端末に、次の6桁を打ってください。」、6桁（3桁ずつに分ける）、「打つと登録が終わります。」。ボタンは「やめる」だけ | `Pairing.kt:46` |
| 登録 | 途中で接続が閉じた | 「登録できませんでした: <理由>」。理由は、PC が閉じた =「PC が登録を終わらせました。QR をもう一度出してください」、期限 =「PC から返事がありません」、401 =「この QR は使えません。PC でもう一度出してください」、ほか（bridge が居ない・取り消し・回数の制限・理由不明など）=「接続が切れました」。**接続が閉じる前の失敗も同じ形で出す**: 接続を作れなかった（URL・鍵を用意できない）=「接続を準備できませんでした」、`paired` の中身が不正 =「PC の返事を読めませんでした」、PC から `error` が届いた = PC の `message`（無ければ「接続が切れました」） | `Pairing.kt:65-69`（理由の文は iOS で足した） |
| パネル | つながっていない PC がある | 一覧の上に「未接続: <名前>、<名前>」（一覧の順。全部つながっていれば出さない） | `MainActivity.kt:216, 233, 362` |
| 詳細 | コメント欄の案内 | 見出し「コメント（任意）」、薄い文字「コメントを入力」 | `MainActivity.kt:497-499` |
| 詳細 | 添付の写真を読めなかった | 添付の欄の下に「画像を開けません」 | `MainActivity.kt:919-922` |
| 詳細 | カメラが許可されていない（「カメラで撮る」を押した時） | 撮る画面を出さずに、添付の欄の下に「カメラが許可されていません。設定アプリで、ikesu のカメラを許可してください。」（登録の画面と同じ文。ボタンは出さない） | iOS だけ |
| 詳細 | 添付の写真が 20 MB を超える | 足さずに、添付の欄の下に「画像は1枚20MBまでです」 | `MainActivity.kt:922` |
| 詳細 | 添付が4枚を超える | 4枚付いている間は「写真を選ぶ」「カメラで撮る」を押せない。複数を選んで4枚を超えた分は足さず、添付の欄の下に「画像は4枚までです」 | iOS だけの文（Android は黙って戻る。`MainActivity.kt:906`） |
| 詳細 | メディアの行の大きさ | 名前の後ろに「 (1.2 MB)」「 (340 KB)」「 (12 B)」。0 以下・無ければ出さない | `MainActivity.kt:540-545` |
| PC の画面 | 上の帯の PC 名 | 最後の画面を残して帯を出している間（上の表の 6・8 の行）は「<PC の名前>（閲覧のみ）」。画面の中央に文を出している間は、読む画面が無いので「<PC の名前>」だけ | `ScreenActivity.kt:285-300` |
| PC の画面 | PC の一覧 | 2段目に、つながり方（「操作できる」「顔と指紋で開く前」「未接続」）と判断待ちの件数。最後の行は「PC を追加」。行は長押しで並べ替えられる（「上へ移動」「下へ移動」の支援機能付き）。題の帯の右上に「設定」（歯車。台数に関係なく出す）。0台の時は「まだ登録した PC はありません。」の1行 | `ScreenActivity.kt:346-360` |
| PC の画面 | 📎 | 「写真（カメラロール）」「ファイル（ファイラー）」の2つから選ぶ | `ScreenActivity.kt:994` |
| PC の画面 | 送る写真・ファイルの名前 | 元の名前（ファイルは表示名。写真は `NSItemProvider.suggestedName`。「IMG_0111」のように拡張子なしで届くので、渡される中身の種類の拡張子を付ける）。写真で元の名前が取れなければ「photo-<年月日-時分秒>.<種類に合う拡張子>」（PC はこの名前で保存し、そのパスを端末に打つので、拡張子が要る） | `ScreenActivity.kt:1022`（Android は、無ければ `file`） |
| PC の画面 | ファイルを送っている間 | 「「<名>」を読み込んでいます…」「画面が開いたら「<名>」を送ります…」「「<名>」を送っています…」 | `ScreenActivity.kt:1023, 1036, 1046`（1つ目は iOS で足した） |
| PC の画面 | 保存の帯 | 「<PC の名前> に保存しました」とパス | `ScreenActivity.kt:842` |
| PC の画面 | ikesu のメニュー | 題名が空なら「メニュー」。閉じるボタン「閉じる」。絞り込みの欄の案内「絞り込み」 | `ScreenActivity.kt:921-934` |
| PC の画面 | ikesu のダイアログ | 決定のボタンは合図の `confirm`。**空なら、決定のボタンを出さない**（Android は「OK」「続ける」で埋める = 947。PC の側で、`confirm` が空のダイアログは Enter が効かない: 削除中の進み具合・暴走検知。押せると、合図が来ずに3秒で画面が開き直り、削除が途中で止まる。 Go で確かめた）。取り消しは `cancel`（空なら「やめる」） | `ScreenActivity.kt:947, 956` |
| PC の画面 | ペインの文字 | ボタン「折り返しをつないでコピー」「画面の改行を残してコピー」（Android の題は「すべてコピー」「元のままコピー」） | `TerminalLongPressMenu.kt:58-75` |
| PC の画面 | 読み上げの名前（VoiceOver） | ≡「スペース一覧」（特に大きい文字の時は、値に「スペース <名>」。狭い幅ではスペース名が見えなくなるため）、ベル「判断待ち」、取っ手「キーを開く」「キーを閉じる」、組の切り替え「<組の名前>のキーを出す」（例「記号と貼付のキーを出す」。Android には無い）、スペース名「スペース <名>」 | `ScreenActivity.kt:271, 430, 542, 831` |
| 判断待ちの詳細 | 読み上げの始め | 質問の見出し（鍵がかかっていれば鍵の見出し）。詳細1つにつき1回。鍵の状態が変わった時は、狭い幅（シート）の時だけもう1回。一覧の更新では動かさない（6.8節） | `DecisionPresentation.spokenStart`、`DecisionDetailView` の `spokenHeading` |
| ビューア | 取得中の表示 | 1行目にファイル名、2行目に「安全に取得中」と %（合計が分かる前は % を出さない）、「キャンセル」 | `MediaOpener.kt:73-92` |
| ビューア | 再生できない動画 | 「この動画はこの端末で再生できません」と共有のボタン | `VideoViewer.kt:84-101` |
| ビューア | 壊れた画像 | 「画像を開けませんでした」 | `MediaOpener.kt:131-135` |
| ビューア | 開く前に期限が切れていた | 「ファイルの期限が切れました。もう一度開いてください」（過ぎた分は置き場から消えているので、もう一度押すと取り直す） | iOS で足した |

**QR・接続情報を断った理由**（`PairingCode.parse`・`ManualLink.parse` が、理由の文を持つエラーを投げる。画面は、その文をそのまま出す。元: `Machines.kt:40-47, 57-63`）:

**上の行から順に調べ、最初に当たった行の文を出す。**

| 条件 | QR | 接続情報 |
|---|---|---|
| JSON でない・要る項目が無い・`v` が 1 でない（接続情報は `kind` が `ikesu-link` でない） | 「この QR は ikesu のペアリング用ではありません」 | 「ikesu の接続情報ではありません」 |
| 中継の URL が `wss` でない・ホストが無い・利用者の情報や問い合わせが付いている | 「中継の URL は wss:// で始まる必要があります」 | 同じ |
| 中継の URL が、決まり（`RelayURLPolicy`。パスが空か `/` など。`ws://` は、試験用に許した loopback のほかは、いつも上の行に当たる）に合わない（iOS で足した条件） | 「この中継の URL は使えません」 | 同じ |
| `room`・`bridge`・`pairing`・`secret`（接続情報は `device`）の長さが違う・正規の base64url でない | 「QR の中身の長さが合いません」 | 「接続情報の中身の長さが合いません」 |
| `tag` が小文字の16進 64桁でない | 「QR のタグが不正です」 | 「接続情報のタグが不正です」 |
| 期限が切れている | 「この QR は期限が切れています。PC でもう一度出してください」 | —（期限は無い） |

**ビューアの中の知らせ**: ビューアは全画面で出るので、置き場所の決まり（6.1節）で出す一時の知らせは、その裏に隠れる。ビューアを開いている間に、ビューアの操作から出る知らせ（リンクを断った時と、共有の写しを作れなかった時）は、`ViewerModel` が1つ持ち、ビューアの枠（`ViewerHost`）が、ビューアの上に3秒出す。

**判断待ちの見せ方の細かい決まり**（Android と同じ。元は 3.2節の表の行）: 赤くないコマンドの行は2行で省略し、赤い行は全文を出す。理由・注記・警告は値だけを出し、コマンドは赤・等幅。単一選択は、選んでいるものをもう一度押しても外れない。`group` の行は、行を押すと今出ている選択肢を選び、行の中のボタンで選択肢を行の下に開き、別の値を押すと、その値を選んで閉じる。選択肢の行の中は、リンクにも文字選択にもしない（行を押しやすくする）。`allow_text` が false の判断待ちは、コメント・🎤・添付の全部を出さない。**途中で false に変わった時は、書きかけのコメントと写真を、下書きに残したまま、新しい回答には入れない**（画面に出ていない物を送らない。固めた後の回答を送り直す時は、固めた中身のまま）。一覧から消えた判断待ちの詳細は、**送った時の中身が残っていれば**、それで出す（②③ で中身が消えた後は、送信待ちがあっても、詳細を閉じる = 上の「閉じる判定は1つ」。`AnswerTracker` が、送信待ちと一緒に持つ。`MainActivity.kt:246, 880`）。

**起動できなかったとき**（保存先を用意できない。4章）: 接続もモデルも作らず、画面の中央に「保存先を用意できませんでした。端末の空き容量を確かめて、アプリを起動し直してください」と、エラーの短い文を出す。ボタンは無い。

**回答の状態ごとの操作（U3）。** 再接続待ちの題は「送信待ち」（結果を待つ「送信中」とは別）。行の印は、鍵のかかった行には出さず、送信中・送信待ち・確認待ち・回答しました、の順に、下書きの「書きかけ」より先に出す。触感は、受け入れた結果（回答しました・失敗）の後の1回だけ。送った時・確認待ち・ほかの結果では鳴らさない。
巡回の文（6.1 の入口と位置）: 「N件を順に見る」「続きを見る（残り N件）」、位置「N / M」（読み上げ「M件中 N件目」）。巡回中の詳細で、今の質問でない時は位置を出さない。

### 判断待ちの一覧の文（U6）

- **行の経った時間**: 行の場所の右端に「たった今」「N分前」「N時間前」「N日前」を出す（1分未満は「たった今」。作成時刻が無い・0 以下・今より1分を超えて未来の行には出さない）。文は画面を描く時に作り、1分ごとに描き直す（行ごとに、作成時刻からの1分の刻み）。場所の文は、全文のまま、別の文字として出す（時刻は場所の文に足さない）。
- **作成時刻**: PC が notice で送った `created_unix_ms` だけを使う（iOS が受けた時刻は入れない）。一覧から消えた判断待ちの時刻は消す（同じ id がもう一度来ても、時刻が無ければ出さない）。外した PC の分は全部消す。snapshot・鍵・閲覧のみでは、同じ id の時刻を変えない。
- **書きかけ**: 下書きが残っている行（鍵がかかった行は、下書きが消えるので出さない）に「書きかけ」を出す。
- **0件の文**: 全部の PC がつながっている・0台は「判断待ちはありません」。一部だけつながっていない は「接続済みの PC に判断待ちはありません」。1台もつながっていない は「まだ判断待ちを確認できません」。どれも、つながりの判定は未接続の表示（PC の画面の「（未接続）」）と同じ物。

### 10分後の知らせの文（番号 7・S1）

- 予約できた: `10分後（14:32）に、この端末で知らせます。時刻を押すと取り消せます`。要約がオンなら、改行して `通知の要約がオンなので、遅れる事があります`。
- 取り消した: `知らせを取り消しました`。
- 断られている: `通知が許可されていません。設定アプリの「通知」→「ikesu」で許可してください`。
- 失敗: `知らせを予約できませんでした`。
- 出さない: 自動で消えた時（鳴った後）と、通知の「もう10分後」で予約できた時。
- 裏へ回っている間に予約が済んだ時も、予約できた文は出さない（前面へ戻った後に、鳴った後の通知へ「知らせます」と読めるため）。
- 予約の表示と取り消しは詳細だけ。鍵がかかっている間は取り消せない（鳴っても1回・固定の文）。一覧には予約の表示を出さない。

### 6.8 判断待ちの詳細（回答のバー・読み上げ）

**長い質問の目次（U11）**: 鍵がかかっていない質問で、目次の項目が3種類以上、かつ部品が8つ以上の時だけ、見出しの下に出す（`DecisionOutline.entries`）。項目は「注意」（警告の権限・危険な行・警告の部品の数）・「コマンド」（承認の単位と単独のコマンドの数）・「資料」（0件なら出さない）・「選択肢」・「コメント」。押すと、その見出しへ飛ぶ（折りたたまず、省かず、順も変えない）。読み上げの焦点（VoiceOver だけ。ほかの支援機能の焦点は動かさない）も、その見出しへ移す。質問の見出しには、この焦点は付けない。鍵が替わった時は、目次の焦点を先に捨てる。並べて入らない時は次の行へ折り返す。「視差効果を減らす」の時は、動かさず位置だけ替える（失敗の文へ動く時も同じ）。

**回答のバー**（`AnswerBar.pinned`、`DecisionDetailView`）:

- **下に固定する**のは、文字がアクセシビリティの大きさでなく、見えている高さ（キーボードを除く。バーの外側で測る）が 400pt 以上のとき。固定はバー（`safeAreaInset`。地は不透明で、パネルの地と同じ色）に置き、そうでなければ本文の末尾に置く。**ボタンは、どちらか片方だけに出す**（両方に出すと、二重に押せる）。
- **`safeAreaBar`・`scrollEdgeEffectStyle`・`scrollEdgeEffectHidden` は使わない**（`AppSourceRulesTests` が見る）。理由: `safeAreaBar` に自動で付く「スクロールの端をぼかす効果」は、キーボードが閉じる動きと重なると、同じ層で動きが2回始まって1回しか終わらない事がある（iOS 27.0 のシミュレータで測った）。画面は正しいが、XCUITest は「動きが終わった」の合図を待ち続けて止まる。効果を隠す指定（`scrollEdgeEffectHidden`）では止まり、`safeAreaInset` では、くり返し20回で効果の動きが0回・止まり0回だった。
- 固定しないとき、本文の末尾には、知らせ・取得の表示（メディアの進み・一時の知らせ）の高さ + 16pt の**余白**を入れる。理由: 知らせは本文の末尾に重なるので、余白が無いと、本文の一番下（回答のボタン）が知らせの下に隠れる。
- **余白は一度足したら、その詳細を閉じるまで減らさない**（大きい方の値だけを残す。値は詳細のモデルに持ち、画面の幅の区分が替わって作り直されても残る）。**記録するのは固定していない間だけ**（固定が外れた時に、その時の知らせの高さを記録する。知らせと横に重ならない時も、同じだけ余白を付ける）。理由: 知らせが消えた時に余白を減らすと、本文の長さが変わり、回答のボタンが動く。旧版で測ったところ、通常の大きさの文字で見えている高さ 300pt では、知らせが消えた時にボタンが 142pt 動き、アクセシビリティの大きさ（高さ 800pt）では 363pt 動いた。
- 選んだ内容の1行（`AnswerBar.summary`）は、送る中身と同じ下書きから作り、送っていない（`.idle`・`.failed`）時と、鍵がかかっていない時だけ出す。送信中・再接続待ち・確認待ち（`.unknown`）・回答できた後は出さない。選ぶ物が一覧にあって何も選んでいなければ「まだ選んでいません」。

**添付の画像の行**（`AttachmentSection`）: 写真ごとに 44pt の縮小を作り、画面のメモリの上にだけ置く（ファイルに書かない）。縮小は、作り終えた時に `ThumbnailRule` で載せてよいかを確かめる（取り消された・詳細が今のものでない・鍵が掛かった・写真が無い・写真の中身が替わった、のどれかなら載せない）。作れない写真（壊れた画像など）は、場所に `photo` の記号を出し、「外す」は押せる。見出しは「画像 N / 4枚」。
- 「外す」で外した1枚は、その場所に「画像を外しました」と「元に戻す」の行を出す（直前の1枚だけ）。「元に戻す」は、4枚未満で、編集できる時だけ押せる。元の場所へ戻る。

**読み上げ**（VoiceOver。`DecisionDetailView`・`DecisionPresentation.spokenStart`・`partKeys`）:

- 判断待ちを開くと、読み上げの焦点は質問の見出し（鍵がかかっていれば鍵の見出し）へ入る。**詳細1つにつき1回**。鍵の状態が変わった時は、**狭い幅（シート）の時だけ**、もう1回入る（広い幅は PC の画面と横に並ぶので、読んでいる所を動かさない）。**一覧の更新・幅の変化では動かさない**。既定の焦点（`accessibilityDefaultFocus`）は使わず、`@AccessibilityFocusState(for: .voiceOver)` の明示の代入だけで動かす（スイッチコントロールなどの焦点まで動かさないため）。
- 部品の並びの名前（`partKeys`）は、見出しは `heading` で固定し、権限の行は見出しの文字（`permission:コマンド#0`）、警告はその文（`warning:<文>#0`）を種類に入れ、ほかは「種類#その中の番号」。閲覧のみの帯や質問のラベルが増えても、同じ部品は同じ名前のまま。コメントの欄は、部品の並びとは別に置くので、同じ実体のまま残る。
- コマンドと変数の行は `speechAlwaysIncludesPunctuation()` で記号も読む（`--`・`|`・`$`・引用符）。SSML と Markdown は使わない。

**回答のバーの3つのボタン（番号 7）。** 「回答する」「あとで」「10分後」。横に入れば横に並べる。入らなければ「回答する」の下に「あとで」「10分後」を並べる。最大の文字で、その2段目も入らない時だけ、縦に3つ積む（その時もバーが端末の半分を超えるなら、「固定しない」の決まりに任せる）。「10分後」は、予約が無ければ `10分後`、予約があれば時刻（`14:32`）と出す。読み上げは全文（`10分後に、この端末で知らせる`・`14:32 の知らせを取り消す`）。聞いている間・回答済みは押せない。鍵のかかった詳細には出さない。**押せるのは、今も一覧にある質問だけ**（送信の後で一覧から消えた質問は、通信が切れていても予約しない）。予約済みの取り消しは、いつでもできる（`ReminderModel`・`DecisionDetailModel.canRemind`。押した時と画面の `.disabled` が同じ1つを見る）。押しても、PC へは何も送らない。詳細は閉じない。「あとで」には読み上げの補足を付ける。順に見ている間（この詳細が巡回の今の質問）は `PC に伝えて次へ進みます`、それ以外は `PC に伝えて一覧に戻ります`（`DecisionDetailModel.laterHint`）。

#### 6.7 の続き: 押せる知らせ（開いている間に来た質問）

- 新しい質問が一覧に入ったら（その PC で、基準の後に増えた `notify` が真の質問）、端末の下の端に「判断待ち: 〈見出し〉」（1件）または「判断待ち N件」（2件以上）と「開く」の行を5秒出す。文は `Arrival.line(readable:)`。**鍵のかかった一覧は、見出しを出さず件数だけ**。待っている知らせの質問に後から鍵がかかったら、見出しを消す（番号と時計はそのまま。`hideArrivalHeading`）。質問ごとに鍵がかかっていれば（PC は読めても、その質問が見出しだけ）、同じく見出しを出さない。送信待ち（`idle`・`failed` 以外）の質問は、鍵の片付けの後に同じ id が戻っても新着にしない。
- **出す条件**（出す時と、押した時の両方で見る）: `arrivalAllowed` = `canOpenDecisionsFromOutside && !inBackground && !covered`。PC の一覧が出ている間・広いパネルや設定が出ている間・覆いや別の面が動いている間（`frontBusy`）・裏にいる間・覆いの中（`covered`）は、出さない。
- 行は、知らせ・取得中（「キャンセル」）と重ねない（どちらかが出ている間は出さない）。覆い・選ぶ画面の間は出さない（押す時にも、`blocked` で見る）。**描く・読む・押すは、1つの値 `AppModel.visibleArrival(blocked:)`（`arrivalAllowed`・一時の知らせ・取得の準備・View の blocked）で決める**。短いシートが画面に残る間は blocked に入れ、閉じ終わった時に描き直す（`frontBusy` の UIKit 側は SwiftUI が見張らないため）。動画を開く準備の最中（確かめの間を含む。`ViewerModel.openingOrShown`）も、行を出さず、押しても開かない。
- 「開く」は `DecisionsPanelModel.openFromArrival(serial:blocked:)` を通す。番号が替わっていれば何もしない。押したら一覧を開き、知らせの質問が残っていれば、その詳細を開く（消えていれば一覧）。PC へは何も送らない。行の上の触れは受けて捨てる。行はフォーカスを取らない。
- 一時の知らせ（toast）が出ている間は、押せる知らせの5秒を数えない。知らせが消えてから5秒で消える（取得中の間は、今のまま数える）。**覆いの間は止める**（覆いが外れたら、5秒を始めから数え直す）。取得中・ビューア・短いシートの裏では進む。文は2行まで（末尾を省く）。「開く」の読み上げは「判断待ちを開く」、声の操作は「開く」でも動く。
- 読み上げは、行が出た時に**番号ごとに1回**（読んだ番号は `AppModel.takeAnnouncement` が覚える。画面を作り直しても読み直さない）。一時の知らせの間は読まず、知らせが消えて行が出た時に読む。覆いの間は読まない（覆いが外れて行が出た時に読む）。近道・通知から一覧を開いた時は、知らせを消す。切れた・つなぎ直した・鍵をかけた後の最初の一覧は、基準を入れるだけで知らせない。

## 6.9 アプリの外から（10分後の知らせ）

- 知らせは、この端末の中だけの通知（ローカル通知）。本文は固定の1文「あとで確かめる時間です」。入れるのは5つだけ（本文・音・カテゴリ・固定の識別子・時間の引き金）。題・副題・バッジは付けない。
- 通知のボタンは「開く」（前面へ。判断待ちの一覧を開く）と「もう10分後」（裏のまま。予約が済むまで戻らない）。回答・入力は無い。
- アプリが OS の返事を受ける前に止められると、片付いた質問の予約が1回鳴る事がある。
- 集中モードの間は鳴らない。通知の要約がオンだと、遅れる事がある。
- 近道「判断待ちを開く」（App Intent 1つ・言い方2つ）: 端末がロック中なら、解除してから一覧を開く。近道自体は ikesu の認証を始めない。起動時や復帰時の自動認証は、いつもどおり動く。引数・戻り値は無く、質問・PC 名・件数・id は渡さない。外から開く口は通知と同じ（`requestDecisionsFromOutside`）。設定・全画面・写真を選ぶ画面の上では開かない。ikesu の鍵は、開いた後の中身だけを隠す（近道の側で ikesu の認証は始めない）。

## 7. 安全上の約束

| 約束 | Android | iOS |
|---|---|---|
| 握手が終わるまで何も送らない・実行しない | `RelayLink.kt` | 同じ |
| 復号に1回でも失敗したら切る | `RelayLink.kt:103-106` | 同じ |
| 中身と操作は生体認証の後だけ | `Pairing.kt:87-121` | Secure Enclave の鍵の署名（7.4節） |
| 秘密鍵は端末から出ない | Keystore | Keychain（この端末だけ・同期なし）と Secure Enclave |
| 裏へ回ったらすぐ鍵をかける | `DecisionService.kt:284-297`、`ScreenActivity.kt:1138-1157` | `scenePhase == .background` で `screen_close`・`operate_end` を送り、全部切り、7.6節の表のとおりに捨てる（7.5節） |
| `operate_expired`・`operate required` が来たらすぐ鍵をかける | `DecisionService.kt:369-382, 395-410` | 同じ。閲覧のみでも残さない（7.6節） |
| 認証の前に本文を出さない | bridge は操作できる接続にだけ `snapshot` を送る | 加えて、アプリも「操作できる」状態でない `snapshot`、署名を送っていない `operate_ok` を無視する（7.6節） |
| 前面で通信が切れたときは直前の表示を閲覧のみで残す | `ReadRetention.kt` | 同じ。ただし登録の取り消しと分かったとき・理由の分からない 1008 では残さない（7.6節） |
| つなぎ直した後、送れていないキー入力を送り直さない | 送信待ちは接続と一緒に捨てる | 同じ |
| 画面の写しに出さない | FLAG_SECURE | 7.1節 |
| メディアはアプリの中だけ・24時間で消す | `SecureMediaStore.kt` | 同じ規則。バックアップから除く |
| HTML は外へ通信しない | `HtmlViewer.kt` | 7.2節 |
| 書き出しは利用者が押したときだけ | `MediaOpener.kt:122-126` | 共有シートを利用者が開いたときだけ |
| 音声は決めた先へだけ送る | `VoiceInput.kt:83-102` | 端末の中だけで文字にする（7.3節） |
| アプリからマシン・パス・コマンド・回答者を指定しない | `messages.go` が余計な項目を断る | 送るメッセージの項目を PROTOCOL のものだけにする |
| QR は期限と形を確かめてから使う | `Machines.kt:36-51` | 同じ |
| 中継は wss だけ | `Machines.kt:44, 59` | 同じ。UITest 構成のシミュレータ向けだけ例外（9.4節） |
| OSC 52 でクリップボードを触らせない | `systemClipboardWriteEnabled = false`、応答の絞り込み | `clipboardCopy` を何もしない実装にする。応答の絞り込み |

**状態の1行（U3）。** ボタンのすぐ上に、回答の状態の1行を、固定のバーと末尾の両方に同じ部品で置く。文は DecisionDetailModel.answerStateNote の1か所。idle は出さない。失敗は、下書きが残る時だけ「書いた内容は残っています」（失敗では下書きを消さない。鍵・裏の片付けなどで既に空なら、この文は出さない）。
### 7.0 切れたときに送り直すもの・送り直さないもの、送り先の固定

| 種類 | 切れたとき | つなぎ直した後 | Android の元 |
|---|---|---|---|
| 回答（`answer`） | 送って結果を待っている回答は「再接続待ち」にする | **最初に送ったものと1バイトも違わない回答を、同じ登録先が認証し直された後に1回だけ送り直す**。結果が `unknown` なら「保存状態を確認」を出し、押すと同じものを送る | `MainActivity.kt:179`、`207-208`、`874-878` |
| あとで（`later`） | 捨てる | 送り直さない（利用者がもう一度押す）。**送る列に積めたときだけ、詳細を閉じて一覧へ戻る**。積めなければ詳細のまま（bridge は `later` で判断待ちを消さないので、一覧から消えるのを待っても戻らない。`internal/bridge/android/registry.go:731-750`） | `MainActivity.kt:528` |
| キー入力・貼り付け・クリック・ホイール（`screen_input`） | 送信待ちごと捨てる。切れている間・鍵がかかっている間に打ったものは受け付けない（ためない）。**入力欄の打ちかけの文字と、声を文字にした結果は、手元に残す**（入力欄。7.6節の片付けの表） | **送り直さない** | `ScreenActivity.kt:77-82`（`screenSendBlock`）、`RelayLink.kt:125-160` |
| 端末の応答（`screen_reply`）・大きさ（`screen_resize`） | 捨てる | 応答は送り直さない。大きさは、開き直した後の今の大きさを送る | `ScreenActivity.kt:50-64`（iOS は `ScreenSizing`） |
| ファイル（`screen_file`） | 送る列に積む前のものは捨てる。**送る列に積めた後、保存の知らせ（`screen_file_saved`。`internal/bridge/android/hub.go:1414-1422`）がまだ来ていないうちに、その画面が片付いた**（切れた・鍵・裏へ回った・画面が終わった・PC を替えた）ときは、「ファイルを PC に保存できたか分かりません。PC で確かめてください」を**1回**出す（何個あっても1回。PC 側で保存できた後に、知らせだけが届かなかったこともある） | **送り直さない**。`ScreenSession` が持つのは「送って、まだ保存の知らせが来ていない数」だけ（ファイルの中身は持たない。**数を増やす・減らす・0 にする時は、`RULES.md` の `ScreenSession.unconfirmedFiles`**。保存の失敗は 7.6節 E14b、どの要求への返事か分からない時は 7.6節「キーが無い `error` の分け方」）。**裏へ回って片付いたときは、裏にいて見えないので、前面に戻った時に出す**。開く応答待ちの間（`screen_open` の返事待ち）に選んだファイルは、開くまで持ってから1回送る（**預かるのは1件まで**。決まりは `RULES.md` の `ScreenSession.sendFile`）。**送れずに手放した時の知らせは、6.7節「エラーの帯」の表の「ファイル」の行** | `ScreenActivity.kt:991-1047` |
| メディアの取得（`media_fetch`） | 失敗にして作りかけを消す | 送り直さない（利用者がもう一度押す） | `DecisionService.kt:593-715` |

理由: 回答は番号で1回に限れるが、キー入力とファイルは、遅れて届くと利用者の知らないところでコマンドが動く。

**確定した回答**: 「回答する」を押した時点で、送り先（PC の登録 ID と判断待ちの id）・選択肢の id の並び（画面に出ている順）・コメント・画像・`sequence` を1つの値に固めて持つ。送り直しはこの値をそのまま使う。固めた後は、下書きや一覧が変わっても中身を変えない。bridge は回答の全体からハッシュを取り、同じ `sequence` で中身が違うとエラーにする（`internal/bridge/android/registry.go:754-778`）。`sequence` 付きの `error` も回答の結果として扱う（`hub.go:1543-1549, 1565-1579`）。結果は、PC と `sequence` の**両方**が合う送信待ちにだけ当てる。結果が `unknown` の回答は「利用者の確認待ち」で、自動では送り直さない（下の「送信待ちの状態と出来事」の表）。結果が `reauth` の回答は、送信待ちを解いて下書きを残し、**送り直さない**（6.7節「回答の結果の知らせ」）。`operate required` が `sequence` 付きで返ったときの順は 7.6節 E10。bridge が覚えている「同じ `sequence` は1回」はプロセスの中の記録なので（`registry.go:127-145`）、bridge が再起動した後まで1回に限れるとは約束しない。

**送信待ちの状態と出来事**（確定した回答の送信待ちは、結果待ち `.sending`・再接続待ち `.awaitingReconnect`・確認待ち `.unknown` の3つ。**3つで動きが違う所は、この表だけに書く**。6.7節・7.6節の E の行・片付けの表・組み合わせの表・ソースのコメントは、ここを指す）:

| 出来事 | 結果待ち（`.sending`） | 再接続待ち（`.awaitingReconnect`） | 確認待ち（`.unknown`） |
|---|---|---|---|
| 「回答する」を押して固めた（`submit`） | 列に積めた時の入口 | 列に積めなかった時の入口（捨てない） | — |
| 固めた回答が1通の上限（JSON の本体 128 MiB）を超える（`submit`） | **送信待ちを作らない**。下書きは残し、詳細に「回答が大きすぎて送れません。コメントか画像を減らしてください」を出す（下書きを変えると消える）。作ると、何度つなぎ直しても送れず、後ろの回答も止める | 同じ | — |
| 固めた回答の中身が空（選択・コメント・写真が全部無い。`submit`。`allow_text` が false の判断待ちでは、送る物に入らない文字と写真だけの時も） | **送信待ちを作らない**。下書きは残し、詳細に「回答が空です」を出す（PC が必ず断る通を送らない。下書きを変えると消える）。空白だけ・改行だけのコメントは中身があるので送る | 同じ | — |
| 送信待ちを、もう持てない（`submit`。3つの状態と全部の PC を合わせて **256 件ある、または、合計とこの1件が 256 MiB を超える**。1件も持っていなければ、大きさに関係なく持つ） | **送信待ちを作らない**。下書きは残し、詳細に「結果を待っている回答が多すぎます。先の回答の結果を待ってから、もう一度回答してください」を出す（下書きを変えると消える。変えずに押し直してもよい）。**今ある送信待ちは、上限を理由に捨てない**（届いたか分からない回答を、黙って消さない）。画像つきの回答が結果を待ったまま増えて、メモリを使い切るのを防ぐ（Android に上限は無い） | 同じ | 同じ（数に入れる） |
| 同じ PC・同じ `sequence` の結果（E13。`answer_result` と、`sequence` 付きの `error`） | 受け入れる（6.7節「回答の結果の知らせ」。`unknown` なら確認待ちへ。**失敗の結果は、送信待ちを解くだけで、下書きには触らない** = 送った後に変えた下書き・鍵の片付けで消した下書きは、そのまま） | 同じ | **受け入れない**（何も変えず、知らせも出さない） |
| 同じ `sequence` の `operate required`（E10） | 「失敗」として消す（下書きには触らない。続く ② が捨てる。一時の知らせは出さない） | 同じ | **受け入れない**（確認待ちのまま。② と帯は、どの状態でも行う） |
| 通信が切れた・鍵がかかった・裏へ回った・鍵を作り直した（片付け ①②③） | 再接続待ちへ（① で1つ以上なら、一時の知らせ = E19） | そのまま | そのまま |
| 認証し直された（E5） | そのまま（送らない。切断・鍵のたびに、先に再接続待ちへ移っている） | 固めた順に、同じ回答を1回送る。列に積めたら結果待ち、積めなければ再接続待ちのまま。**その PC の結果待ちが 64 件ある時、または、結果待ちの合計と次の1件が 128 MiB を超える時は、そこで止め、結果を受け入れるたびに続きを送る**（結果待ちが1件も無ければ、大きさに関係なく1件は送る。一斉に積むと、送信待ちの列の上限を超えて切断をくり返す）。`operate required` を受けた後は、続きを送らない（すぐ後の ② が鍵をかける） | **送らない** |
| 利用者が「保存状態を確認」を押した | —（押せない） | —（押せない） | 同じ回答を、同じ `sequence` で送る。**列に積めたら、結果待ち**（結果を受け入れ直すのは、ここから）。**積めなければ（その PC の結果待ちが、上の「認証し直された」の行の件数・大きさの上限に当たる時を含む）、確認待ちのまま**（受け入れないのも続く。再接続待ちにしない = 自動では送らない）で、一時の知らせ（6.7節の「送る列に積めなかった」の文） |
| 判断待ちが一覧から消えた（E13a。今の世代の `snapshot` を受けている時） | 残す（結果を待つ。`answered_elsewhere` か、対象が無いという `sequence` 付きの `error` が来る） | 残す | 解いて（送信待ちと下書きを消す）、一時の知らせ「判断待ちは終わりました。この端末の回答が使われたかは、PC で確かめてください」 |
| 取り消し・PC を消した・`operate rejected`（E12）・接続を作れなかった（E27） | 捨てる（1つ以上なら、エラーの帯 = E12 の行・②の手順） | 捨てる | 捨てる |

**回答できた（`.answered`）は、送信待ちではないが、消す所を、同じ表の行で決める**: 消すのは、「一覧から消えた」と「取り消し・PC を消した…」の行の2つだけ。「切れた・鍵がかかった」の行（時間切れ・裏へ回った）・下書きの変更では、消えない（消すと、開き直した後に、まだ一覧にある判断待ちをもう一度押せて、新しい `sequence` で2通目が出る）。

**送る列に積めなかったとき**（`ConnectionManager.send` が「積めなかった」を返した。握手の前・閉じた後・列がいっぱい など。列がいっぱいのときは、接続が自分で閉じて E19 になる）: 「送ったつもり」の状態を作らない。

| 送ろうとしたもの | 積めなかったとき |
|---|---|
| `operate`（署名の後） | その PC は「見出しだけ」のまま（`operate_ok` 待ちにしない） |
| `answer` | 上の「送信待ちの状態と出来事」の表（初めの送信と、認証し直した後の送り直しは、再接続待ち。「保存状態を確認」の送り直しは、確認待ちのまま） |
| `screen_open` | 開く応答待ちにしない（何も変えず、次のきっかけを待つ） |
| `screen_input`（利用者が打った） | 一時の知らせを出すか・認証を出すか・打った物を残すかは、入口ごとに、6.7節「送れなかった時の知らせと認証」の表（**1通も積めなかった時だけ**。分けた途中からは、6.7節「一時の知らせ」の表の同じ行） |
| `screen_file`（利用者が送った） | 6.7節「エラーの帯」の表の「ファイル」の行 |
| `screen_resize` | 送っていない扱いのまま（次のきっかけで今の大きさを送る） |
| `media_fetch` | 取得を始めずに失敗にする（一時の知らせ「通信中のPCに接続できませんでした」） |
| `screen_close`・`media_cancel`・`screen_reply` | 何もしない（手元では閉じた・取り消した扱いにする） |

**選ぶ画面の結果**（写真・ファイル・添付・添付のカメラ）: 選ぶ画面は UIKit の `PHPickerViewController`（iOS 14 から）・`UIDocumentPickerViewController`（`forOpeningContentTypes:asCopy:`。iOS 14 から）・`UIImagePickerController`（`.camera`。撮る画面）を包んだ部品で、**1回出すごとに新しく作る**。結果を受ける閉包は、作った時のもの（**始めた時の送り先**、添付なら**始めた時の詳細のモデル**を捕まえている）を coordinator が持ち、1回だけ呼ぶ。モデルは「選んでいる最中」の状態を持たず、結果は自分の送り先・詳細を運んでくる = **遅れて届いた前の回の結果が、後から選び始めた別の PC・別の判断待ちに混ざらない**。送り先が無効になっていれば（PC を替えた・③ など）、送らずに帯を出す（6.7節「エラーの帯」の表の「ファイル」の行）。詳細を離れていれば、何もしない。場面が `.background` になったら、選ぶ画面を閉じる。**カメラも、この同じ仕組みで出す**（カメラだけの境界・取り消しを作らない。撮った → 選んだ1つと同じ。撮らずに閉じた → 選ばずに閉じたのと同じ）。**出し方だけが違い、撮る画面は全画面で出す**（シートだと、下へ払うと撮った写真が消える。状態は1つのまま）。**撮った写真を JPEG にするのは、MainActor の外**（`@concurrent` の関数1つ。画面のスレッドで行うと、大きな写真で画面が止まる）。
- **状態の置き場**: 「今、選ぶ画面を出している」の状態は、**選ぶ画面を出す画面の `@State` にだけ置く**（モデル・親の画面に置かない）。添付では、詳細の画面に、詳細のモデルごとの `.id` を付ける。iPhone 18 Pro と iPad Pro 13（iOS 27.0）で測った: 選ぶ画面を付けた画面が消えると、選ぶ画面も閉じる。**ただし、状態が外に残っていると、その画面が戻った時にまた開く**。こうすると、詳細が閉じた・別の判断待ちに替わった時（その PC の鍵、ほかで回答された、など）に、選ぶ画面・撮る画面も閉じ、開き直しても出てこない。
- **カメラを使えない時**: カメラが無い（`UIImagePickerController.isSourceTypeAvailable(.camera)` が false）なら「カメラで撮る」を押せない。許可が無い（`AVCaptureDevice.authorizationStatus(for: .video)` が `.denied`・`.restricted`）なら、撮る画面を出さずに、6.7節の文を添付の欄の下に出す。
- **「出す・閉じる」は、1つの部品**（添付と PC の画面で同じ。宣言と決まりは `RULES.md` の `PickerSheetState`）: 選ぶ画面を1回出すごとに id を作り、**完了・取り消しの知らせは、自分の回の id が今出している回の id と同じときだけ、選ぶ画面を閉じる**（遅れて届いた前の回の知らせが、後から出した選ぶ画面を閉じない）。**画面の側から閉じた知らせ（下へ払った・シートが閉じた）も、その回の「取り消し」として同じ道を通す**（iOS 27.0 の iPhone・iPad で測った: **前の回の「閉じた」の知らせは、その画面が閉じ終わる時に届く**。閉じ終わる直前に次の回を出すと、「閉じた」で全部を閉じる作りは、次の回を閉じてしまう。回の id を見るので、次の回は閉じない。選んだ結果のほうが遅れて届くことがあるかは、未確認のまま）。`PHPickerViewController` は、結果を知らせても自分では閉じない（`PHPicker.h`）ので、ふつうの完了・取り消しでも、この部品が閉じる。
- **読む量**: 選んだものは、ファイルとして受け（写真・動画は `loadFileRepresentation`、書類は `asCopy` の写し）、**上限 + 1 バイト（20 MB + 1）まで**を `Attachment.readAtMost` で読む（`MainActivity.kt:919-920`、`ScreenActivity.kt:1024-1029` と同じ。全部をメモリに載せる読み方はしない）。写真・動画・書類・添付で、同じ1つの関数を使う。`asCopy` の写しは、読み終えたら消す。**読み取りが途中で失敗したら、途中までの中身を捨てて「読めなかった」にする**（途中で切れたファイルを PC に保存させない。`ScreenActivity.kt:1024-1038` も、読み取りの例外を失敗にする）。書類を選ぶ種類は `[.data]`（フォルダ・パッケージ形式を選ばせない）。
- **添付の形式**: 写真ライブラリから選ぶ添付は、`PHPickerConfiguration.preferredAssetRepresentationMode = .compatible` で受ける。bridge が受けるのは4形式（PNG・JPEG・GIF・WebP。`internal/bridge/core/attachments.go:53-74`）で、**1枚でも通らないと、回答の全体が断られる**（`registry.go:915-926`）。そこで、足す前に、**`IkesuCore` の `Attachment.prepare` の1つの関数**が、次の順に全部を行う（写真ライブラリもカメラも同じ道。宣言と決まりはソースのコメント）: 読む → 大きさ（超えていれば容量の文で断る。上限で切った中身を変換しない）→ **画像として取り出せるか**（先頭だけ4形式で絵の無い中身を断る）→ 形式（4形式なら元のバイト列のまま。違えば、元の画像源から書き出す = 向きの情報を保つ。**元に透過があれば PNG、無ければ JPEG**。書き出した中身も、取り出せることを確かめる）→ 変えた後の大きさ。**4形式で、画像として取り出せても、PC が断る珍しい中身は残る**（12 ビット・算術符号の JPEG など。PC は Go の `image.DecodeConfig` で見る）。足せても、送ると「画像形式を確認できません」で回答の全体が断られるので、外して送り直す。Android も元のバイト列をそのまま送るので、同じ（`MainActivity.kt:919-921`）。受け入れる。読めない・変えられないなら「画像を開けません」。**この関数は MainActor の外で走り、モデルが待つのは、この1回だけ**（変換だけを別に待つ道を作らない）。戻った後に、**自分が今の詳細か**を1回見て（見るのは、この1つ。決まりは ソースの `DecisionDetailModel.addAttachment` のコメント）、枚数を見て、足す。読み込み中の印（「回答する」を送らない）は、この関数から戻るまで続く。選ぶ画面の側は、読んだ中身を渡すだけ。PC の画面へ送る写真・ファイルは、元のまま（`.current`）。
- **添付の写真から、撮影場所と説明文を除く**: 選ぶ画面の設定 `metadataOptions = [.removeLocation, .removeCaptions]`（iOS 27 から）を、写真ライブラリから選ぶ添付だけに付ける。判断に答えるための写真で、撮った場所まで PC に渡さないため。撮影日時や機種などのほかの情報は残る。カメラで撮る添付は、中身を JPEG にし直すので、もともと位置情報が無い。PC の画面へ送る写真・動画は、元のまま送る用途なので除かない。
- **選び始めてよいか（`canAddImage`）を見るのは、選び始める時だけ**。選んでいる間に通信が切れて閲覧のみになっても、選んだ写真は下書きに足す（組み合わせの表の「回答への添付の読み込み」の エ = 続ける）。

**送り先の固定**: 時間のかかる操作（写真やファイルを選ぶ・読み込む、文字起こし、キーの押し続け、スクロール（引きずりと慣性。**最初の `dragged` で送り先を固め、慣性の終わりまで同じ物を使う。最初に取れなかった・失効したら、次の `dragBegan` まで何も送らない**）、**端末を続けて2回押した時の2回目**（1回目のマスと送り先を1組で覚え、2回目は、その送り先でだけ送る）、合図の一覧を1歩ずつ進める、メディアの取得）は、始めた時点の送り先（PC の登録 ID・接続の世代・画面の番号、または開こうとしている画面）を覚え、終わった時点で同じでなければ送らない。PC の切り替え・切断・鍵がかかった時点で、**PC へ送る**待っている操作は無効にする。手元の下書きだけを変える操作（回答への添付の読み込み、コメントへ追記する録音）は、切断では続ける。**PC の画面へ打つ録音は例外**: 送り先が無効になっても、**同じ PC を見ている限り**、文字になったものを捨てずに、入力欄の末尾に足す（知らせと認証は、6.7節「送れなかった時の知らせと認証」の表の、声の文字の行）（PC へは送らない。利用者が Enter を押すまで出ていかない）。処理ごとの決まりは 7.6節「時間のかかる処理と出来事の組み合わせ」の表が正。`input` と `sendFile` は「受け付けたかどうか」を返す。**PC の画面へ打つ録音は、始めた時の送り先を覚え、文字になった時に、その送り先でだけ打つ**。その送り先で打てなかったとき（送り先が無効になった・画面がまだ無い・送る列に積めなかった、のどれでも）は、送らずに入力欄へ戻す（`ScreenActivity.kt:1065-1078, 1221-1245`。**切れてつなぎ直した後・鍵を開け直した後・PC 側で閉じて開き直した後の、別の画面へは打たない**）。捨てるのは、見る PC を替えた・裏へ回った（③）ときだけ。

**送信待ちの文（U3）。** 再接続待ちで、PC が操作できる時は「送信を待っています」（送る列に積めなかっただけ）。切れている時は「つながって認証すると、同じ回答を自動で送ります」。つながっているが操作できない（認証をやめた）時は「顔・指紋で操作を再開すると、同じ回答を自動で送ります」。送り方と送り直しは変えない。
### 7.1 画面の写し

iOS には、アプリがスクリーンショットを止める公開の方法が無い。次の2つを行う。

- アプリの切り替え画面に中身を出さない: 前面でなくなるとき（`sceneWillResignActive`）に、動きなしで全面を覆う（アイコンと「ikesu」だけ）。システムは裏へ回った直後に窓の画像を撮るので、その前に覆い終える。**場面の知らせ（`scenePhase` の変化）から戻る前に、同期で覆う**（知らせの中で新しい順番の処理を作って待たせない。裏へ回った時の、接続を閉じ終わるまでだけが、その後に続く）。
- 画面の収録とミラーリングの間は中身を出さない: `UITraitCollection.sceneCaptureState`（iOS 17.0 以上）は3つの値を持つ（`UISceneDefinitions.h:19-23`。不明 = -1、収録していない = 0、収録中 = 1）。**アプリの中でも3つのまま運ぶ**（Bool にしない。「収録していない」と「分からない」を混ぜない）。収録中は全面を覆い「画面の収録中は表示しません」、不明の間は覆って「画面の状態を確かめています」と出す。
- **覆いを外してよい条件は1つ**: 「前面にいる（`.active`）」かつ「収録の状態が『収録していない』」。この判定は1つの関数に置き、覆いを出す・外す所は、必ずその結果だけで決める（前面へ戻った所と、収録が終わった所で、別々に判断しない）。**不明・収録中・知らない値・まだ受け取っていない、はどれも覆ったまま**。OS の値を3つに変える所も1つの関数にする。iOS 27.0 のシミュレータ（iPhone 18 Pro・iPad Pro 13-inch）で測ったところ、窓に入った時点から「収録していない」（0）で、不明のまま覆われ続けることは無かった。`simctl io recordVideo` で録画しても値は 0 のままなので、**収録中・不明の動きは、試験で値を入れて確かめる**（実機での確かめは 9.5節）。
- **最初の値**: 起動したら、窓の場面（`UIWindowScene`）が決まった時点で、覆いの窓を作り、その場面の `traitCollection.sceneCaptureState` を読んでモデルへ渡す。**画面の中身は、この最初の値を渡すまで出さない。「渡したか」は場面ごとに持つ**（場面が作り直されたら、新しい場面でも、覆いを付けて最初の値を渡すまで出さない。前の場面で渡したことを使わない）（収録中に起動して、その後に状態が変わらなければ、変化の知らせは1回も来ない。最初の値を渡さないと、覆われないまま中身が出る）。その後の変化は、変化の知らせで渡す。

覆いは、**別の `UIWindow`**（`windowLevel` を通常より上げたもの）に出す。SwiftUI の `.overlay` は、その上に出ている `.sheet`・`.fullScreenCover`・QuickLook・`.alert`・共有シートを覆えないため。判断待ちの詳細・HTML・画像・動画・共有シートを出した状態で、覆いがいちばん上に出ることを `AppTests` で確かめる。

縮小画像（添付の行の 44pt の絵）も、ファイルに書かない。メモリの上だけに置き、詳細を閉じるか、写真が無くなった所で捨てる。

スクリーンショットそのものは防げない。これは Android より弱い（12章 A1）。切り替え画面に実際に残る画像と、収録の結果は実機で確かめる（9.5節）。保護された入力欄の層を借りて隠す、といった公開されていないやり方は使わない。

### 7.2 HTML の表示

- JavaScript は有効のまま（Android が有効にしている。`HtmlViewer.kt:48`。PC で作った図や報告の HTML が動くことが目的）。
- `WKWebViewConfiguration.websiteDataStore = .nonPersistent()`。これは「ディスクに残さない」設定で、Cookie や Web Storage の働きそのものは止めない。ビューアを閉じたらこの置き場ごと捨て、ビューアを開くたびに新しく作る（前に開いた HTML の値が次に見えない）。
- 中身は `WKURLSchemeHandler` で `ikesu-local://local/index.html` として渡す。応答に **`Content-Type: text/html; charset=utf-8`**（iOS 27.0 のシミュレータで確かめた: 無いと `mimeType` が空になって下の応答の検査で断られ、`charset` が無いと `meta charset` の無い日本語の HTML が文字化けする。`HtmlViewer.kt:69-76`）と `Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; media-src data:; font-src data:; form-action 'none'; base-uri 'none'` を付ける。ほかの URL には 403 を返す（配る URL は、文字の並びが同じ物だけ。利用者名・ポート・問い合わせ・断片の付いた物も「ほかの URL」）。
- `WKContentRuleList` で `ikesu-local:` 以外の読み込みを全部止める（CSP が効かない場合の二重の守り。WebSocket も止まる対象に入れる）。**規則のコンパイルに失敗したら、HTML を読み込まずに「表示できません」を出す**。**規則の文（JSON）の置き場は `IkesuFeatures` の `LocalContentPolicy` の1か所だけ**（アプリの側に同じ文を書かない）。アプリの側のコンパイルの関数は、規則の文字を受けて、**例外でも・結果が無くても「失敗」を同じ1つの形（nil）で返し**、呼ぶ側はどちらでも、**そのビューアが出している取得元を付けて** `ViewerModel.htmlRulesFailed(for:)` を呼んで、読み込みを1回も始めない。**コンパイルは非同期なので、結果は「どのビューアのものか」で照合する**: ビューアを閉じたら、待っているコンパイルを取り消す。結果が返った時、取り消されていれば何もしない。モデルは、今出している HTML がその取得元のものであるときだけ、失敗なら閉じ、成功なら読み込みを許す（A を閉じて B を開いた後に、A の失敗が返っても B を閉じない。A の成功が返っても、閉じた A の読み込みを始めない）。この失敗は、コンパイルの関数（壊れた文字を渡す）と、その結果を受けて読み込むかどうかを決める部分、モデルの単体試験で確かめる。配布するビューアに、壊れた規則を渡すための引数を足さない。
- **読み込みでも移動でもない道を塞ぐ**。CSP と規則は「読み込み」を、移動の断りは「移動」を止めるだけで、ほかの道は残る。次の2つを足す。
  - **WebRTC の口を消す**: ページより先に、全部のフレームで走る文（`WKUserScript`。`.atDocumentStart`・`forMainFrameOnly: false`）で、`RTCPeerConnection` と `webkitRTCPeerConnection` を、書き換えられない `undefined` にする。CSP の `webrtc 'block'` でも規則でも止まらず、下の中継も当てにできない。文の置き場は `LocalContentPolicy.startScript`。
  - **通信を、どこにもつながらない中継へ向ける**: 保存領域の `proxyConfigurations` に、この端末の番号 0（待ち受けを作れない）の中継を1つ入れ、つながらない時に直接つなぐこと（`allowFailover`）をしない。リンクを押すと、WebKit は**移動の判定より先に**相手へつなぎ始め、CSP も規則もこれを止めない（要求は送らないが、相手の名前を引き、つなぐ）。中継の対象から外れるのは、この端末自身の番地あてだけで、端末の外へは出ない。
- `WKNavigationDelegate`: 移動の求め（`navigationAction`）は、最初の `ikesu-local://local/index.html` のメインフレームへの読み込みと、**その後の、同じページの中の移動（配る URL に `#…` だけを足した物。目次のリンク）**だけを許し、ほか（ほかのリンク、フォームの送信、`location` の書き換え、`meta refresh`）は断って「安全表示のため外部リンクは開きません」と出す（**ビューアの中に出す**。6.7節「ビューアの中の知らせ」）。**フォームの送信だけは、この知らせが出ない**（CSP の `form-action 'none'` が、移動の判定より先に止めるため。実測。送信が届かないことは同じ）。応答（`navigationResponse`）は、**その最初の URL・メインフレーム・`text/html` の応答だけを許す**（一律に断ると、最初の HTML も表示されない）。ほかの応答と、ダウンロードへの切り替えは断る。`WKUIDelegate` は新しい窓を作らない。
- `allowsLinkPreview = false`。アプリへの橋（`WKScriptMessageHandler`）は足さない。閉じるときは、`stopLoading` → ビューを画面から外す → `WKWebView` と専用の保存領域への参照を捨てる、の順（別の URL を読ませて消すことはしない。最初の URL 以外への移動は、自分の決まりで断られる）。
- 試験: 手元に HTTP サーバーを立て、通信のしかた1つにつき HTML を1つ用意する（`<img>`・`fetch`・`XMLHttpRequest`・`<link>`・`<script src>`・`<iframe>`・リンクのクリック・フォームの送信・`window.open`・`location.href`・`meta refresh`・`WebSocket`・`navigator.sendBeacon`・ダウンロードの属性つきリンク）。どの HTML も、試す処理の直前に、画面に見える印（本文の決まった要素の文字を `ran` に書き換える）を付ける。
  1. **守りつき**: 読み込みを**始める前から**サーバーに届いた要求を数える。読み込みが終わり、印が `ran` になり、その後 2秒たつまでの間に届いた要求が 0 件。
  2. **対照**: 守り（CSP と規則と移動の断り）の無い `WKWebView` を**試験のコードの中で**組み立て、同じ独自スキーム・同じ HTML・同じ HTTP サーバーで読ませる。サーバーに要求が届くこと。**配布するコード（ビューア）には、守りを外せる引数や切り替えを持たせない。**
  3. 対照で届かなかった通信のしかたは「守りが止めたとは確かめられていない」ので、**「確かめ済み」の一覧に入れず、「未検証」として名前を報告する**（ATS など別の理由で止まっている）。「確かめ済み」が 0 件なら試験は失敗にする。
  4. 守りを1つだけにした構成（CSP だけ・規則だけ・移動の断りだけ。試験のコードの中で組み立てる）でも同じ14通りを読ませ、届いた物と出た知らせを、期待値（`LocalSchemeHandlerTests.swift` の表）と比べる。**実測**（iOS 27.0 のシミュレータ）:

     | 守り | 届かない（止めた） | 届く |
     |---|---|---|
     | CSP だけ | 読み込みの8通り（画像・`fetch`・`XMLHttpRequest`・CSS・script・`iframe`・`WebSocket`・`sendBeacon`）と、フォームの送信（`form-action`） | 移動の4通り（リンク・`location.href`・`meta refresh`・ダウンロードの属性つきリンク） |
     | 規則だけ | 読み込みも移動も全部 | なし |
     | 移動の断りだけ | 移動の4通り・`iframe`・フォームの送信（6つとも知らせが出る） | 残りの読み込みの7通り |
     | 3つとも（配布する形） | 全部 | なし |

     CSP だけでは、移動で外へ出るのを止められない。規則が全部を止めるのは今の WebKit での結果で、約束された動きではない。だから3つとも残す。`window.open` は、どの構成でも**対照でも届かない**ので、未検証と書く（確かめ済みは 13通り）。Cookie も、1つ目のビューアで書いた値を読み返せないので、「次のビューアで見えない」は `localStorage` だけで確かめ、Cookie は未検証と書く。
- 読み込みでも移動でもない道は、別の試験（`HtmlViewerSocketTests`）で見る。UDP と TCP の待ち受けを手元に開き、届いた通とつながった数を、中身が無くても数える。**実測**（WebRTC と先回りの接続は iOS 27.0 のシミュレータ、名前引きは同じ世代の Mac の WebKit で、システムの記録を1回見た）:

     | 道 | 止める守り | 止めない守り |
     |---|---|---|
     | WebRTC（ページ・中で作ったフレーム・`srcdoc`・フレームの中のフレームから） | WebRTC の口を消す文 | CSP・規則。中継は、効くと確かめられていない（試験の相手がこの Mac 自身の番地なので、中継の対象から外れる） |
     | リンクを押した時の、先回りの接続 | 中継 | CSP・規則・移動の断り |
     | `<link rel="preconnect">` | 規則・中継 | CSP |
     | `<link rel="dns-prefetch">`（名前引きだけ） | 規則・中継 | CSP |
     | `data:` の再生リスト（HLS）から、外の断片・鍵・別の再生リスト（最後の敵対的レビューで、Mac の WebKit で実測。試験は無い） | CSP・規則・中継（どれか1つだけでも止まる） | — |
     | WebTransport（同上） | 守りの全部を付けると止まる（どれが効いたかは分けて見ていない） | — |
- 1つの構成を1つの試験にする。14通りを別々の `WKWebView` で**同時に**読ませ、2秒の待ちを1回で済ませる（1つずつ流すと、守りつきだけで 28秒になる）。守りつきと対照で 28個の `WKWebView` が起きるのを待つので、標準の上限を超える分は、理由を付けて長い試験の一覧に載せる。
- UI テスト（S14）は、全部のしかたを順に試す HTML を**1つ**開き（移動とフォームの送信は最後に試す）、画面に見える印をアクセシビリティから読む（題名は読めないため）。2秒の待ちを含む。UI テストの標準の上限（9章「試験の時間」）を超えるなら、長い試験の一覧に載せる。

### 7.3 音声

- 端末の中で文字にする部品（`SpeechTranscriber`。無ければ `DictationTranscriber`。選ぶのは `SpeechModulePick.choose`）が、どちらも日本語に対応しなければ、録音を始めずに「この端末では端末内の文字起こしが使えません」と出す（許可も聞かない）。
- 音声は端末から出ない。古い認識器（`SFSpeechRecognizer`。サーバーへ送りうる）は使わない。**通信するのは、モデルの取得だけ**（音声は送らない）。
- 許可を求めるのは**マイクだけ**。初めて 🎤 を押したときに求める。`Info.plist` の音声認識の説明の文は、要らない事を実機で確かめるまで残す。
- **モデルの取得**: 日本語のモデルが端末に無ければ、録音の準備を終えて待機に戻してから、取得を始める。取得は録音の準備の外で進み、待機と重なる。取得の間に 🎤 を押すと、入口で案内だけを出して終わる（準備も録音も始めない）。**取得が終わっても、録音は始めない**（何分も後にマイクが勝手に入らないように）。裏へ回ると、取得を止める。3つの文は6章の表。
- **途中の文字**: 録音中は、話している途中の文字を、録音の持ち主の画面にだけ出す（PC の画面は端末の下の端に重ねる。行を足さないので、端末の大きさは変わらない。判断待ちはコメント欄の下）。録音中に変わり、止めた後は最後の値のまま、終わり・失敗・取り消しで消す。**PC へ送らない・下書きへ書かない・入力欄へ戻さない**。行き先へ渡すのは、成功で終わった時の確定した文字だけ。
- **終わりの決め方**: 録音1回につき、終わりを決める場所は1つ（`Recording.finish`）、決まるのは1回。最初に通った物が勝ち、後から来た物は何もしない。**変換・入力の終わり・認識・結果の読み取りが、全部ふつうに終わって、初めて成功**。音が欠けた時・確定した区間の時刻が後戻りした時は、誤った文字を作らずに失敗にする。
- **録音中の中断と失敗**: 電話などで OS が音声を止めた・入力の機器が替わってエンジンが止まった・認識が失敗した時は、録音を1回だけ取り消して知らせる。録音し直さない。中断の観測は、録音ごとに付け外しする。
- **録音の持ち主**: `VoiceModel` は、今の録音・文字起こしの持ち主（PC の画面／判断待ちの id）を1つ公開する。🎤 は、自分の録音中だけ「止める」になり、ほかの持ち主の録音中・文字起こし中は押せない（iPad で端末とパネルが並んでいても、片方の録音がもう片方に見えない。`MainActivity.kt:688-695`）。**押せるかの判定は1つ**: 自分の録音中は、いつでも止められる（録音を始めた後に通信が切れて閲覧のみになっても、止めて元の下書きに入れられる）。待っているときは、始められる条件（詳細なら、操作できて・コメントを書ける・送信中でない）を見る。準備中・ほかの持ち主の録音中・文字起こし中は押せない。**コメントの録音を始める入口も、同じ条件を見る**: 今開いている詳細そのものを受け取り、始められない詳細（閉じた・替えた後の古い詳細、閲覧のみ、鍵、コメントの無い判断待ち）からは始めない（始まると、止める 🎤 がどこにも無い）。
- **準備中**: 録音を始める処理は時間がかかる（初めての許可の問い合わせを含む）。**押したその場で（同期で）**、状態を「準備中」にして持ち主を決める（動き出すまでに間があると、その間に来た鍵・詳細を離れた、の片付けをすり抜けて、後から始まる）。コメントの録音の PC は、呼ぶ側に渡させず、判断待ちから引く。**本文を読めない判断待ち（見出しだけ）では、始めない**。**準備中に、その録音が片付く出来事（詳細を離れた・PC を替えた・片付け・裏へ回った）が起きたら、その開始を無効にし、後で許可が返っても録音を始めない**。準備中は、どの 🎤 も押せない。**境界の口を2つに分ける**: 準備を待つ口（`prepare()`。モデルの確かめ・許可・部品の用意。録音装置に触らない）と、**待たずに終わる**録音を始める口（準備が返した券の `start`。券は1回だけ使える。使わない券は `discard()` で認識器を止める）。**番号の決まりは1つ: 待ちから戻るたびに（準備の返り・文字起こしの返り・5秒の時計・録音中の知らせ）番号を見て、違えば何もしない**（返った券を捨てる以外は、録音の取り消しも呼ばず、知らせも出さない）。持ち主・行き先・送り先は、始めた時の値を手元に持ち、戻った後に「今の持ち主」を読み直さない。準備が返って番号が同じなら、その場で録音を始める。これで、古い開始・古い文字起こしが、後から録音装置を動かす・後から始まった別の録音を止める・別の行き先へ文字を入れる、の道が無い（A の許可待ち・文字起こしを止めて B を始め、その後で A の許可・結果・時計が来ても、B は録音を続ける）。**準備中は、止まる条件も知らせも、録音中と全部同じ**。**録音を始める口は、途中で失敗したら、付けたもの（中断の観測・音声の取り込み・エンジン・認識器・音声セッション）を片付けてから失敗を返す**（片付けの手順は、取り消しと同じ1つ。失敗した後に、もう一度始められる）。**止めるを押したその場で（同期で）、録音装置を止める**。**録音を止めて文字にする口は、片付けを、結果を待つ前に済ませ、待った後は何も片付けない**（待っている間に取り消され、次の録音が始まっていても、遅れて返った前の認識が、次の録音を止めない）。
- **コメントの準備中・録音中に詳細を離れた**（一覧へ戻る・別の詳細を開く・パネルを閉じる・設定へ移る）ら、録音を止めて捨て、「画面を移ったので、録音を止めました」を出す（`MainActivity.kt:350-355`。詳細を閉じる・替える1か所から伝える）。**文字にしている間に離れたときは続け**、終わったら**元の判断待ちの下書き**に足す（`MainActivity.kt:709-716`）。**足すのは、その判断待ちが一覧にあり、コメントを書けて（`allow_text`）、その PC の本文を読めて（切れて閲覧のみ、を含む）、回答の状態が「送っていない」「失敗した」の時だけ。ほかは、黙って捨てる**（その PC に鍵がかかった・判断待ちが無くなった、など。**Android の「送った後に文字起こしが終わったので、コメントには入れませんでした」（`MainActivity.kt:711`）は、出さない**: 文字にしている間は「回答する」が送らないので（同じ詳細を開き直しても同じ）、画面の操作からは起きない）。
- **PC の画面へ打つ録音**: 始めた時の送り先（7.0節「送り先の固定」）を覚える。文字になったら、同じ PC を見ている限り、**覚えた送り先で**送れれば打ち、送れなければ（切れている・鍵・画面なし・**始めた後に画面が開き直された**）入力欄の末尾に足す（知らせと認証は、6.7節「送れなかった時の知らせと認証」の表の、声の文字の行）（`ScreenActivity.kt:1066-1078`）。PC を替えた・消したら捨てる。
- **確かめてから送る**（設定の「声の入力」。既定は切）: 止めるのを受け付けた時に、設定の値を読んで、その録音に固定する（結果を待つ間に設定を変えても、その録音には効かない）。入の時は、PC の画面へ打たず、入力欄の末尾へ足す（知らせと認証は出さない）。**聞き取れない・5秒を超えた・見ている PC を替えた**は、切の時と同じ（5秒の知らせ・捨てる）。コメントの録音は、この設定に関係なく今と同じ。
  - 欄に入り切らない声の全文は、録音中でない時は下の端の重ねに3行まで出す（低い横向きは2行まで。残りの高さが足りなければ1行。末尾が見える。欄に全部見える時は出さない）。途中の文字がある時は、そちらを先に出す。`lastSpoken` は、足した時に入れ、文字を打った・送った・PC を替えた時に消す。
  - 「入り切る」は、欄の文字全部（書きかけ＋声の文）を、欄の幅から余白 16（実測14＋余裕2）を引いた幅に、本文の文字を今の大きさで測って収まるかで決める（値だけの関数 `SpokenLineFit`）。足した文だけでは測らない（書きかけが長いと、足した文が欄の外に隠れるため）。
  - 重ねの文は読み上げから外す（欄が同じ文を読み、足した時の知らせもあるため。二度読まない）。
- **裏へ回る**と、準備中・録音中・文字起こし中のものは止めて捨て、前面に戻った時に「アプリから離れたので、録音を止めました」を1回出す（`MainActivity.kt:729-737`）。
- **失敗の文を分ける**: 音が取れていない =「録音できませんでした」、認識の失敗 = 認識の部品の文（無ければ「文字起こしに失敗しました」）、5秒で返らない =「文字起こしに失敗しました」（**5秒を過ぎて返った結果は、採らない**）、音が欠けた =「録音の音が欠けたので、文字にできませんでした」、結果が空 =「声を聞き取れませんでした」。**録音を始められなかった時**は、🎤 の理由の文に出す: 許可が無い =「録音を始められませんでした: マイクが許可されていません」、ほか =「録音を始められませんでした: <理由>」（`ScreenActivity.kt:1089`、`MainActivity.kt:729`）。
- 録音のファイルは作らない（`AVAudioEngine` の tap のバッファを、`AnalyzerInputConverter` で変換して直接渡す）。Android の「残った録音ファイルを起動時に消す」（`ScreenActivity.kt:415`）は要らない。

### 7.4 鍵

| 鍵 | 保存先 | 使える条件 |
|---|---|---|
| Noise の静的な鍵（X25519 の秘密鍵 32 バイト） | Keychain の汎用パスワード。`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`、`kSecAttrSynchronizable = false` | 端末を1回開けた後。生体認証は要らない（握手に使うため。通知を足すときに裏でも使えるようにこの設定にする） |
| 操作用の鍵（P-256） | Secure Enclave。`dataRepresentation`（この端末の Secure Enclave でしか使えない包み）を、公開鍵と一緒に、1つの値として、Keychain の1つの項目に置く | 署名のたびに Face ID / Touch ID。`.biometryCurrentSet` なので、顔や指紋の登録が変わると使えなくなる |
| PC の一覧（中継のタグを含む） | `Application Support/machines.json`。バックアップから除く。`completeUntilFirstUserAuthentication` | — |
| 設定（端末の文字の大きさなど） | `UserDefaults` | — |

- **操作用の鍵の状態と出来事**（鍵の扱いは、この表が正。6.7節・7.6節 E23・ソースのコメントは、ここを参照する）。列は鍵の状態: **無い**（まだ作っていない）・**ある**・**作り直しに失敗したまま**（7.6節 E23 の (7) の後 = `ui.keyError` に文がある = 「鍵の変更による禁止」が立っている。**同じ起動中は**、作り直しに成功するまで続く。起動し直した後は、7.6節 E23。その間、鍵そのものは、あることも無いこともある）。**鍵ができるのは2つだけ**: 無ければ作る取得（`publicSPKI()`。表に「作る」と書いた升目）と、E23 の作り直し（`reset()`。「鍵を作り直す」の行）。「ある」の列の取得は、今ある鍵を読むだけ。起動しただけでは作らない。

| 出来事 | 鍵が無い | 鍵がある | 作り直しに失敗したまま |
|---|---|---|---|
| 設定で鍵の1行を出す | **作る**。1回の取得で、行か、失敗の文かの、どちらかになる（操作用の鍵でも Noise の鍵でも、取れなければ失敗の文 = 6.7節の「鍵を作れない」の2行）。`ui.keyError` には書かない | 行を出す。読めなければ、左と同じ失敗の文 | 取りに行かない。`ui.keyError` の文を出す |
| 「もう一度」（失敗の文の横） | 鍵を変えない。鍵の1行を読み直すだけ（左上の升目をやり直す） | 同じ | 「鍵を作り直す」の行と同じ |
| 「鍵を作り直す」（6.7節の確認で「作り直す」を押した時） | **始め方は、7.6節 E23**（鍵の帯を消し、PC の一覧をまだ読めていなければ、読み直す = 7.6節「起動のときに一覧を読めなかったとき」）。読めたら、その一覧で始め直してから、E23 の (1)〜(7)。**読めなければ、鍵を変えずに終わり、一覧の帯を出す**（`ui.keyError` には書かない）。成功 → 「ある」。失敗 → 「失敗したまま」 | 同じ | 同じ（E23 を (1) から通す） |
| 署名で「鍵が無効」と分かった | 起きない（認証を出さない） | 「鍵を作り直す」の行と同じ（7.6節 E23） | 起きない（接続が無い。待っていた署名は、E23 の (1) で無効にしてある） |
| QR の登録を始める（`begin()`） | **作る**（作れるかを見るだけで、値は持たない）。作れなければ、始めずに、その文 | 始める。取れなければ、左と同じ（始めずに、その文） | 始めない。QR のボタンを押せなくする（理由は、同じ画面の鍵の所に出ている。文を登録の側に写さない） |
| 名前と指紋を確かめた（`confirmPC()`） | **作る**。その公開鍵を登録に使う。取れなければ、接続を作らずに、その文で失敗 | その時の公開鍵を登録に使う。取れなければ、左と同じ | 「やめる」と同じ（接続を作らない） |
| 登録を保存する直前 | 保存しない（6.7節「保存できなかったとき」の、鍵を確認できなかった文） | 登録に使った公開鍵と同じなら保存する。違う・読めないなら、左と同じ。**見るのは、作らずに今ある公開鍵を読む1回だけ**（`existingSPKI()`。ここで鍵を作らない） | 「ある」「無い」の升目と同じに比べる（`ui.keyError` は見ない）。保存した PC は、次の E23 の (4) で、自動の認証を止める |
| 貼り付けで追加 | 追加できる（鍵を使わない） | 同じ | 追加できる。接続は、作り直しに成功するまで始めない |
| 認証（署名） | 出さない。印を下ろす（7.6節「自動の認証」） | 出す | 出ない（接続が無い） |
| 前面へ戻る・回線が戻る | 7.6節「接続を始める条件」のとおり、つなぐ。**設定が開いていれば、前面へ戻った時に、鍵の1行を読み直す**（設定アプリで Face ID を登録して戻った時のため。3つの列で同じ） | 同じ | つながない |
- **鍵を読めない時**（Keychain の読み取りが投げた。項目はあるが、中身を読み解けない時も同じ: 決めた形でない・鍵の本体が空・公開鍵が P-256 の公開鍵でない。本体と公開鍵が組かどうかは見ない。1つの値として1回で書くので片方だけ替わらず、本体から鍵を戻して比べると、顔や指紋の登録が変わって使えなくなった鍵まで「壊れている」になり、作り直しへ進めない。「無い」とは別。上の表に列は足さず、4つの口の意味を、ここ1か所で決める）:
  - `exists` は、**無いと確かめた時だけ false**。読み取りが投げたら true（「鍵が無い」として、認証の印を下ろさない）。
  - `signer()` は投げない。鍵を読めなかった時・無かった時は、`sign` が「使えない」を投げる署名役を返す（認証を出さずに投げる。7.6節「自動の認証」の「使えない」= 理由の帯。文は、6.7節のエラーの帯の表の「認証」の行。「鍵が無効」ではないので、E23 には進まない）。
  - `publicSPKI()` は、作らず・書かずに投げる（使える鍵を上書きしない）。
  - `existingSPKI()`（作らず・投げずに、今ある鍵の公開鍵。登録を保存する直前の確認だけが使う）は、nil を返す。確認は、この1回の読み取りだけで、nil・違うなら保存しない（`exists` と `publicSPKI()` を続けて呼ばない: 2回の読み取りの結果が違うと、確認のために鍵を作ってしまう）。
- 署名は1回の認証で1回。つながっていて鍵のかかった PC の握手ハッシュを8個まで1つの署名に入れる（`Pairing.kt:102`）。
- **署名のたびに新しい `LAContext` を作り**、それを渡して鍵を戻し（`SecureEnclave.P256.Signing.PrivateKey(dataRepresentation:authenticationContext:)`）、作った直後に、終わりの `invalidate()` を予約する（`defer`。鍵を戻せない・署名が失敗した時も通る。1回の署名で、必ず `invalidate()` する）。戻した秘密鍵と `LAContext` をプロパティやキャッシュに残さない（認証の済んだ `LAContext` を使い回すと、次の署名で認証が出ない。`SecItem.h:1023-1032`）。続けて2回署名すると2回認証が出ることは実機で確かめる（9.5節）。
- 登録された鍵と合わない PC には、自動で認証を出さない（鍵を作り直した後、`operate rejected` を受けた後。7.6節 E12・E23）。出し続けると、署名 → 断られる → 切断 → つなぎ直し、をくり返す。**「自動の認証を止めている」印は、保存しない**: 止めるのは、同じ起動中だけ。起動し直した後は、ふつうの認証の条件（7.6節「自動の認証」）に戻り、相手になって断られた時に、また止める（E12）。
- Secure Enclave の鍵を作るときの `SecAccessControlCreateWithFlags` は nil を返すことがある。nil なら鍵を作らずに、「鍵を作れない（ほか）」の失敗にする（6.7節）。
- **自動で認証を出すきっかけは、7.6節「自動の認証」の3つだけ**（利用者が押した・裏から前面へ戻った・今見ている PC の接続をつなぎ直した）。利用者がやめたら、認証の表示が出ている間に立った印も含めて下ろし、この3つのどれかが**やめた後に**起きるまで出さない（認証の表示は `.inactive` → `.active` を起こすので、これを「前面に来た」と数えると、やめても出続ける）。
- 鍵を作り直す・消すときは、7.6節 E23 の順（待っている署名を無効にする → 生きている接続を全部閉じる → 各 PC に鍵をかける → **その後で**鍵を変える）。鍵を変えるのを先にすると、鍵の作成や保存が失敗したときに、古い鍵で操作できる接続が残る。bridge は「操作できる」を接続ごとに覚えているので、端末の鍵を変えただけでは古い接続が操作できるまま残る（`hub.go:1098-1107`）。古い鍵で待っていた署名が後から返って認証が通ることも防ぐ（`hub.go:1502-1512`）。鍵を作れなかったときは、操作できないままにして、設定に「鍵を作れませんでした。もう一度」を出す。**端末に顔・指紋が登録されていないとき**（`LAContext.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics)` のエラーが `biometryNotEnrolled`）**は、文を分けて「設定アプリで Face ID / Touch ID を登録してください」**（登録を始めるとき・鍵の1行を出すときも同じ。`Pairing.kt:35`、`MainActivity.kt:785`。未確認: 未登録の実機で、鍵の作成がどのエラーで失敗するか）。
- 署名に失敗したとき、利用者がやめた（`LAError.userCancel` など）なら何もしない。鍵が使えなくなっていたら、7.6節 E23 の順で鍵を作り直す（接続を閉じてから鍵を変える。`Pairing.kt:96-100`）。**案内は、利用者が設定で作り直したときと同じ**: 成功したら「鍵を作り直しました。各 PC に登録し直してください」、失敗したら、6.7節の「鍵を作れない」の2行のどちらか。この2つの見分けは実機でしか確かめられない。
- パスコードでの代わりの認証は許さない（Android の BIOMETRIC_STRONG と同じ）。
- PC の一覧を `UserDefaults` に置かないのは、iCloud のバックアップに中継のタグが入るのを避けるため。
- シミュレータでは `.biometryCurrentSet` 付きの鍵を作れない（1章）。配布ビルドと Debug のビルドはシミュレータでも本物の実装だけを持つので、シミュレータでは「鍵を作れませんでした。もう一度」と出る。UI テストは UITest 構成の差し込み口を使う（9.4節）。

### 7.5 前面と裏

**最初の値**（ iOS 27.0 のシミュレータで測った）: 本物の起動は `.inactive` → `.active` の順で、`.background` は来ない。`RootView` は、今の値を最初に1回受け、その後は変わるたびに受ける（`.onChange(of:initial:)`）。**`UIHostingController` に載せただけのビュー（単体試験）では `.background` から始まる**ので、試験は `.environment(\.scenePhase, .active)` を付けて載せる（道具は1つ。`AppTests/Support/Mounting.swift`）。

| `scenePhase` | すること |
|---|---|
| `.active` になった | 覆いを外してよい条件（7.1節。前面にいて、収録の状態が「収録していない」）を確かめ、そろっていれば外す。切れている PC につなぐ（7.6節「接続を始める条件」がそろっているときだけ。**前面の状態が「前面でない → 前面」に変わったときだけ**で、前面にいる間の `.inactive` → `.active` では何もしない（**「裏」は、`.background` から、次の `.active` まで**。戻る途中の `.inactive` は、まだ裏 = 7.6節「自動の認証」の (b)。接続・認証・一時の知らせ・置き場の掃除が、同じ定義を使う）。裏へ回る処理がまだ閉じている途中なら、閉じ終わってから1回だけ）。裏から戻ったのなら、自動の認証の (b) |
| `.inactive` になった | 覆いを出す。接続はそのまま（Face ID の表示、コントロールセンター、アプリの切り替えの途中でもここを通る） |
| `.background` になった | 7.6節「③の手順」のとおり（待っている署名とつなぎ直しを無効にする → 閉じる相手と終わりのメッセージを固める → 門を閉じる → 鍵をかける → 片付ける → 閉じる処理を待つ）。大きな回答（画像つき）を送っている途中でも、終わりのメッセージを待って裏で送り続けない。送り切る前に前面へ戻ったときは、閉じる処理を最後まで行ってからつなぎ直す（閉じかけの接続を使い回さない） |

写真やファイルを選ぶ画面はアプリの中のシートなので、`.background` にならない。Android の「選んでいる間は画面を閉じない」（`ScreenActivity.kt:1138-1146`）の特別扱いは要らない。

- 場面が裏の状態で付いた時は、`start()` より先に「裏にいる」を立てる（つながない・認証の印を立てない）。
- 外から一覧を開いた時（通知・近道）は、自動の認証 (a) に入らない。

### 7.6 状態の持ち主、出来事ごとの手順、片付け

**押せる知らせの持ち主**（6.7 の続き）: 知らせは `UIState.arrival`（`serial` は出すたびに進み、消した後も戻さない）。出すのは `AppModel.showArrival`、消すのは `AppModel.dropArrival`（5秒・裏へ回った時・② の PC の分・③・パネルか設定を開いた時・押した時）。新しい質問の数えは `Coordinator.seen`（PC ごとの基準。つなぎ直し・つないだ直後・② の後は消して、最初の一覧は基準だけ）。出す条件は `AppModel.arrivalAllowed`（`canOpenDecisionsFromOutside`、裏でない、覆いの中でない）。

**この節が、接続の状態・出来事ごとの手順・片付けの決まりの唯一の置き場である。

**状態の持ち主**

| 状態 | 持ち主（ここだけが書き換える） |
|---|---|
| PC ごとの接続の状態（切れている・つなぎ中・見出しだけ・`operate_ok` 待ち・操作できる）、世代、`beat`、取り消されたか、自動の認証を止めているか | `ConnectionManager` |
| 接続の送信の門（大きな通を送ってよいか） | `ConnectionManager`（`RelayLinking.setOperable` を呼ぶ） |
| 判断待ちの一覧と本文 | `DecisionStore`（書くのは `ConnectionManager` だけ） |
| 添付で外した直前の1枚（「元に戻す」用）・添付の縮小（メモリだけ） | `DecisionDetailModel`（`removed`）。縮小は添付の行（`AttachmentSection`） |
| 下書きと、確定した回答の送信待ち | `AnswerTracker` |
| 今見ている PC（変えるのは `AppModel` から呼ばれる `select` だけ）、画面の番号、PC ごとの「開く応答待ち」と「捨てる」の印、表示できる大きさか、合図 | `ScreenSession` |
| 端末の中身 | `TerminalRendering`（作り直すのは `ScreenSession` の `onReset` の1か所だけ）。**端末の部品が別の実体に付け替わったとき**（画面の作り直しで、空の新しい端末が付いた）は、**画面が開いているかを見ずに、1つの処理を通す。この処理は、前の端末について知っていた事を全部忘れるだけで、自分では画面を開かない**: 端末の大きさ（列・行）を「まだ分からない」に戻し、「最後の画面がある」印・ペインの範囲・合図・待っているファイル・大きさを送る予定・古い送り先を捨てる（新しい端末は空。切れて閲覧のみだったなら、中央の文に戻る）。画面の番号があれば `screen_close` を送って閉じた扱いにし、**開く応答待ちなら「捨てる」の印を立てるだけで、何も送らない**（番号がまだ無いので閉じられない。同じ接続に `screen_open` を重ねない）。「利用者が押すまで自動で開かない」印は変えない。**開き直しは、下の「画面を開くとき」の条件が、新しい端末の最初の配置で自然に起こす**（大きさが初めて分かった）。印つきの応答待ちは、応答が来た時に今までの決まりで解ける。**端末は、最初の配置で「表示できるか」を必ず1回知らせ、知らせる順はいつも「表示できるかが先、大きさが後」**（前の端末の「表示できない」も、前の端末の大きさも、新しい端末に持ち越さない）。付け替えた時に、前の端末がまだ残っていれば、その知らせの口を先に外す。**外された端末を、配線が生かし続けない**: 端末の部品と、その上の透明なビューは、片方だけが相手を強く持つ（逆向きは弱く持つ）。アプリの側の閉包も、端末を弱く持つ。画面から外された端末は、**自分の**モデルと閉包を外す（先に付いている別の端末の配線には触らない）。外された端末は解放され、古い画面と履歴がメモリに残らない |
| 覆いを出すか | `Lifecycle`（7.1節の1つの判定。初めは「出す」） |
| エラーの帯の文、一時の知らせ（6.7節） | `AppModel`（出す時・消える時は 6.7節） |
| 「このパネルを開いている間に、この端末の回答が `answered` になった」（`answeredHere`） | `DecisionsPanelModel` |
| 自動で認証を出してよい印（立てるきっかけは下の「自動の認証」の3つだけ） | `UnlockCoordinator` |
| 署名の番号（進めると、待っている署名の結果が無効になる）、接続を始めてよいか（下の「接続を始める条件」の3つ）、閉じる処理が固めた接続の一覧、つなぎ直しの待ち（PC ごとに1つ。止める所は 7.6節「番号と実体の表」の「接続の世代」の行） | `ConnectionManager` |
| 出来事の順番 | `Coordinator`（`IkesuFeatures`）。`ConnectionManager` は出来事を1つずつ `Coordinator` へ知らせ、ほかのモデルを直接は呼ばない |
| 10分後の予約（対象の判断待ちの id と PC の id。メモリだけ。この端末の中の通知の予約の状態） | `ReminderModel`（作るのは `AppModel` だけ） |
| 外から一覧を開く要求（受けてから30秒の1つだけ） | `AppModel` |
| 書きかけを捨てた PC の印（`draftsDropped`）と、その知らせを出すか | `Coordinator`（`AppModel` ではない）。印は、知らせを出した時・登録を外した時に取り除く |

**片付けは3種類**（どれも、対象の PC を各モデルまで渡す）

| 種類 | 起きるとき | 対象 |
|---|---|---|
| ① 通信が切れた（閲覧のみで残す） | 前面で、ふつうに通信が切れた（取り消し・理由不明の 1008・受信のあふれ・復号の失敗や形の違う通、でないもの）。上限で自分から閉じたとき（E26）も同じ | その PC だけ |
| ② 1台の鍵がかかった | `operate_expired`、`operate required`、`operate rejected`、取り消し、理由不明の 1008、受信のあふれ、復号の失敗や形の違う通、接続を作れなかった（E27）、PC を消した、鍵を作り直す（全部の PC に1台ずつ） | その PC だけ。書きかけを捨てた時は、その PC に印を付ける（6.7節の知らせ） |
| ③ 全体の鍵がかかった | 裏へ回った | 全部の PC。書きかけを捨てた PC には、同じく印を付ける（6.7節の知らせ。認証の後に1回） |

**片付けの表**（○ = 捨てる・閉じる・止める、— = 触らない。①② は、その PC に属するものだけ）

| 状態 | 持っている所 | ① 通信断 | ② 1台の鍵 | ③ 全体の鍵 |
|---|---|---|---|---|
| 判断待ちの本文・選択肢・コマンド | `DecisionStore` | **切れた時点で、その PC の本文が読めていれば（7.7節の1つの判定 = `canReadBody`）、閲覧のみで残す**（操作できる間は、いつも読める。**残した後の、握手の前に終わったつなぎ直しの失敗でも、残ったまま**）。読めていなければ見出しだけ | ○（見出し・場所・件数だけ残す。取り消し・PC を消したときは見出しも消す） | ○（見出しだけ残す） |
| 回答の下書き（選んだ選択肢・コメント・添付） | `AnswerTracker` | —（残す。送れないだけ） | ○ その PC の判断待ちの分 | ○ |
| 回答に失敗した理由（PC の文。`.failed`） | `AnswerTracker` | —（残す） | ○ その PC の判断待ちの分（状態は「送っていない」に戻る。**回答済み = `.answered` は残す**）。画面も、鍵の間は出さない | ○（同じ） |
| 確定した回答の送信待ち | `AnswerTracker`（画面に出さない置き場） | 結果待ちを「再接続待ち」にする | 残す。**結果待ちを「再接続待ち」に変える**（`unknown` = 利用者の確認待ちは、そのまま）。同じ登録先が認証し直された後に1回送る。**取り消し・PC を消した・`operate rejected`・接続を作れなかった（E27）では ○**（`unknown` も含めて、その PC の分を 0 にする。復旧しても送り直さない。ほかの PC の分には触らない） | 残す。②と同じく「再接続待ち」に変える |
| 端末の画面と履歴 | `TerminalRendering` | —（最後の画面を読めるまま残す。操作はできない） | ○ 今見ている PC のとき（作り直す） | ○ |
| 画面の番号・開くまで待っているファイル・大きさを送る予定・**送り先の番号**（進めると、写真・ファイル・録音・押し続けが覚えた送り先が無効になる） | `ScreenSession` | ○ 今見ている PC のとき | ○ 今見ている PC のとき（**今見ていない PC の片付けでは触らない**。表示中の PC へ送る途中の写真や録音を無効にしない） | ○ |
| 開く応答待ち・「捨てる」の印・先に届いて取っておいた `screen_data`（**登録 ID ごとに持つ**） | `ScreenSession` | ○ その PC の分 | ○ その PC の分（**今見ていない PC でも捨てる**。接続を閉じた後は、応答がもう来ない） | ○ 全部 |
| 今見ている PC の選択 | `ScreenSession` | —（変えない） | —（PC を消したときだけ、下の「今見ている PC」の決まりで選び直す） | —（変えない。戻ったときに同じ PC の画面を開く） |
| 端末の入力欄の打ちかけの文字 | `InputLineModel` | —（残す） | —（**残す**。利用者自身が打った文字で、PC の中身ではない。`ScreenActivity.kt:1138-1157, 1216`） | —（**残す**。覆いは今までどおり出る。7.1節）。**捨てるのは、今見ている PC を替えた・消したときだけ** |
| 待っている修飾キー | `ExtraKeysModel` | —（残す） | ○ 今見ている PC のとき | ○ |
| 送った時の判断待ちの中身（送信中に一覧から消えたときに、詳細が出す分） | `AnswerTracker` | —（残す） | ○（**送信待ちは残っても、中身は消す**） | ○（同じ） |
| 「進めている最中」（PC のメニュー・ダイアログへキーを送り、PC の合図を待っている印）。**立てる・下ろす・3秒の時計・諦めた時・閉じる操作・同じ問いの見分け・行の対応づけ・止める物の決まりは、`RULES.md` の `ScreenSession.progressing` と `ScreenSession.InputResult`**（ここに書き写さない。Android との違いは 3節の C4。知っている制約は 11.1節の 3・4。Esc の後に別のダイアログが出る2つの根拠は `internal/tui/prune_dialog.go:233`・`internal/client/idle_panes.go:242`）。**この表が決めるのは、右の3列だけ**: ①②③ は、今見ている PC の画面の番号を消すので、下りる。**表示できない大きさ（E24）では下りない**（E24 の行） | `ScreenSession` | ○ | ○ | ○ |
| 「利用者が端末を選んでいる」（外付けキーを PC へ送る式の片方。6.3節） | `InputLineModel` | —（残す） | —（残す） | —（残す。場面が作り直されても残る。PC を替えても変えない） |
| 保存の知らせを待っているファイルの数と名前 | `ScreenSession` | ○（1回知らせる。7.0節） | ○（同じ） | ○（戻った時に知らせる） |
| 10分後の予約（対象の判断待ちの id と PC の id） | `ReminderModel` | —（残す。裏で鳴るための物。対象の id は本文・選択・下書きではない） | —（鍵の失効では残す。取り消し・PC の登録の削除の分だけ、Coordinator が消す） | ○（0台になった時、対象の無い予約も消す） |
| 外から一覧を開く要求（受けてから30秒） | `AppModel` | —（30秒で捨てる） | —（30秒で捨てる） | —（30秒で捨てる） |
| 保存先の帯（PC 名とパス。3秒の時計つき） | `FileSendModel` | —（残す。時計が消す） | ○ その帯の PC のとき（時計を取り消し、同じ所で帯を消す） | ○（同じ）。**PC を替えただけでは消さない**（文に PC 名があり、3秒で消える） |
| 押し続け（追加のキーのくり返し・吹き出し、**外付けキーのくり返し**）、スクロール（引きずりと慣性）、タップで覚えたマスと送り先 | `ExtraKeysModel`・`TerminalInteractionModel` | ○ | ○ | ○ |
| 「利用者が押すまで自動で開かない」印（下の「画面を開くとき」の (vi)） | `ScreenSession` | —（下ろさない） | —（下ろさない） | —（下ろさない。つなぎ直して認証が通った E5 の (4) で下りる） |
| ikesu のメニュー・ダイアログ、スペース名 | `ScreenSession`（`NativeUiModel` は、これを読むだけで、自分では持たない） | ○（何も送らずに閉じる。**Esc も送らない**） | ○ | ○ |
| ペインの範囲 | `ScreenSession` | —（**最後の画面と一緒に残す**。長押しでペインの文字を写すのに使う。`ScreenActivity.kt:1207-1215`） | ○（端末を作り直すときに捨てる） | ○ |
| ペインの文字のシート、長押しのメニュー | `TerminalInteractionModel` | —（**残す**。手元だけで終わる項目は、切れていても使える。PC へ送る項目は、押した時に送り先を確かめる。**メディアを開く項目は、PC へ送る項目に入れない**: いつも出し、選んだら 7.7節の1つの口で開き、開けなければ「顔・指紋で開いて接続中にすると取得できます」） | ○ | ○ |
| ビューア（画像・動画・HTML）、共有シート | `ViewerModel` | —（開いているものは見続けられる） | ○ その PC から取ったもの | ○ |
| 取りに行っている途中のメディア | `MediaFetcher` | ○（作りかけを消し、「開けませんでした: 接続が切れました」） | ○（知らせは出さない） | ○（同じ） |
| 取り終えて置き場にあるメディアを開く途中（再生できるかを調べている途中の動画を含む） | `MediaFetcher`・`ViewerModel` | —（続ける。閲覧のみでも開く） | ○ | ○ |
| 読み込んでいる途中の写真・ファイル（**選んでいる途中は、モデルが持たない**: 送り先・始めた時の詳細は、選ぶ画面を1回出すごとに作る物が持つ。7.0節「選ぶ画面の結果」） | `FileSendModel`・パネルのモデル | ○ 画面へ送る分。添付は — | ○ | ○（選ぶ画面は、出している画面の側が閉じる）。**画面へ送る分の「読み込んでいます…」の表示は、送り先が無効になった時に消える**（片付け・PC の切り替え・E24。読み込みが終わるのを待たない。古い読み込みの終わりは、新しい読み込みの表示を消さない。決まりは ソースの `FileSendModel.progress`） |
| 録音と文字起こしの結果 | `VoiceModel` | —（続ける。PC の画面へ打つ分は、文字になった時に送れなければ入力欄へ足す。コメントへの追記は下書きへ） | PC の画面へ打つ分: —（続け、入力欄へ足す）。コメントへの追記: ○ その PC の判断待ちの分（下書きが消えるため） | ○（止めて捨てる。戻った時に知らせる） |
| PC 名の一覧が出ているか（`ui.showMachines`） | `AppModel` | — | — | ○（閉じる） |
| PC 名の小さな一覧が出ているか（`ui.machinePopupShown`。開く・閉じる条件は 6.1節の PC 名の長押し） | `AppModel` | — | — | ○（閉じる） |
| 登録の途中（QR の中身、6桁、貼った接続情報 = 調べた結果と、**欄の文字そのもの**。欄の文字は、画面ではなく `SettingsModel` が持つ。**QR の登録を始められなかった理由の文（鍵を作れない・読み取れない・カメラが許可されていない）も、③ で消す**。登録の失敗の文と完了は、消さない） | `PairingModel`・`SettingsModel` | — | — | ○（接続も閉じる） |
| 始めた時点の送り先を覚えている待ちの操作（7.0節） | 各モデル | ○ PC へ送るもの。手元の下書きだけを変えるものは —（続ける） | ○ | ○ |

時間のかかる処理の途中にこれらが起きたときの決まりは、この節の最後の「時間のかかる処理と出来事の組み合わせ」の表にまとめた（鍵がかかった後に、調べ終えた動画のビューアが開く、ということを起こさない）。

**受信と終わりの順**: 接続の終わり（E19・E20・E21）は、**その接続から受信済みのメッセージを全部処理した後に**適用する。bridge は `operate_expired` や `operate rejected` を送ってすぐ閉じる（`hub.go:1174-1178, 1502-1506`）ので、終わりを先に処理すると、鍵をかけるはずの本文が閲覧のみで残る。逆に、こちらから接続を捨てるとき（③・E23・PC を消した・一覧の入れ替え）は、**先に世代を無効にする**（その後に届くものは E18）。

**出来事ごとの手順**（手順は上から順に行う。「誰が」は順番を決める側）

| # | 出来事 | 条件 | 手順 | 誰が |
|---|---|---|---|---|
| E1 | 握手が終わった | — | 状態を「見出しだけ」。`beat = 0`。送信の門は閉じたまま。今見ている PC なら、下の「自動の認証」の (c) | `ConnectionManager` → `Coordinator` |
| E2 | `notice` | 状態が「見出しだけ」「`operate_ok` 待ち」 | 見出しを入れる。閲覧のみで残している本文があるときは、それを消さずに見出しだけ合わせる（`ReadRetention.kt:30-56`）。入れた後で、一覧が変わったと知らせる（E13 の下の行） | `ConnectionManager` |
| E3 | `notice` | 状態が「操作できる」 | **無視する**（本文を見出しだけに戻さない。bridge は `notice` と `snapshot` を別々に送るので、`snapshot` の後に遅れて来ることがある。`hub.go:432-453`、`DecisionService.kt:403`） | `ConnectionManager` |
| E4 | 署名を送った | — | その世代を「`operate_ok` 待ち」に | `ConnectionManager` |
| E5 | `operate_ok` | 「`operate_ok` 待ち」で世代が同じ | (1) 状態を「操作できる」。(2) 送信の門を開ける。(3) `AnswerTracker.operable`（再接続待ちの確定した回答を1回ずつ送る。`unknown` のものは送らない）。(4) 今見ている PC なら、`ScreenSession.reopen()`（「利用者が押すまで自動で開かない」印を下ろし、送り先の番号を進めてから、下の「画面を開くとき」の条件を確かめて画面を開く） | (1)(2) `ConnectionManager`、(3)(4) `Coordinator` |
| E6 | `operate_ok` | 上を満たさない（署名を送っていない・世代が違う） | 無視する | `ConnectionManager` |
| E7 | `snapshot` | 「操作できる」 | 本文を入れる。「今の世代で `snapshot` を受けた」を立てる（切れた・鍵がかかったら下ろす）。入れた後で、一覧が変わったと知らせる（E13 の下の行） | `ConnectionManager` |
| E8 | `snapshot` | 「操作できる」でない | 無視する | `ConnectionManager` |
| E9 | `operate_expired` | — | ②の手順。**今見ている PC のときは、続けて一時の知らせ「顔・指紋で開いた時間が切れました」**（`ScreenActivity.kt:1216`。見ていた端末が急に消える理由を伝える） | `Coordinator` |
| E10 | `error` で `message` が `operate required`、`sequence` が**文字列** | — | (1) `AnswerTracker.handle`（**7.0節「送信待ちの状態と出来事」の表の「`operate required`」の行**。結果待ち・再接続待ちは「失敗」として消え、`handle` は「失敗」を返すが、一時の知らせは出さない。確認待ちは、そのまま）。**(2)(3) は、`handle` が受け入れたかどうかに関係なく行う**。**E13 の後の2つ（整理・閉じる判定）は行わない**（次の ② が、その PC の詳細を閉じる）。(2) ②の手順（その PC の下書きを捨てる。**終わった時点で下書きは残っていない**）。(3) エラーの帯に「顔・指紋で開いた時間が切れました。開き直してから、もう一度回答してください」。Android と同じ順（`DecisionService.kt:407-410`） | `Coordinator` |
| E11 | 同上、`sequence` のキーが無い、**または `null`** | — | ②の手順（`null` は、`later` を送って時間が切れていたときに返る。下の「`sequence` の3つの場合」。**`null` のときは、その PC が「開く応答待ち」でも、応答としては扱わない**: `openFailed` を呼ばず、接続の側の `screen_opened` の期限も消さない。`ScreenSession` の応答待ちは、② の片付けとして捨てる）。今見ている PC のときは、E9 と同じ一時の知らせ | `Coordinator` |
| E12 | `error` で、**`sequence` のキーが無く**、`message` が `operate rejected`（`sequence` が文字列なら、文が何でも、E10 か E13） | — | (1) その PC を「自動の認証を止めている」にする。(2) ②の手順（送信待ちも捨てる）。(3) エラーの帯に「この PC に登録された鍵と合いません。PC に登録し直してください」。**(2) で送信待ちの回答を1つ以上捨てたときは、1つの文にまとめて**「この PC に登録された鍵と合いません。PC に登録し直してください。送信中だった回答は、PC に届いたか分かりません」（帯は1つなので、別々に出すと、後の文が前の文を消す）。bridge はこの後に接続を閉じる（`hub.go:1502-1506`）。つなぎ直しはするが、**自動では認証を出さない**（下の「自動の認証」の (c) の条件）。利用者が「顔・指紋で開く」を押したときは、止めている PC にも署名を送る。**同じ起動中は**、止めるのを解くのは、その PC を登録し直したときと、押した結果 `operate_ok` が来たときだけ（印は保存しない。7.4節） | `Coordinator` |
| E13 | `answer_result`、`sequence` が**文字列**の `error`（上の2つ以外） | PC と `sequence` の両方が合う送信待ちがある | `AnswerTracker.handle`（7.0節）。合うものが無ければ無視。**受け入れた結果を、1回だけ一時の知らせにする**（6.7節「回答の結果の知らせ」。文は Android と同じ。`reauth` も受け入れる結果）。その後で、下の行と同じ2つを行う。**`unknown` だけは順が逆**: 先に下の行の (1)（整理）を行い、解かれなければ PC の文、解かれたら整理の知らせだけを出してから、(2)（閉じる判定） | `Coordinator` |
| E13a | 判断待ちの一覧が変わった（E2・E7 で入れた後に `ConnectionManager` が知らせる） | — | (1) その PC が今の世代の `snapshot` を受けていれば、`unknown` のまま一覧から消えた送信待ちを解いて、知らせを出す。(2) 閉じる判定を呼ぶ（どちらも 6.7節「回答の結果の知らせ」） | `Coordinator` |
| E14 | `sequence` の**キーが無い** `error` のうち、下の「キーが無い `error` の分け方」の表で「それ以外」のもの | その PC の接続が「開く応答待ち」（今見ている PC でなくてもよい） | (1) その PC の応答待ちを解く（接続の側の `screen_opened` の期限も解ける）。(2) **「捨てる印」が付いていた**（待っている間に別の PC へ移った・端末が別の実体に替わった・応答より先に届いたデータが上限を超えた）: 帯は出さない。その時点で同じ PC を見ていれば、「画面を開くとき」の条件を確かめる（全部そろえば `screen_open` を1回送る。「利用者が押すまで自動で開かない」印が立っていれば、開かない）。(3) 「捨てる印」が無かった: 待っているファイルと、大きさを送る予定を捨て、**「利用者が押すまで自動で開かない」印を立て**（下の「画面を開くとき」の (vi)）、エラーの帯に「PC 側: <message>」を出す（「開き直す」は、6.7節の表で 10 の行が選ばれている間に出る。押すと `ScreenSession.reopen()`）。自動では開き直さない（開けない PC に送り続けない。**パネルのシートを閉じて端末が見えた・大きさが変わった、でも開かない**）。印を下ろす時は、下の「利用者が押すまで自動で開かない」印の1か所（`ScreenActivity.kt:1217`）。**送り先の番号は進めない**（読み込み中の写真・録音の結果は、組み合わせの表の「ウ」）。**判定と状態の変更は `ScreenSession.openFailed` が1回で行い、結果を3種類で返す**: `.failed`（「捨てる印」なしで解いた = (3)）、`.discarded`（「捨てる印」つきで解いた = (2)）、`.notOpening`（応答待ちでなかった = E15） | `Coordinator` |
| E14a | `sequence` の**キーが無い** `error` で、文が `判断待ちが見つかりません`（`later` の返事。対象がもう無い） | — | 文を一時の知らせに出す（「PC 側: <message>」）。**画面の開く応答待ち・印に触らない**（`openFailed` を呼ばない）。回答の照合にも使わない | `Coordinator` |
| E14b | `sequence` の**キーが無い** `error` で、文が `保存できませんでした` で始まる、または `ファイルが大きすぎます`（ファイルの保存の失敗。`screen_file_saved` は来ない） | — | その PC が今の画面の PC で、保存の知らせを待っているファイルがあれば、**その数を1減らし、0 になったら送っている間の表示を消す**（「保存できたか分かりません」は出さない。**「返事の対応が分からない」印が立っている間は、数を減らさずに、表示だけを消す** = 下の表の `stale beat`・`permission denied` の行。数を増やす・減らす・0 にする時の全部は、`RULES.md` の `ScreenSession.unconfirmedFiles`）。文を一時の知らせに出す（「PC 側: <message>」）。**画面の開く応答待ち・印・画面の番号に触らない**（画面は開いたまま） | `Coordinator` |
| E15 | 同上の「それ以外」で、その PC の接続が「開く応答待ち」でない（`openFailed` が `.notOpening`）。または、文が `stale beat`（`screen_open` には `beat` が無いので、開く要求の返事ではない。**開く応答待ちでも `openFailed` を呼ばない**） | — | **文が `stale beat`・`permission denied` で、その PC が今の画面の PC で、保存の知らせを待っているファイルがある時は、下の表のその行が先**（帯は出さず、一時の知らせを2つ出す。この行は行わない）。そうでなければ、エラーの帯に「PC 側: <message>」を出すだけ（印は変えない。「開き直す」が出るかは、6.7節の表で 10 の行が選ばれるかどうかのまま） | `Coordinator` |
| E15a | `sequence` が **`null`** の `error`（`operate required` 以外。`later` が `permission denied`・`stale beat` で断られた） | — | エラーの帯に「PC 側: <message>」を出すだけ。**回答の照合にも、開く応答待ちにも使わない**（`openFailed` を呼ばない） | `Coordinator` |
| E16 | `media_*` | — | `MediaFetcher.handle`（PC・世代・`request_id` が合うものだけ） | `Coordinator` |
| E17 | `screen_*` | 世代が今の接続と同じ | `ScreenSession.handle`（下の「画面のメッセージの照合」） | `Coordinator` |
| E18 | どのメッセージでも | 世代が古い | **無条件に捨てる**（返事も送らない。古い接続はもう閉じている） | `ConnectionManager` |
| E19 | 通信が切れた（ふつう。こちらで閉じた「応答の期限」と、種類の分からない終わりを含む。下の「切れた理由の見分け」） | — | (1) 送信の門を閉じる。(2) 状態を「切れている」。(3) 片付け①。**このとき、結果待ちから「再接続待ち」に変わった回答が1つ以上あれば、一時の知らせ「接続が切れました。つながって認証すると、回答を送り直します」を1回**（`MainActivity.kt:179-183`）。(4) `Backoff` の時間でつなぎ直す（取り消しの印が立っている間は、予約しない = E20 の (4)。**つなぎ直しの回数を 0 に戻すのは、握手が終わった・回線が戻った・前面へ戻った、の3つ**。数え続けると、前面で数回切れただけで毎回60秒待つことになる。`DecisionService.kt:250, 275, 324`） | (1)(2)(4) `ConnectionManager`、(3) `Coordinator` |
| E20 | 通信が切れた（取り消し） | — | (1) 門を閉じる。(2) 取り消しの印（PC の画面は 6.7節の 3 の行になり、入力欄と送信は出したまま無効）。(3) ②の手順（見出しも送信待ちも捨てる）。(4) `Backoff` の待ちではつなぎ直さない。**取り消しの印は、握手が終わる（E1）まで立ったままで、立っている間は、試し直した接続が握手の前にどの理由で終わっても（応答の期限 = E19、理由不明の 1008 = E21、接続を作れなかった = E27）、予約しない**（その出来事の片付けは、その行のとおりに行う。行わないのは、つなぎ直しの予約だけ）。**表示も、取り消しの印が先**（最後に切れた理由が替わっても、6.7節の表の 3 の行のまま。表は上から順なので、3 が 4・4a・6・7 より先）。**E27 と同じく、前面へ戻った・回線が戻った時に1回だけ試す**（中継の一時的な誤りで切れたままにしない。「接続を始める条件」） | 同上 |
| E21 | 通信が切れた（理由不明の 1008、**受信のあふれ**、**復号の失敗・形の違う通**） | — | (1) 門を閉じる。(2) ②の手順（閲覧のみで残さない）。(3) つなぎ直す（取り消しの印が立っている間は、予約しない = E20 の (4)）。つなぎ直しが 403 なら E20。**知らせる理由は3つを区別する**（`unknownPolicyClose`・`overflow`・`protocolViolation`。扱いは同じで、記録と試験で見分ける） | 同上 |
| E22 | 裏へ回った | — | ③の手順 | `Coordinator` |
| E23 | 鍵を作り直す・消す（利用者が設定で押し、確認で「作り直す」を選んだ。署名で「鍵が無効」と分かった） | — | **いちばん始めに、種類が「鍵」の帯（前の作り直しの「鍵を作り直しました。…」）を消す**（下の、読めずに終わる時も、消してから一覧の帯を出す）。**次に、PC の一覧をまだ読めていなければ、読み直す**（7.4節の表の「鍵を作り直す」の行。読めなければ、鍵を変えずに終わる）。**鍵を変える前に** (1)〜(4) を行う。(1) 署名の番号を進める（待っている署名を無効にする。古い鍵の署名が後から返っても送らない）。(2) **その時点で生きている全部の接続**（操作できるもの・`operate_ok` 待ち・見出しだけ・つなぎ中）を、**同期で閉じて、接続の実体を外し**（順は `RULES.md` の `ConnectionManager.setMachines`。終わりのメッセージは送らない。全部同期なので、(5) より前に閉じ終わっている。4.1節。**③ で固めて閉じている途中の接続は、ここでは触らず、`shutdown` に任せる**。**PC ごとの状態（取り消しの印・切れた理由・自動の認証を止めている印）は残す** = 状態が「切れている」になるだけ）、つなぎ直しの待ちを止め、**鍵の変更による禁止**を立てる（下の「接続を始める条件」。裏へ回る閉じる処理が終わっても、この禁止は解けない）。(3) 全部の PC に、1台ずつ ②の手順（古い鍵で取った本文・画面・ビューアを残さない）。(4) 全部の PC を「自動の認証を止めている」にする。(5) **ここで鍵を変える**（古い鍵を消し、新しい鍵を作って保存する）。(6) 成功したら、**先に**エラーの帯に「鍵を作り直しました。各 PC に登録し直してください」を出し（設定の中にも同じ帯が出る）、**その後で**鍵の変更による禁止を解く（「接続を始める条件」がそろっていればつなぎ直す）。**帯が先**: つなぎ直しの中で E27 が出す帯「送信中だった回答が PC に届いたか分かりません…」を、鍵の帯で消さない（その時、鍵の帯は消えるが、登録し直しが要ることは、次に開く時の「この PC に登録された鍵と合いません」で分かる）。PC を登録し直すと、その PC の印が外れる。(7) **失敗したら**（消せない・作れない・保存できない）、接続は閉じたまま・操作できないままにして、設定に、失敗の理由に当たる文（6.7節の「鍵を作れない」の2行）を出す。**この文がある間の扱いは、7.4節の表の「作り直しに失敗したまま」の列**（文を書くのは、この (7) と、消す (6) だけ）。もう一度押すと、**同じ入口を (1) から通し**（何も無い段は、空振りするだけ。(4) は、その時に登録されている全部の PC = 失敗の後に足した PC も入る）、成功すれば (6)。それまでは、前面に戻っても・回線が戻っても、つながない（アプリを起動し直したときは、ふつうにつなぐ。鍵が無ければ認証は出ず、見出しだけが出る）。**署名で「鍵が無効」と分かって自動で作り直したときも、(6)(7) の文言と扱いは同じ** | `Coordinator` |
| E24 | 表示できる大きさでなくなった・戻った（20 列に足りない・1 行も入らない。5.1節） | — | `ScreenSession.setDisplayable(false)`: 入力・応答・ファイルを受け付けない。開くまで待っているファイルを捨てる。**それまでに覚えた送り先を全部無効にする**（押し続け・慣性・読み込み中の写真・録音が、戻った後に送られない）。**覚えていた端末の大きさと、最後に送った大きさも忘れる**（200ms の待ちも取り消す。端末の付け替えと同じ処理）。**画面は閉じない。出ているメニュー・ダイアログと「進めている最中」にも触らない**（7.6 の片付けの表の「進めている最中」の行）。`true` に戻っただけでは何も送らず・開かず、**その後に端末が知らせる大きさ**（端末は、表示できると知らせた後に、前と同じ大きさでも必ず知らせる）で、開く・大きさを送る | 端末の包み → `ScreenSession` |
| E25 | `beat`（bridge が5秒ごとに送る） | 世代が同じ | その接続の `beat` の値を、届いた `n` にする（8.1節。操作のメッセージに入れる値）。ほかの状態は変えない | `ConnectionManager` |
| E26 | 上限で閉じた（握手から 24時間たった、または送った通が 2^31 に届く手前の上限に達した。8.3節「接続の作り直し」） | — | `RelayLink` が自分で接続を閉じる。**その後は E19 と同じ**（ふつうに通信が切れたときと同じ道。専用の出来事・専用の手順は無い。つなぎ直しの待ち方も同じ）。手前で空いている時を選ぶことはしない（Android にも無い。`RelayCrypto.kt:95` が 2^31 で止めるだけ。裏へ回ると接続を全部切るので、上限に届くのは、前面に出したまま1日置いたときだけ）。その瞬間に送信中の回答は「再接続待ち」になって認証の後に送り直され、取得中のメディアは失敗になる（押し直す） | `RelayLink` → E19 |
| E27 | 接続を作れなかった（`LinkMaking` が投げた。接続先の URL を作れない・`room` や `bridge` の鍵を復号できない・Noise の鍵を読めない） | — | (1) その PC の接続を作らない（空の値で作らない）。(2) 状態を「切れている」、切れた理由を「準備できなかった」にする（6.7節の 4a）。(3) **その PC について、②の手順（1台の鍵がかかった）と同じ片付けを通す**（理由は「準備できなかった」。**E27 専用の道は作らない**。前の接続が切れたときに閲覧のみで残していた本文・下書き・**送った時の判断待ちの中身**・開いている詳細・メディアを、② と同じ手順で消す。**確定した回答の送信待ちも捨てる**（片付けの表の「確定した回答の送信待ち」の行の ○。`unknown` も含めて、その PC の分を 0 にする。原因を直してつながっても、送り直さない。捨てたものが1つ以上あれば、取り消し・PC を消したときと同じ帯「送信中だった回答が PC に届いたか分かりません。PC で確かめてください」）。順は、状態を変える → ②の手順の 3 と 4。つながったことの無い PC なら、消すものが無いだけ。知らせも ② と同じ）。(4) **自動のつなぎ直しを予約しない**（同じ理由でくり返すだけ）。次に「接続を始める条件」を確かめる出来事（**前面へ戻った・回線が戻った、の2つだけ**）で、もう1回だけ試す。**PC の一覧が変わっても、鍵の作り直しが成功しても、試さない**（一覧の入れ替えは、残っている PC の接続にも状態にも触らない。操作鍵を作り直しても、接続を作れない原因は変わらない）。ほかの PC には影響しない。登録の途中（8.4節）で起きたら、登録を失敗にして何も保存しない | `ConnectionManager` |

**`sequence` の3つの場合**（`error` を分けるときに、必ず3つを別に見る）: bridge は、`answer` と `later` の両方について、断るときに `sequence` のキーを入れる（`internal/bridge/android/hub.go:1536-1553`）。`later` は `sequence` を送らないので、そのときの値は **`null`** になる。(1) **キーが無い**: 下の表で、文によって分ける（E11・E12・E14・E14a・E14b・E15）。**キーが無いだけで「画面の要求への返事」と決めない**（`later` は、対象がもう無いときだけ、キーの無い `error` を返す。`hub.go:1594-1596`）。(2) **`null`**: `later` への返事。**文が `operate required` なら E11、ほかは E15a**。どちらも、回答の送信待ちとは照合せず、`screen_open` への応答としても扱わない（`openFailed` を呼ばない。接続の側の `screen_opened` の期限も消さない = 4.1節）。**E15a は、開く応答待ちに触らない。E11 は ②の手順を通るので、その中の片付けとして `ScreenSession` の応答待ちが消える**（応答で解けたのではない。その後に届く `screen_opened` は、照合の表の「応答待ちでない PC から」= `screen_close` を返す。何も届かなければ、接続の側の期限で閉じて、つなぎ直す）。(3) **文字列**: 回答への返事（E10・E13）。試験: `screen_open` の応答待ちの間に `later` を送り、`sequence: null` の `permission denied` が返る → 応答待ちは続き、帯に文が出る。同じ応答待ちの間に、`sequence: null` の `operate required` が返る → ②（応答待ちが消え、今見ている PC なら一時の知らせ）→ その後の `screen_opened` には `screen_close` を返す。 **3つのどれにも当たらない型**（数字・真偽値など）: その `error` を無視する（何も変えない。bridge は送らない）。

**キーが無い `error` の分け方**（上の行から順に当てはめる。bridge が返す文は `internal/bridge/android/hub.go:1220-1223, 1374-1423, 1504, 1594-1596`、`registry.go:731-735`。**分け方はこの表が正**で、ほかの所はここを参照する）:

| 文 | 扱い |
|---|---|
| `operate required` | E11 |
| `operate rejected` | E12 |
| `判断待ちが見つかりません` | E14a（`later` の返事。画面の応答待ちに触らず、文を一時の知らせに出す） |
| `保存できませんでした` で始まる、`ファイルが大きすぎます` | E14b（上の出来事の表の行。ここに書き写さない） |
| `stale beat`、`permission denied` | **その PC が今の画面の PC で、保存の知らせを待っているファイルがあるとき**: `screen_file` への返事か `screen_input` への返事か分からないので、**待っている数を 0 にして送っている間の表示を消し**、一時の知らせに「PC 側: <message>」→「ファイルを PC に保存できたか分かりません。PC で確かめてください」を**この順に**出す（待っているファイルがあったと分かってから、2つとも出す。1秒の決まりで2行になる。帯は出さない。画面の応答待ち・「利用者が押すまで自動で開かない」印に触らない）。**このとき、その画面に「返事の対応が分からない」印を立てる。印は、画面の番号が消える時（7.6節「番号と実体の表」の「画面の番号」の行）まで下ろさない**。印が立っている間は、`screen_file_saved`・保存の失敗（E14b）が届いても、**文（保存の帯・「PC 側: …」）と送っている間の表示の消去だけを行い、待っている数を減らさない**（前のファイルへの遅れた返事を、後から送ったファイルの確認に使わない。返事に、どの要求のものかを見分ける番号が無い = `hub.go:1414-1422`）。印の後に送ったファイルがあれば、片付いた時に「保存できたか分かりません」を出す（**保存できていたファイルに余分に出ることがある。分からないときは知らせる側に倒す**）。**待っているファイルが無いとき**: `stale beat` は E15（開く応答待ちに触らない）、`permission denied` は、**同じ接続（同じ世代）で `screen_opened` が1回でも届いた後なら E15**（採用したかは問わない。**届いた記録の寿命は、接続の世代だけ**: ② でも、世代が同じ間は消えない。アプリは E9〜E12 で接続を閉じない）（開く応答待ち・期限に触らない。同じ接続で画面を開けたのだから、開く要求は断られていない。前の画面への入力への返事 = `screen` は許され `input` が許されていない登録。`internal/cli/bridge.go:504-513`、`hub.go:1244-1246`）、まだ届いていなければ下の「それ以外」 |
| それ以外 | 開く応答待ちがあれば E14、無ければ E15 |

試験: `screen_open` の応答待ちの間に `later` を送り、キーの無い `判断待ちが見つかりません` が返る → 応答待ちは続き、「利用者が押すまで自動で開かない」印は立たず、その後の `screen_opened` が受け入れられる。ファイルを1つ送って `保存できませんでした: …` が返る → 送っている間の表示が消え、画面は開いたまま、次の入力が送れる。**預かったファイルを、開いた後で送る列に積めなかったときも、「画面が開いたら送ります」の表示を消す**。**`stale beat`・`permission denied` と、待っているファイル**（2つの順）: ファイルを1つ送る → キーの無い `stale beat` → 送っている間の表示が消え、一時の知らせが2行。その後は何も届かない → 画面が片付いても「保存できたか分かりません」は増えない。同じ始まりで、後から `screen_file_saved` が届く → 保存の帯が出て、待っている数は 0 のまま。**遅れた返事を次のファイルに使わない（5手）**: F1 を送る → キーの無い `stale beat`（知らせ2行、数 0）→ F2 を送る（数 1）→ F1 の `screen_file_saved` が届く（保存の帯は出る。**数は 1 のまま**）→ 通信が切れる → 「保存できたか分かりません」が1回出る。

**②の手順（1台の鍵）**

1. その PC の送信の門を閉じる。
2. 状態を「見出しだけ」（**握手の前で、接続が残っている PC は、変えない = 「つなぎ中」のまま**。切れたなら「切れている」。E27 = 接続を作れなかったときは「切れている」で、理由が「準備できなかった」）。
3. `DecisionStore.lock`（その PC）。
4. 片付けの表の ② の列を、`AnswerTracker`（下書きを捨て、**結果待ちの確定した回答を「再接続待ち」に変える**。`unknown` はそのまま）→ `MediaFetcher` → `ScreenSession`（**その PC の開く応答待ち・印・取っておいたデータは、今見ていない PC でも捨てる**。今見ている PC のときは、加えて画面の番号などを捨て、端末を作り直す。作り直しはこの中の `onReset` の1回だけ）→ 登録された各モデルの順に行う。**出来事の帯（認証・回答・鍵・「PC 側: …」）は、この 4 が全部終わった後で出す**（4 の中で、預かったファイルを手放した帯が出ることがある = 6.7節「エラーの帯」の表の「ファイル」の行。先に出来事の帯を出すと、消される。③ の 6 も同じ）。

ほかの PC の下書き・画面・開く応答待ち・取得中のメディアには触らない。**詳細を離れたときのメディアの決まりは1つ**: 片付け（②③）で閉じた・判断待ちが一覧から消えた・利用者が閉じた・別の詳細に替えた、の**どれでも、その詳細から始めた取得だけを取り消す**（取得元 `MediaOrigin` が、始めた詳細の判断待ちを運ぶ。本文のパスの行は、場所の形だけでは端末のパスと見分けられないため）。ほかの判断待ち・端末の長押しから始めた取得には触らない（iPad で、PC「A」の端末から動画を取っている間に、横のパネルで開いていた PC「B」の詳細を閉じても・B の鍵で閉じても、A の取得は続く）。今見ている PC を替えたときは、前の PC の**端末から**始めた取得だけを止める（下の「コ」。パネルで開いている詳細の取得は続ける）。取得中の表示の「キャンセル」は、出している取得を、どこから始めたものでも止める。片付け（②③）では、今までどおり、その PC の取得を全部止める（詳細を離れた分と重なっても、結果は同じ）。今見ていない PC の鍵では、表示中の端末を作り直さず、**送り先の番号も進めない**（PC「A」の画面へ送る写真を読み込んでいる間に PC「B」の鍵がかかっても、A への送り先は使えるまま）。

**③の手順（裏へ回った）**

1. 覆いが出ていることを確かめる。
2. **待っているものを無効にする**: 署名の番号を進める（待っている署名が後から返っても、どの PC にも送らない）。つなぎ直しの待ちを全部止める。「閉じる処理がある」の印を立てる（下の「接続を始める条件」）。
3. **閉じる相手を固める**: その時点の接続（登録先・世代・接続そのもの）の一覧を取り、接続ごとに終わりのメッセージを作って一緒に持つ（開いている画面があれば `screen_close`、操作できる状態なら `operate_end`）。そのうえで全部の接続の世代を無効にする（この後その接続から届く出来事は E18 で捨てる）。**前の閉じる処理（7・8）がまだ終わっていないのに、もう一度裏へ回ったとき**（閉じている途中に前面へ戻り、また裏へ回った）は、最初に固めた一覧を上書きしない。その時点で新しくできていた接続があれば、一覧に足して同じように閉じる。**固めた接続1つへの閉じる処理（`shutdown`）は1回だけ**: 前の回が閉じている途中の接続には、後の回は `shutdown` を呼ばず、同じ終わりを待つ（終わりのメッセージは、最初に閉じ始めた回のものだけが出る）。
4. 全部の接続の送信の門を閉じる。
5. 全部の PC の `DecisionStore.lock`。
6. 片付けの表の ③ の列を、`AnswerTracker`（下書きを捨て、結果待ちを「再接続待ち」に変える。`unknown` はそのまま）→ `MediaFetcher` → `ScreenSession`（端末の作り直しはここで1回だけ）→ 各モデルの順に行う。
7. `beginBackgroundTask` を取り、3 で固めた接続ごとに、取っておいた終わりのメッセージで閉じる処理（4.1節「`RelayLink` を閉じる」。待ちは 2秒まで）を並べて待つ。
8. 終わったら、または猶予の期限の知らせが来たら、残りをすぐ閉じる。
9. 固めた接続が全部閉じたら、「閉じる処理がある」の印を下ろし、下の「接続を始める条件」を確かめる（先に前面へ戻っていたら、ここで1回だけつなぐ。**つなぐのは、印を下ろした回だけ**: 同じ終わりを待っていた、ほかの回は、待って戻るだけ）。**その後で**、7 で取った、この回の id で `endBackgroundTask`（回ごとに1回。後の回の id には触らない）。

**接続を始める条件**（`ConnectionManager` の1つの関数で判定する。ほかの場所で個別に判断しない）

接続を始めてよいのは、次の3つが**全部**そろっているときだけ。

1. 前面にいる（`.background` の後、まだ `.active` になっていない間は、そろわない）。
2. 閉じる処理が無い（③の 7・8 が終わっている）。
3. 鍵の変更による禁止が無い（E23 の (2) で立ち、(6) の成功でだけ解ける）。

確かめるきっかけは、前面へ戻った、回線が戻った、閉じる処理が終わった、鍵の変更が成功した、`Backoff` の待ちが明けた、PC を登録した。**「前面へ戻った」「回線が戻った」は、値が変わったときだけを指す**: 前面の状態が「前面でない → 前面」に変わった、回線が「使えない → 使える」に変わった。**同じ値がもう一度来ても、何もしない**（認証の表示やコントロールセンターを閉じただけの `.inactive` → `.active`、使える回線の細かい変化の知らせ、では試さない。回線の最初の知らせも数えない）。（**E27 で「準備できなかった」になっている PC と、E20 で取り消された PC は、このうち、前面へ戻った・回線が戻った、の2つでだけ、1回ずつ試す**。`Backoff` の待ちは予約しない。**閉じる処理の途中で前面へ戻っていたときは、閉じ終わった時点の1回が、前面へ戻った分に当たる**（この2種類の PC も試す）。取り消された PC は、握手が終われば取り消しの印を消し、また取り消されていれば E20 に戻るだけ。）**どのきっかけでも同じ関数を通し、そろっていなければ何もしない**（例: 鍵の作り直しが失敗した後に、先に始まっていた閉じる処理が終わっても、3 がそろわないのでつながない。閉じている途中に前面へ戻って、設定で鍵を作り直して成功しても、2 がそろうまではつながない）。

**自動の認証**（`UnlockCoordinator`。Android の `askedUnlock` と同じ。`ScreenActivity.kt:308-313, 638, 1206-1214`）

認証を出してよい印を立てるのは、次の3つだけ（(a) は利用者の操作で、その中身は4つ）。

| きっかけ | 条件 |
|---|---|
| (a) 利用者の操作: ①「顔・指紋で開く」を押した。②**判断待ちのパネルを開いた**（`MainActivity.kt:740-744`。ベル・シートのどれでも。iPad で幅が変わっただけ・閉じただけでは立てない）。③**鍵がかかっている間に、PC の画面へ送ろうとした**（6.7節「送れなかった時の知らせと認証」の表で、「認証」が「出す」の入口。`ScreenActivity.kt:1229-1232`。認証の後に、自動では送らない）。④操作再開のボタン | いつでも（自動の認証を止めている PC にも署名を送る） |
| (b) 裏から前面へ戻った（`.background` の後、初めて `.active` になった。**「裏」が終わるのは `.active` だけ**で、間に来る `.inactive` では終わらない。起動も含む） | — |
| (c) **今見ている PC** の接続の握手が終わった | 1回の接続につき1回まで。その PC が「自動の認証を止めている」なら立てない |

- **確かめる時**: 印を立てたとき、どれかの PC の握手が終わったとき（E1）、認証が終わったとき。確かめた時点で、印が立っていて、**相手にする接続**が1つ以上あり、認証を出している最中でなければ、印を下ろして1回だけ認証を出す（**確かめる時に見るのは、相手にする接続が1つ以上あるか、だけ**。**署名に入る相手は、認証を始める処理が最初に集めた時点の相手**で、まとめて1つの署名にする = `RULES.md` の `ConnectionManager.unlock`。確かめてから集めるまでの間に握手が終わった PC も入る。入るのは先頭から8台までで、外れた PC は次の認証の相手 = 同じコメント）。**相手にする接続は、立っている印で分ける**: (a) の印が立っていれば、握手が済んで鍵のかかった接続の全部（**自動の認証を止めている PC も含む**。PC が1台だけで `operate rejected` を受けた後でも、押せば認証が出る）。(b)(c) の印だけなら、そのうち止めていないものだけ。起動の直後は、(b) で印が立ち、最初の握手が終わった時点で認証が出る。集めた時点でまだ握手が済んでいない PC は、この署名に入らない（その PC を見ているなら (c)、そうでなければ利用者が押す）。**確かめた時に、認証を出している最中でなく、相手にする接続が1つも無ければ、残す印は (b) だけ**（(a)・(c) は下ろす。(b) は、起動の時に最初の握手を待つので残す。(c) は、立った時の相手が切れた後まで残ると、見ていない PC の握手で認証が出る）。
- 操作用の鍵がまだ無いとき（初めての起動・鍵を作れなかった後）は、認証を出さず、印もそのままにしない（下ろす）。鍵を作る時は、7.4節の表。
- 利用者が認証をやめたら、**認証の表示が出ている間に立った印も含めて、印を全部下ろす**（PC「B」の認証中に PC「A」の握手が終わって (c) が立っていても、やめた後にその印で認証を出さない。`Pairing.kt:92, 107` は認証中の追加の要求を受け付けない）。その後、(a)(b)(c) のどれかが**新しく**起きるまで自動では出さない。
- **署名が「無効になった」で返ったとき**（待っている間に裏へ回った・鍵を作り直した）は、やめたときと違い、**印を下ろさない**。認証を出している最中の扱いだけを解いて、上の「確かめる時」と同じ確かめを1回行う（認証中に裏へ回り、前面へ戻って (b) が、握手が終わって (c) が立った後に、古い署名が返っても、新しい印が消えずに認証が出る）。鍵が無効という失敗が古い署名から返っても、鍵を作り直さない。
- 署名が「使えない」で返ったとき（生体認証が使えない・鍵を読めない など）は、理由の文をエラーの帯（6.7節）に出す。印は下ろしたままで、(a)(b)(c) が新しく起きるまで出さない。
- 裏へ回ったら（③）、立っている印を全部下ろす（戻ったときに (b) が立つ）。
- **別の PC の握手が終わっただけでは出さない**。`.inactive` → `.active`（認証の表示が閉じた、コントロールセンター）でも出さない。**この `.inactive` → `.active` は、接続の「前面へ戻った」にも数えない**（下の「接続を始める条件」）。

**番号と実体の表**

遅れて届いた結果を、後から始めた別のものに使わないための番号・実体は、ここに全部並べる。**「進む時」「見る所」は、この表が正**（ソースのコメントは、ここを指す。足す・減らすときは、この表を直す）。決まりは全部に共通の1文: **待ちから戻るたび・後から呼ばれるたびに、始めた時に手元に持った値を今の値と比べ、違えば、古い結果を新しい操作に使わない**（送らない・状態を上書きしない・新しいほうを止めない）。**利用者への知らせや、入力欄へ戻すかどうかは、下の組み合わせの表が正**（例: 読み込んでいる間に PC を替えた写真は、送らずに帯を出す。PC の画面へ打つ録音は、送り先が無効でも、同じ PC を見ている限り、文字を入力欄へ戻す）。

| 番号・実体（持ち主） | 何を区別するか | 進む・替わる時（全部） | 見る所（全部） |
|---|---|---|---|
| **接続の世代**（`ConnectionManager`。PC ごと） | その PC の、1本の接続 | 接続を作るたびに新しい値。こちらから捨てるとき（③・E23・PC を消した・一覧の入れ替え）は、**閉じる前に**無効にする。切れた接続（①）・鍵で閉じた接続（②）の値は、次の接続で替わる | 受信を渡す前（E18。古い世代は無条件に捨てる）。`send`（世代が違えば送らない）。**つなぎ直しの待ちが明けた時**（**待ちは PC ごとに1つ。接続を試す時の取り消しは、接続を作る1つの関数に集める: 始めに、その PC の待ちを取り消す**ので、別の道から試した後に、古い待ちが明けて試すことは無い。待ちから戻った側は、取り消されていたら何もしない。**接続を作らずに待ちを止めるのは3つ: ③（全部）・E23（全部）・登録の削除（その PC の分だけ）**。そのうえで、この関数は「接続を始める条件」に加えて、**その PC が今の一覧にあり、切れている（`.disconnected`）**ことを見る）。`ScreenSession.handle`・`openFailed`。`MediaFetcher.handle` と、取り終えた時。送り先（下）。認証（署名に入れた PC ごとの世代）。「今の世代で `snapshot` を受けた」 |
| **署名の番号**（`ConnectionManager`。全体で1つ） | 1回の認証（署名の待ち） | 裏へ回った（③の手順の 2）。鍵を作り直す・消す（E23 の (1)） | 署名から戻った時（成功・失敗・やめた、のどれでも。違えば「無効になった」を返し、印・鍵・状態を変えない） |
| **開く応答待ちと「捨てる」の印**（`ScreenSession`。PC ごと） | 1回の `screen_open` と、その応答 | 立つ: `screen_open` を送った。印が付く: 応答待ちの間に、別の PC へ移った・**端末が別の実体に替わった**・先に届いたデータが上限を超えた（照合の表の `screen_data` の行）。消える: 応答（成功・失敗）が来た、その PC の ①②③ | `screen_opened`・E14 に当たる `error` を受けた時（照合の表・E14）。「画面を開くとき」の条件 (iv) |
| **画面の番号**（bridge が振る。`ScreenSession`） | PC の側の、1つの画面 | 入る: 印なしの `screen_opened` を採用した。消える: `screen_close` を送った（PC の切り替え・端末の付け替え・**進めている最中を3秒で諦めた時**。**表示できない大きさ（E24）では、消えない**。利用者が画面だけを閉じる操作は無い）、今の画面の `screen_closed`、その PC の ①②③。**消える時に、保存を確かめていないファイルがあれば1回知らせて数を 0 に戻し、「返事の対応が分からない」印を下ろす** | `screen_data`・`screen_closed`・`screen_file_saved` など画面のメッセージ（照合の表）。送り先（下） |
| **送り先の番号**（`openToken`。`ScreenSession`。全体で1つ） | 「利用者が見ていた、その時の画面」。画面の番号がまだ無い間（開く応答待ち）に始めた操作も区別する | PC を選び替えた（「無い」へも）。**今見ている PC の** ①・②、③。表示できる大きさでなくなった（E24）。開き直す（`reopen()` = E5 の (4)・「開き直す」・**進めている最中を3秒で諦めた時**）。今の画面の `screen_closed`（開き直す場合も、印を立てる場合も）。**端末が別の実体に替わった**。**進まない**: 今見ていない PC の片付け、開けなかった応答（E14） | 送り先を受け取る送信（`input`・`sendFile`）の直前の1か所（`isCurrent`: 登録 ID・世代・画面の番号・この番号の4つが今と同じ。画面の番号が無い送り先は、同じ番号で開いた画面にだけ通用する）。時間のかかる操作（写真・ファイルの読み込み、押し続け、スクロールの引きずりと慣性、PC の画面へ打つ録音、長押しのメニュー）が、終わった時・1回送るたび |
| **端末の大きさ**（`ScreenSession`） | 今付いている端末が、今の表示で知らせた列・行 | 「まだ分からない」に戻る（**最後に送った大きさも一緒に忘れ**、200ms の待ちも取り消す）: 端末が別の実体に替わった、表示できる大きさでなくなった（E24）。分かる: 端末が大きさを知らせた（**知らせが来た時に、その場で「今の大きさ」が替わる**。見えていない間も、200ms の待ちの間も。**表示できない間（E24）の知らせだけは、無視する** = 戻った後に端末が知らせる大きさから始まる）。**PC へ送るかは、6.2節の1つの関数が、今の状態だけで決める**。ほかの行・表にある「大きさを送る予定を捨てる」は、200ms の待ちを取り消すことで、今の大きさも、最後に送った大きさも残る | 「画面を開くとき」の条件 (ii)。大きさを送る時 |
| **端末の実体**（`AppModel` が弱く持つ） | 画面に付いている端末の部品 | 別の実体が付いた（前の実体が解放済みのときも） | 付け替えの時（前の実体の閉包を外す → 配線 → 上の「忘れる」処理）。端末からの知らせは、閉包が外れていれば届かない |
| **開く操作の番号**（`MediaFetcher`。全体で1つ） | 「利用者が、最後に開こうとしたメディア」 | 新しく開いた（**開けるときだけ**。断ったときは進まない）。ビューアを閉じた（**閉じた物が、最後に開こうとした物の時だけ**。後から別の物を開き始めていれば進まない = その取得を無効にしない）。取得中の「キャンセル」。今見ている PC を替えた（**端末の長押しから始めたものだけ**）。詳細を離れた（**その詳細から始めたものだけ**）。その PC の ②・③（その PC の取得元が無効）。**進まない**: ①（取っている途中のものが失敗になるだけ） | 取り終えた知らせを受ける1か所（同じ番号は1回だけ扱う）。ビューア・「共有だけ」を出す直前の1か所（番号・その PC の本文が読める・**置き場の期限**の3つ。動画の確かめから戻った後も、ここを通る）。HTML の規則ができた・できなかった時 |
| **取得の `request_id`**（`MediaFetcher`） | 通信での、1回の取得 | 通信で取り始めるたびに新しい UUID（同じものの取り直しも） | `media_*` を受けた時（PC・世代・`request_id` の3つ）。`media_cancel`（取り消す取得の番号で送る） |
| **録音の番号**（`VoiceModel`。全体で1つ） | 1回の録音（準備 → 録音 → 文字起こし） | 開始を受け付けた。止めるを受け付けた（同期）。取り消した。止める出来事（詳細を離れた・片付け・PC の切り替え・中断）で実際に止めた。結果を行き先へ渡し終えた・失敗で終えた | 準備の Task の入口。準備から戻った時。文字起こしから戻った時（返り・失敗）。5秒の時計。録音中の知らせ（`speechEvent`。`state == .recording` も見る） |
| **モデルの取得の番号**（`VoiceModel`。全体で1つ） | 1回のモデルの取得 | 取得を始めた。裏へ回って（③）やめた | 取得の Task が動き出した時。取得から戻った時 |
| **読み取りの番号**（`PairingModel`） | 1回の QR の読み取り（準備 → 読み取り中） | 開始を受け付けた。読み取り中を出た（読めた・失敗・やめた・③）。準備を待っている間の、やめた・③ | 準備から戻った時。読めた文字・失敗の知らせ |
| **読み取り1回ぶんの画面**（`QRReadController`。アダプターが1回ごとに作る） | 1回の読み取りの、カメラの画面 | 作る: 読み取りを始める。止める（`halt()`）: 読み取りを止める・次を始める | 自分が出た時（止まっていれば、読み取りを始めない）。文字・失敗を知らせる前（止まっていれば、知らせない） |
| **登録の実体**（`PairingFlow`。`PairingModel` が1つ持つ） | 1回の登録（接続 → 6桁 → `paired`） | 作る: 名前と指紋を確かめ、登録に使う公開鍵を取れた（7.4節の表の「名前と指紋を確かめた」の行。取れなければ・作り直しに失敗したままなら、作らない）。放す: やめた・③・終わり（成功・失敗）。**取り消した実体は、その後の `ready`・`paired`・`error`・接続の終わりを全部無視する** | `PairingFlow` の中: 接続からの出来事を受けるたび。`PairingModel`: 状態が変わった知らせを受けた時に、**その時の自分の実体の状態だけを読む**（古い実体を捕まえて読まない。実体が無ければ何もしない。決まりは `RULES.md` の `PairingModel.confirmPC`） |
| **短い時計**（持ち主ごとに1つ: 「進めている最中」の3秒 = `ScreenSession`、ビューアの中の知らせの3秒 = `ViewerModel`、保存の帯の3秒 = `FileSendModel`、一時の知らせの3秒 = `AppModel`、追加のキーの 350ms とくり返し = `ExtraKeysModel`。**外付けキーのくり返しも、この同じ時計**） | 1回の表示・1回の選択・1回の押し | 始め直す（次の表示・次の選択・次のキー）、消す（閉じた・離した・合図が消えた）、その持ち主の片付け、**今見ている PC の切り替え（「進めている最中」の時計と、追加のキーの時計）**。**どれも、前の待ちを取り消してから**。**片付けで時計を取り消す時は、その時計が消すはずだった表示も、同じ関数の中で消す**（時計だけを止めて、表示を残さない。「進めている最中」の印・ビューアの中の知らせ・保存先の帯・一時の知らせ・吹き出し、の全部に当てはまる。どの片付けで取り消すかは、片付けの表の、その持ち主の行） | 待ちが明けた時（取り消されていれば何もしない。前の回の時計が、後の回の表示を消さない・後の回の選択をやめさせない） |
| **出した回の番号**（ikesu のメニューとダイアログで1つ。`ScreenSession`） | 画面に出した、1回のメニューまたはダイアログ | 進む: 無い所へ入った・別の物に替わった（メニュー → ダイアログ、ダイアログ → 中身の違うダイアログも。**中身が同じでも、出し直しなら進む**）。**進まない: メニューの、選んでいる行だけが変わった合図**。消える: 合図が消えた・項目を選んだ・有効な決定や取り消しを受けた・片付け | 項目の選択・決定・取り消しを受けた時（押したボタンが描かれた時の番号と違えば、何も送らない）。シートの中身の `.id` |
| **回答の `sequence`**（`AnswerTracker`） | 1回の回答の送信 | 回答を固めるたびに新しい値。`unknown` の後で利用者が「保存状態を確認」を押し、**送る列に積めた時から**、同じ値で受け入れ直す（7.0節「送信待ちの状態と出来事」の表） | 回答の結果を受けた時（PC と `sequence` の両方）。`sequence` 付きの `error` |

**準備済みの部品（券）と録音（取っ手）は、番号で守らず、渡された値そのものを使う**（券は `prepare()` の `.ready` で渡り、録音の取っ手は券の `start` で渡る。番号を見るのは、待ちから戻った時だけ）。

**今見ている PC と、画面を開くとき**

- **今見ている PC**（`ScreenSession` が持ち、変えるのは `AppModel` だけ）: 起動したとき・PC を登録したとき・PC を消したときに、今見ている PC が無い（または消された）なら、**つながって操作できる PC → つながっている PC（握手が済んでいる。つなぎ中は含めない）→ 一覧の最初の PC、の順で選ぶ**（`ScreenActivity.kt:258-262`。消した後に、電源の切れた先頭の PC を選んで待たせない）。起動時は、まだどの PC もつながっていないので一覧の最初。PC が1台も無ければ「無い」。**先に当てはめる決まり: 今見ている PC を登録し直した（その登録が、同じ PC の新しい登録で置き換わった）ときは、新しい登録を今見ている PC にする**（利用者はその PC を登録し直したばかりなので、別の PC へ移さない）。見ていない PC を登録し直したときは、今見ている PC は変わらない。利用者が上の帯で選んだら、その PC。片付け ①②③ では変えない。
- **PC を選び替える順**（`ScreenActivity.kt:340-358` と同じ）: (1) 前の PC に画面があれば `screen_close` を送る。前の PC が開く応答待ちなら「捨てる」の印を付ける。(2) 画面の番号・待っているファイル・大きさを送る予定・合図を捨てる。(3) 今見ている PC を新しい PC に変える。(4) 端末を作り直す（`onReset`。前の PC の画面と履歴を残さない。新しい PC の応答を待たない）。(5) 下の条件を確かめて画面を開く。**同じ PC を選んだら何もしない**（`ScreenActivity.kt:353`）。**PC が1台も無くなったとき**（最後の PC を消した）は、(1)〜(4) を行って今見ている PC を「無い」にし、(5) だけを行わない。
- **画面を開くとき**: 次の条件が全部そろった時点で、`screen_open` を1回送る。(i) 今見ている PC が操作できる。(ii) 端末の大きさ（列・行）が分かっていて、端末が見えている（狭い幅でパネルのシートが出ている間は、見えていない）。(iii) 表示できる大きさである。(iv) その PC が開く応答待ちでない。(v) その PC の画面をまだ持っていない。**(vi) 「利用者が押すまで自動で開かない」印が立っていない。** 条件を確かめるきっかけは、E5 の (4)、PC を選び替えた、大きさが初めて分かった（**端末が別の実体に付け替わって「まだ分からない」に戻った後を含む**）・端末が見えるようになった、表示できる大きさに戻った（**戻った時点では、端末の大きさは「まだ分からない」ので開かない。その後に端末が知らせる大きさで開く**）、「捨てる」の印つきの応答が片付いた（下の表・E14）、利用者が「開き直す」を押した、**進めている最中を3秒で諦めた**（見えていない間に諦めたら、見えるようになった時に開く）、**ふつうに使っていて PC 側の画面が終わった（下の表の `screen_closed`）**。**条件がそろわないときは何も送らず、次のきっかけを待つ**（例: 認証は通ったが端末の大きさがまだ分からない → 大きさが分かった時点で開く）。
- **「利用者が押すまで自動で開かない」印**（`ScreenSession` が1つ持つ `manualReopenRequired`。**短く「手動で開く印」と書く。開く応答待ちに付く「捨てる」の印 = 「捨てる印」とは、別の物**）: **立てる**のは、(a) E14 の (3)、(b) 今見ている PC の `screen_closed` が、開く前に来た（下の表の「先に閉じた番号」で、後から来た `screen_opened` を採用しなかった）・その画面を受け入れてから5秒以内に来た、(c) 応答より先に届いたデータが上限を超えた（下の表の `screen_data` の行）、(d) 開いた後の1通が 2 MB を超えた、または、端末に出し切れない量が溜まった（5.2節「小分け」）、の4つ。どれも、待っているファイルと、大きさを送る予定を捨てる。**手動で開く印が立っている間は、開く応答待ちでも、新しいファイルを預からない**（(c) では、「捨てる印」の付いた応答待ちと、手動で開く印が同時にある。`sendFile` は false）。**その間に「開き直す」を押した時も、ほかの時と同じ `ScreenSession.reopen()`**（手動で開く印を下ろし、送り先の番号を進める）。上の条件 (iv) がそろわないので、`screen_open` は出ない（重ねない）。前の応答が片付いた時に、同じ条件を確かめて1回開く。**「開き直す」が出るのは、6.7節の表で 10 の行が選ばれている時だけ**（手動で開く印のほかに、上の行 = 切れた・鍵・表示できない大きさ、のどれも選ばれていないことが要る。**開く応答待ちは 11 の行 = 下の行なので、応答待ちと重なっている (c) の後も、出て、押せる**。手動で開く印は、上の行が選ばれている間も立ったまま。エラーの帯の文が何であっても・無くても、出る出ないは変わらない）。**下ろす**のは、利用者が「開き直す」を押した・別の PC へ移った・つなぎ直して認証が通った（E5 の (4)）、の3つだけ。片付け ①②③ では下ろさない。手動で開く印が立っている間は、上のどのきっかけでも開かない（開けない・すぐ閉じる PC に `screen_open` を送り続けない）。開き直すときは送り先の番号を進める（前の要求で選んだファイルが、後から開いた別の画面へ渡らない）。
- **PC を消す・置き換える**: 登録の一覧を（中身を）足す・消す・置き換える道は1つで、**利用者がPC の一覧で消したときも、PC を足したときも、同じ PC を登録し直して前の登録が置き換えで消えるときも、同じ手順を通る**。並べ替えは別の入口（`AppModel.moveMachines`。下の「PC の順番」）で、中身は変えない。
  1. 置き換え後の一覧を作る（消すときは、その登録を除く。足すときは、同じ登録 ID・同じ PC（`room` と `bridge` が同じ）の前の登録を除いて、新しい登録を末尾に足す）。
  2. **その一覧を保存する（1回だけ。一時ファイルに書いてから原子的に置き換えるので、どこで止まっても、元の一覧か新しい一覧のどちらかが丸ごと残る）。保存に失敗したら、ここでやめる**: 一覧・接続・下書き・送信待ち・今見ている PC のどれも変えず（前の登録も、その接続も、そのまま使える）、操作したシートの中のいちばん上に「PC の一覧を保存できませんでした。もう一度試してください」を出す（6.7節）。
  3. 保存できたら、一覧から消える登録（前の登録の UUID）の1つずつに ②の手順（理由は「PC を消した」。下書き・送信待ち・応答待ち・ビューア・開いている詳細を捨てる。見出しも消す）。
  4. 一覧を入れ替え、消えた登録の接続だけ、世代を無効にして閉じる（残っている PC の接続には触らない）。新しい登録があれば、接続を始める。
  5. `DecisionStore` から、消えた登録の判断待ちを消す。
  6. 今見ている PC を選び直す（上の「今見ている PC」の決まり。登録し直した PC を見ていたなら、新しい登録）。
  **ほかの PC の接続・下書き・送り先・「自動の認証を止めている」には触らない。** **起動のときに一覧を読めなかったとき**（「読めない」は次のどれか: ファイルを開けない（**「無い」と確かめられた時だけ、空の一覧**。有るかどうかを確かめられない時は、読めない）、JSON でない、いちばん外が配列でない、**空でない配列なのに1件も読めない**。`[]` は正常な空。一部の要素だけ読めないときは、読めた分で始める。**Android は違う**: 1件でも読めないと、全部を空として始める（`Machines.kt:75-78` の `runCatching` が一覧の全体を包み、`fromJson` は項目が欠けると投げる）。iOS は、読める登録を捨てないために変える。ファイルが壊れている。端末を再起動した後、最初に鍵を開ける前に起こされて、保護されたファイルを開けない、など一時的なこともある）: 空の一覧で始め、エラーの帯に「PC の一覧を読めませんでした。PC を登録し直してください。」を出す（空として黙って進まない）。
  - **読めなかった元のファイルは消さない。**
  - **まだ何も保存していない間は、前面に戻るたびに読み直す。** 読めたら、その一覧で始め直し（接続を始め、今見ている PC を選ぶ）、帯を消す。
  - その間に利用者が PC を登録して保存するときの手順（**保存が終わるまで、元のファイルは動かさない・消さない**）:
    1. **直前に、元のファイルをもう一度読む。読めたら**、その一覧を**一時の値**として持ち、そこから「置き換えで消える登録」と「保存する中身」の**両方を計算し直す**（最初に読めなかった間は、消す登録が空に見えている。読めた一覧に同じ PC の古い登録があれば、それを消す登録に入れる）。**この時点では、まだ何も変えない**（一覧・接続・印・帯）。
    2. **読めなければ**、元のファイルを、保護とバックアップからの除外を付けて、別の名前（1つだけ。`machines.unreadable.json`）へ**コピー**する（前のコピーがあれば置き換える）。**コピーできなければ、保存を失敗にする**（上の 2 と同じ扱い。何も変えない）。
    3. 新しい一覧を一時ファイルに書き、**原子的に置き換える**（保護とバックアップからの除外は、置き換える前の一時ファイルに、**まだ空の時に**付ける。付けてから中身を書くので、途中でアプリが落ちても、バックアップに入る中身は残らない。退避のコピーも同じ手順。置き換えが、失敗しうる最後の処理。置き換えた後に失敗すると、「保存できなかった」と言いながらファイルだけが新しくなる）。失敗したら、元のファイルはそのまま（読めないファイルも、そのまま残っている）で、**直前に読み直せていても、一覧・接続・印・帯のどれも変えない**（次に前面へ戻った時に、また読み直す）。
    4. **保存に成功して初めて**、上の 3〜6（消える登録の片付け・一覧の入れ替えと接続・判断待ち・選び直し）を、保存した一覧で行い、印と帯を消す。
  - **「まだ読めていない」の印を消すのは、読み直せた時と、保存に成功した時だけ**（保存に失敗した後も、前面に戻るたびに読み直す）。

**画面のメッセージの照合**（世代が同じものだけがここへ来る）

画面は「登録 ID・世代・画面の番号」の組で見分ける（画面の番号は PC ごとに 1 から振られるので、番号だけでは別の PC の画面と区別できない。`hub.go:190-196, 1280-1283`）。

**同じ接続で `screen_open` を重ねない**: `screen_open` を送ったら、その PC は応答（`screen_opened` か、**E14 に当たる失敗** = `sequence` のキーが無い `error` のうち、`openFailed` が `.failed`・`.discarded` を返すもの。E14a・E14b・E15・`sequence` が `null` の物は、応答ではない）が来るまで「開く応答待ち」（登録 ID ごとに持つ）。待っている間に別の PC へ移った・端末が別の実体に替わった・応答より先に届いたデータが上限を超えた（下の表の `screen_data` の行）ら、その待ちに「捨てる」の印（「捨てる印」）を付ける。戻ってきても、応答待ちの PC には次の `screen_open` を送らない。**応答が成功でも失敗でも**、「捨てる印」の付いた応答待ちはそこで解き、その時点で同じ PC を見ていれば、上の「画面を開くとき」の条件を確かめる（**全部そろえば、新しい `screen_open` を1回送る。「利用者が押すまで自動で開かない」印が立っていれば = 上限を超えた後、開かない**。失敗のときは E14 の (2)）。応答が期限（4.1節）までに来なければ、接続が閉じてつなぎ直される（①で応答待ちも消える）。

| メッセージ | 扱い |
|---|---|
| `screen_opened` | その PC が「開く応答待ち」で、印が無く、今見ている PC からなら: **その番号の `screen_closed` を先に受けていたら**（下の行）、採用しない: 応答待ち・取っておいたデータ・覚えた番号を消し、画面を閉じた扱いにする（`screen_close` は返さない。bridge の側ではもう閉じている）。**待っているファイルと、大きさを送る予定を捨て、「利用者が押すまで自動で開かない」印を立て、エラーの帯に「PC 側で画面が閉じました」を出す（「開き直す」は、6.7節の 10 の行が選ばれた時に出る）。**そうでなければ: (1) 応答待ちを解く。(2) その番号を今の画面にする（応答の許可 `terminal_reply` も、この時に替える）。(3) **端末を作り直す**（**(2) が先**: 作り直しの中で、端末が大きさを知らせることがある。先に作り直すと、画面をもう1つ開く・前の画面の許可で応答する。`onReset`。端末・合図の切り出し（`NativeUiScanner`）を作り直し、守り（`TerminalInputFilter`）は、状態を消す（`reset()`。**覚えている端末の大きさは残す**。次に画面のバイトが届いた時に、端末から読み直す）。通信が切れて閲覧のみで残していた前の画面は、ここで消える。前の接続が OSC や画像の転送の途中で切れていても、その続きとして読まれない。`ScreenActivity.kt:1184-1189`）。(4) **先に届いて取っておいた同じ組の `screen_data` を、届いた順に流す**。(5) **大きさ（6.2節の関数が「送る」と答えた時。待たずに、その場で）→ 預かったファイル、の順**に送る（Android と同じ。`ScreenActivity.kt:1178, 1184-1193`）（**ファイルは、送る直前に、利用者から始まる物の共通の判定をもう一度見る**: (4) で流した合図で、PC のメニュー・ダイアログが出ていたら、送らずに手放す。知らせは 6.7節「エラーの帯」の表の「ファイル」の行）。「捨てる」の印があれば、その番号で `screen_close` を返して応答待ちを解き、その時点で同じ PC を見ていれば「画面を開くとき」の条件を確かめる（全部そろえば `screen_open` を送る。手動で開く印が立っていれば、開かない）。応答待ちでない PC から来たら、その番号で `screen_close` を返す |
| `screen_data` | 組が今の画面と同じなら流す（1通が 2 MB を超えるか、端末に出し切れない量が溜まったら、画面を閉じ、「利用者が押すまで自動で開かない」印を立ててから、端末を作り直す。5.2節「小分け」）。その PC が「開く応答待ち」で印が無ければ、組ごとに取っておく（**番号の数に上限は無い。上限は、全部の番号を合わせて 2 MB の1つだけ**。採用しなかった番号の分は、`screen_opened` を採用した時に捨てる）。**2 MB を超えたら、古いものから捨てて続けることはしない: その開く要求を、失敗として終わらせる**（取っておいたデータを全部捨て、預かったファイルを手放し = 帯は 6.7節の「ファイル」の行、「利用者が押すまで自動で開かない」印を立て、エラーの帯に「PC の画面を開けませんでした」。**応答待ちは解かずに、「捨てる」の印を付ける**: 応答がまだ来ていないので、解くと、次の `screen_open` が重なる。後から来る `screen_opened` は、上の行の「捨てる」の印のとおり `screen_close` を返す。`handle` は `.openDataOverflow` を返す）。それ以外（別の PC から・「捨てる」の印つき・番号が違う）は捨てる。**`screen_opened` と最初の `screen_data` のどちらが先に来ても、端末へ流すデータと、合図の処理は同じ結果になる**（上限の中では、取っておいたデータを1つも捨てないので、必ず成り立つ。上限を超えたら、採用しない）（預かったファイルだけは、送る直前までに受けた合図で決まる: 合図が先ならダイアログが出ていて捨て、後なら送る）（bridge は順を保証しない。`screen.go:436-448, 535-544`、`hub.go:1289-1323`） |
| `screen_closed` | 組が今の画面と同じなら、画面を閉じた扱いにする（画面の番号・合図・大きさを送る予定を捨て、送り先の番号を進める。端末は作り直さず、最後の画面を残す）。そのうえで: **(a) その画面を受け入れてから5秒を過ぎていたら**（ふつうに使っていて PC 側の画面が終わった）、一時の知らせ「PC 側で画面が閉じました」を出し、「画面を開くとき」の条件を確かめて**自動で開き直す**（Android と同じ。`ScreenActivity.kt:1205` → `refresh()` → 320行の `open`）。**(b) 5秒以内なら**（開いてすぐ閉じる画面を、開き直し続けない）、待っているファイルを捨て、「利用者が押すまで自動で開かない」印を立て、エラーの帯に同じ文を出す（「開き直す」は、6.7節の 10 の行が選ばれた時に出る）。**その PC が「開く応答待ち」の間に来たら、その番号を「先に閉じた番号」として覚える**（PC ごとに4つまで。応答待ちを解くときに消す）。開いた直後に PC 側の画面が終わると、bridge は `screen_closed` を `screen_opened` より先に送ることがある（終わりの知らせは別の goroutine から出て、画面の設定から `screen_opened` の送信までが一続きに守られていない。`screen.go:436-437, 477-484`、`hub.go:1298-1323`）。それ以外は無視する（`ScreenActivity.kt:1195-1205`） |
| `screen_file_saved` | 組が今の画面と同じときだけ、保存先の帯を出す（待っている数を減らすかは、上の「返事の対応が分からない」印の決まり） |

**切れた理由の見分け**（中継の応答は `apps/relay/src/index.js:96-102, 115-121`、`room.js:48-49, 205, 212, 235, 253-257`）

| 中継・bridge の応答 | 意味 | `URLSessionWebSocketTask` での読め方（実測。macOS と、iOS 27.0 のシミュレータ（最低版 26.0 でビルド）で同じ値。相手は手元の試し用） | アプリの扱い |
|---|---|---|---|
| つなぐときに HTTP 401 | 中継の鍵（タグ）が違う。**タグの検査が先**なので、取り消された端末でも、タグが違えばこちらになる | `receive` が `NSURLErrorDomain -1011` で失敗。`(task.response as? HTTPURLResponse)?.statusCode` が 401。`closeCode` は 0 | 「中継に入れませんでした」。つなぎ直しは、初回から最大の間隔（60秒）に固定 |
| つなぐときに HTTP 403 | タグは正しいが、この端末は許可の一覧に無い（登録を外された） | 同じ形で、状態が 403 | 取り消し（E20）。「この端末は PC の登録から外されています。もう一度登録してください」 |
| つなぐときに HTTP 429 | 中継の、接続の枠が一杯（`apps/relay/src/room.js:98-99`）。送りすぎ（下の 1008 `rate limit`）とは、別の出来事 | 同じ形で、状態が 429（macOS 27.2 で測った: `NSURLErrorDomain -1011`、`statusCode` が 429、`closeCode` は 0。相手は手元の試し用。**シミュレータでは測っていない**） | **ふつうの切断（E19）**。間隔は、ふつうに延びる（初回から 60秒に固定しない。Android も同じ） |
| 1008、理由 `device revoked` | つながっている間に登録を外された | `didCloseWith` が 1008 と理由つきで、`receive` の失敗（`NSPOSIXErrorDomain 57`）より先に来る。`task.closeCode`・`closeReason` でも読める | 取り消し（E20） |
| 1008、理由 `rate limit` | 送りすぎ | 同上 | ふつうの切断（E19）。つなぎ直しは、初回から最大の間隔（60秒）に固定 |
| 1008、理由が読めない・ほかの理由 | 分からない | — | E21（鍵をかけて残さない。つなぎ直し、403 なら取り消し） |
| 1000、理由 `closed by bridge` | bridge が閉じた（期限切れ・`operate rejected` の後など） | 1008 と同じ形で読める | ふつうの切断（E19） |
| 1001・1012・1013 | bridge が居ない・入れ替え中 | 1001 は、1008 と同じ形で読める。**1012・1013 は、`closeCode` が 1005 になり、`closeReason` の頭の2バイト（上の桁が先）に本当の番号が入る**（`03f4`・`03f5`。その後ろが理由。番号の無い本当の 1005 は、理由が空）。 macOS で、 iOS 27.0 のシミュレータで測った。読み直す所は、ソースの `WebSocketCloseInfo.read` の1か所 | ふつうの切断（E19）。2秒でつなぎ直す |
| いきなり切れた | 回線・相手の異常 | `closeCode` は 0、`NSPOSIXErrorDomain 57` | ふつうの切断（E19） |
| （こちらで閉じた）受信のあふれ | 受信の流れが 256 件か、合計の量の上限を超えた（4.1節）。落としたメッセージに `operate_expired` などが入っていたかもしれない | 自分で決める終わりの種類（相手の応答ではない） | E21（鍵をかけて残さない。つなぎ直す） |
| （こちらで閉じた）復号の失敗・形の違う通 | 復号できない、文字の1通、60,000 バイトを超える平文、分割の決まりに合わない、JSON でない（8.3節）。改ざんか、相手の異常 | 同上 | E21（鍵をかけて残さない。つなぎ直す） |
| （こちらで閉じた）送信待ちのあふれ | 送信待ちの列が 256 通・合計 160 MB を超えた（4.1節） | 同上（終わりの種類は「どれでもない」と同じ） | ふつうの切断（E19。つなぎ直す） |
| （こちらで閉じた）応答の期限 | 握手・`operate_ok`・`screen_opened`・`beat` が期限までに来ない（4.1節） | 同上 | ふつうの切断（E19） |
| （こちらで閉じた）上限に達した | 握手からの時間・送った通の数（8.3節） | 同上 | E19（E26 の行） |
| （接続ができる前）接続を作れなかった | 接続先の URL を作れない・鍵を復号できない・Noise の鍵を読めない（4章） | 相手の応答ではない（`LinkMaking` が投げた） | E27（つなぎ直しを予約しない。6.7節の 4a） |
| （こちらで捨てた）`shutdown` | 裏へ回った | 先に世代を無効にしてあるので、終わりの知らせは E18 で捨てる | 何もしない |
| （こちらで捨てた）`close()` | PC を消した・鍵を作り直した | 同じ（先に世代を無効にしてある。E18） | 何もしない |
| 上のどれでもない終わり | 分からない | — | ふつうの切断（E19） |

- 終わりの種類を決める純粋な関数（`LinkClose.classify`）が決めるのは、**相手の応答の行だけ**（閉じる番号・HTTP の状態・理由の文字から）。「こちらで閉じた」「接続ができる前」「こちらで捨てた」の行は、それを起こした所が自分で種類を決める（試験も、起こした所の試験で確かめる）。
- 読め方（401・403、1008 `device revoked`、1000 `closed by bridge`）は、macOS と iOS のシミュレータの両方で、試し用の相手に対して確かめてある。**本物の中継（wrangler dev）の応答も、P1（Mac の `swift test`）で確かめた**: 間違ったタグは 401、取り消した端末は 403、つないだ後の取り消しは 1008 `device revoked`、bridge の停止は 1001 `bridge gone`。**本物の中継で 403 が読めなければ、P1 は失敗する**（403 が読めないと、取り消しを見分けられない）。シミュレータの上での通しは S19 が受け持つ。
- 取り消しのとき、1000 と 1008 のどちらも起こりうる（`room.js` に両方の道がある。P1 では 1008 が届いた）。1008 `device revoked` が先なら、すぐ取り消しと分かる。1000 が先なら、ふつうの切断としてつなぎ直し、それが 403 で断られた時点で取り消しと分かる。**どちらでも、最後は取り消しになり、つなぎ直しが止まる**。
- 取り消しが決まった後に、つなぎ直しの待ちが1つも残っていないことは、偽の時計を使う `ConnectionManager` の試験で確かめる（実通信では「止まった」と「次を待っている」を見分けられない）。

**PC を替える前の確かめ（U10）**の「切り替える」「やめる」は、この表の出来事ではなく、一覧のシートの中の操作。確かめが出ている間は、PC は替わらない。替える時は、この表の「コ」（今見ている PC を替えた）の決まりに従う。

**時間のかかる処理と出来事の組み合わせ**

時間のかかる処理は、始めた時点の条件を覚え、**待ちから戻るたびに**確かめ直す。確かめる条件は2種類。

- **署名**: 始めた時点の「署名の番号」と、署名に入れた PC ごとの「登録 ID・世代」を覚える。返った時点で、署名の番号が同じで、その PC が同じ世代で、握手が済んで「見出しだけ」の状態のままなら、その PC に `operate` を送る（**操作できる状態は求めない**。操作できるようになるのは、この後の `operate_ok` を受けてから）。違う PC には送らない。**署名の番号が違っていたら、結果は「無効になった」**（署名が成功していても・失敗していても・利用者がやめていても同じ）で、どの PC にも送らず、**印・鍵・接続の状態・「自動の認証を止めている」のどれも変えない**（「利用者がやめた」とは別の結果にする。古い署名の結果が、裏から戻った後の新しい認証の印を消さない）。
- **操作できる接続が要る処理**（`screen_open`、メディアの取得、PC の画面へ送る写真・ファイルの読み込み）: 始めた時点の「登録 ID・世代・その操作の番号（送り先や、ビューアを開く操作ごとに振る）」を覚える（メディアは、この3つと置き場の鍵を1つの値 = 取得元にまとめる。7.7節）。戻った時点で、同じ組で、その PC が操作できる状態でなければ、結果を捨てる。**例外が2つ**: (1) **取り終えて置き場にあるメディアを開く・動画を確かめる**のは、操作できなくても、その PC の本文が読めれば（切れて閲覧のみ。判定は 7.7節「取得元を1つの値にする」の行の1つだけ）続ける（①: 取っている途中のものだけ失敗。取り終えたものは開く。②③: 開かない。7.7節）。(2) **PC の画面へ打つ録音**は、結果を捨てずに入力欄へ戻す（7.0節）。
- **回答への添付の読み込み**（手元の下書きだけを変える処理）: **戻った時点で、始めた詳細が、今も開いている詳細（同じ実体）なら反映する**。番号は持たない（詳細の実体は、開く・閉じる・別の判断待ちを開く・その PC の ②・③ のたびに作り直されるので、実体が同じなら、判断待ちも下書きも同じ）（判断待ち A で写真を選び、B を開いて A に戻った、または A を閉じて開き直した後に読み終えた写真は、反映しない）。通信が切れただけ（①）では続ける（下書きは手元にあり、送れないだけ）。
- **コメントへ追記する録音**は、詳細が開いているかを見ない（文字にしている間に詳細を離れても、元の判断待ちの下書きに足す）。条件は 7.3節と、下の表の「録音・文字起こし（コメントへ追記）」の行。

下の表が、処理の途中に出来事が来たときの決まりである（**全部の升目を決めてある。試験はこの表の升目から引く**）。「同じ PC」は、その処理が相手にしている PC（署名では、署名に入れた PC）。列は 7.6 の出来事 E1〜E27（枝番の E13a・E14a・E14b・E15a を含む）を全部含む。

列の意味:

- **ア**: 同じ PC の、状態を下げないメッセージ（E1・E2・E3・E6・E7・E8・E13・E13a・E14a・E14b・E15・E15a・E16・E17・E25）と、古い世代のもの（E18）
- **イ**: 同じ PC の E4・E5（署名を送った・`operate_ok`）
- **ウ**: 同じ PC の E14（画面を開けなかった。**印なしで解いた `.failed` と、「捨てる」の印つきで解いた `.discarded` は別の出来事で、升目は、違いのある行では分けて書く**。`.notOpening` は E15 = ア）
- **エ**: 同じ PC の通信断（E19。上限で自分から閉じた E26 も、同じ）
- **オ**: 同じ PC の1台の鍵（E9・E10・E11・E12・E20・E21（受信のあふれ、復号の失敗・形の違う通を含む）、E27、PC を消した）。**E9〜E12 では、アプリは接続を閉じない（世代は変わらない）。本物の bridge は、E9・E12 を送った直後に接続を閉じる**（`internal/bridge/android/hub.go:1176-1179, 1502-1506`。読んだ）ので、たいていは E19 が続いて世代が替わる。升目は、どちらでも正しくなるように書く
- **カ**: 別の PC の エ・オ
- **キ**: 裏へ回った（E22）
- **ク**: 鍵を作り直した（E23）
- **ケ**: 表示できる大きさでなくなった（E24）
- **コ**: 今見ている PC を替えた・開いている判断待ちを替えた・詳細を閉じた（パネルを閉じた・設定へ移った、を含む。**3つは別の操作で、升目は、違いのある行では操作ごとに書く**。「続ける」「影響なし」とだけ書いた升目は、3つとも同じ。**メディアの取得を止める所は、きっかけごとに1つ**: 今見ている PC が替わったときは、PC の切り替えを知らせる `AppModel` の1か所が、**前の PC の端末の長押しから始めた取得だけ**を止める（パネルで開いている判断待ちの詳細から始めた取得は続ける）。判断待ちを替えた・詳細を閉じたときは、パネルのモデルが、**その詳細から始めた取得だけ**を止める。端末の長押しから始めた取得は、詳細を閉じても続く）
- **サ**: 前面へ戻った・回線が戻った

列についての3つの注: (1) **E27（接続を作れなかった）**は、接続ができる前に起きる（切れて閲覧のみの間の、つなぎ直しでも起きる）。「接続」の行では エ と同じ升目を使う（ただし、つなぎ直しを予約しない）。**ほかの行では オ と同じ升目**（② の片付けを通るため。添付の読み込み・コメントへ追記する録音・動画の確かめの途中にも来る）。(2) ア に入る E17 のうち、**今の画面の `screen_closed`** は送り先の番号を進めるので、PC の画面を送り先に固めた処理（写真・ファイルの読み込み、PC の画面へ打つ録音、押し続け・引きずり・慣性・続けて2回押した時の2回目）にとっては ケ と同じ升目を使う（開き直した別の画面へは送らない。写真・ファイル・押し続け・引きずり・慣性・2回目のクリックは結果を捨てる・止める。録音は、文字を入力欄へ足す）。(3) **その出来事の処理の中で、詳細が閉じた・今見ている PC が替わった時は、該当する「コ」の升目も当てはまる**（升目に「続ける」「エと同じ」と書いてあっても、この注が先）。起きるのは2つ: **ア の E2・E7・E13・E13a で、閉じる判定によって詳細が閉じた**（開いていた判断待ちが一覧から消えた。E13 は、一覧から先に消え、送信待ちがあって詳細が残り、後から回答の結果が来て閉じる順） → 「コ」の「詳細を閉じた」（メディアの取得・動画の確かめ・回答への添付・コメントへ追記する録音）。**オ の「PC を消した」（置き換えを含む）で、今見ている PC を選び直した** → 「コ」の「PC を替えた」（PC の画面へ打つ録音・メディアの取得・写真やファイルの読み込み）。

| 処理（待っている間） | ア | イ | ウ | エ | オ | カ | キ | ク | ケ | コ | サ |
|---|---|---|---|---|---|---|---|---|---|---|---|
| **署名**（認証の表示が出ている） | 続ける | 起きない（署名を送る前） | 続ける | 続ける。返ったとき、その PC には送らない（世代が違う）。署名に入れたほかの PC（同じ世代で「見出しだけ」のまま）には送る | 続ける。**結果は、ここでは決めない**: 署名が返った時に、上の「署名」の条件（署名の番号・世代・状態）を見て、満たせば送り、満たさなければ送らない（接続が閉じて世代が替わっていれば、送らない。同じ世代で「見出しだけ」のままなら、送る） | 影響なし | 署名の番号を進める。返っても、どの PC にも送らない（結果は「無効になった」。印・鍵・状態に何もしない） | キと同じ | 続ける | 続ける | 続ける（認証の表示が閉じて `.active` になっても、印を立てない）。利用者がやめたら、待っている間に立った印（(c) など）も下ろす |
| **接続**（つなぎ中〜握手） | **E1（握手が終わった）で、この行を抜ける**（取り消しの印も、ここで下りる）。E18（古い世代）は捨てる。ほかは起きない（握手の前に届いたものは復号できず、接続を閉じる） | 起きない | 起きない | `Backoff` の時間でつなぎ直す（**取り消しの印が立っている間は、予約しない** = E20 の (4)） | 握手の前に接続が終わった・PC を消した時は、その出来事の行のとおり（E20・E21・「PC を消す・置き換える」。ここに、終わりの理由を並べない） | 影響なし | 世代を無効にして閉じる。裏にいる間は始めない | E23 の行のとおり（世代を無効にして、同期で閉じる）。その後につなぐかは「接続を始める条件」（取り消しの印が立っている PC・E27 の PC は、鍵の変更の成功では試さない） | 続ける | 続ける。握手が終わったとき今見ている PC なら、自動の認証の (c)（画面を開くのは、認証が通った後の E5） | つなぎ中のものは二重に始めない。切れているものだけ始める |
| **閉じる処理**（③の 7。2秒まで） | 捨てる（世代は無効。E18） | 捨てる | 捨てる | 何もしない（閉じた扱いにして進む） | 捨てる | 捨てる | 閉じている途中に前面へ戻り、もう一度裏へ回ったとき: **最初に固めた接続の一覧を上書きしない**（③の 3）。**同じ接続に `shutdown` を2回呼ばない**（2回目は、同じ終わりを待つ）。署名の番号・門・鍵・片付けは行い直す。閉じ終わっても、裏にいるのでつながない | 閉じている途中に前面へ戻り、設定で鍵を作り直したとき: E23 の (1)〜(4)（生きている接続は、もう無い。固めた接続は、`shutdown` が閉じる。E23 は `close()` を足さない）の後で鍵を変える。**閉じ終わっても、鍵の変更による禁止が残っていればつながない**。鍵の変更が先に成功しても、閉じ終わるまではつながない | 影響なし | 影響なし | **「接続を始める条件」の3つがそろうまで始めない**。そろった時点で1回だけつなぐ |
| **`screen_open`**（開く応答待ち） | 照合の表の全部の行のとおり（`screen_opened`・`screen_data`、**応答待ちの間の `screen_closed` は、番号を覚える**）。ほかは続ける | 起きない（操作できる状態で送る） | E14 のとおり（`.discarded`: 同じ PC を見ていれば、「画面を開くとき」の条件を確かめる = 手動で開く印が立っていなければ新しく1回開く。待っているファイルは、そのまま持つ。`.failed`: 待っているファイルを捨て、エラーの帯の文。「開き直す」は、6.7節の 10 の行が選ばれた時） | ① 応答待ち・待っているファイルと、大きさを送る予定を捨てる（最後の画面は残す） | ② その PC の応答待ちを捨てる（今見ていない PC でも）。今見ている PC なら、端末も作り直す | 影響なし（別の PC の応答待ちは、その PC の片付けで捨てる。今見ている PC の送り先の番号は進めない） | ③。終わりのメッセージに `screen_close` は入らない（番号がまだ無い。接続を閉じれば bridge が画面を片付ける） | オと同じ | 応答待ちは続ける。待っているファイルは捨てる。開いても、表示できるようになるまで入力を受けない | **PC を替えた**: 「捨てる」の印（照合の表）。待っているファイルは捨てる。**判断待ちを替えた・詳細を閉じた: 続ける** | 続ける |
| **メディアの取得** | `media_*` で進む。ほかは続ける（一覧から消えて詳細が閉じた時は、注 (3)） | 起きない | 続ける | 止めて、作りかけを消し、**「開けませんでした: 接続が切れました」を出す** | 止めて、作りかけを消す（知らせは出さない） | 続ける | 止めて、作りかけを消す | キと同じ | 続ける | **PC を替えた: 端末の長押しから始めた取得だけ止めて、作りかけを消す**（詳細から始めた取得は続ける）。**判断待ちを替えた・詳細を閉じた: その詳細から始めた取得だけ止める**（端末から始めた取得は続ける） | 続ける |
| **動画の確かめ**（再生できるか） | 続ける（注 (3)） | **続ける**（切れた後も確かめは続くので、終わる前につなぎ直して認証が通ることがある。終わった時に、取得元が今も有効かを見る = 7.7節） | 続ける | **続ける**（取り終えて置き場にあるものは、閲覧のみでも開く。7.7節） | 結果を捨てる（ビューアを開かない） | 続ける | 結果を捨てる | キと同じ | 続ける | 上の行と同じ分け方で、結果を捨てる（**PC を替えた: 端末の長押しから始めたものだけ。判断待ちを替えた・詳細を閉じた: その詳細から始めたものだけ**） | 続ける |
| **写真・ファイルの読み込み（PC の画面へ送る）** | 続ける | **続ける**（読み込みが長いと、その間に切れて、つなぎ直して、E5 まで進むことがある。読み終えた時は、始めた時の送り先だけを使う: 切れた時に送り先の番号が進んでいるので、送らずに帯を出す。新しく開いた画面へは送らない） | **`.failed`: 読み終えても送らない**（画面が無い）。**`.discarded`: 続ける**（送り先の番号は進まない。読み終えた時に、今の送り先の判定に従う = 新しく開いた画面へ送ることがある） | 結果を捨てる | エと同じ | 続ける | 選ぶ画面を閉じ、結果を捨てる | エと同じ | 結果を捨てる（送り先が無効になる。戻っても送らない） | **PC を替えた: 結果を捨てる**（送り先の番号が進む）。**判断待ちを替えた・詳細を閉じた: 続ける**（送り先は変わっていない。読み終えたら送る） | 続ける |
| **写真・カメラの読み込み（回答への添付）**（読み込み中は、その詳細の「回答する」を送らない。6.7節） | 続ける（注 (3)） | 続ける | 続ける | **続ける**（下書きは手元） | 結果を捨てる | 続ける | 選ぶ画面を閉じ、結果を捨てる | オと同じ | 続ける | **判断待ちを替えた・詳細を閉じた: 結果を捨てる**（元の判断待ちに戻っても反映しない）。**PC を替えただけ: 続ける**（詳細は開いたまま） | 続ける |
| **録音・文字起こし（PC の画面へ打つ）**（準備中は、録音中と同じ升目。止めるときは、始めない） | 続ける | **続ける**（切れた後も録音は続くので、終わる前につなぎ直して認証が通ることがある。文字になった時は、始めた時の送り先だけを使い、新しく開いた画面へは打たない = エの列） | 続ける（E14 は送り先の番号を進めない。`.failed` の後は、文字になった時に画面が無いので、入力欄へ足す。`.discarded` の後は、今の送り先の判定に従う） | **続ける**。文字になった時に、**始めた時の送り先で**送れなければ（つなぎ直して別の画面が開いていても）、入力欄の末尾に足す（知らせと認証は、6.7節「送れなかった時の知らせと認証」の表の、声の文字の行） | エと同じ。**今見ている PC を消した・置き換えた時は、注 (3) = コの「PC を替えた」**（止めて、結果を捨てる。前の PC 用の文字を、新しい PC の入力欄へ戻さない） | 続ける | **止めて捨てる。戻った時に「アプリから離れたので、録音を止めました」** | エと同じ（入力欄へ足す） | 続ける。文字になった時は、**画面が開き直されていても**、入力欄へ足す（始めた時の送り先が無効） | **PC を替えた: 止めて、結果を捨てる**（入力欄も空にする）。判断待ち・詳細の出入りでは続ける | 続ける |
| **録音・文字起こし（コメントへ追記）**（準備中は、録音中と同じ升目） | 続ける（注 (3)） | 続ける | 続ける | **続ける** | 止めて、結果を捨てる（その PC の下書きが消える） | 続ける | 止めて捨てる。戻った時に知らせる（上の行と同じ文） | オと同じ | 続ける | **準備中・録音中**に判断待ちを替えた・詳細を閉じた: 止めて捨て、「画面を移ったので、録音を止めました」。**文字にしている間**: 続ける。終わった時に足すか・知らせるか・黙って捨てるかは、7.3節の「コメントの準備中・録音中に詳細を離れた」の決まり（**元の判断待ちが、もう一覧に無ければ、黙って捨てる** = 注 (3) で、判断待ちが消えて詳細が閉じた時）。PC を替えただけでは続ける | 続ける |
| **回答の送信**（送信待ち。**3つの状態で違う升目は、7.0節「送信待ちの状態と出来事」の表の、書いてある行**） | 「結果」・「一覧から消えた」の行。ほかは続ける | 「認証し直された」の行 | 続ける | 「切れた・鍵がかかった」の行 | 「切れた・鍵がかかった」の行。E10 は「`operate required`」の行（鍵の片付けは、どの状態でも行う）。E12・取り消し・PC を消した・**E27（接続を作れなかった）**は「捨てる」の行で、1つ以上捨てたら、エラーの帯に「送信中だった回答が PC に届いたか分かりません。PC で確かめてください」（E12 だけは、鍵の文と1つにまとめる。E12 の行） | 影響なし | 「切れた・鍵がかかった」の行。前面に戻って認証が通ると「認証し直された」の行 | 「切れた・鍵がかかった」の行。その後、E12（押して断られた）か登録し直しで、「捨てる」の行 | 続ける | 続ける | 続ける |

**「写真・ファイルの読み込み（PC の画面へ送る）」の行で、送らない・結果を捨てる升目は、どれも帯を出す**（PC を替えた・裏へ回った、も含む。6.7節「エラーの帯」の表の「ファイル」の行）。

#### 巡回（順に見る）の閉じ方

巡回の閉じ方は、`DecisionsPanelModel` の1つの判定だけで行う。次の順に見る（上ほど先）:
1. 回答の結果が、今の詳細の id と今の巡回の質問（`ids[index]`）の両方に合う `answered` の時だけ、次の質問へ進む（`running` の時だけ）。
2. `answeredElsewhere`・`cancelled`・`expired` の結果は、その質問を `ended` に入れ、今の詳細なら閉じて一覧に戻す（巡回は止まる）。
3. 今の詳細が一覧から消え、送った回答の控え（`submittedDecision`）も無い時だけ、詳細を閉じる（送信中・結果待ちの間は閉じない）。閉じる時は、自分の回答でも、ほかの道でも、詳細は閉じる。違いは `closeHeld` だけ: 自分の成功（`ownAnswered`）でない時は `closeHeld` を立てて巡回を止め、パネルは一覧のまま残す。自分の成功の時は立てないので、残りが0件ならパネルも閉じる。
4. 候補が無くなったら、巡回を終えて詳細を閉じる（残りが0件なら、パネルは閉じる）。中断している巡回で、残りの候補が0件になったら、巡回を消す（`discardExhaustedTour`）。「続きを見る」は出ない。
5. `closeHeld` は、パネルが自動で閉じるのを止める真偽値1つ（詳細ではない）。今開いている詳細の質問の、自分の成功を受けた時と、パネルを閉じた時に下りる。②③では変えない。②と③で消すのは `ids`・`ended`・巡回。②は、詳細の PC が一致した時だけ詳細を閉じる。

### 7.7 メディアの取得と保存

| 決まり | 中身 | 元 |
|---|---|---|
| 種類ごとの上限 | 画像 20 MiB、動画 50 MiB、HTML 15 MiB。`media_meta.size` がこれを超える・0 以下なら、取り消して失敗にする | `media_fetch.go:17-21` |
| 取得の相手を固める | **`request_id` は、通信で取り始めるたびに新しい UUID を作り、その取得の間は変えない**（同じものを取り直すときも新しい番号。前の取得への遅れた返事を、新しい取得の返事として受けない。`DecisionService.kt:593-605`）。始めた時点の送り先（7.0節）と `request_id` を覚え、違う `request_id`・違う接続から来た `media_*` は捨てる。取り終えた時点でも、同じ登録先・世代で、その PC が操作できる状態かを確かめ、違えば捨てる | `hub.go:1744-1751, 1769-1774, 1825-1829` |
| 順と大きさ | `media_chunk` は番号の順。受けた合計が `size` を超えたら失敗。`media_end` のとき、合計が `size` と**ちょうど同じ**で、SHA-256（小文字の16進 64桁）が合えば保存する | 同上、`SecureMediaStore.kt` |
| 作りかけ | **空のファイルを作り、保護とバックアップからの除外を付けてから、1片目を書く**（`SecureMediaStore.openTemp`。付けられなければ、何も書かずに失敗にする）。取り消し・切断・`media_error`・鍵がかかったときは、作りかけのファイルを消す。**保存の途中（情報を書く → ファイルを置き場へ動かす）で止まって片方だけ残ったものは、無いものとして扱い、掃除で消す** | `DecisionService.kt:593-715` |
| 期限と容量を見る時点 | 保存した直後、開く直前、前面に戻ったとき、1時間ごと。期限（24時間）を過ぎたファイルは**開けない**（見つけた時点で消す）。OS がアプリを止めている間は消せないので、約束は「24時間を過ぎたら使えない。次に動いたときに消す」 | `SecureMediaStore.kt:109-118, 146-164` |
| 同時に取るのは1つ | 取っている途中に次の取得を始めたら、前のものを取り消して（`media_cancel` を送り、作りかけを消す）から新しいものを始める | `MediaOpener.kt:58-70`（`startFetch` が、前の取得を `cancelMediaFetch` してから始める） |
| 置き場の鍵 | 判断待ちから来たもの（登録の UUID・判断待ちの id・`key`）と、パスから来たもの（登録の UUID・パス）で別にする。**同じ PC の2件の判断待ちが同じ `key`（`m0` など）を持つ**ので、置き場にあるかどうか・期限を引くときも、必ず判断待ちの id を含めて引く（`registry.go:309-314`） | `MediaOpener.kt:32-48` |
| **取得元を1つの値にする** | 取得を始める所で、「登録の UUID・その時の世代・置き場の鍵のもと（判断待ちの id と `key`、またはパス）・開く操作の番号・種類・表示用のファイル名・始めた詳細の判断待ちの id（端末の長押しからなら無し）」を1つの値（取得元）にまとめる。行の一覧・取得・取り終えた知らせ・ビューアが、**同じ値をそのまま受け渡す**（画面の側で、今開いている判断待ちや今の世代から組み立て直さない。取得の終わりと画面の切り替えが重なると、別の判断待ちの情報になる）。開く操作の番号は `MediaFetcher` が持つ（**進む時の全部は、7.6節「番号と実体の表」**。「詳細を離れた」は、判断待ちを替えた・詳細やパネルを閉じた・一覧から消えた・片付けで閉じた、のどれも）。**出してよいかの確認は、出す直前の1か所**（画像・HTML・動画・「共有だけ」で同じ）: 取得元が今も有効（番号が同じで、**その PC の本文が読める**）で、**置き場の期限を過ぎていない**。動画は、確かめから戻った後に、ここを通る（確かめている間に24時間の期限を過ぎたら、出さない）。**「本文が読めるか」の判定は `ConnectionManager` の1つだけ**: 操作できる、または、操作できる間に切れて本文を残している（① の閲覧のみ）。②・③・E27 で偽になり、**つなぎ直しただけでは変わらない**（①の後につなぎ直して鍵がかかったままでも、残した本文は読める）。取得元を作る所・有効かを見る所・判断待ちの詳細は、全部これを見る（`MediaFetcher` に同じ印を持たせない）。**メディアを開く口は1つ**: 開けるか（本文が読めて、置き場にあるか、その PC が操作できる）を**先に**見て、開けないなら、開く操作の番号・取得の状態・進行中の取得のどれにも触らずに断る（呼ぶ側は知らせを出すだけ）。開けるときに初めて、番号を進めて取得元を作る（開けない行を押しただけで、進行中の別の取得の結果が無効にならない） | 7.6節の組み合わせの表の「メディアの取得」「動画の確かめ」 |
| **取り終えた知らせを受ける所は1つ** | 取得の状態（終わり・失敗）を受けてビューアを開く所は、**`ViewerModel` の1か所だけ**。`MediaFetcher.onState` を init でつなぎ、状態が変わるたびに直接受ける。**画面の `.onChange(of:)` では受けない**: SwiftUI は、同じ1コマの中で値が何度も変わると、後の分を捨てる（警告「action tried to update multiple times per frame」）。小さいファイルは、取り始めから取り終えまでが数ミリ秒で終わるので、`.onChange` で受けた作りでは、最後の「取り終えた」が捨てられてビューアが開かない回があった（iOS 27.0 のシミュレータで、30回のうち 22回）。受ける所は1つ（判断待ちのパネルと端末の長押しの、どちらから始めた取得でも同じ所が受ける。パネルが閉じていても開く。iPad でパネルと端末が同時に出ていても、2回は開かない）。**開いたものを画面に出す場所は、6.1節「重ねて出すものの置き場所」で決める**（受ける所とは別）。モデルは、**同じ開く操作の番号の知らせを1回だけ扱う**（同じ知らせがもう一度来ても、2回目は何もしない）。失敗の知らせも同じ所が受けて、一時の知らせ「開けませんでした: <理由>」を出す。**どちらも、今の取得元の知らせだけを扱う**（片付けの後・別の物を開いた後に遅れて来た知らせは、文を出さず、扱った番号も覚えない）。 | 6.1節 |
| 取得中の表示 | 取っている間、**ファイル名**と「安全に取得中」と進み具合（%）と「キャンセル」を出す（押すと取得を取り消す）。**合計が分かる前（`media_meta` の前。合計が 0）は % を出さない**（0 で割らない）。名前は、取得元（`MediaOrigin`）が運ぶ。出す場所は 6.1節「重ねて出すものの置き場所」（判断待ちのパネルの行にも、同じ状態から進み具合を出す） | `MediaOpener.kt:73-92` |
| 置き場のファイル名と拡張子 | **置き場のファイル名は `<ID>.<拡張子>`**。iOS 27.0 のシミュレータで確かめた: 拡張子の無い mp4 は `AVURLAsset` が「Cannot Open」になり、`.mp4` なら開ける。**拡張子は、届いた MIME と種類から決めた一覧だけを使い、届いた名前からは取らない**（`image/png` → `png`、`image/jpeg` → `jpg`、`image/gif` → `gif`、`image/webp` → `webp`、`video/mp4` → `mp4`、`video/quicktime` → `mov`、`video/x-m4v` → `m4v`、`video/webm` → `webm`、`video/ogg` → `ogv`、`text/html` → `html`。一覧に無ければ `bin`。元は `internal/bridge/android/media_fetch.go:31-50`） | `SecureMediaStore.kt:101`（Android は `item-<id>.bin`） |
| 共有するときの名前 | 共有シートへは、**`sanitizeFilename` を通した元の名前の写し**を、置き場の下の一時の場所に作って渡す（C0・C1・行を変える文字・向きを変える文字（U+202E など。拡張子を別の物に見せられる）は `_` にする。長すぎる名前は、拡張子を残して切り、切った後に「.」「..」だけになったら決まった名前にする。APFS に入るのは、文字を分解した形の UTF-16 で 255 まで（実測）なので、240 まで。写しを作れなければ、理由を知らせる = 6.7節。置き場のファイルそのものは渡さない = 16進の長い名前で保存させない）。**消すのは3つの時だけ: 次に共有する時（新しい写しを作る前）・ビューアを閉じる時（片付けが、開いているビューアを実際に閉じたときを含む）・起動時の1回**。**共有を閉じた知らせでは消さない**（知らせが遅れて届くと、次の共有の写しを消してしまう）。片付けでも、ビューアを閉じないもの = 通信が切れた（①）・別の PC の鍵では、共有の途中の写しを消さない。24時間・容量の掃除は、写しに触らない = 共有の途中に消えない。共有を閉じた後も、ビューアを閉じるまで写しが1つ残るが、置き場と同じ保護の下にある） | `SecureMediaStore.kt:70-93` |
| 置き場にあるものを開く | **置き場にあるものは、接続の状態を見る前に開く**。開けるのは、その PC の本文が読める間（判定は、上の「取得元を1つの値にする」の行の1つだけ）。鍵がかかった後（②③・E27）は開けない。**取得（PC へ送る）は、今までどおり操作できるときだけ**で、置き場に無く操作できなければ「顔・指紋で開いて接続中にすると取得できます」 | `MediaOpener.kt:32-54, 65-68` |
| 種類 | **上限の判定・保存・ビューアの選択は、届いた `media_meta.kind`**（PC が、リンクをたどった後の実体から決める。`media_fetch.go:200-226`）。押す前に名前から決めた種類は、行の絵だけに使う。**知らない値は断る**（「開けませんでした: 対応していない種類です」）。`html` は必ず 7.2節の守りを通る（名前が `a.png` でも、QuickLook へは行かない） | `DecisionService.kt:647`、`MediaOpener.kt:127-129` |
| 画像 | 開く前に `CGImageSource` で読めるか（大きさを取れるか）を見て、読めなければ「画像を開けませんでした」。読めたら QuickLook に渡す | `MediaOpener.kt:131-135` |
| 切断・鍵で取得が止まったとき | 通信が切れた（①）: 作りかけを消し、**失敗として「開けませんでした: 接続が切れました」**を出す。鍵・PC を消した・裏へ回った（②③）: 作りかけを消し、**何も出さない**（状態は「何もしていない」に戻す） | `DecisionService.kt:269, 347` |
| 動画 | 開く前に、`AVURLAsset`（`AVURLAssetReferenceRestrictionsKey` に `.forbidAll`。ほかのファイルを参照させない）の `isPlayable` と `duration` を非同期に読み、再生でき、長さが 0 より大きいときだけ `AVPlayerLooper` を作る（長さ 0 の項目で作ると例外になる。`AVPlayerLooper.h:111, 125-128`）。**満たさなければ（再生できない・長さ 0・壊れている）、文（「この動画はこの端末で再生できません」）と共有のボタンだけの表示で開く**（ほかのアプリへ渡せる） | `VideoViewer.kt:41-106` |

試験: 同じ PC の2件の判断待ち（どちらも `m0`）の片方だけが置き場にあるとき、もう片方に残り時間が出ない・もう片方のファイルが開かない。置き場にあった場合・通信で取った場合の両方で、ビューアが受け取る取得元が、始めたときの値と同じ。動画を確かめている途中で判断待ちを替えると、ビューアが開かない。**詳細を離れる3つの道（利用者が閉じる・片付け・一覧から消える）のそれぞれで、その詳細から始めた取得は止まり、端末の長押しから始めた取得は続く**。**同じ終わりの知らせを2回渡しても、ビューアを開く処理は1回**。パネルを閉じた状態で端末の長押しから取り終えると開く。**端末の長押しから取得を始め、今見ている PC を替えると、`media_cancel` が出て作りかけが消える。判断待ちから取得を始め、詳細を開いたまま今見ている PC を替えると、取得は続き、取り終えるとビューアが開く**。上限ちょうど・1バイト超え、違う `request_id` の片、順の入れ替え、合計が `size` より1バイト少ない `media_end`、ハッシュの大文字・base64 での表し方（合わないとして扱う）、取り消しの後に作りかけが無い、期限を過ぎたファイルを開けない、壊れた動画・長さ 0 の動画で落ちない。

## 8. PROTOCOL と Go の実装の食い違い

bridge の変更は要らない。文書と実装が違うところは次のとおりで、iOS は Go の実装に合わせる。

| # | PROTOCOL.md | Go の実装 | iOS |
|---|---|---|---|
| 1 | 4章「端末部品が自動で返す応答は、アプリが送らない」 | `screen_opened` に `terminal_reply: true` を付け、`screen_reply`（項目は `type`・`screen`・`beat`・`data`）を受ける。中身は許した応答だけ（`hub.go:1323-1370`、`screen.go:305-`） | `terminal_reply` が true のときだけ `screen_reply` を送る |
| 2 | `data` は「base64」 | 画面・メディア・画像・ファイルは標準の base64（`+` `/`、`=` の詰めあり）。鍵・ID・握手のハッシュ・署名は base64url（詰めなし）。メディアの SHA-256 と中継のタグは小文字の16進 | 3つを別の関数にする（8.2節） |
| 3 | `snapshot` に画像や動画の記述 | `images`・`cards`・`videos` は常に空。`media_items` だけ（`registry.go:624-627`） | `media_items` だけを使う |
| 4 | `notice` の `origin` | 文字列（`location` の値。`hub.go:1050-1053`） | 文字列として読む。オブジェクトでも落ちない |
| 5 | メディアの同時取得の数は書いていない | 接続ごとに2つまで（`hub.go:25`） | 同時に1つだけ取りに行く（Android と同じ） |
| 6 | `later` の失敗 | 中身の誤りは `sequence` のキーが無い `error`（`hub.go:1594-1596`）、時間切れ・権限・古い `beat` は **`sequence: null`** の `error`（`hub.go:1536-1553`）で返る | キーが無いもの（対象がもう無い）は一時の知らせ（E14a）、`null` は、`operate required` なら E11（②の手順）、ほかは帯（E15a）。`null` は、キーが無いものとも、文字列とも別に扱う。キーが無いものは、文で分ける（7.6節「キーが無い `error` の分け方」） |
| 7 | 3.2節の `node apps/android/bridge/main.mjs` | main で直った（#83）。この枝に入った（`d03f7b48` の取り込みで） | 案内の文言は README に合わせる |
| 8 | `answer` に `beat` を足してよい | 足すと鮮度を確かめ、検査の前に外す（`hub.go:1551-1562`） | 足さない（Android と同じ） |

Android のアプリにだけある食い違い: `video_chunk`・`video_end` を受ける処理があるが、Go の bridge は送らない（3.2節 B17）。

### 8.1 アプリが送るメッセージのキー

**この表が、アプリが送るメッセージのキーの唯一の置き場である。**bridge は、決めたキー以外があると接続を閉じる。右の列は、Go の検査（`hasOnlyKeys` など）の場所。送るキーは次の表のとおりで、足しも引きもしない。

| メッセージ | 送るキー | Go の検査 |
|---|---|---|
| `pair` | `type, proof, name, operate` | `hub.go:982` |
| `operate` | `type, hashes, sig` | `hub.go:1488` |
| `operate_end` | `type` | `hub.go:1522`（ほかの項目は読まない） |
| `answer` | `type, id, options, text, images, sequence`（6つとも必ず。`options` と `images` は空でも配列。`images` は文字列の配列で、1つが画像1枚のデータ） | `messages.go:68-75` |
| `later` | `type, id` | `hub.go:1582` |
| `media_fetch`（判断待ちから） | `type, request_id, decision_id, key`（`decision_id` は判断待ちの、PC 側の id） | `hub.go:1637` |
| `media_fetch`（パスから） | `type, request_id, path` | 同上 |
| `media_cancel` | `type, request_id` | `hub.go:1616` |
| `screen_open` | `type, cols, rows`（**`beat` を付けない**。`ScreenActivity.kt:1172`） | `hub.go:1231` |
| `screen_resize` | `type, screen, cols, rows`（**`beat` を付けない**。`ScreenActivity.kt:1178`） | `hub.go:1425` |
| `screen_input` | `type, screen, beat, data` | `hub.go:1326` |
| `screen_reply` | `type, screen, beat, data` | `hub.go:1326` |
| `screen_file` | `type, screen, beat, name, data` | `hub.go:1375` |
| `screen_close` | `type, screen` | `hub.go:1452` |

`shown` は送らない（3.5節 E8）。

`beat` の値: 接続ごとに 0 から始め、bridge の `beat{n}` を受けるたびにその `n` にする。送るときは、最後に受けた `n` を入れる。bridge は5秒ごとに `beat` を送り、未来の値と、今より2以上古い値を断る（`hub.go:31, 819-833, 1120-1135, 1182-1192, 1325-1346, 1395-1397`）。つなぎ直した直後は 0 に戻す。

### 8.2 値の表し方

| 表し方 | 使う所 |
|---|---|
| base64url（詰めなし） | QR と接続情報の `room`・`bridge`・`pairing`・`secret`・`device`、`pair` の `proof`・`operate`、`operate` の `hashes`・`sig`、端末の鍵の1行の `noise`・`operate` |
| 標準の base64（`+` `/`、詰めあり） | `screen_data`・`screen_input`・`screen_reply`・`screen_file` の `data`、`media_chunk` の `data`、`answer` の `images` の各要素 |
| 小文字の16進（64桁） | `media_end` の `sha256`（`hub.go:1825-1829`）、中継のタグ（`relay.go:35-41`） |

### 8.3 分割と上限

| 項目 | 条件 |
|---|---|
| 先頭のバイト | **枠の層（`seal`）が付ける**。呼ぶ側は JSON の本体だけを渡す（呼ぶ側でも `0x00` を付けると、復号した先が `00 00 7B…` になり、bridge が断る） |
| JSON の本体が 59,999 バイト | 先頭の `0x00` を入れて 60,000。1通で送る |
| JSON の本体が 60,000 バイト | 分割する。本体 59,994 バイトの片と 6 バイトの片 |
| 分割の頭 | `0x01`・4 バイトの id（ビッグエンディアン）・最後の印（0 か 1。ほかの値は切断）。6 バイトに足りない通は切断 |
| 途中の片 | 本体がちょうど 59,994 バイト。違えば切断 |
| 組み立て中 | 同時に 4 つの id まで。**全部の id を合わせた JSON の本体が 128 MiB（134,217,728 バイト）まで**（頭の 6 バイトと先頭の 1 バイトは数えない）。超えたら切断。**組み上がった JSON は、展開する前に要素の数（文字列の外の `[`・`{`・`,`）を数え、1,000,000 を超えたら切断**（128 MiB に収まる小さな要素の列は、展開すると何倍ものメモリを使う。iOS だけの決まり）。**生の 0x00 が1つでもあれば、数える前に切断**（`JSONSerialization` は UTF-16・UTF-32 も自分で見分けて読むので、UTF-8 として数えた数と食い違う。正しい UTF-8 の JSON に、生の 0x00 は無い） |
| 受けた1通の平文 | 復号した直後に長さを見る。60,000 バイトを超えたら切断（WebSocket の 65,535 の上限とは別の決まり。`noise.go:481-486, 528-537`） |
| 組み立てた後 | 正しい UTF-8 の JSON のオブジェクトであること。違えば切断 |
| 操作の認証の前 | アプリは分割した通を送らない（握手の後、`operate_ok` までは 1通に収まるものだけ） |
| 接続の作り直し | 送った通が 2^31 に届く前、または握手から 24 時間で、閉じてつなぎ直す。**上限に達したら、`RelayLink` が自分で閉じる。その後は、ふつうに切れたときと同じ**（7.6節 E26） |

元: `noise.go:23-32, 351-355, 481-505, 528-574`、`RelayCrypto.kt:94-96, 106-122`、`PROTOCOL.md:56-69`。

### 8.4 登録のときに確かめるもの

- QR と接続情報: 形と期限に加えて、中継の URL のパスが空か `/` であること（`devices.go:203-206`）、`room`・`bridge`・`device` などの base64url が正規の形であること（復号して符号化し直すと元と同じ。中継も同じ検査をする。`apps/relay/src/index.js:29-31, 80-112`）。
- `paired` の返事: `device` は、**bridge がこの登録のために新しく作る ID**（乱数の 16 バイト。`hub.go:591-600, 626-632`）で、アプリが前もって知っている値ではない。同じ登録用の接続から届いた `paired` について、`device` が正規の base64url で、復号すると 16 バイトであること（`Pairing.kt:49-57`）、`tag` が小文字の16進 64桁、`permissions` が知っている値の配列であることを確かめ、その値を保存する（同じ権限は1つにする。重ねたまま保存すると、次の起動で要素の数の上限を超え、一覧の全体が読めなくなる）。**PC の名前は、先頭 128 個の Unicode スカラーまでにする**（判断待ちの1件ずつの場所の頭に写すので、長いとメモリを使い切る。`Machine.init` の1か所。保存済みの一覧を読む時も同じ）。違えば登録を保存せずに閉じる。
- **登録の途中（QR の準備・読み取り中・名前と指紋の確認・接続中・6桁の画面）は、QR のシートも、「PC を追加」を出している PC の一覧のシートも払って閉じられず、「PC を追加」から一覧へ戻るボタンも出さない**（外付けキーボードの「戻る」も効かない）。途中の終わり方は「やめる」・失敗・完了・裏へ回った、の4つだけで、**途中かどうかは `PairingModel` の1つの値で決め、画面はそれだけを見る**（シートが閉じた知らせでは、何もしない。読めてシートが閉じた時に、確認が消えるため）。
- 登録をやめたとき（「やめる」を押した、裏へ回った）は、登録用の接続を閉じ、QR の中身と6桁を消す。名前と指紋の確認で「いいえ」を選んだときは、まだ接続が無いので、QR の中身を消すだけ。
- **読み取りの前の準備**: カメラの許可がまだなら、ここで求める（`AVCaptureDevice.requestAccess(for: .video)`。境界 `QRScanning` の「準備」）。結果は3つ: 使える → 読み取りへ進む。対応していない → 「この端末では読み取れません。貼り付けで登録してください」。許可されていない → 設定アプリを開くボタンを出す（`UIApplication.openSettingsURLString`）。**読み取りの開始**: 状態を「読み取り中」にしてから、始めるように頼む（頼む処理の中で、すぐ文字が届いても受け取れる）。**読み取り1回ごとに、カメラの画面を新しく作り、その画面が、自分が出た時に自分の読み取りを始める**（その前に「止める」が来ていたら、始めない。前の回の画面が後から出ても、今の回の読み取りは始まらない）。**準備の結果・読めた文字・失敗の知らせは、録音と同じ番号の決まり**（待ちから戻るたびに番号を見て、違えば何もしない）で受ける: 読み取りをやめて、もう一度始めた後に、前の回の知らせが遅れて届いても、今の回には使わない。**始められなかった・始めた後に使えなくなった、は1つの失敗の知らせ**で、読み取りを1回止め、6.7節の「読み取りを始められなかった」の文を出す。未確認: 画面が出た後に始めれば、実機で読み取りが始まること（9.5節）。未確認: 許可を聞く前の `DataScannerViewController.isAvailable` の実機での値（SDK の説明では、許可の前は false）。
- **6桁の後に、端末の操作は要らない**: `paired` が届いたら、利用者の操作を待たずに保存する（PROTOCOL.md:79-80、`Pairing.kt:48-62`。保存の条件は、6.7節「保存できなかったとき」）。6桁の画面にあるボタンは「やめる」だけ。保存できたら「<名前> を登録しました」を出して、PC の一覧のシートを閉じる。
- **`paired` を受け入れる前に接続が閉じたら、失敗**: bridge は、登録の失敗（6桁の間違いの上限・QR を閉じた・期限）を `error` で知らせず、接続を閉じるだけ（`internal/bridge/android/hub.go:555-560, 683-691, 973-1015`。中継からは 1000 `closed by bridge`。`apps/relay/src/room.js:235`）。文は「登録できませんでした: <理由>」（理由は 6.7節の表）。
- **端末の名前**: `pair` と鍵の1行に入れる名前は「<機種の種類> (<機種の識別子>)」（例 `iPhone (iPhone18,1)`。`UIDevice.current.model` と `uname` の `machine`）。PC の `devices` の一覧で、取り消す端末を見分けるのに使う。利用者が付けた名前（`UIDevice.current.name`）は使わない（許可が無いと一般の名前になる）。元: `Pairing.kt:44`、`MainActivity.kt:777`（`Build.MODEL`）。

## 9. 試験

合格の条件は5つ。(1) 単体試験が全部通り、カバレッジが 90% 以上（9.1節）。(2) Go の相手と握手・送受信できる（9.2節）。(3) iPhone と iPad の UI テストで、決めたシナリオが全部実行され、失敗もスキップも 0（9.3節）。(4) 配布ビルドに試験用の差し込み口が入っていない（9.4節）。(5) 13章の脅威の一覧をもとにした、壊す側の目線のレビューを受け、重大な指摘を直し、その指摘に当たる試験（上の1〜4のうち関わるもの）を流し直して通っている。

**流す場所**: iOS のビルドと試験は、この作業をしている Mac で流す。`CLAUDE.md` は重いビルドと結合の試験を Mac mini で流すと決めているが、この依頼者の環境に mini は無い（登録済みの SSH のマシンは 0）。重い試験（`xcodebuild`、UI テスト、`e2e/run.sh`）は同時に2つ流さず、1本ずつ流す。例外は `a1-ipad` の中だけ: ビルドを1回にして、iPad 2台の試験を同時に流す（16コアの Mac で59秒）。**シミュレータは、起動し終えてから試験を始める**（`simctl bootstatus -b`。起動を `xcodebuild` に任せると、iPad の iOS 27.0 では、起動の途中のアプリの設置で SpringBoard が落ち、アプリの場面が無くなって試験が落ちることがある。3回起きて、落ちた記録の時刻と一致した）。

**試験の時間**（決まりはここの1つだけ。各試験はこれに従う）

- **`AppTests` が「画面に出ているか」を見る手段**: SwiftUI の `.accessibilityIdentifier` は、アプリの中の試験（`AppTests`）からは見つからない（読み上げが動いていない時は、アプリの中に木が作られない。iOS 27.0 の iPhone・iPad のシミュレータで測った）。そこで、`AppTests` が見る所にだけ、**UIKit の空のビューに識別子を付けた目印**（`TestMark`。名前は `mark.` で始める。触れない・読み上げに出ない・見た目を変えない）を置き、**試験が自分で載せた窓の中だけ**をたどって探す（`AppTests` はアプリの中で動くので、アプリ自身の画面にも同じ目印がある。場面の全部の窓を探さない）。`AppTests` は、SwiftUI の識別子・文字を探さず、ボタンも押さない（それは UI テストが XCUITest で見る）。目印は動きを変えないので、試験用の差し込み口（9.4節）ではなく、配布するビルドにも入る。
- **標準の上限**: 単体試験（`swift test` の試験、`IkesuAppTests`、Go の試験）は 1本 5秒。UI テスト（`IkesuUITests`・`IkesuE2ETests`。アプリを起こすだけで数秒かかる）は 1本 30秒。決まった時間だけ待つ処理を書かない（状態を見て待つ）。
- 標準の上限を超えてよい試験は、`apps/ios/scripts/check.d/slow-tests.d/` の下のファイル（**試験のまとまりごとに1つ**。並行する作業が同じファイルを書き換えないため）に「試験の名前・上限の秒・理由」を1行で書いたものだけ。同じ理由を、その試験のコメントにも書く（`CLAUDE.md` の「超えるテストには、速くできない理由をコメントで書く」）。**書くのは、その試験を作る変更**（そのまとまりのファイルに、その試験の行だけ）。今の時点で載せると分かっているのは、S1〜S19 のうち 30秒を超えるもの（本物の相手と UI を通すため。上限は試験ごと）と、G2 の心拍の試験（bridge の心拍が5秒ごとで、最初の1つを待つだけで5秒かかる。`hub.go:31, 1120-1135`）。
- **時間を合否に使うのは3つだけ**: (1) 一覧に無いのに標準の上限を超えた試験がある。(2) 一覧の上限を超えた試験がある。(3) `check.sh` の1つの名前の実行が 15分を超えた（自分が起こしたプロセスだけを止めて、失敗で終わる。止まったら、待ち直さずに遅い所を直す）。ほかの時間（UI テストの「1台あたり10分」など）は目安で、測って報告するだけ。
- 時間の判定の対象は、試験を流す名前の全部（`k1`・`k2`・`k3`・`a1`・`a1-ipad`・`g2`・`p1`・`e1-iphone`・`e1-ipad`・**`e1-final`**。`e1-final` が流す保存先の分離の試験は `IkesuAppTests` なので、書く側・読む側の両方を単体試験の上限で見る）。`g1` はビルドと vet だけで試験を流さないので、対象にしない。
- **CI では、(1)(2) は記録だけにする**（ランナーは手元より遅く、ばらつくので、関係の無い変更が落ちる）。`CI=true` のとき、`check.sh` は超えた試験を一覧にして出し、合否には使わない。(3) の 15分は CI でも効かせる。**(1)(2) の合否は、手元の `check.sh` で見る**。
- 固まった試験を止める期限（`xcodebuild` の `-test-timeouts-enabled`、`executionTimeAllowance`）は、上の決まりとは別のもので、**分の単位に切り上げられる**（`XCTestCase.h` の `executionTimeAllowance` の説明）。止める期限は 60秒とし、合否の時間は結果から読む。
- **`xcodebuild test` は、全部 `-collect-test-diagnostics never` を付けて流す**（測って確かめた: 付けないと、試験の後の診断集め = `simctl diagnose`（上限 600 秒）で止まることがある。合格した iPad の試験でも起きた。付けると、全体が 32 秒で終わった）。

### 9.1 単体試験とカバレッジ

**何を試すか**

- Android の JVM の試験（`apps/android/app/src/test/java/kazuph/ikesu/decisions/*Test.kt`、19本・約1,600行）を、同じ入力と期待値で Swift に移す。どの試験をどこへ移すか・移さないかは下の対応表のとおり。
- 追加: `Blake2b` のテストベクタ（RFC 7693）、HMAC-BLAKE2b、分割の境目、`RelayURLPolicy`、値の表し方3種類（8.2節）、送るキー（8.1節）、`JSONValue` の整数、状態の遷移と鍵がかかったときに捨てるもの（7.6節）。
- `IkesuFeatures` のモデルは、境界を偽物に差し替えて試す。

| Kotlin の試験 | 移す先 | 備考 |
|---|---|---|
| `AttachmentTest` | `IkesuCore`（置き場と添付） | |
| `CopyTextTest`・`MediaLinkFinderTest`・`TerminalPressTest` | `IkesuCore`（押した場所の読み取り） | |
| `DecisionPresentationTest` | `IkesuCore` | 通知用の関数（`notifiedIds`・`notifyAction`・`notificationChoices`・`phoneNotificationChoices`・`notificationContent`・`answerData`）の試験は移さない（通知は TODO） |
| `KeyBytesTest`・`KeyPanelTest`・`ScreenRouteTest`・`ScreenHeaderLabelTest` | `IkesuCore`（キーと画面の規則） | `KeyBytes.code` の `cursorApp` の引数を含めて移す。**`ScreenRouteTest` のうち、`screenRoute`・`shouldOpenOnSize`・`terminalReplyMessageType` の分は移さず、`IkesuLink` の照合の試験が受け持つ** |
| `KeySwipeTest` | `KeySwipe`・`KeyRepeat` → `IkesuCore`。`PanelClose` → `IkesuCore`。`RenderDefer` → 規則を `IkesuCore`（`PanelRules`）に移し、同じ期待（コメントの入力中に一覧が更新されても、入力が切れない・変換中の文字が消えない）を、それを使うパネルのモデルの試験と UI テストで確かめる。`VoiceDownKey` は移さない（音量ボタン） | |
| `NativeUiTest`・`TerminalReplyFilterTest` | `IkesuCore` | `MenuKeys.step` の引数は（区切りの行か、無効な行か）の組 |
| `NoiseInteropTest` | `IkesuLink`（Go の相手） | 9.2節 |
| `ReadRetentionTest` | `IkesuCore` | |
| `RelayEndToEndTest` | 認証の前の回答は断られる・見出しだけが届く → `ConnectionManager` の試験と UI テスト（S3）。本物の画面が開き、打った結果が返り、閉じる → 隔離した本物の相手での Go の試験（9.3節の最初の確認）と UI テスト（S6） | |
| `SecureMediaStoreTest` | `IkesuCore`。ハッシュが違うと保存しない、は `MediaFetcher` の試験 | |
| `VideoPreviewsTest` | `IkesuCore`（長さの表示 `0:04` など） | |
| `VoiceInputTest` | `IkesuCore`（コメントへの追記）。接続先の設定の試験は移さない（作らない機能） | |
| `VolumeNavTest` | `UrlFinder` → `IkesuCore`。`BackNav`（今の状態から、次に戻る先を1つ返す関数。設定が出ていれば設定を閉じる、詳細が出ていれば一覧へ、どちらでもなければ何もしない）→ `IkesuCore`（`PanelRules`。パネルのモデルが使う。**設定を閉じた後は PC の画面に戻る**（6.1節）ので、「設定 → 一覧」と続けては試さない）。`TextScale` は移さない（Dynamic Type に置換）。`VolumeNav`・`ScreenVolumeKeys`・`DetailCursor` は移さない（音量ボタン） | |

**分母（何に対する 90% か）**

| 対象 | 分母 | 除くもの | 測り方 | 判定 |
|---|---|---|---|---|
| A. `IkesuKit` | `IkesuKit/Sources/` の4モジュールにある全部の `.swift` ファイルの、計測できる行 | なし | Mac の `swift test --enable-code-coverage` | モジュールごとに 90% 以上（丸める前の値で比べる）。1つでも下回れば失敗 |
| B. アプリ本体 | **`App/` の下にある全部の `.swift` ファイル**（`IkesuApp.swift` や、後から足したフォルダも含む）の、計測できる行 | `App/TestHooks/` の下（配布しない）と、下の4ファイルだけ | シミュレータの `xcodebuild test -enableCodeCoverage YES`（`AppTests` と UI テスト）。iPhone と iPad の結果を合わせる | 合わせた結果で 90% 以上。iPhone だけ・iPad だけの数字も出す |

- 合格の条件としての「単体試験のカバレッジ 90%」は A である。判断のロジックを全部 A に置くので、A の数字がロジックの数字になる。
- B は「画面の部品と OS の呼び出しが、少なくとも1回は実際に動いたか」を見る数字で、結合の試験で測る。A と混ぜない。iPad でだけ動くコード（広い幅の並び、ポインタ）は iPhone では通らないので、2台の結果を合わせてから判定する（`xcrun xcresulttool merge` で結果をまとめてから `xccov` で読む）。
- **分母は、ディスクにあるファイルの一覧から作る**。報告（`llvm-cov`・`xccov`）に出たファイルだけを足すと、ターゲットから外れたファイルや、条件つきコンパイルで消えたコードが分母から落ちても気付けない。検査は、ディスクのファイルと報告のファイルを突き合わせ、報告に無いファイルがあれば失敗にする。計測できる行が無いファイル（宣言だけ）は、欠けたものと区別して一覧に出し、中に関数・初期化・計算つきのプロパティがあれば失敗にする（protocol の要求は、実行できる行が無いので数えない）。同じファイルを2回数えたら失敗にする。
- B から除いてよいのは、**シミュレータでは動かせないと確かめた次の4ファイルだけ**。この一覧は検査のスクリプトの中に固定で持ち、`coverage-exclusions.txt` の中身（パスと理由）がそれと同じでなければ失敗にする（別のファイルに入れ替えられないようにする）。

| 除くファイル | 理由（確かめたこと） | 代わりに確かめる所 |
|---|---|---|
| `Adapters/SecureEnclaveOperateKey.swift` | `.biometryCurrentSet` 付きの鍵はシミュレータで作れない（1章） | 実機（9.5節） |
| `Adapters/DataScannerAdapter.swift` | シミュレータにカメラが無い | 実機 |
| `Adapters/CameraPicker.swift` | 同上 | 実機 |
| `Adapters/SFSpeechAdapter.swift` | シミュレータは端末内の認識に対応しない（1章） | 実機 |

- `SFSpeechAdapter.swift` に置くのは、Speech・AVFAudio の本物の呼び出しだけ。判定・順序・終わりの決め方は `TranscriptionRun.swift` と `SpeechAnalyzerAdapter.swift` に置き、どちらも分母に入れる。
- 除外の一覧（`coverage-exclusions.txt`）は、パスも理由の文も、検査のスクリプトの中の固定の値と**1文字も違わない**こと（違えば失敗）。
- 除いた行の合計が、`TestHooks` を除いたアプリ本体の計測できる行の 10% を超えたら失敗にする。
- 抜け道を塞ぐ: 最後の判定（`--final`）では、モジュールを絞る指定（`--modules`）を受け付けない、`Placeholder.swift` が残っていたら失敗、スキップされた試験が1つでもあれば失敗（`IKESU_SKIP_GO_INTEROP=1` で流した結果は判定に使えない）。
- 数字が足りないときは、ロジックを `IkesuKit` へ移すか、試験を足す。下限を下げる・除外を足すのは、依頼者に聞いてからにする。

**測るコマンド**

コマンドは `apps/ios/scripts/check.sh <名前>` に1回だけ書く（**ここが唯一の置き場**。この文書・CI は名前で呼ぶだけで、コマンドの中身を書き写さない）。**プロジェクトを使う名前（`a1`・`a1-ipad`・`r1`・`e1-iphone`・`e1-ipad`・`e1-final`。`e1` は、この名前を順に呼ぶだけ）は、どれも最初に、今の worktree のファイルからプロジェクトを作り直す**（生成したプロジェクトはコミットしないので、新しい worktree には無い。古いままだと、足した・消した試験のファイルが反映されない）。**UI テストで流す試験は、端末ごとの必須の一覧（`UITests/required-<名前>-<端末>.txt`）から選ぶ**（流す試験の指定と、流した後の検査を、同じ一覧から作る。iPad 専用の試験を iPhone で流さない）。**アプリの単体試験（`IkesuAppTests`）のクラスは、手で一覧に書かず、流すたびに `AppTests/*Tests.swift` のファイル名から作る**（`KeychainIsolationTests` だけは除き、9.4節の専用の一覧で流す）。作ったクラスの一覧を、UI テストの一覧と合わせて、流す指定と流した後の検査の両方に渡す（試験を足す変更が、共有の一覧を書き換えなくてよい）。**流す指定を作る助けは、一覧をいくつでも受け取る。クラスだけの行（`IkesuAppTests/<クラス>`）を通すのは、この作った一覧でだけで、手で書く一覧では断る。渡した一覧のうち、その一覧の試験が1件も動いていないものがあれば、検査は失敗する**（UI テストだけが動いて、単体試験が1件も動かないまま通ることを防ぐ）。スクリプトの中で保証すること: `set -euo pipefail`（`tee` に渡しても失敗が消えない）、自分の場所から作業フォルダを決める（呼ぶ側の `cd` に頼らない）、出力のフォルダ（`.build`）を先に作る、今回の実行で作ったファイルだけを読む（前の結果を消してから流す。**消すのは、その名前が自分で作る結果だけ**。`e1-ipad` が `e1-iphone` の結果を消さない。E1 の結果を全部消すのは、順に呼ぶ `e1` の最初だけ）、試験の**失敗・エラーが 0 件**であることを結果から数える。**最後の判定（`k3`）と、本物の相手を使う名前（`p1`・`g2`・`a1`・`a1-ipad`・`r1`・`e1` の仲間）では、スキップが 0 件・実行した試験が 1 件以上であることも数える**（途中の段の `k1`・`k2` では数えない。段1 には試験の関数がまだ無い）。

| 名前 | すること | 流す所 |
|---|---|---|
| `k1` | `IkesuKit` のビルドと試験（本物の中継が要る試験ターゲットは除く）、検査の道具そのものの試験。**`k1`・`k2`・`k3` は、Mac の画面がロックされている間は始めずに失敗する**（ロック中は `FileProtectionType.complete` のファイルを開けず、置き場の試験が落ちる） | 段1 |
| `k2 <モジュール,…>` | 試験とカバレッジ A（途中の段用。判定するモジュールを絞る） | 段2〜7 |
| `k3` | 試験とカバレッジ A の最後の判定（4モジュール全部、`Placeholder` なし、スキップ 0）、`lint-tests`、`g1` | 段8から。CI |
| `a1` | プロジェクトの生成、`UITest` 構成でアプリの単体試験と軽い UI テスト（iPhone で test、iPad で build）。本物の相手が要る試験は流さない | 段2から |
| `a1-ipad` | アプリの単体試験と、iPad 用の軽い UI テストを、iPad Pro 13-inch (M5) と iPad mini (A17 Pro) で流す | 段13 |
| `g1` | Go の道具のビルド（一時フォルダへ）と vet（linux・darwin）。`k3` からも呼ぶ | 段3 |
| `g2` | 隔離した本物の相手で、画面が開いて打てること（9.3節）。`go test -json` を1回流し、その結果から、必須の試験が全部あること・成功・スキップ 0・時間を判定する | 段3 |
| `p1` | 本物の中継で、切れた理由が 7.6節の表のとおりに読めること（Mac の `swift test`。403 が読めなければ失敗）と、どの順で返ったかの記録。試験の時間も判定する | 段4 |
| `c1` | `ci.yml` の差分に削除が無い | 段9 |
| `r1` | 配布ビルドの検査と、その検査の試験（9.4節） | 段13 |
| `e1-iphone`・`e1-ipad` | その機種の端末をこの実行のために4台作り、4列を同時に流す: 本物の相手の UI テストを3つに分けた物（列1〜列3。相手は `run.sh` で列ごとに立てる）と、アプリの単体試験・軽い UI テスト（列4）→ UI テストの結果を1つに合わせる → 結果の検査 → 片付け。全部通った時だけ `.build/e1-<端末>.done` を付ける | 段14 |
| `e1-final` | 保存する場所の分離の確かめ（9.4節）→ **2台の4つの結果がそろっていることを確かめてから**、合わせたカバレッジ B の判定（カバレッジの道具を呼ぶのは、この名前） | 段14 |
| `e1` | 全部: `r1` → `e1-iphone` → `e1-ipad` → `e1-final` を順に呼ぶ（**15分の期限は、呼ばれた名前ごとに付く**。`e1` そのものには付けない。1つでも失敗したら、そこで止める） | 段14 |

カバレッジ B の合わせ方: 端末ごとに、本物の相手の UI テストの結果と、アプリの単体試験・軽い UI テストの結果を1つに合わせ（iPhone の数字、iPad の数字）、さらに2台を合わせたもの（判定に使う数字）を作る。合わせた結果を `xccov` が出せるかは未確認で、道具を作るときに確かめる。出なければ、ファイルごと・行ごとの結果を自分で合わせる（どちらかで通った行を「通った」とする）。

**中身を確かめない試験を作らない**

- 試験の関数は、結果を比べる文（`XCTAssert…`・`XCTUnwrap`・`XCTFail`）を1つ以上持つ。`XCTSkip` は比べる文に数えない。`scripts/coverage.py lint-tests` が、比べる文の無い試験の関数を見つけたら失敗にする。
- 「呼んだだけ」「落ちないことだけ」を見る試験は書かない。出力・送ったメッセージ・状態の変化のどれかを期待値と比べる。
- レビューでは、カバレッジの数字ではなく、試験の期待値が Kotlin の試験・PROTOCOL・Go の実装のどれから来たかを見る。
- 検査の道具そのものにも試験を付ける（`scripts/test_coverage.py`: ファイルが欠けた・除外を入れ替えた・同じパスを2回数えた・モジュールが足りない・スキップだけの試験、で失敗すること）。

### 9.2 Go との相互運用（`swift test` の中）

- `apps/android/app/src/test/testdata/peer.go` をそのまま使う。**ビルドは `swift test` の前に `check.d` の中で行い**（リポジトリの根を作業フォルダにして `go build`。出力は `.build` の下）、実行ファイルの場所を環境変数で試験に渡す（試験の中ではビルドしない。ビルドの時間を試験の時間に数えない）。試験はそれを1回だけ起こし、標準出力の1行目（アドレスと、16進の bridge の公開鍵。room は 0 の 32 バイト）を読む。標準入力を閉じると止まる。
- この相手の `/echo` は、JSON の枠（先頭の `0x00`・`0x01`）を使わない。握手の後、握手のハッシュ 64 バイトと端末の公開鍵 32 バイトをつないだ生の平文を返し、その後は受け取った平文を逆順にして返す（`peer.go:62-90`）。そのため、Swift の側は「暗号の層（1通を暗号にする・戻す）」と「枠の層（`0x00`/`0x01` と分割）」を分け、相互運用の試験は暗号の層を直接使う。
- `NoiseInteropTest.kt` の試験を移す（握手と送受信、改ざんで 1008、bridge の再起動で1回だけ切断を知らせる、握手の期限、`screen_open` の期限、`sequence` 付きの `error` が期限を消さない、`operate_ok` の後は `beat` が要る）。
- この相手は6桁と proof を確かめない。この2つは決まった値で確かめる: secret が 0 の 32 バイト、握手のハッシュが 0 の 64 バイトのとき、6桁は `733744`、proof の base64url は `0VakP5XenEwFfU9AuxD9VAh3Sh4rJqjbsij7OkZiyW0`。0 の 32 バイトの公開鍵の指紋は `66:68:7a:ad:f8:62:bd:77`。（前の2つは、別の実装でも計算して確かめた値。実装の前に、Go の `internal/bridge/android/pairing.go` の関数を呼ぶ小さな試験でも同じ値になることを確かめる。）
- 送り直した回答の `sequence` と中身が1回目と同じであることは、`AnswerTracker` の試験（偽の接続。送った2通のバイト列を比べる）で保証する。Go の相手では確かめない（`peer.go` は回答の中身を見ない）。実通信での最後の結果（切れた後につなぎ直し、認証の後に送り直され、`decision ask` が選んだ選択肢で終わる）は S16 で見る。S16 は「bridge が同じ回答を2回受けて1回として扱った」ことまでは示さない（`decision ask` が1回終わるだけでは区別できない）。
- `go` が無いときは失敗にする（黙って飛ばさない）。`IKESU_SKIP_GO_INTEROP=1` のときだけ飛ばすが、その結果は最後の判定に使えない。

### 9.3 UI テスト（XCUITest）: 本物の中継と bridge を相手にする

**相手の立て方**

利用者がふだん使っている ikesu・判断待ち・中継・設定には触れない。全部を一時フォルダ `T` の下に作る。中継・隔離した ikesu サーバー・bridge・判断待ちの出し入れまでは、手元で通して確かめた（wrangler dev、`ikesu server`、`ikesu bridge android relay-setup / run / devices add`、`ikesu decision ask / list / answer`。中継が温まった状態で全体 1.2 秒。後片付けの後に残るものは無く、ふだんの判断待ちに混ざらなかった）。

```
apps/ios/e2e/run.sh
 1. 一時フォルダ T を短いパスに作る。PC ごとに HOME を分ける（T/a・T/b）
 2. 中継（本物）: apps/relay を wrangler dev --ip 127.0.0.1 --port <port> --env-file T/relay.env --persist-to T/relay-state。
    鍵は毎回作る。node は先に絶対パスで見つけ、中継には PATH だけを渡す（env -i の決まった PATH では node が見つからない）
 2b. S14 用の HTTP サーバーを 127.0.0.1 に立て、届いた要求を数える
 3. PC ごとに、環境を env -i で作り直して渡す:
      HOME=T/a  XDG_CONFIG_HOME=T/a/.config  SHELL  TERM  PATH  LANG
      IKESU_BIN_PATH=<ビルドした ikesu>  IKESU_PLUGIN_STATE_DIR=T/a/b  IKESU_PLUGIN_CONFIG_DIR=T/a/c
    T/a/.config/ikesu/config.toml に onboarding = false を書く
 4. ikesu（本物）: その環境で `ikesu server`。起きたかは `ikesu server ping`、止めるのは `ikesu server stop`
 5. bridge（本物）: `ikesu bridge android relay-setup --url ws://127.0.0.1:<port> --key <鍵>` の後 `ikesu bridge android run`
 6. 判断待ち（本物）: `ikesu decision ask --title … --option <id:ラベル:role> …`。一覧は `ikesu decision list --status pending`、
    PC 側からの回答は `ikesu decision answer <decision_id> <選択肢>`
 7. ペアリングの助け: apps/ios/e2e/testdata/pairhelper（Go、小さな道具）。走っている bridge の pair.sock に
    android.RemotePairSession でつなぎ、QR に入る文字列を出し、6桁を受け取って確定する
    （`ikesu bridge android pair` は QR を絵でしか出さないため。bridge の処理は本物のまま）
 8. 見張り: T/cmd に書かれた決まった名前の命令だけを実行して T/out に返す（下）。命令 reset は、
    PC「A」「B」（HOME・ikesu サーバー・bridge）を捨てて立て直す（中継はそのまま）
 9. 片付け: 自分が起こしたプロセスだけを番号で止め、T を消す
```

`run.sh` は相手を立てて見張るだけで、試験は流さない。iPhone 18 Pro、次に iPad Pro 13-inch (M5) の機種を順に流すのは `check.sh e1`（9.1節）。その中の `e1-iphone`・`e1-ipad` は、機種ごとに UI テストを3列に分け、列ごとに `run.sh` を呼ぶ（ポートは、列2を +10、列3を +20 ずらす）。どの列も、4台が全部起動して、初めの準備（ウィジェット・壁紙・検索の索引など）が静まってから試験を始める（上限は約5分。iPad は、一度軽くなった後にもう一度重くなるので、続けて静かになるまで待つ。待たないと、各列の最初の試験だけが時間の上限を超える）。端末は実行ごとに作って消し、作った物は `.build/e1-owned` に控える（強制終了された時は、`check.sh` と次の回が、控えから片付ける。名前で探して消さない）。

守ること（確かめた中で分かったこと）:

- **環境は `env -i` で作り直す**。渡すのは上の変数だけ。呼び出し元のシェルの `IKESU_*` を引き継ぐと、ふだんの ikesu につながるおそれがある。`env -i` を使うのは、ikesu サーバー・bridge・`ikesu decision`・`pairhelper`。中継（wrangler）は node が要るので、`run.sh` が node の絶対パスを先に解決し、PATH だけを渡して起こす（`IKESU_*` は渡さない。既存の `scripts/relay-e2e.sh` と同じ形）。`apps/relay/node_modules` が無いときは、`apps/relay` で `npm ci --no-audit --no-fund` を流して入れる（ロックファイルどおり。既存の `scripts/relay-e2e.sh` と同じ）。
- **一時フォルダのパスを短くする**。`pair.sock`（Unix ソケット）のパスが長いと、bridge が `bind: invalid argument` で起きない。`IKESU_PLUGIN_STATE_DIR` と `IKESU_PLUGIN_CONFIG_DIR` は短いパスで明示し、PC「A」「B」で別々にする。スクリプトは、ソケットのパスが長すぎるとき（100 バイトを超えるとき）に、理由の分かる文で始める前に失敗する。
- Go の道具（`pairhelper`・`screencheck`）は `go build -o T/bin/…` で一時フォルダに作る（リポジトリの直下に実行ファイルを残さない）。
- 選択肢の `role` は `approve`・`reject`・`other` だけ。判断待ちの ID は JSON の `decision_id`。
- `relay-setup` は `ws://127.0.0.1` と `ws://localhost` を受ける（`internal/bridge/android/devices.go:203`）。`relay-setup` の標準出力には `RELAY_KEY` がそのまま出るので、試験のログに残さない（捨てるか伏せる）。
- ポートが使われていたら失敗にする（ほかのプロセスを止めない）。
- UI テストからの外の操作（判断待ちを出す、bridge を止める、ファイルを読む）は、`T/cmd` に1行書くと `run.sh` 側の見張りが実行して `T/out` に結果を書く、という受け渡しで行う（UI テストのプロセスはシミュレータの中で動き、Mac のコマンドを直接は起こせないため）。

まだ確かめていないこと（E2E の最初の作業で確かめる）:

- この隔離した環境で、**bridge を通した** `screen_open` が本物の ikesu の画面を開けるか（bridge を通さずに読んだ隔離した ikesu の画面のバイト列は、確かめ済み）。
- PC を2つ（HOME を2つ、ikesu サーバーと bridge を2組）同時に立てられるか。
- S7 に使うメニューとダイアログの項目。

**段3で先に通す確認**（これが通るまで、画面のつなぎ込み（`ScreenSession` 以降）へ進まない）

隔離した本物の相手に、Go で書いたアプリ側の相手（`internal/bridge/android/relay_e2e_test.go` の試験用のアプリ側を手本にする）をつなぎ、次を確かめる Go の試験を置く（`apps/ios/e2e/testdata/screencheck`）。

1. `screen_open` に対して `screen_opened` が来る。
2. 続く `screen_data` に ikesu の画面が現れる（初めの `screen_data` が `screen_opened` より先に届くことがあるかも記録する。bridge は画面を開いてから `screen_opened` を送り、読み取りは別に動く。`screen.go:436-448, 535-544`、`hub.go:1289-1323`）。
3. `screen_input` でコマンドと Enter を送り、**打った文字には現れない、長い結果の文字列**が `screen_data` に現れる（短い数字は、制御列の中にも現れるので使わない。コマンドは `e2e/`）。
4. `screen_close` に対して `screen_closed` が来る。
5. PC「A」と「B」で、画面と判断待ちが混ざらない。
6. **認証の前の回答は断られる**: 握手だけ済ませた接続から `answer` を送ると、`sequence` 付きの `error`（`operate required`）が返り、判断待ちは PC 側で残っている（`RelayEndToEndTest.kt:55-63` と同じ）。

この試験は、環境変数（`IKESU_IOS_E2E_ENV`。`run.sh` が立てた相手の場所）が無いと動かない。ふだんの `go test ./...` では飛ばし、`check.sh g2` が環境を立てて流す。

**飛ばされたまま合格にしない**ため、`check.sh g2` は `go test -json` を1回流し、その結果に、決めた試験**全部**の成功があり、スキップと失敗が無いことを確かめる（時間の判定も同じ結果から行う）（値を記録するだけの試験も、観測の違いは記録にとどめ、観測そのものができなかったときだけ失敗にする。落ちてよい試験は作らない）。心拍の値の試験は、bridge が入力を受けたときに返事を送らない（`hub.go:1369-1372`）ので、**受けたかどうかを PC 側のファイル**（入力した `echo` の結果）で見る。同じ環境で、守りの試験に使う「本物の出力」の材料も採る（5.2節の試験。材料が既にリポジトリにあれば置き換えない。取り直すのは `check.sh g2 --refresh` のときだけ）。

**シナリオ**

共通の決まり:

- シナリオは1つずつ独立に始める。前のシナリオの状態に頼らない。それぞれが「初めの状態」を自分で作る。順は: (1) **PC 側を作り直す**（見張りの `reset`。PC「A」「B」の HOME・ikesu サーバー・bridge を捨てて立て直す。前の試験の判断待ち・登録・ファイルが残らない。中継はそのまま）。(2) 差し込み口のファイル（認証の結果など）を**アプリを起こす前に**書く。(3) アプリの保存領域を空にして起こす。(4) 登録する、判断待ちを出す。登録までを毎回やり直すと遅いので、「A に登録済み」「A・B に登録済み」は、貼り付けでの登録（S2 と同じ道）を試験の助けの関数で行う。
- 認証の結果は、差し込み口のファイルで試験が決める: `wait`（聞かれたまま待つ）・`approve`・`cancel`・`invalidated`。初めは `wait` にしておき、認証の前の画面を確かめてから `approve` に書き換える。
- 端末の中の文字は XCUITest から読めない。画面への出力は、PC 側のファイルで確かめる。ファイルは PC ごとの HOME の下に置く（A は `T/a/…`、B は `T/b/…`）。
- **押す物も見る物も、その時いちばん前の画面にある物だけ**。前の手順が出した画面（ビューア・設定・パネルのシート・選ぶ画面）は、次の画面の物を触る前に閉じる。出し入れする段のキー（CTRL・📎 など）は、段を開いてから押す（初めは閉じている）。
- **「無い」「消えた」を見る時は、先に、その物が本来出る画面が前に出ていて、隣にあるはずの物が見えているのを見る**（別の画面に隠れているだけで合格にしない）。
- **成功を見る時は、失敗した時には出ない物で見る**（例: ビューアが開いたことは、閉じるボタンではなく、出した画像・HTML の中の決まった文字で見る。閉じるボタンは「表示できません」の時にもある。一覧へ戻ったことは、詳細にもある「戻る」ではなく、一覧にだけある件数で見る）。手順ごとに「この手順が落ちる、アプリの間違い」を1つ書けること。
- **「見えている」は、押せること（`isHittable`）で見る**（測って確かめた: シートの後ろの物も `exists` は true で、`isHittable` が false）。**例外は3つ**: (1) **目印 `mark.screen.accepts` は、「画面にある」（`exists`）で待つ**（触れない目印なので、押せることでは見ない。測って確かめた: シートが前にあっても見つかり、付く・消えるを待てる。端末が前に戻ったことは、今までどおり `screen.menu` が押せることで見る）。(2) S7 の横向きの試験は、シートの後ろの `screen.terminal` の `frame`（高さ）を読む（寸法を測るだけ。押さない。後ろの文言が「無い」ことを、合格の条件に使わない。iPhone 18 Pro・Pro Max・iPad Pro 13 で、シートの後ろの `frame` が取れることを測った。本物の端末でも取れることを、UI テストの S6 が見る）。(3) **一時の知らせ `screen.toast` は、「画面にある」と文で待つ**（下の部品を押せるように、わざと触れない部品にしてある。下に端末があると `isHittable` は false になる。測って確かめた。前に出ていることは、前にあったシートが閉じたことと合わせて見る）。`.alert`（登録の確認・「外す」の確認）の中の文は、識別子では見つからないので、`alerts` から探す（ikesu のダイアログはシートなので、識別子で探す）。
- **スクロールする一覧の中の物（設定の `Form`・判断待ちの一覧・PC 名の一覧）は、見えるまで送ってから、押す・見る**（`UITests/Shared/` の1つの関数。**送り方は、一覧の中ほどから引き、止めてから離す**。`swipeUp()`・`swipeDown()` は使わない = 一覧がいちばん上にある時に、シートが閉じる。**「無い」を確かめる物には使わない**: 先に、残る行・件数・戻った画面を見てから、無いことを見る。`Form`・`List` は、画面の外の行を作らない: iPad の設定のシートは高さ 607pt で、下の行は、無いか、あっても押せない。測って確かめた）。
- **PC へ打つ前は、いつも、入力欄の案内が「送れるとき」の文になるのを待つ**（登録の後、認証が通って画面が開くまでは、Enter を押しても送られない）。登録を助ける関数は、設定を閉じて終わる。**ikesu のメニュー・ダイアログを閉じた・決めた後は、目印 `mark.screen.accepts`（`ScreenSession` の共通の判定が通っている間だけ付く）が出るのを待ってから、次を打つ**（シートが消えても、PC の合図が来るまでは、入力が黙って止まる。**順は「目印がある → 入力欄の案内が、送れるときの文 → 記録の数」**（bridge は、開いた記録を書いてから `screen_opened` を送るので、案内を待った後なら、開き直しは必ず記録されている）。**その前後で、bridge の記録の「画面を開きました」の行の数（見張りの `screen-opens`。`internal/bridge/android/hub.go:1322` が、開くたびに1行出す）が増えていないことも見る** = Esc や決定が届かないまま、3秒の開き直しで通るのを見分ける。知らせの文が無いことでは見ない。使うのは S7 だけ: 手順の表 105 行を見て、ほかのシナリオには、PC のメニュー・ダイアログの後に打つ所が無かった）。**向きは、`E2ECase` の `setUp` で縦に戻す**。
- この決まりを S1〜S19 の全部の手順に当てはめた、1手順1行の表（前に出ている画面・押す物と見る物の識別子・見える条件・その行が落ちる間違い）は、`UITests/E2E` の各試験が持つ。
- iPhone と iPad は順に流し、1つの機種の中では UI テストを2台に分けて同時に流す（9章の「流す場所」）。ポート・一時フォルダ・結果のファイルは端末ごとに別にし、アプリの保存する場所はシミュレータごとに分かれる。
- 「端末」の列のとおりに流す。全部で1台あたり10分以内を目安にする（目安で、合否ではない。合否と止める条件は 9章「試験の時間」）。

| # | シナリオ | 初めの状態 | 操作 | 確かめる結果 | 端末 |
|---|---|---|---|---|---|
| S1 | QR でのペアリング | 未登録。A の bridge が走っている | PC の一覧 →「PC を追加」→ QR で追加（差し込み口が pairhelper の文字列を渡す）→ 名前と指紋の確認 → 6桁が出る（**端末のボタンは「やめる」だけ**）→ その6桁を pairhelper へ渡す（**端末では何も押さない**） | 「A を登録しました」が出てシートが閉じ、PC の一覧を開くと「A」がある。`ikesu bridge android devices` に端末が出る。画面に出た指紋が、bridge の出した指紋と同じ | iPhone・iPad |
| S2 | 貼り付けでの登録 | A に登録済み | PC の一覧 →「PC を追加」→「接続情報を貼って追加」→ 鍵の1行を読む（JSON として読み、`v` が 1、`kind` が `ikesu-device`）→ B の `devices add` に渡す → 返った1行を貼る → 指紋を確認 | 一覧に「A」と「B」。両方つながる。**アプリに出ているこの端末の鍵の指紋が、B の `devices` が出す指紋と同じ**。（`devices add` は、bridge が `devices.json` を1秒ごとに見て中継へ伝える（`runtime.go:145-168`）。伝わる前につなぐと 403 = 取り消しになり、つなぎ直さない。貼り付けと指紋の確認の操作で1秒を超えるので、ふつうは起きない） | iPhone・iPad |
| S3 | 鍵がかかった一覧と解除 | A に登録済み。判断待ち2件（本文に、それぞれ違う決まった文字）。認証は `wait` | 起こす → ベル → 一覧 → **1件目の行を押す**。次に認証を `approve` にし、**その場で待つ**（詳細は開いたまま。一覧へ戻らない） | 認証の前: 行を押すと、場所・見出し・説明・「顔・指紋で開く」だけが出て、1件目の本文の決まった文字も選択肢も回答のボタンも無い。認証の後: **同じ詳細に**、1件目の本文の決まった文字と選択肢が出る（Android も、同じ画面を描き直す） | iPhone・iPad |
| S4 | 一覧 → 中身 → 回答 | A に登録済み。判断待ち1件。認証は `approve` | 開く → 選択肢を選ぶ → 回答する | `ikesu decision ask` がその選択肢で終わる。「回答しました」が出て、一覧から消え、パネルが閉じる（**知らせは、パネルが閉じたのを見た後にも、まだ見えている**。回答の前に 1 と出ていたベルの件数が消える） | iPhone・iPad |
| S5 | 複数選択・コメント・同じ組の選択肢・あとで | A に登録済み。複数選択とコメント可の1件、`group` 付きの2件、ふつうの1件。認証は `approve` | 1件目: 2つ選んでコメントを書いて回答。2件目: 行の中のボタンで選択肢を開き、3時間を選んで回答。3件目: 「あとで」。**4件目（`group` 付き）: 選択肢を開かずに、行を押して回答** | 1件目の出力に、選んだ2つ（画面の順）とコメント。2件目は `space_3h`。**4件目は、最初の選択肢（既定）**。3件目は PC 側で残っていて、**アプリは一覧へ戻り、3件目の行が一覧に残っている** | iPhone・iPad |
| S6 | 画面を開いて打つ | A に登録済み。認証は `approve` | 入力欄に `echo on`・`e >> ~/s6`・`.txt` を1つずつ打って、それぞれ Enter（どれも、文字だけが送られる。**3回の文字がつながって、初めて1行になる**。途中の Enter が改行を送っていれば、`s6` という別のファイルができて残る）→ 空の入力欄でもう1回 Enter（Enter が送られる）。続けて `echo tw` と `o >> ~/s6.txt` を同じように送って `two`。**次に、`echo "--'" >> ~/s6.txt` を打つ。画面のキーボードのキーを1つずつ押すのは、最初の `"`・`-`・`-`・`'` の4つ**（この4つには `typeText` を使わない。残り = `echo ` と、閉じる `"` から後ろは `typeText`。6.3節。`'` を押すと iOS が文字の面に戻すので、`'` が最後に来る文にしてある）。次に `touch ~/s6.started; sleep 30; echo late >> ~/s6.txt` を動かし、**`s6.started` ができたのを確かめてから**、追加のキーの段を開き（CTRL も出し入れする段にある）、CTRL → `c`、続けて `echo after >> ~/s6.txt`。最後に、入力欄を空にして 🎤 を押し、**録音中になるのを待ってから**もう一度押して止め、**🎤 が待機に戻るのを待つ**（差し込み口が `echo voi` を返す。**成功した文字は、入力欄ではなく PC の画面へ直接打たれる**。`ScreenActivity.kt:1063-1078`）。`s6.txt` に `voice` の行がまだ無いことを確かめてから、入力欄に `ce >> ~/s6.txt` と打って Enter、空の入力欄で Enter を1回。**別の試験**: PC で `cat > ~/esc.txt` を始め、キーボードを閉じて、ESC の下の端の近くから上へはじいて離す | A の `s6.txt` が `one`・`two`・`--'` の3行になる（文字と一緒に改行を送る作りでは、`echo on` が先に実行されて、`one` の行ができない。iOS の変換を止めていなければ、3行目が `--'` にならない）。空の Enter を送るまではファイルができず、`s6` もできない。Ctrl+C の後、**期限（5秒）のうちに** `after` の行が足され、`late` の行は無い（Ctrl+C が届かなければ、`after` は 30秒たつまで足されない）。文字だけを送った `echo leak >> ~/s6.txt` を Ctrl+C で捨てると、次の命令（`kept` の行）が終わっても `leak` の行は無い。🎤 の後、入力欄は空のままで、Enter の前には `voice` の行が無く、続きを打って Enter を送った後に `voice` の行が足される（音声の文字と、後から打った文字がつながって、初めて `echo voice >> ~/s6.txt` になる）（打てなかったときに入力欄へ戻ることは、音声のモデルの単体試験が持つ）。別の試験では、`esc.txt` に `exit` の行がちょうど1つ入り、窓の大きさが変わらない（iPad では、窓の下の縁の動きに取られていないこと） | iPhone・iPad |
| S7 | ikesu のメニューとダイアログ | A に登録済み。認証は `approve`。ペインは1つで、名前が付いていない。端末の中央に、リンクやパスの文字が無い（メニューの行は、リンクの有無・ペインの名前・分割で変わる） | **端末の中央を長押し →「右クリック」**で、ペインのメニュー（アプリではシート）を開く → 「Rename pane」を選ぶ → 入力のあるダイアログ（欄は空）に、別の名前を入れて、**欄に書いている途中のまま、シートを下へ払う**（取り消し。落ちないことも見る）。別の回で、同じ道でダイアログを出し、**欄が空のまま**なのを見て、名前を入れて決定（先に取り消す: PC は、今のペインの名前を欄の初めの値として送るので、決定の後では欄が空にならない。`internal/tui/menus.go:96`）。**別の回で、メニューを開き、区切りの行を押してから、選ばずに閉じ（シートを下げる）、続けて `echo closed >> ~/s7.txt` を打つ**。広い iPad だけ: タブの行（端末の1行目・左から6文字目）で同じように開き、無効な行を押す（**隔離した本物の ikesu で測って決めた**: 長押し →「右クリック」で、ペインのメニュー 17 行が合図で来る。区切りは3番目の行。≡（F12）ではスペースの一覧の合図だけが来て、このメニューは来ない。無効な行は、ペインのメニューには無く、タブのメニューの4〜6番目。iPhone の幅では、無効な行のあるメニューが見つからなかった）。**iPhone だけ、別の試験（横向き）**: 横向きにして、追加のキーの段（1段）を開き、**入力欄を押してキーボードも出し、上の帯・取っ手・キー・「キーボードを閉じる」が全部押せること、記号の組へ替えて戻せることを見てから、キーボードを閉じ**、同じ道でダイアログを出し、欄を押して（**画面のキーボードが出るのを待つ**）、名前を入れて決定 | 決定の後、PC 側のペインの一覧に、付けた名前が出る。取り消しでは変わらない（別の名前が出ない）。**区切りの行と無効な行は選べない**（押しても、シートが出たままで、PC 側が変わらない。**無効な行を画面で見るのは iPad だけ**。iPhone は `NativeUiModel` の単体試験が持つ）。**選ばずに閉じた後、PC 側のメニューも閉じていて、`s7.txt` に `closed` の行ができる**（Esc が届いていなければ、PC のメニューが打った文字を捨てる。測って確かめた: 閉じずに打った行はできず、Esc の後の行はできる）。ダイアログのボタンが、PC の付けた名前（`rename`・`cancel`）で出ている。**横向きの試験**: 欄を押してキーボードが出ても、シートの後ろの端末の高さが変わらず、決定の後、PC 側のペインの一覧に、付けた名前が出る | iPhone・iPad（横向きの1本は iPhone だけ） |
| S8 | 裏へ回ったときのロックと解除 | A に登録済み。判断待ち1件の本文（決まった文字）を開き、画面も開いていて、入力欄に文字がある（iPhone では、入力欄に打ってからパネルを開く）。認証は `approve` | 認証を `wait` に変える → ホームへ出る → 裏にいる間に判断待ちを1件足す → アプリへ戻る → **（パネルは開いたまま）同じ行を押す** → 見てから `approve` → **その場で待つ**（詳細は開いたまま） → パネルを閉じる → **入力欄に、裏へ回る前に打った文字が残っていることを見る** → 試験が入力欄を空にする → `echo back >> ~/s8.txt` | 戻った直後（認証の前）: **パネルは開いていて、詳細は閉じ、一覧は見出しだけ**（Android と同じ。裏へ回ってもパネルは閉じない。`MainActivity.kt:161-166`）。行を押しても、見出しと「顔・指紋で開く」だけで、本文の決まった文字が無い。件数が2。認証の後: **同じ詳細に**本文の決まった文字が出る。パネルを閉じると、画面が開き直されていて（iPad の広い幅では、パネルを閉じる前から）、**入力欄には、裏へ回る前に打った文字が残っている**（Android と同じ。利用者自身が打った文字で、PC の中身ではない。PC へは送られていない = その文字の行は PC のファイルに無い）。試験が空にした後、`echo back >> ~/s8.txt` が届く。端末の作り直しと各モデルの状態が捨てられたことは `AppTests` と `IkesuFeatures` の試験で、切り替え画面の画像は実機で確かめる | iPhone・iPad |
| S9 | 認証をやめる・鍵が無効 | A に登録済み。判断待ち1件。認証は `cancel` | 起こす（**起こす前に、差し込み口の認証の記録の数を覚える**）→ 「顔・指紋で開く」を押す（`cancel`）→ `invalidated` に変えてもう1回押す | 起こした後: 記録が、起こす前よりちょうど1行多い（起動の自動の認証は1回。設計 7.6「自動の認証」の (b) から書いた値で、UI テストの S9 で確かめた。数が違ったら、期待値を合わせずに、アプリの側を調べる）。やめた後: 鍵がかかったまま、案内は出ず、自動でもう一度は聞かれない。無効の後:「鍵を作り直しました。各 PC に登録し直してください」が出て、鍵の1行が変わる（作り直しが失敗したときの「鍵を作れませんでした。もう一度」と再試行は、偽の鍵を使う `AppModel` の試験が持つ） | iPhone |
| S10 | 切断と復帰 | A に登録済み。本文と画面が出ている。認証は `approve` | bridge A を止める → **（iPhone では、本文が閲覧のみなのを見た後、パネルを閉じる）** → 入力欄に `echo x >> ~/s10.txt` と Enter を2回 → bridge を起こす。次に中継を止めて起こす | 止めた直後: 切れたことの帯、本文は閲覧のみ、回答のボタンが押せない。切れている間に Enter を押すと、「回線が切れています。再接続後に送り直してください」が出て、**打った文字は入力欄に残る**（送られない）。起こした後: 自動でつながり、**自動の認証が通って**（試験は「顔・指紋で操作再開」を押さない。差し込み口の認証の記録が1行増えるのを待つ）元に戻る。`s10.txt` はできない（切れている間の入力は送られず、つながった後も、利用者が Enter を押すまで送られない。**試験は、送れる案内になるのを待ち、打った文字が入力欄に残っているのを見てから、空にして、空の Enter を1回送り、続けて `echo done > ~/s10.done` を打って、PC 側に `s10.done` ができてから `s10.txt` が無いのを見る** = 文字だけが先に送られていれば、空の Enter で実行されて、`s10.done` より前にファイルができる） | iPhone・iPad |
| S11 | PC の切り替え | A・B に登録済み。A に判断待ち1件、B に2件。認証は `approve` | A の画面で `echo a >> ~/s11.txt` → 上の帯の PC 名 → 「B」→ **B に鍵がかかっていれば「顔・指紋で開く」を押し**（B は後から登録したので、A の署名に入っていないことがある。B を選んだだけでは自動の認証は出ない）、**B の画面が開いたこと**（入力欄の案内が、送れるときの文になる）を確かめてから → `echo b >> ~/s11.txt` | `T/a/s11.txt` は `a` だけ、`T/b/s11.txt` は `b` だけ。ベルの件数は3。切り替えた直後（B の応答が来る前）に A の画面と履歴が残っていないことは、`ScreenSession` の試験（偽の端末で、選び替えの順を見る）で確かめる | iPhone・iPad |
| S11（長押し） | PC 名の小さな一覧 | 初めの状態は S11 と同じ（A・B に登録済み。A に判断待ち1件、B に2件。認証は `approve`） | 帯の PC 名を長押し → その場に一覧（下の一覧は出ない）→ 外を押すと閉じる → 長押し → A を押すと閉じるだけ → 長押し → B を押すと B に替わる → 短く押すと、下から一覧（B に印） | 開く・閉じる・替える・確かめへ行く（モデル）、行は 44pt 以上・今の PC にチェック（部品）、外付けキーを止める（KeyGate） | 単体（`MachinePopupTests`・`MachinePopupPartTests`・`KeyGateTests`）、S11（`testS11LongPressPopupSwitchesMachine`） |
| S11（確かめ） | 打ちかけの文字があるとき、小さな一覧の確かめ | 初めの状態は S11 と同じ | 入力欄に文字を打つ → 長押し → B を押す → 下の一覧が B の確かめから開く → 「やめる」で A のまま、文字が残る → 一覧を閉じて送る → 文字は A に届き、B には届かない | 通し（iPhone・iPad）。確かめが出るかは、部品の試験（NativeSheetTests・12台の窓の中）で見る |
| S11（パネル・iPad） | 横に並ぶ判断のパネルの上の小さな一覧 | iPad の広い幅で、判断のパネルを出す（ベル） | パネルが出ている間に長押し → 小さな一覧（B の行）が出る → パネルの行を押す → 小さな一覧だけが閉じ、パネルは変わらない（押した行の詳細は開かない） | 通し（iPad のみ。iPhone は、パネルが下のシートになるので飛ばす）。受ける面は部品の試験（ScreenPopupCloseTests）で見る |
| S12 | 大きさ | A に登録済み。画面が開いている。コメントを書ける判断待ち1件。認証は `approve` | (1) パネルを閉じたまま、縦で、**`stty size` を1秒ごとに `~/s12.now` へ書き続ける1行を動かし、キーボードを閉じる**（6.3節のボタン。くり返し打たない）。その値を a とする。横にして、**値が変わるのを期限つきで待ち**、b とする。(2) 広い iPad だけ: 横のままパネルを開き、値が変わるのを待って c とする。(3) パネルを開いて（iPhone ではシート）コメントの欄に `abc` を入れ、向きを変える。決まった時間は待たない。**(4) 広い iPad だけ: 端末の入力欄に `ab` を入れ（送らない）、コメントの欄を押して、外付けキーで `z` を打つ。続けて、端末を短く押して、**外付けの Ctrl+C で (1) のループを止めてから**、外付けキーで `touch ~/s12` と改行を打つ**（大きさの記録は、その前に見終えておく）（欄へ移る前に、外付けキーを使わない） | `stty size` はペインの中の大きさで、アプリが送る外側の大きさとは違う（`screen.go:419-422`、`internal/model/geometry.go:59-74, 111-125`）。**ここで確かめるのは「ペインの大きさが実際に変わったこと」だけ**: a と b の値が違い、列は横のほうが大きい。広い iPad では c の列が b より小さい（iPhone では c を作らない・見ない）。iPad の広い幅では端末とパネルが同時に見える。パネルのコメントの欄に入れた文字が、向きを変えた後も残る。**(4) コメントから `z` を1つ除くと `abc` に戻り、入力欄は `ab` のまま。端末を押した後は、PC 側にファイル `s12` ができ、コメントは変わらない**（外付けキーの行き先が、欄 → 端末と移る）。**アプリが送った列・行の数そのもの**（丸め、200ミリ秒の待ち、最後の1つだけ送る）は、UI テストからは見えないので、`ScreenSession` と端末の包みの試験で確かめる | iPhone・iPad（操作が違う） |
| S13 | ファイルを送る・メディアを開く | A に登録済み。本文に画像のパス（A の HOME の下の PNG）を書いた判断待ち1件（bridge は題名・本文・選択肢からメディアを探す。`--attach` では `media_items` にならない。`registry.go:309-354, 385-390`）。A の HOME に HTML のファイル | 判断待ちを開く → 画像の行を押す → **ビューアを閉じ、パネルを閉じる**（iPhone では、パネルがシートの間は端末を触れない）。画面で HTML のパスを、**画面いっぱいにくり返し出す**（端末の中の文字は読めないので、どの行もパスにして、端末の真ん中を長押しする）→ 長押し → アプリ内で開く → **HTML の中の決まった文字を読む** → **HTML のビューアを閉じ、追加のキーの段を開く**（📎 は出し入れする段にあり、初めは閉じている）。ファイルを送る（📎 →「ファイル（ファイラー）」→ シミュレータの「ファイル」に置いた1つ）。**最後に、写真を1枚選んで送る**（📎 →「写真（カメラロール）」→ 写真を選ぶ画面の1枚目。1つ限定なので、押した時に選び終わる） | 本文に画像の行がある（`media_items`）。**画像が出る**（閉じるボタンではなく、画像を出している部品で見る。iPhone ではパネルのシートの上に出て、閉じるとパネルと詳細が残っている）。**HTML の中の決まった文字が読める**。保存先の帯（「A に保存しました」とパス）が出て、その場所に同じ中身のファイルがある。写真を送った後、PC 側に2つ目のファイルができ、大きさが 0 でない（**書類を選ぶ画面・写真を選ぶ画面・HTML の中の文字は、 XCUITest で測って、扱えた**） | iPhone・iPad |
| S14 | HTML が外へ通信しない | A に登録済み。`run.sh` が立てた HTTP サーバー。通信のしかたごとの HTML を A の HOME に置く | 全部のしかたを順に試す HTML を1つ、S13 と同じ道で開く（移動とフォームの送信は最後に試す） | 画面に見える印が、最後のしかたまで進んだことを示す文字になる（アクセシビリティから読む）。開く前から数えて、印が出てから 2秒たつまで、サーバーに届いた要求が 0 件。しかたごとの確かめと対照は `AppTests`（7.2節） | iPhone |
| S15 | 設定 | A・B に登録済み。認証は `approve`。**A に、決まった文字の本文を持つ判断待ちを1件出し、アプリでその本文が見えるのを確かめておく** | (1) PC の一覧で「B」の行を左へはじいて「外す」を押す → 確認が出る →「やめる」（何も変わらないことを見る）→ もう一度はじいて「外す」→ **一覧を開き直して見る**（開いたまま残る事は、`testS15ListSwipeRemoveKeepsTheListOpen`）。(2) **ベルを押してパネルを開き、A の判断待ちの見出しが一覧に見えているのを確かめてから**、PC の B で、別の決まった見出しの判断待ちを出し、B の側で作られたこと（`ikesu decision list`）を確かめ、**開いた一覧に、A が残り、B の見出しが期限まで現れないのを見る**（設定を開くとパネルは閉じるので、一覧を閉じたままでは「現れない」を見られない）。(3) **パネルを閉じ、設定を開き直して**、「鍵を作り直す」→ 確認の「やめる」（鍵の1行が変わらないことを見る）→ もう一度押して「作り直す」 | (1)(2) 確認の題が「B を外しますか？」。「やめる」では「B」が残る。「外す」で「B」が一覧から消え、開き直しても、設定の「登録した PC の指紋」にも出ない。B に出した判断待ちの見出しが、期限まで待ってもアプリに現れない（A の判断待ちは残っている）。(3) 鍵の1行（「PC を追加」→「接続情報で追加」）が変わり、**A の判断待ちは見出しだけになり、先に見えていた本文の文字が画面から消える**。（接続を実際に閉じたことは、bridge の側に記録が無く実通信では見えないので、偽の接続を使う単体試験で確かめる。）**見る順**（鍵を作り直した時の片付け = E23 と、後から断られた時の片付け = E12 を、分けて見る）: **鍵を作り直す前に、認証の差し込み口を `wait` に替える** → 鍵を作り直す → 設定を閉じる → PC の画面のまま、**つなぎ直した後、自動では認証が出ない**（差し込み口の認証の記録が増えない）ことを見る → ベルを押してパネルを開く（パネルを開くと認証を始める決まりなので、**ここで1回だけ**署名が求められ、`wait` で止まる = まだ bridge に何も送っていない）→ **止まっている間に、同じ A の判断待ちの詳細を開き、鍵の表示（見出しと「顔・指紋で開く」）だけで、先に見えていた本文の文字が無いことを見る**（ここで本文が残っていれば、E23 の片付けの不具合）→ 差し込み口を `approve` に進める（署名が送られ、bridge に断られる = `operate rejected`）→ **設定を閉じた後の「増えない」は、つなぎ直した印（鍵がかかった文とボタン）が出るのを待ってから数える** → **帯の文が「この PC に登録された鍵と合いません」を含むものに置き換わるのを待つ**（鍵を作り直した時の帯「鍵を作り直しました。各 PC に登録し直してください」にも「登録し直してください」が入っているので、その言葉では待たない）→ **断られた PC の詳細は閉じて一覧に戻るので（E12 の ②）、一覧の A の行を見て、開き直す** → 鍵の表示のまま（本文が無い）→ **PC の A に新しい判断待ちを1件作り、一覧に戻って、その見出しが届くのを待つ**（断られた後の新しい接続の握手が済んだ印）→ そこまで記録が増えていない。断られた時に、「この PC に登録された鍵と合いません。PC に登録し直してください」が出て、その後は自動で出ない・つなぎ直しをくり返して署名し続けない | iPhone |
| S16 | 回答を送った後に切れる | A に登録済み。判断待ち1件。認証は `approve` | bridge A を一時停止 → 回答する（送信中の表示）→ 中継を止める → bridge を再開 → 中継を起こす | 中継を止めた時に「接続が切れました。つながって認証すると、回答を送り直します」が出る。アプリが自動でつなぎ直し、認証の後に送り直す。`ikesu decision ask` は選んだ選択肢で1回だけ終わる。アプリに「回答しました」の一時の知らせが出る（3秒で消えるので、出たことを期限つきで待って見る）。**「同じ `sequence`・同じ中身で2回送った」ことそのものは、ここではなく `AnswerTracker` の試験（偽の接続）で確かめる**（9.1節）。一時停止で、この順を作れる（確かめた）。**作れなくなったら、この試験は未達とする（必須の一覧から外さない・別の確かめに替えて合格にしない）** | iPhone |
| S17a | ほかで回答済み（送る前） | A に登録済み。判断待ち2件。1件目の本文を開いている（まだ押していない） | PC 側で `ikesu decision answer` で1件目に答える | 開いていた本文が消えて一覧に戻り、件数が1になる。落ちない | iPhone・iPad |
| S17b | ほかで回答済み（送ったのと競う） | A に登録済み。判断待ち1件 | bridge A を一時停止 → アプリで回答する → PC 側で `ikesu decision answer`（ikesu に直接届く）→ bridge を再開 | bridge の返事は2通りあり得る: `answered_elsewhere` の結果、または、対象がもう無いので `sequence` 付きの `error`（`registry.go:780-785`、`hub.go:1571-1575`）。**どちらでも**、アプリに一時の知らせが出て（`answered_elsewhere` なら「ほかの窓口で回答されました」、`error` なら PC の文か「回答できませんでした」。**試験は、この2つのどちらかが出たことを見る**）、送信待ちが残らず（**先に「送信中」を見ておき**、詳細が閉じて一覧に戻り、件数が 0 になる）、`decision ask` の結果は PC 側の回答である。一時停止で、この順を作れる（確かめた。作れなくなったら未達とし、必須の一覧から外さない）。2通りの返事それぞれの扱いは `AnswerTracker` の試験でも確かめる | iPhone |
| S18 | 不正な接続情報 | 未登録 | 貼り付けに、壊れた JSON・`http://`・`kind` が違うもの・loopback でない `ws://`・鍵の長さが違うもの・パスの付いた中継の URL（**この順**。同じ理由の文になる条件を続けない = 前の文が残っているだけで通らないようにする）。QR に、期限切れ・`tag` が大文字・`room` が31バイトのもの | どれも断られ、**条件ごとの理由の文**（6.7節「QR・接続情報を断った理由」の表。例: 期限切れは「この QR は期限が切れています。PC でもう一度出してください」）が出る。一覧は増えない。中継に要求が届かない | iPhone |
| S19 | 登録を取り消された端末 | A に登録済み。本文と画面が出ている。認証は `approve` | PC 側で `ikesu bridge android revoke <端末>` | **合格の条件は3つ**（**見る順**: まずパネルの中で、本文・「回答する」・その行が消えたのを見る → iPhone ではパネルを閉じる（パネルのシートが PC の画面を覆っている）→ PC の画面で、文と入力欄を見る）: 「この端末は PC の登録から外されています」が出る。操作できない（**入力欄と送信が、画面にあって無効**。隠さずに無効にするので、「無い」では合格にしない。判断待ちの行が一覧に無く、「回答する」が画面に無い。**PC 側にファイルができないことは見ない**: 中継も取り消した端末を断るので（`apps/relay/src/room.js:48-49, 253-256`）、アプリが送ろうとしたかどうかが分からない。送ろうとしないことは、偽の接続を使う単体試験が持つ）。本文が残っていない（先に見えていた本文の決まった文字が、画面のどこにも無い）。どの道（1008 `device revoked`・1000 の後の 403・理由の読めない 1008 の後の 403）で取り消しと分かったかは、ここでは見分けない（どの道でも画面の結果が同じ）。道ごとの扱いは、P1（本物の中継の応答）と、偽の接続・偽の時計を使う `ConnectionManager` の試験（つなぎ直しの待ちが残らないことを含む）が持つ | iPhone・iPad |

**全部が実行されたことの確かめ**

- 本物の相手が要る試験（S1〜S19）は、別の UI テストのターゲット（`IkesuE2ETests`）に置く。**流す試験は、どの名前でも、端末ごとの必須の一覧から1つずつ選ぶ**（ターゲット全体を選ぶ・外す指定は使わない）。ふだんの確認（`a1`）の一覧には、このターゲットの試験を書かない。
- 相手の場所は環境変数で渡す。`xcodebuild` を起こす**コマンドの前に** `TEST_RUNNER_IKESU_E2E_DIR=<T>` を環境変数として置くと（`xcodebuild` の引数にするとビルド設定になってしまう）、試験のプロセスには接頭辞が外れた `IKESU_E2E_DIR` で届く（手元の `xcodebuild` の説明 559-565・923-930 行で確かめた）。渡し方は `check.sh e1-iphone`・`e1-ipad` の共通の関数の中にだけ書く。E2E の試験は、`IKESU_E2E_DIR` が無ければ**失敗**にする（スキップにしない）。アプリへは `IKESU_HOOK_DIR` で渡す。
- 流す試験は、端末ごとの必須の一覧から選ぶ（一覧の1行が、流す指定の1つになる）。
- 流した後、`scripts/check-xcresult.py` が結果（`xcrun xcresulttool get test-results tests`）を読み、端末ごとに、決めた一覧（`UITests/required-e1-iphone.txt`・`required-e1-ipad.txt`。上の表の「端末」の列と同じ。S7 の横向きの1本は、`required-e1-iphone.txt` にだけ入れる）の試験が全部実行され、失敗 0・スキップ 0 であることを確かめる。1つでも欠けたら失敗にする。**一覧が空（試験の行が 0）なら失敗にする**（何も流さずに合格にしない）。

### 9.4 試験用の差し込み口

シミュレータでできないことだけを差し替える。

| 差し込み口 | 差し替える境界 | 理由 |
|---|---|---|
| QR の読み取り結果と、読み取りの準備の結果（使える・この端末では読み取れない・許可されていない。`qr-readiness` のファイル。無ければ「使える」。**「待つ」と書くと、別の値に替わるまで準備が終わらない** = 準備を待っている間に設定を閉じられないことを、UI テストが見る）を、ファイルから渡す | `QRScanning` | シミュレータにカメラが無い |
| 操作用の鍵を、生体認証の条件が無い Secure Enclave の鍵にし、認証の結果（待つ・許可・やめる・鍵が無効）をファイルから決める | `OperateKeyProviding` / `OperateSigning` | シミュレータは生体認証つきの鍵を作れない（1章） |
| `ws://` の中継を、相手が `127.0.0.1`・`localhost`・`::1` のときだけ許す | `RelayURLPolicy(allowInsecureLoopback: true)` を渡す | 手元の中継は TLS を持たない |
| 文字起こしの OS の部品を、ファイルで動かす。ファイルと決まりは下の表 | `AnalyzerPlatform` と `RecognitionSteps`（**`SpeechAnalyzerAdapter` と `TranscriptionRun` は本物を通る** = 終わりの判定と片付けを、UI テストが通る） | シミュレータは端末内の認識に対応しない（1章） |
| 通知の本物と予約の境界（`ReminderScheduling`） | `LocalNotifications`（`UNUserNotificationCenter`） | 試験では本物の通知センターを呼ばない（許可を聞く画面が出る）。`FakeReminders`（IkesuKit）と `HeldReminders`（AppTests）に替える |

文字起こしのファイル（`<IKESU_HOOK_DIR>` の中）:

| ファイル | 中身と効き目 | 無い時 |
|---|---|---|
| `speech` | 文字。入力が閉じた後、確定の1区間として知らせる | `speech.segments` も無ければ、失敗を投げる（空の文字にしない） |
| `speech.segments` | 1行が1区間。入力が閉じた後、行の順に知らせる。`speech` より優先 | `speech` を使う |
| `speech.partials` | 1行が1つの途中の文字。認識を始めた時に、行の順に知らせる | 途中の文字なし |
| `speech.model` | `missing`・`installed`・`fail`。取得は、`installed` に替わるまで待つ。`fail` なら直ちに投げる | 取得してある |
| `speech.mic` | `denied` なら、マイクを断る | 許可 |
| `speech.interrupt` | 録音中にファイルができたら、消してから、中断を知らせる | 何もしない |
| `speech.silent` | 何でも。音を1つも渡さない（「録音できませんでした」になる） | 無音の1つ分を1回渡す |

**置き場所**

- 全部を `App/TestHooks/` に置く。本物の実装を選ぶ `App/Composition/` のファイルだけが、差し込み口を参照する。
- どのファイルも、全体を `#if IKESU_TEST_HOOKS && targetEnvironment(simulator)` で囲む。
- `IKESU_TEST_HOOKS` は `UITest` 構成のビルド設定（`SWIFT_ACTIVE_COMPILATION_CONDITIONS`）だけで定義する。`Debug` と `Release` では定義しない。
- 差し込み口は、UI テストが渡す起動時の環境変数（`IKESU_HOOK_DIR` = 受け渡しのフォルダ）があるときだけ働く。
- `ws://` の例外（`NSAllowsLocalNetworking`）は `UITest` 構成の Info.plist にだけ書く。

**保存する場所を分ける**

- `UITest` 構成の Bundle ID は `$(IKESU_BUNDLE_ID).uitest` にする（別のアプリになる）。Keychain の項目・PC の一覧・メディアの置き場・設定は、アプリごとに分かれるので、試験用の鍵（生体認証の条件が無い）と手元の中継への登録が、ふつうの構成のアプリから見えない。Keychain のサービス名も `UITest` 構成では別の名前にする。
- 試験用の鍵は Keychain に置き、アプリを起こし直しても同じ鍵が戻る（S8 などで要る）。起動時に `IKESU_HOOK_RESET=1` があれば、Keychain の項目・PC の一覧（読めなかった一覧の写しを含む）・置き場・設定（`UserDefaults`。端末の文字の大きさ）を全部消してから始める（シナリオの初めの状態を作るため）。
- ふつうの構成のアプリが、`UITest` 構成で置いた Keychain の項目を読めないことを確かめる（`check.sh e1-final` の中）: (1) `UITest` 構成の `AppTests` が、Keychain の本物のアダプターで、**両方の構成で同じ決まったサービス名・同じ鍵の名前**の印を書き、書いた直後に読めることを確かめる。(2) 同じシミュレータで、`Debug` 構成の `AppTests` が、同じサービス名・同じ鍵の名前を読み、**「項目が無い」という結果**（`errSecItemNotFound`）であることを確かめる（ほかのエラーは「無い」に数えず、失敗にする。サービス名の違いではなく、アプリの違いで分かれていることの証明）。**同じ構成が2回流れても通ってしまわないように**、1回目の結果に「書く」試験の名前が、2回目の結果に「読めない」試験の名前があること（**1回目用・2回目用に、1行ずつの別の一覧**を使う。条件つきコンパイルで、それぞれの構成には片方の試験しか無い）、2回の試験の中で読んだアプリの Bundle ID が違うこと（1回目は `.uitest` で終わり、2回目は終わらない）を、結果から確かめる。署名なしのシミュレータ向けのビルドで Keychain がアプリごとに分かれるかは未確認で、読めてしまったら止めて親に報告する。

**配布ビルドに入らないことの保証**

1. **実機向けにはコンパイルできない**: `TestHooks` の先頭に `#if IKESU_TEST_HOOKS && !targetEnvironment(simulator)` → `#error("IKESU_TEST_HOOKS_DEVICE_BUILD: 試験用の差し込み口は実機向けにビルドできません")`。
2. **目印の文字列**: `TestHooks` の中に、実行時に必ず使う決まった文字列（`IKESU_TEST_HOOKS_PRESENT_7f3a9c`。起動時に記録へ出す）を1つ置く。この文字列は、差し込み口が入った実行ファイルには必ず残る。
3. **`scripts/check-release.sh`** が次を確かめる。
   - ソース: 調べるのは配布するターゲットのソース（`App/` のうち `TestHooks/` 以外と、`IkesuKit/Sources/`）だけ。試験（`AppTests`・`UITests`・`IkesuKit/Tests`）・依存ライブラリ・生成物は調べない。`IKESU_TEST_HOOKS`・`IKESU_HOOK_` が `App/Composition/` 以外に無い。`allowInsecureLoopback` は、宣言と判定のある `IkesuKit/Sources/IkesuProtocol/RelayURLPolicy.swift` にだけあり、**`allowInsecureLoopback: true` と書いて例外を有効にする所は、配布するソースのどこにも無い**（有効にするのは `App/TestHooks/` だけ）。`IkesuKit/Sources` が環境変数を読まない（`ProcessInfo`・`getenv` が無い）。
   - 記録: `print`・`debugPrint`・`dump`・`NSLog` を、名前の単位で探す（`fingerprint(` のような別の名前に当たらないよう、前が英数字・`_`・`.` でない `print(` だけ）。記録の呼び出し（`os_log(` と、`Logger` の値に対する `.debug(`・`.info(`・`.notice(`・`.log(`・`.warning(`・`.error(`・`.fault(`・`.critical(`・`.trace(`。変数の名前が `logger` でも何でも）で、文字列の中に値を埋めている行（`\(` を含む行）は、許した一覧（`scripts/log-allowlist.txt`。状態の名前と番号だけ）に無ければ失敗にする。
   - 設定: `project.yml` と `Config/*.xcconfig` で、`IKESU_TEST_HOOKS` が `UITest` にだけある。`xcodebuild -showBuildSettings -configuration Release` の `SWIFT_ACTIVE_COMPILATION_CONDITIONS` に `IKESU_TEST_HOOKS` が無い。
   - できたもの: `Release` 構成を実機向け（`generic/platform=iOS`、署名なし）にビルドし、実行ファイルに目印の文字列が無い。**対照として、`UITest` 構成のシミュレータ向けの実行ファイルには目印がある**ことも確かめる（探し方が効いている証拠）。
   - できたものの設定: `Info.plist` に `NSAllowsLocalNetworking`・`NSAllowsArbitraryLoads`・`CFBundleURLTypes` が無い。権利（entitlements）に Associated Domains・App Groups が無い。アプリの中に拡張（`PlugIns`・`Extensions` のフォルダ）が無い。
   - 実機向けの `UITest` 構成: ビルドが失敗し、**その出力に `IKESU_TEST_HOOKS_DEVICE_BUILD` がある**ことを確かめる（依存の解決やほかのエラーで失敗しただけなら、検査は失敗にする）。
4. **`IkesuKit` には差し込み口を置かない**: `RelayURLPolicy` の既定は `wss` だけ。**中継の URL は、読み取る時（QR・貼り付け）と、接続を作る直前の、両方でこの決まりを通す**（保存した一覧のファイルに `ws://` があっても、中継のタグを平文で送らない）。ふつうの構成で `ws://` を許す道が無いことを、`App/Composition` の本物の組み立て（差し込み口なし）を使う `AppTests` で確かめる（`ws://127.0.0.1` の接続情報も、`ws://127.0.0.1` の保存済みの登録からの接続も、断られる）。

`check-release.sh` は UI テストの前に毎回流す（失敗したら UI テストを流さない）。検査そのものにも試験を付ける（違反を入れた写しで失敗すること）。

### 9.5 実機でしか確かめられないこと

| 項目 | 理由 |
|---|---|
| 生体認証つきの Secure Enclave の鍵の生成、Face ID / Touch ID での署名、Go 側での検証 | シミュレータは生体認証つきの鍵を作れない（確かめた） |
| 顔や指紋の登録を変えた後に鍵が使えなくなること、やめたときとの見分け、そのときの案内 | 同上 |
| QR の読み取り、カメラで撮って添付（**撮る画面が全画面で出て、撮った写真が添付に付く。撮っている間にホームへ出て戻ると、撮る画面が閉じている。許可を切ると、添付の欄の下に文が出る**）。**カメラの画面が出た後に読み取りを始める順で、実際に読み取りが始まること**（画面に載せる前に始めると、投げるのか・無視されるのかも見る）。読み取りの途中で使えなくなったとき（別のアプリがカメラを使う など）に、失敗の文が出ること | シミュレータにカメラが無い |
| 声（聞き取り）: 話した文が途中の文字として出て、止めると PC へ1回だけ届くこと。`SpeechTranscriber` と `DictationTranscriber` のどちらが選ばれるか。確定の区間が話した順に届くこと（戻ると失敗になる）。60秒ほど話して止めても、5秒の中に文字が返ること | シミュレータは端末内の認識に対応しない（1章） |
| 声（モデルと許可）: 初めての端末で、🎤 → 案内 → 終わりの知らせ → 押し直して録音できること。機内モードでは、取得できなかった知らせが出ること。モデルが入った後は、機内モードで録音できること。聞かれる許可がマイクだけなこと（音声認識の許可を聞かれなければ、`Info.plist` の説明の文を外す） | 同上。許可の表示は実機と違いうる |
| 声（中断）: 録音中の電話・Siri・アラーム、イヤホン（有線・Bluetooth）の付け外しで、録音が止まって知らせが1回出て、PC に何も打たれず、その後もう一度録音できること。自分で止めた時・裏へ回った時・画面をロックした時に、中断の知らせが出ないこと。**録音していない時に Bluetooth を付け外しした直後に、録音できること** | 着信も機器も無い |
| 声（やり直し）: **録音の開始が途中で失敗した後に、押し直して録音できること**。5秒で諦めた直後に押し直した録音が、最後まで続くこと。取り消した後に、待っていた文字起こしが結果を返しても、新しい録音に何も起きないこと | シミュレータは端末内の認識に対応しない（順の決まりは、偽の部品を使う試験で確かめた） |
| 声（VoiceOver）: 🎤 を2回たたいて始め、そのまま2回たたいて止められること（読み上げの位置がボタンに残る。始める時と止める時にボタンを作り直すので、外れるなら、作り直さない形に変える） | 読み上げの位置は、シミュレータでは見にくい |
| 収録・画面共有（ミラーリング）を始めた時と終えた時に、収録の状態の値が変わること。収録中に起動した時の最初の値 | シミュレータでは、録画しても値が「収録していない」のまま変わらない（測って確かめた） |
| 画面の収録・ミラーリング中に覆いが出ること、アプリの切り替え画面に残る画像に中身が無いこと（判断待ちの本文・HTML・画像・動画・共有シートを出した状態から） | 切り替え画面の画像は試験から読めない |
| 続けて2回の署名で2回認証が出ること、やめた後に自動で出続けないこと | シミュレータは生体認証つきの鍵を作れない |
| 登録の取り消し・中継の鍵違いのとき、本物の中継（Cloudflare）で読める状態と理由 | 手元の中継（wrangler dev）と同じとは限らない |
| 外付けキーボード・トラックパッド（iPad）。**Esc のキー・削除・F1〜F12 が届くこと**（XCUITest からは1つも届かなかった。道具の制限か、iOS が渡さないのかは、分けられていない。⌘+. の Esc は届いた）、**⌘ 付きのキーを離した知らせが来るか**（シミュレータでは来た）、**押し続けでくり返すこと**（iOS がくり返しの知らせを出すかも見る。**見る操作は3つ: 押したまま、PC を切り替える・つなぎ直す（機内モードの入り切り）・画面を開き直す。合格は「押し始めた時と送り先の番号が違えば、離して押し直すまで送らない」**。iOS が知らせを出すなら、今の決まりでは、その知らせが新しい送り先へ1回ずつ送られるので、`ExtraKeysModel.hardwareDown` を「押し始めた時の送り先を覚え、同じキーの知らせで送り先が違えば送らない」に直す。**今は作らない**: 離した知らせが来ないキーがあると、覚えた印が残って、次の1打が消える）、**日本語配列の Option+¥ で `\` が届くこと** | シミュレータでは Mac のキーボードで一部だけ試せる |
| PC 名の小さな一覧（6.1節の長押し）を、外付けキーの Esc で閉じること（閉じた後の1打が PC に届く）。「視差を減らす」を入れた時は濃さだけで出て・閉じ、切った時は左上から広がって・縮むこと | Esc は XCUITest から届かない（上の外付けキーの行と同じ）。動きは、試験の中の設定では変えられず、シミュレータのスナップショットでは途中の姿が取れなかった（止まった後の姿だけ確かめた） |
| 外付けキーボードの Tab・矢印で、PC 名と小さな一覧の行へ焦点が移り、Enter・Space で押せること（フルキーボードアクセス。`focusable` は付けていない。Tab で端末へ打つキーを取るおそれがあるため。読み上げのボタンの印と既定の操作だけで動くはず）。Esc で閉じた後に、焦点が PC 名へ戻ること | フルキーボードアクセスは、XCUITest から設定と焦点の移り方を見られない。実機で確かめる |
| 設定を開いたまま、設定アプリで Face ID / Touch ID を登録して戻った時に、失敗の文が鍵の1行に替わること（設定のシートの中で、`scenePhase` を読むと描き直されるか） | macOS の SwiftUI でだけ測った。iOS のシートの中では未確認 |
| 📎 の選択を閉じてから、選ぶ画面が出るまでの間に外付けキーを打つ（届かない。選ぶ画面が出た後も届かず、閉じた後の1打が届く） | シミュレータでは、XCUI の typeKey で、この間の届き方を確かめていない。単体の試験は、出た回数と、閉じた後の1打の A の 0x71 を見る（`KeyLeakTests`） |
| 選ぶ画面を閉じる途中（アニメーションの間）に外付けキーを打つ（閉じている間は届かず、閉じた後の1打が届く） | シミュレータでは、閉じる途中の時間を XCUI で合わせられない。単体の試験は、閉じた次の番の値を見る |
| 設定・PC 名の一覧・狭い幅のパネルが出ている間に、入力欄にフォーカスがあって Ctrl+Tab を押す（届かない。何も出ていない時は ESC [ 9 ; 5 u が1回届く） | シミュレータでは、シートが出ても欄の第一応答者が外れるかを、XCUI の typeKey では確かめられなかった（Ctrl+Tab は欄の onKeyPress に届かない）。単体の試験は、欄が第一応答者のまま出した時を見る |
| 分割表示・Slide Over・Stage Manager での大きさの変化 | シミュレータでも試せるが、実機でも確かめる |
| 入力欄にフォーカスがある時の、Ctrl+Tab の押し続け（入力欄の `onKeyPress` は押した時だけを受ける。iOS が押し続けで何度も呼ぶか。呼ばれた回数だけ送る。離した知らせは、この道には来ないものとして作ってある = ソースの `InputLineModel.hardwareKeyOnce` のコメント） | **測っていない** |
| 端末を続けて2回押した時に、クリックが合計2つか（1回・2回の認識器の発火。3章の C6。指と、トラックパッドの主ボタン） | シミュレータの XCUITest でだけ測った（`tap()`・`doubleTap()`） |
| 副ボタンの1回で、長押しのメニューだけが開き、クリックが PC へ出ないか（指・主ボタン用の2つと、副ボタン用の1つが、同じ操作で重ねて発火しない） | **測っていない**（見本アプリでも、シミュレータでも） |
| 20 MB の写真を4枚付けた回答を送る時に、画面が止まって見えないか（base64 と JSON の書き出しを、MainActor の上で同期に行う。4.1節「重い処理」） | Mac で測った数だけがある。実機では未確認 |
| 本物の中継（Cloudflare、wss）越しの接続、回線の切り替わり | 手元の中継は ws で同じマシン |
| 長時間（10分の無操作で鍵がかかる、24時間でつなぎ直す、24時間でメディアが消える） | 時間がかかる |
| 判断待ちの詳細の読み上げ（見出しから読むこと・コマンドの記号・外付けキーをつないだまま VoiceOver で行き来しても、キーが PC に届くこと）。回答のバーが、iPhone の縦・横、iPad の横置き（幅 380）、キーボード、回転で、ボタンが2つ出たり隠れたりしないこと | 読み上げの音と焦点の見え方は、試験の外（焦点の指定は試験で確かめる）。バーの見え方は、シミュレータの幅と高さの試験で確かめた値を、実機の操作で確かめる |
| 判断待ちの見出しへの読み上げの焦点（狭い幅で鍵が変わった時だけ見出しへ動き、広い幅では動かない）。一覧の更新・閲覧のみの帯・質問のラベルの追加・回転で、読み上げの位置が飛ばないこと。変数の記号と本文の読み上げ。外付けキー: 端末を選んでいる時は PC へ届く。コメント編集中と狭い幅のシートの間は届かない | 焦点の指定とキーの経路は試験で確かめた。読み上げの音と聞こえ方は試験の外 |
| 通知の許可、届く時刻、鳴る音、ロック画面での見え方、集中モードと要約での遅れ、通知の「開く」「もう10分後」の動き | 通知センターの許可・時刻・集中モードは、シミュレータでは本物と違う（確かめるのは実機） |

実機の確認には、開発チームでの署名と端末が要る（12章）。

### 9.6 CI に足す案

PR は fork（`dealforest/ikesu`）から `kazuph/ikesu` の `main` へ出す。fork からの PR では Actions の secrets が使えないので、secrets を使わない形にする。

- `.github/workflows/ci.yml` の**末尾に、新しいジョブ `ios-kit` を足す**。既存の行は1行も変えない（検査の入口は、足すのは通るが既存の行は書き換えられない決まり）。差分は追加の行だけになる（`git diff --numstat` の削除が 0）。
- ジョブの中身: `runs-on: xcode-27`、`timeout-minutes: 15`、`actions/checkout@v4`、Go を入れる（既存のジョブと同じ書き方）、`apps/ios/scripts/check.sh k3` の1ステップだけ（検査の道具そのものの試験・`IkesuKit` の試験・カバレッジ A の最後の判定・`lint-tests`・Go の道具のビルドと vet = `g1` を含む。作業フォルダはスクリプトが自分で決めるので、ステップの間の `cd` に頼らない）。`DEVELOPER_DIR` を外す扱い（`mac-app` のジョブと同じ）もスクリプトの中で行う。CI では、試験1本ごとの時間は記録だけで、15分の期限は効く（9章「試験の時間」）。secrets・署名・書き込みの権限は使わない。
- `IkesuKit` の `Package.swift` は `swift-tools-version: 6.0` で、iOS の版は `.iOS("27.0")` と文字で書く。`swift test` は Mac 向けにビルドするので、iOS 27 の SDK は要らない。
- **ランナー**（`actions/runner-images` の公開の一覧で確かめた）: `macos-15` の既定は Xcode 16.4（Swift 6.1）で、26.0.1〜26.3 も入っているが既定ではない。`macos-26` の既定は 26.6。`xcode-27`（arm64、macOS 27.0.1）の既定は Xcode 27.1 で、手元（Xcode 27.0、Swift 6.4）と同じ世代。**新しいジョブ `ios-kit` は `xcode-27` で流す**。`Attachment.prepare` の `@concurrent`（Swift 6.2 から）は残す（`macos-15` の既定では通らない）。`IkesuKit` は Foundation・CryptoKit・Observation と、画像の確かめと添付の変換の ImageIO だけを使う。
- アプリ本体のビルドと UI テストは、最初は CI に入れず手元の Mac で流す（この環境に Mac mini は無い）。最低 iOS 27.0 のアプリをビルドできる Xcode は、ランナー（`xcode-27`）にある。ただし、UI テストは中継・ikesu・bridge 2つを立てるので時間がかかる。落ちるとマージの判定（`assure.sh premerge` はほかの check が全部緑であることを見る）を止めてしまうため、安定してから足す。
- Go の道具（`apps/ios/e2e/testdata/pairhelper`・`screencheck`）は、`testdata` の中に置き、リポジトリ全体の `./...` の対象に入れない（Android の `peer.go` と同じ）。**信頼台帳は `cmd`・`internal`・`tests`・`tools` の Go だけを見るので、`./...` に入る所に置くと、台帳の確認が「索引に無いファイル」として落ちる**（生成して確かめた）。代わりに `g1`（ビルドと、linux・darwin の `go vet`）を `k3` から呼び、CI で毎回見る。`internal/bridge/android` に OS ごとのビルド条件は無く、`GOOS=linux go vet ./internal/bridge/android/` が通ることを確かめた。道具も OS に依らない書き方にする。台帳（`docs/formal/TRUST_LEDGER.json`）の再生成（`scripts/assure.sh generate`）は取り込みの時に行う。

## 10. TODO

### 10.1 通知

端末の中だけの「10分後に知らせる」は作った（PR-S1。通知の文は固定の1文、ボタンは「開く」「もう10分後」）。プッシュの3つは今も作っていない。対象は次の3つ。

1. アプリを閉じている間に、判断待ちができたことを知らせる。
2. 通知のボタンから回答する（Apple Watch を含む）。
3. 裏での接続の維持。

要るもの:

- **APNs**。iOS は、裏に回ったアプリの WebSocket を保てない。知らせるには Apple のサーバー経由のプッシュが要る。Android 版のような常駐はできない。
- **中継の変更**。bridge は PC にあり外向きにしかつながらないので、APNs へ送るのは中継（Cloudflare Worker）になる。中継に APNs の認証鍵（.p8）と、端末ごとのトークンの保存が要る。今の中継は「暗号文を渡すだけで鍵を持たない」ので、役割が広がる。
- **プロトコルの変更の見込み**。
  - アプリ → bridge: APNs のトークンの登録（握手の後、`notify` の権限）。bridge が中継へ渡す。
  - bridge → 中継: 「この端末を起こして」の枠（新しい種類）。判断待ちができた・`notify` が変わったときに送る。
  - 通知の中身。中継は平文を読めないので、(a) 中身の無い通知で起こし、アプリの Notification Service Extension が中継につないで `notice` を取る、(b) bridge が端末の鍵で暗号にした見出しを通知に載せ、Extension が復号する、のどちらか。(b) は Noise の静的な鍵を Extension と共有する（App Group の Keychain）。
  - `shown` を送る（通知を出したことを PC に知らせる）。今回は送っていない。
- **通知からの回答**。操作には Secure Enclave の署名（生体認証）が要る。通知のボタンから裏で署名することはできないので、「アプリを開いて Face ID」になるか、回答だけを許す別の鍵（生体認証なし、権限は `answer` だけ）を足すかを決める。安全上の約束に関わるので、仕様の決定が要る。
- **アプリの設定**。Push Notifications の権利（有料の開発者アカウント）、通知の許可、`UNNotificationCategory`（選択肢のボタン。同じ `group` は最初の1つだけ。`DecisionPresentation.kt:149-157`）、鳴らすのは1件につき1回（`DecisionPresentation.kt:111-126`）。
- **今回の設計で先に済ませたこと**。Noise の鍵は「端末を1回開けた後なら使える」設定で保存している。通知だけに関わる計算（`notifyAction` など）は移していないので、そのときに移す。

### 10.2 音量ボタンの操作

今回は作らない。代わりの操作（専用のジェスチャやショートカット）も、音量ボタンの置き換えとしては作らない。

**Android での挙動**

| 場所 | 操作 | すること | 元 |
|---|---|---|---|
| 判断待ちのパネル | 上・下 | 選んでいる行を移る（入力欄にフォーカスがある間は音量のまま） | `VolumeNav.kt:3-45, 66-99`、`MainActivity.kt:98, 837-872, 891-904` |
| 同上 | 下の長押し | 選んでいる行を決定する（選択肢・コメント・あとで・回答） | 同上 |
| 同上 | 上の長押し | 戻る（設定を閉じる → 一覧へ） | `VolumeNav.kt:101-107` |
| PC の画面 | 上の長押し | スペース一覧を開く・閉じる（F12） | `VolumeNav.kt:47-64`、`ScreenActivity.kt:647-689` |
| 同上 | 一覧が開いている間の上・下 | 前・次のスペース（F9・F10） | 同上 |
| 同上 | 一覧が閉じている間の上 | 録音の開始と終了 | 同上 |
| 同上 | 下 | 録音中なら止める。文字にしている間なら、打ち終えてから Enter を1回。それ以外は Enter | `KeySwipe.kt:43-62` |
| 同上 | 下の長押し | 判断待ちを開く（録音中なら止める） | `VolumeNav.kt:47-64` |
| 同上 | ペインの範囲がまだ分からない間の上 | 音量を上げる（ふつうの動き） | `ScreenActivity.kt:660-662` |
| 画像のビューア | 上の長押し | 閉じる | `ImageViewer.kt:146-154` |

このうち、ほかに入口が無い機能は 3.6節の3つ。

**iOS で横取りできない根拠（確かめた範囲）**

- UIKit のボタンの出来事（`UIPress`）の種類に、音量ボタンが無い。iOS 27 SDK の `UIPress.h` の `UIPressType` は、矢印・Select・Menu・PlayPause と tvOS 用のものだけ。
- `AVAudioSession.outputVolume`（iOS 6.0 から）は読み取り専用で、変化を見張ることはできるが、音量が変わること自体と音量の表示は止められない。長押しも見分けられない。
- `AVCaptureEventInteraction`（iOS 17.2 から。SDK のヘッダーで確かめた）は音量ボタンを受け取れるが、ヘッダーの説明のとおりカメラの撮影のための仕組みで、撮影以外の用途には使えない。
- 未確認: App Store の審査の決まりの文面（音量ボタンなど標準のボタンの働きを変えるアプリを認めない、という項目があると記憶しているが、今回は文面を確かめていない）。
- 未確認: 音量の表示を隠して `outputVolume` の変化を読む、という昔からあるやり方が今の iOS で動くか。公開された使い方ではないので、候補にしない。

**将来の候補**

| 候補 | できること | 問題 |
|---|---|---|
| アクションボタン（対応する iPhone）+ App Intents | 「判断待ちを開く」「録音を始める」などを1つ割り当てる | 利用者が設定アプリで割り当てる。1つの操作だけ。iPad に無い |
| ロック画面・コントロールセンターのコントロール（App Intents） | 同上 | アプリを開く操作になる。鍵の解除は別に要る |
| 外付けキーボードのショートカット | 上の表の全部 | キーボードが要る。F9・F10・F12 は今回もそのまま PC に届く |
| 画面のボタンやジェスチャ（上の帯の ◀ ▶ など） | 前後のスペース、行の移動 | 画面を見ずに片手で操作する、という音量ボタンの良さは無い |
| Apple Watch・AirPods の操作 | 回答、録音 | 通知（10.1節）と一緒に考える |

## 11. 残っている不確かさ

| 項目 | 影響 | 確かめ方 |
|---|---|---|
| 表示の `c`・`r` の上限（列数・行数の4倍、1,000、面積 100,000）を、本物の出力が超えないか | 5.2節 | 本物から採った材料に画像が入らなかった（`e2e/README.md`）。守りの試験は、別に作った列で行っている。超えたときは絵が出ないだけで、落ちない |
| CI のランナー（`xcode-27`）で `k3` が通るか | 9.6節のジョブ | PR を出した時の CI |
| 置いている表示の合計（画面 8 枚分）を、本物の出力が超えないか | 5.2節 | 同じ場所に画像を何枚も重ねる物でなければ超えない（見えている画像だけが届くため）。超えたときは、後の絵が出ないだけ |
| 端末内の文字起こしの日本語の精度、生体認証つきの鍵の挙動 | 使い勝手、安全 | 実機 |
| SwiftTerm 1.11.2 の描画の速さ（CoreGraphics） | 大きな iPad での滑らかさ | 実機 |

設計の時点で未確認だったが、実装の中で確かめ終えたこと:

| 項目 | 結果 | 確かめた試験 |
|---|---|---|
| bridge を通した `screen_open` が、隔離した本物の ikesu の画面を開けるか。PC を2つ同時に立てられるか | できる | UI テストの S6・S7・S11・S15、`e2e/testdata/screencheck` |
| メニューとダイアログの合図が、本物の bridge を通しても、測ったとおりか | 同じ | `check.sh g2`、UI テストの S7 |
| 本物の中継が、取り消し・401・403・bridge の停止で返す応答 | 間違ったタグは 401、取り消した端末は 403、つないだ後の取り消しは 1008 `device revoked`。bridge の停止は、測った時は 1001 `bridge gone` | `IkesuLinkProbeTests`（`check.sh` の P1）。試験が固定するのは、401・403・1008 と理由の文、bridge の停止が 1001・1012・1013 のどれかで「bridge が居ない」と読めること。停止の理由の文と、1000・1008 の届く順は、試験では固定しない（どちらの順でも同じ結果になる作り。8章） |
| 一時停止で、S16・S17b の順を毎回作れるか | 作れる | UI テストの S16・S17 |
| 署名なしのシミュレータ向けのビルドで、Keychain がアプリ（Bundle ID）ごとに分かれるか | 分かれる（UITest の構成で書いた物を、Debug の構成からは読めない） | `check.sh e1-final` |
| `xcresulttool merge` の後に `xccov` が合わせた数字を出すか。アプリ本体のカバレッジ 90% に届くか | 出す。届く（iPhone と iPad を合わせて 91.19%、除いた行は 9.48%） | `check.sh e1-final` |
| SwiftTerm の `TerminalView` を、第一応答者にならない表示だけの部品にできるか | できる（`PassiveTerminalView`） | `TerminalHostViewTests` |
| Kitty の画像が、実際に画面に出たことを見られるか | 描いた画面の色で見られる | `TerminalHostViewTests` の `testPlacedKittyImageIsDrawnRed` |
| `NSItemProvider.suggestedName` に、写真の元のファイル名が入るか（拡張子が付くか） | 名前は入るが、拡張子は付かない。中身の種類から付ける | シミュレータの写真で、PC に保存された名前を見た。UI テストの S13、`PickerSheetsTests` |
| 覆いが、シート・全画面のビューア・共有シートの上に出るか | 出る | `PrivacyCoverWindowTests` |
| ATS が `ws://127.0.0.1` を通すか | UITest 構成の Info.plist の `NSAllowsLocalNetworking` で通す（配布の構成には入れない） | 本物の中継につなぐ UI テスト全部 |
| `WKURLSchemeHandler` の応答に付けた CSP が効くか | 部品の読み込みは止まる。画面の移動は止まらないので、移動の拒否と `WKContentRuleList` を合わせて使う | `LocalSchemeHandlerTests`（1つずつの守りと、全部を合わせた形の両方） |

### 11.1 分かっている制約

確かめたうえで、直さずに残すもの。

| # | 制約 | 起きる条件 | 症状 | 利用者の直し方 | 直さない理由 |
|---|---|---|---|---|---|
| 1 | 隠れていた画像が、絵として戻らないことがある（鯉の絵も、泳ぐ形が替わる時に抜けることがある） | PC の画面に画像が2つ以上あり、その1つがメニューなどに隠れている間（ikesu は、隠れた画像を端末に送ったまま、置かずに残す。`internal/render/graphics_overlay.go:99, 116`）に、別の画像が消された。SwiftTerm 1.11.2 は、画像を1つ消すとき、置かれていない画像を全部消す（`KittyGraphics.swift:1722-1728, 1822-1842`） | メニューを閉じても、隠れていた画像の場所に絵が出ない。鯉は、今使っていない向き・尾の形の絵が消えるので、その形の間だけ見えない（文字はそのまま出る。落ちない・固まらない） | アプリを裏へ回して戻す。または、PC が2台以上あれば、別の PC に移って戻る（同じ PC を選び直しても何も起きない）。画面が開き直され、ikesu が画像を送り直す | 守りが列を書き換えて直すと、「ikesu が出した列を、決めた形のまま通すだけ」という守りの約束が崩れ、端末の中の画像の状態を守りの側でも持つことになる。SwiftTerm を新しい版に上げれば変わる可能性があるが、版は固定している（12章 A3） |
| 2 | `sequence` のキーが無い `error` を、bridge の文で分けている | bridge が文を変えた（`保存できませんでした`・`ファイルが大きすぎます`・`判断待ちが見つかりません`・`stale beat`・`permission denied`） | 分け方が外れて「それ以外」になる: `later` の返事やファイルの保存の失敗が、画面のエラーの帯になり、開く応答待ちの間なら、その待ちが解けて「開き直す」が出る（6.7節の 10 の行）。「送っています」が、画面が片付くまで残る | 「開き直す」を押す。ファイルは PC で確かめる | bridge は、どの要求への返事かを `error` に入れていない（`hub.go:1220-1223`）。bridge を変えるのは、この作業の範囲の外（7.6節「キーが無い `error` の分け方」） |
| 3 | 入力欄の無いダイアログで、進んでも題とボタンが変わらない物は、3秒で画面が開き直る | PC の「Update & auto reload?」の途中のページで「next」を続けて押す（`internal/tui/upgrade.go`。10 行ずつなので、SSH のマシンが 20 台以上ある時。進んだ時に変わるのが `detail` と `lines` だけ。Go のダイアログを作る所を見て、この1つだけだった） | 「next」の後、次のページが出ずに3秒待ち、「PC の返事が無いので、画面を開き直します。…」が出て、画面が開き直る。違う物は実行されない | もう一度 ≡ から開く | 入力欄の無いダイアログの `detail` は、PC が画面の幅で切り詰めるので、`detail` の違いを「次の問い」と見ると、確認を飛ばして削除が始まる順がある |
| 4 | 失敗の知らせが、開いているメニュー・ダイアログに重なった時に閉じると、3秒で画面が開き直る | エージェントの起動・worktree の削除や開くの失敗が、数秒遅れて届く間に、もう一度メニューや「delete idle panes…」を開いた（`internal/tui/worktree_dialog.go:15`・`internal/client/machine_render.go:106`。本物の ikesu で測った: Esc の後に、下にあった一覧・ダイアログの合図が来て、空の合図が来ない） | 「close」を押す・シートを払うと、3秒待ち、「PC の返事が無いので、画面を開き直します。…」が出て、画面が開き直る。下に隠れていた失敗の文は、見えないまま消えることがある。違う物は実行されない | もう一度同じ操作をして、失敗の文を見る | 閉じる操作の後に届く合図で下ろすと、PC が自分で次の問いへ進むダイアログで、確認を見ないまま削除が始まる順がある。一覧でだけ下ろす形は、決まりが1つ増え、失敗の文が隠れる方は直らない |

## 12. 依頼者の判断が関わること

実装の前に確認する工程は無い。下の A は推奨の案で進め、後から変えられる。B は、依頼者が動かないと終わらない（1件）。

### A. 推奨の案で進めるもの

| # | 決めること | 進める案 | 理由 | 後から変えるときの手間 |
|---|---|---|---|---|
| 1 | スクリーンショットを防げない | 受け入れる。切り替え画面と収録中の覆いだけを行う | iOS に公開の方法が無い。Android の約束より弱くなる | 変える手段が無い |
| 2 | 音声入力の方式 | Apple の端末内の認識だけ。自分の Whisper へ送る設定は作らない | 標準機能を優先するという要求に合う。音声が端末から出ない | `SpeechRecognizing` の実装を1つ足す |
| 3 | SwiftTerm の版 | 1.11.2 に固定し、ikesu が出す列だけを端末に通す守りと悪い入力の試験を入れる（5.2節） | 追加の道具（Metal Toolchain）が要らず、どのマシンでもビルドできる。1.11.2 のエンジンは Sixel の列で落ちる・止まる（確かめた）が、**PC のペインの出力は ikesu が描き直すので、その列はふだんスマホに届かない（実測）。届くのは bridge か PC の ikesu が乗っ取られた・壊れたときだけ**で、そのときも守りが捨てる。1.16.0 以降なら元から直っている。依頼者に知らせる | 版の数字を変え、Metal Toolchain を各マシンと CI に入れ、同じ試験を流す |
| 4 | Bundle ID | `com.kazuph.ikesu.mobile` を既定にし、`Local.xcconfig` で上書きする | 明示の Bundle ID は1つのチームにしか登録できない。リポジトリの持ち主と、手元で署名する人が違う | 設定の1行 |
| 5 | 最低の iOS | 27.0（依頼者が決めた。2026-12-27） | 手元で試せるのが 27.0 だけ | 設定を下げ、その版のシミュレータで試す |
| 6 | 裏へ回ったら接続を全部切る | 切る | 通知を作らないので保つ理由が無い。鍵をかける約束を確実に守れる。戻るたびに Face ID が1回要る | 通知を作るときに見直す |
| 7 | 音量ボタンでしか届かない3つの機能（3.6節）が iOS に無い | 無いままにする | 依頼者の決定（音量ボタンは TODO） | 10.2節の候補から選んで足す |
| 8 | Go の小さな道具（`apps/ios/e2e/testdata/pairhelper`）を置く | 置く | 本物の bridge から QR の文字列を得る方法がほかに無い。ビルドと vet は `k3`（CI）が見る。CI の設定は変えない | 消すだけ |
| 9 | CI | `ci.yml` の末尾に `ios-kit` のジョブを足す（9.6節） | 既存の行を変えず、secrets を使わない。fork からの PR でも動く | 足した行を消す |
| 10 | PROTOCOL.md と README の食い違い（8章）を直す | 今回は直さない（`apps/ios` の外を変えない）。設計書に一覧を残す | 依頼の範囲は iOS のアプリ | 別の PR |
| 11 | 隠れていた画像が絵として戻らないことがある（11.1節の 1） | 受け入れる。「アプリを裏へ回して戻すか、別の PC に移って戻ると出る」と README に書く | 直すには、守りが列を書き換えるか、SwiftTerm の版を上げる必要がある | SwiftTerm の版を上げるとき（A3）に確かめ直す |
| 12 | 届いたか分からない回答（`unknown`）の判断待ちが、一覧から消えたとき | 送信待ちを解いて詳細を閉じ、「PC で確かめてください」と知らせる（6.7節） | Android は詳細を開いたまま残すが、一覧へ戻ると「保存状態を確認」へ戻る道が無く、送信待ちが残り続ける。確認待ちの行を一覧に作る案は、仕組みが増えるので採らない | 確認待ちの行を足す |
| 13 | App Store・TestFlight への配布 | しない（自分の端末に、自分の開発チームで署名して入れる）。だから `PrivacyInfo.xcprivacy`（プライバシーの宣言）は入れていない | 依頼の範囲に配布が無い | 出すときは、使っている理由の要る API（設定の保存 = UserDefaults、置き場の掃除 = ファイルの更新日時）を宣言したファイルを足す |

### B. 依頼者が動かないと終わらないもの

| # | こと | なぜ進められないか | それまでの扱い |
|---|---|---|---|
| 1 | 実機での確認（9.5節の全部） | 開発チームでの署名と、iPhone・iPad の実機が要る。生体認証つきの鍵・QR・音声は、シミュレータでは動かせないと確かめた | 実装と、シミュレータでの UI テストまでは進める。PR には「実機では未確認」の項目を並べる |

## 13. 脅威の一覧（壊す側の目線のレビュー用）

守るもの: PC の画面と入力（コマンドを打てる）、判断待ちの中身と回答（承認を出せる）、端末の2つの秘密鍵、PC から取ったメディア。

| # | 脅威 | 攻める側ができること | 守り方 | 確かめ方 |
|---|---|---|---|---|
| T1 | 盗まれた・拾われた端末（ロックは解除されている） | アプリを開く | 中身と操作は生体認証の後だけ。裏へ回ると鍵がかかる。操作用の鍵は Secure Enclave から出ず、署名のたびに生体認証（署名ごとに新しい `LAContext`。使い回さない）。パスコードでの代わりは許さない。顔や指紋を足すと鍵が無効になる（`.biometryCurrentSet`） | 単体（鍵がかかった後、7.6節の表で「捨てる」としたものがどのモデルにも無い）、S3・S8・S9、実機 |
| T2 | 盗まれた端末のバックアップ・ファイルの取り出し | iCloud や PC へのバックアップを読む | 鍵は Keychain の「この端末だけ」。PC の一覧とメディアはバックアップから除く。メディアは 24時間で消え、ファイル保護は `complete` | `AppTests`（属性を読む）、実機 |
| T3 | 鍵がかかった状態で見えるもの | 見出し・PC の名前・件数を読む | 見出しは Android と同じく出す（仕様）。本文・コマンド・画面は出さない | S3・S8 |
| T4 | アプリの切り替え画面・画面の収録・ミラーリング | 画面の写しを得る | 前面でなくなったら、別の窓の覆いをシートやビューアより上に出す。収録中は覆う（起動した直後にも見る）。スクリーンショットは防げない（受け入れる。12章 A1） | `AppTests`（本文・HTML・画像・動画・共有シートを出した状態で、覆いの窓がいちばん上にある）、実機（切り替え画面の画像、収録の結果） |
| T5 | 悪意のある、または乗っ取られた中継 | 暗号文を読む・変える・並べ替える・捨てる・同じものをもう一度送る・偽の bridge を名乗る | Noise IK（bridge の公開鍵は登録のときに固定）。復号に1回でも失敗したら切る。番号が順に増えるので、並べ替えともう一度送るのは復号の失敗になる。握手の前は何も送らない。`operate` の署名は握手のハッシュを含むので、ほかの接続では使えない | 単体（改ざん・順の入れ替え・もう一度送る → 切る）、Go との相互運用（1008） |
| T6 | 中継がわざと遅らせる・止める | 古い画面を見せたまま操作させる。回答を届けない | `beat` が 20秒来なければ切る。操作のメッセージに `beat` を付け、bridge が古いものを断る。回答は `sequence` で結果を待ち、届いたか分からないときは「保存状態を確認」。切れたら入力をためない・送り直さない | 単体、S10 |
| T7 | 中継が大きな通・大量の通を送る | メモリを使い切らせる | 1通 65,535 バイトまで。分割は同時に4つ、合計 128 MiB まで。合図の切り出しは 1 MB まで。メディアは種類ごとの上限と `media_meta` の大きさを超えたら止め、置き場は 250 MB まで。送信待ちと受信の流れにも上限（4.1節） | 単体（8.3節の表の各行の境目） |
| T8 | 偽の QR・偽の接続情報 | 攻める側の中継と bridge に登録させ、利用者の入力と回答を受け取る | QR の形と期限の検査。`wss` だけ。PC の名前と鍵の指紋を見せて確認させる。6桁は PC 側で打つ（攻める側の bridge は利用者の PC ではない）。登録しても、利用者の本物の PC には何も届かない | 単体（形の検査）、S1・S2（指紋の表示） |
| T9 | ペアリングの横取り（QR を盗み見た第三者が先に登録する） | 自分の端末を PC に登録する | 6桁が合わない（握手のハッシュが違う）。期限は5分。bridge 側の処理で、アプリは変えない | Go の試験（既存） |
| T10 | 悪意のある HTML（PC から取ったファイル） | 外へ通信する、端末の中のファイルを読む、アプリの画面を装う、別のアプリを開く | 外への読み込みを2重に止める（CSP と `WKContentRuleList`。規則が作れなければ読み込まない）。読み込みでない道（WebRTC・リンクを押した時の先回りの接続・名前引き）は、WebRTC の口を消す文と、どこにもつながらない中継で止める（7.2節）。独自の `ikesu-local:` だけを配り、ほかは 403。Cookie と保存領域はディスクに残さず、ビューアごとに捨てる。移動・フォームの送信・新しい窓・ダウンロードは断る。リンクのプレビューを切る。`file:` を使わないので、端末のファイルは読めない。JavaScript からアプリへの橋（`WKScriptMessageHandler`）を作らない | 7.2節の試験（通信のしかたと、読み込みでない道ごと。処理が動いたことの確認と、守りを外した対照つき）、S14、単体（配る URL の判定） |
| T11 | 悪意のあるメディア（画像・動画・大きなファイル・変な名前） | 表示の部品の欠陥を突く。名前でフォルダの外へ書く。容量を埋める | 表示は OS の部品（QuickLook・AVKit）に任せる。動画は、再生できて長さが 0 より大きいと確かめてから開き、ほかのファイルを参照させない。種類ごとの上限、合計がちょうど合うこと、取得の相手を固めること、期限を開く直前にも見ること（7.7節）。名前は置き場の ID（SHA-256）と、**MIME と種類から決めた一覧の拡張子**で決め（届いた名前から拡張子を取らない）、元の名前は表示と書き出し（写しの名前）だけに使い、`sanitizeFilename` を通す。ビューアは届いた種類で選び、HTML は必ず 7.2節の守りを通す。大きさの上限。SHA-256 の照合。24時間で消す。書き出しは利用者が押したときだけ | 単体（`../`・NUL・長い名前・大きさの超過・ハッシュ違い） |
| T12 | クリップボード（PC の画面からの書き込み） | OSC 52 で、利用者のクリップボードに悪いコマンドを入れる（**PC のペインが出した OSC 52 はスマホまで届く。実測**） | 守りで OSC 52 を捨てる。`clipboardCopy` も何もしない（2重）。クリップボードに入れるのは、利用者が長押しのメニューで選んだときだけ | 単体と `AppTests`（OSC 52 を流してもクリップボードが変わらない） |
| T13 | クリップボード（貼り付け） | 貼り付ける文字に ESC を入れ、bracketed paste を抜けて打ち込ませる | 貼り付けは ESC を除き、bracketed paste で包む。貼り付けは利用者がボタンを押したときだけ。クリップボードを自動で読まない | 単体（`KeyBytes.paste`） |
| T14a | 端末の解析を落とす・止める列と、固まらせる文字（列は、**乗っ取られた・壊れた bridge や PC の ikesu が送る**。PC のペインの出力は ikesu が描き直すので、ファイルを `cat` しただけでは届かない。実測。**1マスに重ねた文字は、描き直しても残るので、`cat` しただけで届く**） | アプリを落とす・固める。画面を開くたびに落ちて使えなくする | 5.2節の表1〜3 に当たる列だけを通す。1マスに重なる文字の数と、行・文字の挿入の数を決める（5.2節「1マスに重なる文字」・表2）。制御の列は終わりまでためて判定し、通すものだけを丸ごと端末に渡す。SwiftTerm 1.11.2 が Sixel で落ちる・止まることは確かめてある | 単体（守り。全部のバイト位置での分割、C1、不正な UTF-8、合図の切り出しと合わせて）、`AppTests`（落ちた列・止まった列・でたらめなバイト列を守りの後に食べさせ、決めた時間で返り、後の `ok` が画面に出る。外側の期限つき） |
| T14b | 複数の制御の列にまたがるメモリの使い切りと、端末のエンジンに端末の中の資源を読ませること（同上の相手。画像の表示は、PC で `kitty_graphics` を有効にしていれば、ペインのプログラムからも届く） | 画像のデータを小分けに送り続ける。画像を重ねて置き続ける。Kitty のファイル・一時ファイル・共有メモリの読み込み、OSC 1337 で、アプリの中のファイルを読ませる | 5.2節の表3（直接の転送だけ、転送は同時に1つ、キーの重複なし、画素数は割り算で判定し PNG は中身の大きさも見る、合計の上限、置いている表示の面積の合計の上限、端末に出し切れずに溜まる量の上限、異常のときは端末の側の転送も終わらせる）。PNG は、画素でない塊の合計と、画素のデータをほどいた長さにも上限。OSC は `11;?` だけ。CSI は表2 の組だけ、数は値で 65,535 まで | 単体（上限の境目、`t=f`・`t=t`・`t=s`・OSC 1337 が出力に無い）、`AppTests` |
| T14 | 端末の制御文字列（PC の画面に出た悪い出力） | 端末に応答を出させ、それを入力として PC に打ち込ませる（題名の読み出し、OSC 52 の読み出し、DECRQSS など） | 端末が出す応答は、許した形だけを `screen_reply` で送る（`TerminalReplyFilter`）。bridge も同じ表でもう一度見る。題名・リンク・ベルの出来事は使わない | 単体（許す形・断る形。SwiftTerm が実際に返した応答を入力に含める） |
| T15 | 偽の合図（OSC 7767）を PC の出力に混ぜる | 偽のメニューやダイアログを出し、利用者に選ばせて、キーを打ち込ませる | 合図で出すのは一覧と入力欄だけで、アプリの権限は増えない。選んだ結果は矢印・Enter・文字として PC に送られるだけ（利用者が自分で打てるものと同じ）。合図は 1 MB まで、形が違えば捨てる。あらかじめ文字の入った入力のダイアログも出せるので: シートとダイアログに「PC の ikesu からの表示」と分かる見出しを付ける、利用者が決定を押すまで、**利用者が打った文字を送らない**（時間切れや閉じる操作で、入力欄の文字を送らない。利用者がメニューを選ばずに閉じたときに送るのは、PC のメニューを閉じる Esc の1バイトだけ）、送る文字の改行を空白に替え、制御文字を除く、一覧が作り直されて目当ての行が無くなったら Enter を送らない | 単体（壊れた合図・大きすぎる合図・文字の入ったダイアログを閉じても送らない・制御文字が除かれる・行が消えたら Enter を送らない） |
| T16 | 判断待ちの中身に入った悪い文字（リンク、長い文、制御文字） | 偽のリンクを踏ませる。表示を崩す | リンクは `http`・`https` だけを、利用者が押したときに外のブラウザで開く。行き先はそのまま見える文字。本文は文字として出し、HTML や Markdown として解釈しない | 単体（`UrlFinder`） |
| T17 | 試験用の差し込み口の悪用 | 配布されたアプリで、環境変数や起動の引数を使って生体認証を飛ばす・`ws://` を通す。試験で作った生体認証なしの鍵や手元の中継への登録を、ふつうのアプリに読ませる | 差し込み口は UITest 構成のシミュレータ向けにしかコンパイルされない。実機向けは `#error`。UITest 構成は別の Bundle ID で、保存する場所が分かれる。配布ビルドの実行ファイルに目印の文字列が無いことを検査する（9.4節） | `scripts/check-release.sh`（対照つき）、`AppTests`（ふつうの組み立てが `ws://` を断る） |
| T18 | URL スキーム・ほかのアプリからの呼び出し | アプリを開かせて操作を起こす | URL スキームも、ほかのアプリからの受け口も持たない（Universal Links・共有の拡張なし）。例外は1つ: 『判断待ちを開く』の App Intent。引数・戻り値が無く、一覧を開く事だけ。端末がロック中なら、解除してから一覧を開く。近道自体は ikesu の認証を始めない。起動時や復帰時の自動認証は、いつもどおり動く。iOS は、近道を実行した事を自分で記録し得るが、質問・PC・件数・id は渡さない（2026-12-28 利用者の了承） | Info.plist の検査（`check-release.sh`）・検査 7（近道の形）・試験 I1・I2 |
| T19 | 音声 | 音声を外へ送らせる | 端末内の認識だけ。使えなければ録音しない。録音のファイルを作らない | 単体（使えないときは始めない）、実機 |
| T20 | 記録（ログ） | 端末の記録から中身や鍵を読む | `Logger`・`os_log` に、判断待ちの中身・画面のバイト・鍵・タグ・QR の中身を出さない。出すのは状態の名前と番号だけ | `check-release.sh`（名前の単位で探した `print` などが無い、値を埋めた `Logger`・`os_log` の行が許した一覧にある）、レビュー |
| T21 | 回線の上の第三者 | 中継との通信を読む・変える | `wss`（TLS）だけ。転送に従わない。中身は Noise で別に守られている | 単体（`RelayURLPolicy`、転送を断る） |
| T22 | 古い接続・古い画面の取り違え | 前の PC の画面や、前の接続の返事を今の PC のものとして見せる | 接続の世代番号。別の PC から来た `screen_opened` は閉じる。PC を切り替えたら端末を作り直す | 単体、S11 |
| T23 | 時間のかかる操作の送り先の取り違え | PC「A」で選び始めた写真・ファイル・文字起こしの結果・押し続けのキーが、切り替えた後の PC「B」に届く | 始めた時点の送り先（登録の UUID・世代・画面の番号）を覚え、終わった時点で違えば送らない。切り替え・切断・鍵で待ちを無効にする（7.0節） | 単体（操作の種類ごとに、途中で切り替えると送られない） |
| T24 | 認証の前・期限切れの後に中身が見える | 中継や bridge が、署名の前に `operate_ok`・`snapshot` を送る。期限切れの後も画面に本文が残る | 状態の遷移の表（7.6節）。「操作できる」状態でない `snapshot` は入れない。`operate_expired`・`operate required` はすぐ鍵をかけ、閲覧のみでも残さない。鍵がかかったら 7.6節の表の全部を捨てる | 単体（遷移の表の各行、捨てるものの表の各行）、S3・S8 |
| T25 | 登録を取り消された端末に中身が残る | 盗まれた端末を PC 側で外しても、開いていた本文が読める | 取り消し（403・`device revoked`）と、理由の分からない 1008・受信のあふれ・復号の失敗や形の違う通では、鍵をかけて中身を残さない（7.6節 E20・E21） | 単体、S19 |
| T26 | 回答のすり替え | つなぎ直しの間に一覧や下書きが変わり、送り直しで別の選択肢・別の PC に答える | 確定した回答を1つの値に固め、送り直しはそれをそのまま、同じ登録先にだけ送る（7.0節） | 単体（つなぎ直しの間に下書きと一覧を変えても、2回目に送るバイト列が1回目と同じ） |
| T27 | 鍵が合わない PC への認証のくり返し | 鍵を作り直した後や、PC 側で登録を入れ替えた後、アプリが 署名 → 断られる → 切断 → つなぎ直し をくり返し、認証の表示を出し続ける | `operate rejected` を受けた PC・鍵を作り直した後の PC には、同じ起動中は、自動で認証を出さない（7.6節 E12・E23。印は保存しない = 7.4節） | 単体、S15 |
| T28 | 古い署名の結果が、新しい認証を消す・鍵を作り直す | 認証中に裏へ回って戻ると、古い署名の「やめた」「鍵が無効」が後から返り、戻った後の認証の印が消える・鍵が作り直される | 署名の番号が違う結果は「無効になった」として、印・鍵・状態に何もしない（7.6節「自動の認証」） | 単体 |
| T29 | 登録し直した PC に、前の登録の回答・下書きが残る | 同じ PC を登録し直した後、前の登録の送信待ちが送られる・前の詳細が開いたまま | 置き換えで消える登録にも、PC を消したときと同じ片付けを1つの手順で行う（7.6節「PC を消す・置き換える」） | 単体 |
| T30 | 選んだファイルが、後から開いた別の画面へ渡る | 画面を開けなかった・すぐ閉じた後に、前の要求で選んだファイルが、開き直した画面へ送られる | 画面を開けずに終わったら（E14 の `.failed`・印なしで先に閉じた番号と同じ `screen_opened`・5秒以内の `screen_closed`・**応答より先に届いたデータが上限を超えた**。**「捨てる印」つきで解いた時は除く**: 「捨てる印」が付いた後に預かった物を持ったまま、条件がそろえば新しく開く。**手動で開く印が立っている間は、応答待ちでも預からない**）、待っているファイルと、大きさを送る予定を捨て、開き直すときに送り先の番号を進める。自動では開き直さない（7.6節「画面を開くとき」の (vi)） | 単体 |
| T31 | 別の判断待ちのメディアが開く | 同じ PC の2件の判断待ちが同じ `key` を持つ。取得の終わりと画面の切り替えが重なる | 取得元を1つの値にして、取得からビューアまで同じ値を渡す。置き場の鍵・期限は判断待ちの id を含めて引く（7.7節） | 単体 |
| T32 | 空の接続先・空の鍵・空の保存先で動き続ける | 鍵を読めない・保存先を作れないのに、空の値で接続・保存を続ける | 接続を作れなければ投げて E27、保存先を作れなければ起動のエラーの画面（4章・6.7節） | 単体、`AppTests` |
| T33 | 登録の保存に失敗して、前の登録も新しい登録も失う | 登録し直しの途中で保存が失敗する | 置き換え後の一覧を先に1回だけ保存し、成功してから前の登録を片付ける。失敗したら何も変えない（7.6節「PC を消す・置き換える」） | 単体（偽の保存が投げる） |
| T34 | 開き直す入口が消えて、画面を開けなくなる | 開けなかった PC の印が立ったまま、別のエラーで帯の文が置き換わる | 「開き直す」は帯の文ではなく、今見ている PC の印に結び付ける（6.7節の 10） | 単体 |
| T35 | 収録中に起動すると、中身が覆われずに出る | 収録・ミラーリングを始めてからアプリを起動する（状態の変化の知らせが来ない） | 窓の場面が決まった時に最初の値を渡すまで中身を出さない。覆いを外す条件は「前面にいる・収録の状態が『収録していない』」の1つ。不明は覆ったまま（7.1節） | 単体、`AppTests` |
| T36 | 閉じた HTML の規則の結果が、後のビューアに作用する | A の規則のコンパイルが、A を閉じて B を開いた後に返る | 閉じたら取り消す。結果は取得元で照合する（7.2節） | 単体、`AppTests` |
| T37 | 前の接続の本文が、接続を作れなくなった後も残る | 切れて閲覧のみで残した後、つなぎ直しの準備に失敗する | E27 は、②（1台の鍵）と同じ片付けを通す。本文・下書き・送った時の判断待ちの中身・**確定した回答の送信待ち**・詳細・メディアを消す（7.6節 E27） | 単体 |
| T38 | 端末の中の通知に、判断待ちの中身・PC 名・件数・コマンドが出る。通知から回答させる | ロック画面の通知を見る人が、判断の中身や PC 名を読む。通知から回答を送らせる | 通知の本文は固定の1文（「あとで確かめる時間です」）。入れるのは5つだけ（本文・音・カテゴリ・固定の識別子・時間の引き金）。ボタンは「開く」「もう10分後」で、回答・入力は無い。見出し・PC 名・件数は入れない（S2 で、通知の中身に入れない語を見る） | N1〜N4、S1〜S3 |

実装の後、この一覧をもとに、壊す側の目線でレビューする。**重大な指摘は直し、その指摘に当たる正式な試験（単体・Go との相互運用・UI テスト・`check-release.sh` のうち関わるもの）を流し直して通ってから合格にする**。直した指摘と流し直した試験は PR に書く。

レビューで特に見てほしい所: T14a・T14b（守りをすり抜けて端末を落とす・読ませる列が無いか。通す表に漏れが無いか）、T1・T24（鍵がかかった後にメモリに中身が残っていないか）、T23・T26（送り先と回答の取り違え）、T10（`WKWebView` の設定の抜け）、T14（応答の表が Go より緩くないか）、T17（差し込み口の囲い方の抜け）。
