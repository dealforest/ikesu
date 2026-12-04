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

## 5. この環境で落ちるテスト（2026-12-04 時点、原因は未確認のものを含む）

| パッケージ | テスト | 見えたこと |
|---|---|---|
| internal/runtime | TestPasteIsAcceptedOrRefusedWhole | 空きより大きい貼り付けが一部だけ受け付けられた（8376824 → 8380932） |
| internal/render | TestKoiBrandGIFMatchesCheckedIn | 作り直した koi.gif が docs/brand/koi.gif と 38 バイト違う |
| internal/guard | TestBashRuntimeOrdinaryBashEnv ほか | Homebrew の bash が無い、root でないとフォルダの持ち主の確認で落ちる |
| internal/tui | TestGitActivityOneContentChangeAvoidsFullSnapshot ほか2件 | 1件の変更で 113 件全部を読み直した、最初の状態が静かにならない |
| internal/server | TestDecisionWatchUpgradeWithPendingDelivery、Claude の PTY 試験 | PTY の条件に届かない |
| tests/e2e | TestGuardMatchingPaneAllEntryPoints ほか2件 | 印が無いペインを guard が「一致」と判定した、ジョブの監視が消えた |

Android アプリ（SDK が無い）と mac-client（Swift）はこの環境ではビルドできない。
