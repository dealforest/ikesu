package cli

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/kazuph/ikesu/internal/api"
)

func TestResolveBrowserTargetURL(t *testing.T) {
	tmpDir := t.TempDir()
	localFile := filepath.Join(tmpDir, "preview page.html")
	if err := os.WriteFile(localFile, []byte("<h1>ok</h1>"), 0644); err != nil {
		t.Fatal(err)
	}

	cases := []struct {
		raw  string
		want string
	}{
		{"https://example.com/a", "https://example.com/a"},
		{"http://127.0.0.1:8080/test", "http://127.0.0.1:8080/test"},
		{"localhost:5173/app", "http://localhost:5173/app"},
		{"127.0.0.1:3000", "http://127.0.0.1:3000"},
		{"[::1]:4000/test", "http://[::1]:4000/test"},
		{"localhost.example.org/app", "https://localhost.example.org/app"},
		{"127.0.0.1.sslip.io", "https://127.0.0.1.sslip.io"},
		{"./preview page.html", "file://" + filepath.Clean(tmpDir) + "/preview%20page.html"},
		{"preview page.html", "file://" + filepath.Clean(tmpDir) + "/preview%20page.html"},
		{localFile, "file://" + filepath.Clean(tmpDir) + "/preview%20page.html"},
		{"example.org/docs", "https://example.org/docs"},
	}
	for _, tc := range cases {
		got, err := resolveBrowserTargetURL(tc.raw, tmpDir)
		if err != nil {
			t.Fatalf("resolveBrowserTargetURL(%q) unexpected err: %v", tc.raw, err)
		}
		if got != tc.want {
			t.Fatalf("resolveBrowserTargetURL(%q) = %q, want %q", tc.raw, got, tc.want)
		}
	}
	for _, bad := range []string{"https://", "http://", "https://:443", "http://:80", "file://", "://bad"} {
		if got, err := resolveBrowserTargetURL(bad, tmpDir); err == nil {
			t.Fatalf("resolveBrowserTargetURL(%q) = %q, want error", bad, got)
		}
	}
}

func TestBrowserCLICommands(t *testing.T) {
	reply := api.Success("", api.BrowserStatusResult{
		Type: "browser_status",
		Browser: api.BrowserState{
			Open: true,
			Side: "left",
			URL:  "http://localhost:5173/preview",
		},
	})
	fs := newFakeServer(t, reply)
	defer fs.close()

	code, _, errOut := runCLI(t, Options{Getenv: sockEnv(fs.sock)}, "browser", "open", "localhost:5173/preview", "--side", "left", "--workspace", "s2")
	if code != 0 {
		t.Fatalf("open exit = %d, stderr=%s", code, errOut)
	}
	code, _, errOut = runCLI(t, Options{Getenv: sockEnv(fs.sock)}, "browser", "side", "swap")
	if code != 0 {
		t.Fatalf("side exit = %d, stderr=%s", code, errOut)
	}
	code, _, errOut = runCLI(t, Options{Getenv: sockEnv(fs.sock)}, "browser", "url", "localhost:8080")
	if code != 0 {
		t.Fatalf("url exit = %d, stderr=%s", code, errOut)
	}
	code, _, errOut = runCLI(t, Options{Getenv: sockEnv(fs.sock)}, "browser", "reload")
	if code != 0 {
		t.Fatalf("reload exit = %d, stderr=%s", code, errOut)
	}
	code, _, errOut = runCLI(t, Options{Getenv: sockEnv(fs.sock)}, "browser", "close")
	if code != 0 {
		t.Fatalf("close exit = %d, stderr=%s", code, errOut)
	}
	code, _, errOut = runCLI(t, Options{Getenv: sockEnv(fs.sock)}, "browser", "status")
	if code != 0 {
		t.Fatalf("status exit = %d, stderr=%s", code, errOut)
	}

	for _, state := range []string{"open", "close"} {
		code, _, errOut = runCLI(t, Options{Getenv: sockEnv(fs.sock)}, "browser", "sync", state, "--workspace", "s2")
		if code != 0 {
			t.Fatalf("sync %s: %s", state, errOut)
		}
		var p api.BrowserCommandParams
		if err := json.Unmarshal(fs.reqs[len(fs.reqs)-1].Params, &p); err != nil || p.WorkspaceID != "s2" || p.Open == nil || *p.Open != (state == "open") {
			t.Fatalf("sync %s: %+v, %v", state, p, err)
		}
	}
	wantMethods := []string{
		api.MethodBrowserOpen,
		api.MethodBrowserSide,
		api.MethodBrowserURL,
		api.MethodBrowserReload,
		api.MethodBrowserClose,
		api.MethodBrowserStatus,
		api.MethodBrowserSync, api.MethodBrowserSync,
	}
	if len(fs.reqs) != len(wantMethods) {
		t.Fatalf("reqs len = %d, want %d", len(fs.reqs), len(wantMethods))
	}
	for i, want := range wantMethods {
		if fs.reqs[i].Method != want {
			t.Fatalf("req[%d].Method = %q, want %q", i, fs.reqs[i].Method, want)
		}
	}
	var openParams api.BrowserCommandParams
	if err := json.Unmarshal(fs.reqs[0].Params, &openParams); err != nil {
		t.Fatal(err)
	}
	if openParams.URL != "http://localhost:5173/preview" || openParams.Side != "left" || openParams.WorkspaceID != "s2" {
		t.Fatalf("unexpected open params: %+v", openParams)
	}

	// Usage validation errors
	if bad, _, _ := runCLI(t, Options{Getenv: sockEnv(fs.sock)}, "browser", "side"); bad != 2 {
		t.Fatalf("browser side without arg = %d, want 2", bad)
	}
	if bad, _, _ := runCLI(t, Options{Getenv: sockEnv(fs.sock)}, "browser", "url"); bad != 2 {
		t.Fatalf("browser url without arg = %d, want 2", bad)
	}
	if bad, _, _ := runCLI(t, Options{Getenv: sockEnv(fs.sock)}, "browser", "url", "https://"); bad != 2 {
		t.Fatalf("browser url invalid https:// = %d, want 2", bad)
	}
	if bad, _, _ := runCLI(t, Options{Getenv: sockEnv(fs.sock)}, "browser", "open", "https://"); bad != 2 {
		t.Fatalf("browser open invalid https:// = %d, want 2", bad)
	}
}
