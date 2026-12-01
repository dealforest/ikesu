package slack

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"strings"
	"time"
)

func wsWriteTextFrame(w io.Writer, text string) error {
	payload := []byte(text)
	var mask [4]byte
	if _, err := rand.Read(mask[:]); err != nil {
		return err
	}
	var hdr [14]byte
	hdr[0] = 0x81 // FIN + text opcode
	n := 2
	switch {
	case len(payload) < 126:
		hdr[1] = 0x80 | byte(len(payload))
	case len(payload) < 65536:
		hdr[1] = 0x80 | 126
		binary.BigEndian.PutUint16(hdr[2:4], uint16(len(payload)))
		n = 4
	default:
		hdr[1] = 0x80 | 127
		binary.BigEndian.PutUint64(hdr[2:10], uint64(len(payload)))
		n = 10
	}
	copy(hdr[n:n+4], mask[:])
	n += 4

	frame := make([]byte, n+len(payload))
	copy(frame[:n], hdr[:n])
	for i, b := range payload {
		frame[n+i] = b ^ mask[i%4]
	}
	_, err := w.Write(frame)
	return err
}

func wsReadTextMessage(r *bufio.Reader) (string, error) {
	var fragments bytes.Buffer
	for {
		var h2 [2]byte
		if _, err := io.ReadFull(r, h2[:]); err != nil {
			return "", err
		}
		fin := (h2[0] & 0x80) != 0
		opcode := h2[0] & 0x0f
		masked := (h2[1] & 0x80) != 0
		length := uint64(h2[1] & 0x7f)
		switch length {
		case 126:
			var ext [2]byte
			if _, err := io.ReadFull(r, ext[:]); err != nil {
				return "", err
			}
			length = uint64(binary.BigEndian.Uint16(ext[:]))
		case 127:
			var ext [8]byte
			if _, err := io.ReadFull(r, ext[:]); err != nil {
				return "", err
			}
			length = binary.BigEndian.Uint64(ext[:])
		}
		if length > 4*1024*1024 {
			return "", errors.New("frame too large")
		}
		var mask [4]byte
		if masked {
			if _, err := io.ReadFull(r, mask[:]); err != nil {
				return "", err
			}
		}
		payload := make([]byte, int(length))
		if _, err := io.ReadFull(r, payload); err != nil {
			return "", err
		}
		if masked {
			for i := range payload {
				payload[i] ^= mask[i%4]
			}
		}
		if opcode == 0x8 {
			return "", io.EOF
		}
		if opcode == 0x9 || opcode == 0xa {
			continue
		}
		if opcode == 0x1 || opcode == 0x0 {
			fragments.Write(payload)
			if fin {
				return fragments.String(), nil
			}
		}
	}
}

func dialUnixWebSocket(sockPath string, timeout time.Duration) (net.Conn, *bufio.Reader, error) {
	if _, err := os.Stat(sockPath); err != nil {
		return nil, nil, err
	}
	if timeout <= 0 {
		timeout = SaberaTimeout
	}
	conn, err := net.DialTimeout("unix", sockPath, timeout)
	if err != nil {
		return nil, nil, err
	}
	_ = conn.SetDeadline(time.Now().Add(timeout))

	var keyBytes [16]byte
	if _, err := rand.Read(keyBytes[:]); err != nil {
		_ = conn.Close()
		return nil, nil, err
	}
	key := base64.StdEncoding.EncodeToString(keyBytes[:])
	req := "GET / HTTP/1.1\r\n" +
		"Host: localhost\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Key: " + key + "\r\n" +
		"Sec-WebSocket-Version: 13\r\n\r\n"
	if _, err := io.WriteString(conn, req); err != nil {
		_ = conn.Close()
		return nil, nil, err
	}

	br := bufio.NewReader(conn)
	statusLine, err := br.ReadString('\n')
	if err != nil || !strings.HasPrefix(strings.ToUpper(statusLine), "HTTP/1.1 101") {
		_ = conn.Close()
		return nil, nil, errors.New("websocket upgrade failed")
	}
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			_ = conn.Close()
			return nil, nil, err
		}
		if line == "\r\n" || line == "\n" {
			break
		}
	}
	return conn, br, nil
}

// SaberaGlassesState probes ~/.sabera-relay.sock for {"glasses": "..."} and returns "" when unavailable.
func SaberaGlassesState(sockPath string, timeout time.Duration) string {
	conn, br, err := dialUnixWebSocket(sockPath, timeout)
	if err != nil {
		return ""
	}
	defer conn.Close()

	hello, _ := json.Marshal(map[string]string{"type": "hello"})
	if err := wsWriteTextFrame(conn, string(hello)); err != nil {
		return ""
	}
	raw, err := wsReadTextMessage(br)
	if err != nil {
		return ""
	}
	var reply struct {
		Glasses string `json:"glasses"`
	}
	if json.Unmarshal([]byte(raw), &reply) != nil {
		return ""
	}
	return reply.Glasses
}

// SaberaNotify sends a toast notification to the Sabera hub over its Unix domain WebSocket.
func SaberaNotify(sockPath, text, from string, timeout time.Duration) bool {
	conn, br, err := dialUnixWebSocket(sockPath, timeout)
	if err != nil {
		return false
	}
	defer conn.Close()

	hello, _ := json.Marshal(map[string]string{"type": "hello"})
	if err := wsWriteTextFrame(conn, string(hello)); err != nil {
		return false
	}

	notifySent := false
	for {
		raw, err := wsReadTextMessage(br)
		if err != nil {
			return false
		}
		var msg struct {
			Type string `json:"type"`
		}
		if json.Unmarshal([]byte(raw), &msg) != nil {
			continue
		}
		if msg.Type == "link" && !notifySent {
			notifySent = true
			payload, _ := json.Marshal(map[string]string{
				"type": "notify",
				"text": text,
				"from": from,
			})
			if err := wsWriteTextFrame(conn, string(payload)); err != nil {
				return false
			}
			continue
		}
		if msg.Type == "queued" && notifySent {
			return true
		}
	}
}
