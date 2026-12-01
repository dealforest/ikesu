package android

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"net/http"
	"sync"
	"time"

	"github.com/coder/websocket"
)

const (
	frameOpen  byte = 0x01
	frameData  byte = 0x02
	frameClose byte = 0x03
	frameAllow byte = 0x04

	MaxFrame = 65535
)

// Transport abstracts outbound relay data/close operations for Hub testing.
type Transport interface {
	SendData(connKey string, data []byte) bool
	CloseConn(connKey string)
	SetAllow(deviceIDs [][]byte)
}

// RelayTag computes lower-hex HMAC-SHA256(relayKey, label || parts...).
func RelayTag(relayKey []byte, label string, parts ...[]byte) string {
	mac := hmac.New(sha256.New, relayKey)
	_, _ = mac.Write([]byte(label))
	for _, p := range parts {
		_, _ = mac.Write(p)
	}
	return hex.EncodeToString(mac.Sum(nil))
}

// ExpBytes encodes a Unix timestamp (seconds) as big-endian uint64.
func ExpBytes(exp int64) []byte {
	var b [8]byte
	binary.BigEndian.PutUint64(b[:], uint64(exp))
	return b[:]
}

// AppTag returns the Authorization tag for an app WebSocket connection.
func AppTag(relay RelayConfig, device16 []byte) string {
	roomBytes, _ := DecodeB64u(relay.Room, 32)
	return RelayTag(relay.RelayKey, "app", roomBytes, device16)
}

// PairTag returns the Authorization tag for a pairing WebSocket connection.
func PairTag(relay RelayConfig, pairing16 []byte, exp int64) string {
	roomBytes, _ := DecodeB64u(relay.Room, 32)
	return RelayTag(relay.RelayKey, "pair", roomBytes, pairing16, ExpBytes(exp))
}

// RelayClient maintains the single outbound WebSocket connection to Cloudflare Relay.
type RelayClient struct {
	Relay          RelayConfig
	OnOpen         func(connKey, role string, idBytes []byte)
	OnData         func(connKey string, data []byte)
	OnClose        func(connKey string)
	OnReset        func()
	Log            func(string)
	MinDelay       time.Duration
	MaxDelay       time.Duration
	PingInterval   time.Duration
	MaxMissedPongs int

	mu         sync.Mutex
	ws         *websocket.Conn
	allowFrame []byte
	stopped    bool
	delay      time.Duration
	cancel     context.CancelFunc
	wg         sync.WaitGroup
}

// NewRelayClient constructs a RelayClient with protocol-standard defaults (25s ping / 2 missed pongs).
func NewRelayClient(relay RelayConfig, logFn func(string)) *RelayClient {
	if logFn == nil {
		logFn = func(string) {}
	}
	return &RelayClient{
		Relay:          relay,
		Log:            logFn,
		MinDelay:       1 * time.Second,
		MaxDelay:       30 * time.Second,
		PingInterval:   25 * time.Second,
		MaxMissedPongs: 2,
		delay:          1 * time.Second,
	}
}

// Start opens the relay WebSocket loop in a background goroutine.
func (c *RelayClient) Start() {
	c.mu.Lock()
	if c.cancel != nil {
		c.mu.Unlock()
		return
	}
	c.stopped = false
	ctx, cancel := context.WithCancel(context.Background())
	c.cancel = cancel
	c.wg.Add(1)
	c.mu.Unlock()
	go c.runLoop(ctx)
}

// Stop terminates the WebSocket connection and waits for clean shutdown.
func (c *RelayClient) Stop() {
	c.mu.Lock()
	c.stopped = true
	if c.cancel != nil {
		c.cancel()
		c.cancel = nil
	}
	ws := c.ws
	c.ws = nil
	c.mu.Unlock()
	if ws != nil {
		_ = ws.CloseNow()
	}
	c.wg.Wait()
}

func (c *RelayClient) runLoop(ctx context.Context) {
	defer c.wg.Done()
	for {
		if ctx.Err() != nil {
			return
		}
		c.connectOnce(ctx)
		if c.OnReset != nil {
			c.OnReset()
		}
		if ctx.Err() != nil {
			return
		}
		c.mu.Lock()
		wait := c.delay
		c.delay = min(c.delay*2, c.MaxDelay)
		stopped := c.stopped
		c.mu.Unlock()
		if stopped {
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
	}
}

func (c *RelayClient) connectOnce(ctx context.Context) {
	roomBytes, err := DecodeB64u(c.Relay.Room, 32)
	if err != nil {
		c.Log(fmt.Sprintf("中継の接続エラー: %v", err))
		return
	}
	tag := RelayTag(c.Relay.RelayKey, "bridge", roomBytes)
	wsURL := fmt.Sprintf("%s/v1/bridge/%s", c.Relay.URL, c.Relay.Room)

	dialCtx, dialCancel := context.WithTimeout(ctx, 30*time.Second)
	ws, _, err := websocket.Dial(dialCtx, wsURL, &websocket.DialOptions{
		HTTPHeader: http.Header{
			"Authorization": []string{"IKESU-RELAY " + tag},
		},
	})
	dialCancel()
	if err != nil {
		if ctx.Err() == nil {
			c.Log(fmt.Sprintf("中継のエラー: %v", err))
		}
		return
	}
	ws.SetReadLimit(MaxFrame + 17)

	c.mu.Lock()
	c.ws = ws
	allow := append([]byte(nil), c.allowFrame...)
	c.delay = c.MinDelay
	c.mu.Unlock()

	defer func() {
		_ = ws.CloseNow()
		c.mu.Lock()
		if c.ws == ws {
			c.ws = nil
		}
		c.mu.Unlock()
	}()

	if len(allow) > 0 {
		wctx, wcancel := context.WithTimeout(ctx, 10*time.Second)
		err := ws.Write(wctx, websocket.MessageBinary, allow)
		wcancel()
		if err != nil {
			return
		}
	}
	c.Log("中継につながりました")

	pingCancel := func() {}
	if c.PingInterval > 0 {
		pctx, pcancel := context.WithCancel(ctx)
		pingCancel = pcancel
		go c.pingLoop(pctx, ws)
	}
	defer pingCancel()

	for {
		msgType, data, err := ws.Read(ctx)
		if err != nil {
			if ctx.Err() == nil {
				c.Log(fmt.Sprintf("中継のエラー: %v", err))
			}
			return
		}
		if msgType != websocket.MessageBinary || len(data) < 17 {
			continue
		}
		kind := data[0]
		keyHex := hex.EncodeToString(data[1:17])
		switch kind {
		case frameOpen:
			if len(data) == 17+1+16 && (data[17] == 1 || data[17] == 2) {
				role := "app"
				if data[17] == 2 {
					role = "pair"
				}
				if c.OnOpen != nil {
					c.OnOpen(keyHex, role, append([]byte(nil), data[18:]...))
				}
			}
		case frameData:
			if c.OnData != nil {
				c.OnData(keyHex, append([]byte(nil), data[17:]...))
			}
		case frameClose:
			if len(data) == 17 && c.OnClose != nil {
				c.OnClose(keyHex)
			}
		}
	}
}

func (c *RelayClient) pingLoop(ctx context.Context, ws *websocket.Conn) {
	maxMissed := max(1, c.MaxMissedPongs)
	missed := 0
	ticker := time.NewTicker(c.PingInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			pctx, cancel := context.WithTimeout(ctx, min(c.PingInterval, 15*time.Second))
			err := ws.Ping(pctx)
			cancel()
			if ctx.Err() != nil {
				return
			}
			if err != nil {
				missed++
				if missed >= maxMissed {
					c.Log("中継から pong が来ないので、つなぎ直します")
					_ = ws.CloseNow()
					return
				}
			} else {
				missed = 0
			}
		}
	}
}

func buildFrame(kind byte, keyHex string, body []byte) ([]byte, error) {
	connBytes, err := hex.DecodeString(keyHex)
	if err != nil || len(connBytes) != 16 {
		return nil, fmt.Errorf("invalid conn key %q", keyHex)
	}
	buf := make([]byte, 1+16+len(body))
	buf[0] = kind
	copy(buf[1:17], connBytes)
	copy(buf[17:], body)
	return buf, nil
}

// SetAllow sends the full permitted device ID list (frame 0x04) to the relay room.
func (c *RelayClient) SetAllow(ids [][]byte) {
	if len(ids) > MaxAllow {
		c.Log("登録端末が多すぎて中継へ一覧を送れません。中継ではすべての端末を断ります")
		ids = nil
	}
	frame := make([]byte, 17+len(ids)*16)
	frame[0] = frameAllow
	offset := 17
	for _, id := range ids {
		if len(id) != 16 {
			continue
		}
		copy(frame[offset:offset+16], id)
		offset += 16
	}
	frame = frame[:offset]

	c.mu.Lock()
	c.allowFrame = frame
	ws := c.ws
	c.mu.Unlock()
	if ws != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		_ = ws.Write(ctx, websocket.MessageBinary, frame)
		cancel()
	}
}

// SendData frames a Noise packet (frame 0x02) over the open relay WebSocket.
func (c *RelayClient) SendData(connKey string, data []byte) bool {
	if len(data) > MaxFrame {
		c.Log("1通が 65,535 バイトを超えています")
		return false
	}
	c.mu.Lock()
	ws := c.ws
	c.mu.Unlock()
	if ws == nil {
		return false
	}
	frame, err := buildFrame(frameData, connKey, data)
	if err != nil {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	err = ws.Write(ctx, websocket.MessageBinary, frame)
	cancel()
	return err == nil
}

// CloseConn requests the relay to close an app/pair WebSocket (frame 0x03).
func (c *RelayClient) CloseConn(connKey string) {
	c.mu.Lock()
	ws := c.ws
	c.mu.Unlock()
	if ws == nil {
		return
	}
	frame, err := buildFrame(frameClose, connKey, nil)
	if err != nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	_ = ws.Write(ctx, websocket.MessageBinary, frame)
	cancel()
}
