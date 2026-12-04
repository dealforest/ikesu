package android

// 実物の中継（apps/relay を wrangler dev で動かしたもの）と、この bridge を本当につなぐ試験。
// IKESU_RELAY_E2E_URL（例 ws://127.0.0.1:8787）と IKESU_RELAY_E2E_KEY（中継の RELAY_KEY）が
// 両方あるときだけ動く。普段の go test では飛ばす。
// 流し方は scripts/relay-e2e.sh（中継の起動から片付けまでをまとめている）。

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

type relayE2E struct {
	t      *testing.T
	cfgDir string
	relay  RelayConfig
	kp     StaticKeyPair
	rt     *MobileRuntime
	logMu  sync.Mutex
	logs   []string
}

func newRelayE2E(t *testing.T) *relayE2E {
	t.Helper()
	url := os.Getenv("IKESU_RELAY_E2E_URL")
	key := os.Getenv("IKESU_RELAY_E2E_KEY")
	if url == "" || key == "" {
		t.Skip("IKESU_RELAY_E2E_URL と IKESU_RELAY_E2E_KEY が無いので飛ばす（scripts/relay-e2e.sh で流す）")
	}
	keyBytes, err := DecodeB64u(key, 32)
	if err != nil {
		t.Fatalf("IKESU_RELAY_E2E_KEY: %v", err)
	}
	e := &relayE2E{t: t, cfgDir: t.TempDir()}
	// 部屋は試験ごとに新しく作る（空の room を渡すと SaveRelay が作る）。
	e.relay, err = SaveRelay(e.cfgDir, url, "", keyBytes)
	if err != nil {
		t.Fatal(err)
	}
	e.kp, err = LoadNoiseKey(e.cfgDir)
	if err != nil {
		t.Fatal(err)
	}
	return e
}

func (e *relayE2E) log(msg string) {
	e.logMu.Lock()
	defer e.logMu.Unlock()
	e.logs = append(e.logs, msg)
}

func (e *relayE2E) waitLog(sub string, d time.Duration) {
	e.t.Helper()
	deadline := time.Now().Add(d)
	for time.Now().Before(deadline) {
		e.logMu.Lock()
		for _, l := range e.logs {
			if strings.Contains(l, sub) {
				e.logMu.Unlock()
				return
			}
		}
		e.logMu.Unlock()
		time.Sleep(20 * time.Millisecond)
	}
	e.logMu.Lock()
	defer e.logMu.Unlock()
	e.t.Fatalf("bridge のログに %q が出なかった: %q", sub, e.logs)
}

// startBridge は本番と同じ StartMobile（devices.json の監視つき）で bridge を中継へつなぐ。
func (e *relayE2E) startBridge() {
	e.t.Helper()
	rt, err := StartMobile(HubOptions{
		ConfigDir:   e.cfgDir,
		Log:         e.log,
		ServerAlive: func(context.Context) bool { return true },
	}, "", false, 50*time.Millisecond)
	if err != nil {
		e.t.Fatal(err)
	}
	if rt == nil {
		e.t.Fatal("relay.json があるのに StartMobile が何も起動しなかった")
	}
	e.rt = rt
	e.t.Cleanup(rt.Stop)
	e.waitLog("中継につながりました", 10*time.Second)
}

func (e *relayE2E) addDevice(name string) (DeviceRecord, StaticKeyPair) {
	e.t.Helper()
	appKP, err := GenerateStaticKeyPair()
	if err != nil {
		e.t.Fatal(err)
	}
	id := make([]byte, 16)
	copy(id, []byte(name+"-device-id-pad"))
	opPriv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		e.t.Fatal(err)
	}
	opDER, err := x509.MarshalPKIXPublicKey(&opPriv.PublicKey)
	if err != nil {
		e.t.Fatal(err)
	}
	dev, err := AddDevice(e.cfgDir, DeviceRecord{
		Device:      EncodeB64u(id),
		NoisePub:    EncodeB64u(appKP.PublicKey),
		OperatePub:  EncodeB64u(opDER),
		Name:        name,
		Permissions: []string{"notify"},
		Created:     time.Now().UTC().Format(time.RFC3339),
	})
	if err != nil {
		e.t.Fatal(err)
	}
	return dev, appKP
}

// appConn はスマホのアプリの代わりに、中継へ app としてつなぐ。
type appConn struct {
	ws   *websocket.Conn
	init *NoiseInitiator
	asm  *Assembler
}

var errRelayStatus = errors.New("中継が接続を断った")

func (e *relayE2E) dialApp(ctx context.Context, dev DeviceRecord) (*websocket.Conn, int, error) {
	devID, _ := DecodeB64u(dev.Device, 16)
	u := e.relay.URL + "/v1/app/" + e.relay.Room + "/" + dev.Device
	ws, resp, err := websocket.Dial(ctx, u, &websocket.DialOptions{
		HTTPHeader: http.Header{"Authorization": []string{"IKESU-RELAY " + AppTag(e.relay, devID)}},
	})
	status := 0
	if resp != nil {
		status = resp.StatusCode
	}
	if err != nil {
		return nil, status, errors.Join(errRelayStatus, err)
	}
	return ws, status, nil
}

// connectApp は中継につなぎ、Noise IK の握手を済ませて最初の notice を受けるまで進める。
func (e *relayE2E) connectApp(ctx context.Context, dev DeviceRecord, appKP StaticKeyPair) (*appConn, map[string]any, error) {
	ws, _, err := e.dialApp(ctx, dev)
	if err != nil {
		return nil, nil, err
	}
	roomBytes, _ := DecodeB64u(e.relay.Room, 32)
	a := &appConn{ws: ws, init: NewNoiseInitiator(appKP, e.kp.PublicKey, roomBytes), asm: NewAssembler()}
	first, err := a.init.WriteFirst(e.kp.PublicKey)
	if err != nil {
		return nil, nil, err
	}
	if err := ws.Write(ctx, websocket.MessageBinary, first); err != nil {
		return nil, nil, err
	}
	_, reply, err := ws.Read(ctx)
	if err != nil {
		return nil, nil, err
	}
	if err := a.init.Finish(reply); err != nil {
		return nil, nil, err
	}
	msg, err := a.readUntil(ctx, func(m map[string]any) bool { return m["type"] == "notice" })
	return a, msg, err
}

func (a *appConn) readUntil(ctx context.Context, pred func(map[string]any) bool) (map[string]any, error) {
	for {
		_, data, err := a.ws.Read(ctx)
		if err != nil {
			return nil, err
		}
		pt, err := a.init.Decrypt(data)
		if err != nil {
			return nil, err
		}
		raw, done, err := a.asm.Push(pt)
		if err != nil {
			return nil, err
		}
		if !done {
			continue
		}
		var m map[string]any
		if json.Unmarshal(raw, &m) == nil && pred(m) {
			return m, nil
		}
	}
}

func TestRelayE2EAppReceivesNotice(t *testing.T) {
	e := newRelayE2E(t)
	dev, appKP := e.addDevice("pixel")
	e.startBridge()

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	a, notice, err := e.connectApp(ctx, dev, appKP)
	if err != nil {
		t.Fatalf("アプリとしてつないで notice を受けられなかった: %v", err)
	}
	defer a.ws.CloseNow()
	if notice["type"] != "notice" {
		t.Fatalf("notice が来なかった: %v", notice)
	}
}

func TestRelayE2EUnknownDeviceRejectedByAllowList(t *testing.T) {
	e := newRelayE2E(t)
	e.addDevice("pixel")
	e.startBridge()
	// 一覧に無い端末（タグは正しい）は中継が 403 で断る。許可一覧が届くまで少し待つ。
	other := DeviceRecord{Device: EncodeB64u([]byte("stranger-device!"))}
	deadline := time.Now().Add(5 * time.Second)
	for {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		ws, status, err := e.dialApp(ctx, other)
		cancel()
		if err != nil && status == http.StatusForbidden {
			return
		}
		if ws != nil {
			ws.CloseNow()
		}
		if time.Now().After(deadline) {
			t.Fatalf("一覧に無い端末が断られなかった: status=%d err=%v", status, err)
		}
		time.Sleep(100 * time.Millisecond)
	}
}

// スマホが電波の切り替えなどで古い接続を閉じないまま、つなぎ直しを繰り返す場合。
// 古い接続は読み書きをやめるだけで閉じない（中継からの close にも応えない）。
// 中継の app の枠（MAX_APPS=4）を古い接続が埋めて 429 で断られないことを確かめる。
func TestRelayE2EHalfOpenReconnectsDoNotExhaustSlots(t *testing.T) {
	e := newRelayE2E(t)
	dev, appKP := e.addDevice("pixel")
	e.startBridge()

	var stale []*websocket.Conn
	t.Cleanup(func() {
		for _, ws := range stale {
			ws.CloseNow()
		}
	})
	for i := 0; i < 8; i++ {
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		a, _, err := e.connectApp(ctx, dev, appKP)
		cancel()
		if err != nil {
			t.Fatalf("%d 回目のつなぎ直しが失敗した（古い接続が枠を埋めている疑い）: %v", i+1, err)
		}
		// 以後この接続は読まない＝close の返事もしない（応答しないスマホの代わり）。
		stale = append(stale, a.ws)
	}
}

// bridge は 25 秒ごとに WebSocket の ping を送り、pong が2回続けて来ないと中継へつなぎ直す。
// 中継（Hibernation API の Durable Object）が ping に pong で応えることを、間隔を縮めて確かめる。
func TestRelayE2EBridgePingGetsPong(t *testing.T) {
	e := newRelayE2E(t)
	c := NewRelayClient(e.relay, e.log)
	c.PingInterval = 100 * time.Millisecond
	c.Start()
	t.Cleanup(c.Stop)
	e.waitLog("中継につながりました", 10*time.Second)
	time.Sleep(1500 * time.Millisecond)
	e.logMu.Lock()
	defer e.logMu.Unlock()
	for _, l := range e.logs {
		if strings.Contains(l, "pong") || strings.Contains(l, "中継のエラー") {
			t.Fatalf("ping の間に中継との接続が切れた: %q", e.logs)
		}
	}
}
