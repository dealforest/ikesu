package android

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestNoiseIKRoundtripAndChunking(t *testing.T) {
	room := make([]byte, 32)
	_, _ = rand.Read(room)

	respKP, err := GenerateStaticKeyPair()
	if err != nil {
		t.Fatal(err)
	}
	initKP, err := GenerateStaticKeyPair()
	if err != nil {
		t.Fatal(err)
	}

	resp := NewNoiseResponder(respKP, room, nil)
	init := NewNoiseInitiator(initKP, respKP.PublicKey, room)

	msg1, err := init.WriteFirst(respKP.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	gotRS, err := resp.ReceiveFirst(msg1)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(gotRS, initKP.PublicKey) {
		t.Fatal("remote static public key mismatch")
	}
	msg2, err := resp.Reply()
	if err != nil {
		t.Fatal(err)
	}
	if err := init.Finish(msg2); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(init.Hash, resp.Hash()) {
		t.Fatal("handshake hash h mismatch")
	}

	// Bidirectional transport encryption.
	ct1, err := init.Encrypt([]byte("hello responder"))
	if err != nil {
		t.Fatal(err)
	}
	pt1, err := resp.Decrypt(ct1)
	if err != nil || string(pt1) != "hello responder" {
		t.Fatalf("resp decrypt = %q err=%v", pt1, err)
	}
	ct2, err := resp.Encrypt([]byte("hello initiator"))
	if err != nil {
		t.Fatal(err)
	}
	pt2, err := init.Decrypt(ct2)
	if err != nil || string(pt2) != "hello initiator" {
		t.Fatalf("init decrypt = %q err=%v", pt2, err)
	}

	// Tampered ciphertext is rejected.
	bad := append([]byte(nil), ct1...)
	bad[0] ^= 0xff
	if _, err := resp.Decrypt(bad); err == nil {
		t.Fatal("expected tampered packet rejection")
	}

	// Chunked >60KB JSON message reassembles cleanly.
	var nextID uint32
	big := map[string]string{"payload": strings.Repeat("z", 140_000)}
	parts, err := EncodeMessage(big, func() uint32 { nextID++; return nextID })
	if err != nil || len(parts) < 3 {
		t.Fatalf("EncodeMessage parts=%d err=%v", len(parts), err)
	}
	asm := NewAssembler()
	var assembled []byte
	for _, p := range parts {
		ct, err := init.Encrypt(p)
		if err != nil {
			t.Fatal(err)
		}
		pt, err := resp.Decrypt(ct)
		if err != nil {
			t.Fatal(err)
		}
		raw, done, err := asm.Push(pt)
		if err != nil {
			t.Fatal(err)
		}
		if done {
			assembled = raw
		}
	}
	if !bytes.Contains(assembled, []byte(strings.Repeat("z", 1000))) {
		t.Fatal("chunked payload mismatch")
	}
}

func TestNoiseIKInteropWithNodeBridgePeer(t *testing.T) {
	if _, err := exec.LookPath("node"); err != nil {
		t.Skip("node not installed")
	}
	// Resolve apps/android/bridge relative to package dir.
	wd, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	bridgeDir := filepath.Clean(filepath.Join(wd, "..", "..", "..", "apps", "android", "bridge"))
	if _, err := os.Stat(filepath.Join(bridgeDir, "node_modules", "noise-handshake")); err != nil {
		alt := filepath.Clean(filepath.Join(wd, "..", "..", "..", "..", "..", "..", "apps", "android", "bridge"))
		if _, err2 := os.Stat(filepath.Join(alt, "node_modules", "noise-handshake")); err2 == nil {
			bridgeDir = alt
		} else {
			t.Skip("bridge node_modules not installed in workspace")
		}
	}

	// 1. Go Initiator <-> Node noise-handshake Responder (noise-interop-peer.mjs).
	cmd := exec.Command("node", "test/noise-interop-peer.mjs", "ikesu-mobile/1")
	cmd.Dir = bridgeDir
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = cmd.Process.Kill() }()

	reader := bufio.NewReader(stdout)
	line, err := reader.ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	var port int
	var pubHex string
	if _, err := fmt.Sscanf(strings.TrimSpace(line), "PORT %d PUB %s", &port, &pubHex); err != nil {
		t.Fatalf("unexpected banner %q: %v", line, err)
	}
	respPub, err := hex.DecodeString(pubHex)
	if err != nil {
		t.Fatal(err)
	}

	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	writeFrame := func(b []byte) {
		var head [2]byte
		binary.BigEndian.PutUint16(head[:], uint16(len(b)))
		if _, err := conn.Write(append(head[:], b...)); err != nil {
			t.Fatal(err)
		}
	}
	readFrame := func() []byte {
		var head [2]byte
		if _, err := io.ReadFull(conn, head[:]); err != nil {
			t.Fatal(err)
		}
		buf := make([]byte, binary.BigEndian.Uint16(head[:]))
		if _, err := io.ReadFull(conn, buf); err != nil {
			t.Fatal(err)
		}
		return buf
	}

	// Use empty room here because noise-interop-peer passes argv[2] directly as prologue.
	initKP, _ := GenerateStaticKeyPair()
	st := newSymmetricState(NoiseProtocolName, []byte("ikesu-mobile/1"))
	st.mixHash(respPub)
	init := &NoiseInitiator{staticKey: initKP, st: st}

	msg1, err := init.WriteFirst(respPub)
	if err != nil {
		t.Fatal(err)
	}
	writeFrame(msg1)
	reply := readFrame()
	if err := init.Finish(reply); err != nil {
		t.Fatal(err)
	}

	hline, err := reader.ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(hline, hex.EncodeToString(init.Hash)) {
		t.Fatalf("hash mismatch:\nnode: %s\ngo:   %x", hline, init.Hash)
	}

	ct, err := init.Encrypt([]byte("abcdef"))
	if err != nil {
		t.Fatal(err)
	}
	writeFrame(ct)
	echo := readFrame()
	pt, err := init.Decrypt(echo)
	if err != nil || string(pt) != "fedcba" {
		t.Fatalf("echo = %q err=%v", pt, err)
	}

	// 2. Node noise-handshake Initiator <-> Go NoiseResponder.
	room := make([]byte, 32)
	_, _ = rand.Read(room)
	goRespKP, _ := GenerateStaticKeyPair()
	goResp := NewNoiseResponder(goRespKP, room, nil)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	nodeErr := make(chan error, 1)
	go func() {
		c, aerr := ln.Accept()
		if aerr != nil {
			nodeErr <- aerr
			return
		}
		defer c.Close()
		var h1 [2]byte
		if _, err := io.ReadFull(c, h1[:]); err != nil {
			nodeErr <- err
			return
		}
		m1 := make([]byte, binary.BigEndian.Uint16(h1[:]))
		if _, err := io.ReadFull(c, m1); err != nil {
			nodeErr <- err
			return
		}
		if _, err := goResp.ReceiveFirst(m1); err != nil {
			nodeErr <- err
			return
		}
		m2, err := goResp.Reply()
		if err != nil {
			nodeErr <- err
			return
		}
		var h2 [2]byte
		binary.BigEndian.PutUint16(h2[:], uint16(len(m2)))
		if _, err := c.Write(append(h2[:], m2...)); err != nil {
			nodeErr <- err
			return
		}
		var h3 [2]byte
		if _, err := io.ReadFull(c, h3[:]); err != nil {
			nodeErr <- err
			return
		}
		m3 := make([]byte, binary.BigEndian.Uint16(h3[:]))
		if _, err := io.ReadFull(c, m3); err != nil {
			nodeErr <- err
			return
		}
		plain, err := goResp.Decrypt(m3)
		if err != nil {
			nodeErr <- err
			return
		}
		respCT, err := goResp.Encrypt(append([]byte("ok:"), plain...))
		if err != nil {
			nodeErr <- err
			return
		}
		var h4 [2]byte
		binary.BigEndian.PutUint16(h4[:], uint16(len(respCT)))
		_, err = c.Write(append(h4[:], respCT...))
		nodeErr <- err
	}()

	js := fmt.Sprintf(`
import net from 'node:net';
import Noise from 'noise-handshake';
import Cipher from 'noise-handshake/cipher.js';
const room = Buffer.from(%q, 'hex');
const rs = Buffer.from(%q, 'hex');
const init = new Noise('IK', true);
init.initialise(Buffer.concat([Buffer.from('ikesu-mobile/1'), room]), rs);
const sock = net.connect(%d, '127.0.0.1', () => {
  const m1 = Buffer.from(init.send());
  const h = Buffer.alloc(2); h.writeUInt16BE(m1.length);
  sock.write(Buffer.concat([h, m1]));
});
let buf = Buffer.alloc(0), step = 0, tx, rx;
sock.on('data', chunk => {
  buf = Buffer.concat([buf, chunk]);
  while (buf.length >= 2 && buf.length >= 2 + buf.readUInt16BE(0)) {
    const f = buf.subarray(2, 2 + buf.readUInt16BE(0));
    buf = buf.subarray(2 + f.length);
    if (step === 0) {
      init.recv(f);
      tx = new Cipher(init.tx); rx = new Cipher(init.rx);
      const enc = Buffer.from(tx.encrypt(Buffer.from('ping-from-js')));
      const h = Buffer.alloc(2); h.writeUInt16BE(enc.length);
      sock.write(Buffer.concat([h, enc]));
      step = 1;
    } else {
      const dec = Buffer.from(rx.decrypt(f)).toString();
      console.log('REPLY', dec, Buffer.from(init.hash).toString('hex'));
      sock.end();
    }
  }
});
`, hex.EncodeToString(room), hex.EncodeToString(goRespKP.PublicKey), ln.Addr().(*net.TCPAddr).Port)

	c2 := exec.Command("node", "--input-type=module", "-e", js)
	c2.Dir = bridgeDir
	out2, err := c2.CombinedOutput()
	if err != nil {
		t.Fatalf("node initiator failed: %v\n%s", err, out2)
	}
	if err := <-nodeErr; err != nil {
		t.Fatalf("go responder error: %v", err)
	}
	wantLine := fmt.Sprintf("REPLY ok:ping-from-js %s", hex.EncodeToString(goResp.Hash()))
	if !strings.Contains(string(out2), wantLine) {
		t.Fatalf("unexpected js output:\ngot:  %s\nwant: %s", out2, wantLine)
	}
}
