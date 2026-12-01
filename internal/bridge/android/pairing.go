package android

import (
	"bufio"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/x509"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	qrcode "github.com/skip2/go-qrcode"
	"golang.org/x/sys/unix"
)

const (
	PairTTL          = 300 * time.Second
	MaxCandidates    = 4
	MaxProofFailures = 5
	MaxCodeFailures  = 5
)

var sixDigitRe = regexp.MustCompile(`^\d{6}$`)

func hmacSHA256(secret []byte, label string, h []byte) []byte {
	mac := hmac.New(sha256.New, secret)
	_, _ = mac.Write([]byte(label))
	_, _ = mac.Write(h)
	return mac.Sum(nil)
}

// PairProof computes HMAC-SHA256(secret, "pair" || h) base64url.
func PairProof(secret, h []byte) string {
	return EncodeB64u(hmacSHA256(secret, "pair", h))
}

// SASCode computes the 6-digit zero-padded comparison code from HMAC-SHA256(secret, "sas" || h).
func SASCode(secret, h []byte) string {
	sum := hmacSHA256(secret, "sas", h)
	n := binary.BigEndian.Uint32(sum[:4]) % 1_000_000
	return fmt.Sprintf("%06d", n)
}

// ConstantEqual compares two strings in constant time over length and contents.
func ConstantEqual(a, b string) bool {
	return subtle.ConstantTimeCompare([]byte(a), []byte(b)) == 1
}

// ProofMatches checks proof against HMAC-SHA256(secret, "pair" || h).
func ProofMatches(secret, h []byte, proof string) bool {
	return proof != "" && ConstantEqual(PairProof(secret, h), proof)
}

// VerifyOperate checks an ECDSA P-256 SHA-256 ASN.1 DER signature over
// "ikesu-operate/1" || byte(len(hashes)) || h[0]... and confirms h matches one entry.
func VerifyOperate(operatePubB64u string, h []byte, hashes []string, sigB64u string) bool {
	if len(hashes) < 1 || len(hashes) > 8 || len(h) == 0 {
		return false
	}
	list := make([][]byte, 0, len(hashes))
	included := false
	for _, item := range hashes {
		hb, err := DecodeB64u(item, len(h))
		if err != nil {
			return false
		}
		if subtle.ConstantTimeCompare(hb, h) == 1 {
			included = true
		}
		list = append(list, hb)
	}
	if !included {
		return false
	}
	derPub, err := DecodeB64u(operatePubB64u, -1)
	if err != nil {
		return false
	}
	pubAny, err := x509.ParsePKIXPublicKey(derPub)
	if err != nil {
		return false
	}
	pub, ok := pubAny.(*ecdsa.PublicKey)
	if !ok || pub.Curve != elliptic.P256() {
		return false
	}
	sig, err := DecodeB64u(sigB64u, -1)
	if err != nil {
		return false
	}
	msg := make([]byte, 0, len("ikesu-operate/1")+1+len(list)*len(h))
	msg = append(msg, "ikesu-operate/1"...)
	msg = append(msg, byte(len(list)))
	for _, item := range list {
		msg = append(msg, item...)
	}
	digest := sha256.Sum256(msg)
	return ecdsa.VerifyASN1(pub, digest[:], sig)
}

// PairingCandidate is a proof-verified pairing device awaiting 6-digit SAS confirmation.
type PairingCandidate struct {
	Code        string
	Name        string
	OperatePub  string
	NoisePublic []byte
	Deliver     func(DeviceRecord)
}

// Pairing manages one active 5-minute pairing QR code.
type Pairing struct {
	mu            sync.Mutex
	relay         RelayConfig
	bridgePublic  []byte
	pcName        string
	permissions   []string
	now           func() time.Time
	id            []byte
	secret        []byte
	exp           int64
	proofFailures int
	codeFailures  int
	closed        bool
	candidates    []*PairingCandidate
	pendingSlots  map[*struct{}]bool
}

// NewPairing initializes a Pairing session for QR display and verification.
func NewPairing(relay RelayConfig, bridgePublic []byte, pcName string, permissions []string, now func() time.Time, ttl time.Duration) (*Pairing, error) {
	if now == nil {
		now = time.Now
	}
	if ttl <= 0 {
		ttl = PairTTL
	}
	if len(permissions) == 0 {
		permissions = append([]string(nil), Permissions...)
	}
	for _, p := range permissions {
		if !slices.Contains(Permissions, p) {
			return nil, errors.New("権限の名前が不正です")
		}
	}
	id := make([]byte, 16)
	secret := make([]byte, 32)
	if _, err := rand.Read(id); err != nil {
		return nil, err
	}
	if _, err := rand.Read(secret); err != nil {
		return nil, err
	}
	return &Pairing{
		relay:        relay,
		bridgePublic: append([]byte(nil), bridgePublic...),
		pcName:       pcName,
		permissions:  append([]string(nil), permissions...),
		now:          now,
		id:           id,
		secret:       secret,
		exp:          now().Unix() + int64(ttl.Seconds()),
		pendingSlots: make(map[*struct{}]bool),
	}, nil
}

// Active reports whether the pairing QR is still valid.
func (p *Pairing) Active() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.activeLocked()
}

func (p *Pairing) activeLocked() bool {
	return !p.closed &&
		p.now().Unix() < p.exp &&
		p.proofFailures < MaxProofFailures &&
		p.codeFailures < MaxCodeFailures
}

// Matches reports whether id16 matches this pairing ID while active.
func (p *Pairing) Matches(id16 []byte) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.activeLocked() && len(id16) == 16 && subtle.ConstantTimeCompare(id16, p.id) == 1
}

// QR returns the one-line JSON QR payload.
func (p *Pairing) QR() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	payload := map[string]any{
		"v":       1,
		"relay":   p.relay.URL,
		"room":    p.relay.Room,
		"bridge":  EncodeB64u(p.bridgePublic),
		"pairing": EncodeB64u(p.id),
		"secret":  EncodeB64u(p.secret),
		"exp":     p.exp,
		"tag":     PairTag(p.relay, p.id, p.exp),
		"name":    p.pcName,
	}
	b, _ := json.Marshal(payload)
	return string(b)
}

// Reserve allocates a pairing handshake slot up to MaxCandidates total.
func (p *Pairing) Reserve() *struct{} {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.activeLocked() || len(p.candidates)+len(p.pendingSlots) >= MaxCandidates {
		return nil
	}
	slot := &struct{}{}
	p.pendingSlots[slot] = true
	return slot
}

// Release frees an incomplete handshake slot.
func (p *Pairing) Release(slot *struct{}) {
	if slot == nil {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	delete(p.pendingSlots, slot)
}

// SubmitProof validates proof and registers a candidate awaiting 6-digit confirmation.
// Returns (candidate, "", true) on success or (nil, errCode, ok) where errCode is "proof" or "format".
func (p *Pairing) SubmitProof(slot *struct{}, h []byte, proof, name, operate string, noisePub []byte) (*PairingCandidate, string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.activeLocked() {
		return nil, "inactive"
	}
	if !ProofMatches(p.secret, h, proof) {
		p.proofFailures++
		return nil, "proof"
	}
	trimmed := strings.TrimSpace(name)
	if trimmed == "" || len([]rune(name)) > 64 || !ValidOperatePublicKey(operate) {
		return nil, "format"
	}
	if slot != nil {
		delete(p.pendingSlots, slot)
	}
	cand := &PairingCandidate{
		Code:        SASCode(p.secret, h),
		Name:        trimmed,
		OperatePub:  operate,
		NoisePublic: append([]byte(nil), noisePub...),
	}
	p.candidates = append(p.candidates, cand)
	return cand, ""
}

// DropCandidate removes candidate from active candidates.
func (p *Pairing) DropCandidate(cand *PairingCandidate) {
	if cand == nil {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	kept := p.candidates[:0]
	for _, c := range p.candidates {
		if c != cand {
			kept = append(kept, c)
		}
	}
	p.candidates = kept
}

// Confirm checks a 6-digit user entry against pending candidates.
func (p *Pairing) Confirm(code string) *PairingCandidate {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.activeLocked() {
		return nil
	}
	text := strings.TrimSpace(code)
	if sixDigitRe.MatchString(text) {
		for _, c := range p.candidates {
			if ConstantEqual(c.Code, text) {
				return c
			}
		}
	}
	p.codeFailures++
	return nil
}

// Close zeroes the secret and invalidates all candidates.
func (p *Pairing) Close() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.closed = true
	for i := range p.secret {
		p.secret[i] = 0
	}
	p.candidates = nil
}

// ListenPairControl serves pair_start/pair_confirm/pair_cancel over <stateDir>/pair.sock.
func ListenPairControl(sockPath string, hub *MobileHub) (func(), error) {
	if err := os.MkdirAll(filepath.Dir(sockPath), 0700); err != nil {
		return nil, err
	}
	if conn, err := net.DialTimeout("unix", sockPath, 300*time.Millisecond); err == nil {
		_ = conn.Close()
		return nil, nil
	}
	_ = os.Remove(sockPath)
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		return nil, err
	}
	_ = os.Chmod(sockPath, 0600)

	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			wg.Add(1)
			go func(c net.Conn) {
				defer wg.Done()
				handlePairControlConn(c, hub)
			}(conn)
		}
	}()

	return func() {
		_ = ln.Close()
		_ = os.Remove(sockPath)
		wg.Wait()
	}, nil
}

func handlePairControlConn(conn net.Conn, hub *MobileHub) {
	defer conn.Close()
	var writeMu sync.Mutex
	writeJSON := func(v any) {
		writeMu.Lock()
		defer writeMu.Unlock()
		b, _ := json.Marshal(v)
		_, _ = conn.Write(append(b, '\n'))
	}
	var owned *Pairing
	var candToken int64
	defer func() {
		if owned != nil {
			if hub.CurrentPairing() == owned {
				hub.ClosePairing()
			}
			if candToken != 0 {
				hub.ClearCandidateHook(candToken)
			}
		}
	}()

	scanner := bufio.NewScanner(conn)
	scanner.Buffer(make([]byte, 4096), 64*1024)
	for scanner.Scan() {
		var msg struct {
			Op          string   `json:"op"`
			Name        string   `json:"name"`
			Permissions []string `json:"permissions"`
			Code        string   `json:"code"`
		}
		if err := json.Unmarshal(scanner.Bytes(), &msg); err != nil {
			writeJSON(map[string]any{"ok": false, "error": err.Error()})
			continue
		}
		switch msg.Op {
		case "pair_start":
			if msg.Name == "" || len(msg.Permissions) == 0 {
				writeJSON(map[string]any{"ok": false, "error": "引数が不正です"})
				continue
			}
			for _, perm := range msg.Permissions {
				if !slices.Contains(Permissions, perm) {
					writeJSON(map[string]any{"ok": false, "error": "引数が不正です"})
					continue
				}
			}
			p, err := hub.StartPairing(msg.Name, msg.Permissions)
			if err != nil {
				writeJSON(map[string]any{"ok": false, "error": err.Error()})
				continue
			}
			owned = p
			candToken = hub.SetCandidateHook(p, func(c *PairingCandidate) {
				writeJSON(map[string]any{"event": "candidate", "name": c.Name})
			})
			writeJSON(map[string]any{"ok": true, "qr": p.QR()})
		case "pair_confirm":
			if owned == nil || hub.CurrentPairing() != owned {
				writeJSON(map[string]any{"ok": false, "error": "この接続のペアリングはありません"})
				continue
			}
			dev, active, err := hub.ConfirmPairing(msg.Code)
			if err != nil {
				writeJSON(map[string]any{"ok": false, "error": err.Error()})
				continue
			}
			resp := map[string]any{"ok": dev != nil, "active": active}
			if dev != nil {
				resp["device"] = dev.Device
			}
			writeJSON(resp)
		case "pair_cancel":
			if owned != nil && hub.CurrentPairing() == owned {
				hub.ClosePairing()
			}
			owned = nil
			writeJSON(map[string]any{"ok": true})
		default:
			writeJSON(map[string]any{"ok": false, "error": "不明な操作です"})
		}
	}
}

// PairSession abstracts local vs daemon-socket pairing for CLI `ikesu bridge android pair`.
type PairSession struct {
	Start       func(name string, perms []string) (string, error)
	Confirm     func(code string) (deviceID string, active bool, err error)
	OnCandidate func(func(name string))
	OnClose     func(func())
	Cancel      func()
	Close       func()
}

// RemotePairSession connects to a live bridge's <stateDir>/pair.sock, returning (nil, nil) if unavailable.
func RemotePairSession(stateDir string) (*PairSession, error) {
	sockPath := filepath.Join(stateDir, "pair.sock")
	conn, err := net.DialTimeout("unix", sockPath, 500*time.Millisecond)
	if err != nil {
		return nil, nil
	}
	type reply struct {
		OK     bool   `json:"ok"`
		QR     string `json:"qr"`
		Device string `json:"device"`
		Active bool   `json:"active"`
		Error  string `json:"error"`
		Event  string `json:"event"`
		Name   string `json:"name"`
	}
	var mu sync.Mutex
	var waiters []chan reply
	var candFns []func(string)
	var closeFns []func()
	closed := false

	go func() {
		scanner := bufio.NewScanner(conn)
		scanner.Buffer(make([]byte, 4096), 64*1024)
		for scanner.Scan() {
			var r reply
			if json.Unmarshal(scanner.Bytes(), &r) != nil {
				continue
			}
			mu.Lock()
			if r.Event == "candidate" {
				fns := slices.Clone(candFns)
				mu.Unlock()
				for _, fn := range fns {
					fn(r.Name)
				}
				continue
			}
			var ch chan reply
			if len(waiters) > 0 {
				ch = waiters[0]
				waiters = waiters[1:]
			}
			mu.Unlock()
			if ch != nil {
				ch <- r
			}
		}
		mu.Lock()
		closed = true
		rem := waiters
		waiters = nil
		cFns := closeFns
		closeFns = nil
		mu.Unlock()
		for _, ch := range rem {
			ch <- reply{OK: false, Error: "接続が切れました"}
		}
		for _, fn := range cFns {
			fn()
		}
	}()

	call := func(req map[string]any) (reply, error) {
		mu.Lock()
		if closed {
			mu.Unlock()
			return reply{}, errors.New("接続が切れました")
		}
		ch := make(chan reply, 1)
		waiters = append(waiters, ch)
		mu.Unlock()
		b, _ := json.Marshal(req)
		if _, err := conn.Write(append(b, '\n')); err != nil {
			return reply{}, err
		}
		r := <-ch
		return r, nil
	}

	return &PairSession{
		Start: func(name string, perms []string) (string, error) {
			r, err := call(map[string]any{"op": "pair_start", "name": name, "permissions": perms})
			if err != nil {
				return "", err
			}
			if !r.OK {
				return "", errors.New(r.Error)
			}
			return r.QR, nil
		},
		Confirm: func(code string) (string, bool, error) {
			r, err := call(map[string]any{"op": "pair_confirm", "code": code})
			if err != nil {
				return "", false, err
			}
			if r.Error != "" {
				return "", false, errors.New(r.Error)
			}
			if r.OK {
				return r.Device, r.Active, nil
			}
			return "", r.Active, nil
		},
		OnCandidate: func(fn func(string)) {
			mu.Lock()
			candFns = append(candFns, fn)
			mu.Unlock()
		},
		OnClose: func(fn func()) {
			mu.Lock()
			if closed {
				mu.Unlock()
				fn()
				return
			}
			closeFns = append(closeFns, fn)
			mu.Unlock()
		},
		Cancel: func() {
			_, _ = call(map[string]any{"op": "pair_cancel"})
		},
		Close: func() { _ = conn.Close() },
	}, nil
}

// SmallQRString renders qr into compact UTF-8 half-block terminal art matching qrcode-terminal small.
func SmallQRString(qr string) (string, error) {
	code, err := qrcode.New(qr, qrcode.Low)
	if err != nil {
		return "", err
	}
	return code.ToSmallString(false), nil
}

// AcquirePairLock holds an exclusive single-pairing lock at <stateDir>/pair.lock.
func AcquirePairLock(stateDir string) (func(), error) {
	if err := os.MkdirAll(stateDir, 0700); err != nil {
		return nil, err
	}
	lockPath := filepath.Join(stateDir, "pair.lock")
	fd, err := unix.Open(lockPath, unix.O_RDWR|unix.O_CREAT|unix.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	f := os.NewFile(uintptr(fd), lockPath)
	if err := unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		_ = f.Close()
		return nil, errors.New("既にペアリングが実行中です。先のペアリングを完了または終了してからやり直してください")
	}
	return func() {
		_ = unix.Flock(int(f.Fd()), unix.LOCK_UN)
		_ = f.Close()
	}, nil
}
