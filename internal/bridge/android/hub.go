package android

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	MaxScreenInput          = 64 * 1024
	MaxActiveMediaFetches   = 2
	MediaChunkBytes         = 32 * 1024
	HandshakeWindow         = 60 * time.Second
	HandshakeFailuresPerMin = 10
	FailureIDsKept          = 256
	MaxSessions             = 16
	DefaultBeatInterval     = 5 * time.Second
	DefaultIdleTimeout      = 600 * time.Second
	DefaultHandshakeTimeout = 10 * time.Second
)

// HubOptions configures MobileHub (dependencies, intervals, and test doubles).
type HubOptions struct {
	ConfigDir          string
	NoiseKey           StaticKeyPair
	Relay              RelayConfig
	Transport          Transport
	IkesuBin           string
	Log                func(string)
	Now                func() time.Time
	BeatInterval       time.Duration
	IdleTimeout        time.Duration
	HandshakeTimeout   time.Duration
	Snapshot           func(ctx context.Context) []map[string]any
	Answer             func(ctx context.Context, msg AnswerMessage) (map[string]any, error)
	Later              func(publicID string) error
	Shown              func(ctx context.Context, ids []string)
	FetchDecisionMedia func(ctx context.Context, publicID, key string) (*MediaPayload, error)
	FetchLocalMedia    func(ctx context.Context, rawPath string) (*MediaPayload, error)
	CreatedOf          func(publicID string) int64
	ServerAlive        func(ctx context.Context) bool
	OpenScreen         func(id, cols, rows int, selectionFile string, onData func(seq int, data []byte), onExit func(ScreenExitInfo)) (ScreenHandle, error)
	SaveFile           func(name string, data []byte) (string, error)
	LoadDevices        func(configDir string) ([]DeviceRecord, error)
	OnDevices          func([]DeviceRecord)
}

type session struct {
	hub             *MobileHub
	key             string
	role            string
	idBytes         []byte
	noise           *NoiseResponder
	assembler       *Assembler
	chunkBeats      map[uint32]int
	activeMedia     map[string]context.CancelFunc
	mu              sync.Mutex
	closed          bool
	ready           bool
	operating       bool
	paired          bool
	beatN           int
	messageBeat     int
	startBeat       int
	untilMS         int64
	msgIDSeq        uint32
	device          *DeviceRecord
	slot            *struct{}
	candidate       *PairingCandidate
	handshakeTimer  *time.Timer
	idleTimer       *time.Timer
	beatTickerCancel func()
	screen          ScreenHandle
	screenChecking  bool
	screenWanted    *screenOpenReq
}

type screenOpenReq struct {
	cols int
	rows int
}

// MobileHub manages encrypted Noise IK sessions, pairing, operation windows, PTY screens, and media streaming.
type MobileHub struct {
	opts      HubOptions
	roomBytes []byte

	mu               sync.Mutex
	sessions         map[string]*session
	devices          []DeviceRecord
	failures         map[string][]time.Time
	failureOrder     []string
	pairing          *Pairing
	pairingTimer     *time.Timer
	confirming       *session
	nextScreenID     int
	serverCheck      chan bool
	candHooks        map[int64]func(*PairingCandidate)
	nextHookID       int64
	reloadMu         sync.Mutex
	stopOnce         sync.Once
	stopped          bool
}

// NewMobileHub constructs a MobileHub.
func NewMobileHub(opts HubOptions) (*MobileHub, error) {
	roomBytes, err := DecodeB64u(opts.Relay.Room, 32)
	if err != nil {
		return nil, err
	}
	if opts.Log == nil {
		opts.Log = func(string) {}
	}
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.BeatInterval <= 0 {
		opts.BeatInterval = DefaultBeatInterval
	}
	if opts.IdleTimeout <= 0 {
		opts.IdleTimeout = DefaultIdleTimeout
	}
	if opts.HandshakeTimeout <= 0 {
		opts.HandshakeTimeout = DefaultHandshakeTimeout
	}
	if opts.IkesuBin == "" {
		opts.IkesuBin = "ikesu"
	}
	if opts.Snapshot == nil {
		opts.Snapshot = func(context.Context) []map[string]any { return nil }
	}
	if opts.Answer == nil {
		opts.Answer = func(context.Context, AnswerMessage) (map[string]any, error) { return map[string]any{}, nil }
	}
	if opts.Later == nil {
		opts.Later = func(string) error { return nil }
	}
	if opts.Shown == nil {
		opts.Shown = func(context.Context, []string) {}
	}
	if opts.FetchDecisionMedia == nil {
		opts.FetchDecisionMedia = func(context.Context, string, string) (*MediaPayload, error) {
			return nil, errors.New("メディア取得に対応していません")
		}
	}
	if opts.FetchLocalMedia == nil {
		opts.FetchLocalMedia = func(_ context.Context, rawPath string) (*MediaPayload, error) {
			home, _ := os.UserHomeDir()
			return OpenLocalMedia(rawPath, home)
		}
	}
	if opts.ServerAlive == nil {
		opts.ServerAlive = func(ctx context.Context) bool { return ServerAlive(ctx, opts.IkesuBin) }
	}
	if opts.OpenScreen == nil {
		opts.OpenScreen = func(id, cols, rows int, selectionFile string, onData func(seq int, data []byte), onExit func(ScreenExitInfo)) (ScreenHandle, error) {
			return OpenPTYScreen(id, cols, rows, opts.IkesuBin, selectionFile, onData, onExit)
		}
	}
	if opts.SaveFile == nil {
		opts.SaveFile = func(name string, data []byte) (string, error) {
			home, _ := os.UserHomeDir()
			return SaveIncomingFile(name, data, home, opts.Now())
		}
	}
	if opts.LoadDevices == nil {
		opts.LoadDevices = LoadDevices
	}
	if opts.Transport == nil {
		opts.Transport = noopTransport{}
	}

	return &MobileHub{
		opts:         opts,
		roomBytes:    roomBytes,
		sessions:     make(map[string]*session),
		failures:     make(map[string][]time.Time),
		candHooks:    make(map[int64]func(*PairingCandidate)),
		nextScreenID: 1,
	}, nil
}

type noopTransport struct{}

func (noopTransport) SendData(string, []byte) bool { return false }
func (noopTransport) CloseConn(string)             {}
func (noopTransport) SetAllow([][]byte)            {}

// Stop closes all active sessions and pairing state.
func (h *MobileHub) Stop() {
	h.stopOnce.Do(func() {
		h.mu.Lock()
		h.stopped = true
		h.mu.Unlock()
		h.ClosePairing(nil)
		h.OnReset()
	})
}

// ReloadDevices reloads devices.json, updates relay allowlist, and disconnects changed/revoked devices.
func (h *MobileHub) ReloadDevices() {
	h.reloadMu.Lock()
	defer h.reloadMu.Unlock()

	devices, err := h.opts.LoadDevices(h.opts.ConfigDir)
	readFailed := false
	if err != nil {
		h.opts.Log(fmt.Sprintf("devices.json を読めません。すべての接続を切ります: %v", err))
		devices = nil
		readFailed = true
	}

	h.mu.Lock()
	h.devices = devices
	onDevices := h.opts.OnDevices
	h.mu.Unlock()

	if onDevices != nil {
		onDevices(devices)
	}
	allowIDs := make([][]byte, 0, len(devices))
	for _, d := range devices {
		if id, derr := DecodeB64u(d.Device, 16); derr == nil {
			allowIDs = append(allowIDs, id)
		}
	}
	h.opts.Transport.SetAllow(allowIDs)

	if readFailed {
		h.OnReset()
		return
	}

	h.mu.Lock()
	allSessions := make([]*session, 0, len(h.sessions))
	for _, s := range h.sessions {
		allSessions = append(allSessions, s)
	}
	h.mu.Unlock()

	for _, s := range allSessions {
		s.mu.Lock()
		role := s.role
		sDev := s.device
		s.mu.Unlock()
		if role != "app" || sDev == nil {
			continue
		}
		var match *DeviceRecord
		for i := range devices {
			if devices[i].Device == sDev.Device {
				copyDev := devices[i]
				match = &copyDev
				break
			}
		}
		if match == nil ||
			match.NoisePub != sDev.NoisePub ||
			match.OperatePub != sDev.OperatePub ||
			!equalPermSets(match.Permissions, sDev.Permissions) {
			s.close(false, true)
		} else {
			s.mu.Lock()
			s.device = match
			s.mu.Unlock()
		}
	}
}

func equalPermSets(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	ca := append([]string(nil), a...)
	cb := append([]string(nil), b...)
	sort.Strings(ca)
	sort.Strings(cb)
	return slices.Equal(ca, cb)
}

func (h *MobileHub) noteHandshakeFailure(id []byte) {
	key := EncodeB64u(id)
	h.mu.Lock()
	defer h.mu.Unlock()
	now := h.opts.Now()
	list := append(h.failures[key], now)
	h.failures[key] = list
	if !slices.Contains(h.failureOrder, key) {
		h.failureOrder = append(h.failureOrder, key)
	}
	for len(h.failureOrder) > FailureIDsKept {
		oldest := h.failureOrder[0]
		h.failureOrder = h.failureOrder[1:]
		delete(h.failures, oldest)
	}
}

func (h *MobileHub) tooManyFailures(id []byte) bool {
	key := EncodeB64u(id)
	h.mu.Lock()
	defer h.mu.Unlock()
	cutoff := h.opts.Now().Add(-HandshakeWindow)
	raw := h.failures[key]
	kept := raw[:0]
	for _, t := range raw {
		if t.After(cutoff) {
			kept = append(kept, t)
		}
	}
	if len(kept) == 0 {
		delete(h.failures, key)
		return false
	}
	h.failures[key] = kept
	return len(kept) > HandshakeFailuresPerMin
}

func (h *MobileHub) checkServer(ctx context.Context) bool {
	h.mu.Lock()
	if h.serverCheck != nil {
		ch := h.serverCheck
		h.mu.Unlock()
		return <-ch
	}
	ch := make(chan bool, 1)
	h.serverCheck = ch
	h.mu.Unlock()

	alive := h.opts.ServerAlive(ctx)
	h.mu.Lock()
	if h.serverCheck == ch {
		h.serverCheck = nil
	}
	h.mu.Unlock()
	ch <- alive
	close(ch)
	return alive
}

// OnOpen handles a newly opened multiplexed app or pair connection from the relay.
func (h *MobileHub) OnOpen(key, role string, idBytes []byte) {
	if h.tooManyFailures(idBytes) {
		h.opts.Transport.CloseConn(key)
		return
	}
	h.mu.Lock()
	if h.stopped {
		h.mu.Unlock()
		h.opts.Transport.CloseConn(key)
		return
	}
	prev := h.sessions[key]
	if len(h.sessions) >= MaxSessions && prev == nil {
		h.mu.Unlock()
		h.opts.Log("同時の接続が多すぎるため断りました")
		h.opts.Transport.CloseConn(key)
		return
	}
	s := &session{
		hub:         h,
		key:         key,
		role:        role,
		idBytes:     append([]byte(nil), idBytes...),
		noise:       NewNoiseResponder(h.opts.NoiseKey, h.roomBytes, h.opts.Now),
		assembler:   NewAssembler(),
		chunkBeats:  make(map[uint32]int),
		activeMedia: make(map[string]context.CancelFunc),
	}
	s.handshakeTimer = time.AfterFunc(h.opts.HandshakeTimeout, func() {
		s.close(false, true)
	})
	h.sessions[key] = s
	h.mu.Unlock()

	if prev != nil {
		prev.close(false, false)
	}
}

// OnData delivers one encrypted binary Noise packet from the relay to session key.
func (h *MobileHub) OnData(key string, buffer []byte) {
	h.mu.Lock()
	s := h.sessions[key]
	h.mu.Unlock()
	if s != nil {
		s.onData(buffer)
	}
}

// OnClose handles relay notification that the app/pair WebSocket closed.
func (h *MobileHub) OnClose(key string) {
	h.mu.Lock()
	s := h.sessions[key]
	h.mu.Unlock()
	if s != nil {
		s.close(false, false)
	}
}

// OnReset closes all active sessions when the relay WebSocket resets.
func (h *MobileHub) OnReset() {
	h.mu.Lock()
	all := make([]*session, 0, len(h.sessions))
	for _, s := range h.sessions {
		all = append(all, s)
	}
	h.mu.Unlock()
	for _, s := range all {
		s.close(false, true)
	}
}

// Publish pushes fresh notices and snapshots to all authenticated app sessions.
func (h *MobileHub) Publish() {
	h.mu.Lock()
	all := make([]*session, 0, len(h.sessions))
	for _, s := range h.sessions {
		all = append(all, s)
	}
	h.mu.Unlock()
	for _, s := range all {
		s.mu.Lock()
		ready := s.role == "app" && s.ready && !s.closed
		op := s.operating
		s.mu.Unlock()
		if ready {
			go s.sendNotice()
			if op {
				go func(sess *session) {
					if !sess.sendSnapshot() {
						sess.close(false, true)
					}
				}(s)
			}
		}
	}
}

// ClientCount counts handshaken authenticated app sessions.
func (h *MobileHub) ClientCount() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	count := 0
	for _, s := range h.sessions {
		s.mu.Lock()
		if s.role == "app" && s.ready && !s.closed {
			count++
		}
		s.mu.Unlock()
	}
	return count
}

// CurrentPairing returns the active Pairing object if any.
func (h *MobileHub) CurrentPairing() *Pairing {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.pairing
}

// SetCandidateHook registers a callback invoked when a pairing candidate connects.
func (h *MobileHub) SetCandidateHook(p *Pairing, fn func(*PairingCandidate)) int64 {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.nextHookID++
	id := h.nextHookID
	h.candHooks[id] = fn
	return id
}

// ClearCandidateHook removes a candidate notification callback.
func (h *MobileHub) ClearCandidateHook(id int64) {
	h.mu.Lock()
	defer h.mu.Unlock()
	delete(h.candHooks, id)
}

func (h *MobileHub) notifyCandidate(cand *PairingCandidate) {
	h.mu.Lock()
	hooks := make([]func(*PairingCandidate), 0, len(h.candHooks))
	for _, fn := range h.candHooks {
		hooks = append(hooks, fn)
	}
	h.mu.Unlock()
	for _, fn := range hooks {
		fn(cand)
	}
}

// StartPairing starts a new active QR pairing session.
func (h *MobileHub) StartPairing(pcName string, permissions []string) (*Pairing, error) {
	h.mu.Lock()
	if h.pairing != nil && h.pairing.Active() {
		h.mu.Unlock()
		return nil, errors.New("既にペアリングが実行中です")
	}
	h.mu.Unlock()

	p, err := NewPairing(h.opts.Relay, h.opts.NoiseKey.PublicKey, pcName, permissions, h.opts.Now, PairTTL)
	if err != nil {
		return nil, err
	}
	h.mu.Lock()
	if h.pairing != nil {
		h.pairing.Close()
	}
	if h.pairingTimer != nil {
		h.pairingTimer.Stop()
	}
	h.pairing = p
	wait := time.Until(time.Unix(p.exp, 0)) + 50*time.Millisecond
	if h.opts.Now != nil {
		wait = time.Duration(max(0, p.exp-h.opts.Now().Unix()))*time.Second + 50*time.Millisecond
	}
	h.pairingTimer = time.AfterFunc(wait, func() {
		h.mu.Lock()
		same := h.pairing == p
		exc := h.confirming
		h.mu.Unlock()
		if same {
			h.ClosePairing(exc)
		}
	})
	h.mu.Unlock()
	return p, nil
}

// ConfirmPairing verifies a 6-digit SAS code and commits the device to devices.json.
func (h *MobileHub) ConfirmPairing(code string) (*DeviceRecord, bool, error) {
	h.mu.Lock()
	pairing := h.pairing
	h.mu.Unlock()
	if pairing == nil {
		return nil, false, nil
	}
	cand := pairing.Confirm(code)
	if cand == nil {
		active := pairing.Active()
		if !active {
			h.ClosePairing(nil)
		}
		return nil, active, nil
	}

	// Find candidate's owning session.
	var sess *session
	h.mu.Lock()
	for _, s := range h.sessions {
		if s.candidate == cand {
			sess = s
			break
		}
	}
	h.confirming = sess
	h.mu.Unlock()

	if sess == nil {
		return nil, pairing.Active(), errors.New("候補の接続が見つかりません")
	}
	paired := false
	defer func() {
		h.mu.Lock()
		if h.confirming == sess {
			h.confirming = nil
		}
		h.mu.Unlock()
		if !paired {
			sess.close(false, true)
		}
	}()

	var devID [16]byte
	if _, err := rand.Read(devID[:]); err != nil {
		return nil, pairing.Active(), err
	}
	dev := DeviceRecord{
		Device:      EncodeB64u(devID[:]),
		NoisePub:    EncodeB64u(cand.NoisePublic),
		OperatePub:  cand.OperatePub,
		Name:        cand.Name,
		Permissions: append([]string(nil), pairing.permissions...),
		Created:     h.opts.Now().UTC().Format(time.RFC3339Nano),
	}
	if _, err := AddDevice(h.opts.ConfigDir, dev); err != nil {
		return nil, pairing.Active(), err
	}
	h.ReloadDevices()

	sess.mu.Lock()
	sClosed := sess.closed
	sess.mu.Unlock()

	h.mu.Lock()
	found := false
	for _, d := range h.devices {
		if d.Device == dev.Device {
			found = true
			break
		}
	}
	h.mu.Unlock()
	if sClosed || !found {
		sess.close(false, true)
		return nil, false, h.rollbackDevice(dev, "登録を反映できませんでした")
	}

	sent := sess.send(map[string]any{
		"type":        "paired",
		"device":      dev.Device,
		"tag":         AppTag(h.opts.Relay, devID[:]),
		"name":        pairing.pcName,
		"permissions": pairing.permissions,
	})
	if !sent {
		sess.close(false, true)
		return nil, false, h.rollbackDevice(dev, "登録の知らせをスマホへ送れませんでした")
	}
	sess.mu.Lock()
	sess.paired = true
	sess.mu.Unlock()
	paired = true

	h.mu.Lock()
	same := h.pairing == pairing
	h.mu.Unlock()
	if same {
		h.ClosePairing(sess)
	}
	time.AfterFunc(10*time.Second, func() {
		sess.close(false, true)
	})
	return &dev, false, nil
}

func (h *MobileHub) rollbackDevice(dev DeviceRecord, reason string) error {
	if _, err := RevokeDevice(h.opts.ConfigDir, dev.Device); err != nil {
		msg := fmt.Sprintf("%s。取り消しにも失敗したため、端末 ID %s が devices.json に残っているかもしれません。devices.json を読めるように直してから「ikesu bridge android revoke %s」で外してください（%v）",
			reason, dev.Device, dev.Device, err)
		h.opts.Log(msg)
		return errors.New(msg)
	}
	h.ReloadDevices()
	return errors.New(reason)
}

// ClosePairing tears down any active QR pairing except session exceptSess.
func (h *MobileHub) ClosePairing(except ...*session) {
	var skip *session
	if len(except) > 0 {
		skip = except[0]
	}
	h.mu.Lock()
	pairing := h.pairing
	h.pairing = nil
	if h.pairingTimer != nil {
		h.pairingTimer.Stop()
		h.pairingTimer = nil
	}
	all := make([]*session, 0, len(h.sessions))
	for _, s := range h.sessions {
		all = append(all, s)
	}
	h.mu.Unlock()
	if pairing == nil {
		return
	}
	for _, s := range all {
		if s.role == "pair" && s != skip {
			s.close(false, true)
		}
	}
	pairing.Close()
}

// ---- session methods ------------------------------------------------------

func (s *session) abortMediaFetches() {
	s.mu.Lock()
	cancels := make([]context.CancelFunc, 0, len(s.activeMedia))
	for _, fn := range s.activeMedia {
		cancels = append(cancels, fn)
	}
	s.activeMedia = make(map[string]context.CancelFunc)
	s.mu.Unlock()
	for _, fn := range cancels {
		fn()
	}
}

func (s *session) close(failedHandshake, notifyRelay bool) {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	if s.handshakeTimer != nil {
		s.handshakeTimer.Stop()
		s.handshakeTimer = nil
	}
	slot := s.slot
	cand := s.candidate
	s.slot = nil
	s.candidate = nil
	s.mu.Unlock()

	if failedHandshake {
		s.hub.noteHandshakeFailure(s.idBytes)
	}
	s.abortMediaFetches()
	s.stopOperating(false)
	s.closeScreen(false)

	s.hub.mu.Lock()
	pairing := s.hub.pairing
	if s.hub.sessions[s.key] == s {
		delete(s.hub.sessions, s.key)
	}
	s.hub.mu.Unlock()

	if pairing != nil {
		if slot != nil {
			pairing.Release(slot)
		}
		if cand != nil {
			pairing.DropCandidate(cand)
		}
	}
	if notifyRelay {
		s.hub.opts.Transport.CloseConn(s.key)
	}
}

func (s *session) send(value any) bool {
	s.mu.Lock()
	closed := s.closed || !s.ready
	s.mu.Unlock()
	if closed {
		return false
	}
	if s.noise.NeedsRenewal() {
		s.close(false, true)
		return false
	}
	parts, err := EncodeMessage(value, func() uint32 {
		s.mu.Lock()
		defer s.mu.Unlock()
		s.msgIDSeq++
		return s.msgIDSeq
	})
	if err != nil {
		s.hub.opts.Log(fmt.Sprintf("送信に失敗: %v", err))
		s.close(false, true)
		return false
	}
	for _, part := range parts {
		ct, err := s.noise.Encrypt(part)
		if err != nil || !s.hub.opts.Transport.SendData(s.key, ct) {
			s.hub.opts.Log("送信に失敗: 中継につながっていません")
			s.close(false, true)
			return false
		}
	}
	return true
}

func (s *session) onData(buffer []byte) {
	s.mu.Lock()
	closed := s.closed
	ready := s.ready
	s.mu.Unlock()
	if closed {
		return
	}
	if !ready {
		s.handshake(buffer)
		return
	}
	plain, err := s.noise.Decrypt(buffer)
	if err != nil {
		s.close(false, true)
		return
	}
	s.mu.Lock()
	allowChunk := s.role == "app" && s.operating
	if plain[0] == 0x01 && !allowChunk {
		s.mu.Unlock()
		s.close(false, true)
		return
	}
	chunkID, isChunk := ChunkID(plain)
	if isChunk {
		if _, exists := s.chunkBeats[chunkID]; !exists {
			s.chunkBeats[chunkID] = s.beatN
		}
	}
	rawJSON, complete, pushErr := s.assembler.Push(plain)
	if pushErr != nil {
		s.mu.Unlock()
		s.close(false, true)
		return
	}
	s.messageBeat = s.beatN
	s.startBeat = s.beatN
	if isChunk && complete {
		s.startBeat = s.chunkBeats[chunkID]
		delete(s.chunkBeats, chunkID)
	}
	role := s.role
	s.mu.Unlock()

	if !complete {
		return
	}
	if role == "pair" {
		s.onPair(rawJSON)
	} else {
		s.onApp(rawJSON)
	}
}

func (s *session) handshake(buffer []byte) {
	remote, err := s.noise.ReceiveFirst(buffer)
	if err != nil {
		s.close(true, true)
		return
	}
	if s.role == "app" {
		devID := EncodeB64u(s.idBytes)
		remoteB64 := EncodeB64u(remote)
		s.hub.mu.Lock()
		var matched *DeviceRecord
		for i := range s.hub.devices {
			if s.hub.devices[i].Device == devID {
				cp := s.hub.devices[i]
				matched = &cp
				break
			}
		}
		s.hub.mu.Unlock()
		if matched == nil || !ConstantEqual(matched.NoisePub, remoteB64) {
			s.close(true, true)
			return
		}
		s.mu.Lock()
		s.device = matched
		s.mu.Unlock()
	} else {
		s.hub.mu.Lock()
		pairing := s.hub.pairing
		s.hub.mu.Unlock()
		var slot *struct{}
		if pairing != nil && pairing.Matches(s.idBytes) {
			slot = pairing.Reserve()
		}
		if slot == nil {
			s.close(true, true)
			return
		}
		s.mu.Lock()
		s.slot = slot
		s.mu.Unlock()
	}

	reply, err := s.noise.Reply()
	if err != nil {
		s.close(true, true)
		return
	}
	if !s.hub.opts.Transport.SendData(s.key, reply) {
		s.close(false, true)
		return
	}

	s.mu.Lock()
	s.ready = true
	if s.handshakeTimer != nil {
		s.handshakeTimer.Stop()
		s.handshakeTimer = nil
	}
	role := s.role
	dev := s.device
	s.mu.Unlock()

	if role == "app" && dev != nil {
		// Evict any older sessions for the same authenticated device so half-open
		// mobile WebSockets do not accumulate and exhaust the relay's MAX_APPS slots.
		s.hub.evictOtherAppSessions(dev.Device, s)
		s.hub.opts.Log(fmt.Sprintf("%s が接続しました", dev.Name))
		go s.sendNotice()
	}
}

func (h *MobileHub) evictOtherAppSessions(deviceID string, keep *session) {
	h.mu.Lock()
	candidates := make([]*session, 0, len(h.sessions))
	for _, other := range h.sessions {
		if other != keep && other.role == "app" {
			candidates = append(candidates, other)
		}
	}
	h.mu.Unlock()

	for _, other := range candidates {
		other.mu.Lock()
		sameDevice := other.device != nil && other.device.Device == deviceID && !other.closed
		other.mu.Unlock()
		if sameDevice {
			other.close(false, true)
		}
	}
}

func (s *session) onPair(raw []byte) {
	s.mu.Lock()
	alreadyPairedOrCand := s.paired || s.candidate != nil
	slot := s.slot
	s.mu.Unlock()
	if alreadyPairedOrCand {
		s.close(false, true)
		return
	}
	fields, ok := hasOnlyKeys(raw, []string{"type", "proof", "name", "operate"})
	if !ok {
		s.close(false, true)
		return
	}
	var msg struct {
		Type    string `json:"type"`
		Proof   string `json:"proof"`
		Name    string `json:"name"`
		Operate string `json:"operate"`
	}
	if json.Unmarshal(raw, &msg) != nil || msg.Type != "pair" || len(fields) != 4 {
		s.close(false, true)
		return
	}
	s.hub.mu.Lock()
	pairing := s.hub.pairing
	s.hub.mu.Unlock()
	if pairing == nil {
		s.close(false, true)
		return
	}
	rs := s.noise.re
	_ = rs
	cand, errCode := pairing.SubmitProof(slot, s.noise.Hash(), msg.Proof, msg.Name, msg.Operate, s.noise.rs)
	if errCode != "" || cand == nil {
		if errCode == "proof" {
			s.hub.opts.Log("ペアリングの proof が合いません")
			if !pairing.Active() {
				s.hub.opts.Log("外れが続いたため、この QR を無効にしました")
			}
		}
		s.close(false, true)
		return
	}
	s.mu.Lock()
	s.slot = nil
	s.candidate = cand
	s.mu.Unlock()

	s.hub.opts.Log(fmt.Sprintf("ペアリング候補が来ました（%s）。PC の端末に 6 桁を入力してください", cand.Name))
	s.hub.notifyCandidate(cand)
}

func (s *session) can(permission string) bool {
	s.mu.Lock()
	dev := s.device
	s.mu.Unlock()
	return dev != nil && slices.Contains(dev.Permissions, permission)
}

func (s *session) sendNotice() {
	s.mu.Lock()
	ok := s.ready && !s.closed
	s.mu.Unlock()
	if !ok || !s.can("notify") {
		return
	}
	items := s.hub.opts.Snapshot(context.Background())
	notices := make([]map[string]any, 0, len(items))
	for _, item := range items {
		id, _ := item["id"].(string)
		created := item["created_unix_ms"]
		if s.hub.opts.CreatedOf != nil {
			if c := s.hub.opts.CreatedOf(id); c > 0 {
				created = c
			}
		}
		origin := item["location"]
		if origin == nil {
			origin = ""
		}
		title := item["raw_title"]
		if title == nil {
			title = item["title"]
		}
		if title == nil {
			title = ""
		}
		notify := true
		if b, isBool := item["notify"].(bool); isBool {
			notify = b
		}
		notices = append(notices, map[string]any{
			"id":              id,
			"title":           title,
			"origin":          origin,
			"created_unix_ms": created,
			"notify":          notify,
		})
	}
	s.send(map[string]any{"type": "notice", "decisions": notices})
}

func (s *session) sendSnapshot() bool {
	s.mu.Lock()
	op := s.operating && !s.closed
	s.mu.Unlock()
	if !op {
		return true
	}
	decisions := s.hub.opts.Snapshot(context.Background())
	s.mu.Lock()
	op = s.operating && !s.closed
	s.mu.Unlock()
	if !op {
		return true
	}
	return s.send(map[string]any{"type": "snapshot", "decisions": decisions})
}

func (s *session) startOperating() {
	s.stopOperating(false)
	now := s.hub.opts.Now()
	untilMS := now.Add(s.hub.opts.IdleTimeout).UnixMilli()

	s.mu.Lock()
	s.operating = true
	s.untilMS = untilMS
	if s.idleTimer != nil {
		s.idleTimer.Stop()
	}
	s.idleTimer = time.AfterFunc(s.hub.opts.IdleTimeout, func() { s.stopOperating(true) })
	s.mu.Unlock()

	if !s.send(map[string]any{"type": "operate_ok", "until": untilMS}) {
		return
	}

	bctx, bcancel := context.WithCancel(context.Background())
	s.mu.Lock()
	if s.beatTickerCancel != nil {
		s.beatTickerCancel()
	}
	s.beatTickerCancel = bcancel
	s.mu.Unlock()

	go func() {
		ticker := time.NewTicker(s.hub.opts.BeatInterval)
		defer ticker.Stop()
		for {
			select {
			case <-bctx.Done():
				return
			case <-ticker.C:
				s.mu.Lock()
				if !s.operating || s.closed {
					s.mu.Unlock()
					return
				}
				s.beatN++
				n := s.beatN
				s.mu.Unlock()
				s.send(map[string]any{"type": "beat", "n": n})
			}
		}
	}()

	go func() {
		if !s.sendSnapshot() {
			s.close(false, true)
		}
	}()
}

func (s *session) touch() {
	untilMS := s.hub.opts.Now().Add(s.hub.opts.IdleTimeout).UnixMilli()
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.operating || s.closed {
		return
	}
	s.untilMS = untilMS
	if s.idleTimer != nil {
		s.idleTimer.Reset(s.hub.opts.IdleTimeout)
	}
}

func (s *session) stopOperating(notify bool) {
	s.mu.Lock()
	if s.idleTimer != nil {
		s.idleTimer.Stop()
		s.idleTimer = nil
	}
	if s.beatTickerCancel != nil {
		s.beatTickerCancel()
		s.beatTickerCancel = nil
	}
	was := s.operating
	s.operating = false
	s.mu.Unlock()

	s.abortMediaFetches()
	s.closeScreen(true)
	if was && notify {
		s.send(map[string]any{"type": "operate_expired"})
		s.close(false, true)
	}
}

func (s *session) fresh(hasBeat bool, beat int, fromStart bool) bool {
	if !hasBeat {
		return true
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	at := s.messageBeat
	if fromStart {
		at = s.startBeat
	}
	return beat <= s.beatN && at-beat < 2
}

func (s *session) closeScreen(notify bool) {
	s.mu.Lock()
	scr := s.screen
	s.screen = nil
	s.mu.Unlock()
	if scr == nil {
		return
	}
	scr.Close()
	if notify {
		s.send(map[string]any{"type": "screen_closed", "screen": scr.ID()})
	}
}

func (s *session) onScreen(raw []byte, msgType string) {
	s.mu.Lock()
	devName := "device"
	devID := ""
	if s.device != nil {
		devName = s.device.Name
		devID = s.device.Device
	}
	op := s.operating
	s.mu.Unlock()

	deny := func(text string) {
		s.hub.opts.Log(fmt.Sprintf("%s: 画面の要求（%s）を断りました: %s", devName, msgType, text))
		s.send(map[string]any{"type": "error", "message": text})
	}
	if !op {
		deny("operate required")
		return
	}

	switch msgType {
	case "screen_open":
		fields, ok := hasOnlyKeys(raw, []string{"type", "cols", "rows"})
		if !ok || len(fields) != 3 {
			s.close(false, true)
			return
		}
		var req struct {
			Cols int `json:"cols"`
			Rows int `json:"rows"`
		}
		if json.Unmarshal(raw, &req) != nil || !ValidScreenSize(req.Cols, req.Rows) {
			s.close(false, true)
			return
		}
		if !s.can("screen") {
			deny("permission denied")
			return
		}
		s.closeScreen(true)

		s.mu.Lock()
		if s.screenChecking {
			s.screenWanted = &screenOpenReq{cols: req.Cols, rows: req.Rows}
			s.mu.Unlock()
			return
		}
		s.screenChecking = true
		s.mu.Unlock()

		alive := s.hub.checkServer(context.Background())

		s.mu.Lock()
		s.screenChecking = false
		if s.screenWanted != nil {
			req.Cols = s.screenWanted.cols
			req.Rows = s.screenWanted.rows
			s.screenWanted = nil
		}
		stillOp := s.operating && !s.closed
		s.mu.Unlock()

		if !alive {
			deny("ikesu のサーバーにつながりません")
			return
		}
		if !stillOp || !s.can("screen") {
			return
		}
		s.closeScreen(true)

		s.hub.mu.Lock()
		id := s.hub.nextScreenID
		s.hub.nextScreenID++
		s.hub.mu.Unlock()

		var selectionFile string
		if s.hub.opts.ConfigDir != "" && isValidSelectionDevice(devID) {
			selectionFile = filepath.Join(s.hub.opts.ConfigDir, "screens", devID+".json")
		}
		scr, err := s.hub.opts.OpenScreen(id, req.Cols, req.Rows, selectionFile,
			func(seq int, data []byte) {
				s.send(map[string]any{
					"type":   "screen_data",
					"screen": id,
					"seq":    seq,
					"data":   base64.StdEncoding.EncodeToString(data),
				})
			},
			func(info ScreenExitInfo) {
				if !info.ClosedByUs {
					s.hub.opts.Log(fmt.Sprintf("%s: 画面の ikesu が終わりました（終了コード %d）: %q", devName, info.ExitCode, CleanHeadText(info.Head)))
				}
				s.mu.Lock()
				match := s.screen != nil && s.screen.ID() == id
				if match {
					s.screen = nil
				}
				s.mu.Unlock()
				if match {
					s.send(map[string]any{"type": "screen_closed", "screen": id})
				}
			},
		)
		if err != nil {
			s.hub.opts.Log(fmt.Sprintf("画面を開けません: %v", err))
			deny("画面を開けません")
			return
		}
		s.mu.Lock()
		s.screen = scr
		s.mu.Unlock()
		s.touch()
		s.hub.opts.Log(fmt.Sprintf("%s: 画面を開きました（%d×%d）", devName, req.Cols, req.Rows))
		s.send(map[string]any{"type": "screen_opened", "screen": id, "cols": req.Cols, "rows": req.Rows, "terminal_reply": true})

	case "screen_input", "screen_reply":
		fields, ok := hasOnlyKeys(raw, []string{"type", "screen", "beat", "data"})
		if !ok {
			s.close(false, true)
			return
		}
		var req struct {
			Type   string `json:"type"`
			Screen *int   `json:"screen"`
			Beat   *int   `json:"beat"`
			Data   string `json:"data"`
		}
		if _, hasData := fields["data"]; !hasData || json.Unmarshal(raw, &req) != nil || len(req.Data) > MaxScreenInput*2 {
			s.close(false, true)
			return
		}
		if !s.can("input") {
			deny("permission denied")
			return
		}
		if req.Beat == nil || !s.fresh(true, *req.Beat, false) {
			deny("stale beat")
			return
		}
		s.mu.Lock()
		scr := s.screen
		s.mu.Unlock()
		if scr == nil || req.Screen == nil || scr.ID() != *req.Screen {
			s.hub.opts.Log(fmt.Sprintf("%s: 閉じている画面（%v）への入力を受け取ったため画面終了を通知します", devName, req.Screen))
			if req.Screen != nil && *req.Screen >= 0 {
				s.send(map[string]any{"type": "screen_closed", "screen": *req.Screen})
			}
			return
		}
		dataBytes, err := base64.StdEncoding.DecodeString(req.Data)
		if err != nil || len(dataBytes) > MaxScreenInput {
			s.close(false, true)
			return
		}
		if req.Type == "screen_reply" {
			if !isAllowedTerminalReply(dataBytes) {
				return
			}
			scr.Write(dataBytes)
			return
		}
		s.touch()
		scr.Write(dataBytes)

	case "screen_file":
		fields, ok := hasOnlyKeys(raw, []string{"type", "screen", "beat", "name", "data"})
		if !ok {
			s.close(false, true)
			return
		}
		var req struct {
			Screen *int    `json:"screen"`
			Beat   *int    `json:"beat"`
			Name   *string `json:"name"`
			Data   *string `json:"data"`
		}
		maxB64 := ((MaxFileBytes + 2) / 3) * 4
		if _, okName := fields["name"]; !okName || json.Unmarshal(raw, &req) != nil || req.Name == nil || req.Data == nil || len(*req.Data) > maxB64+4 {
			s.close(false, true)
			return
		}
		if !s.can("input") {
			deny("permission denied")
			return
		}
		if req.Beat == nil || !s.fresh(true, *req.Beat, true) {
			deny("stale beat")
			return
		}
		s.mu.Lock()
		scr := s.screen
		s.mu.Unlock()
		if scr == nil || req.Screen == nil || scr.ID() != *req.Screen {
			return
		}
		dataBytes, err := base64.StdEncoding.DecodeString(*req.Data)
		if err != nil {
			deny("保存できませんでした: base64 が不正です")
			return
		}
		if int64(len(dataBytes)) > MaxFileBytes {
			deny("ファイルが大きすぎます")
			return
		}
		savedPath, err := s.hub.opts.SaveFile(*req.Name, dataBytes)
		if err != nil {
			deny(fmt.Sprintf("保存できませんでした: %v", err))
			return
		}
		s.hub.opts.Log(fmt.Sprintf("%s: スマホのファイルを保存しました: %s", devName, savedPath))
		s.touch()
		scr.Write([]byte(fmt.Sprintf("\x1b[200~%s \x1b[201~", ShellQuote(savedPath))))
		s.send(map[string]any{"type": "screen_file_saved", "screen": scr.ID(), "path": savedPath})

	case "screen_resize":
		fields, ok := hasOnlyKeys(raw, []string{"type", "screen", "cols", "rows"})
		if !ok || len(fields) != 4 {
			s.close(false, true)
			return
		}
		var req struct {
			Screen int `json:"screen"`
			Cols   int `json:"cols"`
			Rows   int `json:"rows"`
		}
		if json.Unmarshal(raw, &req) != nil || !ValidScreenSize(req.Cols, req.Rows) {
			s.close(false, true)
			return
		}
		if !s.can("screen") {
			deny("permission denied")
			return
		}
		s.mu.Lock()
		scr := s.screen
		s.mu.Unlock()
		if scr != nil && scr.ID() == req.Screen {
			s.touch()
			scr.Resize(req.Cols, req.Rows)
		}

	case "screen_close":
		fields, ok := hasOnlyKeys(raw, []string{"type", "screen"})
		if !ok || len(fields) != 2 {
			s.close(false, true)
			return
		}
		var req struct {
			Screen int `json:"screen"`
		}
		if json.Unmarshal(raw, &req) != nil {
			s.close(false, true)
			return
		}
		s.mu.Lock()
		scr := s.screen
		s.mu.Unlock()
		if scr != nil && scr.ID() == req.Screen {
			s.closeScreen(true)
		}

	default:
		s.close(false, true)
	}
}

func (s *session) onApp(raw []byte) {
	var head struct {
		Type     string  `json:"type"`
		Sequence *string `json:"sequence,omitempty"`
		Beat     *int    `json:"beat,omitempty"`
	}
	if json.Unmarshal(raw, &head) != nil || head.Type == "" {
		s.close(false, true)
		return
	}
	switch head.Type {
	case "operate":
		fields, ok := hasOnlyKeys(raw, []string{"type", "hashes", "sig"})
		if !ok || len(fields) != 3 {
			s.close(false, true)
			return
		}
		var req struct {
			Hashes []string `json:"hashes"`
			Sig    string   `json:"sig"`
		}
		s.mu.Lock()
		dev := s.device
		op := s.operating
		until := s.untilMS
		s.mu.Unlock()
		canAny := s.can("answer") || s.can("screen") || s.can("input")
		if json.Unmarshal(raw, &req) != nil || !canAny || dev == nil || !VerifyOperate(dev.OperatePub, s.noise.Hash(), req.Hashes, req.Sig) {
			s.send(map[string]any{"type": "error", "message": "operate rejected"})
			s.close(false, true)
			return
		}
		if op {
			s.send(map[string]any{"type": "operate_ok", "until": until})
			return
		}
		s.startOperating()

	case "shown":
		ids, err := ValidateShown(raw)
		if err != nil {
			s.close(false, true)
			return
		}
		s.hub.opts.Shown(context.Background(), ids)

	case "operate_end":
		s.stopOperating(true)

	case "media_fetch":
		go s.handleMediaFetch(raw)

	case "media_cancel":
		s.handleMediaCancel(raw)

	default:
		if strings.HasPrefix(head.Type, "screen_") {
			s.onScreen(raw, head.Type)
			return
		}
		if head.Type != "answer" && head.Type != "later" {
			s.close(false, true)
			return
		}
		s.mu.Lock()
		op := s.operating
		s.mu.Unlock()
		if !op {
			s.send(map[string]any{"type": "error", "sequence": head.Sequence, "message": "operate required"})
			return
		}
		if !s.can("answer") {
			s.send(map[string]any{"type": "error", "sequence": head.Sequence, "message": "permission denied"})
			return
		}
		if head.Beat != nil && !s.fresh(true, *head.Beat, true) {
			s.send(map[string]any{"type": "error", "sequence": head.Sequence, "message": "stale beat"})
			return
		}
		// Strip optional "beat" field before validating answer/later schema.
		var rawMap map[string]json.RawMessage
		if json.Unmarshal(raw, &rawMap) != nil {
			s.close(false, true)
			return
		}
		delete(rawMap, "beat")
		stripped, _ := json.Marshal(rawMap)
		s.touch()

		if head.Type == "answer" {
			ans, err := ValidateAnswer(stripped)
			if err != nil {
				s.send(map[string]any{"type": "error", "sequence": head.Sequence, "message": err.Error()})
				return
			}
			resp, err := s.hub.opts.Answer(context.Background(), ans)
			if err != nil {
				s.send(map[string]any{"type": "error", "sequence": ans.Sequence, "message": err.Error()})
				return
			}
			out := map[string]any{"type": "answer_result", "sequence": ans.Sequence}
			for k, v := range resp {
				out[k] = v
			}
			s.send(out)
		} else {
			fields, ok := hasOnlyKeys(stripped, []string{"type", "id"})
			if !ok || len(fields) != 2 {
				s.close(false, true)
				return
			}
			var lat struct {
				ID string `json:"id"`
			}
			if json.Unmarshal(stripped, &lat) != nil || lat.ID == "" {
				s.close(false, true)
				return
			}
			if err := s.hub.opts.Later(lat.ID); err != nil {
				s.send(map[string]any{"type": "error", "message": err.Error()})
			}
		}
	}
}

func validRequestID(id string) bool {
	if len(id) == 0 || len(id) > 64 {
		return false
	}
	for i := 0; i < len(id); i++ {
		c := id[i]
		ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok {
			return false
		}
	}
	return true
}

func (s *session) handleMediaCancel(raw []byte) {
	fields, ok := hasOnlyKeys(raw, []string{"type", "request_id"})
	if !ok || len(fields) != 2 {
		s.close(false, true)
		return
	}
	var req struct {
		RequestID string `json:"request_id"`
	}
	if json.Unmarshal(raw, &req) != nil || !validRequestID(req.RequestID) {
		s.close(false, true)
		return
	}
	s.mu.Lock()
	cancel := s.activeMedia[req.RequestID]
	s.mu.Unlock()
	if cancel != nil {
		cancel()
	}
}

func (s *session) handleMediaFetch(raw []byte) {
	fields, ok := hasOnlyKeys(raw, []string{"type", "request_id", "decision_id", "key", "path"})
	if !ok {
		s.close(false, true)
		return
	}
	var req struct {
		RequestID  string  `json:"request_id"`
		DecisionID *string `json:"decision_id"`
		Key        *string `json:"key"`
		Path       *string `json:"path"`
	}
	if _, hasReq := fields["request_id"]; !hasReq || json.Unmarshal(raw, &req) != nil || !validRequestID(req.RequestID) {
		s.close(false, true)
		return
	}
	reqID := req.RequestID
	fail := func(msg string) {
		s.send(map[string]any{"type": "media_error", "request_id": reqID, "message": msg})
	}

	s.mu.Lock()
	op := s.operating && !s.closed
	_, exists := s.activeMedia[reqID]
	tooMany := len(s.activeMedia) >= MaxActiveMediaFetches
	s.mu.Unlock()

	if !op {
		fail("operate required")
		return
	}
	if exists || tooMany {
		fail("同時取得の上限に達しました")
		return
	}
	byDecision := req.DecisionID != nil && req.Key != nil && req.Path == nil
	byPath := req.Path != nil && req.DecisionID == nil && req.Key == nil
	if !byDecision && !byPath {
		fail("取得対象が不正です")
		return
	}
	if byDecision && !s.can("answer") {
		fail("permission denied")
		return
	}
	if byPath && !s.can("screen") && !s.can("answer") {
		fail("permission denied")
		return
	}

	mctx, mcancel := context.WithCancel(context.Background())
	s.mu.Lock()
	s.activeMedia[reqID] = mcancel
	s.mu.Unlock()

	var res *MediaPayload
	defer func() {
		mcancel()
		s.mu.Lock()
		delete(s.activeMedia, reqID)
		s.mu.Unlock()
		if res != nil && res.Cleanup != nil {
			res.Cleanup()
		}
	}()

	s.touch()
	var err error
	if byDecision {
		res, err = s.hub.opts.FetchDecisionMedia(mctx, *req.DecisionID, *req.Key)
	} else {
		res, err = s.hub.opts.FetchLocalMedia(mctx, *req.Path)
	}
	if mctx.Err() != nil {
		return
	}
	s.mu.Lock()
	stillOp := s.operating && !s.closed
	s.mu.Unlock()
	if !stillOp {
		return
	}
	if err != nil {
		fail(err.Error())
		return
	}
	size := res.Size
	if size == 0 && len(res.Buffer) > 0 {
		size = int64(len(res.Buffer))
	}
	if !s.send(map[string]any{
		"type":       "media_meta",
		"request_id": reqID,
		"name":       res.Name,
		"mime":       res.Mime,
		"kind":       res.Kind,
		"size":       size,
	}) {
		return
	}

	hasher := sha256.New()
	chunkIdx := 0
	sendSlice := func(slice []byte) bool {
		if mctx.Err() != nil {
			return false
		}
		s.mu.Lock()
		alive := s.operating && !s.closed
		s.mu.Unlock()
		if !alive {
			return false
		}
		_, _ = hasher.Write(slice)
		s.touch()
		ok := s.send(map[string]any{
			"type":       "media_chunk",
			"request_id": reqID,
			"index":      chunkIdx,
			"data":       base64.StdEncoding.EncodeToString(slice),
		})
		chunkIdx++
		return ok
	}

	if res.Buffer != nil {
		for offset := 0; offset < len(res.Buffer); offset += MediaChunkBytes {
			end := min(len(res.Buffer), offset+MediaChunkBytes)
			if !sendSlice(res.Buffer[offset:end]) {
				return
			}
		}
	} else if res.Open != nil {
		rc, oerr := res.Open()
		if oerr != nil {
			if mctx.Err() == nil {
				fail(oerr.Error())
			}
			return
		}
		defer rc.Close()
		buf := make([]byte, MediaChunkBytes)
		for {
			if mctx.Err() != nil {
				return
			}
			n, rerr := io.ReadFull(rc, buf)
			if n > 0 {
				if !sendSlice(buf[:n]) {
					return
				}
			}
			if rerr == io.EOF || rerr == io.ErrUnexpectedEOF {
				break
			}
			if rerr != nil {
				if mctx.Err() == nil {
					fail(rerr.Error())
				}
				return
			}
		}
	} else {
		fail("メディアを読み込めませんでした")
		return
	}

	s.mu.Lock()
	stillOp = s.operating && !s.closed
	s.mu.Unlock()
	if mctx.Err() == nil && stillOp {
		s.send(map[string]any{
			"type":       "media_end",
			"request_id": reqID,
			"sha256":     hex.EncodeToString(hasher.Sum(nil)),
		})
	}
}

// Keep binary import used for framing/tests if needed.
var _ = binary.BigEndian
