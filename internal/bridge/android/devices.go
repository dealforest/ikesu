package android

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"golang.org/x/sys/unix"

	"github.com/kazuph/ikesu/internal/bridge/core"
)

const MaxAllow = 4095

// Permissions lists the allowed Android device permission flags.
var Permissions = []string{"notify", "answer", "screen", "input"}

// EncodeB64u encodes bytes as unpadded base64url.
func EncodeB64u(b []byte) string {
	return base64.RawURLEncoding.EncodeToString(b)
}

var b64uRe = regexp.MustCompile(`^[A-Za-z0-9_-]*$`)

// DecodeB64u decodes canonical unpadded base64url (optionally enforcing exact byte length >= 0).
func DecodeB64u(text string, wantLen int) ([]byte, error) {
	if !b64uRe.MatchString(text) {
		return nil, errors.New("base64url ではありません")
	}
	raw, err := base64.RawURLEncoding.DecodeString(text)
	if err != nil {
		return nil, errors.New("base64url ではありません")
	}
	if wantLen >= 0 && len(raw) != wantLen {
		return nil, fmt.Errorf("長さが %d バイトではありません", wantLen)
	}
	if EncodeB64u(raw) != text {
		return nil, errors.New("base64url が正規の形ではありません")
	}
	return raw, nil
}

// Fingerprint returns SHA-256 first 8 bytes formatted as xx:xx:... (matching RelayMath.fingerprint).
func Fingerprint(b []byte) string {
	sum := sha256.Sum256(b)
	parts := make([]string, 8)
	for i := 0; i < 8; i++ {
		parts[i] = fmt.Sprintf("%02x", sum[i])
	}
	return strings.Join(parts, ":")
}

// ValidOperatePublicKey verifies text is a canonical base64url SPKI DER P-256 ECDSA public key.
func ValidOperatePublicKey(text string) bool {
	der, err := DecodeB64u(text, -1)
	if err != nil {
		return false
	}
	pub, err := x509.ParsePKIXPublicKey(der)
	if err != nil {
		return false
	}
	ecPub, ok := pub.(*ecdsa.PublicKey)
	return ok && ecPub.Curve == elliptic.P256()
}

// RelayConfig holds the decoded Cloudflare Relay credentials from relay.json.
type RelayConfig struct {
	URL      string
	Room     string
	RelayKey []byte
}

// DeviceRecord is one permitted Android device stored in devices.json.
type DeviceRecord struct {
	Device      string   `json:"device"`
	NoisePub    string   `json:"noise_pub"`
	OperatePub  string   `json:"operate_pub"`
	Name        string   `json:"name"`
	Permissions []string `json:"permissions"`
	Created     string   `json:"created"`
}

// HandAddResult contains the one-line link JSON, new device, and key fingerprints.
type HandAddResult struct {
	Link              string
	Device            DeviceRecord
	DeviceFingerprint string
	BridgeFingerprint string
}

func readSecureJSON(file string, optional bool, out any) (bool, error) {
	fd, err := unix.Open(file, unix.O_RDONLY|unix.O_NOFOLLOW, 0)
	if err != nil {
		if optional && errors.Is(err, unix.ENOENT) {
			return false, nil
		}
		return false, err
	}
	f := os.NewFile(uintptr(fd), file)
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return false, err
	}
	if !st.Mode().IsRegular() || (st.Mode().Perm()&0o077) != 0 {
		return false, fmt.Errorf("%s の権限が不正です（0600 にしてください）", filepath.Base(file))
	}
	data, err := io.ReadAll(io.LimitReader(f, 4*1024*1024))
	if err != nil {
		return false, err
	}
	if err := json.Unmarshal(data, out); err != nil {
		return false, fmt.Errorf("%s が壊れています。推測では直しません", filepath.Base(file))
	}
	return true, nil
}

// LoadNoiseKey loads noise-key.json or generates and persists a new X25519 key pair (0600).
func LoadNoiseKey(configDir string) (StaticKeyPair, error) {
	file := filepath.Join(configDir, "noise-key.json")
	var disk struct {
		Public string `json:"public"`
		Secret string `json:"secret"`
	}
	ok, err := readSecureJSON(file, true, &disk)
	if err != nil {
		return StaticKeyPair{}, err
	}
	if !ok {
		kp, err := GenerateStaticKeyPair()
		if err != nil {
			return StaticKeyPair{}, err
		}
		disk.Public = EncodeB64u(kp.PublicKey)
		disk.Secret = EncodeB64u(kp.SecretKey)
		if err := core.WriteAtomicJSON(file, disk); err != nil {
			return StaticKeyPair{}, err
		}
		return kp, nil
	}
	pub, err := DecodeB64u(disk.Public, 32)
	if err != nil {
		return StaticKeyPair{}, err
	}
	sec, err := DecodeB64u(disk.Secret, 32)
	if err != nil {
		return StaticKeyPair{}, err
	}
	return StaticKeyPair{PublicKey: pub, SecretKey: sec}, nil
}

// LoadRelay loads relay.json when present; returns (nil, nil) if not configured yet.
func LoadRelay(configDir string) (*RelayConfig, error) {
	file := filepath.Join(configDir, "relay.json")
	var disk struct {
		URL      string `json:"url"`
		Room     string `json:"room"`
		RelayKey string `json:"relay_key"`
	}
	ok, err := readSecureJSON(file, true, &disk)
	if err != nil || !ok {
		return nil, err
	}
	if !strings.HasPrefix(disk.URL, "wss://") && !strings.HasPrefix(disk.URL, "ws://") {
		return nil, errors.New("relay.json の url が不正です")
	}
	if _, err := DecodeB64u(disk.Room, 32); err != nil {
		return nil, err
	}
	rk, err := DecodeB64u(disk.RelayKey, 32)
	if err != nil {
		return nil, err
	}
	return &RelayConfig{
		URL:      strings.TrimRight(disk.URL, "/"),
		Room:     disk.Room,
		RelayKey: rk,
	}, nil
}

// SaveRelay validates and writes relay.json atomically (0600).
func SaveRelay(configDir, rawURL, room string, relayKey []byte) (RelayConfig, error) {
	cleaned := strings.TrimRight(strings.TrimSpace(rawURL), "/")
	u, err := url.Parse(cleaned)
	if err != nil {
		return RelayConfig{}, errors.New("url は wss://… の形で指定してください")
	}
	localWS := u.Scheme == "ws" && (u.Hostname() == "127.0.0.1" || u.Hostname() == "localhost")
	validWSS := u.Scheme == "wss" && u.Host != "" && (u.Path == "" || u.Path == "/") && u.RawQuery == "" && u.Fragment == ""
	validLocal := localWS && (u.Path == "" || u.Path == "/") && u.RawQuery == "" && u.Fragment == ""
	if (!validWSS && !validLocal) || strings.ContainsAny(cleaned, " \t\r\n") {
		return RelayConfig{}, errors.New("url は wss://… の形で指定してください")
	}
	if room == "" {
		var b [32]byte
		if _, err := rand.Read(b[:]); err != nil {
			return RelayConfig{}, err
		}
		room = EncodeB64u(b[:])
	}
	if _, err := DecodeB64u(room, 32); err != nil {
		return RelayConfig{}, err
	}
	if len(relayKey) == 0 {
		relayKey = make([]byte, 32)
		if _, err := rand.Read(relayKey); err != nil {
			return RelayConfig{}, err
		}
	} else if len(relayKey) != 32 {
		return RelayConfig{}, errors.New("長さが 32 バイトではありません")
	}
	disk := struct {
		URL      string `json:"url"`
		Room     string `json:"room"`
		RelayKey string `json:"relay_key"`
	}{
		URL:      cleaned,
		Room:     room,
		RelayKey: EncodeB64u(relayKey),
	}
	if err := core.WriteAtomicJSON(filepath.Join(configDir, "relay.json"), disk); err != nil {
		return RelayConfig{}, err
	}
	return RelayConfig{URL: cleaned, Room: room, RelayKey: relayKey}, nil
}

func validDeviceRecord(raw map[string]json.RawMessage) (DeviceRecord, bool) {
	if raw == nil {
		return DeviceRecord{}, false
	}
	for _, k := range []string{"device", "noise_pub", "operate_pub", "name", "permissions", "created"} {
		if _, ok := raw[k]; !ok {
			return DeviceRecord{}, false
		}
	}
	data, err := json.Marshal(raw)
	if err != nil {
		return DeviceRecord{}, false
	}
	var dev DeviceRecord
	if err := json.Unmarshal(data, &dev); err != nil {
		return DeviceRecord{}, false
	}
	if _, err := DecodeB64u(dev.Device, 16); err != nil {
		return DeviceRecord{}, false
	}
	if _, err := DecodeB64u(dev.NoisePub, 32); err != nil {
		return DeviceRecord{}, false
	}
	if _, err := DecodeB64u(dev.OperatePub, -1); err != nil {
		return DeviceRecord{}, false
	}
	if dev.Permissions == nil {
		return DeviceRecord{}, false
	}
	for _, p := range dev.Permissions {
		if !slices.Contains(Permissions, p) {
			return DeviceRecord{}, false
		}
	}
	return dev, true
}

// LoadDevices reads devices.json with strict schema and permission validation.
func LoadDevices(configDir string) ([]DeviceRecord, error) {
	file := filepath.Join(configDir, "devices.json")
	var disk struct {
		Devices []map[string]json.RawMessage `json:"devices"`
	}
	ok, err := readSecureJSON(file, true, &disk)
	if err != nil {
		return nil, err
	}
	if !ok {
		return nil, nil
	}
	if disk.Devices == nil {
		return nil, errors.New("devices.json の形が不正です。推測では直しません")
	}
	out := make([]DeviceRecord, 0, len(disk.Devices))
	for _, raw := range disk.Devices {
		dev, valid := validDeviceRecord(raw)
		if !valid {
			return nil, errors.New("devices.json の形が不正です。推測では直しません")
		}
		out = append(out, dev)
	}
	return out, nil
}

// SaveDevices writes devices.json atomically (0600).
func SaveDevices(configDir string, devices []DeviceRecord) error {
	if devices == nil {
		devices = []DeviceRecord{}
	}
	payload := struct {
		Devices []DeviceRecord `json:"devices"`
	}{Devices: devices}
	return core.WriteAtomicJSON(filepath.Join(configDir, "devices.json"), payload)
}

// WithDevicesLock acquires an exclusive flock on <configDir>/devices.lock for up to 10 seconds.
func WithDevicesLock(configDir string, fn func() error) error {
	if err := os.MkdirAll(configDir, 0700); err != nil {
		return err
	}
	lockPath := filepath.Join(configDir, "devices.lock")
	fd, err := unix.Open(lockPath, unix.O_RDWR|unix.O_CREAT|unix.O_NOFOLLOW, 0600)
	if err != nil {
		return err
	}
	f := os.NewFile(uintptr(fd), lockPath)
	defer f.Close()

	deadline := time.Now().Add(10 * time.Second)
	for {
		err := unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB)
		if err == nil {
			defer func() { _ = unix.Flock(int(f.Fd()), unix.LOCK_UN) }()
			return fn()
		}
		if !errors.Is(err, unix.EAGAIN) && !errors.Is(err, unix.EWOULDBLOCK) {
			return err
		}
		if time.Now().After(deadline) {
			return errors.New("devices.json の更新が混み合っています。もう一度試してください")
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// AddDevice locks devices.json and appends device (up to MaxAllow).
func AddDevice(configDir string, dev DeviceRecord) (DeviceRecord, error) {
	err := WithDevicesLock(configDir, func() error {
		devices, err := LoadDevices(configDir)
		if err != nil {
			return err
		}
		if len(devices) >= MaxAllow {
			return fmt.Errorf("登録できる端末は %d 台までです", MaxAllow)
		}
		devices = append(devices, dev)
		return SaveDevices(configDir, devices)
	})
	return dev, err
}

// RevokeDevice removes a device by base64url ID under lock. Returns (true, nil) if removed.
func RevokeDevice(configDir, id string) (bool, error) {
	var removed bool
	err := WithDevicesLock(configDir, func() error {
		devices, err := LoadDevices(configDir)
		if err != nil {
			return err
		}
		kept := make([]DeviceRecord, 0, len(devices))
		for _, d := range devices {
			if d.Device == id {
				removed = true
				continue
			}
			kept = append(kept, d)
		}
		if !removed {
			return nil
		}
		return SaveDevices(configDir, kept)
	})
	return removed, err
}

// AddDeviceByHand registers a device manually from public keys and returns the link JSON string.
func AddDeviceByHand(configDir, name, noisePub, operatePub, pcName string, perms []string) (HandAddResult, error) {
	trimmed := strings.TrimSpace(name)
	if trimmed == "" || len([]rune(name)) > 64 {
		return HandAddResult{}, errors.New("端末名が不正です")
	}
	if len(perms) == 0 {
		perms = append([]string(nil), Permissions...)
	}
	uniquePerms := make([]string, 0, len(perms))
	for _, p := range perms {
		if !slices.Contains(Permissions, p) {
			return HandAddResult{}, fmt.Errorf("権限は %s から選んでください", strings.Join(Permissions, ","))
		}
		if !slices.Contains(uniquePerms, p) {
			uniquePerms = append(uniquePerms, p)
		}
	}
	noiseBytes, err := DecodeB64u(noisePub, 32)
	if err != nil {
		return HandAddResult{}, err
	}
	if !ValidOperatePublicKey(operatePub) {
		return HandAddResult{}, errors.New("操作用の公開鍵が P-256 の SPKI DER ではありません")
	}
	relay, err := LoadRelay(configDir)
	if err != nil {
		return HandAddResult{}, err
	}
	if relay == nil {
		return HandAddResult{}, errors.New("relay.json がありません。先に relay-setup を実行してください")
	}
	var devID [16]byte
	if _, err := rand.Read(devID[:]); err != nil {
		return HandAddResult{}, err
	}
	dev := DeviceRecord{
		Device:      EncodeB64u(devID[:]),
		NoisePub:    noisePub,
		OperatePub:  operatePub,
		Name:        trimmed,
		Permissions: uniquePerms,
		Created:     time.Now().UTC().Format(time.RFC3339Nano),
	}
	if _, err := AddDevice(configDir, dev); err != nil {
		return HandAddResult{}, err
	}
	kp, err := LoadNoiseKey(configDir)
	if err != nil {
		return HandAddResult{}, err
	}
	host := pcName
	if host == "" {
		host, _ = os.Hostname()
	}
	linkObj := map[string]any{
		"v":      1,
		"kind":   "ikesu-link",
		"relay":  relay.URL,
		"room":   relay.Room,
		"bridge": EncodeB64u(kp.PublicKey),
		"device": dev.Device,
		"tag":    AppTag(*relay, devID[:]),
		"name":   host,
	}
	linkBytes, err := json.Marshal(linkObj)
	if err != nil {
		return HandAddResult{}, err
	}
	return HandAddResult{
		Link:              string(linkBytes),
		Device:            dev,
		DeviceFingerprint: Fingerprint(noiseBytes),
		BridgeFingerprint: Fingerprint(kp.PublicKey),
	}, nil
}
