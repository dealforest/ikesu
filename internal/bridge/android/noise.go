// Package android implements the pure-Go Android mobile bridge replacing apps/android/bridge/*.mjs.
package android

import (
	"bytes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/hmac"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"math"
	"sync"
	"time"

	"golang.org/x/crypto/blake2b"
	"golang.org/x/crypto/chacha20poly1305"
)

const (
	NoiseProtocolName = "Noise_IK_25519_ChaChaPoly_BLAKE2b"
	NoisePrologueTag  = "ikesu-mobile/1"
	MaxPlain          = 60000
	MaxMessage        = 128 * 1024 * 1024
	RekeyAfter        = uint64(1) << 31
	MaxAge            = 24 * time.Hour
	ChunkSize         = MaxPlain - 6
	MaxAssembleParts  = 4
)

// PrologueFor returns the exact Noise prologue ("ikesu-mobile/1" || room32).
func PrologueFor(room []byte) []byte {
	out := make([]byte, len(NoisePrologueTag)+len(room))
	copy(out, NoisePrologueTag)
	copy(out[len(NoisePrologueTag):], room)
	return out
}

// StaticKeyPair is an X25519 32-byte key pair.
type StaticKeyPair struct {
	PublicKey []byte
	SecretKey []byte
}

// GenerateStaticKeyPair creates a fresh X25519 key pair.
func GenerateStaticKeyPair() (StaticKeyPair, error) {
	priv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return StaticKeyPair{}, err
	}
	return StaticKeyPair{
		PublicKey: append([]byte(nil), priv.PublicKey().Bytes()...),
		SecretKey: append([]byte(nil), priv.Bytes()...),
	}, nil
}

func x25519DH(privBytes, pubBytes []byte) ([]byte, error) {
	priv, err := ecdh.X25519().NewPrivateKey(privBytes)
	if err != nil {
		return nil, err
	}
	pub, err := ecdh.X25519().NewPublicKey(pubBytes)
	if err != nil {
		return nil, err
	}
	return priv.ECDH(pub)
}

func noiseNonce(n uint64) []byte {
	var nonce [12]byte
	binary.LittleEndian.PutUint64(nonce[4:], n)
	return nonce[:]
}

func newBlake2b512() hash.Hash {
	h, _ := blake2b.New512(nil)
	return h
}

func hkdfBlake2b(ck, ikm []byte) (out1, out2 []byte) {
	m1 := hmac.New(newBlake2b512, ck)
	_, _ = m1.Write(ikm)
	tempKey := m1.Sum(nil)

	m2 := hmac.New(newBlake2b512, tempKey)
	_, _ = m2.Write([]byte{0x01})
	out1 = m2.Sum(nil)

	m3 := hmac.New(newBlake2b512, tempKey)
	_, _ = m3.Write(out1)
	_, _ = m3.Write([]byte{0x02})
	out2 = m3.Sum(nil)
	return out1, out2
}

type symmetricState struct {
	ck     [64]byte
	h      [64]byte
	key    [32]byte
	hasKey bool
	nonce  uint64
}

func newSymmetricState(protocolName string, prologue []byte) symmetricState {
	var st symmetricState
	if len(protocolName) <= 64 {
		copy(st.h[:], protocolName)
	} else {
		st.h = blake2b.Sum512([]byte(protocolName))
	}
	st.ck = st.h
	st.mixHash(prologue)
	return st
}

func (s *symmetricState) mixHash(data []byte) {
	h, _ := blake2b.New512(nil)
	_, _ = h.Write(s.h[:])
	_, _ = h.Write(data)
	copy(s.h[:], h.Sum(nil))
}

func (s *symmetricState) mixKey(ikm []byte) {
	out1, out2 := hkdfBlake2b(s.ck[:], ikm)
	copy(s.ck[:], out1)
	copy(s.key[:], out2[:32])
	s.hasKey = true
	s.nonce = 0
}

func (s *symmetricState) encryptAndHash(plain []byte) ([]byte, error) {
	if !s.hasKey {
		s.mixHash(plain)
		return append([]byte(nil), plain...), nil
	}
	if s.nonce == math.MaxUint64 {
		return nil, errors.New("noise nonce exhausted")
	}
	aead, err := chacha20poly1305.New(s.key[:])
	if err != nil {
		return nil, err
	}
	ct := aead.Seal(nil, noiseNonce(s.nonce), plain, s.h[:])
	s.nonce++
	s.mixHash(ct)
	return ct, nil
}

func (s *symmetricState) decryptAndHash(ciphertext []byte) ([]byte, error) {
	if !s.hasKey {
		s.mixHash(ciphertext)
		return append([]byte(nil), ciphertext...), nil
	}
	if s.nonce == math.MaxUint64 {
		return nil, errors.New("noise nonce exhausted")
	}
	aead, err := chacha20poly1305.New(s.key[:])
	if err != nil {
		return nil, err
	}
	plain, err := aead.Open(nil, noiseNonce(s.nonce), ciphertext, s.h[:])
	if err != nil {
		return nil, err
	}
	s.nonce++
	s.mixHash(ciphertext)
	return plain, nil
}

func (s *symmetricState) split() (c1, c2 *noiseCipher, err error) {
	out1, out2 := hkdfBlake2b(s.ck[:], nil)
	k1, err := newNoiseCipher(out1[:32])
	if err != nil {
		return nil, nil, err
	}
	k2, err := newNoiseCipher(out2[:32])
	if err != nil {
		return nil, nil, err
	}
	return k1, k2, nil
}

type noiseCipher struct {
	aead  cipher.AEAD
	nonce uint64
}

func newNoiseCipher(key []byte) (*noiseCipher, error) {
	aead, err := chacha20poly1305.New(key)
	if err != nil {
		return nil, err
	}
	return &noiseCipher{aead: aead}, nil
}

func (c *noiseCipher) encrypt(plain []byte) ([]byte, error) {
	if c.nonce == math.MaxUint64 {
		return nil, errors.New("nonce overflow")
	}
	out := c.aead.Seal(nil, noiseNonce(c.nonce), plain, nil)
	c.nonce++
	return out, nil
}

func (c *noiseCipher) decrypt(ciphertext []byte) ([]byte, error) {
	if c.nonce == math.MaxUint64 {
		return nil, errors.New("nonce overflow")
	}
	out, err := c.aead.Open(nil, noiseNonce(c.nonce), ciphertext, nil)
	if err != nil {
		return nil, err
	}
	c.nonce++
	return out, nil
}

// NoiseResponder implements the Noise_IK_25519_ChaChaPoly_BLAKE2b responder side matching noise-channel.mjs.
type NoiseResponder struct {
	mu           sync.Mutex
	staticKey    StaticKeyPair
	st           symmetricState
	re           []byte
	rs           []byte
	tx           *noiseCipher
	rx           *noiseCipher
	hash         []byte
	now          func() time.Time
	started      time.Time
	sent         uint64
	receivedMsg1 bool
	complete     bool
}

// NewNoiseResponder creates a fresh responder ready to receive handshake message 1.
func NewNoiseResponder(staticKey StaticKeyPair, room []byte, now func() time.Time) *NoiseResponder {
	if now == nil {
		now = time.Now
	}
	st := newSymmetricState(NoiseProtocolName, PrologueFor(room))
	st.mixHash(staticKey.PublicKey)
	return &NoiseResponder{
		staticKey: staticKey,
		st:        st,
		now:       now,
		started:   now(),
	}
}

// ReceiveFirst processes handshake message 1 (-> e, es, s, ss) and returns the remote static public key.
func (r *NoiseResponder) ReceiveFirst(message []byte) ([]byte, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.receivedMsg1 || len(message) < 32+48+16 {
		return nil, errors.New("invalid handshake message 1")
	}
	re := append([]byte(nil), message[:32]...)
	if _, err := ecdh.X25519().NewPublicKey(re); err != nil {
		return nil, err
	}
	r.st.mixHash(re)

	es, err := x25519DH(r.staticKey.SecretKey, re)
	if err != nil {
		return nil, err
	}
	r.st.mixKey(es)

	rs, err := r.st.decryptAndHash(message[32 : 32+48])
	if err != nil || len(rs) != 32 {
		return nil, errors.New("handshake remote static decryption failed")
	}
	if _, err := ecdh.X25519().NewPublicKey(rs); err != nil {
		return nil, err
	}

	ss, err := x25519DH(r.staticKey.SecretKey, rs)
	if err != nil {
		return nil, err
	}
	r.st.mixKey(ss)

	payload, err := r.st.decryptAndHash(message[32+48:])
	if err != nil {
		return nil, err
	}
	if len(payload) != 0 {
		return nil, errors.New("握手の中身は空のはずです")
	}
	r.re = re
	r.rs = rs
	r.receivedMsg1 = true
	return append([]byte(nil), rs...), nil
}

// Reply creates handshake message 2 (<- e, ee, se) and splits transport keys.
func (r *NoiseResponder) Reply() ([]byte, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if !r.receivedMsg1 || r.complete {
		return nil, errors.New("握手が終わっていません")
	}
	ePriv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	ePub := ePriv.PublicKey().Bytes()
	r.st.mixHash(ePub)

	ee, err := x25519DH(ePriv.Bytes(), r.re)
	if err != nil {
		return nil, err
	}
	r.st.mixKey(ee)

	se, err := x25519DH(ePriv.Bytes(), r.rs)
	if err != nil {
		return nil, err
	}
	r.st.mixKey(se)

	tag, err := r.st.encryptAndHash(nil)
	if err != nil {
		return nil, err
	}
	c1, c2, err := r.st.split()
	if err != nil {
		return nil, err
	}
	// Responder receives on c1 and sends on c2.
	r.rx = c1
	r.tx = c2
	r.hash = append([]byte(nil), r.st.h[:]...)
	r.complete = true

	msg := make([]byte, len(ePub)+len(tag))
	copy(msg, ePub)
	copy(msg[len(ePub):], tag)
	return msg, nil
}

// Hash returns a copy of the 64-byte handshake hash h.
func (r *NoiseResponder) Hash() []byte {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]byte(nil), r.hash...)
}

// NeedsRenewal reports whether rekey thresholds (2^31 packets or 24h) have been reached.
func (r *NoiseResponder) NeedsRenewal() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.sent >= RekeyAfter || r.now().Sub(r.started) >= MaxAge
}

// Encrypt seals one plaintext frame (<= 60,000 bytes).
func (r *NoiseResponder) Encrypt(plain []byte) ([]byte, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if !r.complete || r.tx == nil {
		return nil, errors.New("handshake incomplete")
	}
	if len(plain) > MaxPlain {
		return nil, errors.New("平文が大きすぎます")
	}
	r.sent++
	return r.tx.encrypt(plain)
}

// Decrypt opens one ciphertext frame.
func (r *NoiseResponder) Decrypt(ciphertext []byte) ([]byte, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if !r.complete || r.rx == nil {
		return nil, errors.New("handshake incomplete")
	}
	return r.rx.decrypt(ciphertext)
}

// NoiseInitiator is the client side helper for testing and verification.
type NoiseInitiator struct {
	staticKey StaticKeyPair
	st        symmetricState
	ePriv     []byte
	tx        *noiseCipher
	rx        *noiseCipher
	Hash      []byte
}

// NewNoiseInitiator builds a Noise_IK initiator targeting remoteStaticPub.
func NewNoiseInitiator(staticKey StaticKeyPair, remoteStaticPub, room []byte) *NoiseInitiator {
	st := newSymmetricState(NoiseProtocolName, PrologueFor(room))
	st.mixHash(remoteStaticPub)
	return &NoiseInitiator{staticKey: staticKey, st: st}
}

// WriteFirst produces handshake message 1.
func (i *NoiseInitiator) WriteFirst(remoteStaticPub []byte) ([]byte, error) {
	ePriv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	i.ePriv = ePriv.Bytes()
	ePub := ePriv.PublicKey().Bytes()
	i.st.mixHash(ePub)

	es, err := x25519DH(i.ePriv, remoteStaticPub)
	if err != nil {
		return nil, err
	}
	i.st.mixKey(es)

	encS, err := i.st.encryptAndHash(i.staticKey.PublicKey)
	if err != nil {
		return nil, err
	}

	ss, err := x25519DH(i.staticKey.SecretKey, remoteStaticPub)
	if err != nil {
		return nil, err
	}
	i.st.mixKey(ss)

	payload, err := i.st.encryptAndHash(nil)
	if err != nil {
		return nil, err
	}
	out := make([]byte, 0, len(ePub)+len(encS)+len(payload))
	out = append(out, ePub...)
	out = append(out, encS...)
	out = append(out, payload...)
	return out, nil
}

// Finish completes handshake message 2 and splits transport ciphers.
func (i *NoiseInitiator) Finish(reply []byte) error {
	if len(reply) < 32+16 {
		return errors.New("short handshake reply")
	}
	re := reply[:32]
	i.st.mixHash(re)
	ee, err := x25519DH(i.ePriv, re)
	if err != nil {
		return err
	}
	i.st.mixKey(ee)

	se, err := x25519DH(i.staticKey.SecretKey, re)
	if err != nil {
		return err
	}
	i.st.mixKey(se)

	payload, err := i.st.decryptAndHash(reply[32:])
	if err != nil || len(payload) != 0 {
		return errors.New("invalid handshake reply")
	}
	c1, c2, err := i.st.split()
	if err != nil {
		return err
	}
	i.tx = c1
	i.rx = c2
	i.Hash = append([]byte(nil), i.st.h[:]...)
	return nil
}

// Encrypt seals one plaintext frame for transport.
func (i *NoiseInitiator) Encrypt(plain []byte) ([]byte, error) { return i.tx.encrypt(plain) }

// Decrypt opens one ciphertext frame from responder.
func (i *NoiseInitiator) Decrypt(ct []byte) ([]byte, error) { return i.rx.decrypt(ct) }

// EncodeMessage serializes value as JSON and slices into protocol plaintext chunks (0x00 or 0x01 frames).
func EncodeMessage(value any, nextID func() uint32) ([][]byte, error) {
	body, err := json.Marshal(value)
	if err != nil {
		return nil, err
	}
	if len(body)+1 <= MaxPlain {
		msg := make([]byte, 1+len(body))
		msg[0] = 0x00
		copy(msg[1:], body)
		return [][]byte{msg}, nil
	}
	if len(body) > MaxMessage {
		return nil, errors.New("メッセージが 128 MB を超えています")
	}
	var idBuf [4]byte
	binary.BigEndian.PutUint32(idBuf[:], nextID())
	parts := make([][]byte, 0, (len(body)+ChunkSize-1)/ChunkSize)
	for offset := 0; offset < len(body); offset += ChunkSize {
		end := min(len(body), offset+ChunkSize)
		last := byte(0)
		if end == len(body) {
			last = 1
		}
		part := make([]byte, 6+(end-offset))
		part[0] = 0x01
		copy(part[1:5], idBuf[:])
		part[5] = last
		copy(part[6:], body[offset:end])
		parts = append(parts, part)
	}
	return parts, nil
}

type partialMessage struct {
	chunks [][]byte
	size   int
}

// Assembler reassembles 0x00 and 0x01 chunked Noise plaintexts into raw JSON maps.
type Assembler struct {
	parts map[uint32]*partialMessage
	total int
}

// NewAssembler creates an empty message Assembler.
func NewAssembler() *Assembler {
	return &Assembler{parts: make(map[uint32]*partialMessage)}
}

// Push feeds one decrypted plaintext frame. Returns (rawJSON, true, nil) when complete,
// (nil, false, nil) while awaiting further chunks, or an error on protocol violations.
func (a *Assembler) Push(plain []byte) ([]byte, bool, error) {
	if len(plain) == 0 {
		return nil, false, errors.New("空の平文です")
	}
	if plain[0] == 0x00 {
		raw := plain[1:]
		if !json.Valid(raw) {
			return nil, false, errors.New("JSON が不正です")
		}
		return append([]byte(nil), raw...), true, nil
	}
	if plain[0] != 0x01 || len(plain) < 6 {
		return nil, false, errors.New("平文の形が不正です")
	}
	id := binary.BigEndian.Uint32(plain[1:5])
	last := plain[5]
	if last > 1 {
		return nil, false, errors.New("分割の印が不正です")
	}
	payload := plain[6:]
	if last == 0 && len(payload) != ChunkSize {
		return nil, false, errors.New("分割の大きさが不正です")
	}
	entry := a.parts[id]
	if entry == nil {
		if len(a.parts) >= MaxAssembleParts {
			return nil, false, errors.New("分割中のメッセージが多すぎます")
		}
		entry = &partialMessage{}
		a.parts[id] = entry
	}
	entry.size += len(payload)
	a.total += len(payload)
	if entry.size > MaxMessage || a.total > MaxMessage {
		return nil, false, errors.New("メッセージが 128 MB を超えています")
	}
	entry.chunks = append(entry.chunks, append([]byte(nil), payload...))
	if last == 0 {
		return nil, false, nil
	}
	delete(a.parts, id)
	a.total -= entry.size
	joined := bytes.Join(entry.chunks, nil)
	if !json.Valid(joined) {
		return nil, false, errors.New("JSON が不正です")
	}
	return joined, true, nil
}

// ChunkID returns the 4-byte chunk ID if plain is a 0x01 chunked frame.
func ChunkID(plain []byte) (uint32, bool) {
	if len(plain) >= 6 && plain[0] == 0x01 {
		return binary.BigEndian.Uint32(plain[1:5]), true
	}
	return 0, false
}

// CheckFormat prints a formatted Noise error if needed.
func (r *NoiseResponder) String() string {
	return fmt.Sprintf("NoiseResponder(sent=%d complete=%v)", r.sent, r.complete)
}
