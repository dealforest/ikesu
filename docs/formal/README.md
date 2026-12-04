# 形式検証（TLA+）

ikesu の中で、順番やタイミングで壊れやすい部分を TLA+ で書き、TLC で全部の状態を調べる。

```
scripts/tlc.sh                 # docs/formal の全ての .cfg を調べる
scripts/tlc.sh docs/formal/relay-slots/new-two-phones.cfg
```

- `scripts/tlc.sh` は tla2tools 1.8.0 を取得し、sha256 を確かめてから使う。Java 11 以上が必要。
- 各 `.cfg` の `\* Expected:` の行に、期待する結果（`no error` か `VIOLATED`）を書く。TLC の結果がこの行と違うと失敗する。直して違反が消えたら、`.cfg` の期待も直す。
- CI（`.github/workflows/ci.yml` の `formal`）が毎回これを動かす。

## relay-slots: 中継の枠（MAX_APPS=4）

`apps/relay/src/room.js` の1部屋に入れるアプリ接続の枠と、bridge が同じ端末の古い接続を切る処理（`internal/bridge/android`）を表す。

| 設定 | 何を表すか | 結果 |
|---|---|---|
| `old-one-phone.cfg` | PR #286 より前。スマホ1台がつなぎ直しを繰り返す | 違反（13手）。2026-12-04 朝の 429 と同じ |
| `new-two-phones.cfg` | PR #286 の後。スマホ2台 | 違反なし（約31万状態） |
| `new-four-phones.cfg` | PR #286 の後。スマホ4台（= MAX_APPS） | 違反（未解決） |

`new-four-phones` の違反: 1台の唯一の接続が「半開き」（スマホは回線が切れて忘れたが、中継はまだ持っている）になると、その接続より新しい同じ端末の接続がないので、bridge はそれを古い接続として切れない。残りの3台が枠を埋めていると、その1台はつなぎ直せない。モデルは Cloudflare 側の接続のタイムアウトを含まないため、実際にはタイムアウトで閉じるまでの間の締め出しになる。直し方の候補は、アプリ接続に ping を送り、応答のない接続を中継が数えないようにすること。

`NoStableLockout` は「接続を持たない端末があり、枠が埋まっていて、bridge にも中継にも枠を空ける手がない」状態が起きないことを表す。
