# 守りの試験の材料（real-screen.bin）

本物の ikesu の画面の出力を、`check.sh g2 --refresh` で採った（採った日: 2026-12-26）。

- 採り方: `apps/ios/e2e/testdata/screencheck` の `TestCaptureRealOutput`。列 80・行 24 の画面に、日本語・色・リンク・Kitty の画像・clear・メニューを通し、届いた順の出力をつないだ物（512 KB まで）。
- 確かめ: 利用者の名前・ホスト名・ふだんの HOME が、生のバイトと OSC 7767 の中身の両方に無いこと（試験が確かめる）。
- 材料に入った種類:
  - SGR（色）: 入っている
  - OSC 8（リンク）: 入っている
  - Kitty 画像: 入っていない
  - OSC 7767: 入っている
  - 日本語: 入っている
