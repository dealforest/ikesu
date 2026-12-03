package android

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type memTransport struct {
	mu      sync.Mutex
	hub     *MobileHub
	init    map[string]*NoiseInitiator
	inbox   map[string][]map[string]any
	closed  map[string]bool
	allowed [][]byte
}

func newMemTransport() *memTransport {
	return &memTransport{
		init:   make(map[string]*NoiseInitiator),
		inbox:  make(map[string][]map[string]any),
		closed: make(map[string]bool),
	}
}

func (m *memTransport) SetAllow(ids [][]byte) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.allowed = ids
}

func (m *memTransport) CloseConn(key string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.closed[key] = true
}

func (m *memTransport) SendData(key string, data []byte) bool {
	m.mu.Lock()
	init := m.init[key]
	m.mu.Unlock()
	if init == nil {
		return false
	}
	if init.tx == nil {
		if err := init.Finish(data); err != nil {
			return false
		}
		return true
	}
	pt, err := init.Decrypt(data)
	if err != nil {
		return false
	}
	asm := NewAssembler()
	raw, done, err := asm.Push(pt)
	if err != nil || !done {
		return true
	}
	var obj map[string]any
	if json.Unmarshal(raw, &obj) == nil {
		m.mu.Lock()
		m.inbox[key] = append(m.inbox[key], obj)
		m.mu.Unlock()
	}
	return true
}

func (m *memTransport) waitMsg(t *testing.T, key string, pred func(map[string]any) bool) map[string]any {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		m.mu.Lock()
		for _, msg := range m.inbox[key] {
			if pred(msg) {
				m.mu.Unlock()
				return msg
			}
		}
		m.mu.Unlock()
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for message on %s", key)
	return nil
}

type fakeScreen struct {
	id      int
	mu      sync.Mutex
	written [][]byte
	sizes   [][2]int
	closed  bool
}

func (f *fakeScreen) ID() int { return f.id }
func (f *fakeScreen) Write(data []byte) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.written = append(f.written, append([]byte(nil), data...))
}
func (f *fakeScreen) Resize(cols, rows int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.sizes = append(f.sizes, [2]int{cols, rows})
}
func (f *fakeScreen) Close() {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.closed = true
}

func TestPairingOperateScreenBeatAndMediaFetch(t *testing.T) {
	cfgDir := t.TempDir()
	kp, err := LoadNoiseKey(cfgDir)
	if err != nil {
		t.Fatal(err)
	}
	relay, err := SaveRelay(cfgDir, "wss://relay.example.com", "", nil)
	if err != nil {
		t.Fatal(err)
	}
	roomBytes, _ := DecodeB64u(relay.Room, 32)

	tr := newMemTransport()
	var fake *fakeScreen

	mediaPath := filepath.Join(cfgDir, "sample.png")
	// Note: cfgDir is unrelated to ~/.config/ikesu forbidden root because cfgDir is a temp dir.
	pngBytes := []byte("\x89PNG\r\n\x1a\nfake-png-body-123456")
	sampleFile := filepath.Join(t.TempDir(), "chart.png")
	if err := os.WriteFile(sampleFile, pngBytes, 0600); err != nil {
		t.Fatal(err)
	}
	_ = mediaPath

	baseNow := time.Date(2026, 12, 2, 7, 0, 0, 0, time.UTC)
	var nowMu sync.Mutex
	curNow := baseNow

	hub, err := NewMobileHub(HubOptions{
		ConfigDir:    cfgDir,
		NoiseKey:     kp,
		Relay:        relay,
		Transport:    tr,
		Now: func() time.Time {
			nowMu.Lock()
			defer nowMu.Unlock()
			return curNow
		},
		BeatInterval: 30 * time.Millisecond,
		IdleTimeout:  30 * time.Second,
		ServerAlive:  func(context.Context) bool { return true },
		OpenScreen: func(id, cols, rows int, selectionFile string, onData func(int, []byte), onExit func(ScreenExitInfo)) (ScreenHandle, error) {
			fake = &fakeScreen{id: id}
			return fake, nil
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer hub.Stop()
	tr.hub = hub

	// 1. Pair device via QR + 6-digit SAS code.
	p, err := hub.StartPairing("Mac Studio", Permissions)
	if err != nil {
		t.Fatal(err)
	}
	var qr struct {
		Pairing string `json:"pairing"`
		Secret  string `json:"secret"`
	}
	if err := json.Unmarshal([]byte(p.QR()), &qr); err != nil {
		t.Fatal(err)
	}
	pairingID, _ := DecodeB64u(qr.Pairing, 16)
	secret, _ := DecodeB64u(qr.Secret, 32)

	appNoiseKP, _ := GenerateStaticKeyPair()
	opPriv, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	opPubDER, _ := x509.MarshalPKIXPublicKey(&opPriv.PublicKey)
	opPubB64u := EncodeB64u(opPubDER)

	pairInit := NewNoiseInitiator(appNoiseKP, kp.PublicKey, roomBytes)
	tr.init["pair1"] = pairInit
	hub.OnOpen("pair1", "pair", pairingID)
	m1, _ := pairInit.WriteFirst(kp.PublicKey)
	hub.OnData("pair1", m1)

	pairMsg, _ := json.Marshal(map[string]any{
		"type":    "pair",
		"proof":   PairProof(secret, pairInit.Hash),
		"name":    "Pixel Test",
		"operate": opPubB64u,
	})
	pt, _ := EncodeMessage(json.RawMessage(pairMsg), func() uint32 { return 1 })
	ct, _ := pairInit.Encrypt(pt[0])
	hub.OnData("pair1", ct)

	sas := SASCode(secret, pairInit.Hash)
	dev, _, err := hub.ConfirmPairing(sas)
	if err != nil || dev == nil {
		t.Fatalf("ConfirmPairing = (%+v, %v)", dev, err)
	}
	pairedMsg := tr.waitMsg(t, "pair1", func(m map[string]any) bool { return m["type"] == "paired" })
	if pairedMsg["device"] != dev.Device {
		t.Fatalf("paired device mismatch: %v vs %s", pairedMsg["device"], dev.Device)
	}

	// 2. Connect as paired app, authenticate operate with P-256 signature.
	devIDBytes, _ := DecodeB64u(dev.Device, 16)
	appInit := NewNoiseInitiator(appNoiseKP, kp.PublicKey, roomBytes)
	tr.init["app1"] = appInit
	hub.OnOpen("app1", "app", devIDBytes)
	am1, _ := appInit.WriteFirst(kp.PublicKey)
	hub.OnData("app1", am1)
	tr.waitMsg(t, "app1", func(m map[string]any) bool { return m["type"] == "notice" })

	opBody := append([]byte("ikesu-operate/1"), byte(1))
	opBody = append(opBody, appInit.Hash...)
	digest := sha256.Sum256(opBody)
	sigDER, _ := ecdsa.SignASN1(rand.Reader, opPriv, digest[:])
	sendApp := func(v any) {
		pts, err := EncodeMessage(v, func() uint32 { return 99 })
		if err != nil {
			t.Fatal(err)
		}
		for _, p := range pts {
			enc, _ := appInit.Encrypt(p)
			hub.OnData("app1", enc)
		}
	}
	sendApp(map[string]any{
		"type":   "operate",
		"hashes": []string{EncodeB64u(appInit.Hash)},
		"sig":    EncodeB64u(sigDER),
	})
	tr.waitMsg(t, "app1", func(m map[string]any) bool { return m["type"] == "operate_ok" })
	beatMsg := tr.waitMsg(t, "app1", func(m map[string]any) bool {
		if m["type"] != "beat" {
			return false
		}
		n, _ := m["n"].(float64)
		return n >= 3
	})
	beat := int(beatMsg["n"].(float64))

	// 3. Open screen, test stale beat denial, screen_reply non-lease-extending behavior, valid input, and wrong screen -> screen_closed.
	sendApp(map[string]any{"type": "screen_open", "cols": 60, "rows": 24})
	opened := tr.waitMsg(t, "app1", func(m map[string]any) bool { return m["type"] == "screen_opened" })
	if opened["terminal_reply"] != true {
		t.Fatalf("expected screen_opened terminal_reply=true, got %v", opened["terminal_reply"])
	}
	scrID := int(opened["screen"].(float64))

	hub.mu.Lock()
	sess := hub.sessions["app1"]
	hub.mu.Unlock()
	if sess == nil {
		t.Fatal("missing app1 session")
	}
	sess.mu.Lock()
	untilBefore := sess.untilMS
	sess.mu.Unlock()

	nowMu.Lock()
	curNow = baseNow.Add(5 * time.Second)
	nowMu.Unlock()

	// Disallowed keystrokes on screen_reply are silently dropped.
	sendApp(map[string]any{"type": "screen_reply", "screen": scrID, "beat": beat, "data": base64.StdEncoding.EncodeToString([]byte("ls\r"))})
	// Allowed CSI 16t reply on screen_reply is written WITHOUT extending inactivity lease.
	replyBytes := []byte("\x1b[6;32;16t")
	sendApp(map[string]any{"type": "screen_reply", "screen": scrID, "beat": beat, "data": base64.StdEncoding.EncodeToString(replyBytes)})
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		fake.mu.Lock()
		n := len(fake.written)
		fake.mu.Unlock()
		if n > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	fake.mu.Lock()
	if len(fake.written) != 1 || string(fake.written[0]) != string(replyBytes) {
		fake.mu.Unlock()
		t.Fatalf("expected only allowed reply written, got %v", fake.written)
	}
	fake.mu.Unlock()
	sess.mu.Lock()
	untilAfterReply := sess.untilMS
	sess.mu.Unlock()
	if untilAfterReply != untilBefore {
		t.Fatalf("screen_reply extended inactivity lease: %d -> %d", untilBefore, untilAfterReply)
	}

	sendApp(map[string]any{"type": "screen_input", "screen": scrID, "beat": 0, "data": base64.StdEncoding.EncodeToString([]byte("old"))})
	errMsg := tr.waitMsg(t, "app1", func(m map[string]any) bool { return m["type"] == "error" })
	if errMsg["message"] != "stale beat" {
		t.Fatalf("expected stale beat, got %v", errMsg)
	}

	sendApp(map[string]any{"type": "screen_input", "screen": scrID, "beat": beat, "data": base64.StdEncoding.EncodeToString([]byte("ls\r"))})
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		fake.mu.Lock()
		n := len(fake.written)
		fake.mu.Unlock()
		if n > 1 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if len(fake.written) != 2 || string(fake.written[1]) != "ls\r" {
		t.Fatalf("screen written = %v", fake.written)
	}
	sess.mu.Lock()
	untilAfterInput := sess.untilMS
	sess.mu.Unlock()
	if untilAfterInput <= untilBefore {
		t.Fatalf("expected user screen_input to extend lease: before=%d after=%d", untilBefore, untilAfterInput)
	}

	// Wrong screen ID returns screen_closed notification (fix from PR #259!).
	wrongID := scrID + 42
	sendApp(map[string]any{"type": "screen_input", "screen": wrongID, "beat": beat, "data": base64.StdEncoding.EncodeToString([]byte("x"))})
	tr.waitMsg(t, "app1", func(m map[string]any) bool {
		if m["type"] != "screen_closed" {
			return false
		}
		s, _ := m["screen"].(float64)
		return int(s) == wrongID
	})

	// 4. Fetch local media with SHA-256 verification.
	sendApp(map[string]any{"type": "media_fetch", "request_id": "req1", "path": sampleFile})
	endMsg := tr.waitMsg(t, "app1", func(m map[string]any) bool { return m["type"] == "media_end" && m["request_id"] == "req1" })
	if endMsg["sha256"] != SHA256Hex(pngBytes) {
		t.Fatalf("sha256 mismatch: %v", endMsg["sha256"])
	}

	// 5. Revoke disconnects active app session on ReloadDevices.
	// 2b. Reconnecting from the same paired device evicts the older session via CloseConn
	// so half-open mobile sockets cannot fill up the relay's MAX_APPS slots.
	appInit2 := NewNoiseInitiator(appNoiseKP, kp.PublicKey, roomBytes)
	tr.init["app2"] = appInit2
	hub.OnOpen("app2", "app", devIDBytes)
	am2, _ := appInit2.WriteFirst(kp.PublicKey)
	hub.OnData("app2", am2)
	tr.waitMsg(t, "app2", func(m map[string]any) bool { return m["type"] == "notice" })
	if !tr.closed["app1"] {
		t.Fatal("expected older session app1 to be evicted when same device reconnects as app2")
	}

	if ok, err := RevokeDevice(cfgDir, dev.Device); err != nil || !ok {
		t.Fatalf("RevokeDevice = (%v, %v)", ok, err)
	}
	hub.ReloadDevices()
	if !tr.closed["app2"] {
		t.Fatal("expected revoked device connection closed")
	}
}

func TestMediaFetchBlocksSensitiveRootsAndSymlinks(t *testing.T) {
	home := t.TempDir()
	sshDir := filepath.Join(home, ".ssh")
	if err := os.MkdirAll(sshDir, 0700); err != nil {
		t.Fatal(err)
	}
	secretPNG := filepath.Join(sshDir, "id.png")
	if err := os.WriteFile(secretPNG, []byte("secret"), 0600); err != nil {
		t.Fatal(err)
	}
	linkPath := filepath.Join(home, "innocent.png")
	if err := os.Symlink(secretPNG, linkPath); err != nil {
		t.Fatal(err)
	}
	if _, err := ResolveLocalMediaPath(linkPath, home); err == nil {
		t.Fatal("expected symlink into .ssh to be blocked")
	}
	if p, err := NormalizeMediaInputPath("~/ok.png", home); err != nil || p != filepath.Join(home, "ok.png") {
		t.Fatalf("NormalizeMediaInputPath(~) = (%q, %v)", p, err)
	}
}

func TestNestedClientConfigAndHandAddAndRelay(t *testing.T) {
	cfg := NestedClientConfig("[keys]\ntoggle_sidebar = \"ctrl+b\"\n")
	if !strings.Contains(cfg, "allow_nested = true") ||
		!strings.Contains(cfg, "native_menus = true") ||
		!strings.Contains(cfg, "sidebar_start_collapsed = true") ||
		!strings.Contains(cfg, `sidebar_collapsed_mode = "hidden"`) ||
		!strings.Contains(cfg, `"f12"`) {
		t.Fatalf("unexpected NestedClientConfig:\n%s", cfg)
	}

	dir := t.TempDir()
	if _, err := SaveRelay(dir, "wss://relay.example.com/", "", nil); err != nil {
		t.Fatal(err)
	}
	appKP, _ := GenerateStaticKeyPair()
	opPriv, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	opDER, _ := x509.MarshalPKIXPublicKey(&opPriv.PublicKey)
	res, err := AddDeviceByHand(dir, "Pixel", EncodeB64u(appKP.PublicKey), EncodeB64u(opDER), "Air-3", nil)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(res.Link, `"kind":"ikesu-link"`) || len(strings.Split(res.BridgeFingerprint, ":")) != 8 {
		t.Fatalf("unexpected AddDeviceByHand result: %+v", res)
	}
	_ = net.ErrClosed
	_ = bytes.Equal
}
