// Command pairhelper は、走っている bridge の pair.sock につなぎ、ペアリングの QR の文字列を出し、
// 標準入力から受けた6桁で確定する、E2E の試験の助けの道具。bridge の処理は持たない（つなぐだけ）。
//
//	pairhelper --state <IKESU_PLUGIN_STATE_DIR> --name <PC の名前>
//
// 標準出力の1行目: {"qr":"…","fingerprint":"…"}（fingerprint は bridge の公開鍵の指紋）。
// 標準入力の1行目の6桁で確定し、結果を1行出して終わる: {"ok":…,"active":…,"device":"…"}。
// QR と6桁は、ログに出さない（呼び出し側が一時フォルダの中だけで扱う）。
package main

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"

	"github.com/kazuph/ikesu/internal/bridge/android"
)

func main() {
	os.Exit(run())
}

func run() int {
	state := flag.String("state", "", "bridge の状態フォルダ（IKESU_PLUGIN_STATE_DIR）")
	name := flag.String("name", "", "PC の名前")
	flag.Parse()
	if *state == "" || *name == "" {
		fmt.Fprintln(os.Stderr, "usage: pairhelper --state <dir> --name <PC の名前>")
		return 2
	}

	sess, err := android.RemotePairSession(*state)
	if err != nil {
		fmt.Fprintln(os.Stderr, "bridge につなげません:", err)
		return 1
	}
	defer sess.Close()

	qr, err := sess.Start(*name, android.Permissions)
	if err != nil {
		fmt.Fprintln(os.Stderr, "ペアリングを始められません:", err)
		return 1
	}
	fp, err := qrBridgeFingerprint(qr)
	if err != nil {
		fmt.Fprintln(os.Stderr, "QR の形が違います:", err)
		return 1
	}
	if err := emit(map[string]any{"qr": qr, "fingerprint": fp}); err != nil {
		return 1
	}

	in := bufio.NewScanner(os.Stdin)
	if !in.Scan() {
		fmt.Fprintln(os.Stderr, "6桁が来ないまま終わりました")
		return 1
	}
	code := strings.TrimSpace(in.Text())
	device, active, err := sess.Confirm(code)
	if err != nil {
		_ = emit(map[string]any{"ok": false, "error": err.Error()})
		return 1
	}
	if err := emit(map[string]any{"ok": device != "", "active": active, "device": device}); err != nil {
		return 1
	}
	return 0
}

// qrBridgeFingerprint は QR の bridge（bridge の公開鍵）から、画面に出る指紋を作る。
func qrBridgeFingerprint(qr string) (string, error) {
	var p struct {
		Bridge string `json:"bridge"`
	}
	if err := json.Unmarshal([]byte(qr), &p); err != nil {
		return "", err
	}
	pub, err := android.DecodeB64u(p.Bridge, -1)
	if err != nil {
		return "", err
	}
	return android.Fingerprint(pub), nil
}

func emit(v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	_, err = fmt.Fprintln(os.Stdout, string(b))
	return err
}
