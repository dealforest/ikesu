package screencheck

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
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/kazuph/ikesu/internal/bridge/android"
)

// 環境（run.sh が書いた env.json）。鍵・QR・6桁はここに無い。
type envFile struct {
	Dir    string             `json:"dir"`
	Relay  string             `json:"relay"`
	HTTP   string             `json:"http"`
	Run    string             `json:"run"`
	Bin    string             `json:"bin"`
	PCs    map[string]pcPaths `json:"pcs"`
	Forbid []string           `json:"forbid"`
}

type pcPaths struct {
	Home   string `json:"home"`
	State  string `json:"state"`
	Config string `json:"config"`
}

// loadEnv は env.json を読む。環境が無ければ飛ばす（ふだんの go test と CI を落とさない）。
func loadEnv(t *testing.T) *envFile {
	t.Helper()
	path := os.Getenv("IKESU_IOS_E2E_ENV")
	if path == "" {
		t.Skip("IKESU_IOS_E2E_ENV が無いので飛ばす（apps/ios/scripts/check.d/g2.sh で流す）")
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("env.json を読めない: %v", err)
	}
	var e envFile
	if err := json.Unmarshal(raw, &e); err != nil {
		t.Fatalf("env.json の形が違う: %v", err)
	}
	return &e
}

// run は run.sh の見張りへ命令を1つ送る（IKESU_E2E_DIR だけを渡す）。
func (e *envFile) run(args ...string) (string, error) {
	cmd := exec.Command(e.Run, args...)
	cmd.Env = []string{"PATH=" + os.Getenv("PATH"), "IKESU_E2E_DIR=" + e.Dir}
	out, err := cmd.Output()
	return strings.TrimSpace(string(out)), err
}

func (e *envFile) do(t *testing.T, args ...string) string {
	t.Helper()
	out, err := e.run(append([]string{"--do"}, args...)...)
	if err != nil {
		t.Fatalf("見張りの命令 %v が失敗: %v", args, err)
	}
	return out
}

// reset は PC A・B を作り直す（前の試験の判断待ち・登録・ファイルを残さない）。
func (e *envFile) reset(t *testing.T) {
	t.Helper()
	start := time.Now()
	e.do(t, "reset")
	t.Logf("reset: %v", time.Since(start).Round(time.Millisecond))
}

// waitUntil は状態を見て待つ（時間だけの sleep で合否を決めない）。
func waitUntil(d time.Duration, done func() bool) bool {
	deadline := time.Now().Add(d)
	for {
		if done() {
			return true
		}
		if time.Now().After(deadline) {
			return false
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// device はアプリの代わりの端末。鍵は試験の中だけで作る。
type device struct {
	name  string
	pc    string
	noise android.StaticKeyPair
	op    *ecdsa.PrivateKey
	id    []byte
	idB64 string
}

// register は端末の鍵を作り、PC に `devices add` で登録する（鍵の1行を見張りに渡す）。
func (e *envFile) register(t *testing.T, pc, name string) *device {
	t.Helper()
	noise, err := android.GenerateStaticKeyPair()
	if err != nil {
		t.Fatal(err)
	}
	op, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKIXPublicKey(&op.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	line, err := json.Marshal(map[string]any{
		"v": 1, "kind": "ikesu-device", "name": name,
		"noise": android.EncodeB64u(noise.PublicKey), "operate": android.EncodeB64u(der),
	})
	if err != nil {
		t.Fatal(err)
	}
	e.do(t, "devices-add", pc, string(line))
	devs, err := android.LoadDevices(e.PCs[pc].Config)
	if err != nil {
		t.Fatal(err)
	}
	for _, d := range devs {
		if d.Name == name {
			id, err := android.DecodeB64u(d.Device, 16)
			if err != nil {
				t.Fatal(err)
			}
			return &device{name: name, pc: pc, noise: noise, op: op, id: id, idB64: d.Device}
		}
	}
	t.Fatalf("登録した端末 %s が PC %s の一覧に無い", name, pc)
	return nil
}

// peer はアプリの代わりに中継へつないだ相手。読み取りは専用の goroutine が行い、受けた物を inbox に積む。
type peer struct {
	t      *testing.T
	dev    *device
	ws     *websocket.Conn
	init   *android.NoiseInitiator
	asm    *android.Assembler
	seq    uint32
	mu     sync.Mutex
	inbox  []map[string]any
	beat   int
	closed bool
}

// connect は中継へつなぎ、Noise IK の握手を済ませ、notice を受けるまで待つ。
// 端末の登録が bridge に届くまで、断られる間は何度でもつなぎ直す（状態を見る）。
func (e *envFile) connect(t *testing.T, dev *device) *peer {
	t.Helper()
	cfg := e.PCs[dev.pc].Config
	var p *peer
	ok := waitUntil(20*time.Second, func() bool {
		var err error
		p, err = dialPeer(t, cfg, dev)
		if err != nil {
			time.Sleep(200 * time.Millisecond) // 断られた後は少し間をあける（つなぎ直しの連打をしない）
		}
		return err == nil
	})
	if !ok {
		t.Fatalf("端末 %s を PC %s の中継につなげない", dev.name, dev.pc)
	}
	t.Cleanup(func() { p.ws.CloseNow() })
	if !p.waitFor(10*time.Second, func(m map[string]any) bool { return m["type"] == "notice" }) {
		t.Fatalf("notice が来なかった")
	}
	return p
}

func dialPeer(t *testing.T, cfg string, dev *device) (*peer, error) {
	relay, err := android.LoadRelay(cfg)
	if err != nil || relay == nil {
		return nil, fmt.Errorf("relay.json: %v", err)
	}
	bridge, err := android.LoadNoiseKey(cfg)
	if err != nil {
		return nil, err
	}
	room, err := android.DecodeB64u(relay.Room, 32)
	if err != nil {
		return nil, err
	}
	url := relay.URL + "/v1/app/" + relay.Room + "/" + dev.idB64
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	ws, resp, err := websocket.Dial(ctx, url, &websocket.DialOptions{
		HTTPHeader: http.Header{"Authorization": []string{"IKESU-RELAY " + android.AppTag(*relay, dev.id)}},
	})
	if err != nil {
		if resp != nil {
			_ = resp.Body.Close()
		}
		return nil, err
	}
	init := android.NewNoiseInitiator(dev.noise, bridge.PublicKey, room)
	first, err := init.WriteFirst(bridge.PublicKey)
	if err != nil {
		ws.CloseNow()
		return nil, err
	}
	if err := ws.Write(ctx, websocket.MessageBinary, first); err != nil {
		ws.CloseNow()
		return nil, err
	}
	_, reply, err := ws.Read(ctx)
	if err != nil {
		ws.CloseNow()
		return nil, err
	}
	if err := init.Finish(reply); err != nil {
		ws.CloseNow()
		return nil, err
	}
	p := &peer{t: t, dev: dev, ws: ws, init: init, asm: android.NewAssembler()}
	go p.readLoop()
	return p, nil
}

func (p *peer) readLoop() {
	for {
		_, data, err := p.ws.Read(context.Background())
		if err != nil {
			p.mu.Lock()
			p.closed = true
			p.mu.Unlock()
			return
		}
		pt, err := p.init.Decrypt(data)
		if err != nil {
			p.mu.Lock()
			p.closed = true
			p.mu.Unlock()
			return
		}
		raw, done, err := p.asm.Push(pt)
		if err != nil || !done {
			continue
		}
		var m map[string]any
		if json.Unmarshal(raw, &m) != nil {
			continue
		}
		p.mu.Lock()
		p.inbox = append(p.inbox, m)
		if m["type"] == "beat" {
			if n, ok := m["n"].(float64); ok {
				p.beat = int(n)
			}
		}
		p.mu.Unlock()
	}
}

// isClosed は、接続が切れたかを返す。
func (p *peer) isClosed() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.closed
}

// count は、今まで受けた数を返す（ここから後に来た物を見るため）。
func (p *peer) count() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.inbox)
}

// waitFor は、from 以降に届いた物の中で pred が真になる物を待つ（届いた物の一覧を見る）。
func (p *peer) waitFor(d time.Duration, pred func(map[string]any) bool) bool {
	_, ok := p.waitMsg(d, 0, pred)
	return ok
}

func (p *peer) waitMsg(d time.Duration, from int, pred func(map[string]any) bool) (map[string]any, bool) {
	var found map[string]any
	ok := waitUntil(d, func() bool {
		p.mu.Lock()
		defer p.mu.Unlock()
		for i := from; i < len(p.inbox); i++ {
			if pred(p.inbox[i]) {
				found = p.inbox[i]
				return true
			}
		}
		return p.closed
	})
	return found, ok && found != nil
}

func typeIs(name string) func(map[string]any) bool {
	return func(m map[string]any) bool { return m["type"] == name }
}

// send は、アプリのメッセージを Noise で包んで送る（分割は android の EncodeMessage）。
func (p *peer) send(v map[string]any) {
	p.t.Helper()
	parts, err := android.EncodeMessage(v, func() uint32 { p.seq++; return p.seq })
	if err != nil {
		p.t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	for _, part := range parts {
		ct, err := p.init.Encrypt(part)
		if err != nil {
			p.t.Fatal(err)
		}
		if err := p.ws.Write(ctx, websocket.MessageBinary, ct); err != nil {
			p.t.Fatalf("送れない: %v", err)
		}
	}
}

// operate は、握手の hash に署名して操作を始める（pairing.go の VerifyOperate と同じ形）。
func (p *peer) operate(t *testing.T) {
	t.Helper()
	h := p.init.Hash
	msg := append([]byte("ikesu-operate/1"), byte(1))
	msg = append(msg, h...)
	digest := sha256.Sum256(msg)
	sig, err := ecdsa.SignASN1(rand.Reader, p.dev.op, digest[:])
	if err != nil {
		t.Fatal(err)
	}
	p.send(map[string]any{"type": "operate", "hashes": []string{android.EncodeB64u(h)}, "sig": android.EncodeB64u(sig)})
	if !p.waitFor(10*time.Second, typeIs("operate_ok")) {
		t.Fatalf("operate_ok が来ない")
	}
}

// openScreen は画面を開き、開いた画面の番号を返す。
func (p *peer) openScreen(t *testing.T, cols, rows int) int {
	t.Helper()
	p.send(map[string]any{"type": "screen_open", "cols": cols, "rows": rows})
	m, ok := p.waitMsg(15*time.Second, 0, typeIs("screen_opened"))
	if !ok {
		t.Fatalf("screen_opened が来ない")
	}
	return int(m["screen"].(float64))
}

// screenBytes は、画面 id の出力を届いた順につないだ物。
func (p *peer) screenBytes(id int) []byte {
	p.mu.Lock()
	defer p.mu.Unlock()
	var out []byte
	for _, m := range p.inbox {
		if m["type"] != "screen_data" || int(m["screen"].(float64)) != id {
			continue
		}
		b, err := base64.StdEncoding.DecodeString(m["data"].(string))
		if err == nil {
			out = append(out, b...)
		}
	}
	return out
}

func (p *peer) waitScreen(id int, want string, d time.Duration) bool {
	return waitUntil(d, func() bool { return bytes.Contains(p.screenBytes(id), []byte(want)) })
}

// currentBeat は、最後に受けた beat の n を、鍵を取って返す（p.beat を読むのは、ここを通す）。
func (p *peer) currentBeat() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.beat
}

// input は画面へ打つ（PC の画面の入力。beat は最後に受けた値）。
func (p *peer) input(id int, data string) {
	beat := p.currentBeat()
	p.send(map[string]any{"type": "screen_input", "screen": id, "beat": beat,
		"data": base64.StdEncoding.EncodeToString([]byte(data))})
}

// waitFileHas は、PC の HOME のファイルに want が入るのを待つ（PC 側で確かめる）。
func waitFileHas(path, want string, d time.Duration) bool {
	return waitUntil(d, func() bool {
		b, err := os.ReadFile(path)
		return err == nil && strings.Contains(string(b), want)
	})
}

// pendingID は、PC の判断待ちの中で見出しが title の物の id を返す。
func (e *envFile) pendingID(t *testing.T, pc, title string) string {
	t.Helper()
	out := e.do(t, "list", pc)
	for _, line := range strings.Split(out, "\n") {
		f := strings.SplitN(line, "\t", 2)
		if len(f) == 2 && f[0] == title {
			return f[1]
		}
	}
	t.Fatalf("PC %s に判断待ち %q が無い", pc, title)
	return ""
}

// ---- 試験 ----

// TestScreenOpens: 80×24 の screen_open に screen_opened が来る。
func TestScreenOpens(t *testing.T) {
	e := loadEnv(t)
	e.reset(t)
	dev := e.register(t, "A", "pixel")
	p := e.connect(t, dev)
	p.operate(t)
	p.send(map[string]any{"type": "screen_open", "cols": 80, "rows": 24})
	m, ok := p.waitMsg(15*time.Second, 0, typeIs("screen_opened"))
	if !ok {
		t.Fatal("screen_opened が来ない")
	}
	if m["cols"].(float64) != 80 || m["rows"].(float64) != 24 {
		t.Fatalf("大きさが違う: %v", m)
	}
}

// TestScreenShowsIkesu: 続く screen_data に ikesu の画面が現れる。初めの screen_data が screen_opened より先に届くかを記録する。
func TestScreenShowsIkesu(t *testing.T) {
	e := loadEnv(t)
	e.reset(t)
	dev := e.register(t, "A", "pixel")
	p := e.connect(t, dev)
	p.operate(t)
	p.send(map[string]any{"type": "screen_open", "cols": 80, "rows": 24})
	opened, ok := p.waitMsg(15*time.Second, 0, typeIs("screen_opened"))
	if !ok {
		t.Fatal("screen_opened が来ない")
	}
	id := int(opened["screen"].(float64))
	firstData := -1
	p.mu.Lock()
	openIdx := -1
	for i, m := range p.inbox {
		if m["type"] == "screen_opened" && openIdx < 0 {
			openIdx = i
		}
		if m["type"] == "screen_data" && firstData < 0 {
			firstData = i
		}
	}
	p.mu.Unlock()
	t.Logf("初めの screen_data は screen_opened より先: %v", firstData >= 0 && openIdx >= 0 && firstData < openIdx)
	if !p.waitScreen(id, "ikesu", 20*time.Second) {
		t.Fatalf("画面に ikesu が現れない: %q", p.screenBytes(id))
	}
}

// TestTypedCommandRuns: 打った文字そのものには無い並びが、実行の結果として画面に現れる。
func TestTypedCommandRuns(t *testing.T) {
	e := loadEnv(t)
	e.reset(t)
	dev := e.register(t, "A", "pixel")
	p := e.connect(t, dev)
	p.operate(t)
	id := p.openScreen(t, 80, 24)
	if !p.waitScreen(id, "ikesu", 20*time.Second) {
		t.Fatal("画面が出ない")
	}
	p.input(id, "printf '%s%s\\n' ikesu-g2-typed -result-ok\r")
	if !p.waitScreen(id, "ikesu-g2-typed-result-ok", 20*time.Second) {
		t.Fatalf("実行の結果が画面に出ない")
	}
}

// TestScreenCloses: screen_close に screen_closed が来る。
func TestScreenCloses(t *testing.T) {
	e := loadEnv(t)
	e.reset(t)
	dev := e.register(t, "A", "pixel")
	p := e.connect(t, dev)
	p.operate(t)
	id := p.openScreen(t, 80, 24)
	p.send(map[string]any{"type": "screen_close", "screen": id})
	if !p.waitFor(10*time.Second, func(m map[string]any) bool {
		return m["type"] == "screen_closed" && int(m["screen"].(float64)) == id
	}) {
		t.Fatal("screen_closed が来ない")
	}
}

// TestTwoMachinesDoNotMix: A と B の判断待ちと画面が混ざらない。
func TestTwoMachinesDoNotMix(t *testing.T) {
	e := loadEnv(t)
	e.reset(t)
	devA := e.register(t, "A", "pixel-a")
	devB := e.register(t, "B", "pixel-b")
	pa := e.connect(t, devA)
	pa.operate(t)
	pb := e.connect(t, devB)
	pb.operate(t)
	e.do(t, "ask", "s11-a")
	e.do(t, "ask", "s11-b1")
	e.do(t, "ask", "s11-b2")
	if !pa.waitFor(15*time.Second, func(m map[string]any) bool {
		return m["type"] == "snapshot" && strings.Contains(fmt.Sprint(m["decisions"]), "S11 A の判断")
	}) {
		t.Fatal("A の snapshot に A の判断待ちが出ない")
	}
	if !pb.waitFor(15*time.Second, func(m map[string]any) bool {
		return m["type"] == "snapshot" && strings.Contains(fmt.Sprint(m["decisions"]), "S11 B の判断 2")
	}) {
		t.Fatal("B の snapshot に B の判断待ちが出ない")
	}
	pa.mu.Lock()
	for _, m := range pa.inbox {
		if strings.Contains(fmt.Sprint(m), "S11 B") {
			pa.mu.Unlock()
			t.Fatal("A の snapshot に B の判断待ちが混ざった")
		}
	}
	pa.mu.Unlock()
	pb.mu.Lock()
	for _, m := range pb.inbox {
		if strings.Contains(fmt.Sprint(m), "S11 A") {
			pb.mu.Unlock()
			t.Fatal("B の snapshot に A の判断待ちが混ざった")
		}
	}
	pb.mu.Unlock()
	// A の画面で打ったファイルは、A の HOME にだけできる。
	ida := pa.openScreen(t, 80, 24)
	if !pa.waitScreen(ida, "ikesu", 20*time.Second) {
		t.Fatal("A の画面が出ない")
	}
	pa.input(ida, "echo a > ~/who.txt\r")
	aPath := filepath.Join(e.PCs["A"].Home, "who.txt")
	if !waitFileHas(aPath, "a", 20*time.Second) {
		t.Fatal("A の HOME にファイルができない")
	}
	if _, err := os.Stat(filepath.Join(e.PCs["B"].Home, "who.txt")); err == nil {
		t.Fatal("B の HOME にもファイルができた")
	}
}

// TestBeatRules: 最後に受けた beat の n に対し、n・n-1 は受け、n-2・n+1 は stale beat で断る、を確かめる。
// 心拍は途中で進むので、1回ごとに今の n を読み直し、結果が出た時に n のままだった回だけを採る（進んでいたらやり直す。上限 5 回）。
// 結果が観測できなかったとき、または期待と違うときは失敗。
// 最後に、beat を足した screen_open は切断される（決まったキー以外の通は断られる）ことを確かめる。
func TestBeatRules(t *testing.T) {
	// 心拍（bridge は5秒ごと）の最初の1つを待つので、標準の5秒を超える（slow-tests.d/screencheck.txt に同じ理由）。
	e := loadEnv(t)
	e.reset(t)
	dev := e.register(t, "A", "pixel")
	p := e.connect(t, dev)
	p.operate(t)
	id := p.openScreen(t, 80, 24)
	if !p.waitScreen(id, "ikesu", 20*time.Second) {
		t.Fatal("画面が出ない")
	}
	if !p.waitFor(15*time.Second, typeIs("beat")) {
		t.Fatal("beat が来ない")
	}
	beatFile := filepath.Join(e.PCs["A"].Home, "beat.txt")
	const maxTries = 5
	probes := []struct {
		label  string
		offset int    // n からの差
		want   string // 期待する結果（受けた・断った（stale beat））
	}{
		{"eq", 0, "受けた"},
		{"minus1", -1, "受けた"},
		{"minus2", -2, "断った（stale beat）"},
		{"plus1", +1, "断った（stale beat）"},
	}
	for _, pr := range probes {
		var outcome string
		for try := 1; ; try++ {
			if try > maxTries {
				t.Fatalf("beat %s: 試す間に心拍が進み続けて、結果を採れなかった（%d 回）", pr.label, maxTries)
			}
			n := p.currentBeat()
			marker := fmt.Sprintf("beat-%s-%d", pr.label, try)
			before := p.count()
			data := "echo " + marker + " >> ~/beat.txt\r"
			p.send(map[string]any{"type": "screen_input", "screen": id, "beat": n + pr.offset,
				"data": base64.StdEncoding.EncodeToString([]byte(data))})
			outcome = ""
			observed := waitUntil(15*time.Second, func() bool {
				if b, err := os.ReadFile(beatFile); err == nil && strings.Contains(string(b), marker+"\n") {
					outcome = "受けた"
					return true
				}
				if _, ok := p.waitMsg(0, before, func(m map[string]any) bool {
					return m["type"] == "error" && strings.Contains(fmt.Sprint(m["message"]), "stale beat")
				}); ok {
					outcome = "断った（stale beat）"
					return true
				}
				if p.isClosed() {
					outcome = "切断"
					return true
				}
				return false
			})
			if !observed || outcome == "" {
				t.Fatalf("beat %s（n=%d、値 %d）の結果を観測できなかった", pr.label, n, n+pr.offset)
			}
			if p.currentBeat() == n {
				t.Logf("beat %s（n=%d、値 %d）: %s", pr.label, n, n+pr.offset, outcome)
				break
			}
			t.Logf("beat %s: 試す間に心拍が進んだ（n=%d → %d）。やり直す", pr.label, n, p.currentBeat())
		}
		if outcome != pr.want {
			t.Fatalf("beat %s: 結果は %q。期待は %q", pr.label, outcome, pr.want)
		}
	}
	// 最後の確かめ: beat を足した screen_open は切断される。以後この接続は使わない。
	p.send(map[string]any{"type": "screen_open", "cols": 80, "rows": 24, "beat": p.currentBeat()})
	if !waitUntil(10*time.Second, p.isClosed) {
		t.Fatal("beat を足した screen_open で切断されなかった")
	}
}

// TestResizeChangesPane: 100×30 で開いたペインの stty size が、60×20 に変えた後に小さくなる。
func TestResizeChangesPane(t *testing.T) {
	e := loadEnv(t)
	e.reset(t)
	dev := e.register(t, "A", "pixel")
	p := e.connect(t, dev)
	p.operate(t)
	id := p.openScreen(t, 100, 30)
	if !p.waitScreen(id, "ikesu", 20*time.Second) {
		t.Fatal("画面が出ない")
	}
	p.input(id, "stty size > ~/size1.txt\r")
	f1 := filepath.Join(e.PCs["A"].Home, "size1.txt")
	if !waitFileHas(f1, "\n", 20*time.Second) {
		t.Fatal("size1 が出来ない")
	}
	p.send(map[string]any{"type": "screen_resize", "screen": id, "cols": 60, "rows": 20})
	p.input(id, "stty size > ~/size2.txt\r")
	f2 := filepath.Join(e.PCs["A"].Home, "size2.txt")
	if !waitFileHas(f2, "\n", 20*time.Second) {
		t.Fatal("size2 が出来ない")
	}
	r1, c1 := parseStty(t, f1)
	r2, c2 := parseStty(t, f2)
	t.Logf("stty size: 1回目 %d×%d（行×列）、2回目 %d×%d", r1, c1, r2, c2)
	if !(r1 > r2 && c1 > c2) {
		t.Fatalf("ペインの大きさが変わらない（1回目 %d×%d、2回目 %d×%d）", r1, c1, r2, c2)
	}
}

func parseStty(t *testing.T, path string) (int, int) {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	f := strings.Fields(string(b))
	if len(f) != 2 {
		t.Fatalf("stty size の形が違う: %q", b)
	}
	r, err1 := strconv.Atoi(f[0])
	c, err2 := strconv.Atoi(f[1])
	if err1 != nil || err2 != nil {
		t.Fatalf("stty size の数が違う: %q", b)
	}
	return r, c
}

// TestAnswerBeforeOperateIsRejected: 握手だけ済ませ、署名を送っていない接続からの answer は、operate required で断られ、判断待ちは残る。
func TestAnswerBeforeOperateIsRejected(t *testing.T) {
	e := loadEnv(t)
	e.reset(t)
	dev := e.register(t, "A", "pixel")
	e.do(t, "ask", "s4")
	id := e.pendingID(t, "A", "S4 判断")
	p := e.connect(t, dev) // operate は送らない
	p.send(map[string]any{"type": "answer", "id": id, "options": []string{"ok"}, "text": "", "images": []string{}, "sequence": "seq-1"})
	m, ok := p.waitMsg(10*time.Second, 0, func(m map[string]any) bool { return m["type"] == "error" })
	if !ok {
		t.Fatal("error が来ない")
	}
	if m["message"] != "operate required" || m["sequence"] != "seq-1" {
		t.Fatalf("断られ方が違う: %v", m)
	}
	if e.pendingID(t, "A", "S4 判断") != id {
		t.Fatal("判断待ちが残っていない")
	}
}

// TestNativeMenuSignal: 端末の中央での右ボタン（SGR）で、ペインのメニューの合図（OSC 7767）が出る。
// 区切りは3番目の行（0 から数えて2）。
func TestNativeMenuSignal(t *testing.T) {
	e := loadEnv(t)
	e.reset(t)
	dev := e.register(t, "A", "pixel")
	p := e.connect(t, dev)
	p.operate(t)
	id := p.openScreen(t, 80, 24)
	if !p.waitScreen(id, "ikesu", 20*time.Second) {
		t.Fatal("画面が出ない")
	}
	sg := rightClick(t, p, id, 40, 12, 20*time.Second)
	t.Logf("ペインの右クリック: kind=%s 行=%d 区切り=%v 無効=%v", sg.Kind, sg.Items, sg.Separators, sg.Disabled)
	if sg.Kind != "menu" {
		t.Fatalf("ペインのメニューの合図が出ない（kind=%q）", sg.Kind)
	}
	// UI テスト S7 が、この並びを前提にしている。ikesu のメニューが変わったら、ここで気づく。
	if sg.Items != 17 || len(sg.Separators) == 0 || sg.Separators[0] != 2 || len(sg.Disabled) != 0 {
		t.Fatalf("ペインのメニューの並びが S7 の前提（17行・区切りは3番目・無効な行は無し）と違う: %+v", sg)
	}
}

// TestNativeMenuTabSignal: iPad の大きさ（120×45）で、タブの行（1行目・6列目）の右クリックが、タブのメニューの合図を出す。
// 初めの画面を開いた直後に押す（同じ接続で別の大きさの画面を開き直した後だと、タブの行が反応しなかった。測って確かめた）。
func TestNativeMenuTabSignal(t *testing.T) {
	e := loadEnv(t)
	e.reset(t)
	dev := e.register(t, "A", "pixel")
	p := e.connect(t, dev)
	p.operate(t)
	id := p.openScreen(t, 120, 45)
	if !p.waitScreen(id, "ikesu", 20*time.Second) {
		t.Fatal("iPad の大きさで画面が出ない")
	}
	settle(p, id, 10*time.Second)
	tab := rightClick(t, p, id, 6, 1, 20*time.Second)
	t.Logf("タブの右クリック: kind=%s 行=%d 区切り=%v 無効=%v", tab.Kind, tab.Items, tab.Separators, tab.Disabled)
	if tab.Kind != "menu" {
		t.Fatalf("タブのメニューの合図が出ない（kind=%q）", tab.Kind)
	}
	// UI テスト S7（iPad）が押す「無効な行」。
	if fmt.Sprint(tab.Disabled) != "[3 4 5]" {
		t.Fatalf("タブのメニューの無効な行が S7 の前提（4〜6番目）と違う: %+v", tab)
	}
}

// nativeSignal は、OSC 7767 の合図を1つ読んだ物。メニューの中身（行の数・区切りの行・無効な行）も読む。
type nativeSignal struct {
	Kind       string
	Title      string
	Items      int
	Separators []int // 区切りの行（0 から数える）
	Disabled   []int // 無効な行（0 から数える）
	Dialog     []string
}

// rightClick は SGR の右ボタンの押下と解放を送り、届いた合図のうち kind が "menu" か "dialog" の物を返す。
// 届いた合図は全部 t.Log に出す（何が開いたかを記録する）。見つからなければ空の kind を返す。
func rightClick(t *testing.T, p *peer, id, col, row int, d time.Duration) nativeSignal {
	t.Helper()
	before := len(p.screenBytes(id))
	p.input(id, fmt.Sprintf("\x1b[<2;%d;%dM\x1b[<2;%d;%dm", col, row, col, row))
	var found nativeSignal
	waitUntil(d, func() bool {
		b := p.screenBytes(id)
		if len(b) <= before {
			return false
		}
		sigs := allNativeSignals(b[before:])
		if len(sigs) == 0 {
			return false
		}
		kinds := make([]string, 0, len(sigs))
		for _, sg := range sigs {
			kinds = append(kinds, sg.Kind)
			if sg.Kind == "menu" || sg.Kind == "dialog" {
				found = sg
			}
		}
		t.Logf("右クリック（%d,%d）の合図: %v", col, row, kinds)
		return found.Kind != ""
	})
	return found
}

// allNativeSignals は、届いた OSC 7767 の合図を届いた順に全部読む。
func allNativeSignals(b []byte) []nativeSignal {
	var out []nativeSignal
	for {
		sg, n, ok := findNativeSignalAt(b)
		if !ok {
			return out
		}
		out = append(out, sg)
		b = b[n:]
	}
}

// findNativeSignalAt は、OSC 7767 の合図（ESC ] 7767 ; ikesu-ui ; base64(JSON) BEL か ESC \）を1つ探し、
// 読んだ物と、合図の終わりまでの長さを返す。
func findNativeSignalAt(b []byte) (nativeSignal, int, bool) {
	const head = "\x1b]7767;ikesu-ui;"
	i := bytes.Index(b, []byte(head))
	if i < 0 {
		return nativeSignal{}, 0, false
	}
	rest := b[i+len(head):]
	end := bytes.IndexAny(rest, "\x07\x1b")
	if end < 0 {
		return nativeSignal{}, 0, false
	}
	consumed := i + len(head) + end
	var sg nativeSignal
	raw, err := base64.StdEncoding.DecodeString(string(rest[:end]))
	if err != nil {
		return sg, consumed, true
	}
	var v struct {
		Kind  string `json:"kind"`
		Title string `json:"title"`
		Items []struct {
			Disabled  bool `json:"disabled"`
			Separator bool `json:"separator"`
		} `json:"items"`
		Lines []string `json:"lines"`
	}
	if json.Unmarshal(raw, &v) != nil {
		return sg, consumed, true
	}
	sg.Kind, sg.Title, sg.Items = v.Kind, v.Title, len(v.Items)
	sg.Dialog = v.Lines
	for k, it := range v.Items {
		if it.Separator {
			sg.Separators = append(sg.Separators, k)
		}
		if it.Disabled {
			sg.Disabled = append(sg.Disabled, k)
		}
	}
	return sg, consumed, true
}

// TestCaptureRealOutput: 守りの試験に使う、本物の ikesu の出力を採る（IKESU_IOS_CAPTURE_OUT が無ければ飛ばす）。
// 日本語・色（SGR）・リンク（OSC 8）・Kitty の画像・clear・メニューを通し、届いた順の出力をつないで書く。
// 利用者の名前・ホスト名・ふだんの HOME を含めば失敗（生のバイトと、OSC 7767 の中身を base64 から戻した物の両方を探す）。
func TestCaptureRealOutput(t *testing.T) {
	out := os.Getenv("IKESU_IOS_CAPTURE_OUT")
	if out == "" {
		t.Skip("IKESU_IOS_CAPTURE_OUT が無いので飛ばす（check.d/g2.sh が渡す）")
	}
	e := loadEnv(t)
	e.reset(t)
	dev := e.register(t, "A", "pixel")
	p := e.connect(t, dev)
	p.operate(t)
	id := p.openScreen(t, 80, 24)
	if !p.waitScreen(id, "ikesu", 20*time.Second) {
		t.Fatal("画面が出ない")
	}
	steps := []string{
		"echo 日本語のテスト 吐く道\r",
		"printf '\\033[31mred16\\033[0m \\033[38;5;196m256\\033[0m \\033[38;2;1;2;3mrgb24\\033[0m\\n'\r",
		"printf '\\033]8;;https://example.com/ikesu-link\\033\\\\linked\\033]8;;\\033\\\\\\n'\r",
		"printf '\\033_Ga=T,f=32,s=2,v=2;AAAAAAAAAAAAAAAAAAAAAA==\\033\\\\\\n'\r",
		"clear\r",
	}
	for _, s := range steps {
		p.input(id, s)
		settle(p, id, 10*time.Second)
	}
	_ = rightClick(t, p, id, 40, 12, 20*time.Second)
	p.input(id, "\x1b")
	settle(p, id, 10*time.Second)

	material := p.screenBytes(id)
	if len(material) > 512*1024 {
		material = material[:512*1024]
	}
	kinds := map[string]bool{
		"日本語":        bytes.Contains(material, []byte("日本語のテスト")),
		"SGR（色）":     bytes.Contains(material, []byte("\x1b[31m")),
		"OSC 8（リンク）": bytes.Contains(material, []byte("\x1b]8;")),
		"Kitty 画像":   bytes.Contains(material, []byte("\x1b_G")),
		"OSC 7767":   bytes.Contains(material, []byte("\x1b]7767;")),
	}
	for k, ok := range kinds {
		t.Logf("材料に入った種類 %s: %v", k, ok)
	}
	if !kinds["日本語"] || !kinds["SGR（色）"] || !kinds["OSC 7767"] {
		t.Fatalf("材料に必要な種類が入っていない: %v", kinds)
	}
	// 候補は一時の出力に書いてから確かめる（確かめに通った物だけを、g2 が Fixtures へ置く）。
	if err := os.WriteFile(out, material, 0o600); err != nil {
		t.Fatal(err)
	}
	checkNoPersonal(t, material, e.Forbid)
	t.Logf("材料 %d バイトを書いた（列 80・行 24）", len(material))
}

// settle は、画面の出力の長さが変わらなくなるまで待つ（状態を見る）。
func settle(p *peer, id int, d time.Duration) {
	last := -1
	stable := 0
	waitUntil(d, func() bool {
		n := len(p.screenBytes(id))
		if n == last {
			stable++
		} else {
			stable = 0
		}
		last = n
		return stable >= 5
	})
}

// checkNoPersonal は、材料に利用者の名前・ホスト名・ふだんの HOME が無いことを確かめる。
// 生のバイトと、OSC 7767 の中身（base64 から戻した JSON）の両方を探す。
func checkNoPersonal(t *testing.T, material []byte, forbid []string) {
	t.Helper()
	var decoded [][]byte
	rest := material
	for {
		i := bytes.Index(rest, []byte("\x1b]7767;ikesu-ui;"))
		if i < 0 {
			break
		}
		body := rest[i+len("\x1b]7767;ikesu-ui;"):]
		end := bytes.IndexAny(body, "\x07\x1b")
		if end < 0 {
			break
		}
		if raw, err := base64.StdEncoding.DecodeString(string(body[:end])); err == nil {
			decoded = append(decoded, raw)
		}
		rest = body[end:]
	}
	// forbid は、利用者の名前・ホスト名・ふだんの HOME の順（run.sh が書く）。どれが入ったかだけを報告する。
	kindOf := []string{"利用者の名前", "ホスト名", "ふだんの HOME"}
	for i, s := range forbid {
		if len(s) < 3 {
			continue
		}
		label := fmt.Sprintf("%d", i)
		if i < len(kindOf) {
			label = kindOf[i]
		}
		if bytes.Contains(material, []byte(s)) {
			t.Fatalf("材料に %s が入っている（生のバイト）", label)
		}
		for _, d := range decoded {
			if bytes.Contains(d, []byte(s)) {
				t.Fatalf("材料に %s が入っている（OSC 7767 の中身）", label)
			}
		}
	}
}
