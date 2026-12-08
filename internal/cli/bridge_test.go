package cli

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/bridge/android"
	"github.com/kazuph/ikesu/internal/plugin"
)

func TestBridgeAndroidCLIRelayDevicesRevoke(t *testing.T) {
	home := t.TempDir()
	cfgDir := filepath.Join(home, "cfg")
	stateDir := filepath.Join(home, "state")

	runBridge := func(args ...string) (int, string, string) {
		var out, errBuf bytes.Buffer
		code := Run(append([]string{"bridge", "android"}, args...), Options{
			Stdout: &out,
			Stderr: &errBuf,
			Getenv: func(k string) string {
				switch k {
				case "HOME":
					return home
				case "IKESU_PLUGIN_CONFIG_DIR":
					return cfgDir
				case "IKESU_PLUGIN_STATE_DIR":
					return stateDir
				}
				return os.Getenv(k)
			},
		})
		return code, out.String(), errBuf.String()
	}

	code, stdout, stderr := runBridge("relay-setup", "--url", "wss://relay.example.com")
	if code != 0 || !strings.Contains(stdout, "relay.json を書きました") {
		t.Fatalf("relay-setup failed (%d): stdout=%q stderr=%q", code, stdout, stderr)
	}

	// Duplicate without --force must fail cleanly.
	if code, _, _ := runBridge("relay-setup", "--url", "wss://relay.example.com"); code == 0 {
		t.Fatal("expected duplicate relay-setup without --force to fail")
	}

	appKP, _ := android.GenerateStaticKeyPair()
	opPriv, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	opDER, _ := x509.MarshalPKIXPublicKey(&opPriv.PublicKey)

	code, stdout, stderr = runBridge("devices", "add",
		"--name", "Pixel Test",
		"--noise", android.EncodeB64u(appKP.PublicKey),
		"--operate", android.EncodeB64u(opDER),
		"--pc-name", "Air-3",
	)
	if code != 0 || !strings.Contains(stdout, `"kind":"ikesu-link"`) {
		t.Fatalf("devices add failed (%d): stdout=%q stderr=%q", code, stdout, stderr)
	}

	code, listOut, _ := runBridge("devices")
	if code != 0 || !strings.Contains(listOut, "Pixel Test") {
		t.Fatalf("devices list failed (%d): %q", code, listOut)
	}
	devID := strings.Split(strings.TrimSpace(listOut), "\t")[0]

	code, revOut, revErr := runBridge("revoke", devID)
	if code != 0 || !strings.Contains(revOut, "外しました") {
		t.Fatalf("revoke failed (%d): out=%q err=%q", code, revOut, revErr)
	}

	code, emptyOut, _ := runBridge("devices")
	if code != 0 || !strings.Contains(emptyOut, "登録済みの端末はありません") {
		t.Fatalf("expected empty devices list, got %q", emptyOut)
	}
}

func TestBridgePluginEntrypointsExistAndParse(t *testing.T) {
	wd, err := os.Getwd()
	if err != nil {
		t.Fatalf("getwd: %v", err)
	}
	repoRoot := filepath.Clean(filepath.Join(wd, "..", ".."))
	cases := []struct {
		dir      string
		pluginID string
		subcmd   string
	}{
		{dir: filepath.Join(repoRoot, "apps", "android", "bridge"), pluginID: "kazuph.android", subcmd: "bridge android ensure"},
		{dir: filepath.Join(repoRoot, "apps", "mac-dialog-decisions"), pluginID: "kazuph.mac-dialog-decisions", subcmd: "bridge mac-dialog ensure"},
		{dir: filepath.Join(repoRoot, "apps", "slack-decisions"), pluginID: "kazuph.slack-decisions", subcmd: "bridge slack ensure"},
	}
	for _, tc := range cases {
		t.Run(tc.pluginID, func(t *testing.T) {
			manifestPath := filepath.Join(tc.dir, "ikesu-plugin.toml")
			manifest, resolvedPath, err := plugin.ReadManifest(manifestPath, "0.4.264")
			if err != nil {
				t.Fatalf("ReadManifest(%s): %v", manifestPath, err)
			}
			if resolvedPath != manifestPath {
				t.Fatalf("resolvedPath = %q, want %q", resolvedPath, manifestPath)
			}
			if manifest.ID != tc.pluginID {
				t.Fatalf("manifest.ID = %q, want %q", manifest.ID, tc.pluginID)
			}
			ensurePath := filepath.Join(tc.dir, "ensure-daemon")
			info, err := os.Stat(ensurePath)
			if err != nil {
				t.Fatalf("stat %s: %v", ensurePath, err)
			}
			if info.Mode()&0111 == 0 {
				t.Fatalf("%s is not executable (mode=%o)", ensurePath, info.Mode())
			}
			body, err := os.ReadFile(ensurePath)
			if err != nil {
				t.Fatalf("read %s: %v", ensurePath, err)
			}
			if !strings.Contains(string(body), tc.subcmd) {
				t.Fatalf("%s does not invoke %q: %q", ensurePath, tc.subcmd, string(body))
			}
		})
	}
}
