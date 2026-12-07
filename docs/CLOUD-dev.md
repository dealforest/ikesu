# クラウド環境（Linux コンテナ）で ikesu を動かして直すための手順

2026-12-04 に Claude Code のクラウド環境（Ubuntu 系、root、Go 1.27、Node 22）で確かめた手順。
次にクラウドで作業する人（AI を含む）が、同じ準備をやり直さずに済むように残す。

## 1. 最初に入れるもの

```sh
apt-get update
apt-get install -y zsh openssh-client fish
# zsh の設定ファイルの確認で dpkg が止まったら
dpkg --force-confold --configure -a
```

zsh と ssh が無いと、シェルを起こすテスト（internal/server・tests/e2e など）の大半が落ちる。

## 2. ビルドと軽い確認

```sh
go build ./...
go test ./internal/<変えたパッケージ>/ -count=1
```

全テスト（通常）は約6分。race はまだ流していない。

## 3. 中継（apps/relay）と bridge を手元でつなぐ

Cloudflare の本番（workers.dev・api.cloudflare.com）はこの環境のネットワークから届かない。
代わりに wrangler dev（手元の workerd）で中継を立て、Go の bridge を本当につなぐ。

```sh
(cd apps/relay && npm ci && npx vitest run)   # 中継の単体試験
./scripts/relay-e2e.sh                        # 中継を立てて bridge とつなぐ試験（internal/bridge/android の RelayE2E）
KEEP=1 ./scripts/relay-e2e.sh                 # 試験の後も中継を残す
```

鍵は毎回作り直す。apps/relay/.dev.vars は使わない。

## 4. root ではなく一般ユーザーで流したいとき

一部のテスト（internal/session の TestClaudeQuestionCacheSkipsProjectWalkBetweenFullReads など）は root だと落ち、一般ユーザーでは通る。
反対に internal/guard は「guard のフォルダが自分のものでない」で落ちるので、一般ユーザーで流すときはリポジトリ・Go・モジュールキャッシュをそのユーザーの持ち物として複製する。

## 5. この環境で落ちていたテストと原因（2026-12-07 に調べ直した）

12/4 に原因不明だった6パッケージは、次のとおり。runtime・render・guard・tui・server は直して、通常と race の両方で通る。

| パッケージ | テスト | 原因と扱い |
|---|---|---|
| internal/runtime | TestPasteIsAcceptedOrRefusedWhole、TestPaintLinkScanStaysNearTheViewportOnAHugeLogicalLine | 今の main では通常・race とも通る。落ちたのは6パッケージを同時に流した重さで時間の上限を超えたとき |
| internal/render | TestKoiBrandGIFMatchesCheckedIn | 斜めを向いた鯉の回転で 0.5 ちょうどの丸めが、掛け算と足し算をまとめて計算する CPU（arm64）とそうでない CPU（amd64）で逆に転んでいた。向きの値を表にし、掛け算ごとに丸めて、どちらでも同じ絵になるようにした（docs/brand/koi.gif を作り直した） |
| internal/guard | TestBashRuntimeErrTrapListing | guard が `trap -P` を Bash 5.1 からあるものとして扱っていたが、実際は 5.3 から。5.1・5.2 では「その引数は無い」という Bash 本来の答えを返すように直した（本物の不具合） |
| internal/guard | TestBashRuntimeOrdinaryBashEnv | 試験が「/bin/bash は 3.2」と決めつけていた。Bash の版を尋ねて決めるようにした |
| internal/tui | TestGitActivityOneContentChangeAvoidsFullSnapshot ほか1件 | Linux ではファイルの状態を stat 全体で比べていたため、Git がファイルを読むだけで変わる最終アクセス時刻を「変更」と見て、全部を読み直していた。macOS と同じく ctime・大きさ・更新時刻で比べるようにした（本物の不具合） |
| internal/tui | TestRestoreFailuresStayInTheirPanesWithExistingWarnings | 一時フォルダの名前の長さ次第で折り返しが空白の位置に来ると、試験が行末の空白を消して読み、文字が詰まって見えていた。期待する文も同じ折り返しで読むようにした（まれな揺れ） |
| internal/tui | TestWorkspaceGitSlowRepositoryDoesNotBlockOtherUpdates | 止めた Git の子は消えていたが、このコンテナの PID 1 が回収しないためゾンビとして残っていた。試験でゾンビを「止まった」と数えるようにした |
| internal/server | TestDecisionWatchUpgradeWithPendingDelivery | 試験の偽の ssh が dash で動き、dash は最後のコマンドを exec しないため、止めても孫が出力を握り続けていた。偽の ssh で exec するようにした |
| tests/e2e | TestGuardMatchingPaneAllEntryPoints、TestGuardMatchingPaneCorruptMarkerFailsClosed、TestGuardMatchingPanePolicyMismatchFailsClosed、TestLostJobRecoveryAcrossHandoffAndDiagnosticFailures/unwritable-diagnostic | フォルダを書き込み禁止にして試すが、root は禁止を無視する。一般ユーザーで流すと通る（直していない） |

Android アプリ（SDK が無い）と mac-client（Swift）はこの環境ではビルドできない。
