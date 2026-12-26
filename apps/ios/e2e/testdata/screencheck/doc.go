// Package screencheck は、iOS アプリの代わりに、隔離した本物の中継・ikesu サーバー・bridge を相手にする
// E2E の試験（設計 9.3 の段3の確認。G2）を置く。
//
// 試験の相手（一時フォルダ・中継・PC A/B）は scripts ではなく apps/ios/e2e/run.sh が立てる。
// この試験は、環境変数 IKESU_IOS_E2E_ENV（run.sh が書いた env.json のパス）が無ければ飛ばす（ふだんの go test を落とさない）。
// 流し方は apps/ios/scripts/check.d/g2.sh。
//
// アプリの代わりの相手は、internal/bridge/android の公開の関数（Noise の握手・分割・AppTag・鍵の読み込み）だけを使い、
// bridge の処理は持たない。判断待ち・PC の画面の操作は run.sh の見張りへ命令を送って行う。
package screencheck
